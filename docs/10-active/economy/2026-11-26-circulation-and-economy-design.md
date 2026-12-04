# 流通与经济系统设计决策稿（货币账本、面对面交易、EVE 式订单簿市场）

日期：2026-11-26。分类：**Global system 设计**；验收夹具、Demo 市场种子配置与测试驱动属于 Test-only。
状态：**切片 E1（货币账本 + 钱包）、切片 E2（面对面安全交易 + 给予）、切片 E3（EVE 式区域订单簿市集 + NPC 种子单 + 待领交付箱）已合入双仓主分支（`ex_mmo_cluster` `master` / `Voxim` `main`），完成同镜像双端冒烟并随 `20261130-qinglan-r2` 线上热切上线；切片 E4（E4a 阵营声望账本/阶梯费率/敌对拒入/枢纽与公会分润 + E4b 多物料打包合约，合流 Hello 55 动量切片 4b 后顺延为 Hello 56）双端代码、防谍隔离、`WBP_MarketPanel`/`WBP_MarketRow` 蓝图落盘与实机四态截图、跨端 `movement-wire-v56` 黄金字节与自动化/隔离 PG 集成测试均已完成并实跑通过**（详见 [E4 设计决策稿](2026-12-02-economy-e4-reputation-and-contracts-design.md)）。剩余项为真机双端 QUIC 联调与后续 E4c 实体摊位。

相关真相源与设计前提：
- [Voxim 运行时边界](../../00-current-truth/design/server/voxim-runtime.md)
- [系统正交设计纲领](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
- [Voxim 物品与生产闭环](../../../../Voxim/Docs/Items.md)（增量 1 贫/富铜矿与徒手分选已合入）
- [Voxim 阵营、敌我与声望](../../../../Voxim/Docs/Factions.md)（声望与商店/委托/罚金接缝）
- [测试设计与验收规则](../../../../Voxim/Docs/Testing.md)（强制遵守）

---

## 1. 目标与非目标

### 目标
1. **立刻让现有物质流动并产生价值**：先支持流通现有的全部生产材料（矿石、铜精矿、铜、器件、木材、食物等），资产模型预留物品堆叠槽位，无缝承接 `Items.md` 增量 2。
2. **建立可信的统一基础货币**：采用单一整数最小单位货币（禁止浮点），以 PostgreSQL 不可变复式记账账本作为唯一真值，天然支持跨 Scene、离线审计与防刷钱。
3. **交付两类首批可玩经济循环**：
   - **面对面双边安全交易（P2P Trade）**：含“改价重置锁定”防骗机制与托管原子交换；单边为 0 即自然覆盖 `Items.md §8` 的“面对面给予”，不另建第二套通路。
   - **EVE 式区域订单簿市场（Order Book Market）**：一套撮合引擎统一承载 **NPC 种子收购单（Buy Order）**、**NPC 种子出售单（Sell Order）** 与 **玩家限价/即时买卖单**；配合站点待领交付箱支持离线成交，内置中介费（Broker Fee）与交易税（Sales Tax）作为核心回收口，后续直接由 `Factions.md §4` 声望调节费率与准入。

### 非目标（本阶段不做）
- 不改造 `VoxelRegion.World` 现有 `material_balances` 的存储位置（不搬迁 `globals` blob，不阻塞当前 Scene 分块主线）；材料仍由 `World` 拥有，通过幂等收据与货币账本协作。
- 不做多国货币/汇率、跨服物流邮寄、多物料打包合约（Contract，后续需要时独立扩展）、玩家自建实体摊位（留作 E4+ 后续增量）。
- 不做复杂动态宏观 AI 调价器；NPC 种子单先采用可配置价格与周期补量。
- 不修改 G0 冻结的 31 个线协议样本。

---

## 2. 证据优先决策与外部依据

| 决策项 | 采用方案 | 权威依据 | 与本项目的对应与取舍 |
| --- | --- | --- | --- |
| 货币记账模型 | 不可变复式记账（Accounts + Transactions + Entries，零和约束） | Martin Fowler, *Analysis Patterns* (Accounting Patterns)；EVE Online / Albion Online 经济账本实践 | 每笔货币移动由借贷分录组成且 `Σamount = 0`，投放进出 `:faucet`、税收/购入进 `:sink`，杜绝单边改余额导致的刷钱与幽灵通胀。 |
| 并发转账防死锁 | PostgreSQL 行锁 `SELECT ... FOR UPDATE` + 严格按 `account_id ASC` 排序加锁 + 唯一 `idempotency_key` | PostgreSQL Official Documentation — *Explicit Locking* (Row-Level Locks & Deadlocks) | 所有涉及多账户的 PG 事务按主键升序锁行，结构性消除死锁；网络重试经唯一幂等键直接返回已提交结果。 |
| 跨 World 与 PG 的原子结算 | 托管账户（Escrow）+ 持久化结算单 + 唯一裁决点 + 幂等收据恢复（Saga），**不用阻塞 2PC** | Martin Fowler / 分布式系统 Saga & Transactional Outbox 实践；本仓 `AGENTS.md §2.1` 自维护不变量 | `VoxelRegion.World` 是内存单写者 GenServer + overlay log，若持 PG 行锁跨节点做 2PC 会阻塞体素热路径。改由 PG 先托管资金 → World 单笔原子裁决材料并写持久化收据 → PG 终结或退回，配合超时恢复协程实现最终原子且零刷料/零刷钱。 |
| 货币回收口（Sink） | 百分比中介费（Broker Fee）+ 成交交易税（Sales Tax）+ NPC 种子卖单收入（后续扩展地块/审批/宣战费） | EVE Online Regional Market 设计（Broker Fee 预扣防垃圾单、Sales Tax 成交扣减、声望减免） | 相比固定税额，百分比双费制对新手友好、抑制微单刷盘口，且能直接挂接 `Factions.md §4` 声望折扣；面对面交易支持独立低税率配置（默认可为 0%）。 |
| 订单簿统一 NPC 与玩家买卖 | 单一价格优先/时间优先订单簿 + NPC 种子买/卖单 + 站点待领箱（`market_deliveries`） | EVE Online Regional Market（NPC Seeding + Limit/Immediate Orders） | 一套引擎同时满足冷启动收购/售卖与玩家自由定价市场；玩家高价买单/低价卖单自然优先成交，无缝过渡到玩家驱动经济，且天然支持离线成交。 |
| 交易会话活性 | `SceneServer.Trade` 纯状态机，由 `Movement.Scene` 拥有并由定时器自清理超时/离场会话 | 本仓 `AGENTS.md §2.1` 系统正交与自维护不变量；复用 `SceneServer.Dialogue` 已验证架构 | 断线、死亡、移动超出 6m、跨 Scene 移交或 60s 无操作自动终止会话，不依赖客户端发取消包维持正确性。 |

---

## 3. 架构所有权与正交边界

```mermaid
flowchart LR
  Client[Voxim 客户端<br/>钱包/交易/商人 UMG] <-->|QUIC Session| Gate[Gate 鉴权与转发]
  Gate --> Scene[Movement.Scene<br/>面对面交易会话 / 距离校验]
  Gate --> Econ[Economy 编排层<br/>交易与商人结算协调]
  Scene -->|双方确认后的不可变报价单| Econ
  Econ -->|1. 预留/托管货币<br/>3. 终结或退回| Ledger[(PostgreSQL 复式账本<br/>DataService.Economy)]
  Econ -->|2. 原子扣减/划转材料<br/>持久化 settlement_id 收据| World[VoxelRegion.World<br/>材料真值唯一写者]
  World --> Log[OverlayLog / PageStore]
  Econ -.->|崩溃恢复：核对 World 收据| Ledger
```

### 3.1 唯一事实源划分
1. **货币真值（PostgreSQL `DataService.Economy`）**
   - `economy_accounts`：`id`、`kind`（`character` / `escrow` / `system` / 预留 `org`）、`owner_id`、`balance`（`bigint`，非系统投放账户施加 `CHECK (balance >= 0)`）。
   - `economy_transactions`：`id`、`idempotency_key`（UNIQUE）、`kind`（`p2p_trade` / `npc_sell` / `npc_buy` / `npc_order` / `escrow_reserve` / `escrow_release` / `escrow_refund` / `operator_grant`）、`meta`（JSONB：来源场景、world_seq、税额、对象等）、`inserted_at`。
   - `economy_entries`：`transaction_id`、`account_id`、`delta`（`bigint`，非 0）。每笔事务提交前强制验证 `Enum.sum(deltas) == 0`。
   - `economy_settlements`：`settlement_id`（UUID/u64）、`kind`、`scene_id`、`status`（`reserved` / `committed` / `aborted`）、`payload`（冻结的双方货币与资产明细）、`world_seq`、`expires_at`、`updated_at`。
   - 系统账户固定行：
     - `{:system, :faucet}`：货币源头（允许负值，`|balance|` 即全服累计投放总量）。
     - `{:system, :sink}`：货币回收黑洞（只进不出，即全服累计回收总量）。
     - 全局不变量：`SUM(所有 economy_accounts.balance) == 0` 恒成立。

2. **物质真值（`VoxelRegion.World`）**
   - 继续由 `VoxelRegion.World` 唯一持有 `material_balances`（未来 `Items.md` 增量 2 的物品堆叠同属此边界）。
   - 新增两条已登记消息（同步登记到 `VoxelRegion.Access` `@messages` 与 `World.Closure.registered_entries/0`，只读写库存与收据，**不装地形页**）：
     - `settle_trade`（主体 `:system` 或经编排层受信任入口；后续若开放直达再按 `Access` 收口）：输入 `settlement_id`、`transfers`（资产借贷列表）与 `audit_meta`。
     - `cancel_trade_receipt`：供恢复协程在结算超时且未执行过时写入 `:cancelled` 墓碑，防止迟到的重放请求在退钱之后又扣料。
   - 幂等收据 `trade_receipts`：随 `Log.append_log` 持久化（进 `OverlayLog` 元数据白名单），记录 `settlement_id => {:committed, seq} | :cancelled`。
     - 同一 `settlement_id` 再次到达 `settle_trade`：若已 `:committed` 直接返回原 `{:ok, seq}`；若已 `:cancelled` 直接返回 `{:error, :settlement_cancelled}`。
     - **内存有界**：`settlement_id` 终结后（PG 侧已 `:committed` / `:aborted` 且经切点）可按窗口安全清理过期墓碑，不无限增长。

3. **资产统一表示（预留物品堆叠）**
   - 所有报价、价目表、委托单与结算单的货品条目统一为带类型结构：
     - 当前支持：`{:material, material_id :: pos_integer(), units :: pos_integer()}`
     - 预留扩展：`{:item, item_id :: pos_integer(), slots :: list(), count :: pos_integer()}`（当前边界显式拒绝 `:item_not_implemented`，等 `Items.md` 增量 2 落地直接开放）。

---

## 4. 跨城/跨模块原子结算协议（防刷钱、防刷料、防吞钱）

```mermaid
sequenceDiagram
  participant O as Economy 结算编排器
  participant PG as PostgreSQL 复式账本
  participant W as VoxelRegion.World

  O->>PG: 1. 事务: 插入 settlement(reserved) + 扣买方入 Escrow
  alt 货币不足 / 账户非法
    PG-->>O: {:error, :insufficient_funds}（无任何副作用）
  else 预留成功
    PG-->>O: {:ok, settlement_id}
    O->>W: 2. settle_trade(settlement_id, material_transfers)
    alt 材料全部足额
      W->>W: 单笔原子事务扣减/划转材料 + 记录 trade_receipt(committed, seq)
      W-->>O: {:ok, world_seq}
      O->>PG: 3a. 幂等事务: settlement→committed, Escrow→卖方净额 + Sink(税)
      PG-->>O: {:ok, receipt}
    else 材料不足 / 角色无效
      W-->>O: {:error, reason}（World 无任何改动）
      O->>PG: 3b. 幂等事务: settlement→aborted, Escrow 全额退回买方
      PG-->>O: {:error, reason}
    end
  end
```

### 崩溃与超时自愈不变量
- 若编排器在 Step 2 之后、Step 3 之前崩溃，或 World RPC 超时（结果未知）：
  1. 结算单停留在 `status = :reserved`，资金安全锁在 `{:escrow, settlement_id}`，不会被双花也不会丢失。
  2. 独立恢复扫瞄器（`Economy.Reconciler`，启动时 + 周期性执行）扫描已过 `expires_at` 的 `:reserved` 结算单：
     - 先向对应 `World` 发送幂等 `cancel_trade_receipt(settlement_id)`：
       - 若 World 已在崩溃前提交，World 返回 `{:already_committed, world_seq}` → 恢复器补跑 **Step 3a**（放款给卖方 + 记税 + 标 `:committed`）；
       - 若 World 未提交，World 持久化 `:cancelled` 墓碑并返回 `:cancelled` → 恢复器安全补跑 **Step 3b**（退回买方 + 标 `:aborted`）。
- **结论**：任意单点崩溃、超时、重试都不会产生“钱扣了货没到”或“货转了钱退了”的裂脑状态。

---

## 5. 首批三大玩法规则细化

### 5.1 统一货币（基础）
- 整数最小单位（暂定显示单位“币” / 最小单位 `1`，代码层面 `bigint` 无小数）。
- 新角色首次登录/首次入账惰性开户（余额 `0`），不额外送钱（除非显式 Test-only 夹具通过 `:operator_grant` 记账注入，符合 `Testing.md §3`）。
- 税率与上下限全部由服务端配置集中定义，客户端只展示服务端返回的试算/结果，不作为裁决源。

### 5.2 面对面双边安全交易（P2P Trade）
- **发起与距离**：双方须在同 Scene、已 Ready、活着、相互完整 XYZ 距离 `≤ 6.0 m`（权威位置来自 `Movement.Scene` 角色表，与 `Dialogue` 同源）。
- **单会话约束**：同一角色同一时刻最多处于 1 个进行中的交易会话；发起/接受时若任一方忙碌明确拒绝 `:trade_busy`。
- **防骗状态机（`SceneServer.Trade`）**：
  - `invited`：A 向 B 发起邀请（30s 未响应自动过期）。
  - `negotiating`：双方可随时设置自己提供的 `{currency, materials}` 列表（服务端校验单笔报价非负、材料是本世界生产材料、不重复条目）。
  - **关键防骗规则**：任一方修改报价，**双方各自的 `locked` 与 `confirmed` 标记立即清零**，并向双方推送递增的 `revision`；锁定与确认请求必须携带当前 `revision`，过期 `revision` 直接拒绝 `:stale_trade_revision`。
  - `locked`：双方均锁定后才允许点击 `confirm`。
  - `settling`：双方均确认后，Scene 冻结不可变报价单并交 `Economy` 执行第 4 节原子结算；结算完成后向双方推送终态回执并刷新双方余额与材料余额。
- **自动中止条件**（Scene 主动维护）：任一方离场/断线/死亡/跨 Scene、双方距离超过 `8.0 m`（迟滞防抖，6m 发起 / 8m 断开）、空闲超过 `60 s`。
- **给予复用**：一方报价为空、另一方提供材料/货币，走同一状态机与结算原语（后续也可在 UI 上提供一键“给予”快捷入口，底层仍走同一 `settle_trade`）。

### 5.3 EVE 式区域订单簿市场（NPC 种子挂单 + 玩家限价/即时买卖）
- **区域枢纽（Hub）**：每张订单绑定到一个 `hub_id`（例如青岚市集，对应特定市集 NPC 或枢纽坐标）；交互前提为玩家在同 Scene、已 Ready、距该市集交互点完整 XYZ 距离 `≤ 6.0 m`（服务端按权威位置重裁）。
- **订单模型（PostgreSQL `market_orders` + `market_deliveries`）**：
  - 订单类型：`buy`（买单 / 收购单）或 `sell`（卖单 / 出售单）；每单绑定一个 `hub_id`、标准资产键（如 `{:material, id}`）、最小计价包单位 `unit_pack`（如 1 微格或 1 m³，确保单价为整数）、`unit_price`（整数）、`qty_total`、`qty_remaining`、`owner_kind`（`character` | `npc_seed`）、`status`（`open` | `filled` | `cancelled` | `expired`）与 `expires_at`。
  - **撮合规则**：同一 `hub_id` + 资产键按**价格优先、时间优先**撮合（买单高价优先、卖单低价优先），在 PostgreSQL 事务内按固定锁序锁订单行与账户行，严禁超卖或双花。
- **四种操作路径**：
  1. **即时卖出（吃 Buy Order）**：玩家带着背包材料立即匹配当前最高价买单（可能是 NPC 种子收购单，也可能是高价求购的玩家单）→ 经第 4 节 Escrow ↔ World `settle_trade` 扣料并给玩家打款（扣 Sales Tax 进 `:sink`）；若吃的是玩家买单，货进入买方在该枢纽的 `market_deliveries` 待领箱。
  2. **即时买入（吃 Sell Order）**：玩家立即匹配最低价卖单（NPC 或玩家）→ PG 事务直接扣买方款、给卖方打净额 + 记 Sales Tax 进 `:sink`，货直接进入买方 `market_deliveries`（或同事务经 World 入包）。
  3. **挂限价买单（Place Buy Order）**：PG 单事务内托管 `unit_price * qty` 进订单 Escrow，并预扣不可退还的 **Broker Fee** 进 `:sink`。撤单/过期时退还剩余未成交 Escrow。
  4. **挂限价卖单（Place Sell Order）**：经第 4 节幂等结算将玩家背包材料扣入市场托管（同时预扣 Broker Fee 进 `:sink`），订单激活进入盘口；成交后钱直接进卖方 PG 钱包（离线也能收款）；撤单/过期时余货退回卖方 `market_deliveries` 领取。
- **待领交付箱（`market_deliveries`）**：
  - 保存玩家在某枢纽已成交买入或撤单退回的资产，持久化在 PostgreSQL；玩家在枢纽点「领取」时，走与交易相同的 `settlement_id` 幂等原语向 `World` 入包，领取成功标记 `claimed`（彻底支持离线成交与崩溃幂等）。
- **NPC 种子挂单（Seed Orders）与防通胀护栏**：
  - 由服务端可配置种子表驱动（绑定特定 NPC / 枢纽），按周期补充固定收购量（Buy Order，资金来自 `:faucet`）与基础供应量（Sell Order，收入进 `:sink`），为新服提供保底流动性与价格锚点；玩家挂出更优报价时自然接管盘口。
  - **声望挂点**：订单手续费函数接收 `(hub_org_id, character_id)` 预留接口，E3 默认返回基准费率，后续 `Factions.md §4` 落地后直接接入声望折扣与敌对拒入。

---

## 6. 线协议扩展规划

- 现行版本：[Session.Codec](file:///D:/hemifuture/ex_mmo_cluster/apps/mmo_contracts/lib/mmo_contracts/session/codec.ex#L2) 的经济消息随切片 E1→E2→E3 逐次升至 Hello 48（E1=46、E2=47、E3=48，kind 18..26 定型）；后续主线随动量与云端法术书演进至 Hello 54、动量切片 4b 演进至 Hello 55，经济 E4 顺序追加控制流 **kind 30..33 / Hello 56**。
- **原则**：严格只追加新消息 kind，不修改既有 1..17 字段，不重捕获 G0 31 个冻结字节样本。
- 建议按切片逐次升版本，或按以下编号预留：
  - **切片 E1（钱包）**：
    - `18` `Session.WalletQuery`（上行：`identity, request_id`）
    - `19` `Session.WalletState`（下行：`identity, balance: u64, revision: u64`）
  - **切片 E2（面对面交易）**：
    - `20` `Session.TradeAction`（上行：`identity, request_id, trade_id, action, target_id, revision, currency, assets[]`）
    - `21` `Session.TradeUpdate`（下行：`identity, trade_id, state, revision, peer_id, peer_name, self_offer, peer_offer, self_locked, peer_locked, self_confirmed, peer_confirmed, tax_bps, reason`）
    - `22` `Session.TradeResult`（下行：`identity, request_id, trade_id, status, reason, world_seq`）
  - **切片 E3（EVE 式区域订单簿市场）**：
    - `23` `Session.MarketQuery`（上行：`identity, request_id, hub_id, asset_filter`）
    - `24` `Session.MarketView`（下行：`identity, request_id, hub_id, buy_orders[], sell_orders[], my_orders[], deliveries[], broker_fee_bps, sales_tax_bps`）
    - `25` `Session.MarketAction`（上行：`identity, request_id, hub_id, action(place_buy|place_sell|instant_buy|instant_sell|cancel_order|claim_delivery), order_id, asset, unit_price, quantity`）
    - `26` `Session.MarketResult`（下行：`identity, request_id, status, reason, order_id, filled_qty, balance, world_seq`）
- 客户端镜像位于 `Voxim/Source/Voxim/Net/MmoSessionCodec.{h,cpp}`，每个涉及协议升级的切片同步更新两端编解码与手写字节 golden。

---

## 7. 可观测性与 CLI 调试面（先定义再实现）

遵循 `AGENTS.md §3.1–§3.6`：
1. **结构化日志事件**：
   - `economy_ledger_commit`：`tx_id`, `idempotency_key`, `kind`, `accounts`, `deltas`, `total_check=0`
   - `economy_settlement`：`settlement_id`, `kind`, `stage(reserved|world_ok|world_err|committed|aborted|reconciled)`, `world_seq`, `reason`
   - `trade_session`：`trade_id`, `a_cid`, `b_cid`, `event(invite|accept|offer|lock|confirm|cancel|timeout|settled)`, `revision`, `reason`
   - `npc_shop_action`：`cid`, `npc_id`, `action`, `entry_id`, `quantity`, `currency_delta`, `world_seq`, `reason`
2. **服务端只读诊断 API**：
   - `DataService.Economy.audit_zero_sum/0`：直接验证全库账本零和与孤儿托管数。
   - `DataService.Economy.balance/1`、`DataService.Economy.recent_entries/2`。
   - `SceneServer.Movement.Scene.observe_trades/1`：当前活跃面对面交易数、累计成交/取消/超时统计。
3. **客户端 CLI + 真实 UI 三入口**：
   - 钱包余额显示在背包/HUD；面对面交易与区域市集均通过既有「附近交互列表 `[F]`」打开 UMG 面板（`WBP_TradePanel` / `WBP_MarketPanel`）。
   - 等价 CLI 命令：`Voxel.Economy.Wallet`、`Voxel.Trade.{Invite,Accept,Offer,Lock,Confirm,Cancel,Status}`、`Voxel.Market.{Open,Query,BuyLimit,SellLimit,BuyNow,SellNow,Cancel,Claim,Status}`，均输出结构化 `economy.*` 事件日志。

---

## 8. 分阶段切片计划

| 切片 | 范围 | 独立交付价值 | 依赖 |
| --- | --- | --- | --- |
| **E1：货币账本与跨 World 幂等结算底座** | PG 复式记账表与迁移、`DataService.Economy`（防死锁转账/托管/零和审计）、`World.settle_trade` + `trade_receipts`、`Economy.Reconciler` 崩溃恢复、钱包协议 `WalletQuery/WalletState` 与客户端背包余额显示 | 奠定“永不刷钱、永不刷料”的经济地基；角色可见权威钱包余额 | 无 |
| **E2：面对面双边安全交易（含给予）** | `SceneServer.Trade` 状态机与定时自清理、Gate 分发、协议 `TradeAction/TradeUpdate/TradeResult`、客户端面对面交易 UMG 面板（含改价解锁提示与税额显示） | 两名玩家可面对面交换矿石/铜/器件/货币，或单向给予 | E1 |
| **E3：EVE 式区域订单簿市场（含 NPC 种子挂单）** | PG 订单簿与待领箱（`market_orders`、`market_deliveries`）、价格/时间优先撮合引擎、NPC 种子挂单周期补量、中介费/交易税进 `:sink`、协议 `Market*`、客户端市集订单簿 UMG 面板 | 打通完整经济闭环：挖矿分选 → 冶炼/制造 → 即时吃 NPC/玩家买单赚币或挂卖单 → 挂买单求购或即时买入，支持离线成交 | E1 |
| **E4（后续）：多物料合约、公会税与声望挂接** | 多物料打包委托合约（Contract）、接入 `Factions.md` 声望对中介费/交易税与枢纽准入的调节、玩家/公会实体市集分润 | 与阵营/声望/团队系统深度联动 | E2 + E3 + Factions P2 |

---

## 9. 测试矩阵（遵循 `Voxim/Docs/Testing.md`）

### 9.1 算法与协议测试（无 DB / 无网络 / 无渲染）
- `economy_math_test.exs`：税费整数舍入规则、零和校验器、资产合法性校验、拒绝浮点/负数/未知资产类型。
- `scene_trade_test.exs`（纯规则，受控时钟）：邀请、接受、报价更新立即重置双方 `locked/confirmed`、过期 `revision` 拒绝、距离 > 8m 自动中止、60s 空闲超时自动清理、同角色防并发双交易、单边报价（给予）通过。
- `session_economy_wire_test.exs`（`mmo_contracts` + Voxim UE `Voxim.Economy.Codec`）：手写字节 golden 覆盖全部新增帧、截断/非法枚举拒绝；确保既有 31 个 G0 样本原样通过。

### 9.2 真实模块集成测试（隔离 PG + 真实 World + 真实 Scene）
- `economy_ledger_test.exs`：
  - 双向并发转账（A→B 与 B→A 各 50 并发）：验证**零死锁**、最终余额精确相等、`audit_zero_sum/0 == 0`。
  - 同一 `idempotency_key` 并发重放：只记账一次。
  - 余额不足尝试扣款被数据库约束与业务层双重拒绝。
- `economy_settlement_test.exs`（真实 `VoxelRegion.World` + 真实 PG）：
  - 正常“钱 ↔ 材料”双边交换：World 材料账与 PG 货币账逐单位守恒，冷重启后双方余额不变。
  - 卖方材料不足：World 拒绝，PG 自动 `:aborted` 且托管资金全额退回买方。
  - **故障注入（崩溃恢复）**：
    1. World 已 `settle_trade` 成功但跳过 Step 3 → 跑 `Reconciler` → 确认补发卖方款项、状态转 `:committed`、不重复扣料。
    2. 模拟 World 未执行即超时 → 跑 `Reconciler` → World 落 `:cancelled` 墓碑 + PG 退回买方 → 迟到的原 `settle_trade` 请求到达 World 时被明确拒绝，无法刷料。
- `market_order_book_integration_test.exs`：NPC 种子买/卖单即时吃单、玩家限价买单（预扣 Escrow + Broker Fee）与玩家限价卖单（扣料托管 + 离线收款）按价格优先/时间优先撮合、部分成交与撤单退款/退货、待领箱 `claim_delivery` 幂等防重复领取、距离越界拒绝。

### 9.3 短小真实双客户端场景（每个 < 10 分钟，经真实 QUIC + UMG）
- **场景 E2（双端面对面交易）**：A 经正常挖采分选取得铜精矿，B 通过合法 Test-only `:operator_grant` 获初始货币 → A 与 B 走到 6m 内发起交易 → B 修改出价验证 A 的锁定被自动取消 → 双方重新锁定并确认 → 核对两端材料/货币 UI 与服务端账本逐笔一致 → 服务端重启后重登读回一致。
- **场景 E3（EVE 订单簿：NPC 种子单 + 玩家限价撮合 + 离线领取）**：玩家 A 采矿分选后在市集吃 NPC 种子买单获币 → 玩家 A 挂高于 NPC 收购价的铜精矿买单 → 玩家 B 采矿分选后即时卖出，验证撮合优先成交给玩家 A 而非 NPC → 玩家 A 从待领交付箱领取材料 → 核对 `:faucet`、`:sink`（Broker Fee + Sales Tax）、双方钱包与材料余额完全守恒。

---

## 10. 残余风险与后续议题

1. **跨 Scene 携带库存**：当前 `material_balances` 绑定在单 `World`（单 Scene）。在多 Scene 正式分块（S1a+）上线后，跨 Scene 携带材料与跨 Scene 市场需要把个人随身库存抽离或引入跨 Scene 移交协议；本设计的**货币账本与结算编排器本身已完全跨 Scene**，届时只需替换物质侧适配器。
2. **经济数值调参**：NPC 收购价、商品价、周期额度、税率与委托奖励均属可配置运营参数，首版只取能跑通正反馈闭环的合理初值，需真实试玩后按 `faucet / sink` 遥测曲线调参。
3. **与 `Items.md` 增量 2 汇合**：物品堆叠落地后，只需在资产解码、World `settle_trade` 扣减分支与客户端报价槽位接入 `{:item, ...}`，货币账本、托管结算状态机与商人框架无需重构。

---

## 11. 进度日志

- **2026-11-26**：用户确定优先推进“流通 + 经济”，并拍板 4 项核心方向（先流通现有材料并预留物品、面对面交易 + NPC 收购/商店/委托、统一整数基础货币、PG 独立复式记账 + World 幂等收据）。决策稿初版落盘。
- **2026-11-26（切片 E1 服务端完成）**：确定玩家层默认货币显示名为 **维尔 / Vael**（底层与协议字段保持中性 `currency`）。在独立分支 `dyzdyz010/economy-e1` 完成服务端 E1 全部实现与 WSL Linux + PostgreSQL 实跑验证：
  - `mmo_contracts`：新增 `MmoContracts.Economy`、升 Hello 45 → 46 并追加 `18 WalletQuery` / `19 WalletState`（G0 31 个冻结字节样本原样保留）、在 `StateRegistry` 登记 `DataService.Economy`；
  - `data_service`：迁移 `20261126000001_create_economy_ledger.exs` 与 `DataService.Economy`（`account_id ASC` 锁序防死锁、`ON CONFLICT (idempotency_key)` 并发幂等、`CHECK (balance >= 0)`、零和校验与 `audit_zero_sum/0`）；
  - `voxel_region`：新增 `VoxelRegion.World.Economy`、`World.settle_trade/4` 与 `World.cancel_trade_receipt/2`，持久化 `trade_receipts` 至 `OverlayLog` / `World.Pages` `@globals` / `CoarseRebuild` 并登记到 `Access` 与 `Closure`（不装地形页）；
  - `world_server`：新增 `WorldServer.Economy` 与 `WorldServer.Economy.Reconciler`（挂入 `WorldServer.Supervisor`），通过真实 PG + 真实 World 正常结算、材料不足退回及两类崩溃/超时故障注入测试；
  - `gate_server`：`QuicConnection` 与 `Dispatch` 接入 `WalletQuery` → `WalletState` 控制流下发。
  - **停点（待下一短会话接续）**：Voxim 客户端 `MmoSessionCodec.{h,cpp}` 升 Hello 46 + `WalletQuery/WalletState` 手写字节 golden + 背包/HUD「维尔」余额显示 + `Voxel.Economy.Wallet` CLI 观察入口。
- **2026-11-27（切片 E1 Voxim 客户端提交 + 切片 E2 服务端完成）**：
  - Voxim 客户端 `dyzdyz010/economy-e1` (`cea7458d`) 完成 Hello 46 协议、`FVoxelM1Client` 单调版本钱包状态、`Voxel.Economy.Wallet` CLI 与定稿 r3 原神式布局 C++/作者脚本接入（UE Automation 31/31 全绿）。
  - 服务端切片 E2 完成：
    - `mmo_contracts`：升 Hello 46 → 47，追加 `20 TradeAction` / `21 TradeUpdate` / `22 TradeResult` 及嵌套 `TradeAsset`（单方 ≤ 16 项且严格递增有序，G0 31 冻结字节原样保留）；
    - `scene_server`：新增 `SceneServer.Trade` 纯状态机（6m 发起/8m 迟滞断开、单会话忙锁、改价清零双端锁定与确认并递增 revision、过期 revision 拒绝、单向给予支持、30s/60s 超时清理）并接入 `Movement.Scene`（定时器、20Hz 观察位置检查、离场/移交自动中止、`observe_trades/1`）；
    - `gate_server`：`QuicConnection` 与 `Dispatch` 接入 `TradeAction` 分发、调用 `WorldServer.Economy.settle/1` 完成跨 World 原子结算、回填 Scene 终态并向双端同步下发最新 `WalletState` 与 `0x81` 材料余额帧；
    - `world_server`：新增真实 PG + 真实 `VoxelRegion.World` + `SceneServer.Trade` + `WorldServer.Economy` 端到端集成测试 `p2p_trade_integration_test.exs`。
- **2026-11-27（切片 E2 Voxim 客户端提交 + 切片 E3 服务端完成）**：
  - Voxim 客户端 `dyzdyz010/economy-e1` (`e958e364`) 完成 Hello 47 面对面交易（38 个 `movement-wire-v47` 双端二进制样本逐字节对齐、`FVoxelM1Client` 交易运行时与防骗提示、`[F]` 附近发起入口、7 条 `Voxel.Trade.*` CLI 命令、定稿 r2 交易桌 + 内嵌随身行囊拖拽/点选分拆 UI 与 HUD 邀请横幅，UE Automation 45/45 全绿）。
  - 服务端切片 E3（EVE 式区域订单簿市集 + NPC 种子收购/供货单 + 离线待领交付箱）完成并在 WSL Linux + PostgreSQL 实跑通过：
    - `data_service`：新增迁移 `20261127000001_create_market_tables.exs`（`market_orders` / `market_deliveries`、`CHECK` 约束、价格-时间索引、NPC 种子部分唯一索引）与 `DataService.Market`（`durable_authoritative`，登记入 `StateRegistry`），统一在同事务调用 `DataService.Economy.post_in_tx/4` 按严格锁序推进撮合、挂单托管、撤单退款/退货、到期清扫与 NPC 补货；更新 `audit_zero_sum/0` 识别活跃市集挂单托管账户；
    - `world_server`：新增 `WorldServer.Market`（默认「青岚市集」`qinglan_market`、XYZ 6m 距离校验、声望减免费率钩子、跨 World `settle_trade` 编排与 `claim_delivery` 幂等领取）与 `WorldServer.Market.Maintainer`（挂入 `WorldServer.Application` 定期补货与过期回收），以及真实 PG + 真实 `VoxelRegion.World` 集成测试 `market_order_book_integration_test.exs`（含崩溃注入幂等领取与 `audit_zero_sum` 守恒核验）；
    - `mmo_contracts`：升 Hello 47 → 48，追加 `23 MarketQuery` / `24 MarketView` / `25 MarketAction` / `26 MarketResult` 与 `MarketOrderEntry` / `MarketDeliveryEntry`（G0 31 个冻结字节原样保留）及手写跨端字节 golden `market_wire_test.exs`；
    - `scene_server` & `gate_server`：`Movement.Scene` 新增 `player_position/2` 权威坐标查询；`GateServer.Session.{QuicConnection,Dispatch}` 接入 `MarketQuery` / `MarketAction` 分发、成交后自动推送 `MarketResult` + 最新 `WalletState` + `0x81` 材料余额帧。
- **2026-11-27（切片 E3 双端收口提交）**：
  - 服务端切片 E3 提交于 `ex_mmo_cluster` (`c5429dbf`)；
  - Voxim 客户端切片 E3 提交于 `Voxim` (`1a73d60e`)：升级 Hello 48（38 份 `movement-wire-v48` 双端黄金字节逐字节一致）、`FVoxelM1Client` 市集盘口与待领交付箱运行时、`[F]` 靠近「青岚市集」打开入口、9 条 `Voxel.Market.*` CLI 命令、定稿三栏订单簿 `UVoximMarketPanel` 与作者脚本 `Docs/UI/tools/author_market_panel.py`；UE Automation 全套 48/48 通过（0 失败，0 排除）。
- **2026-11-28（E1–E3 全套 UMG 资产落盘与里程碑收口）**：
  - Voxim 客户端提交于 `Voxim` (`9a5b125a`)：在隔离工作区独立 Editor MCP（端口 `8015`）串行落盘全部经济 UMG 蓝图（新建 `Content/UI/Economy/WBP_{TradeSlot,TradePanel,MarketRow,MarketPanel}.uasset`，更新 `WBP_Inventory.uasset` / `WBP_Hud.uasset` / `WBP_NearbyRow.uasset`，接线 `L_GameplayDemo.umap` 的 `TradePanelClass` / `MarketPanelClass`，并同步至 `Docs/Playtest/tools/integrate_current.py`）；新增运行时资产加载校验用例 `Voxim.Economy.UiAssets`，`run_tests.py` 实跑 `Voxim.Economy.+Voxim.Inventory.+Voxim.Gameplay.Inventory+Voxim.Interaction.Nearby` **31/31 通过（0 失败，0 排除，rc=0）**。
  - **收口边界与后续接力**：
    - `ex_mmo_cluster` (`dyzdyz010/economy-e1`) 与 `Voxim` (`dyzdyz010/economy-e1`) 工作区均已提交干净，主工作区未动；
    - 待后续安排：真机双客户端 QUIC 在线联调与视觉截图验收、合并入主分支及运行 `integrate_current.py` 同步至青岚分发、以及切片 E4（多物料合约 / 公会税 / 声望减免费率）。
- **2026-11-30（青岚市集坐标双端同步迁移）**：
  - 客户端核查青岚自然地形 `(0, 0)` 地面高度为 `y = 514`，原 `qinglan_market` 坐标 `{0.0, 512.0, 0.0}` 埋于地下 2 m 被体素视线检测遮挡；服务端 `WorldServer.Market` 与测试同步将 `qinglan_market` 迁至青岚广场高台地表上方 `{16.0, 517.0, 32.0}`（保留 `scene_id: 1`、`radius_m: 6.0` 与现行 Hello 49 线协议不变）。
- **2026-11-30（主分支合入与 `20261130-qinglan-r2` 线上正式上线）**：
  - E1–E3 已合入 `ex_mmo_cluster` `master`（`5bb74763` / `fcc13b46`）与 `Voxim` `main`（`a00a1559` / `4981254b` / `147955f3`），并在 `L_Qinglan` 完整接入 `WBP_TradePanel` / `WBP_MarketPanel` 与 `WBP_Menu` 钱包显示；
  - 同镜像双端冒烟拦截并修复了 E2 来电交易邀请卡片点击穿透、`Y/N` 快捷键缺失与 `UVoximHudWidget::NativeTick` 覆写 `HitTestInvisible` 缺陷（`dc04ad94` / `0df9ea48`），复测 `r6` 17/17 绿（含双端 `F → Y`、硬件点击接受按钮零穿透、青岚市集 8 挂单、零和审计 `ok: true`）；
  - 完成生产切流与公网真机冒烟上线（证据见 `Voxim/Docs/Playtest/release-20261130-qinglan-r2.md`）。后续主线协议已推进至 Hello 54，E1–E3 运行稳定，剩余工作为切片 E4。
