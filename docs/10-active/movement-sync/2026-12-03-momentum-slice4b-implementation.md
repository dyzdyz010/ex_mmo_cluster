# 动量切片 4b 实施稿：C5 运动结构支撑与推挡、〈铰〉`geo.hinge` 与 `hinge.angle`（Hello 55）

> 状态：**已完成并通过实机验收（2026-12-03）**  
> 分支：`momentum-slice4b-20261203`（基于最新 Hello 54 主线：服务端 `43a25a02`、客户端 `b4272635`）  
> 工作区：`D:\hemifuture\ex_mmo_cluster-momentum-s1`、`D:\hemifuture\Voxim-momentum-s1`  
> 上游设计（唯一口径）：[`2026-11-04-momentum-contact-design.md` §15.4–§15.7](2026-11-04-momentum-contact-design.md)（E1–E6 已拍板）；`TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md` §2.2 C、§6.3（#21、#22）；前序切片 [`2026-12-01-momentum-slice3c-implementation.md`](2026-12-01-momentum-slice3c-implementation.md)。

---

## 1. 目标与边界

本切片落实总设计 §15.5 **切片 4b（C5）**，让带 `cpl.contact` 与 `geo.hinge`（〈铰〉）的运动学结构进入统一动量接触闭环，解锁魔法目标法术 **#21（〈铰〉推人）** 与 **#22（冲刺 / 漂浮移动平台）**：

1. **共享 Rust 运动核（C5 运动学支撑、基座携带与扫掠推挡）**
   - 保持 `online::World::step(&self, ...)` 严格不可变：静止体素与静止结构留在 `BroadPhaseBvh`，运动学结构（`linear` 滑轨平移 / `revolute` 铰链旋转）独立存放在 `BTreeMap<(u64, u32), KinematicStructure>`，由确定整数时间 `step_time_us: u64`（`timeline_origin_us + (tick * 1_000_000) / 60`）解析求值位姿与表面点速度。
   - **基座速度传递（Platform Carry）**：步初探测角色脚下支撑结构 `S`；若为运动结构，计算刚性携带位移 `Δp_carry = pose(t+dt)·pose(t)⁻¹·p_foot - p_foot` 与平台表面速度 `v_plat`；蓄势抓地、库仑摩擦与有界驱动在相对速度 `v_rel = v - v_plat` 中求解后复原 `v = v_plat + v_rel`，起跳或离板自动继承平台速度；贴地吸附 `snap_to_ground` 按 `(post - v_plat).y <= 0` 判定，升降平台不弹跳不掉帧。
   - **运动学扫掠推挡（Kinematic Sweep & Push）**：旋转门/推板在 `[t, t+dt]` 扫掠命中角色时，将角色沿接触法线推出扫掠体（受静态世界裁剪，贴墙挤压不穿模），并在**接触面静止系**（`v_rel = pre - v_surf`）计算 `approach_mps`、`impulse_n_ns` 与 `dissipated_j`（不再被世界系 `pre² - post²` 归零），高速推撞正常产生 `NewImpact` 与机械外伤。
   - **机械做功输出**：`StepOutput` 新增 `support_work_j: f64`（平台提升 `m·g·max(0, Δy)` + 推挡对角色正功 `max(0, ΔK_pushed)`），供服务端单向扣除结构运行能量 `e_op_mj`。
2. **线协议（Hello 54 → 55）与位精确时间基**
   - `Session.Codec.@protocol_version` 与 UE `FMmoHello::ProtocolVersion` 同步升至 **`55`**。
   - `SessionStart` 与 `Session.Transfer` 尾部各追加 **`timeline_origin_us: u64`**（+8 B BE，即 `Clock.origin_us(state)`），双端计算 `step_time_us(tick)` 100% 整数位精确对齐，消除 RTT 估计抖动。
   - `SolidCollider` / `SolidOp`（M1 Voxel Envelope，LE）新增 `motion_kind: u8`（`0=static`、`1=linear`、`2=revolute`）及冻结解析轨迹参数；只在诞生、规则改目标角/反转、或退场时发一次 `SolidOp`，零 60 Hz 刷包。
   - G0 31 冻结字节与 `PropertyBatch.structures` 160 B / `wire-v2-samples.json` **零改动**。
3. **魔法目录 v6 增量与服务端 C5 管线**
   - 开放符号 **`5: "geo.hinge"`**（从 `reserved_symbols` 移入 `symbols`，`section: "shape"`, `phase: 4`, `provides: ["capability:hinge"]`, `requires_all: ["coupling:contact"]`, `units: 1`, `precision: 0.1`），`limits.counts.n_shape` 由 `1` 放宽至 `2`。
   - 开放统一端口：
     - Signal **`7: "hinge.angle"`**（`lin16`, `cdeg`, `0..35999`, `reading_source: "self"`, `provider_tags: ["capability:hinge"]`）
     - Knob **`4: "hinge.target_angle"`**（`dec`, `cdeg`, `0..18000`, `provider_tags: ["capability:hinge"]`, `cooldown_cs: 200`, `adjust_dissipation_j: 500`）
   - 统一 `revolute`（旋转角度 `cdeg`，`0.01°`）与 `slider`（滑轨行程约定 `1000 cdeg = 1.0 m`）于同一端口；新增 3 个可施放验收预设（既有 16 预设逐字节不变）：
     - `hinge_pusher`（#21 旋转推门/推臂：绕边枢轴横扫 90° 推开角色）
     - `sky_lift_plate`（#22 承重升降浮板：踩上 `contact.pressure > 500 N` 自动升起 6 m，离板降回）
     - `dash_glider_plate`（#22 水平冲刺滑板：踩上沿朝向 7 m/s 滑行 10 m，起跳继承水平速度飞跃）
   - `Structure` 维护确定性分段运动状态 `{motion_kind, axis, pivot_m, arm_m, travel_cdeg, speed_cdeg_s, angle0_cdeg, target_cdeg, t0_us, t1_us}`，按 `resp.adjust(hinge.target_angle)` 重新冻结新段并经 `published_contact_solids` 下发单次 `SolidOp(:set)`；`Observation.project_solid_ops` 使用轨迹扫掠 AABB 过滤订阅窗口；单向载荷回报增加 `work_mj`，`Structure` 从 `e_op_mj` 扣除并记入严格守恒账目 `structure_mech_work_mj`（耗尽即 `:exhausted`）。
4. **UE 客户端预测、旋转/平移能量膜修复与正交音频**
   - `FMmoCollisionHistory` / `MmoPrediction` 接通 `timeline_origin_us` 与带 `step_time_us` 的 `vm_world_step`，实现位精确预测与 `ReplayAfter` 回放。
   - **修复 `M_FX_ContactShield` / `M_FX_ViscousField` 旋转 WPO 剪切缺陷**：将 `CUBE_WPO_HLSL` 局部缩放位移经 `Local → World` 矢量变换后输出至 `MP_WorldPositionOffset`，确保旋转门与移动滑板保持刚性六边形能量膜外观不扭曲；统一 `CanonicalQuatToUe`（轴交换左手手性取反角）。
   - 视觉渲染与碰撞历史 SSOT 对齐：`VoxelMagicPresentation` 与 `VoxelStructureDisplay` 优先读取 `CollisionHistory` 当前运动学结构在预测连续时间基下的精确位姿 `(Center, Quat, TipSpeedMps)`，确保玩家站立或被推时脚底零滑移；复用 4D 正交 MetaSound 拓扑接入铰链运动环音与限位停顿音（遵循 `AGENTS.md` 音频四条硬纪律）。

---

## 2. 实施决策表

| # | 决策项 | 采用方案 | 理由 |
|---|---|---|---|
| 4b-1 | 时间同步与位精确性 | `SessionStart` / `Session.Transfer` 新增 `timeline_origin_us: u64`（Hello 55），Rust 核接收 `step_time_us = origin_us + (tick * 1_000_000) / 60` | 客户端 RTT `ServerTimeUs` 会抖动；整数时间原点让双端预测/回放/移交 100% 位精确，且不因 `t0_us < origin_us` 被截断 |
| 4b-2 | 运动学碰撞体编码 | `SolidCollider` 追加 `motion_kind: u8`（`0` 静态 61 B / `1` 线性 101 B / `2` 旋转 133 B）；`PropertyBatch.structures` 160 B 保持不动 | 不破坏 G0 31 字节与 `wire-v2-samples.json`；视觉通过 `CollisionHistory` 共享同一运动学轨迹作为唯一 SSOT |
| 4b-3 | `geo.hinge` 双模式统一 | `motion_kind ∈ {0: revolute, 1: slider}`，`axis ∈ {0: yaw/up, 1: pitch/forward, 2: roll/right}`，`travel_cdeg` & `speed_cdeg_s` 复用既有 `lin16`/`cdeg`（滑轨 `1000 cdeg = 1.0 m`） | 零新量化器、零新顶层 JSON 键，UE `DecodeSpellCatalogV2` 白名单兼容，单一 `hinge.angle` / `hinge.target_angle` 同时覆盖 #21 旋转推门与 #22 升降/冲刺板 |
| 4b-4 | 能量账 `mgh` 闭合 | `Player` 上报 `work_mj`（正机械功整数 mJ），`Structure` 从 `e_op_mj` 扣除并记入 `structure_mech_work_mj`（`@out_keys` + `World.Structures.@accounts`） | 严格满足 `Σ in = Σ out + Δstored`，支撑抬升或推人能量不足时自然 `:exhausted` 退场 |
| 4b-5 | 静态/动态查询分离 | 静止体素+静止结构留在 `BroadPhaseBvh`；运动结构存独立有序列表，在 `step(&self)` 内与 `QueryPipeline` 组成统一只读查询面，使用 `parry3d_f64` 扫掠/接触求解 | 维持 `&self` 不可变与服务端多玩家并发零锁/零克隆，支持任意 OBB 旋转体 |
| 4b-6 | `query_bounds` 上界 | 新增 `kinematic_dv_bound: f64`（当存在运动结构时由 `World` 提供最大表面速度上界，无运动结构时为 `0.0`） | 防止高速推门/飞板扫过静止角色时击穿碰撞查询域 |

---

## 3. 详细线协议契约（Hello 54 → 55）

### 3.1 `Session.SessionStart` & `Session.Transfer`（BE）
- `SessionStart`：原 285 B 尾部追加 `timeline_origin_us: u64` → **293 B**。
- `Session.Transfer`：原 127 B 尾部追加 `timeline_origin_us: u64` → **135 B**。
- 校验：`timeline_origin_us` 为任意合法 `u64`（无符号微秒 Unix/ServerTime 原点）。

### 3.2 `SolidCollider` & `SolidOp`（M1 Voxel Envelope，LE）
按 `(seq, n)` 严格升序：
- 公共前缀（61 B）：`seq: u64 (8)`, `n: u32 (4)`, `center_m: f64×3 (24)`, `half_m: f64×3 (24)`, `motion_kind: u8 (1)`
  - `motion_kind == 0`（`:static`）：无后缀，共 **61 B**（`center_m` 为静止盒心）。
  - `motion_kind == 1`（`:linear`）：后缀 `vel_mps: f64×3 (24)`, `t0_us: u64 (8)`, `t1_us: u64 (8)`，共 **101 B**（`center_m` 为 `t0_us` 时的初始盒心；`t >= t1_us` 停在终点）。
  - `motion_kind == 2`（`:revolute`）：后缀 `arm_m: f64×3 (24)`, `axis: f64×3 (24)`, `angle0_rad: f64 (8)`, `omega_rad_s: f64 (8)`, `t0_us: u64 (8)`, `t1_us: u64 (8)`，共 **141 B**（`center_m` 存世界枢轴 `pivot_m`；`angle = 0` 时盒心在 `pivot_m + arm_m`；`axis` 须为单位向量 `|‖axis‖ - 1| <= 1e-3`）。
- `SolidOp`：
  - `op == 0`（`:remove`）：`op: u8 (1), seq: u64 (8), n: u32 (4)` = **13 B**。
  - `op == 1`（`:set`）：`op: u8 (1)` + `SolidCollider`（62 / 102 / 142 B）。
- 严格拒收规则：未知 `motion_kind > 2`、`half <= 0`、任意非有限浮点（NaN/Inf）、`t1_us < t0_us`、`|vel| > 60.0`、`|omega| > 20.0`、`revolute` 下 `axis` 非单位向量。

---

## 4. 最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

| 层次 | 测试入口 | 证伪覆盖点 |
|---|---|---|
| Rust 运动核 (`cargo test` default & `--no-default-features`) | `Plugins/VoximMovement/Native` 新增 `kinematic_structure` 测试集 | ① 站在匀速平移板（7 m/s）上刚性随行零滑移，起跳精确继承 7 m/s 水平速度；② 升降板（3 m/s）上升贴地不弹跳、下降贴地吸附不漂浮，输出正 `support_work_j ≈ m·g·Δy`；③ 旋转铰链门（OBB）扫过静止角色推出不穿模，高速推撞产生 `NewImpact` 且相对速度系 `dissipated_j > 0`；④ 贴静态墙被推门挤压不穿静墙且上报高载荷；⑤ `t >= t1_us` 停稳后零额外携带速度 |
| 协议 Hello 55 (`mmo_contracts` + UE `Voxim.M1.Codec.*`) | Elixir `mmo_contracts` + `Docs/M1/fixtures/movement-wire-v55/` + UE `VoxelM1CodecTests` | `SessionStart` / `Transfer` 的 `timeline_origin_us`、`SolidCollider` 3 种 `motion_kind` 双向黄金字节逐字节对拍；越界/NaN/非单位轴/`t1 < t0` 全拒收；G0 31 样本零变更 |
| 服务端 C5 与目录 (`voxel_region` + `scene_server`) | `apps/voxel_region/test/momentum_slice4b_test.exs` + `apps/scene_server/test/movement/kinematic_structure_test.exs` | 目录 `geo.hinge`（index 5）、`hinge.angle`（signal 7）、`hinge.target_angle`（knob 4）、3 个新预设合法报价与旧 16 预设不变；`sky_lift_plate` 踩上触发 `contact.pressure > 500 -> target 6000` 并更新 `SolidOp`、`mgh` 做功扣减 `e_op_mj` 且全账整数守恒；`hinge_pusher` 旋转扫飞角色并触发机械外伤；窗口投影按扫掠 AABB 命中 |
| UE 客户端预测与表现 (`UE Automation`) | `Voxim.M1.Prediction.*` + `Voxim.Magic.*` + `Voxim.Presentation.*` | 预测与 `ReplayAfter` 在 `linear` / `revolute` 运动结构上位精确对齐；新魔法目录同步通过；`M_FX_ContactShield` 旋转无剪切且新增铰链音频/表现原子合法 |
| 实机端到端演示 (`L_Qinglan` + WSL Hello 55) | 隔离 WSL `voxim_server` + UE5.8 `L_Qinglan` 实机录屏与关键帧检查 | ① 踩上 `sky_lift_plate` 自动升起 6 m 并起跳登台、离开自动降回；② 踩上 `dash_glider_plate` 7 m/s 冲刺起跳飞跃裂谷；③ `hinge_pusher` 旋转门横扫角色击飞并显示无扭曲旋转六边形符文门 |

---

## 5. 进度日志

- 2026-12-03：完成上游魔法规格、Rust 运动核/协议与 UE 客户端三路只读接缝审计，建立 `momentum-slice4b-20261203` 分支并定稿本实施稿；进入 Rust 运动核与 Hello 55 线协议实施。
- **2026-12-03（共享 Rust 运动核 C5 + 包围球粗筛优化）**：
  - `Plugins/VoximMovement/Native` 实现 `KinematicStructure`（`:linear` 滑轨平移 / `:revolute` 铰链旋转）独立存储、不可变 `&self` 统一查询面 `CombinedQueries`、步初平台基座刚性携带与相对系驱动/摩擦/跳跃继承、连续 TOI 运动学扫掠推挡（含 `cast_shapes_nonlinear` + 子步推出 + 静墙防穿模裁剪）、表面静止系接触投影与耗散结算、正机械功 `support_work_j` 输出，以及零三角函数保守包围球粗筛（无近距运动结构时零分配回退静态快速路径）。
  - 验证：`cargo test --locked` **55/55 通过**（含 `kinematic_structure` 8 项与双等价性 `f64::to_bits()` 回归）；`--no-default-features` **53/53 通过**；release 10,000 步微基准实测——50 块远距旋转门（0 近距）**`2.658 µs/step`**，1 块载人浮升板 + 50 块远距旋转门 **`5.939 µs/step`**；重编 Editor/Game Windows DLL 与 `kernel-manifest.bin`（`kernel_id = 944aa6b6df4e7e09535ca2814ac4a7073dfd6c7c06cd9fee26ef98b612402fde`）。
- **2026-12-03（Hello 55 线协议、服务端 C5 管线与魔法目录 v6 增量）**：
  - `mmo_contracts` 升级至 **Hello 55**：`SessionStart`（293 B）与 `Transfer`（135 B）追加 `timeline_origin_us: u64`；`SolidCollider`（61/101/141 B LE）与 `SolidOp`（13/62/102/142 B LE）支持 `:static`/`:linear`/`:revolute` 并严检物理边界；G0 31 冻结字节与 160 B `PropertyBatch.structures` 零变动。
  - `voxel_region` 发布新目录 `d59b76c4d00bf7ea3932e8a0045894e29d9091e04d1662475f00ef6a55f271a9.json`（保留全部 16 个旧预设，开放 `5: geo.hinge`、`limits.counts.n_shape = 2`、Signal `7: hinge.angle`、Knob `4: hinge.target_angle` 及 3 个新预设 `hinge_pusher`、`sky_lift_plate`、`dash_glider_plate`，`S*P = 12.8`，续航 92–94 s）；`Structure` 接入分段铰链与 `apply_mech_work/2,3`（记入 `:structure_mech_work_mj` 严格整数守恒闭账）；`PropertyObservation` / `Observation` 实现轨迹扫掠 AABB 窗口投影。
  - `scene_server` + `gate_server` 完成 Rustler NIF 适配、`Clock.step_time_us/2`、`CollisionUpdates` 完整运动学字段透传、以及 `Player` 的 `work_mj` 回报。
  - WSL 验证：`MIX_ENV=test mix compile --warnings-as-errors` 0 警告、`mix format --check-formatted` 全过；`mmo_contracts` **248/248**（含 `voxim_m1_contract_test` 20/20 Hello 55 双向黄金对拍）、`voxel_region` **104/104**、`scene_server` 移动/C5 套件 **62/62**、`gate_server` `M4aGateTransferTest` **11/11** 全部通过。
- **2026-12-03（UE 客户端 C5、旋转 WPO 修复、正交铰链音频与双向黄金对拍）**：
  - UE C++ 完成 Hello 55 编解码、`FMmoCollisionHistory` / `FMmoPrediction` `TimelineOriginUs` 位精确回放、`FVoxelM1Client::TryEvaluateKinematicPose` 预测时间基渲染对齐、DRY `CanonicalQuatToUe`、以及 `geo.hinge.move` / `geo.hinge.stop` 正交音频触发。
  - 资产更新：同步 `DA_MagicCatalogV5` 至 `d59b76c4...` 并补齐 `DA_VoxelGameplayConfig` 21 条中文标签；修复 `M_FX_ContactShield` / `M_FX_ViscousField` `CUBE_WPO_HLSL` 旋转剪切（增加 `Local → World` 矢量变换，0 shader 错误）并开启 `NS_ShieldShatter` `bLocalSpace=True`；新增 2 条 48 kHz 单声道程序化干声 `SW_Hinge_MoveLoop.wav` / `SW_Hinge_LatchStop.wav`（DSP 零削波/零交叉审计通过并登记 `voxim-audio-sources.csv`），复用既有拓扑创建 `MSPst_Field_HingeMove` / `MSPst_Impact_HingeStop` 绑定至 `DA_PresentationCatalog`（保留既有 68 项，扩至 70 项）；同步 `session.json` `kernel_id`。
  - 验证：捕获 `Docs/M1/fixtures/movement-wire-v55/`（79 文件，Elixir ↔ UE **38/38** SHA-256 逐字节 0 差异）并更新 `collision-window.bin`（6179 B）；UE Automation 10 组过滤集 **169/170 通过**（0 意外失败，仅 `LevelCatalogV5` 为未合入主仓的预期隔离差异）；优化核复验 `Voxim.M1.Native.+Slice4bKinematicStructures` **2/2 通过**。
- **2026-12-03（真实 UE 5.8 `L_Qinglan` `-game` + 隔离 WSL Hello 55 实机端到端验收）**：
  - 全部 3 场景经实机操作与关键帧视觉审查通过（32 张 PNG 归档于 `Captures/Momentum/Slice4b/{sky_lift_plate,dash_glider_plate,hinge_pusher}/`）：
    1. **`sky_lift_plate`（浮升平台）**：踩上触发 `hinge_angle: 0 → 6000`（`+6.0 m`, `vy = +3.00 m/s`），角色高度 `517.97 → 523.93 m`（`+5.96 m`）脚底紧贴能量板零漂移，`structure_mech_work_mj` 扣除 `+4.303 kJ`（吻合 `mgh ≈ 4.37 kJ`），离开自动降回 `0`；`correction_count = 0`，`max_raw_error_m = 1.54e-7 m`。
    2. **`dash_glider_plate`（冲刺滑板）**：踩上沿 `+X` 以精确 `7.00 m/s` 滑行 `10.0 m`，途中起跳继承水平速度（`vel = (6.49, 6.50, 0) m/s`）飞跃至 `X = 25.10 m`；`correction_count = 0`，`max_raw_error_m = 0.0 m`。
    3. **`hinge_pusher`（旋转推门）**：`:revolute` 90° 横扫中段截帧（`s3_04_swing.png`）目视确认旋转六边形符文门完全刚性平整、零 WPO 剪切扭曲；扫中静止角色瞬间施加 `|v| = 6.05 m/s` 推离 `ΔZ = +1.24 m` 无穿模，扣除 `structure_mech_work_mj +2.376 kJ`；`correction_count = 0`，`max_raw_error_m = 0.0 m`。
  - 临时隔离验证服 `voxim_s4b_verify@127.0.0.1` 与 `Saved/Tests/momentum-s4b-verify` 已彻底停止并清理。
