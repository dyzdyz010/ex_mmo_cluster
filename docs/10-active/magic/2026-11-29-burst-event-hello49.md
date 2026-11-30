# 能量爆发事件（Hello 49）：服务端权威爆发、冷爆发门控、迟到同步与小结构阈值

> **状态**：服务端实现完成（分支 `dyzdyz010/magic-blast-sync`，基线 `master` @ `5bb74763` Hello 48）；客户端（Voxim）由协调会话
> 并行实现。设计经两端协同评审定稿（2026-11-29，D1–D3 已批准）。
> **范围外（用户明确）**：冲量涌现（`Movement.Impulse`、冲击波击退、`apply_tick` 速度冲量）本期不做；本稿给出的爆发半径是
> 之后冲量系统的唯一半径来源。
> **上游**：结构终止与释放剂量 [`2026-11-26-p1-closure-slices4-8.md`](2026-11-26-p1-closure-slices4-8.md) §4、§11.3 #6；
> 结构记录 v2 [同稿 §3](2026-11-26-p1-closure-slices4-8.md)；工程纪律 [`AGENTS.md`](../../../AGENTS.md) §2.1–2.2。

---

## 1. 问题

- `Magic.Structure.terminate/3` 已算出整数 `released_mj = E_op + |E_th|` 与端口温度，World 用它给 3 m 内结构发释放剂量；
  但线上 160 B 结构记录（Hello 46–48）不带释放能量、爆发半径与爆发时刻，客户端只能用结构尺寸 `size1_m` 当爆炸半径：
  5 cm 的法杖光弹崩解也按 `[0.45, 1.8]` 的下限震屏，50 kJ 的灯和 450 kJ 的火球看不出差别。
- 客户端的暖色脉冲光、暖橙火光不看温度，没有〈热〉的冷崩解也会出现火光。
- 没有爆发时刻，迟到的观察者只能从 t = 0 重放。

## 2. 决策

| 编号 | 决策 | 理由 |
|---|---|---|
| 线位置 | **A**：PropertyBatch（M1 Voxel kind 5）末尾追加 `bursts: :bytes` | 爆发与它的终止记录在同一笔事务、同一帧，客户端无需关联；沿用既有“只广播字段”模式（`liquid_falls`、`casts`、`operation`）。B（新 kind 7）是第二条投递路径，需自带排序与投影，爆发可能先于终止记录到达；C（扩 160 B 结构记录）把与来源无关的事件绑死在魔法上，每条 live 1 记录都变大，也挡住地质泄放、化学爆燃等来源 |
| 版本 | Hello 48 → **49** | `:bytes` 字段是 u32 长度前缀，旧解码器读到多余字节即拒绝 |
| D1 | `energy_mj:u64`（整数 mJ） | 与一本账（`structure_*_mj`）同单位、精确；客户端 `EnergyJ = mJ / 1000` |
| D2 | 只看物理量：任何终止（接触、衰竭、崩解、驱散、主动〈散〉、人物交付、冷重启散解）的释放 E ≥ 25 kJ 即爆发 | 正交：爆发是“某点一次性释放能量 E”，不是终止标签。爆发是已记账释放量的只读投影，不进任何账目 |
| D3 | 客户端去重靠构造：`structure.end.collapsed` 降为不带爆炸的小原子，`fire.blast` 只由爆发记录驱动 | 不需要 id 关联逻辑；小结构崩解只有小原子 |

## 3. 线格式（Hello 49）

PropertyBatch 字段顺序：`… protection, structures, casts, structure_states, bursts`。`bursts` 是 u32 长度 + 0..n 条记录。

每条 69 B、大端，按 `(source, ref_seq, ref_n)` 严格升序且唯一：

| 偏移 | 字段 | 类型 | 约束与含义 |
|---:|---|---|---|
| 0 | `source` | u8 | 1 = 结构终止（Hello 49 唯一定义）；其余编号保留，解码拒绝 |
| 1 | `ref_seq` | u64 | 来源内引用；结构 = 结构 id `{seq, n}`（与 `structure.end` 日志对照） |
| 9 | `ref_n` | u32 | 同上 |
| 13 | `t0_us` | u64 | 服务器时间线 `MmoContracts.ServerTime`（与结构 t0、`SessionStart.server_time_us` 同源），终止提交时刻 |
| 21 | `center` | f64×3 | canonical 米，Y-up；即释放位置（与终态记录 `rest`、释放剂量事件同一点） |
| 45 | `radius_m` | f64 | > 0，有限 |
| 53 | `energy_mj` | u64 | > 0 |
| 61 | `temperature_k` | f64 | ≥ 0，有限；0 = 非热释放（冷爆发） |

- 接纳边界（`Voxel.Codec.decode_m1/1`，一次）：每条记录可解析且满足上表；浮点 NaN / ±Inf 由 Erlang `float-64` 位串匹配
  拒绝（记录整体不匹配）；`complete == 1` 的批带爆发即拒绝。编码端违约显式 `ArgumentError`。
- 只广播：不落日志、检查点、回放尾与副本增量历史（唯一定义 `World.Log.broadcast_only/0`），完整快照（新订阅、换窗口）
  从不携带。窗口投影按爆发中心所在宏格（`PropertyObservation`，与待施放出发点同一判据）。

```mermaid
flowchart LR
  T[结构终止<br/>热拍 / 落地 / 交付 / 散解 / 恢复散解] --> R["Structures.release/6<br/>（唯一入口）"]
  R -->|剂量事件| Q[(thermal.structure_releases)]
  R -->|"Bursts.structure_release/5<br/>E ≥ 25 kJ"| X[事务 extra.bursts]
  X --> TX[同一笔事务：终止记录 + 爆发]
  TX -->|"Log：drop broadcast_only"| LOG[(日志：无 bursts)]
  TX -->|"PropertyObservation：中心宏格在窗口"| PW["PlayerWire → PropertyBatch.bursts<br/>（仅增量批）"]
  PW --> C[Voxim fire.blast]
```

## 4. 服务端规则（`VoxelRegion.World.Bursts`，纯函数）

- 门槛 `threshold_mj = 25_000_000`（25 kJ）。
- 半径 R = 5 m × (E / 1 MJ)^(1/3)：125 kJ → 2.5 m、1 MJ → 5 m、5.832 MJ → 9 m（客户端 V8 三档），25 kJ → 1.462 m。
- 温度 = 终态记录的 `temperature_k`（端口温度 T_port；无〈热〉为 0），t0 = 提交时刻的服务器时间线。
- 常量不进魔法目录（目录 digest `0387b4aa…` 由客户端冻结；爆发是与来源无关的物理规则）。
- 可观测：每次终止一行 `voxel_burst source=structure sid cid emitted=true t0_us center radius_m energy_mj temperature_k`
  或 `emitted=false released_mj threshold_mj`，与 `voxel_structure_end` 同 sid 对照。

产品样本（`structure-v2-samples.json` 的 `bursts`，由真实终止事件求出）：

| 样本 | 释放 | 爆发 |
|---|---:|---|
| `fireball_contact`（live 2） | 446.2 kJ | R 3.82 m，2000 K（热） |
| `lamp_exhausted`（live 3） | 0.38 kJ | 无（低于门槛） |
| `lamp_collapsed`（live 4） | 31.1 kJ | R 1.57 m，0 K（冷） |
| `lamp_dispelled`（live 5） | 38.6 kJ | R 1.69 m，0 K（冷） |
| `timed_ember_released`（live 6） | 187.4 kJ | R 2.86 m，0 K（冷：定时火种无〈热〉，见 §8 残余风险 1） |

法杖光弹：5 cm 球储能上限 16 MJ/m³ × 5.24e-4 m³ ≈ 8.4 kJ（报价样本 `staff_bolt_massless.e_cap_mj = 8 377 580`），施放
〈蓄〉1.7 kJ，永远不到门槛。

## 5. 客户端契约（Voxim 侧，协调会话实现；此处只记约定）

- 去重（D3）：`structure.end.collapsed` 不再绑 `NS_FireBlast` / `BLAST_IMPACT`；`fire.blast` 只由 `PropertyBatch.Bursts` 生成。
- 量：`TemperatureK = temperature_k`、`EnergyJ = energy_mj / 1000`、`RadiusM = radius_m`，位置 `center`。
- 暖色门控：W(T) = smoothstep(800 K, 1800 K, T) 乘到 `PulseLightPeakLumens`、`BlazeStrength`、`FlashStrength`；冲击波折射、
  ZoomPunch、暗角、震屏与冷尘不变。T ≤ 0 时暖色为 0；T ≥ 1800 K 时 W = 1，V8 外观逐位不变。
- 迟到同步：AgeS = max(0, (ServerUs − T0Us) / 1e6)；AgeS ≥ `Atom.DurationS` 丢弃（记 stale）；否则 `NS_FireBlast`
  推进 AgeS（`AdvanceSimulationByTime(AgeS, 1/60)`，AgeS > 0.01 s 时）、`ActiveBurstFeedbacks` / `ActivePulseLights` 的
  StartedAt 与预算 Until 各减 AgeS。
- 小结构：RadiusScale(R) = clamp((R/5)^0.65, 0.45, 1.8) × smoothstep(0.05 m, 1.0 m, R)（R > 0）；R ≥ 1 m 乘 1.0f，三档不变。

## 6. 依据

| 决策 | 依据 | 适用与取舍 |
|---|---|---|
| R ∝ E^(1/3) | Hopkinson–Cranz 立方根比例律：同一超压等值面的距离与装药能量立方根成正比（Kinney & Graham, *Explosive Shocks in Air*, 2nd ed., Springer 1985, ch. 5 “Scaling laws”） | 只取比例律的形式；比例常数是**原创标定**（把 1 MJ 对到 V8 中档 5 m，约 Z ≈ 8 m·kg^(−1/3) TNT 当量），因为魔法释放没有化学爆轰的机械能分配模型。风险：之后冲量系统若需要真实超压，须另定 Z 并改这一处 |
| 25 kJ 门槛 | 由比例律反推（R ≈ 1.46 m）并以产品储能上限核对（法杖光弹 ≤ 8.4 kJ） | 原创阈值；由样本与 World 测试守住“光弹永不爆发、灯崩解是小冷爆发” |
| 暖色起点 800 K | Draper 点（约 798 K，固体可见白炽辉光的起点；J. W. Draper, 1847） | 客户端门控的下沿；上沿 1800 K 保证 V8 的 2500 K 外观不变 |
| 一帧同事务 | 沿用本仓既有只广播字段模式（`liquid_falls`、`casts`、`operation`） | 无新机制 |
| 解码拒绝非有限浮点 | Erlang 位串 `float` 段只匹配有限 IEEE 754 值（Erlang/OTP Reference Manual “Bit Syntax Expressions”） | 由 24 条 golden 反例逐字段（NaN、+Inf、−Inf）验证 |

## 7. 测试矩阵（WSL Linux）

| 层 | 测试 | 证伪什么 |
|---|---|---|
| 字节（独立生成器） | `mmo_contracts/test/fixtures/gen_wire_v2_samples.py` → `wire-v2-samples.json`：4 条爆发 golden、`property_batch_bursts`、24 条爆发反例、`property_batch_complete_with_bursts`；既有 5 个 PropertyBatch 帧各多 4 B 空长度前缀 | codec 与独立字节表一致；Voxim 读同一文件 |
| codec | `magic_wire_test.exs`（爆发 golden / 反例 / 编码端失败 / 批）、`protection_wire_test.exs`、`property_batch_test.exs`（读 Voxim `Docs/R7/fixtures/property-batch.bin`，须同步为 Hello 49 版本） | 字段表、排序、非有限值、完整批拒绝 |
| 版本 | 各 `*_wire_test.exs` 的 Hello 49 协商、拒绝 48 | 版本只有一个来源 |
| 产品样本 | `magic_structure_wire_samples_test.exs`（`WRITE_STRUCTURE_WIRE_SAMPLES=1` 重写） | 爆发字段来自真实终止事件与 `Bursts` 生产者 |
| 纯规则 | `world_bursts_test.exs` | 半径律三档、门槛边界、光弹上限、窗口投影 |
| World 接线 | `magic_structure_world_test.exs`：火球撞墙（热，同事务、E/中心/温度/t0、日志无 bursts、完整快照无 bursts）、驱散灯（冷）、光弹衰竭（不爆发、`emitted=false`）、冷重启散解（爆发但不落盘） | 单一入口覆盖全部终止路径；只广播 |
| 下发 | `player_wire_test.exs` | `PlayerWire` 编码 `bursts`，完整批为空 |

## 8. 残余风险与交接

1. 定时火种（`timed_ember`，无〈热〉）释放 187 kJ 是**冷**爆发：温度按端口温度定义，没有〈热〉就是 0。如设计方希望“释放热半
   落进接触格”也算热爆发，需要另定温度来源（例如接触格沉积后温度），属于设计变更。见下节“释放能量的去向”。

### 8.1 释放能量的去向与表现的不一致（2026-11-29 记录，用户裁定“先这样”，保持现状 A）

爆发的 E 是 `Structure.terminate/3` 的 `released_mj = E_op + |E_th|`，按释放形态分账（设计 §5.5、§5.2）：

| 部分 | 去向 |
|---|---|
| E_op | `release_heat_fraction` = 0.5：一半作为有限热源落进接触格（真实升温），一半计入“辉光与灵炁辐射账”（账本出口，不点亮、不加热任何东西） |
| E_th（仅带〈热〉） | 按端口温度上限沉积进接触格，超出部分计入辐射账 |
| 动能 | 落点格沉积为热（不计入 `released_mj`） |
| 无接触格（悬空、飞行中、他人保护区） | 热也落不进格，全部计入辐射账 |

模型里**没有压力或机械通道**（冲量本期不做），所以“爆发”只是“一次性释放能量 E”的表现，冲击波与震屏是表现层的尺度感。
由此产生两处不一致：

- 定时火种：约 94 kJ 热真实进了叶格，爆发却是冷的（温度取端口温度 0）。
- 灯崩解（31 kJ）：悬在空中、没有接触格，全部计入辐射账，物理上什么都没打到，客户端仍有震屏与冲击波。

可选改法（均为设计变更，暂不做）：

- **A（现行）**：半径与冲击感当作能量释放的尺度感，接受上述不一致。
- **B**：爆发记录按去向拆分能量（如 `heat_mj` / `radiation_mj`），客户端按通道表现（热 → 暖色火光，灵炁辐射 → 青绿辉光）；
  需再改一次线布局。最符合正交原则，发版前改成本最低。
- **C**：只改温度来源，有热落进格时取沉积后的接触格温度；改动小，辐射那一半仍无表现。

退出条件：设计方要求按通道表现，或冲量系统需要区分机械与非机械释放时，按 B 重新定布局（届时 Hello 版本另升）。
2. 比例常数与门槛是原创标定（§6），由样本与测试守住，冲量系统落地时复核。
3. master 基线 `mix format --check-formatted` 已有 19 个未格式化文件（经济 E1–E3 合入带来），本分支不新增、不顺手改。
4. 交给 Voxim 的产物：`wire-v2-samples.json`（同路径）、Hello 49 版 `Docs/R7/fixtures/property-batch.bin`（277 → 281 B：
   body_len + 4、末尾 `00000000`）、`Docs/M1/fixtures/movement-wire-v49/elixir_*.bin`（由 `capture_movement_wire.exs` 调用本分支
   正式 codec 生成；相对 v47 只有 `elixir_hello.bin` 的版本字段变化）。

## 9. 进度日志

- 2026-11-29：两端协同设计定稿（D1–D3 批准）；服务端实现 codec、`World.Bursts`、`Structures.release/6` 单一入口、只广播、
  窗口投影、`PlayerWire`；样本与 golden 重新生成；WSL 测试见交接报告。
- 2026-11-29：记录释放能量的去向与表现的不一致（§8.1）；用户裁定先保持现状 A，B / C 待定。
