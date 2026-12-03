# mmo_contracts

Hemifuture 体素 MMO 服务端**承重契约的单一来源**(纯库,无监督树)。

`MmoContracts.Session.Outbound` 定义 Scene 发给连接 owner 的三个 OTP 消息，
不依赖 Gate，不拥有队列、网络或世界状态；Gate 的 Sink 复用该契约并持有传输实现。

承载[冻结架构规范](../../docs/30-reference/overview/HEMIFUTURE-MMO-架构设计规范-v2.0.1-冻结稿.md)（含 v2.0.2 反哺修订）中
跨 app 共享的**信封与分类**,使 gate / world / scene / data 各层引用同一份定义。

迁移主线见[架构对齐记录](../../docs/20-archive/voxel-authority/2026-06-14-architecture-triage-and-alignment.md)；
本 app 由其**梯队 0 · 契约骨架前置**引入（[契约骨架记录](../../docs/20-archive/infra/phase-align-0-contract-skeleton.md)）。

## 模块

2026-10-17（Global system）：`priv/voxim_materials.json` 是移动阻挡与附件支撑元数据的唯一来源，
`blocks_movement` 与 `supports_attachments` 分别消费。所有原材料的支撑资格保持原阻挡值；
仅 65 荷花、73 荷叶改为不阻挡且仍可支撑。客户端由 `Voxim/Docs/M1/tools/generate_collision_materials.py` 生成。
既有 `blocking_hash` 身份槽采用 `voxim-blocking-v2\n`、u16BE 项数、按 ID 排序的
`[id:u16BE, blocks:u8, supports:u8]`；它继续进入 Session `profile_id`，任一支撑值变化也会失配。
材料 id/name、属性发布目录、wire 40、世界 manifest 和 pinned kernel 均不变。
Test-only 回归：本 app 的 `voxel_material_catalog_test.exs`，voxel_region 的
`attachments_test.exs`、`prefab_definition_test.exs`、`prefab_macro_world_test.exs --only lotus_contract`。

| 模块 | 职责 | 规范 |
|------|------|------|
| `MmoContracts.StateClass` | PERS-5 状态四分类(durable_authoritative / runtime_authoritative / derived / ephemeral)单一来源与校验 | PERS-5/6/8、AUTH-2/15 |
| `MmoContracts.Envelope.*` | FROZEN-5 信封 typed struct 骨架(命令/系统命令/事件/时间/复制/持久化分类 + subtype) | FROZEN-5、AUTH-1/3/11、EVENT-2、TIME-* |
| `MmoContracts.CellId` | cell_id `(level, morton)` 与 v2.0.2 `region_id` 聚合等价 | CELL-2/3 [v2.0.2] |
| `MmoContracts.StateRegistry` | 状态持有者分类登记与"未分类禁入生产"完备性校验 | PERS-5 |
| `MmoContracts.VoxelSpatialContract` | 完整 XYZ tile/near window 与 full32km pack 边界的共享纯空间契约 | AUTH-2、VOXEL baseline gate |
| `MmoContracts.WorldPackIndex` | 32km full-authority baseline pack/index 覆盖校验、payload shard grid / 线性全 shard 摘要 / 单 shard 计划与 radius 滑动窗口数学 | AUTH-2、PERS-5、VOXEL baseline gate |
| `MmoContracts.WorldPackShard` | `.vxpack` payload shard footer-table 编码、按 local coord 读取、footer entry 覆盖摘要 | AUTH-2、VOXEL baseline payload |
| `MmoContracts.Harm` | 角色来源作用的唯一许可判断（显式战斗范围 `{下界, 上界)`，`nil` = 本场禁伤）。纯值校验，无运行时状态。魔法 v2 切片 6 由 `SceneServer.Movement.Harm` 迁入：Scene 的工具候选、投射物采样与 Player 接纳，以及 World 的驱散脉冲（作用于他人结构与他人前摇）共用这一份规则，World 不调用 scene_server（铁律 6） | 落地稿 D6、决策稿 Q6-3、设计 §14.0 Q7 |
| `MmoContracts.WorldTime` | 昼夜钟（floor 除模，根治纪元前负数缺陷）、天气分钟、三模式日历钟与运行时单一配置真相源 `configured/0`（`:mmo_contracts, :world_clock`） | [天气与世界钟设计稿](../../docs/10-active/cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md) |
| `MmoContracts.Weather` / `Weather.Config` | 全服权威 P1 7 型半马尔可夫天气生成器、Rymes–Myers 逐日曲线、四季呈现语义求值、区间插值（风向 360° / 季相 4.0 最短弧）与单次信任边界配置校验；离线标定/导出/Blake3（`Calibration`、`Blake3`、`mix voxim.weather.export`）位于 `tools_lib/`，`MIX_ENV=prod` 不编译 | 同上（Hello 56） |

## 纪律

- **只放契约**(类型、struct、校验、版本字段),不放运行时行为,不依赖任何 sibling app。
- 现行 Session/Voxel 的纯字节编解码也在此库；Reducer、World、鉴权与会话状态仍由业务 app 持有。
- 信封演进遵循 FROZEN-2/4:envelope 与兼容规则冻结,payload 走版本化;字段**只追加不破坏**。

## 测试

当前分支 `magic-v2-p1` 的 Hello 为 46（顺延自 master Hello 45 拟态去重力 `flags` 位掩码），唯一版本来源为 [`Session.Codec.protocol_version/0`](lib/mmo_contracts/session/codec.ex)，在线只接纳该版本；这表示源码状态，不代表已发布或完成真实客户端验收（分支开发服为 probe，P1 闭环后与 Voxim 同版本合入 master）。
Hello 46 是魔法 v2 切片 3 的线协议：0x82 v2 删去偏移 125–136 的 12 B 拟态 id（127 + n B，程序为 IR v2）、0x83 v2 为 161 B（偏移 33 改报 Ω_eff `resolution_eff`、49 改报 S·P，73 起 11 个 f64 报价扩展）、施放记录 v2 加 `fail_step` 与每步 `part_index`；布局与位序见 [切片 3 决策稿 §3](../../docs/10-active/magic/2026-11-19-slice3-protocol.md)，冻结样本 `test/fixtures/wire-v2-samples.json` 与 Voxim 测试共读（`test/mmo_contracts/magic_wire_test.exs`）。
切片 4a（仍为 Hello 46）一次定型结构字节：PropertyBatch 的 `semblances` 字段改名 `structures`，135 B 拟态记录换成 160 B 结构记录 v2（前 135 B 偏移不变，`flags` 第 0 位 `ends_on_contact`、第 1 位 `massless`，`live` 0 删除 / 1 存在 / 2–6 终止事件，≥ 7 拒绝），并在 `casts` 之后追加 `structure_states`（20 B 状态增量，只在增量批出现、与同批结构记录不重 id）；不保留旧记录的兼容解码。布局见 [切片 4 决策稿 §3](../../docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md)，字段值样本 `voxel_region/test/fixtures/magic/structure-v2-samples.json` 由服务端产品函数产出，线字节仍在 `wire-v2-samples.json`。
Hello 49（能量爆发）：PropertyBatch 在 `structure_states` 之后追加 `bursts`（u32 长度 + 每条 69 B，大端，按 (source, ref) 严格升序；`source` 1 = 结构终止，`ref` = 结构 id；`t0_us`、`center`、`radius_m > 0`、`energy_mj > 0`（整数 mJ）、`temperature_k ≥ 0`，浮点必须有限），只在增量批出现，完整批带爆发即拒绝；其余字节不变。编解码 `Voxel.Codec.encode_bursts/1`、`decode_bursts/1`，布局与规则见 [爆发决策稿](../../docs/10-active/magic/2026-11-29-burst-event-hello49.md)；golden 与反例在 `wire-v2-samples.json`（`burst_*`、`property_batch_bursts`）。
Hello 56（全服权威天气与世界钟）：`Session.Wire` 新增 `:i64` 大端有符号 64 位整数；`Session.Codec` 预留 control kind 30..33 给经济 E4，新增 kind 34 `Session.WorldClock`（61 B）与 kind 35 `Session.WeatherFrame`（324 B，内嵌 137 B `WeatherSample`，入口一次校验物理有限上下界、循环角域与四季权重和），测试见 `test/mmo_contracts/weather_wire_test.exs`、`weather_test.exs`、`world_time_test.exs`。
Hello 44 新增生产 action 6 徒手分选、7 取消（8 保留且拒绝），工具 24 `ore.sort`；Hello 42 追加公共生命字段，43 调整 g=6 区域战斗工具语义，见 [M1 唯一规范 §2.1](../../../Voxim/Docs/M1/plan.md#21-身份时间与-wire) 与 [交互设计 §6.3–6.4](../../../Voxim/Docs/Interaction-Targeting-Design.md)。

R7-B6（Global system，Hello 9 时引入的增量字节）：`voxel_property_state` 在温度与可选电路后追加
`burning u8 + remaining_fuel_j f64 + power_w f64`（大端，17 字节）。存在 `burning` 的合法权威行同时提供温度与两个数值，
熄灭仍发送剩余燃料；纯燃烧帧为 146 字节，电路与燃烧共存为 208 字节，普通 HP/温度/电路前缀不变。
`test/mmo_contracts/combustion_wire_test.exs`（Test-only）覆盖版本拒绝、能量量纲、熄灭、电路共存及属性批次传输。

```
mix test apps/mmo_contracts/test
```

纯库,无需 Postgres。

## Voxim M1 G1：现行 wire owner

当前唯一客户端为同级 `Voxim`；归档客户端不进入开发与验证。G1 抽取边界见
[`2026-09-08-voxim-m1.md`](../../docs/10-active/movement-sync/2026-09-08-voxim-m1.md) 与
[`G1 brief`](../../../Voxim/Docs/M1/briefs/G1.md)。此次依据原生产 serializers 和 G0 的 31 个冻结向量做机械抽取，
没有设计新字节布局。纯编解码不依赖 sibling app；直接使用的 OTP `:crypto` 已声明，无监督树。

公共接口保留原 arity、tuple/map 形状与返回类型：

- `MmoContracts.Session`：当前 request/reply 类型；`Session.Codec.decode/1` 返回 `{:ok, tuple}` 或原错误，
  `encode/1` 返回 `{:ok, iodata}` 或原错误。只承接 auth/enter/heartbeat 与 result，旧 Enter Position 仍是 **UE/cm**。
- `MmoContracts.Voxel`：coord/skins/coarse/entry/transaction 类型；`Voxel.Codec.decode/1`、`encode/1`
  承接 `0x70/0x76/0x78` 上行和 `0x68/0x77/0x79` 下行（及原有单编辑编码）。帧字段保持大端，日志内容原样透传。
- `Voxel.Codec.encode_request/2`、`decode_request/1`、`encode_reply/2`、`decode_reply/1`：VXRQ/VXRS，小端；
  编码返回 iodata，解码返回 `{:ok, content_version, items}` 或原错误。
- `Voxel.Codec.payload_header_bytes/0`、`encode_payload/5`、`decode_payload_header/1`、`decode_payload_body/1`、
  `stamp_payload_seq/2`、`body_hash/1`：VXR4 头、zlib 和原 MD5 内容 hash；未改变 body、压缩或 content_version。
- `Voxel.Codec.encode_entry/1`、`decode_entry/1`、`encode_transaction/1`、`decode_transaction/1`、
  `encode_coarse/1`、`decode_coarse/1`：现行小端日志、事务与六面粗格表皮。
- `Voxel.Payload`：从旧 `VoxelRegion.Payload` 原样迁入的不可变 struct；保留 `extent/0`、`origin/1`、
  `cell_index/1`、`local/2`、`in_span?/1`、`decode/1`、`decode_body/1`、`material/2`、`skins/3`、`value/2`、
  `encode/4`。CSR 编解码、材质覆盖派生与贴图池去重只在此实现；业务 World 直接消费此值。
- `Voxel.Skins.uniform/1`、`canonical/1`、`trivial?/2`：原 Reducer 的纯值表示规则；Reducer 仍独占 LOD reduction。
- 两个 codec 的 `is_opcode/1`、`is_message/1` 是路由 guard；常量跟随字节 owner，Gate 无重复 opcode 表。
  `Voxel.Fields` 保留旧字段边界检查 `u8!/2`、`u16!/2`、`u32!/2`、`u64!/2`、`world_micro!/1`、`face_normal!/1`，
  当前编辑和旧 surface-element 编码共用，避免重复同一字段规则。

Gate 的 `Session.Sink.encode/1` 只按 guard 选择上述 owner；QUIC 连接按通道直接调用对应 codec 解码。
旧 `GateServer.Codec`（TCP/WS、fast-lane、chunk 协议）已于 2026-09-30 随旧客户端删除。
新 Movement 的纯类型与 codec 由下述 C1 提供；固定 60 Hz 权威移动、QUIC 与 canonical bootstrap/Ready 已接入正式链路，M1 完成状态与保留的性能缺口见 [验收记录](../../../Voxim/Docs/M1/acceptance.md)。G1 只记录早期字节 owner 抽取，不代表这些运行时仍待实施；新移动无旧协议兼容义务。

G0 普通测试直接调用新 owner，期望仍为同级 Voxim 的原 31 个二进制文件；不再 require sibling 源码。
历史 manifest 中的旧源路径/hash 只是捕获来源，不是现行所有权或测试前置条件。历史捕获由 Voxim 工具从固定 Git
版本读原 serializers，写临时 corpus；不再用现行 owner 冒充抽取前来源。当前验证仅在 Linux/WSL 运行：
`mix test --no-start`（本 app）；跨 app 回归见 Voxim `Docs/M1/reports/G1.md`。

## Voxim M1 C1：新领域消息与不可变值

唯一规范为同级 Voxim `Docs/M1/plan.md` §2，实施证据见 `Docs/M1/reports/C1.md`。
`session/types.ex`、`movement/types.ex`、`voxel/types.ex` 定义对应领域的必填 struct；
`Voxel.ChunkOccupancy`、`CanonicalSnapshot`、`CanonicalDelta` 恰为 §2.3 的不可变跨 app 值，
没有 Scene、订阅、槽推进、缓存或监督树。

- `Session.Codec.encode/1` 的 struct 分支及 `decode/1` 的 `0xFF` 分支承接全部十种 M1 Session 消息，旧 tuple/opcode 分支保持原入口。
- `Movement.Codec.encode/1`、`decode/1` 承接 InputBatch、OwnerAck、Snapshot；`axes/1` 从合法量化 InputFrame 还原单位圆轴。
- `Voxel.Codec.encode_m1/1`、`decode_m1/1` 承接 CollisionApplied、CanonicalBootstrap、TimelineFence；旧 R6 编码与入口保留。
- 每个领域拥有自己的 kind/字段顺序及网络检查，`Session.Wire` 只复用 envelope 和基本字段读写；decoder 返回 `{:ok, struct}` 或 `{:error, :invalid_m1_message}`，不交付半解析值。编码器消费内部合法值，返回 `{:ok, binary}`；无传输 stream framing。
- `Session.Codec.encode_profile/1` 返回 154 字节（19 个 `f64` + 2 字节 `60Hz`），导出 −0 规范为 +0；`profile_id/2`（前缀 `voxim-profile-v2\n`）第二参为 raw32 blocking_hash。网络 profile 拒绝非规范 −0 与非法物理域，state 的有限负数及 ±0 全部合法。
- `Session.Codec.yaw_forward/1`、`yaw_delta/2` 实现 canonical Y-up yaw 与正向半圈规则；`pre_auth_close/1` 接受 reason 1..13，13 仅用于未分配 identity 的认证拒绝。鉴权、身份匹配和关闭连接仍属 T1。
- 完整内嵌 R6 仍由原 `Voxel.Codec.decode_payload_body/1` 与 `Payload.decode_body/1` 解析。新触达的网络边界拒绝错误长度、范围外 CSR 引用、非法 extent 和未消费 body 尾部；`Payload.max_body_bytes/0` 是格式的格数/六面/u16 贴图库容量，不是运行时预算。所有旧合法 bytes 不变。

从本 app 运行 `mix test --no-start test/mmo_contracts/voxim_m1_contract_test.exs`；全纯库回归为
`mix test --no-start`，无需加载 sibling app 或原生 NIF。两端实际 encoder 各产 36 个 envelope 及 profile/hash，
冻结于同级 Voxim `Docs/M1/fixtures/movement-wire/`；其中 `input-slot-scenarios.json` 仅定义供 S1 消费的事件/期望数据，
C1 测试只检查其消息字节和值，不实现第二个槽运行时。

VXRD/version13 是原terrain与版本化基础尾的显式包装，加中性的稀疏树冠身份/锚点、呈现残余及残余Structure。唯一编解码为 Voxel.Payload / Voxel.Canopy；布局与验证见 docs/10-active/cross-cutting/2026-09-21-prefab-macro-cells-design.md 的2026-10-17节。旧v4..12语义保持。

物品线测试：`mix test --no-start test/mmo_contracts/ore_sort_wire_test.exs test/mmo_contracts/voxim_m1_contract_test.exs test/mmo_contracts/voxim_current_wire_test.exs`。历史 G0 与双方 v42/v43 文件不改写；Hello 44 以冻结样本只替换版本字段形成独立期望，拒绝 v42/v43，不将派生期望称为 UE 44 捕获。真实 UE 44 golden 与客户端端到端验收仍需联调。
