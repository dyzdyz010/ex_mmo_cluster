# 灵炁场与聚气设计（决策稿，2026-11-26）

> 分类：全局系统功能（World 物理状态 + 魔法取能）；手写目录夹具、注入时钟为只测试（不进分发）。
>
> 状态：**概念统一已拍板（A1 三者并存 + 蓄能石 η=0.95 / 灵炁 η=0.9；A2 材料 91 聚灵石 μ=500 + `anima_rest_shift_j`；A3 〈聚〉跳过他人保护区格；A4 `0x7E` 灵炁后缀 + Hello 47）；`magic-v2-anima` 已快进并入 `magic-v2-p1`，服务端全套实现、正式目录 v5 `0387b4aa…` 发布与 527 项服务端验证已通过（见 §11 2026-11-28）；现进入 `Voxim/magic-v2-online` 客户端一次性配套与双端验收。master 不含本专题改动。**
>
> 关联真相源：
> - 魔法规则正文（§4.1 灵炁方向草案，2026-10-01 搁置）：[`Voxim/Docs/Magic.md`](../../../../Voxim/Docs/Magic.md)
> - 世界书跨章依据对齐决策：[`TheWorldBook/docs/worldbuilding/decisions/2026-11-10-crosschapter-magic-basis-v1.md`](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-11-10-crosschapter-magic-basis-v1.md)
> - 施法者账、开户充能与取能分账：[`apps/voxel_region/lib/voxel_region/world/casting.ex`](../../../apps/voxel_region/lib/voxel_region/world/casting.ex)、[`magic/cost.ex`](../../../apps/voxel_region/lib/voxel_region/magic/cost.ex)；记录见 [施法分段 · 法杖光弹](cast-phases-2026-10-05.md)
> - 服务器时间线唯一来源：[`apps/mmo_contracts/lib/mmo_contracts/server_time.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/server_time.ex)
> - 连续世界与模拟时间语义：[`continuous-world-decision.md`](../voxel-authority/2026-10-24-world-region-paging/continuous-world-decision.md)
> - 系统正交纲领：[`2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - 共同测试规则：[`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 1. 背景与目标

### 1.1 起因

施法者能量是 World 里每个角色一本整数 mJ 账（`state.caster_energy`），写入只有三处：开户一次性充能（497 084.85 J = 50 发法杖光弹）、施放扣款、〈取〉（`energy.draw`）从蓄能石取能（`casting.ex:70`、`:456`、`:459`）。账**不自动回复**（Magic.md §10.5）。所以新玩家打完开户那 50 发光弹，就必须先搭“热源 → 热电回路 → 蓄能石”的充电装置才能继续施法，魔法的补能完全挂在电力链下游。

用户 2026-11-26 决定重启 Magic.md §4.1 的灵炁方案：让魔法有自己的、可再生但有限的能源。

### 1.2 世界书现状（重启前提，已逐条核对原文）

§4.1 当初搁置的条件是“世界书定稿后按其结论修订本节再开工”。世界书 10-01 之后确有定稿，但结论是**把 §4.1 依据表里的三条 Canon 改成了待定**：

| §4.1 依据表的写法 | 世界书现行状态 | 原文落点 |
|---|---|---|
| 背景密度均一（Canon 定性） | **Unknown** | `chapter2.typ:119`（卷一第二章 Unknown 框“灵炁分布与局部变化”）；决策 `2026-11-10-crosschapter-magic-basis-v1.md:18` |
| 质量体内部密度更高（Canon 定性） | **Unknown** | 同上 |
| 意识生命可主动聚集 = 聚气（Canon 定性） | **Unknown**；且“聚集不被等同于实际供能” | 同上；`2026-11-04-magic-will-casting-interface-v1.md:33` |
| 背景值 + 局部扰动的叠加场（Derived） | **Proposal**（“若后续采用密度场描述……背景值—局部梯度—通量”） | `chapter2.typ:122` |
| 局部耗竭的恢复时间、结晶（Unknown → 游戏填） | 仍为 **Unknown** | `chapter2.typ:119` |
| C4 有限可阻断通路、C5 账目 dE/dt | Canon 不变（C4 约束的是**结构的供能通路**，不是环境分布） | `2026-07-25-magic-substrate-v5.md:18-24` |
| “两系统不转换，世界书没有普通能量 → 灵炁” | **已不成立**：结构可从环境温差取能计入 P_feed 是 Canon | `chapter4.typ:115`（static-maintenance-v2） |

决策原文写明：改为待定“只表示它们暂停作为跨章共同确定前提，不表示这些现象不存在……日后可另立 Proposal，凭证据恢复”。暂停中的 Proposal-only 草案还提出“背景若可收取，须作为经有限通路来的 P_feed 并改变背景源，不默认无限免费能源”（`2026-10-02-glyph-anima-coupling-v10.md:153`）。

**本稿口径**：灵炁场、背景回补、聚灵材料、聚气都是**游戏侧机制，用来填世界书的 Unknown**，不回写正典，也不再标成 Canon（Magic.md §11.1 已允许“游戏数值不需批准，§4.1 可先实现”，但前提从“Canon 的游戏取值”变成“Unknown 的游戏假设”，需用户确认，见 U1）。模型满足上面那条 Proposal 的精神：回补速率有限、取用会抽稀本地、背景流入在账上显式记一行，不是隐藏的免费能源。“魔法与电力互不转换”从世界书约束降为**游戏设计选择**（见 U5）。

### 1.3 设计原则、目标与非目标

**设计原则（用户 2026-11-26 定）：**

1. **灵炁是可再生能源，魔法是守恒口径的例外**：灵炁背景是显式开放边界，能量可以从背景进入世界，也可以回到背景。守恒按**账目闭合**判定，“世界 + 背景账户”的总量恒定（§2.5）。这与现有热系统和气候环境换热（`environment_j`）是同一种做法。
2. **自然功率有限**：不借外物时，施法者获取灵炁的速率受两层限制：自身取入功率 P_gather（一次〈聚〉能多快），以及本地回补（同一处多久恢复）。换个地方能避开本地回补的限制，但避不开 P_gather，所以 **P_gather 是自然功率的真正上限**。
3. **高功率靠外物**：聚灵石等高 μ 储存体先把灵炁攒起来，〈取〉一次取走，不经取入时长；聚灵法阵（S4）把更大范围的回补汇到一处。外物有储量上限，也有自己的回补速率，所以同样不是无限。

**首片目标（S1–S2）：**

1. 每个宏格有一份灵炁量，处处有背景静息值；被取用后按有限恢复时间回补。
2. 新符号〈聚〉（`energy.gather`）：施法者从周围球内取灵炁进施法者账。这是“回蓝”的正常入口，有成本、有前摇、会抽稀本地。
3. 账可闭合：场的变化 = 背景流入 − 取走；取走 = 施法者取得 + 灵炁辐射。
4. 可观察：快照读口能读到盒内灵炁记录和账，结构化日志能还原每笔取用。

**后续（S3，本稿定方向，开工前补决策）：** 聚灵石材料、〈取〉改为从灵炁格取、蓄能石退出魔法来源（U5、U6）。

**明确非目标：**

- 格间流动、导灵玉 / 灵阀 / 限流符、灵晶世界生成、灵炁随物品携带、集体仪式、中继、无人值守法阵（S4，各自另立决策稿；无人值守与“常驻构造体须施法者在线付能”护栏冲突，须用户破例）。
- 聚气的身体代价（Magic.md §12 待定；World → Body 目前没有扣代价的通道）。
- 给玩家显示“此处还有多少灵炁”的线上字段（需要升协议，S3 随聚灵石储量一起考虑）。
- 开户充能不改。

---

## 2. 模型

### 2.1 量与参数

| 符号 | 含义 | 首片取值 | 归属 |
|---|---|---|---|
| A | 宏格灵炁量（J） | — | World 状态 |
| V | 宏格体积 | 1 m³（`VoxelMacroSizeCm = 100`） | 空间常量 |
| φ₀ | 背景静息密度 | 2 000 J/m³（§4.1.4 草案） | 魔法目录 |
| μ | 材料聚灵系数 | 空气与所有现有材料 1；聚灵石 500（S3） | 属性目录，缺省 1 |
| μ_eff | 宏格有效聚灵系数 | 整宏格（granularity 0）取该材料 μ；空气、细化宏格取 1 | 规则 |
| rest | 静息量 = μ_eff · V · φ₀ | 首片处处 2 000 J | 派生 |
| τ | 回补时间常数 | 600 s（§4.1.4 草案） | 魔法目录；S4 灵晶引入时再加材料级覆盖 |
| ε | 吸附阈值（目录要求 > 0，使到期时刻有限） | 1 J | 魔法目录 |

### 2.2 演化：线性弛豫 + 读时闭式求值

首片没有格间流动（所有材料导灵率 κ = 0），每个宏格独立服从

  dA/dt = (rest − A) / τ

闭式解精确为

  A(t) = rest + (A₀ − rest) · e^{−Δt/τ}，Δt = max(0, t − t₀)

- **记录**：只存偏离静息的格，`{a_j: A₀, at_us: t₀}`，以宏格坐标为键。无记录 = 静息量。
- **读时求值**：任何读取都按当前服务器时间 t 代入上式，不需要逐拍推进、活动集或唤醒。未驻留页、调度延迟、停机都不会丢失演化时间，因为值只取决于 (记录, t)。
- **吸附契约**：若 |A(t) − rest| ≤ ε，则 A(t) 定义为 rest。因此“删记录”在任何时刻做都不改变状态，只是表示的变化。记录的到期时刻可在写入时算出：t₀ + τ·ln(|A₀ − rest| / ε)。抽空的普通格约 76 分钟（600·ln 2000 s）后到期。
- **Δt 下限 0**：`ServerTime` 每次 VM 启动按墙钟重新锚定。跨重启墙钟回拨时不让偏差反向放大。

### 2.3 灵炁归空间格，不归材料实例（原创决策，见 §3 D2）

- A 属于宏格坐标；材料变化**保持 A 不变**，只改变 rest（μ_eff 变化）。
- 推论 1：用 μ = 1 的普通材料挖、放、建造，rest 不变，**不产生任何记录**。
- 推论 2：没有“放置—取用—挖掉—再放置”的白嫖。放下聚灵石时，它继承该格原有的 A（例如空气的 2 kJ），之后只能靠 τ 限速的背景回补充满。挖掉满的聚灵石，灵炁留在原格，按 τ 回落到空气静息值，回落量计为背景流出。
- 推论 3：灵炁不随物品带走（携带式储量属 S4 灵晶）。
- rest 变化计入 `anima_rest_shift_j`，对照热系统“环境温度变化时存量显热进重标账”（`world.ex:1189-1222`）。首片没有 μ ≠ 1 的材料，这条路径在 S3 才有调用方，届时一起实现。

### 2.4 取用

两种取用只差“取哪些格”，分账共用 `Magic.Cost.draw/4`（同一整数 mJ 规则，不另写公式）：

| | 〈聚〉`energy.gather{energy_j}`（S1） | 〈取〉`energy.draw{energy_j}`（S3 改目标） |
|---|---|---|
| 发出 | `hand`，以出手时手边点为球心 | `at_target`，眼睛射线命中的整宏格 |
| 取用格 | 格心在半径 r 球内的宏格（r = 4 m 时 257–280 格，视球心位置） | 单格 |
| 可取总量 | ΣA_i(now) | A(now) |
| 分账 | `Cost.draw(请求 mJ, trunc(可取 × 1000), 余额 mJ, 目录)` → taken / gained = round(η·taken) / loss | 同左 |
| 写回 | 每格按比例 A_i ← A_i · (1 − taken / ΣA)（原创决策 D6） | 该格 A ← A − taken |
| loss 去向 | **灵炁辐射回背景**（场账 `field_loss_radiated_mj`，整数 mJ），不变成热 | 同左（现行蓄能石是变成石格的热，S3 改） |

分阶段失败与支付沿用魔法 v2 规则（`Cost.staged_failure/3`）：可支付 = 余额 + gained（取用的构型损耗从取得里付），`available_mj < spent_mj` 在第 1 步中断（`:interrupted_energy`，`fail_step = 1`），扣 `min(spent_mj, 余额)` 按释放形态落于形成位置，场不变；Ω 不足（`:interrupted_omega`）先判。建成时施法自身的构型损耗仍按现行 `cast_waste_j` 落脚下成热，与世界书“维持消耗以普通热、微弱辉光或灵炁辐射进入环境”（`chapter4.typ:115`）一致。

### 2.5 账

```mermaid
flowchart LR
  BG["背景 φ₀（边界，游戏取值）"] -- "回补 (rest−A)/τ" --> CELL["宏格灵炁 A"]
  CELL -- "高于静息时回落" --> BG
  CELL -- "〈聚〉球内按比例 / 〈取〉单格" --> TAKE["taken"]
  TAKE -- "η" --> CASTER["施法者账（整数 mJ）"]
  TAKE -- "1−η 灵炁辐射" --> BG
  GRANT["开户充能"] --> CASTER
  CASTER -- "施放" --> OUT["热 / 光 / 动能（既有热账、拟态账）"]
```

**守恒口径（用户 2026-11-26 定）**：体素世界内部的能量不守恒，因为灵炁会从背景流入、回到背景。把背景当成一个账户，则每一焦耳都有出处，“世界 + 背景”总量恒定。本仓已有同类边界项：热和气候环境换热（`environment_j`，`thermal.ex:634`）、开户充能（`caster_granted_j`，`casting.ex:59` 注释原话“凭空注入”）、燃烧与作者初始化燃料（`combustion_j`、`fuel_initialized_j`，`observation.ex:79-85`）；世界书 C5 `dE/dt = P_feed − P_work − P_emit − P_leak` 本身也是开放系统记账。运行时不加守恒断言，闭合由测试核对（同热账）。

场账（`state.anima_ledger`，独立于热账与结构账；按魔法 v2 移植口径改名并统一整数 mJ，与结构账 `anima_radiated_mj` 区分）：

- `field_taken_mj`：〈聚〉/〈取〉从场取走的总量（整数 mJ，累加 `draw.taken_mj`）。
- `field_loss_radiated_mj`：取用损耗回到背景（整数 mJ，累加 `draw.loss_mj`；与拟态结构维持损耗 `anima_radiated_mj` 是两笔不同的账）。
- `field_background_j`：已兑现的背景净流入（浮点 J，带号；指数闭式解连续值）。在记录被改写或吸附删除时，把“从 t₀ 到此刻的弛豫量”与写回吸附残差计入。
- `anima_rest_shift_j`：材料变化造成的静息量移位（S3 起）。

施法者账来源项（沿用现有 `state.thermal` 账里的施法者项）：新增 `caster_anima_j`（从灵炁取得的 `gained_mj / 1000`）。`caster_drawn_j` / `draw_loss_j` 在 S1–S2 只表示蓄能石取能，S3 起冻结不再增长。

闭合式（测试侧核对，运行时不加断言；对照热账做法）：在观察时刻 t_obs，

  Σ_记录 (A_i(t_obs) − rest_i) = field_background_j + 待兑现弛豫 + anima_rest_shift_j − field_taken_mj / 1000

  field_taken_mj = round(caster_anima_j × 1000) + field_loss_radiated_mj

其中“待兑现弛豫” = Σ_记录 (A_i(t_obs) − A₀ᵢ)，由快照读口一并给出。

---

## 3. 架构决策

### D1：首片不做格间流动，读时闭式求值（不复用热内核逐拍）

| 候选 | 做法 | 取舍 |
|---|---|---|
| A. 复用热内核逐拍 | `kernel.rs` 的 `advance` 已是“扩散 + 向环境弛豫”通用解算器（C → μV、T → φ、`faces` 填 μV/τ），另写一层灵炁 sim/domain | **首片不采用**：常驻层 `sim.rs` 和 Elixir 编排写死热语义；空气不是热节点，几何生成不出空气格；与热共用 World 每 500 ms 的预算；未驻留页静止、停机不补算，正是连续世界稿记下的时间缺口（`continuous-world-decision.md` §2） |
| **B. 线性弛豫闭式解 + 读时求值（采用）** | 记录 `{A₀, t₀}`，读时代入指数解 | **采用**：无逐拍成本、无活动集、无唤醒；“时间不能暂停”按构造成立；首片所有材料 κ = 0，闭式解是**精确解**，不是近似 |

退出条件：S4 引入导灵玉（κ > 0）时，连通导灵网络里的格改为逐拍推进（届时复用 `kernel.rs` 的 `advance` + 薄灵炁层，另立决策稿），孤立格继续用闭式解。记录格式 `{A₀, t₀}` 两者通用：逐拍推进只是在每步把记录改写成新的 `{A, t}`。

依据：

- 集总参数体对环境的线性弛豫，解析解是以时间常数为尺度的指数逼近：Incropera 等，*Fundamentals of Heat and Mass Transfer*，§5.1 集总参数法。适用条件是单格内部均匀、与邻格无耦合，本稿首片满足（κ = 0）。
- 存“地标时刻 + 当时值”、在查询时按衰减函数求当前值，而不是按时钟逐个衰减：Cormode, Shkapenyuk, Srivastava, Xu, [*Forward Decay: A Practical Time Decay Model for Streaming Systems*](https://dblp.uni-trier.de/rec/conf/icde/CormodeSSX09.html)，ICDE 2009，DOI 10.1109/ICDE.2009.65。本稿衰减的是偏差（趋向 rest），不是趋向 0。
- 只存偏离背景的格：本仓热系统“无记录 = 所在气候区空气温度”（`thermal_record.ex:29`），以及 B3 活动热引用的 OpenVDB 活动 / 非活动体素做法。
- 游戏先例（仅作线索、二手来源）：Thaumcraft 6 的 vis 按区块存储，低于该处上限时缓慢回补，并与相邻区块趋平，用多了会在本地耗竭（[FTB Wiki · Vis (Thaumcraft 6)](https://ftb.fandom.com/wiki/Vis_(Thaumcraft_6))）。说明“背景 + 局部耗竭 + 回补”是玩家可理解的玩法，不作技术依据。

### D2：存储按宏格坐标的稀疏表，按 16³ 子块进页（不挂属性行）

- 属性行键 `Damage.key/1` 含材料与实例（`damage.ex:394`），挖、放就换一行。灵炁归空间格（§2.3），生命周期不同，按 AGENTS §2.2-2“生命周期不同不得强行共用抽象”，不挂属性行。
- 新状态 `state.anima = %{records: %{{x,y,z} => %{a_j, at_us}}, ledger: %{...}}`。
- 持久化照 `thermal.sources` 的做法：记录按 16³ 子块进页（新段号，实施时定），账进全局行；事务携带本笔改动格的增量（`cell => record | nil`），回放按键合并；检查点包含整份。
- 不需要 `:activity` 活动判定，因为没有逐拍模拟。
- 规模：一次〈聚〉最多写约 280 条记录。

**S1 实施定稿：**
- 记录在 `state.anima`（cell => `%{a_j, at_us}`），页段 `anima` 编码 11（逐格段，16³ 子块）；场账在 `state.anima_ledger`，进全局行（`@globals`）。
- 判脏走“事务自带的键”：事务键 `anima`（按格增量，nil = 删除）由 `Pages.remember/2` 登记，`Pages.txn_needs/1` 据此装页，在线提交与回放同一规则。
- 过期记录（已衰减到 ε 内）**保留到下次被取用触及时才删**，不做全局清扫：不经事务删记录会让“待兑现回补”丢失而账不闭合；与热系统“温度回到容差后记录保留”同一做法。值按吸附契约精确等于静息，所以保留不影响任何读数。记录数在快照里可见。
- 兼容：旧页库没有段 11 和 `anima_ledger`，即没有记录、空账，不升页格式。回滚到不认识段 11 的旧版本时，读到该段的行会显式失败（`Map.fetch!`），不静默丢弃。

### D3：时间线用 `MmoContracts.ServerTime.server_us`，停机区间计入回补（需用户确认，U2）

- `ServerTime` 是“VM 启动时墙钟锚点 + 单调时钟”，是 Scene 时间回复、施放记录 t0、投射物采样的同一条线；测试可注入 `{module, ref}` 时钟，不用 sleep。
- 跨重启它近似墙钟，所以停机期间灵炁照样回补。连续世界稿写明“停机区间是否追加演化时间另有产品决定才实现”，这里是第一个会这样做的系统，需用户拍板。
- 推荐计入：弛豫只会趋向静息、有界，不可能失控；不需要另存“世界模拟钟”；天气 / 世界钟也走墙钟语义。不计入的做法要持久化“上次存活时刻”并在启动时累加偏移，崩溃时这个时刻不精确。

### D4：〈聚〉做成新符号，复用现有前摇生命周期（不新建持续引导状态）

| 候选 | 做法 | 取舍 |
|---|---|---|
| **A. 一次性取用 + 前摇即“聚的过程”（采用）** | `energy.gather{energy_j}`；取入时长计入前摇；出手时一次结算 | **采用**：前摇、取消、驻留依赖、走火、广播、日志全部是现成的；Player 不需要知道程序内容 |
| B. 持续引导 | 开始 / 结束意图，World 每拍按功率入账 | 新协议消息、新生命周期（断线、死亡、移交、移动）和 World 侧每施法者定时器；首片没有必要 |

- 目录 v5 与程序表示：`energy.gather` 属于 `caster_action` 段、下标 `61`（`0x003D`，顺延冻结的 0..60 表序，不留空洞）、参数槽 `energy_j`（`dec`, `J`, `[1000, 500000]`）、无 `numeric_checks`。`Program.diagnose_ir/2` 原样按 `kind = 0, n_act = 1` 与 `section == :caster_action` 数据驱动解码，无需特判。
- 移动是否打断（U4，用户已定）：魔法 v2 切片 6 为一般法术前摇引入了 0.25 m 移动打断（`SceneServer.Movement.Player.interrupt_channel/1`）。为兑现 U4 且保持 Player 不解析程序，World 在 `begin_cast/7` 下发的前摇计划增加 `allow_move: basic_attack or gather?`，Player 仅按 `allow_move: false` 判定移动打断（受伤、驱散剂量与主动取消照样打断）；出手时按 `refresh_pending/3` 取最新手边点为球心。
- 地块权限（S1 实施定）：只按手边格判（与拟态成形同一做法），球内取用的格不逐格判权限——首片灵炁处处同一静息量，不属于任何地块。**S3 待定**：聚灵石放在他人地块上时，〈聚〉能否把它也取走（否则别人能抽干你的灵石阵）。
- 驻留：施法的现有读取闭包 `Closure.magic/2` 已装入施法者 30 m 射程内的全部区域，4 m 的球在其中，闭包不改。

### D5：取入时长复用 Cost 的“注能段”（原创决策）

- 〈聚〉的物理能量为 0（同〈取〉），本步时长段的第二分量取 T_in = energy_j / P_gather，P_gather 为目录新参数。`Magic.Cost.quote` 是报价、前摇、构型损耗的唯一实现，只在这里加这一项。
- 结果：前摇 = T_adj + T_in + release_lead_s；构型损耗按现行公式自然包含维持功率 b·T_in。也就是说，聚得越久，结构维持花得越多，不另设规则。
- 客户端施法进度条和姿态按广播的各步 `{调整 s, 注能 s}` 推算，所以**客户端不需要为取入段改代码**。
- 原创理由：现有符号里没有“从外取入”的时长项；新造一个分量会让 Cost、广播格式、客户端进度条同时改。风险是“注能段”在〈聚〉上的含义是“取入”，需要在 Cost 文档里写明。验证：手算 quote（§8.1）。

### D6：〈聚〉按各格当前量比例分摊（原创决策）

- 每格 A_i ← A_i · (1 − taken/ΣA)。与格的遍历顺序无关，结果确定；任何格都不会被取成负数；μ 相同时等价于球内灵压同比例下降。聚灵石在球内时，自然主要从它取（它的 A 大）。
- 不按“先近后远 / 先满后空”顺序取，因为那会让结果依赖分组与顺序（违反 AGENTS §2.2-9 自然数据流）。
- 浮点：taken 以整数 mJ 为准，各格写回用浮点 J；ΣA 的浮点误差在测试中按热账同量级容差（1e-4 J）核对。

### D7：〈取〉改目标、蓄能石退出魔法来源（S3，需用户确认，U5）

- 改为可对任意整宏格取用，取该格 A(now)；删除 `spell_subject` 的蓄能石判定（`casting.ex:418-422`）、石 `stored_j` 分账、取能损耗落石格成热（`:460-466`）。不保留“蓄能石也可取”的分支（§4.1.5）。
- 世界书已不禁止“普通能量 → 魔法”（`chapter4.typ:115`），所以这是设计选择：一个〈取〉只有一种目标语义，比两种目标并存简单。若以后要让电力 / 温差给法术供能，按世界书那条 Canon 另做“结构热耦合供能”，不借〈取〉。
- 推荐理由的另一半：S3 之后普通格 2 kJ、聚灵石格 1 MJ，〈取〉对着聚灵石才有意义。所以聚灵石的获取途径必须先定（U6）。

### 依据小结（AGENTS §2.2-8）

| 决策 | 依据类型 | 来源 |
|---|---|---|
| D1 闭式解精确性 | 经典专业著作 | Incropera §5.1 集总参数法 |
| D1 读时衰减 | 同行评审论文 | Cormode 等 ICDE 2009 Forward Decay |
| D1 / D2 稀疏偏差存储 | 本仓既有实现 | `thermal_record.ex:29`；B3 活动热（OpenVDB） |
| D1 不逐拍的理由 | 本仓已批准语义 | `continuous-world-decision.md` §1–2 |
| D2 不挂属性行 | 本仓设计纪律 | AGENTS §2.2-2；`damage.ex:394` |
| 整数 mJ 分账 | 已采用 | Fowler *PoEAA* Money（见施法分段记录） |
| 玩法先例 | 二手（仅线索） | Thaumcraft 6 vis（FTB Wiki） |
| D2 归空间格、D5 取入段、D6 比例分摊、§2.2 吸附 ε | **原创决策** | 理由、风险、验证见各条；检索范围为本仓热 / 电 / 魔法实现与上述文献，没有找到“材料可变、量归空间”的现成方案 |

---

## 4. 模块归属与自维护不变量

```mermaid
sequenceDiagram
  participant C as Voxim 客户端
  participant G as Gate
  participant P as Scene Player
  participant W as VoxelRegion.World
  participant F as VoxelRegion.AnimaField（纯函数）

  C->>G: 0x82 施法意图（程序 [energy.gather{energy_j}]，目录 SHA）
  G->>P: cast_spell
  P->>W: prepare：Program.parse → Cost.quote（取入段 = E / P_gather）
  W-->>P: cast_prepared(windup_s)
  Note over P: 前摇（现行法术语义，不因移动打断，U4）
  P->>W: 出手（actor：位置、相干度系数）
  W->>W: 现有施法闭包入口装入球内页
  W->>F: available(records, 球内格, now)
  F-->>W: ΣA
  W->>W: Cost.draw → taken / gained / loss；走火判定
  W->>F: take(按比例) → 记录增量 + 场账增量
  W->>W: 同一事务：caster_energy、anima 增量、两本账；写日志
  W-->>C: 0x83 施法者状态 + 施放记录广播
```

| 模块 | 职责 | 不做什么 |
|---|---|---|
| `VoxelRegion.AnimaField`（新，纯函数） | rest / 求值 / 吸附 / 到期时刻 / 比例取用 / 单格取用 / rest 移位；返回记录增量与账增量 | 不读 World、不写日志、不知道施法者 |
| `VoxelRegion.Magic.Cost` | 报价加取入段；`draw/4` 原样复用 | 不知道场 |
| `VoxelRegion.Magic.Program` / `Catalog` | 新形态、新动词、目录新参数在信任边界校验一次 | — |
| `VoxelRegion.World.Casting` | 〈聚〉效果裁决、结算、事务组装 | 不复制场公式 |
| `VoxelRegion.World`（Log / Pages / Observation） | 持久化、分页、快照读口 | — |
| `SceneServer.Movement.Player` | 不变 | 不解析程序 |

自查（系统正交纲领清单）：

1. **唯一真值**：A 只在 `state.anima.records`（加静息规则）里。客户端、日志派生、快照都是读物。
2. **时间性不变量自维护**：场值只依赖 (记录, now)，没有租约、定时器或活动集需要人维护。吸附契约让“何时删记录”不影响状态。
3. **与热正交**：不进热内核、不占热预算、不写热源。取用损耗是灵炁辐射（场账），施法自身损耗沿现有热账。热系统不知道灵炁存在。
4. **驻留**：取用读到的页由现有施法闭包入口（`World.Closure.needs({:spell_intent, …})`，`casting.ex:96`）声明并装入；缺页按现有施法驻留失败语义显式失败，不把缺页当静息。
5. **信任边界只校验一次**：目录参数（φ₀ > 0、τ > 0、ε ≥ 0、r > 0、P_gather > 0、槽范围）在 `Catalog.decode` 校验；程序在 `Program.validate` 校验；之后不复核。
6. **显式失败**：持久化失败沿事务现有路径返回错误并打日志，不扣能量、不改场。
7. **迁移期可见**：S1–S2 期间存在两个施法者能量来源（蓄能石〈取〉与〈聚〉），账键分开（`caster_drawn_j` / `caster_anima_j`）；退出条件 = S3 删除蓄能石分支。

---

## 5. 目录、协议与客户端改动面

| 切片 | 改动 | 协议 |
|---|---|---|
| S1 服务端 | 目录 v5 增可选顶层 `anima` 段（`background_j_per_m3`、`recovery_s`、`snap_j`、`gather_radius_m`、`gather_power_w`，全部为正），与符号 `energy.gather`（下标 61，`caster_action` 段，`energy_j` 槽 `[1 kJ, 500 kJ]`）一一对应；不含该符号的现行 P1 目录（`priv/magic/22c459f0…`）照常装入且 `anima: nil`。S1 期间不替换正式目录，新增 Test-only v5 夹具 `583ae029…` 验证；`Cost.quote_structure/3` 对 `energy.gather` 复用步 `inject_s` 记取入段（物理能量 0）；`Casting` 结算 + 场账改名整数 mJ + `Player` `allow_move` 豁免 | 无：0x82 程序为 IR v2，0x83 不变，Hello 46 不变 |
| S2 客户端 | 服务端在 `priv/magic/<new_sha256>.json` 发布含〈聚〉（选定可辨识姿态）与预设 `gather_50kj`「聚气 50 kJ」的新目录并删旧文件，客户端 `Scripts/sync_magic_catalog.py` 同步导入 `DA_MagicCatalogV5`。客户端代码 4 处改动：① `VoxelSpellProgramV2.cpp`：`TopKeys` 放行可选 `"anima"`，`SpellProgramUsesTargetV2` 改为仅 `energy.draw` 需准星目标（`energy.gather` 不需要）；② `VoxelSpellEditor.cpp`：`ToggleTarget` 支持在多个 `CasterAction`（〈取〉/〈聚〉）间切换并补显示名与字形；③ `VoxelMagicPresentation.cpp`：新增 `energy.gather` 聚灵吸入表现（可调研复用既有 B2 聚灵吸入 Niagara）；④ 跑 UE Automation 单测与真实双端短场景 | 目录 SHA 双端锁定（`stale_magic_catalog`），无线格式变化 |
| S3 | 材料 91 聚灵石（`voxim_materials.json`，其 `blocking_hash` 进会话身份，客户端必须同版本；客户端 `VoxelMaterialPalette.h` Count 与碰撞表生成；`DA_VoxelProperties` 新轴 `anima_capacity` 在 `damage.ex` 校验）；`npc_server/README.md:141`“先有取能程序”的说法同步改；〈取〉改目标；rest 移位接线；取能流改找灵炁格；如要显示聚灵石储量则增 0x7E 后缀并升 Hello；迁移依赖蓄能石的 smoke（`magic_range.py`、`magic_semblance.py`、`magic_windup.py`、`semblance_side.py`、`body_revive.py`、`smoke_checks.py`、`thermo_short/expect.py`） | 视储量显示而定 |

注意：法杖光弹的开户充能推导绑定在目录 `71ca543b` 的报价上（`casting.ex:17-22`）。新目录只加符号和参数，不改光弹相关的符号、姿态与成本参数，所以光弹报价不变；推导注释和 `MagicStaffBoltTest` 要改成指向新目录并复核同值。

NPC：NPC 不开户、法术带由作者给出（`casting.ex:61`、`npc_server/README.md:141`）。〈聚〉对 NPC 没有专门分支，作者给了就能用。现有 NPC 测试只用 `act.heat`，不受影响。

---

## 6. 可观测面（先于实现定义，AGENTS §3.2）

- **快照读口**（S1 已实现）：`World.simulation_snapshot` 增加 `anima_accounting`（`Observation.anima_accounting/2`）：求值时刻 `evaluated_at_us`、静息量 `rest_j`、场账 `ledger`（`field_taken_mj` / `field_loss_radiated_mj` / `field_background_j`）、驻留记录数 `record_count`、偏离总量 `deviation_j`、待兑现回补 `pending_j`，以及盒内每格 `{a_now_j, a0_j, at_us, expires_at_us}`。`thermal_accounting` 增 `caster_anima_j`。目录没有灵炁场参数时为 nil。两项求和只覆盖驻留记录。
- **结构化日志**（S1 已实现）：
  - `voxel_anima_take seq= cid= kind=gather center= cells= available_mj= requested_mj= taken_mj= gained_mj= radiated_mj= records_written=`（〈聚〉成功时）
  - 现有 `voxel_spell` 行在〈聚〉时增 `anima_taken_mj=`（走火为 0）
  - 页装入沿用既有页日志，不另加灵炁日志。
- **报价回复**：〈聚〉的 `quote_windup_s` 已含取入段；`quote_j` 是成本，不是可得量（可得量不上线，见非目标）。
- **三入口**（AGENTS §3.6）：真实用户入口 = 技能栏预设 + Y/M 施放；自动化 = §8 测试；CLI / 日志 = 上两条。

---

## 7. 数值草案与推出的手感

现行目录：容量 5 MJ、η = 0.9、b0 = 1000 W、release_lead_s = 0.3 s、光弹 9 941.697 J。〈聚〉符号权重按 1 估，b = b0 = 1000 W；L_adj 由新符号姿态决定，量级约 1 kJ（参照〈取〉）。

| 量 | 取值 | 推出的手感 |
|---|---|---|
| φ₀ | 2 000 J/m³ | 半径 4 m 球约 268 格 ≈ 536 kJ ≈ 54 发光弹，和开户充能一个量级 |
| τ | 600 s | 抽空后 10 分钟回 63%，约 23 分钟回 90%；同一处持续可取上限约 0.9 kW（全空时的回补功率） |
| r | 4 m | 走开约 8 m 就是一片新的球 |
| 〈聚〉槽 `energy_j` | [1 kJ, 500 kJ] | 预设 50 kJ |
| P_gather | 草案 5 kW / **建议 20 kW** | 见下表 |

〈聚〉50 kJ（gained = 45 kJ）：

| P_gather | 取入段 | 前摇 ≈ | 维持损耗 b·(T_in + 0.3) | 净得 ≈ |
|---|---|---|---|---|
| 5 kW | 10 s | 10.4 s | 10.3 kJ | 34.7 kJ − L_adj（约 3.4 发光弹） |
| 20 kW | 2.5 s | 2.9 s | 2.8 kJ | 42.2 kJ − L_adj（约 4.2 发光弹） |

草案的 5 kW 没算到维持功率：b0 = 1000 W 会吃掉取入功率的 20%，读 10 秒条只换 3 发多光弹。建议 20 kW（U3）。

自然功率与外物（§1.3 原则 2、3）的量级对照：

| 来源 | 瞬时 | 持续（全空时的回补功率） | 储量 |
|---|---|---|---|
| 〈聚〉，自然 | P_gather（建议 20 kW） | 同一处约 0.9 kW（536 kJ / 600 s）；换地方可避开 | 球内约 536 kJ |
| 〈取〉一块聚灵石（S3） | 1 MJ 一次取走，前摇约 0.43 s（现行〈取〉1 MJ 报价，Magic.md §10 记录） | 约 1.7 kW（1 MJ / 600 s） | 1 MJ |
| 8 块聚灵石阵（S3） | 同上，每次 ≤ `draw_max_j` 2 MJ | 约 13 kW | 8 MJ；抽空后 600·ln(8/3) ≈ 588 s（约 9.8 分钟）回补出 5 MJ |

订正：Magic.md §4.1.4 草案写 8 块阵“抽空后约 6 分钟回补出 5 MJ”，按 τ = 600 s 的指数回补应为约 9.8 分钟。所有数值是游戏取值，首片实测后再调（Magic.md §12）。

---

## 8. 最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

### 8.1 算法与协议测试（2.1，纯函数，不启 World / DB）

| 归属 | 证明的契约 | 期望来源与必含反例 |
|---|---|---|
| `voxel_region`: `anima_field_test.exs` | 闭式求值、吸附、Δt 下限、到期时刻、球内格、比例取用、写回兑现与吸附残差、读数 | 手算：rest 2000、A₀ 0、Δt = τ → 2000·(1 − e⁻¹) = 1264.241 J；偏差 1 J → 等于 rest；t < t₀ → A₀；两格 1000 / 3000 取 2000 → 500 / 1500；取用量受可取总量与容量限制；Σ写回 + taken = 原 Σ（1e-4 J） |
| `voxel_region`: `magic_gather_test.exs`（新） | 目录 `anima` 段装入与拒绝、旧目录无参数；〈聚〉程序形态；报价：取入段 = E/P、损耗含 b·T_in | 手算 50 kJ / 20 kW = 2.5 s、b·T = 2500 J；反例：`energy.gather` 配 `at_target`、缺槽、越界槽 → `:invalid_program`；目录缺 `anima` 段或参数非正 → 解码失败 |

### 8.2 真实模块集成测试（2.2）

`voxel_region`: `anima_world_test.exs`。真实 World + 手写目录夹具 + 注入 `ServerTime` 时钟（不 sleep）；按既有隔离方式使用独立 DB / overlay。

S1 实际覆盖（5 项）：

1. 经正常施法入口施〈聚〉50 kJ：余额、扣款、报价、球内 256 条记录的值与地标、场账、`caster_anima_j`、废热逐项手算；本笔改动的页单元全部进脏集（`PageInvariant`，不经 `Pages` 的索引独立分组）；两条闭合式成立。
2. 原地抽空：500 kJ 取满后再取只剩 12 kJ；15 m 外另一施法者照样取满（同一施法者连施也覆盖了“后结算者看到前一笔取用后的值”）。
3. 回补：推进注入时钟 τ 后每格值、偏离、待兑现与手算一致；再聚时兑现背景流入。
4. 冷重启：日志回放、`World.compact` 检查点后重启，记录与场账逐字段相同；重启后推进时钟照常回补。
5. 场空走火：可取 0、余额 0 → `:misfire_energy`，扣 0，场与场账不变；报价不改场。

未在 S1 覆盖：页退休后从 PG 页库重装（需要 PG 页库环境；段编码、抽取、装入照 `sources` 同一路径实现，判脏由第 1 项证明）；前摇中取消（沿用既有取消语义，〈聚〉没有改它）。

### 8.3 真实客户端短场景（2.3，≤ 10 分钟，S2）

- 前提：新环境；新账户只有开户充能。
- A 原地连施两次〈聚〉：第二次得到的少于第一次（按本轮事务核对），走开 8 m 再施恢复满额；B 同场看到 A 的施放记录与〈聚〉表现。
- 打空余额后靠〈聚〉补回并成功施放光弹（真实准星与 Y/M 入口）。
- 长时回补（τ = 600 s）不在真实客户端空等，由 8.2 的注入时钟证明。

---

## 9. 用户已拍板决议（U1–U7 / A1–A4）

| # | 问题 | 决议 | 状态 |
|---|---|---|---|
| U1 | 世界书口径 | (a) 作为填世界书 Unknown 的游戏侧机制实现，不回写正典 | 已定（2026-11-26） |
| U2 | 停机期间灵炁是否回补 | (a) 计入，时间线用 `MmoContracts.ServerTime` | 已定（2026-11-26） |
| U3 | 聚气功率 P_gather 与场参数 | `P_gather = 20 kW`；`φ₀ = 2000 J/m³`、`τ = 600 s`、`ε = 1 J`、`r = 4 m` | 已定（2026-11-26） |
| U4 | 〈聚〉前摇中移动是否打断 | (a) 不打断，球心取出手那一刻的手边点 | 已定（2026-11-26） |
| A1（原 U5） | 〈取〉来源与效率 | 环境灵炁〈聚〉、聚灵石 91〈取〉、蓄能石 42〈取〉三者并存；蓄能石效率更高 `caster.draw_efficiency = 0.95`，灵炁来源 `anima.draw_efficiency = 0.9` | 已定（2026-11-28） |
| A2（原 U6） | 聚灵石 91 与获取途径 | 本次统一切片上线材料 91 `anima_stone`（聚灵石，`μ = 500`，静息 1 MJ/格，`anima_rest_shift_j` 记账防挖放套利），暂只作者放置（不改双端 worldgen） | 已定（2026-11-28） |
| A3 | 他人地块上的聚灵石归属 | 〈聚〉仍验手边与脚下权限；4 m 球内自动跳过他人受保护区域的格，不偷抽他人聚灵石阵也不因球边擦到保护区报错 | 已定（2026-11-28） |
| A4 | 客户端灵炁储量显示 | 扩展 `0x7E`（flags 位 4 = `16`，24 B 后缀 `a0_j:f64, at_us:u64, rest_j:f64`）并升 Hello 47，瞄准方块实时闭式推演回补显示 | 已定（2026-11-28） |
| U7 | 聚气身体代价 | 首片不做 | 已定（2026-11-26） |

---

## 10. 风险与残余

- **世界书再变**：若日后 WB Proposal 给出不同的分布或恢复规律，模型参数化在目录里，记录格式 `{A₀, t₀}` 不变；换的是 `AnimaField` 的求值与目录。
- **记录规模**：最坏情况是大量玩家持续在不同位置聚气。S1 用快照的全局记录数实测；页内清理在写入、页持久化和装页时做。
- **Magic.md 漂移**：§4.1 依据表（`Magic.md:254-264`）、`:290`、`:247-250`、`:1200` 与世界书现状冲突。批准后要同步改写 Magic.md（Voxim 仓），本稿不改。
- **S1–S2 双来源**：迁移窗口见 §4 第 7 条。“高功率靠外物”在 S3 之前仍由蓄能石承担，S3 起才完全属于魔法自身。
- **可再生做功来源（已接受，用户 2026-11-26）**：〈聚〉→ 放热 → 热电 → 电可以长期取能。上限由 P_gather、本地回补以及外物的储量与回补决定，数值按“自然功率有限、外物高功率”调。暂停中的世界书 Proposal 担心“不默认无限免费能源”（`glyph-anima-coupling-v10.md:153`）；作为游戏侧机制可以这样做，将来若要正典化，须在 Proposal 中正面回应。

---

## 11. 进度日志

- **2026-11-26**：用户决定重启 §4.1。完成世界书现状核对（三条 Canon 已改 Unknown，温差供能入典）、热内核复用评估、魔法 / 材料 / 协议改动面调研；落本决策稿（未动代码），待 §9 拍板。
- **2026-11-26**：用户定两条原则：魔法是守恒口径的例外，灵炁背景为开放边界，守恒按账目闭合判定；灵炁是可再生能源，自然功率有限，高功率靠外物（聚灵石、聚灵法阵）。写入 §1.3、§2.5、§7、§10；订正草案 8 块阵回补时间（约 9.8 分钟，不是 6 分钟）。§9 U1–U7 仍待定。
- **2026-11-26**：用户定 U1–U4 按推荐：(U1) 作为填世界书 Unknown 的游戏侧机制实现，不回写正典；(U2) 停机期间照常回补（`ServerTime`）；(U3) P_gather = 20 kW，φ₀、τ、r 按草案；(U4) 〈聚〉前摇中移动不打断，球心取出手位置。开始 S1。U5–U7 留待 S3。
- **2026-11-26 S1 服务端已实现、已跑模块测试；未接客户端，未实跑，未验收。**
  - 实现：`AnimaField`；目录 `anima` 段与 `energy.gather`；Cost 取入段；Casting 结算；World 状态、日志回放、检查点、事务元数据白名单、粗层重建核对；页段 11 与全局行；`anima_accounting` 快照；`voxel_anima_take` 日志。
  - 测试：WSL Linux，OTP 29.1.2 / Elixir 1.20.5，独立构建缓存。新增 `anima_field_test`（7）、`magic_gather_test`（5）、`anima_world_test`（6），全部通过。
  - 回归：魔法相关 World / 纯值测试、`energy_material_test`、`damage_world_test`、`overlay_log_fresh_vm_test` 共 181 项，首轮只有 `damage_world_test.exs:570` 观察契约键清单缺新字段 `anima_accounting` 一项失败。按该测试既有约定（未启用子系统键在、值为 nil）登记新字段并断言为 nil 后，重跑 106 项全部通过。
  - 未运行：依赖 PostgreSQL 的测试（本机 WSL 的 Docker 未运行），包括 `overlay_log_prefix_test`、`coarse_rebuild_test` 与 PG 页库退休 / 重装路径。测试是在实现之后写的，没有留下“改前红”的运行记录。
  - 下一步 S2：UE 魔法目录资产加〈聚〉与 `anima` 段并发布，服务端部署同一份目录，加预设、编辑器符号与表现，跑真实双端短场景。
- **2026-11-28 迁入魔法 v2**（用户定：本专题移到 magic v2，master 不留这些改动）：
  - master 工作树的全部 S1 改动收进 stash `anima-field S1 (master 62d9a5a5, 2026-11-26)`（保留作完整 v4 版实现的备份），master 恢复为 `62d9a5a5` 干净状态。
  - 新分支 `magic-v2-anima`（worktree `D:\hemifuture\ex_mmo_cluster-magic-v2-anima`，基于 `magic-v2-p1` `a2290e2c`）。魔法 v2 已把目录改为 v5（u16 符号下标、二进制程序、能量参数整数 mJ）、删除 v4 目录，并重写了 Cost / Program / Casting。上面 S1 的〈聚〉接入是按 v4 写的，不能原样带过去。
  - **保留**（与目录版本无关）：`VoxelRegion.AnimaField` 与 `anima_field_test`；World 状态 `anima` / `anima_ledger`；日志回放、检查点、事务元数据白名单、粗层重建核对；页段 11 与全局行；`anima_accounting` 快照读口（参数未接入时为 nil）；`PageInvariant` 灵炁分组；观察契约键清单。
  - **未带过来、待移植**：目录 `anima` 段与 `energy.gather` 符号（要写成 v5 目录 schema 与 `priv/magic/<sha256>.json` 作者源）、Program 形态、Cost 取入段、Casting 结算与 `caster_anima_j`、`voxel_anima_take` 日志、`magic_gather_test`、`anima_world_test` 与 v4 手写目录夹具 `4c623b7c…`。v4 版实现可从上述 stash 取回作参照。
  - 命名提醒：v2 结构账已有 `anima_radiated_mj`（拟态结构维持损耗的灵炁辐射，整数 mJ，在 `structures` 账里）；场账的 `anima_radiated_j`（取用损耗回到背景）在另一张表 `anima_ledger`，两者不是同一笔账。移植时考虑统一为整数 mJ 并改名区分。
- **2026-11-28 S1 按目录 v5 完整移植完成（已实现、已跑模块/世界/PG 回归；未接客户端，未实跑，未推送，未并入 `magic-v2-p1`）**：
  - **并入决策**：`magic-v2-p1`（`a2290e2c`）已是 P1 收口送审基线且 CI 固定客户端 `9b41cfc6`，现阶段**不并入**；等 S1 + S2（客户端同步发布正式目录 v5 与双端短场景验收）全部闭环后，将 `magic-v2-anima` 变基到目标分支并 `--ff-only` 并入（若 P1 尚未合入 `master` 则并入 `magic-v2-p1` 同步发布；若 P1 已先合入 `master` 则直接变基到 `master`）。
  - **S1a（目录 v5 + Cost）**：`Catalog` 增可选顶层 `anima` 段（与 `energy.gather` 一一对应，5 项正浮点校验，现行 `priv/magic/22c459f0…` 不改且 `anima: nil`）；`Cost.quote_structure/3` 对 `energy.gather` 复用步 `inject_s` 记入 `T_in = energy_mj / 1000 / gather_power_w` 与维持损耗 `b·T_in`（`physical_mj = 0`）；`Program.diagnose_ir/2` 原样数据驱动解码下标 `61`（`0x003D`）。Test-only 夹具 `apps/voxel_region/test/fixtures/magic/583ae0294b375bda33950f517be91b2f3a0f6509220bc5a7d1681aa88105f850.json`。
  - **S1b（Casting + 场账 mJ 改名 + Player U4 移动豁免）**：
    - `World.Casting` 接入 `energy.gather` 的 `spell_effect`、`spell_subject`、`cast_funding`、`settle_gather`、`commit_settlement` 与 `settle_interrupted`（走火走 v2 分阶段失败 `:interrupted_energy`，`fail_step = 1`，`anima_taken_mj=0`，场不变；成功写 `voxel_anima_take` 与 `voxel_spell ... anima_taken_mj=`）。
    - 场账 `state.anima_ledger` 统一改名：`field_taken_mj`（整数 mJ）、`field_loss_radiated_mj`（整数 mJ，与结构账 `anima_radiated_mj` 彻底区分）、`field_background_j`（连续浮点 J）；`Observation.thermal_accounting/2` 登记 `:caster_anima_j`。
    - 兑现 U4：魔法 v2 切片 6 为一般法术加了 0.25 m 移动打断，因此 `Casting.begin_cast/7` 前摇计划新增 `allow_move: basic_attack or gather?`，`SceneServer.Movement.Player` 改按 `allow_move: false` 判移动打断（仍不解析程序），出手时由 `refresh_pending/3` 取最新手边点为球心。
  - **验证（WSL Linux，OTP 29.1.2 / Elixir 1.20.5，独立工作区 `/home/dyz/magic-v2-anima-20261128`，独立测试库 `mmo_magic_v2_anima_20261128` @ PG 55501）**：
    - 改前红：`magic_gather_test.exs` `0/6`、`anima_world_test.exs` `1/8`、`cast_action_test.exs` `13/15`。
    - 改后绿：`voxel_region` 15 个测试文件（`anima_field`、`magic_gather`、`anima_world`、`magic_ir`、`magic_cost`、`magic_quote_samples`、`magic_world`、`magic_windup_world`、`magic_staff_bolt`、`magic_structure_world`、`magic_admission_world`、`damage_world`、`overlay_log_fresh_vm`、`overlay_log_prefix`、`coarse_rebuild`）共 **219 passed**（日志 `/home/dyz/magic-v2-anima-20261128/logs/s1-verify-052302.log`）；`scene_server`（`cast_action_test`、`cast_wait_lifecycle_test`）**24 passed**（日志 `scene_server-052058.log`）；新增与已合格文件 `mix format --check-formatted` 通过。
  - **下一步 S2**：在 `Voxim` 从 `magic-v2-online`（`9b41cfc6`）开同源分支 `magic-v2-anima`，选定〈聚〉正式姿态并发布唯一作者源 `priv/magic/<new_sha256>.json`，同步客户端 4 处代码（`VoxelSpellProgramV2.cpp`、`VoxelSpellEditor.cpp`、`VoxelMagicPresentation.cpp`、`DA_MagicCatalogV5`）与 UE Automation 单测，最后跑真实双端短场景验收。
- **2026-11-28 概念统一并入 `magic-v2-p1` + 服务端一次性收口（U-1a–U-1d 已实现并过 527 项服务端验证；未接客户端、未实跑、未推送）**：
  - **用户拍板概念统一（取消 S2/S3 拆分返工，单线合并推进）**：
    - 分支：`magic-v2-anima`（`8dc49c97`）已 `git merge --ff-only` 并入 `magic-v2-p1`，后续全专题统一在 `magic-v2-p1` + `Voxim/magic-v2-online` 单线完成。
    - **A1（原 U5）**：环境灵炁〈聚〉、聚灵石〈取〉、蓄能石〈取〉**三者并存**；蓄能石效率更高 `caster.draw_efficiency = 0.95`，灵炁（〈聚〉与灵炁格〈取〉）`anima.draw_efficiency = 0.9`。
    - **A2（原 U6）**：本次同期上线材料 91 聚灵石 `anima_stone`（`μ = 500`，单格静息 1 MJ，`anima_capacity` 轴与 `anima_rest_shift_j` 静息移位记账，挖放不白嫖），暂只作者放置（不改双端 worldgen）。新 `blocking_hash = e71305c283b9ae223b5c12a62af611e7c43735053f9502cb198ee7e34699b3fa`。
    - **A3（保护区归属）**：〈聚〉仍校验手边与脚下格权限，4 m 球内自动跳过他人保护区的格（只从公共格与本人有权格取能，不偷抽他人聚灵石阵）。
    - **A4（HUD 储量显示）**：扩展 `0x7E`（flags 位 4 = `16`，24 B 后缀 `a0_j:f64, at_us:u64, rest_j:f64`，供客户端按闭式解实时推演回补）并升 **Hello 47**；World 在 `Canonical.property_state/3` 附带灵炁三元组，在 `Observation.property_snapshot/3`、`property_transaction/3` 与 `WindowSnapshot.freeze/2` 覆盖偏离静息的聚灵石与受影响实体格（过滤球内空气格防刷屏）。
  - **正式目录 v5 唯一作者源发布**：`apps/voxel_region/priv/magic/0387b4aa1d25436f6bd76e1c4080f8e09b8afac83303bf2aba8b0aae03c105a3.json`（删除旧 `22c459f0…`）。下标 `61` `energy.gather` 姿态 `[155, -90, -95, -45, -90, 135]`（`glyph_atlas.py` 验证：A 层同族左臂，像素距 10.63 px、镜像 10.20 px、关节距 3.34 rad）；新增预设 `gather_50kj`（`020001003d21f4`，报价 `3 862 789 mJ`、前摇 `3.331395 s`）；原有 9 预设与法杖光弹报价逐位不变；同步重生成 `ir-v2-samples.json`、`quote-v2-samples.json`、`structure-v2-samples.json`、`wire-v2-samples.json`。
  - **服务端验证（WSL Linux，OTP 29.1.2 / Elixir 1.20.5，`/home/dyz/magic-v2-20261126/mt.sh`）**：
    - `mmo_contracts` 全量 **222 passed**（含新增 `anima_wire_test.exs` 与 92 项材料测试）；
    - `voxel_region` 16 个魔法/灵炁/属性测试文件 **261 passed**（含 `anima_world_test` 16 项、`magic_gather_test`、`magic_quote_samples_test` 0 漂移）；
    - `scene_server` **24 passed**（`cast_action_test`、`cast_wait_lifecycle_test`）+ `voxim_scene_test:1106` **2 passed**；
    - `gate_server` **14 passed**（`voxim_spell_dispatch_test`、`voxim_production_dispatch_test`）；
    - `npc_server` **6 passed**（`npc_cast_world_test`）。
  - **下一步 U-2（客户端 `Voxim/magic-v2-online`）**：① Hello 47 + `0x7E` 灵炁后缀解码 + HUD 实时闭式储量显示；② 材料 91 聚灵石 C++ 枚举/碰撞表/属性轴/资产；③ 目录 v5 解码（`TopKeys` 放行 `anima`、`SpellProgramUsesTargetV2` 豁免 `energy.gather`）+ `sync_magic_catalog.py` 导入 `DA_MagicCatalogV5`；④ 编辑器多 `CasterAction` 切换、中文标签与表现层 `energy.gather` / `energy.draw`；⑤ UE 编译、Automation 单测与真实双端短场景验收。
- **2026-11-28 客户端 U-2 一次性收口完成（已实现、已编译、已跑 UE Automation 211/211 与离线玩法单测 194/194；未实跑双端短场景、未推送）**：
  - 服务端提交：`magic-v2-p1 @ 6936ab56`（本地，未推送）。
  - 客户端提交：`Voxim/magic-v2-online @ ab90b67a`（本地，未推送）：
    - **协议与线格式**：`FMmoHello::ProtocolVersion` 46 → 47，`Docs/M1/fixtures/movement-wire-v47`（80 文件）；`VoxelDamageState.h` / `VoxelGateCodec.cpp` 补 `FVoxelAnimaState` 与 `0x7E` flags 位 4（24 B 灵炁后缀），新增 `VoxelAnimaWireTests.cpp`（`Voxim.Net.AnimaWire`）与服务端 `anima_wire_test.exs` 两组冻结黄金样本逐字节对拍。
    - **材质 91 聚灵石与资产**：`VoxelMaterialPalette.h`（`AnimaStone = 91`、`Count = 92`）、`VoxelMaterialCollision.generated.h`（`blocking_hash = e71305c2…`）、`VoxelPropertyCatalog.{h,cpp}` 与 `VoxelPropertyCatalogAsset.{h,cpp}`（`anima_capacity` 校验要求 JSON 有限正数 `EJson::Number`）；离线无头 UE Python 同步 `T_VoxelSurfaceArray` / `T_VoxelDetailArray`（276 层）、`DA_VoxelMaterialSounds`（89 行）、`DA_MaterialCoverageV1`（`79b3c5d7…`，92 材料，91 聚灵石 `anima_capacity = 500`）、`DA_InventoryCatalog`（器件页补 91）。
    - **目录 v5、编辑器、表现与 HUD**：`VoxelSpellProgramV2.{h,cpp}` 解析可选 `anima` 段并按服务端同契约交叉校验 `energy.gather`，`SpellProgramUsesTargetV2` 对 `energy.gather` 返回 `false`；`Scripts/sync_magic_catalog.py` 同步正式目录 `0387b4aa…` 到 `DA_MagicCatalogV5`（15 符号 / 10 预设）并删旧 `22c459f0…`；`SpellServerCommitV2` 钉到 `6936ab56`；`VoxelSpellEditor.cpp` 支持多 `CasterAction` 循环切换（`结构 → 取能 → 聚气 → 结构`）；`VoxelMagicPresentation.cpp` 与 `DA_PresentationCatalog` 接入 `energy.gather`（向心灵气丝 `NS_CastGlyphConverge`）并放宽 `energy.draw` 粒子流支持灵炁格；`VoxelPlayerReadout.{h,cpp}` / `VoxelDamageInteraction.cpp` / `VoximHudWidget.cpp` 接入闭式解实时 HUD 灵炁读数、`聚灵` 特性与结构化事件 `anima.hud`；`L_GameplayDemo` / `L_Qinglan` 同步标签与 `ProductionMaterials`。
  - **验证证据**：
    - `VoximEditor` 编译通过（`Result: Succeeded`）；
    - 定向 UE Automation（`tag=anima_u2_r2`，日志 `Saved/Logs/Automation_20261128_072120anima_u2_r2_b0.log`）：`selected=211 completed=211 failed=0 missing=0 unexpected=0 rc=0`（首轮 `anima_u2` `207/209` 抓出 `VoxelPropertyCatalog.cpp` 字符串 `"500"` 隐式转数字与 `VoxelInventoryTests` 器件页期望 2 处真实问题，修复后全绿）；
    - 离线玩法判定器单测（`Docs/Gameplay` 6 模块：`test_smoke_checks` / `test_projectile_combat` / `test_interaction_aim_acceptance` / `test_magic_slice8_plan` / `test_magic_slice8_hot` / `test_magic_range_log`）：**194/194 通过**。
  - **待收口**：真实双客户端短场景联调验收（WSL 原生 `voxim_server` release 基于 `6936ab56` + 属性目录 `79b3c5d7…` + 两个真实 UE 客户端），需独占桌面焦点约 5 分钟。
- **2026-11-28 真实双客户端短场景联调验收完成（6/6 离线复判通过；未推送、未合入主分支）**：
  - **部署与基线**：WSL 原生 prod release `/home/dyz/magic-anima-20261128/rel`（`magic-v2-p1 @ 6936ab56`，Hello 47，`profile_id = 85e41dae…`）、新库 `magic_anima_20261128_181246`、目录 `0387b4aa…` + 属性 `79b3c5d7…`；客户端 `Voxim/magic-v2-online`（`VoximEditor` 211/211 Automation）。
  - **驱动与反例**：新增 `Docs/Gameplay/magic_anima.py` 与 `test_magic_anima.py`（21/21 含 6 项最小反例）；只读世界干跑规划通过（`stand1=[67,418,-518]`、`stand2=[67,417,-508]`、聚灵石 `stone=[67,423,-522]` 严格过 `aim_check` 0 拒绝）。
  - **实跑记录（`Saved/Tests/magic-anima-20261128/live/magic_anima-20261128-181246`）**：
    - 原始 `acceptance.json`（保留原样）：5/6 通过，`clean` 因编辑器经 `TargetButton` 途经 `energy.draw` 时产生 1 条只读报价 `spell.editor_quote rejected=":no_target"` 被 `no_client_faults` 拦截（正式施法 0 次拒绝）。修正判定器仅放行与 `spell.editor_quote` 同序号对应的 `:no_target`（并补正式施法 `:no_target` 反例单测）后，离线复判 `recheck-20261128-editor-quote.json` **6/6 全绿**：
      1. `clean`：Hello 47，目录 `0387b4aa…`，32 条 IR v2 意图，前台锁 `pid=312780` 全程未丢，`udp_delta = -3`（92→89）；
      2. `u4_move_gather`：`gather_50kj` 前摇内移动 `2.326 m` 未打断，取 `50 000 000 mJ` / 得 `45 000 000 mJ`，余额 `4 544.034 → 45 681.245 J`，B 同场见 `cast.display`；
      3. `empty_gather_bolt`：`guarded_fireball`（`472 069.4 J`）+ 2 发光弹打空至 `4 544.034 J` → 第 3 发触发 `spell.energy_short` → `gather_50kj` 补回 → 再发 1 发光弹成功；
      4. `in_place_deplete_and_relocate`：编辑器 `TargetButton`×2 写出 `聚气500k`（`020001003d31f4`），原地连施 `493.82 kJ → 27.18 kJ` 显著递减，移位 `10.049 m` 恢复满额 `500.00 kJ`，B 见全部 3 次；
      5. `anima_stone_hud_and_draw`：作者放置聚灵石 91（`seq=1`，不回填能量），瞄准 HUD 实时闭式读出 `聚灵石：灵炁 335 kJ / 1.00 MJ (33%)｜回补中`，`draw_1mj` 按 0.9 效率取 `334 700 251 mJ` / 得 `301 230 226 mJ` / 辐射 `33 470 025 mJ`，抽后 HUD 更新为 `聚灵石：灵炁 23.9 kJ / 1.00 MJ (2%)｜回补中`；
      6. `anima_ledger_closure`：45 拍快照、5 笔 `voxel_anima_take`，`split_gap_mj = 0`、`anima_rest_shift_j = -998 000.0`、`deviation_gap_j = 1.63e-9 J`。
    - 显式 `not_covered`：长时回补 `τ = 600 s`、蓄能石 42 充电与 `0.95` 对比、多人保护区跨边界抽能（均已由服务端 `anima_world_test` / `magic_cost_test` 覆盖）。截图位于 `session/shots/`（画面视觉由用户按需目视确认）。
