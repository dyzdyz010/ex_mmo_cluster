# NPC 下一轮（M-3h）：表思考能记下料源、列料源时作候选；“一次勘察盖不住”写明哪一边超出多少（2026-11-29）

> 状态：离线实施完成，harness 冻结 `c424aa2a33914403`（2026-11-29T16:43Z），实跑准备中。用户 2026-11-29 定了这一轮做哪几条（§一），并在起草中定了料源的写法（§一 ②′）；本稿补实施细节、依据、测试矩阵与次序。决策项 D-1–D-4。
> 上一轮：M-3g（[决策稿](2026-11-28-npc-m3g-idle-wait-facts-and-noted-durations-decision.md)）；总框架稿 [2026-11-25-npc-four-layer-framework-decision.md](2026-11-25-npc-four-layer-framework-decision.md)；
> 证据：M-3g 实跑按环节报告 `.demo/observe/npc-three-loop-m3g-20261128/report/per-link.md`；分稿 `.demo/observe/npc-three-loop-m3g-20261128/steps/m3h-part-{a,b}.md`（都不进 git，路径相对仓库根）。

## 一、起因与用户的决定

**起因（M-3g 实跑 6 次，冻结指纹 `48e7a2a8c760cb27`）**：判定 J-0–J-16 全部成立，harness 各环节照契约；断点仍在“会话之后改心智、开新帧”这一半（`per-link.md` §2、§4.5）：

- 参数槽 none_fits 17 次里 source 7、place 4、region 4，补槽 10 次之后有新帧只 1 次；模型想把料堆盒子与回程坐标写死进经验，被契约拒 7 次（§4.5、§5）。
- walled-2 远处料场两次造不出帧；那句“列不出候选”的事实，模型读成矛盾（outer14 seq 1259 “8×6 columns — that seems within 32. But 31.2 m away... each side within 32 m. Confusing”）。

**用户的决定**（2026-11-29T14:35Z；统筹按报告 §9 列五条与建议，用户原话「1 按不处理，2 做」，前一句「按照你的建议来」，已记进 M-3g 稿 §十二 末条）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ① | 只剩几小时后的条目时由什么请表思考：不处理，只记读数 | 不做 |
| ② | 别的语义类型的补值（重提 M-3g 的“只做 duration”，用户同意扩）：照 M-3g D-3 / D-4 让表思考写下的值进候选、仍由 Jev 选，不让表思考直接把值交进槽 | D-2、D-3、D-4 |
| ③ | “列不出候选”那句事实写直白：写明哪一边超出、超出多少；距离口径先按代码核实 | D-1 |
| ④ | 一次性指令里的等待（⑥）照旧不做；⑤ 里思考认识超长只记读数 | 不做 |
| ②′ | 起草中统筹报：分稿 A 提议的心智原子 `note_source` 与用户 2026-11-24 定的“不另设‘我知道的料源’一栏（料源同点位：区域 → 系统函数现查 survey 列候选）”冲突（[三循环框架稿](2026-11-23-npc-three-loop-framework-decision.md) §进度 2026-11-24 条）。用户 2026-11-29（14:49Z–14:54Z 之间）选“推翻，加 note_source” | D-2、D-3 |

## 二、目标与范围

- **目标**：（1）“一次勘察盖不住”那句原因只写判据比的那个量里超出的项；（2）表思考能给一处料源（盒子 + 材料）记下名字，之后列料源时它作为候选列出、附此刻勘察到的事实，仍由 Jev 选；（3）表思考知道 `note_region` 记下的区域中点会在选地点时列出。
- **范围**：harness（`.demo/observe/npc-three-loop-m3h-20261129/`，由 M-3g 冻结版复制；M-3g 目录冻结不动）与诊断脚本；不改 `apps/` 产品代码与协议，不改桥。
- **不在范围**：①、④、⑤；契约 `arg_sources`、`semantic_types.json` 的类型与角色、G0；经验里的料堆仍不收字面值；quantity、count、route、site、person 等别的类型（§七 风险 9）。
- **旧数据**：M-3g 与本轮结构相同，M-3g 的读数作对照基线；旧快照里没有 `sources_noted` 栏，照 M-3g 做法由那一轮的冻结脚本读，不加兼容。

## 三、决策项

代码引用指 M-3g 冻结版 `.demo/observe/npc-three-loop-m3g-20261128/harness/`（指纹 `48e7a2a8c760cb27`），产品与桥的行号指当前检出。D-1 由分稿 B（统筹自写）、D-2–D-4 由分稿 A（单独代理）起草，统筹核对引文与代码行后合成；各项末“统筹定”一行是统筹按用户 2026-11-26 定的分工补的。

### D-1 “一次勘察盖不住”的原因：只写超出的项与超出多少

- 问题与证据：
  - walled-2 828 日 07:00 事实 32（seq 1239，`cannot_start` / `no_candidates`，s64 的 source 槽）：`… in the area "the stone ridge to the north-west" (columns (13, 9)–(20, 14)): it is 31.2 m from me and a survey of it takes 8 × 6 columns, beyond what one survey covers (at most 32 columns a side, each side within 32 m of me), so nothing was run.`；随推送心智进了之后 17 个请求；outer14 r1 seq 1259 读成矛盾（§一）。
  - **口径核实**：判据是产品 `NpcServer.Perception.prepare/3` 的 survey 分支（`apps/npc_server/lib/npc_server/perception.ex:151-154`）——每边不超过 `survey_columns` 列，且 `x0 >= px - reach and x1 <= px + reach and z0 >= pz - reach and z1 <= pz + reach`，即**每条边在它那一轴上离自己不超过 32 m**；harness `candidates._beyond_one_survey`（`candidates.py:697-701`）照抄这一判据。句子里的距离却是 `_dist(ctx, *_columns_centre(region))`（`candidates.py:765`）——**到区域列中心的水平直线距离**，不是判据比的量。点位那句 `SITES_BEYOND`（`candidates.py:515-516`、`557`）同样填桥回的 `distance_m`（桥注明“区域中心离自己的水平距离”，`.demo/observe/npc-three-loop-m3-20261123/bridge/bridge.exs:358`）；桥另回的 `window_max_offset_m`（`bridge.exs:635-637`，“与 Perception.prepare/3 的 reach 护栏比的那个量”）harness 没用。
  - 复算 seq 1239：最近位置（seq 1233）(20.59, 43.03)；z0 = 9 → 43.03 − 9 = **34.0 m，超 2.0 m**；其余三项判据量 7.6、−0.6、−29.0（负值即那条边在自己这一侧），8 × 6 列，都在界内；到中心 (17, 12) 的直线距离 31.2 m。句子写了一个在界内的量、没写超出的那个量，模型照字面读出矛盾是读对了。M-3g 六次里这种原因 1 次，点位那句 0 次。
- 定了什么：
  1. `candidates` 加纯函数 `survey_overshoot(box, at) → [str]`：box 是列闭区间，at 是自己的水平位置；按产品判据逐项比，返回超出的项，次序固定：x 列数、z 列数、x0 边、x1 边、z0 边、z1 边；界内返回空表。
     - `OVER_COLUMNS = "it is {n} columns along {axis}, {n − 32} more than the {32} one survey takes"`
     - `OVER_REACH = "its edge at {axis} = {c} is {d:.1f} m from me along {axis}, {d − 32:.1f} m more than the {32} m one survey reaches"`（d：x0 边 `px − x0`、x1 边 `x1 − px`，z 同理）
  2. `_beyond_one_survey` 改为 `bool(survey_overshoot(…))`，判据只写一份（AGENTS §2.2 第 2 条），真值表不变。
  3. 料源：`SURVEY_BEYOND = "one survey cannot cover it — {}"`（各项以 “; ” 相接）。seq 1239 那一刻成句：`… (columns (13, 9)–(20, 14)): one survey cannot cover it — its edge at z = 9 is 34.0 m from me along z, 2.0 m more than the 32 m one survey reaches, so nothing was run.`
  4. 点位：`SITES_BEYOND = "one survey cannot cover the ground checked for this design (the area and {e} columns around it) — {}"`，box 取桥回的 `window`、at 取桥回的 `position` 的 x、z，e = `rx0 − wx0`。“盖不住”仍由产品判（`surveyed = false`），harness 只解释；`distance_m` 不再进句子（仍在 `sites` 日志）。
  5. 不写到中心的直线距离与界内的尺寸；不写方位词，只用模型在 “columns (…)–(…)” 里看得到的坐标。外框 `decide.NO_CANDIDATES_FACT`、事实种类、写者、`reason_kind` / `reason_detail` 不变；`find_places` 与点位槽共用 `site_places`（U-25），一起变。
- owner 模块：`candidates`（`survey_overshoot`、四个常量、`_beyond_one_survey`、`_sources`、`site_places`、模块说明“料源”一段）。
- 可观测面：`fact.text`、`listing.none_because`；`sites` 日志已记 `window`、`position`、`window_max_offset_m`，可离线复算。不加字段。
- 依据：事实文字的措辞修正，不是 AGENTS §2.2 第 8 条所指的实质性技术决策；取法依 §2.2 第 3 条（“盖不住”的唯一判据在产品 `Perception.prepare/3`，事实只报它比的那个量，与桥 `window_max_offset_m` 同一口径）与用户口径 `npc-prompt-plain`。
- 原创决策：否。

### D-2 心智原子 `note_source`：表思考给一处料源记下名字

- 问题与证据：
  - walled-2：outer10（seq 878 推理）已 `note_region` 记下 “the stone ridge to the north-west” (13, 9)–(20, 14)。827 日 07:31 离得近时 source 槽对它现查列出 32 个地表盒子、按距离只显示 8（seq 943，`shown 8`、`total 32`），Jev none_fits（seq 944，0.7）→ 收窄回退 → 区域槽 none_fits（seq 950，0.91）→ `slot_open` outer12：r1 seq 963 推理 “the region for source parameter needs the ridge region, but it wasn't listed”，改写成一次性指令 c58（盒子 `[[13,509,9],[20,512,14]]`、材料 11）；828 日 07:00 在小屋旁时那一块超出一次勘察 → 造不出帧（D-1 的 seq 1239）；outer15 r1 seq 1284 “I'll turn it into a proper way instead of retyping it every morning.”，写成经验被契约拒。
  - pit-2 outer7 r4 seq 605：三条经验写死料堆盒子，“I stuck the exact values into three ways so nothing gets left to guesswork later.”，契约拒（seq 620 `session_end`）。pit-3 outer11 seq 1017：同一盒子写进一次性指令 c59。
  - 模型要的值形状都是**盒子 + 材料**，与 source 角色（`box`、`material`）一一对应，而且要反复用。
  - 值会过期：pit-3 outer11 r2 seq 999 “stone cells at y=512 remain at (21-22, 32-35) — 8 cells”，模型仍写 21–23 的盒子；同一刻现查列出的是 (21, 512, 32)–(22, 512, 35)（seq 981）。
- 定了什么：
  1. **原子**（只给表思考）：`note_source {name, box: [[x0,y0,z0],[x1,y1,z1]], material}`。接纳查：名字不与已记的料源重名（`source_name_taken`，原样字符串比较，同 Q6）、两角次序（x0 ≤ x1、y0 ≤ y1、z0 ≤ z1）、`material` 的类型照 source 角色的 schema；**不查大小、不查此刻里面有没有料**（同 `_check_note_region`，`accept.py:844`）。只追加、不改不删；要换就另起名字（同命名区域）。
  2. **存储**：`store` 新栏 `SOURCES_NOTED`，读函数 `named_sources(snap)`（名 → 记录，带记下的时刻 `at`）；列举器、推送心智、接纳边界都调它。
  3. **约束段**：`formats.OUTPUT_TEXT["note_source"]` 写输出什么、为了什么、一个例子（例子离线过 schema）：输出名字、盒子与材料，为了以后在包含它的区域里取料时它被列出来选。
  4. **推送心智**：有记下的料源时多一区（名字、盒子、材料、记下的时刻）；没有时推送心智逐字不变。
  5. **契约不放松**：`arg_sources` 不改，经验里 box 仍不收字面值，也不加“按料源名固定”的写法（M-3e D-7 的 `sem.region` 只给区域）；`contract_sha` 不变。记下的料源是心智里的知识，不是经验里的值。`semantic_types.json` 只改 source 的 `about` 一句（不在 `arg_sources` 里）。
- owner 模块：`formats`（schema、约束段）、`accept`（`_check_note_source` / `_apply_note_source`）、`store`（栏与 `named_sources`）、`render`（一区）、`semantic_types.json`（`about`）。
- 可观测面：`session_end.accepted / rejected`（`note_source`）；`write` 事件（column `sources_noted`）；推送心智原文。
- 依据：见 D-3 末（三项合写）。
- 原创决策：是（部分），见 §五 O-1。
- 统筹定：写在哪取“心智原子 + 命名表”，不取 M-3g D-3 那样的条目字段（分稿 A“写在哪”比较表）：料源是世界里的一处东西，与哪条条目无关，要跨条目、跨天复用（seq 1284 “every morning”）；一个方式可有两个 source 槽（`restock_two_and_build` 的 a / b），条目字段要按参数名对应、模型得知道方式的参数名。收窄由所选区域给（D-3）。

### D-3 列料源时多一种来源 `noted`，附此刻的事实

- 问题与证据：同 D-2；`candidates._sources`（`candidates.py:760`）现在只对所选区域现查 survey 聚成盒子；`ORDER_BY["source"] = "wanted_material_then_distance_m"`（`candidates.py:118`），`LIST_CAP = 8`（`candidates.py:91`）。
- 定了什么：
  1. **只在所选区域里列**：前面区域槽选定区域 R 后，先列命名料源里**盒子的列范围整个落在 R 里**的，再列 survey 盒子。R 外的不列（收窄的意思是在 R 里取）。`SOURCE_NOTED = "noted"`；value `{box, material}` 与 survey 候选同形。
  2. **排在现查之前**：`ORDER_BY["source"]` 改为 `noted_then_wanted_material_then_distance_m`，order_value `[0 记下的 / 1 现查的, 设计要不要 0/1, 距离]`（照 prefab `[0, −上次选用] / [1, 启动次序]` 的先例）。理由：seq 943 现查 32 个只显示 8，混排会把记下的挤出上限，等于没写。
  3. **附此刻的事实、不当门槛**：候选文字 `NOTED_SOURCE_TEXT = '{name} (I noted it at {at}): material {m} in cells {lo}–{hi}, {d}; {now}'`（`{d}` 距离写法同现查候选）。`{now}` 只来自这一次列举本来就对 R 做的那一次 survey，不另发查询：
     - 查到了：`"the survey just now shows {n} ground cell{s} of material {m} with no placer in its columns"`——数盒子列范围里地表格是该材料、高度在盒子 y 范围内、没有放置者的列；n 可以是 0，照写。survey 只看地表，句子只说 ground cells，不推断地表以下。
     - 查不了（R 超出一次勘察、survey 失败或被拒）：`"not checked just now: "` + 现有原因句（D-1 的 `SURVEY_BEYOND` / `SURVEY_FAILED` / `SURVEY_REFUSED` 填好的那句）。此时 survey 盒子 0 个，记下的照列；`none_because` 只在一个都没列出时写——walled-2 seq 1239 那种情形由此变成可选。
     - 选不选、空不空由 Jev 看着事实判（`npc-estimates-are-reference`：事实交判断者，不作门槛、不自动丢）；选到已空的 → gather 失败 → 现有结局事实，不加新路径。
  4. **同值留它**：与某个 survey 盒子逐值相同时 `_dedupe` 留先出现的 noted 一项（同 M-3g D-4 第 3 条）。
  5. **不另设界外规则**：第 2 步查定 gather 原子的 `box` 只规定形状、`material` 只是整数，G0 方式的参数同样没有数值界限，没有可比的界；不拿 look 的 512 格上限另作门槛（AGENTS §2.2 第 7 条），不实现“界外不列”。日后参数 schema 有了界限再照 M-3g D-4 第 4 条加（统筹定 2026-11-29）。
  6. **没记过时**：命名料源为空时 `_sources` 的候选、`skipped`、`none_because` 与改前逐字相同；`listing.order_by` 字符串变（风险 2）。
  7. **仍只由 Jev 选**：选项仍是列出的键 + none_fits；`frame_binding` 只有决策循环写，`note_source` 不碰帧与槽。
- owner 模块：`candidates`（`_sources`、常量、`ORDER_BY`、模块说明“料源”）。
- 可观测面：`listing.listed[].source = noted` 与文字里的此刻事实；`listing.skipped` 新原因；`jev.choice`；之后 `step(gather)` 的结局。
- 依据（D-2、D-3 合写；引文是分稿 A 读的原文）：
  - Park et al. 2023《Generative Agents》§5.1（arXiv 2304.03442v2 HTML）：“As the agents navigate the sandbox world, they update this tree to reflect newly perceived areas.”；选地点时 “Recursively starting at the root of the agent's environment tree, we prompt the model to find the most suitable area.”。适用：代理自己积累的地点知识成为日后选地点时列给模型的范围，选仍由模型在里面挑。不适用处：那里一步提示词就选定并执行，我们分成写者（表思考）与选者（Jev）（用户定）；环境树只到区域 / 物体，没有“料源盒子”一级。
  - Amazon Alexa Dialog 接口参考 `Dialog.ElicitSlot`：“Sends Alexa a command to ask the user for the value of a specific slot.”、“Dialog.ElicitSlot does not perform any slot validation.”。适用：问回值的一方（我们的 `slot_open`）与校验值的一方分开；取舍：Alexa 把答回的值直接填进槽，我们只让它成为候选（用户定）。
  - M-3e D-7（固定区域里“料堆、点位照旧按当时的世界列”）：本稿不改，只在同一列举里多一种来源。
  - 没查到：“一方写下值、另一方在列举结果里选”的现成出处（同 M-3g D-4）；HTN / PDDL 参数绑定没取到原文。
- 原创决策：是（部分），见 §五 O-1。

### D-4 收窄回退：试过的区域里新记了料源，重列区域槽时不再跳过它；`note_region` 约束段一句

> （2026-12-01 拆除，被 [整洁化与直接填槽稿](2026-12-01-npc-direct-slot-binding-and-cleanup-decision.md) D-1/D-2/D-3 取代；M-3h D-1/D-2/D-3 保留有效。）

- 问题与证据：
  - source none_fits 走收窄回退（plan §13 B-7，统筹 2026-11-24 定；`decide.py` 模块说明“收窄槽回退”一段）：撤区域绑定、把 R 记进帧的 `tried_regions`，重列区域槽时**不列 R**，区域槽 none_fits 才 `slot_open`。walled-2（seq 944 → 950 → outer12）、pit-3（seq 982 → 988 → outer11）、pit-1（seq 583 → 589 → outer7）都走这一路。表思考在 `slot_open` 里给 R 记下料源后，重问区域槽仍跳过 R，D-3 的“补写 → 重问列出它”就断了；seq 963 “the ridge region … wasn't listed” 正是这一跳过。B-7 跳过 R 的前提是“区域里列出的东西重列相同”，记下料源后这一前提对 R 不再成立。
  - place 4 次 none_fits：walled-1 outer11 r1 seq 1198（place none_fits seq 1190 之后的 `slot_open`）“could I add the stand as a place? Not a tool for that except note_region (regions for columns, not a place).”——随后写一次性指令；pit-2 seq 605 经验里写死 travel 坐标被拒。现有写法够用：pit-3 outer12 r6 seq 1075 被拒后自己 `note_region` 了单列区域；M-3f D-2 已把广场按单列登记；`_places` 已列“我知道的区域”的中点。pit-1 seq 1074 那次要的 (25.5, 36.5) 本已列出（seq 1073 v3），不是缺值。
- 定了什么：
  1. `candidates._regions` 的跳过条件加一项：R 为某个料源槽试过之后（`tried_regions` 记录的时刻）有盒子落在 R 里的命名料源被记下 → 照常列 R、不计 `TRIED_SKIPPED`；问法末尾 `TRIED_FOR` 照写试过的事实不变。只对 source 槽的收窄生效，site / route 不变。`tried_regions` 记录多一个 `at`（`retry_region` 写入时的游戏分钟）。
  2. 不为 place 加原子或字段（AGENTS §2.2 第 1 条）：`formats.OUTPUT_TEXT["note_region"]` 在 “so that my ways can name it and things in it can be listed.” 之后加一句 `"Its middle is listed when a place is picked; one column notes one spot."`，例子不变；`_places`、`_known_regions` 不改。region、site、region_columns / cells 已由 `note_region` 覆盖，不改。
- owner 模块：`candidates`（`_regions`）、`store`（`retry_region` 记录多 `at`）、`decide`（模块说明 B-7 一段加一句）、`formats`（`note_region` 一句）。
- 可观测面：`listing.skipped` 的 `TRIED_SKIPPED`；`narrowing_retry`；工具表摘要；place 候选里命名区域中点被选的次数。
- 依据：B-7 自己的前提（上面）；AGENTS §2.2 第 3 条（派生判断只依当前事实）；用户口径 `npc-output-constraint-sections`、`npc-prompt-plain`。
- 原创决策：第 1 条是（框架内部簿记的修补，没有对应外部做法），见 §五 O-2；第 2 条否。
- 统筹定：B-7 是统筹定的，按此改；place 只改约束段一句。

## 四、流程图

```mermaid
flowchart TD
  subgraph W["D-2：表思考记下料源"]
    T["表思考 note_source（名字、盒子、材料）"] --> A{"接纳：重名 / 角次序"}
    A -->|收| N["命名料源表 sources_noted（只追加）"]
    A -->|拒| R["原因回同一会话"]
  end
  subgraph L["D-3 / D-4：开帧选值"]
    G["区域槽：Jev 选区域 R（试过且其后没记新料源的不列）"] --> S["source 槽：先列 R 里记下的（附此刻勘察事实），再列现查盒子"]
    N --> S
    S --> J{"Jev：参数槽"}
    J -->|选列出的键| B["bind → gather"]
    J -->|none_fits| F["收窄回退：R 记为试过 → 回区域槽"]
    F -->|区域槽 none_fits| O["slot_open → 表思考（可 note_source）"]
    O --> G
  end
```

## 五、原创决策汇总（AGENTS §2.2 第 8 条；实施前报用户）

| 编号 | 决策 | 检索范围 | 现有做法为什么不直接适用 | 风险 | 不变量 | 验证 |
|---|---|---|---|---|---|---|
| O-1 | D-2 / D-3：心智原子 `note_source`（用户 2026-11-29 定，推翻 11-24 的“不另设料源栏”）；只在所选区域里列、排在现查之前、附此刻同一次 survey 的事实、查不了也照列、0 也照列；同值留 noted | Generative Agents §5.1；Alexa `Dialog.ElicitSlot`；HTN / PDDL 未取到原文 | “代理积累的地点知识日后列给模型选”有出处，但没有“料源盒子”一级，也没有“一方写下、另一方在列举结果里选”的分工 | 记下的越积越多挤掉现查；Jev 选到已空的盒子；地表以下的料被写成 0 | 槽值只由决策循环在 Jev 选了列出的键时写；没记过时列举结果逐字不变；契约与 `contract_sha` 不变；此刻事实只来自同一次 survey | V-6–V-17 |
| O-2 | D-4 第 1 条：收窄回退里，R 试过之后记了 R 里的料源 → 重列区域槽不跳过 R | 同上 | 框架内部簿记（B-7），没有对应外部做法 | 同一帧多一轮区域问答 | 受“每槽一次 slot_open”与造不出帧封顶 | V-15、V-19 |

O-1 的核心（加 `note_source`）用户 2026-11-29 已定；只在区域里列、排在前、附事实三处取法与 O-2 是本稿的，随稿报用户。D-1、D-4 第 2 条不是原创决策。

## 六、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；夹具一律从现成代码路径产出）

夹具：料源经 `accept` 交 `note_source` 的工具实参写进存储，不手写快照；盖不住的点位回应用桥录下的形状（含 `window`、`position`、`surveyed: false`）；位置与区域取自 walled-2 seq 1233 / 1239 的值。

| 编号 | 环节 | 失败模型 | 证伪的断言 | 证据字段 | 步 |
|---|---|---|---|---|---|
| V-1 | 系统函数 `survey_overshoot` | 报错了量或漏项 | 表驱动：seq 1239 那一刻（box 13, 9, 20, 14；at 20.585, 43.027）→ 恰一项、逐字为 `its edge at z = 9 is 34.0 m from me along z, 2.0 m more than the 32 m one survey reaches`；33 × 33 窗口 → 两项列数、x 先 z 后；列数与边同时超 → 列数在前；恰 32 列、恰 32.0 m → 空（同产品 `<=` / `>=`） | 函数返回 | 1 |
| V-2 | 系统函数（判据不变） | 改写时判据变了 | 一组盒子与位置（含上面各例与界上各例）上，新 `_beyond_one_survey` 与冻结版判据逐个相同 | 函数返回 | 1 |
| V-3 | 记忆（事实文字，料源） | 句子没改或外框变了 | `test_decide` “an area beyond one survey” 一例按新句改期望（全句逐字）；`reason_kind` / `reason_detail` / refs 不变 | `fact` | 1 |
| V-4 | 记忆（事实文字，点位）与查询 | 点位槽与 `find_places` 不一致 | “区域超出一次 survey” 一例按新句改期望；同一处境 `find_places` 的 `none_because` 与点位槽逐字相同 | `fact`、查询回执 | 1 |
| V-5 | 提示词（措辞） | 带评价词 / 已删措辞 | D-1、D-3 的新常量与成句：`candidates.EVALUATION_WORDS`、`report.PLAN_EVALUATION_WORDS` 整词 0，`mind.REMOVED_WORDING` 子串 0 | 常量 | 1、3 |
| V-6 | 接纳（收） | 合法的没进心智 | 一条合法实参 → `sources_noted` 多一条、`named_sources` 取得到、`at` = 接纳时刻 | `write`、快照 | 2 |
| V-7 | 接纳（拒） | 坏的收了 / 原因没交回 | 重名 → `source_name_taken`；角次序反、缺字段、材料类型不对 → 拒；整条不进；原因回同一会话 | `session_end.rejected` | 2 |
| V-8 | 提示词（约束段、工具表） | 缺约束段 / 波及别的工具 | `note_source` 段写输出什么、为了什么、一个例子，例子过 schema；`note_region` 段多那一句；别的工具 `parameters` 与冻结版逐字相同；`strict_problems == []`；里思考工具表不变 | 工具表摘要 | 2 |
| V-9 | 推送心智 | 看不见记下的 / 没写时变了 | 有记下的料源时多一区（名字、盒子、材料、时刻）；没有时推送心智逐字不变 | 渲染原文 | 2 |
| V-10 | 契约与 G0 | 契约被放松 | `contract_sha` 与冻结版相同；G0 16 条照过契约；经验里 box 字面值仍拒；`semantic_types.json` 只差 source 的 `about` | `boot.contract_sha`、`experience_check` | 2 |
| V-11 | 系统函数 `candidates`（出现、source） | 记下的没列出或 source 错 | 选了包含它的区域 → 首项 source `noted`、value 与记下的逐值相同、文字含名字、记下的时刻与此刻事实 | `listing.listed` | 3 |
| V-12 | 系统函数（没记过） | 没写过时行为变了 | 命名料源为空：`_sources` 的候选、`skipped`、`none_because` 与改前逐字相同 | `listing` | 3 |
| V-13 | 系统函数（收窄） | 越出所选区域 | 盒子列范围不整个在 R 里 → 不列 | `listing.listed` | 3 |
| V-14 | 系统函数（过期） | 静默丢或当门槛 | survey 数到 0 → 仍列、事实写 0；R 超出一次勘察 → 列、事实写 “not checked just now: ” + D-1 那句、`none_because` 空；survey 失败 → 同样写原因 | `listing` | 3 |
| V-15 | 系统函数（同值、上限） | 被去重 / 被挤掉 | 与 survey 盒子同值 → 留 noted；survey 32 个时 noted 仍在前 8 | `listing` | 3 |
| V-16 | 模块（谁能写槽） | 表思考绕过 Jev | 选项 = 列出的键 + none_fits；`frame_binding` 的写者只有 `decide`；`note_source` 不写帧与槽 | `jev.options`、`store.COLUMNS` | 3 |
| V-17 | 系统函数（place） | 单列区域的中点不是那个点 | `note_region` 单列 (x, z) → place 候选中点 (x + 0.5, z + 0.5) | `listing` | 3 |
| V-18 | 闭环（`LoopTest`，fakes） | 写下到执行断了 | `note_source` → `add_todo`（gather_and_return）→ 开帧 → 区域 → source 列出 noted → 假 Jev 选它 → `bind` → gather 执行（假桥） | 各事件 | 4 |
| V-19 | 闭环（补槽） | 补写后重问仍不列 | source none_fits → 收窄回退 → 区域 none_fits → `slot_open` → 假表思考 `note_source` R 里的一处 → 重问区域含 R → source 列出它 → 选它；对照：什么都不写 → 照旧跳过 R | `narrowing_retry`、`listing`、`jev` | 4 |
| V-20 | 诊断脚本 | 读数算错 | 构造的日志：`note_source` 收 / 拒、noted 列出 / 选中 / 此刻 0 / 没查各一例；盖不住一类 `cannot_start` 一例 | 诊断输出 | 4 |

## 七、风险

1. **记下的越积越多**，在 R 里排在前面挤掉现查盒子（上限 8）。读数先看；不加数量上限（加了就是门槛）。
2. `ORDER_BY["source"]` 字符串改了，`listing.order_by` 与 M-3g 日志不逐字相同；诊断按新键读。
3. survey 只看地表，事实里的 0 可能是料在地表以下，Jev 可能读成空；句子只说 ground cells，不推断。
4. Jev 选到已空的盒子 → gather 失败 → 现有结局事实与 `stop_and_think`；读失败次数。
5. 模型把料源写得极大；接纳不查大小（同 `note_region`），gather 的参数 schema 也没有界限，交 gather 执行时由产品照常拒（结局事实）；读被拒的原因。
6. D-4 第 1 条让同一帧可能多一轮区域问答；受“每槽一次 slot_open”与造不出帧封顶。
7. D-1 出现次数少（M-3g 1 次），读数可能为 0；不为它造场景。harness 照抄产品判据，产品改护栏而 harness 没跟时句子会与 `surveyed` 不符——现状已是同一份照抄，本稿收成一处，不加运行时比对。
8. 记下的料源只在选了包含它的区域时列出：模型记了料源、却没有包含它的命名区域时列不出。约束段例子写明“在包含它的区域里取料时列出”，读数看 `note_source` 之后有没有同时 `note_region`。
9. **别的类型**：quantity、count 的值不随世界过期，可照 `how_long` 推广为条目字段；route、site、person 只能按此刻世界列。本轮都不做，读数之后作下一轮候选交用户定。

## 八、实施次序

做法同 M-3g §八：第 0 步统筹把 M-3g 冻结版的 `harness/`、`configs/`、`scripts/` 复制到 `.demo/observe/npc-three-loop-m3h-20261129/`，基线全绿、记指纹，M-3g 目录冻结不动；之后每步一个单独代理会话、**串行**、先红后绿、原位变异逐字节恢复，不跑 live、不调模型；统筹逐步在文件里核对。用户本周额度偏紧，步子比 M-3g 切得大。

| 步 | 内容 | 改哪些模块 | 依赖 | 测试 |
|---|---|---|---|---|
| 0 | 复制 M-3g 冻结版，基线全绿，记指纹；`steps/verify.sh`、`steps/brief-common.md`、`plan.md`（统筹） | — | — | 现有测试 |
| 1 | D-1：`survey_overshoot`、两句型与两项常量，`_beyond_one_survey` 改调它，`_sources` / `site_places` 成句，模块说明，现有两例改期望 | `candidates`、`test_decide` | 0 | V-1–V-5 |
| 2 | D-2 + D-4 第 2 条：先查 gather 盒子的参数界限（写进回报，供第 3 步）；`SOURCES_NOTED` 栏与 `named_sources`；`note_source` schema、约束段与例子；接纳查与写；推送心智一区；`note_region` 一句；source `about` 一句 | `store`、`formats`、`accept`、`render`、`semantic_types.json`、测试 | 0 | V-6–V-10 |
| 3 | D-3 + D-4 第 1 条：`_sources` 先列记下的、此刻事实、常量、`ORDER_BY`；`_regions` 跳过条件与 `tried_regions` 的 `at`；`decide` 模块说明 | `candidates`、`store`、`decide`（说明）、测试 | 1、2 | V-5、V-11–V-17 |
| 4 | 闭环两条；诊断读数（§九） | `test_run`、`fakes`（按需）、`scripts/diagnose_m3e.py`、`test_diagnose_m3e.py` | 3 | V-18–V-20 |
| 5 | 全量离线：`run.py dry` 三段四项 0；测试循环 10 次、整份 `test_run` 串行多跑几次；量工具表（只多 `note_source` 与 `note_region` 一句）；重算指纹、冻结 | — | 1–4 | 全部 |

## 九、实跑读数与花费（实施完另写实跑计划；这里只定要读什么）

场景、次数与上限同 M-3g（`configs/trapped.json`；pit / walled 各 3 次，前 2 次小规模）。判定沿用 M-3g 的 J-0–J-16；J-12 的工具表摘要按第 5 步冻结时量的新值；J-13 的推送心智比对含料源一区。

| 读数 | M-3g 基线（6 次） | 看什么 |
|---|---|---|
| `note_source` 写 / 收 / 拒；名字与盒子是不是模型想要的料场（人读推理） | —（新） | 模型用不用（D-2） |
| source 列举里 noted 列出 / 被选 / 选后 gather 结局；此刻事实为 0 或“没查”时被选的次数 | —（新） | D-3、风险 3、4 |
| source none_fits / 列举；`cannot_start(no_candidates)` | 7 / 26；2（都在 walled-2） | 预期变少，不承诺 |
| 经验字面值违例；契约拒；一次性指令里写 gather 盒子的 | 20；7；22 次 `add_command` 含 gather | 模型还写不写死 |
| 收窄回退后又列出试过的 R 的次数；`slot_open` 之后有新帧 | 0；1 / 10 | D-4、闭环 |
| place none_fits；单列 `note_region`；命名区域中点被选 | 4 / 44；1（pit-3 seq 1075）；— | D-4 第 2 条 |
| 盖不住一类 `cannot_start` 次数；之后会话推理里有没有把距离读成矛盾（人读） | 1；1 | D-1 |
| 只在等到点的空等、空档里的事实判停（只记，①不处理） | 7,253 分钟；15 / 2 | 不挡 |
| 花费 | 1.38 美元（6 次有效） | 整轮硬上限仍 15 美元、新账本 |

## 十、待用户定

1. （2026-11-29 用户定，14:49Z–14:54Z 之间）料源写法取心智原子 `note_source`，推翻 2026-11-24 的“不另设料源栏”（§一 ②′）。
2. 随稿报用户、无异议即照做：§五 O-1 的三处取法（只在所选区域里列、排在现查之前、附此刻事实且 0 与“没查”都照列）与 O-2（收窄回退不再跳过新记了料源的区域）。
3. 统筹定、报结果的：D-1 全部；place 只改 `note_region` 约束段一句；region / site / region_columns 不改；别的类型不做（风险 9）；步子并成 0–5 步。

## 十一、对现行文档的回填清单（用户看过本稿后由统筹改；只加注、原文保留）

1. 三循环框架稿 §进度 2026-11-24 条“不另设‘我知道的料源’一栏”：加注“2026-11-29 用户推翻：M-3h D-2 加心智原子 `note_source`，料源列举多 `noted` 来源，现查照旧”。
2. 总框架稿 §1 表“语义类型与列举器、契约 `arg_sources`”与“心智原子”两行：加注 M-3h 多 `note_source`、source 列举器多 `noted`；契约不变。
3. 同稿 §3.5 `slot_open`：加注“补槽后表思考可经 `note_source` / `note_region` 让值进候选（M-3h）”。
4. M-3e D-6：加注“料堆在经验里仍不收字面值；记下的料源只进列举”；D-7：加注“固定区域里的料源列举多 noted 来源”，`note_region` 约束段多一句。M-3e 附录 B（`OUTPUT_TEXT`）：`note_source` 一段与 `note_region` 那一句的原文与中文对照；附录 C 推送心智多料源一区。
5. M-3f D-2：加注单列区域作“点”的写法已写进 `note_region` 约束段。
6. M-3g D-3 / D-4 与风险 13：加注“M-3h：source 取命名表而非条目字段（D-2 统筹定）；place 由 `note_region` 覆盖”。
7. M-3 `plan.md` §13 B-7（`.demo/`）与 `decide.py` 模块说明：加注 M-3h D-4 第 1 条的跳过条件（代码内文档在第 3 步做）。
8. M-3g `per-link.md` §4.5 末、§9 第 2、3 条：加注“M-3h D-1 核实距离口径（句子写的是到中心的直线距离，判据比的是各边在各轴上的距离；seq 1239 z0 边 34.0 m 超 2.0 m）；D-2–D-4 做第 2 条”。
9. harness 副本各模块说明与 `harness/README.md` 的 M-3h 节随各步改（实施步里做）。

## 十二、进度

- 2026-11-29T14:35Z：用户定这一轮做哪几条（原话与条目见 §一；M-3g 稿 §十二 末条）。
- 2026-11-29T14:41Z（第十六个统筹会话）：接手；用户答本周额度偏紧、步子切大。分稿 A 交单独代理会话起草（`.demo/observe/npc-three-loop-m3g-20261128/steps/m3h-part-a.md`，说明 `m3h-part-a-brief.md`）；分稿 B 统筹自写（`m3h-part-b.md`，距离口径按产品 `perception.ex:151-154`、harness `candidates.py:697-701 / 765`、桥 `bridge.exs:358 / 635-637` 与 walled-2 seq 1233 / 1239 核实）。第 0 步的复制与基线先做：M-3g 冻结版 61 个文件逐个 sha256 相同、指纹 `48e7a2a8c760cb27`，基线全绿（14:45Z；harness 121 / 147 / 156 / 79；scripts 142 / 100 / 14 / 19）。分稿 B 14:43Z 写成。
- 2026-11-29T14:49Z：分稿 A 写成，统筹核对：walled-2 seq 878 / 943 / 944 / 950 / 963 / 1284、pit-2 seq 605 / 620、pit-3 seq 981 / 999 / 1017 / 1075、walled-1 seq 1190 / 1198、pit-1 seq 1073 / 1074 的原文都在所标位置；`accept.py:844`、`decide.py` B-7 说明对过冻结版。统筹查出分稿 A 的 `note_source` 与用户 2026-11-24 定的“不另设料源栏”冲突（分稿 A 回报“无冲突”漏了），B-7 是统筹定的。
- 2026-11-29T14:54Z 前：统筹把冲突与证据报用户，用户选“推翻，加 note_source”。14:56Z 统筹合成本稿：D-1（分稿 B）、D-2 / D-3（分稿 A 的 A-1）、D-4（A-3 与 A-2）；步子并成 0–5 步。
- 2026-11-29T14:57Z：本稿提交；§五 O-1 的三处取法与 O-2 报用户（无异议即照做；第 3 步才用到）。第 0 步完成（`steps/brief-common.md`、`plan.md`），第 1 步（D-1，与 O-1 / O-2 无关）交单独代理会话。
- 2026-11-29T15:10Z：第 1 步（D-1）完成（单独代理会话）：`candidates.survey_overshoot`，料源与点位两句只写超出的项；V-1、V-2、V-5 先红后绿，变异 3 处。统筹核对文件、diff 与全部测试，指纹 `64333bcbd94040ee`。第 2 步（D-2 + D-4 第 2 条）交单独代理会话。
- 2026-11-29T15:27Z：第 2 步（D-2 + D-4 第 2 条）完成（单独代理会话）：`note_source` 原子（box、material 的 schema 取 gather 原子那两项）、`sources_noted` 栏与 `named_sources`、约束段与例子、推送心智“我记下的料源”一区（没记过时不出）、`note_region` 一句、source `about` 一句；V-6–V-10 先红后绿，变异 3 处；表思考工具表摘要 `5bf4dc241dd35695`、里思考不变。统筹核对文件、diff 与全部测试，指纹 `1449ee0790bce825`。统筹定：gather 参数没有数值界限，D-3 第 5 条改为不另设界外规则；`source_text` 第 3 步挪进 `candidates`（候选文字与推送心智共用）。第 3 步交单独代理会话。
- 2026-11-29T15:49Z：第 3 步（D-3 + D-4 第 1 条）完成（单独代理会话）：料源槽先列所选区域里记下的、附此刻事实，查不了也照列；收窄回退不再跳过试过之后新记了料源的区域。V-5、V-11–V-17 先红后绿，变异 4 处。统筹核对文件、diff 与全部测试，指纹 `f705a598f77407f7`。统筹定：存储的再试检查与跳过条件共用一个判据；“记下得更晚”取严格大于（大于等于会在同一游戏分钟里绕圈）；判定 1 的收窄回退核对按 D-4 改，归第 4 步。第 4 步交单独代理会话。
- 2026-11-29T16:13Z：第 4 步完成（单独代理会话）：闭环 V-18、V-19，判定 1 的收窄回退核对按 D-4 改（调同一判据），读数 R-53–R-57（记下的料源、noted 候选、盖不住一类的事实、重新列出试过的区域、地点里的区域中点）与 J-13 料源一区；变异 4 处。统筹核对文件、diff 与全部测试，指纹 `646ffbf3d14fa12c`。第 5 步（全量离线、冻结）交单独代理会话，实跑计划并行起草。
- 2026-11-29T16:43Z：**离线实施结束，harness 冻结 `c424aa2a33914403`**（第 5 步，单独代理会话：账本改名、dry 三段四项 0、测试循环 80 / 80、`test_run` 串行 5 / 5、表思考工具表 17 种 65,654 字符 `5bf4dc241dd35695`、里思考不变、驱动 `series_m3h.sh`）。统筹核对 diff 与全部测试。实跑计划 `.demo/observe/npc-three-loop-m3h-20261129/live-plan.md`（不进 git）写定。下一步 P-4、P-5、P-8 预检，然后小规模 2 次。
- 2026-11-29T16:45Z：实跑准备完成、小规模 h1（pit-1 → walled-1）起。P-4：隔离节点 `npcm2b` 与 PG 容器在跑，`apps/` 自 `3eed8b08` 只有 `d6cd78c5`（README）；P-5（16:43Z，`runs/p5-baseline/`）：Windows UDP 99 行（前几名 chrome、svchost、System、ChatGPT，没有 python）、WSL 4，Tcpip 4266 最近仍是 130444；P-8 预检：第一次统筹直接跑、没导出凭据，`MissingCredentials`、0 次请求 0 花费（`runs/aborted-precheck-1/`）；照驱动的读法导出后重跑（看护 `DONE rc=0`、UDP 102 → 98）：Jev 三问各 200，两表摘要 `5bf4dc241dd35695` / `df9a9f55a1d0df3a`、`strict_problems` 空，新工具表 DeepSeek 照收，表 / 里思考各 1 轮，事实问法末行形状对，0.0082 美元不进账本；P-9 核对通过。启动脚本 `steps/launch-h1.sh`。
- 2026-11-29T19:51Z：h1 系列末复位 `SERIES-DONE final reset ok`。小规模 2 次（pit-1、walled-1）J-0–J-16 全部成立、闭环链 53 / 53、R-45 不一致 0；note_source 3 次全收，noted 候选列出 2、被选 2、之后 gather 都 done；账本 0.62 美元。其余 4 次（h2：pit-2 → walled-2 → pit-3 → walled-3）19:51Z 起，启动脚本 `steps/launch-h2.sh`。
- 2026-11-30T02:00Z：walled-3 跑完（h2，墙钟 5,418.6 s、看护 `DONE rc=0 stop=[]`、未处理错误 0、0.25 美元）；h2 系列末复位 `SERIES-DONE final reset ok`。**M-3h 实跑 6 次跑完**（冻结 `c424aa2a33914403`；6 次都停在墙钟；作废 0 次，预检第一次没带凭据 0 请求不算）。统筹对六次出 `report/results.*`：J-0–J-16 全部成立，闭环链 142 / 144（pit-3 末尾到墙钟的 2 条，broken_at 空），R-45 不一致 0、缺字段 0。读数：note_source 6 次全收（4 次会话）；noted 列出 3、被选 3，之后 gather done 2、帧作废没跑 1（pit-3，回程地点槽 none_fits 后模型改写一次性指令）；盖不住一类 0、重列试过的区域 0（D-1、D-4 第 1 条无读数）；none_fits 10 / 158（M-3g 17 / 183）；出坑 6 / 6、小屋 6 / 6 立着。账本 1.61 美元 + 预检 0.008。看护：本线 UDP 0，Tcpip 4266 全程仍 130444，结束读数在 `runs/end-baseline/`。按环节报告交单独代理会话。
- 2026-11-30T02:11Z：按环节报告 `report/per-link.md` 写成（单独代理会话，173 行），统筹核对：J-1 121 帧、J-2 153、J-6 9、R-19 none_fits 10 / 158、R-30 补槽 9 / 8 / 0、R-48 13 段、R-10 指令 78 与 `results.json` 相同；引文 walled-1 seq 719 / 720 / 742 / 808 / 809 / 831、pit-3 seq 1041 / 1049 / 1052 / 1102、pit-1 seq 1446、pit-2 seq 893 都在所标位置。统筹改两处：§9 第 1 条不是重提“只做 duration”（本轮已扩到料源），断点是模型要的值已在列出的候选里、只在回答里说了没进心智；指令里写 gather 两轮口径不同（M-3g 22 是调用次数、本轮 26 是条目数），不比。要点：补槽 9 次之后新帧 0（M-3g 1 / 10）；source none_fits 7 → 1、经验字面值违例 20 → 0；D-1、D-4 第 1 条六次无读数；≥ 180 分钟空档 13 段 7,878 分钟（M-3g 12 段 5,335）。**M-3h 实跑结束**；下一轮候选（报告 §9）交用户定。
- 2026-11-30T02:13Z：用户定下一轮（M-3i）做哪几条（统筹按报告 §9 列三问与建议，用户三问都选建议项）：①**补槽消息写一句**（报告 §9 第 1、2 条）：只改提示词——补槽那条消息写明“我写进心智的，重问这一槽时会被读到”，配一个例子（记下偏好哪一项及理由、或记一处料源 / 区域），仍由 Jev 选，不加新原子；②**白天长空档**仍不处理，只记读数（报告 §9 第 4 条，用户 2026-11-29 定的照旧）；③D-1、D-4 第 1 条**不为它们另造场景**，等自然出现（报告 §9 第 3 条）；一次性指令里的等待、里思考认识超长照旧不做。
- 2026-11-30T02:17Z：M-3i 决策稿 [2026-11-30-npc-m3i-slot-open-write-hint-decision.md](2026-11-30-npc-m3i-slot-open-write-hint-decision.md) 起草（第十七个统筹会话）。
