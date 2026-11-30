# NPC 心智：gather 把“够不着”显式报出来（决策稿，2026-11-30）

> 状态：**产品第 1–3 步完成并提交**（第 4 步 harness 回填排进下一轮）。原状态：**草稿，待用户看过再实施**。不改协议。决策项 D-1–D-5。非原创（§三 依据）。
> 上游：[M-3i 决策稿](2026-11-30-npc-m3i-slot-open-write-hint-decision.md) §九 末两条（用户定修法）。
> 证据：只读调查 `.demo/observe/npc-three-loop-m3i-20261130/report/gather-exhausted.md`（不进 git，路径相对仓库根）。
> 代码引用以本 worktree 当前检出为准；`apps/npc_server/lib/npc_server/` 简写 `npc/`。

## 一、起因与用户的决定

**起因**：M-3i pit-2 c69 与 M-3h pit-3 c53 两次 gather 都回 `exhausted`，可盒里的格都还在，余额不变、挖掉 0 格。`Skills.Gather` 把“至少到过一个站位，但每个候选格从所有到过的站位都打不到（`:blocked`）”也收成了 `:exhausted`（`npc/skills/gather.ex:169-173`、`:190-196`）。而给模型的说明写的是“盒里不够时以 exhausted 结束”（`gather.ex:52`），两者对不上。两案的盒子都在深沟或盆底，超出了模块说明里的作者保证“深度不超过 1 层”（`gather.ex:31`）；但这条保证既不在 definition 里，产品也不检查。这违反 AGENTS §2 第 8 条（显式失败）。

两处推断还没有步级日志佐证（调查 §6）：① 另三个站位为什么没到；② 挡住射线的是坑沿还是射程。

**用户的决定**（2026-11-30T13:45Z，统筹列三项，用户选了建议项）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ① | 产品显式报“够不着”：`Skills.Gather` 对“到过站位但所有候选格都被挡”给独立失败码与原因句，并写进给模型的说明 | D-2、D-3、D-4 |
| ② | 先写决策稿，用户看过再实施 | 本稿 |
| ③ | 实施前先补步级日志，把两处推断查实 | D-1、§六 第 1 步 |

## 二、目标与范围

- **目标**：gather 的结局码只有一个含义。`exhausted` = 盒里真的不够；新码 = 到过站位、盒里格数够，但从到过的站位都打不到。模型从结局文字里读得到“料还在、从站到的地方够不着”。gather 内部每个站位、每一格的结果能从结构化日志里直接读出来。
- **范围**：`npc/skills/gather.ex`（判码、definition、模块说明、步级日志）；`npc/skills/expand.ex`（消费方，见 D-5）；`npc/mind.ex` 措辞表；`npc/README.md`；相关测试。
- **不在范围**：协议与 `mmo_contracts`（§三 D-5 已查明无关）；由产品自己找站位（按候选格反求能射到的站立点）；harness 列举口径（`candidates.py` 只数地表格，见调查 §4）；harness 下一轮的接入（§八，不在本稿实施）。

## 三、决策项

### D-1 步级日志（可观测面先定，AGENTS §3 第 2 条）

照 `npc_server` 现有写法：`Logger.info` 打一行 `npc_<事件> 键=值 …`（如 `npc/skills/expand.ex:591-594` 的 `npc_expand entity= result= site= skipped= gathers=`、`npc/life.ex:2119` 的 `npc_task cid= event= task=`）。不新建日志设施。

| 事件 | 落在哪 | 字段 | 读它查实什么 |
|---|---|---|---|
| `npc_gather_stand` | `Gather.visit/2`，每个站位 `move_to` 有结局后打一行 | `entity` `call` `stand=x,z`（目标）`result=reached\|no_path\|stuck\|too_far\|<其余原样>` `position=x,y,z`（到达时才有）`candidates=n`（到达后 look 出的候选数） | 推断①：每个站位到没到、因为什么没到、站在了哪一层 |
| `npc_mine` | `Gather.mine/3`，每格判完打一行（gather、expand 平整、`dig_cell` 三处共用同一函数，同一行） | `call` `cell=x,y,z` `eye=x,y,z` `aim=x,y,z`（g0 格心，`npc/world_request.ex:67-73`）`distance`（眼点到格心，米）`result=mined\|blocked\|foreign` `cause`（只在 blocked、foreign 时有）：`hit=g<粒度>,micro=…,owner=…,material=…`（命中了别的东西）、`no_target`、`out_of_reach`、`occluded`、`not_air`（`settled/2` 看到这一格不是空气） | 推断②：挡住的是不是坑沿（命中的 micro / 8 就是哪一格），还是 `no_target` / `out_of_reach`（射程） |
| `npc_gather_end` | `Gather.finish/1`、`done/1` | `entity` `call` `result=done\|exhausted\|out_of_reach\|unreachable` `reached`（到过的站位数）`mined` `gained` `blocked` `foreign`（`skipped` 按两类计数）`need`（还差几格） | 判码的输入与结论放在同一行，对得上 |

- `entity` 取 `context.observation.self.entity_id`（与 `expand.ex:592` 同一来源），放进 state；`mine/3` 的 state 里没有它，只记 `call`（被 expand 组合时 `call` 就是 expand 的调用号，step 的命名空间不进日志）。
- 量：一个站位最多打“候选数”行 `npc_mine`。案例 2 的盒是 4×6×4 = 96 格，4 个站位最多约 384 行。用 info 级别，与 `npc_expand` 一致；如果实跑嫌多再议，本稿不预先降级。
- 第 1 步只加日志，不改判码（§六）。

### D-2 新失败码 `out_of_reach`

- **语义（只有一个）**：至少到过一个站位，盒里够数的候选格还在，但从所有到过的站位都打不到。判定放在 `finish/1` 的 `{:more, state}` 分支：`check/1` 之后 `state.need` 已经是“还差几格”，若 `skipped` 里 `:blocked` 的格数 ≥ `state.need`，回 `:out_of_reach`，否则回 `:exhausted`。`reached: false` 仍回 `:unreachable`。`visit/2` 的 `{:next}` 分支（`:169-173`）不变。
- **`exhausted` 回到说明写的语义**：盒里真的不够，即可挖的格（含够不着的格）加起来也不到 units。只剩 `:foreign` 或空气、或够不着的格数不够补差额时，都回 `exhausted`。
- **为什么叫 `out_of_reach`，不另起名**（照 `npc/skill.ex` 与各技能现有码的风格：小写蛇形、只写事实）：
  1. 技能层已有同义先例：`build` 的“站位用尽：一个都没走到 → `:unreachable`；走到过但都够不着 → `:out_of_reach`”（`npc/skills/build.ex:17`、`:100-101`，definition `:37`）。gather 的新情形与它同义；另起一个名字，同一个意思就有两个码。
  2. `npc/mind.ex:277` 的约定“每个码在产品里只有一个含义，所以按码查”，复用后仍然成立。
  3. 消费方已经把它归为“此刻做不到”：expand 的 `@unreachable` 含 `:out_of_reach`（`expand.ex:67`）；harness 的措辞注释已写“gather 的格被挡 `skills/gather.ex:43`”（`harness/mind.py:115-116`）。
  4. 权威对 `use_tool` / `prefab_place` 回的也是 `:out_of_reach`（`apps/voxel_region/lib/voxel_region/world/production.ex:497`、`world.ex:1312`），含义同为“够不着”。
- 失败结果不带 `mined / skipped`（与现状相同，`:200-208` 只在成功时带）；诊断靠 D-1 的 `npc_gather_end`。

### D-3 给模型的说明与模块说明

- **definition**（`gather.ex:52` 最后一句）改为：
  “tool_id 用挖掘工具（见 read_catalog tools）。盒里不够时以 exhausted 结束；走到了盒子四周的站位，盒里的格也够数，却从站到的地方都够不着时（如盒子在坑底、被坑沿挡住）以 out_of_reach 结束；盒子四周都走不到时以 unreachable 结束。”
- **模块说明**：
  - 流程第 6 条（`:21-23`）照 D-2 改，加“到过站位、够不着的格数够补差额 → `:out_of_reach`”。
  - **`:31` 的作者保证删去“地表以上的料堆或深度不超过 1 层（坑沿会挡射线、寻路不跳坑）”这一句**，改写成行为说明：“盒子低于四周站位时坑沿会挡射线、寻路也不跳坑，到过站位仍够不着就以 `:out_of_reach` 结束”。理由：现在盒子由模型自己挑（记下料源、survey 列举），这条保证已经没有作者来守；超出时的行为由产品显式报出。不加运行时门禁或预检（不按盒深预先拒绝，`:11` 的“够不够得着只由权威射线裁决”不变）。材料与 look 上限两条保证保留。
  - `npc/README.md:441` 的同一句同步改。

### D-4 措辞（给模型看的英文）

- `npc/mind.ex` 的 `@reason_words`（`:286-292`）加一条：
  `"out_of_reach" => "it was out of my reach from the places I got to stand"`
- 只写事实：从站到的地方够不着（“out of my reach” 本身说明东西在那里）；没有评价词；写“the places I got to stand”而不是“anywhere”（harness 先前的教训：“from anywhere I could stand” 把试过的站位外推成了所有站位，`harness/mind.py:115-116`）。
- **这一句同时作用于 build 的 `out_of_reach`**：同一个码同一个意思（“走到过站位但够不着”，`build.ex:17`），措辞表按码查，build 由原样输出改读这一句；句子不写“it was still there”，放置与取料两种都成立。统筹定（§七 第 1 条）。
- 注释（`:276-285`）的“四个码”改为五个，加上依据 `skills/build.ex:17`、`skills/gather.ex` 的 `finish/1`。`result/1` 的 `@doc`（`:297-298`）与 `npc/README.md:598` 同步。

### D-5 `exhausted` 的全部消费方与结论

`grep -rn exhausted apps/` 逐处：

| 位置 | 是不是 gather 的这个结局 | 新码带来的行为变化 | 改不改 |
|---|---|---|---|
| `apps/mmo_contracts/lib/mmo_contracts/session/codec.ex:274` `input_sequence_exhausted: 12` | **否**。SessionEnd 原因码（Voxim `Docs/M1/plan.md` §2.7），与 NPC 技能结局无关；NPC 结局只在 `npc_server` 进程内传（Body Outcome → Mind / Selector / Life），不进线协议 | 无 | 不改，不是协议扩展（AGENTS §2 第 7 条、G0 冻结字节不受影响） |
| `npc/skills/expand.ex:538`（`gather/5`：`reason not in [:exhausted, :unreachable]` 之外原样作为终态） | 是。expand 拿单格盒逐格调 gather | **有**：单格被挡时原来回 `exhausted` → 换下一格；改后回 `out_of_reach`，不在列表里，会让整次 expand 终止 | **改**：列表加 `:out_of_reach`；`:521-522` 的注释同步 |
| `npc/skills/expand.ex` 复用 `mine/3`（`:445`）与 `order/2`（`:443`） | 不经 `finish`，与判码无关 | `mine/3` 返回值不变，只多一行 `npc_mine` 日志 | 不改 |
| `npc/skills/dig_cell.ex`（`mine/3` 的技能壳，结局 `blocked` / `foreign`） | 否 | 同上，只多日志 | 不改 |
| `npc/trees.ex:22`（Settler：gather 除缺料外的拒绝都让这个工地本轮放弃） | 是 | 行为不变；`npc_settler_idle … reason=` 在这种情形下由 `exhausted` 变成 `out_of_reach`。说明里的列举已含 `out_of_reach`（来自 build） | 不改 |
| `npc/mind.ex:277-292` 措辞表 | 是 | 新码原来原样输出 | 改（D-4） |
| `npc/skills/travel.ex:100-138` `:exhausted` | 否：travel 内部 `approach/3` 的“没段数了” | 无 | 不改 |
| `npc/brain/llm.ex:391`、`npc/life.ex`、`npc/life/day_plan.ex`、`npc/life/tasks.ex` | 否：`budget_exhausted` / `day_budget_exhausted` / `plan_exhausted_day`（花费额度） | 无 | 不改 |
| Life 任务推进、Selector 历史（以字符串存 `reason`） | 是，但不按码分支 | 只是存的字符串不同；已存的历史经历不改 | 不改 |
| 测试：`npc_gather_test.exs:213`、`npc_autonomy_test.exs:77` | 是 | 两处盒里都是真没料了（前者剩下的只有邻居放的格与 prefab 宏格，后者盒内已是空气），仍回 `exhausted` | 不改，作回归 |
| 测试：`npc_settler_test.exs:231`、`npc_settler_soak_test.exs`、`npc_life_tasks*_test.exs`、`npc_mind_test.exs:857` | 替身直接给 `exhausted` 或真挖空 | 无 | 不改；`npc_mind_test` 加新码一条（V-3） |

harness（`.demo/observe/npc-three-loop-m3i-20261130/harness/`，只读）：结局码经桥原样转给 harness，进结局事实与推送心智的文字由 harness 自己的 `mind.py` `REASON_WORDS`（`:129-142`）渲染，其中已有 `out_of_reach`（build 措辞 “after I got to a place to stand, it was still out of reach”）、`exhausted`（与产品同句）。所以新码不会让 harness 报错，gather 的 `out_of_reach` 会读到那句 build 措辞。要不要和产品新句对齐、工具表摘要会因 definition 改动而变，都写进 §八，下一轮副本再接。

### 依据（AGENTS §2.2 第 8 条）

- 这是 AGENTS §2 第 8 条“显式失败，不静默降级”的直接应用：把一种被说成“没料了”的失败给出可诊断的码与日志。
- 取法沿用本仓已有先例：`Skills.Build` 用同一对码区分“站位都走不到”与“走到了仍够不着”（`build.ex:17`）。没有另查外部的失败码分类。
- 日志沿用本仓 `npc_<事件> 键=值` 的写法。
- **原创决策：否**。原因句的措辞是原创写法，属于提示词措辞，与 `mind.ex:278` 已有的四句同类，依据产品源码里的含义（D-2）。

## 四、流程图

```mermaid
flowchart TD
  S["visit：下一个站位 move_to"] -->|no_path / stuck / too_far| L1["npc_gather_stand result=原因"] --> S
  S -->|到达| L2["npc_gather_stand result=reached position= candidates="] --> D["逐格 mine：probe → use_tool → 再探测 / look"]
  D --> L3["npc_mine cell= eye= aim= distance= result= cause="]
  L3 -->|挖够| OK["done（npc_gather_end result=done）"]
  L3 -->|本站位试完，有 blocked| S
  L3 -->|本站位试完，没有 blocked| F
  S -->|站位用尽| F{"finish"}
  F -->|一个站位都没到| U["unreachable"]
  F -->|check：增量够| OK
  F -->|check：还差 need 格| B{"blocked 格数 ≥ need？"}
  B -->|是| R["out_of_reach（新）"]
  B -->|否| E["exhausted（盒里真的不够）"]
  U & R & E --> L4["npc_gather_end result= reached= mined= gained= blocked= foreign= need="]
```

## 五、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；先红后绿；夹具一律从现成代码路径产出）

| 编号 | 环节 | 失败模型 | 证伪的断言 | 夹具 | 步 |
|---|---|---|---|---|---|
| V-1 | 系统函数 `Skills.Gather` 判码 | 被挡仍报 `exhausted` | “深沟底”盒：四个站位都在沟沿上到达，候选格都被沟沿挡住 → `rejected out_of_reach`，余额不变、盒内格都还在（改前红：`exhausted`） | `NpcWorld`（同 `npc_gather_test.exs:150` 的写法）：作者入口 `World.apply_edits` 写出一块几层厚的石料，再挖出一个深于 1 层的坑，坑底一层石料作盒；坐标在实施时手算并写进测试注释。玩家挖坑能造出同样的世界 | 2 |
| V-2 | 系统函数判码（回归） | 真没料被报成新码 | `npc_gather_test.exs:213` 与 `npc_autonomy_test.exs:77` 仍是 `exhausted`；`npc_build_test.exs` 不受影响 | 现有 | 2 |
| V-3 | 措辞 | 新码原样输出 / 带评价词 | `Mind.result({:failed, "gather", "out_of_reach"})` 逐字等于 D-4 原句；期望手写，不从 Mind 里取 | 纯函数（`npc_mind_test.exs` `describe "result"`） | 2 |
| V-4 | definition | 说明没改 / 不再 strict | gather 的 definition 含 `out_of_reach`；`npc_gather_test.exs:116` 的 strict 断言照旧绿 | 现有 | 2 |
| V-5 | 消费方 expand | 新码让 expand 终止 | 单格 gather 回 `out_of_reach` 时 expand 重取余额、换下一格，不以 `out_of_reach` 终止（把 `:538` 的列表去掉新码应变红）。若 `npc_expand_test.exs` 没有现成的被挡采石格夹具，实施会话先报统筹，不另造产品造不出的世界 | `npc_expand_test.exs` 现有写法 | 2 |
| V-6 | 日志事件 | 字段缺失 / 判不出原因 | V-1 的运行里用 `ExUnit.CaptureLog` 读到：每个站位一行 `npc_gather_stand`（`result=reached` 与 `position`）；被挡格的 `npc_mine result=blocked cause=hit=…` 命中的是沟沿那一格；一行 `npc_gather_end result=out_of_reach blocked=… need=…`。第 1 步先在判码不变时看到 `result=exhausted` 的同一组行 | 同 V-1 | 1、2 |

替身测试 `npc_gather_test.exs:61` 的 context 只有 `position`：按真实 context 补上 `entity_id`，不在日志里为缺字段加兜底。

最小充分（§3 第 14 条）：只测判码、措辞、definition、唯一按码分支的消费方（expand）与日志。Settler、Life、Selector 不按这个码分支（D-5），不扩测。

## 六、实施次序

| 步 | 内容 | 谁 | 验证 |
|---|---|---|---|
| 1 | **只加日志**（D-1），不改判码；先写 V-1 夹具，断言改前的 `exhausted` 与 V-6 的日志行。**查实两处推断**：① V-1 离线复现读 `npc_gather_stand` / `npc_mine`，确认“站在沟沿、被沟沿挡住”这一机理确实产出 `exhausted`；② 两个真实案例：先查 `runs/pit-2/`、M-3h `runs/pit-3/` 有没有可还原的世界导出；有的话用独立还原副本（受保护对象不写）起服务端，经桥原样重发那次 gather 命令（不调模型）读日志；没有的话如实写“真实地形未复现，机理由 V-1 证实，真实案例待下一次实跑日志”。结论交统筹 | 单独代理会话 | `npc_gather_test.exs` 全绿；日志原文贴进回报 |
| 2 | 改判码（D-2）、definition 与模块说明（D-3）、措辞（D-4）、expand（D-5）；V-1–V-6 先红后绿 | 单独代理会话 | V-1–V-6；回归 `npc_gather` / `npc_autonomy` / `npc_build` / `npc_expand` / `npc_mind` / `npc_settler` |
| 3 | `npc/README.md`（`:441`、`:598`、日志清单 `:304` 加三个事件）；`mix format --check-formatted`、`MIX_ENV=test mix compile --warnings-as-errors --force` | 同第 2 步 | 统筹核对 diff 与测试 |
| 4 | 回填 harness 下一轮（§八），**不在本稿实施** | 统筹排进下一轮 | — |

验证命令（Linux / WSL，按 `wsl-test-invocation` 记忆）：Git Bash 里 `MSYS_NO_PATHCONV=1 wsl.exe bash <脚本>`；脚本里把 PATH 设成 `~/toolchains/hex/usr/local/lib/{erlang,elixir}/bin`，把工作树 rsync 到 WSL 原生目录（排除 `_build deps .git target priv/native`），同级放 `Voxim` 符号链接，测试库用独立的 docker postgres 容器，然后 `cd apps/npc_server && mix test test/npc_server/npc_gather_test.exs …`；汇总行认 `Result: N passed`。

## 七、风险与与以往用户决定的冲突

1. **措辞同时改了 build 的结局文字**（D-4）：统筹定共用 `out_of_reach`、句子写成两种都成立的一句（AGENTS §2.2 第 2 条：同一语义只定义一次；另起 `out_of_reach_from_stands` 会让同一个意思有两个码）。
2. **“够数”的门槛**：够不着的格数不够补差额时仍回 `exhausted`——这时就算都够得着也不够，“不够”是更根本的那一条；够不着的格数能补上差额才回 `out_of_reach`。统筹定取前者（与用户选项“盒里仍有足量候选格、但打不到”一致），日志 `npc_gather_end` 里两类计数都有，实跑看读数。
3. 步级日志量（D-1）：大盒多站位时一次 gather 可达数百行。不预先降级，实跑看量。
4. 第 1 步的真实案例复现依赖有没有世界导出；没有就只能由 V-1 证实机理（§六）。
5. harness 的工具表摘要会因 definition 改动而变（§八）。
6. **与以往用户决定冲突的事实**：
   - 2026-11-19 用户定“都按建议做”（[长任务稿](2026-11-19-npc-long-task-loop-decision.md) 第 300-302 行）：② 失败原因码改成直白英文，**改前后各做一次请求数封顶的离线对照**。本稿给新码加英文句时没有安排离线对照（用户这次没要求，`mind.ex:285` 写的是“新码在实跑里出现、需要时再加一句”）。统筹定**不做**：11-19 的对照是那一次成批改写全部原因码时定的，`mind.ex:285` 已写明新码“在实跑里出现、需要时再加一句”；这次只加一句、照同一风格，效果看下一次实跑的读数。
   - 其余没有冲突。查过 `docs/10-active/cross-cutting/*npc*`（46 份），其中提到 gather 结局码 / `exhausted` / K-0 措辞的有：`2026-10-11-npc-autonomy`、`2026-11-10-npc-utility-selector`（额度，无关）、`2026-11-11-npc-coordination`（K-0 复测提出误读）、`2026-11-15-npc-day-plan-implementation`、`2026-11-18-npc-scale-and-qinglan-entry-decision`（作者料堆采光后 `exhausted`，仍成立）、`2026-11-18-npc-spend-budget-decision`（额度，无关）、`2026-11-19-npc-long-task-loop-decision`（上面一条）、`2026-11-23-npc-three-loop-framework-decision`、`2026-11-25-npc-m3e-timeliness-and-way-sources-appendix`、`2026-11-29-npc-m3h-noted-sources-and-survey-reach-facts-decision`（“选到已空的 → gather 失败 → 现有结局事实，不加新路径”：新码在 harness 里走的仍是现有的结局事实路径，不冲突）、`2026-11-30-npc-m3i-slot-open-write-hint-decision`。

## 八、回填清单（实施后由统筹改；只加注、原文保留）

1. M-3i 稿 §九 末条之后：加注本稿链接与实施结论。
2. harness 下一轮副本（不在本稿实施）：
   - `mind.py` `REASON_WORDS` 的 `out_of_reach`：是否与产品新句对齐（`:111` 写的是“前四条取自产品”，新码在产品里有了句子之后，按 DRY 应取产品的）；
   - 工具表摘要随 gather definition 变化，重量、重新冻结；
   - harness `README.md:398` 关于“产品对采石盒的约束”的那句；
   - 确认产品节点的 Logger 输出落在哪个文件（桥 `bridge.exs:70-73` 只说明 erpc 调用者的输出进 stderr；技能在 Runtime worker 里跑），让 `npc_gather_*` / `npc_mine` 进 observe 产物；
   - 诊断读数：gather 结局按码计数，单列 `out_of_reach`。
3. 列举口径（调查 §5 第 3 条）：要不要给 noted 料源附“盒四周地面高差”这类事实，另议，不在本稿。

## 九、进度

- 2026-11-30T13:45Z：用户定产品显式报“够不着”、先写决策稿、实施前先补步级日志（§一）。
- 2026-11-30：本稿起草（单独代理会话，只读查代码与 harness，未改代码、未提交）。统筹核对：`codec.ex:274` 是 `input_sequence_exhausted`（会话结束原因，与 gather 无关、不进线协议）、`expand.ex:538` 只放过 `exhausted` / `unreachable`、`build.ex:17` 已有同义 `out_of_reach`、长任务稿 11-19 条原文，都与稿相符。起草里列的三条要用户定的统筹定了（§七 第 1、2、6 条；D-4 句子改为 “it was out of my reach from the places I got to stand”）。交用户看，看过再实施。
- 2026-11-30T13:58Z：用户看过本稿、同意实施（“可以，开始实施”）。第 1–3 步交单独代理会话（说明 `.demo/observe/npc-three-loop-m3i-20261130/steps/gather-reach-impl-brief.md`）：第 1 步只加日志、V-1 离线复现查实机理，与稿不符就停；真实案例本步只查有没有世界导出、不起服务端。
- 2026-11-30T14:28Z：第 1 步完成（单独代理会话）：`gather.ex` 加 `npc_gather_stand` / `npc_mine` / `npc_gather_end` 三种日志（`mine/3` 对外返回值不变，判码不变），V-1 夹具（x 20..23、y 59..63、z 6..9 挖空，坑底 y 58 作盒）。日志查实：四个站位都到达（y≈64.9，坑沿上），64 次探测全部先命中各站位脚下那一列坑沿顶层（y=63），没有 `no_target`，结局 `exhausted`——机理与本稿相符。附带：眼点到格心 7.3–8.8 m，本来也超过镐的 6 m 射程。真实案例两处都没有世界导出，未复现。统筹核对 diff（只加日志、判码等价）与 WSL 状态（误拷约 24G 已删、盘 82G）。统筹定 V-5 夹具照 V-1 坑底写法放进 `npc_expand_test.exs`；第 2–3 步续派同一会话。
- 2026-11-30T14:53Z：第 2–3 步完成（续派同一会话）：`gather.finish/1` 判 `out_of_reach`（够不着的格数 ≥ 还差的格数），definition 与模块说明改写（删“深度不超过 1 层”作者保证），`mind.ex` 措辞表加 `out_of_reach`（gather 与 build 共用），`expand.ex` 放行列表加新码，README 四处。V-1–V-6 先红后绿（改前 0/4；改 D-2–D-4 未改 D-5 时 3/4，V-5 红在 expand 以 `out_of_reach` 终止；改后 4/4）；变异 3 处（门槛 `>=`→`>`、门槛恒真、expand 去新码）都被抓到、sha256 恢复一致。V-5 夹具与统筹定的写法有出入：expand 只采地面层及以上、上方露天的格（`expand.ex` `quarry/3`），坑底格不会被选中，所以改成把地面格四周用土垫高两层围成 2 层深的坑（土非生产材料、玩家铺得出），认可。统筹核对 diff 与稿相符，并在 WSL 独立测试库重跑：gather 6、expand 21、mind 30（1 excluded）、autonomy 1、build 5、settler 11、route 5 全过；warnings-as-errors 通过；format 只报 `build.ex`（原有，本次未动）。**新发现（本稿范围外）**：V-5 日志显示平地地面格也会四个站位都打不到——站位离格边 1.5 m、眼高比格心高约 2 m，射线擦过相邻地面格顶棱，身体停偏一点就先命中邻格；D-5 后这类格换下一格，不再让 expand 终止。站位与瞄准几何要不要另查交用户定。第 4 步（harness 回填）排进下一轮。
- 2026-11-30T15:15Z：用户定（统筹列两问与建议，用户都选建议项）：①平地地面格四个站位都打不到的站位 / 瞄准几何**先只读查清、再定修法**（交单独代理会话，说明 `.demo/observe/npc-three-loop-m3i-20261130/steps/stand-geometry-brief.md`，产物 `report/stand-geometry.md`）；②下一轮 M-3j（harness 接 `out_of_reach`、R-30 加“会话进行中开的帧”一列、实跑 6 次）**等站位几何查完再一起开**，几何若要修并进同一轮、只实跑一次。
- 2026-11-30T15:24Z：站位几何只读查完（单独代理会话，`.demo/observe/npc-three-loop-m3i-20261130/report/stand-geometry.md`，79 行），统筹核对代码与推导：`blueprint.ex:59` 站位在盒边外 1.5 m、`player.ex:1550` 眼 = 位置 y + 0.6、`world_request.ex:70` 瞄格心、profile half_height 0.9 / skin 0.01 → 眼比地面格格心高 2.01 m、站位到最近格心水平 2.0 m，射线先落在目标顶面的条件是水平距离 ≤ 2.01 m，**平地裕量 0.011 m**：停点往盒外偏超过约 1 cm 就先命中邻格（V-5 三个平地停点外偏 0.06–0.16 m 全被挡，复算与日志逐格一致）。权威射线照规则，归 `npc_server`（站位 1.5 m + `mine/3` 只瞄格心）。实跑频率：M-3h + M-3i 12 次里 gather 67 次（done 56、unreachable 7、exhausted 4：盒里真不够 2、深沟坑沿 2），平地地表失败 0（没有步级日志，expand 内部的读不到）。修法方向：①格心打不到依次改瞄可见面面心（Baritone `RotationUtils.reachable`、mineflayer `digFace: 'raycast'`，改 `Gather.mine` / `WorldRequest.aim`）；②站位缩到盒边外 ≤ 0.51 m（波及 build / expand 共用的 `Blueprint.stands`）；③收紧到达容差（做不到，不建议）。交用户定。
- 2026-11-30T15:33Z：用户定站位几何修法（统筹列三项与建议，用户选建议项）：**格心打不到就改瞄可见面中心**——只改 `npc_server` 的瞄准（`Gather.mine` / `WorldRequest.aim`），权威不动；统筹另写决策稿给用户看过再实施，并进 M-3j 一起实跑。
- 2026-11-30T16:47Z：（回填）站位几何的修法另成稿 [瞄准稿](2026-11-30-npc-gather-aim-face-centers-decision.md)，已实施并提交 `54464783`：`Gather.mine/3` 格心打不到时依次试朝向眼点的面心，平地外偏停点改前 `blocked`、改后经顶面挖到；坑底第二层以下仍 `out_of_reach`（本稿 V-1 作回归）。本稿 §八 第 2 条 harness 回填与瞄准稿 §八 一起进 [M-3j 稿](2026-11-30-npc-m3j-gather-reach-readings-decision.md)。
