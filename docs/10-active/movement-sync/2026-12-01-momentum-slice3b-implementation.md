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
- 2026-12-01（服务端 + 协议 Hello 52）：完成魔法目录 v6（最终发布 `291cf1150cb151859a2d7e713198277f316239520b4ff180363ec97a9256c9f9.json`，开放 `cpl.contact`、`mech_dissipation`、`contact.hit`、`contact.enabled` 与 3 个预设）、`mmo_contracts` Hello 52（`coupling_mask` 0..63、`PropertyBatch.bursts` `source=2` `:mechanical_impact`）及 `voxel_region` C3 完整求解（`Semblance.segment_aabb/5`、`Projectiles.flown/4` 地形/结构/人物三路竞争、`Structures.hit_structure/6`、`Structures.apply_viscous_damping/5`、`Bursts.mechanical_impact/6`）。
  - 验证：`mmo_contracts` 全量 **241/241 通过**（含 `movement-wire-v52` 双向黄金字节对拍）；`voxel_region` `momentum_slice3b_test.exs` **11/11 通过**；`scene_server` `cast_action_test.exs` + `momentum_test.exs` **15/15 通过**。
- 2026-12-01（客户端 Hello 52 + 动量与 3b 全链路表现 + 资产）：完成 `FMmoPrediction` 撞击/击退表现事件队列与去重、`AVoximM1Character` 蓄势蹲姿与 0.35 s 缓冲落地/重击动作与扫掠安全相机反馈、`AVoximRemoteCharacter` 远端 Δv 受击表现、`UVoxelAudioComponent::PresentImpact`、HUD 蓄势徽章与撞击提示、`DA_MagicCatalogV5` 同步至 `291cf115...`、新增 1 个动画资产（`AS_BracePose`）、7 套半透明 HLSL 特效材质/实例、6 套 Niagara 系统（`NS_BraceLand`、`NS_MomentumImpact`、`NS_MomentumKnockback`、`NS_ContactShield`、`NS_ViscousField`、`NS_MechanicalImpact`）及 8 个表现目录原子并入 `DA_PresentationCatalog`（共 37 键）。
  - 验证：`VoximEditor Win64 Development` 编译通过；UE Automation `Voxim.M1.Codec.*`、`Voxim.M1.Prediction.ImpactAndImpulsePresentationEvents`、`Voxim.Magic.*`、`Voxim.Presentation.*`、`Voxim.Dialogue.Wire`、`Voxim.Economy.WalletWire` 全部通过。
- 2026-12-01（真实 UE5.8 `L_Qinglan` + WSL `voxim_server` Hello 52 实机视觉复验与根因修复）：
  - **实机视觉复验暴露并根治 4 处真实缺陷**：
    1. **护盾挡弹后 `structure_states` 缺少空间投影字段导致 `World` 崩溃**：`Structures.settle_shield_hit`（`structures.ex:1302`）原写入裸线编码表而非 `record(shield_entry.body, wire, 1)`，触发 `PropertyObservation.in_window?/2` 崩溃。已修复并在 `momentum_slice3b_test.exs` 补回归测试。
    2. **破盾石弹砸中无伤体素时 `KeyError :hp` 导致 `World` 崩溃**：`Structures.apply_voxel_mechanical_hit/4`（`structures.ex:1438`）原假设射线命中表带 `:hp` 键。已改为经 `VoxelRegion.World.Canonical.property_state(state, target)` 派生规范属性行，并在 `momentum_slice3b_test.exs` 补无伤体素回归测试。
    3. **施法前摇误触发蓄势蹲姿态**：`VoxelMagicPresentation.cpp:564` 原判 `IsBraceHeld() || InputLimit < 0.99`，但施法前摇也会把 `input_limit` 设为 `0.35`。已改为仅在 `LocalM1->IsBraceHeld()` 为真时进入蓄势蹲。
    4. **切片 3b 两个驻场预设维护功率过高、实机仅存活 0.72–0.83 s 即衰竭**：初版 `contact_shield`（`0.9×1.2×0.9 m`，80 kJ）与 `viscous_field`（`1.0×1.0×1.0 m`，100 kJ）维护功耗 >108 kW。已收敛为实用战斗规格：`contact_shield` 薄盾板（`0.20×1.20×1.20 m`，450 kJ，总价 784.8 kJ，`life_s = 20.53 s`）与 `viscous_field` 黏滞柱（`0.60×1.00×0.60 m`，500 kJ，总价 1001.3 kJ，`life_s = 16.06 s`），更新目录至 `291cf115...json` 并同步 `DA_MagicCatalogV5`，同时在 `momentum_slice3b_test.exs` 加入 `q.life_s >= 10.0` 回归门禁。
  - **5 组真实 `L_Qinglan` 实机截图（已逐帧人工/视觉审查 `Saved/Tests/momentum-s3b-visual-verify/`）**：
    1. **蓄势缓冲蹲 + 12 m 缓冲落地**（`brace_crouch_and_land`）：按住 `LeftControl` 清晰呈现深前倾蓄势蹲姿态（`AS_BracePose`）与左上 `蓄势缓冲` 徽章；12 m 蓄势着陆（14.68 m/s，8016 J）切为 `蓄势缓冲 · 缓冲落地`，播放屈膝吸收动作（`MM_Land`）并生成扩散缓冲尘环（`NS_BraceLand`），无重摔外伤。
    2. **12 m 未蓄势重摔冲击**（`unbraced_fall_impact`）：14.51 m/s（7826 J）硬着陆显示 `重摔冲击` 提示、冷青白冲击环 + 径向尘云 + 高亮动能火花（`NS_MomentumImpact`）、踉跄受击动作（`MM_HitReact_Front_Med_01`）与左下躯干/腿部橙色创伤标记。
    3. **火球冲击波击飞**（`knockback_blast`）：施法前摇保持站姿无误蹲，权威 `momentum.impulse`（`delta_speed = 6.22 m/s`）触发 `冲击击飞` 提示、方向性青白气浪锥（`NS_MomentumKnockback`）与受击姿态，随后落地衔接 `movement.impact`。
    4. **破盾石弹砸木墙（`Burst source=2`）**（`slice3b_c3_showcase`）：站姿投掷无误蹲，命中木墙权威触发 `Burst(source=2, :mechanical_impact, 1476 J)`，画面呈现冷白撞击闪光、翻涌尘云与钢青色高速溅射火花（`NS_MechanicalImpact`）并正常扣除体素血量、服务端零崩溃。
    5. **切片 3b C3 护盾 + 黏滞场 + 石弹撞盾与连锁崩解**（`slice3b_c3_showcase`，`s3b_vis_c3_5`）：经 10 MJ 蓄能石正式 `draw_2mj` 充能后同框释放冰青色晶格薄盾 `contact_shield`（`NS_ContactShield`）与琥珀紫红旋涡力场 `viscous_field`（`NS_ViscousField`）；`kinetic_boulder` 拖曳亮白气锥直击护盾触发 `voxel_structure_contact`（`hit=structure`）与 `NS_MechanicalImpact`，随后近距释放剂量引发护盾过载崩解（`live=4`，270 kJ 碎裂闪光与黑曜碎片飞溅）并连锁震碎邻近黏滞场（`live=4`，335 kJ 二次冲击云）。
  - 临时隔离验证环境（`voxim-s3b-verify`、`voxim-s3b-verify-db`）已全部停止并清理。
