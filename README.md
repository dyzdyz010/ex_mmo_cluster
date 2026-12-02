<div align="center">

# The Genesis Initiative · `ex_mmo_cluster`

### 运行在 BEAM 之上、由 Rust 加速的全服务端权威体素 MMO 世界引擎

*每个体素皆为服务端真值 · 每条自然法则皆有能量闭环 · 客户端只呈现与预测，绝不凭空造假*

![Elixir 1.20](https://img.shields.io/badge/Elixir-1.20.5-73608F?style=flat-square&labelColor=F7F5FA)
![Erlang/OTP 29](https://img.shields.io/badge/Erlang%2FOTP-29.1.2-995E64?style=flat-square&labelColor=FAF5F5)
![Rust NIF](https://img.shields.io/badge/Rust-Rustler%20NIF-9C7152?style=flat-square&labelColor=FAF7F3)
![QUIC](https://img.shields.io/badge/Transport-QUIC%20Stream%20%2B%20Datagram-4E7E78?style=flat-square&labelColor=F4F8F7)
![PostgreSQL 16](https://img.shields.io/badge/Storage-PostgreSQL%2016%20%2F%20Ecto-517092?style=flat-square&labelColor=F4F7FA)
![UE 5.8](https://img.shields.io/badge/Client-Voxim%20(UE%205.8)-5B6391?style=flat-square&labelColor=F5F6FA)
![Linux Only](https://img.shields.io/badge/Server-Linux%20Only-4D7C62?style=flat-square&labelColor=F4F8F5)

</div>

---

## 立意与目标

> **当 MMO 服务端不再只是“状态转发器”，而是真正成为活世界的唯一事实源——每个体素、每焦耳热量、每次碰撞与每位自治住民都服从同一套显式法则——它的架构应该长什么样？**

- **活的涌现世界**：完整 3D 体素基底 + 多物理耦合（热/燃/相变/液/散体/电路）+ IR 可编程魔法 + 临床级 7 层人体模型，**无玩家在线时世界照常演化**。
- **彻底的服务端权威**：移动、体素、施法、身体伤害全部归唯一 owner；体素编辑零客户端假写，热量 / 魔法 mJ / 代谢储备逐拍闭合审计。
- **人机同权共居**：常驻自治 NPC 不走服务端特权脚本，与真实玩家共用同一套会话、移动、身体、对话与世界意图裁决管道。

---

## 整体架构

8 个职责正交的 OTP 应用组成 Mix Umbrella，统一打包为单一生产 Release（`voxim_server`），通过 **QUIC** 为唯一客户端 **[Voxim](../Voxim)**（Unreal Engine 5.8）提供权威运行时。

![ex_mmo_cluster 全景分层架构](docs/assets/readme/01-architecture.svg)

| App | 职责定位 | 深入文档 |
|---|---|---|
| `gate_server` | QUIC 网关：握手校验、分帧、流控与转发，零玩法逻辑 | `GateServer.Transport.QuicListener` |
| `auth_server` | Phoenix 1.8 + Bandit：账号门户、令牌、邀请与 HTTP 载荷 | `apps/auth_server/` |
| `world_server` | 玩家与 NPC 共享会话、路由、受控移交与 `:peer` 多 Scene 拓扑 | `WorldServer.Topology` |
| `scene_server` | 60 Hz 移动权威、历史碰撞、4-Worker AOI、公开对话与 7 层 Body | [Movement](apps/scene_server/lib/scene_server/movement/README.md) · [Body](apps/scene_server/lib/scene_server/body/README.md) |
| `voxel_region` | 唯一写者 `World`、分页装页、多物理/魔法运行时与只读 `Replica` | [voxel_region](apps/voxel_region/README.md) · [World](apps/voxel_region/lib/voxel_region/world/README.md) |
| `npc_server` | 与 Gate 平级的常驻自治 NPC 运行时（行为树 / LLM / 统一心智） | [npc_server](apps/npc_server/README.md) · [Runtime](apps/npc_server/lib/npc_server/README.md) |
| `data_service` | PostgreSQL 16 / Ecto 权威存储与分页体素日志引擎 | [体素持久化](apps/data_service/lib/data_service/voxel/README.md) |
| `mmo_contracts` | 无进程纯契约：三域声明式二进制 Codec SSOT 与共享规则 | `apps/mmo_contracts/` |

### 单 Release 多 Scene `:peer` 拓扑与受控移交

![单 Release 多 Scene :peer 拓扑与受控移交](docs/assets/readme/02-topology-handoff.svg)

---

## 特色设计

### 1.「基底 ⊕ Overlay 日志」+ 分页装页闸的单写者世界引擎

![体素唯一写者管线：基底 ⊕ Overlay + 分页装页闸](docs/assets/readme/03-voxel-pipeline.svg)

- **World 主循环永不阻塞读库**：缺页自动挂起并按序重放，绝不把冷页静默当成空气。
- **测试守门登记制**：新增 World 消息漏写 `Access` 权限或 `Closure` 读闭包，单测直接变红。

---

### 2. BEAM 无锁并发编排 × Rust 逐位一致计算

![BEAM 无锁并发编排 × Rust 逐位一致计算](docs/assets/readme/04-beam-rust-concurrency.svg)

- **零跨玩家物理屏障**：每名玩家独占历史碰撞版本，慢玩家不拖慢整张地图；原生内核永不直接写世界。
- **双端空间常量单源编译**：宏格 / 微格 / Region 尺寸编译期直接读取客户端 `VoxelSpatialConstants.h`。

---

### 3. 全链路能量守恒：多物理 × 可编程魔法 v2 × 7 层人体热力学

![全链路能量守恒：多物理 × 可编程魔法 × 7 层人体热力学](docs/assets/readme/05-physics-magic-body.svg)

- **多物理与魔法共享同一热网络**：魔法结构可落地接入热内核、按弹道飞行求交或触发 `≥ 25 kJ` 能量爆发。
- **人体冷暴露与代谢对照文献校准**：寒战按实测 27% 糖原 / 73% 脂肪供能，烧伤/冻伤耗底物逐步愈合，每步账目单测断言闭合。

---

### 4. 玩家与常驻自治 NPC 严格同权架构

![玩家与常驻自治 NPC 严格同权架构](docs/assets/readme/06-player-npc-parity.svg)

- **生产级 AI 工程护栏**：模型密钥以闭包隔离不落日志、`SpendBudget` 按自然日统计花费超限自动熔断、记忆任务按角色 ID 抖动指数退避自愈。

---

### 5. 声明式协议 SSOT & 系统正交纪律

- **一张表生成双向线协议**：`mmo_contracts` 用声明式字段表统一编解码 Session / Movement / Voxel 三域（帧头 `<<255, 1::16, domain, kind, size::32, body>>`），握手强校验协议版本、`kernel_id` 与 `profile_id`，协议版本单一真值见 [`Session.Codec`](apps/mmo_contracts/lib/mmo_contracts/session/codec.ex)。
- **系统正交 + 自维护不变量**：时间性不变量（活性/续租/重连/超时）由承诺方自维护，信任边界只校验一次，CLI + 结构化日志优先（详见[架构设计指导思想](docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)）。

---

## 技术栈与当前边界

| 层级 | 选型 |
|---|---|
| 运行时 | Elixir `1.20.5` · Erlang/OTP `29.1.2` |
| 传输与协议 | QUIC（`quicer` 0.4.3，仅 Linux）· `mmo_contracts` 声明式二进制 Codec |
| Web 与存储 | Phoenix `1.8` + Bandit · PostgreSQL `16` + Ecto |
| 原生计算 | Rust（Rustler `0.37.3`）：`voxim_movement_nif` / `voxim_thermal` / `voxim_worldgen` / `voxim_m0` |
| 记忆与客户端 | Hindsight `0.10.3`（离线烘入 ONNX，可选）· **[Voxim](../Voxim)**（Unreal Engine 5.8） |

> [!NOTE]
> **工程边界说明**：① 服务端**仅支持 Linux**（Windows 侧使用 WSL2 运行服务端，原生仅跑 UE 客户端）；② 同机 `:peer` 多 Scene 拓扑用于职责隔离与多区并发，**不等价于跨主机任意节点宕机的自动 HA**；③ 魔法高密度压测优化与天然活动热页退休等演进项已透明登记于 [`known_gaps.md`](docs/00-current-truth/impl/known_gaps.md)。

---

## 快速开始

在 Linux 或 WSL2（`wsl.exe --cd /mnt/d/hemifuture/ex_mmo_cluster`）下准备 [`.tool-versions`](.tool-versions) 中的 Erlang/Elixir、Rust 与 PostgreSQL（编译期需同级 `../Voxim` 空间常量头文件）：

```bash
# 依赖、编译（含 Rust NIF）与迁移
mix deps.get && mix compile
mix ecto.migrate -r DataService.Repo

# 启动开发节点
iex --name scene1 --cookie mmo -S mix

# 秒级纯逻辑单测（日常改动首选）
(cd apps/voxel_region && mix test --no-start --only t0)
(cd apps/scene_server && mix test --no-start --only t0)

# 全仓常规测试
mix test
```

---

## 文档地图

| 入口 | 看什么 |
|---|---|
| [`docs/00-current-truth/README.md`](docs/00-current-truth/README.md) | 此刻为真的唯一事实总入口 |
| [`docs/00-current-truth/design/server/voxim-runtime.md`](docs/00-current-truth/design/server/voxim-runtime.md) | 服务端组合根、World 演化、魔法 v2 与身体运行时边界 |
| [`docs/30-reference/engineering/project-engineering-guide.md`](docs/30-reference/engineering/project-engineering-guide.md) | 命令清单、OTP 规范与 Rust NIF 参考 |
| [`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md) | 系统正交、自维护不变量与开工自查清单 |
| [`deploy/README.md`](deploy/README.md) | 单 Release 镜像、拓扑 JSON、Hindsight 部署与运维手册 |
| [`AGENTS.md`](AGENTS.md) | 跨工具工程铁律与五层文档治理说明 |

---

<div align="center">
<sub><b>The Genesis Initiative</b> — A living world, simulated honestly.</sub>
</div>
