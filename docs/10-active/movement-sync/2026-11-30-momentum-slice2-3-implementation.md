# 动量切片 2–3 实施稿：外部冲量回放、魔法弹体动量与爆发冲击波（Hello 51）

> 状态：**实施中（2026-11-30）**。
> 上游设计（唯一口径）：[动量、接触与角色操作设计](2026-11-04-momentum-contact-design.md) §4–§10、§13、§14（D5、F2、F3）、§15（E1–E6）；爆发半径与释放契约见 [能量爆发事件（Hello 49）](../magic/2026-11-29-burst-event-hello49.md)。
> 前置基线：切片 1 已完成并实机验收（`ex_mmo_cluster-momentum-s1` @ `5c27a6ac`，`Voxim-momentum-s1` @ `ce30b4c5`，Hello 50）。
> 工作区：`D:\hemifuture\ex_mmo_cluster-momentum-s1`、`D:\hemifuture\Voxim-momentum-s1`（分支 `momentum-slice1-20261130`）。

## 1. 目标与边界

按已拍板推进顺序 E6（`1 → 2 → 3`）打通**动量系统与魔法系统的首次联合演练闭环**：

1. **切片 2（单目标外力与回放）**：
   - Rust 运动核补齐贴地抓地抗推阈值 $J_{\text{brace}}$（F3）；NIF `step_characters/3` 接入逐角色冲量列表。
   - 协议 Hello 50 → **51**：`Movement.Codec`（domain 2）新增 **kind 5 `Movement.Impulse`**（65 B 载荷，走 `:voxel` 可靠流）；`Voxel.Relocate`（domain 3 kind 6）新增 `flags: :u8`（bit 0 清除待应用冲量，默认 1；bit 1 保留现有速度，默认 0）。
   - 服务端 `Player`：待冲量队列 `pending_impulses` + `impulse_seq` + `push_attribution`（单槽推落归因，F2）纳入 `@carried_fields`；`Clock.tick_at_us/2`（E4 / I1）；`receive_effect/2` 按 D5 采用 OTP 延迟单次终态回复；复活取消旧生命待冲量；工具目录既有 `impulse_ns` 生效产生击退。
   - 客户端 `MmoPrediction` & `VoxelM1Client`：`ApplyImpulse` 复用 `ApplySpeedScale` 同一自然数据流（`ApplyTick > LastFence.ServerTick`、`ImpulseSeq` 严格递增、`Samples` 回放、`ConfirmAck` 退休），`Relocate` 按 `Flags` 清理。
2. **切片 3（跨 owner 弹体、爆发冲击波与投掷反冲）**：
   - `Semblance.velocity/3` 与重力功账；替换 `Structure.settle_kinetic/1` 为唯一接触分账（§8.2，目标动能增量不再重复计热）；带 `mass` 标签的投射物命中角色时通过 `Projectiles` 冻结收据同时交付冲量 `J`、机械外伤与剩余热账。
   - **爆发冲击波（E3 能量预算法）**：结构终止释放 $E \ge 25\text{ kJ}$ 产生爆发时，按候选目录常数 $\eta_{\text{mech}} = 0.15$ 分出机械能份额，异步收集爆发半径内活体目标，在 `World` 权威体素态执行 `Tools.body_occluded?` 遮挡裁剪与立体角 $\Omega_t / 4\pi$ 分配（单目标上限 50%，总和归一化 $\le 1$），反解 $J = m_t(-v_r + \sqrt{v_r^2 + 2E_t/m_t})$ 经 `Player.receive_effect/2` 径向击飞；未被目标截获与被拒绝份额回落环境热，能量账严格闭合。
   - `act.throw` 反冲：发射带质量结构（`mass_g > 0`）时异步向施法者交付 $J_{\text{recoil}} = -m_p v_0$（`source_kind = 3`，自作用绕过 `combat_scope` 门禁）。

## 2. 候选标定与实施决策

| # | 项 | 本次采用值 | 说明 |
|---|---|---|---|
| S2-1 | 贴地抓地抗推阈值 $J_{\text{brace}}$ | `p.ground_slide_friction * p.mass_kg * |p.gravity| * 0.34` | 默认人类（`0.6 * 74.4 * 9.8 * 0.34`）≈ `148.7 N·s`（≈ `2.0 m/s` 静抓地门槛），不新增 `Profile` 字段（保持 19 `f64` / `voxim-profile-v2`）；冰面 $\mu_k \to 0$ 时自然归零；仅当步初稳态贴地且本笔冲量不使 $v_y > 0.05\text{ m/s}$ 离地时抵消水平分量 |
| S2-2 | Hello 协议版本 | `50 → 51` | 一次覆盖 `Movement.Impulse`（kind 5）与 `Voxel.Relocate.flags`；G0 `current-wire/` 31 样本不变，新捕获 `Docs/M1/fixtures/movement-wire-v51/` |
| S2-3 | 跨 Scene 移交与 D5 挂起回复 | `seal_body` 对 `pending_impulses` 中未回复的 `reply_to` 立即回 `{:retry, :target_unavailable}` 并清空 `reply_to`，但保留已下发给客户端的冲量条在 `@carried_fields` | 客户端与新 Scene owner 在同一 `apply_tick` 保持 bit-exact；World 50 ms 后重投同一 `key` 命中 `effect_receipts` 幂等返回 `{:ok, receipt}` |
| S3-1 | E3 机械能份额 $\eta_{\text{mech}}$ | 候选 `0.15`（15%） | 446 kJ 火球（R=3.82 m）1.5 m 处 $\Delta v \approx 6.7\text{ m/s}$、1.0 m 处 $\approx 10.0\text{ m/s}$；1827 kJ `hot_throw`（R=6.1 m）2.0 m 处 $\approx 10.1\text{ m/s}$；地面贴近爆心时径向方向取 `r_y >= 0.35` 归一化抬升角（仍精确满足 $|\hat{r}|=1$ 与 $\Delta K = E_t$） |
| S3-2 | 自作用与 `Harm.permitted?` | `actor.cid == state.id` 允许施加冲量（反冲、自爆击飞） | 允许施法者在非 PvP 区域也承受自身投掷反冲与贴脸火球冲击波；跨玩家冲量仍严格受 `Harm.permitted?` 约束 |

## 3. 测试与验收矩阵

1. **Rust 核 (`cargo test` default & `--no-default-features`)**：`J_brace` 稳态抗推（小推力不动、破阈值滑移、抬离地面不抵消、空中不抵消）、§5.2 质量与 $\Delta K$ 手算、`query_bounds` 含冲量上界。
2. **协议 (`mmo_contracts` + UE `VoxelM1CodecTests`)**：Hello 51、`Movement.Impulse` 65 B 往返与非法值拒绝（0 冲量、NaN、越界 `source_kind`）、`Voxel.Relocate` `flags` 往返与保留位拒绝、`movement-wire-v51` 双端逐字节对拍、G0 31 样本不变。
3. **服务端集成 (`scene_server` + `voxel_region`)**：
   - `Player` 冲量队列定拍、D5 延迟单次终态回复、撞墙二次机械伤、同 `key` 重投幂等、复活取消旧生命待冲量、跨 Scene `seal/import` 保持连续、F2 推落归因日志、工具重击击退；
   - `VoxelRegion` 爆发冲击波 E3 能量闭账、墙后体素遮挡零冲量、带质量弹体碰撞分账与 `act.throw` 反冲。
4. **客户端预测 (UE Automation)**：`MmoPrediction` `ApplyImpulse` 乱序/迟到拒绝、`ReplayAfter` 与服务端 bit-exact、`ConfirmAck` 退休、`Relocate` 清理。
5. **实机魔法联合演练录屏**：隔离 WSL `voxim_server` + 实机 UE5.8 `L_Qinglan` 施放魔法（`fireball` / `hot_throw` 爆发冲击波），录屏验证**被魔法炸飞 → 空中 `LeftControl` 蓄势缓冲落地 / 撞墙二次伤 / 墙后遮挡免疫**。

## 4. 进度日志

- 2026-11-30：完成两仓代码接缝只读审计与本实施稿，开始按 2a → 2b → 2c → 2d → 3 实施。
- 2026-12-01：完成 Slice 2（Rust 核站地静摩擦阈值 `J_brace = μ_k·m·g·0.34` + 6 元组 NIF + Hello 51 `Movement.Impulse` / `Voxel.Relocate.flags` 双端编解码与黄金字节 + 服务端 `Player` 延迟单终态回执/归因/撤回/跨服随体搬运 + UE `MmoPrediction` / `VoxelM1Client` 预测重放）与 Slice 3（`Magic.Momentum` E3 爆发冲击波 + 体素遮挡 + 质量弹体非弹性接触分账 + `act.throw` 施法后坐力）。
- 2026-12-01（验证与缺陷修复）：
  - 手写十六进制样本 `Voxim.M1.Codec.Impulse` 捕获 `MmoMovementCodec.cpp` MSVC 右到左参数求值顺序导致 `FVector3d(R.F64(), R.F64(), R.F64())` 交换 X/Z 分量，已改为顺序赋值并通过全部 6 项 UE Impulse 自动化测试。
  - 双人实机火球直击联调捕获 `VoxelRegion.World.Structures.hit_body/5` 对 `%MmoContracts.Session.Profile{}` 结构体使用 `get_in(..., [:profile, :mass_kg])` 触发 `Access` 崩溃，已改为安全结构体模式匹配并重跑全部 `voxel_region` 测试通过。
  - 全链路测试通过：Rust `cargo test` 57/57（`momentum` 17/17 + 核单测 40/40）、Elixir `mmo_contracts` 241/241（含 Hello 51 双向 36 条黄金字节）、`scene_server` 67/67、`voxel_region` 51/51、UE `Voxim.M1.Codec.*` / `Voxim.M1.Prediction.*` / `Voxim.M1.CollisionTimeline.*` 全部通过（除工作树相对路径外的既有用例 `SlotData`）。
  - 实机 UE5.8 `L_Qinglan` + WSL Linux `voxim_server`（Hello 51 / 目录 `d895178a` / 魔法 `32b66175`）联合演练通过：
    1. **近距离火球自爆**（446.7 kJ）：`act.throw` 后坐力 `-5.97 N·s` 被地面支撑阈值吃住未滑步；冲击波严格守恒（`mech_budget=67.005 kJ`，`delivered=2.491 kJ`，`fallback=64.514 kJ`），以 `[-570.5, +212.5, 0] N·s`（`v = [-7.41, +2.69, 0] m/s`）将角色向后炸飞约 2 m。
    2. **双人实机对比（正面直击击飞撞墙 vs 隔 1 m 石墙遮挡）**：
       - **正面无遮挡**：法师 A（`x=25.0`）火球直击目标 B（`x=20.5`）→ 接触冲量 `[-5.91, -2.18, 0] N·s`（`source_kind=2`）+ 446.2 kJ 冲击波 `[-963.97, +517.17, 0] N·s`（`source_kind=0`，`ΔK=8042.33 J`，`v=[-12.94, +6.78, 0] m/s`）→ 目标 B 腾空飞越 7.5 m 以 `12.40 m/s` 撞上后方石墙（`x=13.0, y=526.91`）触发 `:torso` 钝击创伤（`dissipated_j=5717.21 J`，`body_depth=0.3501`，生命 `100 → 65`，`attributed_actor_cid = 法师 A` 验证 F2 归因）。
       - **隔 1 m 石墙遮挡**：同款 446.2 kJ 火球炸在掩体正面（距目标 B 仅 2.45 m < 3.82 m），目标 B 收到冲量 `0 N·s`、生命维持 `100`（`Tools.body_occluded? == true`），正面无遮挡的法师自身受反推 `+292.2 / +108.6 N·s`。
