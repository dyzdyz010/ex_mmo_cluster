defmodule NpcServer.MindCore.Decide do
  @moduledoc """
  四层心智（MindCore）L2 纯函数决策状态机（P-5 / P0-1 / P1-6 / P2-1 / P2-2 / F-4 / F-8）。

  本模块不执行任何 IO、不启线程、不持有进程状态：每次跃迁接收不可变 `%Store{}` 与此刻游戏时间 `now`，
  返回 `{new_store, actions}`，由外层 OTP 协调器分发 `actions`：
  1. 未判事实优先（`:said` 与 `:stuck` 恒为 `judged: true`，永不问 Jev，修 P2-2）；
     紧急事实（`:heard` / `:hit` / `:projectile_hit` / `:body_changed`）在 `awaiting_thought` 活跃期间判
     `:stop_and_think` 时，先发 `{:cancel_outer, kind}` 再 `{:go_idle, active_fid}` 与新 `:request_outer`（修漏洞 1）；
  2. 未评档意图根请求评档；
  3. 卡住根（F-8）提交去重 `:stuck` 事实并请求表思考（`root != nil`，不阻塞其余根，守 F-4）；
  4. 高档位就绪项步界抢占、一次性 `:command` 零 Jev 启动、`sleep_until` 触发里思考、帧逐槽绑定与
     `Store.consume_slot_answer/3` 原子消费（修 P0-1：B-7 永不撤回预绑定或 `fill_slot` 回答的区域槽）；
  5. 计划表真为空时（`QueueView.compute/2` 的 `plan_empty?`，修 P2-1）请求表思考；
  6. `apply_outer_finished/3` 无论成功或出错必清 `awaiting_thought` 并恢复/作废挂起帧（修 F-2 #4 防死锁）。
  """

  alias NpcServer.MindCore.{Candidates, Formats, G0, QueueView, Store}

  @urgent_fact_kinds [:heard, :hit, :projectile_hit, :body_changed]
  @terminal_states [:done, :closed, :failed, :upstream_failed, :expired]

  @type action ::
          {:ask_jev, :fact_stop, map()}
          | {:ask_jev, :slot, String.t(), map(), Candidates.listing()}
          | {:ask_jev, :idle_gap, map()}
          | {:request_tier, String.t()}
          | {:request_outer,
             :stop_and_think | :stuck | :slot_open | :plan_empty | :review | :idle_gap, map()}
          | {:answer_while_working, pos_integer()}
          | {:cancel_outer, atom()}
          | {:request_inner, :sleep | :daydream}
          | {:go_idle, String.t()}
          | {:suspend_frame, String.t()}
          | {:start_frame, String.t()}
          | {:invalid_slot_choice, String.t(), String.t(), String.t()}

  @doc """
  按固定 5 级优先级推进一次 L2 决策状态机，返回 `{new_store, actions}`。

  `ctx` 可选键：`profile`、`observe`、`running_frame_id`、`at_step_boundary?`（默认 `true`）、
  `candidates_fn`（默认 `&Candidates.list/2`）及透传给 `Candidates` 的目录/感知快照字段。
  """
  @spec step(Store.t(), map(), map()) :: {Store.t(), [action()]}
  def step(%Store{} = store, now, ctx \\ %{}) when is_map(ctx) do
    norm_now = Store.normalize_time(now)
    qv = QueueView.compute(store, norm_now)
    outer_blocked? = Map.get(ctx, :outer_blocked?, false)
    stuck_suppressed_fn = Map.get(ctx, :stuck_suppressed_fn)

    eligible_stuck =
      if is_function(stuck_suppressed_fn, 1),
        do: Enum.reject(qv.stuck_roots, stuck_suppressed_fn),
        else: qv.stuck_roots

    # 若存在未关的卡住根且全部被“无新外部事实的同一阻碍键”门禁抑制，不得滑落到优先级 5 触发冗余 :plan_empty 或 :idle_gap；
    # 仍允许优先级 4 执行其它就绪计划项（如对话、挖掘、传送）或自然回顾。
    step_ctx =
      if qv.stuck_roots != [] and eligible_stuck == [] do
        ctx
        |> Map.put(:plan_empty_suppressed?, true)
        |> Map.put(:idle_gap_suppressed?, true)
      else
        ctx
      end

    cond do
      # 优先级 1：未判事实（:said / :stuck 恒 judged: true，已自动跳过）
      qv.unjudged_facts != [] ->
        {store, [{:ask_jev, :fact_stop, hd(qv.unjudged_facts)}]}

      # 优先级 2：未评档根
      (unrated = first_unrated_root(store, qv)) != nil ->
        {store, [{:request_tier, unrated}]}

      # 优先级 3：F-8 卡住根（仅在未占用 awaiting_thought、未退避且阻碍键未被抑制时发起，root != nil 不阻塞他根）
      eligible_stuck != [] and store.awaiting_thought == nil and not outer_blocked? ->
        handle_stuck_root(store, hd(eligible_stuck), norm_now)

      # 优先级 4：抢占与就绪计划项（受全局 awaiting_thought 门禁保护）
      not global_thinking?(store) ->
        step_ready_or_binding(store, qv, norm_now, step_ctx)

      # 全局思考期中，无未判事实/未评档根时保持静默等待
      true ->
        {store, []}
    end
  end

  @doc """
  应用 Jev 对未判事实 `fact_id` 的判停结论（`:carry_on`、`:answer_while_working` 或 `:stop_and_think`）。

  - `:carry_on`：推进决策游标，不打断当前执行，不发言；
  - `:answer_while_working`（边干边聊）：推进决策游标、**不中断当前运行帧**、**不占 `awaiting_thought`**，
    仅发出 `{:answer_while_working, fact_id}` 由独立对话 worker 并发应答；
  - `:stop_and_think`：命中紧急事实（`:heard` / `:hit` / `:projectile_hit` / `:body_changed`）且已有在途
    `awaiting_thought` 时，先发出 `{:cancel_outer, fact.kind}`，再发 `{:go_idle, active_fid}`（若有运行帧），
    最后发新的 `{:request_outer, :stop_and_think, %{fact_id: fact_id, urgent: true}}`（修漏洞 1）。
  """
  @spec apply_fact_judgment(
          Store.t(),
          pos_integer(),
          :carry_on | :answer_while_working | :stop_and_think,
          map()
        ) :: {Store.t(), [action()]}
  def apply_fact_judgment(%Store{} = store, fact_id, :carry_on, _now) when is_integer(fact_id) do
    store1 = Store.commit!(store, :decide, :advance_decide_cursor, %{to: fact_id})
    {store1, []}
  end

  def apply_fact_judgment(%Store{} = store, fact_id, :answer_while_working, _now)
      when is_integer(fact_id) do
    store1 = Store.commit!(store, :decide, :advance_decide_cursor, %{to: fact_id})

    actions =
      if Enum.any?(store1.facts, &(&1.id == fact_id)),
        do: [{:answer_while_working, fact_id}],
        else: []

    {store1, actions}
  end

  def apply_fact_judgment(%Store{} = store, fact_id, :stop_and_think, now)
      when is_integer(fact_id) do
    norm_now = Store.normalize_time(now)
    fact = Enum.find(store.facts, &(&1.id == fact_id))
    was_awaiting? = store.awaiting_thought != nil
    urgent? = fact != nil and fact.kind in @urgent_fact_kinds

    store1 = Store.commit!(store, :decide, :advance_decide_cursor, %{to: fact_id})

    cancel_actions =
      if was_awaiting? and urgent?, do: [{:cancel_outer, fact.kind}], else: []

    idle_actions =
      case Store.active_frame(store1) do
        %{id: fid} -> [{:go_idle, fid}]
        nil -> []
      end

    store2 =
      Store.commit!(store1, :decide, :set_awaiting_thought, %{
        reason: :stop_and_think,
        root: nil,
        frame_id: nil,
        requested_at: norm_now
      })

    request = {:request_outer, :stop_and_think, %{fact_id: fact_id, urgent: urgent?}}
    {store2, cancel_actions ++ idle_actions ++ [request]}
  end

  @doc """
  应用 Jev 对白天空档（转空边界，P1 #1）的二选一结论（`:wait` 或 `:use_the_time`）。

  - `:wait`：静等下一条未来日程，不写噪音事实、不请表思考；
  - `:use_the_time`：置 `awaiting_thought.reason = :idle_gap` 并发出 `{:request_outer, :idle_gap, gap}`。
  """
  @spec apply_idle_gap_judgment(Store.t(), :wait | :use_the_time, map(), map()) ::
          {Store.t(), [action()]}
  def apply_idle_gap_judgment(%Store{} = store, :wait, _gap, _now), do: {store, []}

  def apply_idle_gap_judgment(%Store{} = store, :use_the_time, gap, now) when is_map(gap) do
    norm_now = Store.normalize_time(now)

    store1 =
      Store.commit!(store, :decide, :set_awaiting_thought, %{
        reason: :idle_gap,
        root: nil,
        frame_id: nil,
        requested_at: norm_now
      })

    {store1, [{:request_outer, :idle_gap, gap}]}
  end

  @doc """
  应用 Jev 对槽位候选的选择（`"vK"` 或 `"none_fits"`）。

  修 P0-1：当 `choice == "none_fits"` 时，仅在 `spec.region_from` 存在、未在 `node.bindings` 预绑定、
  且未记入 `frame.answered_slots` 时才触发 B-7 `:retry_region`；否则直接进入 `slot_open`
  （若本槽已问过表思考，则作废帧并记录 `:cannot_start` `:slot_unfilled`）。
  """
  @spec apply_slot_choice(
          Store.t(),
          String.t(),
          map(),
          String.t(),
          Candidates.listing(),
          map()
        ) :: {Store.t(), [action()]}
  def apply_slot_choice(%Store{} = store, fid, spec, choice, listing, now)
      when is_binary(fid) and is_map(spec) and is_binary(choice) and is_map(listing) do
    norm_now = Store.normalize_time(now)
    frame = Map.fetch!(store.frame_binding, fid)
    node = Map.fetch!(store.tree, frame.node)

    case choice do
      "none_fits" ->
        handle_none_fits(store, frame, node, spec, listing, norm_now)

      key ->
        case Enum.find(Map.get(listing, :listed, []), &(&1.key == key)) do
          nil ->
            {store, [{:invalid_slot_choice, fid, spec.slot, key}]}

          cand ->
            store1 =
              Store.commit!(store, :decide, :bind_slot, %{
                frame_id: fid,
                slot: spec.slot,
                value: cand.args
              })

            updated = Map.fetch!(store1.frame_binding, fid)

            if all_slots_bound?(updated) and Store.active_frame(store1) == nil do
              {store1, start_frame_actions(store1, updated)}
            else
              {store1, []}
            end
        end
    end
  end

  @doc "同 `apply_slot_choice/6`，当无需候选列表（如空列举 `\"none_fits\"`）时的 5 参便捷入口。"
  @spec apply_slot_choice(Store.t(), String.t(), map(), String.t(), map()) ::
          {Store.t(), [action()]}
  def apply_slot_choice(%Store{} = store, fid, spec, choice, %{day: _} = now) do
    empty_listing = %{listed: [], total: 0, note: nil, none_because: nil}
    apply_slot_choice(store, fid, spec, choice, empty_listing, now)
  end

  @doc """
  表思考结束回调（无论 `:ok` 还是 `{:error, reason}` 均必清 `awaiting_thought`，修 F-2 #4 永不死锁）。

  同时扫描所有 `:suspended_for_thinking` 帧：所属节点已关闭或进入终态则作废帧（`:void_frame`），
  否则恢复为 `:binding`（`:resume_frame_binding`）。
  """
  @spec apply_outer_finished(Store.t(), term(), map()) :: {Store.t(), [action()]}
  def apply_outer_finished(%Store{} = store, _result, now) do
    norm_now = Store.normalize_time(now)
    store1 = Store.commit!(store, :decide, :clear_awaiting_thought, %{})

    store2 =
      store1.frame_binding
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce(store1, fn fid, acc ->
        if Store.frame_state(acc, fid) == :suspended_for_thinking do
          frame = Map.fetch!(acc.frame_binding, fid)
          st = QueueView.item_status(acc, frame.node, norm_now)

          if Store.closed_by(acc, frame.node) != nil or st.state in @terminal_states do
            Store.commit!(acc, :decide, :void_frame, %{frame_id: fid})
          else
            Store.commit!(acc, :decide, :resume_frame_binding, %{frame_id: fid})
          end
        else
          acc
        end
      end)

    {store2, []}
  end

  @doc "判定计划表此刻是否真为空（直接委托 `QueueView.compute/2` 的 `plan_empty?`，修 P2-1）。"
  @spec still_empty?(Store.t(), map()) :: boolean()
  def still_empty?(%Store{} = store, now), do: QueueView.compute(store, now).plan_empty?

  @doc """
  推进指定 `:binding` 帧的下一个未绑槽位。

  优先调用 `Store.consume_slot_answer/3` 原子消费表思考补槽答案（含 B-7 目标槽直填旁路）；
  若无补槽答案则调用 `candidates_fn` 列举候选。
  """
  @spec advance_slot(Store.t(), String.t(), map(), map()) :: {Store.t(), [action()]}
  def advance_slot(%Store{} = store, fid, now, ctx \\ %{}) do
    norm_now = Store.normalize_time(now)
    profile = Map.get(ctx, :profile, %{})
    frame = Map.fetch!(store.frame_binding, fid)
    node = Map.fetch!(store.tree, frame.node)

    case check_frame_way_valid(store, frame, profile) do
      {:error, reason_kind} ->
        store1 = Store.commit!(store, :decide, :void_frame, %{frame_id: fid})
        store2 = commit_cannot_start(store1, node.id, reason_kind, norm_now)
        {store2, []}

      :ok ->
        slots = Formats.way_slots(store, frame.way, profile)

        case Enum.find(slots, fn s -> not Map.has_key?(frame.bound, s.slot) end) do
          nil ->
            {store, start_frame_actions(store, frame)}

          spec ->
            advance_unbound_slot(store, frame, node, spec, norm_now, ctx)
        end
    end
  end

  # ---------------------------------------------------------------- 内部：优先级推进

  defp global_thinking?(%Store{awaiting_thought: %{root: nil}}), do: true
  defp global_thinking?(_), do: false

  defp first_unrated_root(store, qv) do
    store.tree
    |> Map.values()
    |> Enum.filter(fn n ->
      n.parent == nil and Store.closed_by(store, n.id) == nil and
        not Map.has_key?(store.tier, n.id)
    end)
    |> Enum.sort_by(& &1.order)
    |> Enum.find_value(fn root ->
      st = Map.get(qv.statuses, root.id)
      if st != nil and st.state not in (@terminal_states ++ [:no_way]), do: root.id
    end)
  end

  defp handle_stuck_root(store, %{root: root_id, triggers: triggers}, norm_now) do
    ends =
      Enum.map(triggers, fn t ->
        %{
          "id" => t.id,
          "state" => Atom.to_string(t.state),
          "at" => %{"day" => t.at.day, "minute" => t.at.minute},
          "reason" => t.reason,
          "source" => t.source
        }
      end)

    store1 =
      Store.commit!(store, :decide, :append_fact, %{
        kind: :stuck,
        text: "Plan root #{root_id} is stuck (#{length(triggers)} trigger(s)).",
        at: norm_now,
        data: %{"root" => root_id, "ends" => ends}
      })

    store2 =
      Store.commit!(store1, :decide, :set_awaiting_thought, %{
        reason: :stuck,
        root: root_id,
        frame_id: nil,
        requested_at: norm_now
      })

    {store2, [{:request_outer, :stuck, %{root: root_id, triggers: triggers}}]}
  end

  defp step_ready_or_binding(store, qv, norm_now, ctx) do
    case find_binding_frame(store) do
      nil ->
        step_ready_or_empty(store, qv, norm_now, ctx)

      fid ->
        frame = Map.fetch!(store.frame_binding, fid)
        st = QueueView.item_status(store, frame.node, norm_now)

        if Store.closed_by(store, frame.node) != nil or st.state in @terminal_states do
          store1 = Store.commit!(store, :decide, :void_frame, %{frame_id: fid})
          step(store1, norm_now, ctx)
        else
          running_fid = running_frame_id(store, ctx)

          cond do
            running_fid == nil ->
              advance_slot(store, fid, norm_now, ctx)

            can_preempt_running?(store, running_fid, frame.node, ctx) ->
              {store1, next_actions} = advance_slot(store, fid, norm_now, ctx)

              if Enum.any?(next_actions, &match?({:start_frame, _}, &1)) do
                {store1, [{:suspend_frame, running_fid} | next_actions]}
              else
                {store1, next_actions}
              end

            true ->
              # 单执行槽正被同档/高档运行帧占用（或未在步界）：严禁绕过单槽互斥裸发 :start_frame，
              # 保留此 :binding 帧待槽空再启，同时仍允许检查是否有更严格高档的就绪项需要抢占。
              maybe_preempt(
                store,
                qv,
                running_fid,
                Map.get(ctx, :at_step_boundary?, true),
                norm_now,
                ctx
              )
          end
        end
    end
  end

  defp step_ready_or_empty(store, qv, norm_now, ctx) do
    running_fid = running_frame_id(store, ctx)

    at_boundary? = Map.get(ctx, :at_step_boundary?, true)
    outer_blocked? = Map.get(ctx, :outer_blocked?, false)

    urgent_review =
      if running_fid == nil and not outer_blocked?,
        do: pending_wakeup_or_rollover_review(store, norm_now),
        else: nil

    cond do
      running_fid != nil ->
        maybe_preempt(store, qv, running_fid, at_boundary?, norm_now, ctx)

      # P0-2 自然回顾（① 醒来 woke_up、② 不眠日界兜底 day_rollover）：直达表思考，不经 Jev、不增新栏、不增新定时器
      urgent_review != nil ->
        trigger_review(store, urgent_review, norm_now)

      qv.ready_items != [] ->
        start_or_resume_item(store, hd(qv.ready_items), norm_now, ctx)

      # P0-2 自然回顾（③ 冷启动首次 1 次）：空树或仅含未来日程且从未回顾过时发起
      not outer_blocked? and not has_any_review?(store) ->
        trigger_review(store, %{cause: :cold_start, day: norm_now.day}, norm_now)

      # P1 #1 白天空档转空边界：最近一次回顾后已有非睡眠帧执行完毕、此刻无就绪项且仅剩未来 waits_for_time 日程，
      # 由 Jev 判 wait / use_the_time（无时长阈值、无新时钟）。
      qv.idle_gap_next != nil and has_non_sleep_run_since_review?(store) and
        not outer_blocked? and not Map.get(ctx, :idle_gap_suppressed?, false) ->
        {store, [{:ask_jev, :idle_gap, qv.idle_gap_next}]}

      # 优先级 5：计划表空（M-3f D-4；退避期或主动停笔抑制期不重复触发，防无界空转）
      qv.plan_empty? and not outer_blocked? and
          not Map.get(ctx, :plan_empty_suppressed?, false) ->
        store1 =
          Store.commit!(store, :decide, :set_awaiting_thought, %{
            reason: :stop_and_think,
            root: nil,
            frame_id: nil,
            requested_at: norm_now
          })

        {store1, [{:request_outer, :plan_empty, %{}}]}

      true ->
        {store, []}
    end
  end

  # P0-2：完全从既有 store.facts 与当前 now.day 现算自然回顾触发，零新栏、零新定时器。
  defp pending_wakeup_or_rollover_review(store, norm_now) do
    pending_woke_up_review(store, norm_now) || pending_day_rollover_review(store, norm_now)
  end

  defp pending_woke_up_review(store, norm_now) do
    latest_woke =
      store.facts
      |> Enum.reverse()
      |> Enum.find(fn f ->
        f.kind == :woke_up and Map.get(f.data, "status", "completed") == "completed"
      end)

    case latest_woke do
      nil ->
        nil

      wf ->
        already_reviewed? =
          Enum.any?(store.facts, fn f ->
            f.kind == :review and
              (f.data["woke_up_fact_id"] == wf.id or f.id > wf.id)
          end)

        if already_reviewed?,
          do: nil,
          else: %{cause: :woke_up, woke_up_fact_id: wf.id, day: norm_now.day}
    end
  end

  defp pending_day_rollover_review(store, norm_now) do
    today = norm_now.day
    prev_day = today - 1

    reviewed_today? =
      Enum.any?(store.facts, fn f ->
        f.kind == :review and (f.at.day == today or f.data["day"] == today)
      end)

    woke_today? =
      Enum.any?(store.facts, fn f ->
        f.kind == :woke_up and f.at.day == today
      end)

    # 仅按前一日实际入睡（:fell_asleep）判定前夜是否睡过；前一日清晨的 :woke_up 结束的是更早一夜的睡眠，
    # 不得用来抑制今日的 day_rollover（2026-12-04 48h 体检暴露的 Day 2->Day 3 漏触缺陷）。
    slept_prev_day? =
      Enum.any?(store.facts, fn f ->
        f.kind == :fell_asleep and f.at.day == prev_day
      end)

    if not reviewed_today? and not woke_today? and not slept_prev_day? and
         has_activity_before_day?(store, today) do
      %{cause: :day_rollover, day: today, prev_day: prev_day}
    else
      nil
    end
  end

  defp has_activity_before_day?(store, day) do
    Enum.any?(store.facts, &(&1.at.day < day)) or
      Enum.any?(store.tree, fn {_id, n} -> n.created_at.day < day end) or
      Enum.any?(store.diary, &(&1.at.day < day))
  end

  defp has_any_review?(store) do
    Enum.any?(store.facts, &(&1.kind == :review))
  end

  # P1 #1：仅在最近一次自然回顾之后确实有非睡眠帧运行结束时，才构成“帧做完转空”边界；
  # 刚完成 cold_start / woke_up / day_rollover 回顾而尚未开跑任何新帧时，不紧接着二次触发空档判停。
  defp has_non_sleep_run_since_review?(%Store{last_run: last_run}) when map_size(last_run) == 0,
    do: false

  defp has_non_sleep_run_since_review?(%Store{} = store) do
    latest_review_abs =
      store.facts
      |> Enum.filter(&(&1.kind == :review))
      |> Enum.map(&Store.to_game_minute(&1.at))
      |> Enum.max(fn -> -1 end)

    Enum.any?(store.last_run, fn {nid, run} ->
      node = Map.get(store.tree, nid)
      sleep_node? = node != nil and match?(%{sleep_until: _}, node.how)
      not sleep_node? and Store.to_game_minute(run.at) >= latest_review_abs
    end)
  end

  defp trigger_review(store, meta, norm_now) do
    cause_str = Atom.to_string(meta.cause)

    data =
      %{"cause" => cause_str, "day" => meta.day}
      |> then(fn d ->
        case Map.get(meta, :woke_up_fact_id) do
          id when is_integer(id) -> Map.put(d, "woke_up_fact_id", id)
          _ -> d
        end
      end)
      |> then(fn d ->
        case Map.get(meta, :prev_day) do
          p when is_integer(p) -> Map.put(d, "prev_day", p)
          _ -> d
        end
      end)

    text =
      case meta.cause do
        :woke_up ->
          "Woke up; reviewing duties, ongoing concerns, and plans for Day #{meta.day}."

        :day_rollover ->
          "New day (Day #{meta.day}) without sleeping on Day #{meta.prev_day}; reviewing plans."

        :cold_start ->
          "Starting fresh on Day #{meta.day}; reviewing duties, concerns, and plans."
      end

    store1 =
      Store.commit!(store, :decide, :append_fact, %{
        kind: :review,
        text: text,
        at: norm_now,
        judged: true,
        data: data
      })

    store2 =
      Store.commit!(store1, :decide, :set_awaiting_thought, %{
        reason: :review,
        root: nil,
        frame_id: nil,
        requested_at: norm_now
      })

    {store2, [{:request_outer, :review, meta}]}
  end

  defp maybe_preempt(store, qv, running_fid, true, norm_now, ctx) do
    case {Map.get(store.frame_binding, running_fid), qv.ready_items} do
      {%{node: running_node}, [top | _]} ->
        running_tier = Store.tier_of(store, running_node)

        if is_integer(running_tier) and top.tier > running_tier do
          {store1, next_actions} = start_or_resume_item(store, top, norm_now, ctx)
          {store1, [{:suspend_frame, running_fid} | next_actions]}
        else
          {store, []}
        end

      _ ->
        {store, []}
    end
  end

  defp maybe_preempt(store, _qv, _running_fid, false, _norm_now, _ctx), do: {store, []}

  defp start_or_resume_item(store, %{state: :suspended, frame_id: fid}, _norm_now, _ctx)
       when is_binary(fid) do
    {store, [{:start_frame, fid}]}
  end

  defp start_or_resume_item(store, %{id: node_id}, norm_now, ctx) do
    open_node_frame(store, node_id, norm_now, ctx)
  end

  # ---------------------------------------------------------------- 内部：开帧与逐槽推进

  # 显式短发呆（daydream_or_rest）启动时，仅当存在尚未经里思考消化的真实新事实（f.id > inner_cursor，
  # 排除发呆自身正常结束写出的 :outcome 事实）才伴随发出 {:request_inner, :daydream}，避免连续两次发呆空转里思考。
  defp start_frame_actions(%Store{} = store, %{id: fid, way: way}) do
    if way == G0.daydream_way_name() and has_unreflected_facts?(store) do
      [{:start_frame, fid}, {:request_inner, :daydream}]
    else
      [{:start_frame, fid}]
    end
  end

  defp has_unreflected_facts?(%Store{facts: facts, inner_cursor: cur}) do
    daydream = G0.daydream_way_name()

    Enum.any?(facts, fn f ->
      f.id > cur and
        not (f.kind == :outcome and get_in(f.data || %{}, ["way"]) == daydream and
               get_in(f.data || %{}, ["status"]) == "completed")
    end)
  end

  defp open_node_frame(store, node_id, norm_now, ctx) do
    node = Map.fetch!(store.tree, node_id)
    profile = Map.get(ctx, :profile, %{})

    cond do
      node.kind == :command ->
        fid = Store.next_id(store, :frame)

        store1 =
          Store.commit!(store, :decide, :open_frame, %{
            id: fid,
            node: node_id,
            way: "one_time_command",
            way_version: 0,
            params: [],
            bound: %{},
            started_at: norm_now
          })

        {store1, [{:start_frame, fid}]}

      match?(%{sleep_until: _}, node.how) ->
        fid = Store.next_id(store, :frame)
        t = node.how.sleep_until

        store1 =
          Store.commit!(store, :decide, :open_frame, %{
            id: fid,
            node: node_id,
            way: "sleep_until",
            way_version: 0,
            params: [],
            bound: %{"sleep_until" => %{"day" => t.day, "minute" => t.minute}},
            started_at: norm_now
          })

        {store1, [{:start_frame, fid}, {:request_inner, :sleep}]}

      match?(%{way: _}, node.how) ->
        open_way_frame(store, node, node.how.way, norm_now, profile, ctx)

      true ->
        store1 = commit_cannot_start(store, node_id, "no_way", norm_now)
        {store1, []}
    end
  end

  defp open_way_frame(store, node, way_name, norm_now, profile, ctx) do
    case resolve_way_version(store, way_name, profile) do
      {:error, :way_gone} ->
        {commit_cannot_start(store, node.id, "way_gone", norm_now), []}

      {:ok, way_version} ->
        slots = Formats.way_slots(store, way_name, profile)
        slot_names = Enum.map(slots, & &1.slot)
        slot_set = MapSet.new(slot_names)

        if Enum.all?(Map.keys(node.bindings), &MapSet.member?(slot_set, &1)) do
          initial_bound = auto_resolve_prebound_regions(node.bindings, slots)
          fid = Store.next_id(store, :frame)

          store1 =
            Store.commit!(store, :decide, :open_frame, %{
              id: fid,
              node: node.id,
              way: way_name,
              way_version: way_version,
              params: slot_names,
              bound: initial_bound,
              started_at: norm_now
            })

          advance_slot(store1, fid, norm_now, ctx)
        else
          {commit_cannot_start(store, node.id, "binding_stale", norm_now), []}
        end
    end
  end

  # 若节点已预绑定目标槽（如 source），自动为前置合成区域槽写入 %{"region" => nil} 哨兵。
  defp auto_resolve_prebound_regions(bindings, slots) do
    Enum.reduce(slots, bindings, fn slot, acc ->
      if slot.region_from != nil and Map.has_key?(acc, slot.slot) and
           not Map.has_key?(acc, slot.region_from) do
        Map.put(acc, slot.region_from, %{"region" => nil})
      else
        acc
      end
    end)
  end

  defp advance_unbound_slot(store, frame, node, spec, norm_now, ctx) do
    fid = frame.id

    case Store.consume_slot_answer(store, fid, spec.slot) do
      {:ok, answer, store1} ->
        store2 =
          Store.commit!(store1, :decide, :bind_slot, %{
            frame_id: fid,
            slot: spec.slot,
            value: answer.value
          })

        advance_slot(store2, fid, norm_now, ctx)

      :none ->
        # B-7 直填旁路：挂起在合成区域槽时，表思考可直接填写被收窄的目标槽。
        case try_consume_narrowed_bypass(store, fid, spec) do
          {:ok, store2} ->
            advance_slot(store2, fid, norm_now, ctx)

          :none ->
            enumerate_and_decide_slot(store, frame, node, spec, norm_now, ctx)
        end
    end
  end

  defp try_consume_narrowed_bypass(store, fid, %{synthetic?: true, narrows: target} = spec)
       when is_binary(target) do
    case Store.consume_slot_answer(store, fid, target) do
      {:ok, answer, store1} ->
        store2 =
          store1
          |> Store.commit!(:decide, :bind_slot, %{
            frame_id: fid,
            slot: spec.slot,
            value: %{"region" => nil}
          })
          |> Store.commit!(:decide, :bind_slot, %{
            frame_id: fid,
            slot: target,
            value: answer.value
          })

        {:ok, store2}

      :none ->
        :none
    end
  end

  defp try_consume_narrowed_bypass(_store, _fid, _spec), do: :none

  defp enumerate_and_decide_slot(store, frame, node, spec, norm_now, ctx) do
    candidates_fn = Map.get(ctx, :candidates_fn, &Candidates.list/2)
    tried_key = spec.narrows || spec.slot

    cand_ctx =
      ctx
      |> Map.put(:store, store)
      |> Map.put(:now, norm_now)
      |> Map.put(:way, frame.way)
      |> Map.put(:bound, frame.bound)
      |> Map.put(:window, node.window)
      |> Map.put(:tried_regions, Map.get(frame.tried_regions, tried_key, []))

    listing = candidates_fn.(spec, cand_ctx)

    cond do
      listing.none_because != nil ->
        store1 = Store.commit!(store, :decide, :void_frame, %{frame_id: frame.id})
        store2 = commit_cannot_start(store1, node.id, "no_candidates", norm_now)
        {store2, []}

      spec.sem in [:open, :text] or Map.get(spec, :type) == :open ->
        open_slot_for_outer(store, frame, node, spec, listing, norm_now)

      true ->
        {store, [{:ask_jev, :slot, frame.id, spec, listing}]}
    end
  end

  # P0-1 核心防线：区域槽若在 node.bindings 预绑或已由 fill_slot 回答（answered_slots），绝不触发 B-7 回退。
  defp handle_none_fits(store, frame, node, spec, listing, norm_now) do
    region_slot = spec.region_from

    can_retry_region? =
      is_binary(region_slot) and
        not Map.has_key?(node.bindings, region_slot) and
        region_slot not in frame.answered_slots and
        match?(%{"region" => %{}}, Map.get(frame.bound, region_slot))

    if can_retry_region? do
      case Store.commit(store, :decide, :retry_region, %{
             frame_id: frame.id,
             slot: spec.slot,
             region_slot: region_slot,
             shown: length(Map.get(listing, :listed, [])),
             total: Map.get(listing, :total, 0)
           }) do
        {:ok, store1} ->
          {store1, []}

        {:error, _reason} ->
          open_slot_for_outer(store, frame, node, spec, listing, norm_now)
      end
    else
      open_slot_for_outer(store, frame, node, spec, listing, norm_now)
    end
  end

  defp open_slot_for_outer(store, frame, node, spec, listing, norm_now) do
    if spec.slot in frame.asked_slots do
      store1 = Store.commit!(store, :decide, :void_frame, %{frame_id: frame.id})
      store2 = commit_cannot_start(store1, node.id, "slot_unfilled", norm_now)
      {store2, []}
    else
      pending_slot = %{
        "slot" => spec.slot,
        "sem" => Atom.to_string(spec.sem),
        "narrowed_slot" => spec.narrows,
        "listed" =>
          Enum.map(Map.get(listing, :listed, []), fn item ->
            %{"key" => item.key, "text" => item.text, "args" => item.args}
          end),
        "total" => Map.get(listing, :total, 0),
        "note" => Map.get(listing, :note)
      }

      root_id = Store.root_of(store, node.id)

      store1 =
        Store.commit!(store, :decide, :await_thought_on_frame, %{
          frame_id: frame.id,
          slot: spec.slot,
          pending_slot: pending_slot
        })

      store2 =
        Store.commit!(store1, :decide, :set_awaiting_thought, %{
          reason: :slot_open,
          root: root_id,
          frame_id: frame.id,
          requested_at: norm_now
        })

      {store2,
       [
         {:request_outer, :slot_open, %{frame_id: frame.id, node_id: node.id, slot: spec.slot}}
       ]}
    end
  end

  # ---------------------------------------------------------------- 内部：查询与校验辅助

  defp running_frame_id(store, ctx) do
    Map.get(ctx, :running_frame_id) ||
      case Store.active_frame(store) do
        %{id: fid} -> fid
        nil -> nil
      end
  end

  defp can_preempt_running?(store, running_fid, candidate_node_id, ctx) do
    if Map.get(ctx, :at_step_boundary?, true) do
      case Map.get(store.frame_binding, running_fid) do
        %{node: running_node} ->
          running_tier = Store.tier_of(store, running_node)
          candidate_tier = Store.tier_of(store, candidate_node_id)

          is_integer(running_tier) and is_integer(candidate_tier) and
            candidate_tier > running_tier

        _ ->
          false
      end
    else
      false
    end
  end

  defp find_binding_frame(store) do
    store.frame_binding
    |> Enum.filter(fn {fid, _frame} -> Store.frame_state(store, fid) == :binding end)
    |> Enum.min_by(
      fn {fid, frame} ->
        tier = Store.tier_of(store, frame.node) || 0
        {-tier, fid}
      end,
      fn -> nil end
    )
    |> case do
      {fid, _frame} -> fid
      nil -> nil
    end
  end

  defp resolve_way_version(store, way_name, profile) do
    case Map.get(store.experiences, way_name) do
      %{retired: false, version: ver} ->
        {:ok, ver}

      %{retired: true} ->
        {:error, :way_gone}

      nil ->
        if Enum.any?(Formats.profile_atoms(profile), &(&1.name == way_name)) do
          {:ok, 0}
        else
          {:error, :way_gone}
        end
    end
  end

  defp check_frame_way_valid(store, frame, profile) do
    case resolve_way_version(store, frame.way, profile) do
      {:error, :way_gone} ->
        {:error, "way_gone"}

      {:ok, ver} ->
        if frame.way_version in [nil, ver] do
          :ok
        else
          {:error, "binding_stale"}
        end
    end
  end

  defp all_slots_bound?(frame) do
    Enum.all?(frame.params, &Map.has_key?(frame.bound, &1))
  end

  defp commit_cannot_start(store, node_id, reason_kind, norm_now) do
    Store.commit!(store, :decide, :append_fact, %{
      kind: :cannot_start,
      text: "Cannot start #{node_id}: #{reason_kind}.",
      at: norm_now,
      data: %{"node_id" => node_id, "reason_kind" => reason_kind}
    })
  end
end
