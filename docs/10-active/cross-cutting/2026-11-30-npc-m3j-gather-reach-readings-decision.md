# NPC 下一轮（M-3j）：harness 接产品 gather 新码与步级日志，加读数（2026-11-30）

> 状态：**草稿**（单独代理会话起草，只读查代码与 harness，未改代码、未跑、未提交；待统筹核对，再交用户看）。决策项 D-1–D-6。
> 上一轮：M-3i（[决策稿](2026-11-30-npc-m3i-slot-open-write-hint-decision.md) §九 末四条）；产品改动：[gather 够不着决策稿](2026-11-30-npc-gather-out-of-reach-decision.md)（已提交 `9a2168dd`）、[瞄准决策稿](2026-11-30-npc-gather-aim-face-centers-decision.md)（实施中，未提交）。
> 证据：M-3i 按环节报告 `.demo/observe/npc-three-loop-m3i-20261130/report/per-link.md` §3、§8、§9（不进 git，路径相对仓库根）。
> 代码引用：harness 指 M-3i 冻结版 `.demo/observe/npc-three-loop-m3i-20261130/harness/`（指纹 `f745235e04894141`）与同目录 `scripts/`；产品指当前检出（`d610652c`）。

## 一、起因与用户的决定

**起因**：M-3i 之后产品改了 gather（`9a2168dd`）：新失败码 `out_of_reach`、definition 改写、`NpcServer.Mind` 措辞表加 `out_of_reach` 一句（gather 与 build 共用）、步级日志 `npc_gather_stand` / `npc_mine` / `npc_gather_end`；瞄准修法（格心打不到改瞄可见面中心，`npc_mine` 加 `face=` / `tried=`，gather / `dig_cell` 的 definition 不改）正在另一会话实施。harness 还没接这些：措辞表里 `out_of_reach` 是 harness 自己的句子（`harness/mind.py:134`），工具表里 gather 的说明仍是改前的译文，步级日志不进 observe 产物，诊断没有 gather 按码与步级的读数。另有 M-3i 报告 §8、§9 第 2 条：R-30 不算会话进行中开的帧（walled-1 c83 / f84、walled-3 c55 / f56）。

**用户与统筹的决定**（本稿只落实，不新增范围）：

| 编号 | 时刻（2026-11-30） | 定了什么 | 出处 | 本稿 |
|---|---|---|---|---|
| ① | 12:45Z 用户 | 补槽会话写进心智的东西前后一致**暂不做、只记读数**；白天长空档**仍不处理、只记读数** | M-3i 稿 §九 | 不做，读数照记（R-58 等） |
| ② | 12:45Z 统筹 | R-30 加一列“会话进行中开的帧”（诊断口径，下一轮实施时做） | M-3i 稿 §九 | D-3 |
| ③ | 13:45Z 用户 | 产品显式报“够不着”；harness 接入排进下一轮 | gather 稿 §一、§八 第 2 条 | D-1、D-2、D-4、D-5 |
| ④ | 15:15Z 用户 | M-3j（harness 接 `out_of_reach`、R-30 加列、实跑 6 次）等站位几何查完再一起开，几何若要修并进同一轮、只实跑一次 | gather 稿 §九 | §六 |
| ⑤ | 15:33Z 用户；16:00Z 同意实施 | 格心打不到改瞄可见面中心，并进 M-3j 一起实跑 | 瞄准稿 §一、§九 | D-4、D-5（`face=` / `tried=`） |

## 二、目标与范围

- **目标**：harness 给模型看的 gather 结局文字与工具说明跟上产品；每次运行的 gather 步级日志落进运行目录，诊断能按码、按平地 / 坑底、按来源读出 gather 的结局与瞄准；R-30 能看到会话进行中开的帧。
- **范围**：harness 副本（`.demo/observe/npc-three-loop-m3j-20261130/`，由 M-3i 冻结版复制；M-3i 目录冻结不动）里 `mind.REASON_WORDS` 一条、gather 的英文说明、`bridge` 日志事件多一个字段、驱动 `series_m3j.sh` 加日志切片、`diagnose_m3e.py` 的 R-30 加列与新读数 R-59–R-61、`harness/README.md` 的 M-3j 节与相关测试。
- **不在范围**：`apps/`、协议、桥（`bridge.exs`）、复位脚本、契约（`contract_sha` 不变）；Jev 问法、补槽消息、表思考提示词的其他部分；①的两项（只记读数）；列举口径（gather 稿 §八 第 3 条，另议）；由产品按候选格反求站位（瞄准稿 §八 第 3 条，另议）。
- **心智行为**：只有两处模型看得到的文字变化（D-1 结局句、D-2 gather 说明），都是照产品现行含义跟进；其余是日志与诊断，不改 harness 的决策与思考流程。

## 三、决策项

### D-1 措辞表：`out_of_reach` 逐字取产品原句

- **harness 拿到的是哪一层**：桥回的是**码**，不是产品渲染的文字。M-3c 桥 `outcome_json` 写 `"reason" => j(outcome.reason)`（`.demo/observe/npc-three-loop-m3c-20261124/bridge/bridge.exs:846`），harness 再用自己的 `mind.REASON_WORDS`（`harness/mind.py:129-142`）经 `reason_text`（`:151-160`）渲染成结局文字。产品的渲染在 `NpcServer.Mind.result/1`（`apps/npc_server/lib/npc_server/mind.ex:307-312`），只在产品自己的 Mind 里用，桥不调它。harness 里没有按码分支的逻辑：`grep exhausted|out_of_reach|unreachable` 在 harness 与 scripts 里，结局码只出现在 `REASON_WORDS` 与测试里（`queue_view.out_of_reach` 是同名的另一件事：条目再也做不成）。
- **现状**：产品表（`mind.ex:290-297`）五条；harness 表的 `exhausted`、`insufficient_material`、`no_path` 与产品逐字相同，`occupied` 有意不同（`mind.py:111-113` 写了理由），`out_of_reach` 是 harness 原创的 “after I got to a place to stand, it was still out of reach”（`:134`，注释 `:115-116`）。产品现在有了 `"it was out of my reach from the places I got to stand"`（`mind.ex:296`）。
- **定了什么**：
  1. `REASON_WORDS["out_of_reach"]` 改为产品原句，逐字：`"it was out of my reach from the places I got to stand"`。
  2. 注释改：`:111` “前四条取自产品” → “前五条取自产品 `NpcServer.Mind` 的 @reason_words（`mind.ex:290-297`）”；`:115-116` 的 `out_of_reach` 一条从“本探针的原创措辞”里移出，改写成“`out_of_reach` 取产品原句（gather 稿 D-4；gather 与 build 共用）”。
  3. **不删这张表、不改由桥渲染**：表里还有产品没有的码（`unreachable`、`too_far`、`stale_target`、`target_moved`）与 harness 自己的码（`result_missing`、`wake_time_passed`、`binding_failed`、超时），它们只在 harness 里有含义，只能由 harness 渲染；让桥改回渲染文字要改桥与协议（不在范围），并把 `occupied` 的有意差异带回去。所以按 AGENTS §2.2 第 2、3 条，**产品有句子的码以产品为唯一来源、harness 逐字照抄并用测试钉住**，没有的码 harness 自己写。
  4. **加一条防漂移测试**（V-1）：测试读产品源码 `apps/npc_server/lib/npc_server/mind.ex` 的 `@reason_words` 字面量（正则取 `"码" => "句子"` 对，拼接的 `<>` 先合并），对两表共有的码断言逐字相等，`occupied` 列为唯一的有意例外（断言它不等、且例外集合恰是 `{"occupied"}`）。产品以后改句子，harness 测试先红。只读源码文本，不起 Elixir。
- owner：`mind`（常量与注释）；`harness/README.md` M-3j 节。
- 可观测面：结局事实与推送心智里 `failed (gather: …)` / `failed (build: …)` 的文字（`deepseek.request`、`jev.request.state`）。读数里看新句出现次数（R-59）。
- 波及：build 的 `out_of_reach` 也读这一句（产品同样如此，gather 稿 D-4、§七 第 1 条）；J-15 的扫描面含新句（评价词 0、被删措辞 0，V-2）。
- 依据：DRY 与单一事实源（AGENTS §2.2 第 2、3 条）；句子本身是产品已定的（gather 稿 D-4，统筹定）。原创决策：否。

### D-2 工具表：gather 的英文说明照产品新 definition 跟进，重新量摘要并冻结

- **摘要从哪来**：harness 的原子表**不是运行时从产品取的**，是两份冻结副本拼的（`harness/formats.py:19-30`、`:51-88`）：参数 schema 取产品 `Abilities.tools/1` 的导出 `.demo/observe/npc-route-u31-20261124/atoms.json`（`ATOMS_FILE`，`:56`）；英文说明取 M-2a 照产品中文逐条译出的 `.demo/observe/npc-mind-ops-m2-20261121/en_atoms.json` 与本目录 `en_atoms_u31.json`（`EN_FILES`，`:57`，后者覆盖前者，`_load_atoms` `:76-86`）。工具表摘要由 harness 自己算（`models.tools_digest`；dry 量 `run.py:598`、`:722`；J-12 的期望值由诊断脚本按这一版 harness 现算，`scripts/diagnose_m3e.py:1107-1111`），不读产品。
- **所以产品改了 definition，harness 的工具表与摘要不会自己变**——gather 稿 §七 第 5 条 / §八 第 2 条“摘要会因 definition 改动而变”指的是要不要跟；瞄准稿 §八 第 2 条“工具表摘要不受影响”只对瞄准那一步成立（gather 与 `dig_cell` 的 definition 都不改）。
- **对比**：`9a2168dd` 只改了 gather definition 的最后一句（`gather.ex:59-60`；`git show 9a2168dd` 里 parameters 没有变化），导出的 parameters 仍与产品一致，不用重导。M-2a 译文 `en_atoms.json:22` 的末句仍是改前的 “Ends with exhausted when the box does not hold enough, unreachable when no stand around the box can be reached.”，**模型从工具说明里读不到 `out_of_reach`**，却会在结局里读到它。
- **定了什么**：
  1. 照 `en_atoms_u31.json` 的先例，本目录加 `harness/en_atoms_m3j.json`（`about` 写来源：产品 `gather.ex:53-60` 的 description，`9a2168dd`；只覆盖 gather 一条），`EN_FILES` 末尾加它（后读的覆盖前面的同名键，`_load_atoms` 的原子名一致性检查不变）。M-2a 原件只读不动。
  2. gather 一条 = M-2a 原文，只把末句换成产品新句的译文（同 M-2a 体例、只写事实）：
     “Ends with exhausted when the box does not hold enough; out_of_reach when stands around the box were reached and the box holds enough cells, but none of them could be hit from where it stood (for example the box is at the bottom of a pit, behind its rim); unreachable when no stand around the box can be reached.”
     （统筹核对译文；与产品中文逐句对应：盒里不够 → exhausted；走到了站位、格也够数、从站到的地方都够不着（如坑底、被坑沿挡住）→ out_of_reach；四周都走不到 → unreachable。）
  3. 离线第 2 步重新量两张表（种数、`len(json.dumps(表))`、`tools_digest`）：预期**只有表思考摘要变**（gather 说明出现在表思考的步骤 / 原子说明里；里思考 3 种工具不含原子说明，预期 2,040 字符、`df9a9f55a1d0df3a` 不变——以量得为准，变了就写明原因）。新值写进 `live-plan.md` §2、§5.1 J-12、`plan.md`。
  4. **预检**（P-8）这一轮不能再写“工具表与上一轮逐字相同、严格模式已照收”：表思考那一轮的 status 200 就是新表被 DeepSeek 严格模式收下的证据；两表摘要 = 冻结时量的、`strict_problems` `[]`。
- owner：`formats`（`EN_FILES`）、`en_atoms_m3j.json`；`harness/README.md` M-3j 节。
- 依据：同 D-1（产品说明是唯一来源，harness 存的是译文，跟着产品改）；译文体例沿用 M-2a / U-31。原创决策：否（译文措辞属提示词，原文是产品已定的）。

### D-3 R-30 加一列“会话进行中开的帧”（`frame_in_session`）

- **在哪加**：`scripts/diagnose_m3e.py` 的 `loop_after_requests`（`:2084-2124`），每个触发的计数器多一个键 `frame_in_session`；`READINGS` 里 R-30 的说明（`:3190`）补一句。`chains`（`:202-319`）不改（J-14 读它）。
- **现有两种口径不一样**（起草时核实）：
  - 判停 / 卡住：`new_frame` = 会话**开始之后**第一个进 running 的、节点是这次会话写下的帧（`:298-303`，`e[L.SEQ] > s[L.SEQ] and e["node"] in written`）——**已经含会话进行中开的帧**。
  - 补槽：`new_frame` = MindChanged **之后**同一个 `frame_id` 的 FrameStart（`resume = false`）（`:2117`）——即重问后原帧继续；会话里另写的一次性指令开的帧不算。这正是 walled-1 c83（f84）、walled-3 c55（f56）没算进去的原因（`per-link.md` §8）。
- **口径（定义只有一个，三种触发同用）**：被会话收下的请求，这次会话里被接纳的节点（`NodeAccepted`，同 `chains` 的 `accepted_nodes`）中，有帧在**会话开始与会话结束之间**开始执行——`FrameStart`（`resume = false`，与 J-7、J-8 同一来源），`session_start.seq < seq < session_end.seq`；会话到运行停止都没结束的，上界取运行最后一条事件、这一行记 `pending`。计的是请求条数（有就 1），另在 `in_session_frames` 里列出（运行、请求、帧、节点）供人读。
- **与已有列的关系**：判停 / 卡住的 `frame_in_session` ⊆ `new_frame`（把已有数拆出“会话中开的”那部分，不改 `new_frame`）；补槽的 `frame_in_session` 与 `new_frame` 是**不同的帧**（一个是会话另写的节点，一个是原帧继续），可以同时为 1，不相加。`not_through` 的 “no new frame” 不改（不把会话中开的帧当作“走通”，口径变了与 M-3h / M-3i 就不能比）。
- **小规模两次合算的坑**：`read` 的结果是 `{"runs": {运行名: …}, "all": 合计}`（`:1466-1472`）。小规模两次一起跑诊断时，`all` 是两次合计；报告里**单次数一律取 `readings["R-30"]["runs"][运行名]`**，六次的合计取六次合跑那份 `results.json` 的 `all`，不得把小规模的 `all` 当一次的数或与别的运行再相加（M-3i 统筹曾把小规模合算的 2 当成 walled-1 一次，M-3i 稿 §九 12:50Z 更正）。这条写进 `live-plan.md` §5.2 R-30 的口径注与报告说明。
- **测试**（V-4）：`scripts/test_diagnose_m3e.py` 的 `LoopReadingsTest.test_r30_…`（`:1903-1915`）三处期望各加 `frame_in_session`；新加一个闭环用例：由 `harness/test_run.py` 的脚本化闭环产出（夹具从现成代码路径来）——补槽会话里假表思考写一条一次性指令、多跑一轮，决策循环在会话结束前为它开帧——断言补槽的 `frame_in_session = 1`、`new_frame = 0`、`in_session_frames` 列出那一帧；再一例会话结束之后才开帧的 → `frame_in_session = 0`。**真实日志复核**（第 2 步，不进测试）：新诊断只读跑 M-3i 六次运行目录，R-30 补槽应仍是 8 / 8 / 4，`frame_in_session` 补槽按 `per-link.md` §3、§8 应为 2（walled-1 f84、walled-3 f56 各 1；不符就停下查口径），其余已有读数逐字不变。
- 依据：诊断口径，非原创；与 J-7、J-8 共用“开帧”的同一来源。

### D-4 步级日志进 observe 产物：驱动按字节偏移切片，诊断只读解析

- **日志在哪**：隔离节点的 Logger 输出由 tmux pipe-pane 追加到 WSL `~/npc-m2b-20261121/logs/server-m2b.log`（`.demo/observe/npc-mind-ops-m2b-20261121/env/README.md:21`；复位脚本 `LOG=$M2B_HOME/logs/server-m2b.log`，`reset-world-m3c.sh:15`）。节点 `MIX_ENV=test`，`config/test.exs:26` 把级别压到 warning，`boot-m2b.exs:4` 每次复位后 `Logger.configure(level: :info)`，所以 info 级的 `npc_*` 会打出。每次复位重起节点、**同一个文件继续追加**（复位脚本自己就是记下 `stat -c %s` 的偏移再往后找提示符，`:37-44`）。行格式 `$time $metadata[$level] $message`（`config/config.exs:59-61`），`$time` 只有时分秒、没有日期。
- **谁切、怎么切**：**驱动切，按字节偏移**，诊断不碰 WSL。理由：一次一个运行（并发 1）、复位与场景准备都在运行之前，偏移区间里只有这次运行的节点活动；时间戳没有日期、又是节点本地时间，按时间切要猜跨日与时区。`series_m3j.sh` 在 `RUN-START` 之前（复位、场景准备之后）读一次文件长度 `off0`，运行（看护）结束之后读 `off1`，取 `(off0, off1]` 字节，只保留以 `npc_gather_stand ` / `npc_mine ` / `npc_gather_end ` / `npc_expand ` 为消息开头的行（`grep -a -E`，行原样），写 `runs/<名>/node-npc.log`；再写 `runs/<名>/node-log-slice.json`：`{"log": 路径, "off0", "off1", "bytes", "lines_total", "lines_kept", "by_event": {事件: 行数}}`。命令只用 `wsl.exe -e stat -c %s` 与 `tail -c +N | head -c M`，**只读，不改节点、不截断日志**。`off1 < off0`（文件被换掉）→ 写 `SERIES-STOP`（运行已跑完、产物保留）。诊断另扫运行目录里已有的 `bridge-stderr.log`（`run.py:454`）里同四种事件，与 `node-npc.log` 合并、两处行数分别记（一个日志事件只落一处，见 §七 第 1 条）。
- **事件字段**（以产品实际输出为准；瞄准实施结果有出入时统筹回填）：`npc_gather_stand entity= call= stand=x,z result=`（到达时 `position=x,y,z candidates=`）、`npc_gather_end entity= call= result= reached= mined= gained= blocked= foreign= need=`（`gather.ex:37-38`、`:251-263`）、`npc_mine call= cell= eye= face= aim= distance= tried= result= cause=`（瞄准稿 A-6；现行 `gather.ex:424-425` 还没有 `face=` / `tried=`）、`npc_expand entity= result= site= skipped= gathers=`（`expand.ex:592-594`，**没有 `call=`**）。
- **来源（slot 级 gather / expand 内部 / `dig_cell`）要一个连接键**：三种日志的 `call=` 是产品命令号（`skills.ex:67` `call_id: command.id`；expand 组合 gather 时沿用 expand 的调用号，gather 稿 D-1），桥给 Body 的命令号形如 `m3c-<毫秒>-<n>`（`bridge.exs:107`、`:589-593`），在响应里回 `command_id`（`:283`、`:289`、`:311`），但 **harness 的 `bridge` 日志事件不记它**（`harness/logschema.py:371` 的字段、`harness/bridge.py:115-120`）。定：`bridge` 事件加字段 `command_id`（command 响应里有就记，其余 null；`logschema` 的字段表与 `bridge._log` 各一处），诊断由 `call=`（`inspect` 写法、去空格，字符串带引号，`gather.ex:272`；解析时去引号）→ `bridge.command_id` → 同一调用的 `bridge.name`（`gather` / `expand` / `dig_cell`）定来源。这是日志字段，不改 harness 的决策与思考。按命令次序对位、或按 `npc_expand` 行前后推断都不可靠（桥的 `sites` / `check` 也分配命令号，`bridge.exs:359`、`:408`），不采用。
- **验证**：① V-5 离线：用产品真实输出的日志行做夹具（第 1 步在 WSL 独立测试库跑现成的产品测试 `npc_gather_test.exs` V-1、`npc_expand_test.exs` V-5、瞄准稿 W-2 拿到的行，只跑、不改 `apps/`；拿不到就等小规模 i1 的切片，再补测试）；② 驱动切片的 `bash -n`、`off1 < off0` 的停法离线跑一次（假文件）；③ **小规模 i1 之后统筹核对再开 i2**：`node-npc.log` 的 `npc_gather_end` 行数 = 本次运行 harness `step` 里 gather 的条数 + expand 内部单格 gather 数，每个 `call=` 都对得上一条 `bridge.command_id`；**gather step 有、切片里 0 行** → 记“缺字段”、停下查（见 §七 第 1 条）。
- owner：驱动 `series_m3j.sh`（切片）；`harness/bridge.py`、`logschema.py`（`command_id`）；`diagnose_m3e.py`（解析，D-5）。
- 依据：诊断接线，非原创。

### D-5 新读数 R-59–R-61（只读诊断口径，不作判定）

都加在 `diagnose_m3e.py` 的 `READINGS` 末尾（M-3j 一节），按 `read` 包成 `{"runs", "all"}`；运行目录没有 `node-npc.log` 的（M-3h、M-3i 与更早）R-60、R-61 记“无步级日志”，不算缺字段，R-59 照算。

| 读数 | 内容 | 来源 | 能不能与 M-3h / M-3i 比 |
|---|---|---|---|
| R-59 | **slot 级 gather 结局按码**：harness `step` 里 `atom = gather` 的每条按 `status` / `reason` 计（`done` / `unreachable` / `exhausted` / `out_of_reach` / 别的原样）；另计新句 “it was out of my reach from the places I got to stand” 在表思考与 Jev 请求里出现的次数，并按 build / gather 分 | `log.jsonl`（`step`、`deepseek.request`、`jev.request`） | **能**，这是唯一可比的一项。第 2 步用新诊断只读跑 M-3h、M-3i 的运行目录得出对照（两轮合计应为 67 次：done 56、unreachable 7、exhausted 4，gather 稿 §九 15:24Z；不符就停下查口径） |
| R-60 | **步级 gather 结局**：每条 `npc_gather_end` 一行，按 `result` 计，再按 ①来源（slot 级 gather / expand 内部，D-4 的连接键；对不上的记 `unmatched`）②平地 / 坑底（下注）分；`blocked`、`need` 的分布（`out_of_reach` 与 `exhausted` 各自的 `blocked ≥ need` 是否成立——产品判码规则，`gather.ex:217-225`，只读核对）；站位：`npc_gather_stand` 按 `result` 计、每次 gather 到过几个站位 | `node-npc.log`、`bridge.command_id`、`step` | 不能（那两轮没有步级日志），只与本轮 R-59 对账：slot 级来源的 `npc_gather_end` 条数 = R-59 的 gather 条数，码逐条相同 |
| R-61 | **瞄准**：`npc_mine` 按 `face=` 分布（`center` / `+y` / `-y` / `+x` / `-x` / `+z` / `-z`）× `result`；`tried=` 的平均长度（逗号分隔的点数）与最大值；格心被挡、经面心打到的格数（`face ≠ center` 且 `mined`）；**仍 `blocked` 的格数**（同一次调用里同一格从到过的所有站位都没打到，按格去重）及其 `cause` 的分布；按来源（slot 级 gather / expand 内部 / `dig_cell`）× 平地 / 坑底分 | `node-npc.log`、`bridge.command_id` | 不能。瞄准稿 §八 第 2 条要的三项（面心打到、仍被挡、平均探测次数）都在这里 |

- **平地 / 坑底怎么判**（按一次 gather 调用，即一个 `call=`；expand 内部单格 gather 共用 expand 的 `call=`，按 `npc_gather_end` 行分段）：脚下高度 = 到过的站位里 `position` 的 y 最低者减 0.91 m（profile 半高 0.9 + skin 0.01；眼 = 中心 y + 0.6，`apps/scene_server/lib/scene_server/movement/player.ex:1550`；见 `.demo/observe/npc-three-loop-m3i-20261130/report/stand-geometry.md` 与 gather 稿 §九 15:24Z）；盒顶 = 这次调用 `npc_mine` 里最高的 `cell` y + 1（格的顶面）。**落差 = 脚下 − 盒顶**：< 0.5 m 记平地，≥ 0.5 m 记坑底并按 `round(落差)` 记层数。一个站位都没到（`unreachable`）或到了但没有探测格（没有 `npc_mine`）记“无高差读数”。只用 `npc_gather_stand` 与 `npc_mine` 的字段，不读世界；同时用眼点交叉核对一次（`eye` 的 y − 1.51 应与脚下相差 < 0.1 m，不符就按 `eye` 算并在报告里写明）。
- **expand 内部单格 gather 计入**：在 R-60、R-61 里单列“来源 = expand 内部”，与 slot 级分开计；`dig_cell` 只有 `npc_mine` 没有 `npc_gather_end`，只进 R-61。
- **R-58 照旧**：①定“只记读数”的写入前后一致仍由 R-58 读；报告沿用 M-3i 的做法：R-58 的 `listed` 只说明 Jev 选了列出的键，不说明选的就是日记要的那一项，**报告人读逐条对照**。白天长空档照旧只记（R-39、R-46–R-48，`live-plan.md:56`，不改）。
- owner：`diagnose_m3e.py`（三个函数与 `READINGS` 三行、模块说明 M-3j 段）；测试 `test_diagnose_m3e.py` 新类（V-6）。
- 依据：诊断读数，非原创；平地 / 坑底的阈值是取整到层的约定（不影响任何判定），写明供统筹改。

### D-6 判定：J-0–J-16 沿用，不加新判定

- 口径一项不改（同 M-3i 计划 §5.1）。两处**值**随这一版 harness 变、口径不变：J-12 的工具表摘要取冻结时量的新值（诊断按这一版 harness 现算，`diagnose_m3e.py:1111`，不用改代码，只改 `live-plan.md` 里写的数）；J-15 的 tools 部分扫的是这一版两张工具表的全部文字，自然含 D-2 的新句，requests / facts 部分含 D-1 的新句。
- 新读数 R-59–R-61 与 R-30 新列只作读数。
- **查过、不需要新判定的契约**：
  1. “每条 gather 结局都有一行 `npc_gather_end`、码相同”是**产品**的日志契约，产品测试已钉（gather 稿 V-1–V-6、瞄准稿 W-4），harness 不重复判；本轮只在 R-60 对账，对不上记读数并定位。
  2. “切片存在且非空”是产物完整性，不是 harness 契约；按 D-4 第 ③ 条在小规模 i1 之后由统筹核对，缺了就记缺字段、停下查，不作为 J 项。
  3. `out_of_reach` 的判码门槛（`blocked ≥ need`）是产品规则，R-60 只读核对。
- 没有需要统筹另定的新判定。

## 四、流程图

```mermaid
flowchart TD
  subgraph 节点["隔离节点 npcm2b（按检出源码增量重编）"]
    G["Skills.Gather / Expand / DigCell<br/>结局码 done / exhausted / out_of_reach / unreachable"]
    L["Logger info → server-m2b.log（追加）<br/>npc_gather_stand / npc_mine(face, tried) / npc_gather_end / npc_expand"]
    G --> L
  end
  G -->|"桥回码（reason）+ command_id"| H["harness：step、bridge（+command_id，D-4）"]
  H --> W["mind.REASON_WORDS（D-1：out_of_reach 取产品原句）<br/>→ 结局事实 / 推送心智"]
  T["工具表：atoms.json 参数 + en_atoms 译文<br/>+ en_atoms_m3j.json（D-2：gather 末句）"] --> M["表思考 / Jev"]
  W --> M
  D1["驱动 series_m3j.sh：复位、准备之后记 off0；运行后记 off1"] -->|"只读切 (off0, off1]"| S["runs/名/node-npc.log + node-log-slice.json"]
  L -.-> D1
  S --> R["diagnose_m3e.py：R-60 / R-61（按 call= ↔ command_id 定来源）"]
  H --> R2["R-59 slot 级结局；R-30 + frame_in_session（D-3）"]
```

## 五、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；先红后绿；夹具一律从现成代码路径或真实运行产出）

| 编号 | 环节 | 失败模型 | 证伪的断言 | 证据字段 | 步 |
|---|---|---|---|---|---|
| V-1 | 提示词（结局文字） | harness 句子与产品漂移 | 读产品 `mind.ex` 的 `@reason_words` 字面量：共有码逐字相等，例外集合恰为 `{"occupied"}`；`reason_text("out_of_reach")` = 产品句；`result_text` 的 `failed (gather: …)` / `failed (build: …)` 都用它。**改前红**：`out_of_reach` 不等 | 常量、`reason_text` | 1 |
| V-2 | 提示词（措辞） | 新文字带评价词 / 已删措辞 | D-1 新句、D-2 新译文：`candidates.EVALUATION_WORDS`、`report.PLAN_EVALUATION_WORDS` 整词 0，`mind.REMOVED_WORDING` 子串 0 | 常量 | 1 |
| V-3 | 提示词（工具表） | 改了别的工具 / 没换上 | `ATOM_BY_NAME["gather"]["description"]` = 新译文，且只末句与 M-2a 原文不同；其余原子说明与 M-3i 冻结版逐字相同；参数 schema 不变；两表 `strict_problems == []`；表思考摘要变、里思考摘要（量得）写进 README | 工具表、摘要 | 1、2 |
| V-4 | 诊断（R-30） | 会话中开的帧没算或算错 | §三 D-3 的三例：已有三处期望加 `frame_in_session`；补槽会话里写一次性指令、会话结束前开帧 → 1（`new_frame` 0）；会话结束后才开帧 → 0；夹具由 `test_run` 的脚本化闭环产出 | `results` | 1 |
| V-5 | 日志接线（切片与解析） | 字段解析错、来源配错、偏移切错 | 真实产品日志行（D-4 验证 ①）解析出 `call` / `cell` / `eye` / `face` / `tried` / `result` / `cause` 与 `npc_gather_end` 各计数；`bridge` 事件有 `command_id`（假桥回的响应带它时记、不带时 null）；驱动切片：假日志文件追加前后两段，只留 `(off0, off1]` 里四种事件的行，`off1 < off0` 写 STOP | 解析结果、`node-log-slice.json` | 1、2 |
| V-6 | 诊断（R-59–R-61） | 读数算错 | 构造的运行（harness 事件由 `test_run` 闭环产出；日志行以 V-5 的真实行为样、只换成产品能打出的值，不造产品产生不了的组合）：slot 级 gather 四种码各一；expand 内部单格 gather 两次（一次 `out_of_reach` 换下一格）；`dig_cell` 一格经 `+y` 打到；平地（落差 0）与坑底（落差 2 层）各一；一格从所有站位都 `blocked`；没有 `node-npc.log` 的运行 R-60 / R-61 记“无步级日志”、R-59 照算 | `results` | 1 |
| V-7 | 回归 | 改动波及已有判定与读数 | harness 四个测试文件与 scripts 测试全绿；`run.py dry` 三段四项 0；新诊断只读跑 M-3i 六次：J-0–J-16 与 R-1–R-58 与 M-3i `results.json` 逐字相同（R-30 只多一列：补槽 8 / 8 / 4、`frame_in_session` 2）；跑 M-3h + M-3i：R-59 合计 67 / 56 / 7 / 4 | `results.json` 对比 | 2 |

变异（第 1 步各做一次、都要被抓到、sha256 恢复）：V-1 例外集合多放一个码；D-3 的上界改成 MindChanged；D-5 来源连接改用命令次序；平地阈值改成 ≥ 0。

## 六、实施次序

做法同 M-3i（`plan.md`、`live-plan.md`）。**开工前提**：瞄准修法已提交（M-3j 实跑等它，§一 ⑤）；离线第 0–2 步不依赖它，可以先做，但 V-5 的真实日志行与 §三 D-4 的字段以提交后的产品为准，有出入统筹回填本稿。

| 步 | 内容 | 谁 | 测试 / 完成标准 |
|---|---|---|---|
| 0 | 复制 M-3i 冻结版 `harness/`、`configs/`、`scripts/` 到 `.demo/observe/npc-three-loop-m3j-20261130/`（去 `__pycache__`，`runs/` 新建为空），逐文件 sha256 同 M-3i、基线全绿、记指纹 `f745235e04894141`；`steps/brief-common.md`、`plan.md` 照 M-3i 目录改写 | 统筹 | 现有测试全绿 |
| 1 | D-1 措辞与注释；D-2 `en_atoms_m3j.json` 与 `EN_FILES`；D-4 `bridge` 事件 `command_id`、日志解析；D-3 R-30 新列；D-5 R-59–R-61；`harness/README.md` M-3j 节、`diagnose_m3e.py` 模块说明 M-3j 段。V-1–V-6 先红后绿、§五 末的变异；V-5 的真实日志行在 WSL 独立测试库跑现成产品测试拿（只跑、不改 `apps/`；调用照记忆 `wsl-test-invocation`） | 单独代理会话 | V-1–V-6 |
| 2 | 驱动 `series_m3j.sh`（由 `series_m3i.sh` 复制：目录、后缀 `j1` / `j2`、账本名、`FP`，**加 D-4 的切片**；复位、Body profile 核对、场景参数、停止规则仍一字不改，`series_m3i.sh` 删）；账本改名 `spend-ledger-m3j.json`（`config.py` 缺省、`test_run.FormalLimitsTest`）；全量离线：`run.py dry` 三段四项 0、测试循环（`scripts/loop_tests.sh`）与整份 `test_run` 串行多跑几次（M-3i：循环 80 / 80、`test_run` 5 / 5）；V-7（新诊断只读跑 M-3h、M-3i 运行目录）；量两张工具表；重算指纹、**冻结**；实跑计划 `live-plan.md` 并行起草（§2 工具表新值、§5.1 J-12 新值、§5.2 加 R-30 新列与 R-59–R-61 及“单次数取 `runs[名]`”的口径注、P-3 写明驱动只多切片、P-8 写明新表要严格模式收下） | 单独代理会话（续派第 1 步的）；实跑计划同一会话 | 全部 |
| P-4 | 产品提交号：`git log --oneline 3eed8b08..HEAD -- apps/` 记下 `9a2168dd` 与瞄准修法的提交；**`git status --short -- apps/` 为空**（复位按检出源码增量重编，`reset-world-m3c.sh:1-4`，工作树不干净会把未提交改动编进节点）；与 §2 记的提交号一致才开跑 | 统筹 | 记进 `live-plan.md` §2 |
| P-5 | 主机 UDP 与 Tcpip 4266 开始读数（M-3i 末次已知 130673） | 统筹 | 快照 `runs/p5-baseline/`；记录号交驱动 `M3_BASE4266_RECORD` |
| P-8 | 预检：看护下 `run.py precheck --config ../configs/precheck.json`，照驱动读法导出六个凭据变量，**并 `export M3_BASE4266_RECORD=<P-5 的号>`**（直接跑不经驱动时缺省是 129325） | 统筹 | Jev 三问各 200；表思考、里思考各 1 轮（表思考那一轮的 200 = 新工具表被严格模式收下）；两表摘要 = 冻结时量的、`strict_problems` `[]` |
| j1 | 小规模 2 次（pit-1 → walled-1），驱动后缀 `j1` | 统筹起；跑完统筹核对 | J-0–J-16；**D-4 第 ③ 条切片核对**（不过就停，修后新指纹重跑小规模）；R-30 单次数取 `runs[名]` |
| j2 | 其余 4 次（pit-2 → walled-2 → pit-3 → walled-3） | 统筹 | 六次合跑一次诊断 |
| 报告 | 按环节报告（`report/per-link.md`） | 单独代理会话；统筹核对计数与引文 | R-58 人读逐条对照；R-60 / R-61 的异常（`unmatched`、仍 `blocked` 的格）逐条定位到环节 |

场景、次数、上限同 M-3i（`configs/trapped.json`；pit / walled 各 3 次交替；整轮硬上限 15 美元、新账本）。

**要读的**：

| 读数 | M-3i 基线（6 次） | 看什么 |
|---|---|---|
| R-59 slot 级 gather 结局按码 | 第 2 步只读算出（M-3h + M-3i 合计 67：done 56、unreachable 7、exhausted 4） | `out_of_reach` 出现多少、`exhausted` 是否只剩盒里真不够 |
| R-60 步级 gather 结局（来源 × 平地 / 坑底；`blocked` / `need`；站位） | 无（没有步级日志） | 坑底 `out_of_reach` 与平地的比例；expand 内部单格 gather 的结局 |
| R-61 `face=` 分布、`tried=` 平均长度、仍 `blocked` 的格数 | 无 | 瞄准修法救回了多少（面心打到），还剩多少打不到、被什么挡 |
| R-30 + `frame_in_session` | 补槽 8 / 8 / 4、`frame_in_session` 2（第 2 步复算） | 会话里改写成一次性指令的帧 |
| R-58（只记） | 重问 5、一致 4 / 相反 1（人读） | ①定只记读数 |
| 白天长空档（只记） | ≥ 180 分钟 13 段 8,053 分钟 | ①定只记读数 |
| 花费 | 1.66 美元（6 次）+ 预检 0.003 | 整轮硬上限 15 美元 |

## 七、风险与与以往用户决定冲突的事实

1. **`npc_*` 行可能不在 `server-m2b.log`**：节点的 Logger 事件由打日志进程的 group leader 决定落点；桥经 `:erpc` 调的代码，日志会转发回桥、进 `bridge-stderr.log`（M-2b README `:191-192`；M-3i 每次运行的 `bridge-stderr.log` 里有 6 行 `[info] voxel_source_return`、`npc_` 0 行）。技能在受控 Body 的进程里跑，Body 由短命隐藏节点经 `rpc-m2b.sh` 起；统筹已核实输出在 `server-m2b.log`，但 M-3i 没有 `npc_*` 的实跑行可对照。对策：诊断同时扫 `bridge-stderr.log` 里的四种事件（已在运行目录，只读），两处行数分别出在 R-60；D-4 第 ③ 条在 i1 之后核对，gather step 有、两处都 0 行就停。
2. **瞄准实施与本稿字段有出入**：`face=` / `tried=` 的写法、字段次序以提交后的产品为准；解析按“键=值”切分、不依赖次序；出入由统筹回填本稿与 V-5 夹具。
3. **日志量**：坑底整盒被挡时一次 gather 可达数百行 `npc_mine`，瞄准修法后每格最多多 3 次探测（瞄准稿 §七 第 2 条）。切片只留四种事件；量记在 `node-log-slice.json`，不预先降级。
4. **新句同时作用于 build**（D-1）：build 的 `out_of_reach` 结局文字也变；与产品一致（gather 稿 §七 第 1 条），读数 R-59 按 build / gather 分开计新句出现次数。
5. **工具表变了，严格模式要重新收下**：预检表思考那一轮 400 即 harness 缺陷，修后新指纹（同 M-3i P-8 末句）。
6. **小规模两次合算**：R-30 等 `read` 读数的 `all` 是诊断时传入的全部运行之和；小规模两次一起诊断时 `all` 是两次合计，单次数一律取 `runs[名]`（§三 D-3）。
7. **R-58 的 `listed`** 只说明 Jev 选了列出的键，不说明选的就是日记要的那一项；报告人读逐条对照（同 M-3i 报告 §3）。
8. **文件行尾**：决策稿、`plan.md`、`live-plan.md` 是 LF；`config.py`、`render.py`、`decide.py`、`outer.py`、`harness/README.md` 等是 CRLF。改前先看行尾，照原样写（`mind.py`、`formats.py`、`bridge.py`、`logschema.py`、`diagnose_m3e.py`、驱动在改前各查一次）。
9. **复位重编用检出源码**：P-4 要求 `apps/` 工作树干净；起草结束时 `apps/npc_server/` 下 7 个文件有未提交改动（`gather.ex`、`world_request.ex`、`dig_cell.ex`、`route.ex`、README 与两个测试；另一会话实施瞄准中）。
10. **与以往用户决定冲突的事实**：
    - 2026-11-19 用户定“都按建议做”（[长任务稿](2026-11-19-npc-long-task-loop-decision.md) 第 300、302 行）：② 失败原因码改成直白英文，**改前后各做一次请求数封顶的离线对照**。D-1 改 harness 的 `out_of_reach` 句子、D-2 改 gather 说明，本稿**没有安排离线对照**。建议同 gather 稿 §七 第 6 条的统筹定：**不做**——11-19 的对照是那一次成批改写全部原因码时定的；这次是照产品已定的一句逐字跟进、加一句译文；用户 2026-11-15 同意的工作纪律第 1 条（[协调稿](2026-11-11-npc-coordination.md) 第 407-408 行）“离线测量只为一个结构决定服务”，这里没有要它决定的结构问题。效果看本轮读数（R-59）。**交统筹定。**
    - 查过、不冲突：2026-11-12 进度页“事件用标准描述：每一种事件对应一句固定、精确的写法，不临场措辞，不把不同的事写成同一个词。”（[进度页](2026-11-12-npc-progress.html) 第 621 行，用户）——build 与 gather 的 `out_of_reach` 是同一个码、同一个意思（gather 稿 D-2 第 1 条），共用一句不违反；M-3i 稿 §九 12:45Z ①（写入前后一致只记读数）、③（白天长空档仍不处理）——本稿不改这两处、只读；M-3f 起“表思考每次会话轮数用户定过不动”（M-3i 计划 §2.1）——不改。
    - 另记一条（不是冲突）：R-30 加列在 M-3i 报告 §9 第 2 条里写的是“要不要加，要用户定”，用户 12:45Z 三问没有包含它，是统筹定的（M-3i 稿 §九 12:45Z 末句）。本稿照统筹定实施；它只是诊断口径。
    - 查过的稿（`docs/10-active/cross-cutting/*npc*`，不含本稿，47 份；按“用户”与“措辞 / 工具表 / R-30 / 读数 / 原因码 / 英文 / 日志”同行 grep，再逐条读相关段）：`2026-09-21-npc-unified-interface-design`、`2026-09-22-npc-context-memory-contract`、`2026-09-22-npc-skills-validation`、`2026-10-06-npc-runtime-review-fixes`、`2026-10-08-npc-placement-phase`、`2026-10-09-npc-handoff`、`2026-10-11-npc-autonomy`、`2026-10-11-npc-dialogue`、`2026-10-11-npc-life-loop`、`2026-10-11-npc-long-horizon`、`2026-10-11-npc-next-session`、`2026-10-12-npc-server-extraction`、`2026-10-29-npc-motion-hast-sec-evaluation`、`2026-11-10-npc-utility-selector`、`2026-11-11-npc-coordination`、`2026-11-11-npc-jev-decision-research`、`2026-11-12-npc-architecture-overview`（.md / .html）、`2026-11-12-npc-progress.html`、`2026-11-13-npc-mind-content-spec`、`2026-11-13-npc-planning-reflection-borrowing`、`2026-11-14-npc-day-plan-decision`、`2026-11-15-npc-day-plan-implementation`、`2026-11-16-npc-hindsight-recall-isolation-decision`、`2026-11-18-npc-dialogue-lane-decision`、`2026-11-18-npc-full-capability-coverage-decision`、`2026-11-18-npc-http-client-finch-decision`、`2026-11-18-npc-scale-and-qinglan-entry-decision`、`2026-11-18-npc-skill-learning-decision`、`2026-11-18-npc-spend-budget-decision`、`2026-11-19-npc-long-task-loop-decision`、`2026-11-21-npc-generic-mind-decision`、`2026-11-23-npc-flow-diagrams.html`、`2026-11-23-npc-three-loop-framework-decision`、`2026-11-23-npc-three-loop-interactive.html`、`2026-11-24-npc-route-and-teleport-decision`、`2026-11-25-npc-four-layer-framework-decision`、`2026-11-25-npc-intention-graph-decision`、`2026-11-25-npc-m3e-timeliness-and-way-sources-appendix`、`2026-11-25-npc-m3e-timeliness-and-way-sources-decision`、`2026-11-25-npc-output-constraint-sections`、`2026-11-27-npc-m3f-idle-thinking-and-value-sources-decision`、`2026-11-28-npc-m3g-idle-wait-facts-and-noted-durations-decision`、`2026-11-29-npc-m3h-noted-sources-and-survey-reach-facts-decision`、`2026-11-30-npc-gather-aim-face-centers-decision`、`2026-11-30-npc-gather-out-of-reach-decision`、`2026-11-30-npc-m3i-slot-open-write-hint-decision`。

**依据（AGENTS §2.2 第 8 条）**：本稿是接线与诊断——D-1 / D-2 照产品已定的文字跟进（单一事实源），D-3–D-5 是诊断口径与日志接线，沿用本仓已有做法（`read` 读数、驱动看护、复位脚本的偏移读法）。没有实质性技术选型，**原创决策：否**。需要依据而只能自定的只有两处约定：平地 / 坑底按 0.5 m 取整到层（D-5）、切片按字节偏移不按时间（D-4，理由已写）。

## 八、对现行文档的回填清单（实施后由统筹改；只加注、原文保留）

1. M-3i 稿 §九 末条之后：加注本稿链接。
2. gather 稿 §八 第 2 条五个子项：逐项加注落在本稿哪里——措辞对齐（D-1，结论：逐字取产品句、加防漂移测试）、工具表摘要（D-2，结论：harness 存的是译文副本、不会自己变，本轮跟进末句并重新冻结）、`harness/README.md:398-399` 那句（第 1 步改：产品对采石盒仍只约束到 look 上限，到过站位仍打不到时以 `out_of_reach` 结束）、Logger 落点（D-4、§七 第 1 条）、按码计数（R-59、R-60）。
3. 瞄准稿 §八 第 2 条：加注 R-61 即“面心打到 / 仍被挡 / 平均探测次数”三项；第二子项的对照只能比 slot 级（R-59）；第三子项“工具表摘要不受影响”加注“只对瞄准这一步成立，gather 稿那一步的 definition 改动由本稿 D-2 跟进”。
4. harness 副本 `mind.py` / `formats.py` 注释、`harness/README.md` M-3j 节、`diagnose_m3e.py` 模块说明（第 1 步做）。

## 九、进度

- 2026-11-30：本稿起草（单独代理会话；只读 `AGENTS.md`、M-3i 稿与 `plan.md` / `live-plan.md` / `per-link.md`、gather 稿与瞄准稿、M-3i harness 与 scripts、M-3c 桥与复位脚本、产品 `gather.ex` / `expand.ex` / `mind.ex` / `skills.ex` 与 `config/`；未改代码、未建 M-3j 目录、未跑任何东西、未提交）。要统筹定的：§七 第 10 条（D-1 / D-2 不做离线对照）。交统筹核对，再交用户看。
- 2026-11-30T16:15Z：统筹核对：`bridge.exs:846` 只回码、`formats.py:56-57` 的 `ATOMS_FILE` / `EN_FILES`、M-2a `en_atoms.json:22` gather 末句仍是改前的、产品 `gather.ex` 新 description（`9a2168dd`）与 `mind.ex:290-297` 措辞表，都与稿相符；D-2 译文与产品中文逐句对应。起草留的一条统筹定：D-1 / D-2 **不做**改前后离线对照（同 gather 稿 §七 第 6 条先例：只逐字跟进产品已定的一句，效果看本轮读数）。M-3j 实跑等瞄准修法提交后再开；离线第 0–2 步可先做。交用户看。
- 2026-11-30T16:43Z：回填（瞄准修法已提交）：产品另改了 `dig_cell` definition（瞄准稿 §九 末条），D-2 的 `en_atoms_m3j.json` 除 gather 外再覆盖 `dig_cell` 一条（照 `en_atoms_u31.json:4` 原文，只把 “it probes from my eyes to the cell's centre, and if what is hit is exactly that natural macro cell” 与 blocked 一句按产品新句改），表思考摘要随之变；`npc_mine` 实际字段与 D-4 所写一致（`call= cell= eye= face= aim= distance= tried= result= cause=`）。
- 2026-11-30T17:49Z：**离线第 0–2 步完成，harness 冻结 `bc63c5035c542499`**（第 0 步统筹；第 1–2 步与实跑计划一个单独代理会话，`.demo/observe/npc-three-loop-m3j-20261130/`）。统筹核对：测试全 OK（test_m3 125、test_slot_think 154、test_decide 168、test_run 84、scripts 诊断 159 等），循环 80 / 80、`test_run` 串行 5 / 5，dry 三段四项 0；V-7 复算 R-59 67（done 56 / unreachable 7 / exhausted 4）、R-30 补槽 8 / 8 / 4 与 `frame_in_session` 2，其余与 M-3i 相同。**更正 D-2 第 3–4 条与 §七 第 5 条**：原子说明不在工具表里，而在推送心智末尾的原子一区，量得两张工具表与 M-3i 逐字相同（表思考 17 种 65,654 字符 `5bf4dc241dd35695`、里思考 2,040 `df9a9f55a1d0df3a`），J-12 沿用 M-3i 值；新说明照样进表思考用户消息。**另记**：harness 原子表没有 `expand`，R-60 / R-61 的“expand 内部”来源这一轮出不来。**统筹补**：隔离节点日志行带控制台颜色码（`ESC[22m … ESC[0m` 与行尾回车，只读看 `server-m2b.log` 实见；节点内 `npc_*` 行确实落在这个文件），会粘进最后一个字段；在诊断读入边界去掉（`diagnose_m3e.CONSOLE_CODES`），切片保留原样，加用例先红后绿。其余待定统筹定，见 `plan.md` §4。下一步 P-4 / P-5 / P-8 预检与小规模 j1。
- 2026-11-30T23:25Z：用户回“开跑”。P-4、P-5（Windows UDP 101、WSL 4、4266 仍 130673）、P-8 预检（Jev 三问各 200、表 / 里思考各 1 轮、两表摘要 = 冻结值、严格模式无问题、0.0064 美元）通过；小规模 j1（pit-1 → walled-1）起。
- 2026-12-01T02:35Z：小规模 j1 跑完（pit-1 0.2469、walled-1 0.162 美元，看护都 DONE rc=0 stop=[]），两次合跑诊断 J-0–J-16 成立（J-9 无读数）、缺字段 0、R-45 不一致 0；**P-10 切片核对通过**（`npc_gather_end` 条数 = gather step，`unmatched` 空、码序一致、字段无控制码）。读数：gather 11 次 done 10、unreachable 1，`npc_mine` 33 行全 `face=center`，面心救回 0、`out_of_reach` 0。系列末复位完成后起 j2（pit-2 → walled-2 → pit-3 → walled-3）。
- 2026-12-01T08:50Z：**M-3j 实跑 6 次跑完**（j1 + j2，冻结 `bc63c5035c542499`，6 次都停在墙钟，看护都 DONE rc=0 stop=[]，作废 0，Tcpip 4266 无新记录）。六次合跑诊断：J-0–J-16 全部成立，缺字段 0，R-45 不一致 0；闭环链 pit-3 33 / 35、walled-3 18 / 22（broken_at 空，待报告查）。R-59：gather 35 次 done 29、unreachable 5、**out_of_reach 1**（walled-3，坑底 3 层，blocked 24 ≥ need 8；结局句进表思考 15 次、Jev 10 次）、exhausted 0。R-61：`npc_mine` 200 行，**面心救回 1 格**（pit-3，经 `+z`），仍被挡 29 格（g0 25、g2 4）。P-10 六次切片都对得上（`unmatched` 空、码序一致）。账本 1.4706 美元（R-37 复算 1.2449，差额待报告查）+ 预检 0.0064。按环节报告交单独代理会话。
- 2026-12-01T09:00Z：按环节报告写成（`.demo/observe/npc-three-loop-m3j-20261130/report/per-link.md`，246 行），统筹抽查引文与计数。要点：J-0–J-16 全部成立；闭环链未全的 6 条都是墙钟截断，不是断点；账本与复算差 0.2257 美元来自账本按高峰价计、复算分时段（M-3i 同）。**首次 `out_of_reach`**（walled-3）：盒是模型自己选的、压在 4 层覆土下，只算距离没算挡线；读到结局句后推理写出 “the cells above … block the line”、想先挖覆土，会话被墙钟截断。**面心救回 1 格**（pit-3）；同次仍被挡 4 格是 NPC 自己 07:59 造的小屋（instance [202,0]）压在上面，瞄准次序按稿。unreachable 5 次里 4 次是开局在坑底去取地表料。R-58 重问 4 次全与日记一致。**新发现**：对已是空气的格 `dig_cell` 回 `blocked`（pit-1，射线越过空格命中背后的格），统筹从步级日志核实。给下一轮的候选交用户定。**M-3j 实跑结束**。
- 2026-12-01T09:04Z：用户定 M-3j 之后（统筹列四问与建议）：①对空气格 `dig_cell` 回 `blocked`：**先只读查机理与修法方向**，再报用户定（建议项）；②站位走不到的原因字段：**先不补**、再看几轮（建议项）；③`out_of_reach` 之后的取料：**不改**、下一轮接着看（建议项）；④白天长空档（≥180 分钟 13 段 7,738 分钟，与 M-3i 同形）：**开始处理**（用户改了以前“不处理”的决定）——统筹另起决策稿，先查清机理与以往决定、列修法选项交用户定。
- 2026-12-01T09:10Z：对空气格 `dig_cell` 回 `blocked` 只读查完（单独代理会话，`.demo/observe/npc-three-loop-m3j-20261130/report/dig-air-cell.md`，50 行），统筹核对代码：`dig_cell.ex:63-66` 不判空直接调 `Gather.mine/3`，射线越过空格命中背后的格 → `blocked`；gather 候选来自 `look` 已排除空气（`gather.ex:144-151`），expand 平整对空气判 `:keep`（`expand.ex:622-627`），只有 `dig_cell` 会走到。M-3h / M-3i / M-3j 共 3 次 `dig_cell blocked`，3 次都是对本运行早先挖掉的格再挖（M-3j 1 次步级日志实证），没有一次真被挡。成因：模型用会话开始前的旧路线另建指令，之前那条挖掉这格的结局事实没进那次会话。修法选项 ①a 先 look、已空回 done 带 `already_air`（与路线稿 U-32“敲到成空气为止”一致）/ ①b 回新码 / ② `mine/3` 判空（重复校验，不建议）/ ③只改说明（不建议），建议 ①a；与以往用户决定冲突：无。交用户定。
- 2026-12-01T09:28Z：用户定：空气格 `dig_cell` 取 **①a**（先 look、已是空气回 done 带 `already_air`），统筹另写产品决策稿、用户看过再实施；白天长空档取 ③ + ⑤、先离线重放证伪（见 [白天长空档稿](2026-12-01-npc-daytime-gap-decision.md) §九）。
- 2026-12-01T10:42Z：空气格 `dig_cell` ①a 产品决策稿与实施已完成（见 [dig_cell 空气格决策稿](2026-12-01-npc-dig-cell-air-decision.md)）；下一轮 M-3k 跟进英文原子说明与 `npc_dig_cell` 切片白名单。
