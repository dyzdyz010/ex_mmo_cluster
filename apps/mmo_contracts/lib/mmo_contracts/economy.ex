defmodule MmoContracts.Economy do
  @moduledoc """
  全局系统功能：流通与经济系统的纯契约与算术规则（无进程、无数据库、无外部依赖）。

  统一后端与协议字段采用中性 `currency`（最小整数单位，禁止浮点），玩家层显示名可由配置覆盖，
  默认显示为「维尔 / Vael」。同时集中定义基点税费整数舍入、复式分录零和校验、账户键与资产/划转合法性判定，
  供 `DataService.Economy`、`VoxelRegion.World.Economy` 与 `WorldServer.Economy` 共用。
  """

  @default_display %{zh: "维尔", en: "Vael", key: "currency"}

  @type account_key ::
          {:character, pos_integer()}
          | {:escrow, String.t()}
          | {:system, :faucet | :sink}
          | {:org, pos_integer()}

  @type asset ::
          {:material, pos_integer(), pos_integer()}
          | {:item, pos_integer(), list(), pos_integer()}

  @type transfer :: %{
          from: pos_integer() | :system,
          to: pos_integer() | :system,
          asset: asset()
        }

  @doc "货币展示配置（默认 维尔 / Vael，底层字段名固定为中性 currency）。"
  @spec currency_display() :: %{zh: String.t(), en: String.t(), key: String.t()}
  def currency_display do
    custom = Application.get_env(:mmo_contracts, :currency_display, %{})
    Map.merge(@default_display, Map.take(custom, [:zh, :en]))
  end

  @doc """
  按基点（0..10_000，100 bps = 1%）计算整数税费与净额。

  采用向下取整 `fee = div(gross * bps, 10_000)`、`net = gross - fee`，
  全程整数运算、禁止浮点，恒满足 `fee >= 0`、`net >= 0` 且 `fee + net == gross`。
  """
  @spec fee_and_net(integer(), integer()) ::
          {:ok, %{fee: non_neg_integer(), net: non_neg_integer()}}
          | {:error, :invalid_amount | :invalid_bps}
  def fee_and_net(gross, bps)
      when is_integer(gross) and gross >= 0 and is_integer(bps) and bps >= 0 and bps <= 10_000 do
    fee = div(gross * bps, 10_000)
    {:ok, %{fee: fee, net: gross - fee}}
  end

  def fee_and_net(gross, _bps) when not is_integer(gross) or gross < 0,
    do: {:error, :invalid_amount}

  def fee_and_net(_gross, _bps), do: {:error, :invalid_bps}

  @doc "校验账户键是否属于已批准的账本账户类别。"
  @spec valid_account?(term()) :: boolean()
  def valid_account?({:character, cid}) when is_integer(cid) and cid > 0, do: true
  def valid_account?({:org, org_id}) when is_integer(org_id) and org_id > 0, do: true
  def valid_account?({:escrow, id}) when is_binary(id) and byte_size(id) > 0, do: true
  def valid_account?({:system, kind}) when kind in [:faucet, :sink], do: true
  def valid_account?(_), do: false

  @doc "将类型化账户键转换为 PostgreSQL 持久化 `(kind, owner_id)` 文本对。"
  @spec encode_account_key(account_key()) :: {String.t(), String.t()}
  def encode_account_key({:character, cid}) when is_integer(cid) and cid > 0,
    do: {"character", Integer.to_string(cid)}

  def encode_account_key({:org, org_id}) when is_integer(org_id) and org_id > 0,
    do: {"org", Integer.to_string(org_id)}

  def encode_account_key({:escrow, id}) when is_binary(id) and byte_size(id) > 0,
    do: {"escrow", id}

  def encode_account_key({:system, :faucet}), do: {"system", "faucet"}
  def encode_account_key({:system, :sink}), do: {"system", "sink"}

  @doc """
  校验复式分录列表并按账户合并净额。

  规则：
  - 每条分录必须是 `{account_key, delta}`，其中 `account_key` 合法、`delta` 为非零整数（禁止浮点与 0）；
  - 全部 `delta` 之和必须严格等于 0；
  - 同一账户出现多条分录时合并其净额并剔除净额为 0 的项，合并后分录不得为空。
  """
  @spec validate_entries([{account_key(), integer()}]) ::
          {:ok, [{account_key(), integer()}]}
          | {:error, :empty_entries | :invalid_account | :invalid_delta | :unbalanced_entries}
  def validate_entries(entries) when is_list(entries) and entries != [] do
    with {:ok, merged, sum} <- reduce_entries(entries) do
      normalized =
        merged
        |> Enum.reject(fn {_account, delta} -> delta == 0 end)
        |> Enum.sort_by(fn {account, _delta} -> encode_account_key(account) end)

      cond do
        sum != 0 -> {:error, :unbalanced_entries}
        normalized == [] -> {:error, :empty_entries}
        true -> {:ok, normalized}
      end
    end
  end

  def validate_entries([]), do: {:error, :empty_entries}
  def validate_entries(_), do: {:error, :invalid_delta}

  defp reduce_entries(entries) do
    Enum.reduce_while(entries, {:ok, %{}, 0}, fn
      {account, delta}, {:ok, acc, sum} ->
        cond do
          not valid_account?(account) ->
            {:halt, {:error, :invalid_account}}

          not is_integer(delta) or delta == 0 ->
            {:halt, {:error, :invalid_delta}}

          true ->
            {:cont, {:ok, Map.update(acc, account, delta, &(&1 + delta)), sum + delta}}
        end

      _, _ ->
        {:halt, {:error, :invalid_delta}}
    end)
  end

  @doc """
  校验单条资产规格。

  当前正式支持 `{:material, material_id, units}`（均为正整数）；
  预留 `{:item, item_id, slots, count}` 在本边界显式返回 `{:error, :item_not_implemented}`。
  """
  @spec validate_asset(term()) :: :ok | {:error, :item_not_implemented | :invalid_asset}
  def validate_asset({:material, material_id, units})
      when is_integer(material_id) and material_id > 0 and is_integer(units) and units > 0,
      do: :ok

  def validate_asset({:item, item_id, slots, count})
      when is_integer(item_id) and item_id > 0 and is_list(slots) and is_integer(count) and
             count > 0,
      do: {:error, :item_not_implemented}

  def validate_asset(_), do: {:error, :invalid_asset}

  @doc "校验跨 World 材料划转列表：每条含合法资产与不同的收付主体，且不得两端同为 `:system`。"
  @spec validate_transfers(term()) ::
          :ok | {:error, :invalid_transfer | :item_not_implemented | :invalid_asset}
  def validate_transfers(transfers) when is_list(transfers) do
    Enum.reduce_while(transfers, :ok, fn
      %{from: from, to: to, asset: asset}, :ok ->
        with true <- valid_party?(from) and valid_party?(to) and from != to,
             true <- not (from == :system and to == :system),
             :ok <- validate_asset(asset) do
          {:cont, :ok}
        else
          false -> {:halt, {:error, :invalid_transfer}}
          {:error, _} = err -> {:halt, err}
        end

      _, _ ->
        {:halt, {:error, :invalid_transfer}}
    end)
  end

  def validate_transfers(_), do: {:error, :invalid_transfer}

  defp valid_party?(:system), do: true
  defp valid_party?(cid) when is_integer(cid) and cid > 0, do: true
  defp valid_party?(_), do: false
end
