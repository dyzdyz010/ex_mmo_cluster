# 魔法 v3（P2+）：物理结构槽、统一端口接口与速率耦合实施决策稿

> **状态**：实施规划与决策稿（2026-11-28 立项；`V3-Q1`–`V3-Q6` 与下标顺延 `0x003e`–`0x0040` 已由用户拍板；**尚未开工写代码**，待确认 §6.2 速率耦合首片数值表后按切片顺序切分支推进）。
> **代码基线**：`ex_mmo_cluster` `master` @ `3e37f15e`（Hello 47，目录 v5 `0387b4aa…json`，15 符号 / 10 预设）；`Voxim` `main` @ `fdc0f510`。
> **上游依据**：
> - 接口设计（已拍板）：[`TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md`](../../../../TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md)
> - 速率耦合正典：[`TheWorldBook/docs/worldbuilding/decisions/2026-11-26-magic-real-object-modulation-v3.md`](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-11-26-magic-real-object-modulation-v3.md)（`WB-PROP-real-object-modulation-v3`）
> - P1 冻结基线与目录 v5：[`2026-11-19-catalog-v5-schema.md`](2026-11-19-catalog-v5-schema.md)、[`2026-11-26-p1-closure-slices4-8.md`](2026-11-26-p1-closure-slices4-8.md)、[`2026-11-26-anima-field-design.md`](2026-11-26-anima-field-design.md)
> - 工程与测试红线：[`AGENTS.md`](../../../AGENTS.md)、[`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)、[`../Voxim/Docs/UI/Units-and-Dimensions.md`](../../../../Voxim/Docs/UI/Units-and-Dimensions.md)（编辑器前端须将 `rate_k_bp` / `dK` / `cs` / `bp` / `J` / `W` 映射为玩家层标准单位 `×` / `°C` / `s` / `%` / `kJ` / `kW`）

---

## 1. 目标、范围与架构边界

### 1.1 本期目标（魔法 v3 / P2 首期）

把 v2 P1 的 7 段 IR v2 运行时升级为**数据驱动的统一端口架构（Signal / Knob）**，开放第一批正典速率耦合（`thermal_transport` + `combustion_chem`）与 P2 首批端口/规则原语，并在客户端编辑器提供 6 物理槽视图与纯前端可打包“组（Macro）”，**全链路保持 IR v2（`version = 0x02`）帧结构与 P1 15 符号 / 10 预设逐字节兼容**。

### 1.2 明确不做（不抢跑未建成的物理系统）

- 不改 IR v2 帧头、7 段顺序与量化类表；不复用已冻结或 `retired` 的任何下标。
- 不开放依赖 P3（远程 InfoWave 〈传〉〈指〉〈备〉）、P4（动量接触 〈层〉〈铰〉、`mech_dissipation`）、P5（直流电路 〈导〉、升变 〈升〉）的符号与端口。
- 不开放 `phase_nucleation`（待相变成核态）与 `bio_metabolism`（待身体 L1 伤病作用律明确）；不暴露 `thermal.port_temp`（`V3-Q3` 已否）。
- 客户端“组（Macro）”绝不进线协议、不进目录、不进服务端运行时（上线前彻底展平为标准 IR v2）。

### 1.3 所有权与数据流（系统正交）

```mermaid
flowchart LR
  subgraph Client["Voxim 客户端（编辑与展示）"]
    G["本地组库 Saved/SpellGroups/*.json<br/>（纯前端宏，≤3层嵌套）"] -->|施放/报价前递归展平| E["SpellEditor v3<br/>6物理槽 + Signal/Knob 下拉"]
    E -->|标准 IR v2 0x82| NET["QUIC Hello 47+"]
  end
  subgraph Server["ex_mmo_cluster 服务端权威"]
    CAT["Catalog v6 JSON<br/>唯一作者源 priv/magic/"] -->|一次校验| DEC["Program.decode_ir<br/>+ Signature.check"]
    NET --> DEC
    DEC --> COST["Magic.Cost<br/>端口查表计价 + entries_spoof/charge"]
    DEC --> STR["Magic.Structure<br/>纯值步进 + Signal/Knob 调度"]
    STR -->|速率耦合场 + 热端口 + 释放| W["VoxelRegion.World / Thermal"]
    W -->|唯一提交| NIF["voxim_thermal NIF<br/>对称缩放边电导 g 与燃烧功率"]
  end
```

---

## 2. 已拍板决策与冻结下标表（0x0000–0x0040）

### 2.1 用户已定项（2026-11-28）

| 编号 | 裁定 | 对实现的影响 |
|---|---|---|
| 下标顺延 | `0x003d`（61）已由 P1 灵炁场 `energy.gather` 占用；v3 新符号顺延为 `0x003e`–`0x0040` | `0x003e` = `cpl.rate` 〈速〉、`0x003f` = `cond.read` 〈读〉、`0x0040` = `resp.adjust` 〈调〉 |
| `V3-Q1` | 路线 A（渐进零迁移） | P1 四个符号（`0x0022` 〈遇〉、`0x0023` 〈时〉、`0x0024` 〈满〉、`0x0036` 〈乱〉）保留字节兼容，作为高频简写长期有效；P2+ 新增信号/旋钮走 `cond.read` / `resp.adjust` |
| `V3-Q2` | 首批速率耦合仅开 `thermal_transport` + `combustion_chem` | 直接挂接现有 `World.Thermal`（电导矩阵）与 `Combustion` / `Transform`；数值表见 §6.2 待签字 |
| `V3-Q3` | 〈热〉不暴露 `thermal.port_temp` | 〈热〉仅声明 `thermal.contact` 与 `thermal.heat_flux` 两个信号、`thermal.enabled` 旋钮 |
| `V3-Q4` | 占位单字名定案 | 〈读〉〈调〉〈速〉，施法者 `act.adjust`（`0x0001`）显示名改标〈改〉 |
| `V3-Q5` | 外部灌能归能源槽〈链〉`feed.chain` | 撤销独立 `int.charge`（`0x003a` 封存为 `retired`），己方补能与外部灌能共用一套〈链〉物理与权限检查 |
| `V3-Q6` | 编辑器“组”开放参数严格 1 对 1 直通透传 | 不支持表达式、比例缩放或一对多广播 |

### 2.2 下标演进表（总长 65，连续 `0..64` 无空洞）

| 下标范围 | 状态 | 说明 |
|---|---|---|
| `0x0000`–`0x003c`（0–60）中 14 个 P1 符号 + `0x003d`（61 `energy.gather`） | **published（P1 冻结不变）** | 15 个符号与 10 个预设字节逐位保持 |
| `0x0025`–`0x002a`（37–42）、`0x002e`–`0x0034`（46–52）、`0x0037`–`0x003b`（55–59）共 **18 个** | **`retired`（永久封存）** | 永不复用；解码器见之必返 `{:unknown_index, index}` |
| 其余未开放预留位（如 `0x0001` `act.adjust`、`0x000b` `cpl.appearance`、`0x0013` `cpl.receive`、`0x0014` `cpl.anima`、`0x0016` `cpl.harvest`、`0x001a` `feed.chain`、`0x002b` `cond.memo`、`0x002d` `resp.split`、`0x0035` `resp.backup` 等） | `reserved` → 按切片迁入 `symbols` | 下标原位不变 |
| **`0x003e`（62）** | **新增 `cpl.rate` 〈速〉** | `section: "quality"`, `property_class: "rate_modulation"` |
| **`0x003f`（63）** | **新增 `cond.read` 〈读〉** | `section: "rule.reading"`，动态由 `signal_id` 查 `signals[]` |
| **`0x0040`（64）** | **新增 `resp.adjust` 〈调〉** | `section: "rule.response"`，动态由 `knob_id` 查 `knobs[]` |

---

## 3. 目录 v6 Schema 增量设计（`version: 6`）

沿用 [`2026-11-19-catalog-v5-schema.md`](2026-11-19-catalog-v5-schema.md) 的“加载即唯一信任边界校验一次”纪律；`Magic.Catalog` 迁移期同时支持解析 `version: 5`（现有正式目录 `0387b4aa…` 回归不破）与 `version: 6`，P2 正式发版切到 v6 后再清理 v5 兼容路径（退出条件清晰可见）。

### 3.1 顶层新增字段

| 字段 | 类型 | 校验与语义 |
|---|---|---|
| `version` | `6` | 启用端口注册表与 `retired_symbols` |
| `retired_symbols` | `[{index, id}]` | 18 个永久封存下标；与 `symbols`、`reserved_symbols` 三表下标互斥且并集恰好为 `0..n-1` |
| `signals` | `[SignalDef]` | 全局可读信号注册表，供 `cond.read` 查表校验与运行期求值 |
| `knobs` | `[KnobDef]` | 全局可调旋钮注册表，供 `resp.adjust` 与 `act.adjust` 共用 |
| `rate_modulation` | 对象 | 速率耦合全局参数表（`blocks[]`、倍率区间、共处体积上限、维持与扰乱系数；见 §6.2） |

### 3.2 `signals[]` 与 `knobs[]` 字段规格

- **`SignalDef`**：
  - `code`（u8 稳定枚举编码，进 IR v2 `cond.read` 第 0 槽）、`id`（如 `"thermal.heat_flux"`）
  - `provider_tags`（字符串列表，如 `["coupling:thermal"]`；自身核信号为空列表 `[]`）
  - `reading_source`（`"self" | "external"`，供 `Cost` 统一统计 `entries_spoof`）
  - `class` / `unit` / `min` / `max`（复用 IR v2 量化类表：`dec` / `lin16` / `u8` / `enum8`）
  - `ops`（允许算子子集：`gt` / `lt` / `eq` / `rise` / `fall` / `trigger`）
  - `units` / `precision`（计价增量）
  - `pose`（6 关节整数度，保证前摇公开可读，不丢失读符辨识）
- **`KnobDef`**：
  - `code`（u8 稳定枚举编码，进 IR v2 `resp.adjust` / `act.adjust`）、`id`（如 `"glow.power"`、`"rate.k"`、`"thermal.enabled"`）
  - `provider_tags`（前提标签列表）
  - `value_type`（`"bool" | "enum" | "numeric"`）、`class` / `unit` / `min` / `max` / `enum`
  - `cooldown_cs`（≥ `200`，即最短 2.0 s 防振荡冷却，热力学第二定律工程闭合条件之一）
  - `units` / `precision` / `adjust_dissipation_j`（触发写入时从结构 `E_op` 扣除的构型调整耗散）
  - `callable_by`（`["rule", "caster_adjust"]` 子集）
  - `pose`（6 关节整数度）
- **符号表增量**：
  - `property_class` 合法枚举扩展增加 `"rate_modulation"`（对齐 `property-classes-v5` 修订 P1 三类并列）；
  - 启用 v2.10 E1 已定字段 `entry` / `entry_by_param` / `seals`（供 `Cost` 数据驱动统计 `entries_charge`）。

### 3.3 `cond.read` / `resp.adjust` / `cpl.rate` 的 IR v2 槽编码

沿用现有 IR v2 固定槽解码（不改帧结构）：
- **`cpl.rate`（`0x003e`，`quality`）**：
  - 槽 0：`block`（`enum8`：P2 仅开放 `0 = thermal_transport`、`1 = combustion_chem`）
  - 槽 1：`rate_k_bp`（`lin16`，单位 `bp`，`10000 = 1.0×`，闭区间由目录 `rate_modulation` 冻结，满足 `min > 0`）
  - 约束：`unique_by: ["block"]`（同一结构组内同一耦合块至多声明一次，禁止同块叠加套利）。
- **`cond.read`（`0x003f`，`rule.reading`）**：
  - 槽 0：`signal`（`enum8`，查 `signals[].code`）
  - 槽 1：`op`（`enum8`：`0=trigger, 1=gt, 2=lt, 3=eq, 4=rise, 5=fall`；签名层校验 `op ∈ signal.ops`）
  - 槽 2：`threshold_raw`（`lin16` 或按信号类解释，由 `signals[]` 定义区间与单位）
  - 槽 3：`from_rule`（`ref8`，仅对计时类信号生效，其余须 `0xFF`）
- **`resp.adjust`（`0x0040`，`rule.response`）**：
  - 槽 0：`knob`（`enum8`，查 `knobs[].code`；签名层校验 `"rule" ∈ knob.callable_by` 与 `knob.provider_tags`）
  - 槽 1：`value_raw`（`lin16`，由 `knobs[]` 定义类型/枚举/区间，静态常量，严守 T8 无乘数/无信号引用）

> **边界检查**：`Program.decode_ir` 在入口一次完成 `signal` / `knob` 合法码与参数范围校验；`Signature.check` 校验 `provider_tags` 与 `op` / `callable_by`；下游 `Cost` 和 `Structure` 只消费类型化合法状态，不做重复扫描（AGENTS §2.2-6）。

---

## 4. 速率耦合运行时集成（守恒与稳定边界）

基于对 `apps/voxel_region/native/voxim_thermal/src/kernel.rs`、`apps/voxel_region/lib/voxel_region/world/thermal.ex` 与 `apps/voxel_region/lib/voxel_region/combustion.ex` 的实查：

1. **共处体积确定**：结构 `cpl.rate` 的共处体素集合 = 结构几何包络（沿用 `Structure` 现有球/块/板网格查询）内经过 `Protection` / `Harm.permitted?` 权限核验的真实体素格，格数上限受 `rate_modulation.max_cells` 约束（与 `k_min / k_max` 共同构成有限上限，不另立第四种容量）。
2. **`thermal_transport` 接入（零修改 NIF 核心守恒方程）**：
   - 多个结构覆盖同一体素格时，该格等效倍率 `k_cell` 取几何均值或按规则合成（须夹在 `[k_min, k_max]` 内，禁止叠加突破区间上限！推荐：同格存在多个同块结构时取乘积后钳制到 `[k_min, k_max]`，且记录叠加扰乱）。
   - `World.Thermal` 计算格间共享面导热系数 `g` 时，以该格等效导热率 `k_eff = k_cell · k_mat` 代入原有调和平均公式 `2·A / (L_a/k_a + L_b/k_b)`：
     - **对称性与第二定律**：`g(a, b) = g(b, a) > 0`，Onsager 互易严格保持，熵产生严格非负，热力学平衡温度与热容完全不变；
     - **数值稳定性**：`kernel.rs::stable_dt` 自动读取缩放后的 `contacts` 计算稳定子步长 `dt ≤ 0.45·C / Σg`，绝不会因 `k > 1` 引发显式步发散（同时由 `T15 thermal_step_min_ms` 报价门槛限制过快步长）。
     - **严格守恒**：结构不向格注入也不抽走任何焦耳热，热账零泄漏；结构只付自身维持 `P_leak`。
3. **`combustion_chem` 接入**：
   - 在 `World.Thermal` 构造传给 `kernel.rs` 的 `Input` 时，处于 `combustion_chem` 共处体素内的已燃烧燃料格，其当拍燃烧功率缩放为 `power_w_eff = k_cell · power_w`，而**剩余化学燃料 `remaining_fuel_j` 与总热值 `capacity_j` 原封不动**（`k < 1` 放缓燃烧释热、`k > 1` 加快燃烧与燃尽，燃料总化学能严格守恒）。
   - 单向热转化轴（`Transform`）的转化进度推进速率同步乘以 `k_cell`，转化温度阈值保持不变（严守 R2 不改平衡与阈值）。
   - `Combustion.ignition_kelvin` 首期保持不变，不凭空造假点燃阈值（后续若需更细化学动力学再随底层求解器演进）。
4. **扰乱反噬与越线退化（R5）**：
   - 共处格内实际热流 / 燃烧功率越大，按 `rate_modulation.disturbance_per_kw` 计入结构的环境扰乱 `env`，压低稳态线 `x*` 并抬高修复费；
   - 相干度下降/越线时，生效倍率按 `k_eff = 1 + (k_cmd - 1) · clamp(coherence / x_star, 0, 1)` 平滑向 `1.0` 回落；结构终止瞬间 `k_eff` 立即归 `1.0`，已发生的燃烧/传热状态作为普通物理保留。

---

## 5. 分切片实施路线（短平快、逐片可验证）

| 切片 | 范围与核心交付 | 依赖 | 最小充分测试与验收门禁 |
|---|---|---|---|
| **V3-S0** | **纯值内核 + 目录 v6 + 冻结样本**：`Catalog` v6 解析（`signals[]`/`knobs[]`/`retired_symbols`/`rate_modulation`）、`Signature` 动态端口校验、`Program` 解码 `0x003e–0x0040`、`Cost` 端口查表计价、`Structure` 通用 `Signal/Knob` 调度与 2 s 冷却/耗散；生成 v6 离线冻结样本 | 本稿 §6.2 数值表签字 | P1 10 预设字节与报价逐位不变；18 个 `retired` 下标反例；`cond.read`/`resp.adjust`/`cpl.rate` 正反例（冷却、T8 静态常量、越界、缺标签）；`apps/voxel_region` 定向 `mix test` |
| **V3-S1** | **速率耦合运行时**：`World.Thermal` 接入 `thermal_transport`（导热边缩放）与 `combustion_chem`（燃烧功率 + 转化速率缩放）、权限/保护区边界过滤、扰乱反噬、结构终止归 1；结构化日志 `voxel_rate_coupling` | V3-S0 | 能量守恒闭合测试（燃烧总释热 = 初始燃料化学能、隔热/热桥热账差 = 0）；平衡态不变测试；`k < 1` 压慢燃烧 / `k > 1` 加速燃尽对照；保护区格自动跳过反例；`stable_dt` 不发散验证 |
| **V3-S2** | **P2 首批端口与规则原语**：扩展 〈热〉`heat_flux` + `thermal.enabled` + Q8 冷端口最小功、〈辉〉`glow.power`、〈纳〉`cpl.receive` + 〈印〉`cpl.key`、`cond.memo`（`0x002b`）、`resp.split`（`0x002d`）、`resp.backup`（`0x0035`）、`act.adjust`〈改〉（`0x0001` 复用 `knobs[]`）及〈链〉外部目标灌能 | V3-S0 | 每端口 1 正例 + 1 反例（如冷端口热力学闭合、〈印〉封口 `entries_charge=0`、〈记〉环引用拒绝、〈分〉T7 上限、〈改〉非本人结构拒绝、外部〈链〉无签名拒绝）；热账与结构账闭合 |
| **V3-S3** | **客户端目录 v6 与字形变体同步**：Voxim `VoxelSpellProgramV2` 支持目录 v6（`signals[]`/`knobs[]`/`retired`）、与服务端 v6 冻结样本逐字节对拍、前摇渲染支持按端口 `pose` 展开（公开读符预警不降级） | V3-S0 | `VoxelSpellProgramV2Tests` + `VoxelMagicTests` 与服务端 v6 样本逐位一致；18 个 `retired` 下标客户端本地拒绝；端口字形 32 px 可辨识校验 |
| **V3-S4** | **客户端法术编辑器 v3（6 物理槽 + 可打包“组”）**：左栏收敛为 6 槽页签 + “我的组”页签；规则行读数/旋钮下拉 100% 由目录 `signals[]`/`knobs[]` 驱动；实现纯本地 `Saved/SpellGroups/<cid>.json` 打包、接口自动推导、1:1 直通开放参数、≤ 3 层嵌套防环与发送前彻底展平 | V3-S3 | 组展平字节与手拼程序逐字节一致；循环嵌套/超 3 层/超 512 B/冲突符号反例；目录 digest 变更标红提示；保留现有精简槽位 + hover 详情卡片交互 |
| **V3-S5** | **双端实桌面短场景验收**：新增短场景验证防火符（`combustion_chem k<1` 护木墙）、隔热/热桥（`thermal_transport`）、条件闪光告警（`cond.read` → `resp.adjust glow.power`）、编辑器打包“组”展平施放与账目闭合 | V3-S1..S4 | 离线判定器含反例单测全绿 + 实桌面真机双端运行 + 视觉截图核验 + 零客户端错误 |

---

## 6. 依据与待签字原创数值（AGENTS §2.2-8）

### 6.1 已有理论 / 工业实践依据

| 决策项 | 依据来源 | 与本项目约束的对应与取舍 |
|---|---|---|
| 速率耦合按对称唯象系数整体缩放 `k > 0` | Onsager (1931) 互易关系 / 非平衡热力学线性响应；`WB-PROP-real-object-modulation-v3` | 在有限体积热网中直接缩放材料导热率并取面调和平均，自动保持对称正定、热力学平衡不变与能量守恒 |
| 显式有限体积步长自适配 | Patankar《Numerical Heat Transfer and Fluid Flow》显式稳定性条件；本仓 `voxim_thermal/src/kernel.rs` 既有 `stable_dt` + Zalesak FCT 限流 | 不另写第二套隐式求解器，复用现有 `stable_dt` 与 `T15` 报价门槛防步长爆炸 |
| 规则旋钮 2 s 防振荡冷却 + 调整耗散 | 工业控制滞回/最小驻留时间（Hysteresis / Minimum Dwell Time）；Landauer 擦除耗散界（信息功闭合） | 防止高频 `on/off` 抖动冲击热拍预算，同时堵塞反馈型无源取功循环 |
| 客户端“组”前端展平（Desugaring） | 编译器宏展开 / Blueprint 折叠节点；保持单一中间表示 IR v2 | 服务端与线协议零膨胀，杜绝拆合套利与黑箱藏符 |

### 6.2 原创游戏数值提案（`V3-Q2`，**V3-S1 开工前须用户确认**）

下列数值在世界书正典中标为 `Unknown`，属游戏侧原创参数，按 §2.2-8 提前列出待你签字（**V3-S0 可先用 schema 占位跑纯值测试，V3-S1 运行时落地前以你签字值为准**）：

| 参数 | 提案值 | 理由与护栏 |
|---|---|---|
| `rate_k_bp` 闭区间 `[k_min, k_max]` | **`[2000, 40000]`**（即 **`0.2× ~ 4.0×`**） | 既能让防火符（`0.2×` 慢 5 倍）和助燃/热桥（`4.0×` 快 4 倍）体感鲜明，又避免 `k→0` 近似时间静止或 `k=20×` 把显式热步长打穿 `T15` 门槛 |
| 单结构共处体素硬上限 `max_cells` | **`27` 宏格**（如 3×3×3 m） | 覆盖一面木墙/一处炉膛/单人周身，同时把单结构对热网边集的影响封顶在可控范围 |
| 速率耦合基础计价 `units` / `precision` | `units = 2`（基线）+ 按 `|ln(k)|` 递增（每偏离 2 倍 `+1` 单元）；`precision = 0.5` | 越偏离 `1.0×` 越贵，加快与减慢对称计价（`0.25×` 与 `4.0×` 等价），`k = 1.0` 仅付基础维持 |
| 被调制过程扰乱反噬 `disturbance_per_kw` | 每 `100 kW` 共处实际燃烧/导热功率计 `+0.5` `env` | 凉墙防火几乎无扰乱；大火中硬压 `400 kW` 燃烧会产生显著扰乱（`env +2.0`），稳态线下移、修复费明显上升，符合 R5/Derived #5 |
| 旋钮触发调整耗散 `adjust_dissipation_j` | 默认 **`500 J` / 次**（冷却 `200 cs = 2.0 s`） | 远高于单比特宏观信息功，保证周期切换旋钮必然净耗能，同时普通告警/开关几十次触发负担合理 |

---

## 7. 进度日志

- **2026-11-28**：用户批准 v3/P2 全部推荐决策（`V3-Q1`–`V3-Q6` 与下标顺延 `0x003e`–`0x0040`）。完成三处文档同步：
  1. `TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md` 定案并顺延下标至 `0x003e`–`0x0040`；
  2. `TheWorldBook/docs/2026-11-19-glyph-composition-game-design.md` 文首补 v3 演进指针；
  3. `Voxim/Docs/Magic.md` 同步 §1 原则 2/3、§6.5、§8/§9 纠偏；
  4. 立项本实施决策稿。等待用户确认 §6.2 数值表（或直接确认进入 V3-S0 建分支开工）。
