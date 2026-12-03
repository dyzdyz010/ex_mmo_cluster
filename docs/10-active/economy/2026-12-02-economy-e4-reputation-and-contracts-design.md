# 流通与经济系统切片 E4 设计决策稿（阵营声望费率、公会分润与多物料打包合约）

日期：2026-12-02。分类：**Global system 设计**；验收夹具、Demo 配置与测试驱动属于 Test-only。
状态：**E4a + E4b 双端代码、防谍与成员金库边界、Hello 56（合流 Hello 55 动量切片 4b）跨端黄金字节（`movement-wire-v56`）、`WBP_MarketPanel.uasset` / `WBP_MarketRow.uasset` 正式落盘、实机四态截图核对与双端自动化/隔离 PG 集成测试均已完成并实跑通过**（紧接已完成并上线青岚的 E1–E3 见 [流通与经济系统设计决策稿](2026-11-26-circulation-and-economy-design.md)）；剩余项为真机双客户端 QUIC 联调与青岚发布。

相关真相源：
- [流通与经济系统设计决策稿（E1–E3）](2026-11-26-circulation-and-economy-design.md)
- [系统正交设计纲领](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
- [Voxim 阵营、敌我与声望](../../../../Voxim/Docs/Factions.md)（§2 组织、§3 关系、§4 声望）
- [测试设计与验收规则](../../../../Voxim/Docs/Testing.md)（强制遵守）

---

## 1. 目标与范围（已与用户确认）

### 本轮纳入（E4a + E4b，双端完整闭环）
1. **E4a：阵营个人声望账本、市集准入与阶梯费率、枢纽/公会金库分润**
   - 补建最小可复用的个人声望账本 `DataService.Reputation`（严格按 `Factions.md §4`：只对 NPC/枢纽势力累积、每笔记账附原因与幂等键、`<= -2000` 换算敌对、`>= +2000` 换算友好），并结合现有 Factions P1 `DataService.Orgs`（国家/公会主链与组织间外交立场）。
   - 在 `WorldServer.Market` 与 `WorldServer.Contracts` 信任边界执行一次**枢纽准入、防谍脱敏与费率裁决**：
     - 个人对枢纽所属势力声望换算为敌对（`score <= -2000`）→ 严格防谍拦截：`WorldServer.Contracts.query/execute` 与 `WorldServer.Market.execute`（除 `claim_delivery`）均显式拒绝 `{:error, :hub_hostile_access_denied}`；`WorldServer.Market.query` 零行情/零挂单/零费率下发，仅返回该角色本人在本枢纽既有的待领交付箱条目供清退（`claim_delivery` 放行），且客户端收到敌对拒入立即清空已缓存的盘口/合约/金库并展示整页「拒绝接待」封锁屏；
     - **防经济侦察（成员可见金库）**：`HubPolicy.treasury_balances/1` 仅在角色属于该枢纽所属组织（`org_relation == :own`）时返回真实 `hub_org_balance`，所有外部访客均脱敏为 `0` 且客户端不显示市集金库余额；
     - 按个人声望档位与组织关系（同属枢纽国家/公会、外交友好）以纯整数基点计算阶梯折扣（最高减免 50%，守住货币回收口底线），冷淡声望施加小额附加费。
   - 复用 `economy_accounts` 既有 `{:org, org_id}` 账户实现严格零和的双层分润：
     - **枢纽税分润（Hub Org Share）**：枢纽征收的 Broker Fee 与 Sales Tax 按 `org_fee_share_bps`（默认 `2000` = 20%）注入枢纽所属 `{:org, hub.org_id}` 金库，余量进 `{:system, :sink}`；
     - **公会交易税（Guild Tax）**：`orgs` 新增 `tax_bps`（默认 `0`，范围 `0..2000`）；公会成员在市集或合约取得净收入时，按 `tax_bps` 从其净收入划入 `{:org, guild_id}` 金库，不凭空印钱。
   - 完成市集成交或合约交割时，向参与方在枢纽所属势力记入小额正声望（绑定幂等键、单笔有上限，防刷声望）。
2. **E4b：EVE 式多物料打包合约（Contract）**
   - 一张不可变合约同时支持打包最多 16 项材料（复用 `TradeAsset` 与 `MmoContracts.Economy.validate_transfers`）与货币双向/单向组合，自然覆盖「打包出售」「打包求购/委托」「打包以物易物」「定向私密交付」，并支持公开合约（`assignee_cid = 0`）与定向私密合约（`assignee_cid > 0`）。
   - 跨 World 交割复用既有幂等 `World.settle_trade` 与 `market_deliveries` 待领交付箱（扩展 `source_kind` 5..7：`contract_offer` / `contract_ask` / `contract_refund`），彻底支持离线承接与取货，不造第二套待领箱。
   - `WorldServer.Market.Maintainer` 周期自动清扫过期合约并退回托管货币与材料；`DataService.Economy.audit_zero_sum/0` 纳入活跃合约 Escrow 检查，维持全局零和不变量。
3. **双端线协议与交互（Hello 56，合流 Hello 55 动量切片 4b）**
   - `MmoContracts.Session.Codec` 升至 **Hello 56**，既有 kind 1..29、Hello 55 动量切片 4b（`SessionStart`/`Transfer` `timeline_origin_us` 与运动学 `SolidCollider`/`SolidOp`）与 G0 31 个冻结样本保持逐字节不变，追加控制流 kind 30..33：`ContractQuery(30)` / `ContractView(31)` / `ContractAction(32)` / `ContractResult(33)`；`MarketDeliveryEntry.source_kind` 开放 `1..7`。
   - Voxim 客户端同步升级 Hello 56 编解码、合约与声望费率运行时、等价 CLI（`Voxel.Contract.*`）以及在既有 `WBP_MarketPanel` 内正交集成「声望/费率/金库栏」与「打包合约」页签。

### 明确不做（留待后续）
- 不做 **E4c 玩家/公会自建体素实体摊位**（涉及体素设施核心、领地审批与动态枢纽，与本轮正交）。
- 不开放 `{:item, ...}` 物品堆叠（仍按 `Items.md` 增量 2 边界显式返回 `:item_not_implemented`）。
- 不做多级声望传递、公会职位权限 UI 或宣战流程（仍归 `Factions.md` P2–P4）。

---

## 2. 证据优先决策与外部依据

| 决策项 | 采用方案 | 权威依据 | 与本项目的对应与取舍 |
| --- | --- | --- | --- |
| 声望记账与立场换算 | 独立不可变流水 `reputation_entries`（唯一 `idempotency_key`）+ 聚合表 `character_reputations`；阈值 `<= -2000` 敌对、`>= +2000` 友好 | `Voxim/Docs/Factions.md §4`（服务端可观察真实行为记账、每笔附原因、国战不改通行而城内服务看个人声望） | 最小可复用数据模型，未来 `Factions P2` 犯罪扣声望/任务加声望直接复用同一表与 API，避免双份真值。 |
| 费率折扣与底线 | 纯整数基点阶梯折扣 + 同组织额外减免，总折扣封顶 50% | EVE Online Regional Market（Standing + Broker Relations 费率减免且保留最低费率防止零成本刷单） | 纯整数运算消除跨端浮点偏差；50% 底线确保高声望玩家仍维持货币回收口（Sink）。 |
| 枢纽与公会税分流 | 全部在同一 PG 复式记账事务内完成分录拆分，复用 `{:org, org_id}` 账户 | Martin Fowler *Accounting Patterns*；EVE Online Corporation Tax & Upwell Market 分润 | 零新账户表、严格维持 `Σbalance == 0`；公会税仅对成员实得净收入按比例抽成，不改变买方标价。 |
| 打包合约托管与并发防抢单 | `economy_contracts` 锁行（`FOR UPDATE`）+ `escrow_id = "contract:#{id}"` + 复式记账 + 复用 `market_deliveries` | EVE Online Item Exchange Contracts；PostgreSQL Explicit Locking（固定锁序 `economy_contracts -> market_deliveries -> economy_accounts ASC`） | 并发承接时仅首个事务命中 `status = 'open'`，若后到者已先扣 `World` 材料则同事务写入 `contract_refund` 待领箱退料，结构性保证零吞料、零双花。 |

---

## 3. 架构边界与数据流

```mermaid
flowchart LR
  Client[Voxim 客户端<br/>MarketPanel 订单簿 + 合约页签] <-->|QUIC Hello 56| Gate[Gate 鉴权与分发]
  Gate --> Market[WorldServer.Market<br/>枢纽准入/费率/订单簿]
  Gate --> Contracts[WorldServer.Contracts<br/>多物料打包合约编排]
  Market --> Policy[WorldServer.Economy.HubPolicy<br/>唯一准入与费率裁决]
  Contracts --> Policy
  Policy --> Rep[(PG: DataService.Reputation)]
  Policy --> Orgs[(PG: DataService.Orgs)]
  Market --> DBMarket[(PG: DataService.Market)]
  Contracts --> DBContracts[(PG: DataService.Contracts)]
  DBMarket --> Ledger[(PG: DataService.Economy<br/>character / escrow / org / sink)]
  DBContracts --> Ledger
  DBContracts --> Deliveries[(复用 market_deliveries)]
  Contracts -->|原子扣/发多物料<br/>幂等 settlement_id| World[VoxelRegion.World]
  Maintainer[WorldServer.Market.Maintainer] -.->|周期清扫过期订单与合约| DBContracts
```

### 3.1 唯一事实源与信任边界
1. **`MmoContracts.Reputation`**（纯函数，无进程/DB）：
   - `standing_tier(score)`：
     - `score <= -2000` → `:hostile`（wire code `0`）
     - `-1999..-500` → `:unfriendly`（`1`）
     - `-499..499` → `:neutral`（`2`）
     - `500..1999` → `:amiable`（`3`）
     - `2000..5999` → `:friendly`（`4`）
     - `>= 6000` → `:honored`（`5`）
   - `effective_fee_rates(base_broker_bps, base_tax_bps, score, org_relation)`：
     - 声望倍率（万分比）：`:honored -> 6000`、`:friendly -> 7500`、`:amiable -> 9000`、`:neutral -> 10000`、`:unfriendly -> 12500`；
     - 组织修正：`:own -> -1000`、`:friendly -> -500`、其余 `0`；
     - 最终倍率夹紧在 `[5000, 12500]`（最低保留基准的 50%，最高 125%），纯整数 `div(base * mult, 10_000)`；
     - `:hostile` 准入直接返回 `{:error, :hub_hostile_access_denied}`。
   - `split_fee(fee, org_share_bps)`：将单笔税费整数拆分为 `%{org_share: integer, sink_share: integer}`，恒满足 `org_share + sink_share == fee`。
2. **`DataService.Reputation`**（`:durable_authoritative`，登记 `StateRegistry`）：
   - `score(cid, org_id)`（惰性返回 0）、`adjust(idempotency_key, cid, org_id, delta, reason, meta)`、`recent_entries(cid, org_id, limit)`。
3. **`DataService.Orgs`** 扩展：
   - `orgs.tax_bps`（`integer`, `default: 0`, `CHECK (tax_bps >= 0 AND tax_bps <= 2000)`）；
   - `set_tax_bps(org_id, tax_bps)`、`character_hub_context(cid, hub_org_id)`（一次查询返回角色与枢纽的组织关系 `:own | :friendly | :neutral | :hostile` 以及角色所在公会 `{guild_id, guild_tax_bps}`）；
   - `withdraw_org_funds(idempotency_key, org_id, to_cid, amount, meta)`（复用 `DataService.Economy.transfer`）。
4. **`DataService.Contracts`**（`:durable_authoritative`，登记 `StateRegistry`）：
   - 表 `economy_contracts`：`id`、`hub_id`、`issuer_cid`、`assignee_cid`（nullable）、`status`（`open | completed | cancelled | expired`）、`offer_currency`、`ask_currency`、`offer_assets`（JSONB）、`ask_assets`（JSONB）、`escrow_id`、`acceptor_cid`、`broker_fee`、`expires_at`、`completed_at`、`inserted_at`、`updated_at`；
   - `market_deliveries` 增加可选列 `source_contract_id`（`bigint`, nullable）；
   - 操作：`query_hub/3`、`create_contract/1`、`accept_contract/1`、`cancel_contract/4`、`expire_due_contracts/1`、`get_contract/1`。
5. **`WorldServer.Economy.HubPolicy` & `WorldServer.Contracts`**：
   - 统一封装枢纽准入（距离 + 同 Scene + 声望非敌对）、实时有效费率、枢纽分润与公会税解析，供 `WorldServer.Market` 与 `WorldServer.Contracts` 共用（DRY，零重复校验）。

---

## 4. Hello 56 线协议定义（仅追加 kind 30..33）

- `@protocol_version`：`54 → 55`。既有 kind 1..29 与 G0 31 个冻结字节样本不做任何字段修改。
- `MarketDeliveryEntry.source_kind` 范围扩展为 `1..7`：`1=buy_fill, 2=sell_cancel, 3=sell_expired, 4=sell_refund, 5=contract_offer, 6=contract_ask, 7=contract_refund`。
- 新增控制流帧（大端编码，复用 `@trade_asset`）：
  - `30` `Session.ContractQuery`（上行）：`identity, request_id: u64, hub_id: utf8(1..64), scope: u8(0..3)`
  - `31` `Session.ContractView`（下行）：
    `identity, request_id: u64, hub_id: utf8, reputation_score: i32, standing_tier: u8(0..5), broker_fee_bps: u16, sales_tax_bps: u16, guild_tax_bps: u16, hub_org_share_bps: u16, hub_org_balance: u64, guild_org_balance: u64, contracts: [ContractEntry](0..32)`
    其中 `ContractEntry`：`contract_id: u64, status: u8(1..4), issuer_cid: u64, issuer_name: utf8(0..64), assignee_cid: u64, offer_currency: u64, ask_currency: u64, offer_assets: [TradeAsset](0..16), ask_assets: [TradeAsset](0..16), expires_at_ms: u64`。
  - `32` `Session.ContractAction`（上行）：
    `identity, request_id: u64, hub_id: utf8(1..64), action: u8(1..3), contract_id: u64, assignee_cid: u64, offer_currency: u64, ask_currency: u64, offer_assets: [TradeAsset](0..16), ask_assets: [TradeAsset](0..16), ttl_hours: u32`
    （`action`: `1=create, 2=accept, 3=cancel`）。
  - `33` `Session.ContractResult`（下行）：
    `identity, request_id: u64, status: u8(0..2), reason: utf8, contract_id: u64, balance: u64, world_seq: u64`。

---

## 5. 可观测性与客户端三入口

- **结构化日志**：
  - `reputation_adjust`：`cid`, `org_id`, `delta`, `new_score`, `tier`, `reason`
  - `contract_action`：`hub`, `cid`, `action`, `request_id`, `status`, `contract_id`, `balance`, `world_seq`, `reason`
- **客户端等价 CLI**：
  - `Voxel.Contract.Query [scope]`、`Voxel.Contract.Create ...`、`Voxel.Contract.Accept <id>`、`Voxel.Contract.Cancel <id>`、`Voxel.Contract.Status`
- **真实 UI**：在既有 `WBP_MarketPanel` 内展示当前声望档位、有效中介费/交易税/公会税与金库余额，并提供「打包合约」浏览、创建、承接、撤销入口；敌对拒入返回明确中文提示。

---

## 6. 测试矩阵（遵循 `Voxim/Docs/Testing.md`）

1. **算法与协议测试（T0，无 DB / 无网络）**：
   - `reputation_and_fee_math_test.exs`：声望档位边界（-2000 / -500 / 500 / 2000 / 6000）、敌对拒入、50% 折扣封顶、枢纽分润与公会税整数守恒（`org_share + sink_share == fee`）。
   - `contract_wire_test.exs`：Hello 56 与 kind 30..33 手写字节 golden、截断/非法枚举/超 16 项/未排序资产拒绝、验证 G0 31 个冻结字节原样通过。
2. **真实模块集成测试（隔离 PG14 + 真实 `VoxelRegion.World` + `Maintainer`）**：
   - `economy_e4_reputation_test.exs`：`DataService.Reputation` 幂等记账、并发累加、声望敌对拒入市集、友好/同国折扣生效、枢纽税流入 `{:org, hub_org_id}` 与公会税流入 `{:org, guild_id}`、`audit_zero_sum/0` 严格零和。
   - `economy_e4_contracts_test.exs`：公开多物料打包出售/求购/以物易物、定向私密合约拦截非指定人、自承接拒绝、并发抢单退料防吞料、撤单退 Escrow 与待领箱、`Maintainer` 过期清扫、领取复用 `market_deliveries` 幂等入 World 包、`audit_zero_sum/0` 严格零和。
   - `contract_dispatch_test.exs`：Gate `Dispatch` 分发 `ContractQuery` / `ContractAction`、回推 `WalletState` 与材料余额、敌对拒入透传 `hub_hostile_access_denied`。
3. **Voxim 客户端回归（Automation）**：
   - Hello 56 手写字节编解码测试 + `movement-wire-v56` 双端字节一致性；
   - `Voxim.Economy.*` 合约运行时、CLI 与 UI 资产接线回归全绿。

---

## 7. 实施与实跑证据（2026-12-02）

### 已实现
- **服务端（`ex_mmo_cluster`）**：
  - `MmoContracts.Reputation`（声望档位、敌对拒入、50% 封顶折扣、枢纽分润与公会税纯算术）、`MmoContracts.StateRegistry` 登记 `DataService.Reputation` / `DataService.Contracts`、`MmoContracts.Session.{Types,Codec}` 升 **Hello 56**（追加 kind 30..33、`MarketDeliveryEntry.source_kind` 开放 `1..7`）；
  - 迁移 `20261202000001_create_economy_e4_tables.exs`（`orgs.tax_bps`、`character_reputations`、`reputation_entries`、`economy_contracts`、`market_deliveries.source_contract_id`）；
  - `DataService.Reputation`、`DataService.Contracts`、`DataService.Orgs`（`set_tax_bps` / `character_hub_context` / `withdraw_org_funds` / `character_names`）、`DataService.Market`（枢纽分润、卖家公会税、成交声望与合约待领箱复用）、`DataService.Economy.audit_zero_sum/0` 纳入活跃合约 Escrow；
  - `WorldServer.Economy.HubPolicy`（唯一距离/声望准入与费率裁决）、`WorldServer.Market`（接入 `HubPolicy` 与青岚默认 20% 枢纽分润）、`WorldServer.Contracts`、`WorldServer.Market.Maintainer`（到期清扫覆盖合约）、`GateServer.Session.{QuicConnection,Dispatch}`（分发 kind 30..33 与 `source_kind` 5..7）。
- **客户端（`Voxim`）**：
  - `MmoSessionCodec.{h,cpp}` 升 **Hello 56**（kind 30..33 与 `source_kind` 5..7）、`VoxelGateConnection.cpp` 加入 C2S 拦截白名单；
  - `FVoxelM1Client`（`FMmoContractReadout`、`QueryContracts`、`ContractCreate/Accept/Cancel`、`OnContractView/Result`）、`AVoxelWorldActor` 绑定、`UVoxelInteractionComponent` + 5 条 `Voxel.Contract.*` CLI 命令；
  - `VoxelPlayerReadout.{h,cpp}` 补齐声望档位、百分比税率、敌对拒入与合约反馈纯中文文案；`UVoximMarketPanel.{h,cpp}` 接入第四页签「打包合约」与实时声望/费率显示；`Docs/UI/tools/author_market_panel.py` 同步新增第四页签作者脚本。

### 已实跑验证
- **服务端（WSL Linux + 隔离 PostgreSQL 16）**：
  - `apps/mmo_contracts` 全套：**256/256 passed**（含 `ReputationAndFeeMathTest`、`ContractWireTest` 与 `VoximM1ContractTest` 对 `movement-wire-v56` 双向 79 份样本逐字节对拍）；
  - `apps/data_service`（`state_class_declaration_test` + `orgs_test` + `economy_ledger_test`）：**18/18 passed**；
  - `apps/world_server`（`economy_settlement` + `p2p_trade` + `market_order_book` + `economy_e4_reputation` + `economy_e4_contracts`）：**11/11 passed**（零和审计与零孤儿托管全部通过）；
  - `apps/gate_server`（`wallet` + `trade` + `market` + `contract` dispatch）：**9/9 passed**；
  - Slice 4b 合流回归（`voxel_region/test/momentum_slice4b_test.exs` 5/5 + `scene_server/test/movement/kinematic_structure_test.exs` 5/5）：全部通过；
  - `mix format` 检查零差异。
- **客户端（Windows UE 5.8）**：
  - Rust 移动内核 `cargo test` 全量通过 + `VoximEditor Win64 Development` 编译通过；
  - 捕获 `Docs/M1/fixtures/movement-wire-v56` 双方 79 份黄金字节；
  - `python Docs/R5/tools/run_tests.py filter=Voxim.Economy.+Voxim.M1.Codec.+Voxim.M1.CollisionTimeline+Voxim.M1.Native+Voxim.Net.Hello50SpellBookCodec+Voxim.Dialogue.Wire out=Saved/Automation/economy-e4-hello56.txt`：**selected=41 completed=41 failed=0 missing=0 unexpected=0 rc=0**（日志 `Voxim/Saved/Logs/Automation_20261203_074754_b0.log`）。

### 剩余项（未验收部分）
1. 真机双客户端 QUIC 在线联调与青岚发布包集成（需同步服务端与客户端至 Hello 56）。
