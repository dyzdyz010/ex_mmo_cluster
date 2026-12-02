# 10-active · 活跃工作

**正在执行、下一步就做、或让路待恢复**的决策稿与阶段计划。要推进某条主线，先读这里对应子系统的最新决策稿与 resume 指针。

**收录标准**：工作未收口（进行中 / 计划中 / 暂停待恢复），且未被推翻。收口后移入 `20-archive/`；被推翻则移入 `90-obsolete/`。

> **迁移期例外（2026-07-21）**：本层暂留少量 `completed` / `completed-history` / `historical-superseded`
> 执行稿，作为仍在推进的 Voxia 六阶段与 Online/B/C 上位主线的直接证据。它们不表示任务仍在实施；
> 当前状态以每篇 header、`docs/00-current-truth/` 与本索引说明为准，待上位主线归档清扫时一并迁入
> `20-archive/`。

> 体素主线阶段总览见 [`cross-cutting/voxel-server-authority-phase-overview.md`](cross-cutting/voxel-server-authority-phase-overview.md)。

> 上层文档地图见 [`../README.md`](../README.md)。下方按子系统分组索引。

## 索引

### cross-cutting

- [`_session-handoff.md`](cross-cutting/_session-handoff.md)
- [`2026-04-14-框架底座与业务解耦架构方案.md`](cross-cutting/2026-04-14-框架底座与业务解耦架构方案.md)
- [`2026-04-14-文档完善执行计划.md`](cross-cutting/2026-04-14-文档完善执行计划.md)
- [`2026-04-15-游戏内容主流程框架化方案.md`](cross-cutting/2026-04-15-游戏内容主流程框架化方案.md)
- [`2026-06-23-loop-and-zone-scale.md`](cross-cutting/2026-06-23-loop-and-zone-scale.md)
- [`2026-06-26-genesis-initiative-direction.md`](cross-cutting/2026-06-26-genesis-initiative-direction.md)
- [`2026-07-14-voxia-client-offline-mock-closure-design.md`](cross-cutting/2026-07-14-voxia-client-offline-mock-closure-design.md) — Voxia 网络无关客户端功能六阶段总纲；阶段 2 已完成，阶段 3 设计就绪但先等待 Far LOD 材质语义修复
- [`2026-07-14-web-bevy-client-archive-policy.md`](cross-cutting/2026-07-14-web-bevy-client-archive-policy.md) — Web / Bevy 逻辑归档策略
- [`2026-07-14-web-bevy-client-archive-implementation-plan.md`](cross-cutting/2026-07-14-web-bevy-client-archive-implementation-plan.md) — 归档客户端默认路径关闭计划
- [`2026-07-18-voxia-industrial-code-review-and-remediation-design.md`](cross-cutting/2026-07-18-voxia-industrial-code-review-and-remediation-design.md) — Voxia R0–R6 无行为变化工业治理总纲
- [`2026-07-18-voxia-r0-contract-gates-implementation-plan.md`](cross-cutting/2026-07-18-voxia-r0-contract-gates-implementation-plan.md) — R0 合同与结构门禁执行稿
- [`2026-07-18-voxia-r1-runtime-snapshot-presenter-implementation-plan.md`](cross-cutting/2026-07-18-voxia-r1-runtime-snapshot-presenter-implementation-plan.md) — R1 统一根 snapshot/presenter 执行稿
- [`2026-07-18-voxia-r2-cli-router-handlers-implementation-plan.md`](cross-cutting/2026-07-18-voxia-r2-cli-router-handlers-implementation-plan.md) — R2 CLI 目录路由与领域 handler 执行稿
- [`2026-07-18-voxia-r3-json-runtime-config-implementation-plan.md`](cross-cutting/2026-07-18-voxia-r3-json-runtime-config-implementation-plan.md) — R3 JSON 与冻结运行时配置执行稿
- [`2026-07-18-voxia-r4-world-actor-role-separation-implementation-plan.md`](cross-cutting/2026-07-18-voxia-r4-world-actor-role-separation-implementation-plan.md) — R4 WorldActor 角色与 legacy probe 分离执行稿
- [`2026-07-18-voxia-r5-transport-facade-componentization-implementation-plan.md`](cross-cutting/2026-07-18-voxia-r5-transport-facade-componentization-implementation-plan.md) — R5 Transport façade 组件化执行稿
- [`2026-07-19-voxia-r6-pawn-controller-and-doc-closeout-implementation-plan.md`](cross-cutting/2026-07-19-voxia-r6-pawn-controller-and-doc-closeout-implementation-plan.md) — R6 Pawn controller 与文档收口执行稿
- [`2026-07-21-voxia-phase2-phase3-world-occupancy-and-prefab-runtime-design.md`](cross-cutting/2026-07-21-voxia-phase2-phase3-world-occupancy-and-prefab-runtime-design.md) — 阶段 2/3 世界占用总设计；阶段 2 已完成、阶段 3 后续
- [`2026-07-21-voxia-phase2-macro-voxel-interaction-implementation-plan.md`](cross-cutting/2026-07-21-voxia-phase2-macro-voxel-interaction-implementation-plan.md) — 已完成并终审的阶段 2 普通宏格交互执行稿
- [`2026-07-21-voxia-phase3-prefab-world-runtime-implementation-plan.md`](cross-cutting/2026-07-21-voxia-phase3-prefab-world-runtime-implementation-plan.md) — 下一阶段 Prefab 世界 runtime 实施计划
- [`voxel-server-authority-phase-overview.md`](cross-cutting/voxel-server-authority-phase-overview.md)
- [`2026-09-21-npc-unified-interface-design.md`](cross-cutting/2026-09-21-npc-unified-interface-design.md) — NPC 统一接口层（Body/Brain、全部动词、寻路、跨 Scene 移交、长期记忆、Jev 调度、放置溯源）；已实施，现状与后续见 §0
- [`2026-11-12-npc-architecture-overview.md`](cross-cutting/2026-11-12-npc-architecture-overview.md) — NPC 总纲：规划（LLM）→ 选择（Jev）→ 执行（行为树）的控制链、Life + Hindsight 的共享心智快照、经历回路与薄片顺序；概念稿，待确认。交接见 [`2026-11-11-npc-coordination.md`](cross-cutting/2026-11-11-npc-coordination.md)
- [`2026-11-11-npc-jev-decision-research.md`](cross-cutting/2026-11-11-npc-jev-decision-research.md) — NPC 决策里的 Jev：LLM／代码／Jev 三分、top1 即选择、两段式人格卡（标准特质 + 自由文本）、接入约束；离线实验已完成，运行时未接入
- [`2026-09-21-prefab-macro-cells-design.md`](cross-cutting/2026-09-21-prefab-macro-cells-design.md) — Prefab 里的宏格（VXPD v3，宏格 = 隐式叶子、归属表、对齐、造价与溯源）与 Prefab Designer 内核；已定方向，未实施
- [`2026-10-07-character-capability-library.md`](cross-cutting/2026-10-07-character-capability-library.md) — 角色能力函数库（统一执行入口 Intent、能力库 Abilities 与 LLM / 行为树投影、NPC 补齐、gather + Settler 行为树、NPC 施法）；2026-10-08 设计定稿，I1 实施中
- [`2026-10-29-npc-motion-hast-sec-evaluation.md`](cross-cutting/2026-10-29-npc-motion-hast-sec-evaluation.md) — NPC 动作表现调研：HAST-SEC 实为动捕片段检索、不引入；会商业化、先走跑后交互；Motion Matching 走跑进入隔离 probe，Control Rig IK 交互与离线生成未批准
- [`2026-11-10-player-telemetry.md`](cross-cutting/2026-11-10-player-telemetry.md) — 玩家使用遥测：Gate 把 `session_start` / `session_end` / `first_edit` 追加进 `auth_audit`，供 D1/D7 留存、时长与注册漏斗统计；已实现，未部署

### field-emergence

- [`2026-05-14-phase7-field-kernel-architecture.md`](field-emergence/2026-05-14-phase7-field-kernel-architecture.md)
- [`2026-05-16-phase7-local-field-runtime-roadmap.md`](field-emergence/2026-05-16-phase7-local-field-runtime-roadmap.md)
- [`2026-05-16-phase8-physical-phenomenon-system-architecture.md`](field-emergence/2026-05-16-phase8-physical-phenomenon-system-architecture.md)
- [`2026-05-19-prefab-field-participant-projection.md`](field-emergence/2026-05-19-prefab-field-participant-projection.md)
- [`2026-10-16-structural-stress-and-collapse-direction.md`](field-emergence/2026-10-16-structural-stress-and-collapse-direction.md) — 结构应力与建筑/地形塌方、蓝图结构约束；方向稿，全局最低优先级，未实施

### infra

- [`2026-04-07-增量迁移计划.md`](infra/2026-04-07-增量迁移计划.md)
- [`2026-04-10-传输协议现状与后续规划.md`](infra/2026-04-10-传输协议现状与后续规划.md)
- [`2026-04-10-gate_server协议补全计划.md`](infra/2026-04-10-gate_server协议补全计划.md)
- [`2026-07-08-docs-restructure-design.md`](infra/2026-07-08-docs-restructure-design.md)

### movement-sync

- [`2026-04-13-移动同步-vNext-后续缺口清单.md`](movement-sync/2026-04-13-移动同步-vNext-后续缺口清单.md)
- [`2026-04-20-移动同步-路线C-实施计划.md`](movement-sync/2026-04-20-移动同步-路线C-实施计划.md)
- [`2026-04-20-移动同步扩展设计.md`](movement-sync/2026-04-20-移动同步扩展设计.md)
- [`2026-05-24-server-authoritative-voxel-collision-plan.md`](movement-sync/2026-05-24-server-authoritative-voxel-collision-plan.md)
- [`2026-11-04-momentum-contact-design.md`](movement-sync/2026-11-04-momentum-contact-design.md) — 动量、接触与角色操作的唯一当前设计入口；切片 1–3 架构与功能口径已定稿（2026-11-25），暂不实施（已同步登记于 Voxim `Docs/R8/plan.md` §6）
- [`2026-11-04-momentum-contact-research.md`](movement-sync/2026-11-04-momentum-contact-research.md) — 研究证据与候选方案保留稿；方向已确认，当前设计与待定边界转由正式设计维护，未实施

### voxel-authority

- [`2026-10-24-world-region-paging.md`](voxel-authority/2026-10-24-world-region-paging.md) — 世界真值按 L0 区域分页（单写者、脏页检查点、只读日志后缀启动、常驻集＋ticket、去全表扫描、协议 42 只发窗口内非默认状态）；草稿待批
- [`2026-10-23-world-memory-compaction.md`](voxel-authority/2026-10-23-world-memory-compaction.md) — 如园迁入后 World 常驻内存收紧（拼装件定义二进制、安装世代盒戳／协议 42、条件项 D2／D4）与实测基线
- [`2026-08-24-worldgen-v2-3d-density-materialization.md`](voxel-authority/2026-08-24-worldgen-v2-3d-density-materialization.md) — 服务端 migration WorldGen 与 Voxia 本地 Mock 的独立 canonical XYZ 材质体、首个三维 cheese-cave 切片及验收边界
- [`2026-06-17-unit-morphology-and-surface-element-layer.md`](voxel-authority/2026-06-17-unit-morphology-and-surface-element-layer.md)
- [`2026-06-27-订阅活性根因-连接驱动正交修复设计.md`](voxel-authority/2026-06-27-订阅活性根因-连接驱动正交修复设计.md)
- [`2026-06-28-权威体素唯一事实源-噪声降为migration.md`](voxel-authority/2026-06-28-权威体素唯一事实源-噪声降为migration.md)
旧 baseline/streaming 与 WorldGen v1 计划已移入 [`../20-archive/voxel-authority/`](../20-archive/voxel-authority/)；其中 XZ/2.5D 窗口形状不再是当前契约。

### voxel-far-field

- [`2026-09-02-voxim-region-payload-and-overlay-log-design.md`](voxel-far-field/2026-09-02-voxim-region-payload-and-overlay-log-design.md) — Voxim R6 数据链路决策稿：2^L region 载荷（全 level 同形）+ 全局 seq overlay 日志 + 客户端 L4+ 远景资产 / L0–L3 LRU 缓存（2026-09-03 实测修订：表皮场占载荷 96%） + 世界级事件的 region 替换；修订 7 m page 与 ChunkSnapshot 近窗形状，不改投影路线
- [`2026-07-26-voxia-hole-free-near-far-presentation-implementation-plan.md`](voxel-far-field/2026-07-26-voxia-hole-free-near-far-presentation-implementation-plan.md) — 已确认设计的 TDD 执行稿；按共同 Patch 管线补全真实 boundary、精确版本交接、renderer transaction、完整 XYZ 移动安全门与三维实跑
- [`2026-07-26-voxia-hole-free-near-far-presentation-design.md`](voxel-far-field/2026-07-26-voxia-hole-free-near-far-presentation-design.md) — 当前 Near/Far 无空洞修复决策；补全真实 boundary 几何、精确版本交接、renderer fence、全空气 Near 与完整 XYZ 3-chunk 移动安全门
- [`2026-07-12-pure-3d-voxel-shell-migration.md`](voxel-far-field/2026-07-12-pure-3d-voxel-shell-migration.md) — 唯一现役体素窗口 / 远景壳上位主线；A8/A10 的跨 LOD 外露材质语义与阶段 3 RuntimeMock 已完成，Online provider 与 B/C 未开始
- [`2026-07-12-a10-cancellable-incremental-voxel-shell-streaming.md`](voxel-far-field/2026-07-12-a10-cancellable-incremental-voxel-shell-streaming.md) — A10 客户端执行证据；唯一根、source identity、本地 request provider、增量链、full oracle、三轴 route 与 presentation transaction 已通过，不代表 live LOD material id 已通过
- [`2026-07-23-far-lod-surface-material-semantic-repair.md`](voxel-far-field/2026-07-23-far-lod-surface-material-semantic-repair.md) — 当前客户端阻断项；记录粗 LOD 中心采样漏掉薄表层的证据、canonical reducer 边界、观察面、测试矩阵与下一会话顺序
- [`2026-07-14-a10-uncommitted-code-audit.md`](voxel-far-field/2026-07-14-a10-uncommitted-code-audit.md) — 跨机合并前的 A10 代码审计与 S1b-1 边界证据
- [`2026-07-18-voxia-authority-window-streaming-overdue-design.md`](voxel-far-field/2026-07-18-voxia-authority-window-streaming-overdue-design.md) — 阶段 1 权威窗口后台流送与超期恢复设计
- [`2026-07-18-voxia-authority-window-streaming-overdue-implementation-plan.md`](voxel-far-field/2026-07-18-voxia-authority-window-streaming-overdue-implementation-plan.md) — 权威窗口后台流送执行稿
- [`2026-07-21-voxia-far-render-governance-design.md`](voxel-far-field/2026-07-21-voxia-far-render-governance-design.md) — 已完成的 RG0–RG6 远景渲染治理设计与 closeout
- [`2026-07-21-voxia-far-render-governance-implementation-plan.md`](voxel-far-field/2026-07-21-voxia-far-render-governance-implementation-plan.md) — RG0–RG6 远景渲染治理执行证据

旧 XZ tile column、VHI/heightmap、finite-Y、近远交接与 VLOD 阶段稿已移入 [`../20-archive/voxel-far-field/`](../20-archive/voxel-far-field/)；只保留历史证据，不得作为当前设计。

- [施法前摇与移动约束（Hello34）](movement-sync/2026-09-29-cast-actions.md)：当前动作 owner、工具互斥与验证入口。
