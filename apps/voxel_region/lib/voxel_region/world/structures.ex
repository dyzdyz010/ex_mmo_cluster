defmodule VoxelRegion.World.Structures do
  @moduledoc """
  全局系统功能（魔法 v2 切片 4c）：World 持有的运行中结构——物理体、线上记录、持久化与每拍步进的编排。

  决策稿 `docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md` §2、§4（Q4-3 终止记录、Q4-4 状态增量、Q4-5 每人 6 个、
  Q4-7 显式字段 map、Q4-8 热账按去向、Q4-9 整数拍号）；设计 TheWorldBook `docs/2026-11-19-glyph-composition-game-design.md`
  §5.1–5.5、§5.8、§5.9、§11.1–11.3、§12.1 更正 3。

  ## 真值与分工

  - 结构的储能、欠账与规则状态归纯值 `Magic.Structure`（整数 mJ / 1e-6）；本模块只编排：取读数、调用 `step/4` 与
    `respond/3`、执行它返回的请求、记账、产出线上记录。
  - 每个结构在 `thermal.structures` 里是一个条目 `%{structure: %Structure{}, body: 物理体, wire: 最近一次的动态字段}`：
    - 物理体（形状、三轴半尺寸、质量、锚、`ends_on_contact`、运动学弹道与接触格）施放时由程序与当时的世界求出，此后不变；
      几何规则在 `Magic.Semblance`。
    - `wire` 是最近一次出生或步进算出的线上动态字段（`Structure.wire/1` 加 World 判定的飞行位），只用于 Q4-4 的
      “步进前后分箱比较”与观察快照，不是“上次发送值”。
  - 热提交拍号 `thermal.commit_tick`（Q4-9）：有结构参与的热提交每完成一次 +1；结构的第 k 拍即拍号 `born_tick + k`。
    没有结构时拍号不推进也不出现（它的唯一读者是结构；无魔法的世界热状态因此与引入结构前逐位相同）。冷重启从持久化的
    拍号继续，不补算（设计 §5.9）；积压冻结时热提交不开始，结构随之冻结（§5.8）。

  ```mermaid
  flowchart LR
    C[World.Casting 结算] -->|new/4 + 物理体| E[thermal.structures]
    T[World.Thermal 热提交] -->|落地的热结构 = 受限外部节点| K[voxim_thermal]
    K -->|本拍净热、连上的导热边| T
    T -->|settle：按 id 升序| S[Structures.tick/4]
    S -->|step/4 → respond/3| E
    S -->|沉积请求 → 有限热源 / 辐射账| T
    S -->|structures + structure_states| B[热事务 → PropertyBatch]
    S -->|本拍终止 → 释放事件| Q[thermal.structure_releases]
    P[投射物提交点<br/>land / hit_body / deliver / dissipate] -->|终止 → 释放事件| Q
    Q -->|下一热拍拍首取走：第 6 步剂量| S
    S -->|E ≥ 25 kJ 的释放 → bursts| B
    P -->|E ≥ 25 kJ 的释放 → bursts| B
  ```

  ## 能量爆发（Hello 49，决策稿 `docs/10-active/magic/2026-11-29-burst-event-hello49.md`）

  每次终止的释放经同一个私有入口 `release/6`：除了追加上节的剂量事件，还按 `World.Bursts` 判定是否爆发（只看释放能量，
  与终止类型无关）。爆发随终止记录放进同一笔事务的 `bursts` 字段，客户端在同一个 PropertyBatch 里同时收到终止事件与
  爆发；爆发只广播，不落盘（`World.Log.broadcast_only/0`）、不进完整快照。可观测：每次终止一行
  `voxel_burst source=structure sid cid emitted=true|false …`。

  ## 持久化（Q4-7）

  条目随每笔带 `thermal` 的事务落盘；写出前 `persisted_thermal/1` 把条目换成显式字段 map（`Structure.to_record/1` 与物理体、
  动态字段的普通 map），World 启动恢复后 `restore/1` 一次校验并换回运行值（`Structure.from_record/2`），同时核对
  `last_tick = commit_tick`（每次提交都步进全部结构，所以这是恢复时必须成立的不变量）。待生效的终止释放队列
  `thermal.structure_releases`（下节）是普通 map 的列表，随同一份 `thermal` 落盘；为空时不写这个键，所以没有魔法的世界
  `thermal` 与引入它之前逐位相同；恢复时 `restore/1` 一并校验一次。

  ## 终止释放剂量：下一热拍生效（决策稿 §11.3 #6，用户 2026-11-26 裁定；设计 §5.5 P3-9）

  设计 §5.5：任何结构终止时，对 3 m 内每个其他结构施加剂量 Δdebt = D0·P·(1 + κx²)·a_X·k_rel·(E/1 kJ)·(1 − d/3 m)²
  （`Structure.step/4` 第 6 步，不计入 `debt_int`）。World 的编排：

  - 每次终止——热拍内（`step_one/9`）、投射物提交点的〈遇〉→〈散〉（`land/5`；`hit_body/5` 触发时先冻结交付，读数丢失时
    停住，都不是终止）、冻结交付的接纳结果（`deliver/3`）、飞行散解（`dissipate/3`，含冷重启恢复时的散解）——产生一条
    释放事件，追加到 World 唯一的待生效队列 `thermal.structure_releases`（本模块拥有；不给每个目标各存一份收件箱）。
  - 下一次结构热拍的第 6 步，按拍首位置（与邻居项、干预场同一快照）对**全部**运行中结构计算剂量，用完清空。连锁因此在
    下一拍发生，每拍一跳；结果与施放先后、结构 id 无关。
  - 收件人只限释放时已经存在的结构（id 的创建事务序号 ≤ 释放时的事务序号）；冻结交付中的结构不受剂量（与冻结语义、
    干预场一致）；作用于他人结构先过 `MmoContracts.Harm`（释放者施放时的战斗范围，与干预场同一判定）。
  - 结构全部移出时队列一并删除，不留残余；可观测：生效那一拍每条事件一行 `voxel_structure_release sid cid tick energy_mj
    targets doses=[{目标, 距离, 是否准许}]`。

  依据（已核对原文）：Robert Nystrom《Game Programming Patterns》Double Buffer 一章
  （<https://gameprogrammingpatterns.com/double-buffer.html>）——就地更新时 “an actor may respond to being slapped in either
  the same frame as the slap or in the next frame based entirely on how the two actors happen to be ordered on the stage”，
  双缓冲后 “an actor will only see a slap in the frame after it was actually slapped”、“the actors will behave the same no
  matter their order in the stage’s array”；Box2D v3 文档 Simulation 页（<https://box2d.org/documentation/md_simulation.html>）
  ——事件在时间步之后缓冲给出（“Sensor events are available after every call to b2World_Step()”），用户改动在下一步处理
  （“User operations may cause overlaps to begin or end. These are processed the next time step.”）。这里只用一个队列而不是
  整份状态双缓冲：拍内其余输入（邻居项、干预场）本来就取拍首快照，只有释放是拍内新产生、要跨结构传播的量。“恰好延迟一个
  热拍”（0.5 s）是本项目的取舍：同拍生效只能按某种处理顺序，结果取决于施放先后（原实现即如此）。退出条件：设计方要求同拍
  连锁（例如需要在一拍内传多跳）时，改为拍内迭代到不动点，并重新定义处理顺序无关性。

  ## 沉积去向与保护区（设计 §5.5 释放形态、§12.1 更正 3、Q4-8）

  请求里的热（泄漏批量沉积、终止释放、动能）只能落进结构的接触格：施放时射线命中、落地后仍是同一未细分热节点、且施法者
  此刻对它可写（执行时复核持有者，`Access.writable?/3`）。否则（手边悬空、飞行中、接触格已变、他人保护区）全部计入灵炁
  辐射账，不写任何格。热份额按端口温度上限沉积：每格至多加热到 T_port，余下计入辐射账（§5.2）。

  ## 实现决策（决策稿 §11.3 收口，理由见该表）

  - 所在格温度：落地且有接触格时取接触格温度，否则取中心所在格（实占用格取其温度，空气取气候区温度）；
    泄漏沉积阈值用接触格热容，没有接触格时为 0（每拍沉积，热半落不进格即计入辐射）。（§11.3 #4）
  - 邻居项的 P_leak 取邻居拍首的运行损耗 `Structure.running_loss_w/3`（与处理顺序无关）。（§11.3 #5）
  - 邻近终止释放剂量：下一热拍按拍首位置作用于释放时已存在的全部运行中结构（见上节）。（§11.3 #6）
  - 〈散〉的线上事件按触发它的规则：读〈遇〉的记 live 2，其余记 live 6（Q4-W3）。（§11.3 #10）

  ## 触发预算与热节点休眠（切片 7，规则在 `World.MagicAdmission`）

  - 每拍拍首按（首次推迟拍号, id）为推迟队列预占预算，步进时先执行本结构的预占项，再为新触发取预算，取不到的写进条目
    `deferred`（随持久化）。投射物提交点上的〈遇〉触发不计入每拍预算。
  - 已落地的热结构拍末判平静，条目 `calm` 记连续平静拍数，达到 2 拍即休眠：不进热内核（`heat_nodes/1` 按当前接触温度
    复核唤醒）、线上 status 位 `:asleep`。还在等首次导热边的〈遇〉结构另有一条唤醒：接触开始即唤醒（见下节）。

  ## 〈遇〉：静止结构的首次导热边（决策稿 §11.3 #16；设计 §5.4〈遇〉行、§2.3 `cond.contact`、§13 #10）

  〈遇〉有两个求值点：投射物提交点的命中端点（`land/5`、`hit_body/5`），以及热拍中本节点首次出现导热边。后者的语义
  （用户 2026-11-26 裁定 ①②③）：

  - 导热边即热内核的接触边：与世界节点（实体、液体、细分构件；受保护区或气候区边界不连边的不算）或人物组织块
    （身体报告触碰结构）相连的边；互见辐射、对天空与对流不算。`World.Thermal` 每次内核调用记下连上边的结构与对端种类，
    提交末交给 `tick/4`。
  - 一生只算一次：条目 `conducted` 记“已出现过”，随持久化；之后边断开再出现、换了对端都不算。出生时就贴着的边（〈附〉贴在
    格面上）在第 1 拍算首次（②）。投射物落地或命中与之后的首次导热边各算一次（③），`land/5`、`hit_body/5` 不因此改变。
  - 读数丢失不消费接触（设计 §5.4 R5）：由 `Structure` 的读数待决保持到下一拍，这里只在首次那一拍给 `contact: true`。
  - 接触开始即唤醒（①）：还在等首次导热边的休眠〈遇〉结构，此刻有世界接触候选或有人物碰到（`touchable/1`）就唤醒，当拍连上
    边。依据 Box2D v2.4.1 `src/dynamics/b2_contact.cpp` `b2Contact::Update`（接触由无到有时 `SetAwake(true)` 两端）。
  - 触发后走热拍既有路径：计入每拍触发预算，〈散〉以 live 2 终止，释放只落进接触格（无接触格时计入辐射账）。
  - 可观测：`voxel_structure_contact sid cid tick peers=cell|body|body,cell woke`（首次导热边那一拍一行）。

  ## 干预场与施法者处剂量（切片 6，决策稿 §6.1；设计 §5.3 第 0′ 步、§7.3）

  每拍在任何结构步进之前，用拍首状态取齐全部干预场：发出者（带〈乱〉、本拍预付存续 t_eff > 0）对半径内其余运行中结构给出
  `Structure.disruption_field/4`（含施法者自己的其他结构，不含发出者自身 R2，不含冻结交付中的结构）；作用于他人结构前按发出者
  施放时的战斗范围（物理体 `combat_scope`）判 `MmoContracts.Harm`（Q6-3、设计 §14.0 Q7）。同一拍给前摇中的施法者累计
  “单位精度、零装载”的扰乱量（`Structure.windup_dose/2`），首次达到 `runtime.windup_interrupt_dose` 时通知前摇 owner（Player，
  落地稿 D7），由它打断。场与剂量只依赖发出者拍首状态，与处理顺序无关。

  ## 飞行（切片 5，决策稿 §5、§14 用户答复）

  - 带初速的结构出生即在飞行（物理体 `flight = %{age_s, source}`），由 `World.Projectiles` 按墙钟 50 ms 拍逐段推进
    （设计 §5.8）；施放时的弹道求交只作线上记录里的预测，长度到报价推导的预计飞行时长为止（`flight_horizon_s/4`）。
    所有投掷结构都没有射程终点（用户 2026-11-26 批准）：无质量者直线匀速、有质量者按弹道，直到接触、落地或飞行中衰竭；
    射程与距离衰减都由能量账推导，目录 `limits.range_m` 只作施法域（形成位置、准星、〈附〉格面）。
  - 飞行中照常在热拍步进（不进热内核），位置取已推进到的飞行时长；在飞行中终止（衰竭、〈满〉〈时〉触发等）就地释放，
    终态快照的落点即该位置，释放落不进格、计入辐射账。
  - 投射物提交点（`land/5`、`hit_body/5`、`deliver/3`、`dissipate/3`）：动能经 `settle_kinetic/1` 在命中格沉积，〈遇〉按
    `last_tick + 1` 求值（含读数丢失），〈散〉在同一提交点 `respond/3` 结算；人物命中冻结交付，等 Player 接纳后终止。
    落地留下的热结构之后在热拍里出现首次导热边时，〈遇〉再求值一次（见上节，裁定 ③）。
  - 已定（决策稿 §11.3）：Q5-3 命中时不补记不足一拍的维持费（差额随释放入账；实现决策 #13）；离开 World 能读出
    canonical 的范围时以 live 3 散解（实现决策 #14，`World.Projectiles` moduledoc）；人物命中读数丢失时停在命中点而不是
    穿过（手感项，8b 实跑请用户确认，#28）。
  """
  require Logger
  alias MmoContracts.Voxel.{Codec, SolidCollider}
  alias VoxelRegion.{Access, Damage, Phase}
  alias VoxelRegion.Magic.{Catalog, Momentum, Semblance, Structure}
  alias VoxelRegion.Magic.Program.Group
  alias VoxelRegion.World.{Bursts, MagicAdmission, Thermal, Tools}
  import VoxelRegion.World.Canonical

  # 空间网格边长（m）：每拍开始建一次，邻居查找只看相邻 27 格（设计 §5.3 第 1 步“8 m 空间网格”）。
  @grid_m 8.0
  # 账目科目（整数 mJ；舍入残差为浮点 mJ），决策稿 §4.2 按去向记（Q4-8）。
  # 切片 5 加 `structure_body_mj`：人物命中时进入目标组织的能量（Q5-2），按去向与进格的释放分列。
  @accounts [
    :structure_created_mj,
    :structure_heat_in_mj,
    :structure_light_mj,
    :anima_radiated_mj,
    :structure_leak_heat_mj,
    :structure_released_mj,
    :structure_body_mj,
    :structure_mech_work_mj
  ]

  @doc "账目科目（整数 mJ），观察快照与热提交日志按这张表列出；另有浮点 `structure_rounding_mj`。"
  def accounts, do: @accounts

  @doc "运行中结构（id => 条目）；无热环境时为空。"
  def all(%{thermal: nil}), do: %{}
  def all(%{thermal: thermal}), do: Map.get(thermal, :structures, %{})

  @doc "热提交拍号（Q4-9）：最近一次完成的热提交；没有提交过为 0。"
  def commit_tick(%{thermal: thermal}), do: Map.get(thermal, :commit_tick, 0)

  @body_anchor 2

  @doc "全部结构的存量（mJ）：账目闭合式的 Δstored 项。"
  def stored_mj(structures),
    do:
      Enum.sum(
        for {_, %{structure: s}} <- structures,
            do: s.e_op_mj + s.e_th_mj + s.kinetic_mj + s.pending_leak_mj
      )

  # ---------------------------------------------------------------------------
  # 物理体（施放时求出）
  # ---------------------------------------------------------------------------

  @doc """
  施放时的发射：按形成锚求出发点并按〈投〉初速求弹道（`Magic.Semblance.trace/8`，对当时世界求交）。
  〈握〉自手边出发；〈附〉沿眼睛射线在施法域（目录 `limits.range_m`）内命中 `target` 的格面，中心外移该轴半尺寸。
  弹道预测到报价推导的预计飞行时长为止（`flight_horizon_s/4`，与读取闭包 `flight_plan/5` 同一上界），读不出 canonical
  的弦段处提前结束（`predict_cast/4`）；它只是线上记录的预测，不截断真实飞行。返回 `{:ok, launch, state}`，〈附〉的射线
  已不再命中 `target` 时 `{:error, :stale_target, state}`。
  """
  def launch(state, actor, request, %Group{} = group, target, quote, %Catalog{} = catalog) do
    {dx, dy, dz} = direction = request.direction
    {ex, ey, ez} = eye = actor.eye
    shape = oriented_shape(shape_params(group), direction, has_contact_coupling?(group))
    has_contact? = has_contact_coupling?(group)
    half = half(shape)
    massless = shape["mass_g"] == nil
    velocity = throw_velocity(group, direction)
    horizon = fn {_, y, _} -> flight_horizon_s(quote, velocity, massless, drop_m(actor, y)) end

    case group.form_anchor.id do
      "anchor.body" ->
        {:ok, launch({:free, actor.position}, eye, velocity, massless), state}

      "anchor.hand" ->
        # 静止承力结构（如随身护盾）沿施法者水平面朝方向在正前方展开并贴齐脚下地面，
        # 避免必须低头找地板、刷进角色胶囊或下半截沉入地底；其他手边结构保持原有手边点。
        hand =
          if has_contact? and velocity == {0.0, 0.0, 0.0},
            do: standing_front_point(actor, direction, half),
            else: hand_point(actor, direction)

        {trace, state} =
          Semblance.trace(
            eye,
            hand,
            velocity,
            half,
            horizon.(hand),
            state,
            &predict_cast/4,
            massless
          )

        {:ok, launch(trace, hand, velocity, massless), state}

      "anchor.surface" ->
        # 施法域：〈附〉的准星格面只在 `limits.range_m` 内找，求交规则与 `Tools.tool_target/4` 对齐（液体透明跳过与有限高度盒判定），
        # 避免前摇校验通过却在释放瞬间因水层/有限高度格分叉误报 :stale_target。
        far =
          {ex + dx * catalog.limits.range_m, ey + dy * catalog.limits.range_m,
           ez + dz * catalog.limits.range_m}

        surface_cast = fn origin, dir, length, s ->
          at = fn micro, acc ->
            {hit, acc} = target_at(micro, acc)

            cond do
              hit == nil ->
                {nil, acc}

              Phase.liquid?(hit.material) and request.material != hit.material ->
                {nil, acc}

              finite_target?(acc, hit) and Map.has_key?(acc.liquid_units, Damage.macro(hit)) and
                  not Tools.finite_phase_ray?(
                    origin,
                    dir,
                    length,
                    Damage.macro(hit),
                    acc.liquid_units[Damage.macro(hit)] / liquid_capacity(acc)
                  ) ->
                {nil, acc}

              true ->
                {{hit, micro}, acc}
            end
          end

          case Damage.raycast(origin, dir, length, s, at) do
            {:ok, hit, acc} -> {hit, acc}
            {:error, :no_target, acc} -> {nil, acc}
          end
        end

        case Semblance.segment(eye, far, half, state, surface_cast) do
          {{_fraction, point, hit}, state} ->
            if Damage.key(hit) == Damage.key(target) do
              # 〈附〉上的〈投〉自格面点抛出（已定：实现决策，见决策稿 §11.3 #8）；无〈投〉时静止在格面上，接触即目标格。
              {trace, state} =
                Semblance.trace(
                  point,
                  point,
                  velocity,
                  half,
                  horizon.(point),
                  state,
                  &predict_cast/4,
                  massless
                )

              launch =
                case trace do
                  {:free, _} ->
                    %{
                      origin: point,
                      velocity: velocity,
                      flight_s: 0.0,
                      rest: point,
                      contact: contact(hit)
                    }

                  trace ->
                    launch(trace, point, velocity, massless)
                end

              {:ok, launch, state}
            else
              {:error, :stale_target, state}
            end

          {nil, state} ->
            {:error, :stale_target, state}
        end
    end
    |> then(fn
      {:ok, launch, state} -> {:ok, Map.put(launch, :direction, direction), state}
      error -> error
    end)
  end

  @doc """
  预计飞行时长 T（s，纯函数）：施放时的弹道预测（`launch/7`）与读取闭包（`flight_plan/5` → `World.Projectiles.corridor_keys/1`）
  共用的上界，由报价推导（用户 2026-11-26 批准：投掷结构没有射程终点，射程与距离衰减由能量账推导，`limits.range_m`
  只作施法域）。T 不是飞行终点——真实飞行到接触、落地或衰竭为止，超出 T 的弦段由飞行驱动的页闸按段装入。

  - 整拍寿命：T_life = (⌊life_s / Δ⌋ + 1)·Δ，Δ = 热拍长 0.5 s，life_s 是报价的能量切片求积寿命。理由：维持在热拍上
    整拍扣费，drain 随储能升高，拍首储能扣整拍只会比连续积分更早耗尽，所以衰竭拍号 k ≤ ⌊life_s/Δ⌋ + 1；出生后第一个
    热拍在墙钟 (0, Δ] 内到来，第 k 拍不晚于 k·Δ。法杖光弹一族（〈蓄〉1296–4095 J 与 4.1–41 kJ 共 2862 个取值）用真实
    `Cost.quote_structure/3` + `Structure.step/4` 逐拍核对，k 均不超过该界（决策稿 §14 切片 5b）。
  - 有质量（按弹道，Q17(a)）：T = min(T_life, t_fall)，t_fall = (v_y + √(v_y² + 2·g·D))/g 是弹道中心自出发点下降 D 的时刻
    （抛体落到低于出发点 D 的水平面的标准解，g = 9.81 m/s²）；D = 出发点高出施法者脚下支撑格底面的高度、至少 1 m
    （`drop_m/2`）。平地上弹道在这之前落地；落进坑谷时预测在 t_fall 截止，真实飞行照常继续。
    带〈热〉者的 life_s 是寿命下界，T_life 不保证上界，由 t_fall 截住。

  无质量者路程 = |v|·T（直线匀速）；有质量者路程 = ∫₀ᵀ |v(t)| dt（弹道弦长和，`flight_segments/2`）。
  """
  def flight_horizon_s(quote, {_, vy, _}, massless, drop_m) do
    tick_s = Structure.tick_ms() / 1000
    life = (Float.floor(quote.life_s / tick_s) + 1) * tick_s

    if massless,
      do: life,
      else:
        min(
          life,
          (vy + :math.sqrt(vy * vy + 2 * Semblance.gravity() * drop_m)) / Semblance.gravity()
        )
  end

  @doc """
  读取闭包用的飞行计划（纯函数）：没有〈投〉为 nil；否则 `%{starts, velocity, massless, horizon_s}`。〈握〉的出发点是手边；
  〈附〉的出发点是眼睛射线在施法域 [0, `limits.range_m`] 内的某一格面点，闭包时尚未求交，所以取该线段两端，走廊覆盖
  两端弹道之间的全部（弹道对出发点是平移，中间出发点的弦段落在两端弦段的包围盒里）；预计飞行时长取两端中较高者的
  下降高度（t_fall 随 D 单调增，取上界）。与 `launch/7` 的预测同一套公式。
  """
  def flight_plan(actor, request, %Group{} = group, quote, %Catalog{} = catalog) do
    velocity = throw_velocity(group, request.direction)

    if velocity != {0.0, 0.0, 0.0} do
      massless = shape_params(group)["mass_g"] == nil
      {ex, ey, ez} = eye = actor.eye
      {dx, dy, dz} = request.direction
      range = catalog.limits.range_m

      starts =
        case group.form_anchor.id do
          "anchor.hand" -> [hand_point(actor, request.direction)]
          "anchor.surface" -> [eye, {ex + dx * range, ey + dy * range, ez + dz * range}]
        end

      top = starts |> Enum.map(&elem(&1, 1)) |> Enum.max()

      %{
        starts: starts,
        velocity: velocity,
        massless: massless,
        horizon_s: flight_horizon_s(quote, velocity, massless, drop_m(actor, top))
      }
    end
  end

  # 〈投〉初速（m/s）：方向 × speed_mmps / 1000；没有〈投〉为零。
  defp throw_velocity(group, {dx, dy, dz}) do
    case Enum.find(group.motion, &(&1.id == "act.throw")) do
      %{params: %{"speed_mmps" => v}} -> {dx * v / 1000, dy * v / 1000, dz * v / 1000}
      nil -> {0.0, 0.0, 0.0}
    end
  end

  defp hand_point(%{eye: {ex, ey, ez}}, {dx, dy, dz}),
    do: {ex + dx * hand_reach(), ey + dy * hand_reach(), ez + dz * hand_reach()}

  # 静止承力结构的正前方落地中心：沿施法者水平朝向前推至安全间距（≥1.35 m，避开角色 0.36 m 胶囊），
  # 竖直中心对齐 feet_y + half_y，确保底边贴地、顶边高出头顶而不沉入地下。
  defp standing_front_point(%{eye: {ex, _ey, ez}, feet: {_, fy, _}}, {dx, _dy, dz}, {hx, hy, hz}) do
    {ux, uz} = horizontal_unit(dx, dz)
    facing_half = if abs(dz) > abs(dx), do: hz, else: hx
    dist = max(1.35, 0.60 + facing_half)
    {ex + ux * dist, fy + hy, ez + uz * dist}
  end

  defp horizontal_unit(dx, dz) do
    len = :math.sqrt(dx * dx + dz * dz)
    if len > 1.0e-4, do: {dx / len, dz / len}, else: {1.0, 0.0}
  end

  defp has_contact_coupling?(%Group{quality: quality}),
    do: Enum.any?(quality, &(&1.id == "cpl.contact"))

  # P1 轴对齐盒按施法者水平主轴朝向对齐：带 cpl.contact 且水平长宽不等的块（如薄护盾）
  # 当面朝 ±Z 时自动交换 X/Z 半尺寸，保证薄面始终正对施法者朝向、宽面横挡身前。
  defp oriented_shape(
         %{"shape" => "block", "size1_mm" => s1, "size3_mm" => s3} = shape,
         {dx, _dy, dz},
         true
       )
       when s1 != s3 and abs(dz) > abs(dx),
       do: %{shape | "size1_mm" => s3, "size3_mm" => s1}

  defp oriented_shape(
         %{"shape" => "plate", "size1_mm" => s1, "size2_mm" => s2} = shape,
         {dx, _dy, dz},
         true
       )
       when s1 != s2 and abs(dz) > abs(dx),
       do: %{shape | "size1_mm" => s2, "size2_mm" => s1}

  defp oriented_shape(shape, _dir, _contact?), do: shape

  # 弹道预测的下降高度 D（m）：出发点高出施法者脚下支撑格（与 `Canonical.foot_target/2` 同一格 y = ⌊y_脚 + 0.5⌋ − 1）
  # 底面的高度，至少 1 m（出发点低于该面时仍预测一格下降）。
  defp drop_m(%{feet: {_, fy, _}}, y), do: max(y - (floor(fy + 0.5) - 1), 1.0)

  @doc """
  施放时弹道预测的求交回调：先确认这段弦两端所在 L0 region 都能读出 canonical（与飞行驱动同一判定
  `World.Projectiles.readable/3`），读不出返回 `:unreadable`（预测在此结束，真实飞行到这里以 live 3 散解），否则同 `cast/4`。
  """
  def predict_cast({ox, oy, oz} = origin, {dx, dy, dz} = direction, length, state) do
    case VoxelRegion.World.Projectiles.readable(
           state,
           origin,
           {ox + dx * length, oy + dy * length, oz + dz * length}
         ) do
      {:ok, state} -> cast(origin, direction, length, state)
      {:error, _reason, state} -> {:unreadable, state}
    end
  end

  @doc """
  弹道求交结果 → 运动字段 `%{origin, velocity, flight_s, rest, contact}`（纯函数；线上记录与样本生成器共用）：
  `{:free, 点}` 静止在该点；`{:hit, t, 落点, 目标}` 在 t 秒落到落点并以目标为接触格；`{:miss, t}` 预测到 t 为止
  （预计飞行时长或不可读处）未命中，落点取该时刻的弹道位置。

  切片 5 起，带初速且未在眼 → 手段被挡住（`flight_s > 0`）的结构由 `World.Projectiles` 按墙钟逐段飞行（设计 §5.8），
  这里的 `flight_s`/`rest` 只是施放时对当时世界、到预计飞行时长为止的**预测**（线上记录的飞行字段，客户端在飞行位置位时
  不按它截断，见 `body/5`）；真实终点由飞行驱动在接触、衰竭或离开可读范围时写回。
  """
  def launch({:free, point}, _from, _velocity, _massless),
    do: %{origin: point, velocity: {0.0, 0.0, 0.0}, flight_s: 0.0, rest: point, contact: nil}

  def launch({:hit, t, rest, target}, from, velocity, _massless),
    do: %{origin: from, velocity: velocity, flight_s: t, rest: rest, contact: contact(target)}

  def launch({:miss, t}, from, velocity, massless),
    do: %{
      origin: from,
      velocity: velocity,
      flight_s: t,
      rest: Semblance.position(from, velocity, t, massless),
      contact: nil
    }

  # 弹道命中的接触格：只认未细分的宏格（落点、释放与热接触都按宏格；细分构件按 g=1 节点身份）。
  defp contact(target) do
    node = if target.granularity == 2, do: %{target | granularity: 1}, else: target
    %{target: target, key: VoxelRegion.ThermalGeometry.key(node), cell: Damage.macro(target)}
  end

  @doc "手边点到眼睛的距离（m），与 `World.Casting` 的形成位置同一常数。"
  def hand_reach, do: 0.5

  @doc """
  由结构组、目录与发射求物理体（纯函数）：形状枚举序号、三轴半尺寸、`size1_m` 与 `size2_mm`/`size3_mm`、质量、无质量位、
  `ends_on_contact`（有一条读〈遇〉且响应〈散〉的规则，设计 §11.1 v2.11 W5）、耦合位名、锚类型，以及运动字段与 `t0_us`。
  `combat_scope` 是施放时施法者所在场的战斗范围快照（Player 施法快照给出，缺省 nil = 禁伤；决策稿 §6.1、Q6-3）：本结构
  若带〈乱〉，作用于他人结构与他人前摇前按它判 `MmoContracts.Harm`。
  施法者 `%{cid, controller}`：`controller`（`:player | :npc`，切片 7）随物理体持久化，分区准入按它数 NPC 合计
  （`World.MagicAdmission`）。

  飞行（切片 5）：带初速且 `flight_s > 0` 的发射出生即在飞行，`flight = %{age_s: 0.0, source: nil}`（`age_s` 是飞行驱动
  已推进到的墙钟飞行时长；`source` 是人物采样的施法者身份，由 `sampled/2` 填入）。飞行中没有接触格（接触在飞行驱动命中时
  才确定），其余为 `flight = nil`。
  """
  def body(
        %Group{} = group,
        %Catalog{} = catalog,
        %{cid: caster, controller: controller} = actor,
        launch,
        t0_us,
        combat_scope
      ) do
    direction = Map.get(launch, :direction, {1.0, 0.0, 0.0})
    shape = oriented_shape(shape_params(group), direction, has_contact_coupling?(group))
    flying = launch.velocity != {0.0, 0.0, 0.0} and launch.flight_s > 0
    anchor_type =
      Map.fetch!(
        %{"anchor.hand" => 0, "anchor.surface" => 1, "anchor.body" => @body_anchor},
        group.form_anchor.id
      )

    %{
      caster: caster,
      controller: controller,
      combat_scope: combat_scope,
      shape: shape_index(catalog, shape["shape"]),
      half: half(shape),
      size1_m: shape["size1_mm"] / 1000,
      size2_mm: shape["size2_mm"],
      size3_mm: shape["size3_mm"],
      mass_g: shape["mass_g"],
      massless: shape["mass_g"] == nil,
      ends_on_contact:
        Enum.any?(group.rules, fn rule ->
          Enum.any?(rule.readings, fn
            %{id: "cond.contact"} -> true
            %{id: "cond.read", params: %{"signal_id" => "contact.hit"}} -> true
            _ -> false
          end) and
            Enum.any?(rule.responses, &(&1.id == "resp.release"))
        end),
      coupling:
        for(
          {name, id} <- [
            thermal: "cpl.thermal",
            glow: "cpl.glow",
            capacity: "cpl.capacity",
            disrupt: "int.disrupt",
            contact: "cpl.contact",
            rate: "cpl.rate"
          ],
          Enum.any?(group.quality, &(&1.id == id)),
          do: name
        ),
      anchor_type: anchor_type,
      origin: launch.origin,
      velocity: launch.velocity,
      t0_us: t0_us,
      flight_s: launch.flight_s,
      rest: launch.rest,
      contact: if(flying, do: nil, else: launch.contact),
      flight: if(flying, do: %{age_s: 0.0, source: nil})
    }
    |> bind_body_life(anchor_type, actor)
  end

  defp bind_body_life(body, @body_anchor, actor),
    do: Map.put(body, :target_life_generation, actor.life_generation)

  defp bind_body_life(body, _anchor_type, _actor), do: body

  @doc """
  人物采样的来源（决策稿 Q5-4：只对 `ends_on_contact` 结构；沿 v1 只有 Player 形状的施法者——带 `life_generation`——才采样，
  NPC 与测试施法者不采样）：飞行中的物理体记下施法者的 cid、会话身份、生命代次与施放时位置，采样后端据此找施法者的当前
  owner 并判战斗范围（`Harm`，设计 §12.1 的 World 侧判定点）。
  """
  def sampled(
        %{flight: %{} = flight, ends_on_contact: true} = body,
        %{life_generation: _} = actor
      ),
      do: %{
        body
        | flight: %{
            flight
            | source: Map.take(actor, [:cid, :identity, :life_generation, :position])
          }
      }

  def sampled(body, _actor), do: body

  @doc "按施法者水平方向取主轴朝向 `(fx, fz) ∈ {(±1, 0), (0, ±1)}`。"
  def primary_facing({dx, _dy, dz}) do
    if abs(dz) > abs(dx) do
      {0.0, if(dz >= 0.0, do: 1.0, else: -1.0)}
    else
      {if(dx >= 0.0, do: 1.0, else: -1.0), 0.0}
    end
  end

  @doc """
  为带〈铰〉`geo.hinge` 的结构绑定世界空间枢轴、臂向量、轴方向与起始时间戳（动量切片 4b）：
  - `:revolute`：枢轴放在施法者左侧边沿，`arm_m` 由枢轴指向初始盒心，正角旋转沿朝向前扫；
  - `:slider`：`yaw` 沿 `+Y`（升降平台）、`pitch` 沿朝向 `{fx, 0, fz}`（冲刺滑板）、`roll` 沿右侧 `{-fz, 0, fx}`。
  """
  def bind_hinge(%Structure{hinge: nil} = s, _body, _launch), do: s

  def bind_hinge(%Structure{hinge: h} = s, body, launch) do
    direction = Map.get(launch, :direction, {1.0, 0.0, 0.0})
    {fx, fz} = primary_facing(direction)
    {sx, sz} = {-fz, fx}
    {cx, cy, cz} = body.rest
    {hx, _hy, hz} = body.half
    t0_us = body.t0_us

    case h.motion_kind do
      :revolute ->
        axis_vec =
          case h.axis do
            :yaw -> {0.0, 1.0, 0.0}
            :pitch -> {sx, 0.0, sz}
            :roll -> {fx, 0.0, fz}
          end

        half_wide = abs(sx) * hx + abs(sz) * hz
        pivot_m = {cx - sx * half_wide, cy * 1.0, cz - sz * half_wide}
        arm_m = {sx * half_wide, 0.0, sz * half_wide}

        Structure.bind_hinge(s, %{
          axis_vec: axis_vec,
          pivot_m: pivot_m,
          arm_m: arm_m,
          t0_us: t0_us
        })

      :slider ->
        axis_vec =
          case h.axis do
            :yaw -> {0.0, 1.0, 0.0}
            :pitch -> {fx, 0.0, fz}
            :roll -> {sx, 0.0, sz}
          end

        Structure.bind_hinge(s, %{
          axis_vec: axis_vec,
          pivot_m: {cx * 1.0, cy * 1.0, cz * 1.0},
          arm_m: {0.0, 0.0, 0.0},
          t0_us: t0_us
        })
    end
  end

  @doc "物理体或结构条目此刻的中心：飞行中取弹道位置，〈铰〉结构按 `now_us` 解析求值，否则取落点。"
  def position(%{structure: %Structure{hinge: %{} = h} = s, body: %{flight: nil}}),
    do: hinge_center(s, h.t1_us)

  def position(%{body: body}), do: position(body)

  def position(%{flight: %{age_s: age}} = body),
    do: Semblance.position(body.origin, body.velocity, age, body.massless)

  def position(%{rest: rest}), do: rest

  @doc "在指定服务器时间 `now_us` 求值结构条目中心（带〈铰〉时返回当前位姿中心）。"
  def position(%{structure: %Structure{hinge: %{}} = s, body: %{flight: nil}}, now_us),
    do: hinge_center(s, now_us)

  def position(%{body: body}, _now_us), do: position(body)
  def position(body, _now_us), do: position(body)

  defp hinge_center(%Structure{hinge: %{motion_kind: :slider} = h} = s, now_us) do
    dist_m = Structure.hinge_angle_cdeg(s, now_us) / 1000.0
    {px, py, pz} = h.pivot_m
    {ax, ay, az} = h.axis_vec
    {px + ax * dist_m, py + ay * dist_m, pz + az * dist_m}
  end

  defp hinge_center(%Structure{hinge: %{motion_kind: :revolute} = h} = s, now_us) do
    theta = Structure.hinge_angle_cdeg(s, now_us) * :math.pi() / 18_000.0
    {px, py, pz} = h.pivot_m
    {rx, ry, rz} = rotate_vec(h.arm_m, h.axis_vec, theta)
    {px + rx, py + ry, pz + rz}
  end

  # Rodrigues 旋转公式：绕单位轴 k 旋转角度 theta（弧度）。
  defp rotate_vec({vx, vy, vz}, {kx, ky, kz}, theta) do
    c = :math.cos(theta)
    s = :math.sin(theta)
    one_minus_c = 1.0 - c
    dot = kx * vx + ky * vy + kz * vz
    cx = ky * vz - kz * vy
    cy = kz * vx - kx * vz
    cz = kx * vy - ky * vx

    {
      vx * c + cx * s + kx * dot * one_minus_c,
      vy * c + cy * s + ky * dot * one_minus_c,
      vz * c + cz * s + kz * dot * one_minus_c
    }
  end

  defp rotated_half({hx, hy, hz}, axis_vec, theta) do
    {exx, exy, exz} = rotate_vec({1.0, 0.0, 0.0}, axis_vec, theta)
    {eyx, eyy, eyz} = rotate_vec({0.0, 1.0, 0.0}, axis_vec, theta)
    {ezx, ezy, ezz} = rotate_vec({0.0, 0.0, 1.0}, axis_vec, theta)

    {
      abs(exx) * hx + abs(eyx) * hy + abs(ezx) * hz,
      abs(exy) * hx + abs(eyy) * hy + abs(ezy) * hz,
      abs(exz) * hx + abs(eyz) * hy + abs(ezz) * hz
    }
  end

  @doc "飞行中的结构（不含已冻结人物命中交付的），按 id 升序。"
  def flights(state),
    do:
      all(state)
      |> Enum.filter(fn {_, e} -> e.body.flight != nil and not Map.has_key?(e, :delivery) end)
      |> Enum.sort()

  @doc "已冻结、等待目标 Player 接纳的人物命中交付，按 id 升序。"
  def deliveries(state),
    do: all(state) |> Enum.filter(fn {_, e} -> Map.has_key?(e, :delivery) end) |> Enum.sort()

  @doc "飞行驱动推进到墙钟飞行时长 `age_s` 且这段无接触：只改内存里的飞行进度，随下一笔带 `thermal` 的事务落盘。"
  def advance(state, id, age_s),
    do: update_in(state.thermal.structures[id].body.flight, &%{&1 | age_s: age_s})

  defp shape_params(group), do: Enum.find(group.shape, &(&1.id == "form.semblance")).params

  defp shape_index(catalog, name) do
    {_, form} = Enum.find(catalog.symbols, fn {_, s} -> s.id == "form.semblance" end)
    %{enum: names} = Enum.find(form.params, &(&1.name == "shape"))
    {index, _} = Enum.find(names, fn {_, n} -> n == name end)
    index
  end

  # 世界轴 {x, y, z} 上的三轴半尺寸（m）。设计 §11.4.2：块 size1/2/3 = 局部 X/Y/Z 半边长；板 size1 = 局部 X 半边长、
  # size2 = 局部 Z 半边长、size3 = 局部 Y 半厚（板面法线 +Y）。P1 的局部系取世界轴（+Y 朝上；已定：实现决策，见决策稿
  # §11.3 #7），与客户端 `FVoxelStructure::HalfExtentsM` 一致：球 {r, r, r}，块 {size1, size2, size3}，板 {size1, size3, size2}。
  # 体积、表面积、接触上限与朝向无关（`Magic.Cost` 按 size1–3 原值算，不受影响）。
  defp half(%{"shape" => "sphere", "size1_mm" => r}), do: {r / 1000, r / 1000, r / 1000}

  defp half(%{"shape" => "plate", "size1_mm" => a, "size2_mm" => b, "size3_mm" => c}),
    do: {a / 1000, c / 1000, b / 1000}

  defp half(%{"size1_mm" => a, "size2_mm" => b, "size3_mm" => c}),
    do: {a / 1000, b / 1000, c / 1000}

  @doc "新结构的条目：结构值、物理体与出生时的动态字段（`Structure.wire/1` 的出生子句，加飞行位）。"
  def entry(%Structure{} = s, body, quote) do
    %{structure: s, body: body, wire: with_flight(Structure.wire({s, quote}), body.flight != nil)}
  end

  defp with_flight(wire, true), do: %{wire | status: Enum.uniq(wire.status ++ [:flying])}
  defp with_flight(wire, false), do: %{wire | status: wire.status -- [:flying]}

  # ---------------------------------------------------------------------------
  # 线上记录（决策稿 §3.1、§3.3；编码 `MmoContracts.Voxel.Codec.encode_structures/1`）
  # ---------------------------------------------------------------------------

  @doc """
  一条完整结构记录（`Codec.encode_structures/1` 的输入形状）：物理体的静态与运动字段 + 动态字段 `wire` + `live`。
  状态位按线上位序排列；P1 的 `proto_id` 为 0、`anchor_ref` 全 0（格面沿用位置字段，设计 §11.1）。
  """
  def record(body, wire, live) do
    %{
      live: live,
      caster: body.caster,
      shape: body.shape,
      ends_on_contact: body.ends_on_contact,
      massless: body.massless,
      size1_m: body.size1_m,
      size2_mm: body.size2_mm,
      size3_mm: body.size3_mm,
      proto_id: 0,
      coupling: body.coupling,
      anchor_type: body.anchor_type,
      anchor_ref: <<0::96>>,
      origin: body.origin,
      velocity: body.velocity,
      t0_us: body.t0_us,
      flight_s: body.flight_s,
      rest: body.rest,
      load: wire.load,
      coherence: wire.coherence,
      status: Enum.filter(Codec.structure_status_bits(), &(&1 in wire.status)),
      failed_segments: wire.failed_segments,
      temperature_k: wire.temperature_k,
      glow_w: wire.glow_w
    }
  end

  @doc "全部运行中结构的存在记录（live 1），观察快照用。"
  def records(state), do: Map.new(all(state), fn {id, e} -> {id, record(e.body, e.wire, 1)} end)

  @doc """
  动量切片 3c / 4b（C4 / C5）：返回全部可作为角色运动学碰撞体的非飞行 `cpl.contact` 结构列表
  （含静止 `:static` 与〈铰〉`:linear` / `:revolute`），按 `{seq, n}` 严格升序排列
  （过滤飞行中、冻结交付、`contact.enabled == false` 及非正半尺寸）。
  """
  def contact_solids(%{thermal: nil}), do: []

  def contact_solids(%{thermal: thermal}),
    do: contact_solids(Map.get(thermal, :structures, %{}))

  def contact_solids(structures) when is_map(structures) do
    for {{seq, n}, %{structure: s, body: body} = entry} <- Enum.sort(structures),
        is_integer(seq) and seq >= 1 and is_integer(n) and n >= 0,
        not Map.has_key?(entry, :delivery),
        Structure.contact_enabled?(s),
        body.flight == nil and zero_velocity?(body.velocity),
        {hx, hy, hz} = body.half,
        hx > 0 and hy > 0 and hz > 0 do
      build_solid_collider(seq, n, s, body)
    end
  end

  @doc "同 `contact_solids/1`，返回 `%{{seq, n} => %SolidCollider{}}` 供 World 差异追踪。"
  def contact_solids_map(state_or_structures),
    do: Map.new(contact_solids(state_or_structures), fn s -> {{s.seq, s.n}, s} end)

  @doc "兼容别名，指向 `contact_solids/1`。"
  def stationary_contact_solids(state_or_structures), do: contact_solids(state_or_structures)

  @doc "兼容别名，指向 `contact_solids_map/1`。"
  def stationary_contact_solids_map(state_or_structures), do: contact_solids_map(state_or_structures)

  defp build_solid_collider(seq, n, %Structure{hinge: nil}, %{rest: {cx, cy, cz}, half: {hx, hy, hz}}) do
    %SolidCollider{
      seq: seq,
      n: n,
      center_m: {cx / 1, cy / 1, cz / 1},
      half_m: {hx / 1, hy / 1, hz / 1},
      motion_kind: :static
    }
  end

  defp build_solid_collider(
         seq,
         n,
         %Structure{hinge: %{motion_kind: :slider} = h},
         %{half: {hx, hy, hz}}
       ) do
    {px, py, pz} = h.pivot_m
    {ax, ay, az} = h.axis_vec
    offset0_m = h.angle0_cdeg / 1000.0
    dt_us = max(0, h.t1_us - h.t0_us)

    vel_scalar =
      if dt_us > 0 do
        raw = (h.target_cdeg - h.angle0_cdeg) / 1000.0 / (dt_us / 1_000_000.0)
        raw |> max(-60.0) |> min(60.0)
      else
        0.0
      end

    %SolidCollider{
      seq: seq,
      n: n,
      center_m: {(px + ax * offset0_m) / 1, (py + ay * offset0_m) / 1, (pz + az * offset0_m) / 1},
      half_m: {hx / 1, hy / 1, hz / 1},
      motion_kind: :linear,
      vel_mps: {ax * vel_scalar, ay * vel_scalar, az * vel_scalar},
      t0_us: h.t0_us,
      t1_us: h.t1_us
    }
  end

  defp build_solid_collider(
         seq,
         n,
         %Structure{hinge: %{motion_kind: :revolute} = h},
         %{half: {hx, hy, hz}}
       ) do
    {px, py, pz} = h.pivot_m
    {rx, ry, rz} = h.arm_m
    {ax, ay, az} = h.axis_vec
    cdeg_to_rad = :math.pi() / 18_000.0
    angle0_rad = h.angle0_cdeg * cdeg_to_rad
    dt_us = max(0, h.t1_us - h.t0_us)

    omega_rad_s =
      if dt_us > 0 do
        raw = (h.target_cdeg - h.angle0_cdeg) * cdeg_to_rad / (dt_us / 1_000_000.0)
        raw |> max(-20.0) |> min(20.0)
      else
        0.0
      end

    %SolidCollider{
      seq: seq,
      n: n,
      center_m: {px / 1, py / 1, pz / 1},
      half_m: {hx / 1, hy / 1, hz / 1},
      motion_kind: :revolute,
      arm_m: {rx / 1, ry / 1, rz / 1},
      axis: {ax / 1, ay / 1, az / 1},
      angle0_rad: angle0_rad,
      omega_rad_s: omega_rad_s,
      t0_us: h.t0_us,
      t1_us: h.t1_us
    }
  end

  defp zero_velocity?({vx, vy, vz}), do: vx == 0 and vy == 0 and vz == 0
  defp zero_velocity?(_), do: false

  @doc """
  动量切片 3c（C4）：累计角色 `cid` 上报的单向结构接触载荷到本拍待结算表 `thermal.pending_contact_loads`；
  仅对当前运行中结构累计（不持久化），返回 `{state, any_matched?}`。
  """
  def record_contact_load(%{thermal: nil} = state, _cid, _loads), do: {state, false}

  def record_contact_load(state, cid, loads) when is_map(loads) do
    structures = all(state)

    {pending, matched?} =
      Enum.reduce(loads, {Map.get(state.thermal, :pending_contact_loads, %{}), false}, fn
        {sid, load}, {acc, hit?} when is_map(load) ->
          if Map.has_key?(structures, sid) do
            by_cid =
              acc
              |> Map.get(sid, %{})
              |> Map.update(cid, normalize_contact_load(load), fn prev ->
                %{
                  impulse_ns: prev.impulse_ns + non_neg_float(Map.get(load, :impulse_ns, 0.0)),
                  support_ticks:
                    prev.support_ticks + non_neg_int(Map.get(load, :support_ticks, 0)),
                  max_approach_mps:
                    max(
                      prev.max_approach_mps,
                      non_neg_float(Map.get(load, :max_approach_mps, 0.0))
                    ),
                  hit_count: prev.hit_count + non_neg_int(Map.get(load, :hit_count, 0)),
                  weight_n: max(prev.weight_n, non_neg_float(Map.get(load, :weight_n, 0.0))),
                  work_mj: prev.work_mj + non_neg_int(Map.get(load, :work_mj, 0))
                }
              end)

            {Map.put(acc, sid, by_cid), true}
          else
            {acc, hit?}
          end

        _, acc ->
          acc
      end)

    if matched?,
      do: {%{state | thermal: Map.put(state.thermal, :pending_contact_loads, pending)}, true},
      else: {state, false}
  end

  defp normalize_contact_load(load) do
    %{
      impulse_ns: non_neg_float(Map.get(load, :impulse_ns, 0.0)),
      support_ticks: non_neg_int(Map.get(load, :support_ticks, 0)),
      max_approach_mps: non_neg_float(Map.get(load, :max_approach_mps, 0.0)),
      hit_count: non_neg_int(Map.get(load, :hit_count, 0)),
      weight_n: non_neg_float(Map.get(load, :weight_n, 0.0)),
      work_mj: non_neg_int(Map.get(load, :work_mj, 0))
    }
  end

  defp non_neg_float(v) when is_number(v) and v > 0, do: v * 1.0
  defp non_neg_float(_), do: 0.0

  defp non_neg_int(v) when is_integer(v) and v > 0, do: v
  defp non_neg_int(_), do: 0

  # Q4-4 固定分箱（决策稿 §3.3）：装载、相干各 ⌊v·32⌋（v 取线上 u8 / 255）；温度 ⌊T / 25 K⌋；发光 0 单列，
  # 其余 ⌊ln(glow) / ln 1.1⌋；状态位与失效段直接比较。
  defp bins(wire) do
    {div(wire.load * 32, 255), div(wire.coherence * 32, 255), floor(wire.temperature_k / 25),
     if(wire.glow_w == 0, do: :dark, else: floor(:math.log(wire.glow_w) / :math.log(1.1))),
     Enum.sort(wire.status), wire.failed_segments}
  end

  # ---------------------------------------------------------------------------
  # 持久化（Q4-7）
  # ---------------------------------------------------------------------------

  @doc "写出前的 `thermal`：结构条目换成显式字段 map（`Log` 的事务元数据与分页全局行共用），并剔除临时载荷表。"
  def persisted_thermal(%{structures: structures} = thermal) do
    thermal
    |> Map.drop([:pending_contact_loads, :mech_dissipation_w])
    |> Map.put(:structures, Map.new(structures, fn {id, e} -> {id, to_record(e)} end))
  end

  def persisted_thermal(%{} = thermal),
    do: Map.drop(thermal, [:pending_contact_loads, :mech_dissipation_w])

  def persisted_thermal(thermal), do: thermal

  defp to_record(%{structure: s} = entry), do: %{entry | structure: Structure.to_record(s)}

  @doc """
  World 恢复后一次校验持久化的结构记录并换成运行值（持久化加载是信任边界，AGENTS §2.2-6）。记录损坏、物理体或动态字段
  不合法、或 `last_tick ≠ commit_tick` 时抛出带原因的错误：恢复出一个与提交拍号不一致的结构就不能“从下一拍继续”。
  已冻结人物命中交付的结构（条目带 `delivery`）不再步进，拍号停在冻结时，不按这条核对。

  待生效的终止释放队列 `structure_releases`（决策稿 §11.3 #6）同在这里校验一次：可选键，出现时必须是非空列表且有运行中
  结构（没有收件人的队列在释放时就已删除），每条事件形状合法、`seq` 早于恢复时的事务序号（事件随它自己的终止事务或其后的
  事务落盘）。不合法时抛出 `voxel_structure_restore_failed releases reason=…`。
  """
  def restore(%{thermal: %{structures: records} = thermal, magic: magic} = state) do
    commit_tick = Map.get(thermal, :commit_tick, 0)

    structures =
      Map.new(records, fn {id, record} ->
        case from_record(id, record, magic, commit_tick) do
          {:ok, entry} ->
            {id, entry}

          {:error, reason} ->
            raise "voxel_structure_restore_failed id=#{inspect(id)} reason=#{inspect(reason)}"
        end
      end)

    case releases?(Map.get(thermal, :structure_releases), structures, state.seq) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "voxel_structure_restore_failed releases reason=#{inspect(reason)}"
    end

    Logger.info(
      "voxel_structure_restored structures=#{map_size(structures)} commit_tick=#{commit_tick} " <>
        "releases=#{length(Map.get(thermal, :structure_releases, []))}"
    )

    %{state | thermal: %{thermal | structures: structures}}
  end

  def restore(%{thermal: %{structure_releases: _}}),
    do: raise("voxel_structure_restore_failed releases reason=:no_structures")

  def restore(state), do: state

  defp releases?(nil, _structures, _seq), do: :ok
  defp releases?([_ | _], structures, _seq) when structures == %{}, do: {:error, :no_structures}

  defp releases?([_ | _] = releases, _structures, seq),
    do: if(Enum.all?(releases, &release?(&1, seq)), do: :ok, else: {:error, :event})

  defp releases?(_, _structures, _seq), do: {:error, :shape}

  defp release?(
         %{id: {s, n}, position: p, energy_mj: e, caster: c, scope: scope, seq: at} = r,
         seq
       )
       when map_size(r) == 6,
       do:
         is_integer(s) and is_integer(n) and vector?(p) and is_integer(e) and e >= 0 and
           is_integer(c) and scope?(scope) and
           is_integer(at) and at < seq

  defp release?(_, _seq), do: false

  # 条目的可选键：冻结交付（切片 5）、触发推迟队列与连续平静拍数（切片 7）、〈遇〉结构已出现过首次导热边（决策稿 §11.3
  # #16；只在为 true 时出现，冷重启后不再把仍在的边当作首次）。
  @optional_keys [:delivery, :deferred, :calm, :conducted]

  defp from_record(id, %{structure: s, body: body, wire: wire} = record, magic, commit_tick) do
    delivery = Map.get(record, :delivery)

    with true <-
           Map.keys(record) -- [:structure, :body, :wire | @optional_keys] == [] or
             {:error, :record},
         {:ok, %Structure{id: ^id} = s} <- Structure.from_record(s, magic),
         true <- s.last_tick == commit_tick or delivery != nil or {:error, :tick_or_id},
         true <- body?(body) or {:error, :body},
         true <- body_rate?(body, s.rate_mods) or {:error, :body_rate},
         true <- wire?(wire) or {:error, :wire},
         true <- delivery == nil or delivery?(delivery) or {:error, :delivery},
         true <- deferred?(Map.get(record, :deferred, []), s, commit_tick) or {:error, :deferred},
         true <- Map.get(record, :calm, 0) in 0..MagicAdmission.sleep_after() or {:error, :calm},
         true <- Map.get(record, :conducted, true) == true or {:error, :conducted} do
      {:ok, Map.put(record, :structure, s)}
    else
      {:ok, %Structure{}} -> {:error, :tick_or_id}
      {:error, _} = error -> error
    end
  end

  defp from_record(_id, _record, _magic, _tick), do: {:error, :record}

  @body_keys ~w(caster controller combat_scope shape half size1_m size2_mm size3_mm mass_g massless ends_on_contact coupling anchor_type
               origin velocity t0_us flight_s rest contact flight)a

  defp body?(%{shape: shape, half: {a, b, c}, flight_s: flight, caster: caster, anchor_type: anchor} = body) do
    keys = if anchor == @body_anchor, do: [:target_life_generation | @body_keys], else: @body_keys

    Enum.sort(Map.keys(body)) == Enum.sort(keys) and shape in 0..2 and
      Enum.all?([a, b, c], &(is_number(&1) and &1 > 0)) and
      is_number(flight) and flight >= 0 and is_integer(caster) and
      body.controller in MagicAdmission.controllers() and
      Enum.all?([body.origin, body.rest, body.velocity], &vector?/1) and
      (body.contact == nil or
         match?(%{target: %{granularity: _}, key: _, cell: {_, _, _}}, body.contact)) and
      flight?(body.flight) and scope?(body.combat_scope)
  end

  defp body?(_), do: false

  defp body_rate?(
         %{anchor_type: @body_anchor, target_life_generation: life, flight: nil, contact: nil},
         %{bio_metabolism: bp} = mods
       ),
    do: is_integer(life) and life >= 0 and is_integer(bp) and bp > 10_000 and map_size(mods) == 1

  defp body_rate?(%{anchor_type: anchor}, mods),
    do: anchor in [0, 1] and not Map.has_key?(mods, :bio_metabolism)

  defp scope?(nil), do: true
  defp scope?({low, high}), do: vector?(low) and vector?(high)
  defp scope?(_), do: false

  defp flight?(nil), do: true

  defp flight?(%{age_s: age, source: source} = f) when map_size(f) == 2,
    do: is_number(age) and age >= 0 and (source == nil or is_map(source))

  defp flight?(_), do: false

  defp delivery?(
         %{
           key: {_, _, _},
           actor: %{},
           target: %{id: _, life_generation: _},
           q_mj: q,
           tick: tick,
           live: live
         } = d
       )
       when map_size(d) in [8, 11],
       do:
         is_integer(q) and q >= 0 and is_integer(tick) and live in [2, 6] and vector?(d.position) and
           is_integer(d.sampled_us)

  defp delivery?(_), do: false

  defp deferred?(queue, s, commit_tick) when is_list(queue) do
    Enum.all?(queue, fn
      %{since: since, rule: rule, outcome: outcome, contact: contact} = item
      when map_size(item) == 4 ->
        is_integer(since) and since <= commit_tick and is_integer(rule) and
          rule in 0..(length(s.rules) - 1)//1 and
          outcome in [:met, :unmet, :undecidable] and is_boolean(contact)

      _ ->
        false
    end) and length(Enum.uniq_by(queue, & &1.rule)) == length(queue)
  end

  defp deferred?(_, _, _), do: false

  defp vector?({x, y, z}), do: is_number(x) and is_number(y) and is_number(z)
  defp vector?(_), do: false

  defp wire?(
         %{load: l, coherence: c, status: status, failed_segments: f, temperature_k: t, glow_w: g} =
           w
       )
       when map_size(w) == 6,
       do:
         l in 0..255 and c in 0..255 and is_list(status) and f in 0..255 and is_number(t) and
           is_number(g)

  defp wire?(_), do: false

  # ---------------------------------------------------------------------------
  # 热内核外部节点（`World.Thermal` 每次内核调用前取）
  # ---------------------------------------------------------------------------

  @doc """
  本次热提交作为内核外部节点的结构（按 id 升序）：带〈热〉（C_th 非空）且已落地。飞行中的结构不进热内核
  （设计 §5.3 C1-15 跳过第 0、2、11 步），已冻结人物命中交付的结构也不进（冻结期间不换热，沿 v1 合同）。
  休眠中的结构不进（设计 §5.3.2、切片 7），除非此刻被唤醒（`woken?/3`），每次组装都复核，被唤醒的结构在本次调用就
  重新参与换热：

  - 任一接触节点与端口温差已 ≥ 5 K（`MagicAdmission.wakes?/3`）；
  - 接触开始（决策稿 §11.3 #16，用户 2026-11-26 裁定 ①）：只对还在等首次导热边的〈遇〉结构（`awaiting_contact?/1`），
    此刻有世界接触候选（休眠判定用的接触节点格，`contact_temperatures/2`），或有人物报告碰到它（`Thermal.body_contacts/2`
    经 `touchable/1` 记下的接触）。依据：Box2D v2.4.1 `src/dynamics/b2_contact.cpp` 的 `b2Contact::Update`，非传感器接触
    `touching != wasTouching` 时 `SetAwake(true)` 两端（接触由无到有即唤醒休眠的刚体）。其余结构的休眠规则不变。
  """
  def heat_nodes(state) do
    all(state)
    |> Enum.filter(fn {id, e} ->
      thermal_node?(e) and (not MagicAdmission.asleep?(e) or woken?(state, id, e))
    end)
    |> Enum.sort()
  end

  @doc """
  人物可触碰的结构（`World.Thermal.body_contacts/2` 每次身体报告时取用，按 id 升序）：热内核节点，加上仍在等首次导热边的
  休眠〈遇〉结构——人物碰到它就是接触开始，下一次组装内核节点时 `heat_nodes/1` 据这条接触唤醒它（决策稿 §11.3 #16）。
  """
  def touchable(state) do
    all(state)
    |> Enum.filter(fn {id, e} ->
      thermal_node?(e) and
        (not MagicAdmission.asleep?(e) or awaiting_contact?(e) or woken?(state, id, e))
    end)
    |> Enum.sort()
  end

  # 能作为热内核外部节点的结构：带〈热〉（C_th 非空）、热端口开启、已落地、不在冻结交付中。
  defp thermal_node?(%{structure: s, body: body} = e),
    do:
      s.c_th_j_per_k != nil and s.thermal_enabled and body.flight == nil and
        not Map.has_key?(e, :delivery)

  defp woken?(state, id, %{structure: s, body: body} = e) do
    temperatures = contact_temperatures(state, body)

    MagicAdmission.wakes?(elem(port(s, 0.0, state.magic), 0), temperatures, state.magic) or
      (awaiting_contact?(e) and (temperatures != [] or touched_by_body?(state, id)))
  end

  # 还在等首次导热边的结构：有读〈遇〉或 thermal.contact 的规则，且一生中还没出现过导热边（条目 `conducted`，随持久化）。
  defp awaiting_contact?(%{structure: s} = e),
    do:
      not Map.get(e, :conducted, false) and
        Enum.any?(s.rules, fn rule ->
          Enum.any?(rule.readings, fn
            %{kind: :contact} -> true
            %{kind: :signal, signal: "thermal.contact"} -> true
            _ -> false
          end)
        end)

  @doc """
  通用速率耦合倍率表（目录 v6）：汇总所有运行中、带 `rate_mods` 的结构在共处体素格上的等效倍率
  `%{cell => %{combustion_chem: k_eff, thermal_transport: k_eff}}`。
  每个结构取 `Semblance.span(body)` 经 `Access.writable?` / `Protection` 权限过滤并按目录 `rate_modulation.max_cells` 截断，
  等效倍率随相干度平滑回落：`k_eff = 1.0 + (k_cmd - 1.0) * clamp(coherence, 0.0, 1.0)` 并钳制到 `[k_min, k_max]`。
  """
  def rate_modifiers(%{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state) do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0

    all(state)
    |> Enum.sort()
    |> Enum.reduce(%{}, fn {_id, entry}, acc ->
      %{structure: s, body: body} = entry

      if s.status == :running and body.anchor_type != @body_anchor and s.rate_mods != %{} and
           not Map.has_key?(entry, :delivery) do
        coh = Structure.coherence_value(s, catalog) |> max(0.0) |> min(1.0)
        cells = rate_cells(state, body, rm.max_cells)

        Enum.reduce(s.rate_mods, acc, fn {block, k_bp}, acc ->
          k_eff = rate_multiplier(k_bp, coh, k_min, k_max)

          if abs(k_eff - 1.0) < 1.0e-9 do
            acc
          else
            Enum.reduce(cells, acc, fn cell, acc ->
              Map.update(acc, cell, %{block => k_eff}, fn blocks ->
                Map.update(blocks, block, k_eff, fn prev ->
                  (prev * k_eff) |> max(k_min) |> min(k_max)
                end)
              end)
            end)
          end
        end)
      else
        acc
      end
    end)
  end

  def rate_modifiers(_state), do: %{}

  # 同一身体、同一热拍只接收一个倍率。倍率读取刚提交的造物，不另存效果副本。
  @doc "提交后，向在场角色送出本热拍内有效的最大促愈倍率及其绑定生命。"
  def publish_body_repair(%{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state) do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0
    dt_s = Structure.tick_ms() / 1000.0

    rates =
      all(state)
      |> Enum.reduce(%{}, fn
        {_id,
         %{
           body: %{anchor_type: @body_anchor, caster: cid, target_life_generation: life},
           structure: %Structure{status: :running, rate_mods: %{bio_metabolism: bp}} = structure
         } = entry},
        acc
        when not is_map_key(entry, :delivery) ->
          case state.magic_presence do
            %{^cid => %{pid: pid}} ->
              coh = Structure.coherence_value(structure, catalog) |> max(0.0) |> min(1.0)
              k = rate_multiplier(bp, coh, k_min, k_max)
              Map.update(acc, {cid, life, pid}, k, &max(&1, k))

            _ ->
              acc
          end

        _, acc ->
          acc
      end)

    Enum.each(rates, fn {{cid, life, pid}, effective_k} ->
      if effective_k > 1.0 do
        send(pid, {:body_repair, self(), life, effective_k, dt_s})

        Logger.info(
          "voxel_body_repair seq=#{state.seq} tick=#{commit_tick(state)} cid=#{cid} " <>
            "life_generation=#{life} effective_k=#{effective_k} dt_s=#{dt_s}"
        )
      end
    end)

    state
  end

  def publish_body_repair(state), do: state

  defp rate_multiplier(k_bp, coherence, k_min, k_max),
    do: (1.0 + (k_bp / 10_000.0 - 1.0) * coherence) |> max(k_min) |> min(k_max)

  defp rate_cells(state, body, max_cells) do
    Semblance.span(body)
    |> Enum.sort()
    |> Enum.filter(&Access.writable?({:character, body.caster}, state.protection, [&1]))
    |> Enum.take(max_cells)
  end

  # 最近一次身体报告记下了与该结构的触碰（`Thermal.body_contacts/2` 的 `{:structure, id, G}`，留到下一次热提交使用）。
  defp touched_by_body?(state, id),
    do:
      Enum.any?(state.bodies, fn {_, b} ->
        Enum.any?(b.contacts, &match?({:structure, ^id, _}, &1))
      end)

  # 休眠判定用的接触节点温度：物理体候选宏格里与其包围盒接触、且是未细分热节点的实占用格（与热内核接触边同一候选集；
  # 细分格不计，近似）。温度取属性记录（提交末已写回原生热域）。
  defp contact_temperatures(state, body) do
    for {x, y, z} <- Semblance.span(body),
        Semblance.contact(body, {{x * 1.0, y * 1.0, z * 1.0}, {x + 1.0, y + 1.0, z + 1.0}}) != nil,
        {target, _} = target_at({x * 8 + 4, y * 8 + 4, z * 8 + 4}, state),
        match?(%{granularity: 0}, target) and heat_node?(state, target),
        do: temperature(state, target)
  end

  @doc """
  结构节点在本次内核调用时的端口温度 T_port = T_ref + (E_th + 本拍已累计净热) / C_th（决策稿 §4.1）与限流参数
  `{Φ_cap, t_lo, t_hi}`（设计 §5.3.1：t_lo = T_ref（P1 只有热端口），t_hi = min(T_ref + (E_cap − E_op)/C_th, T_chk)）。
  """
  def port(%Structure{} = s, heat_j, %Catalog{runtime: rt}) do
    temperature = s.t_ref_k + (s.e_th_mj / 1000 + heat_j) / s.c_th_j_per_k

    t_hi =
      min(
        s.t_ref_k + (s.e_cap_mj - s.e_op_mj) / 1000 / s.c_th_j_per_k,
        rt.thermal_check_temperature_k * 1.0
      )

    {temperature, {s.phi_cap_w * 1.0, s.t_ref_k * 1.0, t_hi * 1.0}}
  end

  # ---------------------------------------------------------------------------
  # 每拍步进（热提交末，`World.Thermal.settle_run/2` 调用）
  # ---------------------------------------------------------------------------

  @doc """
  热提交拍 `tick`（= `commit_tick + 1`）的结构步进：拍首取齐干预场与上一热拍以来的终止释放剂量（取走待生效队列，决策稿
  §11.3 #6），按 id 升序对每个运行中结构取读数、调用 `Structure.step/4`，对触发的〈散〉调用 `respond/3`，执行沉积请求并
  记账；终止的结构移除、产出终止记录（live 2–6）并把释放事件追加进新的队列（下一热拍生效），其余按 Q4-4 分箱比较决定是否
  发状态增量。`heat` 是本拍内核给各结构节点的净热（J，`World.Thermal` 按调用累计）；`edges` 是本拍连上过导热边的结构
  及对端种类（`%{id => [:cell | :body]}`，同样按调用累计），用于〈遇〉的首次导热边（`step_one/9`）。

  返回 `{state, extra}`，`extra` 是随本次热事务下发的
  `%{structures: 删除或终止记录, structure_states: 完整记录, bursts: 本拍终止的能量爆发}`（没有变化的键省略）。调用方负责把 `thermal.commit_tick` 置为 `tick`。
  """
  def tick(state, tick, heat, edges) do
    structures = all(state)

    if structures == %{} do
      {state, %{}}
    else
      started = System.monotonic_time(:microsecond)
      now_us = MmoContracts.ServerTime.server_us(state.server_clock)
      catalog = state.magic

      # 已冻结人物命中交付的结构不步进（不出账、不计时、不触发），等目标接纳结果在投射物提交点终止（沿 v1 合同）；
      # 它们也不是干预场的目标（设计 §7.3 末条“冻结期不可驱散”）。
      ordered =
        structures |> Enum.reject(fn {_, e} -> Map.has_key?(e, :delivery) end) |> Enum.sort()

      neighbors = neighbor_index(ordered, catalog, now_us)

      # 第 0′ 步（设计 §5.3、§7.3）：任何结构步进之前，用拍首状态为全部目标取齐干预场，并给前摇中的施法者累计扰乱量。
      emitters = emitters(ordered, neighbors, tick, catalog)
      fields = fields(emitters, ordered, neighbors, tick, catalog)
      state = windup_doses(state, emitters, tick, catalog)

      # 第 6 步的邻近终止释放剂量（设计 §5.5；决策稿 §11.3 #6）：上一热拍以来的全部释放按拍首位置取齐、用完清空；
      # 本拍的终止追加进新的队列，下一热拍生效。
      {releases, state} = take_releases(state)
      doses = release_doses(releases, ordered, neighbors, tick, catalog)

      # 动量切片 3c（C4）：拍首取走本拍累计的角色单向接触载荷并清空待结算表。
      {contact_loads, state} = take_contact_loads(state)

      # 触发预算（设计 §5.4，规则在 `MagicAdmission`）：拍首先按（首次推迟拍号, id）为推迟队列预占，余下的给本拍新触发。
      queued =
        for {id, e} <- ordered, item <- Map.get(e, :deferred, []), do: {id, e.body.caster, item}

      {claimed, budget} =
        MagicAdmission.claim_deferred(queued, MagicAdmission.trigger_budget(catalog))

      acc = %{
        state: state,
        ended: 0,
        records: %{},
        states: %{},
        bursts: %{},
        step_us: [],
        rounding: 0.0,
        budget: budget,
        claimed: claimed,
        fired: 0,
        sleep: %{asleep: 0, woke: 0, slept: 0}
      }

      acc =
        Enum.reduce(ordered, acc, fn {id, entry}, acc ->
          step_started = System.monotonic_time(:microsecond)

          imposed = %{
            fields: Map.get(fields, id, []),
            release_doses: Map.get(doses, id, []),
            contact_loads: Map.get(contact_loads, id, %{})
          }

          acc =
            step_one(
              acc,
              id,
              entry,
              tick,
              Map.get(heat, id, 0.0),
              Map.get(edges, id),
              neighbors,
              imposed,
              catalog,
              now_us
            )

          %{acc | step_us: [System.monotonic_time(:microsecond) - step_started | acc.step_us]}
        end)

      state =
        %{acc.state | thermal: Map.delete(acc.state.thermal, :mech_dissipation_w)}

      ended = acc.ended
      log_triggers(state, tick, acc)
      log_sleep(tick, acc.sleep)

      Logger.info(
        "voxel_structure_tick tick=#{tick} structures=#{map_size(structures)} awake_nodes=#{map_size(heat)} " <>
          "step_us_total=#{Enum.sum(acc.step_us)} step_us_max=#{Enum.max(acc.step_us, fn -> 0 end)} ended=#{ended} " <>
          "deltas=#{map_size(acc.states)} rounding_mj=#{acc.rounding} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
      )

      extra =
        [structures: acc.records, structure_states: acc.states, bursts: acc.bursts]
        |> Enum.reject(fn {_, m} -> m == %{} end)
        |> Map.new()

      {state, extra}
    end
  end

  defp log_triggers(state, tick, acc) do
    since = for {_, e} <- all(state), item <- Map.get(e, :deferred, []), do: item.since

    if acc.fired > 0 or since != [],
      do:
        Logger.info(
          "voxel_structure_triggers tick=#{tick} fired=#{acc.fired} deferred=#{length(since)} " <>
            "oldest_deferred_tick=#{Enum.min(since, fn -> 0 end)} region_left=#{acc.budget.region}"
        )
  end

  defp log_sleep(_tick, %{asleep: 0, woke: 0, slept: 0}), do: :ok

  defp log_sleep(tick, sleep),
    do:
      Logger.info(
        "voxel_structure_sleep tick=#{tick} asleep=#{sleep.asleep} woke=#{sleep.woke} slept=#{sleep.slept}"
      )

  # `peers`：本拍该结构连上过的导热边对端种类（没有为 nil）。`imposed`：拍首为它取齐的外来扰乱——干预场 `fields` 与
  # 邻近终止释放剂量 `release_doses`（都只依赖拍首状态与上一拍以来的释放，与处理顺序无关）。
  defp step_one(acc, id, entry, tick, heat_j, peers, neighbors, imposed, catalog, now_us) do
    %{structure: s, body: body} = entry
    state = acc.state
    site = site(state, entry, tick, now_us)

    # 〈遇〉（设计 §5.4“热拍中本节点首次出现导热边”，决策稿 §11.3 #16）：一生只有一次，出生时就贴着的边在第 1 拍算首次
    # （用户 2026-11-26 裁定 ②）；投射物命中 / 落地是另一个求值点，之后的首次导热边照样再算一次（裁定 ③）。读数丢失时
    # 接触由 `Structure` 的读数待决保持到下一拍（R5），这里不重复给。
    first_edge = peers != nil and awaiting_contact?(entry)

    if first_edge,
      do:
        Logger.info(
          "voxel_structure_contact sid=#{inspect(id)} cid=#{body.caster} tick=#{tick} peers=#{peers |> Enum.sort() |> Enum.join(",")} " <>
            "woke=#{MagicAdmission.asleep?(entry)}"
        )

    # 动量切片 3c / 4b（C4 / C5）：汇总本热拍（0.5 s）内角色对本结构的单向接触载荷，求出 contact.pressure（N，lin16）、
    # 机械冲击载荷与平台抬升/推挡正机械功 work_mj（整数 mJ）；静立支撑不触发冲量破坏，高速撞击按 cpl.contact 承载扣段，
    # work_mj 从 e_op_mj 单向扣减并严格记入 structure_mech_work_mj。
    {pressure_n, mech_hit?, impact_load_mj, total_work_mj} =
      summarize_contact_loads(Map.get(imposed, :contact_loads, %{}), s)

    {s, state, early_end} =
      if impact_load_mj > 0 do
        {s_loaded, load_out} = Structure.apply_contact_load(s, impact_load_mj, catalog)
        {state, load_deposit} = execute(state, site, load_out.requests)
        state = account(state, [load_out.ledger], load_deposit)
        {s_loaded, state, if(s_loaded.status != :running, do: {load_out, load_deposit, "hit=character_load"})}
      else
        {s, state, nil}
      end

    {s, state, early_end} =
      if s.status == :running and total_work_mj > 0 do
        {s_worked, work_out} = Structure.apply_mech_work(s, total_work_mj, catalog)
        {state, work_deposit} = execute(state, site, work_out.requests)
        state = account(state, [work_out.ledger], work_deposit)
        {s_worked, state, if(s_worked.status != :running, do: {work_out, work_deposit, "cause=mech_work"})}
      else
        {s, state, early_end}
      end

    if s.status != :running do
      {:terminated, ending} = s.status
      {end_out, end_deposit, reason_tag} = early_end
      claimed = Map.get(acc.claimed, id, [])

      budget =
        Enum.reduce(claimed, acc.budget, fn _, b ->
          MagicAdmission.return_trigger(b, body.caster)
        end)

      released_mj =
        Enum.sum(for {:terminated, _, %{released_mj: mj}} <- end_out.events, do: mj)

      wire = Structure.refresh_wire(s, entry.wire, catalog)
      state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}
      {state, bursts} = release(state, id, site.position, released_mj, body, wire.temperature_k)
      {body, _flight} = settle_flight(body)
      log_end(state, id, body, ending, tick, released_mj, end_deposit, site, reason_tag)

      %{
        acc
        | state: state,
          budget: budget,
          records:
            Map.put(
              acc.records,
              id,
              record(body, with_flight(wire, false), Codec.structure_end_live(ending))
            ),
          bursts: Map.merge(acc.bursts, bursts),
          ended: acc.ended + 1
      }
    else
      rate_env = rate_disturbance_env(state, s, body, catalog)

      inputs = %{
        net_heat_j: heat_j,
        feed_w: 0,
        temperature_k: site.temperature_k,
        cell_heat_capacity_j_per_k: site.cell_c,
        embedded: site.embedded,
        neighbors: neighbors_of(neighbors, id, site.position, catalog),
        fields: imposed.fields,
        release_doses: imposed.release_doses,
        contact: first_edge,
        contact_hit: first_edge or mech_hit?,
        contact_pressure: pressure_n,
        rate_env: rate_env,
        now_us: now_us
      }

      {stepped, out} = Structure.step(s, inputs, tick, catalog)

      # 第 12 步之后（设计 §5.4、魔法 v3）：先执行本结构已预占预算的推迟项（按首次推迟拍号），再按优先级为本拍新触发取预算；
      # 取不到的推迟（同一规则至多一项）。非终止响应（resp.adjust）执行后继续推进其余触发；遇到终止响应（resp.release）即终止。
      claimed = Map.get(acc.claimed, id, [])
      queue = Map.get(entry, :deferred, []) -- claimed

      {final, responses_out, contact?, budget, queue, fired} =
        if stepped.status == :running do
          candidates = Enum.map(claimed, &{:paid, &1}) ++ Enum.map(out.triggered, &{:new, &1})
          run_triggers(stepped, candidates, acc.budget, queue, body.caster, tick, catalog, now_us, 0, [])
        else
          # 本拍先行终止（衰竭等）：预占的预算退回给其后的结构，推迟队列随结构消失。
          {stepped, [], false,
           Enum.reduce(claimed, acc.budget, fn _, b ->
             MagicAdmission.return_trigger(b, body.caster)
           end), [], 0}
        end

      acc = %{acc | budget: budget, fired: acc.fired + fired}

      requests = out.requests ++ Enum.flat_map(responses_out, & &1.requests)
      {state, deposit} = execute(state, site, requests)
      ledgers = [out.ledger | Enum.map(responses_out, & &1.ledger)]
      state = account(state, ledgers, deposit)
      rounding = out.ledger.heat_rounding_mj
      wire_source = if final.status == :running, do: final, else: stepped
      wire = with_flight(Structure.wire({wire_source, out}), body.flight != nil)

      case final.status do
        :running ->
          # 第 11 步热节点休眠（设计 §5.3.2、Q7-W2，规则在 `MagicAdmission`）：已落地的热结构拍末判平静，连续计数达到
          # `sleep_after/0` 即休眠（下一拍起不进热内核、线上 status 位 5）。飞行中与无〈热〉的结构不判，计数为 0。
          was_asleep = MagicAdmission.asleep?(entry)

          calm =
            if s.c_th_j_per_k != nil and body.flight == nil do
              port_k = elem(port(final, 0.0, catalog), 0)
              net_w = heat_j / (Structure.tick_ms() / 1000)

              calm? =
                MagicAdmission.calm?(port_k, contact_temperatures(state, body), net_w, catalog)

              MagicAdmission.next_calm(Map.get(entry, :calm, 0), calm?)
            else
              0
            end

          asleep = calm >= MagicAdmission.sleep_after()
          wire = with_sleep(wire, asleep)
          acc = %{acc | sleep: sleep_counts(acc.sleep, was_asleep, asleep)}
          changed = bins(wire) != bins(entry.wire)
          states = if changed, do: Map.put(acc.states, id, record(body, wire, 1)), else: acc.states

          # 可观测面（AGENTS §3）：随状态增量（分箱改变时，每结构每拍至多一行）记下装载、稳态线与 env，越线可直接对照 x*。
          if changed,
            do:
              Logger.info(
                "voxel_structure_state sid=#{inspect(id)} tick=#{tick} load=#{out.metrics.load} x_star=#{out.metrics.steady_load} " <>
                  "env=#{out.metrics.env} coherence=#{out.metrics.coherence} status=#{inspect(wire.status)} temperature_k=#{site.temperature_k}"
              )

          entry =
            %{entry | structure: final, wire: wire}
            |> optional(:deferred, queue, [])
            |> optional(:calm, calm, 0)
            |> optional(:conducted, Map.get(entry, :conducted, false) or first_edge, false)

          state = put_entry(state, id, entry)
          %{acc | state: state, states: states, rounding: acc.rounding + rounding}

        {:terminated, type} ->
          # 终止类型即线上事件（Codec 唯一定义编号）。在飞行中终止（衰竭、〈满〉〈时〉触发的〈散〉等）的结构就地释放：
          # 终态快照的落点与飞行终点取飞行驱动已推进到的位置（释放落不进格，全部计入辐射账，见 `site/3`）。
          ending = if contact?, do: :contact, else: type
          live = Codec.structure_end_live(ending)

          released_mj =
            Enum.sum(
              for {:terminated, _, %{released_mj: mj}} <-
                    out.events ++ Enum.flat_map(responses_out, & &1.events),
                  do: mj
            )

          state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}

          {state, bursts} =
            release(state, id, site.position, released_mj, body, wire.temperature_k)

          {body, flight} = settle_flight(body)
          cell_count = deposit |> Map.get(:cells, MapSet.new()) |> MapSet.size()

          Logger.info(
            "voxel_structure_end seq=#{state.seq + 1} sid=#{inspect(id)} cid=#{body.caster} live=#{live} type=#{ending} tick=#{tick} " <>
              "released_mj=#{released_mj} heat_mj=#{deposit.heat_mj} radiation_mj=#{deposit.radiation_mj} " <>
              "thermal_mj=#{deposit.thermal_mj} cell=#{inspect(site.deposit && Damage.macro(site.deposit))} protected=#{site.protected}" <>
              if(cell_count > 1, do: " cells=#{cell_count}", else: "") <>
              if(flight,
                do: " in_flight=true flight_s=#{body.flight_s} path_m=#{path_m(body)}",
                else: ""
              )
          )

          %{
            acc
            | state: state,
              records: Map.put(acc.records, id, record(body, with_flight(wire, false), live)),
              bursts: Map.merge(acc.bursts, bursts),
              ended: acc.ended + 1,
              rounding: acc.rounding + rounding
          }
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 飞行终点（切片 5，决策稿 §5.1；`World.Projectiles` 在投射物提交点调用）
  # ---------------------------------------------------------------------------

  @doc """
  飞行在墙钟飞行时长 `age_s`、中心 `point` 处碰到地形 `target`（canonical 求交的实占用目标）。投射物提交点上依次：

  1. 落地：飞行结束，接触格取命中的未细分宏格（释放、泄漏沉积与热接触都按它，执行时复核持有者）；
  2. 动能出口 `Structure.settle_kinetic/1`：动能在命中格沉积为热（设计 §5.3.3 R7③）；
  3. 〈遇〉：按 `last_tick + 1` 调 `Structure.evaluate_rules/4`（含读数丢失）。触发〈散〉即 `respond/3` 就地终止，读〈遇〉的
     规则记 live 2（终态快照的落点即命中点）；丢失时接触保持待决，结构作为静止结构留下，下一热拍重判（设计 §5.4 R5）。

  Q5-3（已定：实现决策，见决策稿 §11.3 #13）：从上一拍到命中这段不足一拍的维持费不补记，差额随释放入账（账目仍闭合）。
  返回 `{state, extra}`，`extra` 是这笔投射物提交事务随附下发的结构记录。
  """
  def land(state, id, age_s, point, target) do
    entry = Map.fetch!(all(state), id)
    body = %{entry.body | flight: nil, flight_s: age_s, rest: point, contact: contact(target)}
    v_p = Semblance.velocity(body.velocity, age_s, body.massless)
    has_contact_layer = Structure.contact_enabled?(entry.structure)

    {state, damage_rows, dead_targets, impact_burst} =
      if has_contact_layer and is_number(body.mass_g) and body.mass_g > 0 do
        impact_mj = Momentum.structure_contact_load_mj(body.mass_g, v_p)
        {state, rows, dead} = apply_voxel_mechanical_hit(state, body, target, impact_mj)
        now_us = MmoContracts.ServerTime.server_us(state.server_clock)
        rad = max(elem(body.half, 0) * 2.0, 0.5)
        burst = Bursts.mechanical_impact(id, point, rad, impact_mj, now_us, entry.wire.temperature_k)
        {state, rows, dead, burst}
      else
        {state, [], [], %{}}
      end

    {s, kinetic} = Structure.settle_kinetic(entry.structure)

    {s, triggered} =
      Structure.evaluate_rules(s, %{contact: true, contact_hit: true}, s.last_tick + 1, state.magic)

    {site, state} = site_at(state, body)
    {state, extra} = finish_contact(state, id, %{entry | body: body}, s, [kinetic], triggered, site, :terrain)
    extra = merge_bursts(extra, impact_burst)

    extra =
      if damage_rows != [] or dead_targets != [] do
        Map.put(extra, :_voxel_damage, %{rows: damage_rows, dead: dead_targets})
      else
        extra
      end

    {state, extra}
  end

  @doc """
  动量切片 3b（C3-B 结构 ↔ 结构）：飞行体 `id` 在 `age_s` / `point` 以法线 `normal` 撞击开启 `cpl.contact` 的结构 `target_id`。
  1. 按 3b-E1 计算来袭接触载荷 `load_mj`，交 `Structure.apply_contact_load/3` 结算护盾欠账与最弱处失效分段（0..4）；
     护盾超限即崩解（`live: 4`）并走 `release/6`，存活则立刻求值 `contact.hit` 规则并下发 `structure_states`；
  2. 结算来袭飞行体的动能与接触规则（终止或停在碰撞点）；
  3. 同事务广播机械撞击事件 `burst(source=2)` 供客户端驱动护盾挡弹/破盾粒子与冲击反馈。
  """
  def hit_structure(state, id, target_id, age_s, point, normal) do
    entry = Map.fetch!(all(state), id)
    shield_entry = Map.fetch!(all(state), target_id)
    body = %{entry.body | flight: nil, flight_s: age_s, rest: point, contact: nil}
    v_p = Semblance.velocity(body.velocity, age_s, body.massless)

    load_mj =
      Momentum.structure_contact_load_mj(body.mass_g, v_p,
        normal: normal,
        e_op_mj: entry.structure.e_op_mj
      )

    now_us = MmoContracts.ServerTime.server_us(state.server_clock)
    {shield_s, load_out} = Structure.apply_contact_load(shield_entry.structure, load_mj, state.magic)
    {shield_site, state} = site_at(state, shield_entry.body)
    {state, shield_extra, shield_collapsed, shield_failed} =
      settle_shield_hit(state, target_id, shield_entry, shield_s, load_out, shield_site)

    Logger.info(
      "voxel_structure_contact sid=#{inspect(id)} target_sid=#{inspect(target_id)} cid=#{body.caster} " <>
        "load_mj=#{load_mj} shield_failed=#{shield_failed} shield_collapsed=#{shield_collapsed} point=#{inspect(point)}"
    )

    {s, kinetic} = Structure.settle_kinetic(entry.structure)

    {s, triggered} =
      Structure.evaluate_rules(s, %{contact: true, contact_hit: true}, s.last_tick + 1, state.magic)

    {site, state} = site_at(state, body)
    {state, proj_extra} =
      finish_contact(state, id, %{entry | body: body}, s, [kinetic], triggered, site, :structure)

    impact_radius = max(elem(shield_entry.body.half, 0), elem(body.half, 0))
    impact_temp = max(entry.wire.temperature_k, shield_entry.wire.temperature_k)
    impact_burst = Bursts.mechanical_impact(id, point, impact_radius, load_mj, now_us, impact_temp)

    merged =
      proj_extra
      |> merge_extra(shield_extra)
      |> merge_bursts(impact_burst)

    {state, merged}
  end

  defp settle_shield_hit(state, target_id, shield_entry, shield_s, load_out, shield_site) do
    {state, deposit} = execute(state, shield_site, load_out.requests)
    state = account(state, [load_out.ledger], deposit)

    if shield_s.status != :running do
      {:terminated, ending} = shield_s.status
      released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- load_out.events, do: mj)
      wire = Structure.refresh_wire(shield_s, shield_entry.wire, state.magic)
      state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, target_id))}
      {state, bursts} = release(state, target_id, shield_entry.body.rest, released_mj, shield_entry.body, wire.temperature_k)
      log_end(state, target_id, shield_entry.body, ending, shield_s.last_tick + 1, released_mj, deposit, shield_site, "hit=shield_collapsed")
      extra = with_bursts(%{structures: %{target_id => record(shield_entry.body, wire, Codec.structure_end_live(ending))}}, bursts)
      {state, extra, true, shield_s.failed_segments}
    else
      now_us = MmoContracts.ServerTime.server_us(state.server_clock)

      {shield_s, triggered} =
        Structure.evaluate_rules(
          shield_s,
          %{contact: false, contact_hit: true, now_us: now_us},
          shield_s.last_tick + 1,
          state.magic
        )

      {final_s, resp_outs, ending} = apply_contact_triggers(shield_s, triggered, state.magic, now_us)
      {state, resp_deposit} = execute(state, shield_site, Enum.flat_map(resp_outs, & &1.requests))
      state = account(state, Enum.map(resp_outs, & &1.ledger), resp_deposit)
      wire = Structure.refresh_wire(final_s, shield_entry.wire, state.magic)

      if ending != nil do
        released_mj = Enum.sum(for o <- resp_outs, {:terminated, _, %{released_mj: mj}} <- o.events, do: mj)
        state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, target_id))}
        {state, bursts} = release(state, target_id, shield_entry.body.rest, released_mj, shield_entry.body, wire.temperature_k)
        log_end(state, target_id, shield_entry.body, ending, final_s.last_tick + 1, released_mj, resp_deposit, shield_site, "hit=shield_rule")
        extra = with_bursts(%{structures: %{target_id => record(shield_entry.body, wire, Codec.structure_end_live(ending))}}, bursts)
        {state, extra, true, final_s.failed_segments}
      else
        state = put_entry(state, target_id, %{shield_entry | structure: final_s, wire: wire})
        {state, %{structure_states: %{target_id => record(shield_entry.body, wire, 1)}}, false, final_s.failed_segments}
      end
    end
  end

  @doc """
  动量切片 3b（C3-C）：返回点 `point` 处所有运行中 `cpl.rate(mech_dissipation)` 结构的合成等效倍率 `{k_eff, [field_id]}`。
  """
  def viscous_rate_at(%{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state, point) do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0

    all(state)
    |> Enum.sort()
    |> Enum.reduce({1.0, []}, fn {fid, entry}, {k_acc, ids} ->
      %{structure: s, body: body} = entry

      case Map.get(s.rate_mods, :mech_dissipation) do
        k_bp when is_integer(k_bp) and s.status == :running and not is_map_key(entry, :delivery) ->
          if Semblance.contains_point?(point, body.rest, body.half) do
            coh = Structure.coherence_value(s, catalog) |> max(0.0) |> min(1.0)
            k_eff = rate_multiplier(k_bp, coh, k_min, k_max)
            {(k_acc * k_eff) |> max(k_min) |> min(k_max), [fid | ids]}
          else
            {k_acc, ids}
          end

        _ ->
          {k_acc, ids}
      end
    end)
  end

  def viscous_rate_at(_state, _point), do: {1.0, []}

  @doc """
  动量切片 3b（C3-C）：对位于黏滞减速场（`k_eff > 1.0`）中的带质量飞行结构施加一步指数阻尼，
  刷新弹道锚点并产出 `live: 1` 记录通知客户端实时减速；扣除的动能整数 mJ 沉积为共处格有限热源，
  同时登记耗散功率用于调速结构的扰乱反噬。返回 `{state, extra, damped?}`。
  """
  def apply_viscous_damping(state, id, age_s, dt_s, now_us) do
    entry = Map.fetch!(all(state), id)
    body = entry.body

    if body.massless or not is_number(body.mass_g) or body.mass_g <= 0 or dt_s <= 0.0 do
      {state, %{}, false}
    else
      pos = Semblance.position(body.origin, body.velocity, age_s, false)
      {k_eff, field_ids} = viscous_rate_at(state, pos)

      if k_eff <= 1.0 + 1.0e-6 do
        {state, %{}, false}
      else
        v_now = Semblance.velocity(body.velocity, age_s, false)
        damp = Momentum.viscous_damping(body.mass_g, v_now, entry.structure.kinetic_mj, k_eff: k_eff, dt_s: dt_s)
        {s, out} = Structure.dissipate_kinetic(entry.structure, damp.dissipated_mj)
        cell = {floor(elem(pos, 0)), floor(elem(pos, 1)), floor(elem(pos, 2))}
        deposit_target = %{micro: {elem(cell, 0) * 8, elem(cell, 1) * 8, elem(cell, 2) * 8}, granularity: 0}
        writable? = Access.writable?({:character, body.caster}, state.protection, [cell])
        site = if writable?, do: %{deposit: deposit_target, protected: false}, else: %{deposit: nil, protected: true}
        {state, deposit} = execute(state, site, out.requests)
        state = account(state, [out.ledger], deposit)

        # 把黏滞耗散功率记入调速结构的反噬功率表（每热拍消费后清空）。
        power_w = if damp.dissipated_mj > 0, do: damp.dissipated_mj / 1000.0 / dt_s, else: 0.0

        state =
          if power_w > 0.0 and field_ids != [] do
            share = power_w / length(field_ids)

            %{
              state
              | thermal:
                  Map.update(state.thermal, :mech_dissipation_w, Map.new(field_ids, &{&1, share}), fn map ->
                    Enum.reduce(field_ids, map, fn fid, acc -> Map.update(acc, fid, share, &(&1 + share)) end)
                  end)
            }
          else
            state
          end

        next_body = %{
          body
          | origin: pos,
            velocity: damp.velocity,
            t0_us: now_us,
            flight_s: 0.0,
            rest: pos,
            flight: %{body.flight | age_s: 0.0}
        }

        state = put_entry(state, id, %{entry | structure: s, body: next_body})

        Logger.info(
          "voxel_structure_viscous sid=#{inspect(id)} k_eff=#{Float.round(k_eff, 3)} " <>
            "v_before=#{Float.round(damp.speed_before, 2)} v_after=#{Float.round(damp.speed_after, 2)} " <>
            "dissipated_mj=#{damp.dissipated_mj}"
        )

        {state, %{structures: %{id => record(next_body, entry.wire, 1)}}, true}
      end
    end
  end

  @doc "返回所有当前开启 `cpl.contact` 且未冻结交付的运行中结构（排除 `exclude_id`），供 C3/C5 投射物求交（〈铰〉按当前时刻求值位姿与保守包围盒）。"
  def contact_targets(state, exclude_id) do
    now_us = MmoContracts.ServerTime.server_us(state.server_clock)

    for {id, %{structure: s, body: body} = entry} <- all(state),
        id != exclude_id,
        not Map.has_key?(entry, :delivery),
        Structure.contact_enabled?(s) do
      case s.hinge do
        nil ->
          {id, body}

        %{motion_kind: :slider} ->
          {id, %{body | rest: hinge_center(s, now_us)}}

        %{motion_kind: :revolute} = h ->
          theta = Structure.hinge_angle_cdeg(s, now_us) * :math.pi() / 18_000.0
          {id, %{body | rest: hinge_center(s, now_us), half: rotated_half(body.half, h.axis_vec, theta)}}
      end
    end
  end

  # C3-A 石弹砸体素机械扣血：仅对可写、非保护、非液体的实占用格按防御扣血；HP 归零标记销毁。
  defp apply_voxel_mechanical_hit(%{properties: nil} = state, _body, _target, _impact_mj),
    do: {state, [], []}

  defp apply_voxel_mechanical_hit(state, body, target, impact_mj) do
    macro = Damage.macro(target)

    cond do
      not Access.writable?({:character, body.caster}, state.protection, [macro]) ->
        {state, [], []}

      VoxelRegion.Phase.liquid?(target.material) ->
        {state, [], []}

      true ->
        material = Map.get(state.properties.materials, target.material)
        defense = if material, do: Map.get(material, "defense", 0.0), else: 0.0
        dmg = Momentum.voxel_mechanical_damage(impact_mj, defense)

        if dmg <= 0.0 do
          {state, [], []}
        else
          existing = VoxelRegion.World.Canonical.property_state(state, target)
          next_hp = max(0.0, existing.hp - dmg)
          row = %{existing | hp: next_hp, seq: state.seq + 1, request_id: 0}
          dead = if next_hp == 0.0, do: [row], else: []

          Logger.info(
            "voxel_structure_voxel_impact cid=#{body.caster} cell=#{inspect(macro)} material=#{target.material} " <>
              "impact_mj=#{impact_mj} dmg_hp=#{Float.round(dmg, 3)} hp_before=#{Float.round(existing.hp, 3)} hp_after=#{Float.round(next_hp, 3)}"
          )

          {state, [row], dead}
        end
    end
  end

  defp merge_extra(a, b) do
    Map.merge(a, b, fn
      :structures, m1, m2 -> Map.merge(m1, m2)
      :structure_states, m1, m2 -> Map.merge(m1, m2)
      :bursts, m1, m2 -> Map.merge(m1, m2)
      _k, _v1, v2 -> v2
    end)
  end

  defp merge_bursts(extra, bursts) when map_size(bursts) == 0, do: extra

  defp merge_bursts(extra, bursts),
    do: Map.update(extra, :bursts, bursts, &Map.merge(&1, bursts))

  @doc """
  人物命中（只对 `ends_on_contact` 结构采样，Q5-4）：飞行结束在命中时刻的弹道点，按 `last_tick + 1` 求值〈遇〉。

  - 触发〈散〉：冻结交付。条目记 `delivery`（不可变收据：目标身份与生命、进入组织的能量 `q_mj`、求值拍号、live），结构值
    停在求值后、不再步进，等目标 Player 接纳（Player 复核会话、生命与战斗范围，Harm 的第二个判定点）。本次提交只下发
    “停在命中点”的存在记录（live 1，不再飞行），终止记录在接纳结果的提交点下发（沿 v1 合同 `cast-phases-2026-10-05.md`）。
  - 读数丢失：接触保持待决，结构停在命中点（空气中，无接触格），动能与之后的释放落不进格，计入辐射账；下一热拍重判
    （手感项，8b 实跑请用户确认，见决策稿 §11.3 #28：丢失时也可以选择穿过人物继续飞，本实现取“命中即飞行终点”，与设计
    §5.1 飞行终点定义一致）。

  进入组织的部分按 Q5-2（用户以设计方身份答复）：E_op 的热半 + 热份额（至多把组织块加热到 T_port）+ 动能；E_op 的辐射半
  与热份额中超出部分只记灵炁辐射账。`target` 是采样后端给的命中上下文（含组织块温度 `tissue_k` 与热容 `tissue_c_j_per_k`）。
  """
  def hit_body(state, id, age_s, point, hit) do
    entry = Map.fetch!(all(state), id)
    body = %{entry.body | flight: nil, flight_s: age_s, rest: point, contact: nil}
    entry = %{entry | body: body, wire: with_flight(entry.wire, false)}
    tick = entry.structure.last_tick + 1

    {s, triggered} =
      Structure.evaluate_rules(entry.structure, %{contact: true}, tick, state.magic)

    case release_trigger(triggered) do
      {release, contact?} ->
        {requests, _ledgers, _events} = body_release(s, release, state.magic)
        {raw_q_mj, _radiation_mj} = tissue_split(requests, hit.target)
        # 动量切片 3（设计 §8.2）：有质量弹体命中时算唯一非弹性接触分账；转给目标动能的部分不再重复计为热。
        v_p = Semblance.velocity(body.velocity, age_s, body.massless)

        target_mass =
          case Map.get(hit.target, :profile) do
            %{mass_kg: m} when is_number(m) and m > 0 -> m * 1.0
            _ -> 74.4
          end
        {px, py, pz} = point
        {tx, ty, tz} = hit.target.position
        contact = Momentum.projectile_contact(body.mass_g, v_p, target_mass, hit.target.velocity, {tx - px, ty - py, tz - pz})
        target_dk_mj = max(0, min(s.kinetic_mj, round(contact.target_dk_j * 1000)))
        q_mj = max(0, raw_q_mj - target_dk_mj)
        {seq, n} = id

        delivery = %{
          key: {state.cv, seq, n},
          actor: hit.actor,
          target: Map.take(hit.target, [:id, :identity, :life_generation, :position, :velocity]),
          q_mj: q_mj,
          tick: tick,
          live: Codec.structure_end_live(release_end(contact?)),
          position: point,
          sampled_us: hit.sampled_us,
          impulse_ns: contact.impulse_ns,
          mech_loss_j: contact.mech_loss_j,
          target_dk_mj: target_dk_mj
        }

        Logger.info(
          "voxel_structure_flight sid=#{inspect(id)} cid=#{body.caster} phase=contact target=body t_s=#{age_s} path_m=#{path_m(body)} " <>
            "reading_lost=false target_id=#{delivery.target.id} target_life=#{delivery.target.life_generation} q_mj=#{q_mj} " <>
            "tissue_k=#{hit.target.tissue_k} sampled_us=#{hit.sampled_us}"
        )

        entry = entry |> Map.put(:structure, s) |> Map.put(:delivery, delivery)
        {put_entry(state, id, entry), %{structures: %{id => record(body, entry.wire, 1)}}}

      nil ->
        # 丢失：停在命中点、接触待决；动能落不进格（空气），计入辐射账。
        {s, kinetic} = Structure.settle_kinetic(s)
        {site, state} = site_at(state, body)
        finish_contact(state, id, entry, s, [kinetic], [], site, :body)
    end
  end

  # 地形落地、结构碰撞与人物命中（丢失）的共同收尾：按优先级依次执行非终止响应（如 resp.adjust），
  # 遇 resp.release 即终止并记账；产出终止记录或停住的存在记录。
  defp finish_contact(state, id, entry, s, outputs, triggered, site, hit) do
    # `ending` 是终止事件（未触发时为 nil，结构停住）；线上 live 与日志 type 都由它求出。
    {final, resp_outs, ending} = apply_contact_triggers(s, triggered, state.magic)
    outputs = outputs ++ resp_outs

    {state, deposit} = execute(state, site, Enum.flat_map(outputs, & &1.requests))
    state = account(state, Enum.map(outputs, & &1.ledger), deposit)
    body = entry.body
    wire = final |> Structure.refresh_wire(with_flight(entry.wire, false), state.magic)

    Logger.info(
      "voxel_structure_flight sid=#{inspect(id)} cid=#{body.caster} phase=#{if body.ends_on_contact, do: "contact", else: "landed"} " <>
        "target=#{hit} t_s=#{body.flight_s} path_m=#{path_m(body)} reading_lost=#{body.ends_on_contact and ending == nil} " <>
        "cell=#{inspect(site.deposit && Damage.macro(site.deposit))} kinetic_mj=#{Enum.sum(for o <- outputs, do: o.ledger.out.kinetic_mj)}"
    )

    if ending == nil do
      {put_entry(state, id, %{entry | structure: final, wire: wire}),
       %{structures: %{id => record(body, wire, 1)}}}
    else
      released_mj =
        Enum.sum(for o <- outputs, {:terminated, _, %{released_mj: mj}} <- o.events, do: mj)

      state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}
      {state, bursts} = release(state, id, body.rest, released_mj, body, wire.temperature_k)
      log_end(state, id, body, ending, s.last_tick + 1, released_mj, deposit, site, "hit=#{hit}")

      {state,
       with_bursts(%{structures: %{id => record(body, wire, Codec.structure_end_live(ending))}}, bursts)}
    end
  end

  @doc """
  已冻结人物命中交付的接纳结果（投射物提交点，`World.Projectiles`）：结构以冻结时的〈散〉终止，记录 live 2（或 6）。
  接纳（`{:ok, 收据}`）时进入组织的 `q_mj` 记 `structure_body_mj`（并沿 v1 记分项 `projectile_body_j` 与身体总流入
  `body_exchange_j`），其余计入辐射账；未接纳（旧生命、旧 owner、战斗范围外等）时全部散入空气（命中点无接触格，计入辐射账），
  分项记 `projectile_rejected_j`，不转给新生命。返回 `{state, extra, accepted?}`。
  """
  def deliver(state, id, result) do
    %{structure: s, body: body, delivery: delivery} = entry = Map.fetch!(all(state), id)
    accepted = match?({:ok, _}, result)
    {release, contact?} = fired_release(s, delivery.tick)
    {requests, ledgers, events} = body_release(s, release, state.magic)
    total = Enum.sum(for request <- requests, do: elem(request, 1))
    target_dk_mj = if accepted, do: Map.get(delivery, :target_dk_mj, 0), else: 0
    into_body = if accepted, do: delivery.q_mj + target_dk_mj, else: 0
    deposit = %{leak_mj: 0, heat_mj: 0, thermal_mj: 0, radiation_mj: max(0, total - into_body)}
    state = account(state, ledgers, deposit)

    thermal =
      state.thermal
      |> Map.update(:structure_body_mj, into_body, &(&1 + into_body))
      |> then(fn thermal ->
        if accepted do
          thermal
          |> Thermal.ledger(:projectile_body_j, delivery.q_mj / 1000)
          |> Thermal.ledger(:body_exchange_j, delivery.q_mj / 1000)
          |> Thermal.ledger(:projectile_kinetic_target_j, target_dk_mj / 1000)
        else
          Thermal.ledger(thermal, :projectile_rejected_j, (delivery.q_mj + Map.get(delivery, :target_dk_mj, 0)) / 1000)
        end
      end)

    state = %{state | thermal: Map.update!(thermal, :structures, &Map.delete(&1, id))}
    released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- events, do: mj)
    {state, bursts} =
      release(state, id, delivery.position, released_mj, body, entry.wire.temperature_k)

    site = %{deposit: nil, protected: false}

    # 日志的终止事件由冻结规则重放求出，与收据的 live 出自同一规则（`hit_body/5`），线上记录仍按收据。
    log_end(
      state,
      id,
      body,
      release_end(contact?),
      delivery.tick,
      released_mj,
      deposit,
      site,
      "hit=body accepted=#{accepted} body_mj=#{into_body} target_id=#{delivery.target.id} result=#{inspect(result)}"
    )

    {state, with_bursts(%{structures: %{id => record(body, entry.wire, delivery.live)}}, bursts),
     accepted}
  end

  @doc """
  飞行中的结构就地散解（live 3，`Structure.dissipate/2`）：飞行终点取已推进到的位置，释放落不进格，全部计入辐射账。
  两处调用（决策稿 §5.1、本片 §14）：冷重启恢复时仍在飞行（W5-5），以及飞行离开 World 能读出 canonical 的范围
  （`World.Projectiles` 的显式终止规则）。`reason` 进日志。返回 `{state, extra}`。
  """
  def dissipate(state, id, reason) do
    %{structure: s, body: body} = entry = Map.fetch!(all(state), id)
    {body, _} = settle_flight(body)
    {ended, out} = Structure.dissipate(s, state.magic)
    site = %{deposit: nil, protected: false}
    {state, deposit} = execute(state, site, out.requests)
    state = account(state, [out.ledger], deposit)
    state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}
    {:terminated, type} = ended.status
    live = Codec.structure_end_live(type)
    released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- out.events, do: mj)
    {state, bursts} = release(state, id, body.rest, released_mj, body, entry.wire.temperature_k)

    Logger.info(
      "voxel_structure_flight sid=#{inspect(id)} cid=#{body.caster} phase=#{reason} target=none t_s=#{body.flight_s} " <>
        "path_m=#{path_m(body)} rest=#{inspect(body.rest)}"
    )

    log_end(state, id, body, type, s.last_tick, released_mj, deposit, site, "reason=#{reason}")
    {state,
     with_bursts(%{structures: %{id => record(body, with_flight(entry.wire, false), live)}}, bursts)}
  end

  # 冻结的〈散〉在交付结果时重放：settle_kinetic 后 respond（与冻结时求 q 的同一组纯函数，结果逐位相同）。
  defp body_release(s, release, catalog) do
    {s, kinetic} = Structure.settle_kinetic(s)
    {_ended, out} = Structure.respond(s, release, catalog)
    {kinetic.requests ++ out.requests, [kinetic.ledger, out.ledger], out.events}
  end

  # 冻结时触发的规则（fired_tick = 求值拍号）里的〈散〉：持久化后重放用，不另存响应符号。
  defp fired_release(s, tick),
    do:
      release_trigger(
        for rule <- s.rules,
            rule.fired_tick == tick,
            do: %{
              responses: rule.responses,
              contact: Enum.any?(rule.readings, &(&1.kind == :contact))
            }
      )

  # Q5-2：请求 → {进入组织的 mJ, 计入辐射的 mJ}。有限热源（泄漏热半、E_op 热半、动能）整笔进组织；热份额至多把组织块
  # 加热到端口温度 C_tissue·(T_port − T_tissue)，余下计入辐射。组织块温度与热容取命中采样时的目标上下文。
  defp tissue_split(requests, target) do
    Enum.reduce(requests, {0, 0}, fn
      {:deposit_heat, mj, _cause}, {body, radiation} ->
        {body + mj, radiation}

      {:release_thermal, mj, port}, {body, radiation} ->
        cap = max(0, trunc(target.tissue_c_j_per_k * (port - target.tissue_k) * 1000))
        into = if mj > 0, do: min(mj, cap), else: 0
        {body + into, radiation + mj - into}
    end)
  end

  # 终止日志：`live` 与 `type` 出自同一个终止事件 `ending`（Codec `structure_end_live/1` 的名字，决策稿 §3.2、§4.2）。
  defp log_end(state, id, body, ending, tick, released_mj, deposit, site, extra) do
    cell_count = deposit |> Map.get(:cells, MapSet.new()) |> MapSet.size()

    Logger.info(
      "voxel_structure_end seq=#{state.seq + 1} sid=#{inspect(id)} cid=#{body.caster} live=#{Codec.structure_end_live(ending)} type=#{ending} tick=#{tick} " <>
        "released_mj=#{released_mj} heat_mj=#{deposit.heat_mj} radiation_mj=#{deposit.radiation_mj} " <>
        "thermal_mj=#{deposit.thermal_mj} cell=#{inspect(site.deposit && Damage.macro(site.deposit))} protected=#{site.protected}" <>
        if(cell_count > 1, do: " cells=#{cell_count}", else: "") <>
        " rest=#{inspect(body.rest)} flight_s=#{body.flight_s} " <> extra
    )
  end

  # 〈散〉触发的终止事件：读〈遇〉的规则为接触终止（live 2），其余为主动终止（live 6，决策稿 §3.2、Q4-W3）。
  defp release_end(true), do: :contact
  defp release_end(false), do: :released

  # 触发执行（设计 §5.4、魔法 v3）：`candidates` 为 `[{:paid | :new, 触发或推迟项}]`，已预占的在前。
  # 新触发向预算取一份，取不到就推迟（`%{since, rule, outcome, contact}`，同一规则在队列里至多一项）。
  # 非终止响应（resp.adjust）执行后继续推进其余触发；一旦某响应终止结构（resp.release），退回剩余已预占预算并结束。
  # 返回 {结构, [respond 输出], 是否接触触发, 预算, 推迟队列, 本结构执行的触发数}。
  defp run_triggers(s, [], budget, queue, _caster, _tick, _catalog, _now_us, fired, outs),
    do: {s, Enum.reverse(outs), false, budget, queue, fired}

  defp run_triggers(s, [{kind, item} | rest], budget, queue, caster, tick, catalog, now_us, fired, outs) do
    paid = if kind == :paid, do: {:ok, budget}, else: MagicAdmission.take_trigger(budget, caster)

    case paid do
      {:ok, budget} ->
        responses = Structure.trigger_responses(s, item.rule, item.outcome)

        {next_s, next_outs} =
          Enum.reduce_while(responses, {s, outs}, fn resp, {curr_s, acc_outs} ->
            {updated_s, resp_out} = Structure.respond(curr_s, resp, catalog, now_us)

            if updated_s.status == :running do
              {:cont, {updated_s, [resp_out | acc_outs]}}
            else
              {:halt, {updated_s, [resp_out | acc_outs]}}
            end
          end)

        if next_s.status != :running do
          budget =
            Enum.reduce(rest, budget, fn {k, _}, b ->
              if k == :paid, do: MagicAdmission.return_trigger(b, caster), else: b
            end)

          {next_s, Enum.reverse(next_outs), item.contact, budget, [], fired + 1}
        else
          run_triggers(next_s, rest, budget, queue, caster, tick, catalog, now_us, fired + 1, next_outs)
        end

      :exhausted ->
        queue =
          if Enum.any?(queue, &(&1.rule == item.rule)),
            do: queue,
            else:
              queue ++
                [%{since: tick, rule: item.rule, outcome: item.outcome, contact: item.contact}]

        run_triggers(s, rest, budget, queue, caster, tick, catalog, now_us, fired, outs)
    end
  end

  # 速率耦合扰乱反噬（目录 v6 R5）：共处可写体素内活跃燃烧功率 + 本拍黏滞减速耗散功率按 disturbance_per_kw 计入结构 env。
  defp rate_disturbance_env(_state, _s, %{anchor_type: @body_anchor}, _catalog), do: 0.0

  defp rate_disturbance_env(state, %Structure{id: id, rate_mods: mods}, body, %Catalog{
         rate_modulation: %{} = rm
       })
       when map_size(mods) > 0 do
    cells = MapSet.new(rate_cells(state, body, rm.max_cells))

    active_power_w =
      Enum.reduce(state.damage, 0.0, fn {_key, row}, sum ->
        if Map.get(row, :burning, false) and MapSet.member?(cells, Damage.macro(row)),
          do: sum + Map.get(row, :power_w, 0.0),
          else: sum
      end)

    mech_power_w =
      state.thermal
      |> Map.get(:mech_dissipation_w, %{})
      |> Map.get(id, 0.0)

    (active_power_w + mech_power_w) / 1000.0 * rm.disturbance_per_kw
  end

  defp rate_disturbance_env(_state, _s, _body, _catalog), do: 0.0

  # 接触事件即时触发执行（C3/C5）：按优先级依次执行各触发中的响应（如 contact.hit → resp.adjust），遇 resp.release 立即终止。
  defp apply_contact_triggers(s, triggered, catalog, now_us \\ nil) do
    Enum.reduce_while(triggered, {s, [], nil}, fn trigger, {curr_s, outs, _ending} ->
      {next_s, resp_outs} =
        Enum.reduce_while(trigger.responses, {curr_s, outs}, fn resp, {st, acc} ->
          {updated, out} = Structure.respond(st, resp, catalog, now_us)

          if updated.status == :running do
            {:cont, {updated, acc ++ [out]}}
          else
            {:halt, {updated, acc ++ [out]}}
          end
        end)

      if next_s.status != :running do
        {:halt, {next_s, resp_outs, release_end(trigger.contact)}}
      else
        {:cont, {next_s, resp_outs, nil}}
      end
    end)
  end

  # 投射物提交点（〈遇〉命中）：按优先级取第一个带〈散〉的触发。事件驱动、不计入每拍触发预算。
  defp release_trigger(triggered) do
    Enum.find_value(triggered, fn trigger ->
      case Enum.find(trigger.responses, &(&1.id == "resp.release")) do
        nil -> nil
        release -> {release, trigger.contact}
      end
    end)
  end

  defp with_sleep(wire, true), do: %{wire | status: Enum.uniq(wire.status ++ [:asleep])}
  defp with_sleep(wire, false), do: %{wire | status: wire.status -- [:asleep]}

  defp sleep_counts(c, was, now) do
    %{
      c
      | asleep: c.asleep + if(now, do: 1, else: 0),
        woke: c.woke + if(was and not now, do: 1, else: 0),
        slept: c.slept + if(now and not was, do: 1, else: 0)
    }
  end

  # 条目的可选键只在非缺省值时出现：无推迟、无平静计数的结构条目与切片 4–6 的形状相同。
  defp optional(entry, key, default, default), do: Map.delete(entry, key)
  defp optional(entry, key, value, _default), do: Map.put(entry, key, value)

  # 飞行在此刻结束（就地终止）：飞行终点取已推进到的飞行时长与位置；返回 {物理体, 是否原在飞行}。
  defp settle_flight(%{flight: %{age_s: age}} = body),
    do: {%{body | flight: nil, flight_s: age, rest: position(body), contact: nil}, true}

  defp settle_flight(body), do: {body, false}

  # 自出发点到落点的路程（m，可观测量）：有质量者按弦长累计，无质量者为直线距离。
  defp path_m(%{massless: true} = body), do: distance(body.origin, body.rest)

  defp path_m(body) do
    body
    |> Map.put(:age_s, 0.0)
    |> Semblance.flight_segments(body.flight_s)
    |> Enum.reduce(0.0, fn {_, _, a, b}, sum -> sum + distance(a, b) end)
  end

  defp put_entry(state, id, entry),
    do: %{state | thermal: Map.update!(state.thermal, :structures, &Map.put(&1, id, entry))}

  # 本拍读数的位置：落地后取落点（〈铰〉按当前时刻求值）；飞行中取飞行驱动已推进到的位置（墙钟飞行，设计 §5.8）。沉积格（接触格）只在落地后
  # 存在，并按执行时复核。
  defp site(state, entry, _tick, now_us), do: elem(site_at(state, entry, now_us), 0)

  defp site_at(state, %{body: body} = entry, now_us) do
    landed = body.flight == nil
    position = position(entry, now_us)
    site_at_pos(state, body, landed, position)
  end

  defp site_at(state, body) do
    landed = body.flight == nil
    position = position(body)
    site_at_pos(state, body, landed, position)
  end

  defp site_at_pos(state, body, landed, position) do
    cell = Semblance.macro(position)
    {own, state} = target_at(micro(position), state)

    {deposit, protected, state} =
      if landed, do: release_cell(state, body), else: {nil, false, state}

    temperature =
      cond do
        deposit -> temperature(state, deposit)
        own != nil and heat_node?(state, own) -> temperature(state, own)
        true -> ambient_at(state, cell)
      end

    cell_c = if deposit, do: heat_capacity(state, deposit), else: 0.0

    {%{
       position: position,
       deposit: deposit,
       protected: protected,
       temperature_k: temperature * 1.0,
       cell_c: cell_c * 1.0,
       embedded: own != nil,
       max_half: body.half |> Tuple.to_list() |> Enum.max(),
       caster: body.caster
     }, state}
  end

  defp micro({x, y, z}), do: {floor(x * 8), floor(y * 8), floor(z * 8)}

  @doc """
  释放格（设计 §5.5、§12.1 更正 3）：物理体的接触格仍是同一未细分热节点、且施法者此刻对它可写时返回该格目标；
  否则 `nil`。返回 `{目标 | nil, 是否因他人保护区被拒, state}`。
  """
  def release_cell(state, %{contact: %{target: %{granularity: 0} = target}, caster: caster}) do
    {current, state} = target_at(target.micro, state)

    cond do
      not (current != nil and same_target?(current, target) and heat_node?(state, current)) ->
        {nil, false, state}

      Access.writable?({:character, caster}, state.protection, [Damage.macro(current)]) ->
        {current, false, state}

      true ->
        {nil, true, state}
    end
  end

  def release_cell(state, _body), do: {nil, false, state}

  defp temperature(state, target),
    do:
      Map.get(
        property_state(state, target),
        :temperature_kelvin,
        ambient_at(state, Damage.macro(target))
      )

  defp heat_capacity(state, target),
    do: Map.get(state.properties.materials[target.material], "heat_capacity_per_macro", 0.0)

  # 执行沉积请求（设计 §5.5 释放形态 + 魔法 v3 物理多格热释放）：
  # 小尺度低能释放（max_half ≤ 0.5 m 且 mj ≤ 500 kJ）保持与 P1 逐位一致的单格沉积；
  # 更大尺度或更高能量释放在物理半径内按 1/(1+d²) 精确整数分配到可写热节点宏格（余数归主接触格），
  # 严格满足 Σ deposited_mj + radiation_mj == mj。
  defp execute(state, site, requests) do
    zero = %{leak_mj: 0, heat_mj: 0, thermal_mj: 0, radiation_mj: 0, cells: MapSet.new()}

    Enum.reduce(requests, {state, zero}, fn
      {:deposit_heat, mj, cause}, {state, d} ->
        cond do
          site.deposit == nil ->
            {state, Map.update!(d, :radiation_mj, &(&1 + mj))}

          cause == :release and multi_cell_release?(site, mj) ->
            {weighted, state} = multi_cell_targets(state, site, mj)
            shares = distribute_mj(mj, weighted)

            {state, cells} =
              Enum.reduce(shares, {state, d.cells}, fn {target, share}, {s, cells} ->
                if share > 0 do
                  {deposit(s, target, share), MapSet.put(cells, Damage.macro(target))}
                else
                  {s, cells}
                end
              end)

            {state, %{d | heat_mj: d.heat_mj + mj, cells: cells}}

          true ->
            key = if cause == :leak, do: :leak_mj, else: :heat_mj
            cells = if mj > 0, do: MapSet.put(d.cells, Damage.macro(site.deposit)), else: d.cells
            {deposit(state, site.deposit, mj), d |> Map.update!(key, &(&1 + mj)) |> Map.put(:cells, cells)}
        end

      {:release_thermal, mj, port}, {state, d} ->
        cond do
          site.deposit == nil or mj <= 0 ->
            {state, %{d | radiation_mj: d.radiation_mj + mj}}

          multi_cell_release?(site, mj) ->
            {weighted, state} = multi_cell_targets(state, site, mj)
            shares = distribute_mj(mj, weighted)

            {state, deposited_sum, rad_sum, cells} =
              Enum.reduce(shares, {state, 0, 0, d.cells}, fn {target, share}, {s, dep, rad, cells} ->
                cell_c = heat_capacity(s, target)
                cell_t = temperature(s, target)
                cap = max(0, trunc(cell_c * (port - cell_t) * 1000))
                into = min(share, cap)
                surplus = share - into

                if into > 0 do
                  {deposit(s, target, into), dep + into, rad + surplus,
                   MapSet.put(cells, Damage.macro(target))}
                else
                  {s, dep, rad + surplus, cells}
                end
              end)

            {state,
             %{
               d
               | thermal_mj: d.thermal_mj + deposited_sum,
                 radiation_mj: d.radiation_mj + rad_sum,
                 cells: cells
             }}

          true ->
            into = min(mj, max(0, trunc(site.cell_c * (port - site.temperature_k) * 1000)))
            cells = if into > 0, do: MapSet.put(d.cells, Damage.macro(site.deposit)), else: d.cells

            {deposit(state, site.deposit, into),
             %{
               d
               | thermal_mj: d.thermal_mj + into,
                 radiation_mj: d.radiation_mj + mj - into,
                 cells: cells
             }}
        end
    end)
  end

  defp multi_cell_release?(site, mj),
    do: Map.get(site, :max_half, 0.0) > 0.5 or mj > 500_000_000

  # 在物理半径 r = min(4.0, max(max_half * 2.0, 0.5 * (mj / 50 MJ)^(1/3))) 内收集可写未细分热节点宏格，
  # 主接触格 site.deposit 恒列首位，按 1/(1 + d²) 给权重。
  defp multi_cell_targets(
         state,
         %{position: {px, py, pz} = pos, deposit: primary, caster: caster} = site,
         mj
       ) do
    max_half = Map.get(site, :max_half, 0.0)
    r = min(4.0, max(max_half * 2.0, 0.5 * :math.pow(mj / 50_000_000.0, 1.0 / 3.0)))
    primary_cell = Damage.macro(primary)

    candidates =
      for x <- floor(px - r)..floor(px + r)//1,
          y <- floor(py - r)..floor(py + r)//1,
          z <- floor(pz - r)..floor(pz + r)//1,
          {x, y, z} != primary_cell,
          d = distance(pos, {x + 0.5, y + 0.5, z + 0.5}),
          d <= r,
          do: {{x, y, z}, d}

    {others, state} =
      Enum.reduce(candidates, {[], state}, fn {{cx, cy, cz} = cell, d}, {acc, s} ->
        if Access.writable?({:character, caster}, s.protection, [cell]) do
          {target, s} = target_at({cx * 8 + 4, cy * 8 + 4, cz * 8 + 4}, s)

          if match?(%{granularity: 0}, target) and heat_node?(s, target) do
            {[{target, 1.0 / (1.0 + d * d)} | acc], s}
          else
            {acc, s}
          end
        else
          {acc, s}
        end
      end)

    {pcx, pcy, pcz} = primary_cell
    pd = distance(pos, {pcx + 0.5, pcy + 0.5, pcz + 0.5})
    {[{primary, 1.0 / (1.0 + pd * pd)} | Enum.reverse(others)], state}
  end

  # 精确整数分配：其余格按 trunc(mj * w / total_w) 取整，余数全归主接触格，保证 Σ share == mj。
  defp distribute_mj(mj, [{primary, _pw}]), do: [{primary, mj}]

  defp distribute_mj(mj, [{primary, _pw} | rest] = weighted) do
    total_w = Enum.reduce(weighted, 0.0, fn {_, w}, acc -> acc + w end)

    {tail_shares, used} =
      Enum.map_reduce(rest, 0, fn {target, w}, acc ->
        share = trunc(mj * w / total_w)
        {{target, share}, acc + share}
      end)

    [{primary, mj - used} | tail_shares]
  end

  defp deposit(state, _target, 0), do: state

  defp deposit(state, target, mj),
    do: %{
      state
      | thermal:
          VoxelRegion.World.Thermal.deposit_heat(
            %{state.thermal | active: true},
            target,
            mj / 1000
          )
    }

  # 按去向记账（Q4-8，整数 mJ）：净热、发光、灵炁辐射（泄漏与释放的辐射半、活动能、落不进格的热），
  # 沉积进格的泄漏热与终止释放（运转储能热半 + 热份额 + 动能）。
  defp account(state, ledgers, deposit) do
    sum = fn key -> Enum.sum(for l <- ledgers, do: Map.get(l.out, key, 0)) end
    heat_in = Enum.sum(for l <- ledgers, do: l.in.heat_mj)
    rounding = Enum.sum(for l <- ledgers, do: l.heat_rounding_mj)

    radiated =
      sum.(:leak_radiation_mj) + sum.(:release_radiation_mj) + sum.(:activity_mj) +
        deposit.radiation_mj

    thermal =
      Enum.reduce(
        [
          structure_heat_in_mj: heat_in,
          structure_light_mj: sum.(:light_mj),
          anima_radiated_mj: radiated,
          structure_leak_heat_mj: deposit.leak_mj,
          structure_released_mj: deposit.heat_mj + deposit.thermal_mj,
          structure_mech_work_mj: sum.(:structure_mech_work_mj),
          structure_rounding_mj: rounding
        ],
        state.thermal,
        fn {key, value}, thermal -> Map.update(thermal, key, value, &(&1 + value)) end
      )

    %{state | thermal: thermal}
  end

  @doc """
  拍首邻居索引（设计 §5.3 第 1 步“本拍开始时建一次 8 m 空间网格”、§5.3.2）：`ordered` 是本拍步进的 `[{id, 条目}]`。

  返回 `%{sites: %{id => site}, buckets: %{网格桶 => [{id, site}]}}`，`site = %{position, leak_w, bucket}`：位置取拍首，
  P_leak 取拍首的运行损耗（已定：实现决策，见决策稿 §11.3 #5），`bucket` 是边长 #{@grid_m} m 的网格桶。`sites` 供干预场按 id 取位置，
  `buckets` 供 `neighbors_of/4` 只看相邻 27 个桶，使每拍邻居查找的工作量与结构数成线性而不是平方。
  """
  def neighbor_index(ordered, catalog, now_us \\ nil) do
    sites =
      for {id, %{structure: s} = entry} <- ordered, into: %{} do
        position = if now_us != nil, do: position(entry, now_us), else: position(entry)
        leak_w = Structure.running_loss_w(s, s.e_op_mj + abs(s.e_th_mj), catalog)
        {id, %{position: position, leak_w: leak_w, bucket: bucket(position)}}
      end

    %{sites: sites, buckets: Enum.group_by(sites, fn {_, site} -> site.bucket end)}
  end

  defp bucket({x, y, z}), do: {floor(x / @grid_m), floor(y / @grid_m), floor(z / @grid_m)}

  @doc """
  结构 `id`（位于 `position`）本拍的邻居项（`Structure.step/4` 输入的 `neighbors`）：`position` 所在网格桶及相邻共 27 个桶里、
  距离 < 目录 `env_neighbor_radius_m` 的其他结构，按贡献 P_leak·(1 − d/r_N) 降序、并列按 id 升序，取前 `env_neighbor_max`
  个（设计 §5.3.2“只计贡献最大的 16 个邻居，并列按 id”）。排序键含唯一的 id，是全序，所以结果与桶内、桶间的遍历顺序无关。
  """
  def neighbors_of(%{buckets: buckets}, id, position, %Catalog{runtime: rt}) do
    {bx, by, bz} = bucket(position)
    r = rt.env_neighbor_radius_m

    for(
      dx <- -1..1,
      dy <- -1..1,
      dz <- -1..1,
      {other, n} <- Map.get(buckets, {bx + dx, by + dy, bz + dz}, []),
      other != id,
      d = distance(position, n.position),
      d < r,
      do: {other, %{leak_w: n.leak_w, distance_m: d}}
    )
    |> Enum.sort_by(fn {other, n} -> {-n.leak_w * (1 - n.distance_m / r), other} end)
    |> Enum.take(rt.env_neighbor_max)
    |> Enum.map(&elem(&1, 1))
  end

  # ---------------------------------------------------------------------------
  # 干预场（切片 6，设计 §5.3 第 0′ 步、§7.3；决策稿 §6.1）
  # ---------------------------------------------------------------------------

  # 本拍仍有场的发出者（带〈乱〉且拍首预付的存续 t_eff > 0）：位置与网格桶取拍首（同邻居索引），战斗范围取施放时的快照。
  # 场的存续只依赖发出者自身的拍首状态（`Structure.disruption_field/4` 的契约），所以与结构的处理顺序无关。
  defp emitters(ordered, neighbors, tick, catalog) do
    for {id, %{structure: %Structure{activity: %{radius_m: radius}} = s, body: body}} <- ordered,
        probe = Structure.disruption_field(s, 0.0, tick, catalog),
        probe != nil do
      %{
        id: id,
        structure: s,
        caster: body.caster,
        scope: body.combat_scope,
        radius_m: radius,
        t_eff_s: probe.seconds
      }
      |> Map.merge(Map.take(neighbors.sites[id], [:position, :bucket]))
    end
  end

  # 每个目标本拍收到的干预场 %{目标 id => [field]}（设计 §7.3）：半径内全部运行中结构，含施法者自己的其他结构（误伤己方），
  # 不含发出者自身（v2.7 R2）。作用于他人结构先过 `MmoContracts.Harm`（发出者施放时的战斗范围、发出者位置、目标位置；
  # 设计 §14.0 Q7、决策稿 Q6-3）；同一施法者的结构不是“他人”，不判。每个发出者记一行 `voxel_structure_field`，`doses` 的
  # 剂量是“单位精度、零装载”的扰乱量 D0·env·t_eff（与施法者处同一口径，目标的实际欠账取决于它自己的精度与装载）。
  defp fields(emitters, ordered, neighbors, tick, catalog) do
    Enum.reduce(emitters, %{}, fn e, acc ->
      hits =
        for {id, %{body: body}} <- ordered,
            id != e.id,
            n = neighbors.sites[id],
            near_bucket?(e, n.bucket),
            d = distance(e.position, n.position),
            field = Structure.disruption_field(e.structure, d, tick, catalog),
            field != nil,
            do:
              {id, field,
               body.caster == e.caster or
                 MmoContracts.Harm.permitted?(e.scope, e.position, n.position)}

      Logger.info(
        "voxel_structure_field emitter=#{inspect(e.id)} cid=#{e.caster} tick=#{tick} t_eff_s=#{e.t_eff_s} radius_m=#{e.radius_m} " <>
          "targets=#{Enum.count(hits, &elem(&1, 2))} doses=#{inspect(for {id, f, ok} <- hits, do: {id, Structure.windup_dose(f, catalog), ok})}"
      )

      Enum.reduce(hits, acc, fn
        {id, field, true}, acc -> Map.update(acc, id, [field], &[field | &1])
        {_id, _field, false}, acc -> acc
      end)
    end)
  end

  # 施法者处的前摇扰乱量（设计 §5.5 打断行、§7.3“打断前摇”；落地稿 D7）：本拍对每个前摇中的施法者按“单位精度、零装载”
  # 累计 `Structure.windup_dose/2`，累计首次达到目录 `runtime.windup_interrupt_dose`（0.3）时向前摇 owner（Player）发一次
  # `{:windup_disrupted, 动作键, 累计量}`，由 Player 判断是否仍在前摇并打断（World 不持有前摇计时，D7）。
  # 位置取待施放里的施法者快照（前摇开始时给出，第 k 步检查时随快照刷新；决策稿 Q6-2：World 不向 Scene 拉位置，
  # 移动超过 0.25 m 已由 Player 打断，误差有界）。他人的场先过 Harm（施法者本人对自己的场不判）。
  defp windup_doses(state, [], _tick, _catalog), do: state

  defp windup_doses(
         %{pending_casts: casts} = state,
         emitters,
         tick,
         %Catalog{runtime: rt} = catalog
       ) do
    casts =
      Map.new(casts, fn {cid, pending} ->
        at = pending.actor.position

        dose =
          Enum.sum(
            for e <- emitters,
                e.caster == cid or MmoContracts.Harm.permitted?(e.scope, e.position, at),
                field =
                  Structure.disruption_field(e.structure, distance(e.position, at), tick, catalog),
                field != nil,
                do: Structure.windup_dose(field, catalog)
          )

        {cid, accumulate_windup_dose(pending, dose, tick, rt.windup_interrupt_dose)}
      end)

    %{state | pending_casts: casts}
  end

  defp accumulate_windup_dose(pending, dose, _tick, _threshold) when dose == 0, do: pending

  defp accumulate_windup_dose(pending, dose, tick, threshold) do
    total = pending.windup_dose + dose
    key = pending.actor.action_key
    notify = total >= threshold and not pending.disrupted

    Logger.info(
      "voxel_cast_dose cid=#{pending.actor.cid} key=#{inspect(key)} tick=#{tick} dose=#{dose} total=#{total} " <>
        "threshold=#{threshold} notify=#{notify}"
    )

    if notify do
      send(pending.actor.player, {:windup_disrupted, key, total})

      Logger.info(
        "voxel_cast_disrupted cid=#{pending.actor.cid} key=#{inspect(key)} tick=#{tick} dose=#{total}"
      )
    end

    %{pending | windup_dose: total, disrupted: pending.disrupted or notify}
  end

  # 发出者的作用半径可达的网格桶（半径不超过网格边长时即相邻 27 桶）。
  defp near_bucket?(%{bucket: {ex, ey, ez}, radius_m: radius}, {x, y, z}) do
    reach = max(1, ceil(radius / @grid_m))
    abs(x - ex) <= reach and abs(y - ey) <= reach and abs(z - ez) <= reach
  end

  # ---------------------------------------------------------------------------
  # 终止释放剂量（设计 §5.5 P3-9；决策稿 §11.3 #6，用户 2026-11-26 裁定“下一热拍生效”）
  # ---------------------------------------------------------------------------

  # 终止释放事件：每次终止（热拍内、投射物提交点、交付、散解、恢复散解）都经过这里，一次释放有两个后果：
  #
  # 1. 邻近释放剂量：在 World 唯一的待生效队列 `thermal.structure_releases` 末尾追加一条
  #    `%{id, position, energy_mj, caster, scope, seq}`——释放者 id、释放位置、释放能量 E（终止事件的 `released_mj`）、
  #    施法者与施放时的战斗范围（作用于他人结构时判 Harm），以及释放时 World 最后一笔已提交事务的序号（收件人只取创建事务
  #    序号不大于它的结构，即释放时已经存在的）。须在终止的结构移出之后调用：结构已全部移出时没有收件人，队列一并删除，
  #    不留残余（没有魔法的世界 `thermal` 因此不出现这个键）。
  # 2. 能量爆发（Hello 49，规则在 `World.Bursts`）：同一释放位置、同一 E，温度取终态记录的端口温度 `temperature_k`，
  #    t0 取服务器时间线此刻。返回 `{state, 爆发增量}`，调用方把爆发随终止记录放进同一笔事务（只广播、不落盘）。
  # 自身锚没有世界接触格，也不产生爆发或邻近造物的释放扰乱剂量。
  defp release(state, _id, _position, _released_mj, %{anchor_type: @body_anchor}, _temperature_k),
    do: {state, %{}}

  defp release(state, id, position, released_mj, body, temperature_k) do
    event = %{
      id: id,
      position: position,
      energy_mj: released_mj,
      caster: body.caster,
      scope: body.combat_scope,
      seq: state.seq
    }

    thermal = state.thermal

    thermal =
      if thermal.structures == %{},
        do: Map.delete(thermal, :structure_releases),
        else: Map.update(thermal, :structure_releases, [event], &(&1 ++ [event]))

    t0_us = MmoContracts.ServerTime.server_us(state.server_clock)
    bursts = Bursts.structure_release(id, position, released_mj, temperature_k, t0_us)
    log_burst(id, body, released_mj, bursts)
    dispatch_burst_shockwave(state, id, body, bursts)
    {%{state | thermal: thermal}, bursts}
  end

  # 动量切片 3（E3 能量预算法）：结构爆发达到门槛时，异步经 backend 采集存活角色上下文，回到 World 做权威体素遮挡与立体角分账。
  defp dispatch_burst_shockwave(state, id, body, bursts) when bursts != %{} do
    backend = Map.get(state, :projectile_backend)

    if backend != nil and function_exported?(backend, :burst_candidates, 0) do
      %{{:structure, ^id} => burst} = bursts
      world_pid = self()

      Task.start(fn ->
        candidates = backend.burst_candidates()
        send(world_pid, {:burst_shockwave_candidates, id, burst, body.caster, body.combat_scope, candidates})
      end)
    end

    :ok
  end

  defp dispatch_burst_shockwave(_state, _id, _body, _bursts), do: :ok

  # 可观测面（AGENTS §3）：每次终止一行；爆发时带全部线上字段，未到门槛时带门槛，便于直接对照 `voxel_structure_end`。
  defp log_burst(id, body, released_mj, bursts) when bursts == %{},
    do:
      Logger.info(
        "voxel_burst source=structure sid=#{inspect(id)} cid=#{body.caster} emitted=false released_mj=#{released_mj} " <>
          "threshold_mj=#{Bursts.threshold_mj()}"
      )

  defp log_burst(id, body, _released_mj, bursts) do
    %{{:structure, ^id} => b} = bursts

    Logger.info(
      "voxel_burst source=structure sid=#{inspect(id)} cid=#{body.caster} emitted=true t0_us=#{b.t0_us} " <>
        "center=#{inspect(b.center)} radius_m=#{b.radius_m} energy_mj=#{b.energy_mj} temperature_k=#{b.temperature_k}"
    )
  end

  # 投射物提交点的事务附加字段：有爆发时才带 `bursts` 键（无爆发的事务与 Hello 49 之前逐位相同）。
  defp with_bursts(extra, bursts) when bursts == %{}, do: extra
  defp with_bursts(extra, bursts), do: Map.put(extra, :bursts, bursts)

  # 热拍拍首取走待生效队列（用完清空：键随之删除）。
  defp take_releases(%{thermal: thermal} = state) do
    {releases, thermal} = Map.pop(thermal, :structure_releases, [])
    {releases, %{state | thermal: thermal}}
  end

  # 热拍拍首取走本拍累计的角色单向接触载荷（用完清空：键随之删除）。
  defp take_contact_loads(%{thermal: thermal} = state) do
    {loads, thermal} = Map.pop(thermal, :pending_contact_loads, %{})
    {loads, %{state | thermal: thermal}}
  end

  # 动量切片 3c（C4）：把单热拍（dt = 0.5 s = 30 个 60 Hz 模拟拍）内各角色对同一结构的载荷汇总为：
  # - `pressure_n`（牛顿近似，lin16 `0..65535`）：Σ impulse_ns / 0.5 + Σ_cid min(support_ticks / 30.0, 1.0) * weight_n
  # - `mech_hit?`：本拍是否发生法向接触冲击
  # - `impact_load_mj`：仅对明显撞击（max_approach_mps >= 1.5 m/s 且 impulse_ns > 0）换算机械冲击能量，
  #   避免角色静立或轻步行走在桥面上消耗护盾/桥板承载分段。
  defp summarize_contact_loads(by_cid, _s) when map_size(by_cid) == 0, do: {0, false, 0, 0}

  defp summarize_contact_loads(by_cid, s) do
    dt_s = Structure.tick_ms() / 1000.0

    {total_impulse_ns, total_hits, max_approach, support_force_n, total_work_mj} =
      Enum.reduce(by_cid, {0.0, 0, 0.0, 0.0, 0}, fn {_cid, l}, {imp, hits, app, sup, work} ->
        {
          imp + l.impulse_ns,
          hits + l.hit_count,
          max(app, l.max_approach_mps),
          sup + min(l.support_ticks / 30.0, 1.0) * l.weight_n,
          work + Map.get(l, :work_mj, 0)
        }
      end)

    raw_n = total_impulse_ns / dt_s + support_force_n
    pressure_n = raw_n |> max(0.0) |> min(65_535.0) |> round()
    mech_hit? = total_impulse_ns > 0.0 or total_hits > 0

    impact_load_mj =
      if total_impulse_ns > 0.0 and max_approach >= 1.5 and Structure.contact_enabled?(s),
        do: round(0.5 * total_impulse_ns * max_approach * 1000),
        else: 0

    {pressure_n, mech_hit?, impact_load_mj, total_work_mj}
  end

  # 第 6 步的剂量输入（`Structure.step/4` 的 `release_doses`）：`releases` 是上一热拍以来的全部释放事件（按终止先后），
  # `ordered` 是本拍步进的结构（不含冻结交付：冻结期不受剂量，与干预场一致）。距离按拍首位置（邻居索引的 `sites`，与邻居项、
  # 干预场同一快照）；候选只看释放位置所在网格桶及其相邻桶（半径不超过网格边长时即 27 桶）。收件人只限释放时已经存在的
  # 结构（id 的创建事务序号 ≤ 事件的 `seq`）；作用于他人结构先过 `MmoContracts.Harm`（释放者施放时的战斗范围、释放位置、
  # 目标位置），同一施法者的结构不判——与干预场 `fields/5` 同一条判定。每个事件记一行 `voxel_structure_release`
  # （`doses=[{目标 id, 距离 m, 是否准许}]`）。返回 %{目标 id => [%{energy_mj, distance_m}]}；每个目标的剂量按（距离, 能量）
  # 排序，使 `Structure.step/4` 里的浮点求和与释放的先后无关。
  defp release_doses([], _ordered, _neighbors, _tick, _catalog), do: %{}

  defp release_doses(releases, ordered, neighbors, tick, %Catalog{runtime: rt}) do
    radius = rt.release_dose_radius_m
    reach = max(1, ceil(radius / @grid_m))
    casters = Map.new(ordered, fn {id, %{body: body}} -> {id, body.caster} end)

    releases
    |> Enum.flat_map(fn r ->
      {bx, by, bz} = bucket(r.position)

      targets =
        for(
          dx <- -reach..reach,
          dy <- -reach..reach,
          dz <- -reach..reach,
          {id, site} <- Map.get(neighbors.buckets, {bx + dx, by + dy, bz + dz}, []),
          elem(id, 0) <= r.seq,
          d = distance(r.position, site.position),
          d < radius,
          do:
            {id, d,
             casters[id] == r.caster or
               MmoContracts.Harm.permitted?(r.scope, r.position, site.position)}
        )
        |> Enum.sort()

      Logger.info(
        "voxel_structure_release sid=#{inspect(r.id)} cid=#{r.caster} tick=#{tick} energy_mj=#{r.energy_mj} " <>
          "targets=#{Enum.count(targets, &elem(&1, 2))} doses=#{inspect(targets)}"
      )

      for {id, d, true} <- targets, do: {id, %{energy_mj: r.energy_mj, distance_m: d}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, doses} -> {id, Enum.sort_by(doses, &{&1.distance_m, &1.energy_mj})} end)
  end

  defp distance({ax, ay, az}, {bx, by, bz}),
    do: :math.sqrt((bx - ax) ** 2 + (by - ay) ** 2 + (bz - az) ** 2)

  @doc """
  物理体弹道的 canonical 求交（`Magic.Semblance.trace/8`、`segment/5` 的 `cast` 回调；施放时的预测与飞行驱动共用）：
  与工具同一 Amanatides–Woo 射线，命中返回 `{{目标, 进入的微格}, state}`，否则 `{nil, state}`。
  """
  def cast(origin, direction, length, state) do
    at = fn micro, s ->
      {target, s} = target_at(micro, s)
      {target && {target, micro}, s}
    end

    case Damage.raycast(origin, direction, length, state, at) do
      {:ok, hit, state} -> {hit, state}
      {:error, :no_target, state} -> {nil, state}
    end
  end
end
