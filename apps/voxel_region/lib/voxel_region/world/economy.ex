defmodule VoxelRegion.World.Economy do
  @moduledoc """
  全局系统功能：跨 World 交易结算的材料侧原子原语与幂等收据。

  由 `VoxelRegion.World` 拆出的状态函数：
  - 不改变既有 `material_balances` 的 `globals` 存储位置；
  - `settle_trade/4` 在单笔 World 事务内校验全部转出总额足额后原子划转材料并落 `{:committed, seq}` 收据；
  - `cancel_trade_receipt/2` 为超时恢复器写入 `:cancelled` 墓碑，防止迟到的重放请求在退款后再次扣料；
  - 已提交收据不可被取消覆盖，重放 `settle_trade` 直接返回原 `{:ok, seq}`。
  """

  require Logger

  alias MmoContracts.Economy, as: Contract
  alias VoxelRegion.Phase
  alias VoxelRegion.World.{Canonical, Log, Observation, Phases, Production}

  @doc "合并交易收据增量（值为 nil 表示清理已终结的过期墓碑）。"
  def merge_trade_receipts(receipts, delta) do
    Enum.reduce(delta, receipts, fn
      {sid, nil}, acc -> Map.delete(acc, sid)
      {sid, receipt}, acc -> Map.put(acc, sid, receipt)
    end)
  end

  @doc "原子划转材料并持久化 `{:committed, seq}` 收据；同 `settlement_id` 重放幂等。"
  def settle_trade(before, settlement_id, transfers, audit_meta)
      when is_binary(settlement_id) and byte_size(settlement_id) > 0 and is_map(audit_meta) do
    case Map.get(before.trade_receipts, settlement_id) do
      {:committed, seq} ->
        {:reply, {:ok, seq}, before}

      :cancelled ->
        {:reply, {:error, :settlement_cancelled}, before}

      nil ->
        with :ok <- Contract.validate_transfers(transfers),
             :ok <- validate_materials(before, transfers),
             :ok <- validate_balances(before, transfers) do
          apply_transfers(before, settlement_id, transfers, audit_meta)
        else
          {:error, reason} -> {:reply, {:error, reason}, before}
        end
    end
  end

  def settle_trade(before, _settlement_id, _transfers, _audit_meta),
    do: {:reply, {:error, :invalid_settlement}, before}

  @doc """
  为超时恢复器写入 `:cancelled` 墓碑，阻止迟到的 `settle_trade` 执行。
  若该 `settlement_id` 已在 World 提交，返回 `{:already_committed, seq}` 且不修改状态。
  """
  def cancel_trade_receipt(before, settlement_id)
      when is_binary(settlement_id) and byte_size(settlement_id) > 0 do
    case Map.get(before.trade_receipts, settlement_id) do
      {:committed, seq} ->
        {:reply, {:already_committed, seq}, before}

      :cancelled ->
        {:reply, :cancelled, before}

      nil ->
        seq = before.seq + 1
        receipt_delta = %{settlement_id => :cancelled}
        next = %{before | seq: seq, trade_receipts: Map.put(before.trade_receipts, settlement_id, :cancelled)}
        txn = %{seq: seq, entries: [], coarse: [], trade_receipts: receipt_delta}

        case Log.append_log(before, next, txn, :system) do
          :ok ->
            next = Log.remember_entry(next, txn)
            Observation.fanout(next, txn)
            Observation.fanout_canonical(next, txn, [], [], before)
            Logger.info("voxel_trade_cancelled seq=#{seq} settlement_id=#{settlement_id}")
            {:reply, :cancelled, next}

          {:error, reason} ->
            {:reply, {:error, reason}, before}
        end
    end
  end

  def cancel_trade_receipt(before, _settlement_id),
    do: {:reply, {:error, :invalid_settlement}, before}

  defp validate_materials(state, transfers) do
    Enum.reduce_while(transfers, :ok, fn %{asset: {:material, material, _units}}, :ok ->
      cond do
        material not in state.production_materials ->
          {:halt, {:error, :unknown_resource}}

        Canonical.phase_material?(state, material) and state.thermal == nil ->
          {:halt, {:error, :unknown_resource}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # 按 {from, material} 聚合全部转出量，确保任意角色转出前均持有足够库存，避免同笔多条超卖。
  defp validate_balances(state, transfers) do
    outgoing =
      Enum.reduce(transfers, %{}, fn
        %{from: cid, asset: {:material, material, units}}, acc when is_integer(cid) ->
          Map.update(acc, {cid, material}, units, &(&1 + units))

        _, acc ->
          acc
      end)

    Enum.reduce_while(outgoing, :ok, fn {{cid, material}, required}, :ok ->
      have = Map.get(state.material_balances, {cid, material}, 0)
      if have >= required, do: {:cont, :ok}, else: {:halt, {:error, :insufficient_material}}
    end)
  end

  defp apply_transfers(before, settlement_id, transfers, audit_meta) do
    {state, balances_delta, phase_delta} =
      Enum.reduce(transfers, {before, %{}, %{}}, fn %{from: from, to: to, asset: {:material, mat, units}},
                                                    {s, b_delta, p_delta} ->
        {s, b_delta, p_delta, moved_phase} = deduct_from(s, from, mat, units, b_delta, p_delta)
        credit_to(s, to, mat, units, moved_phase, b_delta, p_delta)
      end)

    seq = before.seq + 1
    receipt_delta = %{settlement_id => {:committed, seq}}

    next = %{
      state
      | seq: seq,
        trade_receipts: Map.put(state.trade_receipts, settlement_id, {:committed, seq}),
        phase_inventory: Map.merge(state.phase_inventory, phase_delta)
    }

    txn =
      %{
        seq: seq,
        entries: [],
        coarse: [],
        material_balances: balances_delta,
        trade_receipts: receipt_delta
      }
      |> then(fn t ->
        if map_size(phase_delta) > 0, do: Map.put(t, :phase_inventory, phase_delta), else: t
      end)

    case Log.append_log(before, next, txn, :system) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        Observation.fanout_canonical(next, txn, [], [], before)

        Logger.info(
          "voxel_trade_settled seq=#{seq} settlement_id=#{settlement_id} transfers=#{length(transfers)} meta=#{inspect(audit_meta)}"
        )

        {:reply, {:ok, seq}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end

  defp deduct_from(state, :system, _mat, _units, b_delta, p_delta),
    do: {state, b_delta, p_delta, nil}

  defp deduct_from(state, cid, mat, units, b_delta, p_delta) do
    balance = Map.get(state.material_balances, {cid, mat}, 0)
    {next, paid} = Production.settle_material(state, cid, mat, -units)

    if Canonical.phase_material?(next, mat) do
      carried = Phases.inventory_phase(state, cid, mat, balance)
      {portion, remaining} = Phase.transfer({0, 0}, carried, balance, units, :pour)

      {%{next | phase_inventory: Map.put(next.phase_inventory, {cid, mat}, remaining)},
       Map.merge(b_delta, paid.material_balances), Map.put(p_delta, {cid, mat}, remaining), portion}
    else
      {next, Map.merge(b_delta, paid.material_balances), p_delta, nil}
    end
  end

  defp credit_to(state, :system, _mat, _units, _moved_phase, b_delta, p_delta),
    do: {state, b_delta, p_delta}

  defp credit_to(state, cid, mat, units, moved_phase, b_delta, p_delta) do
    balance = Map.get(state.material_balances, {cid, mat}, 0)
    {next, paid} = Production.settle_material(state, cid, mat, units)

    if Canonical.phase_material?(next, mat) do
      {pe, pi} = Phases.inventory_phase(state, cid, mat, balance)

      {ae, ai} =
        case moved_phase do
          {e, i} ->
            {e, i}

          nil ->
            m = next.properties.materials[mat]

            temperature =
              if Phase.liquid?(mat),
                do: max(Phases.phase_ambient(next), m["phase_transition_kelvin"]),
                else: min(Phases.phase_ambient(next), m["phase_transition_kelvin"])

            added =
              Phase.energy(
                %{material: mat},
                units / Canonical.liquid_capacity(next),
                m,
                temperature
              )

            {added, units}
        end

      updated_phase = {pe + ae, pi + ai}

      {%{next | phase_inventory: Map.put(next.phase_inventory, {cid, mat}, updated_phase)},
       Map.merge(b_delta, paid.material_balances), Map.put(p_delta, {cid, mat}, updated_phase)}
    else
      {next, Map.merge(b_delta, paid.material_balances), p_delta}
    end
  end
end
