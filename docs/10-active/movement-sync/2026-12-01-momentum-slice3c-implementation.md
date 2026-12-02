# 动量切片 3c 实施稿：静止结构角色碰撞（C4）、`contact.pressure` 载荷回报与剩余动量表现资产

> 状态：**已完成并通过实机验收（2026-12-01）**  
> 分支：`momentum-slice1-20261130`（隔离 worktree：`ex_mmo_cluster-momentum-s1` + `Voxim-momentum-s1`）  
> 上游设计：[`2026-11-04-momentum-contact-design.md` §15.4–§15.6](2026-11-04-momentum-contact-design.md)（E2 已定：运动学源 + 单向载荷回报）  
> 前序切片：[`2026-12-01-momentum-slice3b-implementation.md`](2026-12-01-momentum-slice3b-implementation.md)（Hello 52，C3 结构碰撞 + 3 级撞击/护盾基础表现）

---

## 1. 目标与范围

本切片完成动量主线的 **切片 3c（C4）** 与 **动量/3b 剩余客户端表现与专用音频资产收口**：

1. **静止 `cpl.contact` 结构成为角色运动学碰撞源（Hello 52 → 53）**
   - 携带 `cpl.contact` 且 `contact.enabled = true` 的静止结构（`velocity == {0,0,0}`，如 `contact_shield`、`semblance_bridge`）以 `SolidCollider{seq, n, center_m, half_m}` 进入共享 Rust 运动核与 M1 碰撞历史，与静态体素走同一条权威版本线（`CollisionRevision` + `apply_tick`）。
   - 角色撞墙挡停、站在水平拟态桥上行走、结构退场或关闭 `contact.enabled` 时角色自然落下；服务端权威与 UE 客户端预测回放按位对齐。
2. **角色 → 结构单向载荷回报与 `contact.pressure` 读数**
   - 共享运动核在 `ContactFact` 标出命中的结构 `(structure_seq, structure_n)`，同时在 `StepOutput` 输出静立支撑结构 `(support_structure_seq, support_structure_n)`，解决“静止站立时 `move_shape` 位移为零不产生新碰撞”的边界。
   - `SceneServer.Player` 按结构 id 聚合单向法向冲量与支撑拍数，经可靠消息 `{:structure_contact_load, cid, pid, loads}` 批量回报 `VoxelRegion.World`。
   - `VoxelRegion.World.Structures` 结算载荷，写入 `contact.pressure`（单位：牛顿近似 `lin16` `0..65535`，静立 74.4 kg 角色约 `730 N`），开放魔法目录信号 `6: "contact.pressure"` 并新增水平可行走预设 **`semblance_bridge`**（形影桥）。
3. **剩余客户端表现与专用 4D 正交 MetaSound 音频资产**
   - **三轴精确薄盾/桥体与黏滞柱表现**：消除 `MI_Semblance` 同位 Z-fighting；DMP Index 0 打包三轴全尺寸（cm/m）与损毁度/相干度，粒子切换 Box 形态，让 `0.4×2.4×2.4 m` 薄护盾、`4.0×0.3×1.6 m` 水平形影桥与 `1.2×1.2×2.0 m` 黏滞柱按真实三轴比例渲染。
   - **表现所有权去重与冷崩解修正**：统一 `DefaultSlot` 动画所有权至 `DA_PresentationCatalog`（中档撞墙绑定 `MM_HitReact_Front_Lgt_01`）；去重 `PresentLanding` 与 `PresentImpact` 落地双响；冷结构 `live: 4` 崩解路由至专用冷碎裂粒子 `NS_ShieldShatter` / `NS_ViscousCollapse`（不再误播火焰 `NS_Misfire`）；新增裂段跳变触发 `contact.shield.crack`。
   - **4D 正交 MetaSound 动量音效资产**：为 `FVoxelPresentationAtom` 扩展原生 `Sound / SoundAttenuation / bLoopSound`（经 `UVoxelAudioComponent` 播放，保留体素射线遮挡 LPF 与混响）；在 `/Game/Voxel/Audio/Momentum/` 落地 `MSP_ScaleFromSpeedEnergy`、`MSS_MomentumImpact`、`MSS_FieldLoop`、`SA_FieldLoop`、`SC_MomentumFX` 与 9 个 `MSPst_*` 预设及干声 48 kHz WAV 素材。

---

## 2. 架构与数据流

```mermaid
flowchart LR
  subgraph World["VoxelRegion.World (结构 Owner)"]
    ST[Structures: cpl.contact 且静止]
    DIFF[published_contact_solids 差异追踪]
    LOAD[apply_contact_load -> contact.pressure / 承载消耗]
  end

  subgraph History["M1 碰撞历史 (Hello 53)"]
    SNAP[CanonicalBootstrap / CollisionWindow<br/>solids: Vec SolidCollider]
    DELTA[CollisionApplied<br/>solid_ops: Vec SolidOp]
  end

  subgraph Player["SceneServer.Player & UE Prediction (共享 Rust 核)"]
    KERN[Rapier Cuboid Collider<br/>user_data = seq<<32 | n]
    FACT[ContactFact.structure_seq/n<br/>+ StepOutput.support_structure_seq/n]
    AGG[单向载荷聚合器<br/>NewImpact 立即 / 15 tick / detach]
  end

  ST --> DIFF --> SNAP & DELTA --> KERN
  KERN --> FACT --> AGG -->|"{:structure_contact_load, cid, pid, loads}"| LOAD --> ST
```

### 2.1 唯一事实源与信任边界（遵守 AGENTS §2.2）

- **结构实体真值**：唯一 owner 为 `VoxelRegion.World`；是否生成运动学碰撞体仅由结构 `cpl.contact`、`contact.enabled == true` 且静止（`velocity == {0,0,0}`）决定，由 `World` 在 `published_contact_solids` 边界一次性算好确定有序列表（按 `{seq, n}` 升序），下游 `Replica`、`CollisionUpdates`、`MmoCollisionHistory` 直接消费。
- **G0 31 字节零影响**：所有新增线字段仅位于 M1 Voxel envelope（`Hello 52 → 53`），不动 G0 Session/Voxel 冻结字节。
- **动画与音效唯一 owner**：落地/撞击/护盾/黏滞表现与音效均由 `DA_PresentationCatalog` + `VoxelMagicPresentation` 统一调度，删除 `VoximM1Character` 中重复的硬编码蒙太奇逻辑。

---

## 3. 契约变更清单

### 3.1 共享 Rust 运动核（`Plugins/VoximMovement/Native` + `voxim_movement_nif`）

- 新增 C ABI 结构与接口（生成到 `voxim_movement.h`）：
  - `vm_world_set_structure(world, seq: u64, n: u32, center_m: Vec3, half_m: Vec3)`
  - `vm_world_remove_structure(world, seq: u64, n: u32)`
- Rapier collider `user_data: u128` 约定：`0` = 静态体素；非零 = `((seq as u128) << 32) | (n as u128)`（`seq >= 1`）。
- 平面去重键由仅法线改为 `(normal_bucket, user_data)`，避免与地形共面的薄板/桥面被地形法线吞并；`step_up` 与 `snap_to_ground` 同步透传命中 `ColliderHandle`。
- `ContactFact` 尾部扩展 16 B：`structure_seq: u64, structure_n: u32, _pad2: u32`（`0` 表示静态体素）。
- `StepOutput` 尾部扩展 16 B：`support_structure_seq: u64, support_structure_n: u32, _pad_support: u32`（由 `supported(...) -> Option<ColliderHandle>` 读取，角色静立在桥上时仍能稳定上报支撑结构）。
- `WorldStats` 或保留现有结构（避免破坏既有统计断言），新增结构 collider 计入 `collider_count` 并在 `online::World` 维护独立 `BTreeMap<(u64, u32), StructureEntry>`，保证确定性顺序与增量删改。

### 3.2 线协议 Hello 52 → 53（M1 Voxel Envelope）

| 消息 | Kind | 新增尾部字段 | 编码布局（LE） |
|---|---|---|---|
| `CollisionApplied` | 1 | `solid_ops: {:array, :u32, :solid_op}` | `op:u8`（`0=remove`: `seq:u64, n:u32` 共 13 B；`1=set`: `seq:u64, n:u32, center:vec3(24B), half:vec3(24B)` 共 61 B），按 `{seq, n}` 严格升序且无重复键 |
| `CanonicalBootstrap` | 2 | `solids: {:array, :u32, :solid}` | 每条 60 B：`seq:u64, n:u32, center:vec3, half:vec3`，按 `{seq, n}` 严格升序且 `half > 0` |
| `CollisionWindow` | 4 | `solids: {:array, :u32, :solid}` | 同上，60 B/条 |

- `MmoContracts.Session.Codec.@protocol_version` 与 UE `MmoSessionCodec::ProtocolVersion` 同步递增为 **`53`**。
- 新增双向 golden fixture：`Docs/M1/fixtures/movement-wire-v53/`（含重新生成的 `kernel-manifest.bin`）。

### 3.3 魔法目录（v6 增量）与 `contact.pressure` 语义

- 基于当前 `291cf115...json` 发布新目录：
  - 新增信号 **`6: "contact.pressure"`**：`reading_source: "external"`, `class: "lin16"`, `unit: "N"`, `min: 0`, `max: 65535`, `provider_tags: ["coupling:contact"]`, `ops: ["gt", "lt", "eq", "rise", "fall"]`, `units: 2.0`, `precision: 0.0`, `pose: 0.0`。
  - 新增预设 **`semblance_bridge`**（形影桥）：`geo.box`（`half_x = 2.0 m, half_y = 0.15 m, half_z = 0.80 m`，水平薄桥板）+ `cpl.contact` + `cpl.glow` + `energy.store`（实用战斗续航 `life_s >= 15 s`）+ 规则 `cond.read("contact.pressure", gt, 500 N) -> resp.adjust(glow.brightness)`，站在桥上即可直观看到桥面发亮反馈载荷！
  - 既有 15 个预设（含 `contact_shield`、`viscous_field`、`kinetic_boulder`）字节与规格保持不变。
- 载荷换算（服务端 `VoxelRegion.World.Structures`）：
  - 单热拍（`dt = 0.5 s`）内对同一结构聚合：`pressure_n = round(clamp(total_impulse_ns / dt + support_ratio * body_weight_n, 0, 65535))`。
  - 例如 74.4 kg 角色在重力 `9.8 m/s²` 下静立整拍（30/30 sim ticks）：`pressure_n ≈ 729 N`，超过 `500 N` 阈值立即触发 `semblance_bridge` 发光规则。
  - 若结构在某拍内收到明显冲击（`total_impulse_ns > 0`），同步记入 `contact_hit` 并按 `cpl.contact` 承载消耗。

### 3.4 客户端表现与 4D 正交音频资产

- **三轴缩放与去 Z-fighting**：
  - `VoxelStructureDisplay.cpp` 跳过 `bIsContactShield || bIsViscousField` 的 `SemblanceBoxes` 绘制。
  - `M_FX_ContactShield` / `M_FX_ViscousField`：DMP Index 0 `RGBA = (ScaleX_m, ScaleY_m, ScaleZ_m, DamageFrac_or_Coherence)`，网格顶点缩放按三轴独立倍率应用；边界/晶格纹在世界厘米坐标中计算；`ShieldMotes` / `ViscousDroplets` 改用 Box `ShapeLocation`。
- **冷崩解与裂段脉冲**：
  - `contact.shield.shatter` → `NS_ShieldShatter`（冷青冰晶碎片 + 闪光）
  - `contact.shield.crack` → 裂段增加瞬时脉冲
  - `rate.viscous.collapse` → `NS_ViscousCollapse`（紫琥珀液滴溃散）
  - 冷结构（`TemperatureK <= 350`）`live == 4` 按结构类型分派至上述冷崩解键，不再回退到火球 `NS_Misfire`。
- **4D 正交 MetaSound 音频**（遵循 `voxim-audio-craft` 技能规范）：
  - `FVoxelPresentationAtom` 新增 `Sound`、`SoundAttenuation`、`bLoopSound`，由 `UVoxelAudioComponent` 统一播放并复用现有体素遮挡 LPF 与混响总线。
  - 资产路径 `/Game/Voxel/Audio/Momentum/`：`MSP_ScaleFromSpeedEnergy`、`MSS_MomentumImpact`（空默认 WaveAsset）、`MSS_FieldLoop`（空默认 WaveAsset）、`SA_FieldLoop`、`SC_MomentumFX`，以及 9 个原生 Preset（`MSPst_Impact_BraceCushion`、`MSPst_Impact_LightMedium`、`MSPst_Impact_HeavyWallSlam`、`MSPst_Impulse_Knockback`、`MSPst_Impact_ShieldClang`、`MSPst_Impact_BoulderWall`、`MSPst_Impact_ShieldShatter`、`MSPst_Field_ContactShield`、`MSPst_Field_ViscousHum`）。
  - 干声 48 kHz 16-bit mono WAV 位于 `Art/Audio/Momentum/SW_*.wav`，DSP 验收试听 Demo 输出到 `Captures/Audio/Momentum/`。

---

## 4. 最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

| 层次 | 测试入口 | 证伪覆盖点 |
|---|---|---|
| Rust 运动核 | `cargo test`（`Plugins/VoximMovement/Native`） | 静止薄墙挡停并输出 `ContactFact.structure_seq != 0`；水平桥静立输出 `support_structure_seq != 0`；共面不被地形去重吞掉；移除结构后下落 |
| 线协议 Hello 53 | Elixir `mmo_contracts` 测试 + UE `Voxim.M1.Codec.*` | `CollisionApplied.solid_ops` / `CanonicalBootstrap.solids` / `CollisionWindow.solids` 双向 golden 往返、乱序/非正尺寸拒收 |
| 服务端 C4 & 目录 | `apps/voxel_region/test/momentum_slice3c_test.exs` + `apps/scene_server/test/` | `contact_shield` 挡停角色；`semblance_bridge` 静立/行走触发 `contact.pressure > 500 N` 规则；`contact.enabled` 关闭后移出碰撞体；`WindowSnapshot` / `Replica` / checkpoint 往返保留 solids |
| UE 客户端预测 & 表现 | `Voxim.M1.Prediction.*` + `Voxim.Magic.*` + `Voxim.Presentation.*` | 客户端预测被 `CollisionApplied` 静止墙挡停、在桥上行走、收到 `Remove` 后下落；新目录 digest 同步；新增 3c 表现/音效原子全部非空且挂载合法 |
| 音频 DSP 验收 | `gen_momentum_sfx.py` 自动声学审计 | 全部 WAV 无削波（peak < -0.5 dBFS）、单声道 48 kHz、循环零交叉无咔哒、3 档撞击频谱质心/RMS 分档可辨 |
| 实机端到端演示 | `L_Qinglan` + WSL `voxim_server` Hello 53 实机录屏 + 关键帧审查 | ① 0.4 m 薄盾实机挡住角色不穿模 ② 角色走上 `semblance_bridge` 触发 `contact.pressure` 发亮 ③ 石弹裂盾 + 冷青 `NS_ShieldShatter` 崩解后角色畅通穿过 |

---

## 5. 进度日志与验收证据

- **2026-12-01（共享 Rust 运动核、NIF 与 Hello 53 线协议）**：
  - `VoximMovement/Native` 新增静止结构立方体碰撞体（`set_structure` / `remove_structure`，Rapier `user_data = (seq << 32) | n`）、扩展 `ContactFact`（`structure_seq/n`）与 `StepOutput`（`support_structure_seq/n`），修复共面平面去重并透传 `step_up` / `snap_to_ground` 句柄；重生成 `voxim_movement.h`、`voxim_movement.dll` 与 `kernel-manifest.bin`（`kernel_id = 41e645dd...`）。
  - `mmo_contracts` 与 UE `VoxelGateCodec` / `MmoSessionCodec` 升级至 **Hello 53**（G0 31 冻结字节零改动），扩展 `CollisionApplied.solid_ops` 与 `CanonicalBootstrap`/`CollisionWindow.solids`，生成 `Docs/M1/fixtures/movement-wire-v53/`。
  - 验证：Rust `cargo test --release` **47/47 通过**（含 `structure_collider.rs` 5 项）；`mmo_contracts` **242/242 通过**；`scene_server` NIF 编译 0 错。
- **2026-12-01（服务端 C4 管线与魔法目录 v6 增量）**：
  - 发布魔法目录 `d25f267e043aba4c7597d7faf2147a4c9a0999ae3d18307be873800f926b50fe.json`（保留全部既有 15 预设），新增信号 `6: "contact.pressure"`（`units = 1`，与 0..5 一致，保证规则不触碰 `resolution_omega = 16` 上限）及 16 号预设 **`semblance_bridge`**（`4.0 × 0.30 × 1.60 m`，`total_j = 997.8 kJ`，`life_s = 29.36 s`，Rule 0：`contact.pressure > 500 -> glow.power 1000 W`，Rule 1：`contact.pressure fall 100 -> glow.power 50 W`）。
  - 打通 `Structures.stationary_contact_solids/1` → `WindowSnapshot.freeze/2`（保留 `:structures`）→ `World.published_contact_solids` 差异追踪 → `Observation.fanout_canonical` → `Replica` → `SceneServer.Movement.CollisionUpdates`（含 checkpoint 往返）→ `Player` 载荷聚合与 `{:structure_contact_load, cid, pid, loads}` 回报 → `Structure.step/4` & `evaluate_rules/4` 完整闭环。
  - 验证：`voxel_region`（`momentum_slice3b/3c`、`magic_v3_ports`、`access`）**30/30 通过**；`scene_server` 移动与 C4 套件 **20/20 通过**。
- **2026-12-01（UE C++ C4 预测、三轴能量膜、表现去重与 4D 正交 MetaSound 音频）**：
  - `FMmoCollisionHistory` / `MmoBootstrap` / `VoxelM1Client` 接入 `Solids` 与纯 `SolidOps` 修订；`VoxelStructureDisplay` 跳过 `bIsContactShield || bIsViscousField` 消除 Z-fighting；`VoxelMagicPresentation` 传入三轴厘米全尺寸 `TargetX/Y/Z` 与 `GlowW`、跟踪 `PrevFailedSegments` 触发 `contact.shield.crack`、冷 `live=4` 崩解路由至 `NS_ShieldShatter` / `NS_ViscousCollapse`；统一 `DefaultSlot` 动画所有权并去重 `PresentLanding` / `PresentImpact` 双响；为 `FVoxelPresentationAtom` 新增 `Sound / SoundAttenuation / bLoopSound` 并经 `UVoxelAudioComponent` 路由（保留体素遮挡 LPF 与混响）。
  - 作者化 9 条 48 kHz 16-bit 单声道干声 WAV（`Art/Audio/Momentum/SW_*.wav`，`gen_momentum_sfx.py` 全项 DSP 自动校验 100% 通过，含试听文件 `Captures/Audio/Momentum/audition_momentum_sfx.wav`），并离线在 `/Game/Voxel/Audio/Momentum/` 生成 `SC_MomentumFX`、`SA_FieldLoop`、`MSP_ScaleFromSpeedEnergy`、`MSS_MomentumImpact`、`MSS_FieldLoop`、9 条原生 `MSPst_*` 预设并绑定至 `DA_PresentationCatalog`（共 43 键，12 条动量音频绑定）；修复 `M_FX_ContactShield` 像素着色器后 WPO 缩放与昼夜曝光（`Exposure = 0.68`），同步 `DA_MagicCatalogV5` 至 `d25f267e...`。
  - 验证：`VoximEditor Win64 Development` 编译 0 错；UE Automation `Voxim.M1.Codec.*` **16/16**、`Voxim.M1.Prediction.*` **43/43**（含 `StationaryStructureSolids`）、`Voxim.Presentation.*` **26/26**（含 `Slice3cAudioAndImpactRouting` & `MomentumSlice3bAtoms`）、`Voxim.Audio.*` **8/8**、`Voxim.Magic.*` **38/38**（仅 `LevelCatalogV5` 因隔离对比主仓 `../ex_mmo_cluster` 摘要而呈预期隔离差异）。
- **2026-12-01（真实 UE5.8 `L_Qinglan` + WSL Hello 53 实机端到端验收）**：
  - **薄盾实体挡人 + 裂纹 + 冷碎裂通行**（`momentum-s3c-shield-block.gif`）：`contact_shield` 经 `M1 collision solid_ops=1`（`logical_delta_m = 0.000000000`）以通透深蓝菱形晶格薄膜呈现；角色直撞被精确挡停在 `x = 21.74 m`（吸收 1.03 kJ 载荷未碎）；石弹二连击碎护盾触发冷青冰晶 `NS_ShieldShatter`（零火光）与 `SolidOp(:remove)`，随后角色顺利穿行。
  - **悬浮形影桥跨 4 m 裂谷 + `contact.pressure` 承重发亮**（`momentum-s3c-bridge-pressure.gif`）：`semblance_bridge`（`4.0 × 0.30 × 1.60 m`）横跨 4 m 裂谷且 `logical_delta_m = 0.000000000`；角色走上桥面平稳悬空站立，服务端实时回报载荷触发 Rule 0（`glow_w: 50 → 1000 W`，桥面亮起金青光辉），走下桥面触发 Rule 1（`glow_w: 1000 → 50 W`）熄回常亮。
  - 临时隔离演示服（`voxim-momentum-s1-demo`、`voxim-momentum-s1-db`、`Saved/Tests/momentum-s1-demo`）已停止并彻底清理。
- **2026-12-02（护盾生成规则、沉地 Bug 修复与圆角六边形符文能量膜升级）**：
  - 修复 [`Semblance.entry/3`](../../../apps/voxel_region/lib/voxel_region/magic/semblance.ex) 在地面微格棱边浮点平票时误选水平面导致护盾下半截沉入地底的缺陷（平票 `≤ 1e-6` 优先取 `+Y` 顶面）。
  - 为带 `cpl.contact` 的静止结构确立通用生成与朝向规则（[`Structures`](../../../apps/voxel_region/lib/voxel_region/world/structures.ex)）：① `anchor.hand` 静止承力结构在施法者正前方安全间距（`max(1.35, 0.60 + facing_half)`）处展开且 `center_y = feet_y + half_y` 贴地不沉地；② P1 轴对齐盒按施法者水平主朝向（±X / ±Z）自动交换 X/Z 半尺寸，确保薄面始终正对前方、宽面横挡身前。
  - 更新 `contact_shield` 预设至修长塔盾人体比例（`anchor.hand`、`0.24 × 2.20 × 1.60 m`，高出 `1.82 m` 角色头顶 38 cm、`total_j = 563.2 kJ`），发布新目录 `ba26001367704cf949e906e2e91a153875aac1e7a28cbb22c29a57e194c9ed05.json` 并同步 `DA_MagicCatalogV5`。
  - 升级通用承力能量膜 `M_FX_ContactShield` 与 `NS_ContactShield`：圆角 SDF 裁剪弱化硬直角盒感、真实六边形蜂巢晶格 + 中心 12 刻度符文法阵环 + 放射锯齿裂纹 + 0.36 s 开盾绽放环；水平桥面自动分化为圆角六边形流光导轨桥面（承重时转为金青辉光）。
  - 验证：WSL `voxel_region` 24/24 通过（含平票不沉地与 ±X/±Z 朝向自动对齐回归）；`L_Qinglan` 实机复录验证 `2.20 m` 修长六边形符文盾在角色正前方精确挡停（`x = 21.67 m`、`logical_delta_m = 0.000000000`）与 `semblance_bridge` 承重发亮。


