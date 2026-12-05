# 服务端内存驻留、热域稳态卸载与扩容正交整改（决策稿，2026-12-03）

> 分类：全局系统功能（体素世界运行时、页驻留、热模拟与连接边界）。
> 状态：**用户已批准按“第一档 + 第二档方案 A”实施（2026-12-03），分 4 个正交切片推进。**
> 关联真相源：
> - 三方对抗审查结论（Gemini + `gpt-6.2-astra max` + `claude-opus-5-5 xhigh`）：2026-12-03
> - 系统正交与自维护不变量纲领：[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - 共同测试设计规则：[`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)
> - 既有分页决策：[`2026-10-24-world-region-paging/continuous-world-decision.md`](2026-10-24-world-region-paging/continuous-world-decision.md)
> - 天气一期决策（P3 走阶梯环境纪元）：[`2026-11-26-server-authoritative-weather-and-clock-design.md`](../cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md)

---

## 1. 问题根因与设计目标

扩大地块范围前，经三模型对抗式源码审计确认，生产“走路/热模拟后内存只增不减、依赖每日重启”的真实根因如下：

1. **生产页退休全局硬阻退**：`VoxelRegion.World.Thermal.residency_dependencies/1` 对 `GeneratedStore` 直接返回 `{:error, {:natural_activity_unregistered, VoxelRegion.GeneratedStore}}`，导致 `Residency.maintain/1` 永不调用 `Pages.retire/2`。
2. **走路主增长项（`state.decoded` 无界缓存）**：1 Hz `:body_contact`（含 NPC）与 5 s `passive_anima_absorb` 通过 `Canonical.decoded_source/2` 将 ≥575 KB/区的整区解码载荷写入无界 `state.decoded`，绕过字节预算。
3. **热域与驻留的 4 个潜伏缺陷**：
   - `held_cells` 在 `continues? == true` 时钉住只增不删的 `work.domain.cells`（远端有火时局部冷却页无法卸载）；
   - `ThermalWork.geometry` 不裁剪离域格、`ThermalDomain` 槽位与 Rust `Domain`/`Sim` `Vec` 单调增长且只在全局安静时重置；
   - `rebuild_work` 将 `pending` 置为 `nil`，在安静世界投影成全量 `state.damage` 阻退；
   - `work.electric` 与 `Pages.active?/2` 使用宽泛的 `Circuit.candidate?/2`（未充电蓄能石等冷行永久钉页）。
4. **扩容放大与边界项**：
   - `prepare` / `prepare_intent` 将整份 $O(E^2)$ 的 `state.source_state`（含 `store.index`）复制到调用方与并发任务；
   - `config/runtime.exs` 将 `:edit_bounds` 硬绑定到主 Scene 的固定 `l0` 盒而非可独立配置的编辑范围；
   - `page_generation` 解除阻退后成 $O(\text{历史退休页})$ 单调表（且不可直接删键，防旧 token 的 ABA 漏洞）；
   - `state.anima` 过期记录不自动结算清理、`caster_coherence / caster_recipients / quote_admissions` 缺少清理、`PropertyObservation.project/2` 未剥离全局 `:thermal`、Gate 可靠队列 / 移交 Ready / `InputSlots` 未来序号缺少显式上限。

```mermaid
flowchart LR
  subgraph S1["切片 1：缓存、索引与编辑范围正交"]
    DC["World.DecodedCache<br/>字节计权 LRU"]
    SV["GeneratedStore.project_view<br/>按列投影，零全表复制"]
    EB["VOXIM_EDIT_BOUNDS<br/>与固定 l0 盒解耦"]
  end
  subgraph S2["切片 2：热域压紧 + 方案 A 恢复退页"]
    HC["held_cells 只钉当前活节点"]
    TC["ThermalWork / ThermalDomain<br/>增量裁剪与按阈值重编号压紧"]
    PE["pending 实派生 + electric 按真实种子"]
    EP["单调 retire_epoch 替代 page_generation"]
    RA["移除 GeneratedStore 全局阻退哨兵"]
  end
  subgraph S3["切片 3：灵炁归一、收据与广播剥离"]
    AN["过期 anima 同事务入 background_j 删格"]
    RC["离线角色表 / 过期报价 / 已确认收据清理"]
    BT["局部投影剥离全局 :thermal"]
  end
  subgraph S4["切片 4：连接/输入/观测边界"]
    GQ["Gate 可靠出站字节预算 + 移交 Ready 超时"]
    IS["InputSlots 未来序号窗口上限"]
    OB["World.stats 暴露 decoded 字节与热域槽位"]
  end
```

---

## 2. 核心决策与依据（`AGENTS.md §2.2 第 8 条`）

| 决策项 | 采用方案 | 权威依据与工程取舍 |
|---|---|---|
| **D1：`decoded` 有界缓存** | 新增纯模块 `VoxelRegion.World.DecodedCache` 维护 `state.decoded` 的字节计权 LRU（默认 64 MiB，`VOXEL_REGION_DECODED_CACHE_MB`），以 `:binary.referenced_byte_size/1`（沿用 OTP 27 `<= 64B` heap binary 规则）计费 | 依据：Caffeine 加权淘汰与 Erlang/OTP `binary:referenced_byte_size/1` 官方语义。保持 `state.decoded` 仍为纯 map，不破坏既有单测；1 Hz 热路径命中热集零重读，冷探索严格受预算约束；`serve_item` 仍还原，远景浏览不污染 LRU。 |
| **D2：`prepare` 按列投影** | 在 `GeneratedStore.project_view/2` 统一实现列索引按需投影，`WindowSnapshot.source_view/2`、`World` `{:prepare, _}` 与 `{:prepare_intent, _}` 共用（DRY/SSOT） | 依据：Erlang/OTP 进程消息复制语义（发送 map 需深拷至目标进程堆）。仅携带 `missing` / `undecoded` 所需列，避免每次换窗 $O(E^2 \times \text{并发任务数})$ 分配。 |
| **D3：`edit_bounds` 解耦** | 新增 `VOXIM_EDIT_BOUNDS`（`x0,y0,z0,x1,y1,z1`）经 `VoxelRegion.EditBounds.parse_env!/1` 信任边界一次校验；未设时回退到主 Scene `bounds` 保持向后安全兼容 | 依据：系统正交原则——编辑权限范围与固定 Scene `l0` 碰撞世界属于不同变化轴。 |
| **D4：方案 A 解除 `GeneratedStore` 阻退** | 经用户拍板确认：当前生成器无天然热/液体源，未来天气 P3 走阶梯环境纪元通知（[2026-11-26 决策稿](../cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md)）；移除 `thermal.ex:84-85` 的 source 类型哨兵，由真实活动集唯一决定驻留 | 依据：历史 `feat/static-l0-retirement` 重型 26 邻证明索引实测峰值反升 +8.1%；OpenVDB 稀疏活动语义 + 唯一事实源。 |
| **D5：热域驻留与槽位压紧** | ① `held_cells` 只取 `work.cells` ∪ 当前 `domain.table` 活节点足迹；② `rebuild_work` 直接派生真实 `pending` 集合；③ 电路驻留按真实 `Circuit.seeds` + 待清电观测行 + `CircuitGraph.dependencies`；④ `ThermalWork.geometry` 随全量规划裁剪；⑤ `ThermalDomain` 在 `thermal_run == nil and not domain.pending` 且空槽超阈值时重建压紧原生 `ResourceArc` | 依据：`ThermalDomain` 模块契约（次序由 `:gb_sets` 键序决定，槽号仅作身份，同节点集保证求解结果位一致）；Rustler `ResourceArc` 随旧引用释放回收原生 `Vec`。 |
| **D6：单调退休代次替代 `page_generation` 表** | 用单个单调递增整数 `retire_epoch` 替代按页增长的 `page_generation` map，装页 token 比较该整数 | 依据：避免直接删 map 键导致 `Map.get(..., 0)` 的 ABA 漏洞（迟到旧装页覆盖新状态），同时将历史元信息降至 $O(1)$。 |
| **D7：`anima` 记账归一与连接边界** | ① 过期 `anima` 由 World 在合法事务里同步计入 `field_background_j` 再删格（守恒闭合）；② `caster_coherence`/`caster_recipients` 随 `body_detach`/DOWN 注销，`quote_admissions` 仅清超 1s 过期时间戳；③ 局部 `PropertyObservation.project/2` 剥离全局 `:thermal`；④ Gate 可靠出站队列字节预算 + 移交 Ready 截止超时 + `InputSlots` 未来窗口上限 | 依据：`AnimaField` 守恒闭合式 `deviation_j = background + pending_j + rest_shift - taken`；`AGENTS.md §2 #8` 显式失败、不静默丢弃权威帧。 |

---

## 3. 最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

| 切片 | 层次 | 测试文件 | 证伪的契约与反例 |
|---|---|---|---|
| **S1** | 2.1 + 2.2 | `apps/voxel_region/test/decoded_cache_test.exs`、`source_prepare_projection_test.exs` | ① 连续跨多 L0 区投递 `:body_contact` 后 `decoded_regions`/`decoded_bytes` 严格受预算约束，命中不重复读源，`serve_item` 不污染 LRU；② `{:prepare, keys}` 仅返回请求列索引，不含全图其他列；③ `EditBounds.parse_env!/1` 合法解析与非法边界显式失败。 |
| **S2** | 2.1 + 2.2 | `apps/voxel_region/test/thermal_residency_and_compaction_test.exs` + 复用 `residency_required_test.exs` / `page_eviction_test.exs` / `thermal_domain_equivalence_test.exs` | ① A 镇持续有火时，B 镇冷却落盘后可正常退休，不被 `domain.cells` 拖死；② 热前沿游历多处后 `ThermalWork.geometry` 与 `ThermalDomain` 槽位压紧且数值与不压紧位一致；③ `rebuild_work` 后安静世界含普通冷属性行可正常退休；④ 空蓄能石不阻退，有储能种子仍正常保有；⑤ `GeneratedStore` 世界访问后释放观察可正常退页且重入一致；⑥ `retire_epoch` 拒收旧 token 无 ABA。 |
| **S3** | 2.1 + 2.2 | `apps/voxel_region/test/world_memory_hygiene_test.exs` | ① 过期 `anima` 结算删行后 `anima_accounting` 闭合差为 0；② `body_detach` 清理 `caster_coherence`/`caster_recipients`，`quote_admissions` 跨重连保留 1s 内记录并淘汰超 1s 旧键；③ `PropertyObservation.project/2` 剥离全局 `:thermal`；④ `food_receipts` 按确认水位裁剪。 |
| **S4** | 2.1 + 2.2 | `apps/gate_server/test/gate_server/session/quic_connection_bounds_test.exs`、`apps/scene_server/test/scene_server/movement/input_slots_horizon_test.exs` | ① Gate 可靠队列超字节预算显式关闭会话并打结构化日志；② 移交 `:prepared` 超 Ready 截止显式中止；③ `InputSlots` 拒收超出未来窗口的异常 `input_seq`；④ `World.stats/1` 返回真实 `decoded_bytes` 与热域槽位统计。 |

---

## 4. 进度日志

- **2026-12-03**：完成三模型（Gemini + `gpt-6.2-astra max` + `claude-opus-5-5 xhigh`）对抗式源码审查，用户批准按“第一档 + 第二档方案 A”实施；建立本决策稿，启动切片 1。
- **2026-12-03（切片 1–4 全部实现并在 WSL Linux 联合验收通过）**：
  - **S1**：落地 `World.DecodedCache`（默认 64 MiB，`VOXEL_REGION_DECODED_CACHE_MB`）、`GeneratedStore.project_view/2` 按列投影、`VOXIM_EDIT_BOUNDS` 独立配置与校验；`World.stats/1` 暴露 `decoded_bytes` / `decoded_cache`。
  - **S2**：移除 `GeneratedStore` 全局硬阻退哨兵（方案 A）；修复 `held_cells` 只钉活节点、`ThermalWork.geometry` 随全量规划裁剪、`ThermalDomain.sparse?/2` 在 `pending == false` 边界重建压紧、`rebuild_work` 实派生 `pending`/`due`、`Circuit.active_row?/2` 收窄电路驻留与 `Pages.active?/2`、单调 `retire_epoch` 替代无界 `page_generation`（并修正 `window_finished`/`window_geometry` 不因无关远端页退休而废弃本窗口载荷缓存）；`World.stats/1` 暴露 `thermal_domain` 槽位统计。
  - **S3**：新增 `AnimaField.expire/5` 与 `Casting.prune_expired_anima/2` 在切点/`compact` 边界账目安全归一化（`field_background_j` 吸收 `rest - A₀`）；角色 `:absent`/`:DOWN`/`:body_detach` 清理 `caster_coherence`/`caster_recipients`（防旧 PID 误伤新会话）并清理过期 `quote_admissions`（保留 1 s 跨重连窗口）；`food_receipts` 支持 `nil` 墓碑及 `Player` 持久化 `food_cursors` 后回执 `World.ack_food_receipts/3` 退休；`PropertyObservation.project/2` 剥离全局 `:thermal`。
  - **S4**：`QuicConnection` 增加可靠出站字节预算（默认 16 MiB，`reliable_bytes`/`max_reliable_queue_bytes` 进 `:stats`）与移交 `:prepared` Ready 截止定时器（默认 30 s）；`InputSlots` 增加 `max_future_horizon/0`（600 帧）未来序号窗口上限。
  - **WSL Linux（Ubuntu-22.04，OTP 29.1.2 / Elixir 1.20.5）回归证据**：
    - 根 `MIX_ENV=test mix compile`：0 错误；
    - `apps/voxel_region`（15 个测试文件，含 S1–S3 新测试、`access_test.exs`、`anima_world_test.exs`、`thermal_domain_equivalence_test.exs` 600 s 辐射校验、`page_eviction_test.exs`、`residency_*`、`damage_world_test.exs:629`）：**87 passed, 0 failed**；
    - `apps/scene_server`（`input_slots_horizon_test.exs`、`p0_body_lifecycle_test.exs`、`voxim_player_test.exs`）：**16 passed, 0 failed**；
    - `apps/gate_server`（`quic_connection_bounds_test.exs`、`wallet_dispatch_test.exs`、`quic_connection_test.exs --exclude quic_transport`）：**15 passed, 0 failed**。
  - **未触碰 / 残余项**：`state.damage` 的牛顿冷却吸附删除涉及物理模型近似契约，本轮按约定未擅自改动；真实多小时线上 RSS 采样（青岚服长跑 + 扩大地块后对比）待部署到 Linux 运行环境复核。
- **2026-12-03（追加切片：解除 2-Scene 半空间与共享 `l0` 硬编码，泛化至任意 N 区集群）**：
  - `SceneServer.Movement.Authority` 改为广义轴对齐盒 `{{lx, ly, lz}, {hx, hy, hz}}`（外侧开放端点 `:neg_infinity` / `:infinity`），新增纯函数 `shared_face/2`、`derive/2`、`intersect/2`、`disjoint?/2`，支持 1D 条带、2D 网格（含对角邻接）、3D 垂直分层。
  - `SceneServer.Movement.Scene` 保留不可变 `base_travel` 与 `neighbour_boxes`，`connect_neighbour` 改为增量维护全部邻居（不再用单元素列表覆盖），新增 `sync_neighbour_authority/3`。
  - `WorldServer.Movement.connect_neighbours/2` 在双向连边后同步最新权威域给全部邻区，保证多区视图与连边顺序无关；`prepare_transfer/4` 在流送模式（`cut.stream != nil`）下不再强制 `ae.l0 == be.l0`；`WorldServer.Topology` 对全 `peer` 拓扑同样对齐 `origin_us`。
  - **WSL Linux 验证**：
    - `apps/scene_server`（`authority_multi_scene_test.exs`、`transfer_tail_test.exs`、`dialogue_scene_test.exs`、`revive_relocation_test.exs`）：**13 passed, 0 failed**；
    - `apps/world_server`（`multi_scene_cluster_test.exs`、`topology_test.exs`、`voxim_transfer_test.exs`）：**4 passed, 0 failed**。

### 4.2 对抗审查闭环与明确记录的残余风险（2026-12-03 – 2026-12-04）

经 **Gemini + GPT-6.2-Astra (`max`) + Claude Opus 5.5 (`xhigh`)** 多轮对抗审查（Round 1–22，Claude Opus 5.5 已在 Round 22 给出 `APPROVE_WITH_MINOR_NOTES`，Astra 在 Round 1–22 验证全部聚焦测试与 13 项 R20/R21 复现脚本全绿，随后按用户指示补齐最后 2 处 4 行纯数据修复并在 WSL 复验后收口），主要架构与根因修复已全部落地：
1. **QUIC 关闭与大帧配额**：`QuicConnection` 仅在控制流缺失或 `async_send` 立即失败时硬关；控制流空闲或有普通在途帧时均走 `SessionEnd+FIN` 优雅路径并挂 5 s `:force_shutdown` 兜底定时器（且仅控制流的 `send_shutdown_complete` 才取消该定时器）；`max_reliable_queue_bytes` 仅约束排队积压，空闲已开流单条合法大帧直接下发；`reliable_queue_overflow` 以 `Logger.warning` 记录并显式处理全部 claim 错误。
2. **进食收据持久化边界**：`Player.consume_food/2` 仅在 `body_owned and transfer == nil` 落盘后回执 `ack_food_receipts`；`:prepared` 或 `:requested` 阶段记 `food_receipts_unacked`（进 `@carried_fields`），在 `activate` 持久化后补发；非流送 Scene 通过独立 `food_receipt_ref`（不破坏 F26 `authority_ref == nil`）同样支持退休。
3. **热域压紧、冷页重载与长视距**：`ThermalDomain.sparse?/2` 按全量活跃引用槽位（`table ∪ contacts ∪ sights`）判定，健康静止火源不再误触发整域重建；`Thermal.touch_loaded/2` 仅并入热格足迹（不擦除原生求解器步中 `work.hot`）且不把普通冷 HP 行滞留进 `pending`；`Thermal.with_sight_halo/2` 在 `2 * view_range_cells > 64` 时按三维切比雪夫半径覆盖主视线与伙伴二次视线。
4. **灵炁分批暂存与角色缓存所有权**：`Casting.prune_expired_anima/2` 仅归一化已完全驻留页（`Pages.resident?/2`）并跳过 `:mid/:hard`；`World` 通过 `caster_monitors` 监视 `body_coherence` 上报者并拒绝旧 `session_epoch` 覆盖，保证平衡态 NPC / Ready 前崩溃能清理且旧 `body_detach` 永不误删新会话缓存。
5. **DecodedCache 与 InputSlots**：`DecodedCache.payload_bytes/1` 计入 `SkinField` 平面、独立 `bases` 及 VXR9/VXR13 尾部稀疏表；`CoarseRebuild` 走 `DecodedCache.drop/2`；`InputSlots` 绝对缓冲上限随 Gate `transfer_ready_timeout_ms` 自适应（`max(2400, timeout_ticks + 600)`）。
6. **N-Scene 拓扑完备性、单源权威推导与回滚**：
   - 抽取 `Authority.with_neighbour/4` 与 `Authority.without_neighbour/3` 作为唯一权威推导真值源（覆盖同 `l0` `same_l0_neighbour_boxes` + `recompute_travel/2`）；
   - `WorldServer.Topology.validate_streaming_partition/1` 采用精确任意精度 `prev_finite_sample`/`next_finite_sample`（`trunc(x) ± 1`）支持大坐标与 binary64 极值，严格证明流送拓扑形成 ℝ³ 互斥且无空洞划分并强制闭包相接边齐全；
   - `WorldServer.Movement` 采用按调用方区分的 `:global.trans({{__MODULE__, :topology}, self()}, ..., [node()])` 与单调 `publish_gen`，任一节点发布失败时以更高 `rollback_gen` 回滚全部流送 Scene（含异步 FIFO `cast` 兜底）；`Player.boundary/1` 无目标邻居时显式失败退出（`fail(state, 4)`）。
7. **Durable Body 归属与网络分区防脑裂**：
   - `WorldServer.Session` 统一按 `cid` 串行化 `claim`/断线持久化驱逐并异步执行 `commit_transfer`，保留 `characters` / `draining` 与统一 `watch_player/3` + `:nodeup` 重挂监视；驱逐期 `:nodedown` 与 `:noconnection` 显式拒绝脑裂覆写未落盘 `Body`，节点恢复后自动回收；
   - `Scene.handle_cast({:leave, ...})` 走 `drop_durable/3`；`Scene.activate_transfer` 超时时带 200 ms `:DOWN` 栅栏同步终止未激活 `:prepared` Player。
8. **跨区复制回归软态极简设计（减法重构）**：
   - 依 `AGENTS.md §2.2` 极简哲学与自然数据流原则，移除此前在对抗审查中过度堆叠的跨区多跳围栏状态机（删除 `HandoffFence` 及 5 种跨区控制消息），使 `SceneServer.Movement.Replication` 回归 ~290 行清晰软态广播（保留单跳切点桥、`retire_bridge/2`、`remove_neighbour/2` 与 `AOI.frame/1` 单调最新代际聚合），由每 tick 自然收敛呈现状态。

#### 明确记录的残余风险与架构边界（后续独立议题）
1. **快速 2×2 双跳后的延迟 Scene 1 体素编辑断连（#12）**：当前 `GateServer.Session.QuicConnection` 保留既有冻结合同 `quic_connection_test.exs:1210,1248`（仅接受 `{current, pending, previous}` 三个 Scene 标签，拒绝未访问或更早标签）。在 2×2 网格角点快速连续两跳（例如 `1→2→4`，实测 `2→4` 约 131 ms）时，若某条带 Scene 1 标签的延迟体素编辑排队在一条大 Prefab 上传之后才到达 Gate，当前行为是**以 `:unsupported_range` 关闭整条会话**而非仅拒绝单条意图。后续协议迭代应将此类延迟旧标签降级为单条意图显式拒绝或按会话 epoch 校验，而非断开整条连接。
2. **跨重启墙钟回拨下的灵炁瞬时值表示差异（#17）**：`AnimaField` 契约明确规定跨重启墙钟回拨时 `Δt = max(now_us - at_us, 0)` 且归一化删除已吸附记录时将 `rest - A₀` 兑现进 `field_background_j`。若进程在灵炁记录被归一化清理后发生跨重启墙钟回拨，已清理格按静息值求值（例如 `2000 J`），而未清理的退休页记录按旧地标求值（例如 `190 J`），虽每条记录的账目闭合式仍成立，但两者在回拨瞬间存在瞬时值差异。引入跨 `ServerTime` 持久化单调时钟下限属于跨子系统基础设施议题，不在本次内存驻留修复范围内，留作后续独立决策。
3. **Scene 节点永久失联下的 CP 锁出策略**：为防止网络分区脑裂丢弃未落盘 `Body` 状态，`WorldServer.Session` 在 `:noconnection` 下保留 `characters` / `draining` 并在 `:nodeup` 重连后自动回收。若某个 Scene 节点硬件永久损毁且永不以同名重启，该节点上曾活跃的角色会持续拒绝重新登录直到 World 重启；后续运维化应增加显式、带审计日志的 `WorldServer.Session.release_node/2` 运维指令或与 `BodyStore` epoch fence 联动的有界租约。
4. **软态跨区 AOI 呈现边界**：`Replication` 明确按软态视野呈现定位（非权威真值），单跳切点桥覆盖正常移交间隙；在极端多跳（3+ Scene）且跨链路消息严重滞留交错的罕见时序下，观察者视野允许短时闪现并在后续 tick 自然收敛，不再为软态呈现层维护复杂多跳异步围栏。

### 4.3 回归修复：退页无工作集窗口导致信标传送反复冷装（2026-12-05）

- **现象**：`voxim-server:20261205-qinglan`（本稿 S2 解除阻退后首次真正退页）同一打包客户端、同一夹具（4600m / 1.8 CPU）青岚驿 → 如园信标传送：
  请求 → 读条开始 13.1 / 13.4 s（20261204 为 0 s），请求 → 出发 33.5 / 33.7 s（6.86 s），出发 → 落点 49.8 / 50.8 s（17.2 s），客户端加载 60 s 超时后重载。
  证据：`Voxim/Saved/Playtest/release-20261204-qinglan-r2/smoke-20261205/{s1,s2}/server.log`。
- **根因**：`Residency.maintain_now/1` 在最后需求释放的下一次维护即退休页。信标一次传送分三段读同一棵如园实例树（约 1900 行 / 24 MB）：
  `prepare_beacon` 冷装 13.4 s → 0.5 s 后 `voxel_page_retire pages=151` → 读条结束 `commit_beacon` 再冷装 13.5 s → 0.5 s 后再退 151 页 → 目的地窗口再装 18.7 s。
  20261204 及更早镜像因 `natural_activity_unregistered` 全局阻退，世界全量常驻，从未暴露。正常走动中同一 270 / 141 页集合 2 s 内反复退装亦同因。
- **决策与依据**：采用 Denning 工作集模型（P. J. Denning, “The Working Set Model for Program Behavior”, CACM 11(5), 1968：保留最近 τ 内被引用的页以防抖动），
  与 Caffeine `expireAfterAccess` 同类的按空闲时长淘汰。`Residency` 只在页**连续无需求满 τ**（`residency_idle_s`，默认 30 s，大于信标读条 6.86 s 与提交到窗口登记的空档）后退休；
  需求来源与闭包不变，τ 只推迟退休；最早到期时刻由 World 时钟定时器唤醒维护，安静世界也按时收回内存；显式 `maintain_residency/1` 不等窗口。
  内存上界从 O(当前需求) 变为 O(最近 τ 内的需求)，仍满足“常驻 O(活跃区域) + 有界缓存”。
- **信标核心闭包常驻（第二处，可独立回退）**：τ 不覆盖冷目的地的首次装入——如园整树约 13 s，在读条开始前等待；客户端读条与加载
  计时从点击起算，服务端结果晚于客户端出发，客户端改走迟到的视野覆盖与更大的远景请求，加载 60 s 超时。`Beacons.residency_dependencies/1`
  把全部信标核心的出发校验闭包（与 `prepare_beacon` / `commit_beacon` 同一 `Closure.beacon_seeds/2`，含核心所在实例整树）列为常驻需求，
  规模 O(信标数)（当前 2 座；如园约 151 页），远小于 20261204 前的全量常驻。这是驻留策略取舍，需用户确认后随版本发布。
- **验证**：`page_eviction_test.exs` 工作集窗口回归与 `beacon_world_test.exs` 信标常驻回归（均改前红、改后绿）；
  本地 WSL 原生服务端（base = dfed94e0 / fix = 本分支）+ 同一打包客户端信标实跑：
  `Voxim/Saved/Playtest/release-20261204-qinglan-r2/smoke-fix-20261205/`。
  原生同夹具（taskset 2 核）：old = 60b0dc4e 通道 0 s / 出发 6.86 s / 落点 14.5 s / 客户端加载完成 33.3 s；
  base = dfed94e0 13.3 / 33.6 / 34.0 s / 60 s 超时；fix（两处）0 / 6.86 / 16.3 s / 58.3 s（未超时）。
- **未解决（另立议题）**：fix 落点后客户端 ready 仍需 40.9 s（old 17.6 s）。服务端远景服务总量相同（511 次 serve、准备耗时 11–13 s），
  但出发后 serve 吞吐由 old 峰值 30–35 次/s 降为 6–17 次/s，客户端按回包节奏请求；Gate 可靠出站预算无溢出日志。根因见 §4.4（已修）。

### 4.4 回归修复：每次 serve 释放都做全量驻留求值，出发后远景吞吐下降（2026-12-05）

- **根因**：公共 `serve` 每个请求结束时 `release_preparation` → `Residency.request` + `maintain`，每次维护对全部需求 owner
  （观察、准备、热、信标……）重算整树闭包。60b0dc4e 因 `GeneratedStore` 全局阻退在 `required/1` 第一步就返回错误，求值近乎零成本；
  S2 解除阻退后每次求值约 40–60 ms（如园驻留时需求约 1746 页）。
  证据（诊断计时构建，`n-instr1`）：出发后 World 每秒 500–850 ms 花在驻留维护上，维护次数 ≈ serve 次数，
  多于 serve 准备本身（200–300 ms/s）；World 输入排队等待屡见 0.6–1.1 s。peer `ERL_FLAGS` 隔离不在此链路：远景 serve 走主节点 World
  （`ingame_controller.ex` 固定 `voxel_scene_id`）。
- **决策与依据**：采样工作集。需求集合按采样周期 Δ = min(τ, 1 s) 求值（Denning 1968 以采样间隔近似 W(t, τ)；WSClock，
  Carr & Hennessy, SOSP 1981 按周期扫描引用位）。生命周期边界只登记请求，Δ 内合并为一次，由 World 时钟唤醒；采样间隙内开始又结束的
  准备作用域按“引用位”记下需求与释放时刻，下次采样计入，使其页从释放时刻重新计时（逐边界求值时这类短准备从未被观察到存活，反而不重置计时）。
  τ = 0 时 Δ = 0，仍逐边界立即求值。`residency_status/1` 新增 `evaluations` 与 `evaluate_us`。
- **验证**：`page_eviction_test.exs`“采样工作集”：逐边界求值时 10 次 serve 求值 30 次（上限 1）失败；去掉引用位时页在 30 s 退休
  （应 50 s）失败；本修复通过。原生同夹具（同一打包客户端、taskset 2 核、MemoryMax 4600M）：

  | 运行 | 出发 | 客户端落点 | 落点后 ready | 加载完成 | 出发后 serve 峰值 / 511 次完成于 |
  |---|---|---|---|---|---|
  | old `n-old2` / `n-old3` | 6.86 / 6.87 s | 14.5 / 14.9 s | 17.6 / 19.7 s | 33.3 / 35.7 s | 69 / 57 次/s；25 / 27 s |
  | fix（两处，修前）`n-fix3` | 6.86 s | 16.2 s | 40.9 s | 58.3 s | 20 次/s；50 s |
  | fix2（本修复）`n-fix2-1` / `n-fix2-2` | 6.86 / 6.86 s | 17.0 / 16.8 s | 18.3 / 19.2 s | 36.4 / 37.1 s | 44 / 63 次/s；28 / 29 s |

  证据：`Voxim/Saved/Playtest/release-20261204-qinglan-r2/smoke-fix-20261205/{n-instr1,n-fix2-1,n-fix2-2,n-old3}/`。
- **剩余差异（驻留取舍，非吞吐）**：加载完成仍比 old 平均多约 2 s，全部在落点前：目的地碰撞窗口周边页冷装
  （fix2：678 + 383 行、5.8 MB，1.79 + 1.63 s；old 全量常驻，同两轮 `rows=0`，0.10 + 0.04 s）。这是 D4 解除全局常驻的代价；
  若要消除，需把信标落点窗口并入常驻需求（与 §4.3 信标核心常驻同类取舍），待用户决定。
- **同期修正的既有红灯（dfed94e0 即红）**：`voxel_region` 全套 8 例——`page_write_budget` 7 例为手造 World 状态缺 `anima` /
  `quote_admissions`（S3 起 `PageCut.maybe_open/1` 先清理二者），夹具补 World 初始值；`thermal_invalidation:37` 期望仍是 D5④ 之前
  “收缩保留离域几何”的旧契约，按 D5④ 改为手算的休眠热点六邻域重读。另有 13 个 S1–S4 文件未过 `mix format --check-formatted`，已格式化（AST 不变）。
- **同期修正的既有红灯（gate / scene / npc 共 29 例，dfed94e0 即红、60b0dc4e 全绿，均为测试替身／期望落后于本稿已批准契约，产品代码未改）**：
  ① 会话登记处替身仍拦旧 `{:claim, …}`，§4.2 第 7 条起 `WorldServer.Session.claim/5` 发 `{:claim_deadline, …}`（15 s 超时后 `cancel_claim`）——Gate 入场超时关闭连带 `quic_connection_test.exs` 6 例与法术书 2 例、NPC Body 15 例与崩溃域 1 例；
  修好替身后冻结合同 `quic_connection_test.exs:1210`（`{current, pending, previous}` 标签）原样通过。
  ② `:1621` 按 §4.2 第 7 条异步 `commit_transfer` 改为驱动提交回执。③ `body_coherence` 带上报 Player PID（§4.2 第 4 条）。
  ④ 远期 `input_seq` 10000 按 D7④ 未来窗口拒收。⑤ 新 `:food_receipt_ack` 属 Player ↔ World 内部回执，按 NPC 覆盖门禁规则登记排除。

### 4.5 生产证据：青岚 NPC 建造引发同一页集反复退装，玩家施法“等待报价”2–6 s（2026-12-05）

- **现象**：`20261205-qinglan-r2`（07:51 UTC 上线）与 `20261205-qinglan-r3`（08:38 UTC 上线，= `fda167cd`）上，玩家普攻（施法报价，0x82 action 0）
  在客户端停在“施法：等待报价”数秒。服务端 `mmo_edit_ingress` → `voxel_spell_quote phase=quote` 的间隔：11 次中 10 次 2.2–2.9 s、最长 6.2 s；
  报价后施放再等一轮装页。主机资源、网络（服务端测 RTT 72 ms、近 2 分钟零丢包）、Scene 60 Hz tick 均正常。
- **根因（与 §4.3 同一机制）**：4 位拓荒 NPC（`NpcServer.Body` 的 `world_calls`）以约 0.1–1 s 的间隔交替调用公共 `prepare`（每次 `keys=2`，
  整树闭包后同一组 150 页 / 3,325,943 B）；最后一个准备作用域释放后下一次维护即 `voxel_page_retire pages=150`，下一次调用再冷装（解码 4.5–9 s）。
  r2 上 50 分钟内退休 226 次、每 ~5.5 s 一轮；r3 上无真人在线时 8 分钟 48 次退休 / 37 次 ~150 页装载（无人节奏未消除）。玩家报价的射程闭包落在同一组页上，
  随机到达时平均等半个装页周期。App 约 1 核 CPU 即消耗在这一循环的解码上。证据为当次只读诊断（`voxel_page_load_round`、`voxel_page_retire`、
  `residency_status` 采样：空闲需求 observation 175 + thermal 162 = 337 页，150 页只由准备作用域短暂需要）。
- **处置**：工作集窗口 τ = 30 s（§4.3）使 NPC 间隔远小于 τ 的重复准备不再触发退休；采样求值（§4.4）使每次释放不再做全量闭包。
  每页内存实测约 0.1 MB（驻留 312 → 462 页时 World 引用 binary 89 → 103 MB），τ 内多保留的页对 4600m 上限影响可忽略。
  上线树 = `fda167cd`（r3）+ 本分支；五个测试文件的冲突取 `fda167cd` 版（两侧均为同一 `claim_deadline` 替身追赶）。
