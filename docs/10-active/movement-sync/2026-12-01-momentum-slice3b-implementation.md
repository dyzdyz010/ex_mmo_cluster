# 动量切片 3b 实施稿：结构接触〈层〉、`contact.hit`、`mech_dissipation` 与全链路客户端呈现（Hello 52）

> 状态：**已完成并实机验收（2026-12-01）**。
> 上游设计（唯一口径）：[动量、接触与角色操作设计](2026-11-04-momentum-contact-design.md) §15.3–§15.6（E1–E6 已拍板）；魔法端口与速率耦合见 `TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md` §2.2、§2.3、§4.2；爆发事件见 [能量爆发事件（Hello 49）](../magic/2026-11-29-burst-event-hello49.md)。
> 前置基线：切片 1–3 已完成并实机验收（`ex_mmo_cluster-momentum-s1` @ `ecdd9f41`，`Voxim-momentum-s1` @ `68f57477`，Hello 51）。
> 测试规则：[Voxim Testing](../../../../Voxim/Docs/Testing.md)；服务端只在 Linux／WSL 运行。

## 1. 目标与边界

按已拍板推进顺序 E6（`1 → 2 → 3 → 3b`）与用户 2026-12-01 要求（**所有动量与结构接触功能必须在客户端有清晰可见的动作、粒子特效与反馈呈现**），本阶段一次性交付两块正交闭环：

1. **切片 1–3 客户端动作与特效呈现补齐（纯表现层，不写物理真值）**：
   - **蓄势缓冲蹲与缓冲落地**：按住 `LeftControl`（`IA_Brace`）期间角色进入压低重心的缓冲蹲姿态；蓄势缓冲落地时播放屈膝缓冲落地动作（`MM_Land`）并在脚底生成扩散缓冲尘环（`movement.brace.land` / `NS_BraceLand`），与 21 ticks（0.35 s）收势严格对齐。
   - **有效机械碰撞（高落 / 撞墙 / 撞顶）**：`FMmoPrediction` 产出按 `Tick` 去重的有效 `NewImpact` 瞬时事件（含接触点、法线、速度、耗散能与缓冲标记；回放不重复播）；驱动撞击尘爆与冲击环（`movement.impact` / `NS_MomentumImpact`）、受击踉跄姿态、轻量震屏、屏幕机械受击红闪及落地/撞击音效。
   - **外部冲量击退 / 炸飞**：`FMmoPrediction` 按 `ImpulseSeq` 严格去重产出实际产生位移变化（$|\Delta v| \ge 1.5\text{ m/s}$）的瞬时击退事件；驱动沿冲量方向喷射的击退气浪锥（`movement.impulse` / `NS_MomentumKnockback`）、前/后向重受击动作与轻震屏。
   - **远端玩家同步可见**：`AVoximRemoteCharacter` / `VoxelWorldActor::OnRemotePresent` 对远端角色相邻帧的非瞬移速度突跃/剧烈减速（击飞、重撞墙/地）触发同一套表现目录原子，确保双人视角下击飞撞墙、受击与尘爆清晰可读。

2. **切片 3b（C3：结构 ↔ 体素 / 结构接触，Hello 52）**：
   - **魔法目录 v6 增量**：
     - 开放 `cpl.contact` 〈层〉（`index: 19`，从 `reserved_symbols` 移入 `symbols`，`property_class: "mechanical"`，`provides: ["coupling:contact"]`，参数 `load_cap_j`、`thickness_mm`、`enabled_init`）。
     - 扩展 `cpl.rate`（`index: 62`）的 `block` 枚举增加 `2: "mech_dissipation"`。
     - 统一端口表新增信号 `5: "contact.hit"`（`provider_tags: ["coupling:contact"]`, `ops: ["trigger"]`, `reading_source: "external"`）与旋钮 `3: "contact.enabled"`（`provider_tags: ["coupling:contact"]`, `bool`, `cooldown_cs: 200`）。
     - 新增 3 个展示与验收预设（不改既有 12 个预设字节）：`contact_shield`（护盾/冰墙挡弹）、`kinetic_boulder`（带质量与〈层〉的破盾/砸墙石弹）、`viscous_field`（`mech_dissipation` 黏滞减速场）。
   - **服务端 C3 求解（单 owner：`VoxelRegion.World` + `Magic.{Semblance,Momentum,Structure}`）**：
     - `Semblance.segment_aabb/5`（Minkowski 和 AABB 射线求交）支持飞行结构 ↔ 开启 `cpl.contact` 的运行中结构求交，返回最早入参 $t$ 与接触法线。
     - `Projectiles.flown/4` 在 50 ms 投射物拍对同一组弦段同时竞争 `terrain` / `person` / `structure`，取最早接触时刻提交。
     - **结构 ↔ 体素**：带质量结构（或带 `cpl.contact` 冲击）命中可写体素时按机械耗散执行体素扣血与破坏（保护格拒损回落为热），剩余动能沉积为有限热源，结构自身按承载结算欠账。
     - **结构 ↔ 结构（护盾挡弹 & 〈破〉最弱处失效）**：落实 3b-E1，无质量但开启 `cpl.contact` 的结构按运动学体承接全部冲击载荷；载荷比例转化为相干欠账 `debt_micro` 并按 25%/50%/75%/100% 阶梯递增 `failed_segments`（`0..4`），超过相干下限或 `failed_segments >= 4` 即过载崩解（`live: 4`）；存活护盾立刻求值 `contact.hit` 规则（支持非终止 `resp.adjust` 与终止 `resp.release`）并下发 `structure_states`。
     - **`mech_dissipation` 黏滞减速**：带质量飞行体穿过开启 `cpl.rate(mech_dissipation, k > 1)` 的共处域时施加指数阻尼减速，刷新弹道记录（`live: 1`）让客户端即时看到减速下坠，衰减动能从 `kinetic_mj` 整数扣除并沉积为该格有限热源，耗散功率计入调速结构的 `rate_disturbance_env`。
   - **协议 Hello 51 → 52（最小正交扩展，不改任何记录宽度）**：
     - `Voxel.Codec` 结构 `coupling_mask` 扩展位 4 (`:contact`) 与位 5 (`:rate`)，合法范围 `0..15` → `0..63`。
     - `Voxel.Codec` `PropertyBatch.bursts`（69 B 不变）扩展 `source = 2`（`:mechanical_impact`，用于广播石弹砸墙、护盾挡弹/破盾的瞬时机械撞击点、半径与能量，客户端驱动 `mechanical.impact` 粒子与震感）。
     - 同步双端 `movement-wire-v52` 黄金字节样本（G0 31 样本不变）。
   - **切片 3b 客户端呈现**：
     - `coupling_mask` 位 4 驱动 `cpl.contact` 护盾/硬屏障几何能量层（`NS_ContactShield`，随 `Coherence` 与 `FailedSegments` 体现受损闪烁与裂纹状态）。
     - `coupling_mask` 位 5 驱动 `cpl.rate` 黏滞力场视觉粒子（`NS_ViscousField`，清晰呈现减速力场范围与流动阻尼感）。
     - `PropertyBatch.Bursts(source=2)` 驱动 `mechanical.impact`（`NS_MechanicalImpact` 冲击火花与波纹），石弹砸墙叠加已有体素裂纹与破坏表现。

## 2. 实施决策表

| # | 决策项 | 采用方案 | 理由 |
|---|---|---|---|
| 3b-E1 | 无质量但带 `cpl.contact` 的结构受撞载荷归属（总设计 §15.6 E1 待确认项） | **作为运动学体承接全部接触载荷**：来袭有质量弹体按 $\frac{1}{2}m_a u_n^2$（无质量光弹按其接触释放能量的 50%）计入受击结构〈层〉的承载与失效结算 | 与已定 E2（拟态体对角色为运动学体）一致；保证无质量护盾/冰墙能真实承受有限次冲击后局部破损并最终崩解，不出现无敌墙 |
| 3b-2 | 协议升版 | **Hello 51 → 52**（仅放宽 `coupling_mask` 位 4–5 与 `bursts.source = 2`） | 零记录膨胀（160 B / 20 B / 69 B 不变），客户端无需猜测结构是否带〈层〉/〈速〉，所有旁观者同步看到石弹砸墙与护盾挡弹撞击特效 |
| 3b-3 | 客户端撞击/击退事件去重 | `FMmoPrediction` 用单调水位 `LastEmittedImpactTick` 与 `LastEmittedImpulseSeq` 过滤回放重算 | 遵循自然数据流，确保 ACK 触发 `ReplayAfter` 时绝不重复生成粒子/受击动作 |
| 3b-4 | 蓄势蹲动作表现 | 数据驱动 `DA_PresentationCatalog` 的 `movement.brace` / `movement.brace.land` 姿势原子 + `AVoximM1Character` `DefaultSlot` 动态 Montage 混合 | 不侵入 `ABP_Unarmed` 复杂状态机、不改写物理胶囊/位置真值、外观全部留在资产侧可由美术直接替换 |
| 3b-5 | 石弹砸墙体素扣血标定 | 候选换算 `j_per_hp = 200.0 J/HP`（仅对带 `cpl.contact` 且 `mass_g > 0` 的碰撞生效，保护格拒损回落为热） | `kinetic_boulder`（5 kg, 24 m/s → 1440 J）约造成 7.2 点机械伤害（扣减材料防御后可击碎脆石/木块，砸石墙可见裂纹、连砸击穿） |
| 3b-6 | `mech_dissipation` 阻尼系数 | 候选 $\gamma_0 = 2.0\text{ s}^{-1}$，$v' = v \cdot e^{-\max(0, k_{\text{eff}} - 1) \cdot \gamma_0 \Delta t}$ | $k=4.0\times$ 时半衰减时间约 0.115 s，炮弹穿 2 m 黏滞场后肉眼清晰减速；$k \le 1$ 零附加减速 |

## 3. 最小充分测试与验收矩阵

1. **服务端纯算法与协议（WSL Linux）**：
   - `mmo_contracts`：Hello 52、`coupling_mask` 位 4–5 往返与越界（`>= 64`）拒绝、`bursts` `source = 2` 往返与非法 source 拒绝、v52 双向 36 条黄金字节对拍、G0 31 样本不变。
   - `voxel_region` 目录 v6 + 签名 + 计价：`cpl.contact`、`mech_dissipation`、`contact.hit`、`contact.enabled`、0..64 无空洞、旧 12 预设逐字节不变、3 个新预设合法报价。
   - `voxel_region` C3 纯计算与 World 集成：
     - `Semblance.segment_aabb` 射线命中与法线；
     - `kinetic_boulder` 砸非保护体素扣血/击碎 + 保护格拒损回落为热 + 整数 mJ 能量闭账；
     - `kinetic_boulder` 命中 `contact_shield`：护盾挡弹、`failed_segments` 递增、`coherence` 下降、触发 `contact.hit` 规则、连续撞击超载崩解 `live: 4`、产出 `burst(source=2)`；
     - `kinetic_boulder` 穿 `viscous_field`：速度显著衰减、刷新 `live: 1` 弹道、衰减动能整数沉积为热 + 计入调速结构扰乱反噬。
2. **客户端算法、协议与表现（UE Automation）**：
   - `Voxim.M1.Codec.*`（Hello 52 + v52 黄金字节 + `coupling_mask` 位 4–5 + `bursts.source=2`）。
   - `Voxim.M1.Prediction.*`（`NewImpact` 有效撞击事件提取与回放去重、`Impulse` 击退事件提取与 `ImpulseSeq` 去重）。
   - `Voxim.Presentation.*`（新增表现原子 `movement.impact` / `movement.brace.land` / `movement.impulse` / `contact.shield` / `rate.viscous` / `mechanical.impact` 在 `DA_PresentationCatalog` 均已作者化且互不相同）。
3. **真实 UE5.8 `L_Qinglan` + WSL `voxim_server` 联调与视觉截图/动图验证**：
   - **切片 1–3 呈现验证**：① 按住 `LeftControl` 肉眼看到角色缓冲蹲姿势 + 高落缓冲落地尘环；② 未缓冲高落 / 撞墙看到尘爆粒子与受击动作；③ 火球冲击波击退看到击退气浪与后仰动作。
   - **切片 3b 实战验证**：① 施放 `contact_shield` 看到青蓝屏障特效，施放 `kinetic_boulder` 撞盾看到机械冲击火花、护盾破损闪烁直至击碎崩解；② 施放 `kinetic_boulder` 砸墙看到砸墙火花与体素扣血/裂纹；③ 施放 `viscous_field` 看到黏滞力场特效，抛石弹穿场肉眼可见急剧减速。

## 4. 进度日志

- 2026-12-01：完成双仓代码接缝审计与本实施稿，开始推进客户端呈现补齐与切片 3b 双端实现。
- 2026-12-01（服务端 + 协议 Hello 52）：完成魔法目录 v6（`51e93ad5...json`，开放 `cpl.contact`、`mech_dissipation`、`contact.hit`、`contact.enabled` 与 3 个预设）、`mmo_contracts` Hello 52（`coupling_mask` 0..63、`PropertyBatch.bursts` `source=2` `:mechanical_impact`）及 `voxel_region` C3 完整求解（`Semblance.segment_aabb/5`、`Projectiles.flown/4` 地形/结构/人物三路竞争、`Structures.hit_structure/6`、`Structures.apply_viscous_damping/5`、`Bursts.mechanical_impact/6`）。
  - 验证：`mmo_contracts` 全量 **241/241 通过**（含 v52 双向 36 条黄金字节逐位对拍）；`voxel_region` `momentum_slice3b_test.exs` 等 7 组 **89/89 通过**。
- 2026-12-01（客户端 Hello 52 + 动量与 3b 全链路表现 + 资产）：完成 `FMmoPrediction` 撞击/击退表现事件队列与去重、`AVoximM1Character` 蓄势蹲姿与 0.35 s 缓冲落地/重击动作与扫掠安全相机反馈、`AVoximRemoteCharacter` 远端 Δv 受击表现、`UVoxelAudioComponent::PresentImpact`、HUD 蓄势徽章与撞击提示、`DA_MagicCatalogV5` 同步至 `51e93ad5...`、`DA_PresentationCatalog` 及 6 套新 Niagara 资产（`NS_BraceLand`、`NS_MomentumImpact`、`NS_MomentumKnockback`、`NS_ContactShield`、`NS_ViscousField`、`NS_MechanicalImpact`）。
  - 验证：`VoximEditor Win64 Development` 0 错误通过；`Voxim.M1.Codec.*`、`Voxim.M1.Prediction.ImpactAndImpulsePresentationEvents`、`Voxim.Magic.WireV2.Golden`、`Voxim.Presentation.MomentumSlice3bAtoms` 及全套 `Voxim.Presentation.*` 全部通过。
- 2026-12-01（真实 UE5.8 `L_Qinglan` + WSL `voxim_server` Hello 52 实机联调与视觉验收）：
  - **实机暴露并根治 2 处真实缺陷**：
    1. **客户端帧卡顿/服务端代填跨越着陆拍漏播表现**：`FMmoPrediction::ConfirmAck` 在 `!Historical && Ack.SimulationTick > PreAckTick` 直接从空中高速态切到落地静止态时未补发 `FMmoImpactEvent`。已在 `MmoPrediction.cpp` 补齐连续减速检测与单调水位补发，并在 `VoxelM1PredictionTests.cpp` 增加场景 3 回归用例通过。
    2. **服务端护盾挡弹后存活增量缺少空间投影字段**：`Structures.hit_structure/6`（`structures.ex:1302`）向 `structure_states` 写入裸 `Codec.structure_state(wire)` 而非带 `rest`/`origin` 的完整 `record/3`，触发 `PropertyObservation.project/2` 崩溃。已改为 `record(shield_entry.body, wire, 1)`，并在 `momentum_slice3b_test.exs` 补齐 `PropertyObservation.project/2` 回归断言（10/10 通过）。
  - **实机视觉与结构化日志双验证通过**：
    - **10 m 坠落未蓄势 vs 按住 `LeftControl` 蓄势缓冲**：同帧对比动图与帧检查清晰呈现空中前倾收膝蓄势姿态 + `蓄势缓冲 · 空中就绪` HUD、`MM_Land` 缓冲落地 + `NS_BraceLand` 扩散尘环 + `蓄势缓冲 · 缓冲落地`（`audio.impact kind=brace_land`）对比未蓄势 `重摔冲击` + `NS_MomentumImpact` 尘爆 + 镜头震动（`audio.impact kind=hard_land`）。
    - **切片 3b C3 实战演练**：`contact_shield` 青蓝护盾（`NS_ContactShield`）→ 破盾石弹 #1 挡弹（`shield_failed=2/4`，`mechanical.impact` 1436 J 火花）→ 石弹 #2 击碎过载崩解（`shield_failed=4/4`，`live=4`，361 kJ 爆发 + 火花）→ 石弹 #3 穿盾砸碎/损伤花岗岩墙（1499 J 机械撞击）→ `viscous_field` 黏滞减速场（`NS_ViscousField`）→ 石弹 #4 穿场降能。
  - 已停止并清理隔离演示服务（`voxim-momentum-s1-demo`、`voxim-momentum-s1-db`）及临时测试目录。
