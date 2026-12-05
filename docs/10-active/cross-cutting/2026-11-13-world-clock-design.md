# 服务端权威游戏钟（世界时间）设计（草案，2026-11-13，待用户过目）

> **2026-12-05 更新：昼夜日 60 分钟（×24）→ 70 分钟（`day_duration_s = 4200`，倍率 144/7，对标 FF14 艾欧泽亚时间）。**
> - **原因**：60 分钟整除现实 24 小时，固定时段上线的玩家每天看到相同天色；70 分钟（4200 秒）与 1440 分钟不整除，自然轮转昼夜，同时拉长单个游戏日窗口，让 NPC 日常建设/社交更完整并降低按日触发的 LLM 频率。
> - **换算**：一个昼夜日 = 现实 **70 分钟（4200 秒）**；游戏 1 小时 = 现实 **175 秒（2 分 55 秒）**；游戏 1 分钟 = 现实 `35/12 ≈ 2.917 秒`；一周（7 个昼夜日）= 现实 **8 小时 10 分钟（490 分钟）**；现实一天 ≈ 20.57 个游戏日。
> - **落地**：服务端 `MmoContracts.WorldTime` 参数改为 `day_duration_s: 4200` 并提供精确整数换算函数；客户端 `FVoxelWeatherParams` 新增 `DayDurationSeconds = 4200`（`0` 保留旧 `DayClockMultiplier` 兼容）并同步 `DA_WeatherClimate` / `DA_WeatherClimate_TestOnly` / `Voxim.Weather.WorldClockReconcile`。
> - **双端共享对账表（§3 按 70 分钟重算）**：`E` → day 0 `06:00`；`E + 175 s` → `07:00`；`E + 3150 s (52.5 min)` → day 1 `00:00` weekday 1；`E + 4200 s (70 min)` → day 1 `06:00` weekday 1；`E + 7 × 4200 s` → day 7 `06:00` weekday 0；`E − 175 s` → day 0 `05:00`；`E − 4200 s` → day −1 `06:00` weekday 6。
>
> **2026-11-15 更新：倍率 72 → 24。** 用户 2026-11-15 经对话框定把游戏钟倍率从 ×72 调到 ×24。**原因**：规划模型按游戏钟写的时限（`by HH:MM`）在 ×72 下折成现实只有几十秒，太短（见 `.demo/observe/npc-slice1-20261112/s1r9/by-window.md`）。
> **新旧换算**：×24 下一个昼夜日 = 现实 60 分钟（旧 20 分钟），游戏 1 小时 = 现实 150 秒（旧 50 秒），现实 10 分钟 = 游戏 4 小时（旧 12 小时），一周（7 个昼夜日）= 现实 7 小时（旧约 2.3 小时）；每游戏日 5 次规划调用 = 每现实小时 5 次。
> **落地**：服务端 `MmoContracts.WorldTime` 的 `rate` 与其测试已改；客户端常量（`VoxelWeather.cpp` 的 `HourOfDay` 倍率、`Voxim.Weather.WorldClockReconcile`、`Voxim.Weather.Clock`）由另一个会话同步改，**两端必须用同一组对账用例**——§3 的表按 ×24 重算为：`E` → day 0 06:00；`E + 150 s` → 07:00；`E + 45 min` → day 1 00:00 weekday 1；`E + 60 min` → day 1 06:00；`E + 7 × 60 min` → day 7 weekday 0；`E − 150 s` → day 0 05:00；`E − 60 min` → day −1 06:00 weekday 6。
> **本页下文保留 ×72 / 20 分钟的原文作历史**，不逐句改写；以本段为准。
>
分类：全局系统功能（世界基础设施）。起因：用户 2026-11-13 定“服务端是权威，相应的世界基础设施（比如时间）得有”。NPC 计划层（“下午”“一周”）、客户端昼夜、将来的热学（SIM-7 禁止假定休眠期内昼夜不变）都读同一个。
依据：两份只读侦察（客户端昼夜实现、服务端现有时间 / 世界级持久状态 / 协议），行号来自子会话回报，未逐条复核。

## 1. 事实

**客户端已有一套确定性的昼夜与日历**（`Docs/Weather.md`，已验收，全局系统功能）：
- 公式 `VoxelWeather.cpp:136-139` 的 `HourOfDay`：`h = ((t − EpochUnixUs) × 72 mod 24h) + 6h`，再 mod 24；`t` = 服务端墙钟 `ServerTimeUs`。纪元 `EpochUnixUs = 1792972800000000`（2026-10-26T00:00Z），**×72 即一个昼夜日 = 现实 20 分钟**（测试断言 `VoxelWeatherTests.cpp:343-347`，设计 `Docs/Weather.md:61,200`）。
- 天气 / 日历是另一个时钟：×12，一个天气日 = 现实 2 小时，一年约 30.4 现实日，`EpochDayOfYear = 90`，有月份与季节（`Docs/Weather.md:60`）。**昼夜与天气刻意不同步**（一个天气日里过 6 个昼夜，`:64`）。
- 登录消息 `SessionStart`（会话协议、`@protocol_version 44`）已带 `server_tick`、`server_time_us`、`content_version`；客户端用它锚定。重连重新锚定，两端以服务端时刻对齐。
- `Docs/Weather.md:26` 写“服务端没有天气、时间，也没有游戏时钟”：准确说是**服务端只发墙钟，没有实现这条公式**。

**服务端**：
- 没有游戏时间。现有只有：World 的单调调度钟（`voxel_region/.../world/clock.ex:12`）、Scene 的 tick（`scene.ex:1032`）与场景时间线（`scene.ex:161`，`server_time_us` 由它给，`player.ex:826`）。`scene_epoch` 是路由代数，不是时间。
- NPC 的 `now_ms` 是现实墙钟（`runtime.ex:97-101`、`life.ex:209`），`DayPlan` / `LlmBudget` 用 `rem(now_ms, day_ms)`（`day_plan.ex:14,71`，`llm_budget.ex:34`；选择器文档 `:58` 写的 `day_ms = 1_440_000`，即 24 分钟，**与客户端的 20 分钟不一致**，以客户端为准）。
- 世界身份 = `content_version`；运行时一个节点只有一个 `VoxelRegion.World`；World 有一份随切点持久化的全局账（`@globals`，`pages.ex:706-707`，加字段不用改迁移）。
- 协议要求 Hello 精确匹配、无向后兼容协商；加字段 / 消息要改 `codec.ex`、`session/types.ex`、`session/wire.ex`、`@protocol_version`、`projectile_wire_test.exs:8` 的硬断言与客户端 `MmoSessionCodec.cpp`。

## 2. 设计

**定义（纯函数，整数微秒，不持有状态、不 tick）**

```
game_us(t) = game0 + (t − epoch_us) × rate        t = Unix 微秒（server_time_us）
```
参数三元组 = 现行客户端值：`epoch_us = 1792972800000000`、`game0 = 6 小时`、`rate = 72`。
派生量（整数，向下取整除法，纪元之前也成立）：昼夜日号 `day = floor(game_us / 24h)`；`minute_of_day = floor((game_us mod 24h) / 1 分钟)`（0..1439）；`weekday = day mod 7`。
月 / 季节取天气日历，**等有调用方再接**（现在 NPC 与计划只用到昼夜日与周）。

**为什么这样**
- 纯函数 + 墙钟：重启后自然接上，**不需要持久化、不需要周期广播、不需要新状态**；任何节点、任何 Scene 算出同一个值。
- 参数写成三元组而不是三个散常量：以后要“暂停 / 设定时间 / 变速”（GM、事件），就把三元组做成 World 全局账里的持久值（`@globals`，唯一写者 World）并配一条变更消息，函数本身不变。**现在没有调用方，不做。**
- “天”取昼夜日（20 分钟）：它决定“上午 / 下午 / 夜晚”，与屏幕上看到的一致。“周”= 7 个昼夜日（≈ 2.3 现实小时）。游戏半小时 ≈ 现实 25 秒，选择器一轮约 31 秒 ≈ 游戏 37 分钟，所以“半小时层”仍是选择器。

**放哪**：纯模块，建议 `mmo_contracts` 里的 `MmoContracts.WorldTime`（所有应用都依赖它、不引入新依赖；第二阶段它的参数结构就是 `SessionStart` 要带的内容）。候选落点与理由（侦察）：World 持有（适合将来的持久三元组，现在纯函数不需要进程）、Scene（只适合分发，不适合 owner）。实现时核对依赖图，若 `mmo_contracts` 不合适再换。

**读者与换源点**：NPC `Runtime` 的观察里新增世界时间（`runtime.ex:97` 附近）；快照的“Now”栏（内容规范）读它；`DayPlan` / `LlmBudget` 的 `day_ms` 路线是未接线的死代码，不动，计划层重做时直接读 `WorldTime`。

**两阶段**
1. **第一阶段（不改协议）**：服务端实现同一公式，参数与客户端当前冻结值相同。此时常量在客户端与服务端各有一份——用**双仓都断言的同一组手算值**对账（见 §3）。
2. **第二阶段（服务端才真正“权威”）**：`SessionStart` 带上 `(epoch_us, game0, rate)`，客户端天气驱动改读它、去掉本地常量。要改协议（44 → 45）、服务端编解码、客户端 `MmoSessionCodec` 与 `VoxelWeather`，且碰发版线的版本冻结——需与 voxim-d4 和客户端会话对齐、另排。**在它完成之前，“权威”只体现在服务端能算、不体现在参数来源上，这一点要说清。**

**时间怎么呈现给 NPC**（影响内容规范 §2 的“Now”栏与 §5 的测量）
- NPC 生活在游戏时间里：“多久以前”由代码把真实经过时间 × 72 换成游戏时间的词（真实 10 分钟 ≈ 游戏 12 小时），**Hindsight 里仍存真实时间戳**（不改记忆库，不让记忆库有第二个时间线）。召回问句里不写“昨天”“上周”这类相对词。
- 对已有实验的含义：S1-C3 里“重建后约 12 分钟”按游戏时间是约 14 小时；S1-E 第 3 轮测过的“过了 6 小时 / 3 天”档，对应真实 5 分钟 / 3.6 小时。离线测量里“过了多久”这一类驱动应按游戏时间的词重做，不沿用旧写法。

## 3. 测试（期望手算，不抄实现输出）

纯函数（`mmo_contracts`，无需数据库）。设 `E` = 纪元：
| t | 期望 |
|---|---|
| `E` | day 0，06:00，weekday 0 |
| `E + 50 s` | 07:00（现实 50 秒 = 游戏 1 小时） |
| `E + 15 min` | 现实 15 分钟 = 游戏 18 小时 → day 1，00:00，weekday 1 |
| `E + 20 min` | day 1，06:00 |
| `E + 7 × 20 min` | day 7，weekday 0 |
| `E − 50 s` | day 0，05:00（纪元之前，向下取整） |
| `E − 20 min` | day −1，06:00，weekday 6 |

独立依据：这些值同时是客户端 `HourOfDay` 公式在同输入下的值，实现时必须读 `VoxelWeatherTests.cpp:343-347` 与 `Docs/Weather.md:200` 核对，**并把同一组 (t → 时:分) 写进客户端的测试（另一个仓、另一个会话，需转达）**；不接受“服务端测试通过”单独证明两端一致。
NPC 集成：Runtime 观察带世界时间，由可注入的时钟决定（不用 sleep）。

## 4. 不做
暂停 / 设定时间 / 变速、持久化、周期广播、月相、月份与季节、把 `DayPlan` 接回来、第二阶段的协议改动（另排）。

## 5. 需要用户定的

**用户答复（2026-11-13）：三条全部按统筹会话的建议。** 即：NPC 看游戏时间、Hindsight 存真实时间戳；天 = 昼夜日、周 = 7 个昼夜日；第一阶段先上、第二阶段另排。下面是提问原文。
1. **NPC 看到的是游戏时间**（“多久以前”按 ×72 换算，Hindsight 仍存真实时间戳）——按此做？
2. **“天”取昼夜日（20 分钟），“周”= 7 个昼夜日（≈ 2.3 小时）**，月 / 季节取天气日历、有调用方再接——按此做？
3. **第二阶段（`SessionStart` 带参数、客户端去常量、协议 44 → 45）**：第一阶段先上（不改协议），第二阶段与发版线 / 客户端会话对齐后另排——还是现在就一起做？统筹会话推荐前者：第一阶段几十行 + 测试，不碰冻结；第二阶段牵涉发版与客户端，不应被 NPC 线的进度拖住。

## 6. 顺带发现（不属本线，转达）
- 选择器文档 `:58` 的 `day_ms` 24 分钟与客户端 20 分钟不一致：**已更正（2026-11-13）**，借鉴页里据 24 分钟算的换算同时更正。
- Voxim `Docs/Weather.md:26` 的“服务端没有……游戏时钟”表述滞后：属客户端文档。**已由 voxim-d4 派客户端 worker clock-1 处理**（改文档，并在 `VoxelWeatherTests` 加 §3 同一组对账值；若表与客户端不一致它会停下转本线核对）。
- **客户端对账已完成（voxim-d4 通报，Voxim main `93a9cb27`）**：新用例 `Voxim.Weather.WorldClockReconcile` 按 §3 七行断言时:分，与客户端现行 `HourOfDay` 全部一致，`Voxim.Weather` 13/13 通过；`Docs/Weather.md:26` 已改并链接本页。
  客户端没有日号 / weekday 接口，这两列只由服务端断言。**已知差异**：客户端对纪元前超过 6 小时的输入会得到负小时（C++ `%` 取负），表内值不受影响；服务端用 `Integer.floor_div` / `Integer.mod` 不会有此问题，第二阶段客户端改读服务端值时一并消除。（这是对方的通报，未在本线复核。）
- **第二阶段排期（voxim-d4 2026-11-13 答复）**：排在发版 `20261112-qinglan` 生产切换并公网冒烟通过之后；切换前任何协议变化都会打破当前冻结。对接人 voxim-d4，客户端改动由它派 worker，两端同提交冻结、同一次发版。服务端第二阶段方案准备好后发给它。在此之前本线不动协议。

## 7. Test-only 偏移（2026-11-20）

分类：只测试（Test-only），不进分发。起因：用户 2026-11-20“我觉得可以做一个testonly的世界钟偏移，不然每次测试事件相关的还得等，太浪费时间了”。
×24 下游戏日界落在每个现实小时的 :45，实跑想避开日界只能等到 :45 之后起跑；有了偏移，驱动起跑时选好偏移，让这一轮落在游戏日开头（如 06:00），随时能起跑。

**做法**：游戏时间 = §2 原公式（墙钟 + 偏移）。公式与参数三元组仍只在 `MmoContracts.WorldTime`（`params/0` 不变、不复制公式），偏移只加在输入的墙钟上：

```mermaid
flowchart LR
  env["VOXIM_TEST_WORLD_CLOCK_OFFSET_S<br/>（整数秒，部署环境）"] -->|"config/runtime.exs 解析一次<br/>WorldTime.test_offset_us!/1<br/>格式不对即启动失败"| cfg[":npc_server, :world_clock_test_offset_us"]
  cfg -->|"Runtime 起来时读一次"| rt["NpcServer.Runtime"]
  wall["墙钟 now"] --> rt
  rt -->|"WorldTime.at(now + 偏移)"| obs["观察 world_time<br/>（日号 / 钟点 / 星期）"]
  wall -->|"不偏移"| life["Life now_ms、心智视图、<br/>花费额度、Scene / World 钟、客户端时刻"]
```

- 开关：`VOXIM_TEST_WORLD_CLOCK_OFFSET_S`，十进制整数秒（可带正负号，不带空白与单位）。未设为 0，行为与没有这个开关时相同（加 0）；非 0 时 `NpcServer.Application` 启动打一行 `world_clock_test_offset Test-only offset_s=<值>` warning。`deploy/.env.example` 不列；`deploy/README.md` 写明生产不得设置。
- 参数从哪传：选“调用方给 `at/2` 的输入加偏移”，不改 `params`、不给 `at` 加第三个参数。理由：偏移是“这台部署读到的墙钟”的属性，不是游戏钟的定义（第二阶段 `SessionStart` 要下发的仍是不带偏移的三元组）；放进 `params`（如改 `epoch_us`）会让 §3 对账用的冻结值随测试开关变化；加参数会扩大纯函数的接口。换算的唯一读者是 Runtime（`runtime.ex` 观察写 `world_time` 的那一行），偏移在它 init 时从应用环境读一次存进状态；`NpcServer.Application` 启动时只读这个值来打 warning，不参与换算。解析函数放在 `WorldTime` 旁，让算法层测试一并覆盖格式。
- 校验只在 `config/runtime.exs` 加载这一处（信任边界）；按用户“专注 happy path”，不设上限、不做降级。

**不改什么**：发给客户端的服务器时刻（`server_time_us`）、Scene / World 的调度钟与 tick、花费额度的 UTC 高峰与北京日、Life 的现实毫秒（`now_ms` 间隔、时限、心智视图的 `now`）。“多久以前”（`Mind`）与任务停滞（`Life.Tasks`）是两个时刻的游戏时间差，`game_us` 是线性的，偏移相消，不受影响。会跟着偏移的是读 `world_time` 的一切：Now 栏、日计划 / 回顾 / 任务推进记的游戏日号与日内分钟、任务到期日。

**已知后果**：开偏移跑真实 UE 客户端时，客户端天色（`HourOfDay` 读未偏移的 `server_time_us`）与 NPC 的游戏时间会对不上。只在 Test-only 部署出现；要到第二阶段服务端下发参数后才能一致（届时偏移可并进下发值，另议）。

**依据**（2026-11-20 逐条核原文）
| 来源 | 原文（摘） | 对应与取舍 |
|---|---|---|
| Java SE 21 `java.time.Clock` 类说明（docs.oracle.com） | “The primary purpose of this abstraction is to allow alternate clocks to be plugged in as and when required.” “This approach allows an alternative clock, such as `fixed` or `offset` to be used during testing.” | 核到。测试换时钟是标准做法；本仓不引入时钟对象（只有一个读者），在唯一读点加偏移。 |
| 同上 `Clock.offset(Clock, Duration)` | “Obtains a clock that returns instants from the specified clock with the specified duration added.” “The main use case for this is to simulate running in the future or in the past.” “A duration of zero would have no offsetting effect.” | 核到。语义完全对应：基准钟照走、只加固定时长、0 即原钟。 |
| libfaketime README（github.com/wolfcw/libfaketime） | §4d：相对偏移须以 `+` / `-` 开头，无单位时按秒；§4c：“The absolute dates described in 4b) simulate a STOPPED system clock”；§4h：“works on a per-program (and not a per-user or system-wide) scope” | 核到（§4d 只核到摘要，原文过长未逐字引）。取“相对偏移、钟照走”而不取“绝对时刻”（会停钟）；作用域按进程。本仓不用 LD_PRELOAD 整进程造假——那会连 Scene / 花费额度的墙钟一起移，违反上面“不改什么”；只移游戏钟换算一处。不要求正号、不支持单位（只用整数秒）。 |
| Erlang/OTP《Time and Time Correction》（erlang.org） | “By adding current Erlang monotonic time with current time offset, you get current Erlang system time.” “Take time stamps with erlang:monotonic_time/0 and calculate the time difference using ordinary subtraction.” | 核到。“时刻 = 基准 + 偏移、差值用减法”与本节“偏移只移时刻、差值相消”同构。 |

**测试**（先红后绿；入口 `.demo/observe/npc-clock-offset-20261120/mix.sh`，日志在同目录 `logs/`）
- 算法层 `mmo_contracts` `world_time_test.exs`：墙钟取纪元后 50 分钟（未偏移 day 1、02:00），手算偏移 `nil` / `"0"` → 02:00、`"600"` → day 1 06:00、`"+75"` → 02:30、`"-3000"` → day 0 06:00、`"-7200"` → day −1 02:00 weekday 6；偏移 0 时 §3 表逐行同值；8 种非法原值 raise 且消息带变量名与原值。红 8 / 17 失败 → 绿 17 / 17。
- NPC 集成 `npc_runtime_world_time_test.exs`：真实 Runtime，改应用环境为 +1800 秒，断言 `world_time` 在“墙钟 + 偏移”的候选里、不在未偏移的候选里（模块改 `async: false`）。红 1 / 2 失败（实得 01:06，应为 13:06）→ 绿 2 / 2。
- 配置层：仓内没有 runtime 配置的测试先例，解析由算法层测；另手跑 `mix run --no-start`：未设得 0、`abc` 在加载 `config/runtime.exs` 时失败（ArgumentError 带变量名与原值）；`-600` 的 warning 行是在同一个 `--no-start` VM 里手动调 `NpcServer.Application.start/2` 打出的（`logs/config-*.log`），正常应用启动与 release 启动尚未实跑过——release 启动由 T-1 短场景驱动在 G0 核对 warning 行。

**进度**：2026-11-20 实现与测试完成（未提交）。驱动接入（T-1 短场景起跑时算偏移、经部署环境注入、判定器按偏移换算游戏日）由统筹另派。
