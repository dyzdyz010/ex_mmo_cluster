defmodule MmoContracts.Reputation do
  @moduledoc """
  全局系统功能（经济 E4a / 阵营 §4 共用）：个人声望档位、枢纽准入、阶梯费率与税费分流纯契约。

  无进程、无数据库、无浮点运算，严格遵守 `Voxim/Docs/Factions.md §4` 阈值约定：
  - `score <= -2000` → `:hostile`（敌对，拒绝枢纽市场与合约准入）；
  - `score >= +2000` → `:friendly`（友好）；
  - 结合 Factions P1 组织关系（`:own` / `:friendly`）计算整数基点折扣，总折扣封顶 50% 以守住货币回收口。
  """

  alias MmoContracts.Economy

  @type tier :: :hostile | :unfriendly | :neutral | :amiable | :friendly | :honored
  @type org_relation :: :own | :friendly | :neutral | :hostile

  @hostile_threshold -2_000
  @unfriendly_threshold -500
  @amiable_threshold 500
  @friendly_threshold 2_000
  @honored_threshold 6_000

  @min_multiplier_bps 5_000
  @max_multiplier_bps 12_500
  @max_effective_bps 1_000
  @max_guild_tax_bps 2_000

  @tier_codes %{
    hostile: 0,
    unfriendly: 1,
    neutral: 2,
    amiable: 3,
    friendly: 4,
    honored: 5
  }

  @doc "按个人声望分换算离散档位（严格对齐 Factions.md §4：≤ -2000 敌对、≥ +2000 友好）。"
  @spec standing_tier(integer()) :: tier()
  def standing_tier(score) when is_integer(score) do
    cond do
      score <= @hostile_threshold -> :hostile
      score <= @unfriendly_threshold -> :unfriendly
      score >= @honored_threshold -> :honored
      score >= @friendly_threshold -> :friendly
      score >= @amiable_threshold -> :amiable
      true -> :neutral
    end
  end

  @doc "声望档位对应的线协议字节编码（0..5）。"
  @spec tier_code(tier()) :: 0..5
  def tier_code(tier), do: Map.fetch!(@tier_codes, tier)

  @doc "允许的公会交易税上限（基点，2000 = 20%）。"
  @spec max_guild_tax_bps() :: pos_integer()
  def max_guild_tax_bps, do: @max_guild_tax_bps

  @doc """
  裁决枢纽准入并计算有效中介费与交易税（整数基点）。

  规则：
  - 个人声望换算为 `:hostile`（`<= -2000`）时显式拒绝 `{:error, :hub_hostile_access_denied}`；
  - 按个人声望档位取基础倍率，同枢纽组织（`:own`）再减 10%、外交友好（`:friendly`）再减 5%；
  - 最终倍率夹紧在 `[5000, 12500]`（最低保留基准费率 50%），有效税率不超过 1000 bps（10%）。
  """
  @spec effective_fee_rates(non_neg_integer(), non_neg_integer(), integer(), org_relation()) ::
          {:ok,
           %{
             tier: tier(),
             tier_code: 0..5,
             multiplier_bps: pos_integer(),
             broker_fee_bps: non_neg_integer(),
             sales_tax_bps: non_neg_integer()
           }}
          | {:error, :hub_hostile_access_denied | :invalid_bps}
  def effective_fee_rates(base_broker_bps, base_tax_bps, score, org_relation \\ :neutral)

  def effective_fee_rates(base_broker_bps, base_tax_bps, score, org_relation)
      when is_integer(base_broker_bps) and base_broker_bps >= 0 and base_broker_bps <= 10_000 and
             is_integer(base_tax_bps) and base_tax_bps >= 0 and base_tax_bps <= 10_000 and
             is_integer(score) do
    tier = standing_tier(score)

    if tier == :hostile do
      {:error, :hub_hostile_access_denied}
    else
      base_mult =
        case tier do
          :honored -> 6_000
          :friendly -> 7_500
          :amiable -> 9_000
          :neutral -> 10_000
          :unfriendly -> 12_500
        end

      org_adj =
        case org_relation do
          :own -> -1_000
          :friendly -> -500
          _ -> 0
        end

      mult =
        (base_mult + org_adj)
        |> max(@min_multiplier_bps)
        |> min(@max_multiplier_bps)

      broker = min(@max_effective_bps, div(base_broker_bps * mult, 10_000))
      tax = min(@max_effective_bps, div(base_tax_bps * mult, 10_000))

      {:ok,
       %{
         tier: tier,
         tier_code: tier_code(tier),
         multiplier_bps: mult,
         broker_fee_bps: broker,
         sales_tax_bps: tax
       }}
    end
  end

  def effective_fee_rates(_base_broker_bps, _base_tax_bps, _score, _org_relation),
    do: {:error, :invalid_bps}

  @doc """
  将单笔征收的税费按 `org_share_bps` 整数拆分为枢纽组织分成与系统回收黑洞。
  恒满足 `org_share + sink_share == fee`。
  """
  @spec split_fee(non_neg_integer(), non_neg_integer()) ::
          {:ok, %{org_share: non_neg_integer(), sink_share: non_neg_integer()}}
          | {:error, :invalid_amount | :invalid_bps}
  def split_fee(fee, org_share_bps) do
    with {:ok, %{fee: org_share, net: sink_share}} <- Economy.fee_and_net(fee, org_share_bps) do
      {:ok, %{org_share: org_share, sink_share: sink_share}}
    end
  end

  @doc """
  从成员税后净收入中按公会税率（`0..2000` bps）拆出公会金库抽成与成员实得。
  恒满足 `guild_share + member_net == seller_net`。
  """
  @spec split_guild_tax(non_neg_integer(), non_neg_integer()) ::
          {:ok, %{guild_share: non_neg_integer(), member_net: non_neg_integer()}}
          | {:error, :invalid_amount | :invalid_bps}
  def split_guild_tax(seller_net, guild_tax_bps)
      when is_integer(guild_tax_bps) and guild_tax_bps >= 0 and
             guild_tax_bps <= @max_guild_tax_bps do
    with {:ok, %{fee: guild_share, net: member_net}} <-
           Economy.fee_and_net(seller_net, guild_tax_bps) do
      {:ok, %{guild_share: guild_share, member_net: member_net}}
    end
  end

  def split_guild_tax(seller_net, _guild_tax_bps)
      when not is_integer(seller_net) or seller_net < 0,
      do: {:error, :invalid_amount}

  def split_guild_tax(_seller_net, _guild_tax_bps), do: {:error, :invalid_bps}

  @doc "按单笔成交毛额换算枢纽正声望奖励（小额递增并设单笔上限 25，防刷声望）。"
  @spec trade_reputation_gain(non_neg_integer()) :: non_neg_integer()
  def trade_reputation_gain(gross_currency)
      when is_integer(gross_currency) and gross_currency > 0 do
    min(25, max(1, div(gross_currency, 100)))
  end

  def trade_reputation_gain(_), do: 0
end
