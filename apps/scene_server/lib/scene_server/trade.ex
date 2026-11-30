defmodule SceneServer.Trade do
  @moduledoc """
  全局系统功能（经济切片 E2）：面对面双边安全交易（含单向给予）的纯状态机；
  状态与单调时钟由 `SceneServer.Movement.Scene` 唯一拥有，本模块无外部进程或 DB 依赖。

  核心防骗与活性不变量：
  1. 完整 XYZ 距离：发起/接受 ≤ 6.0 m，进行中迟滞断开 > 8.0 m；
  2. 单会话忙锁：每个角色同一时刻最多参与 1 笔活跃交易；
  3. 改价重置锁定：任一方修改报价立即清零双方的 locked 与 confirmed，并递增 revision；
  4. 过期 revision 拒绝：锁定与确认必须携带当前 revision；
  5. 双方确认后冻结不可变结算计划，交由编排层调用 `WorldServer.Economy.settle/2`，不阻塞 Scene 60Hz 循环；
  6. 超时（邀请 30s / 协商 60s）与离场/死亡/跨 Scene 均由 Scene 自有定时器与生命周期钩子主动清理。
  """

  alias MmoContracts.Session

  @limits %{
    invite_range_m: 6.0,
    disconnect_range_m: 8.0,
    invite_timeout_ms: 30_000,
    idle_timeout_ms: 60_000,
    settling_timeout_ms: 60_000,
    max_assets: 16,
    default_tax_bps: 0
  }

  @action_invite 1
  @action_accept 2
  @action_set_offer 3
  @action_lock 4
  @action_confirm 5
  @action_cancel 6

  @state_invited 1
  @state_negotiating 2
  @state_locked 3
  @state_settled 4
  @state_cancelled 5

  @doc "返回面对面交易的权威规则参数。"
  @spec limits() :: map()
  def limits, do: @limits

  @doc "创建当前 Scene 独占的空交易状态。"
  @spec new(keyword()) :: map()
  def new(opts \\ []) do
    %{
      scene_id: Keyword.get(opts, :scene_id, 1),
      tax_bps: Keyword.get(opts, :tax_bps, @limits.default_tax_bps),
      next_id: 1,
      trades: %{},
      by_identity: %{},
      by_cid: %{},
      settled: 0,
      cancelled: 0,
      timed_out: 0
    }
  end

  @doc "只读观测统计。"
  @spec observe(map()) :: map()
  def observe(state) do
    %{
      active_trades: map_size(state.trades),
      settled: state.settled,
      cancelled: state.cancelled,
      timed_out: state.timed_out
    }
  end

  @doc "下一笔活跃交易需要自动过期的单调时钟毫秒 deadline；无活跃交易返回 nil。"
  @spec next_expiry(map()) :: integer() | nil
  def next_expiry(%{trades: trades}) when map_size(trades) == 0, do: nil

  def next_expiry(%{trades: trades}) do
    trades
    |> Map.values()
    |> Enum.map(&trade_deadline/1)
    |> Enum.min()
  end

  @doc "由 Scene 定时器推进超时交易自动取消，返回 `{next_state, updates}`。"
  @spec expire(map(), integer()) :: {map(), [{Session.Identity.t(), Session.TradeUpdate.t()}]}
  def expire(state, now_ms) do
    expired =
      state.trades
      |> Map.values()
      |> Enum.filter(&(trade_deadline(&1) <= now_ms))

    Enum.reduce(expired, {state, []}, fn trade, {acc, updates} ->
      {next, emitted} = terminate_trade(acc, trade.id, :timed_out, "timeout")
      {next, updates ++ emitted}
    end)
  end

  @doc "在角色位置或可用性更新时检查进行中交易的距离（迟滞 8m）与存活状态。"
  @spec check_proximity(map(), map()) ::
          {map(), [{Session.Identity.t(), Session.TradeUpdate.t()}]}
  def check_proximity(state, roster) do
    to_abort =
      state.trades
      |> Map.values()
      |> Enum.reduce([], fn trade, acc ->
        if trade.status == :settling do
          acc
        else
          a = Map.get(roster, trade.a.identity)
          b = Map.get(roster, trade.b.identity)

          cond do
            is_nil(a) or is_nil(b) or not a.available or not b.available ->
              [{trade.id, "peer_unavailable"} | acc]

            not within_range?(a.position, b.position, @limits.disconnect_range_m) ->
              [{trade.id, "out_of_range"} | acc]

            true ->
              acc
          end
        end
      end)

    Enum.reduce(to_abort, {state, []}, fn {tid, reason}, {acc, updates} ->
      {next, emitted} = terminate_trade(acc, tid, :cancelled, reason)
      {next, updates ++ emitted}
    end)
  end

  @doc "角色离场/断线/跨 Scene 移交时中止其参与的非结算中交易，并通知对端。"
  @spec leave(map(), Session.Identity.t()) ::
          {map(), [{Session.Identity.t(), Session.TradeUpdate.t()}]}
  def leave(state, identity) do
    case Map.get(state.by_identity, identity) do
      nil ->
        {state, []}

      tid ->
        case Map.get(state.trades, tid) do
          nil ->
            {%{state | by_identity: Map.delete(state.by_identity, identity)}, []}

          %{status: :settling} ->
            # 结算已冻结并提交至 Economy 编排器，只释放离场者会话映射，不回滚既定结算。
            {%{state | by_identity: Map.delete(state.by_identity, identity)}, []}

          trade ->
            {next, updates} = terminate_trade(state, trade.id, :cancelled, "peer_left")
            remaining = Enum.reject(updates, fn {id, _} -> id == identity end)
            {next, remaining}
        end
    end
  end

  @doc "处理单次交易动作，返回 `{next_state, outcome, updates}`。"
  @spec handle(map(), Session.Identity.t(), map(), map(), integer()) ::
          {map(), {:ok, map()} | {:settle, map()} | {:error, atom()},
           [{Session.Identity.t(), Session.TradeUpdate.t()}]}
  def handle(state, identity, request, roster, now_ms) do
    {state, expired_updates} = expire(state, now_ms)

    case dispatch_action(state, identity, request, roster, now_ms) do
      {next, outcome, updates} -> {next, outcome, expired_updates ++ updates}
    end
  end

  @doc "回填异步原子结算结果，移除活跃会话并向双方推送终态 `TradeUpdate`。"
  @spec finish_settlement(map(), pos_integer(), pos_integer(), {:ok, map()} | {:error, term()}) ::
          {map(), [{Session.Identity.t(), Session.TradeUpdate.t()}]}
  def finish_settlement(state, trade_id, revision, result) do
    case Map.get(state.trades, trade_id) do
      %{status: :settling, revision: ^revision} = trade ->
        next = drop_trade_indices(state, trade)

        case result do
          {:ok, _receipt} ->
            updates = build_updates(%{trade | status: :settled}, "ok")
            {%{next | settled: next.settled + 1}, updates}

          {:error, reason} ->
            updates = build_updates(%{trade | status: :cancelled}, reason_string(reason))
            {%{next | cancelled: next.cancelled + 1}, updates}
        end

      _ ->
        {state, []}
    end
  end

  defp dispatch_action(state, identity, %{action: @action_invite} = req, roster, now_ms) do
    with {:ok, actor} <- fetch_available_player(roster, identity),
         {:ok, target_identity, target} <- find_target_player(roster, req.target_id, actor.id),
         :ok <- ensure_in_range(actor, target, @limits.invite_range_m),
         :ok <- ensure_not_busy(state, identity, actor.id),
         :ok <- ensure_not_busy(state, target_identity, target.id) do
      tid = state.next_id

      trade = %{
        id: tid,
        scene_id: state.scene_id,
        status: :invited,
        revision: 1,
        tax_bps: state.tax_bps,
        created_ms: now_ms,
        last_activity_ms: now_ms,
        settling_started_ms: nil,
        a: new_side(identity, actor),
        b: new_side(target_identity, target)
      }

      next = %{
        state
        | next_id: tid + 1,
          trades: Map.put(state.trades, tid, trade),
          by_identity:
            state.by_identity
            |> Map.put(identity, tid)
            |> Map.put(target_identity, tid),
          by_cid:
            state.by_cid
            |> Map.put(actor.id, tid)
            |> Map.put(target.id, tid)
      }

      {next, {:ok, %{trade_id: tid, state: :invited, revision: 1}}, build_updates(trade, "")}
    else
      {:error, reason} -> {state, {:error, reason}, []}
    end
  end

  defp dispatch_action(state, identity, %{action: @action_accept} = req, roster, now_ms) do
    with {:ok, trade, :b} <- fetch_trade_side(state, identity, req.trade_id),
         :ok <- if(trade.status == :invited, do: :ok, else: {:error, :invalid_trade_state}),
         {:ok, a_actor} <- fetch_available_player(roster, trade.a.identity),
         {:ok, b_actor} <- fetch_available_player(roster, trade.b.identity),
         :ok <- ensure_in_range(a_actor, b_actor, @limits.invite_range_m) do
      updated = %{
        trade
        | status: :negotiating,
          revision: trade.revision + 1,
          last_activity_ms: now_ms
      }

      next = put_trade(state, updated)

      {next, {:ok, %{trade_id: updated.id, state: :negotiating, revision: updated.revision}},
       build_updates(updated, "")}
    else
      {:ok, _trade, :a} -> {state, {:error, :cannot_accept_own_invite}, []}
      {:error, reason} -> {state, {:error, reason}, []}
    end
  end

  defp dispatch_action(state, identity, %{action: @action_set_offer} = req, roster, now_ms) do
    with {:ok, trade, side_key} <- fetch_trade_side(state, identity, req.trade_id),
         :ok <-
           if(trade.status in [:negotiating, :locked],
             do: :ok,
             else: {:error, :invalid_trade_state}
           ),
         :ok <- ensure_both_present_and_near(trade, roster),
         {:ok, currency, assets} <- validate_offer(req.currency, req.assets) do
      # 关键防骗规则：任一方修改报价立即清零双方 locked 与 confirmed，并递增 revision。
      updated =
        trade
        |> put_in([side_key, :currency], currency)
        |> put_in([side_key, :assets], assets)
        |> put_in([:a, :locked], false)
        |> put_in([:b, :locked], false)
        |> put_in([:a, :confirmed], false)
        |> put_in([:b, :confirmed], false)
        |> Map.merge(%{
          status: :negotiating,
          revision: trade.revision + 1,
          last_activity_ms: now_ms
        })

      next = put_trade(state, updated)

      {next, {:ok, %{trade_id: updated.id, state: :negotiating, revision: updated.revision}},
       build_updates(updated, "")}
    else
      {:error, reason} -> {state, {:error, reason}, []}
    end
  end

  defp dispatch_action(state, identity, %{action: @action_lock} = req, roster, now_ms) do
    with {:ok, trade, side_key} <- fetch_trade_side(state, identity, req.trade_id),
         :ok <-
           if(trade.status in [:negotiating, :locked],
             do: :ok,
             else: {:error, :invalid_trade_state}
           ),
         :ok <- ensure_both_present_and_near(trade, roster),
         :ok <- check_revision(trade, req.revision),
         :ok <- ensure_non_empty_trade(trade) do
      updated =
        trade
        |> put_in([side_key, :locked], true)
        |> Map.put(:last_activity_ms, now_ms)

      new_status = if updated.a.locked and updated.b.locked, do: :locked, else: :negotiating
      updated = %{updated | status: new_status}
      next = put_trade(state, updated)

      {next, {:ok, %{trade_id: updated.id, state: new_status, revision: updated.revision}},
       build_updates(updated, "")}
    else
      {:error, reason} -> {state, {:error, reason}, []}
    end
  end

  defp dispatch_action(state, identity, %{action: @action_confirm} = req, roster, now_ms) do
    with {:ok, trade, side_key} <- fetch_trade_side(state, identity, req.trade_id),
         :ok <- check_revision(trade, req.revision),
         :ok <- if(trade.status == :locked, do: :ok, else: {:error, :trade_not_locked}),
         :ok <- ensure_both_present_and_near(trade, roster),
         :ok <- ensure_non_empty_trade(trade) do
      updated =
        trade
        |> put_in([side_key, :confirmed], true)
        |> Map.put(:last_activity_ms, now_ms)

      if updated.a.confirmed and updated.b.confirmed do
        settling = %{updated | status: :settling, settling_started_ms: now_ms}
        next = put_trade(state, settling)
        plan = freeze_settlement_plan(settling)
        {next, {:settle, plan}, build_updates(settling, "")}
      else
        next = put_trade(state, updated)

        {next, {:ok, %{trade_id: updated.id, state: :locked, revision: updated.revision}},
         build_updates(updated, "")}
      end
    else
      {:error, reason} -> {state, {:error, reason}, []}
    end
  end

  defp dispatch_action(state, identity, %{action: @action_cancel} = req, _roster, _now_ms) do
    case fetch_trade_side(state, identity, req.trade_id) do
      {:ok, %{status: :settling}, _} ->
        {state, {:error, :trade_settling}, []}

      {:ok, trade, _side_key} ->
        {next, updates} = terminate_trade(state, trade.id, :cancelled, "cancelled")
        {next, {:ok, %{trade_id: trade.id, state: :cancelled, revision: trade.revision}}, updates}

      {:error, reason} ->
        {state, {:error, reason}, []}
    end
  end

  defp dispatch_action(state, _identity, _req, _roster, _now_ms),
    do: {state, {:error, :invalid_trade_action}, []}

  defp freeze_settlement_plan(trade) do
    a_cid = trade.a.cid
    b_cid = trade.b.cid
    net = trade.a.currency - trade.b.currency

    {payer_cid, payee_cid, gross_currency} =
      cond do
        net > 0 -> {a_cid, b_cid, net}
        net < 0 -> {b_cid, a_cid, -net}
        true -> {nil, nil, 0}
      end

    a_transfers =
      Enum.map(trade.a.assets, fn %Session.TradeAsset{kind: 1, id: id, amount: amt} ->
        %{from: a_cid, to: b_cid, asset: {:material, id, amt}}
      end)

    b_transfers =
      Enum.map(trade.b.assets, fn %Session.TradeAsset{kind: 1, id: id, amount: amt} ->
        %{from: b_cid, to: a_cid, asset: {:material, id, amt}}
      end)

    %{
      settlement_id: "p2p:#{trade.scene_id}:#{trade.id}:#{trade.revision}",
      kind: "p2p_trade",
      scene_id: trade.scene_id,
      trade_id: trade.id,
      revision: trade.revision,
      payer_cid: payer_cid,
      payee_cid: payee_cid,
      gross_currency: gross_currency,
      tax_bps: trade.tax_bps,
      transfers: a_transfers ++ b_transfers,
      peers: [
        %{identity: trade.a.identity, cid: a_cid},
        %{identity: trade.b.identity, cid: b_cid}
      ],
      meta: %{
        "trade_id" => trade.id,
        "revision" => trade.revision,
        "a_cid" => a_cid,
        "b_cid" => b_cid
      }
    }
  end

  defp new_side(identity, actor) do
    %{
      identity: identity,
      cid: actor.id,
      name: actor.name,
      currency: 0,
      assets: [],
      locked: false,
      confirmed: false
    }
  end

  defp fetch_available_player(roster, identity) do
    case Map.get(roster, identity) do
      nil -> {:error, :invalid_session}
      %{available: false} -> {:error, :not_ready}
      %{kind: kind} when kind != 0 -> {:error, :not_player}
      %{position: nil} -> {:error, :not_ready}
      actor -> {:ok, actor}
    end
  end

  defp find_target_player(_roster, target_id, self_id)
       when not is_integer(target_id) or target_id <= 0 or target_id == self_id,
       do: {:error, :invalid_target}

  defp find_target_player(roster, target_id, _self_id) do
    case Enum.find(roster, fn {_, actor} -> actor.id == target_id end) do
      nil -> {:error, :target_unavailable}
      {_, %{available: false}} -> {:error, :target_unavailable}
      {_, %{kind: kind}} when kind != 0 -> {:error, :target_not_player}
      {_, %{position: nil}} -> {:error, :target_unavailable}
      {target_identity, actor} -> {:ok, target_identity, actor}
    end
  end

  defp ensure_not_busy(state, identity, cid) do
    if Map.has_key?(state.by_identity, identity) or Map.has_key?(state.by_cid, cid) do
      {:error, :trade_busy}
    else
      :ok
    end
  end

  defp fetch_trade_side(state, identity, trade_id) do
    resolved_id =
      if is_integer(trade_id) and trade_id > 0,
        do: trade_id,
        else: Map.get(state.by_identity, identity)

    case resolved_id && Map.get(state.trades, resolved_id) do
      nil ->
        {:error, :trade_not_found}

      %{a: %{identity: ^identity}} = trade ->
        {:ok, trade, :a}

      %{b: %{identity: ^identity}} = trade ->
        {:ok, trade, :b}

      _ ->
        {:error, :trade_forbidden}
    end
  end

  defp ensure_both_present_and_near(trade, roster) do
    with {:ok, a} <- fetch_available_player(roster, trade.a.identity),
         {:ok, b} <- fetch_available_player(roster, trade.b.identity) do
      ensure_in_range(a, b, @limits.disconnect_range_m)
    end
  end

  defp ensure_in_range(a, b, max_m) do
    if within_range?(a.position, b.position, max_m), do: :ok, else: {:error, :target_out_of_range}
  end

  defp within_range?({x1, y1, z1}, {x2, y2, z2}, max_m) do
    dx = x1 - x2
    dy = y1 - y2
    dz = z1 - z2
    dx * dx + dy * dy + dz * dz <= max_m * max_m + 1.0e-9
  end

  defp within_range?(_, _, _), do: false

  defp check_revision(%{revision: rev}, req_rev) when rev == req_rev, do: :ok
  defp check_revision(_, _), do: {:error, :stale_trade_revision}

  defp ensure_non_empty_trade(trade) do
    if trade.a.currency == 0 and trade.b.currency == 0 and trade.a.assets == [] and
         trade.b.assets == [] do
      {:error, :empty_trade}
    else
      :ok
    end
  end

  defp validate_offer(currency, assets)
       when is_integer(currency) and currency >= 0 and is_list(assets) do
    cond do
      length(assets) > @limits.max_assets ->
        {:error, :too_many_assets}

      not Enum.all?(assets, fn
        %Session.TradeAsset{kind: 1, id: id, amount: amt}
        when is_integer(id) and id > 0 and is_integer(amt) and amt > 0 ->
          true

        _ ->
          false
      end) ->
        {:error, :invalid_asset}

      true ->
        keys = Enum.map(assets, &{&1.kind, &1.id})

        if length(Enum.uniq(keys)) != length(keys) do
          {:error, :duplicate_asset}
        else
          {:ok, currency, Enum.sort_by(assets, &{&1.kind, &1.id})}
        end
    end
  end

  defp validate_offer(_, _), do: {:error, :invalid_offer}

  defp trade_deadline(%{status: :invited, created_ms: t}), do: t + @limits.invite_timeout_ms

  defp trade_deadline(%{status: :settling, settling_started_ms: t}),
    do: t + @limits.settling_timeout_ms

  defp trade_deadline(%{last_activity_ms: t}), do: t + @limits.idle_timeout_ms

  defp put_trade(state, trade), do: %{state | trades: Map.put(state.trades, trade.id, trade)}

  defp terminate_trade(state, tid, counter_key, reason) do
    case Map.get(state.trades, tid) do
      nil ->
        {state, []}

      trade ->
        next = drop_trade_indices(state, trade)

        next =
          case counter_key do
            :cancelled -> %{next | cancelled: next.cancelled + 1}
            :timed_out -> %{next | timed_out: next.timed_out + 1}
          end

        {next, build_updates(%{trade | status: :cancelled}, reason)}
    end
  end

  defp drop_trade_indices(state, trade) do
    %{
      state
      | trades: Map.delete(state.trades, trade.id),
        by_identity:
          state.by_identity
          |> Map.delete(trade.a.identity)
          |> Map.delete(trade.b.identity),
        by_cid:
          state.by_cid
          |> Map.delete(trade.a.cid)
          |> Map.delete(trade.b.cid)
    }
  end

  defp build_updates(trade, reason) do
    [
      {trade.a.identity, to_update(trade, trade.a, trade.b, reason)},
      {trade.b.identity, to_update(trade, trade.b, trade.a, reason)}
    ]
  end

  defp to_update(trade, self_side, peer_side, reason) do
    %Session.TradeUpdate{
      identity: self_side.identity,
      trade_id: trade.id,
      state: status_code(trade.status),
      revision: trade.revision,
      peer_id: peer_side.cid,
      peer_name: peer_side.name,
      self_currency: self_side.currency,
      self_assets: self_side.assets,
      peer_currency: peer_side.currency,
      peer_assets: peer_side.assets,
      self_locked: if(self_side.locked, do: 1, else: 0),
      peer_locked: if(peer_side.locked, do: 1, else: 0),
      self_confirmed: if(self_side.confirmed, do: 1, else: 0),
      peer_confirmed: if(peer_side.confirmed, do: 1, else: 0),
      tax_bps: trade.tax_bps,
      reason: reason
    }
  end

  defp status_code(:invited), do: @state_invited
  defp status_code(:negotiating), do: @state_negotiating
  defp status_code(:locked), do: @state_locked
  defp status_code(:settling), do: @state_locked
  defp status_code(:settled), do: @state_settled
  defp status_code(:cancelled), do: @state_cancelled

  defp reason_string(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_string(reason) when is_binary(reason), do: reason
  defp reason_string(reason), do: inspect(reason)
end
