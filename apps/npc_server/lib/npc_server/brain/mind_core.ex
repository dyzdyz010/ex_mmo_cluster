defmodule NpcServer.Brain.MindCore do
  @moduledoc """
  四层心智（MindCore）OTP 决策后端（`@behaviour NpcServer.Brain`）。

  与 `NpcServer.Runtime` 协作，将纯函数核心（`Store` / `QueueView` / `Formats` / `Accept` /
  `Candidates` / `Render` / `Decide` / `Executor`）接入真实 `Body` / `Scene` / `World`：
  - **冷重启持久化**：`init/1` 优先经 `profile[:memory_store]`（或已启动的 `DataService.NpcMemory`）
    通过 `Store.from_map/1` 恢复心智状态，无旧行时回退至 `Store.new(experiences: G0.experiences())`；
    每次 `Store.version` 变化后通过 `Store.to_map/1` 落盘；
  - **持续感知（修 P0-2 与空闲失明）**：无论空闲、思考还是执行中，均持续消费 `{:observation, obs}`
    （差分附近人物写入 `:world_event` 事实）、`{:heard, msg}`（更新对话并写入 `:heard` 事实）、
    `{:hit, hit}`、`{:projectile_hit, hit}`、`{:body_changed, change}`、`{:outcome, outcome}` 与
    `:observation_lost`；
  - **异步非阻塞 worker + 漏洞 1 立即取消 + 防死锁错误回交**：`:jev` / `:outer` / `:inner` / `:tier`
    均经 `spawn_monitor` 异步执行，不阻塞 `Runtime` 20 Hz 观察循环；紧急 `{:cancel_outer, reason}`
    立刻 `Process.exit(pid, :kill)` 并摘除旧监视器；表思考出错或进程 `:DOWN` 必调用
    `Decide.apply_outer_finished/3` 清除 `awaiting_thought`，永不死锁；
  - **真实世界钟定时器**：根据 `QueueView.next_timer/2` 与 `MmoContracts.WorldTime`
    （缺省取 `WorldTime.real_ms_per_game_minute/0`，可由 `profile[:timer_scale_ms]` 缩放）排定 `Process.send_after`；
  - **结构化可观测面**：`observe/1` 暴露存储摘要、活跃帧、`awaiting_thought`、在途 worker、
    近期事实与 `plan_empty?`，同步接入 `Body.observe/1` 与 `Runtime.observe/1`。
  """

  @behaviour NpcServer.Brain

  require Logger

  alias MmoContracts.WorldTime
  alias NpcServer.{Dialogue, Jev, Perception, Persona}

  alias NpcServer.MindCore.{
    Candidates,
    Decide,
    DeepSeek,
    Executor,
    Formats,
    G0,
    Memory,
    QueueView,
    Render,
    Store,
    WorldQuery
  }

  @default_outer_retry_base_ms 2_000
  @max_outer_retry_ms 30_000
  @default_billing_retry_base_ms 30_000
  @max_billing_retry_ms 300_000
  @default_retain_batch_min 10
  @default_retain_batch_chars 1_800
  @default_retain_chars_per_episode 180
  @default_retain_debounce_ms 45_000
  @default_memory_retry_base_ms 5_000
  @max_memory_retry_ms 60_000
  @default_stuck_gate_ttl_minutes 90
  @compact_min_nodes 64
  @compact_min_facts 160
  @compact_min_diary 64
  @compact_min_frames 96
  @max_pump_steps 8
  @max_recent_hits 16
  @memory_kind "mind_core"
  @memory_key "store"

  defstruct [
    :profile,
    :store,
    :owner,
    :cid,
    :memory_store,
    loaded?: false,
    observation: nil,
    now: %{day: 1, minute: 0},
    nearby_people: nil,
    dialogue: [],
    recent_hits: [],
    executor: nil,
    suspended_executors: %{},
    active_cmd: nil,
    pending_says: %{},
    workers: %{jev: nil, outer: nil, inner: nil, tier: nil, dialogue: nil, memory: nil},
    timer_ref: nil,
    timer_token: 0,
    timer_target: nil,
    wait_timer_ref: nil,
    wait_timer_token: 0,
    outer_failures: 0,
    outer_backoff_until_ms: nil,
    outer_retry_ref: nil,
    outer_retry_token: 0,
    outer_billing_paused?: false,
    unattended_pace_until_ms: nil,
    unattended_pace_ref: nil,
    unattended_pace_token: 0,
    plan_empty_settled_sig: nil,
    idle_gap_settled_sig: nil,
    stuck_blocked_keys: MapSet.new(),
    stuck_external_watermark: nil,
    stuck_gate_expires_at: nil,
    memory_bank_ensured?: false,
    memory_failures: 0,
    memory_backoff_until_ms: nil,
    memory_retry_ref: nil,
    memory_retry_token: 0,
    memory_debounce_ref: nil,
    memory_debounce_token: 0,
    last_retain_error: nil,
    paused_observation_lost: false,
    cmd_seq: 1,
    persisted_version: -1,
    last_compacted_hour: nil
  ]

  @type t :: %__MODULE__{}

  # ---------------------------------------------------------------- Brain 回调与可观测入口

  @impl true
  @doc "初始化四层心智后端：若配置了持久化存储且已有快照则冷重启还原，否则以 G0 基线经验启动。"
  def init(profile) when is_map(profile) do
    cid = Map.get(profile, :cid)
    memory_store = resolve_memory_store(profile)
    fresh = fresh_store(profile)

    {store, loaded?, persisted_version} =
      if is_integer(cid) and memory_store != nil do
        case load_persisted_store(memory_store, cid) do
          {:ok, restored, loaded_version} -> {restored, true, loaded_version}
          :none -> {fresh, true, fresh.version}
        end
      else
        {fresh, memory_store == nil, fresh.version}
      end

    %__MODULE__{
      profile: profile,
      store: store,
      owner: self(),
      cid: cid,
      memory_store: memory_store,
      loaded?: loaded?,
      persisted_version: persisted_version
    }
  end

  @doc "返回结构化可观测快照，供 CLI、日志与 `Body.observe/1` 直接消费。"
  @spec observe(t()) :: map()
  def observe(%__MODULE__{} = state) do
    now = state.now
    qv = QueueView.compute(state.store, now)
    active = Store.active_frame(state.store)
    mem_cfg = Memory.config(state.profile, state.cid)

    %{
      cid: state.cid,
      now: now,
      store: %{
        version: state.store.version,
        nodes: map_size(state.store.tree),
        experiences: map_size(state.store.experiences),
        diary: length(state.store.diary),
        facts: length(state.store.facts),
        roles: length(Store.boot_roles(state.store)),
        concerns: length(Store.active_concerns(state.store)),
        decide_cursor: state.store.decide_cursor,
        inner_cursor: state.store.inner_cursor,
        retain_cursor: state.store.retain_cursor,
        retain_diary_cursor: state.store.retain_diary_cursor,
        last_run: state.store.last_run,
        experience_stats: state.store.experience_stats
      },
      memory: %{
        enabled: mem_cfg != nil,
        bank: mem_cfg && mem_cfg.bank,
        bank_ensured: state.memory_bank_ensured?,
        failures: state.memory_failures,
        last_retain_error: state.last_retain_error
      },
      active_frame:
        active &&
          %{
            id: active.id,
            node: active.node,
            way: active.way,
            state: active.state,
            step: active.progress && active.progress.step
          },
      awaiting_thought: state.store.awaiting_thought,
      active_workers: for({k, v} <- state.workers, v != nil, into: %{}, do: {k, v.pid}),
      recent_facts: Enum.take(state.store.facts, -10),
      plan_empty?: qv.plan_empty?,
      plan_empty_suppressed?: plan_empty_suppressed?(state),
      idle_gap_next: qv.idle_gap_next,
      idle_gap_suppressed?: idle_gap_suppressed?(state, qv),
      stuck_blocked_keys: MapSet.size(state.stuck_blocked_keys),
      stuck_roots: length(qv.stuck_roots),
      stuck_suppressed?: stuck_suppressed?(state, qv),
      paused_observation_lost: state.paused_observation_lost,
      next_timer: state.timer_target,
      outer_failures: state.outer_failures,
      outer_backoff_ms: remaining_outer_backoff_ms(state),
      unattended_pace_ms: remaining_unattended_pace_ms(state)
    }
  end

  @impl true
  @doc "受理来自 Runtime 的所有感知、对话、受击、命令终态、异步 worker 回执与定时器事件。"
  def handle_event({:observation, obs}, %__MODULE__{} = state) when is_map(obs) do
    now = extract_now(obs, state.now)
    state = maybe_lazy_load(state, obs)
    {state, _events_added} = diff_nearby_people(state, obs, now)

    state = %{
      state
      | observation: obs,
        now: now,
        paused_observation_lost: false
    }

    state =
      state
      |> maybe_tick_sleep(now)
      |> maybe_resume_unattended_pace()

    pump(state)
  end

  def handle_event(:observation_lost, %__MODULE__{} = state) do
    Logger.info("npc_mind_core_observation_lost cid=#{inspect(state.cid)}")
    {[], %{state | paused_observation_lost: true}}
  end

  def handle_event({:dialogue, heard}, %__MODULE__{} = state) when is_list(heard) do
    {[], %{state | dialogue: heard}}
  end

  def handle_event({:heard, msg}, %__MODULE__{} = state) when is_map(msg) do
    dialogue = append_dialogue_dedup(state.dialogue, msg)
    speaker_id = field(msg, :speaker_id)
    speaker_name = field(msg, :speaker_name) || "actor #{speaker_id}"
    speaker_kind = field(msg, :speaker_kind, 1)
    conversation_id = field(msg, :conversation_id, 0)
    target_id = field(msg, :target_id, 0)
    text = field(msg, :text, "")
    channel = heard_channel(field(msg, :channel))
    party? = channel == "party"

    addressing =
      cond do
        channel == "whisper" -> "whispered privately to you"
        is_integer(state.cid) and target_id == state.cid -> "addressed to you"
        is_integer(target_id) and target_id > 0 -> "addressed to actor #{target_id}, NOT to you"
        party? -> "party broadcast"
        true -> "broadcast nearby"
      end

    prefix =
      if party? do
        pname = field(msg, :party_name)
        if is_binary(pname) and pname != "", do: "[party: #{pname}] ", else: "[party] "
      else
        ""
      end

    fact_text =
      "#{prefix}#{speaker_name} (speaker_id=#{speaker_id}, #{addressing}, conversation_id=#{conversation_id}) said: \"#{text}\""

    # 防队内聊天风暴护栏：NPC 队内群发（target_id=0）只写入近期对话与事实供下次自然思考参考，
    # 置 judged: true 绝不群起唤醒；显式点名本角色（target_id == cid）或真人玩家（speaker_kind == 0）才触发即时唤醒。
    passive_party_broadcast? =
      party? and speaker_kind == 1 and (not is_integer(target_id) or target_id == 0)

    store =
      Store.commit!(state.store, :body, :append_fact, %{
        kind: :heard,
        text: fact_text,
        at: state.now,
        judged: passive_party_broadcast?,
        data: %{
          "channel" => channel,
          "speaker_id" => speaker_id,
          "speaker_name" => speaker_name,
          "speaker_kind" => speaker_kind,
          "conversation_id" => conversation_id,
          "target_id" => target_id,
          "text" => text
        }
      })

    %{state | dialogue: dialogue, store: store}
    |> persist_if_changed()
    |> pump()
  end

  def handle_event({:hit, hit}, %__MODULE__{} = state) when is_map(hit) do
    source_id = field(hit, :source_id)
    part = field(hit, :part)
    recent_hits = Enum.take([hit | state.recent_hits], @max_recent_hits)

    store =
      Store.commit!(state.store, :body, :append_fact, %{
        kind: :hit,
        text: "Hit by actor #{source_id} on part #{part}.",
        at: state.now,
        data: %{
          "source_id" => source_id,
          "part" => part,
          "life" => field(hit, :life)
        }
      })

    %{state | recent_hits: recent_hits, store: store}
    |> persist_if_changed()
    |> pump()
  end

  def handle_event({:projectile_hit, hit}, %__MODULE__{} = state) when is_map(hit) do
    source_id = field(hit, :source_id)
    q_j = field(hit, :q_j)
    recent_hits = Enum.take([hit | state.recent_hits], @max_recent_hits)

    store =
      Store.commit!(state.store, :body, :append_fact, %{
        kind: :projectile_hit,
        text: "Hit by projectile from actor #{source_id} (q_j=#{inspect(q_j)}).",
        at: state.now,
        data: %{
          "source_id" => source_id,
          "q_j" => q_j,
          "position" => field(hit, :position)
        }
      })

    %{state | recent_hits: recent_hits, store: store}
    |> persist_if_changed()
    |> pump()
  end

  def handle_event({:body_changed, change}, %__MODULE__{} = state) when is_map(change) do
    curr = field(change, :current, %{}) || %{}
    prev = field(change, :previous, %{}) || %{}

    store =
      Store.commit!(state.store, :body, :append_fact, %{
        kind: :body_changed,
        text: "Body state changed: status=#{field(curr, :status)} life=#{field(curr, :life)}.",
        at: state.now,
        data: %{"previous" => prev, "current" => curr}
      })

    %{state | store: store}
    |> persist_if_changed()
    |> pump()
  end

  def handle_event({:outcome, outcome}, %__MODULE__{} = state) when is_map(outcome) do
    case state.active_cmd do
      %{id: cmd_id, frame_id: fid} when outcome.id == cmd_id ->
        projected = project_body_outcome(outcome)
        handle_executor_outcome(%{state | active_cmd: nil}, fid, projected)

      _ ->
        case Map.pop(state.pending_says, outcome.id) do
          {nil, _} ->
            {[], state}

          {say_meta, rest_says} ->
            handle_say_outcome(%{state | pending_says: rest_says}, say_meta, outcome)
        end
    end
  end

  def handle_event({:mind_core, tag, {:say_action, payload}}, %__MODULE__{} = state) do
    case state.workers.outer do
      %{tag: ^tag} ->
        {cmd, state} = build_say_command(state, payload)
        state = track_pending_say(state, cmd, :outer)
        {[cmd], state}

      _ ->
        # 已被取消的旧表思考发来的延迟发言一律丢弃。
        {[], state}
    end
  end

  def handle_event({:mind_core, tag, {:dialogue_done, result}}, %__MODULE__{} = state) do
    case state.workers.dialogue do
      %{tag: ^tag, ref: ref, fact: fact} ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :dialogue, nil)

        case normalize_dialogue_result(result, fact) do
          {:ok, payload} ->
            {cmd, state} = build_say_command(state, payload)
            state = track_pending_say(state, cmd, :dialogue)
            {[cmd], state}

          :silent ->
            {[], state}

          {:error, reason} ->
            Logger.warning(
              "npc_mind_core_dialogue_failed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
            )

            {[], state}
        end

      _ ->
        {[], state}
    end
  end

  def handle_event({:mind_core, tag, {:jev, :fact_stop, fact_id, verdict}}, %__MODULE__{} = state) do
    case state.workers.jev do
      %{tag: ^tag, ref: ref} ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :jev, nil)
        decision = normalize_fact_verdict(verdict)
        {store1, actions} = Decide.apply_fact_judgment(state.store, fact_id, decision, state.now)
        state = %{state | store: store1} |> persist_if_changed()
        dispatch_and_pump(state, actions)

      _ ->
        {[], state}
    end
  end

  def handle_event(
        {:mind_core, tag, {:jev, :slot, fid, spec, listing, choice}},
        %__MODULE__{} = state
      ) do
    case state.workers.jev do
      %{tag: ^tag, ref: ref} ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :jev, nil)

        if Map.has_key?(state.store.frame_binding, fid) and
             Store.frame_state(state.store, fid) == :binding do
          normalized = normalize_slot_choice(choice)

          {store1, actions} =
            Decide.apply_slot_choice(state.store, fid, spec, normalized, listing, state.now)

          state = %{state | store: store1} |> persist_if_changed()
          dispatch_and_pump(state, actions)
        else
          pump(state)
        end

      _ ->
        {[], state}
    end
  end

  def handle_event(
        {:mind_core, tag, {:jev, :idle_gap, %{gap: gap, sig: sig}, verdict}},
        %__MODULE__{} = state
      ) do
    case state.workers.jev do
      %{tag: ^tag, ref: ref} ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :jev, nil)
        decision = normalize_idle_gap_verdict(verdict)

        Logger.info(
          "npc_mind_core_idle_gap_judged cid=#{inspect(state.cid)} next=#{gap.node_id} gap_min=#{gap.gap_minutes} decision=#{decision}"
        )

        # 若在 Jev 往返期间已有新帧启动、进入思考期或边界签名变化，则丢弃过时判定并重新泵送。
        current_qv = QueueView.compute(state.store, state.now)

        if current_qv.idle_gap_next != nil and
             idle_gap_boundary_sig(state.store, current_qv.idle_gap_next) == sig do
          {store1, actions} =
            Decide.apply_idle_gap_judgment(
              state.store,
              decision,
              current_qv.idle_gap_next,
              state.now
            )

          next_sig = if decision == :wait, do: sig, else: state.idle_gap_settled_sig

          state =
            %{state | store: store1, idle_gap_settled_sig: next_sig}
            |> persist_if_changed()

          dispatch_and_pump(state, actions)
        else
          pump(state)
        end

      _ ->
        {[], state}
    end
  end

  def handle_event({:mind_core, tag, {:tier, root_id, tier}}, %__MODULE__{} = state) do
    case state.workers.tier do
      %{tag: ^tag, ref: ref} ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :tier, nil)
        valid_tier = normalize_tier(tier)

        store =
          if Map.has_key?(state.store.tree, root_id) and
               not Map.has_key?(state.store.tier, root_id) do
            case Store.commit(state.store, :importance, :set_tier, %{
                   node_id: root_id,
                   tier: valid_tier
                 }) do
              {:ok, updated} -> updated
              {:error, _} -> state.store
            end
          else
            state.store
          end

        %{state | store: store}
        |> persist_if_changed()
        |> pump()

      _ ->
        {[], state}
    end
  end

  def handle_event({:mind_core, tag, {:outer_done, result}}, %__MODULE__{} = state) do
    case state.workers.outer do
      %{tag: ^tag, ref: ref, snapshot: snapshot, reason: trigger_reason} = outer_worker ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :outer, nil)
        blocking_key = Map.get(outer_worker, :blocking_key)

        {merged_store, state, settle_mode, record_stuck_key?} =
          case result do
            {:ok, %Store{} = updated, stats} ->
              progressed? = plan_tree_progressed?(snapshot, updated)
              truncated? = is_map(stats) and Map.get(stats, :max_rounds_reached, false) == true

              {next_state, mode} =
                cond do
                  trigger_reason in [:plan_empty, :review, :idle_gap] and progressed? ->
                    {clear_outer_backoff(%{state | plan_empty_settled_sig: nil}), :none}

                  trigger_reason in [:plan_empty, :review, :idle_gap] and truncated? ->
                    Logger.info(
                      "npc_mind_core_plan_empty_truncated cid=#{inspect(state.cid)} trigger=#{trigger_reason} rounds=#{inspect(Map.get(stats, :rounds))}"
                    )

                    {enter_outer_backoff(
                       %{state | plan_empty_settled_sig: nil},
                       :truncated_no_plan
                     ), :none}

                  trigger_reason == :plan_empty ->
                    Logger.info("npc_mind_core_plan_empty_settled cid=#{inspect(state.cid)}")
                    {clear_outer_backoff(state), :always}

                  trigger_reason in [:review, :idle_gap] ->
                    # 回顾或白天空档主动停笔且清除 awaiting_thought 后计划仍空时同样置 settled，避免紧接着多发冗余 :plan_empty。
                    {clear_outer_backoff(state), :if_empty}

                  trigger_reason == :stuck and not progressed? and truncated? ->
                    {enter_outer_backoff(state, :no_progress), :none}

                  trigger_reason == :stuck and not progressed? ->
                    # 卡住表思考主动停笔（非截断）且无计划进展时，若计划表空同时置 settled，防退避到期后滑落为冗余 :plan_empty。
                    {enter_outer_backoff(state, :no_progress), :if_empty}

                  true ->
                    {clear_outer_backoff(%{state | plan_empty_settled_sig: nil}), :none}
                end

              {merge_outer_store(state.store, snapshot, updated), next_state, mode,
               trigger_reason == :stuck and blocking_key != nil}

            {:error, reason, %Store{} = partial, _stats} ->
              Logger.warning(
                "npc_mind_core_outer_failed cid=#{inspect(state.cid)} trigger=#{inspect(trigger_reason)} reason=#{inspect(reason)}"
              )

              {merge_outer_store(state.store, snapshot, partial),
               enter_outer_backoff(state, reason), :none, false}

            {:error, reason} ->
              Logger.warning(
                "npc_mind_core_outer_failed cid=#{inspect(state.cid)} trigger=#{inspect(trigger_reason)} reason=#{inspect(reason)}"
              )

              {state.store, enter_outer_backoff(state, reason), :none, false}

            other ->
              Logger.warning(
                "npc_mind_core_outer_failed cid=#{inspect(state.cid)} trigger=#{inspect(trigger_reason)} reason=#{inspect(other)}"
              )

              {state.store, enter_outer_backoff(state, other), :none, false}
          end

        {final_store, actions} = Decide.apply_outer_finished(merged_store, result, state.now)
        final_qv = QueueView.compute(final_store, state.now)

        settle_plan_empty? =
          case settle_mode do
            :always ->
              true

            :if_empty ->
              empty? = final_qv.plan_empty?

              if empty? do
                Logger.info("npc_mind_core_review_empty_settled cid=#{inspect(state.cid)}")
              end

              empty?

            :none ->
              false
          end

        settled_sig =
          if settle_plan_empty?,
            do: plan_empty_wake_signature(final_store),
            else: state.plan_empty_settled_sig

        # P1 #1：表思考正常收尾（非截断、非出错）后按 {:outer, last_run, tree_size, closed} 记录当前外层签名，
        # 使刚新建的未评档未来日程在 :tier 评完档后不会立刻反触发空档 Jev；一旦有新帧跑完（last_run 变更）即自动开启新转空边界。
        clean_outer_ok? =
          case result do
            {:ok, %Store{}, stats} ->
              not (is_map(stats) and Map.get(stats, :max_rounds_reached, false) == true)

            _ ->
              false
          end

        idle_gap_sig =
          cond do
            clean_outer_ok? and final_qv.ready_items == [] and
                Store.active_frame(final_store) == nil ->
              if trigger_reason == :idle_gap and final_qv.idle_gap_next != nil do
                Logger.info(
                  "npc_mind_core_idle_gap_settled cid=#{inspect(state.cid)} next=#{final_qv.idle_gap_next.node_id}"
                )
              end

              idle_gap_outer_sig(final_store)

            clean_outer_ok? ->
              nil

            true ->
              state.idle_gap_settled_sig
          end

        state =
          %{
            state
            | store: final_store,
              plan_empty_settled_sig: settled_sig,
              idle_gap_settled_sig: idle_gap_sig
          }
          |> maybe_clear_stuck_gate_on_review(trigger_reason)
          |> maybe_record_stuck_blocking_key(record_stuck_key?, blocking_key)
          |> maybe_enter_unattended_pace(trigger_reason)
          |> persist_if_changed()

        dispatch_and_pump(state, actions)

      _ ->
        {[], state}
    end
  end

  def handle_event({:mind_core, tag, {:inner_done, result}}, %__MODULE__{} = state) do
    case state.workers.inner do
      %{tag: ^tag, ref: ref, reason: reason} = worker ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :inner, nil)
        snapshot = Map.get(worker, :snapshot, state.store)

        store =
          case result do
            {:ok, %Store{} = updated, stats} ->
              merged =
                state.store
                |> merge_inner_store(snapshot, updated)
                |> advance_inner_cursor_to_tip()

              Logger.info(
                "npc_mind_core_inner_finished cid=#{inspect(state.cid)} reason=#{inspect(reason)} " <>
                  "rounds=#{Map.get(stats || %{}, :rounds, 0)} accepted=#{Map.get(stats || %{}, :accepted, 0)} " <>
                  "rejected=#{Map.get(stats || %{}, :rejected, 0)} " <>
                  "understanding_bytes=#{byte_size(merged.understanding || "")} inner_cursor=#{merged.inner_cursor}"
              )

              merged

            {:error, err_reason, %Store{} = partial, _stats} ->
              Logger.warning(
                "npc_mind_core_inner_failed cid=#{inspect(state.cid)} reason=#{inspect(err_reason)}"
              )

              merge_inner_store(state.store, snapshot, partial)

            {:error, err_reason} ->
              Logger.warning(
                "npc_mind_core_inner_failed cid=#{inspect(state.cid)} reason=#{inspect(err_reason)}"
              )

              state.store
          end

        %{state | store: store}
        |> persist_if_changed()
        |> pump()

      _ ->
        {[], state}
    end
  end

  def handle_event({:mind_core, :flush_memory}, %__MODULE__{} = state) do
    {[], maybe_schedule_memory_retain(state, true)}
  end

  def handle_event({:mind_core, tag, {:memory_retained, result}}, %__MODULE__{} = state) do
    case state.workers.memory do
      %{tag: ^tag, ref: ref, fact_cursor: fc, diary_cursor: dc, bank: bank} ->
        Process.demonitor(ref, [:flush])
        state = put_worker(state, :memory, nil)

        state =
          case result do
            {:ok, %{ensured: true, retained: retained, facts: extracted}} ->
              store1 = advance_retain_cursors(state.store, fc, dc)

              Logger.info(
                "npc_mind_core_memory_retained cid=#{inspect(state.cid)} bank=#{bank} retained=#{retained} facts=#{extracted} retain_cursor=#{store1.retain_cursor} diary_cursor=#{store1.retain_diary_cursor}"
              )

              %{
                state
                | store: store1,
                  memory_bank_ensured?: true,
                  last_retain_error: nil
              }
              |> clear_memory_backoff()
              |> persist_if_changed()
              |> maybe_schedule_memory_retain(false)

            {:error, reason, ensured_now?} ->
              Logger.warning(
                "npc_mind_core_memory_retain_failed cid=#{inspect(state.cid)} bank=#{bank} reason=#{inspect(reason)}"
              )

              %{
                state
                | memory_bank_ensured?: state.memory_bank_ensured? or ensured_now?,
                  last_retain_error: reason
              }
              |> enter_memory_backoff(reason)
          end

        {[], state}

      _ ->
        {[], state}
    end
  end

  def handle_event({:mind_core_timer, {:queue, token}}, %__MODULE__{timer_token: token} = state) do
    state = %{state | timer_ref: nil, timer_target: nil}
    pump(state)
  end

  def handle_event(
        {:mind_core_timer, {:wait, fid, token}},
        %__MODULE__{wait_timer_token: token} = state
      ) do
    state = %{state | wait_timer_ref: nil}
    handle_executor_outcome(state, fid, :wait_done)
  end

  def handle_event(
        {:mind_core_timer, {:outer_retry, token}},
        %__MODULE__{outer_retry_token: token} = state
      ) do
    state = %{state | outer_retry_ref: nil, outer_backoff_until_ms: nil}
    pump(state)
  end

  def handle_event(
        {:mind_core_timer, {:unattended_pace, token}},
        %__MODULE__{unattended_pace_token: token} = state
      ) do
    state = %{state | unattended_pace_ref: nil, unattended_pace_until_ms: nil}
    pump(state)
  end

  def handle_event(
        {:mind_core_timer, {:memory_debounce, token}},
        %__MODULE__{memory_debounce_token: token} = state
      ) do
    state = %{state | memory_debounce_ref: nil}
    {[], maybe_schedule_memory_retain(state, true)}
  end

  def handle_event(
        {:mind_core_timer, {:memory_retry, token}},
        %__MODULE__{memory_retry_token: token} = state
      ) do
    state = %{state | memory_retry_ref: nil, memory_backoff_until_ms: nil}
    {[], maybe_schedule_memory_retain(state, true)}
  end

  def handle_event({:mind_core_timer, _stale}, %__MODULE__{} = state), do: {[], state}

  def handle_event({:DOWN, ref, :process, _pid, reason}, %__MODULE__{} = state) do
    cond do
      match?(%{ref: ^ref}, state.workers.outer) ->
        Logger.warning(
          "npc_mind_core_outer_crashed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
        )

        state =
          state
          |> put_worker(:outer, nil)
          |> enter_outer_backoff({:crashed, reason})

        {store1, actions} =
          Decide.apply_outer_finished(state.store, {:error, reason}, state.now)

        state = %{state | store: store1} |> persist_if_changed()
        dispatch_and_pump(state, actions)

      match?(%{ref: ^ref}, state.workers.jev) ->
        worker = state.workers.jev

        Logger.warning(
          "npc_mind_core_jev_crashed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
        )

        state = put_worker(state, :jev, nil)

        case worker do
          %{kind: :fact_stop, fact_id: fact_id} ->
            {store1, actions} =
              Decide.apply_fact_judgment(state.store, fact_id, :carry_on, state.now)

            state = %{state | store: store1} |> persist_if_changed()
            dispatch_and_pump(state, actions)

          %{kind: :slot, frame_id: fid, spec: spec, listing: listing} ->
            if Map.has_key?(state.store.frame_binding, fid) and
                 Store.frame_state(state.store, fid) == :binding do
              {store1, actions} =
                Decide.apply_slot_choice(state.store, fid, spec, "none_fits", listing, state.now)

              state = %{state | store: store1} |> persist_if_changed()
              dispatch_and_pump(state, actions)
            else
              pump(state)
            end

          %{kind: :idle_gap, sig: sig} ->
            # Jev 进程崩溃时保守按 :wait 结算当前转空边界，防止崩溃自旋。
            pump(%{state | idle_gap_settled_sig: sig})
        end

      match?(%{ref: ^ref}, state.workers.tier) ->
        %{root_id: root_id} = state.workers.tier

        Logger.warning(
          "npc_mind_core_tier_crashed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
        )

        state = put_worker(state, :tier, nil)

        store =
          if Map.has_key?(state.store.tree, root_id) and
               not Map.has_key?(state.store.tier, root_id) do
            Store.commit!(state.store, :importance, :set_tier, %{node_id: root_id, tier: 2})
          else
            state.store
          end

        %{state | store: store}
        |> persist_if_changed()
        |> pump()

      match?(%{ref: ^ref}, state.workers.inner) ->
        Logger.warning(
          "npc_mind_core_inner_crashed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
        )

        {[], put_worker(state, :inner, nil)}

      match?(%{ref: ^ref}, state.workers.dialogue) ->
        Logger.warning(
          "npc_mind_core_dialogue_crashed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
        )

        {[], put_worker(state, :dialogue, nil)}

      match?(%{ref: ^ref}, state.workers.memory) ->
        Logger.warning(
          "npc_mind_core_memory_crashed cid=#{inspect(state.cid)} reason=#{inspect(reason)}"
        )

        state =
          state
          |> put_worker(:memory, nil)
          |> Map.put(:last_retain_error, {:crashed, reason})
          |> enter_memory_backoff({:crashed, reason})

        {[], state}

      true ->
        {[], state}
    end
  end

  def handle_event(_other, %__MODULE__{} = state), do: {[], state}

  # Body 对 probe_toward 的原始回执不含 data.target；复用唯一 SSOT Perception.project/3 补齐标准目标句柄，
  # 使经验中 {"$result": ..., "path": ["target"]} 能直接喂给 use_tool / dismantle / scoop / cast_spell。
  defp project_body_outcome(%{verb: :probe_toward, status: :done} = outcome) do
    [projected] = Perception.project(outcome, [], nil)
    projected
  end

  defp project_body_outcome(outcome), do: outcome

  # ---------------------------------------------------------------- 决策推进与动作分发

  defp pump(state), do: do_pump(state, [], 0)

  defp dispatch_and_pump(state, actions) do
    {cmds, state1} = dispatch_actions(state, actions, [])
    {more_cmds, state2} = do_pump(state1, [], 0)
    {cmds ++ more_cmds, state2}
  end

  defp do_pump(%{paused_observation_lost: true} = state, acc_cmds, _depth) do
    {Enum.reverse(acc_cmds), finish_pump(state)}
  end

  defp do_pump(state, acc_cmds, depth) when depth >= @max_pump_steps do
    {Enum.reverse(acc_cmds), finish_pump(state)}
  end

  defp do_pump(state, acc_cmds, depth) do
    state = if depth == 0, do: refresh_stuck_gate(state), else: state
    ctx = build_decide_ctx(state)
    {next_store, actions} = Decide.step(state.store, state.now, ctx)
    store_changed? = next_store.version != state.store.version
    state = %{state | store: next_store}

    case actions do
      [] ->
        if store_changed? do
          do_pump(state, acc_cmds, depth + 1)
        else
          {Enum.reverse(acc_cmds), finish_pump(state)}
        end

      _ ->
        {emitted, state1} = dispatch_actions(state, actions, [])
        acc_cmds = Enum.reverse(emitted) ++ acc_cmds

        # 若发出的是同步状态推进动作（如 suspend_frame / go_idle），继续推一步；若全在等异步 worker / Body 命令则停步。
        if has_sync_followup?(actions, state1) do
          do_pump(state1, acc_cmds, depth + 1)
        else
          {Enum.reverse(acc_cmds), finish_pump(state1)}
        end
    end
  end

  defp finish_pump(state) do
    state
    |> prune_suspended_executors()
    |> maybe_compact_store()
    |> persist_if_changed()
    |> schedule_next_timer()
    |> maybe_schedule_memory_retain(false)
  end

  # P1 #7：仅在全部持有 Store 快照的异步 worker（outer / inner / memory）均空闲时、每游戏小时至多触发一次窗口化压缩，
  # 彻底杜绝与在途快照的并发竞态，并把多日/跨周常驻下的 Store 内存与 PG 快照体积压在稳态上界内。
  defp maybe_compact_store(
         %{
           workers: %{outer: nil, inner: nil, memory: nil},
           store: %Store{} = store,
           now: now,
           last_compacted_hour: last_hour
         } = state
       ) do
    cur_hour = div(Store.to_game_minute(now), 60)

    over_threshold? =
      map_size(store.tree) > @compact_min_nodes or
        length(store.facts) > @compact_min_facts or
        length(store.diary) > @compact_min_diary or
        map_size(store.frame_binding) > @compact_min_frames

    if over_threshold? and cur_hour != last_hour do
      qv = QueueView.compute(store, now)
      retain_enabled? = Memory.config(state.profile, state.cid) != nil

      {compacted, stats} =
        Store.compact(store, now,
          statuses: qv.statuses,
          retain_enabled?: retain_enabled?
        )

      if compacted.version != store.version do
        Logger.info(
          "npc_mind_core_store_compacted cid=#{inspect(state.cid)} " <>
            "pruned_nodes=#{stats.pruned_nodes} pruned_frames=#{stats.pruned_frames} " <>
            "pruned_facts=#{stats.pruned_facts} pruned_diary=#{stats.pruned_diary} " <>
            "pruned_judgments=#{stats.pruned_judgments} pruned_concerns=#{stats.pruned_concerns} " <>
            "nodes=#{map_size(compacted.tree)} facts=#{length(compacted.facts)} diary=#{length(compacted.diary)}"
        )
      end

      %{state | store: compacted, last_compacted_hour: cur_hour}
    else
      state
    end
  end

  defp maybe_compact_store(state), do: state

  # 回收已作废/终结/关闭的挂起执行器，避免长时间运行中 suspended_executors 残留无主 %Executor{}。
  defp prune_suspended_executors(%{suspended_executors: susp} = state) when map_size(susp) == 0,
    do: state

  defp prune_suspended_executors(%{suspended_executors: susp, store: store} = state) do
    kept =
      Map.filter(susp, fn {fid, _exec} ->
        Store.frame_state(store, fid) in [:suspended, :suspended_for_thinking]
      end)

    if map_size(kept) == map_size(susp), do: state, else: %{state | suspended_executors: kept}
  end

  defp has_sync_followup?(actions, state) do
    Enum.any?(actions, fn
      {:start_frame, _} -> state.executor == nil
      {:go_idle, _} -> true
      _ -> false
    end)
  end

  defp dispatch_actions(state, [], acc_cmds), do: {Enum.reverse(acc_cmds), state}

  defp dispatch_actions(state, [action | rest], acc_cmds) do
    {cmds, next_state} = dispatch_action(state, action)
    dispatch_actions(next_state, rest, Enum.reverse(cmds) ++ acc_cmds)
  end

  defp dispatch_action(state, {:ask_jev, :fact_stop, fact}) do
    if state.workers.jev != nil do
      {[], state}
    else
      {[], spawn_jev_fact_worker(state, fact)}
    end
  end

  defp dispatch_action(state, {:ask_jev, :slot, fid, spec, listing}) do
    if state.workers.jev != nil do
      {[], state}
    else
      {[], spawn_jev_slot_worker(state, fid, spec, listing)}
    end
  end

  defp dispatch_action(state, {:ask_jev, :idle_gap, gap}) do
    if state.workers.jev != nil do
      {[], state}
    else
      check_spend? = outer_check_spend?(state.profile)
      spend_fn = Map.get(state.profile, :spend_fn, &NpcServer.SpendBudget.background/0)

      case maybe_precheck_outer_spend(check_spend?, :idle_gap, spend_fn) do
        {:paused, pause_reason} ->
          Logger.info(
            "npc_mind_core_idle_gap_spend_paused cid=#{inspect(state.cid)} reason=#{inspect(pause_reason)}"
          )

          {[], enter_outer_backoff(state, {:spend_paused, pause_reason})}

        :ok ->
          {[], spawn_jev_idle_gap_worker(state, gap)}
      end
    end
  end

  defp dispatch_action(state, {:request_tier, root_id}) do
    if state.workers.tier != nil do
      {[], state}
    else
      {[], spawn_tier_worker(state, root_id)}
    end
  end

  # 漏洞 1 核心修复：紧急中断时立即杀死在途表思考 worker PID 并摘除 monitor。
  defp dispatch_action(state, {:cancel_outer, reason}) do
    case state.workers.outer do
      %{pid: pid, ref: ref} ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)

        Logger.info(
          "npc_mind_core_cancel_outer cid=#{inspect(state.cid)} reason=#{inspect(reason)} killed_pid=#{inspect(pid)}"
        )

        {[], put_worker(state, :outer, nil)}

      nil ->
        {[], state}
    end
  end

  defp dispatch_action(state, {:request_outer, reason, meta}) do
    state =
      case state.workers.outer do
        %{pid: pid, ref: ref} ->
          Process.demonitor(ref, [:flush])
          Process.exit(pid, :kill)
          put_worker(state, :outer, nil)

        nil ->
          state
      end

    {[], spawn_outer_worker(state, reason, meta)}
  end

  defp dispatch_action(state, {:request_inner, reason}) do
    # 仅过夜入睡强制落盘待写记忆；白天短发呆遵守合批与防抖阈值，避免频繁碎写触发 Hindsight 抽取与巩固。
    state = maybe_schedule_memory_retain(state, reason == :sleep)

    if state.workers.inner != nil do
      {[], state}
    else
      {[], spawn_inner_worker(state, reason)}
    end
  end

  # 边干边聊（正交对话通道）：不中断当前帧与移动/技能，最多一个并发回复 worker。
  defp dispatch_action(state, {:answer_while_working, fact_id}) do
    if state.workers.dialogue != nil do
      Logger.info(
        "npc_mind_core_dialogue_dropped cid=#{inspect(state.cid)} fact_id=#{fact_id} reason=:busy"
      )

      {[], state}
    else
      case Enum.find(state.store.facts, &(&1.id == fact_id)) do
        nil -> {[], state}
        fact -> {[], spawn_dialogue_worker(state, fact)}
      end
    end
  end

  defp dispatch_action(state, {:suspend_frame, fid}) do
    case state.executor do
      %Executor{frame_id: ^fid} = exec ->
        {:suspended, susp} = Executor.suspend(exec)
        state = cancel_wait_timer(state)

        store =
          Store.commit!(state.store, :slot, :suspend_frame, %{
            frame_id: fid,
            step: susp.step,
            updated_at: state.now
          })

        {[],
         %{
           state
           | store: store,
             executor: nil,
             active_cmd: nil,
             suspended_executors: Map.put(state.suspended_executors, fid, susp)
         }}

      _ ->
        {[], state}
    end
  end

  defp dispatch_action(state, {:go_idle, fid}) do
    case state.executor do
      %Executor{frame_id: ^fid} = exec ->
        active_cmd = state.active_cmd
        {:done, :interrupted, :interrupted, done_exec} = Executor.go_idle(exec, fid)
        state = cancel_wait_timer(state)
        state = finish_frame(state, done_exec, :interrupted, :interrupted)

        {cancel_cmds, state} =
          case active_cmd do
            %{frame_id: ^fid, verb: :skill, id: call_id} ->
              {cmd_id, state} = alloc_cmd_id(state)
              {[%{id: cmd_id, verb: :cancel_skill, call: call_id}], state}

            %{frame_id: ^fid, verb: :move_to} ->
              {cmd_id, state} = alloc_cmd_id(state)
              {[%{id: cmd_id, verb: :stop}], state}

            _ ->
              {[], state}
          end

        {cancel_cmds, state}

      _ ->
        # P2-4：帧 ID 不匹配时为空操作，绝不误杀新帧。
        {[], state}
    end
  end

  defp dispatch_action(state, {:start_frame, fid}) do
    frame = Map.fetch!(state.store.frame_binding, fid)
    node = Map.fetch!(state.store.tree, frame.node)

    {exec, suspended} =
      case Map.pop(state.suspended_executors, fid) do
        {nil, rest} ->
          program = frame_program(state.store, frame, node)
          {Executor.start(frame, program, profile: state.profile), rest}

        {susp_exec, rest} ->
          {:ok, resumed} = Executor.resume(susp_exec)
          {resumed, rest}
      end

    store =
      Store.commit!(state.store, :slot, :run_frame, %{
        frame_id: fid,
        step: exec.step,
        updated_at: state.now
      })

    store = maybe_append_fell_asleep_fact(store, frame, fid, state.now)

    state = %{state | store: store, executor: exec, suspended_executors: suspended}
    advance_executor(state)
  end

  defp dispatch_action(state, {:invalid_slot_choice, fid, slot, key}) do
    Logger.warning(
      "npc_mind_core_invalid_slot_choice cid=#{inspect(state.cid)} frame=#{fid} slot=#{slot} key=#{inspect(key)}"
    )

    {[], state}
  end

  # ---------------------------------------------------------------- L1 执行器推进与帧收尾

  defp handle_executor_outcome(state, fid, outcome) do
    case state.executor do
      %Executor{frame_id: ^fid} = exec ->
        case Executor.apply_outcome(exec, outcome, state.now) do
          {:continue, exec1} ->
            store =
              Store.commit!(state.store, :slot, :step_frame, %{
                frame_id: fid,
                step: exec1.step,
                updated_at: state.now
              })

            state1 = %{state | store: store, executor: exec1} |> persist_if_changed()
            {pump_cmds, state2} = pump(state1)

            # 若步界未被高档位抢占或中断且无在途命令，则推进下一条 Body 命令。
            if match?(%Executor{frame_id: ^fid, inflight: nil, status: :running}, state2.executor) and
                 not state2.paused_observation_lost do
              {next_cmds, state3} = advance_executor(state2)
              {pump_cmds ++ next_cmds, state3 |> persist_if_changed() |> schedule_next_timer()}
            else
              {pump_cmds, state2}
            end

          {:done, status, reason, done_exec} ->
            state1 = finish_frame(state, done_exec, status, reason)
            pump(state1)
        end

      _ ->
        {[], state}
    end
  end

  defp advance_executor(%{executor: exec} = state) do
    case Executor.next_command(exec, state.now) do
      {:command, cmd, exec1} ->
        atom_name = exec1.inflight && exec1.inflight.atom

        store =
          Store.commit!(state.store, :slot, :step_frame, %{
            frame_id: exec1.frame_id,
            step: exec1.step,
            atom: atom_name,
            updated_at: state.now
          })

        active_cmd = %{id: cmd.id, verb: cmd.verb, frame_id: exec1.frame_id}
        {[cmd], %{state | store: store, executor: exec1, active_cmd: active_cmd}}

      {:wait, secs, exec1} ->
        state = cancel_wait_timer(state)
        token = state.wait_timer_token + 1
        ms_per_game_sec = timer_scale_ms(state.profile) / 60.0
        delay_ms = max(1, round(secs * ms_per_game_sec))

        ref =
          Process.send_after(
            state.owner,
            {:mind_core_timer, {:wait, exec1.frame_id, token}},
            delay_ms
          )

        {[], %{state | executor: exec1, wait_timer_ref: ref, wait_timer_token: token}}

      {:sleep_tick, exec1} ->
        {[], %{state | executor: exec1}}

      {:done, status, reason, done_exec} ->
        {[], finish_frame(state, done_exec, status, reason)}
    end
  end

  defp maybe_tick_sleep(%{executor: %Executor{sleep_until: target} = exec} = state, now)
       when target != nil do
    case Executor.sleep_tick(exec, now) do
      {:done, :completed, nil, done_exec} -> finish_frame(state, done_exec, :completed, nil)
      {:sleep_tick, ticked} -> %{state | executor: ticked}
      {:done, status, reason, done_exec} -> finish_frame(state, done_exec, status, reason)
    end
  end

  defp maybe_tick_sleep(state, _now), do: state

  defp finish_frame(state, done_exec, status, reason) do
    fid = done_exec.frame_id
    frame = Map.fetch!(state.store.frame_binding, fid)
    node_id = frame.node
    now = state.now

    store =
      if Store.frame_state(state.store, fid) == :running do
        Store.commit!(state.store, :slot, :end_frame, %{
          frame_id: fid,
          status: status,
          step: done_exec.step,
          updated_at: now
        })
      else
        state.store
      end

    store =
      case Map.get(store.tree, node_id) do
        %{closed_outcome: nil} ->
          Store.commit!(store, :slot, :set_last_run, %{
            node_id: node_id,
            frame_id: fid,
            status: status,
            reason: format_reason_opt(reason),
            at: now
          })

        _ ->
          store
      end

    store =
      if is_binary(frame.way) and is_integer(frame.way_version) and frame.way_version > 0 and
           Map.has_key?(store.experiences, frame.way) do
        Store.commit!(store, :slot, :record_experience_stat, %{
          name: frame.way,
          version: frame.way_version,
          status: status,
          reason: format_reason_opt(reason),
          at: now
        })
      else
        store
      end

    reason_text = if reason != nil, do: " (#{inspect(reason)})", else: ""
    {result_suffix, result_extra} = summarize_frame_result(done_exec.last_result)

    store =
      Store.commit!(store, :slot, :append_fact, %{
        kind: :outcome,
        text:
          "Frame #{fid} (#{frame.way}) for #{node_id} ended with #{status}#{reason_text}#{result_suffix}.",
        at: now,
        judged: status == :completed,
        data:
          Map.merge(
            %{
              "frame_id" => fid,
              "node_id" => node_id,
              "way" => frame.way,
              "status" => Atom.to_string(status),
              "reason" => format_reason_opt(reason)
            },
            result_extra
          )
      })

    store = maybe_append_woke_up_fact(store, frame, fid, node_id, status, now)

    %{state | store: store, executor: nil, active_cmd: nil}
    |> persist_if_changed()
  end

  defp maybe_append_fell_asleep_fact(store, %{way: "sleep_until"} = frame, fid, now) do
    already? =
      Enum.any?(store.facts, fn f ->
        f.kind == :fell_asleep and f.data["frame_id"] == fid
      end)

    if already? do
      store
    else
      target_desc =
        case Map.get(frame.bound || %{}, "sleep_until") do
          %{"day" => d, "minute" => m} ->
            h = div(m, 60)
            min = rem(m, 60)
            hhmm = :io_lib.format("~2..0B:~2..0B", [h, min]) |> IO.iodata_to_binary()
            " until Day #{d} #{hhmm}"

          _ ->
            ""
        end

      Store.commit!(store, :slot, :append_fact, %{
        kind: :fell_asleep,
        text: "Fell asleep (frame #{fid})#{target_desc}.",
        at: now,
        judged: true,
        data: %{"frame_id" => fid, "node_id" => frame.node}
      })
    end
  end

  defp maybe_append_fell_asleep_fact(store, _frame, _fid, _now), do: store

  defp maybe_append_woke_up_fact(store, %{way: "sleep_until"}, fid, node_id, status, now) do
    Store.commit!(store, :slot, :append_fact, %{
      kind: :woke_up,
      text: "Woke up from sleep (frame #{fid}, #{status}).",
      at: now,
      judged: true,
      data: %{
        "frame_id" => fid,
        "node_id" => node_id,
        "status" => Atom.to_string(status)
      }
    })
  end

  defp maybe_append_woke_up_fact(store, _frame, _fid, _node_id, _status, _now), do: store

  defp summarize_frame_result(%{} = data) do
    def_hex =
      case Map.get(data, :definition_id) || Map.get(data, "definition_id") do
        <<_::256>> = raw -> Base.encode16(raw, case: :lower)
        hex when is_binary(hex) and hex != "" -> hex
        _ -> nil
      end

    inst =
      Map.get(data, :instance_id) || Map.get(data, "instance_id") ||
        Map.get(data, :instance) || Map.get(data, "instance")

    parts =
      []
      |> then(fn acc -> if def_hex, do: acc ++ ["definition_id=#{def_hex}"], else: acc end)
      |> then(fn acc -> if inst != nil, do: acc ++ ["instance=#{inspect(inst)}"], else: acc end)

    extra =
      %{}
      |> then(fn acc -> if def_hex, do: Map.put(acc, "definition_id", def_hex), else: acc end)
      |> then(fn acc ->
        if inst != nil, do: Map.put(acc, "instance", inspect(inst)), else: acc
      end)

    suffix = if parts == [], do: "", else: " [" <> Enum.join(parts, ", ") <> "]"
    {suffix, extra}
  end

  defp summarize_frame_result(_), do: {"", %{}}

  defp frame_program(store, frame, node) do
    cond do
      node.kind == :command ->
        {:command, node.calls}

      match?(%{sleep_until: _}, node.how) ->
        {:sleep_until, node.how.sleep_until}

      Map.has_key?(store.experiences, frame.way) ->
        {:experience, store.experiences[frame.way].steps}

      true ->
        {:atom, frame.way}
    end
  end

  # ---------------------------------------------------------------- 异步 Worker 启动

  defp spawn_jev_fact_worker(state, fact) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    store = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid

    {pid, ref} =
      spawn_monitor(fn ->
        verdict =
          case Map.get(profile, :jev_fn) do
            fun when is_function(fun, 2) ->
              fun.(:fact_stop, %{
                fact: fact,
                store: store,
                observe: obs,
                now: now,
                profile: profile
              })

            _ ->
              ask_real_jev_fact_stop(profile, cid, fact, store, obs, now)
          end

        send(owner, {:mind_core, tag, {:jev, :fact_stop, fact.id, verdict}})
      end)

    put_worker(state, :jev, %{pid: pid, ref: ref, tag: tag, kind: :fact_stop, fact_id: fact.id})
  end

  defp spawn_jev_slot_worker(state, fid, spec, listing) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    store = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid

    {pid, ref} =
      spawn_monitor(fn ->
        choice =
          case Map.get(profile, :jev_fn) do
            fun when is_function(fun, 2) ->
              fun.(:slot, %{
                frame_id: fid,
                spec: spec,
                listing: listing,
                store: store,
                observe: obs,
                now: now,
                profile: profile
              })

            _ ->
              ask_real_jev_slot(profile, cid, fid, spec, listing, store, obs, now)
          end

        send(owner, {:mind_core, tag, {:jev, :slot, fid, spec, listing, choice}})
      end)

    put_worker(state, :jev, %{
      pid: pid,
      ref: ref,
      tag: tag,
      kind: :slot,
      frame_id: fid,
      spec: spec,
      listing: listing
    })
  end

  defp spawn_jev_idle_gap_worker(state, gap) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    store = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid
    sig = idle_gap_boundary_sig(store, gap)

    {pid, ref} =
      spawn_monitor(fn ->
        verdict =
          case Map.get(profile, :jev_fn) do
            fun when is_function(fun, 2) ->
              fun.(:idle_gap, %{
                gap: gap,
                store: store,
                observe: obs,
                now: now,
                profile: profile
              })

            _ ->
              ask_real_jev_idle_gap(profile, cid, gap, store, obs, now)
          end

        send(owner, {:mind_core, tag, {:jev, :idle_gap, %{gap: gap, sig: sig}, verdict}})
      end)

    put_worker(state, :jev, %{pid: pid, ref: ref, tag: tag, kind: :idle_gap, gap: gap, sig: sig})
  end

  defp spawn_tier_worker(state, root_id) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    store = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid

    {pid, ref} =
      spawn_monitor(fn ->
        tier =
          case Map.get(profile, :tier_fn) do
            fun when is_function(fun, 2) ->
              fun.(root_id, %{
                node: store.tree[root_id],
                store: store,
                observe: obs,
                now: now,
                profile: profile
              })

            _ ->
              ask_real_jev_tier(profile, cid, root_id, store, obs, now)
          end

        send(owner, {:mind_core, tag, {:tier, root_id, tier}})
      end)

    put_worker(state, :tier, %{pid: pid, ref: ref, tag: tag, root_id: root_id})
  end

  defp spawn_outer_worker(state, reason, meta) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    snapshot = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid
    skip_recall? = state.outer_billing_paused?

    say_fn = fn payload -> send(owner, {:mind_core, tag, {:say_action, payload}}) end
    query_fn = default_query_fn(profile, snapshot, obs, cid)

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          case Map.get(profile, :outer_fn) do
            fun when is_function(fun, 4) ->
              ctx = %{
                now: now,
                observe: obs,
                profile: profile,
                say_fn: say_fn,
                query_fn: query_fn
              }

              normalize_outer_result(fun.(snapshot, reason, meta, ctx), snapshot)

            _ ->
              run_real_outer(
                snapshot,
                reason,
                meta,
                obs,
                now,
                profile,
                cid,
                say_fn,
                query_fn,
                skip_recall?
              )
          end

        send(owner, {:mind_core, tag, {:outer_done, result}})
      end)

    blocking_key =
      if reason == :stuck and is_map(meta),
        do: stuck_blocking_key(snapshot, state.observation, meta),
        else: nil

    put_worker(state, :outer, %{
      pid: pid,
      ref: ref,
      tag: tag,
      reason: reason,
      snapshot: snapshot,
      blocking_key: blocking_key
    })
  end

  defp spawn_inner_worker(state, reason) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    snapshot = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid

    Logger.info(
      "npc_mind_core_inner_started cid=#{inspect(cid)} reason=#{inspect(reason)} facts=#{length(snapshot.facts)} inner_cursor=#{snapshot.inner_cursor}"
    )

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          case Map.get(profile, :inner_fn) do
            fun when is_function(fun, 3) ->
              normalize_outer_result(
                fun.(snapshot, reason, %{now: now, observe: obs, profile: profile}),
                snapshot
              )

            _ ->
              run_real_inner(snapshot, reason, obs, now, profile, cid)
          end

        send(owner, {:mind_core, tag, {:inner_done, result}})
      end)

    put_worker(state, :inner, %{
      pid: pid,
      ref: ref,
      tag: tag,
      reason: reason,
      snapshot: snapshot
    })
  end

  defp spawn_dialogue_worker(state, fact) do
    owner = state.owner
    tag = make_ref()
    profile = state.profile
    snapshot = state.store
    obs = render_observe_snapshot(state)
    now = state.now
    cid = state.cid

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          case Map.get(profile, :dialogue_fn) do
            fun when is_function(fun, 2) ->
              fun.(fact, %{store: snapshot, observe: obs, now: now, profile: profile})

            _ ->
              run_real_dialogue_reply(snapshot, fact, obs, now, profile, cid)
          end

        send(owner, {:mind_core, tag, {:dialogue_done, result}})
      end)

    put_worker(state, :dialogue, %{pid: pid, ref: ref, tag: tag, fact: fact})
  end

  # ---------------------------------------------------------------- 生产默认 Jev / DeepSeek 调用

  defp ask_real_jev_fact_stop(profile, cid, fact, store, obs, now) do
    in_design_workbench? =
      Enum.any?(store.frame_progress, fn {fid, prog} ->
        Map.get(prog, :state) == :running and
          (Map.get(prog, :atom) == "design_house" or
             case Map.get(store.frame_binding, fid) do
               %{way: way} when is_binary(way) -> String.contains?(way, "design")
               _ -> false
             end)
      end)

    design_guard =
      if in_design_workbench? do
        " You are currently inside a multi-round architectural design workbench; choosing stop_and_think cancels the design and discards all progress. For routine teammate status updates or greetings, strongly prefer answer_while_working or carry_on unless it is urgent."
      else
        ""
      end

    jev_profile =
      if fact.kind == :heard do
        %{
          instructions:
            "Someone spoke nearby. If the speech is addressed to someone else (NOT to you), prefer carry_on unless it is urgent or directly involves you. If the line is merely a brief farewell, acknowledgment, or repeats a greeting you already exchanged, prefer carry_on so the conversation can rest naturally. Otherwise decide whether to ignore silently (carry_on), reply briefly while continuing the current task without stopping (answer_while_working), or stop the current task right now to think/replan/accept a request (stop_and_think)." <>
              design_guard,
          activities: %{
            "carry_on" => "Ignore or defer this speech and keep doing the current task silently.",
            "answer_while_working" =>
              "Reply briefly in this conversation while keeping the current work or movement going without stopping.",
            "stop_and_think" =>
              "Stop the current task right now to think, change plans, accept a new request, or handle an urgent matter."
          }
        }
      else
        %{
          instructions:
            "A new event occurred for this character. Choose stop_and_think if it requires immediate reconsideration; otherwise choose carry_on." <>
              design_guard,
          activities: %{
            "carry_on" => "Ignore or defer this event and continue the current plan.",
            "stop_and_think" =>
              "Interrupt or pause to think right now (e.g., threat, injury, or major world change)."
          }
        }
      end

    # 视图在前、这次的新事实在后：易变内容不打断与其他判定共享的缓存前缀（使用精简的 Render.jev_view/4）。
    situation =
      Render.jev_view(store, obs, now, persona: persona_text(profile), profile: profile) <>
        "\n\nNew fact [##{fact.id} #{fact.kind}]: #{fact.text}"

    case ask_real_jev_choice(
           profile,
           cid,
           :mind_core_fact_stop,
           jev_profile,
           situation,
           :carry_on
         ) do
      {:ok, "stop_and_think"} -> :stop_and_think
      {:ok, "answer_while_working"} -> :answer_while_working
      {:ok, "carry_on"} -> :carry_on
      {:fallback, default} -> default
    end
  end

  # P1 #1 白天空档专用二选一问法（2026-12-03 离线证伪 Variant C：正反序 24/24 全中、零硬编码时长阈值）。
  defp ask_real_jev_idle_gap(profile, cid, gap, store, obs, now) do
    jev_profile = %{
      instructions:
        "This character has no ready task right now; only a future scheduled item remains. " <>
          "Based on who they are, their duties and ongoing concerns, the time of day, and how much " <>
          "time remains until that item starts, decide whether to wait quietly until the next " <>
          "scheduled item begins or pause to think about using this open time.",
      activities: %{
        "wait" =>
          "Wait quietly until the next scheduled item begins — for example, when the next " <>
            "item is coming up soon, it is almost time to rest, or no extra activity is needed in between.",
        "use_the_time" =>
          "Pause to think about using this open time for duties, ongoing concerns, errands, " <>
            "or neighbors, when a substantial open stretch remains before the next scheduled item."
      }
    }

    until_str = format_game_time(gap.until)

    situation =
      Render.jev_view(store, obs, now, persona: persona_text(profile), profile: profile) <>
        "\n\nCurrent situation: You have finished what you were doing and have no ready task right now.\n" <>
        "Your next scheduled item is [#{gap.node_id}] \"#{gap.what}\", starting at #{until_str} (#{gap.gap_minutes} minutes from now).\n" <>
        "Nothing else in your plan is scheduled to start before then."

    case ask_real_jev_choice(
           profile,
           cid,
           :mind_core_idle_gap,
           jev_profile,
           situation,
           :wait
         ) do
      {:ok, "use_the_time"} -> :use_the_time
      {:ok, "wait"} -> :wait
      {:fallback, default} -> default
    end
  end

  # 边干边聊单轮写作：仅暴露 say 工具，不修改计划树、不阻塞执行层；支持按对话者与话题召回长期记忆。
  defp run_real_dialogue_reply(store, fact, obs, now, profile, cid) do
    case Map.get(profile, :outer_endpoint) do
      nil ->
        {:error, :missing_outer_endpoint}

      endpoint ->
        party? = is_map(fact.data) and fact.data["channel"] == "party"
        reply_tool_name = if party?, do: "party_say", else: "say"

        say_tools =
          profile
          |> Formats.outer_tools()
          |> Enum.filter(&(get_in(&1, ["function", "name"]) == reply_tool_name))

        recalled =
          recall_for_thinking(profile, cid, store, obs,
            lane: :interactive,
            focus_actor: fact.data["speaker_id"],
            focus_actor_name: fact.data["speaker_name"],
            focus_text: fact.data["text"]
          )

        system_prompt =
          "You are replying briefly while continuing your current task without stopping. " <>
            "Respond naturally in character using the #{reply_tool_name} tool once (reuse the speaker's conversation_id and target_id). " <>
            "If the exchange has naturally wrapped up or you already gave the same greeting/farewell, stay silent (do not call #{reply_tool_name}); avoid repeating stock phrasing verbatim. " <>
            "Do not claim to stop working or promise actions you have not planned."

        user_prompt =
          Render.mind(store, obs, now,
            persona: persona_text(profile),
            profile: profile,
            recalled: recalled
          ) <>
            "\n\nIncoming speech to answer while working: #{fact.text}"

        messages = [
          %{"role" => "system", "content" => system_prompt},
          %{"role" => "user", "content" => user_prompt}
        ]

        chat_opts = [
          lane: :interactive,
          operation: :mind_core_dialogue_reply,
          trigger: :answer_while_working,
          cid: cid,
          max_tokens: 512,
          reasoning_effort: "low",
          request: Map.get(profile, :request, &NpcServer.Http.request/2)
        ]

        case DeepSeek.chat_once(endpoint, messages, say_tools, chat_opts) do
          {:ok, %{tool_calls: [%{name: ^reply_tool_name, arguments: {:ok, args}} | _]}} ->
            {:ok, if(party?, do: Map.put(args, "channel", "party"), else: args)}

          {:ok, _} ->
            :silent

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp ask_real_jev_slot(profile, cid, fid, spec, listing, store, obs, now) do
    case Map.get(listing, :listed, []) do
      [] ->
        "none_fits"

      listed ->
        activities =
          listed
          |> Enum.map(fn item -> {item.key, item.text} end)
          |> Kernel.++([{"none_fits", "None of the listed options fits this intent."}])
          |> Map.new()

        jev_profile = %{
          instructions:
            "Choose the candidate key that best fills slot \"#{spec.slot}\" (sem=#{spec.sem}) for frame #{fid}, or choose none_fits.",
          activities: activities
        }

        situation =
          Render.jev_view(store, obs, now, persona: persona_text(profile), profile: profile)

        case ask_real_jev_choice(
               profile,
               cid,
               :mind_core_slot,
               jev_profile,
               situation,
               "none_fits"
             ) do
          {:ok, choice} -> choice
          {:fallback, default} -> default
        end
    end
  end

  defp ask_real_jev_tier(profile, cid, root_id, store, obs, now) do
    node = Map.get(store.tree, root_id)

    jev_profile = %{
      instructions:
        "Rate the urgency/importance tier of this plan item from 1 (low leisure) to 4 (critical survival/urgent).",
      activities: %{
        "1" => "Low priority leisure or optional idle activity.",
        "2" => "Normal routine work or everyday task.",
        "3" => "Important commitment, scheduled responsibility, or needed upkeep.",
        "4" => "Critical survival, urgent safety, or immediate social duty."
      }
    }

    situation =
      Render.jev_view(store, obs, now, persona: persona_text(profile), profile: profile) <>
        "\n\nPlan item #{root_id}: #{node && node.what} (why: #{node && node.why})"

    case ask_real_jev_choice(profile, cid, :mind_core_tier, jev_profile, situation, 2) do
      {:ok, choice} -> String.to_integer(choice)
      {:fallback, default} -> default
    end
  end

  # 统一走 `Jev.request_selection/4` + `Jev.top1/1`：同时支持 TypeSafe `:answers` 与 `:openai`，
  # 全量记录 `ModelUsage` 且不套 `verdict/3` 的 0.85 置信度硬门槛；异常或未知选项记告警并回退缺省值。
  defp ask_real_jev_choice(profile, cid, operation, jev_profile, situation, fallback) do
    case Map.get(profile, :jev) do
      nil ->
        {:fallback, fallback}

      endpoint ->
        req_fn = Map.get(profile, :request, &NpcServer.Http.request/2)
        payload = Jev.body(endpoint, jev_profile, situation)
        scope = %{cid: cid, operation: operation}

        case Jev.request_selection(endpoint, payload, scope, req_fn) do
          {:ok, response} ->
            case Jev.top1(response) do
              {:ok, choice, _confidence} ->
                if Map.has_key?(jev_profile.activities, choice) do
                  {:ok, choice}
                else
                  Logger.warning(
                    "npc_mind_core_jev_unknown_choice cid=#{inspect(cid)} op=#{operation} choice=#{inspect(choice)}"
                  )

                  {:fallback, fallback}
                end

              {:error, reason} ->
                Logger.warning(
                  "npc_mind_core_jev_malformed cid=#{inspect(cid)} op=#{operation} reason=#{inspect(reason)}"
                )

                {:fallback, fallback}
            end

          {:error, reason} ->
            Logger.warning(
              "npc_mind_core_jev_failed cid=#{inspect(cid)} op=#{operation} reason=#{inspect(reason)}"
            )

            {:fallback, fallback}
        end
    end
  end

  defp run_real_outer(
         store,
         reason,
         meta,
         obs,
         now,
         profile,
         cid,
         say_fn,
         query_fn,
         skip_recall?
       ) do
    case Map.get(profile, :outer_endpoint) do
      nil ->
        {:error, :missing_outer_endpoint, store, %{}}

      endpoint ->
        check_spend? = outer_check_spend?(profile)
        spend_fn = Map.get(profile, :spend_fn, &NpcServer.SpendBudget.background/0)

        case maybe_precheck_outer_spend(check_spend?, reason, spend_fn) do
          {:paused, pause_reason} ->
            {:error, {:spend_paused, pause_reason}, store, %{}}

          :ok ->
            lane = outer_lane(reason)

            recalled =
              if skip_recall? do
                []
              else
                recall_opts = [lane: lane] ++ outer_recall_focus(store, reason, meta)
                recall_for_thinking(profile, cid, store, obs, recall_opts)
              end

            mind_text =
              Render.mind(store, obs, now,
                persona: persona_text(profile),
                profile: profile,
                recalled: recalled,
                with_atoms: true
              )

            user_prompt =
              cond do
                reason == :slot_open and is_binary(meta[:frame_id]) ->
                  mind_text <> "\n\n" <> Render.slot_facts(store, meta[:frame_id])

                reason == :review ->
                  mind_text <> "\n\n" <> format_review_trigger(meta)

                reason == :idle_gap ->
                  mind_text <> "\n\n" <> format_idle_gap_trigger(meta, now)

                reason == :stuck and is_map(meta) ->
                  mind_text <> "\n\n" <> format_stuck_trigger(meta)

                true ->
                  mind_text <> "\n\nTrigger: #{reason}"
              end

            system_prompt = outer_system_prompt()

            DeepSeek.run_session(
              store,
              :outer,
              endpoint,
              system_prompt,
              user_prompt,
              Formats.outer_tools(profile),
              now: now,
              profile: profile,
              cid: cid,
              lane: lane,
              trigger: reason,
              check_spend: check_spend?,
              spend_fn: spend_fn,
              say_fn: say_fn,
              query_fn: query_fn,
              request: Map.get(profile, :request, &NpcServer.Http.request/2)
            )
        end
    end
  end

  # 表思考出站车道分流（对齐 Finch 两车道架构与 2026-12-04 10-NPC 实测）：
  # 仅玩家来话/在途补槽（:stop_and_think / :slot_open）走 :interactive（2s pool_timeout），
  # 其余自发后台规划（:review / :plan_empty / :stuck / :idle_gap）走 :background（30s pool_timeout），避免抢占玩家交互连接池。
  defp outer_lane(reason) when reason in [:stop_and_think, :slot_open], do: :interactive
  defp outer_lane(_autonomous), do: :background

  # 表思考中性英文系统提示词（P-plain）：阐明心智分节、工具契约及“思考期仅规划不直接改世界”边界。
  defp outer_system_prompt do
    """
    You are the outer thinking mind of a resident in a voxel world.
    Your message contains your current mind snapshot (stable context first, volatile current state last):
    - # Who I am, # Ways I know, # Basic actions the world provides, # What I know about this place, # Regions, # Sources, # Designs, # Understanding, # Journal
    - # My duties & ongoing concerns (fixed boot duties that cannot be closed, plus your self-chosen concerns with derived last-acted facts), # Today's schedule, # Plan items, # Active calls
    - # What I remember (recalled long-term subjective memories, if present), # Recent facts, and # Right now (time, position, vitals, injuries, nearby people, dialogue, balances)
    - When triggered by an open slot, # Open slot to fill lists the waiting item, slot, and candidates.

    Rules for acting:
    - During thinking, do NOT execute world-changing actions directly; plan them instead. Only read-only queries (look, survey, inspect, query_balances, read_catalog, find_route, find_places, recall_memory), say, and party_say run immediately during thinking.
    - party_say: when you belong to a Party (shown under # Right now), use party_say to coordinate with teammates at any distance without walking over; leave target_id null for a quiet status broadcast, or set target_id to a teammate's cid when you need a direct reply.
    - recall_memory: actively search your long-term episodic memory when something you see, hear, or think reminds you of past people, places, or promises (pass null for actor_id or place when not filtering).
    - add_concern / update_concern: maintain your self-chosen long-term directions, promises, or ongoing concerns (title and brief phase/context only — never steps, windows, or how). Fixed [duty: ...] items from boot cannot be modified or closed.
    - add_plan_item: create a todo (window: null), a schedule item (use window only for time-bound activities; use after for ordering dependencies), or a subgoal (parent). Every leaf item needs how (or subgoals added under it) to run; leaving a leaf with how: null only creates an unexecutable no_way placeholder. At night or after a long day awake, you can rest overnight by setting how: {"sleep_until": {"day": "tomorrow", "time": "06:00"}} (or {"day": "today", "time": "06:00"} after midnight); if you plan tonight's sleep earlier in the day (>12 game hours before wake-up), attach an evening window (e.g. 20:00-23:59) or not_before so it does not start immediately in daytime. Optionally pass for: "<duty_id or concern_id>" to link the item to a duty or active concern. Pass bindings: [] to let the runtime bind parameters, or [{"param": ..., "value": ...}] to pre-bind non-handle slots.
    - close_plan_item: close an item as done or given_up with a short note.
    - fill_slot: answer an open slot on a waiting plan item using pick ("v1".."vN") or direct values (never both). Runtime handle slots (target_handle, instance) are pick-only.
    - write_experience / retire_experience: author or retire reusable ways built from basic world actions, using {"$param": name} for parameters and {"$result": ref, "path": [...]} to pass step outputs.
    - add_command: queue a one-time ordered list of literal atomic calls without saving a way.
    - say: speak one line aloud right now. When replying to someone in an existing conversation, reuse their conversation_id and set target_id.
    - note_region, note_source, write_journal: record named column regions, 3D material sources, and journal notes for later thinking.

    Make the minimal updates needed, then stop calling tools and give a brief summary.
    """
    |> String.trim()
  end

  defp format_review_trigger(%{cause: :woke_up}),
    do:
      "Trigger: review (woke_up) — You just woke up. Review your duties, ongoing concerns, recent facts, and plans for the day."

  defp format_review_trigger(%{cause: :day_rollover}),
    do:
      "Trigger: review (day_rollover) — A new game day has begun without sleeping yesterday. Review your duties, ongoing concerns, and plans for today."

  defp format_review_trigger(%{cause: :cold_start}),
    do:
      "Trigger: review (cold_start) — You are starting fresh here. Review who you are, your duties, ongoing concerns, and what you mean to do."

  defp format_review_trigger(_meta), do: "Trigger: review"

  defp format_idle_gap_trigger(%{node_id: nid, what: what, until: until, gap_minutes: gap}, now) do
    "Trigger: idle_gap — It is #{format_game_time(now)}. You have no ready task right now; " <>
      "your next scheduled item is [#{nid}] \"#{what}\" at #{format_game_time(until)} (#{gap} minutes from now). " <>
      "Consider your duties, ongoing concerns, personal pastimes, neighbors, and rest: either plan something to do " <>
      "(including a short cozy daydream via daydream_or_rest if unwinding fits), " <>
      "or stop without adding ready items if waiting quietly fits better."
  end

  defp format_idle_gap_trigger(_meta, _now), do: "Trigger: idle_gap"

  defp format_stuck_trigger(%{root: root_id, triggers: triggers}) when is_list(triggers) do
    details =
      Enum.map_join(triggers, "; ", fn t ->
        reason_part = if t.reason != nil, do: " (#{t.reason})", else: ""
        "#{t.id}: #{t.state}#{reason_part}"
      end)

    no_way_ids =
      triggers
      |> Enum.filter(&(&1.state == :no_way))
      |> Enum.map(& &1.id)

    case no_way_ids do
      [] ->
        "Trigger: stuck — Plan root #{root_id} cannot proceed (#{details})."

      ids ->
        id_list = Enum.join(ids, ", ")

        "Trigger: stuck — Plan root #{root_id} cannot proceed (#{details}). " <>
          "Leaf item(s) #{id_list} have no way/calls and no subgoals (no_way), so they cannot execute as-is: " <>
          "either add executable subgoals under them, replace them with an executable plan item/command, or close them with close_plan_item."
    end
  end

  defp format_stuck_trigger(_meta), do: "Trigger: stuck"

  defp format_game_time(%{day: day, minute: minute}) do
    h = minute |> div(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    m = minute |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    "Day #{day} #{h}:#{m}"
  end

  defp run_real_inner(store, reason, obs, now, profile, cid) do
    case Map.get(profile, :inner_endpoint) || Map.get(profile, :outer_endpoint) do
      nil ->
        {:error, :missing_inner_endpoint, store, %{}}

      endpoint ->
        recalled = recall_for_thinking(profile, cid, store, obs, lane: :background)
        user_prompt = Render.inner_view(store, obs, now, recalled: recalled)

        system_prompt = inner_system_prompt(reason)

        inner_query_fn = fn
          "recall_memory", args ->
            Memory.query_memory(Memory.config(profile, cid), args,
              cid: cid,
              lane: :background
            )

          other, _args ->
            {:error, {:unknown_query, other}}
        end

        inner_opts =
          [
            now: now,
            profile: profile,
            cid: cid,
            trigger: reason,
            query_fn: inner_query_fn,
            check_spend: true,
            spend_fn: Map.get(profile, :spend_fn, &NpcServer.SpendBudget.background/0),
            request: Map.get(profile, :request, &NpcServer.Http.request/2)
          ]
          |> maybe_put_daydream_effort(reason, endpoint)

        DeepSeek.run_session(
          store,
          :inner,
          endpoint,
          system_prompt,
          user_prompt,
          Formats.inner_tools(),
          inner_opts
        )
    end
  end

  # 白天短发呆（:daydream）频次高于过夜入睡，在未显式配置 NPC_MIND_CORE_INNER_EFFORT 时缺省用 "low"，避免反复高档思考烧额度。
  defp maybe_put_daydream_effort(opts, :daydream, endpoint) do
    if Map.get(endpoint, :reasoning_effort) == nil do
      Keyword.put(opts, :reasoning_effort, "low")
    else
      opts
    end
  end

  defp maybe_put_daydream_effort(opts, _reason, _endpoint), do: opts

  # 里思考按触发语境（睡眠反思 / 白天短发呆反思）区分系统提示，严格遵守 U-17（仅可沉淀理解或评估/退役方式，不可改计划树）。
  defp inner_system_prompt(:daydream) do
    "You are the quiet reflective inner mind of an NPC resident taking a brief daytime daydream or cozy pause. " <>
      "Reflect on what has happened since your last reflection and optionally use recall_memory to connect past memories. " <>
      "Plain-text replies are NOT saved; to record insights, ongoing context, or lessons learned (especially if understanding is still empty), call write_understanding, and optionally call evaluate_experience to evaluate or retire ways. Do not invent plans."
  end

  defp inner_system_prompt(_sleep_or_other) do
    "You are the reflective inner mind of an NPC resident during sleep. " <>
      "Review recent facts and ways, optionally use recall_memory to check past patterns, call write_understanding to persist your updated understanding (plain text is not saved), and call evaluate_experience when a way deserves evaluation or retirement."
  end

  # ---------------------------------------------------------------- Store 合并与持久化

  # 合并表思考结果回实时 Store：仅写表思考拥有权限的栏位并重放新增 :said 事实；
  # 严格保留并发 :inner 独占写入的 understanding / way_judgments，对共享栏位 experiences 做三路合并（修 2026-12-04 竞态丢写）。
  defp merge_outer_store(live, snapshot, updated) do
    new_said_facts =
      Enum.filter(updated.facts, fn f ->
        f.id > snapshot.seq.fact and f.kind == :said
      end)

    merged_seq = %{
      schedule: max(live.seq.schedule, updated.seq.schedule),
      todo: max(live.seq.todo, updated.seq.todo),
      subgoal: max(live.seq.subgoal, updated.seq.subgoal),
      command: max(live.seq.command, updated.seq.command),
      frame: live.seq.frame,
      fact: live.seq.fact,
      concern: max(Map.get(live.seq, :concern, 0), Map.get(updated.seq, :concern, 0)),
      order: max(live.seq.order, updated.seq.order)
    }

    base = %{
      live
      | version: max(live.version, updated.version) + 1,
        tree: updated.tree,
        not_before_planned: updated.not_before_planned,
        experiences:
          merge_experiences_3way(live.experiences, snapshot.experiences, updated.experiences),
        diary: updated.diary,
        regions_noted: updated.regions_noted,
        sources_noted: updated.sources_noted,
        concerns: updated.concerns,
        slot_answers: updated.slot_answers,
        seq: merged_seq
    }

    Enum.reduce(new_said_facts, base, fn f, acc ->
      Store.commit!(acc, :outer, :append_fact, %{
        kind: :said,
        text: f.text,
        at: f.at,
        data: f.data
      })
    end)
  end

  defp merge_inner_store(live, snapshot, updated) do
    %{
      live
      | version: max(live.version, updated.version) + 1,
        understanding: updated.understanding,
        experiences:
          merge_experiences_3way(live.experiences, snapshot.experiences, updated.experiences),
        way_judgments: updated.way_judgments
    }
  end

  # experiences 同时允许 :outer（write_experience）与 :inner（evaluate_experience 退役）写入；
  # 按相对 snapshot 的差集三路合并，避免并发完成时互相覆盖。
  defp merge_experiences_3way(live_exp, snap_exp, updated_exp) do
    Enum.reduce(updated_exp, live_exp, fn {name, exp}, acc ->
      if Map.get(snap_exp, name) == exp, do: acc, else: Map.put(acc, name, exp)
    end)
  end

  defp advance_inner_cursor_to_tip(%Store{seq: %{fact: tip}, inner_cursor: cur} = store)
       when tip > cur do
    Store.commit!(store, :inner, :advance_inner_cursor, %{to: tip})
  end

  defp advance_inner_cursor_to_tip(store), do: store

  defp fresh_store(profile) do
    base = Store.new(experiences: G0.experiences())

    with_boot =
      if Map.has_key?(profile, :boot) or Map.has_key?(profile, :known) or
           Map.has_key?(profile, :designs) or Map.has_key?(profile, :regions) or
           Map.has_key?(profile, :roles) do
        boot =
          Map.get(profile, :boot, %{})
          |> Map.put_new(:known, Map.get(profile, :known, ""))
          |> Map.put_new(:designs, Map.get(profile, :designs, []))
          |> Map.put_new(:regions, Map.get(profile, :regions, []))
          |> Map.put_new(:roles, Map.get(profile, :roles, []))
          |> Map.put_new(:scene_id, Map.get(profile, :scene_id))

        Store.commit!(base, :boot, :set_boot, boot)
      else
        base
      end

    seed_initial_concerns(with_boot, Map.get(profile, :concerns, []))
  end

  # 开局将角色注册声明的初始 concerns 经唯一合法写者 :accept 写入 Store.concerns，
  # 具备与运行期 add_concern 完全一致的契约，NPC 仍可自由更新、结项、放弃或新增。
  defp seed_initial_concerns(store, concerns) when is_list(concerns) and concerns != [] do
    init_at = %{day: 1, minute: 0}

    Enum.reduce(concerns, store, fn raw, acc ->
      {:ok, spec} = Store.validate_initial_concern(raw)

      payload =
        %{title: spec.title, note: spec.note, status: spec.status, at: init_at}
        |> then(fn p -> if spec.id != nil, do: Map.put(p, :id, spec.id), else: p end)

      Store.commit!(acc, :accept, :add_concern, payload)
    end)
  end

  defp seed_initial_concerns(store, _concerns), do: store

  defp resolve_memory_store(profile) do
    case Map.get(profile, :memory_store) do
      nil ->
        if Process.whereis(DataService.Repo) != nil, do: DataService.NpcMemory, else: nil

      adapter ->
        adapter
    end
  end

  defp maybe_lazy_load(%{loaded?: true, cid: cid} = state, _obs) when is_integer(cid), do: state

  defp maybe_lazy_load(state, obs) do
    cid = state.cid || get_in(obs, [:self, :entity_id])

    cond do
      not is_integer(cid) ->
        state

      state.loaded? or state.memory_store == nil ->
        %{state | cid: cid, loaded?: true}

      true ->
        case load_persisted_store(state.memory_store, cid) do
          {:ok, restored, loaded_version} ->
            %{
              state
              | cid: cid,
                store: restored,
                loaded?: true,
                persisted_version: loaded_version
            }

          :none ->
            %{state | cid: cid, loaded?: true}
        end
    end
  end

  defp load_persisted_store(adapter, cid) do
    raw =
      try do
        case adapter do
          %{load: load_fn} when is_function(load_fn, 1) -> load_fn.(cid)
          pid when is_pid(pid) -> Agent.get(pid, &Map.get(&1, cid))
          mod when is_atom(mod) -> mod.get(cid, @memory_kind, @memory_key)
          _ -> nil
        end
      rescue
        error ->
          Logger.warning(
            "npc_mind_core_load_failed cid=#{cid} error=#{inspect(error.__struct__)}"
          )

          nil
      end

    case raw do
      nil ->
        :none

      {:ok, %{} = map} ->
        decode_loaded_store(map, cid)

      %{} = map ->
        decode_loaded_store(map, cid)

      _ ->
        :none
    end
  end

  defp decode_loaded_store(map, cid) do
    case Store.from_map(map) do
      {:ok, store} ->
        loaded_version = store.version
        {:ok, reconcile_restored_store(store, cid), loaded_version}

      {:error, reason} ->
        Logger.warning("npc_mind_core_corrupt_store cid=#{cid} reason=#{inspect(reason)}")
        :none
    end
  end

  # 冷重启加载信任边界：进程重启后内存中的 L1 executor 与异步表思考 worker 均已不存在，
  # 必须在此一次性将持久化中遗留的 :running 帧归位为 :suspended（step 归零）并清理失联的 awaiting_thought，
  # 避免首拍恢复时因单槽残留触发 :slot_busy 永久崩溃循环或无限等待已消失的 worker。
  defp reconcile_restored_store(%Store{} = store, cid) do
    store =
      case Store.active_frame(store) do
        %{id: fid, progress: prog} ->
          at = (prog && prog.updated_at) || %{day: 1, minute: 0}

          Logger.warning(
            "npc_mind_core_reconciled_orphaned_frame cid=#{inspect(cid)} frame=#{fid}"
          )

          Store.commit!(store, :slot, :suspend_frame, %{
            frame_id: fid,
            step: 0,
            updated_at: at
          })

        nil ->
          store
      end

    case store.awaiting_thought do
      %{reason: reason, requested_at: req_at} ->
        at = req_at || %{day: 1, minute: 0}

        Logger.warning(
          "npc_mind_core_reconciled_orphaned_thought cid=#{inspect(cid)} reason=#{inspect(reason)}"
        )

        {reconciled, _actions} = Decide.apply_outer_finished(store, {:error, :restarted}, at)
        reconciled

      nil ->
        store
    end
  end

  defp persist_if_changed(%{memory_store: nil} = state), do: state
  defp persist_if_changed(%{cid: nil} = state), do: state

  defp persist_if_changed(%{store: %{version: v}, persisted_version: v} = state), do: state

  defp persist_if_changed(state) do
    encoded = Store.to_map(state.store)

    try do
      case state.memory_store do
        %{save: save_fn} when is_function(save_fn, 2) ->
          save_fn.(state.cid, encoded)

        pid when is_pid(pid) ->
          Agent.update(pid, &Map.put(&1, state.cid, encoded))

        mod when is_atom(mod) ->
          mod.put(state.cid, @memory_kind, @memory_key, encoded)
      end

      %{state | persisted_version: state.store.version}
    rescue
      error ->
        Logger.warning(
          "npc_mind_core_save_failed cid=#{state.cid} error=#{inspect(error.__struct__)}"
        )

        state
    end
  end

  # ---------------------------------------------------------------- 感知差分、定时器与辅助函数

  defp diff_nearby_people(state, obs, now) do
    self_cid = state.cid || get_in(obs, [:self, :entity_id])
    entities = Map.get(obs, :entities) || Map.get(obs, :people) || []

    by_id =
      entities
      |> Enum.reject(fn e -> field(e, :entity_id) == self_cid end)
      |> Map.new(fn e -> {field(e, :entity_id), e} end)

    curr_ids = MapSet.new(Map.keys(by_id))

    case state.nearby_people do
      nil ->
        {%{state | nearby_people: curr_ids}, 0}

      prev_ids ->
        entered = MapSet.difference(curr_ids, prev_ids) |> Enum.sort()
        left = MapSet.difference(prev_ids, curr_ids) |> Enum.sort()

        store1 =
          Enum.reduce(entered, state.store, fn id, acc ->
            person = Map.fetch!(by_id, id)
            name = field(person, :name)
            label = if is_binary(name) and name != "", do: name, else: "actor #{id}"

            # 仅真人玩家进入视野触发即时 Jev 判停（迎新/交互）；NPC 同伴或路人 NPC 进出视野只记事实（judged: true），
            # 避免多 NPC 聚居地反复互相走近走远产生大量无意义 Jev 调用。
            Store.commit!(acc, :slot, :append_fact, %{
              kind: :world_event,
              text: "#{label} (actor #{id}) appeared nearby.",
              at: now,
              judged: npc_entity?(person),
              data: %{"event" => "person_entered", "entity_id" => id, "name" => label}
            })
          end)

        store2 =
          Enum.reduce(left, store1, fn id, acc ->
            # 人物离开视野只记事实（judged: true），无需为离开事件单独付费唤醒 Jev。
            Store.commit!(acc, :slot, :append_fact, %{
              kind: :world_event,
              text: "Actor #{id} left nearby.",
              at: now,
              judged: true,
              data: %{"event" => "person_left", "entity_id" => id}
            })
          end)

        {%{state | nearby_people: curr_ids, store: store2}, length(entered) + length(left)}
    end
  end

  defp npc_entity?(person) when is_map(person),
    do: field(person, :kind) in [:npc, "npc", 1]

  defp schedule_next_timer(state) do
    queue_target = QueueView.next_timer(state.store, state.now)
    target = earliest_timer_target(queue_target, stuck_gate_timer_target(state))

    cond do
      target == state.timer_target and state.timer_ref != nil ->
        state

      target == nil ->
        if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
        %{state | timer_ref: nil, timer_target: nil}

      true ->
        if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
        diff_min = max(1, Store.to_game_minute(target) - Store.to_game_minute(state.now))
        delay_ms = max(1, round(diff_min * timer_scale_ms(state.profile)))
        token = state.timer_token + 1
        ref = Process.send_after(state.owner, {:mind_core_timer, {:queue, token}}, delay_ms)
        %{state | timer_ref: ref, timer_token: token, timer_target: target}
    end
  end

  defp cancel_wait_timer(%{wait_timer_ref: nil} = state), do: state

  defp cancel_wait_timer(%{wait_timer_ref: ref} = state) do
    Process.cancel_timer(ref)
    %{state | wait_timer_ref: nil}
  end

  # 表思考出错、崩溃或无进展时的指数退避（防 60Hz 观测循环引发 API 重试风暴；HTTP 402 余额不足用长退避并暂跳过召回）。
  defp enter_outer_backoff(state, reason) do
    if state.outer_retry_ref, do: Process.cancel_timer(state.outer_retry_ref)
    failures = state.outer_failures + 1
    billing? = billing_error?(reason)

    {base_ms, max_ms} =
      if billing? do
        {Map.get(state.profile, :billing_retry_base_ms, @default_billing_retry_base_ms),
         Map.get(state.profile, :max_billing_retry_ms, @max_billing_retry_ms)}
      else
        {Map.get(state.profile, :outer_retry_base_ms, @default_outer_retry_base_ms),
         @max_outer_retry_ms}
      end

    delay_ms = min(max_ms, base_ms * Integer.pow(2, min(failures - 1, 10)))
    until_ms = System.monotonic_time(:millisecond) + delay_ms
    token = state.outer_retry_token + 1
    ref = Process.send_after(state.owner, {:mind_core_timer, {:outer_retry, token}}, delay_ms)

    Logger.info(
      "npc_mind_core_outer_backoff cid=#{inspect(state.cid)} failures=#{failures} backoff_ms=#{delay_ms} billing=#{billing?} reason=#{inspect(reason)}"
    )

    %{
      state
      | outer_failures: failures,
        outer_backoff_until_ms: until_ms,
        outer_retry_ref: ref,
        outer_retry_token: token,
        outer_billing_paused?: billing?
    }
  end

  defp clear_outer_backoff(state) do
    if state.outer_retry_ref, do: Process.cancel_timer(state.outer_retry_ref)

    %{
      state
      | outer_failures: 0,
        outer_backoff_until_ms: nil,
        outer_retry_ref: nil,
        outer_billing_paused?: false
    }
  end

  defp billing_error?({402, _}), do: true
  defp billing_error?(:insufficient_balance), do: true
  defp billing_error?({:spend_paused, _}), do: true
  defp billing_error?(_), do: false

  defp outer_check_spend?(profile) when is_map(profile) do
    Map.get(profile, :check_spend, is_function(Map.get(profile, :spend_fn), 0)) == true
  end

  defp maybe_precheck_outer_spend(true, reason, spend_fn) when is_function(spend_fn, 0) do
    if DeepSeek.spontaneous_outer_trigger?(reason) do
      case spend_fn.() do
        :open -> :ok
        {:paused, pause_reason} -> {:paused, pause_reason}
        other -> {:paused, other}
      end
    else
      :ok
    end
  end

  defp maybe_precheck_outer_spend(_, _, _), do: :ok

  # 计划树实质进展判据：新增至少一条带 how/calls 的可执行计划项，或关闭至少一条既有节点（写日记/记区域不算进展）。
  defp plan_tree_progressed?(%Store{tree: before_tree}, %Store{tree: after_tree}) do
    added_actionable? =
      Enum.any?(after_tree, fn {id, node} ->
        not Map.has_key?(before_tree, id) and (node.how != nil or node.calls != nil)
      end)

    closed_any? =
      Enum.any?(before_tree, fn {id, prev} ->
        prev.closed_outcome == nil and
          case Map.get(after_tree, id) do
            %{closed_outcome: outcome} when outcome != nil -> true
            _ -> false
          end
      end)

    added_actionable? or closed_any?
  end

  defp plan_empty_suppressed?(%{plan_empty_settled_sig: nil}), do: false

  defp plan_empty_suppressed?(%{plan_empty_settled_sig: sig, store: store}) do
    plan_empty_wake_signature(store) == sig
  end

  defp plan_empty_wake_signature(%Store{} = store) do
    closed_count = Enum.count(store.tree, fn {_id, n} -> n.closed_outcome != nil end)

    last_external_fact_id =
      store.facts
      |> Enum.reverse()
      |> Enum.find_value(0, fn f ->
        if f.kind in [:said, :stuck, :review], do: nil, else: f.id
      end)

    {map_size(store.tree), closed_count, last_external_fact_id}
  end

  # P1 #1 转空边界签名：仅在执行新帧（last_run 变更）、计划树变更（增删/关闭节点）或最早等待日程变更时刷新；
  # 路人走过等被判 :carry_on 的普通外部事件不打断同一转空段的静等抑制。
  defp idle_gap_suppressed?(%{idle_gap_settled_sig: nil}), do: false

  defp idle_gap_suppressed?(state) do
    qv = QueueView.compute(state.store, state.now)
    idle_gap_suppressed?(state, qv)
  end

  defp idle_gap_suppressed?(%{idle_gap_settled_sig: nil}, _qv), do: false
  defp idle_gap_suppressed?(_state, %{idle_gap_next: nil}), do: false

  defp idle_gap_suppressed?(%{idle_gap_settled_sig: {:outer, _, _, _} = sig, store: store}, _qv) do
    idle_gap_outer_sig(store) == sig
  end

  defp idle_gap_suppressed?(%{idle_gap_settled_sig: sig, store: store}, %{idle_gap_next: gap}) do
    idle_gap_boundary_sig(store, gap) == sig
  end

  defp idle_gap_outer_sig(%Store{} = store) do
    closed_count = Enum.count(store.tree, fn {_id, n} -> n.closed_outcome != nil end)
    {:outer, store.last_run, map_size(store.tree), closed_count}
  end

  defp idle_gap_boundary_sig(%Store{} = store, %{node_id: node_id, until: until}) do
    closed_count = Enum.count(store.tree, fn {_id, n} -> n.closed_outcome != nil end)

    {:wait, node_id, Store.to_game_minute(until), store.last_run, map_size(store.tree),
     closed_count}
  end

  # 2c 外部事实进展不变量：没有新外部事实（来话/受击/身体变化/世界事件/醒来/动作完成/姿态格/局部碰撞修订/世界 seq/余额变化）
  # 时，不为同一阻碍键再次付费唤醒 :stuck outer。改树、换节点名、关旧建新不构成外部事实。
  # 为防止安静角落零外部事件时跨日静默冻结（2026-12-04 48h 体检暴露的 18h/7.6h 停摆），门禁同时受有界游戏分钟 TTL 与自然换日约束。
  defp maybe_record_stuck_blocking_key(state, true, key) when key != nil do
    keys = MapSet.put(state.stuck_blocked_keys, key)
    wm = external_watermark(state)
    expires_at = Store.to_game_minute(state.now) + stuck_gate_ttl_minutes(state.profile)

    Logger.info(
      "npc_mind_core_stuck_key_recorded cid=#{inspect(state.cid)} keys=#{MapSet.size(keys)} key=#{inspect(key)} ttl_min=#{stuck_gate_ttl_minutes(state.profile)}"
    )

    %{
      state
      | stuck_blocked_keys: keys,
        stuck_external_watermark: wm,
        stuck_gate_expires_at: expires_at
    }
  end

  defp maybe_record_stuck_blocking_key(state, _, _), do: state

  defp maybe_clear_stuck_gate_on_review(%{stuck_blocked_keys: keys} = state, :review) do
    if MapSet.size(keys) > 0 do
      Logger.info(
        "npc_mind_core_stuck_gate_cleared cid=#{inspect(state.cid)} prev_keys=#{MapSet.size(keys)} reason=review"
      )

      %{
        state
        | stuck_blocked_keys: MapSet.new(),
          stuck_external_watermark: external_watermark(state),
          stuck_gate_expires_at: nil
      }
    else
      state
    end
  end

  defp maybe_clear_stuck_gate_on_review(state, _reason), do: state

  defp refresh_stuck_gate(%{stuck_blocked_keys: keys} = state) do
    if MapSet.size(keys) == 0 do
      state
    else
      wm = external_watermark(state)
      now_min = Store.to_game_minute(state.now)
      expired? = state.stuck_gate_expires_at != nil and now_min >= state.stuck_gate_expires_at

      cond do
        state.stuck_external_watermark != nil and wm != state.stuck_external_watermark ->
          Logger.info(
            "npc_mind_core_stuck_gate_cleared cid=#{inspect(state.cid)} prev_keys=#{MapSet.size(keys)} reason=watermark"
          )

          %{
            state
            | stuck_blocked_keys: MapSet.new(),
              stuck_external_watermark: wm,
              stuck_gate_expires_at: nil
          }

        expired? ->
          Logger.info(
            "npc_mind_core_stuck_gate_cleared cid=#{inspect(state.cid)} prev_keys=#{MapSet.size(keys)} reason=ttl_expired"
          )

          %{
            state
            | stuck_blocked_keys: MapSet.new(),
              stuck_external_watermark: wm,
              stuck_gate_expires_at: nil
          }

        true ->
          state
      end
    end
  end

  defp stuck_gate_ttl_minutes(profile) when is_map(profile) do
    case Map.get(profile, :stuck_gate_ttl_minutes) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_stuck_gate_ttl_minutes
    end
  end

  defp stuck_gate_ttl_minutes(_), do: @default_stuck_gate_ttl_minutes

  defp stuck_gate_timer_target(%{stuck_blocked_keys: keys, stuck_gate_expires_at: exp})
       when is_integer(exp) do
    if MapSet.size(keys) > 0 do
      %{day: div(exp, 1440) + 1, minute: rem(exp, 1440), kind: :stuck_gate_ttl}
    else
      nil
    end
  end

  defp stuck_gate_timer_target(_), do: nil

  defp earliest_timer_target(nil, b), do: b
  defp earliest_timer_target(a, nil), do: a

  defp earliest_timer_target(a, b) do
    if Store.to_game_minute(a) <= Store.to_game_minute(b), do: a, else: b
  end

  defp stuck_suppressed?(state, qv) do
    qv.stuck_roots != [] and
      Enum.all?(qv.stuck_roots, fn sr ->
        key = stuck_blocking_key(state.store, state.observation, sr)
        key != nil and MapSet.member?(state.stuck_blocked_keys, key)
      end)
  end

  defp external_watermark(%__MODULE__{store: store, observation: obs, now: now}) do
    last_external_fact_id =
      store.facts
      |> Enum.reverse()
      |> Enum.find_value(0, fn f ->
        cond do
          f.kind in [:heard, :hit, :projectile_hit, :body_changed, :world_event, :woke_up] ->
            f.id

          f.kind == :outcome and get_in(f.data || %{}, ["status"]) == "completed" ->
            f.id

          true ->
            nil
        end
      end)

    %{
      last_external_fact_id: last_external_fact_id,
      pose_cell: observation_pose_cell(obs),
      world_seq: observation_world_seq(obs),
      balances: observation_balances_sig(obs),
      day: Map.get(now || %{}, :day)
    }
  end

  defp stuck_blocking_key(%Store{} = store, obs, %{triggers: triggers}) when is_list(triggers) do
    failures =
      triggers
      |> Enum.map(fn t -> {trigger_action_class(store, t), t.state, t.reason} end)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      failures: failures,
      cell: observation_pose_cell(obs),
      world_seq: observation_world_seq(obs)
    }
  end

  defp stuck_blocking_key(_store, _obs, _meta), do: nil

  defp trigger_action_class(store, %{id: nid}) do
    case Map.get(store.tree, nid) do
      %{kind: :command, calls: [first | _]} when is_map(first) ->
        atom = Map.get(first, :atom) || Map.get(first, "atom")
        "command:#{atom}"

      %{how: %{way: way}} when is_binary(way) ->
        "way:#{way}"

      %{kind: kind} when is_atom(kind) ->
        "kind:#{kind}"

      _ ->
        "unknown"
    end
  end

  defp trigger_action_class(_store, _trigger), do: "unknown"

  defp observation_pose_cell(obs) when is_map(obs) do
    case extract_position(obs) do
      {x, y, z} when is_number(x) and is_number(y) and is_number(z) ->
        {floor(x), floor(y), floor(z)}

      _ ->
        nil
    end
  end

  defp observation_pose_cell(_), do: nil

  # 优先消费本窗口局部碰撞几何修订号（collision_revision：仅在本窗口实际发生碰撞变更时递增），
  # 缺省回退到通用 world_seq / world.seq（兼容单测合成 obs）。
  defp observation_world_seq(obs) when is_map(obs) do
    Map.get(obs, :collision_revision) || Map.get(obs, "collision_revision") ||
      Map.get(obs, :world_seq) || Map.get(obs, "world_seq") ||
      case Map.get(obs, :world) || Map.get(obs, "world") do
        %{} = w -> Map.get(w, :seq) || Map.get(w, "seq")
        _ -> nil
      end
  end

  defp observation_world_seq(_), do: nil

  defp observation_balances_sig(obs) when is_map(obs) do
    case Map.get(obs, :balances) || Map.get(obs, "balances") do
      list when is_list(list) ->
        list
        |> Enum.map(fn
          %{material: m, balance: b} -> {m, b}
          %{"material" => m, "balance" => b} -> {m, b}
          other -> other
        end)
        |> Enum.sort()

      _ ->
        nil
    end
  end

  defp observation_balances_sig(_), do: nil

  defp remaining_outer_backoff_ms(%{outer_backoff_until_ms: nil}), do: nil

  defp remaining_outer_backoff_ms(%{outer_backoff_until_ms: until_ms}) do
    rem_ms = until_ms - System.monotonic_time(:millisecond)
    if rem_ms > 0, do: rem_ms, else: nil
  end

  defp in_outer_backoff?(state), do: remaining_outer_backoff_ms(state) != nil

  # 无人在线慢建设节拍：当配置了冷却时间且全服在线真人玩家数为 0 时，两次自发表思考之间保持冷却间隔；
  # 一旦有真人玩家上线，下一帧观察立即清零冷却并恢复全速；已排队的物理动作与玩家对话不受影响。
  defp unattended_outer_cooldown_ms(profile) when is_map(profile) do
    case Map.get(profile, :unattended_outer_cooldown_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> positive_int_env("NPC_UNATTENDED_OUTER_COOLDOWN_MS", 0)
    end
  end

  defp unattended_outer_cooldown_ms(_), do: 0

  defp human_online_count(profile) when is_map(profile) do
    case Map.get(profile, :human_online_fn) do
      fun when is_function(fun, 0) -> fun.()
      _ -> WorldServer.Session.online_human_count()
    end
  end

  defp human_online_count(_), do: WorldServer.Session.online_human_count()

  defp maybe_enter_unattended_pace(state, trigger_reason) do
    cooldown_ms = unattended_outer_cooldown_ms(state.profile)

    cond do
      cooldown_ms <= 0 ->
        state

      not DeepSeek.spontaneous_outer_trigger?(trigger_reason) ->
        state

      human_online_count(state.profile) > 0 ->
        clear_unattended_pace(state)

      true ->
        if state.unattended_pace_ref, do: Process.cancel_timer(state.unattended_pace_ref)
        until_ms = System.monotonic_time(:millisecond) + cooldown_ms
        token = state.unattended_pace_token + 1

        ref =
          Process.send_after(
            state.owner,
            {:mind_core_timer, {:unattended_pace, token}},
            cooldown_ms
          )

        Logger.info(
          "npc_mind_core_unattended_pace cid=#{inspect(state.cid)} trigger=#{inspect(trigger_reason)} cooldown_ms=#{cooldown_ms}"
        )

        %{
          state
          | unattended_pace_until_ms: until_ms,
            unattended_pace_ref: ref,
            unattended_pace_token: token
        }
    end
  end

  defp maybe_resume_unattended_pace(%{unattended_pace_until_ms: nil} = state), do: state

  defp maybe_resume_unattended_pace(state) do
    humans = human_online_count(state.profile)

    if humans > 0 do
      Logger.info(
        "npc_mind_core_unattended_pace_resumed cid=#{inspect(state.cid)} humans=#{humans}"
      )

      clear_unattended_pace(state)
    else
      state
    end
  end

  defp clear_unattended_pace(state) do
    if state.unattended_pace_ref, do: Process.cancel_timer(state.unattended_pace_ref)
    %{state | unattended_pace_until_ms: nil, unattended_pace_ref: nil}
  end

  defp remaining_unattended_pace_ms(%{unattended_pace_until_ms: nil}), do: nil

  defp remaining_unattended_pace_ms(%{unattended_pace_until_ms: until_ms, profile: profile}) do
    if human_online_count(profile) > 0 do
      nil
    else
      rem_ms = until_ms - System.monotonic_time(:millisecond)
      if rem_ms > 0, do: rem_ms, else: nil
    end
  end

  defp in_unattended_pace?(state), do: remaining_unattended_pace_ms(state) != nil

  defp positive_int_env(name, default) do
    case System.get_env(name) do
      raw when is_binary(raw) ->
        case Integer.parse(String.trim(raw)) do
          {n, ""} when n > 0 -> n
          _ -> default
        end

      _ ->
        default
    end
  end

  # ---------------------------------------------------------------- 长期记忆（Hindsight）后台写入与按处境召回

  defp recall_for_thinking(profile, cid, store, obs, opts) do
    # 尚未向 Hindsight 写入过任何经历的新建角色库尚不存在，跳过无意义的 404 召回；冷重启后游标 > 0 立即正常召回。
    if store.retain_cursor == 0 and store.retain_diary_cursor == 0 and
         not Keyword.get(opts, :force_recall, false) do
      []
    else
      case Memory.recall(Memory.config(profile, cid), store, obs, opts) do
        {:ok, %{items: items}} -> items
        {:disabled, []} -> []
      end
    end
  end

  # 按当下触发源与在途任务提取情景回忆线索（说话者 / 绑定人物、目标区域、来话或当前待办主题）。
  defp outer_recall_focus(store, reason, meta) do
    recent_heard =
      store.facts
      |> Enum.reverse()
      |> Enum.find(&(&1.kind == :heard))

    cond do
      reason in [:heard, :stop_and_think] and recent_heard != nil ->
        [
          focus_actor: recent_heard.data["speaker_id"],
          focus_actor_name: recent_heard.data["speaker_name"],
          focus_text: recent_heard.data["text"]
        ]

      reason == :slot_open and is_map(meta) and is_binary(meta[:frame_id]) ->
        frame_recall_focus(store, Map.get(store.frame_binding, meta[:frame_id]))

      reason == :review ->
        review_recall_focus(store)

      true ->
        case Store.active_frame(store) do
          %{id: fid} ->
            frame_recall_focus(store, Map.get(store.frame_binding, fid))

          nil ->
            open_node_recall_focus(store)
        end
    end
  end

  defp frame_recall_focus(_store, nil), do: []

  defp frame_recall_focus(store, frame) do
    node = Map.get(store.tree, frame.node)
    bound = frame.bound || %{}
    slot = get_in(frame.pending_slot || %{}, ["slot"])

    text =
      case node do
        %{what: what, why: why} ->
          base = if is_binary(why) and why != "", do: "#{what} — #{why}", else: what
          if is_binary(slot) and slot != "", do: "#{base} (open slot: #{slot})", else: base

        _ ->
          nil
      end

    actor = extract_bound_actor(bound)
    place = extract_bound_place(bound, store)

    []
    |> then(fn acc ->
      if is_integer(actor), do: Keyword.put(acc, :focus_actor, actor), else: acc
    end)
    |> then(fn acc ->
      if is_binary(place), do: Keyword.put(acc, :focus_place, place), else: acc
    end)
    |> then(fn acc ->
      if is_binary(text) and text != "", do: Keyword.put(acc, :focus_text, text), else: acc
    end)
  end

  defp review_recall_focus(store) do
    titles =
      store
      |> Store.directions()
      |> Enum.take(4)
      |> Enum.map(& &1.title)

    case titles do
      [] -> open_node_recall_focus(store)
      list -> [focus_text: Enum.join(list, "; ")]
    end
  end

  defp open_node_recall_focus(store) do
    open_root =
      store.tree
      |> Map.values()
      |> Enum.filter(fn n -> n.parent == nil and Store.closed_by(store, n.id) == nil end)
      |> Enum.sort_by(fn n -> {-Map.get(store.tier, n.id, 2), n.order} end)
      |> List.first()

    case open_root do
      %{what: what, why: why} ->
        text = if is_binary(why) and why != "", do: "#{what} — #{why}", else: what
        if is_binary(text) and text != "", do: [focus_text: text], else: []

      nil ->
        []
    end
  end

  defp extract_bound_actor(bound) when is_map(bound) do
    Enum.find_value(bound, fn
      {_k, %{"actor_id" => id}} when is_integer(id) and id > 0 -> id
      {_k, %{"entity_id" => id}} when is_integer(id) and id > 0 -> id
      {"person", id} when is_integer(id) and id > 0 -> id
      {"target_id", id} when is_integer(id) and id > 0 -> id
      _ -> nil
    end)
  end

  defp extract_bound_place(bound, %Store{regions_noted: regions}) when is_map(bound) do
    Enum.find_value(bound, fn
      {_k, %{"region" => %{"name" => name}}} when is_binary(name) ->
        if Map.has_key?(regions, name), do: name, else: nil

      {_k, val} when is_binary(val) ->
        if Map.has_key?(regions, val), do: val, else: nil

      _ ->
        nil
    end)
  end

  defp maybe_schedule_memory_retain(state, force?) do
    case Memory.config(state.profile, state.cid) do
      nil ->
        state

      cfg ->
        cond do
          state.workers.memory != nil ->
            state

          not force? and in_memory_backoff?(state) ->
            state

          true ->
            obs = render_observe_snapshot(state)
            names = observation_actor_names(obs)
            pos = extract_position(obs)

            case Memory.pending_episodes(state.store, state.cid, position: pos, names: names) do
              {[], _, _} ->
                state

              {episodes, next_fc, next_dc} ->
                batch_min =
                  Map.get(
                    state.profile,
                    :retain_batch_min,
                    positive_int_env("NPC_RETAIN_BATCH_MIN", @default_retain_batch_min)
                  )

                default_batch_chars =
                  max(@default_retain_batch_chars, batch_min * @default_retain_chars_per_episode)

                batch_chars =
                  Map.get(
                    state.profile,
                    :retain_batch_chars,
                    positive_int_env("NPC_RETAIN_BATCH_CHARS", default_batch_chars)
                  )

                debounce_ms =
                  Map.get(
                    state.profile,
                    :retain_debounce_ms,
                    positive_int_env("NPC_RETAIN_DEBOUNCE_MS", @default_retain_debounce_ms)
                  )

                total_chars =
                  Enum.reduce(episodes, 0, fn ep, acc -> acc + byte_size(ep["text"] || "") end)

                if force? or length(episodes) >= batch_min or total_chars >= batch_chars or
                     debounce_ms <= 0 do
                  spawn_memory_worker(state, cfg, episodes, next_fc, next_dc)
                else
                  schedule_memory_debounce(state, debounce_ms)
                end
            end
        end
    end
  end

  defp schedule_memory_debounce(%{memory_debounce_ref: ref} = state, _ms) when ref != nil,
    do: state

  defp schedule_memory_debounce(state, delay_ms) do
    token = state.memory_debounce_token + 1
    ref = Process.send_after(state.owner, {:mind_core_timer, {:memory_debounce, token}}, delay_ms)
    %{state | memory_debounce_ref: ref, memory_debounce_token: token}
  end

  defp spawn_memory_worker(state, cfg, episodes, fact_cursor, diary_cursor) do
    if state.memory_debounce_ref, do: Process.cancel_timer(state.memory_debounce_ref)
    owner = state.owner
    tag = make_ref()
    ensured? = state.memory_bank_ensured?

    {pid, ref} =
      spawn_monitor(fn ->
        res = Memory.retain_batch(cfg, ensured?, episodes)
        send(owner, {:mind_core, tag, {:memory_retained, res}})
      end)

    %{state | memory_debounce_ref: nil}
    |> put_worker(:memory, %{
      pid: pid,
      ref: ref,
      tag: tag,
      bank: cfg.bank,
      fact_cursor: fact_cursor,
      diary_cursor: diary_cursor
    })
  end

  defp advance_retain_cursors(store, fc, dc) do
    store1 =
      if is_integer(fc) and fc > store.retain_cursor and fc <= store.seq.fact do
        Store.commit!(store, :memory, :advance_retain_cursor, %{to: fc})
      else
        store
      end

    if is_integer(dc) and dc > store1.retain_diary_cursor and dc <= Store.diary_total(store1) do
      Store.commit!(store1, :memory, :advance_retain_diary_cursor, %{to: dc})
    else
      store1
    end
  end

  defp enter_memory_backoff(state, reason) do
    if state.memory_retry_ref, do: Process.cancel_timer(state.memory_retry_ref)
    failures = state.memory_failures + 1
    base_ms = Map.get(state.profile, :memory_retry_base_ms, @default_memory_retry_base_ms)
    delay_ms = min(@max_memory_retry_ms, base_ms * Integer.pow(2, min(failures - 1, 10)))
    until_ms = System.monotonic_time(:millisecond) + delay_ms
    token = state.memory_retry_token + 1
    ref = Process.send_after(state.owner, {:mind_core_timer, {:memory_retry, token}}, delay_ms)

    Logger.info(
      "npc_mind_core_memory_backoff cid=#{inspect(state.cid)} failures=#{failures} backoff_ms=#{delay_ms} reason=#{inspect(reason)}"
    )

    %{
      state
      | memory_failures: failures,
        memory_backoff_until_ms: until_ms,
        memory_retry_ref: ref,
        memory_retry_token: token
    }
  end

  defp clear_memory_backoff(state) do
    if state.memory_retry_ref, do: Process.cancel_timer(state.memory_retry_ref)

    %{
      state
      | memory_failures: 0,
        memory_backoff_until_ms: nil,
        memory_retry_ref: nil
    }
  end

  defp in_memory_backoff?(%{memory_backoff_until_ms: nil}), do: false

  defp in_memory_backoff?(%{memory_backoff_until_ms: until_ms}),
    do: until_ms > System.monotonic_time(:millisecond)

  defp observation_actor_names(obs) when is_map(obs) do
    entities = Map.get(obs, :entities) || Map.get(obs, "entities") || []

    Enum.reduce(entities, %{}, fn e, acc ->
      eid = field(e, :entity_id)
      name = field(e, :name)

      if is_integer(eid) and is_binary(name) and name != "" do
        Map.put(acc, eid, name)
      else
        acc
      end
    end)
  end

  defp build_decide_ctx(state) do
    obs = render_observe_snapshot(state)
    profile = state.profile
    world = WorldQuery.resolve_world(profile, obs, state.store)
    position = extract_position(obs)
    cid = state.cid

    candidates_fn =
      case Map.get(profile, :candidates_fn) do
        fun when is_function(fun, 2) ->
          fun

        nil ->
          fn spec, cand_ctx ->
            enriched =
              WorldQuery.enrich_candidates_ctx(spec, cand_ctx, world, cid, position, profile)

            Candidates.list(spec, enriched)
          end
      end

    %{
      profile: profile,
      observe: obs,
      running_frame_id: state.executor && state.executor.frame_id,
      at_step_boundary?: state.executor == nil or state.executor.step_done,
      outer_blocked?: in_outer_backoff?(state) or in_unattended_pace?(state),
      plan_empty_suppressed?: plan_empty_suppressed?(state),
      idle_gap_suppressed?: idle_gap_suppressed?(state),
      stuck_suppressed_fn: fn sr ->
        key = stuck_blocking_key(state.store, state.observation, sr)
        key != nil and MapSet.member?(state.stuck_blocked_keys, key)
      end,
      candidates_fn: candidates_fn
    }
  end

  # 表思考缺省只读查询入口：支持 `recall_memory` 主动情景记忆检索 + 世界只读查询（优先显式 `profile[:query_fn]`，否则 `WorldQuery.run/6`）。
  defp default_query_fn(profile, snapshot, obs, cid) do
    mem_cfg = Memory.config(profile, cid)

    world_fn =
      case Map.get(profile, :query_fn) do
        fun when is_function(fun, 2) ->
          fun

        nil ->
          case WorldQuery.resolve_world(profile, obs, snapshot) do
            nil ->
              nil

            world ->
              position = extract_position(obs)
              q_profile = query_profile(profile, obs)

              fn tool_name, args ->
                WorldQuery.run(world, cid, position, q_profile, tool_name, args)
              end
          end
      end

    fn
      "recall_memory", args when mem_cfg != nil ->
        Memory.query_memory(mem_cfg, args, cid: cid, lane: :interactive)

      "recall_memory", args when is_function(world_fn, 2) ->
        world_fn.("recall_memory", args)

      "recall_memory", args ->
        Memory.query_memory(nil, args, cid: cid, lane: :interactive)

      tool_name, args when is_function(world_fn, 2) ->
        world_fn.(tool_name, args)

      tool_name, _args ->
        {:error, {:query_unavailable, tool_name}}
    end
  end

  defp query_profile(profile, obs) do
    if Map.has_key?(profile, :movement_profile) do
      profile
    else
      body = get_in(obs || %{}, [:self, :body]) || get_in(obs || %{}, ["self", "body"])

      if is_map(body) do
        Map.put(profile, :movement_profile, %{
          half_height: Map.get(body, :half_height_m) || Map.get(body, "half_height_m") || 0.9,
          step_height: Map.get(body, :step_height_m) || Map.get(body, "step_height_m") || 1.0,
          speed: Map.get(body, :walk_speed_m_s) || Map.get(body, "walk_speed_m_s") || 5.0
        })
      else
        profile
      end
    end
  end

  defp extract_position(obs) when is_map(obs) do
    Map.get(obs, :position) || get_in(obs, [:self, :position]) ||
      get_in(obs, ["self", "position"])
  end

  defp extract_position(_), do: nil

  defp render_observe_snapshot(state) do
    base = state.observation || %{}

    base
    |> Map.put(:cid, state.cid)
    |> Map.put(:dialogue, state.dialogue)
    |> Map.put(:recent_hits, state.recent_hits)
  end

  defp build_say_command(state, payload) do
    {cmd_id, state} = alloc_cmd_id(state)
    {verb, wire_channel} = say_route(field(payload, :channel))

    cmd = %{
      id: cmd_id,
      verb: verb,
      text: field(payload, :text, ""),
      target_id: field(payload, :target_id) || 0,
      conversation_id: field(payload, :conversation_id) || 0,
      channel: wire_channel
    }

    {cmd, state}
  end

  # MindCore 内部的发言频道只用三个标签："nearby"（附近公开）、"whisper"（密语）、"party"（队内）。
  # 线上 Speech 的 channel 是整数（0 = 附近，1 = 密语，见 MmoContracts.Session.Speech），队内聊天由 Party 投递时标为 :party。
  # 两种表示只在这里与 say_route/1 互译：收到时统一成标签写进事实，发出时再换回 Body 认的动词与整数频道。
  defp heard_channel(channel) when channel in [:party, "party"], do: "party"
  defp heard_channel(channel) when channel in [1, :whisper, "whisper"], do: "whisper"
  defp heard_channel(channel) when channel in [nil, 0, :nearby, "nearby"], do: "nearby"

  # 发言载荷的频道来自 Accept（say / party_say 工具的 :nearby / :party）或边干边聊回复（沿用所听那句的标签）；
  # 返回 {Body 动词, Speech 整数频道}，队内聊天不走 Scene，没有整数频道。
  defp say_route(channel) do
    case heard_channel(channel) do
      "party" -> {:party_say, nil}
      "whisper" -> {:say, 1}
      "nearby" -> {:say, 0}
    end
  end

  defp track_pending_say(state, cmd, source) do
    meta = %{
      source: source,
      text: cmd.text,
      target_id: cmd.target_id,
      conversation_id: cmd.conversation_id
    }

    %{state | pending_says: Map.put(state.pending_says, cmd.id, meta)}
  end

  defp handle_say_outcome(state, meta, %{status: :done} = outcome) do
    if meta.source == :dialogue do
      data = if is_map(outcome.data), do: outcome.data, else: %{}
      conv = field(data, :conversation_id) || meta.conversation_id
      turn = field(data, :turn)

      store =
        Store.commit!(state.store, :outer, :append_fact, %{
          kind: :said,
          text: meta.text,
          at: state.now,
          data: %{
            "text" => meta.text,
            "target_id" => meta.target_id,
            "conversation_id" => conv,
            "turn" => turn
          }
        })

      {[], %{state | store: store} |> persist_if_changed()}
    else
      {[], state}
    end
  end

  defp handle_say_outcome(state, meta, outcome) do
    reason = format_reason_opt(outcome.reason)

    Logger.info(
      "npc_mind_core_say_rejected cid=#{inspect(state.cid)} source=#{meta.source} reason=#{inspect(outcome.reason)}"
    )

    store =
      Store.commit!(state.store, :slot, :append_fact, %{
        kind: :world_event,
        judged: true,
        text: "Could not speak (#{reason || "rejected"}): \"#{meta.text}\"",
        at: state.now,
        data: %{
          "event" => "say_rejected",
          "source" => Atom.to_string(meta.source),
          "reason" => reason,
          "target_id" => meta.target_id,
          "conversation_id" => meta.conversation_id
        }
      })

    {[], %{state | store: store} |> persist_if_changed()}
  end

  defp normalize_dialogue_result(:silent, _fact), do: :silent
  defp normalize_dialogue_result({:error, reason}, _fact), do: {:error, reason}

  defp normalize_dialogue_result({:ok, payload}, fact) when is_map(payload) do
    text = payload |> field(:text, "") |> to_string() |> String.trim()

    if text == "" do
      :silent
    else
      fact_data = if is_map(fact && fact.data), do: fact.data, else: %{}
      target_id = field(payload, :target_id) || field(fact_data, :speaker_id) || 0
      conv_id = field(payload, :conversation_id) || field(fact_data, :conversation_id) || 0
      channel = field(payload, :channel) || field(fact_data, :channel)

      {:ok, %{text: text, target_id: target_id, conversation_id: conv_id, channel: channel}}
    end
  end

  defp normalize_dialogue_result(other, _fact), do: {:error, {:unexpected_dialogue_result, other}}

  defp alloc_cmd_id(%{cmd_seq: seq} = state) do
    {{:mind_core, seq}, %{state | cmd_seq: seq + 1}}
  end

  defp append_dialogue_dedup(list, msg) do
    conv = field(msg, :conversation_id)
    turn = field(msg, :turn)

    case List.last(list) do
      nil ->
        Dialogue.append(list, msg)

      last ->
        if conv != nil and turn != nil and field(last, :conversation_id) == conv and
             field(last, :turn) == turn and field(last, :channel) == field(msg, :channel) do
          list
        else
          Dialogue.append(list, msg)
        end
    end
  end

  defp extract_now(%{world_time: wt}, _fallback) when is_map(wt), do: Store.normalize_time(wt)
  defp extract_now(%{now: now}, _fallback) when is_map(now), do: Store.normalize_time(now)

  defp extract_now(_obs, _fallback) do
    WorldTime.at(System.system_time(:millisecond) * 1000) |> Store.normalize_time()
  end

  defp timer_scale_ms(profile) do
    Map.get(profile, :timer_scale_ms, WorldTime.real_ms_per_game_minute())
  end

  defp persona_text(%{who: who, persona: %{traits: _, personal: _} = card}) when is_binary(who),
    do: Persona.describe(who, card)

  defp persona_text(%{who: who}) when is_binary(who), do: who
  defp persona_text(_), do: nil

  defp put_worker(state, key, value),
    do: %{state | workers: Map.put(state.workers, key, value)}

  defp normalize_fact_verdict(:stop_and_think), do: :stop_and_think
  defp normalize_fact_verdict({:ok, :stop_and_think}), do: :stop_and_think
  defp normalize_fact_verdict("stop_and_think"), do: :stop_and_think
  defp normalize_fact_verdict(:answer_while_working), do: :answer_while_working
  defp normalize_fact_verdict({:ok, :answer_while_working}), do: :answer_while_working
  defp normalize_fact_verdict("answer_while_working"), do: :answer_while_working
  defp normalize_fact_verdict(_), do: :carry_on

  defp normalize_idle_gap_verdict(:use_the_time), do: :use_the_time
  defp normalize_idle_gap_verdict({:ok, :use_the_time}), do: :use_the_time
  defp normalize_idle_gap_verdict("use_the_time"), do: :use_the_time
  defp normalize_idle_gap_verdict({:ok, "use_the_time"}), do: :use_the_time
  defp normalize_idle_gap_verdict(_), do: :wait

  defp normalize_slot_choice({:ok, choice}) when is_binary(choice), do: choice
  defp normalize_slot_choice(choice) when is_binary(choice), do: choice
  defp normalize_slot_choice(_), do: "none_fits"

  defp normalize_tier(t) when is_integer(t) and t in 1..4, do: t
  defp normalize_tier({:ok, t}) when is_integer(t) and t in 1..4, do: t
  defp normalize_tier(_), do: 2

  defp normalize_outer_result({:ok, %Store{} = s}, _snap), do: {:ok, s, %{}}
  defp normalize_outer_result({:ok, %Store{} = s, stats}, _snap), do: {:ok, s, stats}
  defp normalize_outer_result({:error, reason}, snap), do: {:error, reason, snap, %{}}
  defp normalize_outer_result({:error, reason, %Store{} = s}, _snap), do: {:error, reason, s, %{}}
  defp normalize_outer_result({:error, _, %Store{}, _} = res, _snap), do: res
  defp normalize_outer_result(other, snap), do: {:error, {:unexpected_result, other}, snap, %{}}

  defp format_reason_opt(nil), do: nil
  defp format_reason_opt(r) when is_binary(r), do: r
  defp format_reason_opt(r) when is_atom(r), do: Atom.to_string(r)
  defp format_reason_opt(r), do: inspect(r)

  defp field(map, key, default \\ nil) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end
end
