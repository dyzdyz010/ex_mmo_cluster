# 动量、接触与角色操作设计

> 状态：**切片 1–3 架构与功能口径已定稿（2026-11-25）；尚未实现；具体数值标定与协议版本号待实施实跑冻结**。日期：2026-11-04（2026-11-25 细化与定稿）。
> 2026-11-30 续作：新增 [§15](#15-动量作为涌现底座2026-11-30-续作已拍板)，按 master `719a9c7f`（Hello 49、魔法 v3 P2、爆发事件）重新对齐基线，把魔法 P4、爆发对动量的需求归到切片上；E1–E6 已于同日全部拍板（风力不进动量系统，推进顺序 1 → 2 → 3 → 3b → 3c → 4b）。§15 不改 §1–14 已定口径；与 §2、§8、§9.4 中 `Semblance` 的旧引用冲突时，以 §15.2 为准。
> 用户确认的方向是「物理因果 + 可控操作」：有质量、单一真实速度、有界驱动、统一接触事实与 Body 后果；2026-11-25 进一步确认探索友好跌落基线、常规跳保留空刹与超速可滑行、空中按住蓄势缓冲、推落单槽犯罪归因，以及角色碰撞三层分离（低速允许重合，不做自动挪位／视觉偏移防瞬移）。
> 本文是动量、接触与角色操作主线的**唯一当前设计入口**；方向与玩法口径确认不等于自动批准文中标记为「推荐候选／待拍板」的数值标定或协议布局。
> 研究证据见[研究稿](2026-11-04-momentum-contact-research.md)；测试正文只维护于 [Voxim Testing](../../../../Voxim/Docs/Testing.md)。

## 1. 目标、路线与非目标

角色受到重力、推拉、反冲和碰撞后，运动与身体后果应有同一条因果链；玩家仍能通过有限能力走、跳、转向和刹车。
质量影响相同冲量造成的速度变化；伤病影响主动能力，不瞬间抹除外界造成的速度。
运动、接触、身体响应与能量来源分别有唯一 owner，客户端只预测运动与呈现，确认态由服务端给出。

- **纯运动学角色**：直接设置位移／目标速度，复用现有预测最容易；原生不提供完整质量／冲量响应，需要应用补齐外力与接触合同，才能形成一致的权威后果。
- **纯动态刚体角色**：质量、接触约束和双向交换较自然；站立、步阶、姿态、多人共同求解与回放的成本更高。
- **有限驱动力的受控角色（已确认方向）**：输入给期望速度，有限驱动改变真实速度；保留角色操作帮助，同时明确其几何与做功边界。

选择第三条，是对用户目标与既有共享固定步核的取舍，不是宣称当前 KCC 已成为动态刚体求解器。
首个闭环限定 Player 本地跌落与静态接触，先证明运动到身体的因果；可独立验收，不以全套世界物理为前置。
非目标包括完整刚体、角动量、布娃娃、绳索、载具、流体 PDE、全局封闭守恒，以及新增通用技能／效果框架。
水、散体、软垫、冰面和移动平台的力学效果均需自己的模型与历史，不能因已有材料或热系统就宣称具备。

## 2. 当前代码真值与必须改变的合同

以下以当前源码为依据（现状，不是已完成的迁移）：

- [共享 movement.rs](../../../../Voxim/Plugins/VoximMovement/Native/src/movement.rs)（`rapier3d-f64 0.35.3`）：
  - `Profile` 含 15 个 `f64`，无惯性质量 `mass_kg`；默认资产为 `speed=8.0 m/s`、`acceleration=20.48 m/s²`、`braking=20.0`、`air_braking=15.0`、`friction=8.0`、`air_control=0.35`、`gravity=9.8`、`jump_speed=7.0`、`step_height=1.0`、`snap_distance=0.2`、`skin=0.01`。
  - `World::step` 有输入时对**全部水平速度**硬限速（L149–150）；转向直接按 `friction*dt` 旋转全部水平速度（L145–146）；空中松键施加 `air_braking=15 m/s²`（L142），会瞬间吞掉击飞惯性。
  - 贴地／撞顶直接清零 `vy`（L153、L210），`move_shape` 回调为空 `|_|{}`（L176），且内嵌 `snap_to_ground`，接触事实完全丢弃；最终水平速度由 `result.translation / dt` 回推（L211），把跨阶／吸附混入物理速度。
- [online.rs](../../../../Voxim/Plugins/VoximMovement/Native/src/online.rs) 与 [ffi.rs](../../../../Voxim/Plugins/VoximMovement/Native/src/ffi.rs)：
  - `query_bounds` 只读旧状态和旧 `Profile`，未包含本步外部冲量预算。
  - `constrain_travel` 越出活动域时停在旧位置并清速度，是运行域保护，没有物理耗散含义，不得产生撞伤。
- [Player](../../../apps/scene_server/lib/scene_server/movement/player.ex)：
  - 已有 `simulation_tick`、`movement_scales`（可靠 `:voxel` 流 + `apply_tick`）、`revive`／`Voxel.Relocate`、三张跨 Scene 移交清单（`@timeline_fields` / `@stream_fields` / `@carried_fields`）、`life_generation`、`Body` 与 `effect_receipts`。
  - 当前 `advance/1` 仅把 `movement_factor` 乘到 `profile.speed`（L1864–1869），尚未按有界驱动力合同运作。
- [MmoPrediction](../../../../Voxim/Source/Voxim/Movement/MmoPrediction.cpp)：
  - 按 `simulation_tick` 锚点回放；`ApplySpeedScale` 与 `Relocate` 已通过 `apply_tick > LastFence.ServerTick` 校验、`Samples` 回溯重放与 `ConfirmAck` 退休形成成熟范式，外力冲量可直接复用同一自然数据流。
- [Body](../../../apps/scene_server/lib/scene_server/body.ex) 与 [ToolAction](../../../apps/scene_server/lib/scene_server/movement/tool_action.ex)：
  - `Body.trauma/3` 已存在（支持 `:head | :torso | :legs` 的 `depth / protein_g / heal_s / heal`），并接入 `trauma_factor` 压低循环与 `Body.Repair.heal/3` 愈合；但 `Body.movement_factor/1` 目前只读 `:frostbite`，未读 `:legs` 外伤，且缺少从物理冲击到伤口的唯一曲线（工具目录目前写死伤口参数）。
- [Semblance](../../../apps/voxel_region/lib/voxel_region/magic/semblance.ex) 与 [Projectiles](../../../apps/voxel_region/lib/voxel_region/world/projectiles.ex)：
  - 拟态仅记录发射初动能 `kinetic_j = ½ m |v₀|²`，重力改变轨迹未更新该动能账；落地或命中人物时剩余 `kinetic_j` 全部转热，无机械冲量与反冲。

## 3. 职责与边界

沿既有公共 API、路由与唯一生产组合根接入，不新增中央 ActionServer 或通用效果框架：

```mermaid
flowchart LR
  I[玩家输入 / NPC 决策] --> P[Player：单目标时间线与状态闭包]
  S[Scene：60 Hz 公共时钟与碰撞历史] --> P
  A[作用源 owner：World / Tool / 未来环境源] -->|冻结身份、许可与预算| P
  P --> K[共享运动核 voxim_movement：有界驱动 / 冲量 / 接触事实]
  K -->|新状态 + 分类接触 + 能量账| P
  P --> B[Body 纯响应：mechanical_impact → 伤口与生理账]
  B --> P
  P -->|OwnerAck / Movement.Impulse / BodyState| C[Voxim 预测与呈现]
  W[VoxelRegion.World：材料、拟态与热账] <-->|冻结收据与回执| A
```

- **Player**：在单目标线性化 `simulation_tick` 上接纳输入与合法作用、调用运动核与 Body、维护待应用冲量队列与一次性回执；客户端和 Gate 不得改写运动真值。
- **共享运动核（`voxim_movement`）**：唯一拥有有界驱动、积分、静态接触提取、接触分类与 `query_bounds`；同一版本编译为服务端 Rustler NIF 与客户端 C FFI。
- **Scene**：拥有公共 60 Hz 时钟、碰撞历史发布与候选成员索引。
- **Body**：唯一拥有「物理冲击 → 机械外伤」响应曲线与生理恢复账；作用源只交物理量，不各自写死伤口。
- **VoxelRegion.World**：拥有 canonical 材料、拟态／弹体能量与热账，不直接修改 Player 速度；跨 owner 交付只通过冻结收据和 `Player.receive_effect/2` 完成。

## 4. 最小合法状态、数据结构与边界 ABI

下列结构体是切片 1–2 的**候选契约规格（未冻结）**；最终实现时须同步更新 Rust、Elixir `MmoContracts`、UE C++ 与 golden fixtures。

### 4.1 运动参数 `Profile`（切片 1）

在现有 15 个 `f64` 基础上新增 **4 个正／非负有限标量**（共 19 个 `f64` + `fixed_hz: 60`）：

| 字段 | 单位 | 推荐候选默认值（人类） | 语义与来源 |
|---|---|---|---|
| `mass_kg` | `kg` (`> 0`) | `74.4` | 角色惯性质量；由移动 Profile 资产独立作者化，参考 Stolwijk 1971 标准人 74.4 kg（与 `Body` 同源口径但不隐式读取热容节点） |
| `ground_slide_friction` | 无量纲 (`≥ 0`) | `0.60` | 贴地超速／滑行时的默认库仑动摩擦系数 $\mu_k$（$\mu_k g \approx 5.88\text{ m/s}^2$）；切片 4 起可由历史材质覆盖 |
| `air_drag_coeff` | `m⁻¹` (`≥ 0`) | `0.0058` | 二次空气阻力系数 $k_{\text{air}} = \frac{\rho C_d A}{2 m}$（取 $\rho=1.225, C_d=1.0, A=0.7\text{ m}^2, m=74.4\text{ kg}$，对应自然终端速度 $\sqrt{g/k_{\text{air}}} \approx 41.1\text{ m/s}$） |
| `max_speed_mps` | `m/s` (`> speed`) | `60.0` | 运行时安全速度上界（单步位移 $\le 1.0\text{ m}$，保障 `query_bounds` 与流送窗口 32 m 安全边距不击穿）；超界时由边界明确限幅／报错并记账，不伪装成撞击 |

- 边界校验（一次完成）：`mass_kg > 0`、`ground_slide_friction >= 0`、`air_drag_coeff >= 0`、`max_speed_mps > speed` 且全部有限；合法状态构造后核内不再重复校验。
- `profile_id` 哈希前缀随新协议升级为 `"voxim-profile-v2\n"`，不覆盖既有 G0 冻结样本。

### 4.2 运动状态 `State`（切片 1 零新增字段）

`State` 保持 `position: [f64; 3]`、`velocity: [f64; 3]`、`grounded: u32`（加 `Session.State` 的 `yaw: u16`）。
- 恒质量平动下，$p = m v$、$J = \Delta p$、$K = \frac{1}{2} m |v|^2$ 均为派生量，不另存可写动量或第二份击退速度。
- 上一步 `grounded` 已足以在核内区分「持续静止支撑」与「新撞击」；切片 1 不增加额外隐式记忆字段，保持 `OwnerAck` 与 `Snapshot` 紧凑。

### 4.3 单步输入与接触输出（Rust 核 / C FFI / NIF）

```rust
/// 单笔已定拍的瞬时外力冲量（切片 2；切片 1 传入空切片）。
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct ImpulseInput {
    pub impulse_ns: [f64; 3], // canonical Y-up，单位 N·s
    pub source_kind: u8,      // 0=环境/通用, 1=工具/近战, 2=弹体/魔法, 3=反冲
    pub _pad: [u8; 7],
}

/// 接触事件分类（唯一真值，不靠位移差反推）。
#[repr(u8)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ContactKind {
    NewImpact = 1,          // 法向接近速度超阈值的新碰撞（可进 Body 响应）
    SustainedSupport = 2,   // 已贴地支撑面上的常规承重（不产生新撞伤）
    Sliding = 3,            // 切向滑移接触（仅参与摩擦耗散）
    GeometricCorrection = 4 // 跨阶、贴地吸附、去穿透（绝不产生撞伤、不改写物理速度）
}

/// 单次接触事实（明确标明来自 KCC 有效冲击估计，不冒称刚体 solver impulse）。
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct ContactFact {
    pub point: [f64; 3],      // 障碍物世界坐标接触点 witness1 (m)
    pub normal: [f64; 3],     // 由障碍物指向角色的单位法线 normal1
    pub local_y: f64,         // 角色胶囊局部接触高度 witness2.y (m)，用于部位映射
    pub approach_mps: f64,    // 碰前法向接近速度 u_n = max(0, -v·n) (m/s)
    pub tangent_mps: f64,     // 碰前切向速度 u_t (m/s)
    pub impulse_n_ns: f64,    // 有效法向冲量估计 (1+e)*m*u_n (N·s)
    pub dissipated_j: f64,    // 本次法向接触耗散能估计 (J)，总和不超过步内实际 ΔK 损失
    pub kind: u8,             // ContactKind
    pub walkable: u8,         // 0/1，是否可站立坡面
    pub _pad: [u8; 6],
}

/// 固定步完整输出；C FFI 侧使用固定上限栈数组（MAX_CONTACTS = 8），零堆分配。
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct StepOutput {
    pub state: State,
    pub pre_contact_velocity: [f64; 3],
    pub impulse_delta_k_j: f64, // 本步所有外部冲量按冻结顺序累计的 ΔK = Σ(v_i·J_i + |J_i|²/2m)
    pub friction_dissipated_j: f64,
    pub contact_count: u32,
    pub contacts: [ContactFact; 8],
}
```

- **单步输入签名**：`step(world, profile, state, input, movement_factor, input_limit, impulses)`。
  `movement_factor`（来自 `Body.movement_factor/1`）和 `input_limit`（来自施法前摇、落地缓冲收势等动作限制）作为显式入参，不再由调用方临时篡改 `Profile.speed`。`Input` 沿用 1 字节动作标志位（bit 0 = `jump`，bit 1 = `brace` 空中蓄势缓冲），不增加输入帧字节数。

## 5. 固定步算法与有界驱动规格

沿用现有 60 Hz（`dt = 1/60 s`）公共时间基准；客户端预测与服务端权威执行完全相同的 Rust 核。

### 5.1 步内冻结顺序

```mermaid
flowchart TD
  S0["1. 步初状态 (pos_0, v_0, grounded_0)"] --> S1["2. 冻结顺序施加瞬时冲量 J_1..J_k<br/>v ← v + J_i/m，逐笔累计 ΔK_i"]
  S1 --> S2["3. 有界驱动 + 摩擦 / 空气阻力 + 重力 + 跳跃<br/>得到扫掠前物理速度 v_pre"]
  S2 --> S3["4. 主物理扫掠 move_shape(v_pre·dt, snap=None)<br/>收集全部 CharacterCollision"]
  S3 --> S4["5. 接触分类与顺序法向投影 → v_post 与 ContactFact[]<br/>（禁止用 translation/dt 覆写 v_post）"]
  S4 --> S5["6. 显式几何帮助：跨阶 step-up & 贴地 snap<br/>仅调整位置与 grounded，标 GeometricCorrection"]
  S5 --> S6["7. 输出 StepOutput → Player 仅对 NewImpact 调用 Body"]
```

1. **瞬时冲量先于本步驱动（冻结顺序，含脚下抓地抗推阈值）**：
   - **贴地抓地抗推阈值 $J_{\text{brace}}$**：当角色处于稳态贴地（`grounded_0 == 1` 且 $|v_h| \le v_{\text{walk}}$）承受水平向外部推力时，脚下静摩擦可抵消不高于 $J_{\text{brace}}$（候选标定：$\mu_s m g \tau_{\text{brace}}$，如普通人类 $\approx 150\text{ N}\cdot\text{s}$，对应约 $2.0\text{ m/s}$ 静抓地门槛；空中归零，切片 4 冰面随材质大幅降低）的小冲量——未破阈值则水平不动、不产生滑移，超过阈值时按超出部分施加；向上抬离地面的分量不受水平抓地抵消。
   - 按 `impulse_seq` 升序逐笔施加有效冲量：
     $$\Delta K_i = v \cdot J_i + \frac{|J_i|^2}{2 m}, \qquad v \leftarrow v + \frac{J_i}{m}$$
   - 若冲量后 $v_y > \epsilon_{\text{liftoff}}$（取 `0.05 m/s`），立即解除本步贴地态（`grounded_eff = 0`），使向上击飞脱离地面约束并免于被地面摩擦锁死。
   - 若冲量后 $|v| > p.\text{max\_speed\_mps}$，按安全速度上界限幅并单独记录 `clamped_by_safety_cap` 观测事件（不伪装为接触撞伤）。
2. **有界驱动与超速保动量（正交投影有界追逐）**：
   - 令有效期望步行上限 $v_{\text{walk}} = p.\text{speed} \cdot f_m$，有效驱动加速度 $a_{\text{drive}} = p.\text{acceleration} \cdot f_m$，有效主动制动 $a_{\text{brake}} = p.\text{braking} \cdot f_m$，输入向量 $\text{axis}$ 已按 `input_limit` 约束且 $|\text{axis}| \le 1$；期望水平速度 $v_{\text{wish}} = \text{axis} \cdot v_{\text{walk}}$。
   - **贴地（`grounded_eff == 1`）**：
     - **A. 无方向输入（$|\text{axis}| = 0$）**：
       - **常规速度区间（$|v_h| \le v_{\text{walk}}$）**：地面库仑摩擦 $a_{\text{fric}} = \mu_k g$ 与松键主动急停 $a_{\text{brake}}$ 共同沿 $-\hat{v}_h$ 刹停（保持现有跟手急停）；
       - **超速滑行区间（$|v_h| > v_{\text{walk}}$，用户 2026-11-25 已定关闭超速自动急停）**：松键仅施加地面动摩擦 $\mu_k g \Delta t$，让玩家可顺势滑行，想更快刹停则主动按反方向键发力。
     - **B. 有方向输入（$|\text{axis}| > 0$，令 $\hat{d} = \text{axis}/|\text{axis}|$，$w = |\text{axis}| \cdot v_{\text{walk}}$）**：
       - 若 $|v_h| > v_{\text{walk}}$（外部超速态），先施加一步被动地面摩擦 $\Delta v_{\text{fric}} = \min(|v_h| - v_{\text{walk}}, \mu_k g \Delta t)$ 沿 $-\hat{v}_h$（记入 `friction_dissipated_j`）。
       - 再计算输入方向投影 $v_\parallel = v_h \cdot \hat{d}$：
         - **当 $v_\parallel \le w$**（常规加速、急停、反向刹车或大角度转向）：
           令误差 $e = v_{\text{wish}} - v_h$，单步允许驱动量 $\Delta v_{\max} = a_{\text{drive}} \Delta t$（反向减速时可取 $\max(a_{\text{drive}}, a_{\text{brake}})\Delta t$），
           $$v_h' = v_h + \text{clamp\_len}(e,\; \Delta v_{\max})$$
         - **当 $v_\parallel > w$**（已在输入方向上超速，例如被正向推飞时仍按住前进键）：
           **顺向驱动为 0**（既不硬裁也不替玩家反向刹车）；仅对垂直分量 $v_\perp = v_h - v_\parallel \hat{d}$ 施加有界横向纠正：
           $$v_h' = v_\parallel \hat{d} + \left(v_\perp - \text{clamp\_len}(v_\perp,\; a_{\text{drive}} \Delta t)\right)$$
       - **无源增速防护证明**：当 $|v_h| > v_{\text{walk}}$ 时，两种分支均保证 $|v_h'| \le |v_h|$——分支一 $v_h'$ 是 $v_h$ 与 $|v_{\text{wish}}| \le v_{\text{walk}} < |v_h|$ 的凸组合，由三角不等式 $|v_h'| < |v_h|$；分支二 $v_\parallel$ 不变而 $|v_\perp|$ 单调不增，故 $|v_h'|^2 = v_\parallel^2 + |v_\perp'|^2 \le |v_h|^2$。由此同时保留外部动量、支持玩家反向刹车与侧向微调，且彻底消除 Quake `PM_Accelerate` 的斜向 strafe-jumping 免费加速漏洞。
   - **空中（`grounded_eff == 0`，用户 2026-11-25 已定分段空刹）**：
     - 全三维施加二次空气阻力：$v \leftarrow v - \text{clamp\_len}(k_{\text{air}} |v| v \Delta t,\; |v|)$。
     - 有方向输入时，水平方向执行同一套正交投影有界追逐，驱动上限缩放为 $\Delta v_{\max,\text{air}} = a_{\text{drive}} \cdot p.\text{air\_control} \cdot \Delta t$。
     - **空中松键（$|\text{axis}| = 0$）**：仅在常规速度区间（$|v_h| \le v_{\text{walk}}$）保留既有 `air_braking` 微调空刹，保证平台跳跃落点好控制；外部击飞超速态（$|v_h| > v_{\text{walk}}$）禁用 `air_braking`，仅靠空气阻力保持完整惯性抛物线（仍允许玩家按方向键空中微调）。
   - **跳跃与重力**：
     - 跳跃仅在 `grounded_eff == 1 && input.jump != 0 && input_limit >= 1.0` 时触发，作为有限竖直起跳冲量 $J_{\text{jump}} = m \cdot (p.\text{jump\_speed} \cdot \sqrt{f_m})$（腿伤同样降低起跳能力，但不清零已有水平速度）；触发后 `grounded_eff = 0`。
     - 空中（含起跳本步）施加重力 $v_y \leftarrow v_y - p.\text{gravity} \cdot \Delta t$。贴地未跳时，若上步已有向下速度则由接触处理，不再强制写 `vy = 0`；常规静置贴地施加以坡面承重验证的极小探针或交由 `move_shape` 分类为 `SustainedSupport`。
3. **主物理扫掠与接触分类**：
   - 调用 `KinematicCharacterController::move_shape` 时置 **`snap_to_ground: None`**、**`autostep: None`**，通过回调收集全部 `CharacterCollision`（含 `hit.normal1`、`hit.witness1`、`hit.witness2`、`hit.time_of_impact`、`hit.status`）。
   - **法线去重与顺序法向投影**（借鉴 Erin Catto Sequential Impulses）：
     - 丢弃初始渗透推出（`status == PenetratingOrWithinTargetDist` 且 $v_{\text{cur}} \cdot n \ge 0$），记为 `GeometricCorrection`。
     - 同一步内法线夹角小于 $2.5^\circ$（$n_a \cdot n_b > 0.999$）的相邻贪心盒接缝合并为同一有效接触面，防止跨越 chunk/box 接缝重复计伤。
     - 对有效接触集迭代 3 轮法向投影（切片 1 静态刚性表面恢复系数 $e = 0$）：
       $$u_{n,k} = \max(0,\; -v_{\text{post}} \cdot n_k), \qquad v_{\text{post}} \leftarrow v_{\text{post}} + (1 + e) u_{n,k} n_k$$
     - 接触分类：
       - `SustainedSupport`：`grounded_0 == 1 && walkable && u_n <= g * dt + 0.05`（约 `0.213 m/s`，静置承重，不计撞伤）；
       - `Sliding`：非 `SustainedSupport` 且 $u_n \le 0.25\text{ m/s}$；
       - `NewImpact`：非 `SustainedSupport` 且 $u_n > 0.25\text{ m/s}$。
     - **步内耗散能量封顶**：单步所有接触的 `dissipated_j` 按各自 $u_{n,k}^2$ 比例缩放，确保 $\sum_k E_{\text{dissipated},k} \le \max\!\left(0,\; \frac{1}{2} m (|v_{\text{pre}}|^2 - |v_{\text{post}}|^2)\right)$，绝不因多点夹角接触凭空多算能量。
4. **几何帮助与物理速度分离**：
   - 跨阶（现有显式上扫-平移-下扫）与贴地吸附（当 `grounded_0 == 1 && input.jump == 0 && v_post.y <= 0` 时显式向下扫掠至 `snap_distance`）均在主扫掠之后独立执行，结果只更新 `position` 与 `grounded`，记为 `GeometricCorrection`，**不改写 `v_post`，不产生 `NewImpact`**。
   - 跨阶做功边界：明确归类为受控角色操作帮助（非物理几何修正）；约束不得赋予正向 $v_y$、不得在空中触发、不得绕过墙体或制造假伤。若未来接入体力／代谢消耗，可在跨阶成功分支按 $m g \Delta h$ 记账，切片 1 不先建体力系统。

### 5.2 手算验证小例（验证核心不变量）

取标准参数：$m = 74.4\text{ kg}$、$v_{\text{walk}} = 8.0\text{ m/s}$、$a_{\text{drive}} = 20.48\text{ m/s}^2$、$\mu_k = 0.6$、$g = 9.8\text{ m/s}^2$、$\Delta t = 1/60\text{ s}$（单步 $\Delta v_{\max} = 0.3413\text{ m/s}$，$\mu_k g \Delta t = 0.0980\text{ m/s}$）：

1. **不同质量对同一冲量**：施加 $J = (744, 0, 0)\text{ N}\cdot\text{s}$ → $74.4\text{ kg}$ 角色 $\Delta v = +10.0\text{ m/s}$；$148.8\text{ kg}$ 重型角色 $\Delta v = +5.0\text{ m/s}$。
2. **已有速度下的动能增量**：$v_0 = (6, 0, 0)$，施加 $J = (744, 0, 0)$ → $v_1 = (16, 0, 0)$，$\Delta K = v_0 \cdot J + \frac{|J|^2}{2m} = 4464 + 3720 = 8184\text{ J} = \frac{1}{2}(74.4)(16^2 - 6^2)$；若反向施加 $J = (-744, 0, 0)$ → $v_1 = (-4, 0, 0)$，$\Delta K = -4464 + 3720 = -744\text{ J}$（动能净降）。
3. **超速按住前进不被硬裁、不免费加速**：$v_h = (15, 0, 0)$ 贴地按住前进 $\hat{d}=(1,0,0)$ → 顺向驱动为 0，仅摩擦衰减 $0.098\text{ m/s}$ 得 $v_h' = (14.902, 0, 0)$；按住侧向 $\hat{d}=(0,0,1)$ → 摩擦后 $(14.902,0,0)$ 朝 $(0,0,8)$ 推进 $0.3413\text{ m/s}$ 得 $(14.601, 0, 0.161)$，速率 $14.602 < 14.902$（光滑转向且无能量增益）。
4. **腿伤不消除外力惯性**：$f_m = 0.5$ 时 $v_{\text{walk}} = 4.0\text{ m/s}$、$a_{\text{drive}} = 10.24\text{ m/s}^2$；被推至 $15\text{ m/s}$ 后单步反向刹车仅为健康时的一半（更难刹住），而非瞬间降到 $4\text{ m/s}$。

## 6. 查询域与高速运动

`query_bounds` 必须与固定步共享同一份速度预算，唯一实现留在 `online.rs`：

```rust
pub fn query_bounds(p: &Profile, s: State, impulse_dv_bound: f64) -> Aabb {
    let v0 = (s.velocity[0].powi(2) + s.velocity[1].powi(2) + s.velocity[2].powi(2)).sqrt();
    let v_after_impulse = (v0 + impulse_dv_bound.max(0.0)).min(p.max_speed_mps);
    let dv_step = p.acceleration.abs() * FIXED_DT
        + p.gravity.abs() * FIXED_DT
        + p.jump_speed.abs();
    let max_speed = (v_after_impulse + dv_step).min(p.max_speed_mps);
    let d = max_speed * FIXED_DT + p.step_height + p.snap_distance + 4.0 * p.skin;
    // 以完整 XYZ [radius+d, half_height+d, radius+d] 构造 AABB
}
```

- 在 `Player.advance/1` 与 `MmoPrediction::Step` 中，先取出该 `tick` 的待应用冲量并计算 `impulse_dv_bound = Σ |J_i| / m`，再调用 `query_bounds` 检查域覆盖。
- 极端速度下（`max_speed_mps = 60.0 m/s`），单步包络扩幅 $d \approx 1.0 + 1.0 + 0.2 + 0.04 = 2.24\text{ m}$，完整覆盖 XYZ 方向高速坠落与击飞，且远小于流送窗口 32 m 安全余量。
- 缺失历史、越出 `domain.bounds` 或 `travel` 越界仍走既有显式失败（`UnsupportedRange` / `constrain_travel`），且**明确不产生任何 `NewImpact` 撞伤或耗散账**。

## 7. 接触、跌落与 Body 外伤响应（切片 1 核心）

### 7.1 部位映射规则

在静态环境碰撞中，由 `ContactFact` 的法线 $n$（障碍物指向角色）与胶囊局部接触高度 $y_{\text{loc}}$（胶囊中心为 0，脚底为 $-h$，头顶为 $+h$）确定唯一部位：

| 条件 | 映射部位 | 典型场景 |
|---|---|---|
| $n_y \ge \cos(p.\text{slope\_radians})$ 或 $y_{\text{loc}} \le -(p.\text{half\_height} - p.\text{radius})$ | `:legs` | 垂直／斜坡着地、高处跌落 |
| $n_y \le -0.5$ 或 $y_{\text{loc}} \ge +(p.\text{half\_height} - p.\text{radius})$ | `:head` | 高速向上撞顶 |
| 其余情形 | `:torso` | 高速横撞墙面／柱体 |

### 7.2 唯一机械外伤响应曲线 `Body.mechanical_impact/2`

依据生物力学（Robinovitch 落体肌肉屈膝缓冲、Yoganandan 胫骨轴向骨折 $7.5\text{–}11.3\text{ kN}$、成人 3 m / $7.7\text{ m/s}$ ≈ $2.2\text{–}2.4\text{ kJ}$ 创伤分诊线）及本项目当前移动基线（平地起跳速度 `jump_speed = 7.0 m/s`、常态跑速 `speed = 8.0 m/s`），所有机械冲击（环境撞击、工具打击、弹体机械撞击）统一经 `Body.mechanical_impact/2` 转为 `Body.trauma/3`：

1. **无伤安全阈值（硬不变量：正常平地跳、一层矮台与正常跑撞墙绝对 0 伤；用户 2026-11-25 确认偏探索友好基线）**：
   - 推荐候选安全接近速度 $u_{\text{safe}}$：
     - `:legs` = **`9.0 m/s`**（高于平地跳跃落地 $7.0\text{ m/s}$ 及一层房顶／约 `4.1 m` 跌落；自由落体约 `4.2 m` 起才开始出现轻伤）；
     - `:torso` = **`9.0 m/s`**（严格高于常态跑速 $8.0\text{ m/s}$，正常跑撞墙 0 伤；仅外部击飞／高速撞墙受伤）；
     - `:head` = **`8.0 m/s`**（高于正常跳跃触顶 $7.0\text{ m/s}$；高速上抛撞顶受伤）。
2. **有效损伤能量、停止距离与「空中按住蓄势缓冲」（Hold-to-Brace，用户 2026-11-25 已定）**：
   - 对钝性环境碰撞（`contact_kind: :blunt`）：
     $$E_{\text{eff}} = \max\!\left(0,\; E_{\text{dissipated}} - \frac{1}{2} m u_{\text{safe}}(\text{part})^2\right) \cdot \frac{d_{\text{part}}}{k_{\text{brace}} \cdot d_{\text{part}} + d_{\text{surface}}}$$
     其中 $d_{\text{part}}$ 为部位固有缓冲参考距离（切片 1 刚性表面 $d_{\text{surface}} = 0$；切片 4 软垫／积雪／水体赋予 $d_{\text{surface}} > 0$，自然按功-能定理 $F \propto E/d$ 衰减冲击）。
   - **空中按住蓄势缓冲**：玩家下落期间只需提前按住缓冲键（输入帧 1 bit `brace`，提前 8 tick 随常规移动帧送达，抗 100–150 ms 网络延迟且零额外服端查询／定时器）。触地产生 `:legs` 的 `NewImpact` 且该步 `brace == 1` 时，取 $k_{\text{brace}} = 1.8$（屈膝／前滚拉长停止距离），自然将中高度摔伤卸为无伤或轻伤，极高悬崖仍会重伤；防无脑常按机制为：按住缓冲键平时处于慢走／蹲姿（低 `input_limit`），且成功触发缓冲落地后给予短暂收势限速（候选 `0.35 s`）。
   - 对锐器／工具直接输入（`Combat-Action-Design.md §1.1` 第 1 步）：工具目录提供 `{energy_j, impulse_ns, contact_kind: :sharp | :blunt}`，其中 `:sharp` 因接触面积极小按应力集中系数 $k_{\text{sharp}}$（标定使既有工具伤口与当前手写表等价）进入同一曲线。
3. **饱和伤势映射（Hill 曲线，探索友好试调候选，待实跑标定）**：
   - 令半饱和能量 $E_{50}$（候选：`:legs = 5500 J`、`:torso = 4000 J`、`:head = 2400 J`）、陡度指数 $\gamma = 1.5$、部位最大单次深度 $d_{\max} = 0.98$：
     $$s = \frac{(E_{\text{eff}} / E_{50})^\gamma}{1 + (E_{\text{eff}} / E_{50})^\gamma} \in [0, 1)$$
     $$\text{depth} = d_{\max} \cdot s, \qquad \text{protein\_g} = 1.0 + 24.0 \cdot s, \qquad \text{heal\_s} = 30.0 + 1170.0 \cdot s$$
   - 仅当 $E_{\text{eff}} > 0$ 且 $\text{depth} \ge 0.02$ 时才调用 `Body.trauma(body, part, %{depth, protein_g, heal_s})`；修复时长落入既有 `[30 s, 1800 s]` 区间，蛋白与合成能沿 `Body.Repair.heal/3` 同账结算。

**探索友好手算标定表（$m = 74.4\text{ kg}$，刚性平地垂直跌落 `:legs`，$u_{\text{safe}} = 9.0\text{ m/s}$，$E_{50} = 5500\text{ J}$，$\gamma = 1.5$，$d_{\max} = 0.98$，含空阻 $k_{\text{air}}=0.0058\text{ m}^{-1}$；缓冲按 $k_{\text{brace}}=1.8$）**：

| 跌落高度 $h$ | 触地速 $u_n$（含空阻 / 无阻） | 普通落地 `depth` / 满态生命 | 普通落地 `protein_g` / `heal_s` | 蓄势缓冲 `depth` / 生命 | 预期体感 |
|---|---|---|---|---|---|
| $2.5\text{ m}$（平地跳） | $6.95 / 7.00\text{ m/s}$ | `0` / `100` | 无伤 | `0` / `100` | 零假伤 |
| $4.0\text{ m}$（一层矮台） | $8.75 / 8.85\text{ m/s}$ | `0` / `100` | 无伤 | `0` / `100` | 零假伤 |
| $6.0\text{ m}$（二层檐） | $10.66 / 10.84\text{ m/s}$ | `0.092` / `91` | `3.3 g / 140 s` | `0.040` / `96` | 轻度扭挫，缓冲几乎无碍 |
| $10.0\text{ m}$（高台） | $13.60 / 14.00\text{ m/s}$ | `0.364` / `64` | `9.9 g / 464 s` | `0.193` / `81` | 中度腿伤，缓冲显著减伤 |
| $15.0\text{ m}$（高塔） | $16.43 / 17.15\text{ m/s}$ | `0.579` / `42` | `15.2 g / 721 s` | `0.367` / `63` | 中重伤明显跛行 |
| $20.0\text{ m}$（高崖） | $18.70 / 19.80\text{ m/s}$ | `0.696` / `30` | `18.0 g / 861 s` | `0.494` / `51` | 重伤，仍可及时脱险恢复 |
| $35.0\text{ m}$（深谷） | $23.74 / 26.19\text{ m/s}$ | `0.838` / `16` | `21.5 g / 1030 s` | `0.695` / `30` | 危重伤 |
| $50.0\text{ m+}$（绝壁） | $\ge 27.27\text{ m/s}$ | `0.887+` / `≤ 11`（~55 m 进 `:dying`） | `22.7 g / 1088 s` | `0.781+` / `≤ 22` | 绝壁坠崖进入濒死抢救窗 |

> 注：同一步内对同一部位若产生多个微弱接触，先按有效法向耗散合并后调用一次 `Body.mechanical_impact/2`；客户端回放轨迹**绝不**调用 Body。

### 7.3 腿伤对主动驱动能力的反作用

`Body.movement_factor/1` 扩展为同时消费 `:frostbite` 与 `:legs` 机械外伤：
- 腿伤系数 $f_{\text{legs}} = 1.0 - 0.65 \cdot \text{depth}_{\text{legs}} \cdot (1 - \text{heal}_{\text{legs}})$（最重腿伤仍保留 $\ge 0.35$ 爬行／挪动能力，随真实蛋白修复进度平滑恢复）；
- 综合移动能力系数 $f_m = \max(0.25,\; \min(f_{\text{frost}},\; f_{\text{legs}}))$；
- 仍沿用既有 `Movement.SpeedScale`（`apply_tick` 可靠流）同步给客户端预测，但核内语义改为缩放**期望步速、驱动／制动力上限与起跳能力**，不乘小已有惯性速度。

## 8. 能量分配与做功边界（含切片 3 弹体与魔法 P4 接缝）

一次接触只有一份能量分配，禁止热、击退、伤口各自全额重复记账：

1. **静态环境碰撞（切片 1）**：静态体素作为模型外部动量库（$1/m_b = 0$）；角色损失的法向动能 $\Delta K_n = \frac{1}{2} m u_n^2 (1 - e^2)$ 是唯一耗散总额，其中组织吸收仅作为伤口响应的输入代理，不额外再计一笔能源。
2. **跨 owner 弹体／拟态碰撞（切片 3，替换 `Semblance` 单一转热出口）**：
   - **补全弹体实时动能账**：飞行中重力对质量为 $m_p$ 的拟态做功 $W_g = -m_p g (y_1 - y_0)$，实时速度 $v_p(t) = v_0 - g t \hat{y}$，碰撞瞬时动能 $K_p(t) = \frac{1}{2} m_p |v_p(t)|^2 = K_p(0) + W_g$；重力功作为单独源项记入 World 能量账（`semblance_gravity_work_j`），不再用发射初动能替代碰撞动能。
   - **非弹性接触（〈触散〉 $e = 0$）的唯一分账**：
     给定弹体 $(m_p, v_p)$ 与目标角色 $(m_c, v_c)$、接触单位方向 $\hat{d}$（由弹体指向目标，取相对速度方向或球心连线），有效质量 $m_{\text{eff}} = \frac{m_p m_c}{m_p + m_c}$，相对接近速度 $u_n = \max(0,\; (v_p - v_c) \cdot \hat{d})$：
     - 交付冲量：$J = m_{\text{eff}} u_n \hat{d}$（标量极限：$m_p \ll m_c$ 时 $J \approx m_p u_n \hat{d}$）；
     - 目标动能变化：$\Delta K_{\text{target}} = v_c \cdot J + \frac{|J|^2}{2 m_c}$；
     - 碰撞机械耗散（质心系损失）：$E_{\text{mech\_loss}} = \frac{1}{2} m_{\text{eff}} u_n^2$；
     - **分账守恒**：
       $$K_p(t) + K_c(t) = K_{\text{target,post}} + K_{\text{rem,p}} + E_{\text{mech\_loss}}$$
       其中〈触散〉拟态散解后无独立残留速度（$K_{\text{rem,p}} = 0$ 归入耗散），总碰撞耗散机械能按固定分配比拆为：
       - 进入目标 Body 机械外伤曲线的有效冲击输入（$\{u_n, E_{\text{mech\_loss}}, \text{part}\}$）；
       - 最终全部耗散为热量 $Q_{\text{mech\_heat}}$（机械变形耗散最终成为热，因此进入热账的总热 = 拟态显热 + 未用发光预算 + $Q_{\text{mech\_heat}}$，**不再把已经转给目标动能的 $\Delta K_{\text{target}}$ 重复计作热量**！）。
     - 若目标迎面高速撞向弹体导致 $\Delta K_{\text{target}} < 0$（目标自身动能也被弹体消耗），该额外损失归入 $E_{\text{mech\_loss}}$，账目仍严格闭合。
3. **魔法 P4 反冲与推力接缝**：
   - `act.throw` 赋予有质量拟态初动量 $p_0 = m_p v_0$ 时，施法者承受反冲 $J_{\text{recoil}} = -m_p v_0$，与拟态创建在同一 World 施放提交中冻结，并经 `Player.receive_effect/2` 投递给施法者；推力法术（`push`）按同样 `Movement.Impulse` 契约冻结供能预算并投递，悬停维持损耗、抬升 $mgh$ 与场源废热各自独立分账。

## 9. 联网、回放、协议与跨 Owner 结算（切片 2 & 3 核心）

### 9.1 单目标外力自然数据流（复用现有 `:voxel` 可靠时间线）

不新建第二条时间线；`Movement.Impulse` 与既有 `Movement.SpeedScale`、`Voxel.Relocate` 共用同一条可靠 `:voxel` 流，并严格在覆盖该 `apply_tick` 的 `TimelineFence` 之前下发：

```mermaid
sequenceDiagram
  participant Source as 作用源 owner (World / Tool)
  participant Player as 目标 Player
  participant Kernel as 共享运动核
  participant Body as Body 纯响应
  participant Client as Voxim MmoPrediction

  Source->>Player: receive_effect(%{key, target, life, impulse_ns, thermal_j, mechanical})
  Player->>Player: 1. 查 effect_receipts（幂等）<br/>2. 验 identity / life / status / Harm.permitted?<br/>3. 定拍 apply_tick = max(sim_tick+1, req_tick), 分配 impulse_seq
  Player-->>Client: 可靠 :voxel 流发出 Movement.Impulse(apply_tick, impulse_seq, J)
  Note over Player,Client: 到达 apply_tick 时（advance / Step）：
  Player->>Kernel: step(..., impulses_at_tick)
  Kernel-->>Player: StepOutput(state, contacts, impulse_delta_k_j)
  Player->>Body: mechanical_impact(NewImpact) + absorb_heat(thermal_j)
  Body-->>Player: 新 Body 状态
  Player->>Player: 写入已完成 effect_receipts + persist_body
  Player-->>Source: 返回原收据 {:ok, receipt}
  Player-->>Client: TimelineFence + OwnerAck + BodyState
  Client->>Kernel: 锚点回放经过 apply_tick 时复用同一 Impulse（永不写 Body）
```

### 9.2 新增消息与协议演化策略

- **不提前抢占 Hello 版本号**：当前仓库分支已存在 Hello 44/45；切片 1 与切片 2 落地时各自在当时的主线版本上递增并冻结对应 golden 样本，保持 G0 31 个冻结样本字节零改动。
- **切片 1 线格式变更**：
  - `Session.Profile` 增加 4 个 `f64`（`mass_kg`, `ground_slide_friction`, `air_drag_coeff`, `max_speed_mps`），总长从 122 B 增至 154 B；
  - `Movement.InputFrame` 原 `jump_pressed: :bool`（1 字节）复用为 `action_flags: :u8`（bit 0 = `jump`，bit 1 = `brace`，其余保留位须为 0，**零新增字节**）；
  - `Session.State`、`Movement.OwnerAck`、`Movement.SpeedScale` **线格式不变**。
- **切片 2 线格式变更**：
  - `Movement.Codec`（domain 2）新增 **kind 5 `Movement.Impulse`**：
    `[identity: :identity, apply_tick: :u64, impulse_seq: :u64, impulse_ns: :vec3, source_kind: :u8]`（共 65 B 载荷）。
  - 边界一次校验（`accept_m1`）：`apply_tick > 0`、`impulse_seq > 0`、`impulse_ns` 三分量有限且 $|J| > 0$、`source_kind in 0..3`。
  - `Voxel.Relocate`（按需）增加 `flags: u8`（bit 0 = 清除待应用冲量，默认 1；bit 1 = 保留现有速度，默认 0），向后兼容语义清晰。

### 9.3 客户端预测回放、迟到／超窗与退休规则

直接沿用 `MmoPrediction.cpp` 中 `SpeedScales` 的已验证不变量：

1. **接纳与顺序门禁**：
   - 客户端 `ApplyImpulse(Impulse)` 要求 `Impulse.ApplyTick > LastFence.ServerTick` 且 `Impulse.ImpulseSeq > LastImpulseSeq`（同 tick 多笔按 `ImpulseSeq` 严格递增）。
   - 若违反（服务端乱序或迟到越过已确认 fence），显式调用 `End(EMmoSessionEndReason::ProtocolViolation)`，**禁止静默丢弃或回写已确认历史**。
2. **回放与幂等分离**：
   - 若 `Impulse.ApplyTick <= CurrentTick`，从 `Samples` 定位 `ApplyTick - 1` 的状态锚点调用 `ReplayAfter`；若该历史样本已退休导致找不到锚点，显式报 `HistoryUnavailable`。
   - 后续 `ApplyCollision` / `ApplyAck` 触发多次回放经过 `ApplyTick` 时，同一 `Impulse` 重复参与运动核积分，但客户端永不修改 Body。
3. **统一退休**：
   - `AppliedImpulses` 与 `SpeedScales`、`Samples`、`History` 共用同一确认锚点：仅在 `ConfirmAck(Ack)` 确认 `Ack.SimulationTick` 后，才删除 `ApplyTick <= Ack.SimulationTick` 的条目；绝不在输入 ACK 前提前删除。
4. **服务端定拍**：
   - 服务端 `Player` 接纳外力时恒定 `apply_tick = max(state.simulation_tick + 1, requested_apply_tick)`，天然杜绝服务端迟到修改已结算 tick。

### 9.4 跨 Owner 弹体结算合同（切片 3）

沿用 `VoxelRegion.World.Projectiles` 既有的 `impact_delivery` 持久冻结模式，不伪造跨进程原子事务：

1. **World 侧冻结**：弹体扫掠命中目标人物（捕获 `target.id / identity / life_generation / position / velocity`）后，按 §8 一次算好并持久冻结 `impact_delivery = %{key, actor, target, impulse_ns, mechanical_j, thermal_j, gravity_work_j, position}`；冻结期间不再冷却、不再允许驱散、不再重新求交。
2. **异步投递与 OTP 延迟单次终态回复（无二段中间态）**：后台任务经 `WorldServer.Movement.character_owner/1` 路由到当前 owner 并调用 `Player.receive_effect/2`（多目标 AoE 并行投递，不串行等待）：
   - 目标离线或移交中 → `{:retry, :target_unavailable}`，World 保持原冻结记录 50 ms 后重投；
   - 目标合法接纳 → `Player` 将冲量与调用方 `from` 挂入 `pending_impulses` 后以 `{:noreply, state}` 返回（**不阻塞 `Player` 进程与 `World` 主循环**）；到达 `apply_tick`（通常 1 拍 $\le 17\text{ ms}$）结算完成后，写入持久化 `effect_receipts` 并一次 `GenServer.reply(from, {:ok, receipt})` 返回真实最终结果；
   - 若在等待 `apply_tick` 的 1 拍间隙内发生死亡／复活 → 立即回 `{:error, :target_dead}`；发生移交封口 → 立即回 `{:retry, :target_unavailable}` 交由 World 重投新 owner；从而彻底消除“已回复接纳但未生效”的跨进程能量对账漏洞；
   - 目标因旧生命／死亡／禁伤显式拒绝 → World 将冻结记录中的全部剩余能量释放到环境并记 `projectile_rejected_j`，随后以 `live: 2` 终结，不改绑新生命。
3. **重投幂等**：World 崩溃恢复后重投同一 `key`，Player 先查 `effect_receipts` 直接返回原结果，既不二次施加冲量，也不二次扣伤或吸热。

## 10. 生命周期、移交与恢复

```mermaid
stateDiagram-v2
  [*] --> 待基线
  待基线 --> 可推进: 权威历史与完整锚点就绪
  可推进 --> 可推进: 有序固定步 / 一次性接纳
  可推进 --> 移交封口: 取得一致 cut
  移交封口 --> 新Owner: state + pending_impulses + impulse_seq + effect_receipts 同 cut
  新Owner --> 可推进: 合法导入后续推
  可推进 --> 重定位: 复活或传送
  重定位 --> 可推进: 新锚点与显式清理规则
  可推进 --> 显式失败: 历史缺失或协议顺序违例
```

- **跨 Scene 移交**：`pending_impulses` 与 `impulse_seq` 加入 `Player` 的 `@carried_fields`（唯一字段清单 SSOT），与 `state`、`movement_scales`、`body`、`effect_receipts` 同 cut 导出与导入；旧 owner 封口（`:sealed`）后不再接纳或推进。
- **待应用状态 vs 已完成回执**：
  - `pending_impulses` 绑定 `life_generation`，仅表示「已接纳待在 `apply_tick` 执行」，不是已造成损伤的 Body 收据。
  - **复活**：角色死亡并复活为 `life_generation + 1` 时，旧生命尚未执行的 `pending_impulses` 全部转为稳定未应用终态 `{:cancelled, :target_revived}` 写入 `effect_receipts` 并清空队列；新生命速度归零、无旧冲量残留。旧 `key` 重投直接命中该稳定终态返回，不施加 $\Delta v$、不伪造 Body 伤；已完成的历史回执跨复活保留，重投仍返回原收据。
- **传送（`Relocate`）**：
  - 复活重定位与传送信标（`beacon_travel`）：清零速度、清除待应用冲量（`flags = 0x01`）；
  - 未来动量守恒传送门：显式置 `flags = 0x02`（保留速度、按策略平移／旋转速度向量），并在 `Relocate` 锚点下发新状态；重定位本身不生成撞击。
- **崩溃恢复边界**：当前 `Body.Snapshot`（v3）仅持久化身体、待吸收热与 `effect_receipts`，不持久化实时运动状态与 `pending_impulses`；本设计显式不承诺进程崩溃后的动量连续性，但守住「已入账收据不重扣」。收据表长期增长的窗口退休策略另随持久化专项统一处理，不在本次另造泛用日志。

## 11. 材料历史与归因边界

### 11.1 表面响应历史（切片 4 前置合同）

- 现状：`CollisionSource` 只把材质投影为 occupancy，`MmoCollisionHistory` 只保存 occupancy／domain，`blocking_hash` 只摘要 ID／blocks／supports；同阻挡换料（如石砖换成冰面或草垛）会使提交 `N` 改变而碰撞修订 `R` 不变。
- **切片 1–3**：统一采用 `Profile` 固定刚性表面模型（$\mu_k = p.\text{ground\_slide\_friction}$、$e = 0$、$d_{\text{surface}} = 0$），不向当前 World 查询材质。
- **切片 4 扩展合同（不静默改写现有 `R` 语义）**：
  - 保持现有 `R` 仅代表 occupancy 修订；新增独立的表面响应目录摘要 `surface_hash`（含每材质 `friction`、`restitution`、`stop_dist_m`）纳入 `profile_id`；
  - 随 `CollisionApplied` 或独立历史通道按 `apply_tick` 携带变化格的轻量表面响应 ID（可按材质类量化为 `u8` 索引），随 `MmoCollisionHistory` 按同一确认锚点退休；回放只读历史表面修订，绝不回查当前 World。

### 11.2 角色间碰撞三层分离与归因边界（用户 2026-11-25 已定）

#### 角色碰撞三层分离（防城门堵死、防蹭崖、零表现瞬移）

1. **地形硬碰撞层（仅静态世界／受权实体拟态墙）**：活体角色**绝不**作为硬阻挡墙体进入其他角色的 `move_shape`；静态方块／拟态墙由既有地块与城区保护规则防止堵门，活体角色在城门口再多也堵不死路。
2. **命中／交互判定层**：仅提供角色权威胶囊供射线、近战与投射物查询，不阻挡移动。
3. **高冲量角色撞击层（离散事件，非持续硬墙）**：
   - **日常低速（常规走跑，相对接近速度 $\le 10\text{ m/s}$）**：允许直接穿行与重合；**不做自动挪位、不做客户端视觉微偏移**，避免任何类似瞬移／拉扯的观感，画面位置与服务端权威位置保持 100% 一致；
   - **高速失控飞人（相对接近速度 $> 10\text{ m/s}$）或主动冲锋撞击**：由服务端按“人形投射物”短段扫掠周边角色，触发**一次性离散动量交换与躯干撞伤**（按质量比分配动量，附 `0.25 s` 同对象防连环冷却），撞完仍不互为硬墙，窄门内撞击也不会卡死；城区内对无辜者仍由 `Harm` 拦截。

#### 许可与推落犯罪归因（单槽动量归因标签）

完全继承 [Combat-Action-Design §1.1、§5.3](../../../../Voxim/Docs/Combat-Action-Design.md) 与 [Factions](../../../../Voxim/Docs/Factions.md)：
- 环境跌落／撞墙（无角色来源）不进 `Harm` 战斗范围门禁；可归因于角色的直接推力、工具冲击、弹体、冲锋撞击与已有持续源必须经唯一许可 owner `Harm.permitted?/3` 裁决（城区直接拦截推人）。
- **推人下悬崖／撞墙犯罪归因（单槽标签，零图遍历）**：
  - 当角色来源冲量对目标 B 造成有效失控（$|\Delta v| \ge 3.0\text{ m/s}$ 或击飞离地）时，B 仅保留单槽字段 `last_pushed_by = %{source_cid, source_life, action_key, pushed_tick}`（随 `@carried_fields` 跨 Scene 移交）；
  - 标签有效期内发生二次撞墙伤／坠落伤／死亡，向犯罪与卫兵系统（`Factions`）附带 `attributed_source = last_pushed_by`，按非法伤人／致死追责；
  - **防碰瓷自动清除条件**（满足任一条立即清空）：① 稳定贴地且 $|v_h| \le v_{\text{walk}}$ 持续 `1.5 s`；② 落地后玩家主动按跳跃键；③ 连续追踪超过 `10 s`；④ 复活／重定位（被第三方再次猛推则覆盖为后者）。
- 驾驶者下车后载具作用按既定决议算环境，不因动量系统追溯原驾驶者。

## 12. 系统互动与玩家／NPC 共用

- **Body 伤病 → 运动能力**：`:legs` 机械外伤与 `:frostbite` 共同派生 `movement_factor`，按有界驱动缩放步速、加速／刹车与起跳，保持惯性（受伤跛行且更难刹住被推速度）。
- **工具／魔法 P4 → 冲量**：工具重击、火球／石弹、投掷反冲、定向推力均通过同一 `Player.receive_effect/2` 投递 `Movement.Impulse`，不另造第二套击退速度。
- **玩家与 NPC 共用**：NPC 的 `Player` 进程与玩家使用完全相同的运动核、`pending_impulses` 与 `Body.mechanical_impact/2`；NPC 行为树／决策只产生输入并观察真实速度与撞击结果，不复制 NPC 专用击退逻辑。
- **爆炸（后续）**：在切片 2 之上增加有总能量预算、距离衰减与体素遮挡的径向冲量源，多目标总冲量／总能量受单源预算约束，无需先做气体 PDE。
- **风场／悬浮／水／散体（切片 4）**：持续力源由各自 owner 维护有效区间、供能与取消；每步作为可重放持续力参数进入核内积分，不把热接触或 occupancy 冒充流体阻力／浮力。
- **动态平台／落石／载具／绳索（切片 5）**：需要岛级共同求解 owner、反作用力与角动量，不在切片 1–4 提前预建抽象。

## 13. 分阶段交付、观测与最小充分验收

严格遵守 [Voxim Testing](../../../../Voxim/Docs/Testing.md)（按变更契约选最小充分测试层次，改前红、改后绿；服务端仅在 Linux／WSL 运行）。

### 13.1 交付切片顺序

| 切片 | 范围与核心交付 | 前置依赖 | 独立可验收目标 |
|---|---|---|---|
| **切片 1：本地跌落、静态接触与唯一外伤曲线闭环** | 扩展 `Profile`（+4 字段）、`InputFrame` 复用 `action_flags`（含 `brace`）与 `StepOutput`；实现正交投影有界追逐、分段空刹、超速纯摩擦滑行、分离 snap/step-up、Rapier 接触提取分类、新版 `query_bounds`；实现 `Body.mechanical_impact/2`、空中按住蓄势缓冲与 `:legs` 进 `movement_factor`；**同步将工具目录一次迁至 `{energy_j, impulse_ns, contact_kind}` 并切入同一外伤曲线**；双端同步新协议版本与 golden | 无（不依赖弹体、材料历史或刚体） | 正常走跳与跑撞墙零假伤；高处跌落按速度产生腿伤与跛行，空中按住缓冲有效减伤；工具打人经唯一曲线保持既有伤害；外力超速测试中按方向键不裁剪高速 |
| **切片 2：单目标外力与回放** | 新增 `Movement.Impulse`（可靠 `:voxel` 流）、`Player` 待冲量队列与定拍、`MmoPrediction` 回放与 `ConfirmAck` 退休、移交 `@carried_fields` 与复活取消旧生命待事件；接入首个真实作用入口（如测试推力或工具重击） | 切片 1 | 双端一致的受击击退＋二次撞墙伤；重复／迟到／移交／复活反例全过；多次回放不重复扣伤 |
| **切片 3：跨 owner 弹体与魔法 P4 统一能量** | 补 `Semblance` 重力功账；替换落地／命中全转热出口为唯一接触分账；接入 `Projectiles` 冻结收据投递冲量与拒绝回落；接通 `act.throw` 反冲 | 切片 2 | 弹体命中移动人物同时产生守恒击退、机械伤与热伤；热＋动能＋耗散账闭合；目标死／离场／重启重投均正确 |
| **切片 4：表面响应历史与持续力** | 扩展历史表面响应参数（解决换料 N 变 R 不变）；接入风场／悬浮／水体阻力与软垫缓冲 `d_surface` | 切片 1（持续力另依赖切片 2 回放框架） | 冰面滑行、软垫高落减伤、持续源取消／耗能与换料历史回放一致 |
| **切片 5：双向动态刚体与约束** | 独立设计岛级共同求解 owner、反作用、角动量与多实体重放域 | 切片 2 + 专门立项 | 移动平台、落石、载具双向碰撞 |

### 13.2 只读可观测面（先于实现接入）

所有观测直接派生自 owner 输出，不增加生产扫描或备用真值：

- **`voxim-scene-v1` 结构化日志**（`Player`）：
  - `movement_contact`（仅 `NewImpact` 与安全上界限幅打 `info`，其余 `debug`）：`simulation_tick`、`collision_revision`、`life_generation`、`mass_kg`、`v_pre`、`v_post`、`contact_kind`、`source: :kcc_effective_estimate`、`part`、`point`、`normal`、`u_n`、`impulse_n_ns`、`dissipated_j`、`body_depth`、`life_before`、`life_after`；
  - `movement_impulse`（`info`）：`effect_key`、`source_kind`、`apply_tick`、`impulse_seq`、`impulse_ns`、`v_before`、`v_after`、`delta_k_j`、`disposition`（`:queued | :applied | :replayed_receipt | :cancelled_revived | :rejected`）。
- **`Player.observe/1`**：新增 `mass_kg`、`pending_impulses` 计数与 `last_impulse_seq`。
- **Voxim 客户端 observe / CLI**：输出 `AppliedImpulses` 队列长度、最近一次回放重算步数、与权威 `OwnerAck` 的速度／位置误差。

### 13.3 最小充分验证矩阵（设计，未执行）

1. **算法与协议层（Rust `cargo test` + Elixir `mmo_contracts` / `body_test`）**：
   - §5.2 四组手算小例（同 $J$ 异 $m$、正反向 $\Delta K$ 交叉项、超速前进不裁／侧向转向不增能、腿伤不抹除惯性）；
   - Rapier 几何小例：平地静置 600 步、连续跨 1 m 台阶、斜坡贴地吸附、嵌入去穿透、正常跑撞墙（8 m/s）、平地起跳落地（7 m/s）→ 全部 **0 次 `NewImpact` / 0 伤**；
   - 跌落手算表（5 m / 10 m / 20 m / 35 m）与 `Body.mechanical_impact/2` 输出及 `Body.Repair` 蛋白／能量账闭合；
   - `Session.Profile` v2 与 `Movement.Impulse` 编解码、非法值拒绝与 golden 字节测试（确认 G0 31 样本不变）。
2. **真实模块集成层（ExUnit `scene_server` / `voxel_region`）**：
   - 真实 `Player` + 生产 NIF：高台跌落经正常输入触发 `NewImpact` → `Body` 扣一次伤 → `movement_factor` 下降并经 `SpeedScale` 发布；
   - 切片 2 反例：同一 `effect_key` 重投幂等；复活待事件反例（生命 $L$ 接纳 → 复活为 $L+1$ → 到达旧 `apply_tick` 及重投 → 新生命零 $\Delta v$、零伤、旧事件稳定未应用终态）；已完成回执跨复活仍返回原收据；同生命跨 Scene `seal/import` 保持 `pending_impulses` 连续；
   - 切片 3 反例：弹体命中能量闭账、目标拒绝时全部能量回落环境、World 重启重投不双重击退／扣伤。
3. **短小真实客户端场景（切片 1 单／双端，切片 2–3 双端）**：
   - 真实按键走跑、跳跃、从作者搭建的高台走落，CLI／日志核对同一 `simulation_tick` 的 `NewImpact`、Body 伤病与跛行恢复，双端核对旁观者轨迹一致；
   - 切片 2 真实双客户端施放推力／重击，验证 A/B 位置、二次撞墙伤与 ACK 误差收敛。

## 14. 决策台账、风险与依据

### 14.1 切片 1–3 已定口径（一步到位，无双轨过渡）

| # | 决策项 | 正式采用方案 | 归属切片 |
|---|---|---|---|
| **D1** | **空中松键制动策略** | **分段空刹**：常规速度内（$|v_h| \le v_{\text{walk}}$）保留既有 `air_braking` 保持平台跳可控；击飞超速态禁用 `air_braking`、仅保留二次空气阻力与方向键微调 | 切片 1 |
| **D2** | **贴地超速松键自动刹车** | **关闭（纯摩擦滑行）**：被推飞落地松手时不自动急停，顺地面动摩擦 $\mu_k g$ 滑行，由玩家主动按反方向键决定是否急刹 | 切片 1 |
| **D3** | **跌落与撞墙基线** | **偏探索友好**：脚安全速候选 `9.0 m/s`（约 `4.1 m` 无伤）、`10 m` 约生命 `64`、绝壁 `50 m+` 濒死；躯干撞墙安全速 `9.0 m/s`（常态跑撞墙 0 伤）；具体曲线数值随首次实跑微调 | 切片 1 |
| **D4** | **工具外伤曲线统一** | **随切片 1 一步到位切换**：工具目录一次性改为 `{energy_j, impulse_ns, contact_kind}`，切片 1 经唯一 `Body.mechanical_impact/2` 产出与既有等价的伤口，彻底消除两套机械伤逻辑并存；切片 2 直接复用同一 `impulse_ns` 字段施加击退，资产无需二次修改 | 切片 1 |
| **D5** | **`receive_effect` 冲量回执机制** | **OTP 延迟单次终态回复**：`Player` 挂起调用方 `from` 并以 `{:noreply}` 不阻塞返回，至 `apply_tick`（$\le 17\text{ ms}$）结算后一次 `GenServer.reply` 返回终态收据；期间死亡／移交立即回明确拒绝或重试，多目标 AoE 并行投递，彻底消除跨进程“已排队未生效”的分布式对账漏洞 | 切片 2 / 3 |
| **F1** | **空中主动落地缓冲** | **按住蓄势缓冲（Hold-to-Brace）**：复用输入帧 1 bit `brace`（零新增字节、零额外服端查询），触地拉长脚部停止距离（候选 ×1.8），附短暂收势限速防常按 | 切片 1 |
| **F2** | **推落犯罪归因** | **单槽动量归因标签**：角色强推致失控后发生二次撞墙／坠崖归责推人者并通知 `Factions`；站稳 `1.5 s`、主动起跳或超 `10 s` 立即清除防碰瓷 | 切片 2 |
| **F3** | **角色互撞与重合策略** | **碰撞三层分离 + 脚下抓地抗推阈值**：活体角色不进地形硬碰撞（城门永不堵死）；贴地有静摩擦抗推阈值；高速（$>10\text{ m/s}$）／冲锋按一次性离散撞击结算；**低速允许重合，不做自动挪位或视觉偏移**（避免任何瞬移感） | 切片 2（抓地阈值随切片 2，高速互撞可排切片 2b/3） |

其余远期未冻结项（不阻塞切片 1–3）：切片 4 表面响应历史修订格式与软垫／冰面参数表；切片 5 双向刚体岛级求解域。

### 14.2 主要工程风险

1. **KCC 有效冲击估计精度**：多面体贪心盒棱边可能产生法线抖动；通过同步法线去重（$< 2.5^\circ$）、3 轮顺序投影和步内耗散总能量封顶收敛，仍须用台阶／斜坡／凹角小例实测验证。
2. **网络校正引起的表现抖动**：高速击飞或延迟 `Movement.Impulse` 触发 `ReplayAfter` 时可能出现位置跳变；权威与预测使用完全同一 Rust 核和可靠 `:voxel` 顺序流可消除稳态误差，客户端呈现平滑层需把大跳变交由既有视觉平滑／瞬移边界处理，绝不把表现平滑回写进物理状态。
3. **历史与回执表增长**：沿用现有 `effect_receipts` 累计表不代表已解决长期增长，需在持久化专项补齐收据窗口退休协议。

### 14.3 一手依据与适用取舍

- [OpenStax University Physics Vol. 1 §9.2 Impulse and Collisions](https://openstax.org/books/university-physics-volume-1/pages/9-2-impulse-and-collisions)：冲量、动量变化与停止过程量纲及功-能关系，不提供组织损伤阈值。
- [Rapier 3D `CharacterCollision` / `KinematicCharacterController`](https://rapier.rs/docs/user_guides/rust/character_controller/)：项目现役 `rapier3d-f64 0.35.3` 回调直接提供 `normal1`、`witness1`、`witness2`、`time_of_impact` 与渗透状态，是切片 1 接触事实的唯一几何输入源。
- [Quake III Arena `bg_pmove.c` (`PM_Accelerate`)](https://github.com/id-Software/Quake-III-Arena/blob/master/code/game/bg_pmove.c) 与 [Unreal Engine `UCharacterMovementComponent::CalcVelocity`](https://dev.epicgames.com/documentation/en-us/unreal-engine/API/Runtime/Engine/GameFramework/UCharacterMovementComponent/CalcVelocity)：借鉴投影门控与超速不硬裁的工业实践；本项目以正交投影有界追逐修正 Quake 斜向 strafe-jump 无源加速漏洞，以满足能量守恒铁律。
- [Box2D Contact Events](https://box2d.org/documentation/group__events.html) 与 [Erin Catto, Sequential Impulses (GDC 2006)](https://box2d.org/files/ErinCatto_SequentialImpulses_GDC2006.pdf)：借鉴 `NewImpact` 与 `SustainedSupport` 区分及多法线顺序投影约束；不宣称 KCC 具备完整刚体岛守恒。
- [Jolt Physics `CharacterVirtual`](https://raw.githubusercontent.com/jrouwe/JoltPhysics/master/Jolt/Physics/Character/CharacterVirtual.h)：显式质量、有限推力与接触处理可组合；不照搬其具体推进算法或默认数值。
- [Epic `ChaosWalkingMode`](https://dev.epicgames.com/documentation/en-us/unreal-engine/python-api/class/ChaosWalkingMode?application_version=5.6) 与 [Unity Character Controller 限制／移动平台](https://docs.unity3d.com/Packages/com.unity.charactercontroller@1.3/manual/limitations.html)：用于支撑反作用与动态平台边界划分，不将服务端 authority 转移到客户端引擎。
- 人体落体与下肢创伤生物力学（Robinovitch 落体运动学与屈膝减速缓冲；Yoganandan 等下肢轴向冲击胫骨骨折阈值 $7.5\text{–}11.3\text{ kN}$；成人 3 m / $7.7\text{ m/s}$ ≈ $2.4\text{ kJ}$ 临床创伤分诊参考）：仅用于确定停止距离与量纲/数量级依据，游戏内 `E50`、`u_safe` 与恢复时长为可玩性标定候选，非医学诊断模型。

## 15. 动量作为涌现底座（2026-11-30 续作，已拍板）

> 本节只做基线对齐、需求归位和决策提案，不改 §1–14 已定口径，不写代码。代码基线：`ex_mmo_cluster` master `719a9c7f`（Hello 49）；`Voxim` main `0e79d6b6`。E1–E6 已于 2026-11-30 全部由用户拍板：E1 按用户口径改写；E3 选能量预算法（原创决策，已按 AGENTS §2.2-8 报告检索范围、理由、风险与验证并获批准）；E5 定为风力暂不进入动量系统；E6 由用户授权设计方安排，采用推荐顺序。具体数值（如 $\eta_{\text{mech}}$）仍随实施实跑标定冻结。

### 15.1 为什么说它是影响面最大的涌现系统

现在世界的能量账上，动能只有一条出路：**全部沉积为热**（`Structure.settle_kinetic/1`）。动量系统给这本账加上第二条通道，也就是机械通道。任何会释放能量的系统（魔法、爆发、工具、跌落）因此都会多出一种机械后果；这些后果又经同一个 `Body`、同一份角色速度、同一种接触事实互相串起来。涌现来自**通道之间相乘**，不是靠多写几条规则相加。

```mermaid
flowchart LR
  subgraph 能量来源
    M[魔法结构<br/>〈投〉〈铰〉〈层〉]
    X[爆发事件<br/>Hello 49]
    T[工具 / 近战]
    G[重力 / 跌落]
  end
  M & X & T & G -->|冲量 / 持续力 / 接触| MOM[动量通道<br/>一份速度 · 统一接触事实]
  MOM --> B[Body 外伤与跛行]
  MOM --> H[热账：机械耗散 → 热]
  MOM --> F[归因 → Factions 犯罪]
  MOM --> N[NPC 观察真实速度与撞击]
  MOM --> P4[魔法读数<br/>contact.hit / contact.pressure / hinge.angle]
  P4 -->|规则〈读〉→〈调〉| M
  B -->|movement_factor| MOM
```

图里两个闭环最值得注意：**伤 → 跛行 → 更难躲开下一次冲击**，以及**接触读数 → 魔法规则 → 新的冲量**。后一个让玩家可以自己写出“被撞就反弹”“承重超限就泄放”这类机关，而服务端不用为任何一个具体法术写特判。

同样的乘法也会放大漏洞。所以 §5.1 的「无源增速防护」、§8 的「一次接触只分一次账」、§11.2 的许可与归因，是这个系统的**承重墙**，不是可选的打磨项。每接入一个新来源，都要先证明它不破坏这三条。

下游已经明确写着在等动量的需求（只读核对）：

| 下游 | 等的是什么 | 出处 |
|---|---|---|
| 魔法 v3 P4 | 〈层〉`cpl.contact`（`contact.hit`、`contact.pressure`、`contact.enabled`）、〈铰〉`geo.hinge`（反力与动量）、`mech_dissipation`、〈熔〉需〈层〉；目标法术 #4 护盾/拟态墙、#10 冲击动量、#11 冰墙、#18 冲击波、#19 黏滞减速、#20 动能投射物、#21 击退/念力、#22 冲刺/漂浮、#30 形影桥 | [v6 魔法目录](../../../apps/voxel_region/priv/magic/32b661753f3107d55a23e9c55b7d339962c1008d5ac8f26fc2c04ea2783de274.json) 将〈层〉和〈铰〉列为预留符号。目标法术与阶段范围见本地设计稿 `TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md` §2、§4 和 `magic/2026-11-28-magic-v3-p2-decision.md` 第 22 行 |
| 爆发事件 | 冲击波击退；爆发半径是“之后冲量系统的唯一半径来源” | [爆发稿](../magic/2026-11-29-burst-event-hello49.md) 页首、§6、§8 |
| P1 收口 | `Structure.settle_kinetic/1` 是动量接触将替换的唯一出口 | [P1 收口稿](../magic/2026-11-26-p1-closure-slices4-8.md) 第 223、510 行 |
| 天气 | 服务端目前为身体对流提供静态风速 `wind_mps`。**E5 已定：风力暂不进入动量系统** | [服务端气候查询](../../../apps/voxel_region/lib/voxel_region/climate.ex)。权威风速与风向字段见本地设计稿 `cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md` §3 |

### 15.2 基线对齐：11-25 之后变了什么

| 项 | 11-25 稿写的 | master `719a9c7f` 现状 | 对本设计的影响 |
|---|---|---|---|
| 弹体动能出口 | `Semblance` 发射动能全转热 | 结构动能单列为整数 mJ `kinetic_mj`，只经 `Structure.settle_kinetic/1`（`structure.ex:972-973`）与终止释放离开；调用点为 `world/structures.ex:1178`、`:1234`、`:1362` | 切片 3 的替换点改为这一个函数及它的三个调用点；§8.2 的分账改写为对 `settle_kinetic` 的替换，不再提 `Semblance.kinetic_j` |
| 弹体运动量 | — | 飞行体带 `origin`、`velocity`、`massless`，位置由 `Semblance.position/4` 按弹道解析求值（`projectiles.ex:116-119`、`:200`） | 任意时刻的弹体速度向量已经可求，§8.2 的 $v_p(t)$ 不需要新增状态；`massless` 弹体交付冲量为 0 |
| 时钟 | Player 60 Hz | 三套时钟：Player `simulation_tick` 60 Hz；弹体 `:projectile_tick` 50 ms（`projectiles.ex:18`）；结构热提交拍 500 ms（`structure.ex` `@tick_ms 500`，全仓唯一拍长） | 跨 owner 交付必须以 `MmoContracts.ServerTime` 为公共时间，见 E4 |
| 协议版本 | 「已存在 Hello 44/45」 | `@protocol_version 49`（`session/codec.ex:4`） | §9.2 的策略不变：切片 1、2 落地时各自在当时主线上递增 |
| 爆发 | 「爆炸（后续）」 | 爆发事件已上线：结构终止释放 $E \ge 25\text{ kJ}$ 即爆发，$R \propto E^{1/3}$，带 `temperature_k`（0 = 冷爆发）；**只读投影，不进任何账目** | 冲击波的半径直接用 `radius_m`；但机械能必须从释放账里**分出来**（见 E3），不能在只读投影上凭空加能量 |
| 共享运动核 | §2 列出的 L139–211 问题 | `movement.rs` 未变（`Profile` 仍为 15 个 `f64`，`move_shape` 回调仍为空，速度仍由 `translation/dt` 回推） | §2、§5 的改造合同照旧有效 |
| Body | `movement_factor/1` 只读冻伤 | 未变（`body.ex:467`） | §7.3 照旧 |

### 15.3 新暴露的空缺：P4 需要的接触不止“世界 → 角色”

§9.4 只覆盖“World 冻结一次冲击，投递给角色”这一种接触。把魔法 P4 的目标法术逐条展开，一共需要五类接触，它们的 owner 和时间性完全不同：

| 类 | 接触双方 | owner | 时间性 | 典型玩法 | 现状设计 |
|---|---|---|---|---|---|
| C1 | 角色 ↔ 静态体素 | Player（单 owner） | 每 tick 连续 | 跌落、撞墙 | 切片 1 已覆盖 |
| C2 | 世界来源 → 角色，离散 | World 冻结、Player 接纳 | 一次性 | 弹体、击退板、爆发、反冲 | 切片 2–3 已覆盖 |
| C3 | 结构 ↔ 体素 / 结构 ↔ 结构 | World（单 owner） | 弹体拍 50 ms | 石弹砸墙、护盾挡弹、〈破〉最弱处失效、`contact.hit` 读数 | **未设计** |
| C4 | 角色 → 结构，持续 | 跨 owner、跨时钟 | 每 tick 连续 | 拟态墙挡人、站在形影桥上、`contact.pressure` 读到人的重量 | **未设计** |
| C5 | 运动结构 ↔ 角色，持续 | 跨 owner、跨时钟 | 每 tick 连续 | 踩拟态板冲刺/漂浮（#22）、〈铰〉推人（#21） | 原归切片 5，**需要提前一部分** |

C3 只在 World 内部，不跨 owner，本质上是把 §8.2 的分账从“结构 → 角色”推广到“结构 → 体素 / 结构”，难度主要在 〈层〉的承载与失效模型。C4、C5 才是架构上的硬问题：角色在 `SceneServer.Player` 里以 60 Hz 推进，结构在 `VoxelRegion.World` 里以 50 ms / 500 ms 推进，两者是不同进程，**不能共同求解**。

### 15.4 推荐架构：结构对角色是「运动学源」，角色对结构只回报载荷

工业界的角色控制器普遍这样处理平台。PhysX CCT 是运动学控制器，移动平台作为可变步长更新的障碍物，角色可以站在上面（`eCCT_CAN_RIDE_ON_OBJECT`，只传递水平位移）；推动态物体要由游戏代码在命中回调里施加人为作用力，引擎不代劳。Unity Character Controller 建议平台用 kinematic 刚体、只按速度驱动，并说明直接改 transform 的平台无法正确求解推冲量。本项目把这一模式落到“两个 owner、单向依赖”上：

```mermaid
flowchart LR
  subgraph World["VoxelRegion.World（结构 owner）"]
    S[结构：几何 + 质量 + 冻结轨迹]
    L[载荷账：Σ 回报冲量 → contact.pressure / mgh 付能]
  end
  subgraph Scene["SceneServer.Player（角色 owner）"]
    K[共享运动核：结构作为运动学障碍 / 支撑]
    R[接触事实 → 按结构 id 聚合]
  end
  S -->|"碰撞历史：结构几何 + 轨迹，按 apply_tick 生效 / 退休"| K
  K --> R
  R -->|"按热拍批量回报：structure_id, Σ J, 持续支撑时长"| L
  L -->|只影响结构自身能量与读数| S
```

1. **结构几何进入角色的碰撞历史**：〈层〉开启的结构，以“几何 + 冻结轨迹”的形式和体素 occupancy 走同一条碰撞历史通道（按 `apply_tick` 生效，终止时按 tick 退休，§11.1 的确认锚点照旧）。静止结构的轨迹是常量；运动结构的轨迹由结构冻结参数决定，是 `ServerTime` 的确定函数。客户端回放只读历史，不回查当前 World。
2. **角色不推动结构**：对角色来说，结构是质量无穷大的运动学体（$1/m_b = 0$），接触按 §5.1 的顺序法向投影处理。这样站立、跨阶、贴地吸附全部复用切片 1 的逻辑，**不需要跨进程共同求解**。站在运动板上，按支撑面相对速度计算（研究稿 §3 已有“输入表达支撑面相对速度”的前提），离开支撑时保留板速，与 UE 的“基座速度传递”同类。
3. **载荷单向回报**：Player 把对每个结构 id 的接触冲量按热拍聚合，经可靠消息回报给 World。World 用它做两件事，且只影响结构自身：`contact.pressure` 读数，以及 #22 那类“按 $mgh$ 与反作用力持续付能”的扣能。回报晚一拍（≤ 500 ms）到达，对准静态载荷读数与能量结算可以接受。**它不改写结构轨迹**，所以不会形成跨进程的反馈环。
4. **诚实边界**：这一模式下“人推得动轻箱子”“人压弯拟态桥”都不成立。完整的双向交换仍留在切片 5（岛级共同求解）。对外要明确写：P4 首窗里的拟态体对角色是**硬运动学体**。

**为何不选共同求解**：两个 owner 在不同进程、不同时钟上推进，共同求解要么合并 owner（违背 §3 与 AGENTS §2-4 的边界），要么引入分布式锁步（违背 §2.2-7 不过度设计）。单向依赖加载荷回报只多出一条可靠消息，每个不变量都有明确的唯一维护者。

### 15.5 切片重排：每片解锁的涌现

在 §13.1 的基础上，把 C3–C5 插入切片序列。原切片 1–3 的范围不变：

| 切片 | 范围 | 新增依赖 | 解锁的玩法（魔法目标法术编号见 15.1 表） |
|---|---|---|---|
| 1 | 原切片 1：本地跌落、静态接触、外伤曲线 | — | 摔伤、蓄势缓冲、跛行；NPC 同核受伤 |
| 2 | 原切片 2：`Movement.Impulse` 与回放 | 1 | 测试推力、工具击退、推落归因 |
| 3 | 原切片 3，按 15.2 改为替换 `settle_kinetic`；加上**爆发冲击波**（E3）与 `act.throw` 反冲 | 2 | #10 冲击动量、#18 冲击波、#20 动能投射物、投掷反冲 |
| **3b** | **C3：结构 ↔ 体素 / 结构接触**。〈层〉承载与最弱处失效、`contact.hit` 读数、`mech_dissipation` 作为速率耦合下的黏滞耗散 | 3 的分账函数 | #4 护盾挡弹、#11 拟态冰墙挡弹、〈破〉、#19 黏滞减速（对结构）；〈层〉符号可开放“只对结构与体素生效” |
| **3c** | **C4：静止结构作为角色碰撞源 + 载荷回报**（15.4 第 1–3 条中的静止部分） | 1 + 3b | #4 拟态墙挡人、#30 形影桥、`contact.pressure`；〈层〉对角色完整开放 |
| **4** | 原切片 4：表面响应历史 + 持续力（**不含风**，E5；覆盖 §12、§13.1 中的风场条目） | 1、2 | 冰面滑行、软垫减伤 |
| **4b** | **C5：运动结构作为支撑与推挡（运动学）** | 3c | #22 冲刺/漂浮、#21 〈铰〉推人、〈铰〉`hinge.angle` 读数 |
| 5 | 原切片 5：双向动态刚体 | 专门立项 | 推箱子、压弯桥、落石、载具 |

魔法 P4 的符号可以**按切片分批开放**，不必等全部做完：3 之后开放带质量的〈投〉；3b 之后开放〈层〉（对结构）与 `mech_dissipation`；3c 之后〈层〉对角色生效；4b 之后开放〈铰〉。这与 v3 接口稿的“底层求解器先决”原则一致：每开一个端口，都有一个已经落地的求解器在背后。

### 15.6 决策台账（2026-11-30 已拍板）

| # | 决策项 | 推荐 | 备选与取舍 |
|---|---|---|---|
| **E1** | 结构的惯性质量从哪来（**已定，用户 2026-11-30**） | 拟态不是天然物体，质量和热、接触一样是**系统标签**。动量系统只读结构签名解析后 `mass` 标签携带的有效质量，不从几何或材料反推。`mass` 标签的来源与数值由魔法目录和签名层唯一决定：现行由〈形〉`mass_g ≠ 0` 经 `provides_by_param` 提供，P2 起〈仿〉的力学、热交换类也可提供，〈重〉系数 χ 调整有效质量。结构记录冻结解析结果。没有 `mass` 标签即无质量：不受重力（现行 Q17(a)），不携带动量，作为来源交付的冲量为 0，作为受冲对象时不改变速度。无质量但带〈层〉的结构受撞时，接触载荷是否全部进入〈层〉的承载与失效结算（等同运动学体），留给 3b 与魔法目录一起确认 | 由〈形〉体积 × 〈仿〉原型材料密度派生（原推荐，**已否决**：把拟态当成天然物体，与标签式组合设计冲突） |
| **E2** | C4/C5 的接触模型（**已定，用户 2026-11-30**） | **15.4 运动学源 + 载荷回报** | 共同求解：物理更完整，但需合并 owner 或分布式锁步，见 15.4 末段 |
| **E3** | 爆发冲击波的机械能来源（**原创决策；已定，用户 2026-11-30 选能量预算法**） | 释放能量按目录常数 $\eta_{\text{mech}}$ 分出机械份额，在终止事务里与剂量、热**同账扣除**；每个目标分到 $E_t = \eta_{\text{mech}} E \cdot \Omega_t / 4\pi$（$\Omega_t$ 为目标投影面积对中心的立体角，按体素遮挡裁剪，半径取爆发 `radius_m`），沿径向 $\hat{r}$ 交付冲量 $J\hat{r}$，其大小由 $\Delta K = v_r J + J^2/2m_t = E_t$ 反解：$J = m_t\left(-v_r + \sqrt{v_r^2 + 2E_t/m_t}\right)$，其中 $v_r = v_c \cdot \hat{r}$（不能直接用 $\sqrt{2 m_t E_t}$：目标沿径向远离爆心时，§5.1 的交叉项 $v \cdot J$ 会让 $\Delta K > E_t$，账不闭合）。未被目标截获的机械份额回落为环境热。$\Sigma \Delta K_t = \Sigma E_t \le \eta_{\text{mech}} E$ 由构造保证 | Hopkinson–Cranz 比例冲量（Kinney & Graham 冲量-比例距离曲线）：物理上更像爆炸，但需要 TNT 当量换算，而爆发稿 §6 已说明魔法释放没有化学爆轰的机械分配模型，比例常数本身就是原创标定。推荐先用能量预算法守住账目闭合，Z 曲线留作以后替换 $\Omega_t$ 的分布形状 |
| **E4** | 跨时钟交付的时间语义（**已定，用户 2026-11-30**） | World 冻结 `impact_time_us`（`ServerTime`），Player 换算为 `requested_apply_tick` 后按 §9.3 第 4 条定拍；碰撞历史里的结构轨迹同样以 `ServerTime` 参数化 | 用 World 拍号直接对 Player tick：500 ms 与 50 ms 虽恰为 30 拍与 3 拍，但拍相位不对齐，不推荐。**实施前须核对 Player 现有 `simulation_tick ↔ ServerTime` 映射；若没有，须先显式定义，不得隐式假设对齐** |
| **E5** | 风力接入方式（**已定，用户 2026-11-30：风力太复杂，先不进动量系统**） | 动量系统不消费风，空气阻力项保持静止空气 $a = -k_{\text{air}} \lvert v \rvert v$。以后要接时另行立项 | 留档参考：将来的候选是把风作为介质速度代入同一阻力项（$v \to v - w$），前提是天气已有遮蔽与空间差异，否则洞穴、室内也会被吹。量级：$w = 20\text{ m/s}$ 时静立角色受 $\approx 2.3\text{ m/s}^2$ |
| **E6** | 推进顺序（**已定，用户 2026-11-30 授权设计方安排**） | 1 → 2 → 3 → 3b → 3c → 4b，切片 4 与 3b 之后的部分并行；P4 符号随片分批开放。理由：切片 1 的运动核、接触事实与 Body 曲线是后面每一片的共同底座；切片 3 的分账函数是 3b 的直接前置，先做 3b 会先造一套只服务结构的分账、之后再合并，违背 DRY | 先做 3b（World 内部接触，不碰 Player 与协议）：能更早给魔法交付〈层〉，但跌落与角色动量的手感验证会推后。若魔法线更急，可以先做 3b |

**E3 手算小例（$\eta_{\text{mech}}$ 为示意值，待标定）**：450 kJ 火球爆发，取 $\eta_{\text{mech}} = 10\%$，机械份额 45 kJ；静止的 74.4 kg 角色正面投影面积取 0.7 m²，$\Omega_t \approx A/r^2$：

| 距爆心 $r$ | $\Omega_t / 4\pi$ | $E_t$ | $\Delta v = \sqrt{2E_t/m}$ |
|---|---|---|---|
| 1.5 m | 2.48 % | 1114 J | 5.47 m/s |
| 3 m | 0.62 % | 279 J | 2.74 m/s |
| 6 m | 0.15 % | 70 J | 1.37 m/s |

近距离时 $A/r^2$ 近似会高估，实施时立体角按目标胶囊的真实投影计算，单目标份额以半球（50 %）为上限。墙后目标的 $\Omega_t$ 被体素遮挡裁剪为 0。

### 15.7 本次续作的残余风险

1. **E3 是原创决策（用户 2026-11-30 已批准）**：检索范围为爆发稿 §6 已引的 Kinney & Graham 比例律，以及本仓热 / 魔法账目。没有找到“魔法能量释放 → 机械冲量”的现成模型。验证方式：手算账目闭合（$\eta_{\text{mech}} E = \Sigma E_t + Q_{\text{回落}}$）加上遮挡反例（墙后目标零冲量）。
2. **载荷回报的一拍延迟**：`contact.pressure` 读数晚 ≤ 500 ms，“踩上去立刻触发”的机关会有可感知延迟。若玩法不可接受，需要把读数改为由 Player 侧直接提供触发信号；那会让 Player 参与结构规则求值，需另行决策。
3. **结构几何进碰撞历史的带宽**：大量运动结构会让碰撞历史变成持续流。需要在 3c 实施前，按“每结构一次几何 + 一次轨迹参数”的事件化表示估算带宽，不按 tick 推送位姿。
4. 本节为文档设计，没有运行任何构建、测试、服务或 UDP 连接。外部依据中 PhysX 与 Unity 两条已于 2026-11-30 联网复核原文；UE 基座速度传递只作同类说明，未逐字复核。
