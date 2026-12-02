# NPC 底座修复、唯一能力表（SSOT + 白名单）与原生 Elixir 四层心智产品化（2026-12-01）

> **分类**：NPC 产品化与能力收敛实施决策稿（`AGENTS.md` §3.8）。
> **状态**：**用户已批准（2026-12-01：“认可，按你的计划开始”），实施中。**
> **上位文档**：
> - 四层总框架稿 [`2026-11-25-npc-four-layer-framework-decision.md`](2026-11-25-npc-four-layer-framework-decision.md)
> - 整洁化与直接填槽稿 [`2026-12-01-npc-direct-slot-binding-and-cleanup-decision.md`](2026-12-01-npc-direct-slot-binding-and-cleanup-decision.md)
> - 角色能力函数库 [`2026-10-07-character-capability-library.md`](2026-10-07-character-capability-library.md)
> - 通用心智稿 [`2026-11-21-npc-generic-mind-decision.md`](2026-11-21-npc-generic-mind-decision.md) §7
> - 测试规范 [`../../../../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 一、目标与范围

解决 2026-12-01 全貌审查查出的三大系统性断层：
1. **底座断层**：修复 `NpcServer.Body`、`WorldRequest`、`Perception` 与 `VoxelRegion.World.Tools` 中已证实的 P0 崩溃、消息丢弃、液体穿透和场感知剥离缺陷；
2. **多表分裂**：将散落在 `atoms.json`、4 份 `en_atoms*.json`、`semantic_types.json["arg_sources"/"atoms"]`、`RESULT_CONTRACTS` 与旧 `Offers.coverage/0` 的事实源一次性收敛回 **`NpcServer.Abilities` 单表 + 世界覆盖门禁测试 + `profile` 白名单**，实现“系统新增能力不漏接、分批开放只改白名单”；
3. **原型转产品**：停止在 Windows Python / WSL 隐藏节点桥上继续堆砌功能，直接将经过 M-3k.1 验证的四层/三循环心智原生实现为 Elixir `NpcServer.MindCore.*`，并同步根治审查发现的全部 M-3k.1 P0/P1 状态机硬伤，接通 PG 持久化、Hindsight、`SpendBudget`、`NpcServer.Http` 与真实 `WorldTime`，最终接入唯一生产根 `"npc"` 并按 Stage A→D 完成实跑验收。

---

## 二、收敛后的唯一能力表与四层 OTP 架构

```mermaid
flowchart LR
  subgraph Authority["游戏世界权威"]
    ACC["VoxelRegion.Access.@messages<br/>+ SceneServer.Movement.Intent"]
    DL["Player / Scene 下行事件<br/>BodyState · ToolState · ProjectileHit<br/>Speech · Relocate · SpeedScale · 0x83"]
  end

  subgraph SSOT["唯一 NPC 能力与事件契约（门禁 1：漏接即红）"]
    AB["NpcServer.Abilities 单表<br/>name / group / access_ref<br/>params(+sem) / en_description<br/>result_schema / project / build"]
    BD["NpcServer.Body<br/>唯一会话/事件 owner"]
  end

  subgraph Policy["唯一开放控制：白名单"]
    WL["profile 白名单<br/>groups · tools · spells · skills<br/>+ 固定极小动态句柄黑名单<br/>(site/route/person/target_handle/instance)"]
  end

  subgraph MindCore["原生 Elixir 四层心智（NpcServer.MindCore.*）"]
    ST[("Store<br/>单写者 + DataService PG")]
    L2["Decide / QueueView / Candidates<br/>Jev 3 判断点 + 规则派生槽校验"]
    L1["Slot / Executor<br/>单执行槽 + Body.cancel_skill"]
    L3["Outer / Inner<br/>DeepSeek /beta strict（可作废重开）<br/>+ Hindsight + SpendBudget"]
  end

  ACC -->|"门禁 1 覆盖测试"| AB
  DL --> BD
  AB --> WL
  WL --> L3
  WL --> L2
  WL --> L1
  BD <-->|"事件 / 原子命令"| L1
  BD -->|"Body/Hit/Speech 事实"| ST
  L2 <--> ST
  L3 <--> ST
```

---

## 三、核心决策项（P-1 至 P-6）

### P-1：`NpcServer.Body` 协议事件全接管与 `g=6` 崩溃修复
- **修 `g=6` 崩溃**（`body.ex:525-545, 1555`）：`Body.outcome/2` 与 `handle_info({:npc_world_result, ...})` 显式匹配 `{:area, seq, receipts}`，返回 `%{status: :done, data: %{seq: seq, receipts: Enum.map(receipts, &ToolAction.public_receipt/1)}}`，消除 `CaseClauseError`。
- **接管被静默丢弃的关键下行**（`body.ex:678` 之前）：
  - `%Session.ToolState{}`（受击回执，含 `source_id`/`part`/`action_seq`/`life`/`recoverable`）→ 存入 `state.recent_hits`（有界尾部）并立刻调用 `think(state, {:hit, receipt})`；
  - `%Session.ProjectileHit{}` → 同上，立刻调用 `think(state, {:projectile_hit, hit})`；
  - `{:mmo_voxel_bytes, id, <<0x83, ...>>}` → 用 `MmoContracts.Voxel.Codec.decode/1` 解码实时更新 `state.caster`（不再等第一次施法后才有初态）；
  - `%Voxel.Relocate{}` → 立即终止在途 `move_to`（返回 `rejected :relocated` 或清空当前寻路路径），不让死亡复活后的 NPC 继续朝旧坐标瞎走；
  - `%Movement.SpeedScale{}` → 缓存 `state.speed_scale` 供 `govern/3` 遵循冻伤/施法限速；
  - `%Session.BodyState{}` → 检测关键状态跃迁（`status` 变为 `:dying`/`:dead`/复活、出现或解除 `nutrition.hunger` 或热/冷/机械伤病、生命显著下降）时触发 `think(state, {:body_changed, summary})`；
  - `Body.observe/1` 公开只读 `body_state` 与 `caster` 字段，打通 CLI/日志可观测面（AGENTS §3.2）。

### P-2：液体探测射线修复与 `Perception` / `WorldRequest` 补齐
- **修 `probe_toward` 穿透液体 Bug**：
  - 根因：`world_request.ex:218` 构造 `probe_toward` 恒传 `material: 0`，撞上 `world/tools.ex:45`（`Phase.liquid? and r.material != target.material and tool["action"] not in ["phase.cool","phase.heat"] -> {nil, s}`），导致用 `liquid.scoop` 工具探测水/岩浆时直接穿透打到水底。
  - 修法（最小正交，唯一 owner 在 `world/tools.ex:45`）：在 `tool_target/4` 的液体判定中放行 `tool["action"] in ["phase.cool", "phase.heat", "liquid.scoop"]`（仅 `action == 0` 探测或 `liquid.scoop` 工具命中液体表层时返回该液体目标，普通挖掘/放置工具仍穿透液体打固体，不破坏现有玩家水下挖掘行为）。同步核查 `voxel_region` 现有液体测试防回归。
- **补齐 `Perception` 世界场与目录投影**（`perception.ex`）：
  - `read(:inspect)` 保留 `[:seq, :property_states, :protection, :property_context, :liquid_quantities, :semblances]`（全部来自既有 `World.simulation_snapshot/3`，零额外 World 查询）；
  - `project(:inspect)`：
    - `attachments`（`g=3`）补齐可选热电开关字段（`temperature_kelvin`, `burning`, `closed`, `power_w`, `current_a`, `stored_j`）；
    - `components`（`g=2`）补齐可选热/火/开关字段；
    - 新增 `cells`（`g=0/1` 中带热/燃烧/燃料/开关/损伤状态的活跃格，按距离取最近 `@nearest` 个并附 `target` 句柄）；
    - 透传 `protection`（保护区列表）与 `semblances`（拟态列表，供 `act.dispel` 发现目标）以及 `ambient_kelvin`。
  - `read(:materials)` 补齐热/燃烧/液散/电路基础属性标识（`liquid`, `loose`, `flammable`, `circuit_switch`），`read(:tools)` 补齐 `target_mode`；
  - `WorldRequest.shape(:cast_spell)`：允许从命令传入可选 `semblance`（默认 `{0, 0}`），解除 `act.dispel` 死锁。

### P-3：`NpcServer.Abilities` 唯一能力表收敛与世界覆盖门禁
- **唯一能力表元数据**：每个 `Abilities` 条目原地扩展（向后兼容旧调用方）：
  - `en_description`：英文说明（数字由源常量插值，供四层心智直接消费，消灭 4 份 `en_atoms*.json`）；
  - `params` 参数规格支持 `{key, spec, sem: atom()}`（或元字段 `sem`），一份规格同时驱动 strict JSON Schema、译码、以及四层心智的槽位与来源推导；
  - `result_schema`：声明输出路径类型（如 `probe_toward`、`inspect`），消灭手写 `RESULT_CONTRACTS`。
- **世界 → NPC 自动覆盖门禁测试**（新文件 `apps/npc_server/test/npc_server/npc_world_coverage_test.exs`）：
  - 直接读取 `VoxelRegion.Access` 的全部 `:character_intent` 消息标签，以及 `MmoContracts.Session` / `Voxel` 的角色关键下行结构，断言每一项**要么已接入 `Abilities` / `Body`（可验证存在），要么在显式、带理由的排除清单中登记**（如客户端本地渲染流、暂缓项 `beacon`/`ore_sort`）；
  - 世界侧以后新增任何角色能力而不登记，本测试即红。

### P-4：规则派生替代手抄表 + 解放 `DISALLOWED_IN_WAYS` + `profile` 分批白名单
- **规则派生**：四层心智直接消费 `Abilities.entries(profile)`，不再维护 `atoms.json`、70 行手抄 `arg_sources` 或 8 原子硬封禁 `DISALLOWED_IN_WAYS`。
  - L1 经验模板守 U-13：凡带空间/句柄/材料/工具 `sem` 的参数须经 `$param` 或 `$result`；
  - L2 `bindings` / `fill_slot` 守 U-25：仅固定极小**动态句柄黑名单**（`[:site, :route, :person, :target_handle, :instance]`）禁止手填（允许 `pick` 系统候选或 `$result`），其余白名单类型（含 `cell`、`place`、`source`、`direction`、标量、`open`、`nullable`）均可合法绑定；
  - `how: {"way": atom}` 仅允许全部参数已完整可绑/可列的原子，杜绝 22/24 原子直写死锁。
- **分批开放只改白名单**（`profile`：`groups` + `tools` + `spells` + `skills`）：
  - 第 1 批（默认居民）：`[:move, :sense, :act, :build, :inventory, :dialogue, :skill]` + 基础工具带（镐/火把/开关工具）+ 全量生存/受击/对话事件；
  - 第 2 批（液体/热电/附件/自由建造）：加 `:liquid` + 水桶/冷热工具；
  - 第 3 批（按角色定制）：守卫加 `:attend` + 武器（`g=5/6`），法师加 `:magic` + `spells`，工匠加 `ore_sort`/`design_house`。

### P-5：原生 Elixir 四层心智 `NpcServer.MindCore.*`（吸收 M-3k.1 全部 P0/P1 修复）
在 `apps/npc_server/lib/npc_server/mind_core/` 实现干净、短小、单职责的 Elixir 模块群：
1. `Store`：单写者不可变状态 + 增量更新（不做全表深拷贝）+ `DataService.NpcMemory` PG 持久化与冷重启加载；
2. `Semantic` & `Formats`：从 `Abilities.entries(profile)` 实时派生工具表与 DeepSeek `/beta` strict schema（含 M-3k.1 `POINT` + `nullable` 合法化，0 `strict_problems`）；
3. `QueueView`：14 态 F-7 + 卡住 F-8 + 补 `window.to` 定时器（消除 13 小时卡死）；
4. `Accept`：一次性信任边界校验（共享 `bindings` / `fill_slot` 校验器、并发安全原子提交、无 `self.notes` 竞态）；
5. `Candidates`：列举器（`held_material` 过滤 `edible`、`sites` 过滤 `Protection`/`EditBounds`、补 `target_handle`/`instance` 列举、支持 `scene_id` 作用域）；
6. `Render`：渲染完整生存状态（`status`/`core_k`/`skin_k`/`protein_g`/`injuries`）、`caster`、受击与来话（带 `conversation_id`）、Hindsight 召回片段；
7. `Decide` / `Slot` / `Outer` / `Inner` / `Importance`（OTP 进程）：
   - 根治 `SLOT_ANSWERS` 消费后清理 + `region_prebound` 含 `SLOT_ANSWERS`（修 P0-1 B-7 崩溃）；
   - `Slot` 睡眠步发 `StepDone` 支持抢占、空闲态持续接收 Body 事件（不再靠轮询）、`GoIdle` 携带 `frame_id`、打断时真调 `Body.cancel_skill`；
   - `Outer` 落地 **漏洞 1（紧急事件取消/作废在途 L3 会话并重开）**、`still_empty` 对齐 `WILL_START_STATES`、`FACT_SAID` 写 `judged: true`、会话出错必交回 `MindChanged` 不死锁、接入 `NpcServer.Http` + `ModelUsage` + `SpendBudget` + `Hindsight`。

### P-6：生产材料对齐与 Stage A→D 门控验收
- 统一按玩法域维护联调与生产 `VOXIM_PRODUCTION_MATERIALS` 清单（含基础建材 + 目录可食植物 34/36/39 + 已验收合成/热电/液体材料）；
- 验证严格按 [`Testing.md`](../../../../Voxim/Docs/Testing.md) 逐级门控：Stage A 底座单测与集成 → Stage B Elixir 四层纯算法与单 VM 集成（含 PG 冷重启、Hindsight、SpendBudget、多工具/生存/对话）→ Stage C 接入 `"npc"` 唯一生产根 → Stage D 真实多人世界 + 真实 Voxim UE 客户端短场景与长稳。

---

## 四、测试矩阵（按 `../Voxim/Docs/Testing.md`）

| 阶段 | 测试项 | 层次 | 最小证伪断言（改前红、改后绿） |
|---|---|---|---|
| **P-1** | `npc_body_events_test.exs` | 算法 + 真实 Body 集成 | ① `g=6` `{:area, seq, receipts}` 正常完成不崩 `CaseClauseError`；② `%Session.ToolState{}` 与 `%Session.ProjectileHit{}` 通知 Brain；③ `0x83` 更新 `caster` 并经 `Body.observe/1` 可读；④ `%Voxel.Relocate{}` 取消在途 `move_to`；⑤ `BodyState` 异常跃迁通知 Brain |
| **P-2** | `liquid_probe_world_test.exs` + `npc_perception_inspect_test.exs` | 真实 World 集成 + 算法 | ① 用 `liquid.scoop` 工具经 `probe_toward` 命中水格返回 `g=0` 液体 `target` 并成功 `scoop`（同时普通镐仍穿透水打水底石不回归）；② `inspect` 投影含 `g=0` 热/火/开关活跃格、`g=3` 热电字段、`protection` 与 `semblances`；③ `cast_spell` 支持非零 `semblance` |
| **P-3** | `npc_world_coverage_test.exs` + `npc_abilities_test.exs` | 算法（门禁） | ① `Access.@messages` 全部 `:character_intent` 减去显式排除清单 100% 落入 `Abilities`（反例：临时注掉任一能力或加未登记意图即红）；② `Abilities` 每条目带非空 `en_description` 与参数 `sem` |
| **P-4/5** | `mind_core/*_test.exs` | 算法 + 单 VM 集成 | ① `SLOT_ANSWERS` 填区域后 `source` 答 `none_fits` 不崩 `ValueError`；② 睡眠可被高档抢占、`window.to` 按时触发、`still_empty` 不空转、`FACT_SAID` 不自打断、`held_material` 过滤非食物；③ L3 遇高优 `heard`/`hit` 作废重开、出错交回 `MindChanged`；④ PG 冷重启恢复 Store 不丢进度 |
| **P-6** | 唯一生产根短场景 + UE 实跑 | 真实 release + UE | 3 NPC + 真实 Voxim UE 客户端：多轮对话（<120s 续聊）、生存/热液/建造交互、保护区避让、跨重启恢复、UDP/4266 与内存/花费达标 |

---

## 五、进度日志

- 2026-12-01：完成全貌四路并行审查（见对话审计报告），用户拍板按计划推进；起草本决策稿并核实 WSL 工具链（`~/voxim-toolchains/otp-29.1.2` + `elixir-1.20.5`）。
- 2026-12-02：**Phase 1（P1-A / P1-B / P1-C）全部完成并通过 RED → GREEN 验证**：
  - P1-A：`MmoContracts.Voxel.Codec` 补 `0x83` 解码；`NpcServer.Body` 修复 `g=6` `{:area, seq, receipts}` `CaseClauseError`，接管 `%Session.ToolState{}`、`%Session.ProjectileHit{}`、`0x83` 魔力/相干度、`%Voxel.Relocate{}`、`%Movement.SpeedScale{}` 与 `%Session.BodyState{}` 状态跃迁事件并在 `Body.observe/1` 公开；`Runtime` 与既有 `Brain.*` 安全透传/忽略。`npc_body_events_test.exs` 0/9 红 → 9/9 绿，`magic_wire_test.exs` 5/5 绿。
  - P1-B：`VoxelRegion.World.Tools` line 45 放行 `"liquid.scoop"` 探测液面（普通工具仍穿透液体打水底石）；`NpcServer.Perception` 补齐 `inspect` 的 `g=0/1` 活跃格、热电开关字段、`protection`/`semblances`/`liquid_quantities`（JSON 安全化）与 `materials`/`tools` 目录标志；`WorldRequest` 与 `Actions.spells/1` 解除 `semblance` `{0, 0}` 硬编码。`liquid_probe_world_test.exs` 改前红 → `voxel_region` 液体 25 绿；`npc_perception_inspect_test.exs` 改前 5 红 → `npc_server` 56 绿。
  - P1-C：`NpcServer.Abilities` 收敛为唯一能力事实源（全 9 域 + 8 技能补齐 `en_description`、`sem`、`result_schema` 与 `atom_specs/1`）；新增“世界 → NPC”自动覆盖门禁 `npc_world_coverage_test.exs`（核对 `Access.messages/0` 全部 `:character_intent`、`Abilities` 完整性与 `Body` 下行），同步更新 `npc_cast_world_test.exs` T4.2 断言入场 `0x83` 初态。改前红 → 57 + 4 + 8 全绿。
- 2026-12-02：**Phase 2（P2-A / P2-B / P2-C / P2-D）原生 Elixir 四层心智全部完成并通过端到端真实 World/Body 集成验证**：
  - P2-A：`MindCore.{Store, QueueView, G0}`（单写者、`consume_slot_answer/3` + `answered_slots` 根治 P0-1、无损 PG JSON 持久化、`window.to` 定时器根治 P1-7、`judged: true` 根治 P2-2、16 条动态 `:tool` G0）。15/15 绿。
  - P2-B：`MindCore.{Formats, Accept}`（直接消费 `Abilities.atom_specs/1` 零手抄表、解放原 8 禁用原子并守 U-13/U-25、`BINDING_VALUE` 支持 `POINT`+`null`、DeepSeek `/beta` `strict_problems == []`、白名单改 `profile.groups` 自动生效）。30/30 绿。
  - P2-C：`MindCore.{Candidates, Render, Decide, Executor}`（`eat` 过滤 `edible`、`site` 过滤保护区与 `EditBounds`、完整生存/受击/对话渲染、漏洞 1 紧急 `{:cancel_outer, _}`、睡眠发 `step_done`、`GoIdle(frame_id)` 隔离、`$result` 数据树管道）。45/45 绿。
  - P2-D：`MindCore.DeepSeek`（`Http`+`ModelUsage`+`SpendBudget`）、`Jev` 50KB 长上下文头、`NpcServer.Brain.MindCore` OTP 运行时（冷重启持久化、空闲感知、异步取消、出错必交回不死锁）、`Registry.brain("mind_core", _)` 与真实 `Body`+`Scene`+`World` 端到端集成测试 `npc_mind_core_integration_test.exs`。107 项全绿，0 编译警告，全量 `mix format --check-formatted` 通过。
- 2026-12-02：**Phase 3 实跑前接线补齐 + Stage D 真实世界/真实模型实跑全部通过（G0–G5 全绿）**：
  - 实跑前接线与缺陷拦截（提交 `5f54b2f7` + 本次退避补丁）：
    - 新增 `NpcServer.MindCore.WorldQuery`（`run/6` + `enrich_candidates_ctx/6`），把表思考 7 个只读查询与槽位候选上下文全部经权威 `WorldServer.Movement.route/1 → VoxelRegion.World` 接通并统一经 `Context.plain/1` 保 JSON 安全；
    - `Brain.MindCore` 的 3 路 Jev 调用统一改走 `Jev.body/3` + `Jev.request_selection/4` + `Jev.top1/1`（免于 `verdict/3` 的 0.85 置信度硬拒绝并全量计入 `ModelUsage`；实跑中真实 `jev-1.14.0` 返回了 `0.31`、`0.82`、`0.96` 置信度，验证该改造为关键防线）；
    - `MindCore.DeepSeek` 自动规范化官方 `api.deepseek.com` 路径至 `/beta/chat/completions` 并补默认 `reasoning_effort`（表 `"low"` / 里 `"high"`）；
    - `--dry-run` 预演暴露并顺手修复 **表思考失败/无进展 60Hz 重试风暴缺陷**：`Brain.MindCore` 现对 `{:error, _}` 显式打 `npc_mind_core_outer_failed` 告警并进入指数退避（默认 2s 起步、上限 30s），`Decide.step/3` 尊重 `outer_blocked?` 仅阻断 `plan_empty`/`stuck` 重复触发而不阻断紧急来话/受击中断（`mind_core_live_wiring_test.exs` 8/8 红→绿）。
  - Stage D 实跑证据（驱动与产物位于 `.demo/observe/npc-mindcore-live-20261202/`，含 `plan.md`、`run_live_smoke.exs`、`dry_run-result.json`、`live-result.json`）：
    - **环境**：真实发布材料/工具目录（`79b3c5d7...fc1.json`，25 种对齐生产材料 + 真实热环境 + 保护区 + 石池水格 `(2,63,0)`）+ 真实 `VoxelRegion.World` + 真实 `SceneServer.Movement.Scene` + 真实 `NpcServer.Body`/`Runtime`/`Brain.MindCore` + 真实 `deepseek-flash`（`/beta` strict）+ 真实 `jev-1.14.0`（TypeSafe `/v1/systemone`）。
    - **`--dry-run`**：G0–G5 全绿（4.48s，0 报错）。
    - **`--live`**：G0–G5 一次全绿（49.37s，DeepSeek 11 次全 200 OK、Jev 3 次全 200 OK，0 报错、0 重试）：
      - **G0/G2**：Body 入场就绪 `[0.5, 64.91, 0.5]`；`read_catalog` 含 Fern(34) `edible` 与 Water(21) `liquid: true`；`inspect` 含保护区且可 JSON 编码；`eat` 候选过滤仅列 `[34]` 不列石头；工具 11（`liquid.scoop`）射线探测水池格 `(2,63,0)` 命中 `material=21, g=0`。
      - **G1**：真实 `deepseek-flash` 6 轮自主调 `query_balances` / `read_catalog` / `survey` / `note_region` / `note_source` / `inspect` / `look` / `add_plan_item` / `add_command` / `close_plan_item` / `write_journal`，经真实 `jev-1.14.0` 评档（`tier=2, conf=0.31`）后在真实 `VoxelRegion.World` 上实际落块围砌水池石沿（消耗 8,388,608 石料）并产出 `:outcome` 事实。
      - **G3（含漏洞 1 现网触发）**：注入 Alice 来话 `conversation_id=77` → `jev-1.14.0` 判 `stop_and_think (0.96)` → 立即触发 `npc_mind_core_cancel_outer reason=:heard` 强杀在途 `plan_empty` 表思考 worker → 新表思考携带 `conversation_id=77` 回复 Alice 并准确报出施工后的真实权威库存（8,388,608 石料/煤/蕨草与已建好的水池石沿）。
      - **G4/G5**：注入受击（`source=600`）与饥饿（`nutrition.hunger`）均写入事实、渲染可见并由 Jev 判停（`0.82`）；Body 停机冷重启后无损恢复 Store（`nodes=3, facts=5, decide_cursor=2`）。
    - **主机健康基线**：Windows UDP 端口 `115 → 117`（无泄漏），`Tcpip 4266` 最新 `RecordId=130995` 未增长，无残留临时 BEAM 进程。
- 2026-12-02：**边干边聊（`answer_while_working`）正交通道 + Step 1 多 NPC 生产 release / PG16 / 真实 Hello-44 QUIC 联机实跑全部通过（M1–M5 全绿）**：
  - **设计与增量补丁**（`201fab04` / `133120eb` / 本次寻址标识修复）：
    - `Decide.apply_fact_judgment/4` 新增 `:answer_while_working` 分支（推进 `decide_cursor` 但**不发 `:go_idle`、不置 `awaiting_thought`**，仅派发 `{:answer_while_working, fact_id}`），让正在施工/巡逻的 NPC 无需强断任务即可边干边聊；
    - `Brain.MindCore` 将 `:heard` 的 Jev 选项由 2 项扩为 3 项（`carry_on` / `answer_while_working` / `stop_and_think`，非 `:heard` 保持 2 项），增设正交 `workers.dialogue` 单轮写作通道（仅暴露 `say` 工具，最多 1 并发），并用 `pending_says` 追踪 `say` 权威回执（`:done` 落 `judged: true` `:said`，拒收记 `npc_mind_core_say_rejected` 并落 `judged: true` `:world_event`）；
    - **现网联跑真实抓出的 2 个缺陷均完成 RED→GREEN 闭环**：① `run_real_dialogue_reply/6` 过滤 `Formats.outer_tools/1` 的 OpenAI 结构（`get_in(&1, ["function", "name"]) == "say"`，修复 `KeyError`）；② `:heard` 事实文本补充明确寻址标识（`addressed to you` / `addressed to actor X, NOT to you` / `broadcast nearby`）并提示 Jev 旁听他人一对一对话优先 `carry_on`，根治多 NPC 旁听误抢答与互相 ping-pong。`mind_core_live_wiring_test.exs` 11/11 全绿，0 警告。
  - **Step 1 生产 release + PG16 + 真实 Hello-44 QUIC 多 NPC 实跑证据**（产物位于 `.demo/observe/npc-mindcore-ue-20261202/step1-result.json`、`quic-player-result.json`、`release-boot1.log`、`release-boot2.log`）：
    - **环境**：原味 WSL Linux 生产版 `voxim_server` release（`/home/dyz/npc-mindcore-ue-20261202/voxim_server`，Hello 44，加载 `release-20261102/local-server` 真实地形世界与 `e6db8dee...json` 目录）+ 隔离 PostgreSQL 16 容器（`127.0.0.1:27950`）+ 3 名并发 `MindCore` NPC（石砚 / 柳莺 / 林眺）+ 真实 `AuthServer /ingame/auto_login` 与真实 TLS 1.3 `:quicer` Hello-44 玩家连接（`LivePlayer`）+ 真实 `deepseek-flash` + 真实 `jev-1.14.0`。
    - **M1–M5 全绿（142.39s）**：
      - **M1**：3 名 NPC 经 `NpcServer.Registry.put/2` 注册、在真实场景落地（`y=512.91/513.91`）并持久化 `mind_core` Store 至真实 PG16；
      - **M2+M3**：真实玩家经 HTTP `/ingame/auto_login` + TLS 1.3 QUIC 完成 `Hello 44 → SessionStart → Ready → InputStart`，AOI 看见全部 3 名 NPC；完成 3 轮真实线上对话（Turn 1 问石砚正在做什么、Turn 2 复用同一 `conversation_id=16338543028027317861` 多轮追问、Turn 3 转向柳莺），3 轮 `SayResult` 全为 `"ok"` 且均收到贴合实况的真实回复（柳莺自然转述了石砚整袋与林眺勘雪的现况）；
      - **M4**：冷重启 `voxim_server` release 后 `NpcServer.Bootstrap.status()` 自动拉起 `enabled: 3, running: 3`，3 名 NPC 的 `version`/`nodes`/`facts`/`cursor` 与重启前 PG16 快照完全一致（石砚 `53/1/16/15`、柳莺 `46/4/14/14`、林眺 `84/5/17/16`）；
      - **M5 与日志审计**：Boot 1 共完成 `outer_calls=40`、`dialogue_reply_calls=6`（真实触发 `answer_while_working`）、`jev_calls=53`，`release-boot1.log`（1921 行）与 `release-boot2.log`（125 行）全程 `0` 条 `[error]`、`0` 次 worker 崩溃、`0` 次 `say_rejected`；清理后 Windows UDP `114 → 117`、`Tcpip 4266` 最新 `RecordId=130995` 未增长。
    - **透明边界说明**：代理工具受限壳内拉起打包版 `Voxim.exe`（含匹配 Hello 44 的 `release-20261112-qinglan\Package\Windows\Voxim\Binaries\Win64\Voxim.exe`）会触发 Windows 加载器 `0xC0000142`（`STATUS_DLL_INIT_FAILED`），未做任何绕过；视觉桌面入场需在用户本机桌面会话手动启动该 `Voxim.exe` 直连本 release。
- 2026-12-02：**MindCore ↔ Hindsight 0.10.3 长期情景记忆闭环落地 + 跨 20 条滑窗/冷重启实跑验收全绿（H1–H5）**：
  - **实现与复用设计**（零重造轮子、正交解耦）：
    - `MindCore.Store` 新增受 `:memory` 单写者保护的持久化游标 `retain_cursor` / `retain_diary_cursor` 与事实/日记 `at_ms` 时间戳（`from_map/1` 平滑兼容无新键的旧 PG 行）；
    - 新增 `NpcServer.MindCore.Memory`（复用 `NpcServer.Life.Hindsight` 作为唯一 HTTP 适配器，bank 沿用 `"npc-life-<cid>"` 自动纳入 `NpcServer.SpendBudget` 计量；复用 `NpcServer.Mind.merge_recalled/1` 与 `Mind.recalled/2` 合并去重与相对时间渲染）：
      - **后台 Retain**：过滤 `person_entered`/`person_left` 路人噪音，将高价值事实与日记写为第一人称且带 `名字 (actor <cid>)`、`actor:`/`place:`/`kind:` 标签和稳定幂等 `document_id`（`mc-<cid>-f<id>` / `mc-<cid>-d<idx>`），失败不推进游标并指数退避重试；
      - **按处境多路 Recall**：表思考（`outer`）、边干边聊（`dialogue`）走 `:interactive` 车道，里思考（`inner`）走 `:background` 车道；按 R1（当前说话者优先 + 最近附近人，至多 2 路 `tags: ["actor:<cid>"]`）→ R2（16m 内最近已知区域 `tags: ["place:<name>"]`）→ R3（当前话题或未了关切语义召回）并行召回注入 `Render.mind/4` / `Render.inner_view/4` 的 `# What I remember (recalled)` 段；Jev 毫秒级快判不查 Hindsight；
    - `Registry.brain("mind_core", _)` 自动接通 `NPC_LIFE_HINDSIGHT_URL`（支持注册参数 `hindsight_url` 覆盖）；离线/单测覆盖见 `mind_core_memory_test.exs`（MindCore 全套 46/46 全绿、0 警告、格式化通过）。
  - **真实 Hindsight 0.10.3 跨滑窗 + 冷重启实跑证据**（产物位于 `.demo/observe/npc-mindcore-hindsight-20261202/hindsight-live-result.json`、`release-boot1.log`、`release-boot2.log`）：
    - **环境**：生产镜像 `voxim-hindsight:e7-0.10.3-20261120`（独立容器 `127.0.0.1:27961`）+ 隔离 PG16 + 原味 WSL `voxim_server` release（`SpendBudget` 启用 `state=open, hindsight_read=ok, consolidation=ok`，自动计量 `product_usd=$0.020957` + `hindsight_usd=$0.008887`、`unpriced=0`）+ 真实 Hello-44 QUIC 玩家（`VaultOwner`）+ 真实 `deepseek-flash` + 真实 `jev-1.14.0`。
    - **H1–H5 全绿（191.43s）**：
      - **Boot 1（种入与写入）**：`VaultOwner` 经真实 QUIC 对石砚说出密语 `Amber-Crane-749` 与承诺“明早送三根橡木梁”；后台异步 retain 完成建库 `npc-life-89879744512` 并抽取 `total_nodes=10`（`experience: 3, observation: 2, world: 5`）、`total_links=49`，`retain_cursor` 推进至 `4`；
      - **冷库滑窗彻底清空（H3）**：停服后向 PG16 注入 25 条无关日常事实（`total_facts=29, retain_cursor=29`）并清空本地 `diary`/`understanding`，断言最近 20 条事实含密语为 `false`；
      - **Boot 2（冷重启纯 Hindsight 召回，H4）**：冷重启后 RAM `dialogue` 为空、PG16 恢复 `retain_cursor=29`；`VaultOwner` 以全新会话 `conversation_id=0` 再次经 QUIC 询问密语与约定 → 石砚触发 2 路并行召回（`routes=2 ok=2 failed=0 items=5 latency_ms=472`），一字不差答出 `Amber-Crane-749`、三根橡木梁及次日日期 `2026-12-03`；
      - **日志与基线（H5）**：两轮日志 `0` 条 `[error]`、`0` 次崩溃；清理后 Windows UDP `124 → 120`、`Tcpip 4266 RecordId=130995` 不变。
- 2026-12-02：**人类式双通道情景记忆（情景线索联想 + 主动 `recall_memory` 工具）落地与跨人跨地实跑通过（E1–E5 全绿）**：
  - **设计与实现**（依据 Tulving 编码特异性原则：直觉情景触发 + 主动战略检索双通道）：
    - **事前情景线索增强（[memory.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/mind_core/memory.ex)、[mind_core.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/brain/mind_core.ex)）**：`outer_recall_focus/3` 在 `:slot_open` / `:stuck` / 活跃帧 / 开着的高优待办上自动提取任务主题（`what + why` + 当前待填槽位）、已绑定人物（`focus_actor`）与目标区域（`focus_place` 或文本提及的已标注区域）；`Memory.build_recall_queries/3` 的 R2 在“身处 A 区、思考 B 区”时同时并行召回目标区与脚下区，R3 按来话或当前任务主题语义召回；
    - **主动检索工具 `recall_memory`（[formats.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/mind_core/formats.ex)、[memory.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/mind_core/memory.ex)）**：向表思考（`outer_tools`）与里思考（`inner_tools`）统一暴露只读工具 `recall_memory(query, actor_id, place)`（满足 DeepSeek `/beta` 严格模式零违例；单标签 `any_strict`、双标签 `all_strict`、无标签全库语义召回），经 `default_query_fn` / `inner_query_fn` 直连 `Memory.query_memory/3` 并记 `npc_mind_core_memory_tool_recalled`；
    - **单测验证**：`mind_core_formats_accept_test.exs` 与 `mind_core_memory_test.exs` 新增场景全绿（MindCore 48/48 通过，0 警告，格式化通过）。
  - **真实 Hindsight 0.10.3 陌生第三人跨人跨地实跑证据**（[episodic-live-result.json](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-hindsight-20261202/episodic-live-result.json)）：
    - **Boot 1**：`OldZhou`（`cid=168527138818`）告知石砚“把青铜罗盘藏在 `north_bridge` 第三个桥拱下”，后台 retain 写入 `npc-life-82053173248`（`nodes=3, links=16`）；
    - **冷库清空（E3）**：停服向 PG16 注入 25 条无关日常事实并清空 `diary`/`understanding`（`leaked=false`）；
    - **Boot 2（陌生人询问不在视野旧人与远处地点，E4）**：全新陌生人 `StrangerLin`（`cid=186847858689`，与 `OldZhou` 不同角色；`OldZhou` 不在视野、石砚不在 `north_bridge`）经真实 Hello-44 QUIC 询问青铜罗盘下落 → 石砚触发 2 路并行召回（`routes=2 ok=2 failed=0 items=4 latency_ms=366`），真实 DeepSeek `/beta` 严格模式零报错接受含 `recall_memory` 的完整工具表并原话准确答出 `Old Zhou`、`bronze compass` 与 `third arch of north_bridge`；
    - **日志与基线（E5）**：两轮日志 `0` 条 `[error]`、`0` 次 `recall_failed`、`SpendBudget` 自动计量 `total_usd=$0.020221`（`unpriced=0`）；清理后 Windows UDP `119 → 121`、`Tcpip 4266 RecordId=130995` 不变。
- 2026-12-02：**5 分钟 3 并发 NPC + 生产 Hindsight 0.10.3（2048m）稳态压测与合批/402 调优验证全绿**：
  - **基线压测暴露问题**（`.demo/observe/npc-mindcore-soak-20261202/soak-summary-before-tuning.json`）：
    - 原 `retain_debounce_ms=3s / batch_min=4` 导致 3.25 分钟内碎写 29 批（2.1 条/批），Hindsight 占比达 41.4% 且召回 p50 拖慢到 `3,324ms`；另在 t≈195s 遇 DeepSeek `HTTP 402` 余额不足时，30s 退避重试探测仍空跑一次 Hindsight 召回。
  - **最小正交调优**（[mind_core.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/brain/mind_core.ex)、[memory.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/mind_core/memory.ex)）：
    - 提高默认合批阈值至 `retain_batch_min=10` / `retain_batch_chars=1_800` / `retain_debounce_ms=45_000`（睡眠进入里思考时自动立即 flush）；
    - `HTTP 402` 余额不足切入 30s→300s 长退避并在探测期跳过 Hindsight 召回；
    - 清洗 `recall_memory` 工具偶发字符串 `"null"`/`"none"` 的 `place` 入参。MindCore 单测扩至 50/50 全绿、0 警告。
  - **调优后完整 5 分钟 3 并发实跑对比**（[soak-summary.json](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-soak-20261202/soak-summary.json)、[soak-release.log](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-soak-20261202/soak-release.log)）：
    - **全链路零故障**：完整跑满 5 分钟，Wave 1 + Wave 2a（柳莺）+ Wave 2b（石砚）全绿；`outer_failed=0`、`crashes=0`、`errors=0`、`recall_failed_routes=0`；
    - **延迟与合批大幅改善**：retain 批数 **`29 → 13`（-55%）**，召回 p50 **`3,324ms → 1,466ms`（快 2.3×）**，p95 **`5,242ms → 3,798ms`**，Prompt Cache 命中率 **`88.4% → 92.4%`**；
    - **全四层闭环实景涌现**：睡眠里思考（`mind_core_inner`）触发 8 轮，石砚与柳莺在睡眠反思中**自主调用 `recall_memory` 共 7 次**回看旅人 `TravelerChen` 与广场旧事；Wave 2 回访时柳莺与石砚均准确答出东坡铜矿脉与“六根橡木换砌石”约定；
    - **资源与稳态花费**：Hindsight 峰值 `1,230.8 MiB / 2,048 MiB`（60.1%，0 failed_ops），BEAM 峰值 `813.7 MiB`；进入稳态后（`t=111s..212s`）3 人 101 秒 DeepSeek 仅耗 `$0.0407`（折合 `~$0.48 / NPC·小时`，3 人全天 `~$35`，远低于 `$58.50` 停止线）；Windows UDP `120 → 121`、`Tcpip 4266 RecordId=130995` 不变。
  - 后续：全部稳态门禁已达成；用户决定暂缓 G-14 切换，先通过复杂建造与多子系统联动场景（四层多功能别墅 + 内外饰 + 庄园）全面压测生产系统短板。
- 2026-12-02：**四层多功能别墅 + 内外饰 + 庄园多子系统实跑压测与 5 项生产缺陷修复**：
  - **测试场景**：在 `release-20261102` 完整生产世界（91 种材料 / 15 种工具 / 12 种配方 / 767 预制件）+ PG16 + Hindsight 0.10.3 上，注册 3 名专业化 MindCore NPC（总建筑师 `鲁衡`、机电工艺师 `石砚`、造景协调师 `柳莺`），经真实 Hello-44 QUIC 委派协同建造四层别墅、庭院廊柱、开关照明电路、燃煤火炉、注水荷花池、太湖石假山、竹柳花卉与庄园矮墙（脚本 [run_villa_estate.py](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-villa-20261202/run_villa_estate.py)，最新摘要 [villa-summary.json](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-villa-20261202/villa-summary.json)，完整日志 [villa-release.log](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-villa-20261202/villa-release.log)）。
  - **压测暴露并已修复提交的 5 项真实生产缺陷**：
    1. **`design_house` 未接通 DeepSeek 与无既有预制件平地勘测（`8ba4caac`）**：[house_design.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/skills/house_design.ex) 补齐 Chat Completions 严格 `system→user→assistant(tool_calls+reasoning_content)→tool` 协议；[world_query.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/mind_core/world_query.ex) 新增 `design_sites_in_region/6`；[accept.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/mind_core/accept.ex) 放行无 `:prefab` 的 `design_house` 站点绑定；`Executor` + `Brain.MindCore` 回传 `[definition_id=<64-hex>]`。
    2. **`NPC_REFLECT_EFFORT` 误泄漏至 MindCore 交互与设计车道（`0adac671`）**：[registry.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/registry.ex) 隔离遗留 `NPC_REFLECT_EFFORT=medium`（DeepSeek 映射为 `high`，曾导致单轮 50s 与 8192 截断）；同时对 767 项未标注目录加 `@unlabeled_catalog_cap 30` 避免 50K prompt 膨胀，并新增 `npc_house_design_start/step/published/failed` 结构化日志。
    3. **`HouseDesign` 后台车道与 180s 单轮超时（`403f40c9`）**：[house_design.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/skills/house_design.ex) 切到 `lane: :background`、`timeout_ms: 180_000`，避免长几何编辑触发 `Http` 60s 误杀或挤占交互车道。
    4. **`probe_toward` 原始 Body 回执缺 `data.target` 导致 `$result.target` 全断（`cb321454`）**：[mind_core.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/brain/mind_core.ex) 经唯一 SSOT `NpcServer.Perception.project/3` 投影 `:probe_toward` 原始回执；修复后实跑中 `石砚` 的 `probe_and_use` 经验在 `action=0` 后 27ms 立即向 `VoxelRegion.World` 发出 `action=1 tool=7`（`{:missing_result, "hit", ["target"]}` 清零）。
    5. **`design_house` 施工期间被队友常规寒暄误打断（`cb321454`）**：[mind_core.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/brain/mind_core.ex) 在 `ask_real_jev_fact_stop/6` 增加设计工作台保护提示，引导 Jev 优先 `answer_while_working` / `carry_on`；修复后实跑零 `:interrupted`，`鲁衡` 在 `design_house` 期间以 1.2s–1.8s 边干边聊回复玩家与队友。
  - **两轮平整台地实跑实证（`task-1756` 7 分钟 + `task-1822` 9 分钟）**：
    - **已全面跑通的子系统**：Hello-44 QUIC 玩家委派 + 13 轮 `answer_while_working` 边干边聊（1.2s–2.0s）；`voxel_craft` 4 配方合成（`51/53/54/41`）；大面积庭院铺装 + 3 层装饰廊柱（`14/76/86/51`）；`voxel_circuit_admission` 3× accepted（`42/40/41/23`）；`probe_toward → Perception.project → $result.target → use_tool(tool=7)` 实时触发 `World`；**真液体倒水 `pour(tool=12, mat=21)` 4 次成功并经重力填满 3×3 荷花池全部 9/9 格**（`liquid_projection` 实证）；**最多 28 种生产材料、205 格真世界建造**（含荷花/荷叶、3 层太湖石假山+藤萝+苔垫、竹林、垂柳、四色盆花、虎皮石+青白石矮墙）；Hindsight 0.10.3 双通道情景记忆（`memory_recalled=38`、`memory_retained=24`、`mind_core_inner=3` 轮里思考中柳莺主动 `recall_memory` 回查两位队友并写 12 篇日记）；全程 `0` 条 `[error]`，BEAM RSS `443 MiB`、Hindsight RSS `1.34/2 GiB`，Windows UDP `120 → 122`、`Tcpip 4266 = 89`（增量 `0`）。
  - **压测精准定位出的两项待优化系统短板（诚实记录，不假绿）**：
    1. **四层复杂别墅 `design_house` 在思考模型上的输出 token 膨胀**：`deepseek-flash` 默认开思考（即便 `reasoning_effort: "low"`），规划 4 层 × 多功能房间的逐格 `edit` JSON 时会在 `reasoning_content` 消耗 `15K–27K` token——`max_output_tokens=16_384` 时前两次在 107s 撞 `:truncated`（第 3 次 `鲁衡` 自主降级为两层先行后通过 `round=1 edit ok=true` 与 `round=2 check ok=true`）；放宽至 `32_768` 时则在 180s 撞 HTTP `:timeout`。根因是 `HouseDesign` 未支持 `thinking: "disabled"`（或独立非思考快模型）且 `Prefab.Draft` 缺少高层建筑原语（如 `hollow_box`/`slab`/`stairs` 致单层需大量逐格 op）。
    2. **近身指向型工具的视线瞄准精度**：`probe_toward → use_tool` 链路已通，但 NPC 站地（眼高 `y=ground+2.6`）向脚边 1 格高（`y=ground+1`）的 `Switch 41` / `CoalOre 15` 估算三维方向向量 `[0,-1,-1]` 时易打中下方地面格（返回 `:not_a_switch` / `:no_target`）；若为工具能力补充目标格直瞄辅助（或 `probe_cell(x,y,z)`），可让开关拨动与点火一次命中。
- 2026-12-02：**补齐 `probe_cell` 直瞄与 `HouseDesign` 预算/关思考改造后的闭环实跑验收全绿（`6bff6ebc`、`42f175f5`）**：
  - **两项最小正交增强**：
    1. **`probe_cell(x, y, z, tool_id)`（`6bff6ebc`）**：[world_request.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/world_request.ex)、[actions.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/actions.ex)、[offers.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/offers.ex)——复用 `WorldRequest.toward/2` 与 `0x7D action=0`，零新线帧与 Body 动词，79/79 单测全绿。
    2. **`HouseDesign` 默认预算与关思考开关（`42f175f5`）**：[registry.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/registry.ex) 默认 `@design_budget` 升至 `24 轮 / 1_000_000 token / 32_768 单轮输出`；[house_design.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/skills/house_design.ex) 单轮超时升至 `300s`、支持 `NPC_HOUSE_DESIGN_THINKING=disabled`（同 `NpcServer.Jev` 契约）并在 `npc_house_design_step` 打印 `check` 失败 `reasons`，22/22 单测全绿、0 警告。
  - **真实世界闭环实跑结果（`NPC_HOUSE_DESIGN_THINKING=disabled`）**：
    - **`design_house` 四层豪华别墅发布实证（`task-1988`）**：`鲁衡` 仅用 **8 轮、~3 分钟、`$0.299`** 即通过全部 8 项住宅验收并发布 **`10m × 16m 高（4 层）× 10m`、970 宏格、12 种内外饰材料** 的豪华别墅（`definition_id=297bf1e8...`）。
    - **`design_house → publish → build` 落地 + 真物理热电开关回路 + 庄园园林全联动（`task-2013`，6 分钟，`$0.6015`）**：
      - **建筑落地**：`鲁衡` 45 秒完成 12 轮设计发布（`ba435858...`，8m×8m×8m，362 宏格）并于 20 秒后经 `build` 真实落盘（`voxel_prefab_place_v1 result=ok seq=825`，`instances_delta=+1`，`villa_plot=362` 格，8 层高度）；
      - **真物理开关电灯回路 + `probe_cell` 实证**：`石砚` 用 `probe_cell + use_tool(tool_id=9)` **一次点燃 `15 CoalOre` 火炉**（`seq=19`），再用 `probe_cell + use_tool(tool_id=7)` **闭合 `41 Switch`**（`seq=256`）——`voxel_circuit` 拓扑即时从 `nodes=5 edges=4 idle_w=0.0` 跳变为 **`nodes=6 edges=7 idle_networks=1 idle_w=0.0158W → 0.0196W`** 连续稳定运行 **450 拍（225 秒）**，随后再次用 `tool=7` 断开开关（`seq=811`）功率归零（注：单对宏格热电石 1m 温差产生 ~0.02W，位于最小显式发光阈值以下，串联多级热电石或接入充电后的 `42 蓄能石` 24V/m 即可越过 `luminous=1` 阈值使 `40 电阻合金` 强发光）；
      - **整体指标**：`world_seq_delta=+851`、`instances_delta=+1`、真世界落盘 **617 格**（8 层高、**25 种生产材料**）、`outer_failed=0`（138/138 全绿）、`error_lines=0`、Hindsight `memory_recalled=27` / `memory_retained=17`、BEAM RSS `433.4 MiB`、Hindsight `1.45/2 GiB`。
      - **顺手捕获的 1 处小体验项**：把 `design_house` 挂到 `add_plan_item` 且不预绑开放文本参数 `goal` 时，`:open` 槽无候选会报 `no_candidates`（`鲁衡` 自主识别并改走 `add_command` 绕过）。
- 2026-12-02：**第一项收口——华丽四层退台重檐别墅落地 + 开关控制真实电灯（`luminous=1`）物理闭环（`d25f972c`、`7703d546`）**：
  - **两项正交代码沉淀**：
    1. **`Prefab.Draft` + `HouseDesign` 新增 12.5cm 精细微格区间原语（`d25f972c`）**：[draft.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/voxel_region/lib/voxel_region/prefab/draft.ex) 与 [house_design.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/skills/house_design.ex) 新增 `micro_fill` / `micro_walls`（含 `material=0` 挖空与 `32,768` 上限守卫），`prefab_draft_test.exs`（2/2）与 `npc_skill_house_design_test.exs`（21/21）全绿。
    2. **修复 `HouseDesign` Chat Completions 历史 `turn_context` 二次膨胀与诊断日志（`7703d546`）**：[house_design.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/skills/house_design.ex) 改为仅将 `turn_context` 临时合并到当轮最新 `tool` 消息（不持久化进旧历史，20+ 轮 token 降 ~60%），并为 `edit` 失败补充 `failed_op_index`、为 `check` 重叠补充 `overlaps` 与 `error=` 结构化日志，21/21 单测全绿。
  - **真实开关电灯发光（`luminous=1`）连续 3 轮实证（`task-2258` / `task-2346` / `task-2360`）**：
    - 8 格防短路空心环路（`15 CoalOre` 双煤炉 + `43 Thermoelectric Stone` 热/冷端 + `24 Copper` 环线 + `41 Switch` + `40 Resistive Alloy` 发光灯丝，`luminous_fraction=0.2`），由 `石砚` 自主经 `probe_cell + use_tool(tool_id=9)` 连续点火越过 `6.22 MJ` 燃点后，再用 `tool_id=7` 闭合 `41 Switch`；
    - 连续 3 轮在生产 `voxel_circuit` 日志实测 **`luminous=1`**：`task-2258` 连续 **232 拍**（`light_j=0.00235 J`）、`task-2346` 连续 **353 拍**（`light_j=0.00292 J`）、`task-2360` 连续 **288 拍**（峰值 **`light_j=0.00445 J/拍`、`thermoelectric_j=0.11120 J/拍`**）。
  - **华丽四层退台重檐别墅实景落盘（`task-2394`，`seq=1078`，`$0.7369`）**：
    - `鲁衡` 仅用 **6 轮、21 秒、`121,471` tokens** 即通过全部 8 项住宅检查并落盘 **`12m × 17m 高 × 12m` 四层中式退台重檐攒尖金顶楼阁**（`definition_id=62d1b99e...`，`instances_delta=+1`，`640` 宏格、**12 种建筑内外饰材料**：汉白玉角柱、灰褐砌石、红漆立柱、青绿苏式彩画木、深色木板/铺地金砖/粉彩瓷砖分层楼板、玻璃与彩色玻璃窗、四重灰布瓦飞檐与镀金攒尖顶）；同盘 `柳莺` 造 3×3 真水荷花池（15 格 `21 Water`）与太湖石假山，`石砚` 建成东庭院 8 格电路环路，全庄园落盘 `860` 格；
    - **诚实记录的 1 项边界**：`deepseek-flash` 关思考模式下跨宏格（1m）与微格（12.5cm）手算穿插坐标易撞 `:overlapping_definition`，本次 6 轮成稿为纯宏格（`micro_cells=0`）；另检测到同级仓库 `../Voxim` 外部刚更新移动结构体，本次实跑严格基于已通过 21/21 单测的 `7703d546` 自包含 prod release；收口后 Windows UDP `132 → 133`、`Tcpip 4266 = 90`（`Δ=0`）。
- 2026-12-02：**第二项多子系统联动压测（玄炉演武场：魔法 / 相变 / 热电 / 领地 / 营养 / 战斗）与 P0 崩溃修复（`969dcdac`）**：
  - **测试场景**：在 `7703d546` 自包含 prod release + PG16 + Hindsight 0.10.3 上注册 3 名专业化 MindCore NPC（灵法修士 `玄霄`、炼金相变大匠 `赤冶`、领地生存官 `青锋`，脚本 [run_arcane_arena.py](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-arcane-20261202/run_arcane_arena.py)，运行日志 [arena-release-run3.log](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-arcane-20261202/arena-release-run3.log)），连续完成 3 轮实跑（`task-2512` / `task-2557` / `task-2578`）。
  - **压测直接抓出并已修复的 P0 服务端崩溃缺陷（`969dcdac`）**：
    - 首轮实跑中 `青锋` 对 `17 IronOre` 发送背包生产工具 `tool_id=24 (ore.sort)` 时，[tools.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/voxel_region/lib/voxel_region/world/tools.ex) 未拒绝并落入 [damage.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/voxel_region/lib/voxel_region/damage.ex#L349-L361) 的 `Enum.max_by/2`，因空列表抛出 `Enum.EmptyError` 直接打崩整个场景的 `VoxelRegion.World`（`voxim_scene canonical_incomplete`）。
    - 已在 `tools.ex` 显式拒绝 `ore.sort`（返回 `{:error, :invalid_tool}`）并为 `Damage.amount/3` 补齐无匹配 `fn -> nil end -> 0.0` 防御；新增 [damage_tool_guard_test.exs](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/voxel_region/test/voxel_region/damage_tool_guard_test.exs) 并连同 `ore_sort_world_test.exs` 8/8 全绿。
  - **三轮实跑中已跑通验证的生产子系统（`task-2557` & `task-2578` 全程 `0 error`、`outer_failed=0`）**：
    1. **可逆相变（岩浆与融冰，`voxel_phase × 6`）**：`赤冶` 用 `tool_id=14 (phase.heat)` 对 `13 玄武岩` 精确注入 **`41.2525 MJ`**（`seq=122`）将其融成流动 `22 岩浆`（扩散覆盖 12 格），再用 `tool_id=13 (phase.cool)` 主动冷却凝回 `13 玄武岩`（`seq=137`）；随后对 `20 冰` 连续 4 次 `tool_id=14` 注入 **`333.51 MJ`** 潜热（`seq=235/271/464/467`），完整融成 `21 水` 并流动铺开 `8` 格真水面。
    2. **魔法施法全链路（`MindCore → probe_cell → cast_spell → VoxelRegion.Magic`）**：`玄霄` 在 `task-2557` / `task-2578` 共发起 **13 次真实 `voxel_spell`**，覆盖 4 种生产目录 v4 法术（`energy.draw` `560.8 J`、`light_orb` `7.85 kJ`、`ignite_spark` `41.93 kJ`、`ember_bolt` `46.80 kJ`），全部通过目录验签、前摇等待与权威结算；同盘 9 格热电石拱门实测峰值 **`thermoelectric_j = 60.83 J / 0.5s`（`121.7 W`）** 连续发电 63 拍。
    3. **领地宣称 + 真实营养吸收 + Hindsight 情景记忆**：`青锋` 经 `probe_cell + use_tool(tool_id=20)` 成功宣称领地（`result=ok`）；`青锋` 与 `赤冶` 多次 `eat` `34 蕨 / 36 蒲公英 / 39 葱属` 真实触发 `body_food`（`42.7–102.2 kJ`、`0.6–1.38g` 蛋白入体）；Hindsight 稳定召回/入库（`memory_recalled=26..31`、`memory_retained=18..22`），收口后 Windows UDP `133`、`Tcpip 4266 = 90`（`Δ=0`）。
  - **压测精准定位出的 2 项真实待补缺口（诚实记录，不假绿）**：
    1. **NPC 近战 / 范围战斗动词缺口**（已在下一条补齐）：`VoxelRegion.World.AreaTool` 的近战/范围招式（`tool_id=22 近战击打`、`tool_id=23 前方重击`）要求线协议 `granularity=6`（[world.ex:1796](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/voxel_region/lib/voxel_region/world.ex#L1796-L1801)），而 `NpcServer.Actions.use_tool` 原先仅暴露 `granularity ∈ [0..3]`，导致 NPC 暂无法直接施放 22/23 战斗招式。
    2. **单热电石给 24V 蓄能石充电门槛 & 高温冶炼时长**：单块 `43 热电石` 靠单木燃炉虽产出 `121.7 W`，但热电开路电压略低于 `42 蓄能石` 的 `24 V` 充电门槛（故 `charged_j=0`，4 种法术按物理规则走 `misfire_energy`）；需串联 2 块以上 `43 热电石` 抬高开路电压过 `24 V`（或使用已充能的蓄能石）方可完成 `energy.draw → outcome=null` 满能施法；同理高温冶炼（`23→42` / `5→44` / `17→40`）需让双煤炉持续炽燃 >90s 才越过 `1073–1373 K` 转化点。
- 2026-12-02：**补齐 NPC `granularity=6` 近战 / 范围战斗招式 `strike`（零新线帧 + 权威 yaw 自动对齐）**：
  - **实现边界（四处最小正交改动，零协议变更）**：
    1. [world_request.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/world_request.ex)：新增 `:strike` 动词与水平单位向量辅助 `horizontal_toward/2`、`horizontal_unit/1`，复用已冻结的 `0x7D voxel_tool_intent`（`action: 1, granularity: 6, micro: {0,0,0}, incarnation: 0, owner: {0,0}, material: 0, direction: {hx, 0.0, hz}`），通过 `MmoContracts.Voxel.Codec.intent?/1` 门禁。
    2. [actions.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/actions.ex)：在 `:act` 组登记 `strike(tool_id, target_id, direction)`（`target_id` 与 `direction` 均可空、至少提供一个，语义槽分别为 `:tool` / `:person` / `:direction`），直出 `Abilities` 与 `MindCore.Formats` / `Candidates` 唯一真值。
    3. [body.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/body.ex)：追踪权威 `confirmed_yaw` 与 `pending_strike`；按 `target_id`（取 AOI `state.entities`）或显式水平 `direction` 解析出招方向，若与权威朝向偏差超过 `10°`（`1820 / 65536`）则先由 `steering/2` 发送零位移对齐 `yaw` 的 `Movement.InputFrame`，待 `OwnerAck` 确认该帧已处理后再提交 `0x7D g=6`（严格遵守 `VoxelRegion.World.AreaTool.facing?/3` 不变量，不绕权威；会话丢失时显式回 `:session_lost`、目标不在视野回 `:target_not_visible`、非法方向回 `:invalid_command`）。
    4. [offers.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/offers.ex)：在覆盖门禁显式登记 `"strike" => {:withheld, ...}`。
  - **验证证据（WSL Linux，`mix test --no-start --no-deps-check`）**：
    - 新增 [npc_strike_test.exs](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/test/npc_server/npc_strike_test.exs)（含 `Abilities` 译码、八方向 `AreaTool.facing?/3` + `Codec.intent?/1`、`MindCore` 槽位/候选列举，以及 `Body` 已朝向直出 / 背离目标先转 `yaw` 再出招 / 显式拒绝 3 条完整状态机用例），连同 `npc_world_request_test`、`npc_abilities_test`、`npc_offers_test`、`npc_world_coverage_test`、`npc_brain_llm_test`、`npc_body_events_test`、`mind_core_formats_accept_test`、`mind_core_decide_executor_test` 共 **139/139 通过、0 警告**。
  - **诚实记录的外部阻塞**（已在下一条解除）：同级仓库 `../Voxim` 已升级至 Hello 54（新增 `air_drag_coeff` 等移动配置字段），需先对齐 `scene_server` 再重打 `voxim_server` release 并跑实盘演武场 `strike` 对练验收。
- 2026-12-02：**合入 `origin/master` Hello 54 / Magic v2 + 修复实跑抓出的 2 处 P0 缺陷 + 演武场实盘闭环全绿（`605a7a13`、`adceb6f0`）**：
  - **主干合入与协议对齐（`605a7a13`）**：合入 `origin/master` Hello 54 动量/冲量/静止造物与 Magic v2（IR v2 + 灵炁场），并同步对齐 [codec.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/mmo_contracts/lib/mmo_contracts/voxel/codec.ex) `0x83` v2 161 字节解码（`resolution_eff`）、[body.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/body.ex) 动量地面制动（`braking + μ_k·g`）与 `speed_scale` 组合限速，以及 [perception.ex](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/npc_server/lib/npc_server/perception.ex) `:structures` 场投影；`mmo_contracts` 全套双向黄金样本与 `npc_server` 125/125（含真实 Scene/World `npc_cast_world_test`、`mind_core_live_wiring_test`、`npc_strike_test`）全绿。
  - **实跑直接抓出并已修复的 2 处 P0 生产缺陷（`adceb6f0`）**：
    1. **`SceneServer.Movement.ToolAction.public_receipt/1` 在 Hello 54 动量冲量命中时必崩受害者 `Player` 进程**：主干 `Player.settle_due_impulses/6` 向工具受击回执追加 `apply_tick / impulse_seq / impulse_ns / delta_k_j` 后，`ToolAction.message/3` 调 `struct!(Session.ToolState, ...)` 抛 `KeyError: :apply_tick`，首轮实跑中 8 次 `strike` 命中全部导致受害者 `Player` 崩溃掉线；已改为白名单 `Map.take` 仅投影公开 `Session.ToolState` 字段，并新增 [tool_action_impulse_receipt_test.exs](file:///D:/hemifuture/ex_mmo_cluster-npc/apps/scene_server/test/scene_server/movement/tool_action_impulse_receipt_test.exs) 回归门禁（1/1 通过）。
    2. **`NpcServer.Registry.brain("mind_core", ...)` 遗漏 `NpcServer.Spells.decode!/1`**：导致 `mind_core` 法术带将 IR v2 十六进制 ASCII 原样送给 World 报 `{:version, 48}`；已对齐 `"llm"` 入口在注册边界一次性解码 IR v2 字节，`npc_strike_test` + `npc_registry_test` 30/30 通过。
  - **修复后 Hello 54 演武场 240 秒实盘验收全绿（`task-3273`，[run_arcane_hello54.py](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-arcane-20261202/run_arcane_hello54.py)，[arena-hello54-result.json](file:///D:/hemifuture/ex_mmo_cluster-npc/.demo/observe/npc-mindcore-arcane-20261202/arena-hello54-result.json)）**：
    - **`error_lines = 0`、`outer_failed = 0`（37/37 全绿）**，BEAM RSS 稳定 **`332.8 – 339.2 MiB`**，收口后 Windows UDP `113 → 112`、`Tcpip 4266 = 90`（`Δ=0`），容器零残留。
    - **`g=6 strike` 近战与范围双模式 + Hello 54 动量击退闭环**：`青锋` 自主执行 `tool_id=22 (mode=object, 150 N·s)` × 2 与 `tool_id=23 (mode=direction, 300 N·s)` × 2，**4/4 命中（`result=area bodies=1`，`0` 次 `:facing` 拒绝、`0` 次 Player 崩溃）**；`赤冶` 实测被击退 **`0.85 m`（`z: 19.50 → 18.65`）**、收到 `4` 条受击回执（`recent_hits=4`）、生命从 `100 → 65 → 43` 后自然修复回升至 `65`、`8` 次 `movement_impulse` 全量无错结算。
    - **Magic v2 IR v2 + 灵炁场闭环**：`玄霄` 6 种 Magic v6（`8d44dedb`）预设全部通过 `npc_spell_check`（`rejected=[]`），连续 `3/3` 执行 `gather_50kj` 结算 **`outcome=built`**（每次 `anima_taken=50 kJ → +41.1 kJ` 净入池，累计 `123.4 kJ`），随后施放 `scorch` 推进至第 3 步释放 `61.7 kJ` 热能 + `61.7 kJ` 辐射，至 `t=258s` 灵炁池持续回充至 **`472.1 kJ`**。
