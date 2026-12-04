defmodule NpcServer.MindCore.QueueView do
  @moduledoc """
  四层心智（MindCore）纯函数决策队列视图（F-7 / F-8 / F-O-7 / M-3f D-4 / P1-7）。

  本模块不持有任何可变状态：给定不可变 `%Store{}` 与此刻游戏时间 `now`（`%{day, minute}` 或
  `MmoContracts.WorldTime.at/1`），现算：
  - 全部 14 种 F-7 节点状态（`item_status/3`）；
  - 未判事实优先、按根继承档位（高档在前）与窗终/创建序及父子分组排序的就绪队列（`compute/2`）；
  - F-8 意图卡住判定与基于历史 `:stuck` 事实的去重（`stuck_roots/2`）；
  - M-3f D-4 `plan_empty?` 谓词（含 `WILL_START_STATES`：`[:waits_for_time, :running]`）；
  - 修复 P1-7 的下一定时器（`next_timer/2`）：同时扫描 `not_before`、`window.from` 与 `window.to`。
  """

  alias NpcServer.MindCore.Store

  @terminal_states [:done, :closed, :failed, :upstream_failed, :expired]
  @not_done_terminal [:closed, :failed, :upstream_failed, :expired]
  @queued_states [:ready, :suspended]
  @will_start_states [:waits_for_time, :running]
  @trigger_states [:failed, :expired]
  @settled_states @terminal_states ++ [:no_way, :waits_for_steps]

  @terminal_rank %{
    done: 0,
    closed: 1,
    failed: 2,
    upstream_failed: 3,
    expired: 4
  }

  @timer_kind_rank %{
    window_to: 0,
    window_from: 1,
    not_before: 2
  }

  @type item_state ::
          :done
          | :closed
          | :failed
          | :upstream_failed
          | :expired
          | :no_way
          | :waits_for_steps
          | :not_rated
          | :waits_for_thinking
          | :running
          | :suspended
          | :blocked
          | :waits_for_time
          | :ready

  @type item_status :: %{
          state: item_state(),
          at: Store.game_time() | nil,
          detail: map() | nil
        }

  @type timer :: %{
          day: integer(),
          minute: non_neg_integer(),
          kind: :not_before | :window_from | :window_to,
          node_id: String.t()
        }

  @doc "返回全部 14 种 F-7 节点状态列表。"
  @spec item_states() :: [item_state()]
  def item_states do
    @terminal_states ++
      [
        :no_way,
        :waits_for_steps,
        :not_rated,
        :waits_for_thinking,
        :running,
        :suspended,
        :blocked,
        :waits_for_time,
        :ready
      ]
  end

  @doc "返回会自己开始的状态集合（M-3f D-4：`[:waits_for_time, :running]`）。"
  @spec will_start_states() :: [item_state()]
  def will_start_states, do: @will_start_states

  @doc "判定时段 `%{day, from, to}`（左闭右开）在 `now` 时刻是否已结束（`now >= to`）。"
  @spec window_ended?(Store.window(), map()) :: boolean()
  def window_ended?(window, now) do
    {_from_abs, to_abs} = Store.window_bounds(window)
    Store.to_game_minute(now) >= to_abs
  end

  @doc "返回节点自身与全部祖先中 `to` 最早的约束时段；全无时段返回 `nil`。"
  @spec bounding_window(Store.t(), String.t()) :: Store.window() | nil
  def bounding_window(%Store{} = store, node_id) do
    store
    |> Store.lineage(node_id)
    |> Enum.map(& &1.window)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] ->
        nil

      windows ->
        Enum.min_by(windows, fn w ->
          {_f, t} = Store.window_bounds(w)
          t
        end)
    end
  end

  @doc """
  从 `%Store{}` 与游戏时刻 `now` 现算完整决策队列视图。

  返回字段：
  - `now`：规范化的 `%{day, minute}`；
  - `unjudged_facts`：未判事实列表（按 id 升序）；
  - `ready_items`：就绪/挂起计划项列表（高档优先、同档已开帧优先、窗终/创建序、子目标随父分组）；
  - `head`：`{:fact, fact} | {:item, entry} | nil`（未判事实优先；全挡思考期不开新帧；槽忙时仅严格高档可抢占）；
  - `statuses`：全部未关节点的 F-7 状态表；
  - `stuck_roots`：去重后的 F-8 卡住根列表；
  - `plan_empty?`：M-3f D-4 待办表空谓词；
  - `next_timer`：P1-7 下一到期定时器（含 `:window_to`）。
  """
  @spec compute(Store.t(), map()) :: map()
  def compute(%Store{} = store, now) do
    norm_now = Store.normalize_time(now)
    now_abs = Store.to_game_minute(norm_now)
    index = build_index(store)
    memo = compute_all_statuses(store, now_abs, index)

    unjudged = Store.unjudged_facts(store)
    held_roots = index.thinking_by_root |> Map.keys() |> Enum.sort()
    active = index.active
    ready_items = ordered_ready_items(store, memo, index)

    open_statuses =
      store.tree
      |> Map.keys()
      |> Enum.reject(&(Store.closed_by(store, &1) != nil))
      |> Map.new(&{&1, Map.fetch!(memo, &1)})

    has_not_rated = Enum.any?(open_statuses, fn {_id, st} -> st.state == :not_rated end)
    has_running = Enum.any?(open_statuses, fn {_id, st} -> st.state == :running end)
    has_will_start = Enum.any?(open_statuses, fn {_id, st} -> st.state in @will_start_states end)

    plan_empty? =
      unjudged == [] and
        ready_items == [] and
        active == nil and
        store.awaiting_thought == nil and
        held_roots == [] and
        not has_not_rated and
        not has_will_start

    # P1 #1 转空边界纯派生（零时长阈值）：无未判事实/就绪项/运行帧/思考等待，仅剩未来 waits_for_time 日程。
    idle_gap_next =
      if unjudged == [] and ready_items == [] and active == nil and store.awaiting_thought == nil and
           held_roots == [] and not has_not_rated and not has_running do
        earliest_waits_for_time(store, open_statuses, now_abs)
      else
        nil
      end

    head = compute_head(store, unjudged, ready_items, active)

    %{
      now: norm_now,
      unjudged_facts: unjudged,
      ready_items: ready_items,
      head: head,
      statuses: open_statuses,
      stuck_roots: do_stuck_roots(store, now_abs, memo, index),
      plan_empty?: plan_empty?,
      idle_gap_next: idle_gap_next,
      next_timer: do_next_timer(store, now_abs, memo)
    }
  end

  @doc "计算单个计划节点在 `now` 时刻的 F-7 状态（14 态之一，唯一事实源）。"
  @spec item_status(Store.t(), String.t(), map()) :: item_status()
  def item_status(%Store{} = store, node_id, now) do
    now_abs = Store.to_game_minute(now)
    index = build_index(store)
    {status, _memo} = resolve_status(store, node_id, now_abs, %{}, index)
    status
  end

  @doc """
  F-8 卡住判定（带 `:stuck` 事实去重）：返回此刻所有卡住且出现新触发节点的意图根列表。

  每项形如 `%{root: root_id, triggers: [%{id, state, at, reason, source}]}`。
  """
  @spec stuck_roots(Store.t(), map()) :: [map()]
  def stuck_roots(%Store{} = store, now) do
    now_abs = Store.to_game_minute(now)
    index = build_index(store)
    memo = compute_all_statuses(store, now_abs, index)
    do_stuck_roots(store, now_abs, memo, index)
  end

  @doc """
  扫描全部未关且未进终态的计划节点，返回最早的未来定时器（修 P1-7）：
  `%{day, minute, kind: :not_before | :window_from | :window_to, node_id}` 或 `nil`。
  """
  @spec next_timer(Store.t(), map()) :: timer() | nil
  def next_timer(%Store{} = store, now) do
    now_abs = Store.to_game_minute(now)
    index = build_index(store)
    memo = compute_all_statuses(store, now_abs, index)
    do_next_timer(store, now_abs, memo)
  end

  # ---------------------------------------------------------------- F-7 状态机核心

  defp compute_all_statuses(store, now_abs, index) do
    Enum.reduce(Map.keys(store.tree), %{}, fn nid, memo ->
      {_st, next_memo} = resolve_status(store, nid, now_abs, memo, index)
      next_memo
    end)
  end

  defp resolve_status(store, node_id, now_abs, memo, index) do
    case Map.fetch(memo, node_id) do
      {:ok, cached} ->
        {cached, memo}

      :error ->
        {status, next_memo} =
          case compute_terminal_status(store, node_id, now_abs, memo, index) do
            {nil, m1} -> compute_non_terminal_status(store, node_id, now_abs, m1, index)
            {term_status, m1} -> {term_status, m1}
          end

        {status, Map.put(next_memo, node_id, status)}
    end
  end

  defp compute_terminal_status(store, node_id, now_abs, memo, index) do
    # 1. 表思考的关闭优先（M-3e Q4 / F-H-15）：无论此前是否已进 failed / expired。
    case Store.closed_by(store, node_id) do
      %{closed_outcome: outcome, closed_at: closed_at, id: closer_id} ->
        state = if outcome == :done, do: :done, else: :closed
        {%{state: state, at: closed_at, detail: %{closed_by: closer_id}}, memo}

      nil ->
        collect_natural_terminals(store, node_id, now_abs, memo, index)
    end
  end

  defp collect_natural_terminals(store, node_id, now_abs, memo, index) do
    chain = Store.lineage(store, node_id)
    node = hd(chain)
    last = Map.get(store.last_run, node_id)

    candidates = []

    # done（最近一次帧 completed）
    candidates =
      case last do
        %{status: :completed, at: at} ->
          [%{state: :done, at: at, detail: %{cause: :last_run}} | candidates]

        _ ->
          candidates
      end

    # done（有子节点且全部子节点均为 :done）
    child_ids = Map.get(index.children_ids_by_parent, node_id, [])

    {child_statuses, memo} =
      Enum.map_reduce(child_ids, memo, fn cid, acc ->
        resolve_status(store, cid, now_abs, acc, index)
      end)

    candidates =
      if child_statuses != [] and Enum.all?(child_statuses, &(&1.state == :done)) do
        latest_at =
          child_statuses
          |> Enum.map(& &1.at)
          |> Enum.max_by(&Store.to_game_minute/1)

        [%{state: :done, at: latest_at, detail: %{cause: :children_done}} | candidates]
      else
        candidates
      end

    # failed（last_run 失败，或一次性指令被打断 F-O-7；带 bindings 的方式节点与 sleep_until 被打断不进 failed）
    candidates =
      case last do
        %{status: :failed, at: at, reason: reason} ->
          [
            %{state: :failed, at: at, detail: %{cause: :last_run, reason: reason, fact_id: nil}}
            | candidates
          ]

        %{status: :interrupted, at: at, reason: reason} when node.kind == :command ->
          [
            %{state: :failed, at: at, detail: %{cause: :last_run, reason: reason, fact_id: nil}}
            | candidates
          ]

        _ ->
          candidates
      end

    # failed（cannot_start 事实）
    candidates =
      case Map.get(index.cannot_start_by_node, node_id) do
        nil ->
          candidates

        fact ->
          [
            %{
              state: :failed,
              at: fact.at,
              detail: %{
                cause: :cannot_start,
                reason: fact.data["reason_kind"],
                fact_id: fact.id
              }
            }
            | candidates
          ]
      end

    # upstream_failed（自身与全部祖先的 after 前驱中任意一个进了非 done 终态）
    after_ids = Enum.flat_map(chain, & &1.after)

    {upstream_candidates, memo} =
      Enum.reduce(after_ids, {[], memo}, fn pred_id, {acc, m} ->
        {pred_st, next_m} = resolve_status(store, pred_id, now_abs, m, index)

        if pred_st.state in @not_done_terminal do
          source =
            if pred_st.state == :upstream_failed,
              do: pred_st.detail.source,
              else: pred_id

          cand = %{
            state: :upstream_failed,
            at: pred_st.at,
            detail: %{after: pred_id, source: source}
          }

          {[cand | acc], next_m}
        else
          {acc, next_m}
        end
      end)

    candidates = upstream_candidates ++ candidates

    # expired（约束时段已过且执行槽中没有自身或子孙的在跑帧）
    candidates =
      case bounding_window(store, node_id) do
        nil ->
          candidates

        window ->
          {_from_abs, to_abs} = Store.window_bounds(window)
          running_in_subtree? = MapSet.member?(index.active_lineage_ids, node_id)

          if now_abs >= to_abs and not running_in_subtree? do
            ended_at = Store.from_game_minute(to_abs)
            effective_abs = subtree_max_run_abs(store, node_id, index, to_abs)

            [
              %{
                state: :expired,
                at: Store.from_game_minute(effective_abs),
                detail: %{ended_at: ended_at}
              }
              | candidates
            ]
          else
            candidates
          end
      end

    winner =
      case candidates do
        [] ->
          nil

        list ->
          Enum.min_by(list, fn st ->
            {Store.to_game_minute(st.at), Map.fetch!(@terminal_rank, st.state)}
          end)
      end

    {winner, memo}
  end

  defp compute_non_terminal_status(store, node_id, now_abs, memo, index) do
    chain = Store.lineage(store, node_id)
    node = hd(chain)
    root_id = List.last(chain).id
    child_ids = Map.get(index.children_ids_by_parent, node_id, [])

    cond do
      # 1. no_way（备忘）
      node.how == nil and node.calls == nil and child_ids == [] ->
        {%{state: :no_way, at: nil, detail: nil}, memo}

      # 2. waits_for_steps（有子节点且未全部 done）
      child_ids != [] ->
        {%{state: :waits_for_steps, at: nil, detail: nil}, memo}

      # 3. not_rated（根尚未评档）
      not Map.has_key?(store.tier, root_id) ->
        {%{state: :not_rated, at: nil, detail: nil}, memo}

      # 4. waits_for_thinking（根存在等表思考补槽的帧）
      thinking_fid = Map.get(index.thinking_by_root, root_id) ->
        {%{state: :waits_for_thinking, at: nil, detail: %{frame_id: thinking_fid}}, memo}

      # 5 & 6. running / suspended（节点自身存在活跃帧）
      live_fid = Map.get(index.live_by_node, node_id) ->
        st =
          if Store.frame_state(store, live_fid) == :suspended,
            do: :suspended,
            else: :running

        {%{state: st, at: nil, detail: %{frame_id: live_fid}}, memo}

      true ->
        # 7. blocked（自身或祖先有前驱未 done）
        after_ids = Enum.flat_map(chain, & &1.after)

        {blocked_by, memo} =
          Enum.reduce_while(after_ids, {nil, memo}, fn pred_id, {nil, m} ->
            {pred_st, next_m} = resolve_status(store, pred_id, now_abs, m, index)

            if pred_st.state != :done do
              {:halt, {pred_id, next_m}}
            else
              {:cont, {nil, next_m}}
            end
          end)

        cond do
          blocked_by != nil ->
            {%{state: :blocked, at: nil, detail: %{after: blocked_by}}, memo}

          # 8. waits_for_time（自身或祖先的时段未开始或 not_before 未到）
          (until_abs = waits_until_abs(store, chain, now_abs)) != nil ->
            {%{
               state: :waits_for_time,
               at: nil,
               detail: %{until: Store.from_game_minute(until_abs)}
             }, memo}

          # 9. ready
          true ->
            {%{state: :ready, at: nil, detail: nil}, memo}
        end
    end
  end

  defp waits_until_abs(store, chain, now_abs) do
    future_times =
      Enum.flat_map(chain, fn n ->
        win_future =
          case n.window do
            nil ->
              []

            w ->
              {from_abs, _to_abs} = Store.window_bounds(w)
              if now_abs < from_abs, do: [from_abs], else: []
          end

        nb_future =
          case Map.get(store.not_before_planned, n.id) do
            nil ->
              []

            nb ->
              nb_abs = Store.to_game_minute(nb)
              if now_abs < nb_abs, do: [nb_abs], else: []
          end

        win_future ++ nb_future
      end)

    case future_times do
      [] -> nil
      list -> Enum.max(list)
    end
  end

  # ---------------------------------------------------------------- F-8 卡住判定与去重

  defp do_stuck_roots(store, now_abs, memo, index) do
    asked_by_root = reported_stuck_keys(store)

    store.tree
    |> Map.values()
    |> Enum.filter(&(&1.parent == nil))
    |> Enum.sort_by(& &1.order)
    |> Enum.flat_map(fn root ->
      triggers = root_stuck_triggers(store, root.id, now_abs, memo, index)
      seen = Map.get(asked_by_root, root.id, MapSet.new())

      if triggers != [] and Enum.any?(triggers, &(not MapSet.member?(seen, trigger_key(&1)))) do
        [%{root: root.id, triggers: triggers}]
      else
        []
      end
    end)
  end

  defp root_stuck_triggers(store, root_id, now_abs, memo, index) do
    sub_nodes = Map.get(index.nodes_by_root, root_id, [])

    statuses = Enum.map(sub_nodes, fn n -> {n.id, Map.fetch!(memo, n.id)} end)

    triggers =
      Enum.flat_map(statuses, fn {nid, st} ->
        cond do
          trigger_status?(st, memo) ->
            [
              %{
                id: nid,
                state: st.state,
                at: st.at,
                reason: trigger_reason(st),
                source: if(st.state == :upstream_failed, do: st.detail.source, else: nil)
              }
            ]

          st.state == :no_way ->
            # 无 how/calls 且无子目标的 :no_way 叶子，一旦前驱均已 done 且已到达可执行时间（进入 window 或无未来约束），
            # 即以确定性 due_at 计入 F-8 卡住触发（复用 :stuck 去重与 2c 阻碍键，避免窗口期内静默空等）。
            case no_way_due_at(store, nid, now_abs, memo) do
              nil ->
                []

              due_at ->
                [
                  %{
                    id: nid,
                    state: :no_way,
                    at: due_at,
                    reason: "no_way",
                    source: nil
                  }
                ]
            end

          true ->
            []
        end
      end)

    if triggers != [] and Enum.all?(statuses, fn {_nid, st} -> st.state in @settled_states end) do
      triggers
    else
      []
    end
  end

  # 计算 :no_way 叶子节点进入可执行时机的确定性时刻（不随 now 漂移，保证 :stuck 事实去重稳定）：
  # 存在未 done 的 after 前驱或尚未到达 window.from / not_before 时返回 nil。
  defp no_way_due_at(store, node_id, now_abs, memo) do
    chain = Store.lineage(store, node_id)
    after_ids = Enum.flat_map(chain, & &1.after)

    all_after_done? =
      Enum.all?(after_ids, fn pred_id ->
        Map.fetch!(memo, pred_id).state == :done
      end)

    if all_after_done? and waits_until_abs(store, chain, now_abs) == nil do
      created_abs = Store.to_game_minute(hd(chain).created_at)

      win_froms =
        for n <- chain, n.window != nil do
          {from_abs, _to_abs} = Store.window_bounds(n.window)
          from_abs
        end

      not_befores =
        for n <- chain, nb = Map.get(store.not_before_planned, n.id), nb != nil do
          Store.to_game_minute(nb)
        end

      after_done_ats =
        for pred_id <- after_ids, pred_at = Map.fetch!(memo, pred_id).at, pred_at != nil do
          Store.to_game_minute(pred_at)
        end

      [created_abs | win_froms ++ not_befores ++ after_done_ats]
      |> Enum.max()
      |> Store.from_game_minute()
    else
      nil
    end
  end

  defp trigger_status?(%{state: :upstream_failed, detail: %{source: src}}, memo) do
    Map.fetch!(memo, src).state in @trigger_states
  end

  defp trigger_status?(%{state: state}, _memo), do: state in @trigger_states

  defp trigger_reason(%{state: :failed, detail: %{cause: :cannot_start, reason: r}}), do: r

  defp trigger_reason(%{state: :failed, detail: %{cause: :last_run, reason: r}}),
    do: r || "last_run"

  defp trigger_reason(_), do: nil

  defp reported_stuck_keys(store) do
    Enum.reduce(store.facts, %{}, fn fact, acc ->
      if fact.kind == :stuck and is_binary(fact.data["root"]) do
        root = fact.data["root"]
        ends = fact.data["ends"] || fact.data["triggers"] || []

        keys =
          Enum.reduce(ends, Map.get(acc, root, MapSet.new()), fn item, set ->
            case parse_fact_trigger_key(item) do
              nil -> set
              key -> MapSet.put(set, key)
            end
          end)

        Map.put(acc, root, keys)
      else
        acc
      end
    end)
  end

  defp trigger_key(%{id: id, state: state, at: at}) do
    {id, Atom.to_string(state), Store.to_game_minute(at)}
  end

  defp parse_fact_trigger_key(%{
         "id" => id,
         "state" => state,
         "at" => %{"day" => d, "minute" => m}
       })
       when is_binary(id) and is_binary(state) and is_integer(d) and is_integer(m) do
    {id, state, d * 1440 + m}
  end

  defp parse_fact_trigger_key(_), do: nil

  # ---------------------------------------------------------------- P1 #1 转空边界下一日程派生

  defp earliest_waits_for_time(store, open_statuses, now_abs) do
    candidates =
      for {id, %{state: :waits_for_time, detail: %{until: until}}} <- open_statuses,
          node = Map.get(store.tree, id),
          node != nil,
          until_abs = Store.to_game_minute(until),
          until_abs > now_abs do
        {until_abs, node.order, id, node, until}
      end

    case candidates do
      [] ->
        nil

      list ->
        {until_abs, _order, id, node, until} =
          Enum.min_by(list, fn {until_abs, order, id, _node, _until} -> {until_abs, order, id} end)

        %{
          node_id: id,
          what: node.what,
          until: until,
          gap_minutes: until_abs - now_abs
        }
    end
  end

  # ---------------------------------------------------------------- P1-7 定时器计算

  defp do_next_timer(store, now_abs, memo) do
    candidates =
      store.tree
      |> Map.values()
      |> Enum.flat_map(fn node ->
        closed? = Store.closed_by(store, node.id) != nil
        terminal? = Map.fetch!(memo, node.id).state in @terminal_states

        if closed? or terminal? do
          []
        else
          nb_timers =
            case Map.get(store.not_before_planned, node.id) do
              nil ->
                []

              nb ->
                nb_abs = Store.to_game_minute(nb)
                if nb_abs > now_abs, do: [{nb_abs, :not_before, node.order, node.id}], else: []
            end

          win_timers =
            case node.window do
              nil ->
                []

              w ->
                {from_abs, to_abs} = Store.window_bounds(w)

                from_t =
                  if from_abs > now_abs,
                    do: [{from_abs, :window_from, node.order, node.id}],
                    else: []

                # P1-7 核心修复：始终发出 window.to 到期定时器，防止日程过期被晚于窗终的子目标 not_before 饿死。
                to_t =
                  if to_abs > now_abs,
                    do: [{to_abs, :window_to, node.order, node.id}],
                    else: []

                from_t ++ to_t
            end

          nb_timers ++ win_timers
        end
      end)

    case candidates do
      [] ->
        nil

      list ->
        {abs_min, kind, _order, node_id} =
          Enum.min_by(list, fn {abs_min, kind, order, nid} ->
            {abs_min, Map.fetch!(@timer_kind_rank, kind), order, nid}
          end)

        %{day: d, minute: m} = Store.from_game_minute(abs_min)
        %{day: d, minute: m, kind: kind, node_id: node_id}
    end
  end

  # ---------------------------------------------------------------- 队列排序与头部选择

  defp ordered_ready_items(store, memo, index) do
    started_roots = index.started_roots
    children_by_parent = index.children_by_parent

    roots =
      store.tree
      |> Map.values()
      |> Enum.filter(fn n -> n.parent == nil and Map.has_key?(store.tier, n.id) end)
      |> Enum.sort_by(fn root ->
        tier = Map.fetch!(store.tier, root.id)
        started_rank = if MapSet.member?(started_roots, root.id), do: 0, else: 1

        {-tier, started_rank, window_end_sort_key(root), Store.to_game_minute(root.created_at),
         root.order}
      end)

    Enum.flat_map(roots, fn root ->
      dfs_ready(
        store,
        root,
        root.id,
        Map.fetch!(store.tier, root.id),
        children_by_parent,
        memo,
        index
      )
    end)
  end

  defp dfs_ready(store, node, root_id, root_tier, children_by_parent, memo, index) do
    status = Map.fetch!(memo, node.id)

    self_entries =
      if status.state in @queued_states do
        [
          %{
            id: node.id,
            kind: node.kind,
            parent: node.parent,
            root: root_id,
            tier: root_tier,
            state: status.state,
            frame_id: Map.get(index.live_by_node, node.id),
            created_at: node.created_at,
            order: node.order
          }
        ]
      else
        []
      end

    sorted_children =
      children_by_parent
      |> Map.get(node.id, [])
      |> Enum.sort_by(fn c ->
        {window_end_sort_key(c), Store.to_game_minute(c.created_at), c.order}
      end)

    child_entries =
      Enum.flat_map(sorted_children, fn child ->
        dfs_ready(store, child, root_id, root_tier, children_by_parent, memo, index)
      end)

    self_entries ++ child_entries
  end

  defp window_end_sort_key(%{window: nil}), do: {1, 0}

  defp window_end_sort_key(%{window: w}) do
    {_from_abs, to_abs} = Store.window_bounds(w)
    {0, to_abs}
  end

  defp compute_head(store, unjudged, ready_items, active) do
    cond do
      unjudged != [] ->
        {:fact, hd(unjudged)}

      store.awaiting_thought != nil and store.awaiting_thought.root == nil ->
        nil

      ready_items == [] ->
        nil

      active == nil ->
        {:item, hd(ready_items)}

      true ->
        first = hd(ready_items)
        running_tier = Store.tier_of(store, active.node)

        if is_integer(running_tier) and first.tier > running_tier do
          {:item, first}
        else
          nil
        end
    end
  end

  # ---------------------------------------------------------------- 单次线性索引构建（O(N·D + F + B)）

  defp build_index(%Store{} = store) do
    {children_by_parent_unsorted, nodes_by_root_unsorted} =
      Enum.reduce(store.tree, {%{}, %{}}, fn {nid, node}, {by_parent, by_root} ->
        by_parent =
          case node.parent do
            nil -> by_parent
            p -> Map.update(by_parent, p, [node], &[node | &1])
          end

        root_id = Store.root_of(store, nid)
        by_root = Map.update(by_root, root_id, [node], &[node | &1])
        {by_parent, by_root}
      end)

    children_by_parent =
      Map.new(children_by_parent_unsorted, fn {p, list} ->
        {p, Enum.sort_by(list, & &1.order)}
      end)

    children_ids_by_parent =
      Map.new(children_by_parent, fn {p, list} ->
        {p, Enum.map(list, & &1.id)}
      end)

    nodes_by_root =
      Map.new(nodes_by_root_unsorted, fn {r, list} ->
        {r, Enum.sort_by(list, & &1.order)}
      end)

    cannot_start_by_node =
      Enum.reduce(store.facts, %{}, fn fact, acc ->
        if fact.kind == :cannot_start do
          nid = fact.data["node_id"]
          if is_binary(nid), do: Map.put_new(acc, nid, fact), else: acc
        else
          acc
        end
      end)

    active = Store.active_frame(store)

    active_lineage_ids =
      case active do
        %{node: active_nid} ->
          store |> Store.lineage(active_nid) |> MapSet.new(& &1.id)

        nil ->
          MapSet.new()
      end

    {thinking_by_root, live_by_node, started_roots} =
      Enum.reduce(store.frame_binding, {%{}, %{}, MapSet.new()}, fn {fid, f},
                                                                    {think, live, started} ->
        st = Store.frame_state(store, fid)

        think =
          if st == :suspended_for_thinking do
            Map.put_new(think, Store.root_of(store, f.node), fid)
          else
            think
          end

        live =
          if st in [:binding, :suspended_for_thinking, :running, :suspended] do
            Map.update(live, f.node, fid, &min(&1, fid))
          else
            live
          end

        started =
          if st in [:binding, :suspended] do
            MapSet.put(started, Store.root_of(store, f.node))
          else
            started
          end

        {think, live, started}
      end)

    %{
      children_by_parent: children_by_parent,
      children_ids_by_parent: children_ids_by_parent,
      nodes_by_root: nodes_by_root,
      cannot_start_by_node: cannot_start_by_node,
      active: active,
      active_lineage_ids: active_lineage_ids,
      thinking_by_root: thinking_by_root,
      live_by_node: live_by_node,
      started_roots: started_roots
    }
  end

  defp subtree_max_run_abs(store, node_id, index, acc_max) do
    acc_max =
      case Map.get(store.last_run, node_id) do
        %{at: at} -> max(acc_max, Store.to_game_minute(at))
        _ -> acc_max
      end

    Enum.reduce(Map.get(index.children_ids_by_parent, node_id, []), acc_max, fn cid, cur ->
      subtree_max_run_abs(store, cid, index, cur)
    end)
  end
end
