# NPC dig_cell：目标格已是空气时先查后直接完成（决策稿，2026-12-01）

> 状态：**产品侧已实施并验证通过**（统筹核定 D-3 采纳 L-B、D-2 接受 `look` 失败原样透传、D-4 中英文措辞；用户 2026-12-01T10:21Z 批准实施，WSL 独立库先红后绿、5 处变异、4 文件回归、format 与严格编译全通过；harness 英文跟进排入下一轮 M-3k）。不改协议，权威不动。决策项 D-1–D-5。原创决策：1 项（§三 D-5：空气格 `dig_cell` 在 ①a 与 ①b 之间取 ①a，已由用户 2026-12-01T09:28Z 拍板）。
> 上游：[M-3j 决策稿](2026-11-30-npc-m3j-gather-reach-readings-decision.md) §九 2026-12-01T09:04Z、T09:28Z；[路线与传送决策稿](2026-11-24-npc-route-and-teleport-decision.md) §5.3、§5.4；[瞄准面心决策稿](2026-11-30-npc-gather-aim-face-centers-decision.md)。
> 证据：只读调查 `.demo/observe/npc-three-loop-m3j-20261130/report/dig-air-cell.md`（不进 git，路径相对仓库根）。
> 代码引用以本 worktree 当前检出为准；`apps/npc_server/lib/npc_server/` 简写 `npc/`。

## 一、起因与用户的决定

**起因**：M-3j 实跑的 `pit-1` 出现 `dig_cell` 对已是空气的格返回 `blocked`（f32 对 `(27, 508, 47)`）。只读调查（`dig-air-cell.md` §1–§3、§5）查清了全链路机理与频率：

1. **机理**：`Skills.DigCell.run/3`（`npc/skills/dig_cell.ex:63-66`）不先查看目标格，直接调 `Gather.mine/3`（`npc/skills/gather.ex:344-360`）。`mine/3` 只认“探测命中恰是这一格的天然宏格”（`gather.ex:392`）；目标格已是空气时射线穿过它、命中背后的实心格（f32 步级日志 `hit=g0,micro=208,4064,376,owner=0,0,material=4`，即背后格 `(26, 508, 47)`），各瞄准点用尽后返回 `{:blocked, 格心那一枪的原因}`（`gather.ex:384-385`、`:409-411`）。只有击打后命中变化时 `settled/2` 才 `look` 判空（`gather.ex:445-451`）。
2. **只有 `dig_cell` 会走到**：`gather` 的候选来自每个站位当场 `look` 并过滤 `material != 0`（`gather.ex:144-151`）；`expand` 平整对空气格判 `:keep`（`npc/skills/expand.ex:622-627`）。唯独 `dig_cell` 的格坐标来自模型或过去快照算出的路线（如 f18 并行挖掉该格后，f32 用旧路线重跑），不来自当场 `look`。
3. **语义不真**：`dig_cell` 的 definition（`dig_cell.ex:26-30`）与 harness 译文（`en_atoms_m3j.json:4`）写明 `blocked = 格心与朝向自己的面心都被别的东西挡住或在射程外`。对已空之格回 `blocked`，既违背 AGENTS §2 第 8 条“显式失败……要返回可诊断错误”，也与路线稿 §8（`npc/route.ex:49`）“失败照常写成事实”不符：模型与读日志的人都会顺着“被挡”去查，无从得知目标格本来就已经空了。
4. **实跑频率**：M-3h / M-3i / M-3j 三轮正式 18 次运行合计 `dig_cell` 57 次、`blocked` 3 次（M-3h 2 次、M-3i 0 次、M-3j 1 次），**3 / 3 全部是对本运行早先已挖掉的格再挖**，没有一次是真的被挡（`dig-air-cell.md` §5）。

**用户的决定**（2026-12-01T09:28Z，统筹按 `dig-air-cell.md` §4 列修法方向与建议，用户选了建议项 **①a**）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ① | 空气格 `dig_cell` 取 **①a**：调用 `Gather.mine/3` 之前先 `look` 目标格（与 `settled/2` 同判空口径）；已是空气直接返回 `done` 带 `already_air: true`，不发 `use_tool`、不打 `npc_mine`；`look` 失败原样显式失败返回 | D-1、D-2、D-3 |
| ② | 只改 `dig_cell.ex`（含 `definition/1` 说明补一句）、`npc_route_test.exs` 与文档；不动 `gather.ex`、`expand.ex`、`route.ex`、`mind.ex`、`World` | §二、D-1、D-4 |
| ③ | 先写产品决策稿，用户看过再实施 | 本稿 |

未选的三项与排除理由：
- **①b（返回新失败码如 `already_air`）**：原因虽真，但会让整条 `do_listed` 路线在这一步失败中断（如 f32 无法继续走到地块），且需在产品与 harness 新增原创措辞，而路线稿 U-32（三循环稿第 455 行、路线稿第 122 行）已定 `dig_cell` 的完成条件是“敲到成空气为止”，已是空气即目标已达成。
- **②（在 `Gather.mine/3` 开头判空）**：`gather` / `expand` 候选已由当场 `look` 保证非空，在它们的路径上再查一次违背 AGENTS §2.2 第 6 条“信任边界校验一次、禁止内部重复同一校验”，且每格多一次 `look`（M-3j `npc_mine` 200 行即多 200 次往返）。
- **③（不改产品、只改说明把“已是空气”并入 `blocked`）**：码仍含混，模型分不出“被挡”与“已空”，违背 AGENTS §2 第 8 条“可诊断”。

## 二、目标与范围

- **目标**：对已是空气的格调用 `dig_cell` 时，经前置 `look` 确认后不动手、不发 `probe_toward` / `use_tool`、不打 `npc_mine`，直接以 `done`（`data` 带 `already_air: true`）结束，路线可继续推进；`look` 失败时原样显式返回失败；非空气（含细化格）沿既有 `Gather.mine/3` 流程执行不变。
- **范围**：
  - `npc/skills/dig_cell.ex`（前置 `look` 判空、`already_air: true` 结局与日志、`definition/1` 中文说明补一句、`@moduledoc` 同步）；
  - `apps/npc_server/test/npc_server/npc_route_test.exs`（新增 T-1–T-4 集成用例与回归验证）；
  - `npc/README.md`（同步 `dig_cell` 模块句、“走不通时”段落与日志清单）及 §八 回填项。
- **不在范围**：
  - `npc/skills/gather.ex`、`npc/skills/expand.ex`、`npc/route.ex`、`npc/mind.ex`（`@reason_words` 无新失败码，不改）、`npc/perception.ex`、`npc/body.ex`、`npc/runtime.ex`、`apps/voxel_region/`（`World` 与权威）一律不动；
  - 线协议、`Abilities` 参数 schema（`x, y, z, tool_id` 不变）不动；
  - harness 副本与英文原子说明（`en_atoms_m3j.json` 已冻结）不在本稿实施，排入下一轮回填（§八 第 4 条）。

## 三、决策项

### D-1 前置 `look` 的位置、判空口径与参数校验次序

- **先验参数，再 `look`（信任边界校验一次，AGENTS §2.2 第 6 条）**：保持 `World.tool_definition(context.world, tool)`（`dig_cell.ex:48`）在前。工具不在目录里时，即使目标格已是空气也仍回 `{:error, :invalid_skill_arguments, @metrics}`，不发 `look`、不伪装成功。
- **前置 `look` 与状态流（自然数据流，AGENTS §2.2 第 9 条）**：通过工具校验并构造 `state`（`step: 0`）后，经 `Skill.call(state, %{verb: :look, min: cell, max: cell})` 读这一格（`cell = {x, y, z}`）。
  - 命中空气（`{:ok, %{probe_occupancy: [%{material: 0, refined: false}]}, _state}`）→ 直接走 D-2 短路完成，不计算 `eye`、不调 `Gather.mine/3`。
  - 非空气或细化格（`{:ok, _data, state}`，未匹配上述空气模式）→ **把 `Skill.call/2` 返回的新 `state`（`step` 已递增为 1）传给 `Gather.mine(cell, eye, state)`**，保证后续 `probe_toward` / `use_tool` / `settled` 的内部步号从 2 顺延，不与第 1 步 `look` 冲突。
  - `look` 失败（`{:error, reason, _state}`）→ 原样返回 `{:error, reason, @metrics}`（D-2），不进入 `Gather.mine/3`。
- **判空口径与 `Gather.settled/2` 一致**：World 的 `material_snapshot/4`（`apps/voxel_region/lib/voxel_region/world.ex:1199`）对每个格返回 `%{cell: [x, y, z], material: material, refined: RefinedSlots.size(refined) > 0, ...}`；含微格构件（prefab）的细化格即使宏格 `material == 0`，其 `refined` 仍为 `true`。因此判空必须同时要求 `material: 0` 与 `refined: false`，与 `Gather.settled/2`（`gather.ex:447`：`{:ok, %{probe_occupancy: [%{material: 0, refined: false}]}, state}`）完全同口径。细化格不会被误判为空气，照常进入 `Gather.mine/3` 由射线与 owner 裁决（`blocked` / `foreign`）。
- **为何不抽取 `Gather.air?/1`（AGENTS §2.2 第 1、2 条与已定边界的平衡）**：本次用户已定边界为不动 `gather.ex`；且 `[%{material: 0, refined: false}]` 是对 World canonical 行形状的单行模式匹配（并非多步规则），在 `dig_cell.ex` 注释里明确交叉引用 `Gather.settled/2`，在不扩大改动面的前提下保持唯一口径可见。

### D-2 Outcome 契约、失败透传与几何／权限边界

| 情形 | `DigCell.run/3` 返回 | Body Outcome | 副作用（`probe_toward` / `use_tool` / `npc_mine`） |
|---|---|---|---|
| 目标格已是未细化空气 | `{:ok, %{cell: [x, y, z], already_air: true, metrics: @metrics}}` | `status: :done, data: %{cell: [x, y, z], already_air: true, metrics: ...}` | 均不发生；余额不变，世界零写入 |
| 目标格非空且被 `mine/3` 挖掉 | `{:ok, %{cell: [x, y, z], metrics: @metrics}}`（不变） | `status: :done, data: %{cell: [x, y, z], metrics: ...}` | 照既有 `mine/3`（探测、逐击、`npc_mine`、入账） |
| `mine/3` 返回 `:blocked` / `:foreign` / `{:error, reason, _}` | `{:error, reason, @metrics}`（不变） | `status: :rejected, reason: reason` | 照既有 `mine/3` |
| 前置 `look` 返回 `{:error, reason, _}` | `{:error, reason, @metrics}`（原样透传） | `status: :rejected, reason: reason` | 不进 `mine/3`，无探测、无工具、无 `npc_mine` |
| 非法参数或未知 `tool_id` | `{:error, :invalid_skill_arguments, @metrics}`（不变） | `status: :rejected, reason: :invalid_skill_arguments` | 不发 `look`，不进 `mine/3` |

- **正常挖掉不加 `already_air: false`**：与 `Runtime` 的 `settled`（`runtime.ex:981`，非空才加键）和 `Gather` 的 `cause`（`gather.ex:340`，失败才带）一致，保持既有调用方与测试对正常挖掉 `data` 形状的兼容；调用方与观测端只需检查 `already_air == true`。
- **核实现行 `look` 实际会返回的错误码**（逐条查证源码，不凭空假设）：
  - `body.ex:977-978`：无会话（`player: nil`）→ `:invalid_session`；
  - `body.ex:1348`：执行期间 Player 退出 → `:session_lost`；
  - `body.ex:1349`：World 调用超时（Player 仍活）→ `:world_timeout`；
  - `skill.ex:47`：Body 300 s 内未回 Outcome → `:body_timeout`；
  - **`perception.ex:123-129` → `body.ex:1108-1109`**：目标格任一轴距角色超过 `Perception.reach()`（32 m）或角色 `position == nil` 时，现行 `Perception.prepare/2` 返回 `nil` → Body 回 **`:invalid_command`**（已由 `npc_body_world_test.exs:1082` 钉住；现行 `look` 不回 `:too_far`，也不走部署编辑盒 `out_of_bounds` 门）。`dig_cell.ex` 一律原样透传 `{:error, reason, @metrics}`，不猜测也不改写原因码；未来若 `Perception.prepare/2` 为 `look` 细化出 `:too_far` / `:out_of_bounds`，透传路径会自动带上新码。
- **两处明确边界**：
  1. **在 `look` 感知范围（≤ 32 m）内、但超出工具射程（6 m）的空气格**：先 `look` 确认已是空气，直接返回 `done`（`already_air: true`），不再用射线验工具射程——“已是空气即无需动手”，语义自洽；若是实心格在工具射程外，`look` 后进 `mine/3` 仍回 `blocked`，行为不变。
  2. **保护区内的空气格**：先 `look` 确认已是空气，直接返回 `done`（`already_air: true`），零写入、不触发 `use_tool` 的保护区门（改前射线穿过空格也不会对空格触发 `protected_region`，只会穿透回 `blocked`）。

### D-3 日志与可观测面（AGENTS §3 第 1、2 条）

核实全链路现有可观测通道：
- **Body Outcome 与桥**：`Body.observe(body).outcomes` 直接可见 `data.already_air: true`；桥 `bridge.exs:847`（`"data" => j(outcome.data)`）原样透传给调用方。
- **Runtime 终态日志**：`Runtime.finish_skill/2`（`runtime.ex:1003-1005`）打 `npc_skill_outcome skill=dig_cell status=done metrics=...`，**不含 `cell` 也不含 `data`**；`Memory.journal`（`runtime.ex:990`）也只取 `[:definition_id, :seq, :instance_id]`。
- **现行 harness `log.jsonl`**：`step`（`logschema.py:349`）与 `bridge`（`:377`）事件**均不记录 `outcome.data`**。
- **`Gather.mine/3` 日志**：空气短路不调 `mine/3`，**不打 `npc_mine`**，也不产生 `character_intent`。

因此若 `dig_cell.ex` 不打日志，在服务端节点日志（`server-m2b.log`）与现行 harness `log.jsonl` 中，空气短路都无法直接读出（只能靠“`dig_cell done` 且缺对应 `npc_mine`”反推，既看不到 `cell=` 也无法直接按事件统计）。对比三种方案：

| 方案 | 做法 | 优点 | 缺点 | 结论 |
|---|---|---|---|---|
| **L-A** | 只靠 Outcome `data.already_air: true`，`dig_cell.ex` 不增日志 | 极简，无新事件名 | 节点日志与现行 `log.jsonl` 均看不到 `already_air` 与 `cell`，只能反推，弱于 AGENTS §3 第 1–2 条 | 备选（交统筹确认） |
| **L-B（推荐）** | Outcome `data.already_air: true` + 空气短路时打 1 行 `Logger.info`: `npc_dig_cell call=<call> cell=<x>,<y>,<z> result=already_air` | ① CLI（Outcome）与服务端结构化日志双面直接可读；② `call=` 与 `gather.ex:272` 同格式（去空格 `inspect`），可直接与 `bridge.command_id` 关联；③ 与 `npc_mine` 严格正交，不破坏 R-61 解析器；④ 仅在低频空气短路分支触发（三轮仅 3 次），无噪音；⑤ `look` 失败与实心格分支不重复打（分别已有 `npc_skill_outcome status=rejected` + Outcome `reason` 和 `npc_mine`） | 新增 1 个事件名 `npc_dig_cell`；下一轮 harness 切片白名单需加 1 项才进 `node-npc.log`（不加也不破坏现有脚本） | **推荐采用** |
| **L-C** | 在 `dig_cell` 伪造一行 `npc_mine ... result=already_air` | 复用现有切片 | 破坏 `npc_mine` 契约（缺少 `eye`/`face`/`aim`/`distance`/`tried`）与 R-61 统计口径 | **禁止** |

**定案（推荐 L-B，待统筹核对）**：采用 **L-B**——在 `dig_cell.ex` `require Logger`，仅在空气短路分支输出：
`npc_dig_cell call=#{term(state.call)} cell=#{x},#{y},#{z} result=already_air`
（其中 `term/1` 为 `value |> inspect() |> String.replace(" ", "")`，与 `gather.ex:272` 同形，值内无空格，可按空白切分 `key=value`）。不打 `npc_mine`，不改 `runtime.ex` 与 `gather.ex`。

### D-4 `definition/1` 中文说明与下一轮 harness 英文跟进

- **产品 `dig_cell.ex` `definition/1`（`dig_cell.ex:26-30`）**：在 `"挖下的材料进自己的 balances。"` 之后补一句纯事实说明，其余一字不动，`parameters` schema 不变：
  - 新增一句：`"这一格已是空气时不用工具，直接完成（data 带 already_air: true）。"`
- **产品 `dig_cell.ex` `@moduledoc`**：同步说明调用 `Gather.mine/3` 前先经 Body `look` 查这一格（与 `Gather.settled/2` 同判空口径）；已是空气返回 `done` `%{cell: [x, y, z], already_air: true}`、不发 `use_tool`、不打 `npc_mine`（记 `npc_dig_cell`）；`look` 失败原样返回。
- **产品 `mind.ex` `@reason_words`（`mind.ex:290-297`）**：**不改**（无新失败码）。
- **下一轮 harness 英文说明跟进（不在本稿实施，见 §八 第 4 条）**：基于 `.demo/observe/npc-three-loop-m3j-20261130/harness/en_atoms_m3j.json:4` 原文，仅在 `"the dug material goes into my balances."` 之后补一句直译，无评价词、不触碰 `REMOVED_WORDING`：
  - `"If the cell is already air, it does not use the tool and ends as done (data includes already_air: true)."`

### D-5 依据与原创决策声明（AGENTS §2.2 第 8 条）

- **外部依据**（`dig-air-cell.md` §4 只读核实源码）：
  - **mineflayer**（PrismarineJS，`lib/plugins/digging.js`）：`dig()` 只拒 `null` 与挖掘时长为 `Infinity`，不单独拒空气，完成条件以该格 `blockUpdate` 变为 type 0（空气）判定。
  - **mineflayer-pathfinder**（`lib/movements.js`、`index.js`）：规划侧 `safeOrBreak` 对 `boundingBox === 'empty'`（空气）直接 `if (block.safe) return cost`、不列入 `toBreak`（“已空 = 不用挖”）；执行侧不再复查，失败时 `resetPath('dig_error')` 重规划。
- **与本项目约束对应**：本项目路线规划（`find_route`）与路线执行（`do_listed`）跨会话异步分离，执行时并行帧可能已挖掉该格（`pit-1` f18 → f32）；且 U-32（三循环稿第 455 行、路线稿第 122 行）已明确 `dig_cell` 的完成语义为“敲到成空气为止”。
- **原创决策（1 项，已于 2026-12-01T09:28Z 经用户拍板）**：
  - **检索范围**：mineflayer `digging.js`、mineflayer-pathfinder `movements.js` / `index.js` 及本仓既有 `dig_cell` / 路线决策稿。
  - **现有方案不直接适用的原因**：外部实现均未直接规定“对空气格执行单步 `dig` 时应返回幂等成功（①a）还是专用失败码（①b）”。
  - **创造理由与定案**：取 **①a**（幂等 `done` 带 `already_air: true`），与 pathfinder 规划侧“已空 = 不用挖”及本项目 U-32“敲到成空气为止”一致，避免旧路线被误阻断。
  - **风险、不变量与验证**：见 §七（超 32 m `invalid_command`、射程外空气格短路、并发窗口）、D-1/D-2 不变量与 §五 测试矩阵。

## 四、流程图

```mermaid
flowchart TD
  Start["DigCell.run(context, x/y/z/tool_id)"] --> Tool{"World.tool_definition 存在？"}
  Tool -->|":error"| InvArg["{:error, :invalid_skill_arguments}"]
  Tool -->|"{:ok, def}"| Look["Skill.call(state, look cell..cell)（step = 1）"]
  Look -->|"{:ok, [material: 0, refined: false], _}"| LogAir["Logger.info: npc_dig_cell call= cell= result=already_air（L-B）"]
  LogAir --> DoneAir["{:ok, %{cell: [x,y,z], already_air: true}}（不发 use_tool，不打 npc_mine）"]
  Look -->|"{:error, reason, _}"| LookErr["{:error, reason}（原样显式失败）"]
  Look -->|"{:ok, 非空气或 refined: true, state1}"| Mine["Gather.mine(cell, eye, state1)（step 从 2 顺延）"]
  Mine -->|"{:mined, _}"| DoneMined["{:ok, %{cell: [x,y,z]}}（npc_mine result=mined）"]
  Mine -->|"{:blocked | :foreign, _} / {:error, r, _}"| MineErr["{:error, reason}（现状不变）"]
```

## 五、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；先红后绿；最小充分）

按 `../Voxim/Docs/Testing.md` §1 先明五要素：
- **契约**：D-1–D-4 全部可观察行为（空气格短路 `done` + `already_air: true` + 零 `use_tool` / 零 `npc_mine` + `npc_dig_cell` 日志；细化格不误判空气；`look` 失败原样透传；非法工具先拒；实心格挖掘与步号顺延不变）。**不覆盖**：客户端呈现（NPC 无客户端）、harness 离线与模型实跑（排入下一轮）、`gather` / `expand` 内部流程（未改动，只跑既有回归）。
- **层次与依赖**：2.2 真实模块集成测试（`NpcWorld` 真实 World / Scene / Player / P1 NIF / Body / Runtime；仅长期记忆使用 `NpcWorld.Memory` 替身）。不新增 2.1 纯函数单测（`dig_cell.ex` 无独立纯算法，逻辑全在 `Skill.call` 与模式匹配接缝上）。
- **前提与生命周期**：每例新 `NpcWorld.start()`（独立临时目录与文件后端），格状态只经作者入口（`World.apply_edits/2`、`World.place_prefab/4`）或正常 `dig_cell` 合法建立，不注入私有状态。
- **动作与判定**：一律经与 LLM / harness 同一译码入口 `Abilities.command("dig_cell", ...)` → `Body.command/2`，用 `Body.observe(body).outcomes`、`NpcWorld.cells/2`、`NpcWorld.balance/2` 与 `capture_log`（配合 `NpcWorld.LogTap.attach()`）判定。
- **执行与证据**：WSL 独立测试库跑最小受影响测试集（见 §六），保留改前红、改后绿、变异抓红与恢复 sha256 证据。

| 编号 | 环节 | 失败模型 | 证伪的断言 | 夹具（放 `npc_route_test.exs`） |
|---|---|---|---|---|
| T-1 | 核心契约：空气格短路（复现 `pit-1` f32 几何） | 对空气格调 `dig_cell` 仍走 `mine/3`，射线穿透命中背后格误报 `blocked` | 站在 `(4.5, 64.9, 10.5)`，目标 `(5, 64, 10)` 是空气、背后 `(6, 64, 10)` 用 `World.apply_edits/2` 放实心石料（确保射线若发出必命中背后格）。调 `dig_cell(5, 64, 10, tool_id: 1)` → `%{verb: :dig_cell, status: :done, data: %{cell: [5, 64, 10], already_air: true}}`；`(5, 64, 10)` 仍空气、`(6, 64, 10)` 仍石料、余额不变；日志含 `npc_dig_cell call=… cell=5,64,10 result=already_air`（若采 L-B），**不含 `npc_mine`、不含 `character_intent`**。**改前红**：`status: :rejected, reason: :blocked`，日志打出 `npc_mine … result=blocked cause=hit=g0,micro=48,512,80,…`。另在同一夹具对 `(6, 64, 10)` 先正常挖掉（断言 `status: :done`、**不含 `:already_air` 键**、余额 +512），再对同一格 `(6, 64, 10)` 重调 `dig_cell` → 同样返回 `already_air: true`、余额不再增、无 `npc_mine` | `NpcWorld.start()` + `World.apply_edits/2` |
| T-2 | 判空口径：细化格（`material: 0, refined: true`）不误判空气 | 判空漏写 `refined: false`，把含微格构件的细化格当空气直接报 `done` | `NpcWorld.start(prefab_access: true, prefabs: [micro_prefab])`，用 `World.place_prefab/4` 在 `(6, 64, 10)` 放单个微格构件（`cells: [{{4, 4, 4}, @stone}], macro_cells: []`，经 `NpcWorld.cells` 确认该格 `material: 0, refined: true`）；站在 `(4.5, 64.9, 10.5)` 调 `dig_cell(6, 64, 10, tool_id: 1)` → **不是 `done`**，而是走 `mine/3` 返回 `status: :rejected, reason: :blocked`；日志含 `npc_mine … cell=6,64,10 … result=blocked`，不含 `npc_dig_cell … already_air`；该格仍 `refined: true`、余额不变 | `NpcWorld.start(prefab_access: true, prefabs: […])`（照 `npc_gather_test.exs:155-167` 写法） |
| T-3 | 信任边界：`look` 失败显式透传 | `look` 拒绝时吞错、改码，或回退去调 `mine/3` | 站位 `(4.5, 64.9, 10.5)`，对超过 `Perception.reach()`（32 m）的空气格 `(60, 64, 10)` 调 `dig_cell(60, 64, 10, tool_id: 1)` → Body 拒绝 `look` 返回 `:invalid_command`，`dig_cell` 原样返回 `%{verb: :dig_cell, status: :rejected, reason: :invalid_command}`；日志不含 `npc_mine`、不含 `npc_dig_cell … already_air`、不含 `character_intent`。**改前红**：改前直走 `mine/3` 射程外回 `reason: :blocked` 且打 `npc_mine` | 同 T-1 |
| T-4 | 校验次序：非法 `tool_id` 在空气格上仍被拒绝 | 把 `look` 错放在 `World.tool_definition/2` 之前，导致非法工具对空气格返回 `done` | 对空气格 `(5, 64, 10)` 传不存在的 `tool_id: 999` → `%{verb: :dig_cell, status: :rejected, reason: :invalid_skill_arguments}`；日志无 `npc_dig_cell`、无 `npc_mine` | 同 T-1 |
| T-5 | 既有路径回归（实心格、保护区、路线、面心瞄准、strict schema） | 前置 `look` 后未传递递增后的 `state` 或破坏既有 `dig_cell` 行为 / schema | `npc_route_test.exs` 全文件、`npc_gather_test.exs`（含 W-2 经 `dig_cell` 顶面心挖格）、`npc_abilities_test.exs`（strict schema）、`npc_skills_test.exs` 全绿 | 现有 |

**变异测试**（第 1 步改绿后逐一原位改、跑对应单文件、恢复并核对 `dig_cell.ex` sha256 与改前一致）：
1. 去掉前置 `look`、恢复直接调 `Gather.mine/3` → T-1 红（`blocked`）、T-3 红（`blocked`）。
2. 判空模式删掉 `refined: false`（改为 `[%{material: 0}]`）→ T-2 红（细化格误返回 `done` + `already_air: true`）。
3. `look` 失败分支改回退调用 `Gather.mine/3` → T-3 红（超距格变 `blocked`）。
4. 把前置 `look` 挪到 `World.tool_definition/2` 之前 → T-4 红（非法 `tool_id: 999` 对空气格变 `done`）。
5. 若采 L-B，去掉 `npc_dig_cell` 日志行 → T-1 红。

最小充分说明（AGENTS §3 第 14 条）：产品改动仅落在 `dig_cell.ex` 一处，不触碰 `gather.ex` / `expand.ex` / `route.ex` / `mind.ex` / `World`，因此 T-1–T-4 直接证伪本次新增分支与边界，T-5 仅回归直接调用或校验 `dig_cell` 的四个测试文件，不盲目扩跑无关 app 或整套 suite。

## 六、实施次序

| 步 | 内容 | 谁 | 验证 |
|---|---|---|---|
| 1 | 先在 `npc_route_test.exs` 写 T-1–T-4，跑一遍确认 T-1（`blocked`）、T-3（`blocked`）改前红；再改 `npc/skills/dig_cell.ex`（D-1–D-4：前置 `look`、空气短路 `already_air: true` + `npc_dig_cell` 日志、`look` 失败原样透传、更新 `definition/1` 与 `@moduledoc`）；T-1–T-4 转绿；跑 T-5 回归；做 §五 全部 5 处变异并核对恢复后 sha256 | 单独代理会话 | `npc_route_test.exs`、`npc_gather_test.exs`、`npc_abilities_test.exs`、`npc_skills_test.exs` |
| 2 | 同步 `npc/README.md`（§八 第 1 条）；跑 `mix format --check-formatted`、`MIX_ENV=test mix compile --warnings-as-errors --force`；交付 diff、测试输出与变异记录给统筹核对 | 同第 1 步 | 统筹核对 diff、格式与编译 |
| 3 | 统筹回填 M-3j 稿、路线稿（§八 第 2–3 条）；下一轮 harness 跟进排入下轮计划（§八 第 4 条），**不在本稿实施** | 统筹 | — |

验证命令（Linux / WSL，按 `AGENTS.md §1`：不在 Windows 原生跑服务端测试；WSL 命令写成脚本文件执行）：在 Git Bash 中执行 `MSYS_NO_PATHCONV=1 wsl.exe bash <脚本>`，工作树同步到 WSL 原生目录、使用独立 docker postgres 测试库，运行：
`cd apps/npc_server && mix test test/npc_server/npc_route_test.exs test/npc_server/npc_gather_test.exs test/npc_server/npc_abilities_test.exs test/npc_server/npc_skills_test.exs`。

## 七、风险与与以往用户决定的冲突

1. **每次 `dig_cell` 多 1 次单格 `look` 往返**：`dig_cell` 仅在路线挖掘或模型单格调用时执行，体量极小（M-3h..M-3j 合计 18 次运行共 57 次，平均每次运行 ~3 次），单格 `World.material_snapshot/4` 开销可忽略。
2. **超过 `Perception.reach()`（32 m）的目标格错误码变化**：改前走 `mine/3` 射线返回 `blocked`；改后因现行 `Perception.prepare/2` 对超距 `look` 返回 `nil` → Body 回 `invalid_command`（D-2）。`find_route` 产出的 `dig_cell` 都在站位相邻格（≤ 2 m），正常路线不会触发；模型手填 > 32 m 坐标时会看到 `invalid_command`。若日后需要更直观的超距原因，应在 `Perception.prepare/2` 统一为 `look` 拆出 `:too_far`（另议，不在此顺手改 `Perception`）。
3. **工具射程（6 m）外但感知范围（32 m）内的空气格、以及保护区内的空气格**：均直接返回 `done`（`already_air: true`），不验工具射程、不触保护区写门（D-2）。因未对世界做任何修改，语义安全且与“已是空气即无需动手”一致，但在文档中写明，免得调用方误以为 `already_air: true` 隐含“在工具射程内”或“有写入权限”。
4. **`look` 与 `mine/3` 之间的并发窗口**：若 `look` 时非空，但在进入 `mine/3` 的极短窗口内被另一角色挖成空气，仍会由 `mine/3` 返回 `blocked`；若 `look` 时为空返回 `done`，之后被另一角色填上，由后续移动 / 动作按权威裁决。按 AGENTS §2.2 第 7 条，不为罕见并发窗口增加重试循环。
5. **新日志事件与旧切片脚本**：若采 L-B 新增 `npc_dig_cell`，现行 M-3j 冻结切片白名单（4 种事件）不含它，不会报错或破坏既有解析，但要到下一轮 harness 更新白名单后才会落进 `node-npc.log`（§八 第 4 条）。
6. **与以往用户决定冲突的事实：无。** 核实并确认 `dig-air-cell.md` 末节的核查结论：已查过 `docs/10-active/cross-cutting/*npc*` 中提到 `dig_cell` 的 9 份稿（三循环框架稿、路线与传送稿、四层框架稿、M-3e 稿与附录、输出约束段稿、gather 面心瞄准稿、gather `out_of_reach` 稿、M-3j 稿）。逐项核对相关用户决定：
   - **U-32**（三循环稿第 455 行、路线稿第 122 行，“敲到成空气为止、不按估计封顶”）：与 ①a“已是空气即目标已达成”一致；
   - **2026-11-25 挖格次序**（路线稿第 272–275 行，由近到远）：只影响 `Route.dig_order/3`，本稿不动 `route.ex`，无冲突；
   - **2026-11-30 瞄准面心**（瞄准稿 §一）：实心格仍完整经 `Gather.mine/3`（格心 → 朝向眼点的面心），无冲突；
   - **2026-12-01T09:04Z 与 T09:28Z**（M-3j 稿 §九）：用户明确先查机理，再定 ①a 并先写产品决策稿，本稿照此落实。

## 八、回填清单（按步执行；既有决策稿只加注、原文保留）

1. **产品实施时同步改 `apps/npc_server/lib/npc_server/README.md`**：
   - 第 62 行模块表 `dig_cell` 简介：补“先 `look` 判空，已是空气直接完成”；
   - 第 200 行“走不通时”段落 `dig_cell{x, y, z, tool_id}`：补“先 `look` 这一格，已是空气时不用工具直接完成（`data` 带 `already_air: true`）；`look` 失败原样返回”；
   - 第 303 行日志清单：若采用 L-B，补 `npc_dig_cell call= cell= result=already_air`（仅空气短路时打，与 `npc_mine` 区分）。
2. **实施后由统筹加注 `docs/10-active/cross-cutting/2026-11-30-npc-m3j-gather-reach-readings-decision.md`**：§九 末条之后加注本稿链接与实施提交号。
3. **实施后由统筹加注 `docs/10-active/cross-cutting/2026-11-24-npc-route-and-teleport-decision.md`**：§5.4 末尾加注本稿链接（空气格前置 `look` 直接完成）。
4. **下一轮 harness 跟进（不在本稿实施，排入下轮决策稿）**：
   - 英文原子说明：参照 `.demo/observe/npc-three-loop-m3j-20261130/harness/en_atoms_m3j.json:4`，在 `dig_cell` 的 `"the dug material goes into my balances."` 之后补一句 `"If the cell is already air, it does not use the tool and ends as done (data includes already_air: true)."`，并同步 `test_m3.py` 描述断言与 J-15 措辞扫描；
   - 驱动切片与诊断（若采 L-B）：驱动 `grep` 白名单加 `npc_dig_cell `，诊断按 `call=` ↔ `bridge.command_id` 单独计数空气短路次数，不混入 R-61 `npc_mine` 的探测 / 面心读数；
   - `mind.REASON_WORDS` 与 `bridge.exs` **无需修改**（无新失败码；`bridge.exs:847` 已原样透传 `outcome.data`）。

## 九、进度

- 2026-12-01T09:04Z：用户定先对空气格 `dig_cell` 回 `blocked` 做只读机理调查（M-3j 稿 §九）。
- 2026-12-01T09:10Z：只读调查完成（`.demo/observe/npc-three-loop-m3j-20261130/report/dig-air-cell.md`），统筹核对代码并交用户定。
- 2026-12-01T09:28Z：用户拍板取 **①a**（先 `look`、已是空气回 `done` 带 `already_air: true`），要求先写产品决策稿、用户看过再实施（M-3j 稿 §九 末条）。
- 2026-12-01：本稿起草（单独代理会话；只读核查 `dig_cell.ex`、`gather.ex`、`mind.ex`、`perception.ex`、`body.ex`、`runtime.ex`、`world.ex`、`npc_route_test.exs`、`npc_gather_test.exs`、`npc_body_world_test.exs`、`npc/README.md`、`en_atoms_m3j.json`、`bridge.exs`、`logschema.py` 与 `dig-air-cell.md`；未改代码、未跑测试、未提交）。待统筹核对：D-3 推荐方案 L-B（新增 `npc_dig_cell` 空气短路单行日志）还是改取 L-A；以及 D-2 中核实的“超 32 m `look` 现行回 `invalid_command`”口径。交统筹核对，再交用户看。
- 2026-12-01T10:21Z：统筹核定 D-3 采纳 L-B（`npc_dig_cell call= cell= result=already_air`）、D-2 原样透传 `look` 失败、D-4 措辞；用户批准按本稿实施，派单独代理会话在 WSL 独立测试库按 §五–§六 执行。
- 2026-12-01T10:42Z：**产品实施与验证完成**（单独代理会话在 WSL 独立测试库实施，统筹逐项核对 `git diff` 与原始运行日志）：
  - 改前红：`npc_route_test.exs` 7/9 passed（T-1 与 T-3 均按预期以 `reason: :blocked` 失败）；
  - 5 处变异（M-1 去前置 look、M-2 去 `refined: false`、M-3 look 失败回退 mine/3、M-4 look 挪到工具校验前、M-5 去 `npc_dig_cell` 日志）全部精准抓红并恢复原 sha256（`50dda7c1992025a5537ba7ea36ec58264ad62728aefffefa2fc736fe19df768e`）；
  - 最小充分 4 文件回归全绿：`npc_route_test.exs` 9 passed、`npc_gather_test.exs` 8 passed、`npc_abilities_test.exs` 10 passed、`npc_skills_test.exs` 4 passed；`mix format --check-formatted` 与 `MIX_ENV=test mix compile --warnings-as-errors --force` 全通过；临时测试 PG 容器与 WSL 副本已清理。
  - 已同步 `apps/npc_server/lib/npc_server/README.md`，回填 M-3j 稿与路线稿；下一轮 M-3k 跟进英文说明与切片白名单。
