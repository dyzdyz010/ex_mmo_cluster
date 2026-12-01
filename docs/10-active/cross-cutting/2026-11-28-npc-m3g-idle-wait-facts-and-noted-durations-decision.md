# NPC 下一轮（M-3g）：交 Jev 判的事实旁写明下一条何时开始，duration 多一种表思考记下的候选（2026-11-28）

> 状态：离线实施完成，harness 冻结 `48e7a2a8c760cb27`（2026-11-28T09:05Z），实跑准备中。用户 2026-11-28 看过 §五 O-1、定为“待办结构加一个必填的时长字段”（§一 末行、D-3），本稿据此改写 D-3–D-5 与相关表。决策项 D-0–D-5；用户定的部分见 §一，稿子只补实施细节、依据、测试矩阵与次序。
> 上一轮：M-3f（[决策稿](2026-11-27-npc-m3f-idle-thinking-and-value-sources-decision.md)）；总框架稿 [2026-11-25-npc-four-layer-framework-decision.md](2026-11-25-npc-four-layer-framework-decision.md)；
> 证据：M-3f 实跑按环节报告 `.demo/observe/npc-three-loop-m3f-20261127/report/per-link.md`；分稿 `.demo/observe/npc-three-loop-m3f-20261127/steps/m3g-part-{a,b}.md`（都不进 git，路径相对仓库根）。

## 一、起因与用户的决定

**起因（M-3f 实跑 6 次，冻结指纹 `72642b78332a392d`）**：判定 J-0–J-16 全部成立，harness 各环节照契约；断点都在“会话之后改心智、开新帧”这一半（`per-link.md` §2）：

- 停在墙钟的五次，每个游戏日白天有 8.6–12.7 游戏小时只在等到点，共 9,751 游戏分钟：计划里有一条几小时后才开始的日程，按 M-3f D-4 不算空；醒来与最后一帧结局 Jev 判继续，于是一直不想（§4.1）；
- 时长补槽 4 次里 2 次模型在回答正文里给了值，却没有写法交回，重问时候选一字不差、Jev 再答 none_fits，帧作废（§4.2）；随后模型改写死地点与时长的经验，被契约拒 4 次（§4.3）。

**用户的决定**（2026-11-28T01:20Z；统筹按报告 §9 列了三条候选与建议，用户原话「1、2 都做，3 先不做」，已记进 M-3f 稿 §十二 末条）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ① | 醒来、帧结局等交 Jev 判的事实里写明计划里下一条最早何时开始、还有多久，由 Jev 判要不要停下来想；M-3f D-4 谓词与 D-5 再请不改，只往事实里填内容，不加计时器或阈值（重提 M-3f D-4 / D-5，用户同意） | D-1、D-2 |
| ② | 补槽时表思考能补出一个时长候选，仍由 Jev 在列出的候选里选；不让表思考直接把值交进槽（框架：参数值只来自列举器列出的候选）；补出的值记在哪，起草时查依据再定 | D-3–D-5 |
| ③ | 一次性指令里的等待（⑥）这一轮仍不做 | 不做 |
| — | 表思考把原子当工具调（报告 §9 第 5 条）只记读数 | §九 |
| — | `_moment` 三份相同写法收成一处（M-3f `plan.md` §4 第 11 步一行记作“下一轮”；统筹定，不改行为） | D-0 |
| ②′ | 看过 §五 O-1 之后（2026-11-28T02:55Z，原话「是的，我想的也是把时长当作指令写到提示词中，要求表思考在产出待办的时候必须带着时长，其实就是改表思考产出的待办结构是吧？加一个字段」）：时长写进待办结构，作必填字段，取代原稿另起心智原子 `note_how_long` 的做法 | D-3–D-5 |

## 二、目标与范围

- **目标**：Jev 判一条事实时看得到“计划里等到点的条目里最早的那条、离此刻还有多久”，要不要停下来想仍由它判；表思考写待办时就写下“这一条打算花多久”，这一条的时长槽列举时它成为列出的候选之一，仍由 Jev 选。
- **范围**：harness（`.demo/observe/npc-three-loop-m3g-<日期>/`，由 M-3f 冻结版复制；M-3f 目录冻结不动）与其诊断脚本；不改 `apps/` 产品代码与协议。
- **不在范围**：⑥；M-3f D-4 谓词、D-5 再请、F-8 去重、退避；Jev 的选项说明；别的语义类型的补值（x、region、area 等，风险 13）；每次会话轮数、单次运行上限、里思考的工具（用户定过）。
- **旧数据**：M-3f 与本轮结构相同、等待单位相同（游戏秒，M-3f D-7），**M-3f 的读数作本轮的对照基线，含时长的读数也可直接比**；M-3e 及更早只作背景。

## 三、决策项

代码引用指 M-3f 冻结版 `.demo/observe/npc-three-loop-m3f-20261127/harness/`（指纹 `72642b78332a392d`）。D-1、D-2 由分稿 A、D-3–D-5 由分稿 B 起草，统筹合成；D-0 是统筹加的；各项末尾“统筹定”一行是统筹按用户 2026-11-26 定的分工（显而易见的事由统筹定、报结果）补的。

### D-0 时刻写法收成一处（`mind.moment_at`）

- 问题与证据：`accept.py:523`、`outer.py:115`、`render.py:128` 各有一份 `def _moment(minute): return M.moment(M.world_time_at(minute))`，逐字相同（调用 3 / 2 / 12 处）；另有同一写法内联在 `decide`（6 处）、`slot`（3）、`inner`（1）、`mind.window_text`（1），测试与诊断脚本里 4 处（第 0 步统筹 grep）；D-1 也要同一写法。
- 定了什么：`mind` 加公共函数 `moment_at(minute)`（绝对游戏分钟 → `day D, HH:MM`，即 `moment(world_time_at(minute))`）；三份 `_moment` 删掉，harness 与 scripts 里凡写 `moment(world_time_at(x))` 的都改调它；D-1 也调它。任何输出文字逐字不变。
- owner 模块：`mind`；`accept`、`outer`、`render`、`decide`、`slot`、`inner` 与测试、诊断脚本只改调用。
- 可观测面：无（文字不变）。
- 依据：AGENTS §2.2 第 2 条（同一写法只定义一次）。
- 原创决策：否。测试：纯重构，现有用例不改期望全过；harness 里不再有 `def _moment`（AGENTS §3 第 14 条，不加新用例）。

### D-1 交 Jev 的那一问里，被判事实之后接一句“计划里等到点的条目里最早的那条、还有多久”

- 问题与证据：
  - pit-3 787 日 08:00：`woke_up` 事实（seq 661，写者 `slot`，“I slept from 19:52 to day 787, 08:00.”）；同一轮 `queue`（seq 666）`nodes []`、`waiting_on []`、`plan_empty` false，s30 `waits_for_time`、`until` 1134450（= 787 日 19:30）；Jev（seq 667）答 `carry_on`、confidence 0.88。788 日 08:10 `get_bearings` 结局（seq 957）同样 `carry_on`、0.44，s39 等到 19:30。
  - 那一问的推送心智里**已有**“几点开始”：日程一区 `[s30] 19:30–19:45 Evening at the plaza … — now: waits until day 787, 19:30`（`render.STATE_TEXT`，`render.py:108`）；问法末段只有 `# Something just happened` / `Just now, I slept from 19:52 to day 787, 08:00.`（`decide._fact`，`decide.py:300-303`）。缺的是哪一条最早、离此刻还有多久，而且不在被判的那条事实旁边。Jev 的回答只有选项与 confidence，没有理由可读。
  - 分稿 A 复算（只读；同一轮 `queue` 与 `jev(question=fact)` 按 round 配对）：执行槽空、没有可做或挂起的条目、最早的 `waits_for_time` 离此刻 ≥ 180 游戏分钟时的事实判停，停在墙钟的五次共 18 次：`carry_on` 12（做完的结局 11、醒来 1，离下一条 517–868 游戏分钟），`stop_and_think` 6（一次性指令失败的结局 3 与随之的 `after_not_done` 2、做完的结局 1——walled-3 seq 2063，confidence 0.10）。即做完与醒来之后 13 次里判停 1 次；报告 §4.1 “五次里没有一次判停下想”的推断按此细化（§十一 第 5 条）。
- 定了什么：
  1. **落点**：决策循环在 `decide._fact` 拼 Jev 问法时，在被判事实那一行之后另起一行（单个 `\n`）接这一句；**存储里的事实文本、种类、写者都不变**（`store.FACT_SUBMITTERS`，`store.py:207`）。
  2. **为什么不写进事实文本**：“下一条最早何时开始”是计划视图的值（唯一定义在 `queue_view.item_status` 的 `waits_for_time` 细节），事实的写者是执行槽，写进事实就要让执行槽读计划视图，执行与计划两条变化轴耦合（AGENTS §2.2 第 4、5 条）；“还有多久”相对此刻，事实只追加、之后在推送心智 “What happened recently” 里按 `ago` 显示，写进去的 “690 minutes from now” 过几小时就是错的，又没有失效机制（§2.2 第 3 条）；事实写下到 Jev 判之间可能隔着别的事实与一次会话，按判的那一刻、与推送心智同一份快照算，这一句与条目行不会对不上。
  3. **哪几种事实**：凡经事实判停交 Jev 的一律接，即 `FACT_SUBMITTERS` 里除 `stuck` 之外的八种（`outcome`、`world_event`、`fell_asleep`、`woke_up`、`said`、`window_ended_unstarted`、`after_not_done`、`cannot_start`）；`stuck` 写下即判过、不问 Jev，不接。接在判断点上，不按事实种类分支，以后新加的种类自动带上。
  4. **文字**（`decide` 事实常量一节，只用在问法里）：
     - `NEXT_WAIT_TEXT = 'Of the items in my plans that wait for a time, the earliest is [{}] "{}", which {}, {} minutes from now.'`——条目 id、`what`、`render.STATE_TEXT[waits_for_time]` 填好的 “waits until day D, HH:MM”（与条目行同一句，取 render 的常量）、`until − now` 游戏分钟（整数）。pit-3 那一刻成句：`Of the items in my plans that wait for a time, the earliest is [s30] "Evening at the plaza with the neighbours", which waits until day 787, 19:30, 690 minutes from now.`
     - `NO_WAIT_TEXT = "No item in my plans waits for a time."`——没有等到点的条目时照写，一种问法总有这一行。
     - 单位只用游戏分钟；“还有多久”是事实、不是门槛，代码不读回、不比较（`npc-estimates-are-reference`）；不带评价词与 `mind.REMOVED_WORDING`；Jev 的选项说明（`models.JUDGE_OPTIONS`）不动。
  5. M-3f D-4 谓词、D-5 再请、F-8 去重、请求种类与合并键都不改；不加计时器、阈值、退避。
- owner 模块：`decide`（`_fact` 拼问法、两句常量、模块说明“判断点”一段）。`store`、`slot`、`messages`、`logschema` 不改。
- 可观测面：这一句随问法进 `jev` 事件的 `request.state`（已记全文）；值由同一 round 的 `queue` 行（`now`、`open_items[].state` / `detail.until`）离线复算，不加日志字段。
- 依据：
  - Schut, Wooldridge & Parsons 2004《The theory and practice of intention reconsideration》（JETAI 16(4), 261–293；分稿 A 读 Wooldridge 主页 PDF 原文）p.264 图 1 控制循环 “get next percept ρ; update B on the basis of ρ; if (reconsider(B,I)) then”，图注 “To perform optimally, the reconsider(…) function decides whether deliberation and planning is necessary.”；p.265 “The purpose of the reconsider(…) function … is precisely this: to deliberate when it pays to deliberate (when deliberation will lead to a change in intentions), and otherwise not to deliberate, but to act.”
    适用：事实判停就是每来一条感知调一次的 `reconsider(B, I)`，它看着信念与意图判；本稿只往它的输入里补一项意图的时间事实，不改调用时机、不替它定“何时值得想”。不适用处：他们的 reconsider 是代码里的策略（bold / cautious、求最优），我们的是 Jev，所以不借策略形式。
  - Park et al. 2023《Generative Agents》§4.3.1（arXiv 2304.03442v2 HTML）反应提示词：“It is February 13, 2023, 4:56 pm. / John Lin’s status: John is back home early from work. / Observation: … / Should John react to the observation, and if so, what would be an appropriate reaction?”——判“继续还是反应”的那一问里，紧挨观察放着此刻时刻与代理自己的状态。不适用处：那里的状态由模型一句概括，我们只写代码算出的事实。
  - Kinny & Georgeff 1991 的 bold / cautious 取舍见 M-3f 稿 D-5 依据：本稿不改重想的频率，只改输入。
- 原创决策：否（往已有判断点的输入里填一项事实）。
- 统筹定（2026-11-28）：落点照第 1、2 条放在问法里。用户原话“事实里写明”的本意是 Jev 判这条事实时看得到下一条何时开始、还有多久；放在被判事实的下一行满足这一本意，又避开写者耦合与过时。代价：表思考与之后推送心智的 “What happened recently” 里没有这一句（风险 6）。

### D-2 值从哪来：`queue_view.earliest_wait`，不另算时刻

- 问题与证据：“某条目等到什么时候”现有两处在算：`queue_view._waits_until`（`queue_view.py:269-277`，链上第一个没到的时段开始或有效“不早于”，进 `item_status` 的 `waits_for_time` 细节 `until`，推送心智条目行与 `queue.open_items` 都读它）；`clock.due_timers`（`clock.py:88`，对区间里未关节点的时段开始与“不早于”投 `Timer`，不看条目状态，回答的是“什么时候叫醒决策循环”，不是“哪条最早开始”）。seq 666 的 `open_items` 已带 s30 `until` 1134450，正是这一句要的值。
- 定了什么：
  1. 纯函数 `queue_view.earliest_wait(view) → OpenItem | None`：在 `view.open_items` 里取状态为 `waits_for_time`、`detail.until` 最小的那一项；同刻取 `open_items` 里靠前的（按接纳次序）；没有 → None。只读同一轮 `compute` 已算好的 `open_items`，不另算时刻（AGENTS §2.2 第 2、3 条）。
  2. 只看 `waits_for_time`：`blocked` 的开始不早于它链底那条，链底在等到点时已由链底那条给出更早的时刻；`ready` / `suspended` 在推送心智写 “can be started” / “set aside”；`running`、`waits_for_thinking`、`not_rated` 在等别的消息。
  3. `_fact` 已拿着这一轮的 `view` 与 `now`（`decide.py:300`），直接调它；`now` 与 `render.mind(snap, now)` 是同一个。
- owner 模块：`queue_view`（`earliest_wait` 与模块说明一句）。
- 可观测面：同一 round 的 `queue` 行 `open_items` 足以复算（诊断调同一个函数，不解析文字）。
- 依据：AGENTS §2.2 第 2–3 条；`item_status` 是 F-7 状态的唯一定义处（总框架稿 §3.5）。
- 原创决策：否。

### D-3 待办带上“打算花多久”（`add_todo` 多一个必填字段 `how_long`）

> （2026-12-01 拆除，被 [整洁化与直接填槽稿](2026-12-01-npc-direct-slot-binding-and-cleanup-decision.md) D-1/D-2/D-3 取代；M-3g D-1/D-2 保留有效。）

- 问题与证据：
  - walled-1 outer8：t22 是不带时段的待办（“Go to the plaza and pass the time with whoever is about”，方式 `stay_a_while`），seconds 槽只列三档（seq 477，source 全是 `tier`）；Jev 答 none_fits（seq 478，0.24）→ `slot_open`。表思考收到 `outer.slot_facts` 原文（“For seconds, 3 of 3 values were listed: … I chose none of them.”）；r1 推理（seq 486）“I should record the choice — how? … There's no tool to set the value…”，回答 “For seconds I choose 600 (10 minutes), at (20.5, 42.5).”；`session_end.accepted` 空（seq 487）；重问时候选一字不差（seq 493），Jev 再答 none_fits（seq 494，0.28），帧作废（seq 495）。
  - walled-2 outer9：t36（“Walk to the plaza (20.5, 42.5) early and stay there until about 20:00”）同样只列三档（seq 636、652）；r1 推理（seq 645）“"stay until about 20:00" needs ~7400 seconds. But values listed only up to 600. Maybe I can't pick arbitrary — the tool says values must be from listed ones?”，回答 “I'll take the 10-minute stay…”，什么都没写；Jev 再答 none_fits（seq 653，0.77），帧作废（seq 655）。outer11 r2（seq 711）只能把值写进日程的说明：“Values to use: x = 20.5, z = 42.5, seconds = 7100 (so it runs to about 20:00).”——没有程序读这一句。
  - 断点不只是“列不出想要的值”：两次回答说的 600 本来就在列表里；断在表思考对时长的打算在心智里不留痕迹，重问时 Jev 看到的心智与候选都和上一次相同，于是答得一样。所以打算的时长要进条目、在候选文字与推送心智里看得出来（D-4 第 3 条、D-5 第 2 条）。
- 定了什么（用户 2026-11-28 定：表思考产出待办时必须带着时长，即待办结构加一个字段，§一 ②′）：
  1. **`add_todo` 多一个必填字段 `how_long`**：这一条打算花多久，单位游戏秒；schema 用 `formats.WAIT_SECONDS`（复制，整数 1–86,400，加一句 description），照 `m3_mind_ops` 里 `parent`、`after` 的写法进 `required`，**不可为空**。超界、非整数、缺这一项由工具参数的本地 schema 校验拒（现有路径，整条待办不进、原因交回同一会话），接纳边界不再查（AGENTS §2.2 第 6 条）。
  2. **只加在待办上**：日程条目自带时段，时长由“到时段结束”给（M-3f D-6）；一次性指令直接写值。用 `add_todo` 写的步骤（带 `parent`）也是待办，各带各的。
  3. **写下就不变**：存在待办记录里，与 `what` / `why` / `how` 一样只在接纳时写一次（总框架稿：条目只有 add / close 两种写）；读取 `store.how_long_of(snap, node)`（待办 → 值；日程、一次性指令 → None）。要改时长照 `close_todo` 现有说明 “To change an item, close it and add a new one.”——补槽时也一样：关掉重写一条带新时长的待办，旧帧作废，新条目开帧时第一次列举就有它。
  4. **作用域只是条目自己**：只在帧所属的那个条目（`frame_binding[帧].node`）的 duration 槽里读，不传给子步骤、不取祖先的——与 M-3f D-6 取祖先时段不同：时段约束子孙（F-7），“打算花多久”是这一条自己的事。
  5. **是打算，不是估算**：名字不带 `estimated_`；不作执行时限，帧做得比它长或短都不判失败（`npc-estimates-are-reference`）；只作这一条时长槽的一个候选。
  6. 不查待办的方式有没有时长参数：没有就没人读，无害，记读数（§2.2 第 7 条）。
- 取代的做法：原稿另起心智原子 `note_how_long` 往开着的条目上写、可覆盖（条目上的可写栏）。用户的定法少一个原子、少一种写操作，“条目接纳后不变”不破，值从第一次列举起就在、不必先 none_fits 再补槽。原稿比较过的另一种（像 `note_region` 的命名、全局表）仍不取：别的条目的 duration 槽会列出与它们无关的值，名字没有读者。
- owner 模块：`formats`（`add_todo` schema、`OUTPUT_TEXT["add_todo"]` 一句与例子）；`store`（待办记录带 `how_long`、`how_long_of`）；`accept`（照现有 `add_todo` 路径交给存储，不另查）。
- 可观测面：`session_end.accepted`（`add_todo` 实参含 `how_long`）；心智快照里的待办记录。
- 依据、原创决策：见 D-4 末（三项合写）与 §五 O-1。

### D-4 列举时多一个候选：source `"planned"`

> （2026-12-01 拆除，被 [整洁化与直接填槽稿](2026-12-01-npc-direct-slot-binding-and-cleanup-decision.md) D-1/D-2/D-3 取代。）

- 问题与证据：同 D-3；`candidates._durations` 现在只有两种来源：`tier`（三档）与 `window`（M-3f D-6）（`candidates.py:899-916`）。
- 定了什么：
  1. `_durations` 读 `S.how_long_of(ctx.snap, 帧所属的条目)`（与取时段用同一个条目 id）；有值 v 时与三档、窗口同走 `_bounded((v,), s)`（s = 该方式自己的 seconds 参数 schema）。
  2. 在界内：列一项，`SOURCE_PLANNED = "planned"`（与 `SOURCE_TIER`、`SOURCE_WINDOW` 并列，`candidates.py:98`），order_value v，按 seconds 与三档、窗口混排（`ORDER_BY` 不变）。候选文字常量 `PLANNED_LENGTH = "the length I planned for it: {} ({} seconds)"`，前一格是分钟的写法，与三档共用 `candidates` 里同一个函数（整除写整数、60 秒写 “1 minute”、否则一位小数，例 7200 → “120 minutes”、7100 → “118.3 minutes”），写游戏分钟（M-3f D-6 统筹定；统筹 2026-11-28 定共用写法，免得出现 “1 minutes”）。
  3. **同值时留它**：追加次序 planned → window → 三档，排序稳定，`_dedupe` 留先出现的那一项（M-3f D-6 的窗口已是这样排在三档之前）。打算 600、三档也有 600 时列出的仍是 3 个值，但 600 那一项的文字与 source 是 planned——Jev 由此看得出这是写待办时打算的，选不选仍是 Jev 的事。
  4. 超出界限（大于上限或小于下限）：不列，`skipped` 记一次 `PLANNED_OUT_OF_BOUNDS = "the length I planned for it is outside this wait's bounds"`；不截到界内（同 M-3f D-6：截了就不是打算的那个值）。G0 四条 duration 经验上限 86,400 与 `WAIT_SECONDS` 相同，只在模型自写经验的时长参数界限更窄时生效。
  5. **不是待办的条目**（日程、一次性指令）：`_durations` 的输出、`listing` 日志与改前逐字相同；待办的时长槽多这一项（至多 1 + 1 + 3 = 5 项，不到 `LIST_CAP` 8）。
  6. **仍只能选列出的**：Jev 的选项仍是列出的键 + none_fits；`frame_binding` 只有决策循环写（`store.COLUMNS`），表思考没有任何原子能写槽值。
  7. **闭环**：表思考 `add_todo`（带 `how_long`）→ 开帧 → 列举含 planned → Jev 选 → `bind` → 帧执行、等满（M-3f D-7）。Jev 答 none_fits → `slot_open` → 表思考关掉重写一条（新的 `how_long`）→ 新条目开帧、第一次列举就有新值；什么都不写 → 重列与上次相同 → 造不出帧（照旧）。
  8. 契约不放松：`arg_sources`、`semantic_types.json` 的类型与角色、G0 都不改；这个值不进经验。只改 `semantic_types.json` duration 的 `about` 一句（数据说明，不在 `arg_sources` 里，`contract_sha` 不变）。
  9. 顺带（第 1 步遗留）：`candidates._at_text` 与 `mind.moment_at` 同义，改调它。
- owner 模块：`candidates`（`_durations`、三个常量、模块说明）；`semantic_types.json`（`about`）。
- 可观测面：`listing.listed[].source = planned`、`listing.skipped` 新原因；`jev.choice`。
- 依据（D-3、D-4、D-5 合写；引文是分稿 B 取的原文）：
  - Park et al. 2023 §4.3：“A plan includes a location, a starting time, and a duration.”（核对见 M-3f 稿 D-5 / D-6）——计划条目由规划者写下时就带时长，正是用户定的这一种。
  - Fox & Long 2003《PDDL2.1》（JAIR 20，arXiv 1106.4561）§5.2：“The duration inequality specifies that the match will burn for no longer than a specified upper bound. The model shows that the match can be put out early if the planner considers it appropriate.”；§5.3：“The duration inequality allows the planner to adapt the duration …”。适用：域给界限、计划里的那一次动作带自己的时长值——对应 `WAIT_SECONDS` / 参数 schema 管界限、待办带值。取舍：PDDL 里规划者定的值直接执行，我们由用户定为“表思考写下、Jev 在列出的里选”。
  - Amazon Alexa Dialog 接口参考 `Dialog.ElicitSlot`：“be sure to set any filled slot values on the new intent to prevent Alexa from asking the user for the same values again.”——值记在这一次意图（我们的条目）上、再问时带着。取舍：Alexa 把值直接填进槽，我们只让它成为候选（用户定）。
  - 没查到的：HTN（SHOP2 等）的参数绑定没取到原文；没找到“一方写下值、另一方在列举结果里选”的现成出处。
- 原创决策：是（部分），见 §五 O-1。
- 统筹定（2026-11-28）：候选文字、source 名与同值留 planned 照本节；只做 duration（用户定），别的类型见风险 13。

### D-5 约束段与推送心智

> （2026-12-01 拆除，被 [整洁化与直接填槽稿](2026-12-01-npc-direct-slot-binding-and-cleanup-decision.md) D-1/D-2/D-3 取代。）

- 问题与证据：walled-2 seq 645 “Maybe I can't pick arbitrary — the tool says values must be from listed ones?”——模型不知道有什么写法能让一个值以后被列出。
- 定了什么：
  1. **约束段**：`formats.OUTPUT_TEXT["add_todo"]` 那一段加一句（输出什么、为了什么）：`"Give how_long: how long I mean to spend on it, in seconds; when how long to wait is picked for it, this length is listed with the others."`，段里的例子加 `"how_long"`（例子是 “Get out of the pit”，取 1800，统筹定）；例子离线按 schema 校验（同现有各段）。
  2. **推送心智**：`render._line` 对待办在“不早于”段之后加 `" — how long I mean to spend: {v} seconds"`。心智里有的东西表思考要看得见；Jev 的 `state` 就是推送心智（seq 494 `request.state`），它也看得见。日程、一次性指令的行逐字不变。
  3. **不改**：`outer.slot_facts`、`think.USER_TAIL`、`think.SYSTEM`、Jev 的问法与 none_fits 文字（提示词简单，用法由工具说明给）。
- owner 模块：`formats`（约束段）；`render`（条目行）。
- 可观测面：工具表摘要（`session_start.tools`、`deepseek.request.tools`）；推送心智原文。
- 依据：用户口径（`npc-output-constraint-sections`、`npc-prompt-plain`）。
- 原创决策：否（往既有约束段与条目行里填）。

### D-6 决策循环的“已交给执行槽的帧”只从快照派生（实施中查出的原有缺陷，统筹定）

- 问题与证据：冻结前核对时整份 `test_run` 9 次红 5 次，执行槽未处理 `ValueError: frame f3 is completed and not ready to run`（`store._progress_run`）——同一帧收到第二条 `FrameStart(resume)`。第 9e 步（单独代理会话）用确定次序在 M-3g 与 M-3f 冻结版上复演，输出逐行相同：**原有的潜在竞态，不是本轮引入**。M-3f 实跑 6 次没碰上；实跑里一旦出现即 J-0（未处理错误 0）不成立。
  次序：决策循环落后到被抢占帧的抢占者结束之后，按最新快照（被抢占帧已挂起、在队头）发出第一条恢复；随后取到迟到的、那一帧的旧 `FrameEnded(suspended)`，按 `decide.py:261-262` 把它从 `_handed` 清掉；执行槽还没提交 `frame_progress run`，快照里它仍 suspended、仍在队头，于是同一发件人发出第二条恢复。
- 定了什么：`_handed`（已交出、执行槽还没提交 `run` 的帧）只按每轮开头读的快照收（`decide.py:272-273` 不变，凭执行槽提交的 `frame_progress run` 判断），**不再按收到的 `StepDone` / `FrameEnded` 清**（删 261-262 两行）。够用的理由：`_handed` 非空时决策循环发不出 `FrameStart(preempts=…)`，已交出的帧不可能不经它看到“在跑”就重新挂起。`_ending`（`decide.py:264`，按收到的 `FrameEnded` 清）形状相同：实施时先确定复演，复演得出照同一原则改，复演不出写清理由。（第 9f 步：复演得出——挂起帧时段过了、决策循环落后，作废后才取到它被挂起时的 `FrameEnded(suspended)`，改前凭它收掉 `_ending`，结局还没落地就算卡住，落地后同一终态又请一次；改为每轮按快照收，认执行槽写下的结局事实 `_outcome_written`。）
- owner 模块：`decide`（只改这一处与模块说明半句）；消息、存储、执行槽、契约都不改。
- 可观测面：`frame` 日志里同一帧 `FrameStart` 的次数（应为每次进槽恰一次）；J-0。
- 依据：AGENTS §2.2 第 9 条（自然数据流：派生结论从唯一序列与既有 fence 推导，收件箱不作第二真值）、§2.1 第 2 条（自维护不变量）。
- 原创决策：否（按既有纲领删掉第二真值）。
- 测试：先红的确定用例放 `test_decide`（控制两条消息的投递次序，断言迟到的 `FrameEnded(f, suspended)` 之后决策循环不再发第二条恢复），改前确定地红；`test_decide.test_a_suspended_frame_resumes_without_a_question` 的夹具没经抢占就挂起帧（产品走不出的次序），补一轮 `StepDone(f, 1)`。另：`test_run` 的 V-11（M-3f）偶发是测试的时机假设（睡眠帧在槽里只待几毫秒、期间不一定有带“已开始的调用”的渲染），改成次序确定，不放宽。

## 四、流程图

```mermaid
flowchart TD
  subgraph D1["D-1 / D-2：事实判停的输入多一句"]
    F["事实（执行槽 / 决策循环 / 表思考写，一次）"] --> Q["决策循环 _fact：同一份快照"]
    Q --> P["推送心智 + 被判事实 + earliest_wait 一句"]
    P --> J{"Jev：事实判停"}
    J -->|carry_on| C["照旧，等 Timer"]
    J -->|stop_and_think| T["ThinkRequest → 表思考会话"]
  end
  subgraph D3["D-3–D-5：待办带打算的时长，时长槽多一种候选"]
    W["表思考 add_todo（必填 how_long）→ 接纳 → 待办记录"] --> L["帧选值：_durations 列三档 / 到时段结束 / planned"]
    L --> J2{"Jev：参数槽"}
    J2 -->|选列出的键| B["bind → 帧执行、等满"]
    J2 -->|none_fits| S["slot_open → 表思考"]
    S -->|"关掉重写一条（新 how_long）"| W
    S -->|什么都不写| U["重列与上次相同 → 造不出帧（照旧）"]
  end
```

## 五、原创决策汇总（AGENTS §2.2 第 8 条；实施前报用户）

| 编号 | 决策 | 检索范围 | 现有做法为什么不直接适用 | 风险 | 不变量 | 验证 |
|---|---|---|---|---|---|---|
| O-1 | D-3 / D-4：待办带必填的“打算花多久”（`add_todo.how_long`，用户 2026-11-28 定），列举时作 source `planned` 的候选、仍由 Jev 选；同值留 planned；只读帧所属条目自己的、不传子孙；界外不列不截 | Generative Agents §4.3；PDDL2.1 §5.2–5.3；Alexa `Dialog.ElicitSlot`；HTN 未取到原文 | “时长随计划条目写下”有出处（Generative Agents、PDDL）；但它们写下的值直接执行，没有“一方写下值、另一方在列举结果里选”（用户定的分工） | 模型随手写数；Jev 仍 none_fits；同值时 planned 顶掉一档的文字 | 槽值只由决策循环在 Jev 选了列出的键时写；待办的 `how_long` 接纳后不变；不是待办的条目列举结果逐字不变；值只过一次 `WAIT_SECONDS` | V-12–V-23、V-27、V-28 |

D-0、D-1、D-2、D-5 不是原创决策（往现成判断点、视图与约束段里填内容）。O-1 的核心（待办带时长字段）用户 2026-11-28 看过并定；同值、作用域、界外三处取法是本稿的，随稿报用户。依据原句、适用条件与取舍写在各决策项的“依据”里。

## 六、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；夹具一律从现成代码路径产出）

夹具：结局 / 醒来由执行槽写，一次性事实与 `cannot_start` 由决策循环写，`said` 由表思考写，条目经 `accept` 交 `add_todo`（带 `how_long`）/ `add_schedule_entry` 的工具实参写进存储，不手写快照；时刻取自 pit-3 实跑的值。

| 编号 | 环节 | 失败模型 | 证伪的断言 | 证据字段 | 步 |
|---|---|---|---|---|---|
| V-1 | 模块 `queue_view` | 取错条目或另算时刻 | 表驱动：同一快照里 `waits_for_time`（until 19:30、20:00）、`blocked`（after 19:30 那条）、`ready`、备忘、`done` 各一条 → `earliest_wait` 是 19:30 那条；两条同为 19:30 → 取先接纳的；返回值的 `until` 即同一轮 `open_items` 里那一项的 `detail.until` | 函数返回、`queue.open_items` | 2 |
| V-2 | 模块 | 没有将来条目时返回了东西 | 计划空 / 只剩备忘与终态 / 只有 `ready` / 执行槽里有帧、别无等到点的 → None | 函数返回 | 2 |
| V-3 | 提示词（Jev 事实问法） | 某种事实漏接或多接 | 八种事实各一例，各问一次：问法末段恰一行 `NEXT_WAIT_TEXT` 或 `NO_WAIT_TEXT`，在事实文本那一行之后；`stuck` 两种都不问 Jev（`jev` 次数不变） | `jev.request.state`、`jev` 次数 | 3 |
| V-4 | 提示词 | 值或单位错 | pit-3 那一刻（s31 睡到 787 日 08:00 醒、s30 时段 19:30–19:45）：末行逐字为 `… [s30] "Evening at the plaza with the neighbours", which waits until day 787, 19:30, 690 minutes from now.`；跨日（23:50 判、次日 00:10 开始）→ `day D+1, 00:10`、20 minutes | `jev.request.state` | 3 |
| V-5 | 提示词 | 这一句与推送心智对不上 | 同一问法里这一句的 “waits until …” 与该条目在日程 / 待办区那一行的状态段逐字相同；事实写下之后、Jev 判之前表思考加了一条更早的（18:00）→ 写 18:00 那条（按判的那一刻算） | `jev.request.state` | 3 |
| V-6 | 记忆（事实） | 事实被改写或多写 | 事实条数、每条的 kind / writer / text 与改前逐字相同，事实文本里没有这一句；`FACT_SUBMITTERS` 不变 | `fact` 日志、存储 | 3 |
| V-7 | 系统函数 `decide` | 代码拿“还有多久”作门槛 | 同一快照只改 s30 的开始（离此刻 10 / 690 分钟），Jev 答同一个选项：决策循环发出的消息与写下的心智完全相同，只有问法末行不同 | 发出的消息、`write` 日志 | 3 |
| V-8 | 模块（M-3f D-4 / D-5 不动） | 改动带坏谓词或再请 | M-3f 的 V-12–V-25 不改期望全过；`plan_empty`、`plan_empty_due`、`plan_empty_streak` 的代码与 M-3f 冻结版逐字相同 | 现有用例、diff | 3 |
| V-9 | 提示词（措辞） | 带评价词 / 已删措辞 | 两句常量与 V-3 的八个问法末行（去掉引号内模型写的 what）：`candidates.EVALUATION_WORDS`、`report.PLAN_EVALUATION_WORDS` 整词 0，`mind.REMOVED_WORDING` 子串 0 | 常量、问法末行 | 3 |
| V-10 | 闭环（`LoopTest`，fakes） | 链断在任一环 | 睡眠帧 s31 到 08:00 醒、s30 19:30 开始：醒来事实 → 假 Jev 收到的问法末行带 `690 minutes from now` → 答 `stop_and_think` → 表思考会话开 → 会话写一条 10:00 的条目 → 10:00 `Timer` 开帧；对照：答 `carry_on` → 19:30 之前没有会话、没有帧 | `jev`、`session_start`、`frame` | 7 |
| V-11 | 诊断脚本 | 读数算错 | 构造的日志上：空档里的事实判停次数、其中 `stop_and_think`、由它开的会话写了比等到的那条更早开始的条目，各一例；问法末行与按 `queue` 行复算的值不一致时记一处 | 诊断输出 | 8 |
| V-12 | 接纳（收） | 合法的值没记上 | `add_todo` 带 `how_long: 7200` → ok；`how_long_of(新待办)` = 7200 | 回执、快照 | 4 |
| V-13 | 接纳（拒，界限） | 超上限 / 0 被收 | `how_long` 86,401、0 → 工具 schema 拒（路径 `how_long`），待办不进；86,400、1 → 收 | `session_end.rejected` | 4 |
| V-14 | 接纳（拒，类型与缺） | 非整数、空或缺被收 | 7200.5、"7200"、null、缺这一项 → 拒，待办不进 | 同上 | 4 |
| V-15 | 存储（写下不变） | 接纳后被改 | 待办接纳后 `how_long_of` 不随任何写变；关掉重写一条（新 id）→ 新的值在新条目上、旧条目的不变 | 快照、`write` | 4 |
| V-16 | 存储（只在待办） | 日程 / 指令也带了值 | 日程条目、一次性指令 → `how_long_of` = None；带 `parent` 的步骤（`add_todo` 写）各带各的 | 快照 | 4 |
| V-17 | 系统函数 `candidates`（出现、source） | 有值却不列，或 source 错 | 不带时段的 `stay_a_while` 待办 `how_long` 7200 → 4 项：planned 7200 在三档之后，文字 `the length I planned for it: 120 minutes (7200 seconds)`、source `planned` | `listing.listed` | 5 |
| V-18 | 系统函数（同值） | 同值时丢了 planned 或列两项 | `how_long` 600 → 3 项，600 那项 source `planned`；挂在带时段的日程下、与“到时段结束”同值 → 留 planned | `listing.listed` | 5 |
| V-19 | 系统函数（与窗口混排） | 两种来源互相挤掉 | 待办挂在时段 20:05–22:00 的日程下、now 21:50、`how_long` 1800 → 窗口 600 与 planned 1800 都列、加三档去重后共 4 项 | `listing.listed` | 5 |
| V-20 | 系统函数（界外） | 截到界内或报错 | 模型自写经验 seconds 上限 600、`how_long` 7200 → 不列、`skipped` 那句原因 1；下限 120、`how_long` 60 → 同样不列 | `listing.skipped` | 5 |
| V-21 | 系统函数（不是待办） | 改动波及日程 / 指令 | 日程条目的 duration 槽：M-3f 的 V-26、V-28 期望不改全过、`listing` 记录与改前逐字相同；M-3f 的 V-29（不带时段的待办只列三档）按 D-4 改期望为三档 + planned | `listing` | 5 |
| V-22 | 系统函数（作用域） | 值传给了子孙 / 祖先 | 待办 t1 `how_long` 3600、它的步骤 t2 `how_long` 600：t2 的帧只列 t2 的；t1 的帧只列 t1 的 | `listing.listed` | 5 |
| V-23 | 模块（谁能写槽） | 表思考绕过 Jev 把值交进槽 | 槽只在 Jev 选了 planned 那一键时 `bind`；Jev 答 none_fits → 照旧 `slot_open` / `slot_unfilled`；`frame_binding` 的写者只有 `decide` | `jev.choice`、`write`、`store.COLUMNS` | 7 |
| V-24 | 契约与 G0 | 契约被放松 | `contract_sha` 与冻结版相同；G0 16 条照过契约；`semantic_types.json` 只差 duration 的 `about` | `boot.contract_sha`、`experience_check` | 6 |
| V-25 | 提示词（约束段、工具表） | 缺约束句 / 改动波及别的工具 | 表思考工具表 `add_todo` 的 parameters 多必填 `how_long`、说明段多那一句、例子合 schema；评价词 0；`strict_problems == []`；别的工具 `parameters` 与冻结版逐字相同；里思考工具表不变 | 工具表摘要 | 4 |
| V-26 | 提示词（推送心智） | 值看不见，或别的行变了 | 待办行含 ` — how long I mean to spend: 7200 seconds`；日程、一次性指令的行与改前逐字相同 | `deepseek.request`、`jev.request.state` | 6 |
| V-27 | 闭环（`LoopTest`，fakes） | 链断在任一环 | 不带时段的 `stay_a_while` 待办 `how_long` 7200 → 第一次列举含 planned → 假 Jev 选它 → `bind` → 帧执行、`wait` 事件 N = 7200 completed；没有 `slot_open` | `listing`、`jev`、`frame`、`wait` | 7 |
| V-28 | 闭环（补槽改时长） | 关掉重写之后链断，或什么都不写时行为变了 | 待办 `how_long` 600 → 假 Jev none_fits → `slot_open` → 假表思考关掉它、重写一条 `how_long` 7200 → 新条目开帧、列举含 planned 7200 → 假 Jev 选它 → 完成；对照：假表思考什么都不写 → 重列与第一次逐字相同 → none_fits → `cannot_start`（`slot_unfilled`），这一槽不再发 `slot_open`（之后照 F-8 有一次以该条目为根的卡住请求） | `fact`、`listing`、ThinkRequest 数 | 7 |
| V-29 | 诊断脚本 | 读数算错 | 构造的日志：planned 列出 / 不列 / 选中各一例；`add_todo` 的 `how_long` 按方式有没有时长参数分各一例；`slot_open` 会话里关掉重写同一件事 1 例 | 诊断输出 | 8 |

## 七、风险

1. **Jev 仍判继续**：M-3f 那一问里已写着 “waits until day 787, 19:30”，Jev 仍以 0.88 判 `carry_on`；选项说明不动（用户定只往事实里填）。效果没有先验证据（推断），只看读数；若仍不停，是 Jev 怎么读选项的问题，下一轮再定。
2. **判停变多、会话用得快**：空档里每条结局都可能判停、各开一次会话（上限 30）。读数：会话数、停在会话上限的次数、花费；不加退避（M-3f D-5 用户定）。
3. **有可做条目时这一句可能被读成空档**：它只写等到点的条目里最早的，`ready` 的写在推送心智条目行。读数见 §九 末行；要不要同时写可做的，属措辞调整，看读数。
4. **漏的一种情形**：帧在选值中、“不早于”写在条目自己身上又已开帧时，条目状态是 `running`，不进这一句（M-3f D-4 表第三行）。罕见，记读数不加机制。
5. **测试夹具按 `\n\n` 切末段**：`fakes.Jev.choose` 与诊断 `decision_loop_texts` 取 `state.rsplit("\n\n", 1)[-1]`；这一句用单个 `\n` 接，第 3 步钉住。问法每次多一行（约 30 token），对 32k 上限可忽略。
6. **表思考看不到“还有多久”**：判停后的会话只看到事实与推送心智（日程区有 “waits until”）。这是 D-1 落点的直接后果；会话的产出看 §九 第 3 行。
7. **模型随手写一个数**：必填让每条待办都有值，方式里没有等待的待办上它没人读（无害）；有等待的，它只是候选之一，选不选由 Jev。读数：`how_long` 的分布按方式有没有时长参数分、planned 被选中的比例。
8. **补槽时改时长只能关掉重写**：旧帧作废、新条目重新开帧，比原稿的“往开着的条目上补写”多走一轮；这是“条目接纳后不变”的代价，也是现有的改法（`close_todo` 说明）。读数：时长槽 `slot_open` 会话里关掉重写同一件事的次数、之后新条目开帧的次数。
9. **Jev 仍答 none_fits**：值列出来了，选不选是 Jev 的事；仍 none_fits → `slot_unfilled`，与现状相同（V-28）。
10. **同值时 planned 顶掉三档那一项的文字**：列表长度不变、文字变；按 source 分读数。
11. **待办反复开帧时每次都列**：值随条目留着，下次同一条再做仍列出（写在条目上的本意）；读数按条目计。
12. **长等待占执行槽**：打算 7,200 秒、Jev 选了它就等两个游戏小时，可在片间被抢占、受时段作废与墙钟上限约束（M-3f D-7、风险 14），不另加限制。
13. **别的槽同样填不上**：M-3f 补槽 17 次里 duration 4，另有 x 4、region for source 3、area 3、back 2、units 1（`per-link.md` §4.2）。同一写法自然适用于值不随世界变的类型（count、quantity 等）；x、region、area 多按此刻世界列，写下的值可能过时。本轮只做 duration（用户定），读数之后作下一轮候选交用户定。

## 八、实施次序

做法同 M-3f §八：第 0 步统筹把 M-3f 冻结版（指纹 `72642b78332a392d`）的 `harness/`、`configs/`、`scripts/` 复制到 `.demo/observe/npc-three-loop-m3g-<日期>/`（去 `__pycache__`、`runs/` 新建为空），基线全绿、记指纹，M-3f 目录冻结不动；之后每步一个单独代理会话、**串行**（同一副本里原位变异，并行会互相误红）、先红后绿、原位变异逐字节恢复，不跑 live、不调模型；统筹逐步在文件里核对。

| 步 | 内容 | 改哪些模块 | 依赖 | 测试 |
|---|---|---|---|---|
| 0 | 复制 M-3f 冻结版，基线全绿，记指纹；`steps/verify.sh`、`steps/brief-common.md`、`plan.md` 照 M-3f 目录改写（统筹） | — | — | 现有测试文件 |
| 1 | D-0：`mind.moment_at`，删 `render` / `accept` / `outer` 三份 `_moment`，凡写 `moment(world_time_at(x))` 处改调它 | `mind`、`render`、`accept`、`outer`、`decide`、`slot`、`inner`、测试、`scripts/diagnose_m3e.py` | 0 | 现有用例全过（纯重构） |
| 2 | D-2：`queue_view.earliest_wait`；模块说明一句 | `queue_view`、测试 | 0 | V-1、V-2 |
| 3 | D-1：`_fact` 问法在事实那一行之后另起一行接 `NEXT_WAIT_TEXT` / `NO_WAIT_TEXT`；两句常量；模块说明“判断点”一段 | `decide`、`test_decide` | 1、2 | V-3–V-9 |
| 4 | D-3 + D-5 约束段：`add_todo` schema 加必填 `how_long`（`WAIT_SECONDS`）、`OUTPUT_TEXT["add_todo"]` 一句与例子；存储待办记录带它、`how_long_of`；接纳照现有路径交给存储；现有夹具里的 `add_todo` 补这一字段 | `formats`、`store`、`accept`、测试 | 0 | V-12–V-16、V-25 |
| 5 | D-4：`_durations` 多 planned 一项、三个常量、追加次序 planned → window → 三档；模块说明；`_at_text` 改调 `M.moment_at` | `candidates`、测试 | 4 | V-17–V-22 |
| 6 | D-5 推送心智 + D-4 第 8 条：待办行加 “how long I mean to spend” 段；`semantic_types.json` duration `about` 一句 | `render`、`semantic_types.json`、测试 | 4 | V-24、V-26 |
| 7 | 闭环四条与“谁能写槽” | `test_run`（`LoopTest` 夹具、`fakes` 假 Jev / 假表思考按需加一种） | 3、5 | V-10、V-23、V-27、V-28 |
| 8 | 诊断：空档事实判停与 planned 的读数（§九）；J-15 的措辞扫描加问法末行（去掉引号内 what） | `scripts/diagnose_m3e.py`、`test_diagnose_m3e.py` | 3、5 | V-11、V-29 |
| 9 | 全量离线：`run.py dry` 三种预设四项 0；测试循环 10 次；量工具表（只 `add_todo` 多一个字段与一句、B.8 等其余不变）；重算指纹、冻结 | — | 1–8 | 全部 |

## 九、实跑读数与花费（实施完另写实跑计划；这里只定要读什么）

场景、次数与上限同 M-3f（`configs/trapped.json`：表思考会话 30、DeepSeek 240、Jev 600、墙钟 5,400 s、里思考会话 10，每次会话 6 轮；pit / walled 各 3 次，前 2 次小规模）。判定沿用 M-3f 的 J-0–J-16；J-12 的工具表摘要按第 9 步冻结时量的新值；J-15 加问法末行，在实跑计划里写定。

“空档里的事实判停”= 那一轮 `queue` 行里没有可做或挂起的条目、执行槽空、最早的 `waits_for_time` 离此刻 ≥ 180 游戏分钟（门槛只属于读数，不进代码，AGENTS §2.2 第 9 条）。M-3f 基线是分稿只读复算或 `per-link.md`。

| 读数 | M-3f 基线（6 次） | 看什么 |
|---|---|---|
| 问法末行带这一句的事实判停 / 全部事实判停 | —（新）；事实判停 162 | 应全部带，且与 `queue` 复算一致 |
| 空档里的事实判停；其中 `stop_and_think` | 停在墙钟的五次 18、6（5 次在失败之后）；六次 33、20 | 做完的结局 / 醒来之后（M-3f 13 次里 1 次）有没有判停下想（D-1） |
| 由空档判停开的会话：写了比等到的那条更早开始的条目的次数 | — | 会话接住了没有（模型行为，风险 6） |
| 只在等到点的空等游戏分钟（R-39）；白天 ≥ 3 游戏小时没有帧、没有会话的段数与长度 | 9,751；9 段、517–762 分钟（`per-link.md` §4.1） | D-1 的主效果 |
| 停在表思考会话上限的次数；表思考会话数；花费 | 1 / 6；119；2.02 美元 | 代价（风险 2） |
| 有可做条目时判 `stop_and_think` 且末行写的是较晚的等到点条目 | — | 风险 3 |
| 时长槽 `slot_open` 会话数；其中回答里给了值、什么都没写的 | 4；2 | D-3 两者都应变少（值在第一次列举就在） |
| `add_todo` 的 `how_long` 分布，按方式有没有时长参数分；因 `how_long` 被拒的待办 | —（新） | 模型怎么写（风险 7） |
| planned 列出 / 因界限不列 / 被选中，按方式分；时长槽 `slot_open` 会话里关掉重写同一件事的、之后新条目开帧的 | —（新） | D-4、风险 8 |
| 时长槽补槽后同一帧再开；时长槽 none_fits；`slot_unfilled` 造不出帧 | 0 / 4；6 / 24；2（t22、t36） | 预期变好，不承诺 |
| 写死广场坐标被拒的经验；写死时长被接纳的经验 | 4；`loiter_at_plaza` 1,800 s 等 | 报告说根在时长补槽；还连着 travel 的 x / z（⑥ 未做），不承诺 |
| 等待的游戏分钟按候选来源 | 三档 70、到时段结束 985、写死 90 | 多一列 planned，同单位可比 |
| 表思考把原子当工具调 | 8（M-3e 2） | 只记（报告 §9 第 5 条） |

花费：M-3f 每次 0.15–0.66 美元、6 次 2.02 美元。D-1 可能让原来空等的运行多开会话（至多到会话上限 30），按每次至多约 0.65 美元估，6 次约 2–4 美元；整轮硬上限仍 15 美元、新账本。

## 十、待用户定

1. **（2026-11-28T02:55Z 用户定）§五 O-1**：用户看过后定为“待办结构加一个必填的时长字段、表思考写待办时必须带着”（原话见 §一 ②′），取代原稿的 `note_how_long`；本稿据此改写 D-3–D-5、§六 V-12–V-29、§七 风险 7、8、§八 第 4–9 步。
2. 统筹定、报结果的（不改用户定过的设计，不再请用户定）：D-0 并入本轮；D-1 的落点在问法里、不写进事实记录（D-1 末“统筹定”）；D-3 只加在待办上、必填不可为空、写下不变（要改就关掉重写）；D-4 候选文字与同值留 planned；只做 duration（别的类型作下一轮候选，风险 13）。

## 十一、对现行文档的回填清单（用户看过本稿后由统筹改；只加注、原文保留）

1. 总框架稿 §3.4 F-5 表“事实判停”一行：加注“M-3g D-1：问法在被判事实之后另接一句计划里等到点的条目中最早的那条与还有多久（决策循环按同一份快照算，事实不变）”。
2. 同稿 §3.5 F-9 表下：加注“M-3g 的那一句只进 Jev 问法、不进事实；种类与写者不变”。
3. 同稿 F-8“此刻没有可做的事”与 §7 F-H-13：加注“M-3g 不改谓词与再请（只改事实判停的输入）”。
4. M-3f 稿 D-4 末与 §七 风险 7：加注“等到点期间不想的后果由 M-3g D-1 在事实判停处补一句事实，谓词不变（用户 2026-11-28 同意重提）”。
5. `per-link.md` §4.1 末、§9 第 1 条：加注“M-3g D-1、D-2 做”；§4.1 的推断“五次里没有一次 Jev 在这种时刻判停下想”加注分稿 A 复算（空档里的事实判停五次 18 次、`stop_and_think` 6 次，其中 5 次在一次性指令失败之后；做完的结局与醒来 13 次里 1 次）。§9 第 2、3 条：加注“M-3g D-3–D-5 按用户定合并采纳”。
6. 通用心智稿 G-1 / G-2（哪些事实送叫醒判断、何时问）：加注“M-3g：问法另带计划里最早等到的时刻”。
7. 总框架稿 §3.5 `slot_open` 一条：加注“M-3g：待办带必填的 `how_long`，duration 槽列为候选（source `planned`），仍由 Jev 选；补槽时要改时长就关掉重写”。
8. 同稿 §3.6 F-10 表：L2“节点字段与就绪条件”一行加待办的 `how_long`（节点字段，不是就绪条件）；L3“心智原子”一行注 `add_todo` 多一个必填字段（不加新原子）；L1“语义类型与列举器”一行注 duration 的来源（三档 / 到时段结束 / 待办打算的）。
9. M-3e 稿 D-6（`arg_sources`）：加注“M-3g 不改契约，待办上的时长不进经验”。
10. M-3e 附录 B（`OUTPUT_TEXT`）：`add_todo` 一段加的那一句与例子的原文与中文对照；附录 C.1 条目行加 “how long I mean to spend” 段。
11. M-3f 稿 D-6 第 4 条：加注 `_durations` 多 source `planned`、追加次序 planned → window → 三档；D-7 第 3 条 `about` 原文后注 M-3g 改写。
12. harness 副本各模块说明（`mind`、`queue_view`、`decide`、`store`、`accept`、`formats`、`candidates`、`render`）与 `harness/README.md` 的 M-3g 节随各步改（代码内文档，实施步里做）；M-3f `plan.md` §4 第 11 步 `_moment` 一行注“M-3g 第 1 步做”。

## 十二、进度

- 2026-11-28T01:20Z：用户定这一轮做哪几条（原话与条目见 §一；M-3f 稿 §十二 末条）。
- 2026-11-28T02:00Z（第十五个统筹会话）：接手；用户确认本周额度够、照常做。两份分稿并行交单独代理会话起草（A：D-1、D-2；B：D-3–D-5；`.demo/observe/npc-three-loop-m3f-20261127/steps/m3g-part-{a,b}.md`，说明在同目录 `m3g-part-{a,b}-brief.md`，均不进 git）。
- 2026-11-28T02:15Z：两份分稿写成、统筹核对（A：pit-3 seq 661 / 666 / 667 / 957、walled-3 seq 2063 的事实、队列与 Jev 回答，seq 667 推送心智里 s30 一行的 “now: waits until day 787, 19:30”；B：walled-1 seq 477 / 478 / 486 / 487 / 493 / 494、walled-2 seq 636 / 645 / 652 / 653 / 711 的候选、回答与推理原文；两份引的代码行都对过冻结版），合成本稿。统筹定：D-0 并入、D-1 落点在问法、D-3 记在条目上、D-4 候选文字与同值留 noted、只做 duration。
- 下一步：把 §五 O-1 报用户；没有异议就做第 0 步，按 §八 逐步交单独代理、串行、统筹核对；实跑计划实施完另写。
- 2026-11-28T02:20Z：统筹把合成稿报给用户（各项结论、统筹定的几处、§五 O-1）。第 0 步完成（统筹）：M-3f 冻结版 `harness/`、`configs/`、`scripts/` 复制到 `.demo/observe/npc-three-loop-m3g-20261128/`，61 个文件逐个 sha256 相同、指纹 `72642b78332a392d`，基线全绿（harness 119 / 140 / 141 / 72；scripts 129 / 100 / 14 / 19）；`steps/verify.sh`、`steps/brief-common.md`、`plan.md` 写好。D-0 范围按统筹 grep 扩到内联的同一写法（decide / slot / inner / mind 11 处与测试、诊断 4 处）。第 1–3 步与 O-1 无关，先做；第 4–7 步等用户看过 O-1。第 1 步已交单独代理会话。
- 2026-11-28T02:38Z：第 1 步（D-0）完成（单独代理会话）：`mind.moment_at` 收成一处，三份 `_moment` 删掉、内联的同一写法都改调它；纯重构，全部测试与用例数不变。统筹核对文件、diff 与全部测试，指纹 `64867fc8078d1c8c`。`candidates._at_text` 同义，并进第 6 步。第 2 步已交单独代理会话。
- 2026-11-28T02:47Z：第 2 步（D-2）完成（单独代理会话）：`queue_view.earliest_wait`；V-1、V-2 先红后绿，变异 2 处。统筹核对文件、diff 与全部测试，指纹 `4b5d369ffc1154b3`。第 3 步已交单独代理会话。
- 2026-11-28T02:55Z：统筹向用户讲 O-1，用户定（原话见 §一 ②′）：时长写进待办结构作必填字段，取代原稿另起心智原子 `note_how_long`。统筹据此改写 D-3–D-5、§四、§五、§六 V-12–V-29、§七、§八 第 4–9 步（原第 4、5 步并成第 4 步，共 0–9 步）、§九、§十、§十一；统筹定的细节：只加在待办上、必填不可为空、写下不变（要改就关掉重写）、source `planned`、同值留 planned、只读条目自己的、界外不列不截。第 3 步仍在跑（只改 `decide`，与本次改写不冲突）。
- 2026-11-28T03:07Z：第 3 步（D-1）完成（单独代理会话）：事实判停问法在被判事实后接一行最早等到点的条目与还有多久，事实记录不变；V-3–V-9 先红后绿，变异 3 处。统筹核对文件、diff 与全部测试，指纹 `5b4216dfefb55232`。第 4 步已交单独代理会话。
- 2026-11-28T03:33Z：第 4 步（D-3 + D-5 约束段）完成（单独代理会话）：`add_todo` 多必填 `how_long`，约束句与例子，待办记录带它、`store.how_long_of`；V-12–V-16、V-25 先红后绿，变异 4 处。统筹核对文件、diff 与全部测试，指纹 `c7c0e2f7fd9aa77c`。统筹定：存储层不加检查，测试里直接经存储搭待办的帮手补值（并进第 5 步）；旧快照不加兼容。D-4 候选的分钟写法与三档共用。第 5 步已交单独代理会话。
- 2026-11-28T03:51Z：第 5 步（D-4）完成（单独代理会话）：时长槽多列待办打算的时长（source `planned`），同值留它、界外不列不截、只读条目自己的；分钟写法与三档共用；V-17–V-22 先红后绿，变异 3 处。统筹核对文件、diff 与全部测试，指纹 `764505ae00f2f9f0`。第 6 步已交单独代理会话。
- 2026-11-28T04:09Z：第 6 步（D-5 第 2 条 + D-4 第 8 条）完成（单独代理会话）：推送心智待办行写出打算花多久，日程与指令行不变；duration 的 `about` 改一句，`contract_sha` 不变；V-24、V-26 先红后绿，变异 4 处。统筹核对文件、diff 与全部测试，指纹 `f570100e4b2a6673`。第 7 步已交单独代理会话。
- 2026-11-28T04:39Z：第 7 步（闭环 V-10、V-23、V-27、V-28）完成（单独代理会话）：只改测试，产品变异 4 处各被抓到，没发现产品缺陷；V-28 对照的措辞改准（这一槽不再发 `slot_open`，卡住请求照 F-8）。统筹核对文件与全部测试，指纹 `0724ccb0dd1e3325`。第 8 步已交单独代理会话。
- 2026-11-28T05:08Z：第 8 步（诊断）完成（单独代理会话）：读数 R-45–R-52（问法末行与复算一致、空档里的事实判停、由它开的会话、长空档段、有可做条目时判停、待办的 how_long、planned 候选、时长槽补槽会话），R-41 认 planned，J-15 加问法末行；变异 3 处。统筹核对文件与全部测试，harness 指纹不变。第 9 步已交单独代理会话。
- 2026-11-28T05:20Z：第 9 步（全量离线）大部分完成（单独代理会话，不改代码）：dry 三段四项 0、停止原因同 M-3f；表思考工具表只差 `add_todo` 四处（字段、required、说明一句、例子），里思考不变；`strict_problems` 空。测试循环停在第 3 次：第 8 步三条诊断用例的零例假定那段运行没有事实判停，组合根的并发次序偶尔多出一次（60 次里 3 次），统筹定只改诊断测试、harness 不动，交第 9b 步。实跑计划写成（`live-plan.md`，不进 git），统筹定 R-45 不一致非 0 时停系列。
- 2026-11-28T08:03Z：实跑准备 P-7（账本改名）、P-3（驱动）做完；冻结核对查出执行槽未处理错误（同一帧两次恢复），第 9e 步定为原有的潜在竞态（M-3f 同样复演），根因是决策循环按收到的消息清“已交出的帧”。统筹定写成 D-6（只从快照派生），交第 9f 步修，连同 `_ending` 的复演与 V-11 的测试时机，修完重跑 10 次循环再冻结。
- 2026-11-28T08:45Z：第 9f 步（D-6）完成（单独代理会话）：`_handed` 与 `_ending` 都只按每轮快照收，两处确定复演改前红、改后绿；V-11 夹具次序确定；10 次循环 80 / 80、整份 test_run 20 / 20，执行槽未处理错误不再出现。统筹核对 diff 与全部测试。
- 2026-11-28T09:05Z：**离线实施结束，harness 冻结 `48e7a2a8c760cb27`**（全绿；表思考工具表 64,821 字符 `399e475041e65059`、里思考不变）。实跑准备 P-3（驱动 `series_m3g.sh`）、P-4（节点、容器、产品代码同 M-3f）、P-5（主机 UDP 平常；Tcpip 4266 最近 130240，第 9d 步期间，按进程快照没有 python，照全局约定只记录）、P-7（账本 `spend-ledger-m3g.json`）完成。统筹把本稿与 `plan.md` 里 02:15Z 之后写的估计时刻改成按提交与核对文件修改时间的实际时刻。下一步 P-8 预检，然后小规模 2 次。
- 2026-11-28T09:06Z：P-8 预检通过（Jev 三问 200；两张工具表 `strict_problems` 空、摘要与冻结时同，新工具表 DeepSeek 照收；事实问法末行形状对；0.011 美元不进账本），P-9 核对通过；小规模 g1（pit-1 → walled-1）起，实跑计划 `.demo/observe/npc-three-loop-m3g-20261128/live-plan.md`（不进 git）。
- 2026-11-29T08:06Z：小规模 2 次完成（pit-1、walled-1；中途作废 3 次：一次 WSL 里全部 beam 被外部 SIGTERM，两次分别因 Jev、DeepSeek 余额不足 402，用户补余额后重跑），J-0–J-16 全部成立、R-45 不一致 0；其余 4 次（g2）起。新 Tcpip 4266 记录 130444（walled-1 运行中，按进程快照没有 python），照全局约定只记录。账本 0.65 美元。
- 2026-11-29T11:23Z：实跑 pit-2、walled-2 跑完。walled-2 的 J-15 不成立：已删措辞 `I did "` 出在模型上一轮自己的推理（作为助手消息带回），不是 harness 的文字；照实跑计划 §6.1 作判定机械化写错处理，只改诊断 `report.check_5a`（不扫助手消息）与测试，harness 不动、指纹不变，重算已跑 4 次 J-0–J-16 全部成立。系列在 pit-3 跑完后停，以后缀 g3 跑 walled-3。账本 1.13 美元。
- 2026-11-29T14:20Z：**M-3g 实跑 6 次跑完**（冻结指纹 `48e7a2a8c760cb27`；作废 3 次：外部 SIGTERM 1、Jev / DeepSeek 余额不足各 1）。J-0–J-16 全部成立（含 J-15 判定机械化修正后重算），闭环链 108 / 108、R-45 不一致 0。读数（不挡）：空档里的事实判停 15 次中 `stop_and_think` 2（都接在造不出帧 / 失败之后，做完的结局 13 次全判继续），那 2 次会话都写了更早开始的条目；待办 `how_long` 26 条、因它被拒 0，planned 候选列出 4、选中 4；出坑 6 / 6。账本 1.58 美元，另预检 0.01 美元。按环节报告交单独代理写。
- 2026-11-29T14:32Z：按环节报告写成（单独代理会话，`.demo/observe/npc-three-loop-m3g-20261128/report/per-link.md`，不进 git），统筹核对计数与引文。要点：D-1 的末行照契约进了全部 140 问，但空档里做完的结局 13 次 Jev 全判继续，≥ 180 分钟空档仍有 12 段——Jev 看到了仍不停；D-3–D-5 照契约，planned 列出 4、选中 4，`how_long` 多写在没有时长参数的方式上（17 / 26，必填所致，无害）；经验 0 条被接纳（写死坐标被契约拒 7，J-9 无读数）；里思考认识超长被拒 46（M-3f 9）。D-6 实跑没走到抢占恢复，以离线确定复演为证据接受。**M-3g 实跑结束**；下一轮候选（报告 §9）交用户定。
- 2026-11-29T14:35Z：用户定下一轮（M-3h）做哪几条（统筹按报告 §9 列五条与建议；用户先答「按照你的建议来，第2条是什么意思？」，统筹讲清第 2 条并给第 1 条建议后，用户答「1 按不处理，2 做」）：①**只剩几小时后的条目时由什么请表思考**（§9 第 1 条）：不处理，只记读数（Jev 看到了“还有多久”仍判继续，认作角色的选择；另起时刻要加计时器或阈值，用户定过不加）；②**别的语义类型的补值**（§9 第 2 条，重提“只做 duration”，用户同意扩）：照 D-3 / D-4 的写法让表思考写下的值进候选、仍由 Jev 选；起草时先查哪些类型缺表思考能写的来源（区域已有 `note_region`），位置类的值会随世界过期，怎样处理起草时查依据再定；③**“列不出候选”那句事实写直白**（§9 第 3 条，统筹建议、用户随“按建议”定）：写明哪一边超出、超出多少，距离口径先按 `candidates` 代码核实；④一次性指令里的等待照旧不做；⑤里思考认识超长只记读数。统筹换会话（接力说明第十五版），由新统筹会话起草 M-3h 决策稿。
