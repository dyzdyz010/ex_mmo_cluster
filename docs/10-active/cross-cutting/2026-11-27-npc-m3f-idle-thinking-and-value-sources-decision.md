# NPC 下一轮（M-3f）：空闲时的表思考、“没有可做的事”的定义，值来源与写法的几处填补（2026-11-27）

> 状态：实施中（用户 2026-11-27 定 §十 第 1 条丙、对 §五 没提异议；丙的细节统筹补成 D-7）。决策项 D-0–D-7；用户定的部分见 §一，稿子只补实施细节、依据、测试矩阵与次序。
> 上一轮：M-3e（[决策稿](2026-11-25-npc-m3e-timeliness-and-way-sources-decision.md)、总框架稿 [2026-11-25-npc-four-layer-framework-decision.md](2026-11-25-npc-four-layer-framework-decision.md)）；
> 证据：M-3e 实跑按环节报告 `.demo/observe/npc-three-loop-m3e-20261125/report/per-link.md`（不进 git，路径相对仓库根）。

## 一、起因与用户的决定

**起因（M-3e 实跑 6 次，冻结指纹 `33fcc9bf0b49f1de`）**：判定 J-0–J-16 全部成立，harness 各环节照契约；断点都在“会话之后改心智、开新帧”这一半（`per-link.md` §3）：

- 会话没写计划之后再没有请求表思考：pit-1、walled-3 最后一次表思考 6 轮都在查询、没写条目，之后“此刻没有可做的事”按 F-8 去重不再请求，空等约 2,000 游戏分钟、停在墙钟（§3.1）；
- 30 次表思考会话很快用满（6 次里 4 次，834–3,184 s）：“没有可做的事”86 条里 61 条发出时还有只是没到时段或在等前驱的条目；日程跑一次就做完、时段剩一大段，walled-1 同一件事另写 16 次（§3.2）；
- `close_todo` 拿帧号当条目号被拒 6 次（§3.3）；起始知识里的广场不在 place 候选里，place 槽 none_fits 12 / 44、2 条经验因写死广场被拒（§3.4）；无参数查询 `query_balances` 因缺 `atom` 被拒 18 次（§2）。

**用户的决定**（2026-11-27；统筹在会话里给了七条候选的建议与理由，用户原话）：

- 对统筹的建议：「其他的都同意，但是1为什么要单独开机制？决策循环没有东西的时候不是就应该触发表思考？如果是为了防止表思考反复不产出待办，那要不要加一个加权量，决策触发思考的时候带上，每次决策发现没有东西的时候触发思考都带上，思考结果进系统的时候看看这个量，如果还没有新决策产生就累加，如果出现了就置0，如何？你评估一下是不是最佳方案」
- 对统筹按此评估后的细化（计数从事实序列数出、以事实交给表思考、清零按②的“不空”、这一轮不加退避、加两项读数）：「同意」

据此定下（M-3e 稿 §十一 2026-11-27T02:57Z 条）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ⑦ | 无参数查询收空参数对象（严格模式收不了就在工具说明里写明写法） | D-1 |
| ④ | 起始知识里的地点一律登记成启动区域，与人物卡同一份数据 | D-2 |
| ⑤ | 推送心智不显示帧号，写所属条目与槽名 | D-3 |
| ② | “此刻没有可做的事”只在没有可做、也没有会自己开始的条目（等到点、等未终结的前驱、正在执行）时成立（改总框架稿 F-H-13） | D-4 |
| ① | 不另加时钟：“没有可做的事”被会话处理后仍为空就再请（改 F-8 对它的去重）；连续次数从事实序列数出、写进事实文本交给表思考、代码不拿它作门槛；“清零”= 计划按②不空；这一轮不加退避；加两项读数（连续次数最大值、空转期间用掉的会话数） | D-5 |
| ③ | 条目带时段时 duration 槽多列“到时段结束”候选 | D-6 |
| ⑥ | 一次性指令里的等待先不做（④之后再看读数） | 不做，只读读数 |
| — | 不动：每次会话 6 轮、里思考只评价 / 丢弃 / 改写认识 | — |
| — | 诊断脚本游戏分钟起算点下一轮开头先修（统筹定，只影响读数） | D-0 |
| §十 1 | 丙：`wait_seconds` 定为 NPC 的游戏秒，实睡 `N / clock_rate`，上限按时段能有多长放大，长等待切片、片间查停（2026-11-27T04:30Z） | D-7 |

## 二、目标与范围

- **目标**：让“计划空了”这一状态由同一条路径持续交回表思考、直到它写出条目；不让“只是在等”的状态占用表思考会话；补齐值来源（起始地点、到时段结束的时长）与写法（帧号、无参数查询），去掉 M-3e 实跑里反复出现的几类拒绝。
- **范围**：harness（`.demo/observe/npc-three-loop-m3f-<日期>/`，由 M-3e 冻结版复制；M-3e 目录冻结不动）与其诊断脚本；不改 `apps/` 产品代码与协议。
- **不在范围**：⑥ 一次性指令里的等待；退避；每次会话轮数、单次运行上限、里思考的工具（用户定过）；补槽之后模型倾向关掉另写（`per-link.md` §3.3，模型行为，D-3 之后看读数）。
- **旧数据**：M-3e 与本轮结构相同，**M-3e 的读数作本轮的对照基线**（§实跑读数）；M-3d 及更早只作背景。

## 三、决策项

名字照 M-3e 稿 §3.0 的风格；代码引用指 M-3e 冻结版 `.demo/observe/npc-three-loop-m3e-20261125/harness/`（指纹 `33fcc9bf0b49f1de`）。D-0–D-3 由分稿 A、D-4–D-6 由分稿 B 起草，统筹合成；D-7 是 §十 第 1 条定丙之后统筹补的细节；各项末尾“统筹定”一行是统筹按用户 2026-11-26 定的分工（显而易见的事由统筹定、报结果）补的。

### D-0 诊断脚本的游戏分钟起算点

- 问题与证据：`scripts/diagnose_m3e.py:game_marks` 取“带游戏钟的事件”，`game_minutes` 与 `escape_readings` 都拿 `marks[0]` 当起点。
  组合根 `harness/run.py:Harness.setup` 的次序是 observe（无游戏钟）→ `bridge.clock` 快进到 16:00 → 再 observe → `presets.boot`；
  快进那条 `clock`（seq 2）与随后的 observe（seq 3）记的是快进前的旧世界钟（日志共有字段 `game` 在 `clock.observed` 更新之前取），
  所以 `marks[0]` 是复位前的世界钟。六次实跑复算（起草时只读 `runs/*/log.jsonl`）：每次 seq 2–4 三条在 `boot` 之前带游戏钟，`marks[0]` 比开局早
  1,057 / 299 / 577 / 708 / 240 / 1,270 分钟（pit-1、walled-1、pit-2、walled-2、pit-3、walled-3）；运行游戏时长合计脚本值 16,348、从 `boot` 算 12,197，
  与 `per-link.md` §6 一致。
- 定了什么（统筹已定，只影响读数）：“开局那一刻” = 本段运行日志里**唯一一条 `boot` 事件**（`logschema.BOOT`，`component = boot`）的共有字段 `game`。
  理由：`presets.boot` 每段运行只调一次（启动数据栏只写一次），在快进之后、世界核对与夹具之前；不快进（`start_minute_of_day = null`）时它也在，
  且与第一条带钟事件同刻，旧读数不变。六次实跑都恰好一条、其后没有早于它的游戏钟。
  改法：加 `start_minute(run)`（`boot` 事件的 `game` → `R.minute_of`）；`game_minutes` = 最后一条带钟事件 − `start_minute`；
  `escape_readings` 的 `game_minutes` = 出坑那条 observe 的游戏钟 − `start_minute`。`boot` 事件没有或多于一条 → 这三项读数记 `missing("boot")`
  （与缺 prep.json 同一种写法），不回退到 `marks[0]`。`game_marks` 只剩给末条带钟事件用（现在别处不调它）。函数说明里删掉“从第一条带游戏钟的事件起算”的旧句。
  墙钟读数不动（seq 1 到 `boot` 约 10 ms）。
- owner 模块：诊断脚本 `diagnose_m3e.py`（M-3f 副本里同一份）；harness 不改、日志不改。
- 可观测面：R-21、R-29 的 `game_minutes` 与每游戏小时；R-36 每行 `game_minutes`。期望六次实跑重算后：R-36 = 52 / 49 / 26 / 100 / 31 / 64，
  合计游戏分钟 12,197，R-21 每游戏小时 129 × 60 / 12,197 ≈ 0.63（per-link §4 复算值）。
- 依据：日志与组合根代码本身（证据优先，AGENTS §2.2.8）；起算点只有一处定义（SSOT：三项读数共用 `start_minute`）。
- 原创决策：否（读日志里现成的事件，不加新字段）。

### D-1 无参数查询收空参数对象

- 问题与证据：表思考工具表里只有一个 `atom` 枚举字段的工具恰两个，都出自 `formats.query_ops`（`QUERY_ATOMS` 里 `takes_args` 为假的）：
  `inspect`、`query_balances`，schema `{"type":"object","properties":{"atom":{"type":"string","enum":[名]}},"required":["atom"],"additionalProperties":false}`；
  里思考三种工具里没有（起草时离线枚举 `m3_tools` / `m3_inner_tools`）。无参数原子另有 `stop`、`teleport_to_spawn`，只作经验树步骤与指令的一步
  （`atom_step_branches` 的 `{"atom": 名}`，`atom` 是步骤本身的名字），不是工具，不在本项。
  六次实跑 `deepseek.reply` 里的原始参数（起草时只读复算）：`query_balances` 发 `{}` 18 次、`{"atom":"query_balances"}` 30 次；`inspect` 9 次都带 atom。
  `{}` 被 `session.parsed` 按同一份 schema 拒（`$: missing atom`）——严格模式下模型仍发了不合 schema 的参数。`atom` 的值本来就不用：
  `outer._query` 对无参数查询发 `bridge.command(name, {})`。
- 定了什么：用户定“⑦ 无参数查询收空参数对象”。实施：**收在本地**——无参数查询的本地 schema（原文）改为 `atom` 可省
  （`required: []`），`{}` 与 `{"atom": 名}` 都收；`for_api` 加一条机械改写“对象的属性全部列进 `required`”（严格模式文档原句的要求），
  发给 DeepSeek 的两份 schema 与冻结版逐字相同，`strict_problems` 照旧为空。不在 API 侧发空属性对象：`strict_problems(obj({}))` 报
  `$: object with no properties`（本地限制 3），即 M-0 预检实测的 400。现在发出的 schema 都已过 `strict_problems`（属性全必填），`for_api` 又不动 `required`，所以这条改写只改到这两份。
  工具说明不改：两种写法都收，没有要教的写法（统筹起草说明里的“退路”不触发）。
- owner 模块：`formats`（`query_ops` 本地原文、`for_api` 改写、`strict_problems` 不变）；`session.parsed` 不改（照本地原文校验）。
- 可观测面：`session_end.rejected` 里 `$: missing atom` 的次数（期望 0）；`deepseek.reply` 工具调用参数按“`{}` / 带 atom”分计（读数，交统筹并入读数表）；
  发出的工具表摘要（R-1）与冻结版相同。
- 依据：
  - DeepSeek Tool Calls 指南 https://api-docs.deepseek.com/guides/tool_calls （2026-11-26 抓取）：“All properties of every `object` must be set as `required`”、
    “the `additionalProperties` attribute of the `object` must be set to `false`.”；**没有**提到空 `properties`、空 `required` 或无参数函数。
  - API 参考 https://api-docs.deepseek.com/api/create-chat-completion ：`parameters` 的说明 “Omitting `parameters` defines a function with an empty parameter list.”；
    `strict` 的说明 “the API will use strict-mode for the tool calls to ensure the output always complies with the function's JSON schema.”。
    没写省略 `parameters` 与 `strict: true` 能否同用；本线没实测过，本项不用它。指南要求 strict 模式下所有 function 都设 `strict: true`，不能单给这两个关掉。
  - 本线实测：M-0 预检补记 2（`.demo/observe/npc-mind-ops-20261121/plan.md`）HTTP 400 原文 “An object with no properties is not allowed.”；
    M-3e 六次实跑 18 次 `{}`（上面）说明“always complies”在这里不成立，本地校验不可省（通用心智稿参考 8 已有此结论）。
  - 取舍：API 侧收空对象做不到（实测 400），本地收两种写法即落实“收空参数对象”；代价是 `for_api` 多一条会收窄含义的改写
    （API 侧 atom 必填、本地可省），本地原文仍是唯一真值（SSOT），只适用于本地原文里有非必填属性的对象。
- 原创决策：否（沿用“本地原文 + 发送前机械改写”的现有做法，改写依据是文档原句）。
- 统筹定（2026-11-27）：照本节——API 侧发空属性对象实测 400，“收空参数对象”落在本地接纳边界；发出的 schema 逐字不变、工具说明不改。

### D-2 起始知识里的地点登记成启动区域

- 问题与证据：起始知识 `presets.KNOWN` 第 5 句 “The plaza, where the neighbours pass the time: (20.5, 42.5).”，场地真值
  `.demo/observe/npc-mind-ops-m2b-20261121/env/site-m2b.exs` 第 12 行 `plaza: [20.5, 42.5]`（值逐字取自 S1-R10 场地，见该目录 README 第 33 行）。
  `presets.boot_data` 只把地块与两个料堆写进启动区域、并逐项核对它们写在 KNOWN 里；广场不在 `must` 里，也就不进命名区域表
  （`store.named_regions`）。place 候选（`candidates._places`）只有 now.self、now.people 与 `_known_regions`（boot / noted / queried）的中点，
  所以广场直到模型 `note_region` 才进候选（per-link §3.4：place none_fits 12 / 44；2 条经验写死广场被契约拒）。六次 `note_region` 7 次，
  6 次记的名字就是 “the plaza”（列范围 (19, 41)–(21, 43) 到 (18, 40)–(23, 45) 不等，起草时复算）。KNOWN 里别的坐标都已是启动区域，广场是唯一的缺口。
- 定了什么：用户定“④ 起始知识里的地点一律登记成启动区域（与人物卡同一份数据）”。实施：
  - **同一份数据**：沿用 `boot_data` 现成做法——场地文件是唯一来源，启动区域从它派生，KNOWN 原句逐字不改，由 `must` 核对它写着同一个值
    （不一致就拒绝启动）。`must` 加一项 `("regions", "the plaza", "The plaza, where the neighbours pass the time: (20.5, 42.5)", "site-m2b.exs plaza")`，
    句中两数由场地值格式化而来；`regions` 加 `{"name": "the plaza", "x0": 20, "z0": 42, "x1": 20, "z1": 42}`。
  - **一个点成区域**：取点所在的那一列，`x0 = x1 = floor(x)`、`z0 = z1 = floor(z)`；场地只给了点、没给广场多大，不编范围。
    该列中点 `candidates._columns_centre` = (20.5, 42.5)，与场地点相同（用例核对）。实跑准备 P-6 的只读 find_route 例子查的也是 (20, 42)–(20, 42)（`formats.py` 第 927 行注释）。
  - **“一律”**：用例断言 KNOWN 里每个带括号的坐标组都落在某个区域 `must` 句里，以后 KNOWN 加地点而没登记，测试会红。
- 影响（逐处，都是现成路径自然带出，不加分支）：
  - 推送心智“我知道的区域”（`render._regions`）多一行 `- the plaza: columns (20, 42)–(20, 42) (told to me when I arrived)`；起始知识一区原句不变。
  - place 候选多一条 `the middle of the plaza (told to me when I arrived): x=20.5, z=42.5, … m`，来源 `boot`。
  - 区域槽：survey 列范围与 look 格范围（`_regions_columns`、`_regions_cells`）、route / source / site 的区域槽都多一个单列候选，由 Jev 选。
  - 固定区域：route / source / site 参数的 `sem.region` 可写 “the plaza”，此前是 `region_unknown`（M-3e 用固定区域的经验 0，R-11）。
  - `note_region` 记 “the plaza” 会按重名拒（Q6），拒绝原因带启动区域的列范围；模型要记更大的广场得另起名字。
  - `boot` 事件 `columns.regions` 3 → 4、`named_regions` 多 “the plaza”；`contract_sha` 不变（契约与区域表无关）。
  - G0 契约：G0 两份文件里没有 `region`、也没有广场坐标（起草时 grep），16 条照旧过契约（V-17 照跑）。
  - **提示词例子要换**：`note_region` 说明（附录 B.8）的例子是 `{"name": "the plaza", "x0": 40, "z0": 12, "x1": 52, "z1": 20}`，
    登记后与启动区域重名、列范围也对不上。改用一个不在启动区域里的名字，列范围不变，例如 `"the riverbank"`（新句由统筹定，用户 2026-11-26 定的分工）。
  - 测试夹具里拿 “the plaza” 当“未知区域名”的要换名：`test_slot_think.py` 第 2256–2262 行、`test_m3.py` 第 833–836 行；
    钉住 3 个区域的 `test_slot_think.py` 第 1405 行、`test_decide.SourceTest` 跟着改。
- owner 模块：`presets`（`boot_data` 的 `must` 与 `regions`，唯一派生处）；`formats`（B.8 例子）；`store` / `candidates` / `render` 不改。
- 可观测面：`boot.named_regions`、`boot.columns`；`listing` 的候选来源计数（place 槽 `boot` 来源）；Jev 在 place 槽答 none_fits 的次数（R-19）；
  `note_region` 重名被拒次数（R-11）；契约拒的经验里写死广场坐标的条数（R-5）。
- 依据：`presets.boot_data` 模块说明（“类型化记忆栏…的唯一来源是结构化场地真值 site-m2b.exs（KNOWN 正是由它手抄成句的）”）；
  SSOT / DRY（AGENTS §2.2）；测试数据必须是产品能产生的——列范围只来自场地文件的点，不编广场大小。取舍：单列区域作 survey / look 区域偏小，
  但真值只有一个点；要更大的范围由模型自己 `note_region`（另起名字）。
- 原创决策：否（往启动数据里填一项，用现成的派生与核对做法）。
- 统筹定（2026-11-27）：附录 B.8 的例子换成 `{"name": "the riverbank", "x0": 40, "z0": 12, "x1": 52, "z1": 20}`（列范围不变）。理由：原例子的名字正是广场，M-3e 里 6 次 `note_region` 都记 “the plaza”，推断是被例子带出来的；换一个场地里没有的名字，例子只示范写法、不与任何真实地名重合。读数加一项：`note_region` 用例子名字的次数。

### D-3 推送心智不显示帧号

- 问题与证据：`close_todo` 拿帧号当条目号被拒 6 次（per-link §3.3；5 次在补槽会话里）。起草时扫六次实跑全部 deepseek / Jev 请求里的帧号（`f\d+`），出处只有：
  ① 条目状态段 `render.STATE_TEXT` 三句（`waits for my thinking about a value of [{frame}]`、`being done ([{frame}])`、`set aside ([{frame}])`）；
  ② 前驱段转述前驱状态时带出同一句（如 `(t14: being done ([f31]))`，`render._line` 的 `AFTER_SEGMENT` 调 `status_text`）；
  ③ “已开始的调用”一区行首 `- [{fid}] "{what}" ([{node}]) by …`（`render._started`）；
  ④ 模型自己写进日记的帧号（如 pit-2 `The open call f29 was asking …`）和拒绝原因回显的 `'f29'`——模型输出，照存。
  事实文本里没有帧号：`decide` 的十几个事实模板 `[{}]` 都填条目 id；`slot._fact` 只把帧放进 `refs`，`refs` 不进推送心智；六次实跑事实文本里帧号 0 条。
  Jev 的问法（`decide.SLOT_FACT`、`SLOT_INSTRUCTIONS`、`JUDGE_TITLE` + 事实原文，`importance` 的 head）没有帧号，Jev 拿到的推送心智与表思考是同一个 `render.mind`，改一处两边都改。
  工具：带 id 的字段只有 `add_todo` / `add_schedule_entry` 的 `parent`、各条目的 `after`、`close_todo.todo`（`ITEM_ID`），都在计划树里查；`accept.py` 里一处都不碰帧——没有工具收帧号。
  里思考视图（附录 C.4）不列条目行和已开始的调用，不受影响。
- 定了什么：用户定“⑤ 推送心智不显示帧号，写所属条目与槽名”。逐句“原 → 新”：
  - C.1 `waits_for_thinking`：`now: waits for my thinking about a value of [f12]` → `now: waits for my thinking about a value of {槽名} in [{条目}]`，
    例 `now: waits for my thinking about a value of region in [t17]`。条目 = 等表思考那个帧的 `node`（挡住根的帧可能属于同一根下的另一条，所以要写 id）；
    槽名 = 帧的 `slot_open_asked` 最后一项，即 slot_open 请求的 `slot`，与补槽会话事实 `For {slot}, … values were listed`（`outer.slot_facts`）同名；例子取 per-link §3.3 pit-2 那一次（f29 属 t17、槽 region）。
  - C.1 `started`：`now: being done ([f12])` → `now: being done`（自己的帧，`live_frame_of` 一个节点至多一个）。
  - `suspended`（拟，不在 C.1）：`now: set aside ([f12])` → `now: set aside`。
  - 前驱段随上三句自动变：`(t14: being done ([f31]))` → `(t14: being done)`。
  - “已开始的调用”一区：`- [f29] "Build my small hut …" ([t17]) by the basic action build: choosing values; …` → `- [t17] "Build my small hut …" by the basic action build: choosing values; …`。
    指令帧照旧写 `by my one-time command [c40]`（`slot.COMMAND_BY` 与结局事实同一常量，行首 id 与它重复，不另造一句）。
  - C.2：六种事实文本都只有条目 id，**不改**（统筹起草说明里“会改 C.2”这一处不成立）。
  - 实施只改写法：`render.status_text` 对 `waits_for_thinking` 从 `detail.frame` 查帧绑定取条目与槽名（同现有 `waits_for_time` 的特例写法）；`queue_view.item_status` 的 detail
    仍是 `{"frame": …}`，`queue.open_items`、`frame`、`listing`、`jev.frame_id`、事实 `refs` 里的帧号都照旧。
- owner 模块：`render`（`STATE_TEXT`、`status_text`、`_started`）；`store`（读 `slot_open_asked`，不改）。
- 可观测面：`close_todo` / `after` / `parent` 被拒且目标是某个帧 id 的次数（新读数，期望 0）；推送心智里 `[f\d+]` 的出现次数（扫请求原文，期望只剩模型自写文字）。
- 依据：per-link §3.3 的 6 次拒绝与推送心智原文；起草时对六次请求原文的扫描（上面的 ①–④）。
- 原创决策：否（提示词措辞，用户已定方向）。
- 统筹定（2026-11-27）：照本节的新句；附录 C.2 不改（统筹起草说明里“会改 C.2”有误，已更正）。

### D-4 “此刻没有可做的事”的新定义（改 F-H-13）

- 问题与证据：现行谓词 `queue_view.compute` 的 `plan_empty = not facts and not nodes and not waiting`，只看可做节点与在路上的消息，不看只是没到点、在等前驱的条目。per-link §3.2：这种事实 86 条里 61 条发出时还有 `fact.ends` 里 `state` 为空的条目（没进终态）；pit-3 outer6（16:55，s31 时段 17:00–17:30）用满 6 轮、什么都没写。另一处同源：选值中的帧，它的槽在等“不早于”时，现在也算待办表空（`test_decide.py:1463` 注释“选值中的帧暂时没有可问的槽：待办表空（改前就是这样）”）。
- 定了什么：
  1. 谓词仍叫 `plan_empty`（日志字段、J-5 等判定沿用），只在 `queue_view.compute` 一处算：`plan_empty ⇔ 没有未判断的事实 ∧ 没有可做节点 ∧ waiting_on 为空 ∧ 没有一个未关条目的状态在 WILL_START_STATES 里`，`WILL_START_STATES = (waits_for_time, running)`。最后一项读同一轮的 `open_items`（同一份快照、同一个 memo），不另算状态。
  2. F-7 的 14 种状态逐一归类（“叫醒”指之后一定会来、让决策循环再算一轮的消息）：

     | 状态 | 可做 / 会自己开始？ | 谁叫醒 | 在谓词里由哪一项算进去 |
     |---|---|---|---|
     | `ready`、`suspended` | 可做 | 不用叫醒 | `nodes` |
     | `running`（帧在执行槽里） | 会 | `StepDone` / `FrameEnded` | `waiting_on.frame_running`（已有），另由新项 |
     | `running`（帧在选值中、没有可问的槽：祖先的时段或“不早于”没到） | 会 | `Timer` | **新项**（现在漏了） |
     | `waits_for_thinking` | 会（等补槽答复） | `MindChanged` | `waiting_on.root_held`（已有） |
     | `not_rated` | 会（等评档） | `TierWritten`（评档失败按最低档写，F-5） | `waiting_on.tier_pending`（已有） |
     | `waits_for_time` | 会 | `Timer(window_open / not_before)`：`clock.due_timers` 对每个未关节点（含祖先）的时段开始与有效“不早于”各投一次，正是 `_waits_until` 取的那几个时刻 | **新项** |
     | `blocked` | 看链底：顺着没 done 的前驱（与它们的一步）往下追，落到上面几种会动的条目，那个条目自己已算进去；落到备忘或卡住的就永远不会动 | 链底那个条目的消息 | 不单列 |
     | `waits_for_steps` | 看它的一步，一步各自是条目 | 同上 | 不单列 |
     | `no_way` | 不会（备忘） | 无 | 不算 |
     | `done`、`closed`、`failed`、`upstream_failed`、`expired` | 终态，不会 | 无 | 不算 |

     `blocked` 不单列的理由：前驱链底只要有会动的条目，谓词已因它不成立；链底全是备忘或卡住的，单列 `blocked` 反而让谓词永远不成立、又不触发卡住（F-8 要求意图里只剩终态 / 备忘 / 等一步，`blocked` 不在其中）——这就是 2026-11-26 记下的“非终态的永久等待不触发卡住”（被放弃的一步、前驱是备忘），现在靠 `plan_empty` 兜住，D-4 不能把它丢掉。
  3. **不会出现“该请没请”的空窗**：谓词不成立时，按上表必有一条消息之后会来（未判断的事实立刻判；`_handed` / `_ending` 在路上的帧与结局另有 `StepDone` / `FrameEnded`，`decide.py:278-279` 不变）；那一轮重算，成立就请求（D-5）。谓词成立时，所有条目都在终态、备忘、等一步或链底不动的 `blocked`——没有消息会来，所以必须请求。会话上限或花费额度停掉整轮时没有 `MindChanged`，这是整轮结束，不是空窗。
  4. 与 F-8、F-4、合并键的关系：意图卡住要求意图里只剩 `SETTLED_STATES`；`waits_for_time`、`running` 不在其中，所以让 `plan_empty` 不成立的条目也让它的意图不算卡住，两者不打架。F-8 意图那种的定义、触发集合、去重都不改。F-4 不改：根为空的 stuck 请求照旧全挡——按新口径请求时本来就没有会自己开始的条目，全挡只挡会话里新写的条目，`MindChanged` 到了放行（同现状）。合并键不改：仍是原因 `stuck`，与意图卡住的请求在表思考队列里照旧合并。
- owner 模块：`queue_view`（`WILL_START_STATES`、`compute` 的 `plan_empty`、模块说明“待办表空”一段）。`decide`、`clock`、`store` 不改；`test_decide.py:1463` 那一例的期望随之改（帧选值中、槽等“不早于”→ 不再请求，`Timer` 到了接着问槽）。
- 可观测面：`queue` 日志已有 `plan_empty` 与同一快照的 `open_items[].state`，判定器可离线复算谓词；新读数：写下 `plan_empty` 事实那一刻 `open_items` 里有 `waits_for_time` / `running` 的条数（应为 0；M-3e 是 61 / 86）；“只在等到点的空等”游戏分钟（`nodes` 空、执行槽空闲、有 `waits_for_time` 条目）——这是 D-4 有意让 NPC 等的时长，只当读数。
- 依据：Park et al. 2023《Generative Agents》§4.3：计划条目带开始时刻与时长、存进记忆，代理按计划行事，只在感知到的事要它反应时才重计划——计划里有将来的条目就算“有事可做”，到点之前不重想。BDI 一侧见 D-5 依据（Kinny & Georgeff 1991：重新考虑的频率是可调的取舍，不是“没有当前动作就重想”）。原句见 D-5“依据”。
- 原创决策：部分是。归类表与“`blocked` 不单列、由链底条目算”是本稿推出的；检索范围同 D-5（BDI 重新考虑、Generative Agents 计划），文献只给“有将来的计划就不必重想”，没有对“前驱链底不动”的处理，不适用的理由是它们的计划没有前驱边。
- 统筹定（2026-11-27）：照本节，`blocked` / `waits_for_steps` 由前驱链底与它的一步算（用户“会自己开始”的本意；字面一律算会动会丢掉“前驱是备忘”的现有兜底）。

### D-5 仍空就再请、连续次数进事实（改 F-8 对 plan_empty 的去重）

- 问题与证据：per-link §3.1：pit-1、walled-3 最后一次表思考（outer16）6 轮都在查询、没写条目（walled-3 r6 推理 “Now for the plan…”），之后约 80 分钟墙钟（≈ 32 游戏小时）再没有请求，就绪集空且执行槽空闲 2,058 / 2,078 游戏分钟（R-26）。断点在去重：`queue_view.plan_empty_due` 拿此刻的 `tree_ends` 比上一条 plan_empty 事实的 `ends`，相同就不给（`queue_view.py:575-583`）；会话什么都没写，树没变，于是永不再请。
- 定了什么：
  1. **再请的条件**：`plan_empty_due` 去掉与上一条事实 `ends` 的比较——D-4 谓词成立就给。这正是“上一次请求的会话交回后仍空”：谓词要求 `waiting_on` 为空，即“等表思考”栏为空；栏里的请求只在 `decide._release` 收到答复它的 `MindChanged` 时删（`decide.py:636` 是 `AWAITING_THOUGHT` remove 唯一的提交处），会话失败也交回（F-2 第 4 条）。所以谓词成立 ⇒ 以前的请求都已交回；写下请求到谓词再成立之间必有一次交回 ⇒ **每次交回至多再请一次**，上界是会话上限与花费额度（F-6 L3 一行，不另加）。世界事件不多出请求：请求在等时谓词不成立；谓词成立的那一轮已经请过（被拒则下一轮重算，同现状）。
  2. **连续次数从已存数据数出来，不另存**。可用的存储：事实只追加、`seq` 全序；每条 plan_empty 事实的 `ends` 记了写下那一刻待办树里的**每个**条目 id（`tree_ends` 含已关的）；条目只有 add / close 两种写（`store.py:786-787`），`how` / `calls` 接纳后不变；帧记录不删（`created_at` 只到游戏分钟，与事实 `seq` 没有共同序，不用）。心智版本只是当前快照的号，存储不留历史，逐版本重放判不了——所以不按“每个中间快照都空”判，改按下面两条迹象判，两条都在只追加的数据里：
     - A：两条 plan_empty 事实之间（`seq` 区间内）有 `outcome` 或 `cannot_start` 事实——有帧开始过或试过开（进过执行槽的帧必有结局事实，F-9 表下一段引的约定第 3、4 条；造不出帧、含不开帧的 `way_gone`，必有 `cannot_start`）；
     - B：后一条的 `ends` 里有前一条没有的条目，且它有 `how` 或 `calls`（新写了不是备忘的条目）。
     
     `queue_view.plan_empty_streak(snap, ends)`（纯函数）：从此刻要写的这条往回，相邻两条之间 A、B 都不成立就加一，遇到成立的停；没有上一条为 1。为什么等价于“计划按 D-4 不空过”：上一条写下时所有条目都已安定（终态 / 备忘 / 等一步 / 链底不动的 `blocked`），时间只会让它们进终态、不会让它们动；`not_before` 的写入也让不动的条目动不起来；计划要变得不空，只能靠接纳边界写新条目（B），或以 done 关掉前驱 / 一步让后继复活——复活的条目会开帧，留下 A。判不准的两种边角：新写的一步一开始就挂在不动的前驱上（B 清零，其实没不空过，多清一次，无害）；复活的条目还没开帧就又被关（不清零，少清一次）。都要连着两次会话出这种操作，记读数，不另加机制。
  3. **“新写一条、马上失败”的条目算不空过、清零**：按 D-4 它当时是 `ready`；B 与 A（它的 `cannot_start`）都成立。它的失败另有通路：`cannot_start` 进队头交 Jev 判，所在意图卡住另请一次（F-8），不靠连续次数表达。
  4. **事实文本**（拟稿，统筹定）：次数为 1 时原句不变（`PLAN_EMPTY_FACT`，现有测试不动）；≥ 2 时在后面接一句 `" That is {} times in a row, with nothing started or added to my plans in between."`（只写 A、B 两件事实；短的备选 `" That is {} times in a row."`）。次数只进文本，决策循环不读回、不拿它作门槛；这一轮不加退避。
  5. **为什么仍是派生**：次数是事实日志与条目表的纯函数，写进文本只是把那一刻算出的值说出来（文本是只追加的记录，不被任何人读回来做决定）；诊断脚本调同一个函数复算，不解析文本。AGENTS 2.2.9：没有可写的计数器，也没有“清零”这一写操作。
  6. F-8 其余不变：意图卡住的定义、触发集合、按（节点, 终态, 时刻）的去重（`stuck_due`）都不动；`StuckDue.ends` 对 plan_empty 仍是 `tree_ends`（B 要读它）。
- owner 模块：`queue_view`（`plan_empty_due` 去掉比较、新增 `plan_empty_streak`；模块说明“卡住”一段）；`decide`（`_stuck_text` 根为空时接次数一句，次数由 `_stuck` 调 `plan_empty_streak` 取，与 `ends` 同一份快照）；诊断脚本（下一轮副本里的 `diagnose_*`：J-5 的 plan_empty 一半改口径，加两项读数）。`store`、`messages`、`logschema` 不改（不加字段）。
- 可观测面：`fact` 日志（text、ends、seq）足以离线复算次数；新读数两项（用户定）：**连续次数最大值**（每次运行，按 `plan_empty_streak` 复算）；**空转期间用掉的会话数**——次数 ≥ 2 的 plan_empty 事实各对应一次“交回时计划仍空”的会话，按运行合计，另列每段空转（次数从 1 连到最大）里开过的表思考会话总数（含合并进来的别的请求，读 `session_start` / `session_end` 的 answered）。另记：两种判不准的边角各出现几次（A、B 与复算的 D-4 谓词对照，读 `queue` 行）；空转段里会话出错的次数。
- 依据：
  - Kinny & Georgeff 1991（IJCAI-91, pp. 82–88，已读 ijcai.org 原文扫描件）p.83：“Pollack and Ringuette [1990] define a *bold* agent as one that never reconsiders its options before the current plan is executed in its entirety, and a *cautious* agent as one that reconsiders its options after every step.”“A value of 1 produces a cautious agent that replans after every step, while a sufficiently large value produces a bold agent.” 它们的代理是 plan/act 循环：“In the planning phase, it uses a path planner … In the action phase, part or all of the chosen plan is executed.”——计划做完就回到规划，不会空着不想。
  - 同文 p.87：“In a world where things change slowly, frequent replanning is not advantageous.”“The appropriate response to an event is sometimes to ignore it and other times to deliberate … The key to effective control of deliberation is to have a reaction strategy that is sensitive to the right environmental cues”；p.88 结论：“our results underline the importance of reactive meta-level control of deliberation for resource-bounded agents situated in dynamic domains.”
  - 适用与取舍：重新考虑的时机是可调的取舍，代价是规划时间（我们是会话与花费）；“计划空了就再想”对应它们 plan/act 循环回到规划；D-4 不为等到点的条目重想，对应“世界变得慢时少重想”。不适用处：Tileworld 里总有可选的洞，规划必产出计划；我们的规划者可能什么都不写，论文没有“规划无产出时怎么办”，所以“仍空再请、次数交给规划者”是本稿的补充。
  - Park et al. 2023《Generative Agents》§4.3 / §4.3.1（arXiv 2304.03442v2 HTML）：“A plan includes a location, a starting time, and a duration.”“Like reflections, plans are stored in the memory stream and are included in the retrieval process.”“We prompt the language model with these observations to decide whether the agent should continue with their existing plan” “or react.”“We then regenerate the agent’s existing plan starting from the time when the reaction takes place.” 适用：重计划由感知触发、计划覆盖整天（“first into hour-long chunks … then … 5–15 minute chunks”），所以它没有“计划空了”的情形；不适用于我们会话可能不写计划的情况，只借“计划里有将来的条目就是有事可做”（D-4）与“计划带时长”（D-6）。
  - 下一轮线索（不设计）：退避 + 成功即清零——gRPC Connection Backoff Protocol（`grpc/doc/connection-backoff.md`）：“current_backoff = Min(current_backoff * MULTIPLIER, MAX_BACKOFF)”，“The back off should be reset to INITIAL_BACKOFF at some time point”，“We choose to reset the Backoff when the SETTINGS frame is received”。指数退避更早的出处是 Metcalfe & Boggs 1976《Ethernet: Distributed Packet Switching for Local Computer Networks》（CACM 19(7)），本次只核到书目，没读到原文里退避的原句。
- 原创决策：是。检索范围：BDI 重新考虑（Kinny & Georgeff 1991 原文，经它引的 Pollack & Ringuette 1990 定义）、Generative Agents 计划与重计划、连接退避规范。没查到“规划者交回后计划仍空时再请、连续次数作为事实交给规划者”的做法；BDI 文献假定规划必产出，Generative Agents 的计划按构造覆盖整天，所以都不直接适用。次数从只追加数据派生（A、B 两条迹象）也是本稿定的。
- 统筹定（2026-11-27）：清零照本节按 A、B 两条迹象判（用户定“从事实序列数出、不另存计数器”的落实；两种边角记读数）；事实文本次数 ≥ 2 时接 `" That is {} times in a row, with nothing started or added to my plans in between."`（只写 A、B 两件事实）。

### D-6 duration 槽多列“到时段结束”候选

- 问题与证据：per-link §3.2 来回一：walled-1 同一件“在广场待着”另写 16 次（R-20，s34 … s88 都是 `stay_a_while`），s59 时段 20:05–22:00、20:30 就 completed；outer19 r1 seq 1083：“So there's a gap 20:30–22:00 with nothing scheduled.” duration 槽现在只列固定三档 `candidates.DURATION_SECONDS = (60, 300, 600)`，按 schema 上限裁（`candidates._durations` / `_bounded`）。
  - **单位查清**：`wait_seconds` 的数是名义秒——执行器实睡 `秒数 × wait_scale`（`executor.py:95-98`），游戏钟 = 现实时间 × `clock_rate`（`clock.GameClock.now`）。所以 1 名义秒 = `clock_rate × wait_scale` 游戏秒（记作 g）。M-3e 六次实跑 `clock_rate` 24、`wait_scale` 0.1（`runs/*/config.json`）→ g = 2.4；上限 600（`formats.WAIT_SECONDS`、`stay_a_while` 的 seconds）只覆盖 **24 游戏分钟**，与 s59 20:05 开始、走到广场、20:30 完成吻合。产品没有 `wait_scale`（= 1）时 g = 24，600 覆盖 240 游戏分钟。dry 配置 `wait_scale` 0.0（`run.py:505`）→ g = 0。
  - **时段多长**（本稿只读复算六次运行最后一份快照）：带时段的条目 90 条，时段长中位 60、最长 600 游戏分钟；≤ 24 分钟的 14 条，≤ 240 的 84 条。其中 `stay_a_while` 46 条，≤ 24 分钟的 7 条。另有模型自写的 `pass_the_hours_here`（8）、`pass_a_while_here`（4）、`wait_half_an_hour`（1）等方式（推断：模型自己在拼更长的等待，内容未查）。
  - 现有三档的候选文字 “10 minutes (600 seconds)” 里的“分钟”是名义秒 / 60，不是游戏分钟（实跑里是 24 游戏分钟）；与时段（游戏钟）不是同一单位。
  - （§十 第 1 条定丙之后，2026-11-27）以上是 M-3e 的现状。丙把 `wait_seconds` 定为游戏秒（D-7），g 恒为 1、不再是配置算出的量；下面第 2、3 条已按丙改写，
    三档的文字 “10 minutes (600 seconds)” 由此字面成立。
- 定了什么：
  1. **取哪个时段**：条目自己与祖先带的时段里 `to` 最早的那个——它一结束，条目就 `expired`（F-7“它或它的祖先的时段已结束”）、未执行的帧就再也做不成（`queue_view.out_of_reach`）。收成一个函数 `queue_view.bounding_window(snap, 条目)`（没有 → None）；`decide._end_text` 现在内联取“已结束的里 `to` 最早的”，条目已 expired 时两者相同，改为调它（DRY）。写法用 `render.window_text`。
  2. **值**：剩余游戏分钟 R = `window.to − now`（now 用这一轮读的那一次钟，plan §12 第 30 条；列举时条目是 ready，所以 from ≤ now < to、R > 0）；秒数 v = R × 60（丙：`wait_seconds` 是游戏秒，D-7）。
     决策循环建 `candidates.Context` 时传这一轮的 now（`Context` 加 `now` 一栏）。（原稿的 g 与它的两个配置键随丙取消，2026-11-27 改写。）
  3. **超出上限时的最小做法**：v 与三档走同一个 `_bounded(…, schema)`——超过上限就不列，`skipped` 记一次原因 `"the end of its time is past the longest wait"`（listing 日志已有 skipped 计数）；不截到上限（截了就不再是“到时段结束”，只是又一档）。
     上限按 D-7 是一个游戏日，合法时段的 R 都在内；这一支只在模型自写经验里时长参数的上限更小时生效（`_bounded` 按该参数自己的 schema）。没有时段的条目不多列，三档照旧。
     （原稿“g = 0 时不列”一种原因随丙取消：dry 下等待也按 `clock_rate` 实睡。）
  4. **候选文字**（照 `_durations` 现有写法拟，统筹定）：`f"until the end of its time ({window_text}): {R} minutes left ({v} seconds)"`；source `"window"`；order_value v（`ORDER_BY` 的 duration 仍按 seconds 排，与三档混排）。
  5. 对所有 duration 槽一样列（G0 里 `stay_a_while`、`patrol_two_points`、`keep_company`、`greet_and_stay`，`semantic_types.json` 里 type 为 duration 的四处），不按方式分支；合不合适由 Jev 选（`patrol_two_points` 的 seconds 进每一轮的两处等待，选它会超出时段——只写事实，判断交给 Jev，记读数）。
- owner 模块：`candidates`（`_durations` 多一个候选、`Context` 加 `now`、`NONE_LISTED` 不变）；`queue_view`（`bounding_window`）；`decide`（建 `Context` 时传 now；`_end_text` 改调 `bounding_window`）；`semantic_types.json` 的 duration `about` 改写一句（数据，写法见 D-7 第 3 条）。游戏秒与墙钟秒的换算在 `clock`（D-7，第 7a 步）。
- 可观测面：`listing` 日志（候选、skipped 原因计数）、`jev` 日志（选了哪项）。读数：这一候选列出 / 因超上限不列 / 被选中的次数，按方式分；被选中的帧结束时刻与时段 `to` 之差（游戏分钟）；同一时段里同一件事另写的次数（R-20 同口径）。
- 依据：Park et al. 2023 §4.3：“A plan includes a location, a starting time, and a duration.”（原句见 D-5）——计划条目自带时长，执行把它填满；我们的条目有时段、方式的等待却只有固定三档，D-6 让“填满时段”成为可选的一项，选不选仍由 Jev。时段左闭右开沿用代码已引的 RFC 5545 §3.6.1（`queue_view.window_ended`，本次未重读原文）。
- 原创决策：是（取值方式、超上限不列不截）。检索范围：Generative Agents 计划时长；没查到“参数候选按所属计划的剩余时段算”的出处，Generative Agents 的时长由 LLM 分解时直接写出，不经候选列举，不适用。
- 统筹定（2026-11-27）：不论 §十 第 1 条怎么定，duration 候选的文字一律写**游戏分钟**（现有三档 “10 minutes (600 seconds)” 里的“分钟”不是 NPC 的游戏分钟，与时段、推送心智的钟点不是同一单位——事实写错了，照改）。覆盖多长、`wait_seconds` 的单位见 §十 第 1 条，待用户定。
  （2026-11-27 补：用户定丙，`wait_seconds` 即游戏秒，现有三档的文字不用改就是游戏分钟；上限与切片见 D-7。）

### D-7 等待以游戏秒计、上限一个游戏日、长等待切片与挂起后恢复（§十 第 1 条丙的细节）

- 问题与证据：
  - 单位：`wait_seconds: N` 实睡 `N × wait_scale` 墙钟秒（`executor.py:95-98`），实跑 `wait_scale` 0.1、`clock_rate` 24，1 个“秒” = 2.4 游戏秒，上限 600 合 24 游戏分钟（D-6“单位查清”）；与 NPC 看到的时段、钟点不是同一单位。
  - 打断：一次等待是一次实睡。`between_steps` 只在两个原子步骤之间调（`executor._atom`），等待期间判停与抢占都看不到；
    执行槽有帧时决策循环只在 `StepDone` 到时处理计划节点与抢占（`decide._one`：`running is not None and not boundary` 就不处理），等待期间又不发 `StepDone`。
  - **现有缺陷（起草时读代码查出）**：挂起帧恢复时按“记下的桥回答”重放（`slot._Recorder`），等待不在记录里，只在还有回答待重放时跳过实睡
    （`slot._execute`：`sleep=lambda s: None if rec.replaying() else self.sleep(s)`）。最后一个已做原子步骤之后、挂起点之前的等待，恢复时会整段再睡一遍：
    树 `[A, wait, B]` 在 B 前被抢占，恢复时 A 重放、wait 重睡、再做 B。与模块说明“从挂起处接着做”不符。
- 定了什么（用户定丙：单位是游戏秒、实睡 `N / clock_rate`、上限按时段能有多长放大、切片查停、片长复用睡眠快进的 30 游戏分钟；以下细节统筹定）：
  1. **单位与换算**：`wait_seconds: N` = NPC 的 N 个游戏秒。墙钟秒 = 游戏秒 / `clock_rate`，只在 `clock`（游戏钟倍率的 owner）定义一次，执行槽交给执行器。
     配置键 `wait_scale` 删掉（`config.DEFAULTS`、`run.DRY_CFG`、`slot.Slot.DEFAULTS`）；配置里再写它，按现有规则报 unknown config key。
     dry（`clock_rate` 1440）下 600 游戏秒实睡约 0.42 s；单元测试照旧注入空的 `sleep`。现有三档 60 / 300 / 600 即 1 / 5 / 10 游戏分钟。
  2. **上限 = 一个游戏日 86,400 秒**：`formats.WAIT_SECONDS.maximum = 24 × 60 × 60`。理由：时段只在同一天里、`from` 早于 `to`（`accept.py:657`），`to` 最晚 `24:00`（`formats.HHMM`），
     所以合法时段最长 1,440 游戏分钟；上限取它，D-6 的“到时段结束”对任何合法时段都不会因上限不列。数据核对：M-3e 带时段的条目 90 条，时段最长 600 游戏分钟，全部在内
     （M-3e 实际只覆盖 24 分钟，14 条在内；丙下不改上限只覆盖 10 分钟）。不取样本里最长的 600 分钟：那只是一个系列的样本，模型写得出更长的合法时段，
     取样本值会让合法时段落进“超上限不列”。
  3. **G0 跟着改，原件不动**：G0 的 15 条在 `.demo/observe/npc-mind-ops-m2c-20261121/g0-v2.json`，M-3e 与更早的轮次也读它。M-3f 复制进本轮 harness（`g0_m3f.json`），
     只改四条 duration 经验（`stay_a_while`、`patrol_two_points`、`keep_company`、`greet_and_stay`）里 `seconds` 的 `maximum`（600 → 86,400）与来源注记里的 “integer 1-600”，
     `about` 加一句来历；`formats.G0_FILE` 指向它，`presets` 的 g0 指纹标签随之改名。参数说明 “Integer number of seconds; …” 与 `wait_seconds` 节点的说明 “Wait.” 都不改：
     NPC 的世界里只有游戏时间，“秒”就是它的秒。G0 整份（16 条）重过契约。`semantic_types.json` duration 的 `about` 改为
     “时长 seconds（游戏秒）：1 / 5 / 10 游戏分钟三档；条目带时段时另列到时段结束（D-6）；不超过 schema 上限”。
  4. **切片与片间边界**：片长 S = `sleep_step_game_minutes` × 60 游戏秒（30 游戏分钟，倍率 24 下 75 墙钟秒；配置键沿用，说明改为“睡眠快进与等待每片多少游戏分钟”）。
     一次等待按 S 切开、最后一片取余；**片与片之间**是一个边界，照原子步骤的边界做：发 `StepDone`（`step` 仍是已做的原子步骤数，`status` = `waiting`）、observe 一次、取一次收件箱；
     不提交 `frame_progress.step`、不写 `step` 事件（这不是原子步骤）。N ≤ S 时只有一片、没有片间边界，与现状相同；等待之后那个原子步骤的边界照旧。
     发 `StepDone` 是“照步骤边界”里不可少的一项：不发，决策循环要等整段等待做完才处理更急的条目。
  5. **截止只定一次（恢复按绝对截止）**：等待开始时取截止 D = 此刻 + N（游戏秒，按 `GameClock`，即 harness 里“此刻”的唯一来源；observe 只给到分钟，`GameClock` 补一个到秒的读数）。
     被抢占挂起时，D 与记下的桥回答一起记进挂起记录（`slot._held`），按执行次序排。恢复重放时每遇到一个等待都用同一条规则：剩余 = D − 此刻；
     ≤ 0 → 不实睡，这一步完成、接着下一步；> 0 → 按片接着等到 D。挂起之前已做完的等待 D 必已过，所以这条规则顺带修了上面那处“恢复时整段重睡”的缺陷，不另设分支。
     停下（GoIdle / Stop）照旧：整棵树 `interrupted`，不恢复。
  6. **一段之内不读钟**：剩余只在一段开始时（开始等待、恢复）由 D − 此刻算一次，段内按片累减。理由：世界钟只到分钟，段内每片都读钟会把截断误差带进每一片；
     单元测试的 `sleep` 是空函数、钟不走，段内读钟会让循环停不下来。代价：段内每个边界的开销（observe、取收件箱，毫秒级）累加到完成时刻上，只会晚于 D、不会早于 D；
     挂起期间的长间隔不累加（恢复时按 D 重算）。
  7. **时段结束时谁先生效**：沿用现行规则，不另加。挂起中的帧过了时段由决策循环作废（`queue_view.out_of_reach`，B-8），等待不再恢复；
     正在跑的帧照 B-8 跑完，等待到 D 完成（同刻 done 先于 expired，V-30）。“到时段结束”候选的 v 在列举时算（D-6），等待开始时 D = 开始 + v，
     所以完成时刻比时段 `to` 晚“列举到开始等待”那一段（例如先走过去），记读数（D-6 已有“结束时刻与 `to` 之差”）。
- 不变量：
  - I-1 截止 D 在等待第一次开始时定一次，挂起、恢复、重放都不重算；
  - I-2 等待以完成结束时，`GameClock` 的此刻 ≥ D；
  - I-3 每次都在 D 之前恢复时，完成时刻与不被抢占时相同（差一段的边界开销），与挂起次数、挂起时长无关；
  - I-4 恢复时已过 D：零实睡、不发命令、接着下一步；
  - I-5 两个边界之间至多实睡一片；
  - I-6 停下不恢复；
  - I-7 不被挂起时，一次等待的实睡总和 = N / `clock_rate`。
- owner 模块：`clock`（换算、到秒的此刻）；`executor`（等待步：D、切片、片间边界回调、轨迹）；`slot`（片间边界的 `StepDone` / observe / 取收件箱，挂起记录里的 D，重放）；
  `config` / `run`（删 `wait_scale`，`sleep_step_game_minutes` 的说明）；`logschema`（新事件 `wait`）——以上第 7a 步。`formats`（`WAIT_SECONDS`、`G0_FILE`）、`presets`（g0 标签）、
  G0 副本、`semantic_types.json`——第 8 步。`decide` 不改（`StepDone` 的现有处理即可）。
- 可观测面：新日志事件 `wait`（执行槽写，每段等待结束写一条：帧、树里的路径、N、D、本段开始与结束的游戏时刻、片数、实睡墙钟秒、结束方式 completed / interrupted / suspended，
  恢复后的那一段标明是恢复）；轨迹里的等待项记同样几栏。经历的步骤小结：等完写 `waited N s`（原样），没等完写 `waited k of N s`（k = 结束时刻 − (D − N)）。
  读数：等待按结束方式计数；被抢占的等待数、恢复时已过 D 的次数；完成的等待里 结束 − 开始 < N 的条数（I-2，应为 0）；片间边界上发生的抢占与判停次数。
- 依据（原文与抓取记录：`.demo/observe/npc-three-loop-m3e-20261125/steps/m3f-wait-resume-research.md`，单独代理会话 2026-11-26 抓取 15 页，统筹抽核了引文）：
  - Linux `clock_nanosleep(2)`（man7.org）：“To perform a relative sleep that avoids these problems, call clock_gettime(2) for the desired clock, add the desired interval to the returned time value,
    and then call clock_nanosleep() with the TIMER_ABSTIME flag.”“(An absolute sleep can be restarted using the same t argument.)”“If t is less than or equal to the current value of the clock,
    then clock_nanosleep() returns immediately without suspending the calling thread.”钟被改之后 “the new clock value shall be used to determine the time at which a thread blocked on an absolute
    clock_nanosleep() will wake up”。同页与 `nanosleep(2)` 都说相对时长（`rem`）反复重启会漂移。
  - Temporal Workflow Pause（docs.temporal.io，页面标 Pre-release）：“Workflow Pause doesn't stop time from passing. … Timer deadlines continue to advance.”
    “Timers that fire while Paused are processed by Workflow code after the Workflow is Unpaused.”“The Workflow continues from its existing state.”
    Temporal Timers：执行者不在时到点的 Timer，回来后 “will resolve, causing execution to proceed”。
  - Guava `Uninterruptibles.sleepUninterruptibly`、CPython `threading.Condition.wait_for` 源码：截止一次定死，醒来按 截止 − 此刻 重算剩余。
  - 停下一侧（JDK `Thread.sleep` 与 Java Tutorial “Interrupts”、Microsoft Learn《Cancellation in Managed Threads》）：协作式取消、取消后不可撤回、长任务周期性查——对应片间查收件箱、停下不恢复；它们不讲恢复。
  - 适用与取舍：我们的游戏钟在挂起期间照走，睡眠帧快进就是一次改钟，与 clock_nanosleep 的绝对截止、Temporal 的挂起最贴近；同框架里睡眠帧本来就按条目上的绝对醒来时刻恢复（`slot._sleep`）。
    `wait_seconds: N` 因此按“让 N 游戏秒过去”理解，不按“NPC 自己累计 N 秒”：后者没有来源覆盖，挂起多久就把完成推后多久，“到时段结束”会越过时段。
    第 6 条“段内不读钟”偏离了“每次按 截止 − 此刻 重算”，理由与代价写在那里。
  - 不适用：行为树引擎（BehaviorTree.CPP 的 `halt()` 让节点回到 IDLE、再进入时重新计时；UE `UBTTask_Wait` 只查到二手线索）是“从头再等”，因为那里打断就是重置、没有恢复；我们的抢占有恢复。
- 原创决策：否（恢复语义取自上列做法；上限由时段的格式推出；片间边界沿用原子步骤边界；重放补上等待是现有“重放记下的回答”的补全）。
- 统筹定（2026-11-27）：以上第 1–7 条，报用户。

## 四、流程图（D-4、D-5：没有可做的事 → 请求 → 会话 → 仍空再请 / 不空清零）

```mermaid
flowchart TD
  R["决策循环一轮（任一消息叫醒，读一次钟）"] --> P{"D-4：无未判事实、无可做节点、waiting_on 空、<br/>无 waits_for_time / running 条目"}
  P -->|否| W["等它自己开始：Timer / StepDone / FrameEnded /<br/>MindChanged / TierWritten"] --> R
  P -->|是| N["n = plan_empty_streak(快照, tree_ends)<br/>（往回数：相邻两条之间无 outcome / cannot_start、无新的非备忘条目）"]
  N --> F["append_judged_fact：stuck，根为空，reason_kind plan_empty，ends<br/>文本 = 原句；n ≥ 2 接“That is n times in a row…”"]
  F -->|被拒：游标不在末尾| R
  F --> Q["ThinkRequest(stuck)，等表思考栏记下（全挡，F-4 不变）"]
  Q --> S["表思考会话（≤ 6 轮；失败也交回）"]
  S --> M["MindChanged(answered) → _release 删请求"] --> R2{"D-4 仍成立？"}
  R2 -->|"是（会话什么都没写，或只写了备忘 / 日记）"| N
  R2 -->|"否（写了条目 / 有前驱复活）"| X["开帧，或等它自己开始"]
  X --> Y["之后再空：两条之间有 A 或 B → n = 1（清零）"] --> R
```

## 五、原创决策汇总（AGENTS §2.2 第 8 条；实施前报用户）

| 编号 | 决策 | 检索范围 | 现有做法为什么不直接适用 | 风险 | 不变量 | 验证 |
|---|---|---|---|---|---|---|
| O-1 | D-4：F-7 状态逐一归类“会自己开始”；`blocked` / `waits_for_steps` 由前驱链底与它的一步算 | Kinny & Georgeff 1991（IJCAI-91 原文）；Park et al. 2023 §4.3 | 文献的计划没有前驱边，没有“链底不动”的情形；只借“计划里有将来的条目就是有事可做” | 归类错会漏请或永不请 | 谓词成立 ⇔ 再没有消息会叫醒决策循环 | V-12–V-15 |
| O-2 | D-5：交回后计划仍空即再请，连续次数作为事实交给表思考、代码不读回（方向用户定） | 同上；gRPC Connection Backoff Protocol（只作下一轮退避线索） | BDI 假定规划必产出计划；Generative Agents 的计划按构造覆盖整天，都没有“规划者交回后仍空” | 会话消耗（不加退避，用户定） | 每次交回至多再请一次；没有可写的计数器 | V-16–V-25 |
| O-3 | D-5：连续次数从只追加数据的两条迹象派生（A 两条之间有帧的结局 / 造不出帧；B 新写了非备忘条目） | — | 存储不留中间快照，逐版本判不了 | 两种边角与字面定义不同 | 次数是事实日志与条目表的纯函数 | V-18–V-20，读数 |
| O-4 | D-6：duration 候选按所属条目的剩余时段算，超出上限不列、不截 | Park et al. 2023 §4.3 | 那里的时长由模型分解计划时直接写出，不经候选列举 | 覆盖长度见 D-7（上限一个游戏日，合法时段都在内） | 时段只一处定义（`queue_view.bounding_window`） | V-26–V-30 |

依据原句、适用条件与取舍写在各决策项的“依据”里（AGENTS §2.2 第 8 条）。D-0–D-3 不是原创决策（都往现成框架里填内容）；D-7 也不是（恢复语义取自绝对截止的成熟做法，见 D-7“依据”）。

## 六、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；夹具一律从现成代码路径产出）

| 编号 | 环节 | 失败模型 | 证伪的断言 | 证据字段 | 步 |
|---|---|---|---|---|---|
| V-1 | 读数（诊断） | 起算点仍是快进前的旧钟 | 组合根 + 假桥跑一段：假世界钟取 `presets.NEWBORN_WORLD` 的 06:07、`start_minute_of_day = 960`（同实跑的快进次序，`boot` 前有带旧钟的 `clock` / observe）；`game_minutes` = 末条带钟事件 − `boot.game`，R-36 同理；先用旧实现确认它红 | `boot.game`、`bridge(op=clock).game` | 1 |
| V-2 | 读数（诊断） | 没有 / 多于一条 `boot` 时静默回退 | 删掉 / 复制 V-1 日志里的 `boot` 行 → 三项读数都是 `missing("boot")` | 读数结构 | 1 |
| V-3 | 读数（诊断） | 不快进的运行读数变了 | `start_minute_of_day = null` 的现有夹具：新旧读数相同 | R-21、R-29 | 1 |
| V-4 | 读数（诊断） | 改法与实跑对不上 | 对 M-3e 六次 `runs/*/log.jsonl` 重算：R-36 = 52 / 49 / 26 / 100 / 31 / 64，合计游戏分钟 12,197 | R-36 `rows[].game_minutes` | 1 |
| V-5 | 回应（接纳的格式一半） | 无参数查询的 `{}` 被拒 | `inspect`、`query_balances` 收 `{}` 与 `{"atom": 自己的名}`；`{"atom": 别的名}`、多余的键照拒；`{}` 取自实跑 `deepseek.reply` 的 `arguments` 原文（六次共 18 次） | `session_end.rejected` | 2 |
| V-6 | 提示词（工具表） | 改写动到别的工具或违反严格模式 | 两张工具表发出的每个 `parameters` 与冻结版逐字相同（说明文字 第 3 步 另改）、`strict_problems == []`；本地原文里加一份非必填属性确认改写生效，删掉 `for_api` 那条确认 `strict_problems` 红 | 工具表摘要（R-1） | 2 |
| V-7 | 模块（启动数据） | 广场没进命名区域表 / 与 KNOWN 不一致不拒 | `boot_data` 多 “the plaza” (20, 42)–(20, 42)，中点 = 场地点 (20.5, 42.5)；改动 KNOWN 广场句或场地值任一 → `ValueError` | `boot.named_regions`、`boot.columns` | 3 |
| V-8 | 模块（启动数据） | KNOWN 里还有没登记的地点 | KNOWN 每个括号坐标组都落在某个区域的 `must` 句里；往 KNOWN 加一个地点句确认红 | `presets.KNOWN` | 3 |
| V-9 | 模块（列举器） | place 候选仍没有广场 | 新角色在出生点：place 候选含 `the middle of the plaza (told to me when I arrived): x=20.5, z=42.5`、来源 boot；`note_region("the plaza", …)` 按重名拒 | `listing.listed[].source` | 3 |
| V-10 | 提示词（推送心智） | 帧号仍进推送心智 | 组合闭环夹具（`test_run` 的补槽、抢占挂起两段）每次渲染的表思考与 Jev 推送心智里，快照中任何帧 id 都不以 `[f…]` 出现；等表思考条目写 `a value of <槽名> in [<条目>]`，槽名 = 那次 slot_open 的 `slot` | `jev.request.state`、`deepseek.request` | 4 |
| V-11 | 提示词（推送心智） | 去掉帧号后“已开始的调用”认不出是哪条 | 每行行首是帧的 `node`、一个条目至多一行；日志 `frame` / `listing` / `queue.open_items[].detail.frame` 仍带帧号 | `frame.frame_id`、`queue.open_items` | 4 |
| V-12 | 模块 `queue_view` | 归类表漏了或多了某种状态 | 表驱动：14 种状态各造一例（同一快照只有这一个条目，执行槽空、无请求），`View.plan_empty` 恰在 `no_way`、五种终态、链底不动的 `blocked`、一步全不动的 `waits_for_steps` 时为真 | `queue.plan_empty`、`open_items[].state` | 5 |
| V-13 | 模块 | 选值中的帧（槽在等“不早于”）仍算空 | `test_decide.py:1463` 那一例改为：不发 ThinkRequest；`Timer` 到了接着问下一槽 | ThinkRequest 数、`jev.slot` | 5 |
| V-14 | 模块 | `blocked` 字面算“会自己开始”，前驱是备忘时永不请求 | 条目 after 一个备忘 → 谓词真、请求一次；after 一个 `waits_for_time` 的条目 → 谓词假，前驱到点开帧 | `queue.plan_empty`、stuck 事实 | 5 |
| V-15 | 模块 | D-4 与 F-8 打架 | 意图里有 `waits_for_time` 条目时 `stuck_due` 为空、`plan_empty` 为假；F-8 现有各例（触发集合、关闭不触发、跨树 after）不改期望全过 | `stuck_due`、事实 ends | 5 |
| V-16 | 系统函数 `decide` | 交回后仍空不再请 | 空 → 请求 R1 → `MindChanged(answered=R1, accepted={})` → 同一 handle 里第二条 stuck 事实（reason_kind plan_empty）与新 ThinkRequest | 事实 kind / reason_kind、ThinkRequest | 6 |
| V-17 | 系统函数 | 不空也请 | 交回时会话写了 ready 条目 → 开帧、不写 stuck 事实；写了明早的日程 → 不写、`Timer` 到点开帧 | FrameStart、事实 | 6 |
| V-18 | 系统函数 | 次数不递增 / 读回 | 连续三次交回都什么没写：三条事实文本依次为原句、`… 2 times in a row …`、`… 3 times …`；`plan_empty_streak` 对同一日志复算 1、2、3 | fact.text、复算值 | 6 |
| V-19 | 系统函数 | 有帧开始过却不清零（A） | 两条之间条目跑完（outcome）→ 下一条 n = 1、原句 | fact.seq、kind | 6 |
| V-20 | 系统函数 | 新写条目不清零 / 备忘也清零（B） | 会话写的条目接纳后马上 `cannot_start` → 下一条 n = 1；会话只写备忘或日记 → n 照加 | ends 的 id 集、how / calls | 6 |
| V-21 | 系统函数 | 代码拿次数作门槛 | n = 1 与 n = 10 的同一快照：决策循环发出的消息除事实文本外完全相同 | 发出的消息 | 6 |
| V-22 | 系统函数 | F-8 其余去重被带坏 | 意图卡住按（节点, 终态, 时刻）去重的现有用例全过；plan_empty 事实不进 `stuck_due` 的“记过” | `stuck_due` | 6 |
| V-23 | 系统函数 | 世界事件多出请求 | 请求在等时来一条世界事件判 carry_on → 不新请求；交回后恰一次 | ThinkRequest 数 | 6 |
| V-24 | 系统函数 | 没有交回也再请 | 不发 `MindChanged`（模拟会话上限）→ 任意多条 `Timer` / 事实之后都不再请求 | ThinkRequest 数 | 6 |
| V-25 | 闭环（`LoopTest`，fakes） | 空转链断在任一环 | 空 → 请求 → 假表思考第一次什么都不写 → 再请、事实带 “2 times in a row” → 假表思考第二次写一条 ready 条目 → 开帧、帧完成；全程表思考会话恰 2 次 | session_start / end、fact、frame | 9 |
| V-26 | 系统函数 `candidates` | 候选值或单位错 | 条目时段 20:05–22:00、now 21:50 → 列出 v = 10 × 60 = 600、文字带 `window_text` 与 “10 minutes left (600 seconds)”（丙改写：原稿 g = 2.4、v = 250） | listing 候选 | 8 |
| V-27 | 模块 | 取错时段 | 祖先时段 `to` 更早 → 用祖先的；`decide._end_text` 的 expired 句子现有用例全过（改调 `bounding_window`） | listing、stuck 事实文本 | 7 |
| V-28 | 系统函数 | 超上限时截断或报错 | G0 `stay_a_while` 剩余 115 分钟（v = 6,900）→ 列出；同一时段换成模型自写、时长参数上限 600 的经验 → 不列、`skipped` 记原因一次（丙改写：原稿的 g = 0 一例随丙取消） | listing.skipped | 8 |
| V-29 | 系统函数 | 没时段也列 | 无时段的条目 duration 槽只列三档，与改前逐字相同 | listing 候选 | 8 |
| V-30 | 闭环 | 选了“到时段结束”仍提前完成或判 expired | Jev 选它 → 帧在 `to` 之后不久结束、条目 `done`（同刻 done 先于 expired） | frame、last_run、item_status | 9 |
| V-31 | 诊断脚本 | 读数算错 | 构造的日志上：连续次数最大值、空转会话数、D-4 残留（写 plan_empty 时有 `waits_for_time` / `running` 条目的条数）、D-6 列出 / 不列 / 选中各一例 | 诊断输出 | 10 |
| V-32 | 模块 `clock` / `executor`（单位） | 仍按 `wait_scale` 睡，或换算写在两处 | 倍率 24：`wait_seconds: 600` 实睡合计 25 s；倍率 1440：合计 600 / 1440 s；配置里写 `wait_scale` → unknown config key；harness 代码里不再有 `wait_scale` | 轨迹实睡、配置错误 | 7a |
| V-33 | 模块 `executor`（切片） | 不切，或片数、片长错 | N = 7,200、S = 1,800 → 4 片、每片 75 s（倍率 24）、片间边界 3 次；N = 600 → 1 片、0 次边界 | 实睡序列、边界回调次数 | 7a |
| V-34 | 模块 `slot`（片间边界） | 片间边界少做或多做 | 每个片间边界恰 1 条 `StepDone`（`step` 不变、`status` waiting）、observe 1 次、取收件箱 1 次；`frame_progress.step` 不变、没有 `step` 事件 | StepDone、observe 次数、frame_progress | 7a |
| V-35 | 系统函数（停下） | 等待中停不下，或停下后还睡 | N = 7,200，第 2 个片间边界取到 GoIdle → 树 `interrupted`（`HALT_REASON`），之后不再实睡；Stop 同理；`wait` 事件 interrupted、小结 `waited 3600 of 7200 s` | 结局、`wait` 事件、实睡 | 7a |
| V-36 | 系统函数（D 之前恢复） | 恢复做成续剩余 / 当作结束 / 从头再等 | N = 2 游戏小时、开始于 T，第 1 个片间边界（T + 30 min）被抢占、T + 70 min 恢复 → 完成于 T + 2 h，恢复段实睡 50 游戏分钟（续剩余是 T + 160、从头再等是 T + 190、当作结束是 T + 70） | `wait` 事件、`GameClock` | 7a |
| V-37 | 系统函数（D 之后恢复） | 已过 D 仍等 | 同上、T + 3 h 恢复 → 零实睡、不发命令、接着下一步 | 实睡、桥命令数 | 7a |
| V-38 | 系统函数（现有缺陷） | 恢复时重睡已做完的等待 | 树 `[A, wait 600, B]` 在 B 之前被抢占 → 恢复时 A 重放、wait 零实睡、B 发出；改前代码上红（重睡一次） | 实睡、桥命令 | 7a |
| V-39 | 系统函数（截止只定一次） | 恢复时重算 D | 同一等待挂起—恢复 3 次、每次都在 D 之前 → 完成时刻仍是 D；各段 `wait` 事件的 D 相同 | `wait` 事件 | 7a |
| V-40 | 决策循环 + 执行槽（抢占进得来） | 等待中更急的条目要等整段做完 | 帧在等 2 游戏小时，更高档的条目在第 1 片里到点（`Timer` window_open）→ 在下一个片间边界被抢占（`FrameStart(preempts)`）；改前要等整段等待做完 | FrameStart、frame 事件 | 7a |
| V-41 | 闭环（`LoopTest`，fakes） | 钟被快进越过 D 后恢复仍等 | 等待中的帧被睡眠帧抢占、睡眠快进越过 D → 恢复后零实睡完成、接着下一步 | `wait` 事件、frame | 9 |
| V-42 | 接纳（G0 契约） | G0 副本改多了，或契约不过 | 副本与 `g0-v2.json` 原件只差四处 `maximum`、四处来源注记与 `about`；16 条过契约；四处 `maximum` = `WAIT_SECONDS.maximum` = 86,400 | `experience_check`、逐项 diff | 8 |
| V-43 | 诊断脚本 | 等待读数算错 | 构造的日志上：`wait` 事件按结束方式计数、恢复时已过 D 的次数、I-2 违例数（应为 0）各一例 | 诊断输出 | 10 |

## 七、风险

1. **D-1 的改写收窄含义**：`for_api` 以前“两者都不改含义”，这条让 API 侧 atom 必填、本地可省。只对本地原文里有非必填属性的对象生效，现在只有这两份；以后谁写非必填属性，发出去都会变成必填——在 `for_api` 说明里写明，V-6 用一份非必填属性的 schema 盯住。
2. **严格模式不保证照 schema 发**：M-3e 18 次 `{}` 说明 DeepSeek 严格模式下模型仍会发不合 schema 的参数；本地校验仍是唯一把关，D-1 只把一种无害写法收下，别的格式错照拒。
3. **D-2 单列区域偏小**：作 survey / look / find_places 的区域只有一列，Jev 若选它，查回来的东西少；作 place 候选与 find_route 去处正合适。要更大的广场，模型得另起名字 `note_region`（“the plaza” 已被占，重名拒）——M-3e 里 6 次 `note_region` 都是 “the plaza”，下一轮会出现重名拒绝，属预期，看 R-11 读数。
4. **D-2 改了 B.8 例子与工具表摘要**：harness 指纹与工具表摘要都变；新句由统筹定。
5. **D-3 同一根下的辨认**：等表思考那句写的是那个帧所属的条目，同一根下被挡住的别的条目也写这一句（指向那一条），正是“所属条目”。同一根下若有两个帧同时在等，`queue_view` 现取第一个（`next(...)`），与改前一样只写一个。
6. **诊断与判定脚本对推送心智原文的依赖**：J-13 与 `decision_loop_texts` 按标题切段、不按句子，D-3 不影响；若别的读数按旧句匹配，第 4 步 时 grep 一遍 `scripts/`。
7. **D-4 让 NPC 等到点期间不想**：只剩明早的日程时整夜不请表思考（用户定的取舍）。读数：“只在等到点的空等”游戏分钟（D-4 可观测面）；长不长是下一轮的设计问题，本轮不加机制。
8. **D-5 会话消耗**：每次交回仍空就再请，会话出错很快交回（网关 502）或模型连续不写，会话上限（实跑 30）可能很快用满；不加退避（用户定）。读数：空转会话数、空转段里会话出错次数；退避的线索见 D-5 依据。
   （第 10 步查明，2026-11-27：会话出错让组合根整段运行停下，空转段里出错每段至多 1 次，“出错很快交回、会话上限很快用满”在现行组合根下不会发生。）
9. **D-5 次数判法的两种边角**（新写的一步一开始就挂在不动的前驱上；复活的条目没开帧又被关）：与字面“计划按 D-4 不空过”不同，读数对照，统筹已定按两条迹象判，见 D-5 末“统筹定”。
10. **次数一句可能让模型为“打破连续”写凑数的条目**（推断，未见数据）。读数：次数 ≥ 2 之后那次会话写的条目，后来的结局。
11. **D-6 在现行实跑配置下多半列不出**：上限 600 只覆盖 24 游戏分钟，M-3e 的 `stay_a_while` 时段 46 条里 39 条更长；不改上限或等待单位，walled-1 那种“做完再写”仍会出现。读数：因超上限不列的次数。
    （丙之后：上限一个游戏日，合法时段都在内，D-7 第 2 条；这一风险只剩模型自写经验里上限更小的时长参数。）
12. **D-6 用在多处等待的方式上会超出时段**（如 `patrol_two_points`）：B-8 让在跑的帧跑完，超出部分记读数（选中按方式分、结束时刻与 `to` 之差）。
13. **长等待期间叫不停**：`wait_seconds` 是一次实睡，判停与抢占只在原子步骤之间生效（`executor.py` 说明 G-9 一段）。现行上限下最长 24 游戏分钟，与现状相同；上限或 `wait_scale` 一旦放大，这段一起变长。
    （丙之后由 D-7 切片解决：两个边界之间至多一片 = 30 游戏分钟 = 倍率 24 下 75 墙钟秒，M-3e 里一次等待最长不可打断 60 墙钟秒，量级相同。收尾等线程的 `join_timeout_s` 120 s 大于一片。）
14. **D-7 长等待占住执行槽**：上限一个游戏日 = 倍率 24 下 3,600 墙钟秒，占实跑墙钟上限 5,400 s 的三分之二；`patrol_two_points` 选“到时段结束”会在每一轮的两处各等一次（D-6 第 5 条）。
    可打断（片间边界）、受时段作废与墙钟上限约束，不另加限制。读数：等待的游戏分钟按方式与候选来源分；结束时刻与时段 `to` 之差。
15. **D-7 片间边界多出的决策轮**：每片发一条 `StepDone`，决策循环每 75 墙钟秒多算一轮（`queue` 日志多一行），不调模型。读数：片间边界数、其中引起抢占的次数。
16. **睡眠帧的快进边界不发 `StepDone`**（现状，读代码所得，本轮不动）：睡着时更急的计划条目照旧等醒来才处理，只有世界事件经判断叫醒。D-7 只改 `wait_seconds`。

## 八、实施次序

做法同 M-3e §八：第 0 步统筹把 M-3e 冻结版（指纹 `33fcc9bf0b49f1de`）复制到 `.demo/observe/npc-three-loop-m3f-<日期>/`，基线全绿、记指纹，M-3e 目录冻结不动；之后每步一个单独代理会话、**串行**（同一副本里原位变异，并行会互相误红）、先红后绿、原位变异逐字节恢复，不跑 live、不调模型；统筹逐步在文件里核对。

| 步 | 内容 | 改哪些模块 | 依赖 | 测试 |
|---|---|---|---|---|
| 0 | 复制 M-3e 冻结版，基线全绿，记指纹（统筹） | — | — | 现有测试文件 |
| 1 | 诊断脚本开局起算点：`start_minute` 读唯一 `boot` 事件，`game_minutes`、`escape_readings` 改用它，缺 / 重复记 `missing("boot")`；函数说明删旧句；对六次实跑重算核对 | `scripts/diagnose_m3e.py`、`test_diagnose_m3e.py` | 无（下一轮开头先做，harness 不动） | V-1–V-4 |
| 2 | 无参数查询收空参数对象：`query_ops` 本地原文 `atom` 可省；`for_api` 加“属性全列进 required”；`strict_problems` 不变 | `formats`、`test_slot_think`（工具表与格式用例） | 无 | V-5、V-6 |
| 3 | 广场登记成启动区域：`boot_data` 的 `must` 与 `regions` 各加一项（场地值派生、KNOWN 核对）；B.8 例子换名；钉住 “the plaza” 为未知名 / 3 个区域的用例改 | `presets`、`formats`（B.8 例子）、`test_slot_think`、`test_m3`、`test_decide` | 无 | V-7–V-9，V-17（G0 契约）照跑 |
| 4 | 推送心智去帧号：`STATE_TEXT` 三句、`status_text` 的 `waits_for_thinking` 特例、`_started` 行首；钉住旧句的用例改 | `render`、`test_decide`、`test_slot_think`、`test_run` | 无（与 第 3 步 都改 `test_slot_think`，串行做） | V-10、V-11 |
| 5 | D-4 谓词：`WILL_START_STATES`、`compute.plan_empty` 读 `open_items`；模块说明“待办表空”改写；`test_decide.py:1463` 改期望 | `queue_view`、测试 | — | V-12–V-15 |
| 6 | D-5：`plan_empty_due` 去掉比较；`plan_empty_streak`（A、B 两条迹象）；`_stuck_text` 接次数一句；文本常量 | `queue_view`、`decide`、测试 | 5 | V-16–V-24 |
| 6b | 诊断测试里两段完整运行夹具按 D-4、D-5 重搭（第 5 步之后它们只靠墙钟停、7 条读数用例红；统筹加的一步） | `scripts/test_diagnose_m3e.py` | 6 | 原有读数用例 |
| 7 | `bounding_window` 收成一处，`_end_text` 改调 | `queue_view`、`decide` | — | V-27 |
| 7a | D-7 第 1、4–7 条：游戏秒与墙钟秒的换算（`clock`）、删 `wait_scale`；等待切片、片间边界（`StepDone` / observe / 取收件箱）；截止 D 记进挂起记录、恢复按 D（顺带修恢复时重睡）；`wait` 事件与轨迹、小结 | `clock`、`executor`、`slot`、`config`、`run.py`（`DRY_CFG`）、`logschema`、测试 | — | V-32–V-40 |
| 8 | D-6 + D-7 第 2、3 条：`Context` 加 now、`_durations` 多一个候选与 skipped 原因；`WAIT_SECONDS` 上限一个游戏日；G0 复制成本轮副本、四处 `maximum`、`G0_FILE` 与 g0 标签；`semantic_types.json` duration 说明；G0 整份重过契约 | `candidates`、`decide`、`formats`、`presets`、G0 副本、`semantic_types.json`、测试 | 7、7a | V-26、V-28、V-29、V-42 |
| 9 | 闭环三条 | `test_run` / `LoopTest` 夹具 | 第 6 步、第 8 步 | V-25、V-30、V-41 |
| 10 | 诊断：J-5 的 plan_empty 一半改成“每次交回仍空恰再请一次”；新读数（连续次数最大值、空转会话数、D-4 残留、D-6 三项、D-7 等待各项） | 诊断脚本 | 第 6 步、第 8 步 | V-31、V-43 |
| 11 | 全量离线：`run.py dry` 三种预设四项 0；测试循环 10 次；量工具表；重算指纹 | — | 1–10 | 全部 |

§十 第 1 条定丙（2026-11-27），7a 与第 8 步按 D-7 写定；7a 在第 8 步之前（上限放大之前先让长等待可打断）。

## 九、实跑读数与花费（实施完另写实跑计划；这里只定要读什么）

场景、次数与上限同 M-3e（`configs/trapped.json`：表思考会话 30、DeepSeek 240、Jev 600、墙钟 5,400 s、里思考会话 10，每次会话 6 轮；pit / walled 各 3 次，前 2 次小规模）。判定沿用 M-3e 的 J-0–J-16，D-4 / D-5 改到的 J-5（事实只写一次）要随新去重改口径，在实跑计划里写定。

| 读数 | M-3e 基线（6 次） | 看什么 |
|---|---|---|
| 停在表思考会话上限的次数 | 4 / 6（834–3,184 s） | D-4 之后应减少 |
| 就绪集空且执行槽空闲的游戏分钟 | pit-1 2,058、walled-3 2,078 | D-5 之后应不再有长段空等 |
| “没有可做的事”请求数；其中发出时有条目在等的 | 86；61 | D-4 之后后者应为 0 |
| “没有可做的事”连续次数最大值；空转期间用掉的会话数 | —（新读数） | D-5 的效果与代价 |
| 同一件事因做完太早而重写的次数 | walled-1 16 | D-6 |
| place 槽 none_fits；写死地点坐标被契约拒的经验 | 12 / 44；2 | D-2 |
| `close_todo` 拿帧号被拒 | 6 | D-3 |
| `query_balances` 等无参数查询被拒 | 18 | D-1 |
| 一次性指令里 `wait_seconds` 被拒 | 3 | ⑥ 要不要做 |
| “到时段结束”候选列出 / 不列 / 选中；选中的帧结束时刻与时段 `to` 之差 | —（新读数） | D-6、D-7 |
| 等待按结束方式计数；被抢占的等待、恢复时已过 D 的次数；完成的等待里不足 N 的条数 | —（新读数） | D-7（最后一项应为 0） |
| 片间边界数；其中引起抢占 / 判停的次数 | —（新读数） | D-7 |

**与 M-3e 基线不可直接比的项（丙改了等待的单位）**：M-3e 的三档 60 / 300 / 600 实为 2.4 / 12 / 24 游戏分钟（实睡 6 / 30 / 60 墙钟秒），M-3f 是 1 / 5 / 10 游戏分钟
（实睡 2.5 / 12.5 / 25 墙钟秒），短到 M-3e 的 1 / 2.4。凡含等待时长的读数都不能拿 M-3e 的数直接比：每帧的游戏分钟与墙钟秒、每游戏小时的帧数与请求数（R-21、R-29）、
就绪集空且执行槽空闲的游戏分钟、同一件事因做完太早而重写的次数（R-20：三档更短会让它变多，“到时段结束”会让它变少，按选中的候选来源分开读）、每次运行的游戏时长与花费。
比的时候按候选来源分（三档 / 到时段结束）、按每游戏小时折算，并写明单位不同。不含时长的计数（拒绝次数、none_fits、帧号被拒、无参数查询被拒）照常比。

花费：M-3e 每次 0.18–0.41 美元、6 次 1.82 美元。D-5 会让原来空等的运行多开会话（至多到会话上限 30），按每次至多约 0.45 美元估，6 次约 2–2.7 美元；整轮硬上限仍 15 美元、新账本。

## 十、待用户定

1. **（2026-11-27T04:30Z 用户定：丙——原话「按你推荐开新会话继续」，统筹推荐的是丙；细节统筹补成 D-7，2026-11-27T04:50Z）** **D-6 能覆盖多长、`wait_seconds` 的单位**（不是用户定过的设计，但会改测试配置或启动经验 G0 的数据，所以请用户定）：
   - 事实：执行器把 `wait_seconds: N` 实睡 `N × wait_scale` 墙钟秒（`executor.py:98`），游戏钟按 `clock_rate` 24 走；实跑 `wait_scale` 0.1，所以 1 个“秒”= 2.4 游戏秒，上限 600 只合 **24 游戏分钟**。
     M-3e 带时段的条目 90 条、时段中位 60 游戏分钟，`stay_a_while` 46 条里 39 条超过 24 分钟——照现状 D-6 多半列不出来。产品代码（`apps/`）里没有 `wait_seconds`，所以“哪种单位与产品一致”无从对照（分稿 B 的乙方案以此为理由，统筹核实不成立）。
   - 甲：照本稿做，只记读数，下一轮再看。代价：walled-1 那种“做完再重写”基本不会减少。
   - 乙（分稿 B 的建议）：实跑配置 `wait_scale` 改为 1，即“秒”= 墙钟秒 = 24 游戏秒，上限 600 合 240 游戏分钟（90 条里 84 条在内）。代价：模型写 `seconds: 600` 以为是 10 分钟、实际是 4 游戏小时，候选文字只能写成 “240 minutes (600 seconds)”，自相矛盾。
   - 丙（统筹建议）：把 `wait_seconds` 定为 **NPC 自己的游戏秒**（执行器实睡 `N / clock_rate` 墙钟秒，`wait_scale` 由钟倍率派生、不再单设），上限按时段能有多长放大（具体数在实施前按数据与依据定，写进本稿）。
     理由：NPC 看到的其余一切——时段、事实里的钟点、推送心智——都是游戏时间，等待也用同一单位，候选写 “until the end of its time: 115 minutes left (6900 seconds)” 前后一致；代价：G0 里四条带 duration 的经验与 `formats.WAIT_SECONDS` 的上限要改（数据，G0 整份重过契约）。
   - 乙、丙都要让长等待可打断：现在一次等待是一次不可打断的实睡，判停与抢占只在步骤之间生效；等待一长，急事要等它睡完。做法是把长等待按固定片切开、片间照步骤边界查停（片长复用睡眠快进现有的 30 游戏分钟一片），被抢占时这一步怎样恢复，实施前查依据（协作式取消）后写进本稿，单独一步实施。
2. D-4 的 `blocked` 怎么算、D-5 怎样判“清零”：分稿 B 列作待定，统筹按用户已定的本意定了（见 D-4、D-5 末“统筹定”），不再请用户定。

## 十一、对现行文档的回填清单（用户看过本稿后由统筹改；只加注、原文保留）

1. M-3e 附录 C.1 状态段表：`waits_for_thinking`、`started` 两行按 D-3 加注新写法（原文保留）；`set aside` 一句注明在 `render.STATE_TEXT`（拟）。C.2 不改。
2. M-3e 附录 B.8：例子换名（原句保留、加注）。
3. 通用心智稿 `2026-11-21-npc-generic-mind-decision.md` 参考 8（DeepSeek 工具调用文档）：补一句“M-3e 实跑严格模式下仍有 18 次不合 schema 的参数（`{}`）”与 API 参考里“Omitting `parameters` …”原句、本线未实测。
4. `formats.py` 模块说明的严格模式限制 3：补“本地原文可有非必填属性，发送前全列进 required”。
5. `presets.py` 模块说明“起始知识”一段：启动区域多广场，KNOWN 里的地点一律经 `must` 核对。
6. `diagnose_m3e.py` `game_marks` / `escape_readings` 说明（第 1 步里随代码改）；`per-link.md` §6 第二条加注“M-3f 第 1 步已修”。
7. 总框架稿 §3.5 F-8“此刻没有可做的事”一条：加注口径改为 D-4（`WILL_START_STATES`，`blocked` 由链底算）。
8. 同节“去重”一条末两句（“没有可做的事时……才再请求；世界事件……不触发”）：加注改为 D-5（交回后仍空即再请、次数从事实派生、不作门槛）；世界事件不触发仍成立。
9. §7 F-H-13 一行：加注 M-3f D-4、D-5 改了口径与去重。
10. §3.4 F-4 表 `plan_empty` 一行：加注口径见 D-4，挡法不变。
11. §3.4 F-6 表 L2 → L3“卡住请求”一行：后半改注“没有可做的事：每次会话交回至多一次（D-5）”。
12. §8 风险 8：读数加连续次数最大值、空转会话数。
13. §4.2 U-11–U-12、T-2、O-8 三行里“待办树有变化才再请求”：加注指向 D-5。
14. 下一轮 harness 副本 `queue_view` / `decide` / `candidates` 模块说明随第 5–8 步改（代码内文档，实施步里做）。
15. 通用心智稿 `2026-11-21-npc-generic-mind-decision.md` G-9（执行途中的新事件只在原子步骤之间看）：加注 M-3f D-7，`wait_seconds` 的片与片之间也是边界、挂起后按绝对截止恢复。
16. harness 副本 `executor` / `slot` / `clock` / `config` 的模块说明随第 7a 步改（代码内文档，实施步里做）；`per-link.md` §6 第二条加注“M-3f 第 1 步已修”（统筹，第 1 步核对后）。

回填状态（2026-11-27T12:30Z，第十四个统筹会话）：第 1、2 条加注在 M-3e 附录（C.1 状态段两行与 `set aside` 一句、B.8）；第 3、15 条在通用心智稿（参考 8、G-9）；第 7–13 条在总框架稿（§3.5 两处、§7 F-H-13、§3.4 F-4 与 F-6 两表、§8 风险 8、§4.2 U-11–U-12 / T-2 / O-8 三行），都只加注、原文保留。第 4、5 条已随第 2、3 步写进 harness 模块说明（`formats.py` 限制 3、`presets.py` 起始知识），第 6 条随第 1 步、第 14、16 条随各实施步做完；清单至此全部回填。

## 十二、进度

- 2026-11-27T02:57Z：用户定下一轮方向（原话与条目见 §一；M-3e 稿 §十一 同日条）。
- 2026-11-27T03:21Z–03:42Z：第一个起草代理会话三次因网关 502 中断、没写出文件；统筹改为两份分稿并行起草（A：D-0–D-3；B：D-4–D-6，`.demo/observe/npc-three-loop-m3e-20261125/steps/m3f-part-{a,b}.md`，均不进 git）。
- 2026-11-27T04:05Z：两份分稿写成、统筹核对（冻结版指纹 `33fcc9bf0b49f1de` 未变；分稿 B 的 `wait_scale` / `clock_rate` / 执行器实睡、场地文件里广场坐标都对过原文）并合成本稿。统筹定：D-1 本地收、D-2 例子换名、D-3 C.2 不改、D-4 链底、D-5 两条迹象与次数一句、D-6 候选文字写游戏分钟；§十 第 1 条待用户定。
- 下一步：用户定 §十 第 1 条、看过原创决策（§五）之后，统筹做第 0 步，按 §八 逐步交单独代理、串行、统筹核对；实跑计划实施完另写。
- 2026-11-27T04:30Z：统筹把合成稿报给用户（各项结论、统筹定的几处、§五 四条原创决策、§十 第 1 条甲 / 乙 / 丙与推荐丙），用户答「按你推荐开新会话继续」：§十 第 1 条定**丙**（`wait_seconds` 定为 NPC 的游戏秒、执行器实睡 `N / clock_rate` 墙钟秒、上限按时段长度放大，长等待切片查停）；用户对 §五 没提异议。丙的未定细节（上限取多少、切片后被抢占时这一步怎样恢复、G0 四条 duration 经验与 `formats.WAIT_SECONDS` 的改法）由下一统筹会话查依据后写进本稿、报用户结果，再做第 0 步。统筹换会话（接力说明第十二版在 `.demo/observe/npc-three-loop-m3e-20261125/handoff-brief.md`）。
- 2026-11-27T04:45Z（第十三个统筹会话）：第 0 步完成。M-3e 冻结版复制到 `.demo/observe/npc-three-loop-m3f-20261127/`（60 个文件逐个 sha256 相同，指纹 `33fcc9bf0b49f1de`），
  基线全绿（harness 115 / 121 / 123 / 66；scripts 100 / 14 / 19 / 111）；`steps/verify.sh`（多跑 scripts 测试）、`steps/brief-common.md`、`plan.md` 写好。进度表在该目录 `plan.md`。
- 2026-11-27T04:50Z：丙的细节写成 D-7（统筹定，报用户）：上限一个游戏日 86,400 秒（合法时段最长 1,440 游戏分钟）；被抢占挂起后按开始时定下的绝对截止恢复
  （依据：Linux `clock_nanosleep` 的 `TIMER_ABSTIME`、Temporal Workflow Pause 等，单独代理会话查原文，`steps/m3f-wait-resume-research.md`；统筹抽核引文）；
  片间边界照原子步骤边界发 `StepDone`、observe、取收件箱（决策循环只在 `StepDone` 处理抢占）；G0 复制成本轮副本再改，原件不动。起草时读代码查出一处现有缺陷：
  恢复时挂起点之前的等待会整段重睡，D-7 的同一条规则顺带修掉。§六 加 V-32–V-43，§七 加风险 14–16，§八 加 7a、第 8 步按丙写定，§九 加三项读数与“不可直接比”一段。
  第 1 步（D-0）已交单独代理会话（与 D-7 无关，先行）。
- 2026-11-27T04:57Z：第 1 步（D-0）完成（单独代理会话）：诊断脚本从唯一一条 boot 事件起算，缺或多于一条记 `missing("boot")`；V-1–V-3 先红后绿（V-3 钉“不变”，旧代码上本就绿），V-4 对 M-3e 六次重算 R-36 = 52 / 49 / 26 / 100 / 31 / 64、合计 12,197，与 D-0 期望相同。统筹核对改动文件、diff 与全部测试（harness 未动，指纹仍 `33fcc9bf0b49f1de`）；§十一 第 6 条的 `per-link.md` 加注已做。明细在 `.demo/observe/npc-three-loop-m3f-20261127/plan.md`。
- 2026-11-27T05:12Z：第 2 步（D-1）完成（单独代理会话）：无参数查询本地收 `{}` 与 `{"atom": 名}`，`for_api` 发送前把属性全列进 required，发出的两张工具表与冻结版逐字相同；V-5、V-6 先红后绿，变异 4 处。统筹核对文件、diff 与全部测试，指纹 `f0d6629bf2e3365d`。
- 2026-11-27T05:30Z：第 3 步（D-2）完成（单独代理会话）：广场由场地点派生成第四块启动区域并经 `must` 核对，B.8 例子换名 “the riverbank”；V-7–V-9 先红后绿，变异 6 处；契约 sha 不变。统筹核对文件、diff 与全部测试，指纹 `26ec98374cb1d097`。查出 `test_decide.BOOT` 手写 3 块区域、产品已产生不了，并进第 4 步改成产品产出。
- 2026-11-27T05:50Z：第 4 步（D-3）完成（单独代理会话）：推送心智三句状态段与“已开始的调用”行首不再写帧号，等表思考写槽名与所属条目；V-10、V-11 先红后绿，变异 5 处。同一步把 `test_decide.BOOT` 换成产品产出。统筹核对文件、diff 与全部测试，指纹 `2f1b39f097b6ccca`。
- 2026-11-27T06:18Z：第 5 步（D-4）完成（单独代理会话）：`WILL_START_STATES`、`plan_empty` 加“没有会自己开始的条目”；V-12–V-15 先红后绿，变异 5 处，harness 全绿，指纹 `81317178d5193a86`。诊断测试里两段完整运行夹具是按旧谓词写的（等到点的条目不再引起请求，正是 D-4 的本意），7 条读数用例红；统筹定在第 6 步之后加第 6b 步重搭这两段（§八）。另定：测试配置倍率 0 时等待不占墙钟（D-7 的换算，7a 实施）。
- 2026-11-27T07:07Z：第 6 步（D-5）完成（单独代理会话）：交回后仍空就再请；`queue_view.plan_empty_streak` 按迹象 A、B 从事实日志数出连续次数，≥ 2 时事实文本接一句；V-16–V-24 先红后绿（V-17、V-22、V-24 钉“不多请”，旧代码上本就绿，变异抓到），变异 11 处。统筹核对文件、diff 与全部 harness 测试，指纹 `3a8e71b06882bc7f`。诊断测试里 R-26 的夹具也按旧去重写，并进第 6b 步。
- 2026-11-27T07:37Z：第 6b 步完成（单独代理会话）：诊断测试里三段完整运行夹具按 D-4、D-5 重搭（只改脚本化会话写什么、何时写），8 条读数用例按原预期转绿、期望一条没改。统筹核对：harness 与 scripts 全绿，指纹仍 `3a8e71b06882bc7f`。
- 2026-11-27T08:13Z：第 7 步完成（单独代理会话）：`queue_view.bounding_window` 收成一处，expired 判定、槽的可做判定与 `decide._end_text` 都调它；V-27 先红后绿，变异 5 处。统筹核对：全部测试全绿，指纹 `e83fee8817f65c94`。“前驱 expired”那句一次性事实也该用它，并进第 8 步。
- 2026-11-27T09:11Z：第 7a 步的代理会话两次在写出代码前被网关中断，统筹拆成 7a-1 / 7a-2 / 7a-3。7a-1 完成：游戏秒与墙钟秒的换算只在 `clock`（倍率 0 → 0）、删 `wait_scale`、`GameClock` 到秒的此刻；V-32 先红后绿，变异 5 处。统筹核对：全部测试全绿，指纹 `417aa9a93d57733e`。
- 2026-11-27T09:30Z：第 7a-2 步完成（单独代理会话）：长等待按片切开、片间照原子边界发 `StepDone`（waiting）、observe、取收件箱，片间可停下与被抢占；V-33–V-35、V-40 先红后绿，变异 7 处。统筹核对：全部测试全绿，指纹 `87ee586ee0f424a9`。
- 2026-11-27T09:52Z：第 7a-3 步完成，第 7a 步完成：截止只定一次、挂起后按截止恢复（顺带修了恢复时重睡）、`wait` 日志事件；V-35–V-39 先红后绿，变异 7 处。统筹核对：全部测试全绿，指纹 `679b503bb7b13608`。I-2 的读数按世界钟精度留 1 游戏分钟容差（第 10 步）。
- 2026-11-27T10:14Z：第 8 步完成（单独代理会话）：duration 槽对带时段的条目多列“到时段结束”；等待上限 86,400 游戏秒；G0 复制成本轮副本只改四处上限（原件不动）；V-26、V-28、V-29、V-42 先红后绿，变异 9 处。统筹核对：全部测试全绿，指纹 `bccec58148723a68`，契约 sha 不变。`candidates` 与 `render` 互相导入，统筹定第 11 步把 `window_text` 挪到 `mind` 去环。
- 2026-11-27T10:38Z：第 9 步完成（单独代理会话）：闭环三条 V-25（空转再请、次数一句、第二次写条目开帧）、V-30（选“到时段结束”、帧在 `to` 后不久结束、条目 done）、V-41（睡眠快进越过截止、恢复后零片完成）；变异 7 处各被对应一条抓到；闭环里没发现产品缺陷。统筹核对：全部测试全绿，指纹 `1d0280b075ca62f3`。
- 2026-11-27T11:15Z：第 10 步完成（单独代理会话）：J-5 的 plan_empty 一半改成“每次交回仍空恰再请一次”，读数接上 R-38–R-44（D-1–D-7 各项）；用例先红后绿，变异 11 处。统筹核对：harness 与 scripts 全绿，harness 指纹不变。风险 8 加注（会话出错整段停）。
- 2026-11-27T11:53Z：第 11 步完成，**离线实施结束**（单独代理会话）：去掉 candidates ↔ render 的导入环、来源常量、旧说明；dry 三段四项 0；工具表与 M-3e 只差 B.8 例子名与 `wait_seconds` 上限；循环 79 / 80，失败一次查清是诊断 R-27 的锚点，实跑前另修（第 11b 步）。指纹 `eaddf9430a443dc3`（P-7 改账本名之后冻结）。实跑计划写成：`.demo/observe/npc-three-loop-m3f-20261127/live-plan.md`（同场景、同次数与上限，J-5 按 D-4 / D-5 改口径，读数到 R-44，新账本，6 次约 2–2.7 美元）。
- 2026-11-27T12:18Z：第 11b 步（诊断 R-27 锚点）与实跑准备 P-7（新账本 `runs/spend-ledger-m3f.json`）、P-3（驱动 `series_m3f.sh`）完成；统筹核对全部测试全绿，**harness 指纹 `72642b78332a392d` 冻结**；P-4（节点、容器、产品代码同 M-3e）、P-5（主机 UDP 平常；Tcpip 4266 最近一条 130009，早于本会话，不挡开工）已做。下一步 P-8 预检，然后小规模 2 次。
- 2026-11-27T12:19Z：第十三个统筹会话换会话：接力说明第十三版写在 `.demo/observe/npc-three-loop-m3f-20261127/handoff-brief.md`（第十二版存 M-3e 目录 `handoff/handoff-brief-v12.md`）；后台没有在跑的代理或命令。下一统筹会话从 P-8 预检接着做。
- 2026-11-27T12:22Z（第十四个统筹会话）：P-8 预检完成（看护下一次，末行 `DONE rc=0 stop=[]`）：Jev 三问各一次 status 200，表思考 / 里思考各 1 轮没停，两张工具表 `strict_problems` 空、摘要 `e4787b2e9f379151` / `df9a9f55a1d0df3a` 与冻结时量的相同（新工具表 DeepSeek 照收），0.011872 美元（不进账本）。P-9 核对过（无残留进程、无同名运行目录、账本未建、指纹 `72642b78332a392d`），12:22:46Z 起小规模 f1（pit-1 → walled-1）。同时回填 §十一 清单（见该节末“回填状态”）。
- 2026-11-27T21:05Z（第十四个统筹会话）：**M-3f 实跑 6 次全部跑完**（隔离节点、冻结指纹 `72642b78332a392d`，实跑计划 `.demo/observe/npc-three-loop-m3f-20261127/live-plan.md`，不进 git）。判定 J-0–J-16 六次全部成立，闭环链 153 / 155 走完、断点全空；停止：表思考会话上限 1 次、墙钟 5 次。D-1–D-7 各项的读数照契约：无参数查询缺 `atom` 被拒 0（M-3e 18）、place none_fits 2 / 33（M-3e 12 / 44）、帧号被拒 0（M-3e 6）、写“没有可做的事”时会自己开始的条目 0、连续次数最大 1（没有空转段）、“到时段结束”列出 18 选中 11、等待完成早于截止 0。停在墙钟的 5 次空闲大多是“只在等到点”（模型写的将来日程，D-4 让 NPC 到点之前不想），作下一轮候选交用户定。花费 2.02 美元 + 预检 0.01 美元；本线 UDP 0，没有新的 Tcpip 4266。按环节报告交单独代理写。
- 2026-11-27T21:45Z：按环节报告写成（单独代理会话，`.demo/observe/npc-three-loop-m3f-20261127/report/per-link.md`，不进 git），统筹核对计数与引文。要点：五次停在墙钟的运行每个游戏日白天有 8.6–12.7 游戏小时只在等到点（D-4 照契约 + 模型少写日程 + 醒来与结局 Jev 都判继续），与 M-3e 的断点不同；补槽 17 次、同一帧再开 0，时长补槽里模型在正文给了值却没有候选能接住；写死广场坐标的经验被拒 4 次（都在时长补槽失败之后）。长连接断开重发 47 次是 harness 原有设计，不算连接资源错误。**M-3f 实跑结束**；下一轮候选（报告 §9：空档请表思考的事实〔重提 D-4 / D-5〕、duration 的候选来源、一次性指令里的等待〔重提 ⑥〕）交用户定。
- 2026-11-28T01:20Z：用户定下一轮（M-3g）做哪几条（统筹按报告 §9 列了三条候选与建议，用户原话「1、2 都做，3 先不做」）：
  ①**空档时请表思考的事实**（重提 D-4 / D-5，用户同意）：醒来、帧结局等交 Jev 判的事实里写明计划里下一条最早何时开始、还有多久，由 Jev 判要不要停下来想；D-4 谓词与 D-5 再请不改，只往事实里填内容；
  ②**duration 多一种表思考能补的候选来源**（报告 §9 第 2、3 条合并）：补槽时表思考能补出一个时长候选，仍由 Jev 在列出的候选里选，不让表思考直接把值交进槽；补出的值记在哪里，起草时查依据再定；
  ③一次性指令里的等待（⑥）这一轮仍不做。表思考把原子当工具调（报告 §9 第 5 条）只记读数。统筹换会话（接力说明第十四版），由新统筹会话起草 M-3g 决策稿。
- 2026-11-28T02:15Z（第十五个统筹会话）：M-3g 决策稿起草完（两份分稿并行交单独代理会话、统筹核对合成）：[2026-11-28-npc-m3g-idle-wait-facts-and-noted-durations-decision.md](2026-11-28-npc-m3g-idle-wait-facts-and-noted-durations-decision.md)。①落成交 Jev 的问法里接一句计划里等到点的条目中最早的那条与还有多久（事实记录不变）；②落成表思考 `note_how_long` 在条目上记时长、列举时作 noted 候选仍由 Jev 选（原创决策 O-1，实施前报用户）。
