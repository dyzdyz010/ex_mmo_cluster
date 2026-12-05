# Movement module map

2026-11-04 设计导航：[动量、接触与角色操作设计](../../../../../docs/10-active/movement-sync/2026-11-04-momentum-contact-design.md)
是该主线唯一当前设计入口，切片 1–3 架构与功能口径已定稿（2026-11-25），暂不实施；
[研究稿](../../../../../docs/10-active/movement-sync/2026-11-04-momentum-contact-research.md)只保留证据与候选方案。
本导航不表示动量、接触损伤或新运动事件已接入；下述既有运行状态与未完成项继续有效。

Player接纳移交后只保留已导入的碰撞／输入／有序队列，删除一次性的`import`与`tail`原件。
Player仍为temporary，DynamicSupervisor不会保留其重启参数；该监督者空闲1000ms后休眠，
回收交接时的垃圾二进制引用，活跃Player自身不增加休眠或强制GC。WorldServer.Session同样采用空闲休眠。
常规`region_tick`只写debug，字段和Scene观察接口不变。最小反例、范围与剩余天然退休阻断见
[青岚内存专项](../../../../../docs/10-active/voxel-authority/2026-10-24-world-region-paging/execution-plan.md)。

2026-10-27 P6 窗口贡献（Global system，尚未启用物理边界）：Player 从现有 `window_domains` 与 `requested_window` 派生完整盒集合，
由 `CollisionStream` 转交 World；域保留来源 `l0_box`，不从浮点 bounds 反推。事件 ACK 仅释放缓冲，private tick 提前安装未来域也不退休旧域，
只在 `simulation_tick` 消费后的现有裁剪点发布退休。`Player.observe/1` 增加 `simulation_windows`、`collision_queue_length`。
seal 导出 cut 前调用流接纳屏障，目标 attach 接续完整集合并拒绝旧 owner 的迟到发布；流异步等 World 登记回执，不把等待环带回 Player。
真实 Scene／Player 的跨窗、prepared 提前安装和 seal/import 验证在 `revive_relocation_test.exs` 的 `simulation_windows` 标签；
替身只提供世界数据、可控时钟和身体存储，不代表真实网络／双客户端验收。完整范围见
[P6 实施记录](../../../../../docs/10-active/voxel-authority/2026-10-24-world-region-paging/p6-simulation-scope.md)。

2026-10-16 圆明园坡道换窗尖峰（Global system）：旧 `floor(position / 64)` 中心在 Y=512 两侧反复切换，
真实 W 输入回放触发 66732 行 complete 属性批，客户端单帧 46–65 ms。依据
[Box2D 2.4 fat AABB](https://box2d.org/doc_version_2_4/classb2_dynamic_tree.html) 的“在扩展边界内移动不重建”策略，
`CollisionStream.box/3` 在当前中心 tile 外扩 1/4 tile 内保留原窗口；首次登录与复活仍用 `box/2` 直接居中。
只改变请求时机，不增大订阅体积、不改权威真值、协议、旧快照退休或碰撞行程盒。
当前流送 radius>=1：最晚触发点距窗口外界至少 3/4 tile（48 m），距已有行程安全边界至少 1/2 tile（32 m）；
慢准备时仍由既有碰撞行程限制阻止越界，不能以此承诺任意延迟下不停步。
代价是普通换区预取比旧版晚最多 16 m；换取分区边界附近的局部往返不再请求完整窗口。
验证：`voxel_region` 的 `collision_stream_box_test.exs` 手算正负 XYZ、两侧阈值和远距重定位，
再在真实客户端重复坡道入亭并检查完整属性批数量；此测试不覆盖网络丢包或跨 Scene 移交。

2026-09-19 工程整改：Scene 的默认消息出口改用 `MmoContracts.Session.Outbound`。
此前引用无 Mix 依赖的 `GateServer.Session.Sink`，使复制测试只能依靠 umbrella 的额外代码路径运行。
依据 OTP 进程消息契约，原 `mmo_reliable/mmo_datagram/mmo_close` 元组和身份语义保持原样；
公共契约只投递，Gate 继续拥有编码、传输和队列。既有 Sink 调用委托同一实现，不复制规则。
测试 helper 不再默认建库或启动 Horde，只有数据库与路由用例显式准备对应资源。
调用 World 编排的 `voxim_neighbour_nodes` / `voxim_transfer` 已迁至 World app；Scene 测试
不通过 umbrella 附带代码路径加载反向依赖。冷生成测试复制参数到临时 manifest 并移除旧世界
钉住版本，以当前 kernel 创建新世界，仍比较原有几何字节金样。

M3 keeps the shared P1/Rapier kernel and the M1 wire contract. `Scene` owns
canonical collision publication and the public 60 Hz clock. Each `Player`
owns one authenticated identity's InputSlots, state, simulation tick and ACK.
`Replication` consumes immutable Player results and distributes frames to four
workers, each owning a disjoint set of observers' derived AOI relations.

2026-09-18：InputStart 保持 Hello13 的 `origin=anchor+30` 冻结合同。
用已有 `Clock.sample/1` 检查起点是否仍留有协议规定的8tick预测提前量；
过旧的碰撞发布先沿正常路径追上，再发送InputStart。历史anchor、碰撞revision与状态
仍取已消费的真实历史；不重写历史、不跳输入号，不隐藏客户端reason=7。
依据是本模块既有公共Clock契约和两端Session codec的InputStart约束。
Voxim `snow-03` 中 anchor=181541、origin=181571，而发送时公共时钟已约181572；
`Saved/R7/Harness/astra-clock-red-20260918-01` 的受控排队复现旧版 origin=32 落后公共120，
初次公共时钟直接签发origin的实现被真实客户端以reason8拒绝（`astra-clock-clay-01`），
因此已改为在合同内等待追上。`astra-clock-contract-green-20260918-04`覆盖旧发布暂不签发、
追上后合法签发、真实Session codec往返及既有历史输入恢复，5项Player回归通过。

## M4a 邻区只读复制增量

两个 Scene 可引用同一个远端 Canonical World。Scene 的快照 worker 用
`Node.spawn_monitor/2` 在 World 所在节点调用公开快照 API；GeneratedStore 的
ETS / 原生计数器留在源节点，Scene 只接收不可变 canonical artifact 并独立构建碰撞。
冷 region 的双节点回归覆盖此边界；已生成的同机磁盘缓存不能证明跨节点生成正确。

`WorldServer.Movement.connect_neighbours/2` 通过现有显式路由读取两个已初始化
Scene 的 `neighbour_endpoint/1`，核对 Scene 身份、代际、内容版本与角色配置后连接。
Scene 公开复制 PID 和 tick 零点的服务器时间；原始 monotonic 值不跨 VM 相减。
`Clock.translate_tick/2` 将源的历史 simulation_tick 转到观察者时间线，向下取整，
不以收到消息时的 tick 替代源状态年龄。

Player 仍按 20 Hz 产生不可变结果；Replication 在既有 60 Hz Scene tick 检查已到变化，
有新事实才合并构帧，本地事实或移交桥变化才向邻区发送完整帧。普通邻区导入只更新本地
AOI 候选，不回声转发。邻区记录不成为本地观察者，也不进入 Player/碰撞路径。
源的完整帧缺失实体时，本地 AOI 发出 Leave；旧帧被源 tick 水位拒绝；复制端点
monitor 结束时清除其全部派生事实。canonical 源失败导致 Scene 停 Tick 时，
Scene 显式关闭邻区通道；复制端点仍可观察，但迟到帧不能恢复已关闭的邻区。
控制面连接操作不参与逐输入热路径。

本增量已扩展为通用 N 区拓扑（条带、2D 网格、3D 分层，不再写死两区半空间）：`SceneServer.Movement.Authority`
以广义轴对齐盒（外侧开放端点 `:neg_infinity` / `:infinity`）按共享二维公共面从 `base_travel` 与全部已连邻居盒纯函数派生权威域，
`WorldServer.Movement.connect_neighbours/2` 在连边后双向同步最新权威域，保证多区视图与连边顺序无关；流送碰撞模式
（`collision_window_radius_tiles > 0`）下各 Scene 的驻留 `l0` 盒相互正交，移交（`cut.stream != nil`）不再强制共享同一块大 `l0` 盒。
非流送相同 L0/profile/World 使用显式公共 tick 零点，连接后 prediction travel 取同 L0 邻区并集，
authority 保留各自半开分区。Player 越界停步，Gate 按同发送者顺序 seal，目标使用本地
共同基线加源 checkpoint 重建历史碰撞，并导入纯 InputSlots，Ready 前不积分。
源切点之后已发布的碰撞版本保留其原 apply tick；目标的当前 N/R 可以领先或落后。
迁入 Player 接续 Replica 的有序 canonical tail，后续版本在源已发布 fence 之后生效；
普通 Player 继续共享 Scene 的碰撞发布。Replica 是节点本地只读物化视图，World 仍独占写入。
源停止后释放，目标才激活，不传 NIF resource。Replication 搬移观察者缓存并保留
generation，源最后本地产生的切点桥持续导出到目标首帧，远端 ghost 不再次导出。
同机共享系统时钟只覆盖本轮实验，跨机器偏差与漂移未验收；进程发现不代表
授予角色写权限。`transfer_cut` 到 `transfer_resumed` 的同机 system-time 锚点测量完整停步区间；
`transfer_prepared` 记录导入耗时与 checkpoint 字节。实际验收结果见下面的运行记录入口。
入口、依据与记录见同级 Voxim 的 `Docs/M4a/README.md` / `plan.md`。

历史表示参考 [PostgreSQL snapshot + ordered transaction stream](https://www.postgresql.org/docs/16/logical-replication-architecture.html)
和 [RocksDB immutable checkpoints](https://rocksdb.org/blog/2015/11/10/use-checkpoints-for-efficient-snapshots.html)：
仅借用共同基线与不可变增量原则，跨节点不传原生句柄，也不重跑 canonical 规约。

```mermaid
flowchart LR
  WorldRoute[World 显式路由] -->|仅连接时| SceneA
  WorldRoute -->|仅连接时| SceneB
  SceneA --> RepA[本地 Player 事实 / Replication A]
  SceneB --> RepB[本地 Player 事实 / Replication B]
  RepA -->|只读帧| RepB
  RepB -->|只读帧| RepA
  RepA --> AOIA[A 的观察者 AOI / Gate]
  RepB --> AOIB[B 的观察者 AOI / Gate]
```

## Production composition and routes

`SceneServer.Application` starts the configured `Scene`. Scene starts its own
linked DynamicSupervisor for temporary Players and one linked Replication
dispatcher, which starts four linked ReplicationWorkers. Scene exit invalidates the Players; a Player failure closes its session
without restarting from a Gate or AOI snapshot. Configuration remains the
explicit D1 `voxim-m1-demo-v1` asset export; no profile or terrain defaults
were added. Each join reserves a spawn probe and consumes only the authorized
character ID, never a saved position.

`Scene.join(scene, identity, character, gate)` returns `{:ok, player_pid}` or
`{:error, :closed}` after queuing the existing close reason. Gate stores the
returned route and calls `Player.input/3`, `ready/4`, `time_probe/3` directly.
`Scene.leave/3` removes membership; old identities cannot remove a rejoin.
The listener orders old leave before new join and allocates a new identity.

```mermaid
flowchart LR
  World -->|canonical FIFO| Scene
  Scene -->|known tick and immutable collision versions| P[Player per identity]
  Gate -->|Input Ready TimeProbe| P
  P -->|OwnerAck and ordered voxel stream| Gate
  P -->|immutable result at 20 Hz| Replication
  Replication -->|immutable frame and ordered membership| W[4 observer workers]
  W -->|AOI lifecycle and snapshots| Gate
  P -->|cached metrics at 20 Hz| Scene
```

## Timeline and fixed steps

CollisionUpdates consumes the existing ordered transaction/marker FIFO,
installs at most one occupancy transaction per public tick, and publishes
`{tick, revision, readonly_world}`. The NIF setter returns a new immutable
world. Scene sends each completed prefix asynchronously, never waits for a
Player step, and can then retire its old resource references. Each Player
retains and retires its own exact historical versions. A stalled player can
therefore replay R while another player queries R+1. Versions in a delayed
mailbox also retain their references until that prefix is consumed.

Hello33 finalizes every elapsed InputSlot within the known canonical collision prefix.
Missing continuous axes hold the last real sample for 3 ticks, then become zero;
yaw holds and jump is never synthesized. Late frames cannot rewrite finalized slots.
Gate stamps trusted ingress time before Player queuing. Same-node stamps use monotonic
time; cross-node stamps use the existing server-time mapping (cross-host clock error
remains outside the measured same-host scope). A frame must precede its deadline AND
reach the owner before that slot is finalized; earlier Gate time cannot undo a cut.
ACK processed_input_seq is a final slot watermark, not proof of receiving a real command.
substituted_through_seq records the latest substituted slot; per-frame logs distinguish
received/held/neutral/late. Physics time is never created by packet count.
Joining zero-input physics remains
the existing explicit pre-InputStart behavior. Ready confirms the exact
bootstrap N/R; after TimeProbe and joining physics catch up, InputStart
freezes origin=anchor+30. No state or ACK is emitted for a future unknown
collision prefix.

`Clock` owns integer microsecond-to-60Hz conversion and deadlines. TimeReply
pairs server time and clock tick from the same monotonic sample, including
when an old queued probe resumes after a Player pause. This clock estimate is
separate from the published collision watermark used to authorize physics.
ACK continues every third known public tick, with distinct world and actual
simulation ticks. A completed input arriving between those opportunities is
acknowledged at the next one. Bootstrap, transactions, CollisionApplied and
TimelineFence for one identity all originate from its Player in order.

The runtime follows OTP's independent process ownership and same-sender
signal ordering described in [OTP processes](https://www.erlang.org/doc/system/ref_man_processes.html)
and [DynamicSupervisor](https://hexdocs.pm/elixir/DynamicSupervisor.html).
There is no cross-player barrier or physics RPC through Scene. Cross-sender
arrival at Replication is allowed: a publication can use the latest already
received result without pretending a slow Player reached the new public tick.

## AOI and observation

AOI remains a pure 32m-grid, 30/34m-hysteresis algorithm. Input entities carry
actual `simulation_tick` and `collision_revision`. EntityEnter anchors its
state at that actual tick. Snapshots group records by their actual tick and
preserve each record's revision. Replication validates results against the
current member route and ignores older simulation results; removed identities
cannot be revived by delayed results. Gate batches compatible records using
the existing codec and the negotiated complete-datagram byte limit.

The 200-player ramp exposed repeated per-observer sorting and rebuilding in
this derived path. AOI now reuses sorted candidates per occupied grid cell,
retains each observer's sorted relation keys until membership changes, and
builds actual-tick groups directly. Lifecycle and packet order remain equal
to the prior algorithm. Lists accumulate by prepending and reversing once,
following the [Erlang list handling guidance](https://www.erlang.org/doc/system/listhandling.html).
The isolated `Docs/M3/tools/aoi-run.py --out <directory>` benchmark in Voxim
compares the saved prior algorithm and checks mixed ticks, leave and reconnect
equivalence. It also drives the real Replication owner and Gate sink into
200 receiving processes at 20 Hz; codec, QUIC and shared live physics load
remain the responsibility of the real load run.

The live 200-player rerun still overloaded a single relation owner. Per M3's
observer partition, Replication builds the shared immutable spatial frame
once per changed publication and sends it to four workers. P1 checks pending
facts on each existing 60 Hz Scene tick: a result arriving after its 20 Hz
Player opportunity waits at most until the next Scene tick, without a barrier.
No-change ticks skip frame construction and output; separately phased arrivals
can produce up to 60 periodic publications per second, whose cost requires live
measurement. Explicit first-frame flushing on target activation is unchanged. On
join, each observer goes to the worker with the fewest current members (ties go
to the lowest index); the choice is stored on the member until leave or handoff.
Assignment no longer uses any identifier modulo four: database entity IDs in the
real 200-player sample occupied only two modulo-four buckets, and
`session_epoch` comes from one World-wide counter shared by all Scenes and
transfer reservations, so a Scene receiving every second epoch would reach only
two of four workers. Each worker owns
its relations, generation counters and Gate routes; all targets remain visible
to each partition. Join, frame and leave originate from the dispatcher in
order. Leave reaches every partition and deletes both target relations and
the departing observer. No worker waits for another worker or Player. The
dispatcher rejects removed routes' stale results before building any frame.
Normal Scene termination stops its Player supervisor and replication root;
normal dispatcher termination stops its workers; linked failures propagate.

The 32-scheduler isolated sink benchmark measured 200 mixed-tick p95 of
18.14/10.31/6.84/5.43 ms for 1/2/4/8 workers. Four is the fixed production
choice; eight saved only another 1.4 ms while doubling frame copies. This
measurement does not establish live capacity. `Replication.metrics/1` returns
dispatcher and worker `pid`, `message_queue_len`, `memory`, and `reductions`
through `Process.info`, without worker calls or relation enumeration.

`Scene.observe/1` and `metrics/1` return the public tick, collision FIFO/build
metrics and cached 20Hz character facts. Character fields include identity,
entity ID/epoch, `player_pid`, `gate_pid`, state, origin/simulation ticks,
processed sequence, pending count, collision revision, cumulative physics
steps and step microseconds, and `published_tick`. These are cached facts,
not a guarantee every Player finished Scene.tick. Scene aggregation does not
synchronously call Players or enumerate all AOI relations. `Player.observe/1`
provides one owner's instantaneous values; `Replication.observe/1` explicitly
returns the complete diagnostic relation view when required by a test.

Scene `region_tick` timing now measures public collision publication rather
than whole-scene physics. Player cumulative `step_us` brackets its synchronous
NIF calls, including dirty-scheduler wait and return; it is not kernel CPU time.
Input rows remain DEBUG; lifecycle and one Scene summary per second remain
INFO. Default observation never serializes occupancy or collision resources.

## Targeted verification

The sibling Voxim `Docs/M3/tools/test-player.exs` runner compiles current
modules into an isolated VM and loads the existing production P1 NIF, without
booting the umbrella or touching the live Demo. Tests use public routes and
explicit diagnostic waits instead of adding a production synchronization
barrier. `runtime_observation.exs` centralizes those test-only waits.

`voxim_player_test.exs` pauses P for approximately 400ms while Q consumes 24
real commands across R to R+1, then compares P's recovery exactly against a
per-tick serial native baseline. It also covers duplicate jump suppression,
unknown future prefixes, reconnect/crash isolation and queued TimeProbe clock
pairing. Scene, collision timeline, AOI and Gate tests cover their changed
seams. Real two-UE and load acceptance are recorded in sibling Docs/M3; test
success alone does not establish 200-player capacity.

## 2026-09-29 工具命中人物（Hello35）

Global system：`ToolAction` 在既有 Gate 请求 worker 中编排；`Player` 授权工具身份，`ToolHit` 对当前权威移动胶囊做人物部位求交，World 检查 canonical 遮挡和共用工具频率，目标 Player 去重并提交既有 Body 外伤。没有第二份 HP。查询只为指定目标生成 Body 报告，候选扫描仍为 O(N)，没有容量验收结论。

Test-only：只有显式配置 `test_combat_bounds_m` 的场景允许范围内互伤，未开放正式 PvP 或击杀奖励。详细协议、边界及真实双端验证见同级客户端仓库 `Voxim/Docs/Gameplay/ToolCombat.md` 和 `ToolCombat/QueryOptimization.md`；火球伤人、治疗与恢复验收留后续。

## 2026-10-05 投射物身体热交付（Hello37）

Global system：World 的触散飞行每轮经 WorldServer 查询当前 Player 胶囊，ToolHit 复用球半径膨胀胶囊求交。World 冻结命中与焦耳，Player 接纳后把焦耳送进原 Body 局部组织 pending 热；没有新 HP、机械伤或击退。命中经 `Player.receive_effect/2` 投递，收据记入 `effect_receipts`，与完整身体同笔持久化并随 Scene 移交，新 owner 重投已入账命中只返回原收据；旧会话/生命的新命中拒绝。Session ProjectileHit 供双方关联同一球、事务、人物生命与金额；本人承伤继续从正常 BodyState 推导。完整边界、测试与实际镜像见 `docs/10-active/magic/cast-phases-2026-10-05.md`；正式双客户端验收由 Voxim `Docs/Magic/CombatProjectile-plan.md` 记录。

## 2026-10-08 角色世界意图唯一入口（能力库 I1）

Global system：`Intent.run/3` 是角色世界意图（工具、生产 1..5、附件、prefab 放 / 拆 / 换、发布）的唯一执行入口，
无进程无状态；玩家的 Gate 编辑 worker（`GateServer.Session.Dispatch`）与 NPC Body 的 FIFO worker 都只调它，
交来与 `Codec.decode/1` 同形的 `{kind, request}` 和意图到达入口的时刻（`received_us`、`clock_node`）。
工具走 `ToolAction.run/5`（`authorize_tool`），其余走 `Player.tool_context/2` 再进 World 公共 API；结果原样返回，
另附“是否补发余额”（工具 action 1 / 2 且 granularity 不是 5、6 的人物作用；生产 / 附件 / prefab 仅角色接纳通过；发布不补）。
`tool_context` 在施法互斥之后加死亡门（`:dead`），施放 action 1 遇死亡也回 `:dead`（原为 `cast_too_soon`）；
World 写意图与发布的 refresh 回调同一函数，所以“授权后、提交前死亡”同样得到 `dead`。同一函数也是 NPC
技能上下文与 `design_house` 刷新 actor 的来源，死亡期间 NPC 技能无法开始，进行中的设计会话以 `dead` 结束。每次调用一行
`character_intent kind= cid= client_seq= request_id= elapsed_us= action= tool= g= result=` 日志（action / tool / g
用 `Map.get` 读，prefab 与发布留空），取代无解析方的 `voxel_tool_dispatch`。
例外：NPC `design_house` 技能的发布仍直接调 `PrefabDesigner.publish/3`（死亡门与施法门经 `World.publish_prefab`
内的 `actor.refresh` 生效，设计稿 §7.7），不经 Intent，也没有 `character_intent` 行；NPC Body 在进 Intent 之前拒绝的
命令（类型守卫 `invalid_command`、位置未知 `invalid_session`、编辑盒 `out_of_bounds`）记 `npc_intent_rejected`。
`ToolAction.public_receipt/1` 是身体回执的公开投影，玩家 ToolState 与 NPC Outcome 共用。设计与测试矩阵见
`docs/10-active/cross-cutting/2026-10-07-character-capability-library.md` §7、§11；I1 合入时为“已实现、未实跑”，
玩家路径的真实双客户端核对放在该稿的最终实跑。

## 2026-10-08 施放的公共入口（能力库 I4）

Global system：`Player.cast_spell/5` 是施放（0x82 action 1）的角色 owner 入口，把请求异步排进与 `spell/4` 同一处理
（玩家 Gate 的 `Dispatch` 与 NPC Body 是仅有的两个调用方）。函数头要求 `ingress.caster_recipient` 与 `reply_to` 都是
`{pid, tag}`：前摇、授权与 World 结算不变，结算、立即拒绝、取消与会话结束都以 `GenServer.reply(reply_to, 结果)` 回给
调用方，成功结算的施法者状态由 World 先发 `{:mmo_spell_reply, ref, request, reply}` 给 caster_recipient。施法不经
`Intent.run/3`（同步入口会让调用方等前摇）。报价 action 0、取消 2、改向 3 仍同步走 `spell/4`。只在流送 Scene
（`authority_ref` 非 nil）可用。

2026-10-28：Player用同一个`spell_requests`拥有quote／cast等待者；World结果经Player本请求relay转交原from／reply_to一次。
waiter退出、公共`spell/5`显式等待超时或正常准备前取消会携原请求身份取消World等待，再沿原cast取消已开始的业务；
`spell/4`默认仍300秒，超时仍是原exit／已接纳结果未知，不回滚确认事务。World只在PageLoad／Admission等待期监视Player，
前摇开始后移交原pending_cast监视；Player突然退出不依赖terminate清理。共享reader仍为其它caller或模拟继续。
`Player.observe.pending_spell_requests`及`voxel_player_spell_wait request/status/reason`报告等待生命周期，World的page_waiters包含受管Player请求。
真实Player＋File World六例和原动作回调七例覆盖冷页取消、quote、活caller超时、准备前退出与已接纳取消；不是鉴权／QUIC／UE验收。

## 2026-11-20 前摇的第 k 步检查（魔法 v2 切片 3，设计 v2.11 W1）

Global system：Player 仍是前摇计时器的唯一 owner（落地稿 D7），World 只回判定结果。World 接纳前摇后发
`{:cast_prepared, key, %{windup_s, checkpoint_s}}`：`checkpoint_s` 非 nil 表示 World 按当时 Ω_eff 与余额预判出第 k 步中断，
Player 先把计时器设在 t_k，到时以当前 `actor_context` 发 `{:check_cast, key, actor, request}`（动作进入 `:checking`，
观察事件 `cast_checkpoint`）。World 回 `{:cast_checked, key, :continue}` 时 Player 按剩余前摇（整毫秒，
`ceil(windup) − ceil(t_k)`）再计时，到终点照常 `authorize_cast`；回 `:ended` 表示 World 已在第 k 步结算（结果经原请求
relay 先到）或这次施放已不存在，动作槽清空。没有预判时计时器直接设在前摇终点，与以前相同。（切片 6 起移动会打断前摇，见下节。）
`cast_action_test` 覆盖检查、继续与结束三种消息；World 侧判定见 `voxel_region` 的 `world/README.md`。

## 2026-11-26 前摇打断与取消结账（魔法 v2 切片 6，设计 §5.5 打断行、§14.0 Q6）

Global system：Player 是前摇打断的唯一 owner（落地稿 D7）。施法动作槽带 `kind: :spell` 与前摇起点 `origin`（发出
`prepare_cast` 时的位置，与 World 收到的施法者快照同一时刻）；`cast_prepared` 的计划多一项 `steps`（各步 {调整, 注能} 秒，
与施放记录同一份），Player 同时记下前摇开始的单调时刻。打断来源与原因（决策稿 Q6-4，原因即 0x68 原因串）：

| 来源 | 判定 | 原因 |
|---|---|---|
| 主动取消 | 0x82 action 2（与 NPC `cancel_cast` 同一入口） | `interrupted_cancelled` |
| 移动 | 前摇中（`:windup` / `:checking`）离开起点超过 0.25 m（与信标、分选同一 `@channel_interrupt_m`） | `interrupted_moved` |
| 伤口事件 | `receive_effect` 后 Body 的 `traumas` 改变（工具冲击新增创伤；投射物热不改创伤、不算；Q6-5 手感项，8b 实跑请用户确认，见 `docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md` §11.3 #30） | `interrupted_wounded` |
| 干预剂量 | World 报来 `{:windup_disrupted, key, dose}`（施法者处累计扰乱量首次 ≥ 0.3），且仍在前摇 | `interrupted_disrupted` |

前摇中（World 已接纳）打断时，`step_in_progress/2` 按已流逝时间对照 `steps` 求进行中的步 k（仍在第 1 步调整段即第一笔注能前，
k = 0；之后取所在步，各步之后的出手前置段算最后一步），发 `{:cancel_cast, key, reason, k}`，动作槽立即释放（输入限幅恢复），
观察事件 `cast_interrupted %{client_intent_seq, reason, k, elapsed_s}`。这次施放的唯一回复归 World：k = 0 免费回 `{:error, reason}`，
k ≥ 1 按第 k 步中断结账回 `{:ok, %{outcome: reason, fail_step: k, …}}`，经原请求 relay 转交一次，本进程不自行回复等待方。
World 尚未接纳前摇（`:preparing`）时仍按原取消路径由本进程回复（k = 0）。系统撤销（下线、移交 seal、等待者退出、到期时已死亡或
会话失败）不是玩家的打断，照旧回 `cast_cancelled`、k = 0 免费。

**持物普攻不受移动打断**（用户 2026-11-26 以设计方身份裁定：已验收的法杖演示含跑动连射）：World 在前摇开始时按
`match_basic_spell/2`（程序与已发布属性目录某持物的 `basic_spell` 字节相等，即前摇取作者值 `basic_windup_s` 的那次施放）判一次，
随计划 `cast_prepared %{…, basic_attack: true}` 交给本进程；本进程只读这一位（不解析程序、不查持物表），`basic_attack` 为真时
`interrupt_channel/1` 不判距离。受伤、驱散剂量与主动取消照样打断；其余施法（含同一程序但不是持物普攻）仍受移动打断。验证：`cast_action_test`（k 的步界、主动取消与剂量通知）、`beacon_travel_test`
（真实 Player 的移动打断与伤口事件）、`cast_wait_lifecycle_test`（真实 World 的取消原因）。

**施法者身份与在场（魔法 v2 切片 7，决策稿 Q7-1、Q7-2）**：施法快照（`actor_context/1`）带 `controller`——由 `Scene.join`
映射的角色 kind 给出（0 → `:player`，1 → `:npc`；客户端不能自报），World 的分区准入据此区分玩家与 NPC 配额。玩家 Player
（kind 0）在会话就绪（`ready`）与移交激活（`activate`）时调 `VoxelRegion.World.caster_presence(world, cid, :present)`，会话解除
（身体解除 `begin_body_detach`）时推 `:absent`；NPC 不推送。World 监视推送进程、退出即移出，所以本进程不做重试或兜底。
验证：`cast_wait_lifecycle_test` S7-1（真实 Player + 真实 World 经 `World.stats/1` 观察在场集合）。

## 2026-10-08 碰撞基线前的 timeline（NPC 落位 M3）

Global system：Player 在碰撞基线装好之前（非流送：Scene 发来的 `{:anchor, ...}`；流送：首个 `CollisionStream` 窗口）
收到的 `{:timeline, ...}` 只推进公共 tick，不摄入其中的版本、事务与食物收据。依据：Scene 的 `tick/1` 在同一 tick
先向全部角色发 timeline、再由 `anchor_join/3` 发 anchor；anchor 携带 Scene 该 tick 的完整派生碰撞（`anchor_join` 断言
marker 的 seq 等于已消费的 seq），由 Player 整体替换 `updates`，快照本身拥有全部历史收据。入场时 Scene 交给 Player 的
`updates` 只是模板：Scene 尚未装好初始快照时它是 `CollisionUpdates.new/1` 的空值，不是发布序列的前缀。
旧实现把基线前的 timeline 交给 `CollisionUpdates.ingest_publication/6`，Scene 初始化后、该 Player anchor 前一旦发布含
chunk 的事务（夹具在 Body 入场前写入作者样本即可触发），`record_artifact/3` 取 `artifacts[revision - 1]` 得 KeyError，
Player 崩溃、会话按原因 3 关闭。流送 Scene（正式 Demo / 青岚，`collision_window_radius_tiles` = 1）原本就在基线前只推进
tick，且其 FIFO 由首个窗口 `initialize_stream/2` 初始化，不受影响。回归：`voxim_scene_test.exs`
“join before the initial snapshot: a transaction published before the anchor is carried by the anchor”。

## 2026-10-11 附近公开对话（Hello40）

Global system：`Scene.say(scene, identity, request)` 是玩家与 NPC 共用的接纳入口，返回
`{:ok, speech_map}` / `{:error, reason}`。`SceneServer.Dialogue` 只拥有纯状态规则，状态仍放在
现有 Scene，不新增进程根。参数唯一来源为 `Dialogue.limits/0`：完整 XYZ 的 12 米听觉范围、
最多 512 个 Unicode 字符 / 2048 字节、2 秒间隔、NPC 新话题 5 分钟、连续 NPC 8 句与会话空闲 120 秒。
正文规则及其他模块进度见 [对话设计稿](../../../../../docs/10-active/cross-cutting/2026-10-11-npc-dialogue.md)。

Scene 使用已收到的权威 observation，不向 Player 同步查询坐标；`dialogue_available` 由 Player
投影 Ready、移交、失败与位置状态，不复用只服务 AOI 的 `active`。kind / name 从鉴权角色的
kind / profile 一次保存，随正式移交 cut 保留。每次发言重算听众并检查指定目标；会话参与资格按
完整会话 identity 记录，离场删除，重连不可使用旧会话的听见资格。统一 NPC 的内部定向请求携带目标代次，
Scene 用同一份角色表裁决目标的 ID、代次和范围。代次也进入请求去重凭证。NPC 新起冷却按 cid 保留至到期，
同 Scene 重连不能绕过。Scene 重启及跨 Scene 移交不携带历史对话状态；旧会话号在目标 Scene 明确失效。
`Scene.dialogue_topic_targets/2` 在同一份 Scene 成员缓存上检查新话题冷却、Ready 和听觉距离，返回按角色 ID 与代次排序的目标。
AOI 可以复制邻区人物。发言目标来自本 Scene 的可用成员，提交时 `Scene.say/3` 再按当时的权威位置和身份裁决。
空间查询由交互的 owner 筛选，执行另行接纳，这里沿用 [Epic Smart Objects 的运行时查询与使用流程](https://dev.epicgames.com/documentation/en-us/unreal-engine/smart-objects-in-unreal-engine---overview#runtime-flow)。

同身份只缓存最近一次请求及结果，同时保留请求高水位。同号不同内容拒绝，旧号拒绝；原结果重放
不广播、不产生新轮次。去重在角色身份接纳后执行，Ready 等业务拒绝也会缓存，因此调用方再次发言
必须分配新 request_id。只有服务端创建的 Speech 发往所有当前听众（含本人）的可靠 control 出口，
事件内接收者 identity 各自设置，Scene 不编码 wire。

依据 [Erlang 信号顺序](https://www.erlang.org/doc/system/ref_man_processes.html)，不同发送者的请求
由一个 Scene 串行生成会话内 turn，随后由同一 Scene 按此顺序发给各听众；不承诺 LLM 理解或答应。
空闲退休使用 OTP [定时器](https://www.erlang.org/doc/apps/erts/erlang.html#start_timer/3)，以单调时钟
算期限；带 timer ref 的到期消息避免已取消计时器的迟到消息替换当前计时器。系统时间只作为
Speech 的 `at_ms` 展示时间。定时器不依赖下一条发言或移动 tick，Scene 自行维护其生命周期。

```mermaid
flowchart LR
  Player[Player 权威观察] --> Scene[Scene 成员与 Dialogue 状态]
  Gate[玩家 Gate / NPC Body] -->|say| Scene
  Scene -->|Speech 有序可靠 control| Listeners[本次 XYZ 范围听众]
  Timer[Scene 自有到期消息] --> Scene
```

观察：`Scene.observe/1` 的 `dialogue` 包含 `active_conversations/accepted/rejected/replayed`。
`voxim-scene-v1` 结构化日志的 `dialogue.result` 包含 request、speaker、target、结果和听众数量；
`dialogue.speech` 每名听众一行，包含完整 Speech、receiver_id/receiver_epoch、request_id、
speaker_observation_tick，以及 Scene 的 server_tick 裁决水位，可逐笔核对发送与接收。

Test-only：`dialogue_test.exs` 用受控时钟证明文本、三维距离、限频、轮次、身份、去重及到期边界。
`dialogue_scene_test.exs` 用真实 Scene/Player/NIF、公开 join/Ready/移动输入与正式 Outbound，
证明近远听众、新话题目标的 Ready 与冷却边界、并发顺序、离场重连、移交拒绝和无后续发言的主动退休；canonical 快照与 BodyStore
是每次测试独占替身，计时器测试仅读取真实 timer ref 并提前交付到期信号，不注入角色/对话状态。
这些测试不证明 QUIC、真实模型或客户端 UI。扩大到既有 Scene/Player 两个测试文件的理由是新增了
共享 observation 投影与 Scene 生命周期状态，需要检测移动/Ready/重连行为受到的直接影响。

根目录命令：
`mix test --no-start apps/scene_server/test/scene_server/dialogue_test.exs apps/scene_server/test/scene_server/movement/dialogue_scene_test.exs apps/scene_server/test/scene_server/movement/voxim_scene_test.exs apps/scene_server/test/scene_server/movement/voxim_player_test.exs`。
本次红/绿原始日志位于 `.demo/observe/npc-dialogue-20261011/scene/`；当前结果 40 项通过，其中新增
9 项。客户端与真实 NPC 自主交谈的验收仍由总体设计稿记录，不能以这些组件测试代替。

## 角色作用的投递与许可（2026-10-15）

Global system：工具冲击与投射物热经同一入口 `Player.receive_effect/2`，目标 owner 统一去重、复核生命代次／会话身份／owner 状态与作用许可，回执 `effect_receipts` 随身体存档（版本 3，兼容读取版本 2 的投射物收据）与 Scene 移交，复活不清空。作用许可只在 `MmoContracts.Harm` 判断（魔法 v2 切片 6 由 `SceneServer.Movement.Harm` 迁入 mmo_contracts，World 的驱散脉冲同用一份规则），候选筛选、投射物扫掠、目标提交与 World 的魔法干预共用；当前语义仍是显式战斗范围。进入身体的热只经 `absorb_heat` 累计，投射物与 World 接触热共用。分层依据见 Voxim `Docs/Combat-Action-Design.md` §1.1；接触热仍走 World 的 `{:body_heat}` 通量路径，未带来源、不查许可。

2026-11-01 候选整合：`effects-layer@b65b1904` 与启动短命任务、World 授权、可读性三分支一起从 `master@0dcb1457` 正常 merge，未移动 master、未部署。角色作用许可仍只归 `Harm`，不与 `VoxelRegion.Access` 的 World 写权限混合；保留当前 Player 三张移交字段清单 SSOT，仅把 `body_hits/projectile_hits` 替换为 `effect_receipts`。Snapshot v3 是身体持久化格式，不是 Session/Voxel wire 变更；v2 只迁移已有投射物收据，不凭空恢复旧版未保存的工具回执。依据沿用本节既有作用设计与唯一 owner 合同，不新增玩法或备用入口。

本轮最小证明范围：先在合入前用正常 Mix 入口记录陈旧目标被接受、工具回执冷恢复后二次扣伤的两个红反例；合入后复用 `tool_action_test`（目标回调，不冒充完整链路）与 `body/snapshot_test` 的 v2/v3 小例，并在 `revive_relocation_test` 的真实 seal/import 用例增加正常 `receive_effect` 接纳、cut/新 owner 收据保留、重投不改身体断言。该真实 Scene/Player/NIF 接缝使用独占身体存储与 World 替身，不需 PostgreSQL，不等价于 `p0_body_lifecycle_test` 的真实 PostgreSQL 崩溃恢复；本轮不运行后者，也不声称玩家链路/性能/部署已验收。命令、原生退出码、版本与剩余旧失败见 `.demo/observe/integration-20261101/server/REPORT.md`。

2026-11-02 Interaction targeting（Global system，实跑/视觉验收另记）；2026-11-03 增量 3 改为“战斗招式不伤体素”（设计 `Docs/Interaction-Targeting-Design.md` §6.3、§6.4，Hello 43）。
- 非 `precise` 工具即战斗招式：工具 22 `object` 单体段、工具 23 `direction` 范围段，都只走 g6 判定区；精确射线路径（g0–g3）与 g5 人物射线攻击拒绝它们（`invalid_tool`／`stale_or_forbidden_target`），g5 探测（action 0）不变。
- 目录是形状/频率/朝向唯一来源：球心 `authority.eye + bearing * area_offset_m`（`bearing` 为请求方向投影到水平面后归一化，俯仰丢弃），半径 `area_radius_m`，出招水平朝向上限 `aim_max_deg`（客户端转身与服务端复核共用）。所有非 `precise` 工具都须带 `body_impact`。
- World（`VoxelRegion.World.AreaTool`）顺序：朝向复核（水平朝向对已确认 yaw，超限或近乎竖直 `{:error, :facing}` 且不消耗频率）→ 本工具 GCRA 一次 → 在提交前快照里判人物胶囊遮挡。体素只遮挡，不投递任何体素损伤、无新事务。g6 闭包只含眼点射程区域。
- 遮挡与 g5 人物射线共用 `World.Tools.body_occluded?/4`：宏格、微格、构件和附件面挡；液体透明（同精确工具对非相变工具）；线附件无厚度不挡。
- 候选由 Scene 冻结并带 `Harm.permitted?` 标记；单体段在区内可见且可作用者中按 `AreaTool.select/3` 选一个：g6 提示 `{id, 生命代次}` 只选它；同 id 异生命代次剔除不替补；否则选判定中心到胶囊轴段最近者（同距 id 升序）。范围段作用全部可见可作用对象，每段每对象一次。
- 结果：区内无人 `{:area, seq, []}`（打空，已接纳）；区内有人但全都不可作用 `combat_not_permitted`（频率已消耗）；提交时 `receive_effect` 全部拒绝返回首个拒绝；Scene 关闭战斗 `combat_not_permitted`（不调 World、不消耗频率）。
- 频率按“角色 × 工具”各一份（§6.2 技能独立冷却）；同一工具打人／挖地仍共用。
验证：`apps/voxel_region` 下 `mix test --no-start test/area_tool_world_test.exs`，`apps/scene_server` 下 `test/scene_server/movement/tool_action_test.exs`；不替代 QUIC、双客户端输入、表现或性能验收。

## 2026-11-24 传送回出生点（NPC 原子 `teleport_to_spawn`）

Global system：`Player.teleport_to_spawn/4` 是“传送回会话出生柱”的角色 owner 入口，只给 NPC（Body 调用；没有玩家线协议）。
与施法 / 信标 / 分选共用动作槽与防重放序号（`client_intent_seq`），但**不经 World**（不写世界、不花材料，非流送 Scene 也可用）：

```mermaid
sequenceDiagram
  participant B as NPC Body
  participant P as Player
  B->>P: teleport_to_spawn（异步）
  P-->>B: 立即拒绝：dead / cast_too_soon / invalid_state / {teleport_cooldown, 可再用 Unix ms}
  Note over P: 读条 10 s（Process.send_after），离开起点 > 0.25 m 回 teleport_moved
  P->>P: 放行：记冷却起点，relocate(state, probe, :teleport)（死亡复活同一落点与流程）
  P-->>B: Relocate 生效的那个 tick：{:ok, %{from, to, apply_tick}}
```

- 条款只在 `Player.teleport_terms/0`（读条 10 s、冷却 1 游戏小时、打断 0.25 m），NPC 原子说明按它插值。冷却按游戏钟
  （`MmoContracts.WorldTime`，70 分钟一日下为现实 175 s），从放行时刻起算。
- **已知限制**：冷却起点 `teleported_at_us` 只在本 Player（随 Scene 移交带走，`@carried_fields`），会话重建（Body 重新 claim）后清零。
- 瞬移事件 `revive_relocate` / `revive_relocated` 带 `reason`（`death` / `beacon` / `teleport`）；另有 `teleport_channel`、
  `teleport_depart`、`teleport_rejected`（原因）。读条打断沿用 `cast_cancelled` 事件。
- 决策稿：`docs/10-active/cross-cutting/2026-11-24-npc-route-and-teleport-decision.md` §5.5。验证：`apps/scene_server` 下
  `mix test --no-start test/scene_server/movement/teleport_to_spawn_test.exs`（非流送 / 流送落点、冷却、打断、死亡、事件字段）。

## 2026-11-25 PlayerWire 纯协议与窗口几何投影

`SceneServer.Movement.PlayerWire` 承接原 `Player` 中的无状态纯投影：`window_domain/1`、`property_box/1`、`property_batch/4`、`canonical_bootstrap/5`、`collision_window/6`、`collision_applied/5`、`relocate/3`、`body_state/2` 与 `body_contact/4`。不新增进程或可变状态，所有时序、发送顺序与状态所有权仍归唯一 owner `Player`。验证：`apps/scene_server` 下 `mix test --no-start test/scene_server/movement/player_wire_test.exs`（`:t0`）与 `voxim_player_test.exs`。

## 2026-12-03 全服权威世界钟与天气同步（Hello 56）

Global system：`Scene` 在 `init/1` 紧邻采样移动时钟锚点（`monotonic` + `ServerTime.server_us/0`）后，非阻塞加入本地 `:pg` 组（默认 `:voxim_weather_pg`）并 `Process.monitor(pg_scope)`（scope 重启后延迟自愈重入），由主节点 `VoxelRegion.Weather` 的 `:pg.monitor` 在同一条有序消息流上推送初始与后续 `{:weather_update, clock, frame}`，不在 `Scene.init` 内做阻塞跨节点 RPC。
- 世界钟与天气正交解耦：人类玩家（`kind == 0`）在登录锚定（`SessionStart` → `CanonicalBootstrap` → `TimelineFence` → `BodyState` 之后）与跨 Scene 移交激活时，必经有序 `:control` 流下发 `Session.WorldClock`（取自 `WorldTime.configured/0`）；有天气帧时随即下发 `Session.WeatherFrame`；在线期间收到天气更新广播时转发在线人类玩家（`WorldClock` 仅变更时重发）。NPC（`kind == 1`）不走线协议，由 `NpcServer.Runtime` 无锁直读 ETS。
- 设计与验证：`docs/10-active/cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md`；测试 `apps/scene_server/test/scene_server/movement/weather_sync_test.exs`。
