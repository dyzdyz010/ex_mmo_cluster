defmodule SceneServer.Movement.Player do
  @moduledoc "每个已鉴权 identity 的唯一输入与物理 owner；只消费 Scene 已发布的连续时间线。"
  use GenServer, restart: :temporary
  import Bitwise
  require Logger
  alias MmoContracts.{Session, Movement, Voxel, Weather}
  alias SceneServer.Movement.{InputSlots, CollisionUpdates, Replication, Clock, PlayerWire}
  alias MmoContracts.Harm
  alias VoxelRegion.CollisionStream
  alias SceneServer.Body
  alias SceneServer.Body.Snapshot

  # 空间天气按玩家位移动态刷新的阈值与过渡参数（设计稿 §5.3）。
  @spatial_weather_min_dy_m 10.0
  @spatial_weather_min_dxz_m 64.0
  @spatial_weather_teleport_dist_m 256.0
  @spatial_weather_min_interval_us 1_000_000
  @spatial_weather_blend_us 2_000_000
  @spatial_weather_teleport_blend_us 1_000_000

  # ---- 跨 Scene 移交（`seal_body/1` 导出、`init/1` 的 :import 分支导入，共用下面三张清单）
  # 新 Scene 据此重建身份与时间轴；导入时逐项解释，不原样覆盖。
  @timeline_fields [
    :id,
    :epoch,
    :kind,
    :profile,
    :identity,
    :state,
    :slots,
    :origin,
    :simulation_tick,
    :simulation_revision,
    :config,
    :content_version
  ]
  # 有区域流时一并移交的流位置与窗口状态，导入时原样恢复。
  @stream_fields [
    :stream,
    :stream_cursor,
    :window_domains,
    :requested_window,
    :window_pending,
    :queued_seq
  ]
  # 随角色走、原样带到新 Player 的状态。加一个跨 Scene 保留的字段只改这里。
  @carried_fields [
    :body,
    :body_heat,
    :food_cursors,
    :food_receipts_unacked,
    :body_exchange_j,
    :climate,
    :probe,
    :authority_ref,
    :food_receipt_ref,
    :revive,
    :movement_scales,
    :brace_recover_until_tick,
    :pending_impulses,
    :impulse_seq,
    :push_attribution,
    :life_generation,
    :effect_receipts,
    :tool_action,
    :teleported_at_us,
    :embedded
  ]

  @push_attribution_ttl_ticks 600
  @push_attribution_steady_ticks 90
  @body_step_s 1.0
  # 动量切片 3c（C4）：静止结构单向载荷聚合刷新间隔（15 模拟拍 ≈ 250 ms）。
  @structure_load_flush_interval_ticks 15

  @doc "动态拓扑变更（connect_neighbour / sync_neighbour_authority / set_transfer_targets）时同步在线/预备角色的权威、邻居与全分区路由表。"
  def update_topology_config(player, authority, neighbours, travel, transfer_targets \\ nil),
    do:
      GenServer.cast(
        player,
        {:update_topology_config, authority, neighbours, travel, transfer_targets}
      )

  @doc "由 Scene 的 DynamicSupervisor 创建；断线不从派生状态重启。"
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  @doc "Gate 直接转发已鉴权输入并冻结服务端接收时刻；测试时钟通过同一参数传入。"
  def input(
        player,
        identity,
        batch,
        received_us \\ {node(), System.monotonic_time(:microsecond),
         MmoContracts.ServerTime.server_us()}
      ),
      do: GenServer.cast(player, {:input, identity, batch, received_us})

  @doc "确认该会话自己的 bootstrap N/R。"
  def ready(player, identity, seq, revision),
    do: GenServer.cast(player, {:ready, identity, seq, revision})

  @doc "沿入场冻结的单调时钟映射回复。"
  def time_probe(player, identity, probe),
    do: GenServer.cast(player, {:time_probe, identity, probe})

  @doc "单个 owner 的即时事实；常态全场观测使用 Scene 的低频缓存。"
  def observe(player), do: GenServer.call(player, :observe)
  @doc "角色owner排序施法请求；默认等待300秒，超时显式取消本请求，已接纳结果仍未知且不回滚。"
  def spell(player, identity, request, ingress, timeout \\ 300_000) do
    ref = make_ref()

    try do
      GenServer.call(player, {:spell_request, ref, identity, request, ingress}, timeout)
    catch
      :exit, {:timeout, _} = reason ->
        GenServer.cast(player, {:cancel_spell_request, ref})
        exit(reason)
    end
  end

  @doc """
  传送信标出发（0x87）的角色 owner 入口：异步排进，调用方不等读条。request = `%{client_intent_seq, from, to}`。
  与施法共用一个动作槽（同时只有一个读条）；World 校验开始与结束，本进程计时、移动超过 0.25 m 即打断，
  放行后瞬移到目的落点（`relocate/2`）。结果恰好一个，经 `GenServer.reply(reply_to, {:ok, 0} | {:error, reason})`。
  """
  def beacon_travel(player, identity, request, {waiter, _} = reply_to) when is_pid(waiter),
    do: GenServer.cast(player, {:beacon, identity, request, reply_to})

  @doc """
  徒手分选一份混合矿（0x7F action 6，Voxim Docs/Items.md §3.2）的角色 owner 入口：与信标同一读条——异步排进、与施法和信标共用动作槽，
  World 校验开始与结束（`{:prepare_sort, ...}` / `{:commit_sort, ...}`），本进程计时；移动超过 0.25 m 或 `cancel_sort/2` 即打断、不扣料
  （`cast_cancelled`）。request 同 0x7F 解码形（material = 矿）。结果恰好一个，经 `GenServer.reply(reply_to, {:ok, seq} | {:error, reason})`。
  """
  def ore_sort(player, identity, request, {waiter, _} = reply_to) when is_pid(waiter),
    do: GenServer.cast(player, {:sort, identity, request, reply_to})

  @doc "取消当前分选（0x7F action 7）：等 World 开始校验或读条中即打断，回 `:ok`；没有分选或已在提交回 `{:error, :already_released}`。"
  def cancel_sort(player, identity), do: GenServer.call(player, {:cancel_sort, identity})

  @doc """
  传送回会话出生柱（NPC 原子 `teleport_to_spawn`；只给 NPC，没有线协议）的角色 owner 入口：异步排进，调用方不等读条。
  request = `%{client_intent_seq}`（与施法、信标同一防重放序号）。与施法 / 信标 / 分选共用动作槽，读条与打断距离见
  `teleport_terms/0`，移动打断回 `:teleport_moved`；不经 World（不写世界、不花材料）。放行后走死亡复活的同一瞬移
  （`relocate/3`：落点 = `state.probe` 柱上按入场规则现找的落脚处，找不到与复活同样以会话失败结束），冷却从放行时刻起算、
  按游戏钟（`MmoContracts.WorldTime`），由本进程持有、随 Scene 移交带走，会话重建后清零。
  结果恰好一个，经 `GenServer.reply(reply_to, …)`：瞬移生效时（`Voxel.Relocate` 的 apply_tick）`{:ok, %{from, to, apply_tick}}`；
  拒绝 `{:error, :dead | :cast_too_soon | :invalid_state | {:teleport_cooldown, 可再用时刻的 Unix 毫秒} | :teleport_moved |
  :cast_cancelled}`。决策稿 docs/10-active/cross-cutting/2026-11-24-npc-route-and-teleport-decision.md §5.5。
  """
  def teleport_to_spawn(player, identity, request, {waiter, _} = reply_to) when is_pid(waiter),
    do: GenServer.cast(player, {:teleport, identity, request, reply_to})

  # 传送回出生点的条款：读条秒数；冷却 = 1 游戏小时（游戏微秒，倍率 24 时现实 150 秒）；读条中离开起点多远即打断（米，信标与分选同一距离）。
  @teleport_windup_s 10
  @teleport_cooldown_game_us 3_600_000_000
  @channel_interrupt_m 0.25

  @doc "传送回出生点的条款：读条秒数、冷却游戏秒数、读条中的打断距离（米）。NPC 原子说明按它插值，不另写数字。"
  def teleport_terms,
    do: %{
      windup_s: @teleport_windup_s,
      cooldown_game_s: div(@teleport_cooldown_game_us, 1_000_000),
      interrupt_m: @channel_interrupt_m
    }

  # 读条动作种类 → World 的开始 / 结束消息（传送不经 World，不在表里）。
  @channel_prepare %{beacon: :prepare_beacon, sort: :prepare_sort}
  @channel_commit %{beacon: :commit_beacon, sort: :commit_sort}
  # 读条中走开即打断时回的原因。
  @channel_moved %{beacon: :beacon_moved, sort: :cast_cancelled, teleport: :teleport_moved}

  @doc """
  施放（0x82 action 1）的角色 owner 入口：异步排进与 `spell/4` 同一处理，调用方不等前摇。前摇与授权由本进程推进，
  World结算先回Player的本请求relay，再向原reply_to转交一次 `{tag, {:ok, %{seq, outcome, fail_step, caster}} | {:error, reason}}`；
  立即拒绝（`cast_too_soon`、`dead`、`invalid_state` 等）、系统撤销（移交 / 下线 / 等待者退出：`cast_cancelled`）与会话结束
  （`invalid_session`）经同一 `reply_to`，本进程处理到的每次施放恰好一个回复；处理前本进程已退出则没有回复，调用方以本进程的
  DOWN 收尾（Dispatch 的等待进程与 Body 都监视它）。成功结算的施法者状态由 World 先发往 `ingress.caster_recipient`
  （`{pid, ref}` → `{:mmo_spell_reply, ref, request, reply}`）。函数头要求两者都是 `{pid, tag}`：缺 caster_recipient 时
  World 在结算出口 KeyError（能力库设计稿 F26 / S4）。调用方只有 Gate 的 `Dispatch` 与 NPC `Body`。

  前摇打断（魔法 v2 切片 6，设计 §5.5 打断行；落地稿 D7：本进程是唯一 owner）：主动取消（action 2）、离开前摇起点超过
  0.25 m、Body 新增创伤、World 报来施法者处的干预扰乱量达阈值（`{:windup_disrupted, key, dose}`），原因依次为
  `interrupted_cancelled / moved / wounded / disrupted`（决策稿 Q6-4）。本进程按前摇已流逝时间对照 World 广播的各步时长
  求进行中的步 k（第 1 步调整段内为 0），发 `{:cancel_cast, key, reason, k}`；World 接纳前摇后的结账与回复都归 World：
  k = 0 回 `{:error, reason}`，k ≥ 1 按第 k 步中断扣费并回 `{:ok, %{outcome: reason, fail_step: k, ...}}`。
  """
  def cast_spell(
        player,
        identity,
        request,
        %{caster_recipient: {recipient, _}} = ingress,
        {waiter, _} = reply_to
      )
      when is_pid(recipient) and is_pid(waiter),
      do: GenServer.cast(player, {:spell, identity, request, ingress, reply_to})

  @doc """
  非工具世界写意图（生产、附件、prefab、发布）与 World refresh 的角色 owner 接纳：同一 identity、已 ready、
  不在移交或失败中，再依次拒绝施法中（`:casting`）与死亡（`:dead`）；通过时返回当前 actor。
  它也是 NPC 技能上下文（`NpcServer.Body.skill_context/1`）与 `design_house` 每轮请求、look / inspect、
  记忆工具前刷新 actor 的来源：死亡期间技能无法开始（`:dead`）；进行中的 `design_house` 的这些工具回
  `error: dead`，下一轮模型请求前以 `dead` 结束。
  """
  def tool_context(player, identity), do: GenServer.call(player, {:tool_context, identity})

  @doc """
  Player 进程是否仍在运行（进程层面，不是角色生死）。Scene 可以跑在 peer 节点（`WorldServer.Topology`），
  而 `Process.alive?/1` 只接受本地 pid：远端 pid 经 `:erpc` 在其节点上判定，节点已断开视为已退出；
  其余 `:erpc` 错误（如超时）照常抛出，不当作已退出。
  """
  def running?(player) when node(player) == node(), do: Process.alive?(player)

  def running?(player) do
    :erpc.call(node(player), :erlang, :is_process_alive, [player], 1_000)
  catch
    :error, {:erpc, :noconnection} -> false
  end

  @doc "登记一次工具动作；重投读取原结果，未完成的重投不再次授权。"
  def authorize_tool(player, identity, request, ingress),
    do: GenServer.call(player, {:authorize_tool, identity, request, ingress})

  @doc "请求 worker 交回领域结果，不在角色 owner 内等待 World。"
  def finish_tool(player, key, result), do: GenServer.call(player, {:finish_tool, key, result})
  @doc "只读身体命中快照，生命代次与连接 epoch 分开。"
  def hit_context(player, body_for \\ nil), do: target_call(player, {:hit_context, body_for})

  @doc """
  离散作用的唯一投递入口（Voxim `Docs/Combat-Action-Design.md` §1.1）：工具冲击与投射物热。
  目标 owner 统一去重、复核生命／身份／owner 状态与作用许可，回执与身体同笔存档。
  """
  def receive_effect(player, effect), do: target_call(player, {:receive_effect, effect})

  # 目标可在 Scene 候选采样后离场；目标 owner 退出是明确拒绝，不断开攻击者的请求 worker。
  defp target_call(player, request) do
    GenServer.call(player, request)
  catch
    :exit, _ -> {:error, :invalid_state}
  end

  @doc "只读完整身体与持久化游标，不包含移动或碰撞状态。"
  def body_snapshot(player), do: GenServer.call(player, :body_snapshot)
  @doc "停止接收身体作用并完成存档后退出；供重连交接同步等待。仅进程已退出或确认落盘停机才返回 :ok，超时显式返回错误。"
  def stop(player) do
    GenServer.call(player, :stop)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:normal, _} -> :ok
    :exit, {:shutdown, _} -> :ok
    :exit, {{:shutdown, _}, _} -> :ok
    :exit, {:timeout, _} = reason -> {:error, {:stop_timeout, reason}}
    :exit, reason -> {:error, {:stop_failed, reason}}
  end

  @doc """
  只测试 GM 瞬移（`VoxelRegion.World.Gm` 同一部署开关 VOXIM_GM_TOOLS，不进分发）：从米制 position 向下扫到第一个
  合法站立处（同出生点的 find_spawn），只要求胶囊容得下，不要求正好落在 position；须在已送达的碰撞窗口内。
  不写 World；输入序号、时钟与复制照常推进。返回 `{:ok, 实际位置}`。
  """
  def gm_teleport(player, position), do: GenServer.call(player, {:gm_teleport, position})

  def seal(player, identity), do: GenServer.call(player, {:seal, identity})
  def activate(player, identity), do: GenServer.call(player, {:activate, identity})

  @impl true
  def init(opts) do
    state =
      Map.new(opts)
      |> Map.put_new(:profile, MmoContracts.Relation.blank())
      |> Map.merge(%{
        state: nil,
        baseline: nil,
        ready: false,
        clock_ready: false,
        slots: nil,
        origin: nil,
        simulation_tick: 0,
        simulation_revision: 0,
        tick: 0,
        physics_steps: 0,
        step_us: 0,
        # 1b 几何变更触发有界恢复与显式嵌入状态：仅在 collision_revision 变化拍调用 recover_geometry，
        # 无合格解时冻结普通步进并清零速度，保留输入 ACK、碰撞更新与重定位契约。
        embedded: false,
        recovery_checks: 0,
        recoveries: 0,
        rejected_inputs: 0,
        old_identity: 0,
        substitutions: 0,
        failure: nil,
        transfer: nil,
        deferred: [],
        private_timeline: false,
        queued_seq: 0,
        resume_pending: false,
        stream: nil,
        stream_cursor: 0,
        window_domains: [],
        requested_window: nil,
        window_pending: false,
        # 身体由 Player 独占；存档不恢复会话位置。
        # body_heat = 自上次 1 Hz 推进以来 World 回传的接触热累计；body_exchange_j = 本端收到的接触热总和（与 World 账同值）。
        body: Body.new(),
        body_store: Keyword.get(opts, :body_store, {DataService.BodyStore, []}),
        body_owned: false,
        body_fence: nil,
        food_cursors: %{},
        food_receipts_unacked: false,
        boundary_miss_logged: false,
        body_heat: %{q_j: 0.0, tissue_j: 0.0, max_contact_k: nil, sole_k: nil, immersed: 0.0},
        body_repair: {0.0, 0.0},
        body_exchange_j: 0.0,
        body_sent: nil,
        # 冻伤／腿伤与输入限幅的已发布变化点（新到旧）；固定步按自己的 tick 消费，积压不追溯应用新身体状态。
        movement_scales: [{0, 1.0, 1.0}],
        # 空中蓄势缓冲（Hold-to-Brace）成功卸力后的收势限速截止 tick（设计 §7.2 F1，候选 0.35 s = 21 ticks）；
        # nil 表示当前无收势限速。经既有 movement_scales 发布 input_limit，不新增 Session.State 字段。
        brace_recover_until_tick: nil,
        # 动量切片 2（设计 §9.1 / D5）：已定拍待在 apply_tick 执行的外力冲量队列与单调序列号。
        pending_impulses: [],
        impulse_seq: 0,
        # 动量切片 2（设计 §11.2 F2）：单槽推落归因标签（外力推飞后 10 s 内二次撞伤归责，站稳 1.5 s 或主动起跳清除）。
        push_attribution: nil,
        # 动量切片 3c（C4）：静止结构单向载荷聚合器（%{{seq, n} => %{impulse_ns, support_ticks, max_approach_mps, hit_count}}）与上次刷新拍号。
        pending_structure_loads: %{},
        structure_load_flush_tick: 0,
        # 动量切片 4：最近固定步的水体淹没比例与脚下表面响应分类（只读遥测）。
        water_immersion: 0.0,
        foot_surface_class: 0,
        action: nil,
        action_seq: 0,
        # 只持有本Player转交的施法/报价等待；World接纳和支付真值仍由原owner维护。
        spell_requests: %{},
        tool_action: nil,
        life_generation: System.unique_integer([:positive, :monotonic]),
        # 已接纳离散作用的回执（工具冲击、投射物热），按作用 key 去重；随身体存档与 Scene 移交，复活不清空。
        effect_receipts: %{},
        # 身体闭环 H2：复活瞬移进度。nil 无；:pending 待请求出生点窗口（流送）；:window 已请求、等窗口安装；
        # {tick, state} 在模拟 tick 之前把状态换成出生点（`relocated/1`）。
        revive: nil,
        # 瞬移目标探针柱（复活、传送信标或传送回出生点）与原因（:death | :beacon | :teleport，进瞬移事件）；
        # revive 状态机推进期间有效，换完清空。
        relocate_to: nil,
        relocate_reason: nil,
        # 传送回出生点：上次放行的墙钟微秒（冷却按游戏钟从它起算，随 Scene 移交带走）；放行后、落地前等回执的调用方。
        teleported_at_us: nil,
        teleport_reply: nil,
        # 热环境（全局 ambient_kelvin + 可选气候区），来自 World 快照的 property_context；身体按所在格取空气温度。
        climate: nil,
        # 权威天气宏观缓存（{WorldClock, macro_snapshot, config_id, recv_mono} | nil）与局部空间刷新追踪。
        weather: Keyword.get(opts, :weather),
        weather_ets_table:
          Keyword.get(opts, :weather_ets_table, VoxelRegion.Weather.default_ets_table()),
        last_weather_clock: nil,
        last_weather_frame: nil,
        last_weather_pos: nil,
        last_spatial_weather_us: 0,
        weather_settle_at_us: nil,
        # 周期身体快照落盘节流时间（monotonic ms）；死亡/受伤/进食/停机/移交仍立即同步落盘。
        body_persisted_at_ms: 0
      })

    case Keyword.get(opts, :import) do
      nil ->
        case restore_body(state) do
          {:ok, restored} -> {:ok, finish_init(restored, opts)}
          {:error, :stale_owner} -> {:stop, :stale_owner}
        end

      cut ->
        imported_slots =
          %{cut.slots | identity: state.identity}
          |> InputSlots.with_ready_timeout(Map.get(cut, :transfer_ready_timeout_ms))

        imported =
          Map.merge(state, %{
            state: cut.state,
            baseline: {cut.transaction_seq, cut.simulation_revision},
            ready: true,
            clock_ready: true,
            slots: imported_slots,
            origin: cut.origin,
            simulation_tick: cut.simulation_tick,
            simulation_revision: cut.simulation_revision,
            tick: cut.published_tick,
            transfer: :prepared,
            private_timeline: true,
            queued_seq: cut.transaction_seq,
            resume_pending: true
          })
          |> Map.merge(Map.take(cut, @carried_fields))
          |> tap(fn _ -> schedule_body() end)
          |> enqueue_tail(Keyword.fetch!(opts, :tail))

        {:ok, finish_init(imported, opts)}
    end
  end

  defp finish_init(state, opts) do
    state =
      case Keyword.get(opts, :import) do
        %{stream: stream} = cut when stream != nil ->
          state =
            Map.merge(
              state,
              Map.take(cut, @stream_fields)
            )

          Process.monitor(stream)

          :ok =
            CollisionStream.attach(stream, self(), cut.stream_cursor, simulation_windows(state))

          state

        nil ->
          if state.config.streaming_radius > 0 do
            box =
              CollisionStream.box(state.probe, state.config.streaming_radius)

            {:ok, stream} =
              CollisionStream.start(Keyword.fetch!(opts, :authority_ref), state.gate, self(), box)

            Process.monitor(stream)

            %{
              state
              | stream: stream,
                private_timeline: true,
                requested_window: box,
                window_pending: true,
                tick: Keyword.get(opts, :initial_tick, 0)
            }
          else
            state
          end

        _ ->
          state |> private_ticks(Keyword.fetch!(opts, :tick))
      end

    # 只读验收证据：在真实创建/移交完成处绑定来源与已鉴权角色。
    if state.stream do
      Logger.info(
        Jason.encode!(%{
          event: "liquid_stream_identity",
          stream_pid: inspect(state.stream),
          character: state.id,
          session_epoch: state.identity.session_epoch
        })
      )
    end

    Process.monitor(state.scene)
    Process.monitor(state.gate)

    # cut与tail已分别导入碰撞/输入及有序队列；不再保留交接前的完整副本。
    Map.drop(state, [:import, :tail])
  end

  @impl true
  def handle_call({:spell_request, ref, identity, request, ingress}, from, state),
    do: handle_spell(identity, request, ingress, from, ref, state)

  # 现有直接调用方仍可用原消息；公共wrapper另带显式超时取消身份。
  def handle_call({:spell, identity, request, ingress}, from, state),
    do: handle_spell(identity, request, ingress, from, make_ref(), state)

  def handle_call(
        {:cancel_sort, identity},
        _,
        %{identity: identity, action: %{kind: :sort, phase: phase}} = state
      )
      when phase in [:preparing, :windup],
      do: {:reply, :ok, cancel_cast(state, :cast_cancelled)}

  def handle_call({:cancel_sort, _}, _, state), do: {:reply, {:error, :already_released}, state}

  def handle_call({:tool_context, identity}, _, %{identity: identity, action: action} = state)
      when action != nil,
      do: {:reply, {:error, :casting}, state}

  # 死亡门：放置、合成、附件、prefab、发布与 World 写意图的 refresh 都经这里，死后统一回 dead（与 authorize_tool 同序：施法互斥在前）。
  def handle_call(
        {:tool_context, identity},
        _,
        %{identity: identity, ready: true, transfer: nil, failure: nil, body: %{status: :dead}} =
          state
      ),
      do: {:reply, {:error, :dead}, state}

  def handle_call(
        {:tool_context, identity},
        _,
        %{identity: identity, ready: true, transfer: nil, failure: nil} = state
      ),
      do:
        {:reply, {:ok, Map.put(actor_context(state), :refresh, &__MODULE__.tool_context/2)},
         state}

  def handle_call({:tool_context, _}, _, state), do: {:reply, {:error, :invalid_state}, state}

  def handle_call(
        {:authorize_tool, identity, request, ingress},
        _,
        %{identity: identity, ready: true, transfer: nil, failure: nil} = state
      ) do
    key = MmoContracts.Action.key(identity, request.client_intent_seq)
    previous = state.tool_action

    cond do
      previous != nil and previous.key == key and previous.request == request ->
        {:reply, {:done, previous.result || {:error, :action_pending}}, state}

      previous != nil and request.client_intent_seq <= previous.request.client_intent_seq ->
        {:reply, {:error, :replayed_attack}, state}

      state.action != nil ->
        {:reply, {:error, :casting}, state}

      state.body.status == :dead ->
        {:reply, {:error, :dead}, state}

      true ->
        actor =
          actor_context(state)
          |> Map.merge(ingress)
          |> Map.merge(%{
            action_key: key,
            life_generation: state.life_generation,
            scene: state.scene,
            refresh: &__MODULE__.tool_context/2
          })

        next =
          if request.action == 0,
            do: state,
            else: %{state | tool_action: %{key: key, request: request, result: nil}}

        {:reply, {:ok, actor}, next}
    end
  end

  def handle_call({:authorize_tool, _, _, _}, _, state),
    do: {:reply, {:error, :invalid_state}, state}

  def handle_call({:finish_tool, key, result}, _, %{tool_action: %{key: key} = action} = state),
    do: {:reply, result, %{state | tool_action: %{action | result: result}}}

  def handle_call({:finish_tool, _, result}, _, state), do: {:reply, result, state}

  def handle_call(
        {:hit_context, body_for},
        _,
        %{ready: true, transfer: nil, failure: nil} = state
      ) do
    {:reply,
     {:ok,
      %{
        player: self(),
        id: state.id,
        identity: state.identity,
        life_generation: state.life_generation,
        position: state.state.position,
        # 该确认位置对应的模拟 tick；只进 voxel_area_tool 观察日志。
        sim_tick: state.simulation_tick,
        velocity: state.state.velocity,
        profile: state.config.profile,
        scope: Map.get(state.config, :combat_scope),
        status: state.body.status,
        # 局部接触组织块此刻的温度（含已收未推进的组织热）与热容：结构命中人物时 World 按它把热份额至多加热到
        # T_port（魔法 v2 切片 5，Q5-2）。
        tissue_k: state.body.tissue_k + state.body_heat.tissue_j / Body.tissue_capacity_j_per_k(),
        tissue_c_j_per_k: Body.tissue_capacity_j_per_k(),
        body: if(state.id == body_for, do: Body.report(state.body, 1.0), else: nil)
      }}, state}
  end

  def handle_call({:hit_context, _}, _, state), do: {:reply, {:error, :invalid_state}, state}

  def handle_call({:receive_effect, effect}, from, state) do
    receipts = state.effect_receipts
    self_effect? = Map.get(effect, :actor) != nil and Map.get(effect.actor, :cid) == state.id
    bypass_harm? = self_effect? or Map.get(effect, :bypass_harm, false) == true

    cond do
      Map.has_key?(receipts, effect.key) ->
        receipt = Map.fetch!(receipts, effect.key)
        log_impulse_replay(state, effect, receipt)
        {:reply, {:ok, receipt}, state}

      Enum.any?(state.pending_impulses, &(&1.effect.key == effect.key)) ->
        attach_pending_impulse_reply(state, effect.key, from)

      state.life_generation != effect.target.life_generation or state.body.status == :dead ->
        {:reply, {:error, :stale_life}, state}

      state.identity != effect.target.identity or state.id != effect.target.id ->
        {:reply, {:error, :stale_owner}, state}

      not state.ready or state.transfer != nil or state.failure != nil ->
        {:reply, {:error, :invalid_state}, state}

      not bypass_harm? and
          not Harm.permitted?(
            Map.get(state.config, :combat_scope),
            effect.actor.position,
            state.state.position
          ) ->
        {:reply, {:error, :combat_not_permitted}, state}

      true ->
        case impulse_for_effect(state, effect) do
          {:impulse, impulse_ns, source_kind} ->
            requested_tick =
              case Map.get(effect, :impact_time_us) do
                us when is_integer(us) -> Clock.tick_at_us(state, us)
                _ -> state.tick + 1
              end

            apply_tick = max(state.tick + 1, max(state.simulation_tick + 1, requested_tick))
            impulse_seq = state.impulse_seq + 1

            reliable(state, :voxel, %Movement.Impulse{
              identity: state.identity,
              apply_tick: apply_tick,
              impulse_seq: impulse_seq,
              impulse_ns: impulse_ns,
              source_kind: source_kind
            })

            item = %{
              apply_tick: apply_tick,
              impulse_seq: impulse_seq,
              impulse_ns: impulse_ns,
              source_kind: source_kind,
              effect: effect,
              reply_to: from
            }

            next = %{
              state
              | impulse_seq: impulse_seq,
                pending_impulses: state.pending_impulses ++ [item]
            }

            character_event(next, next, :movement_impulse, %{
              effect_key: inspect(effect.key),
              source_kind: source_kind,
              apply_tick: apply_tick,
              impulse_seq: impulse_seq,
              impulse_ns: Tuple.to_list(impulse_ns),
              disposition: :queued
            })

            # D5：挂起调用方 from 不阻塞 Player 与 World，到达 apply_tick 结算后单次 GenServer.reply。
            {:noreply, next}

          :none ->
            {receipt, next} = apply_effect(state, effect)

            next =
              %{next | effect_receipts: Map.put(receipts, effect.key, receipt)}
              |> persist_body()

            next =
              if next.body.traumas != state.body.traumas do
                next |> interrupt_spell(:interrupted_wounded) |> publish_movement_scale(next.body)
              else
                next
              end

            {:reply, {:ok, receipt}, publish_effect(next, effect, receipt)}
        end
    end
  end

  def handle_call({:gm_teleport, {x, y, z} = probe}, _, state)
      when is_float(x) and is_float(y) and is_float(z) do
    cond do
      not VoxelRegion.World.Gm.enabled?() ->
        {:reply, {:error, :gm_disabled}, state}

      not (state.ready and state.failure == nil and state.transfer == nil) ->
        {:reply, {:error, :invalid_state}, state}

      true ->
        case find_spawn(state, probe) do
          {:ok, {position, velocity, grounded}} ->
            Logger.info(
              "voxim_gm_teleport entity=#{state.id} probe=#{inspect(probe)} from=#{inspect(state.state.position)} to=#{inspect(position)}"
            )

            next_state =
              %{
                state
                | state: %{
                    state.state
                    | position: position,
                      velocity: velocity,
                      grounded: grounded
                  },
                  embedded: false
              }
              |> maybe_notify_embedded(state.embedded, :gm_teleport)

            {:reply, {:ok, position}, next_state}

          :outside ->
            {:reply, {:error, :outside_collision_window}, state}

          _ ->
            {:reply, {:error, :no_room}, state}
        end
    end
  end

  def handle_call(:observe, _, state), do: {:reply, observation(state), state}

  def handle_call(:body_snapshot, _, state), do: {:reply, Snapshot.take(state), state}
  def handle_call(:stop, from, state), do: begin_body_detach(state, :stop, from)

  def handle_call({:seal, identity}, from, %{identity: identity, transfer: :requested} = state),
    do: begin_body_detach(state, :seal, from)

  def handle_call({:activate, identity}, _, %{identity: identity, transfer: :prepared} = state) do
    {store, opts} = state.body_store

    case store.claim(state.id, state.identity.session_epoch, opts) do
      {:ok, _} ->
        state = persist_body(%{state | body_owned: true})

        if state.body_owned do
          state = maybe_ack_pending_food(state)

          for {tick, events} <- Enum.reverse(state.deferred),
              do: emit_transactions(state, tick, events)

          state =
            %{state | transfer: nil, deferred: [], body_owned: true, boundary_miss_logged: false}
            |> register_body_contact()
            |> send_weather(true)
            |> advance()
            |> publish()
            |> sync_embedded_to_controller()
            # 移交后的新 owner 在激活时接替在场（旧 owner seal 时已推 :absent；World 按 pid 登记，先后无关）。
            |> push_presence(:present)

          fence(state)
          {:reply, :ok, state}
        else
          {:stop, :normal, {:error, :stale_owner}, state}
        end

      {:error, :stale_owner} ->
        Logger.warning(
          "voxim_player body_activate_superseded id=#{state.id} session_epoch=#{state.identity.session_epoch}"
        )

        {:stop, :normal, {:error, :stale_owner}, %{state | body_owned: false}}
    end
  end

  # `cast_spell/5` 的异步形：与同步施法同一处理，立即回复改由 GenServer.reply 发给调用方给的 reply_to。
  @impl true
  def handle_cast({:cancel_spell_request, ref}, state),
    do: {:noreply, cancel_spell_request(state, ref, :cast_cancelled)}

  def handle_cast({:spell, identity, request, ingress, from}, state) do
    case handle_call({:spell, identity, request, ingress}, from, state) do
      {:reply, reply, next} ->
        GenServer.reply(from, reply)
        {:noreply, next}

      {:noreply, next} ->
        {:noreply, next}
    end
  end

  # 信标与分选的读条：同一动作槽、同一防重放序号；开始交 World 校验，结果回 `{:beacon_prepared | :sort_prepared, key, result}`。
  def handle_cast(
        {kind, identity, request, from},
        %{identity: identity, ready: true, transfer: nil, failure: nil} = state
      )
      when kind in [:beacon, :sort] and state.authority_ref != nil do
    cond do
      state.body.status == :dead ->
        GenServer.reply(from, {:error, :dead})
        {:noreply, state}

      state.action != nil or request.client_intent_seq <= state.action_seq ->
        GenServer.reply(from, {:error, :cast_too_soon})
        {:noreply, state}

      true ->
        key = MmoContracts.Action.key(identity, request.client_intent_seq)
        send(state.authority_ref, {@channel_prepare[kind], key, actor_context(state), request})

        action = %{
          key: key,
          kind: kind,
          request: request,
          phase: :preparing,
          timer: nil,
          from: from,
          origin: nil
        }

        next = %{state | action: action, action_seq: request.client_intent_seq}
        {:noreply, publish_movement_scale(next, next.body)}
    end
  end

  # 传送回出生点：不经 World，本进程直接开始读条（起点即此刻位置）；冷却由本进程按游戏钟判。
  def handle_cast(
        {:teleport, identity, request, from},
        %{identity: identity, ready: true, transfer: nil, failure: nil} = state
      ) do
    ready_at = teleport_ready_at(state)

    reject = fn reason, facts ->
      character_event(
        state,
        state,
        :teleport_rejected,
        Map.merge(%{client_intent_seq: request.client_intent_seq, reason: reason}, facts)
      )

      {:noreply, state}
    end

    cond do
      state.body.status == :dead ->
        GenServer.reply(from, {:error, :dead})
        reject.(:dead, %{})

      state.action != nil or request.client_intent_seq <= state.action_seq ->
        GenServer.reply(from, {:error, :cast_too_soon})
        reject.(:cast_too_soon, %{})

      ready_at != nil and System.system_time(:microsecond) < ready_at ->
        ready_at_ms = div(ready_at + 999, 1000)
        GenServer.reply(from, {:error, {:teleport_cooldown, ready_at_ms}})
        reject.(:teleport_cooldown, %{ready_at_ms: ready_at_ms})

      true ->
        key = MmoContracts.Action.key(identity, request.client_intent_seq)
        timer = Process.send_after(self(), {:release_cast, key}, @teleport_windup_s * 1000)

        character_event(state, state, :teleport_channel, %{
          client_intent_seq: request.client_intent_seq,
          from: Tuple.to_list(state.state.position),
          probe: Tuple.to_list(state.probe),
          windup_s: @teleport_windup_s
        })

        action = %{
          key: key,
          kind: :teleport,
          request: request,
          phase: :windup,
          timer: timer,
          from: from,
          origin: state.state.position
        }

        next = %{state | action: action, action_seq: request.client_intent_seq}
        {:noreply, publish_movement_scale(next, next.body)}
    end
  end

  def handle_cast({kind, _, _, from}, state) when kind in [:beacon, :sort, :teleport] do
    GenServer.reply(from, {:error, :invalid_state})
    {:noreply, state}
  end

  def handle_cast({:input, _, _, _}, %{transfer: :sealed} = state),
    do: {:noreply, %{state | old_identity: state.old_identity + 1}}

  def handle_cast({:ready, identity, seq, revision}, %{identity: identity} = state) do
    if state.baseline == {seq, revision},
      do: {:noreply, push_presence(%{state | ready: true}, :present)},
      else: finish(fail(state, 8))
  end

  def handle_cast(
        {:time_probe, identity, %Session.TimeProbe{} = probe},
        %{identity: identity} = state
      ) do
    received = server_time(state)
    {sent, tick} = Clock.sample(state)

    reliable(state, :control, %Session.TimeReply{
      request_id: probe.request_id,
      client_send_us: probe.client_send_us,
      server_receive_us: received,
      server_send_us: sent,
      server_tick: tick
    })

    {:noreply, %{state | clock_ready: true}}
  end

  def handle_cast(
        {:input, identity, %Movement.InputBatch{identity: identity} = batch, arrived},
        %{identity: identity} = state
      ) do
    arrived = input_monotonic(state, arrived)

    state =
      if state.slots == nil do
        input_arrivals(state, identity, state, batch.frames, :not_started, arrived)
        %{state | rejected_inputs: state.rejected_inputs + 1}
      else
        {slots, result, decisions} =
          InputSlots.receive_batch_observed(state.slots, batch, Clock.due_tick(state, arrived))

        for {frame, disposition} <- decisions,
            do: input_arrivals(state, identity, state, [frame], disposition, arrived)

        %{
          state
          | slots: slots,
            rejected_inputs: state.rejected_inputs + if(result == :accepted, do: 0, else: 1)
        }
        |> advance()
      end

    finish(state)
  end

  def handle_cast(
        {:update_topology_config, authority, neighbours, travel, transfer_targets},
        state
      ) do
    config = %{
      state.config
      | authority: authority,
        neighbours: neighbours,
        travel: travel,
        transfer_targets:
          if(is_nil(transfer_targets),
            do: Map.get(state.config, :transfer_targets, []),
            else: transfer_targets
          )
    }

    {:noreply, %{state | config: config, boundary_miss_logged: false}}
  end

  def handle_cast(:stop, state), do: begin_body_detach(state, :stop, nil)
  def handle_cast(_, state), do: {:noreply, %{state | old_identity: state.old_identity + 1}}

  @impl true
  def handle_info({{:spell_reply, ref}, reply}, state) do
    case Map.pop(state.spell_requests, ref) do
      {nil, _} ->
        {:noreply, state}

      {request, pending} ->
        Process.demonitor(request.monitor, [:flush])
        GenServer.reply(request.from, reply)
        Logger.info("voxel_player_spell_wait request=#{inspect(ref)} status=completed")
        {:noreply, %{state | spell_requests: pending}}
    end
  end

  # 施放前摇（魔法 v2，设计 v2.11 W1；落地稿 D7：本进程是前摇计时器的唯一 owner，World 只回判定结果）。
  # World 接纳前摇后给出计划 %{windup_s, checkpoint_s}：checkpoint_s 非 nil 表示 World 预判出第 k 步中断，计时器先设在
  # t_k（第 k 步结束），到时发 `{:check_cast, key, actor, request}` 请 World 用当时的值重判第 1..k 步；回 :continue 则为
  # 剩余前摇重设计时器，回 :ended 表示 World 已结算（或这次施放已不存在），动作槽清空。没有预判时计时器直接设在前摇终点。
  # 两段计时按整毫秒切分（ceil(t_k)、ceil(windup) − ceil(t_k)），总长与无检查时相同。
  # 计划里的 `steps`（各步 {调整, 注能} 秒）与此刻的单调时钟随动作槽保存，打断时据此求进行中的步 k（`interrupt_spell/2`）。
  # `basic_attack` 是 World 在前摇开始时判定的“持物普攻”（本进程不解析程序、不查持物表）；
  # `allow_move` 是 World 判定的“前摇中允许移动而不打断”（持物普攻与〈聚〉 U4 等，缺省回退到 `basic_attack`）：
  # 为真时免除移动打断，受伤、驱散剂量与主动取消照样打断。
  def handle_info(
        {:cast_prepared, key,
         %{
           windup_s: windup_s,
           checkpoint_s: checkpoint_s,
           steps: steps,
           basic_attack: basic_attack
         } = plan},
        %{action: %{key: key, phase: :preparing} = action} = state
      ) do
    {message, delay_ms} =
      if checkpoint_s,
        do: {{:cast_checkpoint, key}, ceil(checkpoint_s * 1000)},
        else: {{:release_cast, key}, ceil(windup_s * 1000)}

    timer = Process.send_after(self(), message, delay_ms)

    action =
      Map.merge(action, %{
        phase: :windup,
        timer: timer,
        windup_s: windup_s,
        checkpoint_s: checkpoint_s,
        steps: steps,
        basic_attack: basic_attack,
        allow_move: Map.get(plan, :allow_move, basic_attack),
        started_ms: System.monotonic_time(:millisecond)
      })

    {:noreply, %{state | action: action}}
  end

  def handle_info({:cast_prepared, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:cast_checkpoint, key},
        %{action: %{key: key, phase: :windup} = action} = state
      ) do
    if state.body.status == :dead or state.failure != nil or state.transfer != nil do
      {:noreply, cancel_cast(state, :cast_cancelled)}
    else
      actor = actor_context(state)

      character_event(state, state, :cast_checkpoint, %{
        client_intent_seq: action.request.client_intent_seq,
        checkpoint_s: action.checkpoint_s,
        coherence_factor: actor.coherence_factor
      })

      send(state.authority_ref, {:check_cast, key, actor, action.request})
      {:noreply, %{state | action: %{action | phase: :checking, timer: nil}}}
    end
  end

  def handle_info({:cast_checkpoint, _}, state), do: {:noreply, state}

  def handle_info(
        {:cast_checked, key, :continue},
        %{action: %{key: key, phase: :checking} = action} = state
      ) do
    remaining_ms = max(ceil(action.windup_s * 1000) - ceil(action.checkpoint_s * 1000), 0)
    timer = Process.send_after(self(), {:release_cast, key}, remaining_ms)
    {:noreply, %{state | action: %{action | phase: :windup, timer: timer, checkpoint_s: nil}}}
  end

  def handle_info({:cast_checked, key, :ended}, %{action: %{key: key}} = state),
    do: {:noreply, clear_cast(state)}

  def handle_info({:cast_checked, _, _}, state), do: {:noreply, state}

  # 干预剂量打断（设计 §5.5、§7.3；落地稿 D7）：World 在热提交拍累计施法者处的扰乱量，首次达到阈值时报来一次；
  # 本进程只在这次施放仍在前摇时打断，已出手、已结束或换了动作的旧通知忽略。
  def handle_info(
        {:windup_disrupted, key, dose},
        %{action: %{key: key, kind: :spell, phase: phase}} = state
      )
      when phase in [:windup, :checking] do
    Logger.info("voxel_player_windup_disrupted id=#{state.id} key=#{inspect(key)} dose=#{dose}")
    {:noreply, interrupt_spell(state, :interrupted_disrupted)}
  end

  def handle_info({:windup_disrupted, _, _}, state), do: {:noreply, state}

  # 权威天气宏观帧推送（由 Scene 从 :pg 转发）：未锚定或移交准备态只缓存不提前发包；锚定且活跃时按当前位置求值并下发到 :control 流。
  def handle_info({:weather_update, weather}, state) do
    state = %{state | weather: weather}

    state =
      if state.state != nil and state.transfer == nil and state.failure == nil do
        send_weather(state, false)
      else
        state
      end

    {:noreply, state}
  end

  # 传送信标：World 校验开始 → 读条；读条起点记下，移动超过 0.25 m 即打断（`interrupt_channel/1`）。
  def handle_info(
        {:beacon_prepared, key, result},
        %{action: %{key: key, kind: :beacon, phase: :preparing} = action} = state
      ) do
    case result do
      {:ok, windup_s} ->
        timer = Process.send_after(self(), {:release_cast, key}, ceil(windup_s * 1000))

        character_event(state, state, :beacon_channel, %{
          client_intent_seq: action.request.client_intent_seq,
          from: action.request.from,
          to: action.request.to,
          windup_s: windup_s
        })

        {:noreply,
         %{state | action: %{action | phase: :windup, timer: timer, origin: state.state.position}}}

      {:error, reason} ->
        GenServer.reply(action.from, {:error, reason})
        {:noreply, clear_cast(state)}
    end
  end

  def handle_info({:beacon_prepared, _, _}, state), do: {:noreply, state}

  # 传送回出生点的读条到点：死亡、会话失败、移交中则取消；否则冷却从此刻起算，走死亡复活的同一瞬移，落地时回执（`relocated/1`）。
  def handle_info(
        {:release_cast, key},
        %{action: %{key: key, kind: :teleport, phase: :windup} = action} = state
      ) do
    if state.body.status == :dead or state.failure != nil or state.transfer != nil do
      {:noreply, cancel_cast(state, :cast_cancelled)}
    else
      character_event(state, state, :teleport_depart, %{
        client_intent_seq: action.request.client_intent_seq,
        from: Tuple.to_list(state.state.position),
        probe: Tuple.to_list(state.probe)
      })

      state = %{
        clear_cast(state)
        | teleported_at_us: System.system_time(:microsecond),
          teleport_reply: action.from
      }

      {:noreply, relocate(state, state.probe, :teleport)}
    end
  end

  def handle_info(
        {:release_cast, key},
        %{action: %{key: key, kind: kind, phase: :windup} = action} = state
      )
      when kind in [:beacon, :sort] do
    if state.body.status == :dead or state.failure != nil or state.transfer != nil do
      {:noreply, cancel_cast(state, :cast_cancelled)}
    else
      send(
        state.authority_ref,
        {@channel_commit[kind], key, actor_context(state), action.request}
      )

      {:noreply, %{state | action: %{action | phase: :committing, timer: nil}}}
    end
  end

  def handle_info(
        {:beacon_committed, key, result},
        %{action: %{key: key, kind: :beacon, phase: :committing} = action} = state
      ) do
    case result do
      {:ok, landing} ->
        character_event(state, state, :beacon_depart, %{
          client_intent_seq: action.request.client_intent_seq,
          from: Tuple.to_list(state.state.position),
          landing: Tuple.to_list(landing)
        })

        GenServer.reply(action.from, {:ok, 0})
        {:noreply, state |> clear_cast() |> travel(landing)}

      {:error, reason} ->
        GenServer.reply(action.from, {:error, reason})
        {:noreply, clear_cast(state)}
    end
  end

  def handle_info({:beacon_committed, _, _}, state), do: {:noreply, state}

  # 徒手分选：World 校验开始 → 读条（起点同信标记下，移动即打断）→ World 重新校验并整笔提交，回执原样转给等待方。
  def handle_info(
        {:sort_prepared, key, result},
        %{action: %{key: key, kind: :sort, phase: :preparing} = action} = state
      ) do
    case result do
      {:ok, windup_s} ->
        timer = Process.send_after(self(), {:release_cast, key}, ceil(windup_s * 1000))

        character_event(state, state, :sort_channel, %{
          client_intent_seq: action.request.client_intent_seq,
          material: action.request.material,
          windup_s: windup_s
        })

        {:noreply,
         %{state | action: %{action | phase: :windup, timer: timer, origin: state.state.position}}}

      {:error, reason} ->
        GenServer.reply(action.from, {:error, reason})
        {:noreply, clear_cast(state)}
    end
  end

  def handle_info({:sort_prepared, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:sort_committed, key, result},
        %{action: %{key: key, kind: :sort, phase: :committing} = action} = state
      ) do
    GenServer.reply(action.from, result)
    {:noreply, clear_cast(state)}
  end

  def handle_info({:sort_committed, _, _}, state), do: {:noreply, state}

  def handle_info({:cast_failed, key}, %{action: %{key: key}} = state),
    do: {:noreply, clear_cast(state)}

  def handle_info({:cast_failed, _}, state), do: {:noreply, state}

  def handle_info({:release_cast, key}, %{action: %{key: key, phase: :windup} = action} = state) do
    if state.body.status == :dead or state.failure != nil or state.transfer != nil do
      {:noreply, cancel_cast(state, :cast_cancelled)}
    else
      actor = actor_context(state)

      character_event(state, state, :cast_authorized, %{
        client_intent_seq: action.request.client_intent_seq,
        position: Tuple.to_list(actor.position),
        direction: Tuple.to_list(action.request.direction),
        coherence_factor: actor.coherence_factor
      })

      send(state.authority_ref, {:authorize_cast, key, actor, action.request})
      {:noreply, clear_cast(state)}
    end
  end

  def handle_info({:release_cast, _}, state), do: {:noreply, state}

  def handle_info({:clock_origin, origin}, state), do: {:noreply, %{state | mono_origin: origin}}

  def handle_info({:collision_stream, _, _, _}, %{transfer: :sealed} = state),
    do: {:noreply, state}

  def handle_info({:collision_stream, stream, cursor, event}, %{stream: stream} = state) do
    CollisionStream.acknowledge(stream, cursor)
    state = %{state | stream_cursor: cursor}

    case event do
      {:window, snapshot} when state.baseline == nil ->
        domain = window_domain(snapshot)
        updates = CollisionUpdates.initialize_stream(state.updates, snapshot)

        state = %{
          state
          | queued_seq: snapshot.transaction_seq,
            window_pending: false,
            window_domains: [{0, domain}],
            config: %{state.config | bounds: domain.bounds, travel: domain.travel}
        }

        handle_info({:anchor, state.tick, updates, snapshot.content_version, snapshot}, state)

      {:window, snapshot} ->
        character_event(state, state, :collision_window_received, %{
          stream: inspect(stream),
          cursor: cursor,
          l0_min: Tuple.to_list(snapshot.l0_min),
          l0_max: Tuple.to_list(snapshot.l0_max_exclusive),
          at_us: System.system_time(:microsecond)
        })

        {:noreply,
         %{
           state
           | updates:
               CollisionUpdates.enqueue(
                 state.updates,
                 {:marker, :stream_window, snapshot},
                 now(state)
               )
         }}

      %Voxel.CanonicalDelta{} = delta ->
        {:noreply, enqueue_tail(state, [delta])}
    end
  end

  def handle_info({:anchor, tick, updates, content_version, snapshot}, state) do
    state =
      %{state | tick: tick, updates: updates, content_version: content_version}
      |> consume_food(snapshot)

    probe = state.probe

    state =
      case find_spawn(state, probe) do
        :outside ->
          fail(state, 4)

        :not_found ->
          fail(state, 10)

        {:ok, native_state} ->
          spawned = from_pod(native_state, 0)

          if query_allowed?(state, spawned) do
            state = %{
              state
              | state: spawned,
                simulation_tick: tick,
                simulation_revision: updates.revision,
                baseline: {snapshot.transaction_seq, updates.revision}
            }

            reliable(state, :control, %Session.SessionStart{
              identity: state.identity,
              entity_id: state.id,
              entity_epoch: state.epoch,
              server_tick: tick,
              server_time_us: server_time(state),
              content_version: content_version,
              collision_revision: updates.revision,
              baseline_transaction_seq: snapshot.transaction_seq,
              state: spawned,
              profile: state.config.profile,
              timeline_origin_us: Clock.origin_us(state)
            })

            reliable(
              state,
              :voxel,
              PlayerWire.canonical_bootstrap(
                state.identity,
                content_version,
                updates.revision,
                snapshot,
                state.config.travel
              )
            )

            property_batch(state, snapshot, true, {snapshot.l0_min, snapshot.l0_max_exclusive})
            fence(state)
            character_event(state, state, :session_start, %{content_version: content_version})

            state =
              state
              |> publish_movement_scale(state.body)
              |> publish_body(Body.report(state.body, 1.0))
              |> send_weather(true)

            schedule_body()

            state =
              case Map.get(snapshot, :property_context) do
                %{thermal_enabled: true, ambient_kelvin: ambient} = context ->
                  %{
                    state
                    | climate: %{
                        "ambient_kelvin" => ambient,
                        "climate_zones" => Map.get(context, :climate_zones, [])
                      }
                  }

                _ ->
                  state
              end

            state |> register_body_contact() |> publish()
          else
            fail(state, 4)
          end
      end

    # 流送首窗的 27 区 VXR4 载荷已发出且不留存 state，立即回收旧堆二进制引用。
    if state.stream != nil, do: :erlang.garbage_collect(self())
    finish(state)
  end

  def handle_info({:timeline, _, _, _, _, _}, %{transfer: :sealed} = state), do: {:noreply, state}

  def handle_info({:timeline, tick, seq, revision, versions, events}, state) do
    state =
      cond do
        # 碰撞基线（非流送的 anchor / 流送的首个窗口）装好之前，timeline 只推进公共 tick，不摄入其中的版本、事务与
        # 食物收据。非流送：Scene 在同一 tick 先发 timeline 再发 anchor，anchor 带着 Scene 该 tick 的完整派生碰撞（含此前
        # 全部已发布事务，anchor_join 断言 marker 的 seq 等于 Scene 已消费的 seq）并整体替换 updates，快照拥有全部历史
        # 收据；入场时拿到的 updates 只是模板，Scene 尚未初始化时是空的，不是发布序列的前缀。流送：FIFO 由首个窗口初始化。
        state.baseline == nil ->
          %{state | tick: tick}

        state.stream != nil ->
          private_ticks(state, tick)

        state.private_timeline ->
          state |> enqueue_tail(Enum.map(events, &elem(&1, 4))) |> private_ticks(tick)

        true ->
          updates =
            CollisionUpdates.ingest_publication(
              state.updates,
              tick,
              seq,
              revision,
              versions,
              events
            )

          %{state | tick: tick, updates: updates} |> deliver_transactions(tick, events)
      end

    state = advance(state) |> expire_brace_recovery() |> input_start()

    state =
      if tick == state.tick and rem(tick, 3) == 0 and state.failure == nil and
           state.transfer != :prepared do
        if active?(state) do
          fence(state)

          state.sink.datagram(state.gate, state.identity, %Movement.OwnerAck{
            identity: state.identity,
            server_tick: state.tick,
            processed_input_seq: state.slots.processed_input_seq,
            collision_revision: state.simulation_revision,
            simulation_tick: state.simulation_tick,
            state: state.state,
            substituted_through_seq: state.slots.substituted_through_seq
          })
        end

        publish(state) |> maybe_refresh_spatial_weather()
      else
        state
      end

    finish(state)
  end

  # 魔法增量 4：World 每段热演化回传的接触热（J）、鞋底格温度、裸接触最高温度与浸没比例；下一次 1 Hz 推进时一并吃进 Body。
  def handle_info(
        {:body_heat, %{q_j: q, max_contact_k: max_k, sole_k: sole_k, immersed: immersed} = step},
        state
      ) do
    next = absorb_heat(state, q, step.tissue_j)
    heat = next.body_heat

    heat = %{
      heat
      | immersed: immersed,
        max_contact_k: highest(heat.max_contact_k, max_k),
        sole_k: highest(heat.sole_k, sole_k)
    }

    character_event(
      state,
      state,
      :body_heat,
      Map.merge(step, %{world_seq: step.seq, body_exchange_j: next.body_exchange_j})
    )

    {:noreply, persist_body_periodic(%{next | body_heat: heat}, false)}
  end

  # 只收当前 World 为这一生命结算的有效时段。把半秒拍折算成这一身体步的额外修复秒数。
  def handle_info(
        {:body_repair, world, life, factor, duration_s},
        %{
          authority_ref: world,
          life_generation: life,
          body: %{status: status},
          body_owned: true,
          transfer: nil,
          body_repair: {elapsed_s, extra_s}
        } = state
      )
      when is_pid(world) and status != :dead and factor > 1.0 and duration_s > 0.0 do
    dt = min(duration_s, @body_step_s - elapsed_s)
    {:noreply, %{state | body_repair: {elapsed_s + dt, extra_s + (factor - 1.0) * dt}}}
  end

  def handle_info({:body_repair, _, _, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:projectile_receipt, identity, life, hit, seq},
        %{identity: identity, life_generation: life} = state
      ) do
    {_, projectile_seq, projectile_n} = hit.key

    receipt = %Session.ProjectileHit{
      identity: identity,
      world_seq: seq,
      projectile_seq: projectile_seq,
      projectile_n: projectile_n,
      source_id: hit.actor.cid,
      source_life: hit.actor.life_generation,
      target_id: hit.target.id,
      target_life: hit.target.life_generation,
      q_j: hit.q_j,
      position: hit.position
    }

    reliable(state, :control, receipt)

    character_event(
      state,
      state,
      :projectile_receipt,
      receipt
      |> Map.from_struct()
      |> Map.drop([:identity])
      |> Map.update!(:position, &Tuple.to_list/1)
    )

    {:noreply, state}
  end

  def handle_info({:projectile_receipt, _, _, _, _}, state), do: {:noreply, state}

  def handle_info({:body_detached, ref}, %{body_fence: {ref, monitor, action, from}} = state) do
    Process.demonitor(monitor, [:flush])
    complete_body_detach(%{state | body_fence: nil}, action, from)
  end

  def handle_info(:body_tick, %{transfer: transfer} = state)
      when transfer in [:requested, :sealed, :stopping],
      do: {:noreply, state}

  def handle_info(:body_tick, %{transfer: :prepared} = state) do
    schedule_body()
    {:noreply, state}
  end

  def handle_info(:body_tick, state) do
    schedule_body()
    finish(body_tick(state))
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{body_fence: {_, monitor, _, from}} = state),
    do: complete_body_detach(%{state | body_fence: nil}, :stop, from)

  def handle_info({:DOWN, _, :process, _, _}, %{body_fence: fence} = state) when fence != nil,
    do: {:noreply, state}

  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    case Enum.find(state.spell_requests, fn {_, request} -> request.monitor == monitor end) do
      {ref, _} -> {:noreply, cancel_spell_request(state, ref, :cast_cancelled)}
      nil -> begin_body_detach(state, :stop, nil)
    end
  end

  # World 先停止旧 PID 接触，再由同一发送者返回 fence；等待期间仍处理此前的热消息。
  defp begin_body_detach(%{body_fence: {ref, monitor, previous, waiters}} = state, action, from) do
    action = if action == :stop, do: :stop, else: previous
    {:noreply, %{state | body_fence: {ref, monitor, action, [{action, from} | waiters]}}}
  end

  defp begin_body_detach(%{transfer: transfer} = state, :stop, from)
       when transfer in [:prepared, :sealed],
       do: complete_body_detach(push_presence(state, :absent), :stop, [{:stop, from}])

  defp begin_body_detach(state, action, from) do
    state = state |> flush_structure_loads() |> push_presence(:absent)

    state =
      Enum.reduce(
        Map.keys(state.spell_requests),
        state,
        &cancel_spell_request(&2, &1, :cast_cancelled)
      )

    state = cancel_cast(state, :cast_cancelled)
    state = if action == :stop, do: %{state | transfer: :stopping}, else: state

    if authority = Map.get(state, :authority_ref) do
      ref = make_ref()
      monitor = Process.monitor(authority)
      VoxelRegion.World.body_detach(authority, state.id, self(), ref)
      {:noreply, %{state | body_fence: {ref, monitor, action, [{action, from}]}}}
    else
      complete_body_detach(state, action, [{action, from}])
    end
  end

  defp complete_body_detach(state, :seal, waiters) do
    {reply, state} = seal_body(state)
    for {:seal, from} <- waiters, from != nil, do: GenServer.reply(from, reply)
    {:noreply, state}
  end

  defp complete_body_detach(state, :stop, waiters) do
    state = persist_body(state)

    for {action, from} <- waiters,
        from != nil,
        do: GenServer.reply(from, if(action == :stop, do: :ok, else: {:error, :closed}))

    {:stop, :normal, state}
  end

  defp seal_body(state) do
    # 同一发送者到流的屏障：cut 中的在途窗口请求必须已经被流接纳；不等待 World 或快照完成。
    if state.stream, do: :ok = CollisionStream.synchronize(state.stream)
    # D5 / S2-3：移交封口时对挂起回复立即回 {:retry, :target_unavailable}，
    # 但保留已下发客户端的 pending_impulses 随 @carried_fields 到新 owner，避免双端分叉。
    carried_impulses =
      Enum.map(state.pending_impulses, fn item ->
        if item.reply_to, do: GenServer.reply(item.reply_to, {:retry, :target_unavailable})
        %{item | reply_to: nil}
      end)

    state = %{state | pending_impulses: carried_impulses} |> persist_body()
    fence(state)

    checkpoint =
      if state.stream,
        do: CollisionUpdates.export_stream_checkpoint(state.updates, state.simulation_tick),
        else: CollisionUpdates.export_checkpoint(state.updates, state.simulation_tick)

    cut =
      Map.take(state, @timeline_fields ++ @stream_fields ++ @carried_fields)
      |> Map.merge(%{
        transaction_seq: state.updates.transaction_seq,
        published_tick: state.tick,
        timeline_origin_us: Clock.origin_us(state),
        collision_checkpoint: checkpoint
      })

    character_event(state, state, :transfer_sealed, %{
      cut_tick: state.simulation_tick,
      checkpoint_bytes: :erlang.external_size(checkpoint),
      retained_versions: length(checkpoint.revisions)
    })

    {{:ok, cut}, %{state | transfer: :sealed}}
  end

  # 作用按类型结算（§1.1 响应各一处）：工具冲击 → 唯一机械外伤曲线 Body.mechanical_impact/2（切片 1 暂不施加 impulse_ns，留切片 2）；
  # 投射物热 → 局部组织待吸收热。
  defp apply_effect(state, %{impact: %{energy_j: energy_j, contact_kind: kind}} = hit) do
    body =
      Body.mechanical_impact(state.body, %{
        part: hit.part,
        energy_j: energy_j,
        contact_kind: kind
      })

    report = Body.report(body, 1.0)

    receipt = %{
      source_id: hit.actor.cid,
      source_life: hit.actor.life_generation,
      source_session: hit.actor.identity.session_epoch,
      action_seq: elem(hit.key, 1),
      target_id: state.id,
      target_life: state.life_generation,
      part: hit.part,
      body: report
    }

    character_event(
      state,
      state,
      :tool_hit,
      Map.drop(receipt, [:body])
      |> Map.merge(%{
        life_before: Body.life(state.body),
        life: report.life,
        recoverable: report.recoverable
      })
    )

    {receipt, %{state | body: body}}
  end

  defp apply_effect(state, %{q_j: q} = hit) do
    next = if q > 0.0, do: absorb_heat(state, q, q), else: state

    next =
      case Map.get(hit, :mechanical) do
        %{energy_j: e_j, part: part} = mech when is_number(e_j) and e_j > 0 ->
          body =
            Body.mechanical_impact(next.body, %{
              part: part,
              energy_j: e_j / 1,
              contact_kind: Map.get(mech, :contact_kind, :blunt)
            })

          %{next | body: body}

        _ ->
          next
      end

    if q > 0.0 do
      character_event(next, next, :projectile_heat, %{
        projectile: inspect(hit.key),
        source_id: hit.actor.cid,
        target_id: state.id,
        target_life: state.life_generation,
        q_j: q,
        tissue_j: q
      })
    end

    {Map.take(hit, [:key, :q_j, :position, :target, :actor]), next}
  end

  defp apply_effect(state, %{impulse_ns: _} = hit) do
    {Map.take(hit, [:key, :impulse_ns, :source_kind, :energy_j, :position, :target, :actor]),
     state}
  end

  # 工具回执即时下发双方并发布身体；投射物收据由 World 事务提交后经 `{:projectile_receipt}` 下发。
  defp publish_effect(state, %{impact: _} = hit, receipt) do
    reliable(
      state,
      :control,
      SceneServer.Movement.ToolAction.message(receipt, state.identity, hit.request_id)
    )

    publish_body(state, receipt.body)
  end

  defp publish_effect(state, _, _), do: state

  # 动量切片 2：判断作用是否携带非零瞬时外力冲量，工具目录 impulse_ns 沿攻击者→目标方向施加并附微小抬升。
  defp impulse_for_effect(_state, %{impulse_ns: {jx, jy, jz}} = effect)
       when is_number(jx) and is_number(jy) and is_number(jz) do
    mag2 = jx * jx + jy * jy + jz * jz

    if mag2 > 0.0 do
      source_kind = Map.get(effect, :source_kind, 0)
      {:impulse, {jx / 1, jy / 1, jz / 1}, source_kind}
    else
      :none
    end
  end

  defp impulse_for_effect(state, %{impact: %{impulse_ns: mag}, actor: %{position: {ax, _ay, az}}})
       when is_number(mag) and mag > 0 do
    {tx, _ty, tz} = state.state.position
    dx = tx - ax
    dz = tz - az
    horiz = :math.sqrt(dx * dx + dz * dz)
    {hx, hz} = if horiz > 1.0e-6, do: {dx / horiz, dz / horiz}, else: {1.0, 0.0}

    # 轻微抬升分量（0.25）使强重击能脱开地面抓地；归一化保持总冲量幅值等于 mag。
    lift = 0.25
    norm = :math.sqrt(1.0 + lift * lift)
    {:impulse, {hx * mag / norm, lift * mag / norm, hz * mag / norm}, 1}
  end

  defp impulse_for_effect(_, _), do: :none

  defp attach_pending_impulse_reply(state, key, from) do
    case Enum.split_while(state.pending_impulses, &(&1.effect.key != key)) do
      {before, [%{reply_to: nil} = item | tail]} ->
        next = %{state | pending_impulses: before ++ [%{item | reply_to: from} | tail]}
        {:noreply, next}

      _ ->
        {:reply, {:retry, :target_unavailable}, state}
    end
  end

  defp log_impulse_replay(state, effect, receipt) do
    if Map.has_key?(effect, :impulse_ns) or
         match?(%{impact: %{impulse_ns: m}} when is_number(m) and m > 0, effect) do
      character_event(state, state, :movement_impulse, %{
        effect_key: inspect(effect.key),
        source_kind: Map.get(effect, :source_kind, 0),
        disposition:
          case receipt do
            {:cancelled, :target_revived} -> :cancelled_revived
            _ -> :replayed_receipt
          end
      })
    end
  end

  # 动量切片 2（设计 §9.4 / §10）：死亡／复活／清除冲量重定位时，未执行的待应用冲量转为稳定未应用终态，
  # 写进 effect_receipts 防止旧 key 重投二次施加，并对挂起的 D5 调用方立即返回明确错误。
  defp cancel_pending_impulses(%{pending_impulses: []} = state, _reason, _reply_error),
    do: %{state | push_attribution: nil}

  defp cancel_pending_impulses(state, reason, reply_error) do
    receipts =
      Enum.reduce(state.pending_impulses, state.effect_receipts, fn item, acc ->
        if item.reply_to, do: GenServer.reply(item.reply_to, {:error, reply_error})

        character_event(state, state, :movement_impulse, %{
          effect_key: inspect(item.effect.key),
          source_kind: item.source_kind,
          apply_tick: item.apply_tick,
          impulse_seq: item.impulse_seq,
          impulse_ns: Tuple.to_list(item.impulse_ns),
          disposition: if(reason == :target_revived, do: :cancelled_revived, else: :rejected)
        })

        Map.put(acc, item.effect.key, {:cancelled, reason})
      end)

    %{state | pending_impulses: [], push_attribution: nil, effect_receipts: receipts}
    |> persist_body()
  end

  defp impulse_dv_bound(impulses, tick, mass_kg) do
    Enum.reduce(impulses, 0.0, fn item, acc ->
      if item.apply_tick == tick do
        {jx, jy, jz} = item.impulse_ns
        acc + :math.sqrt(jx * jx + jy * jy + jz * jz) / mass_kg
      else
        acc
      end
    end)
  end

  defp settle_due_impulses(state, [], _tick, _v_before, _v_after, _impulse_dk), do: state

  defp settle_due_impulses(state, due_impulses, tick, v_before, v_after, impulse_dk) do
    Enum.reduce(due_impulses, state, fn item, acc ->
      effect = item.effect
      {receipt, next} = apply_effect(acc, effect)

      receipt =
        if is_map(receipt) do
          Map.merge(receipt, %{
            apply_tick: tick,
            impulse_seq: item.impulse_seq,
            impulse_ns: item.impulse_ns,
            delta_k_j: impulse_dk
          })
        else
          receipt
        end

      next =
        %{next | effect_receipts: Map.put(next.effect_receipts, effect.key, receipt)}
        |> persist_body()

      next =
        if next.body.traumas != acc.body.traumas do
          report = Body.report(next.body, 1.0)

          next =
            next
            |> interrupt_spell(:interrupted_wounded)
            |> publish_movement_scale(next.body)

          if report.key != next.body_sent, do: publish_body(next, report), else: next
        else
          next
        end

      next = publish_effect(next, effect, receipt)

      # F2：外源强推记录单槽推落归因标签（非本人、source_kind 0/1/2）。
      next =
        case effect do
          %{actor: %{cid: cid, identity: actor_identity}}
          when cid != next.id and item.source_kind in [0, 1, 2] ->
            %{
              next
              | push_attribution: %{
                  actor_cid: cid,
                  actor_identity: actor_identity,
                  expires_tick: tick + @push_attribution_ttl_ticks,
                  grounded_since_tick: nil
                }
            }

          _ ->
            next
        end

      character_event(next, next, :movement_impulse, %{
        effect_key: inspect(effect.key),
        source_kind: item.source_kind,
        apply_tick: tick,
        impulse_seq: item.impulse_seq,
        impulse_ns: Tuple.to_list(item.impulse_ns),
        v_before: Tuple.to_list(v_before),
        v_after: Tuple.to_list(v_after),
        delta_k_j: impulse_dk,
        disposition: :applied
      })

      if item.reply_to, do: GenServer.reply(item.reply_to, {:ok, receipt})
      next
    end)
  end

  defp update_push_attribution(%{push_attribution: nil} = state, _tick, _prev, _flags, _walk),
    do: state

  defp update_push_attribution(state, tick, prev_grounded, action_flags, walk_speed) do
    attr = state.push_attribution
    {vx, _vy, vz} = state.state.velocity
    h_speed = :math.sqrt(vx * vx + vz * vz)

    voluntary_jump? =
      prev_grounded == 1 and band(action_flags, Movement.Codec.action_jump()) != 0 and
        state.state.grounded == 0

    cond do
      voluntary_jump? or tick >= attr.expires_tick ->
        %{state | push_attribution: nil}

      state.state.grounded == 1 and h_speed <= walk_speed + 0.05 ->
        since = attr.grounded_since_tick || tick

        if tick - since >= @push_attribution_steady_ticks do
          %{state | push_attribution: nil}
        else
          %{state | push_attribution: %{attr | grounded_since_tick: since}}
        end

      true ->
        %{state | push_attribution: %{attr | grounded_since_tick: nil}}
    end
  end

  # 进入身体的热（J）只在这里累计：投射物命中与 World 接触热共用，下一次 1 Hz 推进时吃进 Body。
  defp absorb_heat(state, q_j, tissue_j) do
    heat = %{
      state.body_heat
      | q_j: state.body_heat.q_j + q_j,
        tissue_j: state.body_heat.tissue_j + tissue_j
    }

    %{state | body_heat: heat, body_exchange_j: state.body_exchange_j + q_j}
  end

  defp restore_body(state) do
    {store, opts} = state.body_store

    case store.claim(state.id, state.identity.session_epoch, opts) do
      {:ok, bytes} ->
        state = if bytes, do: Map.merge(state, Snapshot.decode!(bytes)), else: state
        persisted = persist_body(%{state | body_owned: true})

        if persisted.body_owned,
          do: {:ok, persisted},
          else: {:error, :stale_owner}

      {:error, :stale_owner} ->
        Logger.warning(
          "voxim_player body_claim_superseded id=#{state.id} session_epoch=#{state.identity.session_epoch}"
        )

        {:error, :stale_owner}
    end
  end

  # 周期落盘节流（5 秒）：常态行走时不每秒在 60 Hz 移动 owner 进程内同步 fsync PostgreSQL；
  # 死亡/复活/受伤/进食/移交/停止等状态变更仍走 persist_body/1 立即同步落盘。
  @body_periodic_persist_ms 5_000

  defp persist_body(%{body_owned: false} = state), do: state
  defp persist_body(%{transfer: :sealed} = state), do: state

  defp persist_body(state) do
    {store, opts} = state.body_store

    case store.save(state.id, state.identity.session_epoch, Snapshot.encode(state), opts) do
      :ok ->
        Map.put(state, :body_persisted_at_ms, System.monotonic_time(:millisecond))

      {:error, :stale_owner} ->
        # 跨区顶号或已被更高 session_epoch 接管时优雅交出身体写权，不抛 MatchError 穿透 Player.stop 击穿 Scene。
        Logger.warning(
          "voxim_player body_persist_superseded id=#{state.id} session_epoch=#{state.identity.session_epoch}"
        )

        %{state | body_owned: false}
    end
  end

  defp persist_body_periodic(%{body_owned: false} = state, _force), do: state
  defp persist_body_periodic(%{transfer: :sealed} = state, _force), do: state
  defp persist_body_periodic(state, true), do: persist_body(state)

  defp persist_body_periodic(state, false) do
    now = System.monotonic_time(:millisecond)

    if now - Map.get(state, :body_persisted_at_ms, 0) >= @body_periodic_persist_ms do
      persist_body(state)
    else
      state
    end
  end

  defp consume_food(state, artifact) do
    receipts =
      artifact
      |> Map.get(:food_receipts, %{})
      |> Map.get(state.id, %{})
      |> Enum.reject(fn {_seq, food} -> is_nil(food) end)
      |> Enum.sort()

    next =
      Enum.reduce(receipts, state, fn {seq, food}, current ->
        if seq > Map.get(current.food_cursors, current.content_version, 0) do
          {body, account} = Body.Repair.eat(current.body, food.protein_g, food.energy_j)

          next =
            %{
              current
              | body: body,
                food_cursors: Map.put(current.food_cursors, current.content_version, seq)
            }
            |> persist_body()

          character_event(
            next,
            next,
            :body_food,
            Map.merge(account, %{
              world_seq: seq,
              content_version: next.content_version,
              protein_in_g: food.protein_g,
              energy_in_j: food.energy_j,
              protein_g: body.protein_g,
              reserve_j: body.reserve_j,
              fat_reserve_j: body.fat_reserve_j
            })
          )

          next
        else
          current
        end
      end)

    # 只有在当前进程真正拥有身体（body_owned == true 且非 :prepared 移交预备态）且本地已持久游标后，
    # 才回执 World 退休收据；若处于 :prepared 预备态仅记账待激活落盘后补发，防止移交取消导致永久丢食物。
    cursor = Map.get(next.food_cursors, next.content_version, 0)
    has_ackable? = cursor > 0 and Enum.any?(receipts, fn {seq, _} -> seq <= cursor end)
    receipt_ref = Map.get(next, :authority_ref) || Map.get(next, :food_receipt_ref)

    cond do
      not has_ackable? or receipt_ref == nil ->
        next

      next.body_owned and next.transfer == nil ->
        VoxelRegion.World.ack_food_receipts(receipt_ref, next.id, cursor)
        %{next | food_receipts_unacked: false}

      true ->
        %{next | food_receipts_unacked: true}
    end
  end

  defp maybe_ack_pending_food(%{food_receipts_unacked: true, body_owned: true} = state) do
    cursor = Map.get(state.food_cursors, state.content_version, 0)
    receipt_ref = Map.get(state, :authority_ref) || Map.get(state, :food_receipt_ref)

    if cursor > 0 and receipt_ref != nil do
      VoxelRegion.World.ack_food_receipts(receipt_ref, state.id, cursor)
    end

    %{state | food_receipts_unacked: false}
  end

  defp maybe_ack_pending_food(state), do: state

  # 1 Hz：Body 推进 1 s（按这一秒内已结算的促愈与接触热修复 → 体温）→ 把身体几何与新皮肤温度报给 World 算下一秒接触
  # → 推导视图有变化才下发 BodyState。无热环境的世界不推进身体。
  # 身体闭环 H2：死亡那一秒照常下发 status 2 并通知 World 掉落、开始回会话出生点；下一秒换成统一复活身体（`Body.revive/0`）。
  # 施法相干度系数每秒报给 World，携带本人会话身份；变化时由 World 复用 0x83 推送权威状态。
  # 空气（温度、风速）= 身体所在格的气候（VoxelRegion.Climate，与 World 热内核同一入口、同一份区表）。
  # 报告里带局部接触组织块温度、热容与组织块-皮肤导热（面积 × 本步组织块导热 `Thermo.contact_tissue_w_per_m2_k/1`），World 用它们接内部边。
  defp body_tick(%{climate: nil} = state), do: state
  defp body_tick(%{state: nil} = state), do: state

  defp body_tick(state) do
    state = if state.body.status == :dead, do: revive(state), else: state
    heat = state.body_heat
    {repair_effect_s, extra_repair_s} = state.body_repair
    repair_factor = 1.0 + extra_repair_s / @body_step_s
    before = state.body.status
    {px, py, pz} = state.state.position

    %{air_k: air_k, wind_mps: wind} =
      VoxelRegion.Climate.at(state.climate, {floor(px), floor(py), floor(pz)})

    {body, account} =
      Body.Repair.tick(
        state.body,
        @body_step_s,
        %{
          q_j: heat.q_j,
          tissue_j: heat.tissue_j,
          air_k: air_k,
          wind_mps: wind,
          immersed: heat.immersed
        },
        repair_factor
      )

    if body.status != before,
      do:
        character_event(state, state, :body_status, %{
          from: before,
          to: body.status,
          life: Body.life(body)
        })

    state =
      persist_body_periodic(
        %{
          state
          | body: body,
            body_heat: %{q_j: 0.0, tissue_j: 0.0, max_contact_k: nil, sole_k: nil, immersed: 0.0}
        },
        body.status != before
      )

    coherence = Body.coherence_factor(body)
    state = publish_movement_scale(state, body)
    {movement_apply_tick, movement_factor, _} = hd(state.movement_scales)
    report = Body.report(body, repair_factor)

    if report.key != state.body_sent, do: publish_body(state, report)

    character_event(state, state, :body_state, %{
      life: report.life,
      recoverable: report.recoverable,
      status: body.status,
      core_k: body.core_k,
      skin_k: body.skin_k,
      injuries: Map.new(report.injuries, fn {tag, n, _, _} -> {tag, n} end),
      injury_heal: Map.new(report.injuries, fn {tag, _, heal, _} -> {tag, heal} end),
      injury_remaining_s: Map.new(report.injuries, fn {tag, _, _, left} -> {tag, left} end),
      q_j: heat.q_j,
      max_contact_k: heat.max_contact_k,
      sole_k: heat.sole_k,
      immersed: heat.immersed,
      stored_j: account.stored_j,
      body_exchange_j: state.body_exchange_j,
      air_k: air_k,
      wind_mps: wind,
      frost_dose_k_s: body.frost_dose_k_s,
      reserve_j: body.reserve_j,
      shiver_j: account.shiver_j,
      fat_reserve_j: body.fat_reserve_j,
      shiver_glycogen_j: account.shiver_glycogen_j,
      shiver_fat_j: account.shiver_fat_j,
      tissue_k: body.tissue_k,
      burn_dose_s: body.burn_dose_s,
      wetness: body.wetness,
      drying_j: account.drying_j,
      heat_content_j: Body.heat_content_j(body),
      protein_g: body.protein_g,
      burn_heal: body.burn_heal,
      frost_heal: body.frost_heal,
      burn_age_s: body.burn_age_s,
      repair_protein_g: account.repair_protein_g,
      repair_factor: repair_factor,
      repair_effect_s: repair_effect_s,
      synth_j: account.synth_j,
      synth_glycogen_j: account.synth_glycogen_j,
      synth_fat_j: account.synth_fat_j,
      weak_s: body.weak_s,
      daze_s: body.daze_s,
      coherence_factor: coherence,
      movement_factor: movement_factor,
      movement_apply_tick: movement_apply_tick,
      lethal_level: Body.lethal_level(body),
      sent: report.key != state.body_sent
    })

    state = %{
      state
      | body: body,
        body_heat: %{q_j: 0.0, tissue_j: 0.0, max_contact_k: nil, sole_k: nil, immersed: 0.0},
        body_repair: {0.0, 0.0},
        body_sent: report.key
    }

    state = if body.status == :dead, do: died(state), else: state
    register_body_contact(state)
  end

  # 与 fence 共用可靠时间线，生效点在已发布世界之后；同 tick 后到的值覆盖先到值。
  defp publish_body(state, report) do
    reliable(state, :control, PlayerWire.body_state(state.identity, report))
    %{state | body_sent: report.key}
  end

  @doc "canonical Y-up 角色中心到工具／观察眼点；所有调用共用同一偏移。"
  def eye_position({x, y, z}), do: {x, y + 0.6, z}

  defp actor_context(state) do
    {x, y, z} = state.state.position
    eye = eye_position(state.state.position)
    aim_eyes = predicted_aim_eyes(state, eye)

    %{
      player: self(),
      gate: state.gate,
      cid: state.id,
      identity: state.identity,
      eye: eye,
      # 服务端权威预测眼点序列（首项为当前 simulation_tick 眼点，后续为沿已收缓冲移动输入在权威碰撞体上步进出的预测眼点），
      # 用于消除客户端预测超前 lead_ticks (133 ms) 导致的移动/急停平行射线偏移；静止时仅含 [eye]。
      aim_eyes: aim_eyes,
      position: {x, y, z},
      profile: state.config.profile,
      scene: state.scene,
      # 该确认位置对应的模拟 tick；只进 voxel_area_tool 与身体准入观察日志。
      sim_tick: state.simulation_tick,
      # 运动层权威嵌入状态：几何变更无合格脱嵌解时为 true，供下游 Body/Route 优先消费。
      embedded: state.embedded,
      # 已确认姿态的 yaw（canonical Y-up 量化角）；战斗招式据此复核出招朝向（World.AreaTool）。
      yaw: state.state.yaw,
      feet: {x, y - state.config.profile.half_height, z},
      tick_us: Clock.deadline(state, 1) - Clock.deadline(state, 0),
      coherence_factor: Body.coherence_factor(state.body),
      body_repair_ready: Body.Repair.available?(state.body),
      life_generation: state.life_generation,
      # 本场战斗范围（`MmoContracts.Harm`）：施法快照带进 World，结构存下施放时的值，驱散脉冲作用于他人结构与他人前摇前据此判
      # （魔法 v2 切片 6，决策稿 §6.1、Q6-3）。
      combat_scope: Map.get(state.config, :combat_scope),
      # 施法者身份（魔法 v2 切片 7，决策稿 Q7-2）：入场时由入口声明的角色 kind（`Scene.join` 一处映射，客户端不能自报），
      # World 的分区准入按它区分玩家与 NPC 配额（`VoxelRegion.World.MagicAdmission`）。
      controller: controller(state)
    }
  end

  # 仅沿本进程权威碰撞世界与已收到的真实输入槽向前推演最多 8 步（+ 移动中至多 2 步在途输入延续），
  # 绝不信任客户端自报坐标；角色静止且无待处理移动输入时零 NIF 开销、仅返回 [base_eye]。
  @max_aim_predict_ticks 8
  @max_aim_extrapolate_ticks 2

  defp predicted_aim_eyes(%{embedded: true}, base_eye), do: [base_eye]

  defp predicted_aim_eyes(
         %{slots: %InputSlots{} = slots, origin: origin, updates: %{world: world}} = state,
         base_eye
       )
       when origin != nil and world != nil do
    pending = slots.pending
    next_seq = slots.processed_input_seq + 1
    {vx, vy, vz} = state.state.velocity
    moving_now? = vx * vx + vy * vy + vz * vz > 1.0e-6

    frames =
      Enum.reduce_while(0..(@max_aim_predict_ticks - 1), [], fn offset, acc ->
        case Map.fetch(pending, next_seq + offset) do
          {:ok, frame} -> {:cont, [frame | acc]}
          :error -> {:halt, acc}
        end
      end)
      |> Enum.reverse()

    has_motion_input? =
      Enum.any?(frames, fn f -> f.axis_x != 0 or f.axis_z != 0 or f.action_flags != 0 end)

    if not moving_now? and not has_motion_input? do
      [base_eye]
    else
      travel = domain_at(state, state.simulation_tick).travel
      profile = state.config.profile_tuple

      step_one = fn current, tick, {ax, az, action_flags}, yaw ->
        {_apply, movement_factor, input_limit} = movement_scale(state, tick)

        due_impulses =
          state.pending_impulses
          |> Enum.filter(&(&1.apply_tick == tick))
          |> Enum.sort_by(& &1.impulse_seq)
          |> Enum.map(&{&1.impulse_ns, &1.source_kind})

        step_time_us = Clock.step_time_us(state, tick)

        [{_, result, _contacts, _energy}] =
          state.updates.native.step_characters(world, profile, [
            {state.id, pod(current), {ax, az, action_flags}, movement_factor, input_limit,
             due_impulses, step_time_us}
          ])

        from_pod(state.updates.native.constrain_travel(pod(current), result, travel), yaw)
      end

      {after_pending, last_tick, last_input, last_yaw, mid_eye} =
        frames
        |> Enum.with_index(1)
        |> Enum.reduce(
          {state.state, state.simulation_tick, {0.0, 0.0, 0}, state.state.yaw, nil},
          fn {frame, idx}, {cur, t, _, _, mid} ->
            tick = t + 1
            {x, z} = Movement.Codec.axes(frame)
            next_state = step_one.(cur, tick, {x, z, frame.action_flags}, frame.yaw)

            mid =
              if idx == div(length(frames), 2), do: eye_position(next_state.position), else: mid

            {next_state, tick, {x, z, 0}, frame.yaw, mid}
          end
        )

      end_eye = eye_position(after_pending.position)

      # 若仍在移动，沿最后输入再外推最多 2 步以覆盖 UDP 输入包与可靠流意图之间 1~2 tick 的在途相位差。
      {evx, evy, evz} = after_pending.velocity
      extra_steps = min(@max_aim_extrapolate_ticks, @max_aim_predict_ticks - length(frames))

      extrapolated_eye =
        if extra_steps > 0 and
             (evx * evx + evy * evy + evz * evz > 1.0e-6 or last_input != {0.0, 0.0, 0}) do
          extrap_input =
            if frames == [] do
              {x, z} =
                Movement.Codec.axes(%Movement.InputFrame{
                  input_seq: 0,
                  axis_x: slots.axis_x,
                  axis_z: slots.axis_z,
                  yaw: slots.yaw,
                  action_flags: 0
                })

              {x, z, 0}
            else
              last_input
            end

          {final_state, _} =
            Enum.reduce(1..extra_steps, {after_pending, last_tick}, fn _, {cur, t} ->
              tick = t + 1
              {step_one.(cur, tick, extrap_input, last_yaw), tick}
            end)

          eye_position(final_state.position)
        else
          nil
        end

      [base_eye, end_eye, extrapolated_eye, mid_eye]
      |> Enum.reject(&is_nil/1)
      |> dedup_eyes()
    end
  end

  defp predicted_aim_eyes(_state, base_eye), do: [base_eye]

  defp dedup_eyes(eyes) do
    Enum.reduce(eyes, [], fn {x, y, z} = eye, acc ->
      if Enum.any?(acc, fn {ax, ay, az} ->
           (x - ax) * (x - ax) + (y - ay) * (y - ay) + (z - az) * (z - az) < 1.0e-8
         end) do
        acc
      else
        acc ++ [eye]
      end
    end)
  end

  defp controller(%{kind: 1}), do: :npc
  defp controller(%{kind: 0}), do: :player

  # 施法者在场（魔法 v2 切片 7，决策稿 Q7-1、设计 §5.6“Scene 推送，World 不拉取”）：玩家 Player 在会话就绪时推 :present、
  # 会话解除时推 :absent；NPC 不计入在场、不推送。World 监视本进程，进程退出时自行移出，所以这里不需要兜底重试。
  defp push_presence(%{authority_ref: world, kind: 0} = state, status) when world != nil do
    VoxelRegion.World.caster_presence(world, state.id, status)
    state
  end

  defp push_presence(state, _status), do: state

  defp handle_spell(
         identity,
         request,
         ingress,
         from,
         ref,
         %{identity: identity, ready: true, transfer: nil, failure: nil} = state
       ) do
    key = MmoContracts.Action.key(identity, request.client_intent_seq)

    case {request.action, state.action} do
      {0, _} ->
        {state, reply_to} = track_spell(state, ref, from, nil)

        send(
          state.authority_ref,
          {:player_spell_request, ref, reply_to,
           {:quote_cast, Map.merge(actor_context(state), ingress), request, reply_to}}
        )

        {:noreply, state}

      # 死亡统一拒绝为 dead（与 tool_context 同一原因），不再混作 cast_too_soon。
      {1, _} when state.body.status == :dead ->
        {:reply, {:error, :dead}, state}

      {1, nil} when request.client_intent_seq > state.action_seq ->
        actor = Map.merge(actor_context(state), ingress)
        {state, reply_to} = track_spell(state, ref, from, key)

        send(
          state.authority_ref,
          {:player_spell_request, ref, reply_to, {:prepare_cast, key, actor, request, reply_to}}
        )

        next = %{
          state
          | action: %{
              key: key,
              kind: :spell,
              request: request,
              phase: :preparing,
              timer: nil,
              origin: state.state.position
            },
            action_seq: request.client_intent_seq
        }

        {:noreply, publish_movement_scale(next, next.body)}

      {1, _} ->
        {:reply, {:error, :cast_too_soon}, state}

      {2, %{key: ^key}} ->
        {:reply, {:ok, :controlled}, interrupt_spell(state, :interrupted_cancelled)}

      {3, %{key: ^key} = action} ->
        # 控制请求只更新当前动作的方向，不替换程序和目标。
        next = %{action | request: %{action.request | direction: request.direction}}
        {:reply, {:ok, :controlled}, %{state | action: next}}

      {_, _} ->
        {:reply, {:error, :already_released}, state}
    end
  end

  defp handle_spell(_, _, _, _, _, state), do: {:reply, {:error, :invalid_state}, state}

  # Scene只监视原waiter，World只在准备/ready期间监视作为请求owner的Player。
  # 前摇接纳后World沿原pending_cast监视Player；两个阶段不复制等待真值。
  defp track_spell(state, ref, {waiter, _} = from, key) do
    pending =
      Map.put(state.spell_requests, ref, %{from: from, monitor: Process.monitor(waiter), key: key})

    Logger.info(
      "voxel_player_spell_wait request=#{inspect(ref)} status=waiting kind=#{if key, do: :cast, else: :quote}"
    )

    {%{state | spell_requests: pending}, {self(), {:spell_reply, ref}}}
  end

  defp cancel_spell_request(state, ref, reason) do
    case Map.pop(state.spell_requests, ref) do
      {nil, _} ->
        state

      {request, pending} ->
        Process.demonitor(request.monitor, [:flush])
        GenServer.cast(state.authority_ref, {:page_cancel, ref})
        if request.key, do: send(state.authority_ref, {:cancel_cast, request.key, reason, 0})
        GenServer.reply(request.from, {:error, reason})
        state = %{state | spell_requests: pending}

        state =
          if request.key && match?(%{key: key} when key == request.key, state.action),
            do: clear_cast(state),
            else: state

        Logger.info(
          "voxel_player_spell_wait request=#{inspect(ref)} status=cancelled reason=#{reason}"
        )

        state
    end
  end

  defp cancel_cast(%{action: nil} = state, _), do: state

  defp cancel_cast(state, reason) do
    character_event(state, state, :cast_cancelled, %{
      client_intent_seq: state.action.request.client_intent_seq,
      reason: reason
    })

    case state.action do
      %{kind: kind, from: from} when kind in [:beacon, :sort, :teleport] ->
        GenServer.reply(from, {:error, reason})
        clear_cast(state)

      %{key: key} ->
        case Enum.find(state.spell_requests, fn {_, request} -> request.key == key end) do
          {ref, _} ->
            cancel_spell_request(state, ref, reason)

          nil ->
            send(state.authority_ref, {:cancel_cast, key, reason, 0})
            clear_cast(state)
        end
    end
  end

  # 施法前摇打断（魔法 v2 切片 6，设计 §5.5 打断行、§14.0 Q6；决策稿 §6.1、Q6-1、Q6-4）。`reason` 是四种打断原因之一。
  # - World 还没接纳前摇（:preparing）：按原取消路径收尾（本进程回等待方、撤销读闸），k = 0。
  # - 前摇中（:windup / :checking）：按已流逝时间求进行中的步 k，发 `{:cancel_cast, key, reason, k}`，动作槽立即释放；
  #   本次施放的唯一回复由 World 给出（k = 0 免费回错误，k ≥ 1 结账回结算），所以这里不回等待方、保留请求跟踪。
  defp interrupt_spell(%{action: %{kind: :spell, phase: :preparing}} = state, reason),
    do: cancel_cast(state, reason)

  defp interrupt_spell(%{action: %{kind: :spell, phase: phase} = action} = state, reason)
       when phase in [:windup, :checking] do
    elapsed_s = (System.monotonic_time(:millisecond) - action.started_ms) / 1000
    k = step_in_progress(action.steps, elapsed_s)

    character_event(state, state, :cast_interrupted, %{
      client_intent_seq: action.request.client_intent_seq,
      reason: reason,
      k: k,
      elapsed_s: elapsed_s
    })

    send(state.authority_ref, {:cancel_cast, action.key, reason, k})
    clear_cast(state)
  end

  defp interrupt_spell(state, _reason), do: state

  # 进行中的步号 k（设计 §5.5 打断行“第一笔注能前”）：对照已广播的各步 {调整, 注能} 时长；仍在第 1 步调整段即第一笔注能之前，
  # k = 0；之后取已流逝时间所在的步（某步调整段也算该步，与分阶段失败“第 k 步失败扣第 1..k 步”同一口径）；各步之后的
  # 出手前置段算最后一步。
  @doc false
  def step_in_progress(steps, elapsed_s), do: step_in_progress(steps, elapsed_s, 1, 0.0)

  defp step_in_progress([], _elapsed_s, k, _start), do: k - 1

  defp step_in_progress([%{adjust_s: adjust, inject_s: inject} | rest], elapsed_s, k, start) do
    cond do
      k == 1 and elapsed_s < start + adjust -> 0
      elapsed_s < start + adjust + inject -> k
      true -> step_in_progress(rest, elapsed_s, k + 1, start + adjust + inject)
    end
  end

  # 传送信标、分选与传送回出生点读条中离开起点超过 @channel_interrupt_m 即打断（Voxim Docs/Gameplay/Beacon.md §3；
  # 分选 Docs/Items.md §3.2 回 cast_cancelled；原因按 @channel_moved）。
  # 施法前摇同一距离（魔法 v2 切片 6），World 判定允许移动的程序（`allow_move: true`，含持物普攻与〈聚〉 U4）
  # 除外：它们落到末尾的空操作子句。
  defp interrupt_channel(
         %{
           action: %{kind: :spell, phase: phase, allow_move: false, origin: {ox, oy, oz}},
           state: %{position: {x, y, z}}
         } = state
       )
       when phase in [:windup, :checking] do
    if (x - ox) * (x - ox) + (y - oy) * (y - oy) + (z - oz) * (z - oz) >
         @channel_interrupt_m * @channel_interrupt_m,
       do: interrupt_spell(state, :interrupted_moved),
       else: state
  end

  defp interrupt_channel(
         %{
           action: %{kind: kind, phase: :windup, origin: {ox, oy, oz}},
           state: %{position: {x, y, z}}
         } = state
       )
       when is_map_key(@channel_moved, kind) do
    if (x - ox) * (x - ox) + (y - oy) * (y - oy) + (z - oz) * (z - oz) >
         @channel_interrupt_m * @channel_interrupt_m,
       do: cancel_cast(state, Map.fetch!(@channel_moved, kind)),
       else: state
  end

  defp interrupt_channel(state), do: state

  # 传送回出生点的冷却按游戏钟（`MmoContracts.WorldTime.game_to_real_us_ceil/1`，与 Test-only 偏移无关），
  # 满 1 游戏小时（70 分钟一日下为现实 175 秒）才可再用。返回可再用的墙钟微秒；没传送过为 nil。
  defp teleport_ready_at(%{teleported_at_us: nil}), do: nil

  defp teleport_ready_at(%{teleported_at_us: at}),
    do:
      at +
        MmoContracts.WorldTime.game_to_real_us_ceil(
          @teleport_cooldown_game_us,
          MmoContracts.WorldTime.configured_params()
        )

  defp clear_cast(state) do
    if state.action.timer, do: Process.cancel_timer(state.action.timer)
    publish_movement_scale(%{state | action: nil}, state.body)
  end

  @brace_recovery_ticks 21

  defp brace_recovering?(%{brace_recover_until_tick: until}, apply_tick) when is_integer(until),
    do: apply_tick < until

  defp brace_recovering?(_state, _apply_tick), do: false

  defp expire_brace_recovery(%{brace_recover_until_tick: until} = state) when is_integer(until) do
    if state.tick + 1 >= until do
      publish_movement_scale(%{state | brace_recover_until_tick: nil}, state.body)
    else
      state
    end
  end

  defp expire_brace_recovery(state), do: state

  defp publish_movement_scale(state, body) do
    factor = Body.movement_factor(body)
    {_, previous, previous_limit} = hd(state.movement_scales)
    tick = state.tick + 1
    limit = if state.action != nil or brace_recovering?(state, tick), do: 0.35, else: 1.0

    if factor == previous and limit == previous_limit do
      state
    else
      reliable(state, :voxel, %Movement.SpeedScale{
        identity: state.identity,
        apply_tick: tick,
        factor: factor,
        input_limit: limit
      })

      character_event(state, state, :movement_scale, %{
        apply_tick: tick,
        movement_factor: factor,
        input_limit: limit
      })

      %{
        state
        | movement_scales: [
            {tick, factor, limit} | Enum.reject(state.movement_scales, &(elem(&1, 0) == tick))
          ]
      }
    end
  end

  defp movement_scale(state, tick), do: Enum.find(state.movement_scales, &(elem(&1, 0) <= tick))

  # 保留模拟锚点的系数和未来变化，供积压追赶与 Scene 移交继续消费。
  defp retire_movement_scales(scales, tick) do
    {future, history} = Enum.split_while(scales, &(elem(&1, 0) > tick))
    future ++ Enum.take(history, 1)
  end

  # 死亡（Magic.md §6.10）：通知 World 在死亡点附近按 5% 掷骰掉落（`{:body_death, cid, 脚位}`，World 裁决并记账），
  # 并开始回会话出生点（`relocate/2`）。
  defp died(state) do
    state =
      %{state | brace_recover_until_tick: nil}
      |> cancel_pending_impulses(:target_revived, :target_dead)
      |> cancel_cast(:cast_cancelled)

    {x, y, z} = state.state.position
    feet = {x, y - state.config.profile.half_height, z}

    if authority = Map.get(state, :authority_ref),
      do: send(authority, {:body_death, state.id, feet})

    character_event(state, state, :body_death, %{
      feet: Tuple.to_list(feet),
      probe: Tuple.to_list(state.probe)
    })

    relocate(state, state.probe, :death)
  end

  defp revive(state) do
    state = cancel_pending_impulses(state, :target_revived, :target_dead)
    character_event(state, state, :body_revived, %{position: Tuple.to_list(state.state.position)})

    %{
      state
      | body: Body.revive(),
        body_repair: {0.0, 0.0},
        brace_recover_until_tick: nil,
        life_generation: state.life_generation + 1
    }
  end

  # 瞬移到探针柱：复活与传送回出生点回会话出生柱（`state.probe`），传送信标到落点；reason（:death | :beacon | :teleport）进瞬移事件。
  # 柱上按入场同一规则重找落脚点（世界可能已变）。非流送会话世界固定，下一个模拟 tick 即换；流送会话先请求覆盖探针的新窗口，
  # 窗口安装时再找落脚点（`revive_spawn/3`），与窗口同一 apply_tick 生效。找不到落脚点与复活同一处理（会话失败）。
  defp relocate(state, probe, reason),
    do: relocate(%{state | relocate_to: probe, relocate_reason: reason})

  defp relocate(%{stream: nil} = state),
    do: relocate_now(state, find_spawn(state, state.relocate_to))

  defp relocate(state), do: stream_window(%{state | revive: :pending})

  # 传送信标：落点在当前窗口里（且没有待装窗口）时同非流送会话下一个 tick 即换，不等新窗口；否则同复活先流送覆盖落点的窗口。
  defp travel(%{window_pending: false} = state, landing) when state.stream != nil do
    state = %{state | relocate_to: landing, relocate_reason: :beacon}

    case find_spawn(state, landing) do
      :outside -> relocate(state)
      found -> relocate_now(state, found)
    end
  end

  defp travel(state, landing), do: relocate(state, landing, :beacon)

  defp relocate_now(state, found) do
    case found do
      {:ok, native} ->
        tick = state.simulation_tick + 1
        spawned = from_pod(native, state.state.yaw)
        state = cancel_pending_impulses(state, :target_relocated, :target_relocated)

        reliable(state, :voxel, PlayerWire.relocate(state.identity, tick, spawned, 1))

        character_event(state, state, :revive_relocate, %{
          apply_tick: tick,
          position: Tuple.to_list(spawned.position),
          reason: state.relocate_reason
        })

        %{state | revive: {tick, spawned}}

      :outside ->
        fail(state, 4)

      :not_found ->
        fail(state, 10)
    end
  end

  # 复活窗口（`revive: :window`）安装于 tick：在新窗口的世界与移动域里找出生点，返回要先于该窗口发出的 Relocate。
  defp revive_spawn(%{revive: :window} = state, domain, tick) do
    case find_spawn(state, state.relocate_to, domain) do
      {:ok, native} ->
        spawned = from_pod(native, state.state.yaw)

        character_event(state, state, :revive_relocate, %{
          apply_tick: tick,
          position: Tuple.to_list(spawned.position),
          reason: state.relocate_reason
        })

        {%{state | revive: {tick, spawned}}, [{:relocate, tick, spawned}]}

      :outside ->
        {fail(state, 4), []}

      :not_found ->
        {fail(state, 10), []}
    end
  end

  defp revive_spawn(state, _domain, _tick), do: {state, []}

  # 模拟 tick 之前：apply_tick − 1 的状态换成出生点（与 Voxel.Relocate 同一语义）。传送回出生点在这里回执（瞬移已生效）。
  defp relocated(%{revive: {tick, spawned}, simulation_tick: simulated} = state)
       when tick == simulated + 1 do
    character_event(state, state, :revive_relocated, %{
      apply_tick: tick,
      from: Tuple.to_list(state.state.position),
      to: Tuple.to_list(spawned.position),
      reason: state.relocate_reason
    })

    if state.teleport_reply,
      do:
        GenServer.reply(
          state.teleport_reply,
          {:ok, %{from: state.state.position, to: spawned.position, apply_tick: tick}}
        )

    %{
      state
      | state: spawned,
        embedded: false,
        revive: nil,
        relocate_to: nil,
        relocate_reason: nil,
        teleport_reply: nil
    }
    |> maybe_notify_embedded(state.embedded, :relocate)
  end

  defp relocated(state), do: state

  defp register_body_contact(%{climate: nil} = state), do: state
  defp register_body_contact(%{state: nil} = state), do: state

  defp register_body_contact(state) do
    if authority = Map.get(state, :authority_ref) do
      contact =
        PlayerWire.body_contact(
          state.state.position,
          state.config.profile,
          state.body,
          state.body_heat
        )

      send(authority, {:body_contact, state.id, self(), contact})

      send(
        authority,
        {:body_coherence, state.id, self(), Body.coherence_factor(state.body), state.gate,
         state.identity}
      )
    end

    state
  end

  defp highest(nil, k), do: k
  defp highest(k, nil), do: k
  defp highest(a, b), do: max(a, b)

  defp schedule_body, do: Process.send_after(self(), :body_tick, round(@body_step_s * 1_000))

  defp input_start(
         %{state: value, ready: true, clock_ready: true, origin: nil, failure: nil} = state
       )
       when value != nil do
    # Hello13 固定 origin=anchor+30；旧碰撞水位先正常追上，不能签发已过期的接纳窗口。
    {_, clock_tick} = Clock.sample(state)
    origin = state.simulation_tick + 30
    lead_ticks = 8

    if origin > clock_tick + lead_ticks do
      reliable(state, :control, %Session.InputStart{
        identity: state.identity,
        anchor_tick: state.simulation_tick,
        transaction_seq: state.updates.transaction_seq,
        collision_revision: state.simulation_revision,
        state: state.state,
        origin_tick: origin,
        first_input_seq: 1,
        prediction_lead_ticks: lead_ticks
      })

      fence(state)

      character_event(state, state, :input_start, %{
        origin_tick: origin,
        clock_tick: clock_tick,
        content_version: state.content_version
      })

      state
      |> Map.merge(%{origin: origin, slots: InputSlots.new(state.identity, origin)})
      |> sync_embedded_to_controller()
      |> publish()
    else
      state
    end
  end

  defp input_start(state), do: state

  defp advance(%{failure: reason} = state) when reason != nil, do: state
  defp advance(%{transfer: transfer} = state) when transfer != nil, do: state

  defp advance(state) do
    state = state |> relocated() |> interrupt_channel()

    cond do
      state.state == nil or state.simulation_tick >= state.tick ->
        state

      not query_allowed?(
        state,
        state.state,
        nil,
        impulse_dv_bound(
          state.pending_impulses,
          state.simulation_tick + 1,
          elem(state.config.profile_tuple, 15)
        ),
        kinematic_dv_bound_at(state, state.simulation_tick + 1)
      ) ->
        fail(state, 4)

      true ->
        tick = state.simulation_tick + 1

        {slots, frame, selection} =
          if state.origin != nil and tick >= state.origin,
            do: InputSlots.take_observed(state.slots, state.tick),
            else: {state.slots, :joining_zero, :joining_zero}

        if frame == :waiting do
          state
        else
          {input, yaw} =
            if frame == :joining_zero do
              {{0.0, 0.0, 0}, state.state.yaw}
            else
              {x, z} = Movement.Codec.axes(frame)
              {{x, z, frame.action_flags}, frame.yaw}
            end

          {world, revision} = CollisionUpdates.at_tick(state.updates, tick)
          {movement_apply_tick, movement_factor, input_limit} = movement_scale(state, tick)
          {x, z, action_flags} = input
          profile = state.config.profile_tuple
          travel = domain_at(state, tick).travel
          prev_revision = state.simulation_revision
          prev_embedded = state.embedded

          {due_impulses, remaining_impulses} =
            Enum.split_with(state.pending_impulses, &(&1.apply_tick == tick))

          due_impulses = Enum.sort_by(due_impulses, & &1.impulse_seq)
          nif_impulses = Enum.map(due_impulses, &{&1.impulse_ns, &1.source_kind})
          v_before = state.state.velocity
          prev_grounded = state.state.grounded

          character_event(state, state, :input_selected, %{
            input_seq: if(frame == :joining_zero, do: nil, else: frame.input_seq),
            due_tick: tick,
            simulation_tick: tick,
            collision_revision: revision,
            axis_x: if(frame == :joining_zero, do: 0, else: frame.axis_x),
            axis_z: if(frame == :joining_zero, do: 0, else: frame.axis_z),
            yaw: yaw,
            action_flags: action_flags,
            native_axis_x: x,
            native_axis_z: z,
            movement_factor: movement_factor,
            input_limit: input_limit,
            movement_apply_tick: movement_apply_tick,
            movement_speed: elem(profile, 2) * movement_factor,
            selection: selection,
            lag_ticks: state.tick - tick
          })

          # 1b：仅在角色首次跨入新碰撞版本（revision != prev_revision）时执行共享核纯几何有界恢复；
          # 普通无几何变更帧（!prev_embedded 且 revision == prev_revision）零额外 overlap 查询，逐位保持原固定步。
          {recovery_status, pre_step_pod, recovery_checked?, recovered?} =
            if revision != prev_revision do
              {status, recovered_pod} =
                state.updates.native.recover_geometry(world, profile, pod(state.state), travel)

              if status == :recovered do
                {new_pos, _v, new_grounded} = recovered_pod

                character_event(state, state, :movement_geometry_recovered, %{
                  simulation_tick: tick,
                  collision_revision: revision,
                  from: Tuple.to_list(state.state.position),
                  to: Tuple.to_list(new_pos),
                  grounded: new_grounded
                })
              end

              {status, recovered_pod, true, status == :recovered}
            else
              if prev_embedded do
                {:embedded, {state.state.position, {0.0, 0.0, 0.0}, 0}, false, false}
              else
                {:clear, pod(state.state), false, false}
              end
            end

          {us, result, contacts, energy, constrained, next_embedded} =
            if recovery_status == :embedded do
              # 显式 Embedded：冻结普通步进并清零速度，消灭假重力与撞击累积；保留输入 ACK、yaw 更新与碰撞推进。
              frozen = {state.state.position, {0.0, 0.0, 0.0}, 0}

              {0, frozen, [], {{0.0, 0.0, 0.0}, 0.0, 0.0, 0.0, 0, 0, 0, 0.0, 0.0, 0}, frozen,
               true}
            else
              step_time_us = Clock.step_time_us(state, tick)

              {step_us, [{_, step_result, step_contacts, step_energy}]} =
                :timer.tc(fn ->
                  state.updates.native.step_characters(world, profile, [
                    {state.id, pre_step_pod, input, movement_factor, input_limit, nif_impulses,
                     step_time_us}
                  ])
                end)

              step_constrained =
                state.updates.native.constrain_travel(pre_step_pod, step_result, travel)

              {step_us, step_result, step_contacts, step_energy, step_constrained, false}
            end

          if state.resume_pending do
            character_event(state, state, :transfer_resumed, %{
              simulation_tick: tick,
              processed_input_seq: slots.processed_input_seq,
              collision_revision: revision
            })
          end

          state = %{state | resume_pending: false}
          next = from_pod(constrained, yaw)

          {_v_pre, impulse_dk, _fric_j, _cap_j, _dropped, _support_seq, _support_n,
           _support_work_j, water_immersion, foot_surface_class} = energy

          state = %{
            state
            | state: next,
              embedded: next_embedded,
              recovery_checks: state.recovery_checks + if(recovery_checked?, do: 1, else: 0),
              recoveries: state.recoveries + if(recovered?, do: 1, else: 0),
              slots: slots,
              simulation_tick: tick,
              simulation_revision: revision,
              step_us: state.step_us + us,
              physics_steps: state.physics_steps + 1,
              substitutions:
                state.substitutions + if(selection in [:held, :neutral], do: 1, else: 0),
              movement_scales: retire_movement_scales(state.movement_scales, tick),
              pending_impulses: remaining_impulses,
              updates: CollisionUpdates.retire_before(state.updates, tick),
              water_immersion: water_immersion,
              foot_surface_class: foot_surface_class
          }

          state = maybe_notify_embedded(state, prev_embedded, :step)

          state =
            settle_due_impulses(state, due_impulses, tick, v_before, next.velocity, impulse_dk)

          # 运行域保护（constrain_travel 拦截越界）不具备物理耗散含义，绝不产生撞伤或接触日志（设计 §6）。
          state =
            if constrained == result do
              state
              |> apply_movement_contacts(tick, revision, action_flags, result, contacts, energy)
              |> accumulate_structure_loads(tick, contacts, energy)
            else
              state
            end

          state =
            update_push_attribution(
              state,
              tick,
              prev_grounded,
              action_flags,
              elem(profile, 2) * movement_factor
            )

          state
          |> stream_window()
          |> boundary()
          |> advance()
        end
    end
  end

  # 动量切片 1b（设计 §7、§13.2）：消费运动核的分类接触事实，只对 NewImpact 映射部位、同部位合并后经唯一
  # Body.mechanical_wound/1 产伤；受伤或蓄势缓冲收势当拍立即发布 SpeedScale（I5、I4），不等 1 Hz body_tick。
  defp apply_movement_contacts(state, tick, revision, action_flags, result, contacts, energy) do
    {v_pre, _impulse_dk, _fric_j, safety_cap_removed_j, _dropped, _support_seq, _support_n,
     _support_work_j, water_immersion, _foot_surface_class} = energy

    {_pos, v_post, _grounded} = result
    pt = state.config.profile_tuple
    mass_kg = elem(pt, 15)

    if safety_cap_removed_j > 0.0 do
      character_event(state, state, :movement_contact, %{
        simulation_tick: tick,
        collision_revision: revision,
        life_generation: state.life_generation,
        mass_kg: mass_kg,
        v_pre: Tuple.to_list(v_pre),
        v_post: Tuple.to_list(v_post),
        contact_kind: :clamped_by_safety_cap,
        source: :kcc_effective_estimate,
        water_immersion: water_immersion,
        dissipated_j: safety_cap_removed_j,
        body_depth: 0.0,
        life_before: Body.life(state.body),
        life_after: Body.life(state.body)
      })
    end

    new_impacts = Enum.filter(contacts, fn c -> elem(c, 7) == 1 end)

    if new_impacts == [] do
      state
    else
      braced = band(action_flags, Movement.Codec.action_brace()) != 0
      u_safe_legs = Body.params().mechanical_safe_speed_mps.legs
      legs_safe_j = 0.5 * mass_kg * u_safe_legs * u_safe_legs
      grouped = Enum.group_by(new_impacts, fn c -> impact_part(elem(c, 1), elem(c, 2), pt) end)

      {body, brace_triggered?} =
        Enum.reduce([:head, :torso, :legs], {state.body, false}, fn part,
                                                                    {acc_body, triggered?} ->
          case Map.fetch(grouped, part) do
            :error ->
              {acc_body, triggered?}

            {:ok, group} ->
              dissipated_j = Enum.sum(for c <- group, do: elem(c, 6))
              rep = Enum.max_by(group, &elem(&1, 3))

              {point, normal, _local_y, u_n, _u_t, impulse_n_ns, _dj, _kind, _walkable,
               surface_class, _struct_seq, _struct_n} = rep

              # 同部位同拍合并多接触时按耗散能加权 surface_stop_m（单接触精确等于该 surface_class 的 d_surface）。
              surface_stop_m =
                if dissipated_j > 0.0 do
                  Enum.reduce(group, 0.0, fn c, acc ->
                    acc +
                      elem(c, 6) * MmoContracts.VoxelMaterialCatalog.surface_stop_m(elem(c, 9))
                  end) / dissipated_j
                else
                  MmoContracts.VoxelMaterialCatalog.surface_stop_m(surface_class)
                end

              life_before = Body.life(acc_body)

              {next_body, wound_depth} =
                if acc_body.status == :dead do
                  {acc_body, 0.0}
                else
                  case Body.mechanical_wound(%{
                         part: part,
                         dissipated_j: dissipated_j,
                         mass_kg: mass_kg,
                         contact_kind: :blunt,
                         braced: braced,
                         surface_stop_m: surface_stop_m
                       }) do
                    nil ->
                      {acc_body, 0.0}

                    wound ->
                      {Body.trauma(
                         acc_body,
                         part,
                         Map.take(wound, [:depth, :protein_g, :heal_s])
                       ), wound.depth}
                  end
                end

              character_event(state, state, :movement_contact, %{
                simulation_tick: tick,
                collision_revision: revision,
                life_generation: state.life_generation,
                mass_kg: mass_kg,
                v_pre: Tuple.to_list(v_pre),
                v_post: Tuple.to_list(v_post),
                contact_kind: :new_impact,
                source: :kcc_effective_estimate,
                part: part,
                point: Tuple.to_list(point),
                normal: Tuple.to_list(normal),
                u_n: u_n,
                impulse_n_ns: impulse_n_ns,
                dissipated_j: dissipated_j,
                surface_class: surface_class,
                surface_stop_m: surface_stop_m,
                water_immersion: water_immersion,
                braced: part == :legs and braced,
                body_depth: wound_depth,
                life_before: life_before,
                life_after: Body.life(next_body),
                attributed_actor_cid:
                  if(wound_depth > 0.0 and state.push_attribution != nil,
                    do: state.push_attribution.actor_cid,
                    else: nil
                  )
              })

              brace_now? =
                triggered? or
                  (part == :legs and braced and acc_body.status != :dead and
                     dissipated_j > legs_safe_j)

              {next_body, brace_now?}
          end
        end)

      body_changed? = body != state.body

      state =
        if brace_triggered? do
          %{state | brace_recover_until_tick: state.tick + 1 + @brace_recovery_ticks}
        else
          state
        end

      state =
        if body_changed? do
          wounded? = body.traumas != state.body.traumas
          next = %{state | body: body} |> persist_body()
          next = if wounded?, do: interrupt_spell(next, :interrupted_wounded), else: next
          next = publish_movement_scale(next, body)
          report = Body.report(body, 1.0)
          if report.key != next.body_sent, do: publish_body(next, report), else: next
        else
          if brace_triggered?, do: publish_movement_scale(state, state.body), else: state
        end

      state
    end
  end

  # 设计 §7.1 部位映射：脚底／可站立坡面 → :legs；头顶／向下法线 → :head；其余 → :torso。
  defp impact_part({_nx, ny, _nz}, local_y, pt) do
    cos_slope = :math.cos(elem(pt, 14))
    cap_y = elem(pt, 1) - elem(pt, 0)

    cond do
      ny >= cos_slope or local_y <= -cap_y -> :legs
      ny <= -0.5 or local_y >= cap_y -> :head
      true -> :torso
    end
  end

  # 动量切片 3c/4b（C4/C5）：从固定步接触、支撑与运动学正机械功事实聚合结构接触载荷；
  # 存在新鲜法向冲量或距上次汇报满 @structure_load_flush_interval_ticks（15 拍 / ~250 ms）即单向刷新到 World。
  defp accumulate_structure_loads(state, tick, contacts, energy) do
    {_v_pre, _impulse_dk, _fric_j, _cap_j, _dropped, support_seq, support_n, support_work_j,
     _water_immersion, _foot_surface_class} = energy

    work_mj = round(max(0.0, support_work_j * 1.0) * 1000.0)

    default_entry = %{
      impulse_ns: 0.0,
      support_ticks: 0,
      max_approach_mps: 0.0,
      hit_count: 0,
      work_mj: 0
    }

    {loads, fresh_impact?, best_contact} =
      Enum.reduce(contacts, {state.pending_structure_loads, false, nil}, fn
        {_p, _n, _ly, approach_mps, _t, impulse_n_ns, _dj, _kind, _walkable, _surface_class, seq,
         n},
        {acc, hit?, best}
        when seq > 0 ->
          key = {seq, n}
          imp = max(impulse_n_ns * 1.0, 0.0)
          app = max(approach_mps * 1.0, 0.0)

          entry = Map.get(acc, key, default_entry)

          updated = %{
            entry
            | impulse_ns: entry.impulse_ns + imp,
              max_approach_mps: max(entry.max_approach_mps, app),
              hit_count: entry.hit_count + if(imp > 0.0, do: 1, else: 0)
          }

          best =
            case best do
              nil -> {key, imp}
              {_prev_key, prev_imp} when imp > prev_imp -> {key, imp}
              _ -> best
            end

          {Map.put(acc, key, updated), hit? or imp > 0.0, best}

        _, acc ->
          acc
      end)

    loads =
      if support_seq > 0 do
        key = {support_seq, support_n}
        entry = Map.get(loads, key, default_entry)
        Map.put(loads, key, %{entry | support_ticks: entry.support_ticks + 1})
      else
        loads
      end

    work_target =
      cond do
        work_mj <= 0 -> nil
        support_seq > 0 -> {support_seq, support_n}
        best_contact != nil -> elem(best_contact, 0)
        true -> nil
      end

    loads =
      if work_target != nil do
        entry = Map.get(loads, work_target, default_entry)
        Map.put(loads, work_target, %{entry | work_mj: entry.work_mj + work_mj})
      else
        loads
      end

    state = %{state | pending_structure_loads: loads}

    if map_size(loads) > 0 and
         (fresh_impact? or
            tick - state.structure_load_flush_tick >= @structure_load_flush_interval_ticks) do
      flush_structure_loads(state)
    else
      state
    end
  end

  defp flush_structure_loads(%{pending_structure_loads: loads} = state)
       when map_size(loads) == 0,
       do: state

  defp flush_structure_loads(state) do
    if authority = Map.get(state, :authority_ref) do
      pt = state.config.profile_tuple
      weight_n = elem(pt, 15) * elem(pt, 9)

      payload =
        Map.new(state.pending_structure_loads, fn {key, entry} ->
          {key, Map.put(entry, :weight_n, weight_n)}
        end)

      VoxelRegion.World.structure_contact_load(authority, state.id, self(), payload)
    end

    %{state | pending_structure_loads: %{}, structure_load_flush_tick: state.simulation_tick}
  end

  defp fail(state, reason), do: %{state | failure: reason}
  defp finish(%{failure: nil} = state), do: {:noreply, state}

  defp finish(state) do
    send(state.scene, {:player_failed, state.identity, self(), state.failure})
    begin_body_detach(state, :stop, nil)
  end

  defp active?(state),
    do: state.transfer != :prepared and state.origin != nil and state.tick >= state.origin

  defp boundary(state) do
    outside? = state.origin != nil and not inside?(state.state.position, state.config.authority)

    target =
      if outside? do
        Enum.find(state.config.neighbours, &inside?(state.state.position, &1.authority)) ||
          Enum.find(
            Map.get(state.config, :transfer_targets, []),
            &inside?(state.state.position, &1.authority)
          )
      end

    cond do
      target != nil ->
        send(state.gate, {:mmo_transfer_request, state.identity, self(), target.scene_id})

        character_event(state, state, :transfer_cut, %{
          target_scene_id: target.scene_id,
          cut_tick: state.simulation_tick,
          processed_input_seq: state.slots.processed_input_seq
        })

        %{state | transfer: :requested, boundary_miss_logged: false} |> publish()

      outside? ->
        unless state.boundary_miss_logged do
          Logger.warning(
            Jason.encode!(%{
              schema: "voxim-scene-v1",
              event: "transfer_target_missing",
              scene_id: state.scene_id,
              entity_id: state.id,
              position: Tuple.to_list(state.state.position),
              neighbours: Enum.map(state.config.neighbours, & &1.scene_id)
            })
          )
        end

        # 越出本区权威域且无任何邻居接管时显式终止会话，绝不在无权威归属区域继续模拟。
        fail(%{state | boundary_miss_logged: true}, 4)

      state.boundary_miss_logged ->
        %{state | boundary_miss_logged: false}

      true ->
        state
    end
  end

  defp emit_transactions(state, tick, events) do
    for event <- events do
      case event do
        {:relocate, apply_tick, spawned} ->
          reliable(state, :voxel, PlayerWire.relocate(state.identity, apply_tick, spawned))

        {:window, snapshot, revision} ->
          domain = window_domain(snapshot)

          reliable(
            state,
            :voxel,
            PlayerWire.collision_window(
              state.identity,
              state.content_version,
              tick,
              snapshot,
              revision,
              domain
            )
          )

          property_batch(state, snapshot, true, {snapshot.l0_min, snapshot.l0_max_exclusive})

        {payload, n, r, chunks, delta} ->
          reliable(state, :voxel, {:voxel_log_transaction_payload, payload})

          property_batch(
            state,
            delta.transaction,
            false,
            PlayerWire.property_box(domain_at(state, tick))
          )

          solid_ops = Map.get(delta, :solid_ops, [])

          if chunks != [] or solid_ops != [],
            do:
              reliable(
                state,
                :voxel,
                PlayerWire.collision_applied(state.identity, tick, n, r, chunks, solid_ops)
              )
      end
    end
  end

  # 全局系统功能：同一 Player 顺序发送窗口和属性；属性不改变碰撞。
  defp property_batch(state, value, complete, box) do
    case PlayerWire.property_batch(state.identity, value, complete, box) do
      :skip ->
        :ok

      {:ok, message, stats} ->
        reliable(state, :voxel, message)

        Logger.info(
          "voxel_property_batch seq=#{message.transaction_seq} complete=#{complete} states=#{stats.states} epochs=#{stats.epochs} body_bytes=#{stats.body_bytes} box=#{inspect(box)}"
        )
    end
  end

  defp enqueue_tail(state, deltas) do
    Enum.reduce(deltas, state, fn delta, s ->
      if delta.transaction_seq <= s.queued_seq do
        s
      else
        true = delta.transaction_seq == s.queued_seq + 1

        %{
          s
          | queued_seq: delta.transaction_seq,
            updates: CollisionUpdates.enqueue(s.updates, delta, now(s))
        }
      end
    end)
  end

  defp private_ticks(state, tick) when tick <= state.tick, do: state

  defp private_ticks(state, tick) do
    next = state.tick + 1
    {updates, events} = CollisionUpdates.consume(state.updates, now(state))
    updates = CollisionUpdates.record_tick(updates, next, events)

    {state, transactions} =
      Enum.reduce(events, {%{state | updates: updates}, []}, fn
        {:delta, delta, revision, _}, {s, output} ->
          {s,
           output ++
             [
               {Voxel.Codec.encode_transaction(delta.transaction) |> IO.iodata_to_binary(),
                delta.transaction_seq, revision, delta.chunks, delta}
             ]}

        {:marker, :stream_window, snapshot}, {s, output} ->
          started = System.monotonic_time(:microsecond)
          at = System.system_time(:microsecond)
          updates = CollisionUpdates.replace_window(s.updates, snapshot, next)
          installed = System.monotonic_time(:microsecond)
          native_build_us = updates.build_us - s.updates.build_us

          s = %{
            s
            | updates: updates,
              window_pending: false,
              window_domains: [{next, window_domain(snapshot)} | s.window_domains]
          }

          character_event(s, s, :collision_window, %{
            apply_tick: next,
            l0_min: Tuple.to_list(snapshot.l0_min),
            l0_max: Tuple.to_list(snapshot.l0_max_exclusive),
            regions: length(snapshot.regions),
            chunks: length(snapshot.chunks),
            install_start_us: at,
            install_us: installed - started,
            native_build_us: native_build_us
          })

          {s, relocation} = revive_spawn(s, window_domain(snapshot), next)
          {s, output ++ relocation ++ [{:window, snapshot, updates.revision}]}
      end)

    %{state | tick: next}
    |> deliver_transactions(next, transactions)
    |> advance()
    |> private_ticks(tick)
  end

  # 只在碰撞基线装好之后调用（基线前的 timeline 在入口只推进 tick，见 handle_info({:timeline, ...})）。
  defp deliver_transactions(state, tick, events) do
    state =
      Enum.reduce(events, state, fn
        {_payload, _n, _r, _chunks, delta}, s -> consume_food(s, delta.transaction)
        {:window, snapshot, _revision}, s -> consume_food(s, snapshot)
        _, s -> s
      end)

    if state.transfer == :prepared do
      if events == [], do: state, else: %{state | deferred: [{tick, events} | state.deferred]}
    else
      emit_transactions(state, tick, events)

      if state.stream != nil and Enum.any?(events, &match?({:window, _, _}, &1)) do
        :erlang.garbage_collect(self())
      end

      state
    end
  end

  defp observation(state) do
    {:message_queue_len, mailbox} = Process.info(self(), :message_queue_len)

    {movement_apply_tick, movement_factor, input_limit} =
      movement_scale(state, state.simulation_tick)

    %{
      identity: state.identity,
      entity_id: state.id,
      entity_epoch: state.epoch,
      life_generation: state.life_generation,
      body_status: Body.status_code(state.body.status),
      kind: state.kind,
      profile: state.profile,
      player_pid: self(),
      gate_pid: state.gate,
      state: state.state,
      origin_tick: state.origin,
      simulation_tick: state.simulation_tick,
      mass_kg: elem(state.config.profile_tuple, 15),
      pending_impulses: length(state.pending_impulses),
      last_impulse_seq: state.impulse_seq,
      movement_factor: movement_factor,
      input_limit: input_limit,
      movement_apply_tick: movement_apply_tick,
      movement_speed: elem(state.config.profile_tuple, 2) * movement_factor,
      water_immersion: state.water_immersion,
      foot_surface_class: state.foot_surface_class,
      collision_revision: state.simulation_revision,
      embedded: state.embedded,
      recovery_checks: state.recovery_checks,
      recoveries: state.recoveries,
      pending_inputs: if(state.slots, do: map_size(state.slots.pending), else: 0),
      pending_spell_requests: map_size(state.spell_requests),
      processed_input_seq: if(state.slots, do: state.slots.processed_input_seq, else: 0),
      active: active?(state),
      dialogue_available:
        state.ready and state.transfer == nil and state.failure == nil and state.state != nil,
      published_tick: state.tick,
      physics_steps: state.physics_steps,
      step_us: state.step_us,
      rejected_inputs: state.rejected_inputs,
      old_identity: state.old_identity,
      substitutions: state.substitutions,
      mailbox: mailbox,
      collision_queue_length: :queue.len(state.updates.queue),
      simulation_windows: simulation_windows(state),
      retained_versions: length(state.updates.revisions)
    }
  end

  defp publish(state) do
    result = observation(state)
    send(state.scene, {:player_observation, result})
    Replication.result(state.replication, result)
    state
  end

  defp reliable(state, purpose, event),
    do: state.sink.reliable(state.gate, state.identity, purpose, event)

  defp fence(state),
    do:
      reliable(state, :voxel, %Voxel.TimelineFence{
        identity: state.identity,
        server_tick: state.tick,
        transaction_seq: state.updates.transaction_seq,
        collision_revision: state.updates.revision
      })

  defp now(state), do: Clock.monotonic(state)

  # 同节点使用原单调样本；跨节点沿现有服务器时间映射，不能相减两个 VM 的单调零点。
  defp input_monotonic(_state, {source, mono, _wall}) when source == node(), do: mono

  defp input_monotonic(state, {_source, _mono, server_us}),
    do: state.time_mono_origin + server_us - state.time_origin

  defp input_monotonic(_state, mono) when is_integer(mono), do: mono

  defp server_time(state), do: state |> Clock.sample() |> elem(0)

  # 字段只投影当前 owner 的确定事实；日志不重新接纳输入或推进时间。
  defp input_arrivals(state, identity, c, frames, disposition, arrived) do
    for frame <- frames do
      runtime_event(state, :input_arrival, %{
        monotonic_us: arrived,
        session_epoch: identity.session_epoch,
        entity_id: if(c, do: c.id, else: nil),
        entity_epoch: if(c, do: c.epoch, else: nil),
        input_seq: frame.input_seq,
        due_tick: if(c && c.origin, do: c.origin + frame.input_seq - 1, else: nil),
        axis_x: frame.axis_x,
        axis_z: frame.axis_z,
        yaw: frame.yaw,
        action_flags: frame.action_flags,
        disposition: disposition
      })
    end
  end

  defp character_event(state, c, event, facts) do
    runtime_event(
      state,
      event,
      Map.merge(facts, %{
        session_epoch: c.identity.session_epoch,
        entity_id: c.id,
        entity_epoch: c.epoch
      })
    )
  end

  defp runtime_event(state, event, facts) do
    level =
      if event in [:input_arrival, :input_selected, :input_wait] or
           (event == :region_tick and rem(state.tick, 60) != 0),
         do: :debug,
         else: :info

    Logger.log(level, fn ->
      Jason.encode!(
        Map.merge(
          %{
            schema: "voxim-scene-v1",
            event: event,
            node: Atom.to_string(node()),
            process: inspect(self()),
            scene_id: state.scene_id,
            scene_epoch: state.scene_epoch,
            server_tick: state.tick,
            monotonic_us: now(state),
            server_time_us: server_time(state),
            time_domain: :scene_clock_monotonic_us,
            transaction_seq: state.updates.transaction_seq,
            collision_revision: state.updates.revision
          },
          facts
        )
      )
    end)
  end

  defp kinematic_dv_bound_at(state, tick) do
    {world, _revision} = CollisionUpdates.at_tick(state.updates, tick)
    state.updates.native.kinematic_dv_bound(world)
  end

  defp query_allowed?(
         state,
         value,
         domain \\ nil,
         impulse_dv_bound \\ 0.0,
         kinematic_dv_bound \\ 0.0
       ) do
    {lo, hi} =
      state.updates.native.query_bounds(
        state.config.profile_tuple,
        pod(value),
        impulse_dv_bound,
        kinematic_dv_bound
      )

    domain = domain || domain_at(state, state.simulation_tick + 1)
    {min, max} = domain.bounds

    inside?(value.position, domain.travel) and
      Enum.all?(0..2, &(elem(lo, &1) >= elem(min, &1) and elem(hi, &1) < elem(max, &1)))
  end

  # 从探针向下找落脚点，下沿 = 场景出生下限与目标移动域下沿取高：流送窗口之下没有碰撞世界。下沿按每次的目标域算，
  # 不沿用首个窗口的（2026-10-30 青岚驿→如园：如园窗口比出生窗口低约 210 m，冻结的下沿使落点判 :outside、会话以原因 4 结束）。
  # 当主探针落在合法域内但因后建方块占据返回 :not_found 时，按有界确定性顺序先水平外扩（优先落到建筑外可走地面）、
  # 再垂直抬升寻找合法落点，避免角色在出生点建房后永久以原因 10 无法入场或传送。
  defp find_spawn(state, probe, domain \\ nil) do
    domain = domain || domain_at(state, state.simulation_tick + 1)
    floor = max(state.config.spawn_min_y, elem(elem(domain.travel, 0), 1))

    case try_spawn_probe(state, probe, floor, domain) do
      {:ok, native_state} ->
        {:ok, native_state}

      :outside ->
        :outside

      :not_found ->
        find_spawn_fallback(state, probe, floor, domain)
    end
  end

  defp try_spawn_probe(state, probe, floor, domain) do
    start = from_pod({probe, {0.0, 0.0, 0.0}, 0}, 0)
    finish = %{start | position: put_elem(probe, 1, floor)}

    if query_allowed?(state, start, domain) and query_allowed?(state, finish, domain) do
      case state.updates.native.find_spawn(
             state.updates.world,
             state.config.profile_tuple,
             probe,
             floor
           ) do
        {:ok, native_state} ->
          landed = from_pod(native_state, 0)
          if query_allowed?(state, landed, domain), do: {:ok, native_state}, else: :not_found

        :not_found ->
          :not_found
      end
    else
      :outside
    end
  end

  defp find_spawn_fallback(state, {px, py, pz} = probe, floor, domain) do
    # 先水平扩圈（1..8 m，四正向优先于四斜向，尝试平高与 +2m 微地形抬升），避免把角色困在屋顶；
    # 若水平环全被大面积实心覆盖，再按垂直抬升（+2..+32 m）兜底。
    ring_dirs = [{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {1, -1}, {-1, 1}, {-1, -1}]

    horizontal_candidates =
      for r <- [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 8.0],
          dy <- [0.0, 2.0],
          {dx, dz} <- ring_dirs,
          do: {px + dx * r, py + dy, pz + dz * r}

    vertical_candidates =
      for(dy <- [2.0, 4.0, 8.0, 16.0, 32.0], do: {px, py + dy, pz}) ++
        for(
          dy <- [8.0, 16.0],
          r <- [2.0, 4.0],
          {dx, dz} <- [{1, 0}, {-1, 0}, {0, 1}, {0, -1}],
          do: {px + dx * r, py + dy, pz + dz * r}
        )

    Enum.find_value(horizontal_candidates ++ vertical_candidates, :not_found, fn cand ->
      case try_spawn_probe(state, cand, floor, domain) do
        {:ok, native_state} ->
          {lx, ly, lz} = elem(native_state, 0)

          Logger.warning(
            "voxim_spawn_fallback cid=#{inspect(Map.get(state, :id))} probe=#{inspect(probe)} candidate=#{inspect(cand)} landed=#{inspect({lx, ly, lz})}"
          )

          {:ok, native_state}

        _ ->
          nil
      end
    end)
  end

  defp inside?(point, domain), do: SceneServer.Movement.Authority.contains?(point, domain)

  defp domain_at(%{stream: nil} = state, _), do: state.config

  defp domain_at(state, tick),
    do: state.window_domains |> Enum.find(fn {t, _} -> t <= tick end) |> elem(1)

  defp window_domain(snapshot), do: PlayerWire.window_domain(snapshot)

  defp stream_window(%{stream: nil} = state), do: state

  defp stream_window(state) do
    before = state

    {newer, older} =
      Enum.split_while(state.window_domains, fn {tick, _} -> tick > state.simulation_tick end)

    state = %{state | window_domains: newer ++ Enum.take(older, 1)}

    box =
      CollisionStream.box(
        state.state.position,
        state.config.streaming_radius,
        state.requested_window
      )

    cond do
      # 复活：等上一个窗口装好后请求覆盖出生点的窗口（即使与当前窗口相同也要一个新窗口作切点）；瞬移完成前不随位置换窗。
      state.revive == :pending and not state.window_pending ->
        %{
          request_window(
            state,
            CollisionStream.box(state.relocate_to, state.config.streaming_radius)
          )
          | revive: :window
        }

      state.revive == nil and not state.window_pending and box != state.requested_window ->
        request_window(state, box)

      true ->
        publish_simulation_windows(before, state)
    end
  end

  defp request_window(state, box) do
    character_event(state, state, :collision_window_request, %{
      l0_min: Tuple.to_list(elem(box, 0)),
      l0_max_exclusive: Tuple.to_list(elem(box, 1)),
      server_time_us: System.system_time(:microsecond)
    })

    state = %{state | requested_window: box, window_pending: true}
    CollisionStream.window(state.stream, box, simulation_windows(state))
    state
  end

  # 唯一来源是现有窗口序列与请求盒；收到事件的 ACK、private tick 的提前安装都不另造退休事实。
  defp simulation_windows(%{stream: nil}), do: []

  defp simulation_windows(state) do
    (Enum.map(state.window_domains, fn {_, domain} -> domain.l0_box end) ++
       List.wrap(state.requested_window))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp publish_simulation_windows(before, state) do
    windows = simulation_windows(state)

    if windows != simulation_windows(before),
      do: CollisionStream.set_simulation_windows(state.stream, windows)

    state
  end

  # 1b：权威 embedded 状态跃迁时打结构化日志，并仅向同集群无头 NPC 控制器（kind == 1）推送权威事实；
  # 玩家客户端（kind == 0）由 UE MmoPrediction 经同一共享 Rust 核按 apply_tick 锁步推导，不改动线协议字节。
  defp maybe_notify_embedded(%{embedded: same} = state, same, _source), do: state

  defp maybe_notify_embedded(state, _previous, source) do
    character_event(state, state, :movement_embedded, %{
      embedded: state.embedded,
      source: source,
      simulation_tick: state.simulation_tick,
      collision_revision: state.simulation_revision,
      position: if(state.state, do: Tuple.to_list(state.state.position), else: nil)
    })

    sync_embedded_to_controller(state)
  end

  defp sync_embedded_to_controller(%{kind: 1} = state) do
    send(state.gate, {:mmo_embedded, state.identity, state.embedded})
    state
  end

  defp sync_embedded_to_controller(state), do: state

  # 向人类玩家客户端在有序 :control 流下发权威世界钟与局部空间天气帧（Hello 60）；NPC（kind == 1）由 NpcServer.Runtime 无锁直读 ETS。
  # 世界钟与天气正交解耦：即使当前未配天气进程，登录与移交激活仍无条件下发 WorldClock，确保客户端昼夜一致。
  defp send_weather(%{kind: 1} = state, _force_clock?), do: state

  defp send_weather(%{weather: nil} = state, true) do
    clock = MmoContracts.WorldTime.world_clock_msg(nil)
    reliable(state, :control, %{clock | identity: state.identity})
    %{state | last_weather_clock: clock}
  end

  defp send_weather(%{weather: nil} = state, false), do: state

  defp send_weather(%{weather: {clock, macro_snapshot, config_id, recv_mono}} = state, force_clock?) do
    if force_clock? or clock != state.last_weather_clock do
      reliable(state, :control, %{clock | identity: state.identity})
    end

    case VoxelRegion.Weather.get_spatial_config(state.weather_ets_table, config_id) do
      {:ok, config} ->
        pos = current_weather_pos(state)

        {nat_from, to_s} =
          VoxelRegion.Weather.evaluate_snapshot_endpoints(macro_snapshot, config, pos)

        # 若新宏观帧起点与上一帧时间区间重叠，用上一帧在该时刻的插值作为 from，保证空间移动与宏观推进衔接零阶跃。
        from_s =
          if not force_clock? and Weather.spatial_active?(config) and
               overlapping_weather_frame?(state.last_weather_frame, macro_snapshot.t0_us) do
            last = state.last_weather_frame
            Weather.interpolate(last.from, last.to, last.t0_us, last.t1_us, macro_snapshot.t0_us)
          else
            nat_from
          end

        frame =
          VoxelRegion.Weather.weather_frame_msg(state.identity, %{
            source: macro_snapshot.source,
            t0_us: macro_snapshot.t0_us,
            t1_us: macro_snapshot.t1_us,
            from: from_s,
            to: to_s
          })

        reliable(state, :control, frame)
        now_us = weather_now_us(state, macro_snapshot, recv_mono)

        %{
          state
          | last_weather_clock: clock,
            last_weather_frame: frame,
            last_weather_pos: pos,
            last_spatial_weather_us: now_us,
            weather_settle_at_us: nil
        }

      :error ->
        %{state | last_weather_clock: clock}
    end
  end

  # 20 Hz 节拍下检查玩家垂直/水平位移：仅在空间气候启用且位移超过死区（或传送瞬移）时，链式续推 2s/1s 局部过渡帧；
  # 停下后在过渡终点补发 1 帧稳态帧，静止玩家零额外包。
  defp maybe_refresh_spatial_weather(
         %{
           kind: 0,
           state: %{position: pos},
           transfer: nil,
           failure: nil,
           last_weather_frame: %Session.WeatherFrame{} = last,
           weather: {_clock, macro_snapshot, config_id, recv_mono}
         } = state
       ) do
    case VoxelRegion.Weather.get_spatial_config(state.weather_ets_table, config_id) do
      {:ok, config} ->
        if Weather.spatial_active?(config) do
          now_us = weather_now_us(state, macro_snapshot, recv_mono)
          {lx, ly, lz} = state.last_weather_pos || pos
          {px, py, pz} = pos
          dx = px - lx
          dy = abs(py - ly)
          dz = pz - lz
          dxz = :math.sqrt(dx * dx + dz * dz)
          dist = :math.sqrt(dx * dx + dy * dy + dz * dz)

          teleport? = dist >= @spatial_weather_teleport_dist_m
          moved? = dy >= @spatial_weather_min_dy_m or dxz >= @spatial_weather_min_dxz_m
          cooldown_ok? = now_us - state.last_spatial_weather_us >= @spatial_weather_min_interval_us

          cond do
            teleport? or (moved? and cooldown_ok?) ->
              blend_us =
                if teleport?,
                  do: @spatial_weather_teleport_blend_us,
                  else: @spatial_weather_blend_us

              t1_us = now_us + blend_us
              from_s = Weather.interpolate(last.from, last.to, last.t0_us, last.t1_us, now_us)
              to_s = VoxelRegion.Weather.evaluate_snapshot_at(macro_snapshot, config, pos, t1_us)

              frame =
                VoxelRegion.Weather.weather_frame_msg(state.identity, %{
                  source: macro_snapshot.source,
                  t0_us: now_us,
                  t1_us: t1_us,
                  from: from_s,
                  to: to_s
                })

              reliable(state, :control, frame)

              %{
                state
                | last_weather_frame: frame,
                  last_weather_pos: pos,
                  last_spatial_weather_us: now_us,
                  weather_settle_at_us: t1_us
              }

            state.weather_settle_at_us != nil and now_us >= state.weather_settle_at_us ->
              t1_us = max(macro_snapshot.t1_us, now_us + 1_000_000)
              from_s = Weather.interpolate(last.from, last.to, last.t0_us, last.t1_us, now_us)
              to_s = VoxelRegion.Weather.evaluate_snapshot_at(macro_snapshot, config, pos, t1_us)

              frame =
                VoxelRegion.Weather.weather_frame_msg(state.identity, %{
                  source: macro_snapshot.source,
                  t0_us: now_us,
                  t1_us: t1_us,
                  from: from_s,
                  to: to_s
                })

              reliable(state, :control, frame)

              %{
                state
                | last_weather_frame: frame,
                  last_weather_pos: pos,
                  last_spatial_weather_us: now_us,
                  weather_settle_at_us: nil
              }

            true ->
              state
          end
        else
          state
        end

      :error ->
        state
    end
  end

  defp maybe_refresh_spatial_weather(state), do: state

  defp current_weather_pos(%{state: %{position: pos}}), do: pos
  defp current_weather_pos(_state), do: {0.0, 0.0, 0.0}

  defp overlapping_weather_frame?(%Session.WeatherFrame{t0_us: t0, t1_us: t1}, t_us),
    do: t_us >= t0 and t_us <= t1

  defp overlapping_weather_frame?(_, _), do: false

  defp weather_now_us(state, macro_snapshot, recv_mono) do
    macro_snapshot.t0_us + max(0, Clock.monotonic(state) - recv_mono)
  end

  defp pod(state), do: {state.position, state.velocity, state.grounded}

  defp from_pod({position, velocity, grounded}, yaw),
    do: %Session.State{position: position, velocity: velocity, grounded: grounded, yaw: yaw}
end
