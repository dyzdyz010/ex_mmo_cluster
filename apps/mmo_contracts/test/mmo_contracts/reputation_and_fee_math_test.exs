defmodule MmoContracts.ReputationAndFeeMathTest do
  @moduledoc """
  只测试（T0 纯算法，经济切片 E4a）：
  验证 `MmoContracts.Reputation` 的声望档位边界（Factions.md §4）、敌对拒入、
  组织加成与 50% 折扣封顶、枢纽分润零和拆分、公会税零和拆分与成交声望上限。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Reputation

  test "声望档位严格按 Factions.md §4 阈值划分" do
    assert Reputation.standing_tier(-2_000) == :hostile
    assert Reputation.standing_tier(-2_001) == :hostile
    assert Reputation.standing_tier(-1_999) == :unfriendly
    assert Reputation.standing_tier(-500) == :unfriendly
    assert Reputation.standing_tier(-499) == :neutral
    assert Reputation.standing_tier(0) == :neutral
    assert Reputation.standing_tier(499) == :neutral
    assert Reputation.standing_tier(500) == :amiable
    assert Reputation.standing_tier(1_999) == :amiable
    assert Reputation.standing_tier(2_000) == :friendly
    assert Reputation.standing_tier(5_999) == :friendly
    assert Reputation.standing_tier(6_000) == :honored
    assert Reputation.tier_code(:hostile) == 0
    assert Reputation.tier_code(:honored) == 5
  end

  test "敌对声望显式拒绝枢纽准入；友好/崇敬与同组织叠享折扣并封顶 50%" do
    assert {:error, :hub_hostile_access_denied} =
             Reputation.effective_fee_rates(150, 250, -2_000, :own)

    # 中立 + 无组织关系 → 保持基准费率
    assert {:ok,
            %{tier: :neutral, broker_fee_bps: 150, sales_tax_bps: 250, multiplier_bps: 10_000}} =
             Reputation.effective_fee_rates(150, 250, 0, :neutral)

    # 友好(2000) → 75% 倍率：150*7500/10000 = 112, 250*7500/10000 = 187
    assert {:ok,
            %{tier: :friendly, broker_fee_bps: 112, sales_tax_bps: 187, multiplier_bps: 7_500}} =
             Reputation.effective_fee_rates(150, 250, 2_000, :neutral)

    # 崇敬(6000) + 同属枢纽组织(:own) → 6000 - 1000 = 5000（封顶 50% 折扣）
    assert {:ok, %{tier: :honored, broker_fee_bps: 75, sales_tax_bps: 125, multiplier_bps: 5_000}} =
             Reputation.effective_fee_rates(150, 250, 10_000, :own)

    # 冷淡(-500) → 125% 附加费：150*12500/10000 = 187, 250*12500/10000 = 312
    assert {:ok,
            %{tier: :unfriendly, broker_fee_bps: 187, sales_tax_bps: 312, multiplier_bps: 12_500}} =
             Reputation.effective_fee_rates(150, 250, -500, :neutral)

    # 非法基点显式拒绝
    assert {:error, :invalid_bps} = Reputation.effective_fee_rates(-1, 250, 0, :neutral)
    assert {:error, :invalid_bps} = Reputation.effective_fee_rates(150, 10_001, 0, :neutral)
  end

  test "枢纽税分润与公会交易税全程整数零和守恒" do
    for fee <- [0, 1, 2, 5, 19, 100, 999, 12_345], bps <- [0, 1000, 2000, 3333, 5000] do
      assert {:ok, %{org_share: o, sink_share: s}} = Reputation.split_fee(fee, bps)
      assert o >= 0 and s >= 0 and o + s == fee
    end

    assert {:ok, %{org_share: 20, sink_share: 80}} = Reputation.split_fee(100, 2000)

    for net <- [0, 1, 9, 100, 7777], gbps <- [0, 500, 1000, 2000] do
      assert {:ok, %{guild_share: g, member_net: m}} = Reputation.split_guild_tax(net, gbps)
      assert g >= 0 and m >= 0 and g + m == net
    end

    assert {:error, :invalid_bps} = Reputation.split_guild_tax(100, 2001)
    assert {:error, :invalid_amount} = Reputation.split_guild_tax(-5, 500)
  end

  test "成交正声望奖励单笔有界防刷" do
    assert Reputation.trade_reputation_gain(0) == 0
    assert Reputation.trade_reputation_gain(50) == 1
    assert Reputation.trade_reputation_gain(500) == 5
    assert Reputation.trade_reputation_gain(100_000) == 25
  end
end
