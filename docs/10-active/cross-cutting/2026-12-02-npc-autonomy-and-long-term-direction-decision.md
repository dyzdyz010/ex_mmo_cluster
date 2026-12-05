# NPC 自驱运行、长期方向（`boot.roles` + `concerns`）与安全护栏决策稿（2026-12-02）

> **分类**：NPC 四层心智自驱与长期规划演进决策稿（`AGENTS.md` §3.8）。
> **状态**：**用户已批准方向并授权先推进实施（2026-12-02）**；**P0-1（安全护栏 + F-2 #3 缺陷修复）**、**P0-0（24 游戏小时无委派基线）**、**P0-2（自然回顾请求 `:review`）** 与 **P0-3（`boot.roles` + `store.concerns` 薄栏与 L2 `for:` 履职派生）** 均已完成实现与单测验收；下一步按评估方案决定是否先补同坐标 `:stuck` 退避与复测脚本修补后重跑同口径 24 游戏小时对照。
> **上位文档**：
> - 四层总框架稿 [`2026-11-25-npc-four-layer-framework-decision.md`](2026-11-25-npc-four-layer-framework-decision.md)（F-1–F-13）
> - 白天空档机理与离线证伪稿 [`2026-12-01-npc-daytime-gap-decision.md`](2026-12-01-npc-daytime-gap-decision.md)
> - 产品化与唯一能力表稿 [`2026-12-01-npc-productization-and-capability-ssot-decision.md`](2026-12-01-npc-productization-and-capability-ssot-decision.md)
> - 花费额度决策稿 [`2026-11-18-npc-spend-budget-decision.md`](2026-11-18-npc-spend-budget-decision.md)
> - 测试设计规范 [`../../../../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 一、背景与联合评估结论

2026-12-02 联合架构评估（Gemini + Claude Opus 5.5 经独立代码/文档审查与两轮交叉质询达成完全一致）得出三项核心结论：

1. **保留四层骨架（L0–L3），不推翻、不另造 L4 / HTN / 第二计划真值**。
2. **前几轮压测的盲区与产品双峰失效**：别墅/演武场/soak 均由外部 QUIC 委派 + 短窗口（49s–9min 墙钟 ≈ 20–216 游戏分）撑出；产品 `MindCore` 在无人委派时存在**双峰失效**：
   - **峰 A（整段沉默）**：存在未来 `waits_for_time` 日程时 `QueueView` 的 `plan_empty?` 恒假，完成帧在 `Brain.MindCore` 硬编码 `judged: true` 不进 Jev，产品里思考仅在 `sleep_until` 触发（未移植 H-5 4 小时按时投递）；
   - **峰 B（空转烧钱，违反 F-6）**：`plan_empty` 无进展判据误用 `store.version`（只写日记即清退避）、退避封顶仅 30s，且 `DeepSeek.check_spend_gate(:outer, _)` 恒返 `:ok`，自发表思考车道缺乏 `SpendBudget` 闸门。
3. **长期规划与可控岗位统一解法**：
   - 代码核实 `QueueView` 的 `children_done` 会把第一阶段做完的 L2 项目根立刻判入终态 `:done`，且 `Accept.check_parent` 遗漏自然终态父节点拦截（违反 F-2 #3）；常驻岗位（守卫/掌柜）本无终态，不得强行与一次性 L2 执行节点共用抽象（`AGENTS.md` §2.2 #2）。
   - 复用 `Store.named_regions/1`（`boot.regions` + `regions_noted`）既有模式：**`boot.roles`（写者 `:boot`，策划可控、不可关闭）+ `store.concerns`（写者 `:accept`，自生方向/承诺/副业）**，同时覆盖“纯自驱居民”与“必有人当的可控岗位活人”，零第二写者、零第二计划真值。

---

## 二、总体闭环与分期路线

```mermaid
flowchart LR
  IN["L3 里思考（入睡 + P1 恢复 H-5 按时投递）<br/>只读 Hindsight 心智模型 & concerns"] -->|"写结构化 understanding（4 小节）<br/>不写计划 / 不写 concerns（守 U-17）"| M[("Store（单写者）<br/>boot.roles · concerns · understanding · tree")]
  M -->|"P0: understanding + roles/concerns<br/>P1: + 情绪/信任/people_known"| OUT["L3 表思考<br/>① 醒来/不眠日界/冷启动回顾（P0-2）<br/>② 有界 plan_empty · stuck · slot_open（P0-1）<br/>③ 外来 stop_and_think（不挡玩家来话）"]
  OUT -->|"单写者经 Accept 维护 concerns<br/>并拆解今明 L2 执行节点"| M
  M --> L2["L2 决策循环（QueueView / Decide）"]
  L2 --> L1["L1 单执行槽"] --> L0["L0 权威（Body / World）"]
```

### P0（决定自驱生死与安全护栏，严格按序）

| 阶段 | 决策项 | 核心契约与不变量 |
|---|---|---|
| **P0-1**（本批先落地） | **安全护栏与 F-2 #3 缺陷修复** | ① `DeepSeek.check_spend_gate(:outer, opts)` 仅闸控**自发表思考**触发（`:plan_empty` / `:stuck` / `:review` / `:idle_gap`），玩家来话触发的 `:stop_and_think` 与 `:slot_open` 恒放行；`Registry.brain("mind_core", _)` 注入 `spend_fn: &SpendBudget.background/0`（对齐 `Life`）；暂停时跳过 Hindsight 召回并切入长退避。<br>② `plan_empty` 无进展判据改为**计划树进展**（新增至少一条带 `how`/`calls` 的可执行节点，或关闭至少一条既有节点），不再看 `store.version`（写日记不清退避）。<br>③ `plan_empty` 再请改用**结构判据**（不碰 M-3f D-5“代码不拿连续次数作门槛”）：会话因 `stats.max_rounds_reached` 截断且无计划进展时允许退避后再请；会话主动停笔且无计划进展时进入 `plan_empty_suppressed`，直到计划树变更或有新的非 `:said` 事实到达才恢复。<br>④ `Accept.check_parent/3` 校验 `QueueView.item_status(store, parent, now)`，显式拒绝往自然终态（`:done`/`:failed`/`:expired`/`:upstream_failed`/`:closed`）父节点下挂子目标（返回 `{:parent_terminal, parent}`），修复 F-2 #3 违例。 |
| **P0-0** | **产品无委派 24 游戏小时基线实跑** | 在 P0-1 护栏到位后、P0-2/P0-3 落地前，于唯一生产根运行 3 名无委派 NPC（含“不可耗尽价值观种子人设”组与 M-3j 式对照组）连续 24 游戏小时，采集：执行槽空闲占比、每小时表思考会话数与花费、`plan_empty` 抑制/截断次数、≥180m 空档段数、承诺→节点比。 |
| **P0-2** | **自然回顾请求（`review`）** | 新增直达表思考的回顾请求（不经 Jev，写下 `judged: true` 事实，不增新栏、不增新定时器）：① 醒来（`woke_up` 事实，每睡眠周期 ≤ 1 次）；② 不眠日界兜底（在现有节拍现算 `now.day`，上一游戏日无 `fell_asleep`/`woke_up` 事实且未睡时 ≤ 1 次）；③ 冷启动首次（1 次）。 |
| **P0-3** | **`boot.roles` + `store.concerns` 长期方向薄栏** | `boot.roles`（写者 `:boot`，策划可控岗位，不可被表思考关闭）与 `store.concerns`（写者 `:accept`，自生方向/承诺/副业）在视图层合并为 `# My duties & ongoing concerns`。三条硬约束：① 只写方向与阶段/状态，不写步骤/时段/`how`，不参与 L2 就绪或终态计算；② 单写者严格分离；③ 条目数有结构上限。L2 节点支持可选只读 `for: <role_id \| concern_id>`，渲染纯派生履职事实（`last acted on: ...`）。角色卡 `Persona.personal` 只放不可耗尽价值观/身份种子，不放一次性任务清单。 |

### P1（泛用性与跨周常驻，按序）

1. **白天空档 Jev 新判断点（`wait` / `use_the_time`）**：先用 M-3j 快照低成本离线证伪，不过即放弃；
2. **`people_known`（含 `last_seen`，执行槽写）+ 第三方/世界事件写者（补 F-11 #2）**；
3. **漏洞 3（事件条件就绪）+ F-4 修订（预置高优反应先于重想开帧）+ `$fact` 参数值来源**；
4. **里思考恢复 H-5 按时投递 + 重定位为“长期认知整合”**（4 小节 `understanding` + 只读接入 Hindsight 四份心智模型）；
5. **接入 Life 情绪与信任作为系统功能栏**（补齐趋利避害的社交与情感正负反馈）；
6. **L0 `give` / `take` 原子 + “收到东西”事实**；
7. **跨周工程卫生**：F-H-3 终态显示窗、`Store` 窗口化截断与增量落盘；
8. **移除 `design_guard` 名称特判**；
9. **人群密集下“人进出 → Jev”成本实测读数**。

### P2 与坚决不做

- **P2（先读数、不预建）**：L2 习惯/固定班表模板（漏洞 4，视岗位履职率读数决定）、需求衰减与人格漂移、L1 持续守望技能、Jev 多选扩展。
- **坚决不做**：推翻四层；另造 L4 / HTN / 周月规划器；复活 `DayPlan`/`Tasks` 双真值；把 Hindsight 当计划真值；给 `concerns` 加步骤/时段/自动推进；用任意时长阈值或新时钟请表思考；硬编码功利打分器替代模型判断。

---

## 三、P0-1 测试矩阵（遵守 `../Voxim/Docs/Testing.md`）

| # | 层次 | 要证明的契约 | 最小证伪反例（改前红、改后绿） |
|---|---|---|---|
| **T-1** | 算法（`mind_core_formats_accept_test.exs`） | `Accept.check_parent/3` 拒绝往自然终态父节点挂子目标（守 F-2 #3） | 父节点子节点全部 `completed`（自然 `:done`）且未调用 `close_plan_item` 时，再 `add_plan_item(parent: root)` 必须返回 `{:error, [{:parent_terminal, root}]}` |
| **T-2** | 算法（`mind_core_live_wiring_test.exs`） | `DeepSeek.run_session/7` 对自发 `:outer` 触发执行 `SpendBudget` 闸门，但不挡 `:stop_and_think` / `:slot_open` | 注入暂停 `spend_fn` 时：`trigger: :plan_empty` 与 `:stuck` 返回 `{:error, {:spend_paused, _}, _, _}` 且 0 次 HTTP 调用；`trigger: :stop_and_think` 与 `:slot_open` 正常发出 HTTP 请求并返回 `:ok` |
| **T-3** | 组件集成（`mind_core_live_wiring_test.exs`） | 写日记不清 `plan_empty` 退避，且主动停笔进入 `plan_empty_suppressed` 不再空转；`max_rounds_reached` 截断允许退避续写；新来话/事件立即打破抑制且不被暂停闸门阻断 | ① `plan_empty` 会话只调 `write_journal` 主动停笔 → `plan_empty_suppressed? == true`，继续喂观测与定时器不再发起第二次 `plan_empty`；② 注入 `:heard` 后立即正常触发 `:stop_and_think`（即使 `spend_fn` 返回 `:paused`）；③ `plan_empty` 因 `max_rounds_reached: true` 截断且无计划进展 → 不进入永久抑制，进入退避并在定时器到期后允许续写 |
| **T-4** | 算法（`npc_registry_test.exs`） | `Registry.brain("mind_core", _)` 生产边界默认注入 `spend_fn: &SpendBudget.background/0` | 解析 `mind_core` 注册参数后断言 `profile.spend_fn == &NpcServer.SpendBudget.background/0` |

### P0-2 & P0-3 测试矩阵（遵守 `../Voxim/Docs/Testing.md`）

| # | 层次 | 要证明的契约 | 最小证伪反例（改前红、改后绿） |
|---|---|---|---|
| **R-1** | 算法（`mind_core_store_queue_test.exs`） | `:review`（`:decide` 写）与 `:fell_asleep`/`:woke_up`（`:slot` 写）严格单写者、恒 `judged: true`，且 `awaiting_thought.reason == :review` JSON 无损往返 | 越权写返回 `{:error, {:unauthorized_writer, _, :facts}}`；写入时即使传 `judged: false` 仍落为 `judged: true` 且 `unjudged_facts == []` |
| **R-2** | 算法（`mind_core_decide_executor_test.exs`） | `Decide.step/3` 三种自然回顾触发（冷启动首次 / 醒来 `woke_up` / 不眠日界兜底 `day_rollover`）均直达 `:review`（0 次 Jev）、不增新栏/新定时器且严格 ≤ 1 次 | ① 仅有未来日程冷启动发 1 次 `:review(cold_start)`，同日不再发；② `woke_up` 直达 `:review(woke_up)`，同周期不重复、次日新醒来再发 1 次；③ 前日无睡眠跨日发 1 次 `:review(day_rollover)`，前日有 `fell_asleep` 则不发 |
| **R-3** | 组件集成（`mind_core_live_wiring_test.exs`） | `Brain.MindCore` 真实 `sleep_until` 帧自动写 `:fell_asleep` 与 `:woke_up` 并直达 `:review`（0 次 Jev）；冷启动 `:review` 主动停笔在空树上置 `plan_empty_suppressed` 不连发多余 `:plan_empty` | 跑完 `cold_start -> sleep_until -> 11:00 woke_up -> review`，断言 `jev_calls == 0`、同周期不二发 |
| **C-1** | 算法（`mind_core_store_queue_test.exs`） | `boot.roles` 仅 `:boot` 写、不可关闭；`store.concerns` 仅 `:accept` 写、活跃上限 8 条、不进入 `QueueView` L2 计算、JSON 无损往返并兼容无新键旧快照 | 越权写 `:concerns` 被拒；尝试改/关 `boot.roles` 返 `{:cannot_modify_boot_role, _}`；第 9 条活跃 concern 返 `{:concerns_limit_reached, 8}`；有岗位和牵挂时 `QueueView.plan_empty?` 仍为 `true` |
| **C-2** | 算法（`mind_core_formats_accept_test.exs`） | `outer_tools` 含 `add_concern`/`update_concern` 且 `add_plan_item`/`add_command` 含 `for`，DeepSeek `/beta` strict 0 违例；`:inner` 禁调（守 U-17）；拒绝执行键、关闭 `boot.roles` 与非法/已关 `for:` | `strict_problems == []`；`:inner` 返 `:unauthorized_origin`；带 `steps`/`how` 返 `:concern_forbids_execution_fields`；未知/已关 `for:` 返 `:for_target_not_found` / `:for_concern_closed` |
| **C-3** | 算法（`mind_core_decide_executor_test.exs`） | `Render.mind/4` 与 `Render.inner_view/4` 合并渲染 `# My duties & ongoing concerns` 并纯派生 `last acted on:`（含子目标沿谱系继承父 `for:`） | 执行前渲染 `last acted on: never`；关联子目标完成运行后无需新栏即派生 `last acted on: Day 1 09:00 (completed: ...)` |
| **C-4** | 组件集成（`mind_core_live_wiring_test.exs`） | `Registry.brain("mind_core", _)` 校验 `"roles"` 并在边界拒非法键/重名；`Brain.MindCore` 合并表思考新增 `concerns` 并在 `observe/1` 暴露 `roles`/`concerns` 计数 | 含 `"how"` 或重复 `id` 均 `raise ArgumentError`；合法 `"roles"` 注入 `boot.roles` 且 `outer_done` 后 `store.concerns["k1"]` 与 `observe` 计数一致 |

---

## 四、进度日志

- **2026-12-02**：与 Claude Opus 5.5 完成两轮交叉质询并达成完全一致；用户确认方向与 `boot.roles` + `concerns` 覆盖方案，并授权推进。落盘本决策稿，启动 **P0-1** 实施与 RED → GREEN 验证。
- **2026-12-02**：**P0-1 安全护栏 + `Accept.check_parent/3` F-2 #3 缺陷修复完成并通过 RED → GREEN 验收**：
  - 改动文件：`apps/npc_server/lib/npc_server/mind_core/{accept.ex,deepseek.ex,decide.ex}`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`、`apps/npc_server/lib/npc_server/registry.ex`。
  - RED 基线：`mind_core_formats_accept_test.exs` + `mind_core_live_wiring_test.exs` 新增 4 组证伪用例（T-1～T-4）5 项失败（28/33）。
  - GREEN 验收（WSL Linux，OTP 29.1.2 / Elixir 1.20.5）：`MIX_ENV=test mix compile --warnings-as-errors` 0 警告；全套 MindCore + Registry 共 7 个测试文件 **106/106 全绿**；`mix format --check-formatted` 全量通过。
  - **P0-0 无人委派 24 游戏小时基线（已完成，2026-12-02）**：
    - 配置：WSL Linux `voxim_server` prod release（含 P0-1 护栏，尚无 P0-2 / P0-3）+ 真实 DeepSeek API + 本地 Hindsight Docker；`Day 914 06:10 → Day 915 06:10`（1,440 游戏分钟，3,600.5s 墙钟，30s 采样 117 点）；3 名零委派 NPC：`石砚`（A 组 values-seed 匠人）、`林眺`（B 组纯 persona 巡夜岗，无 `boot.roles`）、`柳莺`（C 组 M-3j 对照组）。
    - 全局健康：`error_lines = 0`、`crashes = 0`、`world_seq_delta = +146`、峰值 BEAM RSS `437.3 MiB`、自发 NPC 间对话 `108` 次 `dialogue.speech`（含 29 次 `dialogue_reply`）、报告总费用 `$1.8702`（`product $1.0818 + hindsight $0.7884`）。
    - 三组核心读数：
      - **林眺（B 组，纯 persona 巡岗无 `boot.roles`）**：清醒空转 **85.3%**（52/61 清醒点 `IDLE`），最长连续空转 **430 游戏分钟（7.2 小时，10:48–17:58）**，`>=180m` 空档 1 次（另含 76m、101m 两段），全天仅执行 `patrol_two_points` 3 个采样点；`outer = 28`、`inner = 3`（仅入睡）、`Jev = 46`。**直接证伪“仅靠高责任感 persona 即可稳定守岗”，验证了 `boot.roles` 与自然回顾的必要性。**
      - **柳莺（C 组，对照组）**：清醒空转 **78.6%**（55/70 清醒点 `IDLE`），最长连续空转 **391 游戏分钟（6.5 小时，06:10–12:41）**，`>=180m` 空档 1 次（另含 101m、127m 两段）；`outer = 27`、`inner = 3`（仅入睡）、`Jev = 32`。**复现了预判的峰 A（白天长时静默）。**
      - **石砚（A 组，values-seed 匠人）**：清醒空转仅 **3.3%**（最长 8 分钟，`>=180m` 空档 0 次），前 12 分钟真实执行了采集与建造（`seq 6 → 48`），但随后在 `{12.048, 512.91, 22.36}` 触发物理卡位（`npc_move_rejected reason=stuck`），因无退避上限对持续 `stuck` 的反复重规划，产生 **`outer = 212`（`plan_empty: 86`, `stuck: 81`）**，59 个工作采样点中 56 个停在 `WAIT(...)`；同时暴露了“有自驱但遇物理卡死时的 L3 重试风暴”问题。
    - 线上护栏与基础设施发现：
      - 运行第 29 分钟（`18:21:19`）起 Hindsight 出现 `:timeout` 并于 `18:22:24` 转为 `:transport_error`（疑似高并发 retain/recall 下容器不可达），30 分钟后（`18:51:24`）`SpendBudget` 按设计切入 `state=paused reason=unmeasured`，**P0-1 新增的 `:outer` 自发花费闸门在 `18:51:56` 立即拦截了石砚与柳莺的 `:plan_empty`（`reason={:spend_paused, ...}`）**。诚实归因：Day 915 06:02 石砚与柳莺醒来后的短时 `IDLE` 受该次 `spend_paused` 影响，而非单独由缺失 `woke_up` 触发导致。
    - 产物路径：`.demo/observe/npc-mindcore-p0-baseline-20261202/`（`p0-baseline-full24h-summary.json`、`p0-baseline-full24h-stdout.txt`、`p0-baseline-full24h.log`、`run_p0_baseline.py`、`analyze_full24h.py`）。
    - 环境清理：全部 `voxim-mindcore*` Docker 容器与本轮 release 节点已回收。
    - 下一步：进入 **P0-2（自然回顾：`woke_up` / 无眠跨日兜底 / 冷启动）+ P0-3（`boot.roles` + `store.concerns` 薄栏与合并渲染）** 实施与 RED → GREEN 验收，完成后以同一 24 游戏小时脚本复测做前后对照。
- **2026-12-02**：**P0-2（自然回顾 `:review`）+ P0-3（`boot.roles` + `store.concerns` + L2 `for:` 履职派生）实现并通过 RED → GREEN 验收**：
  - 改动文件：`apps/npc_server/lib/npc_server/mind_core/{store.ex,decide.ex,formats.ex,accept.ex,deepseek.ex,render.ex}`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`、`apps/npc_server/lib/npc_server/registry.ex` 及 5 个 MindCore 测试文件。
  - RED 基线：新增 9 项证伪用例（R-1～R-3、C-1～C-4）在 4 个测试文件精准 9/9 RED（63/72）。
  - GREEN 验收（WSL Linux，OTP 29.1.2 / Elixir 1.20.5）：`MIX_ENV=test mix compile --warnings-as-errors` 0 警告；全套 MindCore + Registry 共 7 个测试文件 **115/115 全绿**；`mix format --check-formatted` 全量通过。
  - **石砚 `{12.048, 512.91, 22.36}` 卡位 `:stuck` 重试风暴三方联合根因结论（Antigravity + Claude Opus 5.5 high + GPT 6.2-Astra xhigh 两轮交叉取证与 WSL 原版 NIF 复现，纠正此前“节流层是真正根因 / 81 次 stuck 全由卡死引起”的初判）**：
    1. **第一因（放置权威缺身体相交准入）**：`VoxelRegion.World.Production.build_material/3`（以及 `Prefabs`、`Structures`）均不检查新增实心阻挡体是否与在场角色胶囊（含施动者自己）相交，玩家与 NPC 共用 `SceneServer.Movement.Intent.run/3`。WSL 原版基线 release NIF 可执行复现（误差 `~1.04×10⁻¹¹` m；注：原场事务盘已清理，日志未打 `coord`，具体三格坐标属高置信因果重建）：种子 `1337` 在 `(11,512,22)` 有天然实心雪且事发前未被挖动；落地 `Y = 512 + 0.9 + 0.01 + 0.0001 = 512.9101`；放置 `(12,512,21)` 将胶囊沿 `+Z` 推至 `22 + 0.35 + 0.01 = 22.36`；再放 `(12,512,22)` 触发 Rapier 单拍 `0.25×身高 = 0.45 m` 有界静止脱嵌沿 `-X` 推至 `12.048487...`，直接推入 `(11,512,22)` 天然雪格形成 `±X` 夹缝。
    2. **第二物理缺陷（求解器脱嵌与速度投影缺口，跨仓 `../Voxim` `VoximMovement`）**：进入夹缝后短下扫失败 → `grounded = 0` → 每拍叠加重力使期望位移 `> 1e-5` → Rapier `0.35.3` KCC 永不再进入静止脱嵌，主扫掠 20 次 `±X` 交替零 TOI 返回严格 `(0,0,0)` 位移（单格移除天然雪即解除卡死）；且初始穿透接触不进速度投影平面，导致写回速度持续累加至 `vy = -25.86 m/s`（释放时约 `25 kJ` 撞击）。
    3. **下游掩盖与放大器（精确三段口径）**：`Path`/`Route` 因 `trusted_start: true`（`run06` 细化格先例）将实心起点当正常站立，把 `dig` 标为 `:same_as_walk` 省略；`Body` 报 `:stuck` 时 `data: nil`。按 HTTP outer 启动口径重计（全程 219 次启动 / 212 次返回，其中 `stuck` 82 启动 / 81 返回）：首个候选放置前 `91` 次启动 / `26` 次 `stuck` / `2.96M` tokens（正常施工节拍 + 各自对应新外部失败，90.7% cache_read，非风暴）；放置后至首次报警前 `20` / `3` / `0.72M`；**首次 Body 报警（L12238）起 `108` 次启动 / `53` 次 `stuck` / `4.11M` tokens**（26 次 Body 拒绝 → ~14 次节点失败 → 12 次 `:stuck` 会话 → 53 次 HTTP 请求，因 `plan_tree_progressed?` 将改树算作进展，卡死期间 `outer_backoff` 0 次生效）。
    4. **已批准实施方案（路线 A）**：① 补齐可观测缺口（`character_intent` 日志记录 `coord`，复测脚本全量 `NpcServer.Context.plain/1` 防 tuple 序列化崩溃，保持种子 `1337` 场地不变）；② **1a**：在 `World` 提交边界接入基于 `CollisionSource` 0→1 阻挡增量与 Scene 权威角色胶囊快照（含自己，绕开 `tool_candidates` 战斗门禁）的相交准入，原子拒绝 `{:error, :occupied_by_body}`；③ **2a/2b**：`Path`/`Route` 复用 `walk_kind` 区分 `run06` 细化格（`nil`）与实心嵌入（`:solid`），`Body` 透传带类型的物理失败原因与数据；④ **2c**：`MindCore` 用事件驱动的“无新外部事实不为同一阻碍键再次付费唤醒 outer”不变量替代 `plan_tree_progressed?`；⑤ 完成各自最小确定性单测（RED → GREEN）与短场实测后，执行同种子 24 游戏小时对照复测；**1b**（跨仓 `../Voxim` 共享核几何变更恢复 + `Embedded` 清零速度）另行对齐双端锁步。
- **2026-12-02**：**路线 A（1a + 2a/2b + 2c + 可观测修复）实现、WSL 跨 app 验证、10 分钟短场与 24 游戏小时对照复测全部通过**：
  - **改动文件**：
    - `1a` 身体相交准入：`apps/voxel_region/lib/voxel_region/world/{body_admission.ex,production.ex,prefabs.ex,tools.ex}`、`apps/scene_server/lib/scene_server/movement/{player.ex,intent.ex}`、`apps/npc_server/lib/npc_server/skills/expand.ex`、`apps/voxel_region/test/voxel_region/body_admission_world_test.exs`、`apps/scene_server/test/scene_server/movement/intent_test.exs`。
    - `2a/2b` 显式嵌入事实：`apps/scene_server/lib/scene_server/movement/path.ex`、`apps/npc_server/lib/npc_server/{body.ex,route.ex,mind_core/world_query.ex}`、`apps/scene_server/test/scene_server/movement/path_test.exs`、`apps/npc_server/test/npc_server/route_embedded_test.exs`。
    - `2c` MindCore 外部事实进展不变量：`apps/npc_server/lib/npc_server/mind_core/decide.ex`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`、`apps/npc_server/test/npc_server/mind_core_live_wiring_test.exs`。
  - **WSL 单测与编译验收**：`MIX_ENV=test mix compile --warnings-as-errors` 0 警告、`mix format --check-formatted` 通过；`voxel_region`（`body_admission_world_test` 3/3 + `prefab_macro_world_test`）、`scene_server`（`intent_test` 5/5 + `path_test` 62/62 含 `run06` + `tool_action_test`）、`npc_server`（全套 MindCore + Registry + Route 共 8 文件 **120/120 全绿**）。
  - **10 分钟短场实测（`short10m`，`.demo/observe/npc-mindcore-p0-retest-20261202/p0-retest-short10m-summary.json`）**：同种子 `1337` 未削平雪格，`error_lines=0 / crashes=0 / total_usd=$0.3860 / world_seq_delta=+141`，日志直接捕获 `1a` 在 `{18,512,24}` 拦截石砚自埋（`body_admission_rejected=1`、`move_rejected_stuck=0`），终态 Store JSON 零错误导出。
  - **24 游戏小时组合对照复测（`full24h`，P0-2/P0-3 + 1a/2a/2b/2c，`.demo/observe/npc-mindcore-p0-retest-20261202/p0-retest-full24h-summary.json`）**：
    - 全局健康：`Day 919 06:09 → Day 920 06:10`（3,604.0s 墙钟，116 点），`error_lines=0`、`crashes=0`、`SpendBudget` 全程保持 `state=open / hindsight_read=ok`（无 Hindsight 超时暂停），总花费 `$2.0107`（`product $1.0913 + hindsight $0.9194`，对比 P0-0 的 `$1.8702` / `product $1.0818` 几乎持平），**`world_seq_delta = +297`（超 P0-0 `+146` 逾两倍）**、自发对话 **`141` 次**（P0-0 为 `108` 次）。
    - **物理自埋与重试风暴彻底消除**：日志实证 `1a` 再次现场拦下石砚在 `{11,512,16}` 的自埋尝试（`voxel_body_admission_rejected`），石砚随即改道退步并完成 4×3 石台、石凳与 `木亭` 搭建；全场三名 NPC **`move_rejected_stuck = 0`、`move_rejected_start_embedded = 0`**（P0-0 为 26 次连续卡死）；`2c` 阻碍键门禁全场平稳记录/清除（石砚 6/5、林眺 2/2、柳莺 1/1），石砚 `stuck` outer 从 `81` 降至 `31` 且无任何失控风暴。
    - **P0-2 三路自然回顾全部实证触发**：三名 NPC 均完成 `cold_start` 回顾；林眺在 `Day 920 06:00` 完整走通 `fell_asleep → woke_up → review`；石砚在 `Day 919` 熬夜跨日于 `Day 920 00:00` 触发 `day_rollover` 回顾并随即在 `00:06` 安排入睡。
    - **P0-3 `boot.roles` / `concerns` / `for:` 100% 接纳与诚实观察**：三名 NPC 全部计划节点 100% 绑定 `for:`（石砚 `51/51` 且主动将 `k1` 标为 `resolved` 并新建 `k3`；林眺 `11/11` 绑定 `terrace_watch` 与 `k1`；柳莺 `23/23` 绑定 `k1`）。**柳莺（C 组）**清醒空转从 `78.6%` 大幅降至 **`32.9%`**，`>=180m` 空档从 `1`（`391m`）降至 **`0`**（最长 `151m`）。**林眺（B 组 + `boot.roles`）**完整履职早/午/晚三班巡检与邻里通报并在次日 `06:00` 准时唤醒 `review`，但清醒空转仅从 `85.3%` 降至 **`80.8%`**（最长 `366m` 均带 `had_future_timer=true`，因 LLM 自主把巡逻排成离散定点时段并在早班后空等午班 `window` 定时器），这是明确的节奏/规划行为观察而非机制缺口。
    - 环境清理：全部隔离 PG/Hindsight Docker 容器与 release 进程均已停止清理。
    - 剩余项：**1b**（跨仓 `../Voxim` 共享 `VoximMovement` 核几何变更恢复 + `Embedded` 清零速度 + UE 双端锁步对齐）随后作为独立跨仓任务实施（见下条）。
- **2026-12-03**：**1b（共享 `VoximMovement` 核几何变更触发有界恢复 + 显式 `Embedded` 清零速度 + 双端锁步对齐 + `Body`/`Route` 权威消费）完成实现并通过 RED → GREEN 跨仓全栈验收**：
  - **协议 / FFI / 内核身份影响边界**：
    - **线协议零字节变更、无需升级 `ProtocolVersion`**：保留 `Session.State` 全部冻结字节（`grounded ∈ {0, 1}`，`voxim_m1_contract_test.exs` 19/19 与 `Voxim.M1.Codec.*` 16/16 逐位不变）；UE 侧由共享 Rust 核在相同 `apply_tick`（`Revision != CurrentRevision`）确定性重演同规则，并在迟到 ACK 失配时对 `Grounded==0 && Velocity==0` 推导回放起点，无需新增 wire 字段；同集群 NPC `Body` 经 `Player` 进程侧 `{:mmo_embedded, identity, bool}` 通知消费权威 `embedded` 事实。
    - **C ABI / NIF 严格增量扩展**：新增 `VmRecoveryResult` 与 `vm_world_recover_geometry`（`voxim_movement.h` 由 `build.rs` `cbindgen` 重生成），既有 `VmState` / `VmStepOutput` / `VmProfile` / `vm_world_step` 布局与签名零变更（`static_assert(offsetof(VmRecoveryResult, state) == 8)` 与既有 `offsetof(VmState, grounded) == 48` 均通过）；Elixir NIF 新增 DirtyCpu `recover_geometry/4`。
    - **内核身份提醒**：修改 `VoximMovement/Native/src/*.rs` 会改变 `kernel_id`（`Native/tools/kernel_identity.py`），后续正式上线/联机前需同步使用匹配的新版 Linux NIF 与 Windows `voxim_movement.dll`（Editor/Game）并重新生成内核 manifest。
  - **核心设计实现**：
    - 共享 Rust 核（`../Voxim/Plugins/VoximMovement/Native/src/{movement.rs,online.rs,ffi.rs}`）：普通 60 Hz `World::step` 零改动、常规无变更帧零额外 overlap 查询；新增纯函数 `World::recover_from_geometry_change/4`，展开 chunk `Compound` 子形状并按归一化 AABB 空间键排序（彻底脱离瞬时 `ColliderHandle`），严格区分初始穿透体（`dist < -1e-4`）与初始分离阻挡体（如低顶 `(12,514,22)`），在正常可达边界（水平 `≤ step_height + snap_distance`、向上 `≤ step_height + skin`）内校验沿途 swept `cast_shapes` 不穿透初始分离体、目标位 `intersect_shape` 净空、活动域合法与 `+Y` 有效站立支撑（含相邻竖墙 `skin` 贴面回退探测 `recovery_supported`），按 `(dist_bucket_1um, is_vertical, dir_rank, spatial_key)` 确定性打破平局；无合格解时返回显式 `Embedded`，冻结步进并将速度清零、`grounded = 0`。
    - 服务端与下游（`apps/scene_server/native/voxim_movement_nif/src/lib.rs`、`apps/scene_server/lib/scene_server/native/voxim_movement.ex`、`apps/scene_server/lib/scene_server/movement/player.ex`、`apps/npc_server/lib/npc_server/{body.ex,route.ex}`）：`Player.advance/1` 仅在首次跨入新 `collision_revision`（含已 `embedded` 等待变更解除）时调用 `recover_geometry/4`，`embedded` 时冻结普通 `step_characters`、清零速度、保持输入 ACK / 朝向 / 碰撞更新 / `relocated` / `gm_teleport` 契约，在 `observation/1` 暴露 `embedded` / `recovery_checks` / `recoveries`，并向 `kind == 1` NPC 控制器推送 `{:mmo_embedded, identity, bool}`；`Body` / `Route` 优先消费运动层权威 `embedded` 事实（保留 `2a` 宏格检测与 `run06` 细化格兼容）。
    - UE 侧锁步（`../Voxim/Source/Voxim/Movement/{MmoPrediction.h,MmoPrediction.cpp,VoxelM1Client.cpp}`、`../Voxim/Source/VoximTestOnly/Tests/{VoxelM1NativeTests.cpp,VoxelM1CollisionTimelineTests.cpp}`）：`FMmoPrediction::Step` 与 `Player` 逐拍同条件触发 `vm_world_recover_geometry`，`FSample` 携带 `Revision`/`bEmbedded` 贯穿回滚重放与 `ConfirmAck`/`Relocate`，`M1 input` 日志追加 `embedded=%d`；新增 `Voxim.M1.CollisionTimeline.GeometryRecoveryAndLateReplayDeterminism`。
  - **RED → GREEN 验证证据**：
    - **RED 基线**：新增 `../Voxim/Plugins/VoximMovement/Native/tests/geometry_recovery.rs`（14 处未解析符号编译红）与 `apps/scene_server/test/scene_server/movement/geometry_recovery_test.exs`（0/3 红）。
    - **WSL Linux Rust 核（双特性配置）**：`CARGO_TARGET_DIR=/tmp/voxim_movement_wsl_target cargo test --locked` 与 `--no-default-features` 均 100% 全绿（含 `geometry_recovery` 6/6、`query_footprint_tests` 4/4、`momentum` 17/17、`online` 8/8 等）。
    - **WSL Linux Elixir（OTP 29.1.2 / Elixir 1.20.5）**：`mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` 0 警告；`scene_server` 核心运动/NIF/恢复套件 9 文件 **57/57** + `path_test`/`intent_test` **67/67**；`mmo_contracts` `voxim_m1_contract_test.exs` **19/19**；`npc_server` `route_embedded_test` + `npc_body_events_test` + MindCore/Registry 共 8 文件 **88/88** 全绿。
    - **Windows Rust 核 + DLL + UE 5.8 编译与 Automation**：已编译更新 `Plugins/VoximMovement/Binaries/Win64/voxim_movement.dll`（Editor）与 `Win64/Game/voxim_movement.dll`（Game）；Windows `cargo test --locked` 与 `--no-default-features` 全绿；`Build.bat VoximEditor Win64 Development -NoUBA -MaxParallelActions=4` 编译成功（`Result: Succeeded`，改动文件 0 警告）；`python Docs/R5/tools/run_tests.py filter=Voxim.M1.Native.+Voxim.M1.CollisionTimeline.+Voxim.M1.Prediction.+Voxim.M1.Codec. tag=1b_geometry_recovery out=Saved/Automation/1b_geometry_recovery.txt` **66/66 全绿**（`failed=0, missing=0, unexpected=0, rc=0`，含新增 `Voxim.M1.CollisionTimeline.GeometryRecoveryAndLateReplayDeterminism`；产物 `../Voxim/Saved/Automation/1b_geometry_recovery.txt`）。
- **2026-12-03**：**P1 #1（白天空档转空边界 Jev 二选一判断点 + `:idle_gap` 受控表思考）完成离线证伪 → RED/GREEN 实现 → 10 分钟短场实测验收**：
  - **第 1 步：低成本离线证伪（产物 `.demo/observe/npc-idle-gap-replay-20261203/{build_cases.exs,cases.json,run_replay.py,run_ablation_c.py,results.json,results_ablation_c.json,report.md}`，48 次真实 `jev-latest` `:answers` 请求总花费 `$0.042461 USD`）**：
    - 从 `p0-retest-full24h-result.json` 抽出 7 个真实长空档正例（含林眺 07:12/+288m、12:02/+358m、15:24/+156m、18:34/+146m，柳莺 06:22/+698m、08:15/+165m，石砚 19:50/+640m）与 5 个短间隔/睡前负例（柳莺 07:25/+15m、林眺 13:43/+17m、柳莺 13:31/+29m 及睡前 20:45/+15m、20:40/+20m），由真实 `Render.mind/4` 渲染完整 P0-3 `# My duties & ongoing concerns` 上下文。
    - 首轮 Variant A/B（带 `"stand idle unless..."` 催促语且 `wait` 未陈述合理等待情形）：正例 `7/7`，但短间隔负例出现 `3/5` 低置信漂移（0.06/0.18/0.72）。
    - 补充消融 **Variant C（纯事实头 + 对称无阈值 `wait`/`use_the_time` 选项 + 正反序对调）**：**`variant_c_balanced` 与 `variant_c_swapped` 双双 12/12 全中（合计 24/24：正例 7/7 = 100%、负例误触 0/5 = 0%，零选项顺序偏差，负例 `wait` 置信度 0.86–0.98，正例 `use_the_time` 置信度 0.60–0.98）**。明确进入分支 A。
  - **第 2 步：L2 事件驱动转空边界实现（零硬编码时长阈值、零新定时器、零新 Store 栏位）**：
    - 改动文件：`apps/npc_server/lib/npc_server/mind_core/{store.ex,queue_view.ex,decide.ex}`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`，及 `apps/npc_server/test/npc_server/{mind_core_store_queue_test.exs,mind_core_decide_executor_test.exs,mind_core_live_wiring_test.exs}`。
    - 机制：`Store` `@awaiting_reasons` 增 `:idle_gap`；`QueueView.compute/2` 纯派生最早 `:waits_for_time` 节点的 `idle_gap_next`；`Decide.step/3` 仅在最近一次自然回顾后确有非睡眠帧运行结束（`has_non_sleep_run_since_review?/1`）、此刻无就绪项且仅剩未来 `waits_for_time` 日程时发出 `{:ask_jev, :idle_gap, gap}`；`Brain.MindCore` 用 Variant C 问法调 Jev（`SpendBudget` 暂停时预检拦截并进入账单退避，0 次 Jev、0 次 outer），判 `:wait` 以 `{:wait, node_id, until, last_run, tree_size, closed}` 结算同一转空段（忽略的 `:world_event` 不重问），判 `:use_the_time` 走 `:idle_gap` 表思考，任何表思考正常收尾且无就绪项时以 `{:outer, last_run, tree_size, closed}` 结算（防 `:tier` 评完新建未来日程后立刻二次触发，直至下一次帧执行完成才开启新转空边界）。
  - **WSL 单测验收（RED → GREEN）**：新增 G-1～G-4 改前 0/4 RED；改后 `mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` 0 警告，全套 MindCore + Registry + 集成 + Route/Body 共 9 文件 **102/102 全绿**。
  - **10 分钟短场实测（`idle-gap-short10m`，产物 `.demo/observe/npc-idle-gap-replay-20261203/p0-retest-idle-gap-short10m-{result,summary}.json`、`short10m-stdout.txt`、`p0-retest-idle-gap-short10m.log`）**：
    - 同种子 `1337`、3 名零委派 NPC、`Day 924 06:10 → 10:11`（4.0 游戏小时），`error_lines=0 / crashes=0 / move_rejected_stuck=0 / move_rejected_start_embedded=0 / SpendBudget state=open`，总花费 `$0.5342`（`product $0.3533 + hindsight $0.1810`），**`world_seq_delta = +255`**（对比前轮短场 `+141`）。
    - 线上 `npc_mind_core_idle_gap_judged` 全部 **12 次判定 100% 区分度**：`3m`、`23m` 短间隔均判 `wait`（0 次误触）；`119m`、`122m`、`138m`、`182m`、`213m`、`253m`、`275m`、`301m`、`314m`、`660m` 长空档全部判 `use_the_time`。
    - **林眺实况**：`06:37` 做完早巡距 `07:00` 广场巡检 `23m` → Jev 判 `wait`；`07:00` 做完广场巡检距 `18:00` 晚巡 `660m` → Jev 判 `use_the_time` 唤醒 `:idle_gap` 表思考（仅 4 轮），林眺主动向柳莺汇报巡检情况并新增 `12:00` 午巡 `s4`，随后平稳抑制至 `10:10`（全场林眺仅 15 次 outer / 18 次 Jev，0 空转）；石砚借 `:idle_gap` 持续采料施工（7 次 `use_the_time` / 1 次 `wait`），柳莺借 `:idle_gap` 开展 `keep_company` 与 `patrol_two_points`（2 次 `use_the_time`，最长空档 `101m`，`>=180m` 空档 `0`）。
    - 环境清理：全部隔离 PG/Hindsight Docker 容器与 release 进程已停止清理。
- **2026-12-03（续）**：**显式短发呆（`daydream_or_rest` + 受控 `:daydream` 里思考）实现与林眺「班余爱好」单变量对照实验完成**：
  - **设计与实现（严格遵守系统正交、零调度器硬编码时长阈值、零新定时器、U-17 里思考不改计划树）**：
    - `apps/npc_server/lib/npc_server/mind_core/g0.ex`：新增第 17 条基线经验 `daydream_or_rest`（`travel(x, z)` + `wait_seconds(seconds)`），参数 `seconds` schema 限定 `minimum: 60, maximum: 1_800`（1–30 游戏分钟动作参数边界，非调度器阈值），结束后自然重入决策层规划。
    - `apps/npc_server/lib/npc_server/mind_core/candidates.ex`：`list_duration/2` 通用读取 `Formats.way_param_schemas/3` 中的 `minimum`/`maximum` 与 `max_window_seconds/1` 交集，确保所有 `:duration` 候选遵守各自方式 schema 上下界。
    - `apps/npc_server/lib/npc_server/mind_core/decide.ex`：`@type action` 扩为 `{:request_inner, :sleep | :daydream}`；`daydream_or_rest` 启动时，仅当存在尚未经里思考消化的真实新事实（`f.id > inner_cursor`，排除发呆自身正常结束写出的 `:outcome` 事实以防连续两次发呆空转里思考）才伴随发出 `{:request_inner, :daydream}`。
    - `apps/npc_server/lib/npc_server/brain/mind_core.ex`：`run_real_inner/6` 按 `:sleep` / `:daydream` 区分系统提示并透传 `trigger: reason` 记账，复用 `SpendBudget.background/0` 与 `Formats.inner_tools()`（严守 U-17）；新增 `npc_mind_core_inner_started` 结构化日志；`format_idle_gap_trigger/2` 中性提及个人爱好与 `daydream_or_rest`。
    - 兼容适配：`apps/scene_server/native/voxim_movement_nif/src/lib.rs` 补齐同级 `../Voxim` `online.rs`（Slice 4b）新增的 `step_time_us = 0` 与 `kinematic_dv_bound = 0.0` 两个默认参数，保持 Hello 54 行为完全等价。
  - **WSL 单元与编译验收（RED → GREEN）**：新增 D-1/D-2/D-3 改前 0/3 RED；改后 `mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` 0 警告，`npc_server` MindCore + Registry + Route/Body 共 9 文件 **74/74 全绿**，`scene_server` `geometry_recovery_test` + `voxim_native_test` **8/8 全绿**。
  - **10 分钟单变量实跑对照（`daydream-hobby-short10m`，产物 `.demo/observe/npc-daydream-hobby-20261203/{run_daydream_hobby.py,daydream-hobby-short10m-summary.json,daydream-hobby-short10m-result.json,daydream-hobby-short10m.log}`）**：
    - 对照基准：`idle-gap-short10m`（同种子 `1337`、同台地、同清晨 `~06:09 → 10:11` 4.0 游戏小时）；石砚与柳莺保持原 persona 作对照锚点，仅在林眺 `persona.personal` 中加入贴合村落世界的班余爱好（搭东路石堆路标、备料巡检、探索北坡台地边缘、串门聊天、广场短发呆小憩）。
    - 全局健康：`error_lines=0 / crashes=0 / move_rejected_stuck=0 / move_rejected_start_embedded=0 / SpendBudget state=open`，`world_seq_delta = +70`，三人真实互动对话 **`22 → 60` 句**，总花费 `$0.7692`（`product $0.4188 + hindsight $0.3505`，较基线 `$0.5342` 随互动增加适度上升）。
    - **林眺核心前后对比**：
      - 工作占比（`working_ratio`）：**`5.0% → 28.6%`（5.7× 提升）**；
      - 最长连续空档：`202m（1 次 ≥180m 峰 A） → 127m（0 次 ≥180m）`；
      - 自发行动与长期关心：主动建立 concern `k1`（维护东路石堆路标），经 `idle_gap` 3/3 `use_the_time` 唤醒后亲手在东路三处弯口 `(26,18)`、`(28,22)`、`(27,25)` 砌成 3 座 2 格高石路标，并按约回木亭分段验收石砚新接好的 6 格 L 形转角长凳；
      - 显式短发呆接纳：林眺主动在计划树中排入了 `s4`（`way: "daydream_or_rest"`, `window: 15:00–15:30`, `"Take a short cozy daydream by the central plaza in the afternoon"`）。
    - **诚实观测边界与新发现**：
      1. 因本次 10 分钟短场仅覆盖 `06:09–10:10`，林眺排在 `15:00–15:30` 的 `daydream_or_rest` 尚未到点执行，故线上 `daydream_frames=0`、`inner_log_daydream=0`（该闭环已在 D-1/D-2/D-3 单测 100% 证伪通过；随后补跑午后场实测，见下条）；
      2. 林眺 `06:47–09:00` 的 127m `IDLE` 并非 `idle_gap` 漏判，而是其 `06:35` 创建的 `s1`（`07:30–09:00`）未绑 `how`（处于 `no_way` 占位状态），直至 `09:00` 过期触发 `:stuck` 关闭后才进入转空边界并立刻触发 `:idle_gap`（石砚亦存在 `t5`/`t8` `no_way` 占位）；这是下一阶段可单独诊断的“未绑 `how` 节点阻塞转空边界”小问题。
    - 环境清理：全部隔离 PG/Hindsight Docker 容器与 release 进程已停止清理。
  - **10 分钟午后场闭环验证（`daydream-afternoon-short10m`，`Day 937 14:29 → 18:31`，产物 `.demo/observe/npc-daydream-hobby-20261203/daydream-afternoon-short10m-{summary,result}.json`、`daydream-afternoon-short10m.log`）**：
    - **全链路实证闭环**：
      - 林眺线上主动规划并完整执行 **2 帧 `daydream_or_rest`**（`f8`: `t10`, `240s`, 广场 `(19,21)`；`f11`: `t12`, `300s`, 广场 `(19,21)`），**2 次均实时唤醒 `:daydream` 里思考**（`inner_log_daydream=2`、`inner_requests_total=6`、`inner_cursor: 0 → 45 → 48`）；
      - 首次短发呆 `f8`（4 游戏分钟）结束后，林眺未陷入长发呆，立刻自然重入规划并执行 `t11`（`patrol_two_points` 沿 `x=28` 石标线巡看等石砚验收），完成后再进入二次短发呆 `f11`（5 游戏分钟），结束后距 `19:00` 晚巡 `70m` 由 `idle_gap` Jev 判 `wait` 平稳收尾；
      - `:daydream` 里思考严格遵守 U-17（仅沉淀理解、不改计划树），为林眺产出 **1,464 字节高质量 `understanding`**（复盘与柳莺/石砚合建并验线东路 `x=28` 石标线、主动将 `k1` 结项 `resolved`，并自行悟出白日小憩价值与邻里话题冷却 `topic_rate_limited` 并非真故障）。
    - **全局与三人表现**：`error_lines=0 / crashes=0 / move_rejected_stuck=0 / body_admission_rejected=1`（`1a` 再次现场拦下石砚自埋）、`world_seq_delta = +358`、全村互动对话 **`63` 句**、总花费 `$0.9457`（`product $0.5838 + hindsight $0.3618`、`SpendBudget state=open`）；三人 `>=180m` 空档全部清零（石砚工作 `90.5%` / 最长空档 `0m`，林眺工作 **`42.9%`** / 最长空档 **`63m`**，柳莺工作 **`42.9%`** / 最长空档 **`76m`**）。全部 Docker 容器与 release 已清理。
- **2026-12-03（再续）**：**两项实跑收口（`no_way` 占位阻塞收口 + 开局结构化初始 `concerns`）实现、RED → GREEN 验证与 10 分钟清晨对照实跑完成**：
  - **机制收口（零新状态、零新定时器、零硬编码时长阈值、严守单写者与正交性）**：
    1. **`no_way` 占位阻塞收口**：
       - 改动文件：`apps/npc_server/lib/npc_server/mind_core/queue_view.ex`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`。
       - 机制：`QueueView.root_stuck_triggers/4` 识别已到达可执行时机（全部祖先与自身 `after` 前驱已 `:done`，且无未到 `window.from`/`not_before`）的无 `how`/`calls`/无子目标 `:no_way` 叶子，计算与 `now` 无关的确定性 `due_at`（取 `created_at`、祖先/自身 `window.from`/`not_before` 与已 `:done` 前驱 `at` 的最大值），将其纳入既有 F-8 `stuck_roots` 触发（`state: :no_way, reason: "no_way"`）；复用既有 `QueueView.next_timer`（`:window_from`）、`:stuck` 事实跨分钟去重、F-4 `root != nil` 不阻塞他根与 2c `stuck_blocking_key` 外部事实门禁；`Brain.MindCore` 在 `:stuck` 主动停笔（非截断）且无进展时若 `plan_empty?` 为真同步置 `plan_empty_settled_sig`（防退避后滑落为冗余 `:plan_empty`），并在 `format_stuck_trigger/1` 明确指出 `:no_way` 叶子需补子目标、替换或关闭；有子目标的父容器节点（`:waits_for_steps`）保持原语义不受影响。
    2. **开局结构化初始 `concerns`（去散文补丁）**：
       - 改动文件：`apps/npc_server/lib/npc_server/mind_core/store.ex`、`apps/npc_server/lib/npc_server/registry.ex`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`。
       - 机制：`Store.validate_initial_concern/1` 作为唯一校验真相源（允许 `id`/`title`/`note`/`phase`/`status`，拒执行字段与 `note`+`phase` 同写、只允许 `:active`/`:paused`）；`Store.commit(:accept, :add_concern, ...)` 支持可选显式 `:id`（校验格式、防与 `boot.roles` 及已有 `concerns` 冲突并按需推进 `seq.concern`，仍严守 `:concerns` 仅 `:accept` 单写者）；`Registry.brain("mind_core", _)` 在注册信任边界解析并校验 `"concerns"`；`Brain.MindCore.fresh_store/1` 在写入 `boot` 后经 `:accept` 写入 `Store.concerns`（冷重启恢复持久化快照时不覆盖运行期修改），与运行期 `add_concern` 共享完全一致的渲染、派生 `last acted on:`、L2 `for:` 绑定与 `update_concern`（含 `resolved`/`dropped`）能力。
  - **WSL 单测与编译验收（先 RED 后 GREEN）**：
    - 新增 5 组最小证伪用例（`NW-1`/`IC-1` 于 `mind_core_store_queue_test.exs`、`NW-2` 于 `mind_core_decide_executor_test.exs`、`NW-3`/`IC-2` 于 `mind_core_live_wiring_test.exs`），改前精准 RED；
    - 改后（WSL Linux，OTP 29.1.2 / Elixir 1.20.5）：`mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` 0 警告，`npc_server` 全套 MindCore + Registry + Route/Body 共 15 文件 **200/200 全绿**（7 excluded）。
  - **WSL prod release 重建与 10 分钟清晨对照实跑（`noway-concerns-short10m`，产物 `.demo/observe/npc-noway-concerns-20261203/{run_noway_concerns.py,noway-concerns-short10m-summary.json,noway-concerns-short10m-result.json,noway-concerns-short10m.log,noway-concerns-short10m-stdout.txt}`）**：
    - 配置：重建 `~/npc-mindcore-ue-20261202/voxim_server`；同种子 `1337`、同台地、清晨 `Day 939 06:09 → 10:11`（4.0 游戏小时，604.1s 墙钟）；石砚锚点不变，林眺（去 `persona.personal` 爱好散文，改由 `concerns` 声明 `east_path_markers` + `terrace_edges_and_rest`）与柳莺（`concerns` 声明 `morning_upkeep_and_plaza`）采用结构化初始 concerns。
    - 全局健康与花费：`error_lines=0 / crashes=0 / move_rejected_stuck=0 / move_rejected_start_embedded=0 / SpendBudget state=open`，**`world_seq_delta = +172`**（较前轮清晨 `+70` 提升 **2.45×**），自发对话 `38` 句，总花费 **`$0.7311`**（`product $0.5299 + hindsight $0.2011`，低于前轮清晨 `$0.7692`）。
    - 两项机制线上实证：
      1. **`no_way` 零残留与现场救场**：终态三人 `no_way` 节点全部清零（石砚 0 / 林眺 0 / 柳莺 0）；石砚 `08:10` 误建无 `how` 叶子 `t4` 时当场同分钟触发 `:stuck(no_way)`（`stuck_no_way_facts_count=1`）并立即闭环，0 空等、0 死循环；林眺工作占比从 **`28.6% → 71.4%`**，最长连续空档从 **`127m → 38m`**（`0` 次 `>=180m` 空档）；
      2. **初始 `concerns` 100% 消费与履职派生**：林眺两条初始 concerns 均实际履职并派生 `last_acted_on`（`east_path_markers` 于 `10:08` 在东路外侧 `x=29, z=18/22/26` 垒成 3 座石路标；`terrace_edges_and_rest` 于 `08:35` 在广场陪伴柳莺）；柳莺围绕 `morning_upkeep_and_plaza` 工作占比 `95.2%`、最长空档 `0m`，并主动执行 2 帧 `daydream_or_rest`（`inner_log_daydream=2`，沉淀 `1,521` 字节 `understanding`）。
    - 环境清理：全部隔离 PG/Hindsight Docker 容器与 release 进程已停止清理并复核 0 残留。
- **2026-12-04**：**48 游戏小时（2 完整游戏日）零外部委派跨日自驱体检完成 + 体检中先发现并经授权修复的两项稳态生产缺陷**：
  - **体检前两项经用户批准的最小稳态生产修复（先 RED 后 GREEN，122/122 全绿，已重编 prod release）**：
    1. **单槽互斥与冷启动孤儿帧恢复（`SB-1`/`SB-2`）**：Run 1 在 `t=55s` 暴露 F-4 `slot_open` 唤醒 `:binding` 帧时未检查 `Store.active_frame(store)` 导致 `{:slot_busy, "f2"}` 崩溃，且 `Brain.MindCore.init/1` 从 PG 恢复后残留 `:running` 帧（`executor: nil`）造成 1.2s 无限崩溃循环（241 次）。已修复 `apps/npc_server/lib/npc_server/mind_core/decide.ex`（单槽互斥+高档边界抢占先发 `:suspend_frame`）与 `apps/npc_server/lib/npc_server/brain/mind_core.ex`（加载信任边界将孤儿 `:running` 帧归一为 `:suspended` 并清孤儿 `awaiting_thought`）。
    2. **`QueueView` 60 Hz 线性索引重构（`QV-PERF-1`）**：Run 2 在 `t=25–35m`（单 NPC 达 61 节点时）暴露 `QueueView.root_stuck_triggers/4` 嵌套全树扫描 $O(R \cdot N^2 \cdot D)$ 打满双核调度器、石砚邮箱积压 4,417 条（116.9 MiB）致 `Body.observe` 5s 超时。已在 `apps/npc_server/lib/npc_server/mind_core/queue_view.ex` 引入单趟 `build_index/1` 消除 5 处高次热循环（122 节点 / 400 事实 / 80 帧单次耗时自 `118.8 ms` RED 降至 `<10 ms` GREEN）。
    - WSL Linux 验证：`mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` 0 警告，MindCore + Registry 7 文件 **122/122 全绿**，prod release 已重建。
  - **48 游戏小时正式跨日实跑（`multiday-48h`，`Day 945 06:11 → Day 947 06:17`，7,209.2s 墙钟，产物 `.demo/observe/npc-multiday-check-20261203/`，详析见 `report.md`）**：
    - **模型口径说明**：因 DeepSeek API 返回 `HTTP 402 Insufficient Balance` 暂无法充值，经用户授权通过本地 `agy acp` 桥接改走 `gemini-4-hydrogen-low`（Jev 快判仍走线上 `jev-latest`），严格区分架构事实与模型/桥接特性。
    - **经验证的好现象**：
      - 全程 **`error_lines=0 / crashes=0 / slot_busy=0 / poll_errors=0 / outer_failures=0 / inner_failed=0`**，节点规模增至 `205+48+99=352` 节点、`511` 事实完全流畅；`SpendBudget` 全程 `open / unpriced=0 / unsaved=0 / hindsight_read=ok / consolidation=ok`（名义花费 D1 `$18.9821` + D2 `$10.0510` = `$29.0331`）；
      - `1a` 身体准入拦下石砚 4 次自埋（D1 2 / D2 2），`1b` 全程 `recoveries=0 / embedded=0`；
      - 自然回顾 100% 稳定触发：林眺与柳莺均完成 2 夜 `fell_asleep → woke_up (06:00) → review(:woke_up)`（D946 & D947），石砚未睡则在 D946 `00:01` 与 D947 `00:00` 均触发 `review(:day_rollover)`；
      - 真实跨日连贯：石砚 D1 建工坊/长凳/步道 → D2 自然续接端柱封顶/东西石拱门/东路铺砖（`world_seq_delta=+1562`，D1 `+926` / D2 `+636`）并认出林眺石标；林眺（`467→334→326→488` 字符）与柳莺（`109→164` 字符）`understanding` 跨日沉淀真实经验；Hindsight 实时召回 494 次 100% 非空命中，跨日探针每问命中 49–89 条。
    - **新暴露的真实生产缺陷（后续高优修复项）**：
      1. **P0：`CollisionStream` 进程/窗口订阅泄漏（+5.1 GiB/12m）+ 出生点被建房堵死（`reason=10`）**：石砚在出生点 `(14.5,513.5,17.5)` 上建工坊，D947 `00:46` 掉下台地后 `teleport` 触发 `find_spawn -> :not_found -> fail(10)`（`player.ex:1185,2536`）；常驻 `NpcServer.Body` 每 1.2s 重连 656 次，而 `CollisionStream` 只 monitor `gate`（常驻 `Body`）不 monitor `owner`（`Player`），导致 `voxel_simulation_windows sources: 3 → 658` 泄漏，BEAM RSS 在末 12 分钟自 `976.5 MiB` 暴涨至 `6,093.5 MiB`。
      2. **P0：2c `stuck_blocked_keys` + `world_seq: nil` 致 Day 2 长时间静默停摆**：石砚改广场导致柳莺（D946 `06:49`）与林眺（D946 `17:07`）触发 `:no_path`；因 `observation_world_seq(obs)` 在线上恒返回 `nil` 且时间/入夜不解封 `stuck_blocked_keys`，柳莺停摆 **18 游戏小时（`1080m`）**、林眺停摆 **7.6 游戏小时（`456m`）**，直至 `02:35:27` 石砚掉线发 `world_event` 才意外同秒解封并补睡。
      3. **P1**：石砚 48h 连续通宵 0 睡眠且 16 次 `:daydream` 里思考后 `understanding` 仍为 0 字符；Hindsight 510 节点大库下石砚 D2 `memory_recall_failed(:timeout 8s)` 增至 86 次且 4 项 `mental_models` `content=null`；D2/D3 清晨林眺与柳莺对话句式偏模板化复读；泄漏前 0–107m 基线 BEAM RSS 呈 `338→976 MiB` 慢涨。
      4. **模型/桥接伪影（单列区分）**：ACP `gemini-4-hydrogen-low` 缺原生 strict JSON schema，致 Hindsight `retain_extract_facts` 内部重试失败率 ~80–89%（但 `consolidation` 0 失败、桥接 HTTP 0 失败）。
    - **环境清理**：全部隔离 PG/Hindsight Docker 容器、`voxim_server` release 进程与本地 ACP 桥接进程均已完全停止清理并复核 0 残留。
- **2026-12-04（续）**：**48h 体检暴露的全部 P0 / P1 / P2 生产缺陷一次性收口修复完成（先 RED 后 GREEN，164/164 全绿，prod release 重建并完成夜间实跑冒烟）**：
  - **P0-A（`CollisionStream` 订阅泄漏 + 出生点被堵死 `reason=10`）**：
    - `apps/voxel_region/lib/voxel_region/collision_stream.ex`：`init/1` 同步监视 `owner`（`owner_monitor`），`attach/4` 跨 Scene 移交时原子 demonitor 旧 owner 并监视新 owner，`owner` 退出即 `:stop, :normal` 释放 `World` 模拟窗与订阅（保留 `gate_monitor` 与跨 Scene 移交契约）；新增 `CS-1`（`simulation_windows_test.exs`）。
    - `apps/scene_server/lib/scene_server/movement/player.ex`：`find_spawn/3` 在主探针位于合法域内但返回 `:not_found` 时，按有界确定性顺序先水平扩圈（`r=1..8m`，`dy=0/+2m`，优先落在 5×5 建筑外可走地面）再垂直抬升（`+2..+32m`），每候选均过 `query_allowed?` 校验并打 `voxim_spawn_fallback` 日志；零 Rust 核改动、全空世界仍严格回 `:not_found -> fail(10)`；新增 `FS-1`（`teleport_to_spawn_test.exs`）。
    - `apps/npc_server/lib/npc_server/body.ex`：`commit_transfer` 失败时显式调用目标 `Scene.leave` 释放已 `prepare_transfer` 的 `fresh`。
  - **P0-B（`world_seq` / `collision_revision` 缺失 + `day_rollover` 误抑 + 2c 阻碍键长时静默冻结）**：
    - `apps/npc_server/lib/npc_server/body.ex`：追踪并向 `observation/2` 透传 `world_seq`（`SessionStart`/`InputStart`/`Voxel.TimelineFence`）与 `collision_revision`（另含 `OwnerAck`），断线 `lose_session` 清零；新增 `B-WS-1`（`npc_body_events_test.exs`）。
    - `apps/npc_server/lib/npc_server/mind_core/decide.ex`：`pending_day_rollover_review/2` 的 `slept_prev_day?` 改为仅认前一日 `:fell_asleep`（剔除 `:woke_up`），避免前日清晨醒来误吞次日 `day_rollover`；新增 `DR-1`（`mind_core_decide_executor_test.exs`）。
    - `apps/npc_server/lib/npc_server/brain/mind_core.ex`：`observation_world_seq/1` 优先消费局部 `collision_revision`；2c `stuck_blocked_keys` 增加有界游戏分钟 TTL（默认 90 游戏分钟，并接入 `schedule_next_timer`）、自然换日（`watermark.day`）与 `:review` 完工自动解封；`observe/1` 诚实暴露 `stuck_roots` 与 `stuck_suppressed?`；新增 `SG-1`（`mind_core_live_wiring_test.exs`）。
  - **P1（并发丢写 `understanding` 竞态 + 夜间作息渲染 + 对话防复读 + Hindsight R3 超时与空 `mental_models`）**：
    - `apps/npc_server/lib/npc_server/brain/mind_core.ex`：修复 `merge_outer_store/3` 覆盖并发 `:inner` 写入的 `understanding`/`way_judgments` 严重竞态，`experiences` 改为三路合并；`inner_system_prompt` 显式点名 `write_understanding` 并补 `npc_mind_core_inner_finished` 日志；`run_real_dialogue_reply` 删去纯文本误发 `say` 分支并补充自然收尾/防复读指引（同步写入 Jev `:heard` 提示）；`outer_system_prompt` 补齐夜间 `sleep_until` 引导；新增 `MC-RACE-1`、`DLG-1`（`mind_core_live_wiring_test.exs`）。
    - `apps/npc_server/lib/npc_server/mind_core/{render.ex,formats.ex}`：`Render.mind` `# Right now` 渲染自然时段与纯派生连续清醒时长（零新状态）、近期对话附 `turn`；`Formats.how_schema/0` 为 `sleep_until` 补充描述；新增 `CIRC-1`（`mind_core_decide_executor_test.exs`）。
    - `apps/npc_server/lib/npc_server/{mind_core/memory.ex,life/hindsight.ex}`：`Hindsight` `@recall_options` 支持 `:budget`、`ensure/2` 支持 `mental_models: false`；`MindCore.Memory` 将 R3 无标签全库主题召回设为 `budget: "low"`、默认 recall 超时提升至 `12_000ms`，且 `retain_batch` 传 `mental_models: false` 避免冷启动建出 4 份永久为空的闲置文档；新增 `HS-R3-1`（`mind_core_memory_test.exs`）。
  - **P2（基线 BEAM RSS 慢涨收口，不触碰 `GeneratedStore` 阻退保护）**：
    - `apps/voxel_region/lib/voxel_region/world.ex`：`:material_snapshot` 只读体素采样恢复 `decoded_before`，避免 NPC `look/survey/find_route` 永久污染 `state.decoded`；新增 `P2-DEC-1`（`simulation_windows_test.exs`）。
    - `apps/voxel_region/lib/voxel_region/generated_store.ex`：`:voxel_region_column_bounds` ETS 增加 `@max_bounds_entries 16_384` 上限。
    - `apps/npc_server/lib/npc_server/brain/mind_core.ex`：`finish_pump/1` 增加 `prune_suspended_executors/1` 回收已作废/终结的挂起执行器；新增 `P2-SUSP-1`（`mind_core_live_wiring_test.exs`）。
  - **WSL 验证与夜间冒烟闭环**：
    - `mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` **0 警告**；
    - 跨 3 app 回归 **164/164 全绿**：`voxel_region` **25/25**、`scene_server` **36/36**、`npc_server` **103/103**；
    - 重建 WSL prod release `~/npc-mindcore-ue-20261202/voxim_server` 并执行 4 分钟夜间冒烟（`post-fix-smoke`，`Day 948 21:39 → 23:17`，产物 `.demo/observe/npc-multiday-check-20261203/post-fix-smoke-{summary,result}.json`、`post-fix-smoke.log`）：`error_lines=0 / crashes=0 / SpendBudget=open / unpriced=0 / total=$0.1586`；**三人（含此前通宵 48h 的石砚）全部于 `21:53` 自主排入 `sleep_until` 入睡**，全部触发 `npc_mind_core_inner_finished` 并沉淀非空 `understanding`（石砚 `393` / 林眺 `503` / 柳莺 `332` 字节），Hindsight 三库 `mental_models` 均为 `0`（无空模型），BEAM RSS 稳定于 `341.7 → 332.0 MiB`。全部容器与进程已清理（0 残留）。
- **2026-12-04（再续）**：**6 批修复分批提交（`18c42e4c` → `e0d49592`）+ 修复后 48 游戏小时跨日复测全量通过**：
  - **运行口径与产物**：同种子 `1337`、清晨 `~06:00` 启动、3 名零外部委派 NPC、WSL prod release + PG16 + Hindsight 0.10.3 + ACP `gemini-4-hydrogen-low` + `jev-latest`；运行 `Day 949 06:10 → Day 951 06:18`（`7,212.2s`，121 采样点，`gemini_weekly_pct 12% → 6%` 未触配额护栏），独立落盘于 `.demo/observe/npc-multiday-retest-20261204/`（`report.md`、`multiday-48h-retest-{summary,result}.json`、`multiday-48h-retest.log`、`checkpoint-{12h,24h,36h,48h}-stores.json`、`hindsight-snapshot.json`），结束后自动清理全部容器与进程（0 残留）。
  - **修复前 (`20261203`) vs 修复后 (`20261204`) 全项验证对照**：
    1. **稳定性**：`error_lines=0 / crashes=0 / slot_busy=0 / poll_errors=0 / outer_failed=0 / inner_failed=0 / move_rejected_stuck=0 / embedded=0`；`1a` 身体准入拦下 4 次自埋；
    2. **P0-A 现场命中与零泄漏**：`05:19:26.339` 石砚再次触发默认出生点 `{14.5,513.5,17.5}` 被工坊覆盖，`voxim_spawn_fallback` 水平 1m 回退至 `{13.5,512.91,17.5}` 一次落地成功，`reason=10` 从 656 次归零；`voxel_simulation_windows.source_count` 全程恒定 `3`（原泄漏至 `658`）；BEAM RSS 起始 `334.5 → 24h 592.7 → 48h 664.2 MiB`（峰值降 **89.1%**，较泄前基线 `976.5 MiB` 亦降 **32.0%**，夜间完全走平）；
    3. **P0-B 彻底根治 Day 2 停摆**：全员 48h `≥180m` 空档 `5 → 0`（Day 2 最长空档 `288m/456m/1,080m → 0m/24m/0m`，Day 2 清醒空转 `21.3%/91.8%/93.9% → 3.1%/12.5%/5.9%`）；2c 门禁共解封 **49 次**（`watermark=47`, `ttl_expired=2`）；
    4. **P1 全项实证**：石砚自主入睡 **2 夜**（`0.0% → 47.1%`），终态 `understanding` **`0 B → 1,052 B`**（`12h 518B → 24h 1,026B → 48h 1,052B`，林眺 `452B` / 柳莺 `321B`），`inner_started/finished = 128/128`；Hindsight `recall timeout` **`93 → 15`**（-83.9%）、`retain_failed` **`102 → 15`**（-85.3%）、`mental_models = 0/0/0`、容器内存 `1.47 GiB → 1.108 GiB`、跨日探针命中 `31–124` 条；对话 `73 → 38`（D1 `20` / D2 `18`）且自然收尾无模板复读。
  - **跨周常驻与青岚线上服推进路径**：本轮 48h 确认单 NPC 节点/事实仍随天数线性累积（48h 达 `124/124/196` 节点、`149–233` 事实，BEAM RSS 约 `+70 MiB/日`）；下一阶段按“先本地长测、最终进青岚线上服”路线推进：① 实施 **P1 #7（`Store` 窗口化截断 + F-H-3 终态显示窗）**；② 多 NPC（10+）与长周期本地压测；③ 生产模型通道（DeepSeek）实跑 + 真实 UE 双端联机冒烟 + 青岚版本化镜像发布。
- **2026-12-04（P1 #7）**：**F-H-3 12 游戏小时终态显示窗 + `Store.compact/3` 窗口化压缩实现并通过 RED → GREEN 与 30 游戏日 × 12 NPC 稳态压测**：
  - **改动文件**：`apps/npc_server/lib/npc_server/mind_core/{render.ex,store.ex,memory.ex}`、`apps/npc_server/lib/npc_server/brain/mind_core.ex`，及 4 个测试文件新增 `FH3-1`、`COMP-1`～`COMP-3`（先 0/4 RED 后全绿）。
  - **核心契约与不变量**：
    1. **F-H-3 终态显示窗（`Render.mind/4`）**：自然终态节点（`:done`/`:failed`/`:expired`/`:upstream_failed`）在终态后 12 游戏小时（`720m`）内照旧显示并附终态时刻（`done at Day D HH:MM`），超过 12h 不再渲染进 `# Things I mean to do`（底层 Store 照留）。
    2. **`Store.compact/3` 整根原子窗口化压缩**：保留 48h（`2,880m`）计划树、最近 120 条事实、48 条日记、64 条方式评判与 16 条已结牵挂；严格守住 5 条不变量：① `seq` 单调计数永不回退；② 仅整根原子清理，不剪断活跃帧、`awaiting_thought`、被存活节点 `after` 依赖的祖先根，以及各 `boot.roles`/`concerns` 的最新 `last_acted_on` 履职记录；③ 不丢弃未过 `decide_cursor`/`inner_cursor`/（启用时）`retain_cursor` 的事实、昨/今日事实、最新 `:review`/`:woke_up`/`:fell_asleep` 锚点与存活树 `:cannot_start`/`:stuck`；④ 新增可选持久化栏位 `diary_dropped`（默认 `0`，旧快照 100% 兼容）与 `Store.diary_total/1`，仅截断已写入 Hindsight 的日记前缀并确保 `mc-<cid>-d<idx>` 文档 ID 永不碰撞；⑤ `Brain.MindCore.finish_pump/1` 仅在 `outer/inner/memory` 全部空闲、超阈值且每游戏小时至多触发一次压缩，杜绝快照竞态并打 `npc_mind_core_store_compacted` 日志。
  - **WSL 验证证据（OTP 29.1.2 / Elixir 1.20.5）**：
    - `mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` **0 警告**；MindCore + Registry 6 文件 **133/133 全绿**；
    - **30 游戏日 × 12 重载 NPC（每日 70 任务 + 35 日记，共 25,200 任务 / 12,600 日记）离线确定性稳态证明**：Day 2 → Day 7 → Day 14 → Day 30 单 NPC 规模完全走平：`nodes 139→140→140→140`、`frames 139→140→140→140`、`facts 120→120→120→120`、`diary 48→48→48→48（dropped=1,002）`、Prompt `7.82→7.97 KB`、JSON 快照 `139→144 KB`、`QueueView.compute/2` `0.40–0.61 ms`；仅 Day 1 履职的 `watch` 岗位至 Day 30 `last_acted_on` 仍完好，12,600 条 Hindsight 日记文档 ID 零碰撞。
- **2026-12-04（10-NPC 并发实测 + HTTP/1 池与车道分流修复）**：
  - **10-NPC 本地并发实测（`.demo/observe/npc-scale10-soak-20261204/`，WSL prod release + PG16 + Hindsight 0.10.3 + ACP `claude-sonnet-5-5-low` 8 workers，运行 133.3s 后于 Claude 配额护栏优雅收尾并 0 残留清理）**：
    - **容量读数（验证青岚主机 `4600m app + 2048m hindsight` 充足余量）**：10 名 MindCore NPC 同时在线全程 `error_lines=0 / crashes=0 / slot_busy=0 / reason_10=0 / memory_recall_failed=0 / memory_retain_failed=0`；`voxim_spawn_fallback` 开局即现场救活 4/4 被遮挡出生点；BEAM RSS `485.0 → 548.1 MiB`（较 3 NPC 仅约 `+21 MiB/人`），10 库并发下 Hindsight 容器内存 `730.1 → 842.5 MiB / 2 GiB`；Jev `153/153`、slot `55/55`、tier `33/33`、inner `4/4` 全部零失败。
    - **新暴露的多 NPC 并发瓶颈**：冷启动 10 名 NPC 并发 `:review` / `:plan_empty` 命中 `NpcServer.Http` HTTP/1 池上限 `8` 与 `:interactive` 2s `pool_timeout`，产生 16 次 `outer_failed(:pool_timeout)`（同池亦承载 Hindsight 5 路并行召回，多 NPC 下 8 连接明显偏紧）。
  - **根因修复（先 RED 后 GREEN，42/42 全绿）**：
    - `apps/npc_server/lib/npc_server/http.ex`：`@http1_pool_size` 由初值 `8` 调至 `32`（按需懒建连）并导出 `http1_pool_size/0` 作为唯一事实源（`npc_http_lanes_test.exs` 复用）；
    - `apps/npc_server/lib/npc_server/brain/mind_core.ex`：新增 `outer_lane/1`，将自发后台规划触发（`:review`/`:plan_empty`/`:stuck`/`:idle_gap`）的表思考与前置召回分流至 `:background` 车道（30s `pool_timeout`），仅玩家来话/在途补槽（`:stop_and_think`/`:slot_open`）走 `:interactive` 车道（2s `pool_timeout`）；新增 `LANE-1`（`mind_core_live_wiring_test.exs`）；
    - WSL Linux 验证：`mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` 0 警告，`npc_http_lanes_test` + `mind_core_live_wiring_test` **42/42 全绿**。
- **2026-12-04（直连生产 DeepSeek 实测收口：10-NPC 容量压测 + Hello 56 3-NPC 真实 QUIC 玩家交互与冷重启全绿）**：
  - **prod release 同步**：已将 `48f43f92`（含 P1 #7、HTTP/1 32 池、`:background` 车道分流）重编至 WSL 生产发布包 `~/npc-mindcore-ue-20261202/voxim_server`，改由真实生产 DeepSeek API（HTTP/2 直连）+ 线上 Jev 执行全量验证（全程清理 0 残留容器与进程）。
  - **实测 1：10-NPC 直连 DeepSeek 10 分钟并发压测（`.demo/observe/npc-deepseek-scale10-20261204/`，`601.5s`，10 名零委派 MindCore NPC）**：
    - **并发通道与稳态达标**：`pool_timeout` 由修复前的 **`16 → 0`**；表思考车道分流真实落地（`outer_background_lane=1,009` / `outer_interactive_lane=568`）；全场 `error_lines=0 / crashes=0 / slot_busy=0 / reason_10=0 / inner_failed=0`（`outer_failed=3` 均为外部请求偶发失败，无进程崩坏），`voxim_spawn_fallback=4`、`body_admission_rejected=24`、`dialogue_speeches=1,213`；10 人并发 BEAM RSS `347.8 → 1,002.8 MiB`（`PG 61.2 → 83.0 MiB`）；10 分钟总计 DeepSeek 真实扣费约 `6.04 CNY`（缓存命中率 `72.7%`）。
    - **暴露的关键青岚容量边界（Hindsight 2 GiB 承压上限）**：10 名 NPC 并发全开（峰值同时达 ~50 路 ONNX 向量/交叉编码召回）时，`2048m` 限额的 Hindsight 容器在 `t=210s` 冲高至 `986.2% CPU / 1.791 GiB` 并于 `t=210..240s` 触发 OOM-Kill（随后产生 `memory_recall_failed=475`、`memory_retain_failed=91`）；服务端优雅降级无崩溃。**结论**：青岚主机（2 vCPU / 8 GB、`hindsight 2048m`）单容器安全承载 **3–5 名** MindCore NPC，若未来扩至 10+ 人需同步提高 Hindsight 内存/CPU 或在节点侧对 Hindsight 召回加并发信号量。
  - **实测 2：青岚 3 人编制 Hello 56 真实 QUIC 玩家交互 + DeepSeek + Hindsight + 冷重启端到端冒烟（`.demo/observe/npc-deepseek-qinglan-smoke-20261204/qinglan-smoke-result.json`，`151.1s`，`passed: true`）**：
    - **协议与真实玩家交互（Hello 56）**：通过 `AuthServer /ingame/auto_login` 与真实 TLS 1.3 QUIC 客户端（`quic_player_h56.exs`，`protocol=56`）登录并确认 3 名青岚居民（石砚、柳莺、林眺）全部在 AOI 可见；完成 3 轮真机对话——与石砚同会话 2 轮连续问答（准确回报当前砌石施工与背包实数 `16,777,216` 石料 / `8,388,608` 蕨草），与柳莺 1 轮问答（准确报出同场石砚与林眺及各自当下动向）。
    - **预算、Hindsight 与资源健康度**：`SpendBudget` 全程 `state=open / unpriced=0 / hindsight_read=ok`，本轮总成本 **`$0.174099`**（产品 `$0.123815` + Hindsight `$0.050283`）；3 库 Hindsight 全部 `failed_ops=0 / failed_consolidation=0 / mental_models=0`（石砚 `66` 节点 / `17` 文档，柳莺 `27 / 7`，林眺 `27 / 9`），容器内存 **`1,018 MiB / 2 GiB`**、CPU **`18.86%`**；BEAM RSS **`369.3 MiB`**，PG **`69.1 MiB / 768 MiB`**。
    - **冷重启无损恢复（`stop → start`）**：重启后 `bootstrap = %{enabled: 3, running: 3, status: :running}`，现场验证 `SB-2` 孤儿帧归一（`reconciled_orphaned=3`），三人 PG 状态（`nodes/facts/cursor` 与实时位置）无损恢复，`sim_window_sources` 重启前后恒定为 `3`。
    - **双启动全日志审计（boot1 + boot2）**：`error_lines=0 / crashes=0 / slot_busy=0 / pool_timeout=0 / reason_10=0 / outer_failed=0 / inner_failed=0 / memory_recall_failed=0 / memory_retain_failed=0`（`outer_background_lane=44 / outer_interactive_lane=36 / dialogue_reply_calls=6`）。
  - **青岚线上服上线前置现状**：服务端 `npc-life-20261111`（Hello 56，领先 `master` 且无分叉）已完成全部本地稳态、48h 跨日、30 日稳态、10 人容量探底、DeepSeek 生产通道、Hello 56 QUIC 玩家交互与冷重启闭环；剩余进青岚线上服前动作仅剩：① 将 `deploy/npc/qinglan/` 从旧 `brain: "npc"` 升级/补充 `mind_core` 青岚西门居民登记包；② 合并 `npc-life-20261111 → master` 并与 `../Voxim` 打包版本同步按 `../Voxim/Docs/Testing.md` §4.3 与 `deploy/README.md` 做版本化镜像联机冒烟与青岚切流（不触碰当前 `../Voxim` 未提交工作区）。
- **2026-12-04（青岚 MindCore 登记包落盘 + 60 游戏小时生产 DeepSeek 本地长跑 + `SLEEP-WIN-1` 信任边界修复）**：
  - **青岚西门 MindCore 3 人登记包（`b7cd3b84`）**：新增 `deploy/npc/qinglan/{residents_mind_core.json,register_mind_core.exs}`、更新 `deploy/README.md` 与 `apps/npc_server/test/npc_server/qinglan_mind_core_package_test.exs`（WSL Linux `2/2` 全绿），复用 E8 核定 Scene 1 西门坐标、石阶预制体 `324e53ee…` 与工坊料堆，并作为唯一事实源直接用于下述 60h 本地长跑。
  - **60 游戏小时（2.5 完整游戏日）生产 DeepSeek 本地长跑实证（`.demo/observe/npc-deepseek-qinglan-60h-20261204/report.md`，`Day 961 06:11 → Day 963 18:12`，墙钟 `9,000s`，直连生产 DeepSeek HTTP/2 + 线上 Jev + Hindsight 0.10.3 `2048m` + 末段 `stop → start 2` 大库冷重启，0 残留清理）**：
    1. **全周期零错误与零泄漏**：`boot1 + boot2` 全日志 `error_lines=0 / crashes=0 / slot_busy=0 / pool_timeout=0 / reason_10=0 / outer_failed=0 / inner_failed=0 / memory_retain_failed=0 / embedded=0`；`inner_started/finished=30/30`；`outer_background_lane=573 / outer_interactive_lane=322`；全部 895 次表思考中 Hindsight 召回仅 3 次 R3 超时（`0.3%`）；`sim_window_sources` 恒定 `3`。
    2. **P1 #7 `Store.compact/3` 首次线上跨日现场触发**：Day 3 跨越 48h 保留窗后柳莺自动触发 4 次 `npc_mind_core_store_compacted`（累计裁剪 `22` 节点 / `14` 旧帧，节点数走平于 `56..63`）；**BEAM RSS 60h 全程走平**：`361.2 (0h) → 402.8 (24h) → 410.8 (48h) → 411.8 MiB (60h)`（Day 2 → Day 3 仅 `+1.0 MiB`）。
    3. **Hindsight `2048m` 真 DeepSeek 100% 入库多日曲线**：60h 三库累计 **`626` 节点 / `245` 文档**（石砚 `213/72`、柳莺 `251/109`、林眺 `162/64`），**全部 `failed_ops=0 / pending_ops=0 / failed_consolidation=0 / mental_models=0`**；容器内存 **`1.201 GiB / 2 GiB`**、CPU **`0.53%`**、`oom=false / restarts=0`；跨日召回探针每问命中 **`39–67` 条记忆**（`4.95–8.44s`）。
    4. **真 DeepSeek 生产账单基准**：3 人青岚编制 60 游戏小时总计实耗 **`8.24 CNY`**（余额 `41.60 → 33.36 CNY`，Day 1 `2.30 CNY`、Day 2 `5.17 CNY`、Day 3 12h `0.77 CNY`），均摊 **`3.30 CNY / 游戏日`**。
    5. **大库冷重启无损恢复**：`boot2` `bootstrap = %{enabled: 3, running: 3, status: :running}`、`sim_window_sources=3`，`SB-2` 现场归一 3 帧孤儿帧（`f41`/`f70`/`f45`），0 错误。
  - **60h 长跑新捕获的 1 项行为缺陷及信任边界修复（`SLEEP-WIN-1`）**：
    - **根因**：Day 3 石砚（`06:44`）与林眺（`14:06`）在白天提前排入次日 `06:00` 睡眠时未带晚间 `window`/`not_before`，使其作为立即就绪 `:todo` 在白天被 `Decide` 启动长达 16–23 小时的睡眠。
    - **修复（先 RED 后 GREEN）**：在 `apps/npc_server/lib/npc_server/mind_core/accept.ex` 的 `accept_add_plan_item` 增加 `check_sleep_schedule/4`（要求 `0 < wake - max(now, window.from | not_before) <= 12h`，超 12h 显式拒收 `:sleep_duration_too_long`，早于起点拒收 `:sleep_until_before_start`），同步更新 `formats.ex` 与 `brain/mind_core.ex` 提示词；新增 `SLEEP-WIN-1` 单测先 RED 后全绿，WSL prod release 已同步重建。
- **2026-12-05（合并 `master` Hello 57 + 如园内存驻留/N-Scene 进 `npc-life-20261111`，提交 `5198bf3d`）**：
  - **合入范围**：合并 `master`（`dfed94e0`，含 `3a86c68c`/`55124111` 动量 Slice 4 表面响应历史与纯水阻力 Hello 57、`60b0dc4e` `hand_sensor/3` 竞态修复、`ffba7879` 世界内存驻留 / 如园 `O(owners)` 闭包 / N-Scene 扩展与 peer `ERL_FLAGS` 隔离），全部 MindCore/青岚/1a/1b/P0-P2/SLEEP-WIN-1 成果无损保留。
  - **冲突与隐式交互收口**：
    1. `apps/voxel_region/lib/voxel_region/collision_stream.ex`：同时保留 P0-A `owner_monitor` + `attach/4` 原子切换与 `master` 空队列 `:hibernate` 优化；
    2. `apps/scene_server/lib/scene_server/movement/player.ex`：`{:activate, ...}` 保留 `master` 的 `store.claim` + `boundary_miss_logged: false` 与 1b `sync_embedded_to_controller/1`；`:embedded` 分支 `energy` 元组升级为 Hello 57 10-tuple（补齐 `water_immersion=0.0`、`foot_surface_class=0`）；`consume_food/2` 与 `maybe_ack_pending_food/1` 对可选 `:authority_ref` 统一使用 `Map.get(..., :authority_ref)`；
    3. `apps/voxel_region/lib/voxel_region/world.ex`：`:material_snapshot` 同步恢复 `decoded_before` 与 `master` 新增的 `decoded_lru_before`，保持 P2-DEC-1 与 `DecodedCache` 一致；
    4. `apps/npc_server/test/npc_server/{npc_body_events_test,npc_body_cast_test,npc_body_crash_domain_test,npc_strike_test}.exs`：替身 `claims` 断言同步对齐 `master` `WorldServer.Session.claim/5` 的 `{:claim_deadline, ...}` 协议与 15s 默认超时。
  - **双端运动核身份与 WSL Linux 验证（OTP 29.1.2 / Elixir 1.20.5 / rustc 1.98.1）**：
    - `../Voxim/Plugins/VoximMovement/Native/tools/kernel_identity.py` 校验 `kernel_id = 80c931e77178af8ccb120313db456e759d1454d499710966ae5d1bea5af41ae6`（`177,768` 字节），与 `../Voxim/Docs/M1/runtime/P1/kernel-manifest.sha256` **逐字节一致**（未触动 `../Voxim` 工作区）；
    - `mix format --check-formatted` 通过、`MIX_ENV=test mix compile --warnings-as-errors` **0 警告**；
    - 跨 app 回归全绿：`mmo_contracts`（3 文件）**30/30**、`voxel_region`（5 文件）**17/17**、`gate_server`（`quic_connection_bounds_test`）**5/5**、`world_server`（`session_test`）**3/3**、`scene_server`（含 `voxim_native`/`surface_response`/`voxim_collision_transfer`/`voxim_scene`/`authority_multi_scene`/`geometry_recovery`/`teleport_to_spawn`）**51/51**、`npc_server`（12 文件含 `npc_body_*`/`npc_strike`/`route_embedded`/全部 `mind_core_*`/`qinglan_mind_core_package`）**147/147**；
    - WSL Hello 57 prod release 重建通过（`~/npc-mindcore-ue-20261202/voxim_server`，Linux NIF `voxim_movement_nif.so` `sha256 = 98aa2c8ce8242b76c433613963c1fc475c242e6231ee3e40bd3de0b4b0ed8c5f`）。
