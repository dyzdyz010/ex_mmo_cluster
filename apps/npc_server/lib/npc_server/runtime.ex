defmodule NpcServer.Runtime do
  @moduledoc """
  全局系统功能：所有 Brain 共用的命令与技能运行层。Body 是会话 owner，本层拥有技能生命周期。
  同步 Brain 输出与异步 Body.command/2 都经本层；原子动作仍由 Body 执行。
  技能内部 Outcome 不交给 Brain，每次调用只回一个终态。取消等待 worker 退出，再等 Body 的 settle 停止：
  移动停稳且该技能已投递的世界调用全部有了结果，终态之后不再有这次调用引起的世界变化。
  取消期间到达的技能内部结果原样放进终态的 `settled`，已提交的事务不撤销、也不隐瞒。
  中断策略只来自 `profile.interrupt_policy`；策略失败只记一笔，不中断正在进行的技能。

  对话通道（决策稿 docs/10-active/cross-cutting/2026-11-18-npc-dialogue-lane-decision.md）与技能生命周期正交：
  玩家定向来话（`Dialogue.direct?/2`、`speaker_kind` 0）且统一形态正有活动在做时，本层起一个回合 worker——读同一份心智、
  附来话原文、在封闭候选里问 Jev（`Selector.turn_question/6`）：“继续并答话”由同一 worker 接着写一句（`Speak.reply/4`），
  以 `{:dialogue, 会话号, 来话 turn}` 为号发 Body `say`；“继续不答”只记日志；选了某项活动（含来话者的 `speak_to:`）则停下：
  记预选、把正在做的活动记为 `{:interrupted, …}`、对树调 `Brain.Tree.halt/1`，树从根重来时的下一个 `choose_activity` 不问 Jev，
  直接以预选应答（回合决定期间活动自己结束了就没有可停的事，这次决定作废，记 `failed reason=:no_activity_to_stop`）。
  回合期间技能步骤照常投给 Body，技能结束或取消不影响回合；一次只有一个回合在途，再来的定向来话只记 `dropped`。
  整个回合受 `SceneServer.Dialogue.limits().idle_ms` 一个有界窗口约束；超时、写作失败、Scene 拒绝只记可诊断结果，不重发。
  日志 `npc_dialogue_turn cid= conversation_id= turn= speaker_id= speaker_epoch= event=<received|decided|said|silent|stopped|failed|dropped>`；
  `observe` 的 `dialogue_turn` 是在途回合（`nil` 或 `%{phase: :deciding | :speaking, conversation_id:, turn:, speaker_id:, speaker_epoch:, started_ms:}`）。

  活动选择（`choose_activity` 命令，`NpcServer.Selector`）也在这里受理：本层持有选择器状态，在独立 worker 里向 Life 读心智
  （含按处境分路的记忆召回，至多 4 路，见 `Mind.recall_queries/2`）再问 Jev，应答以同一命令号的 Outcome 回给 Brain（done 的 data 是 `%{activity: 候选名}`，
  选中的是生成的候选时另带它冻结的执行参数：说话与对人的登记项 `kind: 种类, target: 目标`、进食 / 合成 `action: {动作名, 参数}`；心智或候选读不到、
  发问失败或 worker 崩溃是 rejected）。选中的候选整份记进选择器状态（`select.activities[].candidate`），活动结束时的经历读它。等应答期间本进程照常处理观察与其他命令。
  重问节奏由 `Selector.pause/2` 定（唯一 owner）：收到 `choose_activity` 时立即起发问 worker，worker 先把刚结束那项活动的
  经历交给 Life，再等放行；本层记下 `到期 tick = 当前观察的 tick + pause`，到期前不放行（不读心智、不问 Jev），由之后的观察
  推进到期再放行，所以真正的发问在“到期且经历已保存”之后。成功路径 pause 为 0，同一个事件里就放行；预选应答（对话回合停下）
  不经过 pause。经历保存失败时 worker 立即以 rejected 结束（不等放行），按发问失败处理（退避）。
  观察的 tick 比上一次看到的还小（钟回退：会话重建、换了场景钟）时不放行，按剩余等待重算：新的起点 = 当前 tick，
  新的到期 = 当前 tick + max(原到期 − 回退前最后看到的 tick, 0)，记一行 `npc_select_wait … rebased=true`。
  留着期间被玩家直呼，是否提前由 `Selector.ask_when_addressed?/1` 定（活动失败后的间隔提前，发问失败的退避不提前）：
  没有回合在途时在来话到达时判；回合在途时再来的直呼只记 `dropped`、不放行（`address/2`），由那个回合决定停下时
  （活动已自己失败结束、无可停之事）在 `stop_for/3` 里判同一条规则。
  同时只有一次发问：树只有一个 `choose_activity` 叶子；收到新的 `choose_activity` 时若还有未放行的旧项，是不变量被破坏，显式 raise。
  日志：pause > 0 时记 `npc_select_wait cid= trigger= failures= pause_ticks= due_tick=`（钟回退重算时再记一行，末尾加
  ` rebased=true`），放行时记 `npc_select_wait_over cid= trigger= tick= cause=<due|addressed>`；`observe` 的 `select_wait`
  是留着、还没放行的那次（`nil` 或 `%{trigger:, pause_ticks:, due_tick:}`，重算后是重算的值）。
  选定一项新活动时本层通知 Life 这项活动开始了（`Life.activity_started/1`，Life 从此记期间谁靠近过）；
  一项活动结束时（下一个 `choose_activity` 带来它的结局）本层把“做了什么、结果如何”与候选登记的地名作为一条经历交给 Life
  （`Life.activity/2`，`Selector.experience/1` 的结果）。上一项经历保存成功后才发问；失败由 Life 保留同一输入继续提交。
  `choose_activity` 自己的 Outcome 是选择器内部往来，不是经历。
  """
  require Logger
  alias NpcServer.{Body, Dialogue, Memory, Selector, Skills, Scheduler}
  alias NpcServer.Skills.Speak

  # 中断检查间隔；对话尾部不属于技能生命周期。
  @check_ms 10_000
  @unknown_metrics %{request_count: nil, jev_request_count: nil}

  @doc "在 Body 内建立运行进程；后端 init/1 的 self() 是共用命令接收端。"
  def init(brain, context \\ nil)

  def init({backend, profile}, context) do
    body = self()

    spawn_link(fn ->
      Process.flag(:trap_exit, true)

      life =
        if Map.has_key?(profile, :life) do
          life_profile =
            update_in(profile.life, &Map.put(&1, :appraise, backend == NpcServer.Brain.Llm))

          {:ok, life} = NpcServer.Life.start_link(self(), context, life_profile)
          life
        end

      # MindCore 通过权威路由解析 `world_ref` 做只读查询与槽位补齐，启动时继承 Body 上下文的 cid / scene_id / router。
      init_profile =
        if backend == NpcServer.Brain.MindCore and is_map(context) do
          Enum.reduce([:cid, :scene_id, :router], profile, fn key, acc ->
            case {Map.get(acc, key), Map.get(context, key)} do
              {nil, val} when val != nil -> Map.put(acc, key, val)
              _ -> acc
            end
          end)
        else
          profile
        end

      loop(%{
        body: body,
        context: context,
        backend: backend,
        mind: backend.init(init_profile),
        life: life,
        life_state: nil,
        life_thanks: 0,
        profile: profile,
        memory: Map.get(profile, :memory, DataService.NpcMemory),
        policy: Scheduler.configured(profile),
        # 可注入权威天气读取目标（默认直读本节点只读 ETS，零 GenServer 同步阻塞）与服务器时间源（默认 ServerTime）。
        weather_ref: Map.get(profile, :weather_ref, VoxelRegion.Weather.default_ets_table()),
        now_us_fn: Map.get(profile, :now_us_fn, &MmoContracts.ServerTime.server_us/0),
        observation: nil,
        skill: nil,
        # 选择器状态（正在做的活动与最近几次选择）；在途的一次发问 `%{id: 命令号, ref: worker 的 monitor}`，
        # 正常发问另带 `trigger`、`from`（收到命令时的 tick）、`due`（到期 tick）、worker 的 `pid` 与是否已放行 `released`。
        select: Selector.new(),
        selecting: nil,
        # 对话回合（moduledoc）：nil 或 `%{phase:, speech: 来话, worker: %{pid, ref, timer} | nil, started_ms:}`；
        # 回合决定停下时记在这里的选择，由下一个 `choose_activity` 直接应答。
        dialogue_turn: nil,
        preselected: nil,
        # 最近一次上报给 Body 的 NPC 状态投影（仅在变化时通知 Body）。
        npc_status: %{thinking: false, activity: ""},
        # 按权威接收顺序保留本人、直接与旁听发言。
        heard: []
      })
    end)
  end

  @doc "转发 Body 的不可变事件，不阻塞移动输入。"
  def handle_event(event, runtime) do
    send(runtime, event)
    {[], runtime}
  end

  @doc """
  读取近期对话、正在进行的技能、选择器状态（`select`，形状见 `NpcServer.Selector`）与留着、还没放行的发问
  （`select_wait`：`nil` 或 `%{trigger:, pause_ticks:, due_tick:}`）；不触发决策或外部调用。
  """
  def observe(runtime), do: GenServer.call(runtime, :observe)

  defp loop(state) do
    next =
      receive do
        {:"$gen_call", from, {:step, observer, tag, context}} ->
          GenServer.reply(from, step(state, observer, tag, context))
          state

        {:step_body, from, observer, tag, context} ->
          GenServer.reply(from, step(state, observer, tag, context))
          state

        {:observation, observation} ->
          now = System.system_time(:millisecond)
          server_us = state.now_us_fn.()

          observation =
            observation
            |> Map.put(:heard, state.heard)
            # 游戏钟与天气统一走 ServerTime 与 WorldTime.configured() 单一事实源；Life 的 now_ms 仍用现实毫秒。
            |> Map.put(:world_time, MmoContracts.WorldTime.at_configured(server_us))
            |> Map.put(:weather, sample_weather(state.weather_ref, observation, server_us))

          if state.life, do: NpcServer.Life.observation(state.life, observation)

          observation =
            if state.life_state do
              observation
              |> Map.put(:life, %{state: state.life_state, now_ms: now, thanks: state.life_thanks})
              |> Map.put(:mind, NpcServer.Life.State.view(state.life_state, now))
            else
              observation
            end

          # 只给声明要逐帧观察的技能转发；其余技能不读邮箱里的观察，转发只会堆积。
          case state.skill do
            %{cancelling: nil, observes: true, pid: pid} -> send(pid, {:observation, observation})
            _ -> :ok
          end

          # 观察推进 tick：留着的发问到期就在这里放行（`release_when_due/1`）。
          %{state | observation: observation}
          |> deliver({:observation, observation})
          |> release_when_due()

        :observation_lost ->
          if state.life, do: NpcServer.Life.observation_lost(state.life)
          state = lose_turn(state)

          if state.backend == NpcServer.Brain.MindCore,
            do: deliver(state, :observation_lost),
            else: state

        {:life_state, canonical, thanks} ->
          %{state | life_state: canonical, life_thanks: thanks}

        {:outcome, %{id: {:skill, id, step}} = outcome} ->
          skill_outcome(state, id, step, outcome)

        # 对话回合的 say 终态只属于本层：记日志、清回合，不交给 Brain。
        {:outcome, %{id: {:dialogue, conversation, turn}} = outcome} ->
          turn_outcome(state, conversation, turn, outcome)

        {:outcome, outcome} ->
          deliver(state, {:outcome, outcome})

        {kind, _payload} = event when kind in [:hit, :projectile_hit, :body_changed] ->
          deliver(state, event)

        {kind, message} when kind in [:heard, :said] ->
          if state.life, do: NpcServer.Life.speech(state.life, message)
          heard = Dialogue.append(state.heard, message)
          state = deliver(%{state | heard: heard}, {:dialogue, heard})
          cid = (state.observation && state.observation.self.entity_id) || state.context.cid

          cond do
            kind == :heard and Dialogue.direct?(message, cid) ->
              state
              |> address(message)
              |> deliver({:heard, message})

            kind == :heard and state.backend == NpcServer.Brain.MindCore and
                message.speaker_id != cid ->
              deliver(state, {:heard, message})

            true ->
              state
          end

        {:"$gen_call", from, :observe} ->
          snapshot = %{
            heard: state.heard,
            skill: state.skill && state.skill.command,
            dialogue_turn: observe_turn(state.dialogue_turn),
            select: state.select,
            select_wait: select_wait(state.selecting)
          }

          snapshot =
            if state.backend == NpcServer.Brain.MindCore,
              do: Map.put(snapshot, :mind_core, NpcServer.Brain.MindCore.observe(state.mind)),
              else: snapshot

          GenServer.reply(from, snapshot)

          state

        {:observe_body, from, snapshot} ->
          snapshot =
            snapshot
            |> Map.put(:dialogue, state.heard)
            |> Map.put(:dialogue_turn, observe_turn(state.dialogue_turn))
            |> Map.put(:select, state.select)
            |> Map.put(:select_wait, select_wait(state.selecting))

          snapshot =
            if state.backend == NpcServer.Brain.MindCore,
              do: Map.put(snapshot, :mind_core, NpcServer.Brain.MindCore.observe(state.mind)),
              else: snapshot

          GenServer.reply(from, snapshot)

          state

        {:mind_core, _} = msg ->
          deliver(state, msg)

        {:mind_core, _, _} = msg ->
          deliver(state, msg)

        {:mind_core_timer, _} = msg ->
          deliver(state, msg)

        {:"$gen_cast", {:command, command}} ->
          execute(state, command)

        # 回合 worker 在发 Jev 请求前报来这次问的是什么（同发问 worker），Jev 应答后报决定，最后交结果。
        {:dialogue_decided, worker, choice} ->
          turn_decided(state, worker, choice)

        {:dialogue_turn, worker, result} ->
          finish_turn(state, worker, result)

        {:dialogue_turn_timeout, worker} ->
          finish_turn(state, worker, {:error, :timeout})

        {:skill_finished, id, result} ->
          case state.skill do
            %{command: %{id: ^id}, cancelling: nil} -> finish_skill(state, result)
            _ -> state
          end

        {:skill_check, id} ->
          check_skill(state, id)

        {:skill_verdict, id, verdict} ->
          decide_skill(state, id, verdict)

        # 发问 worker 读完心智、发 Jev 请求之前报来的“这次问的是什么”；它一定先于同一个 worker 的结果与 DOWN 到达。
        {:select_asked, question} ->
          %{state | select: Selector.asked(state.select, question)}

        {:select_finished, id, result} ->
          case state.selecting do
            %{id: ^id, ref: ref} ->
              Process.demonitor(ref, [:flush])
              finish_select(state, result)

            _ ->
              state
          end

        # 发问 worker 没交结果就退出（如应答不是 JSON）：同样是一次显式失败，不让树一直等。
        {:DOWN, ref, :process, _pid, reason}
        when is_map(state.selecting) and ref == state.selecting.ref ->
          finish_select(state, {:error, {:select_worker_failed, exit_kind(reason)}})

        # 回合 worker 没交结果就退出：这个回合显式失败。
        {:DOWN, ref, :process, worker, reason}
        when is_map(state.dialogue_turn) and is_map(state.dialogue_turn.worker) and
               ref == state.dialogue_turn.worker.ref ->
          finish_turn(state, worker, {:error, {:turn_worker_failed, exit_kind(reason)}})

        {:DOWN, ref, :process, pid, reason} ->
          case state.skill do
            %{ref: ^ref, cancelling: nil} ->
              finish_skill(state, {:error, {:skill_failed, exit_kind(reason)}, @unknown_metrics})

            # worker 已退出，不会再投新命令；请 Body 停下并等它在途的世界调用都有结果。
            %{ref: ^ref} = active ->
              Body.command(state.body, %{
                id: {:skill, active.command.id, :stop},
                verb: :stop,
                settle: active.command.id
              })

              state

            %{policy_ref: ^ref, cancelling: nil} = active when reason != :normal ->
              check_failed(%{state | skill: %{active | policy_ref: nil, policy_pid: nil}}, {
                :policy_exited,
                exit_kind(reason)
              })

            _ ->
              if state.backend == NpcServer.Brain.MindCore do
                deliver(state, {:DOWN, ref, :process, pid, reason})
              else
                state
              end
          end

        {:EXIT, body, _} when body == state.body ->
          if state.life, do: Process.exit(state.life, :shutdown)
          if state.skill, do: Process.exit(state.skill.pid, :shutdown)
          if is_pid(state.mind), do: Process.exit(state.mind, :shutdown)
          exit(:shutdown)

        {:EXIT, backend, reason} when backend == state.mind ->
          exit(reason)

        {:EXIT, life, reason} when life == state.life ->
          exit(reason)

        {:EXIT, _, _} ->
          state
      end

    next = maybe_notify_npc_status(next)
    loop(next)
  end

  @doc """
  对话扩展（Hello 58）：把当前 Runtime 状态统一投影为 `%{thinking: boolean(), activity: String.t()}`。
  同时适配 `Brain.Tree`、`Brain.MindCore` 与其他后端；`activity` 始终为简短自然中文短语（UTF-8 <= 128 B）或 `""`。
  """
  @spec project_npc_status(map()) :: %{thinking: boolean(), activity: String.t()}
  def project_npc_status(state) do
    %{
      thinking: project_thinking(state),
      activity: state |> project_activity() |> truncate_utf8_bytes(128)
    }
  end

  defp maybe_notify_npc_status(state) do
    status = project_npc_status(state)

    if status != Map.get(state, :npc_status) do
      send(state.body, {:npc_status_changed, status})
      %{state | npc_status: status}
    else
      state
    end
  end

  defp project_thinking(%{backend: NpcServer.Brain.MindCore, mind: %{workers: workers}})
       when is_map(workers) do
    Map.get(workers, :dialogue) != nil or
      Map.get(workers, :outer) != nil or
      Map.get(workers, :jev) != nil
  end

  defp project_thinking(state) do
    Map.get(state, :dialogue_turn) != nil or match?(%{released: true}, Map.get(state, :selecting))
  end

  defp project_activity(%{backend: NpcServer.Brain.MindCore, mind: mind} = state) do
    from_frame =
      case mind do
        %{store: %NpcServer.MindCore.Store{} = store} ->
          case NpcServer.MindCore.Store.active_frame(store) do
            nil ->
              nil

            frame ->
              node = Map.get(store.tree, frame.node)
              what = node && Map.get(node, :what)
              way = Map.get(frame, :way)
              atom = frame.progress && Map.get(frame.progress, :atom)

              # 睡眠是身体状态而不是任务描述：sleep_until 帧的 what 常写着醒来后的活（如“石阶”），不能让它盖过“休息中”。
              # 其余方式名较泛（如 stay_a_while），仍以更具体的 what 优先。
              if(way == "sleep_until", do: "休息中") ||
                match_known_activity(what) ||
                match_known_activity(way) ||
                match_known_activity(atom) ||
                chinese_activity(what) ||
                "忙碌中"
          end

        _ ->
          nil
      end

    active_cmd_verb =
      case is_map(mind) && Map.get(mind, :active_cmd) do
        %{verb: verb} -> verb
        _ -> nil
      end

    from_frame ||
      skill_activity(Map.get(state, :skill)) ||
      match_known_activity(active_cmd_verb) ||
      ""
  end

  defp project_activity(%{backend: NpcServer.Brain.Patrol, mind: %{phase: phase}}) do
    case phase do
      {:walking, _} -> "巡逻中"
      {kind, _, _} when kind in [:probing, :attacking] -> "挖掘中"
      _ -> ""
    end
  end

  defp project_activity(state) do
    current =
      case Map.get(state, :select) do
        %{activities: _} = select -> Selector.current(select)
        _ -> nil
      end

    cond do
      is_binary(current) and current != "" ->
        format_activity_label(current)

      label = skill_activity(Map.get(state, :skill)) ->
        label

      true ->
        ""
    end
  end

  defp skill_activity(%{command: %{skill: skill}}), do: format_activity_label(skill)
  defp skill_activity(_), do: nil

  defp format_activity_label(nil), do: ""
  defp format_activity_label(""), do: ""

  defp format_activity_label(raw) do
    match_known_activity(raw) || chinese_activity(raw) || "忙碌中"
  end

  defp match_known_activity(nil), do: nil
  defp match_known_activity(""), do: nil

  defp match_known_activity(atom) when is_atom(atom),
    do: match_known_activity(Atom.to_string(atom))

  defp match_known_activity(text) when is_binary(text) do
    down = text |> String.trim() |> String.downcase()

    cond do
      down == "" ->
        nil

      String.starts_with?(down, "speak_to:") ->
        "交谈中"

      String.starts_with?(down, "eat:") ->
        "进食中"

      String.starts_with?(down, "craft:") ->
        "制作中"

      String.contains?(down, ["quarry", "mine", "stone", "ore", "采石", "挖矿", "矿石"]) ->
        "采石中"

      String.contains?(down, ["chop", "lumber", "wood", "timber", "log", "伐木", "砍树"]) ->
        "伐木中"

      String.contains?(down, [
        "furnace",
        "hearth",
        "kiln",
        "stove",
        "smelt",
        "fire",
        "炭炉",
        "火炉",
        "熔炉",
        "烧炭"
      ]) ->
        "照看火炉"

      String.contains?(down, ["cook", "bake", "brew", "烹饪", "做饭", "烤"]) ->
        "烹饪中"

      String.contains?(down, ["design_house", "设计建筑"]) ->
        "设计建筑中"

      String.contains?(down, ["expand", "扩建"]) ->
        "扩建中"

      String.contains?(down, ["build", "construct", "repair", "house", "wall", "建造", "修筑", "修理"]) ->
        "建造中"

      String.contains?(down, ["craft", "forge", "smith", "制作", "锻造", "合成"]) ->
        "制作中"

      String.contains?(down, ["gather", "forage", "harvest", "collect", "采集"]) ->
        "采集中"

      String.contains?(down, ["dig", "excavat", "挖掘"]) ->
        "挖掘中"

      String.contains?(down, ["patrol", "guard", "watch", "巡逻", "守卫", "巡视"]) ->
        "巡逻中"

      String.contains?(down, ["rest", "sleep", "stay_a_while", "relax", "休息", "小憩", "睡觉"]) ->
        "休息中"

      String.contains?(down, [
        "speak",
        "talk",
        "chat",
        "greet",
        "keep_company",
        "confront",
        "say",
        "交谈",
        "聊天",
        "寒暄"
      ]) ->
        "交谈中"

      String.contains?(down, ["eat", "dine", "meal", "进食", "吃饭"]) ->
        "进食中"

      String.contains?(down, ["farm", "plant", "耕作", "种植"]) ->
        "耕作中"

      String.contains?(down, ["fish", "垂钓", "钓鱼"]) ->
        "垂钓中"

      String.contains?(down, ["strike", "combat", "fight", "战斗"]) ->
        "战斗中"

      String.contains?(down, ["wilderness", "施工"]) ->
        "施工中"

      String.contains?(down, ["look", "survey", "inspect", "scout", "bearing", "勘察", "察看"]) ->
        "勘察中"

      String.contains?(down, ["travel", "walk", "move", "make_my_way", "visit", "移动", "赶路", "前往"]) ->
        "移动中"

      true ->
        nil
    end
  end

  defp match_known_activity(_), do: nil

  defp chinese_activity(text) when is_binary(text) do
    cleaned = String.trim(text)

    if cleaned != "" and Regex.match?(~r/\p{Han}/u, cleaned) and
         not String.contains?(cleaned, "边") and not String.contains?(cleaned, "回复") do
      cleaned
      |> String.graphemes()
      |> Enum.take(12)
      |> Enum.join()
    else
      nil
    end
  end

  defp chinese_activity(_), do: nil

  defp truncate_utf8_bytes(str, max_bytes) when byte_size(str) <= max_bytes, do: str

  defp truncate_utf8_bytes(str, max_bytes) do
    str
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn g, {acc, size} ->
      gsize = byte_size(g)

      if size + gsize <= max_bytes,
        do: {:cont, {[g | acc], size + gsize}},
        else: {:halt, {acc, size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  # 只转发许可；在途模型与命令仍由同一个 Brain owner 管理。
  defp step(%{backend: NpcServer.Brain.Llm, mind: mind}, observer, tag, context),
    do: NpcServer.Brain.Llm.step(mind, observer, tag, context)

  defp step(_, _, _, _), do: {:error, :unsupported_backend}

  defp deliver(state, event) do
    if state.life do
      case event do
        {:outcome, outcome} -> NpcServer.Life.experience(state.life, outcome)
        _ -> :ok
      end
    end

    {commands, mind} = state.backend.handle_event(event, state.mind)

    if state.life != nil and state.backend == NpcServer.Brain.Social,
      do:
        NpcServer.Life.decision(
          state.life,
          Map.take(mind, [:social, :last_outcome, :thanks])
        )

    Enum.reduce(commands, %{state | mind: mind}, &execute(&2, &1))
  end

  # 公共命令入口尚未收到正式观察时，没有可用的身份/位置上下文。
  defp execute(%{observation: nil} = state, %{verb: verb} = command)
       when verb in [:skill, :remember, :recall, :search_memory, :set_plan] do
    emit(state, %{
      id: command.id,
      verb: Map.get(command, :skill, verb),
      status: :rejected,
      reason: :invalid_session,
      data: nil
    })
  end

  defp execute(state, %{verb: :skill} = command), do: start_skill(state, command)

  # 取消命令有自己的 id 与 Outcome（受理与否）；被取消的技能仍以原调用号回一个终态。
  defp execute(state, %{verb: :cancel_skill} = command) do
    call = Map.get(command, :call)

    case state.skill do
      %{command: %{id: ^call}, cancelling: nil} ->
        state = interrupt_skill(state, :cancelled)

        emit(state, %{
          id: command.id,
          verb: :cancel_skill,
          status: :done,
          reason: nil,
          data: %{call: call}
        })

      %{command: %{id: ^call}} ->
        emit(state, %{
          id: command.id,
          verb: :cancel_skill,
          status: :rejected,
          reason: :already_cancelling,
          data: %{call: call}
        })

      _ ->
        emit(state, %{
          id: command.id,
          verb: :cancel_skill,
          status: :rejected,
          reason: :no_active_skill,
          data: %{call: call}
        })
    end
  end

  defp execute(state, %{verb: verb} = command)
       when verb in [:remember, :recall, :search_memory, :set_plan] do
    actor = state.observation.self
    emit(state, Memory.execute(state.memory, actor.entity_id, actor.position, command))
  end

  # 对话回合已经定了下一项（停下去做 X）：树 halt 后从根重来报的结局是上一轮的旧值，被中断的活动已记为 interrupted，
  # 这里不记账、不问 Jev；仍在 worker 里先把被中断活动的经历交给 Life，再以预选应答（同一条 finish_select 路径）。
  # 经历保存失败是一次显式失败（rejected，树稍后重问），预选不保留：那时的心智里已有这句来话，正常发问看得到它。
  defp execute(%{preselected: selection} = state, %{verb: :choose_activity} = command)
       when selection != nil do
    no_waiting_selection!(state)
    parent = self()
    experience = Selector.experience(state.select)
    life = state.life

    {_pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result = with :ok <- record_experience(life, experience), do: {:ok, selection}
          send(parent, {:select_finished, command.id, result})
        end,
        [:link, :monitor]
      )

    %{state | preselected: nil, selecting: %{id: command.id, ref: ref}}
  end

  # 活动选择：先记下上一项活动的结局，并立即起发问 worker——它先把刚结束的那项活动的经历交给 Life（此刻交，留着期间靠近的人
  # 不算进那项活动），再等本进程发 `{:select_go, 观察}` 才读心智、问 Jev（Life 的读取、记忆召回与 Jev 请求都不阻塞本进程）。
  # 什么时候发 go 由 Selector 定（`Selector.pause/2`：成功路径 0，同一个事件里就发；活动失败后、发问失败后要等），
  # 所以真正的发问在“到期且经历已保存”之后（worker 按顺序做这两步）。
  # 同一时刻只有一次发问：树只有一个 choose_activity 叶子，拿到它的 Outcome 之前不会再发。
  defp execute(state, %{verb: :choose_activity} = command) do
    no_waiting_selection!(state)
    {trigger, select} = Selector.ended(state.select, command.ended)
    %{profile: profile, life: life, context: context} = state
    parent = self()
    id = command.id
    tick = state.observation.self.tick
    pause = Selector.pause(select, trigger)
    history = Selector.history(select)

    # 经历是“做了什么、结果如何”：一项活动刚结束时记一条。发问失败后的重问（retry）带的是同一份报告，不再记。
    experience = if trigger in ["completed", "failed"], do: Selector.experience(select)

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result =
            case record_experience(life, experience) do
              # 经历保存失败：不等放行，立即以失败结束（Life 保留同一输入继续提交；本次按发问失败退避）。
              {:error, _} = error ->
                error

              :ok ->
                receive do
                  {:select_go, observation} ->
                    with {:ok, question} <-
                           Selector.question(profile, observation, history, context) do
                      send(parent, {:select_asked, question})
                      Selector.ask(profile, question, trigger, observation.self.entity_id)
                    end
                end
            end

          send(parent, {:select_finished, id, result})
        end,
        [:link, :monitor]
      )

    # from：等待的起点；seen：最后看到的观察 tick（钟回退时据它算剩余）；waited：这次是否要等（放行时据它记日志）。
    selecting = %{
      id: id,
      trigger: trigger,
      from: tick,
      due: tick + pause,
      seen: tick,
      waited: pause > 0,
      pid: pid,
      ref: ref,
      released: false
    }

    state = %{state | select: select, selecting: selecting}
    if pause > 0, do: log_wait(state, "")
    release_when_due(state)
  end

  defp execute(state, command) do
    Body.command(state.body, command)
    state
  end

  # 同时只有一次发问（树只有一个 choose_activity 叶子，拿到 Outcome 前不会再发；预选只在有正在做的活动时产生，
  # 而留着的那次意味着结局已记、没有正在做的活动）。正常路径不可达，到了就是不变量被破坏：显式 raise，不静默覆盖。
  defp no_waiting_selection!(%{selecting: %{released: false, id: old}}),
    do: raise("choose_activity arrived while selection #{inspect(old)} is still waiting")

  defp no_waiting_selection!(_state), do: :ok

  defp log_wait(%{selecting: selecting, select: select, observation: observation}, suffix) do
    failures = if select.retry, do: select.retry.failures, else: 0

    Logger.info(
      "npc_select_wait cid=#{observation.self.entity_id} trigger=#{selecting.trigger} failures=#{failures} " <>
        "pause_ticks=#{selecting.due - selecting.from} due_tick=#{selecting.due}#{suffix}"
    )
  end

  defp record_experience(_life, nil), do: :ok
  defp record_experience(life, experience), do: NpcServer.Life.activity(life, experience)

  # 留着的发问（`released: false`）到期就放行；每个观察都过一次这里（`loop/1`）。观察的 tick 比上一次看到的还小（会话重建、
  # 场景换了钟）时，原到期 tick 已不在同一条钟上：按剩余等待重算（起点 = 当前 tick，剩余 = 原到期 − 回退前最后看到的 tick，
  # 下限 0），既不卡在一个永远等不到的 tick 上，也不因钟回退提前放行。没到期或没有留着的发问只记下看到的 tick。
  defp release_when_due(
         %{
           selecting: %{released: false, due: due, seen: seen} = selecting,
           observation: %{self: %{tick: tick}}
         } =
           state
       ) do
    cond do
      tick < seen ->
        rebased = %{selecting | from: tick, due: tick + max(due - seen, 0), seen: tick}
        state = %{state | selecting: rebased}
        log_wait(state, " rebased=true")
        release_when_due(state)

      tick >= due ->
        release(state, :due)

      true ->
        %{state | selecting: %{selecting | seen: tick}}
    end
  end

  defp release_when_due(state), do: state

  # 放行：把此刻的观察（连同最新的对话）交给 worker，它读心智、问 Jev。等过的那次（pause > 0）记一行 `npc_select_wait_over`。
  defp release(%{selecting: selecting, observation: observation} = state, cause) do
    send(selecting.pid, {:select_go, Map.put(observation, :heard, state.heard)})

    if selecting.waited do
      Logger.info(
        "npc_select_wait_over cid=#{observation.self.entity_id} trigger=#{selecting.trigger} " <>
          "tick=#{observation.self.tick} cause=#{cause}"
      )
    end

    %{state | selecting: %{selecting | released: true}}
  end

  # 留着的发问期间被玩家直呼：提不提前由 Selector 定（`Selector.ask_when_addressed?/1`）。
  defp ask_on_address(%{selecting: %{released: false, trigger: trigger}} = state) do
    if Selector.ask_when_addressed?(trigger), do: release(state, :addressed), else: state
  end

  defp ask_on_address(state), do: state

  # observe 的 `select_wait`：留着、还没放行的那次发问。
  defp select_wait(%{released: false} = selecting),
    do: %{
      trigger: selecting.trigger,
      pause_ticks: selecting.due - selecting.from,
      due_tick: selecting.due
    }

  defp select_wait(_selecting), do: nil

  defp finish_select(%{selecting: %{id: id}} = state, result) do
    cid = state.observation.self.entity_id

    {select, outcome} =
      case result do
        {:ok, selection} ->
          # 新活动从这里开始：Life 从此记它期间谁靠近过，结束时写进这项活动的经历。
          NpcServer.Life.activity_started(state.life)

          data = Map.merge(%{activity: selection.activity}, frozen(selection.candidate))

          {Selector.chose(state.select, selection, cid),
           %{status: :done, reason: nil, data: data}}

        {:error, reason} ->
          {Selector.failed(state.select, reason, cid),
           %{status: :rejected, reason: reason, data: nil}}
      end

    emit(
      %{state | select: select, selecting: nil},
      Map.merge(outcome, %{id: id, verb: :choose_activity})
    )
  end

  # 生成的候选在建树时还不存在，它在发问那一刻冻结的执行参数随应答（done 的 data）交给树（`Trees.npc/1`）：
  # 冻结了一个人的候选（说话、对人的登记项）带种类与目标（`kind` + `target`；树按种类分辨：说话交给 speak 技能，
  # 对人的登记项 travel 过去再待登记的停留），背包候选带世界动作（`action`，按动作名建的分支原样执行）。
  # 登记项的分支在建树时已按登记参数（候选的 `run`）静态生成，只按候选名选分支，这里不带任何参数。
  defp frozen(%{target: target, kind: kind}), do: %{kind: kind, target: target}
  defp frozen(%{action: action}), do: %{action: action}
  defp frozen(_candidate), do: %{}

  defp emit(state, outcome) do
    send(state.body, {:npc_runtime_outcome, outcome})
    deliver(state, {:outcome, outcome})
  end

  defp schedule(%{policy: nil}, _id), do: nil
  defp schedule(_state, id), do: Process.send_after(self(), {:skill_check, id}, @check_ms)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp start_skill(%{skill: nil} = state, command) do
    mind_snapshot = if command.skill == :speak, do: get_in(state.select, [:asked, :state])
    active = Skills.start(state.body, command, state.profile, state.observation, mind_snapshot)

    %{
      state
      | skill:
          Map.merge(active, %{
            timer: schedule(state, command.id),
            cancelling: nil,
            settled: [],
            policy_ref: nil,
            policy_pid: nil,
            jev_requests: 0,
            scheduler_requests: 0,
            scheduler_errors: 0
          })
    }
  end

  defp start_skill(state, command),
    do:
      emit(state, %{
        id: command.id,
        verb: command.skill,
        status: :rejected,
        reason: :skill_busy,
        data: nil
      })

  defp skill_outcome(state, id, step, outcome) do
    case state.skill do
      %{command: %{id: ^id}, cancelling: nil} = active ->
        send(active.pid, {:outcome, %{outcome | id: step}})
        state

      %{command: %{id: ^id}, cancelling: reason} when reason != nil and step == :stop ->
        settle_skill(state, outcome)

      # 取消已请求、终态未发，先把这次调用已提交的结果留在结束凭证。
      %{command: %{id: ^id}, cancelling: reason} = active when reason != nil ->
        settled = active.settled ++ [Map.delete(outcome, :id)]
        %{state | skill: %{active | settled: settled}}

      _ ->
        state
    end
  end

  # —— 对话通道（moduledoc）——

  # 玩家定向来话：统一形态（Tree 后端）正有活动在做时起一个回合；回合在途时再来的只记 dropped（它已进 heard 与 Life）。
  # 没有活动在做（树停在 choose_activity 等应答、或留着等重问）时不起回合：来话已在心智里，正常发问会看到它；
  # 留着的那次是否因此提前放行由 Selector 定（`ask_on_address/1`）。
  # 带中断策略的技能照旧在被直接叫到时立即检查一次（`Scheduler`）。
  defp address(
         %{dialogue_turn: nil, backend: NpcServer.Brain.Tree} = state,
         %{speaker_kind: 0} = speech
       ) do
    case Selector.current(state.select) do
      nil -> state |> wake_policy() |> ask_on_address()
      activity -> start_turn(state, speech, activity)
    end
  end

  defp address(%{dialogue_turn: %{}} = state, %{speaker_kind: 0} = speech) do
    log_turn(state, speech, :dropped, [])
    state
  end

  defp address(state, _speech), do: wake_policy(state)

  defp wake_policy(%{skill: %{command: %{id: id}}} = state) do
    send(self(), {:skill_check, id})
    state
  end

  defp wake_policy(state), do: state

  defp start_turn(state, speech, activity) do
    parent = self()
    %{profile: profile, observation: observation, context: context} = state
    history = Selector.history(state.select)
    cid = observation.self.entity_id

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result =
            with {:ok, question} <-
                   Selector.turn_question(
                     profile,
                     observation,
                     history,
                     speech,
                     activity,
                     context
                   ) do
              send(parent, {:select_asked, question})

              with {:ok, choice} <- Selector.ask(profile, question, "addressed", cid) do
                send(parent, {:dialogue_decided, self(), choice})
                carry_out(choice, profile, question.state, speech, cid)
              end
            end

          send(parent, {:dialogue_turn, self(), result})
        end,
        [:link, :monitor]
      )

    # 决策与写作共用对话空闲到期前的一个有界窗口；已发给 Scene 的 say 继续等 Body 返回。
    timer =
      Process.send_after(
        self(),
        {:dialogue_turn_timeout, pid},
        SceneServer.Dialogue.limits().idle_ms
      )

    log_turn(state, speech, :received, activity: activity)

    %{
      state
      | dialogue_turn: %{
          phase: :deciding,
          speech: speech,
          worker: %{pid: pid, ref: ref, timer: timer},
          started_ms: System.system_time(:millisecond)
        }
    }
  end

  # 在回合 worker 里：Jev 的决定 → 本回合的结果。“继续并答话”接着写一句；“继续不答”与“停下去做 X”直接交回。
  defp carry_out(%{activity: "keep_working_and_answer"}, profile, snapshot, speech, cid) do
    with {:ok, command, _metrics} <- Speak.reply(profile, snapshot, speech, cid),
         do: {:ok, {:say, command}}
  end

  defp carry_out(%{activity: "keep_working_silently"}, _, _, _, _), do: {:ok, :silent}
  defp carry_out(choice, _, _, _, _), do: {:ok, {:stop, choice}}

  defp turn_decided(
         %{dialogue_turn: %{worker: %{pid: worker}, speech: speech}} = state,
         worker,
         choice
       ) do
    log_turn(state, speech, :decided,
      chosen: choice.activity,
      confidence: choice.confidence,
      latency_ms: choice.latency_ms,
      recall_ms: choice.recall_ms
    )

    state
  end

  defp turn_decided(state, _, _), do: state

  defp finish_turn(
         %{
           dialogue_turn:
             %{phase: :deciding, worker: %{pid: worker} = task, speech: speech} = turn
         } = state,
         worker,
         result
       ) do
    stop_turn_worker(task)
    state = %{state | dialogue_turn: nil}

    case result do
      # 写好的一句以回合为号交给 Body；Scene 的裁决回来时（`turn_outcome/4`）回合才结束。
      {:ok, {:say, command}} ->
        id = {:dialogue, speech.conversation_id, speech.turn}
        Body.command(state.body, Map.put(command, :id, id))
        %{state | dialogue_turn: %{turn | phase: :speaking, worker: nil}}

      {:ok, :silent} ->
        log_turn(state, speech, :silent, [])
        state

      {:ok, {:stop, choice}} ->
        stop_for(state, speech, choice)

      {:error, reason, _metrics} ->
        log_turn(state, speech, :failed, reason: reason)
        state

      {:error, reason} ->
        log_turn(state, speech, :failed, reason: reason)
        state
    end
  end

  defp finish_turn(state, _, _), do: state

  # 停下：记预选，把正在做的活动记为 interrupted，放弃树在途的叶子（在途技能 → cancel_skill，移动 → stop），
  # 树的下一个事件从根重来，其 choose_activity 由预选应答。世界事务不撤销（与 `Brain.Social` 的抢占同一入口）。
  # 回合决定期间活动自己结束了（树已在问下一项）就没有可停的事：这次决定作废，正常发问的心智里已有这句来话。
  defp stop_for(state, speech, choice) do
    case Selector.current(state.select) do
      # 回合决定期间活动自己失败结束、发问留着：这次停下作废，但它是一次直呼的响应——是否提前放行按同一条规则判。
      nil ->
        log_turn(state, speech, :failed, reason: :no_activity_to_stop)
        ask_on_address(state)

      activity ->
        name = NpcServer.Life.State.person_name(speech.speaker_name)
        select = Selector.interrupted(state.select, "to talk with #{name}")
        {commands, mind} = NpcServer.Brain.Tree.halt(state.mind)
        log_turn(state, speech, :stopped, activity: activity, next: choice.activity)

        Enum.reduce(
          commands,
          %{state | select: select, preselected: choice, mind: mind},
          &execute(&2, &1)
        )
    end
  end

  defp turn_outcome(
         %{dialogue_turn: %{phase: :speaking, speech: speech}} = state,
         conversation,
         turn,
         outcome
       )
       when speech.conversation_id == conversation and speech.turn == turn do
    case outcome do
      %{status: :done, data: %{conversation_id: said_conversation, turn: said_turn}} ->
        log_turn(state, speech, :said,
          said_conversation_id: said_conversation,
          said_turn: said_turn
        )

      %{status: status, reason: reason} ->
        log_turn(state, speech, :failed, reason: reason || status)
    end

    %{state | dialogue_turn: nil}
  end

  defp turn_outcome(state, _, _, _), do: state

  # 会话丢失：取消在途的决定；已发给 Scene 的 say 由 Body 以终态结清。
  defp lose_turn(%{dialogue_turn: %{phase: :deciding, worker: task, speech: speech}} = state) do
    stop_turn_worker(task)
    log_turn(state, speech, :failed, reason: :session_lost)
    %{state | dialogue_turn: nil}
  end

  defp lose_turn(state), do: state

  defp stop_turn_worker(%{pid: pid, ref: ref, timer: timer}) do
    cancel_timer(timer)
    Process.demonitor(ref, [:flush])
    Process.exit(pid, :shutdown)
  end

  defp observe_turn(nil), do: nil

  defp observe_turn(%{phase: phase, speech: speech, started_ms: started_ms}),
    do: %{
      phase: phase,
      conversation_id: speech.conversation_id,
      turn: speech.turn,
      speaker_id: speech.speaker_id,
      speaker_epoch: speech.speaker_epoch,
      started_ms: started_ms
    }

  defp log_turn(state, speech, event, details) do
    fields = Enum.map_join(details, " ", fn {key, value} -> "#{key}=#{inspect(value)}" end)

    Logger.info(
      "npc_dialogue_turn cid=#{state.observation.self.entity_id} conversation_id=#{speech.conversation_id} " <>
        "turn=#{speech.turn} speaker_id=#{speech.speaker_id} speaker_epoch=#{speech.speaker_epoch} " <>
        "event=#{event} #{fields}"
    )
  end

  defp check_skill(%{policy: nil} = state, _), do: state

  defp check_skill(
         %{skill: %{command: %{id: id}, cancelling: nil, policy_ref: nil} = active} = state,
         id
       ) do
    parent = self()
    {module, config} = state.policy
    context = %{skill: active.command.skill, observation: state.observation, heard: state.heard}

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result = module.decide(context, config)

          send(parent, {:skill_verdict, id, result})
        end,
        [:link, :monitor]
      )

    %{
      state
      | skill: %{
          active
          | policy_ref: ref,
            policy_pid: pid,
            scheduler_requests: active.scheduler_requests + 1,
            jev_requests: active.jev_requests + if(module == NpcServer.Jev, do: 1, else: 0)
        }
    }
  end

  defp check_skill(state, _), do: state

  defp decide_skill(
         %{skill: %{command: %{id: id}, cancelling: nil} = active} = state,
         id,
         verdict
       ) do
    Process.demonitor(active.policy_ref, [:flush])
    state = %{state | skill: %{active | policy_ref: nil, policy_pid: nil}}

    case verdict do
      :continue -> reschedule(state)
      {:interrupt, reason} -> interrupt_skill(state, {:interrupted, reason})
      {:error, reason} -> check_failed(state, reason)
    end
  end

  defp decide_skill(state, _, _), do: state

  # 中断策略回答不了不等于该中断：技能照常进行，下次再查；失败次数随终态计量报告。
  defp check_failed(%{skill: active} = state, reason) do
    Logger.warning(
      "npc_interrupt_check_failed skill=#{active.command.skill} reason=#{inspect(reason)}"
    )

    reschedule(%{state | skill: %{active | scheduler_errors: active.scheduler_errors + 1}})
  end

  defp reschedule(%{skill: active} = state) do
    cancel_timer(active.timer)
    %{state | skill: %{active | timer: schedule(state, active.command.id)}}
  end

  defp interrupt_skill(%{skill: active} = state, reason) do
    cancel_timer(active.timer)
    if active.policy_pid, do: Process.exit(active.policy_pid, :shutdown)
    if active.policy_ref, do: Process.demonitor(active.policy_ref, [:flush])
    Process.exit(active.pid, :shutdown)

    # DOWN 后才发 settle 停止；它不能撤销已提交的世界事务，只有权威 done 才确认停止。
    %{state | skill: %{active | cancelling: reason, policy_ref: nil, policy_pid: nil}}
  end

  defp settle_skill(%{skill: active} = state, stop) do
    reason =
      if stop.status == :done,
        do: active.cancelling,
        else: {:stop_failed, stop.status, stop.reason}

    finish_skill(state, {:error, reason, @unknown_metrics})
  end

  defp finish_skill(%{skill: active} = state, result) do
    cancel_timer(active.timer)
    Process.demonitor(active.ref, [:flush])
    if active.policy_pid, do: Process.exit(active.policy_pid, :shutdown)
    if active.policy_ref, do: Process.demonitor(active.policy_ref, [:flush])

    {status, reason, data} =
      case result do
        {:ok, data} -> {:done, nil, data}
        {:error, reason, metrics} -> {:rejected, reason, %{metrics: metrics}}
      end

    # 子进程未返回统计时保留未知；父脑自己发出的 Jev 次数始终确知。
    metrics =
      Map.update(Map.get(data, :metrics, %{}), :jev_request_count, active.jev_requests, fn
        nil -> nil
        count -> count + active.jev_requests
      end)
      |> Map.put(:parent_jev_request_count, active.jev_requests)
      |> Map.put(:scheduler_request_count, active.scheduler_requests)
      |> Map.put(:scheduler_error_count, active.scheduler_errors)

    data = Map.put(data, :metrics, metrics)
    data = if active.settled == [], do: data, else: Map.put(data, :settled, active.settled)

    # 统一记录调用的终态；技能内部的领域经历仍由技能拥有，取消/崩溃也不会漏掉调用记录。
    actor = state.observation.self

    experience =
      "Skill #{active.command.skill}: status=#{status}; reason=#{inspect(reason)}; " <>
        "request=#{inspect(active.command.args, limit: 20, printable_limit: 350)}; " <>
        "last_check=#{inspect(Map.get(metrics, :last_check), limit: 30, printable_limit: 500)}; " <>
        "result=#{inspect(Map.take(data, [:definition_id, :seq, :instance_id]), limit: 10)}"

    data =
      case Memory.journal(
             state.memory,
             actor.entity_id,
             String.slice(experience, 0, 1500),
             actor.position
           ) do
        {:ok, _} -> data
        {:error, error} -> Map.put(data, :memory_error, error)
      end

    Logger.info(
      "npc_skill_outcome skill=#{active.command.skill} status=#{status} metrics=#{inspect(metrics)}"
    )

    emit(%{state | skill: nil}, %{
      id: active.command.id,
      verb: active.command.skill,
      status: status,
      reason: reason,
      data: data
    })
  end

  # 从本节点只读 ETS（或测试注入的 Weather pid）读取此刻权威天气快照；未配置或表为空时显式返回 nil。
  defp sample_weather(nil, _observation, _t_us), do: nil

  defp sample_weather(weather_ref, observation, t_us) do
    pos =
      case observation do
        %{self: %{position: {x, y, z}}} -> {x, y, z}
        %{position: {x, y, z}} -> {x, y, z}
        _ -> {0.0, 0.0, 0.0}
      end

    case VoxelRegion.Weather.sample_at(weather_ref, pos, t_us) do
      {:ok, sample} ->
        Map.take(sample, [
          :month,
          :air_temperature_c,
          :precipitation_mm_per_h,
          :snow_share,
          :wind_speed_mps,
          :wind_direction_deg,
          :cloud_coverage,
          :fog,
          :dust,
          :thunder_lightning,
          :relative_humidity
        ])

      :unavailable ->
        nil
    end
  end

  defp exit_kind({%{__struct__: module}, _}), do: module
  defp exit_kind(reason) when is_atom(reason), do: reason
  defp exit_kind(_), do: :worker_failed
end
