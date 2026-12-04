# NPC gather：格心打不到时改瞄可见面中心（决策稿，2026-11-30）

> 状态：**产品第 1–3 步完成并提交**（第 4 步 harness 回填排进 M-3j）。原状态：草稿，待用户看过再实施。不改协议，权威不动。决策项 A-1–A-6。原创决策：无（§三 依据）。
> 上游：[gather 够不着决策稿](2026-11-30-npc-gather-out-of-reach-decision.md) §九 末条（用户定修法）。本稿是它的续篇：`out_of_reach` 的语义与判码门槛不变。
> 证据：只读调查 `.demo/observe/npc-three-loop-m3i-20261130/report/stand-geometry.md`（不进 git，路径相对仓库根）。
> 代码引用以本 worktree 当前检出为准；`apps/npc_server/lib/npc_server/` 简写 `npc/`。

## 一、起因与用户的决定

**起因**：上一稿 V-5 的日志显示，平地上的地面格可能四个站位都打不到。只读调查（`stand-geometry.md` §1、§3）查清了机理：眼点比地面格格心高 H = 2.01 m，站位到最近格心的轴向水平距离是 2.0 m。射线先落在目标顶面的条件是 max(|dx|, |dz|) ≤ H，所以**平地裕量只有 0.011 m**：停点往盒外偏超过约 1 cm，射线就先命中相邻地面格的顶面。到达容差圆盘里有 48% 的面积会被挡；V-5 的三个平地停点外偏 0.06–0.16 m，全部被挡，复算结果与日志逐格一致。权威射线按规则工作，问题出在 `npc_server`：`Blueprint.stands/2` 的 1.5 m（`npc/blueprint.ex:55-63`）加上 `Skills.Gather.mine/3` 只瞄格心（`npc/skills/gather.ex:342` → `npc/world_request.ex:67-73`）。实跑中还没有观察到平地地表的 gather 失败（调查 §4，M-3h、M-3i 没有步级日志）。

**用户的决定**（2026-11-30T15:33Z，统筹列三项修法与建议，用户选了建议项，见上游稿 §九 末条）：

| 编号 | 定了什么 | 本稿 |
|---|---|---|
| ① | 格心打不到就改瞄可见面中心：只改 `npc_server` 的瞄准（`Gather.mine` / `WorldRequest.aim`），权威不动 | A-1–A-5 |
| ② | 先写决策稿，用户看过再实施 | 本稿 |
| ③ | 与下一轮 M-3j 一起实跑 | §八 |

没有选的两项：站位缩到盒边外 ≤ 0.51 m（会波及 build / builder / expand 共用的 `Blueprint.stands/2`，裕量仍然很薄），以及收紧到达容差（做不到 0.01 m 级的停点精度）。

## 二、目标与范围

- **目标**：`mine/3` 先瞄格心；格心那一枪没打到这一格时，再依次瞄“朝向眼点的面”的面心。哪一枪先命中这一格的天然宏格，就沿那个方向 `use_tool`。平地地面格从盒外的站位一定能经顶面打到，不再取决于停点偏了几厘米。`npc_mine` 日志里能直接读出这一格是经格心还是经哪个面打到的。
- **范围**：`npc/skills/gather.ex`（`mine/3`、`log_mine/4`、模块说明与 `@doc`）；`npc/world_request.ex`（把“眼点 → 一点的单位向量”提成 `toward/2`，`aim/2` 改为调用它，行为不变，见 A-1）；`npc/README.md`；相关测试。gather、expand（取料、平整）、`dig_cell` 都经 `mine/3`，一处改动三处同时生效（A-1）。
- **不在范围**：
  - 权威（`voxel_region`）不改。“权威接受面心方向”放在实施第 1 步，先用测试证实；证实不了就停下报统筹（A-4）。
  - `Blueprint.stands/2`、到达容差、`Route` 都不改。
  - 坑底第二层及以下仍是 `out_of_reach`，不另解（A-5）。
  - 判码、definition、措辞都不改（上游稿 D-2–D-4 不变）。
  - harness 接入放在下一轮 M-3j（§八）。

## 三、决策项

### A-1 谁共用瞄准、改动落在哪

`grep -rn "WorldRequest.aim\|Gather.mine\|probe_toward\|use_tool" apps/npc_server/lib` 逐个查（只列有实际调用的地方，说明文字略去）：

| 调用方 | 怎么用瞄准 | 改后行为 | 结论 |
|---|---|---|---|
| `Gather.mine/3`（`npc/skills/gather.ex:338-356`）→ `WorldRequest.aim/2`（`:342`） | g0 句柄 → 格心方向，`probe_toward` 后沿同一方向 `use_tool` | **改**：格心没打到再试面心（A-2） | **改动落点** |
| gather 自己逐格（`gather.ex:299-324` `dig/3`） | 经 `mine/3` | 平地停点外偏时能经顶面打到；坑底第二层仍被挡（A-5） | 受益，判码不变 |
| expand 取料（`npc/skills/expand.ex:526-547`，单格盒逐格调 `Gather.run/3`） | 经 gather → `mine/3` | 同上；上一稿 V-5 中被挡、靠换格才走通的平地地面格，改后第一格就能取到 | 受益，不改 |
| expand 平整（`expand.ex:436-453`，从站位逐格调 `mine/3`） | 经 `mine/3` | 挖的是地块地面以上的格，原来大多也打得到；只会多打到，不会少打到（A-2 末条） | 受益，不改 |
| `dig_cell`（`npc/skills/dig_cell.ex:61-67`） | 经 `mine/3`，眼点取技能开始时的位置 | 路线规划的站位在相邻格，水平距离 ≤ 1 m < H，平地原本不受影响（调查 §2）。上台阶、斜穿等情形下，格心被挡时多了面心可试，`blocked` 只会变少。`Route.dig_order/3` 的“由近到远”前提（视线只会被更近的格挡住，`npc/route.ex:142-157`）对面心同样成立，不用改 | 受益，不改；`blocked` 的说明（`dig_cell.ex:11-12`、definition `:28-30`）照旧成立 |
| Body 补方向（`npc/body.ex:1059-1069` → `world_request.ex:196-215` `target_fields/2` → `aim/2`） | 模型写的 `use_tool` / `dismantle` / `cast_spell` 只给了句柄、没给方向时，按眼点瞄 g0 格心 / g1-g2 微格心 | **不变** | 不改：`aim/2` 是不读世界的纯函数，不能探测；如果让它改瞄某个面，Body 会在不知道能否看见的情况下改变模型那条路径的行为（AGENTS §2.2 第 5 条） |
| 巡逻脑（`npc/brain/patrol.ex:71-76`） | 作者给定方向，`probe_toward` 后 `use_tool` 带同一方向 | 不经 `aim` / `mine` | 不受影响 |
| build、builder（`npc/skills/build.ex:93`、`npc/builder.ex:232`、`:246`） | 只用 `Blueprint.stands/2`；放置由权威只判眼点到格心的距离，不打射线（调查 §2，`world/prefabs.ex:356-361` → `production.ex:490-498`） | 不经 `aim` / `mine` | 不受影响 |

**落点**：只改 `mine/3` 的内部。`aim/2` 的对外行为不变。`aim/2` 里“眼点 → 一点的单位向量，眼点恰在该点时返回 nil”（`world_request.ex:70-72`）提成公开的 `WorldRequest.toward/2`，`aim/2` 的 g0 / g1 / g2 分支和 `mine/3` 的面心都调用它，同一个算法只定义一次（AGENTS §2.2 第 2 条）。`log_mine/4` 里另算了一次格心（`gather.ex:420-421`），改为记录实际瞄准的点（A-6），不再复制瞄准规则。

### A-2 可见面的定义与次序

- **候选面 = 朝向眼点的面**：以格心 c 为原点，眼点 e 在某轴上的分量满足 |e − c| > 0.5 时，这一轴上靠眼点那一侧的面算候选（眼点在该面所在平面的外侧）。每轴最多一面，所以**最多 3 面**；眼点在该平面上或在格内的轴不算（严格大于，与 mineflayer 同）。背向眼点的面不试：射向背面面心的射线也得先从某个朝眼面进入这一格，只是换了个入射点。mineflayer 不试背面；Baritone 六面都试，但不先按朝向筛。本稿取前者，探测次数最少。
- **“相邻格是空气”不判**。`npc_server` 一侧没有现成的“读一格邻居”查询，`look` 是要发给 Body 的原子，每面多读一次就多一次往返。而探测本来就会报出命中了什么：邻格是实心时，射线先命中邻格，记 `blocked`，自然换下一面。按最少新概念取（AGENTS §2.2 第 1、7 条），只按朝向筛，结果交给探测裁决。
- **次序：先格心，再按 y、x、z 轴的顺序试候选面**（只试朝向眼点的那一面）。第一枪命中这一格的天然宏格就停，沿那个方向 `use_tool`；不把所有面都探测一遍再挑最近的。
  - 先格心：与 Baritone `reachable` 一致（`reachableCenter` 在前，见依据）；平常情况一枪就够，改前能打到的格，改后探测次数与方向都不变。
  - 面的顺序用 y → x → z：mineflayer `digFace: 'raycast'` 的源码注释是 “Check y first then x and z”。y 在前，能先救平地这一主要情形（从上方看地面格，顶面一定朝眼点）。Baritone 的数组按代码实际算出的次序是上、下、+z、−z、+x、−x（数组注释写的 Down / Up 等与算式相反，算式 `min·s + max·(1−s)` 在 s = 0 时取 max），也是 y 在最前。两者只在 x 与 z 谁先上有分歧；本稿已经采用 mineflayer 的“只取朝向眼点的面”，次序也跟它，免得把两家的规则拼在一起。
  - 第一枪打到就停（Baritone 取法），不取 mineflayer 的“所有可见面里离眼点最近的”：本项目每次探测都是一次世界往返，命中目标格就已经满足权威的 `same_tool_target?`，没有必要再挑。
- **`foreign` 不回退**：格心命中这一格、但不是天然宏格（如作者 prefab 宏格）时，与现在一样直接回 `foreign`，不再试面心——目标格本身不能挖，换个面看到的还是它。只有“命中别的东西”与 `no_target`（射程外）才换下一点。面心比格心近（顶面心近 0.5 m），所以射程边缘的格也可能经面心救回来；这与上一稿“够不够得着只由权威射线裁决”（`gather.ex:11`）一致，本地不预检射程。
- **击打中途不换面**：命中之后的 `strike/4` / `again/4`（`gather.ex:378-407`）沿用那一枪的方向；`use_tool` 被拒、击后 `not_air` 仍照现状处理，不重新选面。

### A-3 瞄准点的精确位置：面心本身，不往格内收

- `probe_toward` / `use_tool` 发给权威的只是**方向**（单位向量，`world_request.ex:196-215`），不带终点。权威从**自己的**眼点 `actor.eye` 沿该方向射线，射程是工具的 `range_macro`（`apps/voxel_region/lib/voxel_region/world/tools.ex:40-53`），返回第一个实占用格；`use_tool` 再用 `same_tool_target?` 比对命中格与请求句柄，不同就回 `stale_target`（`world.ex:1808-1829`）。所以“瞄准点”只决定方向，射线会越过瞄准点继续走，不会停在边界上。
- 遍历规则（`apps/voxel_region/lib/voxel_region/damage.ex:389-442`）：按 1/8 m 微格做 Amanatides-Woo 遍历，包含起点格。同时越过多条边界（`abs(t − distance) < 1.0e-10`）时，各轴一起前进，不经过只沾棱角的格（`:425-434`）。
- 推论：从眼点射向朝眼面的面心，射线在面心处穿过该面所在的平面，从外侧的邻格进入目标宏格。面心在面内两个方向上都离棱 0.5 m（4 个微格），而面内的 x + 0.5、z + 0.5 恰好也是微格边界，所以会出现“同时越过多条边界”的情况。这时各轴一起前进，落进的微格仍在目标宏格内；浮点误差只会让射线先越过其中某一条，落进的也都是目标宏格内相邻的微格。所以**不需要往格内收**：面心离任何棱都有 0.5 m 的余量，收不收进 1 个微格对命中哪一格没有影响。Baritone、mineflayer 也都瞄面正中（各分量取 0.5 与 0/1，见依据），不收边。
- 真正的余量问题在别处：NPC 用 `move_to` 完成时的位置求眼点（`gather.ex:183`），权威用自己的 `actor.eye`。两者若有差别，瞄格心时同样存在；面心离棱 0.5 m，比格心擦棱的 0.011 m 宽得多。不另处理。

### A-4 权威接受面心方向：实施第 1 步先写测试证实

调查 §5、§6 说“权威接受面心方向”只是按代码推断（A-3 的链条），没有测试。实施**第 1 步只写这一条测试、不改产品**：

- **放在** `apps/npc_server/test/npc_server/npc_gather_test.exs`，紧接在上一稿 V-1 之后。夹具照 V-1 的写法：`NpcWorld.start()`，平地（y ≤ 63 是天然石料），`NpcWorld.body(..., spawn: {7.0, 66.0, 0.5})`（出生只沿 y 找落脚点，x / z 不变，`npc_gather_test.exs:362-363`），等到站稳（胶囊中心 64.9，眼高 65.5）。
- **几何**（写进测试注释）：目标地面格 (9, 63, 0)，格心 (9.5, 63.5, 0.5)。眼点 (7.0, 65.5, 0.5) 到格心水平 2.5 m > H = 2.0，相当于“站位外偏 0.5 m”。格心射线在 x = 8.875 处降到地面 64 以下，先命中 (8, 63, 0)。顶面心 (9.5, 64, 0.5)：射线在 x < 9.5 时都高于 64，到面心才进入地面，命中的是 (9, 63, 0)。
- **动作**：`Brain.Routine` 的 `steps` 只用原子：`probe_toward`，`direction` 是测试手算的单位向量（眼点 → 顶面心）；然后按镐打这种石料所需的击数（实施时照 `Route.dig_cost/2` 或 gather 现有测试取数）发 `use_tool`，`target: :probe`，**`direction` 要显式给出同一个面心方向**（不给时 Body 会按 `aim/2` 补格心方向，`world_request.ex:44-46`，得到的是 `stale_target`）。
- **断言**：① 探测结果是 `granularity 0、micro {72, 504, 0}、owner {0, 0}`；② 各次 `use_tool` 都没有回 `stale_target`；③ 结束后 `NpcWorld.cells` 里 (9, 63, 0) 已是空气，`NpcWorld.balance` 增加 512（一格）。另加一条对照：用格心方向探测，命中的是 (8, 63, 0)，证明这个夹具确实落在“格心被挡”的几何里。
- **证实不了就停**：如果探测没打到目标格、`use_tool` 回 `stale_target`，或余额、格子没有变化，实施会话停下，把日志原文报给统筹，**不改权威**，第 2 步不开。

### A-5 坑底第二层以下：仍 `out_of_reach`，不另解

调查 §3 末行：从地面站位看坑底，盒边处的射线只比格心高 H·0.5/2.0，坑沿却比格心高 1.5 m，要 H ≥ 6 才不被挡。顶面心比格心只高 0.5 m，同样被坑沿挡住；侧面的邻格是坑壁或盒里的其他格（实心），射线先命中邻格。所以上一稿 V-1（坑底 y 58，`npc_gather_test.exs:249-359`）与 V-5（2 层深的坑底 (6, 63, 0)，`npc_expand_test.exs:768-838`）改后都仍是 `out_of_reach`，作回归（§五）。V-5 中 (6, 63, 0) 的核算：从站位 (4.5, 67.5, 0.5) 射向顶面心 (6.5, 64, 0.5) 时，射线在 x ≈ 5.36 处降到土顶 66 以下，命中坑沿 (5, 65, 0)；−x 面的邻格 (5, 63, 0) 是实心地面；±z 两面不朝向眼点。四个站位对称。

### A-6 步级日志与探测次数

- **`npc_mine` 仍是每格一行**（上一稿 D-1 的写法与位置不变），不改成每次探测一行。改动：
  - 新增 `face=`：`center` 或 `+y` / `-y` / `+x` / `-x` / `+z` / `-z`（轴加符号，与日志里坐标 `x,y,z` 的写法一致；仓内日志还没有面的命名，不另起 top / east 之类的词）。取“决定这一格的那一枪”：命中了这一格就是那一枪瞄的点；全部没打到时是 `center`。
  - 新增 `tried=`：按顺序列出这一格探测过的点，如 `tried=center,+y` 或 `tried=center,+y,-x`。由此读得出多探测了几次，也能核对次序。
  - `aim=` / `distance=` 改为 `face=` 那一点的坐标、眼点到它的米数（原来固定是格心）。`cause=` 规则不变，取 `face=` 那一枪的原因，所以全部没打到时仍是格心那一枪的命中，与改前的日志可比（例如坑沿）。
  - 字段顺序：`npc_mine call= cell= eye= face= aim= distance= tried= result= cause=`。上一稿 V-1 的正则（`npc_gather_test.exs:308-310`）要按新字段改，断言内容不变（`face=center`、命中坑沿 y 63）。
- **探测次数与日志量**：每格最多多 3 次探测（格心 1 次 + 朝向眼点的面最多 3 面），只发生在格心没打到的格上；日志行数不变。被挡的格（如 V-1 的 64 次）探测次数最多变成原来的 4 倍，V-1 用例的耗时会相应增加（它有 `@tag timeout: 300_000`）。实跑里只有被挡的格才多探测，不预先优化。

### 依据（AGENTS §2.2 第 8 条）

- **Baritone**（成熟的开源 Minecraft 自动化，权威源码）`src/api/java/baritone/api/utils/RotationUtils.java`（master 分支，2026-11-30 只读核实）：
  - `reachable(ctx, pos, blockReachDistance, wouldSneak)`：先 `reachableCenter`（瞄 `VecUtils.calculateBlockCenter`），不行再按 `BLOCK_SIDE_MULTIPLIERS` 的数组顺序逐个 `reachableOffset`，都不行返回 `Optional.empty()`。
  - 面上的点：`xDiff = aabb.minX * sideOffset.x + aabb.maxX * (1 - sideOffset.x)`（y、z 同理），乘数取 0 / 0.5 / 1，即**面的正中**，不往格内收。注释写的 “Down / Up / North / South / West / East” 与算式的实际结果相反，实际次序是上、下、+z、−z、+x、−x。
  - `reachableOffset`：`rayTraceTowards` 后检查 `result.getBlockPos().equals(pos)`，即**第一命中必须是目标格**才采用这个方向。不预先筛选面，六面都试。
- **mineflayer**（PrismarineJS，官方文档与源码）：`docs/api.md` `bot.dig(block, [forceLook], [digFace])`，`'raycast'` “checks if there is a face visible by the bot and mines that face”；实现在 `lib/plugins/digging.js`：只取眼点在该轴偏离格心 > 0.5 的面（每轴一面），“Check y first then x and z”，瞄 `0.5 ± 0.5` 的面心，`raycast` 命中的格等于目标才算有效面，再取离眼点最近的有效面。
- **适用条件与对应**：两者的服务端规则都是“射线第一命中才算”，与本项目的权威射线（`damage.ex` 第一命中）加 `same_tool_target?` 比对同构。所以客户端一侧换瞄准方向就够了，权威不用改。
- **取舍**：面的筛选与次序取 mineflayer（只取朝向眼点的面，≤ 3 面，y → x → z）；“先试格心”与“第一个命中就用”取 Baritone。理由见 A-2。
- **原创决策：无**。不往格内收（A-3）是由 `damage.ex` 的遍历规则推出的结论，两家实现也都瞄面正中，不是新造的参数。

## 四、流程图

```mermaid
flowchart TD
  M["mine(cell, eye)：瞄准点 = [格心 | 朝向眼点的面心（y → x → z，≤ 3）]"] --> P["取下一点：toward(eye, 点) → probe_toward"]
  P -->|命中这一格的天然宏格| S["沿这一方向 strike / again（现状）"]
  P -->|命中这一格但不是天然宏格| F["foreign（不回退，现状）"]
  P -->|命中别的东西 / no_target| N{"还有下一点？"}
  N -->|有| P
  N -->|没有| B["blocked（cause 取格心那一枪）"]
  S --> R["mined / blocked(not_air、out_of_reach、occluded) / error（现状）"]
  R & F & B --> L["npc_mine … face= aim= distance= tried= result= cause="]
  L --> G["调用方：gather 判码 / expand 平整 / dig_cell（都不变）"]
```

## 五、按环节的测试矩阵（按 `../Voxim/Docs/Testing.md`；先红后绿；夹具一律从现成代码路径产出）

| 编号 | 环节 | 失败模型 | 证伪的断言 | 夹具 | 步 |
|---|---|---|---|---|---|
| W-1 | 权威（只读证实，不改） | 权威不认面心方向：探测打不到目标，或 `use_tool` 回 `stale_target` | A-4 全部断言：面心方向探测命中 (9, 63, 0)；`use_tool` 没有 `stale_target`；格变成空气、余额 +512；对照的格心方向命中 (8, 63, 0)。这一条不改产品，所以没有“改前红”。它证实的是本稿的前提，失败就停 | `NpcWorld` 平地，出生在 (7.0, 66.0, 0.5)；`Brain.Routine` 只发原子 | 1 |
| W-2 | 系统函数 `Gather.mine/3`（经 `dig_cell` 壳） | 格心被挡就放弃 | 同一夹具、同一出生点，`dig_cell` (9, 63, 0) → done `%{cell: [9, 63, 0]}`，格成空气、余额 +512；日志 `npc_mine … cell=9,63,0 … face=+y … tried=center,+y result=mined`。**改前红**：`blocked`，日志命中 `micro=64,504,0`（即 (8, 63, 0)） | 同 W-1；技能调用照 `npc_route_test.exs` 里 `dig_cell` 的写法 | 2 |
| W-3 | 次序与筛选（同 W-2 的日志） | 次序反了、筛选错了（试了背面或不朝眼的面） | W-2 的 `tried=center,+y` 逐字相等：先格心再 +y，没有先试 −x（−x 也朝向眼点，但邻格 (8, 63, 0) 是实心）；z 两面不朝眼点，不应出现 | 同 W-2 | 2 |
| W-4 | 坑底回归 | 面心回退把坑底误报成打得到，或日志改坏 | 上一稿 V-1（`npc_gather_test.exs:258`）仍是 `out_of_reach`，`blocked=16`，64 行 `npc_mine` 都是 `face=center` 且命中坑沿 y 63（正则按 A-6 新字段改）；V-5（`npc_expand_test.exs:782`）的第一格仍是 `out_of_reach`、expand 仍以 done 结束 | 现有 | 2 |
| W-5 | 共用方回归 | 改 `mine/3` 弄坏了其他调用方 | `npc_gather`（含 `:367` 射程边缘那条、`:154` 只挖天然格那条）、`npc_expand`（平整与取料）、`npc_route`（`dig_cell` 上台阶次序）、`npc_world_request`（`aim/2` 提出 `toward/2` 后冻结帧对拍不变）全绿；`npc_build` 不经 `mine`、`aim`，不跑 | 现有 | 2 |

**变异**（第 2 步做完后逐个原位改、跑、恢复，sha256 与改前一致）：
1. 去掉面心回退（瞄准点只剩格心）→ W-2 红。
2. 面的次序反过来（z → x → y）→ W-3 红（`tried` 不同；若筛选正确，z 两面不朝眼点，会变成 `tried=center,-x,+y`）。
3. 去掉朝向筛选（六面都试）→ W-3 红（`tried` 里出现 −y 等）。
4. `foreign` 也回退 → `npc_gather_test.exs:154`（作者 prefab 宏格永久跳过）应变红；如果它没红，说明这一条没被覆盖，实施会话报统筹再定，不另造夹具。

最小充分（AGENTS §3 第 14 条）：改动只在 `mine/3` 一处，W-2、W-3 直接证伪它；W-1 证实前提；W-4、W-5 只覆盖经 `mine/3` / `aim/2` 的现有用例。build / builder / Body 补方向这条路径不经改动点，不扩测。

## 六、实施次序

| 步 | 内容 | 谁 | 验证 |
|---|---|---|---|
| 1 | **只写 W-1**（A-4），不改产品代码。绿 → 结论交统筹，统筹核对后开第 2 步；不绿 → 停，日志原文报统筹，不改权威 | 单独代理会话 | `npc_gather_test.exs` 只跑这一条，再全文件跑一次；日志原文贴进回报 |
| 2 | 先写 W-2、W-3，确认改前红（`blocked`）；再改 `mine/3`（A-2、A-3）、提出 `WorldRequest.toward/2`（A-1）、改 `npc_mine` 日志（A-6），并按新字段改 V-1 的正则；W-2、W-3 转绿，W-4、W-5 回归；做 §五 的 4 个变异 | 同一会话续派 | `npc_gather` / `npc_expand` / `npc_route` / `npc_world_request`；变异各跑一次 |
| 3 | `npc/README.md`：日志清单里 `npc_mine` 的字段，gather / `dig_cell` 关于“沿眼点 → 格心”的说法，`Route.dig_order/3` 的说明（`npc/route.ex:146-149`）只补一句“格心被挡时会再试朝向眼点的面心”；gather 模块说明第 5 条（`gather.ex:15-18`）、`mine/3` 的 `@doc`（`:326-336`）、`dig_cell` 模块说明（`dig_cell.ex:6-7`）同步；V-5 注释里“地面层的格是临界几何”（`npc_expand_test.exs:778-779`）改写；`mix format --check-formatted`、`MIX_ENV=test mix compile --warnings-as-errors --force` | 同第 2 步 | 统筹核对 diff 与测试 |
| 4 | 回填 harness 下一轮 M-3j（§八），**不在本稿实施** | 统筹排进 M-3j | — |

验证命令（Linux / WSL，按 `wsl-test-invocation` 记忆；WSL 命令一律写成脚本文件后执行，不用 `bash -c`）：在 Git Bash 里执行 `MSYS_NO_PATHCONV=1 wsl.exe bash <脚本>`。脚本里：把 PATH 设成 `~/toolchains/hex/usr/local/lib/{erlang,elixir}/bin`；把工作树 rsync 到 WSL 原生目录（排除 `_build deps .git target priv/native`），同级放 `Voxim` 符号链接；测试库用独立的 docker postgres 容器；然后 `cd apps/npc_server && mix test test/npc_server/npc_gather_test.exs …`。汇总行认 `Result: N passed`。commit 信息在 Windows 一侧取。

## 七、风险与与以往用户决定的冲突

1. **前提未证实**：“权威接受面心方向”目前只是由代码推断（A-3）。第 1 步先证实，证实不了就停（A-4），不改权威。
2. **被挡格的探测变多**：每格最多多 3 次，只发生在格心没打到的格上（A-6）。坑底这类整盒被挡的情形，探测次数最多变成原来的 4 倍；V-1 用例和实跑里坑底 gather 的耗时会变长。不预先优化，实跑看量。
3. **只救回平地与部分侧面**：坑底第二层以下、四周被围住的格仍然打不到（A-5），仍报 `out_of_reach`。是否还要由产品自己找站位，不在本稿。
4. **眼点来源的偏差**：NPC 用 `move_to` 完成时的位置求眼点，权威用 `actor.eye`。两者若有偏差，与改前一样会影响结果；面心离棱 0.5 m，影响比格心擦棱小得多（A-3）。
5. **实跑频率未知**：M-3h、M-3i 中平地地表的 slot 级失败是 0 次，expand 内部的单格 gather 读不到（调查 §4、§6）。这次修复的收益要等 M-3j 的步级日志（`face=` / `tried=`）来读。
6. **与以往用户决定冲突的事实：无。** 查过 `docs/10-active/cross-cutting/*npc*` 中提到瞄准、格心、站位、`Blueprint.stands`、取料或 `dig_cell` 的稿（24 份，不含本稿）：`2026-09-21-npc-unified-interface-design`、`2026-09-22-npc-context-memory-contract`、`2026-10-06-npc-runtime-review-fixes`、`2026-10-08-npc-placement-phase`、`2026-10-09-npc-handoff`、`2026-10-11-npc-autonomy`、`2026-10-11-npc-life-loop`、`2026-10-11-npc-long-horizon`、`2026-11-11-npc-coordination`、`2026-11-12-npc-architecture-overview.html`、`2026-11-12-npc-progress.html`、`2026-11-16-npc-hindsight-recall-isolation-decision`、`2026-11-18-npc-full-capability-coverage-decision`、`2026-11-18-npc-scale-and-qinglan-entry-decision`、`2026-11-18-npc-skill-learning-decision`、`2026-11-23-npc-three-loop-framework-decision`、`2026-11-24-npc-route-and-teleport-decision`、`2026-11-25-npc-four-layer-framework-decision`、`2026-11-25-npc-m3e-timeliness-and-way-sources-appendix`、`2026-11-25-npc-m3e-timeliness-and-way-sources-decision`、`2026-11-25-npc-output-constraint-sections`、`2026-11-29-npc-m3h-noted-sources-and-survey-reach-facts-decision`、`2026-11-30-npc-gather-out-of-reach-decision`、`2026-11-30-npc-m3i-slot-open-write-hint-decision`。其中与本稿相关的“用户定”有三条，都不冲突：
   - 2026-11-25 修挖格次序（[路线稿](2026-11-24-npc-route-and-teleport-decision.md) 第 272-275 行，用户「那肯定得排序啊，从能挖到远处挖不到的。至于能挖到的先挖谁，无所谓啊」）：`Route.dig_order/3` 由近到远的前提是“视线只会被更近的格挡住”，对面心同样成立；面心回退只会让 `dig_cell` 的 `blocked` 变少，次序不用改（A-1）。
   - 2026-11-30T13:45Z 产品显式报“够不着”（上游稿 §一）：判码、门槛、措辞都不变；`out_of_reach` 仍表示“从到过的站位都打不到”，只是打不到的格变少了。
   - 2026-11-30T15:33Z 本稿的修法（§一）：只改 `npc_server` 的瞄准、权威不动，本稿照此。用户原话写的是“`Gather.mine` / `WorldRequest.aim`”，本稿把改动落在 `mine/3` 内部，`aim/2` 只做提取、行为不变（A-1 给了理由：Body 补方向那条路径不应随之改变）。这是落点的细化，不是改了用户的决定。

## 八、回填清单（实施后由统筹改；只加注、原文保留）

1. 上游稿 §九 末条之后：加注本稿链接与实施结论。
2. 下一轮 M-3j（不在本稿实施）：
   - observe 产物里的 `npc_mine` 读数加 `face=` / `tried=` 两列：统计格心被挡后经面心打到的次数、仍被挡的次数，以及每格平均探测次数。
   - gather 结局按码计数时，对照 M-3h、M-3i 看 `out_of_reach` 与 expand 内部单格 gather 的变化。
   - harness 的工具表摘要不受影响：gather 与 `dig_cell` 的 definition 都不改。
3. 若 M-3j 读数显示坑底或围墙内的格仍常被挡：要不要由产品自己按候选格反求站位，另议，不在本稿。

## 九、进度

- 2026-11-30T15:33Z：用户定格心打不到时改瞄可见面中心，只改 `npc_server` 的瞄准，权威不动；先写决策稿，用户看过再实施，并进 M-3j 一起实跑（§一）。
- 2026-11-30：本稿起草（单独代理会话；只读查代码，网络只读核实 Baritone `RotationUtils.java`、mineflayer `docs/api.md` 与 `lib/plugins/digging.js`；未改代码、未跑测试、未提交）。交统筹核对，再交用户看。
- 2026-11-30T15:45Z：统筹核对：`world_request.ex:67-73` 的 `aim/2`（g0 瞄 micro + 4）与 A-1 描述相符；测试目录每格余额 512（`npc_gather_test.exs:393`）与 W-1、W-2 相符；A-3 的推论（面心在面内两向离棱 0.5 m，同时越界时各轴一起前进、落点仍在目标格内）与 `damage.ex:425-434` 相符；A-1 把改动落在 `mine/3`、`aim/2` 行为不变，统筹定为用户决定的落点细化（Body 补方向的那条路径不跟着变）。没有要用户另定的项。交用户看，看过再实施。
- 2026-11-30T16:00Z：用户看过本稿后回“额度还在，请你继续”，统筹按同意实施处理。第 1–3 步交单独代理会话（说明 `.demo/observe/npc-three-loop-m3i-20261130/steps/gather-aim-impl-brief.md`）。统筹定：第 1 步 W-1 全部断言成立就直接续做第 2–3 步（不在第 1 步后停下等统筹），W-1 任一断言不成立仍按 A-4 停下、不改权威。
- 2026-11-30T16:43Z：第 1–3 步完成（单独代理会话）。W-1 证实前提：平地停点 (7.0, 64.91, 0.5)，格心方向命中 (8, 63, 0)，顶面心方向命中 (9, 63, 0)（g0、owner {0,0}），`use_tool` 四击 done、无 `stale_target`，格成空气、余额 +512；权威不改。改动：`WorldRequest.toward/2`（新增，`aim/2` 改调它、算式不变）；`Gather.mine/3` 加 `aim_points/2`、逐点 `attempt/6`；`npc_mine` 加 `face=` / `tried=`；gather / `dig_cell` 模块说明、`mine/3` @doc、`route.ex` `dig_order/3` 与模块说明、README、V-5 注释同步。W-2 + W-3 合为一条，改前 `blocked`（命中 (8,63,0)）→ 改后 `face=+y tried=center,+y result=mined`。变异 4 处：1、2 由 W-2 / W-3 抓到；3（六面都试）、4（`foreign` 也回退）起初没抓到，统筹定不另造夹具，在现成用例补断言——V-1 每行 `tried` 不含 `-y`、`:154` 用例 `npc_gather_end … foreign=1`——之后都变红；四次恢复 sha256 一致。**统筹另定（偏离 §二“definition 不改”）**：`dig_cell` definition 原写“沿眼睛到格心探测”，改后不准，改为“沿眼睛到格心探测，格心被挡时再试朝向自己的面心……blocked = 格心与朝向自己的面心都被别的东西挡住或在射程外”（给模型的说明须与行为一致）；M-3j 稿 D-2 的 harness 英文说明随之含 `dig_cell`。**残留**：变异 4 那次另有 `:507`（入射面在射程内）红过一次（余额 812、预期 512），日志未留；之后不变异全文件 5 次 + 单条 10 次、变异 4 单条 3 次 + 全文件 2 次都绿，未复现，原因未定（夹具每例新 World、文件后端，排除库残留）。统筹在 WSL 独立测试库重跑：gather 8、expand 21、route 5、world_request 12、abilities 10、skills 4、mind 30（1 excluded）全过；改过的 6 个文件 format 通过；warnings-as-errors 通过；容器连卷已删。主机 UDP 102 → 102。
