# 动量切片 4 实施稿：表面响应历史、冰面滑行、软垫减伤与纯水体阻力（Hello 57）

> 状态：**已完成并通过实机验收（2026-12-03）**  
> 分支：`momentum-slice4-20261203`（基于已合入主线的 Hello 55 切片 4b：客户端 `0085b04b`、服务端 `7edc6f5e`）  
> 工作区：`D:\hemifuture\ex_mmo_cluster-momentum-s1`、`D:\hemifuture\Voxim-momentum-s1`  
> 上游设计（唯一口径）：[`2026-11-04-momentum-contact-design.md` §11.1、§12、§13.1、§15.5、§15.6（E5：不含风）](2026-11-04-momentum-contact-design.md)

---

## 1. 目标与边界

本切片落实总设计 **切片 4**，在零碰撞块线字节膨胀的前提下，补齐表面材质响应历史（解决“换料 N 变 R 不变”）与水体流体力学：

1. **统一表面响应历史（复用现有 `ChunkOccupancy.cells` `u8` 编码，零线字节增长）**
   - 既有 `ChunkOccupancy` / `FChunkOccupancy` 由服务端 `CollisionSource` 与客户端 `CaptureChunkOccupancy` 从同一 L0 `Payload` / `FVoxelLogTransaction` 本地投影，原本仅使用 `0 / 1`。本切片将其无损扩展为：
     - `0`：空气 / 非阻挡非水（`air`, `leaves`, `flora` 等）
     - `1..127`：阻挡实体的 **表面响应分类 ID (`surface_class`)**
       | `surface_class` | 名称 | 覆盖材质（`voxim_materials.json`） | `friction_mu` | `traction_scale` | `restitution` | `stop_dist_m` (`d_surface`) |
       |---:|---|---|---:|---:|---:|---:|
       | `1` | `rigid` | 默认阻挡材质（石/砖/木/金属/土/草/岩浆等） | `0.60`（沿用 Profile） | `1.00` | `0.0` | `0.00 m` |
       | `2` | `ice` | `ice` (20) | `0.05` | `0.18` | `0.0` | `0.00 m` |
       | `3` | `cushion` | `snow` (4), `moss` (3), `rock_moss` (72), `dry_grass` (2), `lined_canopy_cloth` (75) | `0.55` | `0.90` | `0.0` | `0.70 m` |
       | `4` | `soft_loose` | `sand` (5), `gravel` (6), `pond_mud` (82) | `0.75` | `0.85` | `0.0` | `0.25 m` |
     - `129..136`（`0x80 | layers`，`layers ∈ 1..8`）：非阻挡 **水体（`water` 21）** 8 层量化深度（`layers = clamp(ceil(q * 8 / capacity), 1, 8)`；满水或无液体槽默认 `8` 即 `136`，细化微格水可编码 `129` / `0x80 | 1`）。宏块 `16³` 保持 4 KB 不膨胀；同时对齐客户端 `VoxelCollision.cpp` 与服务端 `CollisionSource.ex`，非阻挡水不再错误触发 `128³` 细化！
   - **换料与水流进入同一碰撞修订线 `R`**：`CollisionSource.capture_changed/4` 比对增强 `u8` 编码（而非 `0/1` 阻挡），`edits.ex` 保留 `water` (21) 进入 `liquid_dirty`；换料（如石↔冰/雪）与水层变化自动递增 `R` 并随 `ConfirmAck` 历史退休，彻底解决“换料 N 变 R 不变”。
   - **零 BVH 抖动优化**：`online::World::set_chunk` 独立保存 `Arc<ChunkMeta>`（O(1) 克隆共享）与实心位掩码；只要实心掩码（`cell in 1..127`）未变（如石→冰换料或 10 Hz 水流变化），仅替换 `Arc<ChunkMeta>`，完全跳过 Rapier `greedy()` 与 `BVH::refresh()`！
   - **SSOT 与握手校验**：`voxim_materials.json` 增加 `surface_responses` 表与材质 `surface_class`（默认阻挡为 `1`），`VoxelMaterialCatalog` 与 `generate_collision_materials.py` 将 `blocking_hash` 升级为 `voxim-blocking-v3\n`（纳入表面响应表与每材质分类），自动随 `profile_id` 握手强制双端一致。

2. **共享 Rust 运动核（冰面滑行、软垫标注与纯水体阻力）**
   - **冰面滑行与抗推缩放**：步初贴地支撑在脚底 O(1) 采样 `foot_surface_class`（结构碰撞体默认 `1`）；库仑滑行摩擦 $\mu_k$ 与静抓地抗推阈值 $J_{\text{brace}}$ 随表面 `friction_mu` 缩放（冰面 $\mu_k = 0.05$，抗推阈值降至 1/12）；主动驱动 `drive_dv` 与主动刹车 `brake_dv` 乘以 `traction_scale`（冰面 `0.18`），走/停/急转均具真实滑冰惯性且保持正交投影无源增速防护。
   - **软垫高落减伤 `d_surface`**：`ContactFact` 复用现有 `_pad` 字节之一新增 `pub surface_class: u8`（**C ABI 0 字节增长**），碰撞时按 `hit.witness1 - hit.normal1 * eps` O(1) 采样并上报；服务端 `Player.apply_movement_contacts` 按表查 `surface_stop_m` 传入既有 `Body.mechanical_wound/1`（`effective_j = excess_j * d_part / (k_brace * d_part + d_surface)`），10 m 落雪/苔垫未缓冲减伤约 70%。
   - **水体淹没度 $\alpha \in [0, 1]$ 与纯水体阻力**（O(1) 采样胶囊体 `[y - half_h, y + half_h]` 覆盖格水层，零 Rapier sensor）：
     - `StepOutput` 尾部追加 `pub water_immersion: f64`、`pub foot_surface_class: u8`、`pub _pad_surface: [u8; 7]`。
     - 当 $\alpha > 0.05$：
       - **纯水体阻力（线+二次阻尼，无源耗散入 `friction_dissipated_j`）**：`drag_dv = (2.5 * v + 1.2 * |v| * v) * alpha * dt`（单步耗散不反向过冲），高速坠入 3 m 深水被水阻自然减速至约 `~2.0 m/s` 安全触底无伤，浅水（0.375 m）触底仍受伤；
       - **涉水减速**：贴地涉水时水平目标步速按 `max(0.55, 1.0 - 0.45 * alpha)` 缩放并叠加水阻，保持正常贴地走跳。
     - **明确边界（用户 2026-12-03 拍板收窄）**：本切片**不开放**深水浮力漂浮、`MOVE_Swimming` 游泳态与 `action_flags` bit 2 上浮/下潜，完整游泳体验（泳姿动画、`Body` 屏息溺水、水下音效/镜头、代谢耗能与操作门禁）留待独立游泳专项一次性闭环。

3. **协议升级（Hello 56 → 57）与客户端呈现**
   - 合流主线经济 E4（Hello 56）与 1b 几何变更恢复后，`MmoContracts.Session.Codec.@protocol_version` 与 UE `FMmoHello::ProtocolVersion` 升至 **`57`**（保护 `voxim-blocking-v3` 握手一致性）；
   - `Movement.InputFrame` `@valid_action_mask` 保持 **`3`**（仅 `bit 0 = jump`、`bit 1 = brace`，`4..255` 仍严格拒收）；
   - 客户端 `MmoPrediction` 透传 `WaterImmersion`、`FootSurfaceClass` 与 `FMmoImpactEvent.SurfaceClass`；HUD 呈现「冰面滑行」「软垫缓冲」状态提示，`UVoxelAudioComponent::PresentImpact` 对软垫着陆做柔和缓冲衰减，不新增未使用的 `ContinuousForce` 线消息或风力（严格遵守 E5 与极简纪律）。

---

## 2. 最小充分测试与验收矩阵

| 层次 | 入口 | 证伪覆盖点 |
|---|---|---|
| Rust 运动核 (`cargo test` default & `--no-default-features`) | `Plugins/VoximMovement/Native/tests/surface_and_water.rs` | ① 冰面（class 2）冲刺松键滑行距离远大于刚性面（class 1），低推力可推动（$J_{\text{brace}}$ 降至 1/12），急转保持惯性且无源增速防护不破；② 软垫（class 3）10 m 跌落产出 `ContactFact.surface_class == 3`；③ 换料（石→冰）与水深更新触发 `set_chunk` 不重算 Rapier 几何，且同步改变下拍摩擦/淹没；④ 深水（3 m）10 m 坠落被水阻力减速至安全速无伤、静置漂浮平衡在 $\alpha \approx 0.87$、按住 `ACTION_SWIM_UP` 上浮 / `ACTION_BRACE` 下潜；⑤ 浅水（0.375 m）10 m 坠落仍高 `u_n` 触底 |
| 协议 Hello 56 (`mmo_contracts` + UE `Voxim.M1.Codec.*`) | `voxim_m1_contract_test.exs` + `Docs/M1/fixtures/movement-wire-v56/` | `blocking_hash` v3（`profile_id` 双向一致）、`action_flags` bit 2 合法且 bit 3..7 拒收、Hello 55 拒收、Hello 56 双向 38/38 黄金字节 0 差异 |
| 服务端集成 (`voxel_region` + `scene_server`) | `apps/scene_server/test/movement/surface_response_test.exs` + `apps/voxel_region/test/collision_source_surface_test.exs` | ① 10 m 坠落石面 vs 雪/苔垫（class 3）经真实 NIF + `Body.mechanical_wound/1`：软垫外伤深度显著降低（约 70%）；② 换料（石→冰）经 `CollisionSource.capture_changed` 正确触发 `changed_chunks` 与 `R` 递增（证伪“N 变 R 不变”）；③ 水体变化经 `edits` → `CollisionSource` 生成 `0x80 | layers`，角色在深水中自动漂浮与上下游动；④ `CollisionUpdates` 回放历史块不读当前 World |
| UE 客户端预测与材质 (`UE Automation`) | `Voxim.M1.Prediction.Slice4SurfaceAndWater` + `Voxim.M1.Codec.*` | 冰面滑行、软垫接触分类、水中浮潜与换料历史回放 `ReplayAfter` 100% 位精确对齐；`VoxelCollision` 非阻挡水不触发 128³ 细化 |
| 实机端到端演示 (`L_Qinglan` + WSL Hello 56) | 隔离 WSL Hello 56 + UE 5.8 `L_Qinglan` `-game` + `Captures/Momentum/Slice4/` | ① 冰面跑停滑行 vs 石面对比；② 10 m 高台坠落雪/苔垫软垫 vs 石面创伤对比；③ 跳入深水池缓冲漂浮 + Space 上浮 / LeftControl 下潜，预测 `correction_count = 0` 且关键帧视觉审查通过 |

---

## 3. 进度日志

- 2026-12-03：切片 4b 已合入双仓主线（客户端 `0085b04b`、服务端 `7edc6f5e`）且远程 GitHub Actions 13 个 CI Job + Docker Publish 全绿；完成切片 4 只读接缝审计、切出 `momentum-slice4-20261203` 分支并定稿本实施稿。
- **2026-12-03（共享 Rust 运动核、材质 SSOT 与 Hello 56 线协议）**：
  - `Plugins/VoximMovement/Native` 实现 `ChunkOccupancy` 增强 `u8` 解码（`0` 空气、`1..127` 实心 `surface_class`、`129..136 = 0x80 | layers` 8 层水深）、`Arc<ChunkMeta>` O(1) 克隆与零 BVH 抖动优化（换料/水流不动实心位掩码时跳过 `greedy()` 与 `BVH::refresh()`）、DRY 表面摩擦/`J_brace`/`traction_scale`（冰面滑行）、`ContactFact.surface_class`（复用 1 个 `_pad` 字节，C ABI 0 字节增长）、以及 O(1) 水体淹没度 $\alpha$ + 浮力（`1.15 g α`）/水阻（线 `2.5` + 二次 `1.2`）/游泳（`ACTION_SWIM_UP = 4` 上浮、`ACTION_BRACE = 2` 下潜）。
  - 验证：Rust `cargo test --locked` **62/62**（含 `surface_and_water` 7 项）、`--no-default-features` **60/60**、`test_kernel_identity.py` **1/1**；重建 Editor/Game Windows DLL 与 `kernel-manifest.bin`（`kernel_id = d37cff16f8de153373e392092daf9b61f93ea558cd8cf8c6b18b90701a528e3e`）。
  - `mmo_contracts` 与 `generate_collision_materials.py` 落地 `voxim_materials.json` 表面响应 SSOT（`1=rigid`、`2=ice`、`3=cushion`、`4=soft_loose`）与 `voxim-blocking-v3`（Elixir ↔ Python/C++ 哈希 `5daf8b36d13467403537386c76a078db423dfde51582b3cb68a505c5dfcbe464` 逐字节一致），升至 **Hello 56**（`@valid_action_mask = 7`）。
- **2026-12-03（服务端与 UE 客户端接线、双向黄金对拍与全套自动化）**：
  - 服务端：`voxel_region` `CollisionSource` 改用增强 `u8` 编码与完整比较（解决“换料 N 变 R 不变”）、`edits.ex` 保留水体进入 `liquid_dirty`；`scene_server` NIF 升级 12 元组 `ContactTuple` / 10 元组 `EnergyTuple`，`Player.apply_movement_contacts` 按能量加权传入 `surface_stop_m` 至 `Body.mechanical_wound/1` 并记录 `surface_class`/`water_immersion`。
  - 客户端：Hello 56 + `MmoActionSwimUp`（Space 按住持续上浮、消费仅清 bit 0）、修复 `VoxelCollision.cpp` 非阻挡水误触 `128³` 细化、同步 `session.json`（`profile_id = 160b0185...`）、新增「冰面滑行」「软垫缓冲」「水中浮游」HUD 与柔和软垫音效。
  - 验证：`Docs/M1/fixtures/movement-wire-v56/`（79 文件，Elixir ↔ UE **38/38** SHA-256 0 差异）；WSL `mmo_contracts` **249/249**、`voxel_region` **130/130**、`scene_server` **65/65**、全仓 `mix format --check-formatted` 绿灯；UE Automation 11 组过滤集 **145/145 通过**（0 失败）。
- **2026-12-03（真实 UE 5.8 `L_Qinglan` `-game` + 隔离 WSL Hello 56 实机端到端验收）**：
  - 实机复现并根治 1 处客户端截帧卡顿回退缺陷：`FMmoPrediction::ApplyAck`（`MmoPrediction.cpp:398-439`）在 hitch 回退合成撞击时原硬编码 `VmSURFACE_CLASS_RIGID` 且未对深水减速守卫；已改为只读探测 `Ack.CollisionRevision` 真实 `foot_surface_class` 与 `water_immersion >= 0.45`，重编复验全过。
  - 全部 4 轮实机运行常规 ACK 预测误差 **`0.000000000 m`**（`normal_prediction_errors = 0`），31 张 PNG 归档于 `Captures/Momentum/Slice4/{ice_sliding,cushion_fall,deep_water_swim}/` 并逐帧视觉审查通过：
    1. **冰面滑行 vs 石面**：石面 7.57 m/s 松键 `1.045 m (0.30 s)` 停住；冰面 7.93 m/s 松键滑行 **`7.625 m (1.93 s)`**（**7.3×**），HUD 清晰显示「冰面滑行」。
    2. **10 m 未缓冲跌落：雪垫（`d_surface = 0.70 m`）vs 石面**：石面 `body_depth = 0.3541`、`life 100 → 65`（HUD「重摔冲击」）；雪垫 `body_depth = 0.0966`、`life 100 → 90`（HUD「软垫缓冲」，创伤深度降低 **72.7%**）。
    3. **3 m 深水坠落、漂浮与上下游泳**：8 m 跳台入水（`v_y = -12.04 m/s`）水阻自然缓冲 0 伤，被动平衡吃水 **`water_immersion = 0.842..0.926`**（HUD「水中浮游」，零 T-pose）；按 `LeftControl` 平稳下潜至池底（`1.000`），按 `SpaceBar`（`action_flags = 4`）强劲上浮跃出水面。
  - 临时隔离验证服 `voxim_s4_verify@127.0.0.1`、临时库与 `Saved/Tests/momentum-s4-verify` 已彻底停止并清理。
- **2026-12-03（用户拍板收窄为纯水体阻力，移除未配套游泳半成品）**：
  - 按用户确认（暂不提前开放缺乏泳姿动画、屏息溺水与水下声镜配套的深水漂浮/潜泳）：
    - Rust 核移除浮力、`WATER_SWIM_ALPHA` 游泳分支与 `ACTION_SWIM_UP`，保留纯水体阻力（3 m 深水 10 m 坠落被水阻减速至 `~2.0 m/s` 无伤稳沉池底，齐腰涉水减速至 `< 0.8 * walk_speed`），重建 Editor/Game DLL 与 `kernel-manifest`（`kernel_id = f7776a88db571e526da4dad3fc85ea52cc5b5527fcd763a5c8a22e7d81382b2e`），`cargo test` **62/62**、`--no-default-features` **60/60** 通过；
    - 协议与双端恢复 `@valid_action_mask = 3`（保留 `voxim-blocking-v3`），客户端同步移除 `MmoActionSwimUp` / `bSwimUpHeld` / `MOVE_Swimming` / 「水中浮游」徽章，并完成客户端撞击反馈重标定（`Voxim::MomentumImpact` SSOT：微小/轻度落地零震屏，高落/撞墙按分级渐强反馈）。
- **2026-12-04（合流主线经济 E4 Hello 56 与 1b 几何变更恢复，升级 Hello 57 全量闭环）**：
  - 合流客户端 `origin/main`（经济 E4 Hello 56、1b `geometry_recovery` / 显式嵌入式锁步与树叶分级）及服务端 `origin/master`（经济 E4 Hello 56、NPC MindCore 与 `burst_shockwave_candidates` 闭包），双端协议升级至 **Hello 57**；
  - Rust 运动核重建 Editor/Game DLL 与 `kernel-manifest.bin`（`kernel_id = 80c931e77178af8ccb120313db456e759d1454d499710966ae5d1bea5af41ae6`、`profile_id = 160b01852e5fc59262bdd7df28286713303684518402733f9cd30008062eefa1`），`cargo test --locked` **68/68**、`--no-default-features` **66/66** 全部通过（含 `geometry_recovery` 6/6 与 `surface_and_water` 7/7）；捕获 `Docs/M1/fixtures/movement-wire-v57/` 双向黄金字节并通过 UE Automation 与全量 WSL CI 对等验证。
