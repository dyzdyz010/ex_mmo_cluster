# NPC 下一轮（M-3i）：补槽消息写明“我写进心智的，重问这一槽时会被读到”（2026-11-30）

> 状态：**实跑结束**（冻结 `f745235e04894141`，6 次，J-0–J-16 成立、J-9 无读数）；按环节报告写成；下一轮候选交用户定。统筹定（非原创决策）。用户 2026-11-30T02:13Z 定了这一轮只做这一项（§一）；本稿补核实、写法、测试矩阵与次序。决策项 D-1。
> 上一轮：M-3h（[决策稿](2026-11-29-npc-m3h-noted-sources-and-survey-reach-facts-decision.md)，§十二 末条记用户定 M-3i）；总框架稿 [2026-11-25-npc-four-layer-framework-decision.md](2026-11-25-npc-four-layer-framework-decision.md) §3.5 `slot_open`。
> 证据：M-3h 实跑按环节报告 `.demo/observe/npc-three-loop-m3h-20261129/report/per-link.md` §4.1、§4.2、§9 第 1、2 条（不进 git，路径相对仓库根）。

## 一、起因与用户的决定

**起因（M-3h 实跑 6 次，冻结指纹 `c424aa2a33914403`）**：J-0–J-16 全部成立；补槽 9 次、会话收下 8、改了心智 8、**之后有新帧 0**（M-3g 10 / 9 / 1）。断点在模型一半（`per-link.md` §4.1）：

- 模型要的值本来就在列出的候选里，只在回答里说了、没写进心智：pit-3 outer8 r2 seq 1052 要的回程点 “the middle of the stone pile beside my plot” 正是 Jev 没选的 v4；pit-2 outer12 r1 seq 893 要的 10080 秒也在列表里，“Likely the intended action: just state the choice in my reply.”，重问时 Jev 看到的心智与候选与上一次相同，又答 none_fits（seq 903）→ `slot_unfilled`（seq 908）。
- 模型找不到交回取值的路：pit-3 outer8 r1 seq 1049 “I can't directly set the value”；pit-1 outer19 r2 seq 1446 “I can't directly supply values to the plan item”，改写成一次性指令。补槽会话里 `note_source` / `note_region` 都是 0。
- 补槽消息只陈述已选的值、列出的候选与 “I chose none of them.”（`harness/outer.py` `slot_facts`），没说写进心智的东西重问时会被读到。

**用户的决定**（2026-11-30T02:13Z，统筹按报告 §9 列三问与建议，用户三问都选建议项）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ① | 补槽消息写一句（报告 §9 第 1、2 条）：只改提示词，写明“我写进心智的，重问这一槽时会被读到”，配一个例子（记下要哪一项及理由、或记一处料源 / 区域）；仍由 Jev 选，不加新原子 | D-1 |
| ② | 白天长空档仍不处理，只记读数（报告 §9 第 4 条） | 不做 |
| ③ | D-1、D-4 第 1 条（M-3h）不另造远处料场场景，等自然出现（报告 §9 第 3 条） | 不做 |
| ④ | 一次性指令里的等待、里思考认识超长照旧不做 | 不做 |

## 二、目标与范围

- **目标**：补槽会话的模型知道，它写进心智的东西（日记一行、记下的料源或区域）在这一槽重问时会被 Jev 读到，选值仍在当时列出的候选里由 Jev 做。
- **范围**：harness（`.demo/observe/npc-three-loop-m3i-20261130/`，由 M-3h 冻结版复制；M-3h 目录冻结不动）里 `outer.slot_facts` 的一句、测试与诊断读数；不改 `apps/`、协议、桥、契约、工具表。
- **不在范围**：②–④；开放槽（没有语义类型、0 候选）的补槽消息（§三 核实第 3 条）；新原子、Jev 问法、`slot_open` 每槽一次的规则。

## 三、决策项

代码引用指 M-3h 冻结版 `.demo/observe/npc-three-loop-m3h-20261129/harness/`（指纹 `c424aa2a33914403`）。

### D-1 补槽消息末尾写一句：写进心智的，重问这一槽时会被读到

- **核实“会被读到”对 Jev 成立**（起草前查，handoff 要求）：
  1. 重问同一槽走 `decide._slot`（`decide.py:408-437`），Jev 的 `state` 是 `self.render.mind(snap, now)` 加槽事实，即**完整推送心智**，取重问那一刻的快照。
  2. `render.mind`（`render.py:203-227`）含“我知道的区域”（命名区域不截）、“我记下的料源”（有就出、不截）、“My journal (written by me)”（显示最近 `max_journal = 24` 条，补槽会话刚写的那条是最新的，一定在）、日程与待办。所以补槽会话写的日记、`note_source`、`note_region` 在重问时都在 Jev 的心智里；补槽会话的**回答文字**不进心智（这正是 pit-2 的断点）。
  3. **开放槽不成立**：类型 `open` 的槽列举器总给 0 个，重问时 `decide._slot` 直接走 `_none_fits`（`decide.py:427-428`），这一槽已请过 → 作废帧、写 `slot_unfilled`（`decide.py:543-549`），**不问 Jev**。这一句只加在列出了候选的分支；0 列出的那一句（`outer.py:142-143`）逐字不动。M-3h 9 次补槽里开放槽 2 次（pit-1 think21、walled-2 think12）。
- **定了什么**：
  1. `outer` 加常量（英文、第一人称，同补槽消息的口吻）：
     `SLOT_ASKED_AGAIN = "When {} is chosen again, it is chosen from the values listed then, and what I write in my mind now is read: for example, a journal line saying which listed value I want and why, or a source or an area I note down."`（填槽名 `req.slot`）
  2. `slot_facts` 列出了候选的分支：在 “I chose none of them.” 之后接一个空格与这一句；“I chose none of them.” 保留（`fakes.py:178` 按它认补槽消息，不改）。之后照旧接 `think.USER_TAIL`。
  3. 写法照“提示词要简单”：写了输出什么（写进心智的：日记一行、料源、区域）、为了什么（重问时被读到、仍从列出的值里选）、一个例子；不写“不能直接交值”一类防御条款，不点名工具（工具表里已有 `write_journal`、`note_source`、`note_region`）。
  4. 不改：Jev 问法与选项、`slot_open` 每槽一次、工具表与契约（表思考工具表摘要 `5bf4dc241dd35695`、里思考 `df9a9f55a1d0df3a`、`contract_sha` `9962e05a46b96130` 都不变）。
- owner 模块：`outer`（常量与 `slot_facts`、模块说明）；`harness/README.md` 的 M-3i 节。
- 可观测面：`deepseek.request` 里补槽会话最后一条用户消息原文；`session_end.accepted`；之后 `jev.request` 的 `state`（重问时看得到写下的那行）。诊断加一项读数（§六）。不加日志字段。
- 依据：提示词措辞修正，不是 AGENTS §2.2 第 8 条所指的实质性技术决策；“会被读到”按代码核实（上面 1–3），不靠推断；取法依用户口径“提示词要简单”。
- 原创决策：否。

## 四、流程图

```mermaid
flowchart TD
  J{"Jev：参数槽（列出的候选 + none_fits）"} -->|none_fits，这一槽没请过| O["slot_open：补槽消息<br/>已选的值、列出的候选、I chose none of them.<br/>+ D-1 一句：重问时写进心智的会被读到"]
  O --> T["表思考：写日记一行 / note_source / note_region（或改条目）"]
  T --> M["推送心智（日记、记下的料源与区域）"]
  M --> R{"重问同一槽：Jev 读完整推送心智"}
  R -->|选列出的键| B["bind → 帧继续"]
  R -->|none_fits，已请过| U["slot_unfilled：造不出帧"]
  K["开放槽（0 候选）"] -->|重问不问 Jev| U
```

## 五、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；夹具一律从现成代码路径产出）

| 编号 | 环节 | 失败模型 | 证伪的断言 | 证据字段 | 步 |
|---|---|---|---|---|---|
| V-1 | 提示词（补槽消息） | 句子没加 / 加错分支 | 列出了候选的补槽消息逐字 = 冻结版原文 + “ ” + 填好槽名的新句，后接 `USER_TAIL`；0 列出（开放槽）那一条与冻结版逐字相同 | 用户消息原文 | 1 |
| V-2 | 提示词（措辞） | 带评价词 / 已删措辞 | 新句 `candidates.EVALUATION_WORDS`、`report.PLAN_EVALUATION_WORDS` 整词 0，`mind.REMOVED_WORDING` 子串 0 | 常量 | 1 |
| V-3 | 记忆 → Jev（闭环，`LoopTest`，fakes） | 写了但重问时 Jev 看不到 | 某槽 none_fits → `slot_open` → 假表思考写一行日记 → 重问同一槽：Jev 的 `state` 含那行日记、选项与第一次相同 → 假 Jev 选列出的键 → 帧绑定完、跑到终态；现有补槽闭环（假表思考 `note_region`）照旧绿 | `jev.request`、`frame` | 1 |
| V-4 | 工具表与契约 | 波及工具表 / 契约 | 两表摘要与 `contract_sha` 同冻结版；`strict_problems == []` | 摘要 | 1、2 |
| V-5 | 诊断脚本 | 读数算错 | 构造的日志：补槽会话写日记 / `note_source` / `note_region` / 什么都不写各一例，重问时 Jev 选列出的 / none_fits / 没重问（开放槽、条目已关）各一例 | 诊断输出 | 1 |

## 六、实施次序

做法同 M-3h §八，步子并大（改动只一处）：

| 步 | 内容 | 谁 | 测试 |
|---|---|---|---|
| 0 | 复制 M-3h 冻结版 `harness/`、`configs/`、`scripts/`（去 `__pycache__`，`runs/` 新建为空），基线全绿、记指纹；`steps/verify.sh`、`steps/brief-common.md`、`plan.md` 照 M-3h 目录改写 | 统筹 | 现有测试 |
| 1 | D-1 的常量与 `slot_facts`、模块说明与 README M-3i 节；V-1–V-5；诊断读数 R-58（下表） | 单独代理会话 | V-1–V-5 |
| 2 | 全量离线：`run.py dry` 三段四项 0；测试循环、整份 `test_run` 串行多跑几次；量工具表（应不变）；账本改名 `spend-ledger-m3i.json`；驱动 `series_m3i.sh`（由 `series_m3h.sh` 复制，改路径与 FP，删旧的）；重算指纹、冻结。实跑计划并行起草 | 单独代理会话；实跑计划另起 | 全部 |

之后：预检、小规模 2 次（pit-1、walled-1）、其余 4 次、按环节报告。场景、次数、上限同 M-3h（`configs/trapped.json`；pit / walled 各 3 次）；判定沿用 J-0–J-16，J-15 的扫描含新句。

**要读的**：

| 读数 | M-3h 基线（6 次） | 看什么 |
|---|---|---|
| R-30 补槽：会话收下 / 改了心智 / 之后有新帧 | 9 / 8 / 0（M-3g 10 / 9 / 1） | D-1 要动的那一环 |
| R-58（新）补槽会话里写进心智的种类（日记 / `note_source` / `note_region` / 改条目 / 无）；重问同一槽时 Jev 的答（选列出的 / none_fits / 没重问及原因） | 日记与改条目未单列；`note_source` / `note_region` 0；重问后 none_fits 1（pit-2 seq 903） | 模型写不写、Jev 读了选不选 |
| 补槽会话改写成一次性指令的次数（人读推理里有没有“找不到交值的办法”） | 4；3 段原文 | 断点还在不在 |
| none_fits 合计与按类型；`slot_unfilled` | 10 / 158；1 | 不承诺 |
| 白天长空档、D-1 / D-4 第 1 条（M-3h）读数（只记） | 13 段 7,878 分钟；0；0 | 不挡 |
| 花费 | 1.61 美元（6 次） | 整轮硬上限 15 美元、新账本 |

## 七、风险

1. 模型写了日记，Jev 重问时仍 none_fits：Jev 读不读得进日记只能看读数（R-58）；不为此改 Jev 问法（不在用户定的范围）。
2. 开放槽补槽不受益：重问不问 Jev（§三 核实第 3 条），本轮不处理，读数里单列。
3. 句子只出现在补槽消息里，不改系统提示词，别的会话写日记的量不应变；读数看日记条数是否异常上涨。
4. 日记只显示最近 24 条：补槽会话写的那条是最新的，重问时一定在；同一会话写超过 24 条的情形不处理。

## 八、对现行文档的回填清单（实施后由统筹改；只加注、原文保留）

1. 总框架稿 §3.5 `slot_open`：加注“M-3i：补槽消息写明写进心智的会在重问时被读到（列出了候选的槽；开放槽重问不问 Jev）”。
2. M-3h 稿 §十二 末条之后：加注本稿链接。
3. harness 副本 `outer.py` 模块说明与 `harness/README.md` 的 M-3i 节（第 1 步做）。

## 九、进度

- 2026-11-30T02:13Z：用户定这一轮只做补槽消息写一句（§一；M-3h 稿 §十二 末条）。
- 2026-11-30T02:17Z（第十七个统筹会话）：接手；起草前核实 Jev 参数槽问法的 `state` 是完整推送心智（日记最近 24 条、记下的料源与区域），“会被读到”对列出了候选的槽成立；开放槽重问不问 Jev，不加这一句。本稿统筹自写、非原创，统筹定。
- 2026-11-30T02:20Z：第 0 步（统筹）：M-3h 冻结版 61 个文件逐个 sha256 相同，指纹 `c424aa2a33914403`，基线全绿（harness 121 / 152 / 168 / 82；scripts 148 / 101 / 14 / 19）。用户答本周额度仍偏紧、步子切大：第 2 步与实跑计划续派第 1 步的会话，不另起。
- 2026-11-30T02:43Z：第 1 步完成（单独代理会话）：`outer.SLOT_ASKED_AGAIN` 与 `slot_facts`（只在列出了候选的分支）、闭环 V-3（假表思考补槽时写一行日记，重问时 Jev 的 state 含它、选列出的键、帧跑到终态）、读数 R-58；V-1–V-5 先红后绿，变异 4 处。统筹核对文件、diff 与全部测试；工具表摘要与 `contract_sha` 不变；指纹 `17d975f514dd0e12`。待统筹定 4 条都认可（记 `plan.md` §4）。
- 2026-11-30T03:05Z：**离线实施结束，harness 冻结 `f745235e04894141`**（第 2 步，续派第 1 步的会话：账本改名、dry 三段四项 0、测试循环 80 / 80、`test_run` 串行 5 / 5、工具表与 M-3h 相同、驱动 `series_m3i.sh`）；实跑计划 `.demo/observe/npc-three-loop-m3i-20261130/live-plan.md`（不进 git）写定。统筹核对 diff 与全部测试。
- 2026-11-30T03:14Z：P-4、P-5（Windows UDP 107 行、WSL 36、4266 仍 130444）、P-8 预检（Jev 三问各 200、两表摘要同冻结、0.0033 美元）通过；小规模 i1（pit-1 → walled-1）起。
- 2026-11-30T06:19Z：小规模 i1（pit-1、walled-1）跑完、系列末复位 ok：J-0–J-16 成立（J-9 无读数），闭环链 49 / 49；R-58 补槽 3 次，会话都写了日记与 `note_region`，重问 2 次 Jev 都选列出的（state 含日记），没重问 1 次（改写一次性指令、帧作废）；R-30 补槽 3 / 3 / 2（M-3h 9 / 8 / 0）；账本 0.52 美元。其余 4 次（i2）起。
- 2026-11-30T12:30Z：**M-3i 实跑 6 次跑完**（i1 + i2，冻结 `f745235e04894141`，6 次都停在墙钟，作废 0）：J-0–J-16 成立（J-9 六次无读数），缺字段 0。R-30 补槽 8 / 8 / 5（M-3h 9 / 8 / 0）；R-58 重问 5 次都选列出的、state 都含日记，统筹逐条人读：与日记要的一致 4、相反 1（pit-2 选了同一会话记下的石盆），没重问 3（会话改写条目、帧作废）。账本 1.66 美元 + 预检 0.003。本线 UDP 0；Tcpip 4266 新记录 130673（walled-2 运行中，快照显示前 25 名无 python、本线 0，只记录）。按环节报告交单独代理会话。
- 2026-11-30T12:50Z：按环节报告 `.demo/observe/npc-three-loop-m3i-20261130/report/per-link.md` 写成（单独代理会话，181 行），统筹核对计数与引文。**更正**上一条：R-30 补槽是 **8 / 8 / 4**（统筹加总时把小规模两次合算的新帧 2 当成 walled-1 一次的数），不是 8 / 8 / 5。要点：重问 5 次、Jev 选的与日记要的一致 4、相反 1（pit-2 同一会话为“以后避开”记了石盆区域，Jev 选了它）；补槽会话里“找不到交值的办法”一类推理 0（M-3h 3 段）；开放槽补槽 0；白天长空档 13 段 8,053 分钟；pit-2 c69 盒子四格都在却 gather `exhausted`（未查）。**M-3i 实跑结束**。
- 2026-11-30T12:45Z：用户定 M-3i 之后做哪几条（统筹按报告 §9 列三问与建议，用户三问都选建议项）：①补槽会话里写进心智的东西前后一致（报告 §9 第 1 条）**暂不做、只记读数**（5 次重问里 1 次）；②取料列举数得到格、取时 `exhausted`（报告 §9 第 3 条，M-3i pit-2 c69、M-3h pit-3 c53）**只读查清原因**，不改代码，查出产品缺陷再报用户定；③白天长空档（报告 §9 第 4 条，重提）**仍不处理、只记读数**。统筹定：R-30 加一列“会话进行中开的帧”（报告 §9 第 2 条，诊断口径，下一轮实施时做）。
- 2026-11-30T12:52Z：gather `exhausted` 只读查完（单独代理会话，`.demo/observe/npc-three-loop-m3i-20261130/report/gather-exhausted.md`，66 行），统筹核对：`apps/npc_server/lib/npc_server/skills/gather.ex:169-173`、`:190-196` 把“到过站位但所有候选格都打不到（blocked）”收成 `exhausted`，与给模型的说明（`:52`“盒里不够时 exhausted”）不符；两案结束位置（M-3i pit-2 seq 1805 y≈512.9、M-3h pit-3 seq 1103 y≈512.7）都在沟沿、盒子在 y=502 / ≈500，超出模块说明 `:31` 的“深度不超过 1 层”作者保证，余额不变、挖掉 0 格。结论：产品缺陷（违反 AGENTS §2 第 8 条显式失败），叠加列举只数地表格、不看能不能够着的口径不一致。怎么修交用户定。
