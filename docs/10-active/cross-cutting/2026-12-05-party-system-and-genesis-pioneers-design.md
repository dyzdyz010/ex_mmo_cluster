# 决策稿：服务端权威队伍与队内聊天（`WorldServer.Party`）及青岚创世拓荒小社会（2026-12-05）

> 状态：已批准实施（2026-12-05，分支 `npc-life-20261111`，协议基线 Hello 57，不破坏现有 UE 客户端线协议）。
> 关联文档：
> - 架构指导思想：[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - MindCore 决策与长测日志：[`2026-12-02-npc-autonomy-and-long-term-direction-decision.md`](./2026-12-02-npc-autonomy-and-long-term-direction-decision.md)
> - 测试规则唯一正文：[`../../../../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

## 1. 目标与范围

针对线上蛮荒世界引入首批“创世拓荒 NPC 社会”的实际需求，同时落地可复用于真人玩家的正式组队基础设施：

1. **服务端权威队伍与跨距离队内聊天（`WorldServer.Party` + `DataService.Parties`）**：
   - 玩家与 NPC 共用的正式队伍域，唯一 owner 位于 `WorldServer`（跨 Scene 存活、PG 持久化、冷重启恢复）；
   - 支持创建/解散、按稳定 `slug` 幂等建队、邀请/入队/退队、转让队长、查询队员花名册，以及**无视距离、跨 Scene 的队内聊天**；
   - 强制落实防 NPC 聊天风暴护栏（广播不唤醒全员、仅点名/玩家发言触发唤醒、保留频控与连续 NPC 轮次上限）。
2. **创世 NPC 丰裕材料供给与 MindCore 紧凑余额投影**：
   - 通过既有权威接口 `VoxelRegion.World.material_supply/4` 为创世 NPC 幂等补足全部生产材料（安全丰裕额 `1_000_000_000_000` 单位/种，约 `59,600 m³`，绝不溢出 `i64`/`u64`）；
   - 在 `NpcServer.MindCore.Render` 新增紧凑丰裕余额投影：低种类余额保持原样，丰裕创世余额折叠成简洁摘要，避免 80+ 材料撑爆每次 Prompt。
3. **青岚 4 人创世拓荒编制（`deploy/npc/qinglan/`）**：
   - 将青岚 MindCore 编制升级为 4 人拓荒小队（石砚、岳衡、柳莺、林眺），落入 `hindsight 2048m` 已验证安全档位（3–5 人），全部加入持久化队伍 `qinglan_pioneers`（青岚拓荒队），分工负责整地修路、营造施工、营地协调迎新、勘测守望。

### 明确不在本阶段范围（阶段 2）
- 不修改 Hello 57 线协议，不触碰同级 `../Voxim` 当前未收口 WIP；待 `../Voxim` WIP 收口后，在 `mmo_contracts` + `gate_server` + `../Voxim` 绑定组队/队聊 opcode 与 UI，直接复用本阶段落地的 `WorldServer.Party`，零重写。

---

## 2. 系统边界与架构图

```mermaid
flowchart LR
  subgraph WS["WorldServer (跨 Scene 唯一权威)"]
    Session["WorldServer.Session<br/>在线 cid -> {pid, identity} ETS 只读索引"]
    Party["WorldServer.Party<br/>队伍成员 + 队聊规则 + 投递路由"]
    PG[("PostgreSQL<br/>parties / party_members")]
    Party <--> PG
    Party -->|O(members) 查在线归属| Session
  end

  subgraph NPC["NpcServer (Body + MindCore)"]
    Body["NpcServer.Body<br/>收 {:mmo_party, msg} / {:mmo_party_roster, roster}<br/>发 :party_say"]
    MC["Brain.MindCore<br/>广播 passive 入事实(judged:true)<br/>点名/玩家唤醒 -> answer_while_working"]
    Body <--> MC
  end

  subgraph GATE["GateServer (阶段 2 接入 UE 玩家)"]
    QC["QuicConnection (Hello 58+)"]
  end

  Party -->|"{:mmo_party, msg}"| Body
  Party -.->|阶段 2 同协议投递| QC
  Body -->|WorldServer.Party.say/3| Party
```

### 正交性与不变量自查（对照 `AGENTS.md` §2.1 / §2.2）
1. **唯一 Owner（SSOT）**：
   - 队伍成员关系与队聊接纳唯一归属 `WorldServer.Party`（持久化真值在 PG `parties` / `party_members`）；
   - 在线角色投递目标唯一归属 `WorldServer.Session`（`Session` 同步维护一张 `:protected` ETS 表 `cid => %{pid, identity, scene_id}`，随 `claim`、`commit_transfer`、`DOWN` 与 `evict` 原子更新，`Party` 不另维护第二份在线进程表，杜绝移交/重连后的陈旧 PID）；
   - 近场公开对话继续归属 `SceneServer.Dialogue`（`12m`、同 Scene），队内聊天归属 `WorldServer.Party`（无视距离、跨 Scene），两者完全正交，不互相侵入。
2. **数据库不变量一次性约束**：
   - `party_members(character_id)` 建 `UNIQUE` 索引：一个角色同一时刻至多属于一支队伍；
   - `parties(slug)` 建部分唯一索引（`WHERE slug IS NOT NULL`）：支持运维脚本按 `slug` 幂等建队与重启恢复。
3. **防风暴与成本护栏（强制不变量）**：
   - 队内聊天限制（常量集中于 `WorldServer.Party.Chat`）：
     - 文本：`String.valid?/1`、禁止控制字符、非空、`<= 512` 字符 / `2048` 字节；
     - 个人发言间隔：`interval_ms = 2_000`；
     - NPC 队内自主开新话题冷却：`npc_topic_interval_ms = 300_000`（5 分钟）；
     - 同一队内会话无真人玩家插话时的最大 NPC 发言轮次：`npc_turn_limit = 8`；
     - 队内会话空闲过期：`idle_ms = 180_000`（3 分钟）；
     - 幂等防重：同 `{speaker_cid, request_id}` 重发原样返回缓存结果，冲突拒收 `:request_conflict`。
   - **MindCore 唤醒门禁（防群起雪崩）**：
     - `target_id == 0`（队内群发）且说话人为 NPC（`speaker_kind == 1`）：消息正常记入队友的 `dialogue` 尾与 `:heard` 事实（带 `"channel" => "party"`），但直接标记 `judged: true`，**不触发 Jev/LLM 即时打断**，队友在下次自然思考/复盘时阅读；
     - `target_id == my_cid`（显式点名本角色）或 `speaker_kind == 0`（真人玩家在队内说话）：正常唤醒，走既有 Jev `fact_stop` → 优先 `answer_while_working`（不中断当前建筑/设计工作），且回复自动使用 `party_say` 发回队内频道。
4. **创世材料供给与紧凑余额投影**：
   - `World.material_supply/4` 已是权威幂等接口，不新增第二套写余额路径；
   - 补料默认选取全部**非相态生产材料**（避免给无需求的冰/岩浆等相态库存灌入巨额热焓），默认每项 `1_000_000_000_000` 单位（可按需配置开关）；
   - `Render.render_balances_lines/1` 仅在非零材料种类 `> 12` 且存在 `>= 1000` 整格（或 `>= 16_777_216_000` 单位）的丰裕材料时，将丰裕材料合并为 1 行紧凑摘要，其余稀缺材料照常逐项列出；`<= 12` 种非零材料的既有 NPC 渲染文本 100% 不变。

---

## 3. 核心契约设计

### 3.1 PG 表结构（`apps/data_service/priv/repo/migrations/20261205000001_create_parties.exs`）
- `parties`：
  - `id`: `bigserial` PK
  - `slug`: `string`（nullable，部分唯一索引）
  - `name`: `string`（not null，1..64 字符）
  - `leader_cid`: `bigint`（not null）
  - `inserted_at`, `updated_at`: `utc_datetime_usec`
- `party_members`：
  - `party_id`: `bigint` FK → `parties(id)` `on_delete: :delete_all`
  - `character_id`: `bigint` `UNIQUE`（PK 或独立唯一索引）
  - `role`: `string`（`"leader"` | `"member"`）
  - `joined_at`: `utc_datetime_usec`

### 3.2 `WorldServer.Party` 公共 API
- `create(leader_cid, name, opts \\ [])` → `{:ok, party} | {:error, reason}`（支持 `slug:`、`max_members:` 默认 8）
- `ensure_party(slug, name, leader_cid, member_cids)` → `{:ok, party} | {:error, reason}`（运维/NPC 登记幂等入口：建队或复用已有 `slug` 队伍，确保指定成员在队内）
- `join(party_id, cid)` / `leave(cid)` / `kick(leader_cid, target_cid)` / `disband(leader_cid)` / `transfer_leader(leader_cid, new_leader_cid)`
- `party_of(cid)` → `{:ok, party} | :none`（含成员列表 `[%{cid, name, kind, role}]`）
- `say(cid, request)` → `{:ok, message} | {:error, reason}`（`request` 含 `request_id`, `target_id`, `conversation_id`, `text`；权威验证成员资格、取角色名与 `kind`、按 `Party.Chat` 裁决、向全队在线成员投递 `{:mmo_party, message}`）
- `observe/0` → 只读观测指标（`parties`, `members`, `accepted`, `rejected`, `replayed`, `active_conversations`）

### 3.3 `NpcServer` 接入点
- `NpcServer.Body`：
  - 接收入站 `{:mmo_party, message}` → 日志 `party.speech receiver=… party_id=… conversation_id=… turn=… speaker=… target=…`，转成 `{:said | :heard, Map.put(message, :channel, :party)}` 交给 Brain；
  - 接收入站 `{:mmo_party_roster, roster}` 及启动/重连后主动同步一次 `WorldServer.Party.party_of(cid)` → 缓存在 `state.party` 并通过 `observe/1` 暴露；
  - 新增规范命令 `verb: :party_say`（`text`, `target_id`, `conversation_id`），由执行进程调用 `WorldServer.Party.say/2`。
- `NpcServer.MindCore`：
  - `Formats.outer_tools/1`：新增表思考心智工具 `party_say(text, target_id, conversation_id)`（仅在 `profile` 含 `:dialogue` 组时投影，通过 `strict_problems/1` 0 违例门禁）；
  - `Render.render_right_now/3`：当 `observe.party` 非空时渲染 `- Party: <name> (id=<id>; members: <name>#<cid>, ...)`；
  - `Brain.MindCore`：
    - 广播（`channel == :party`, `target_id == 0`, `speaker_kind == 1`）写 `:heard` 事实并置 `judged: true`（不打断、不唤醒）；
    - 点名/玩家队聊触发常规唤醒；`run_real_dialogue_reply` 识别 `fact.data["channel"] == "party"`，仅暴露 `party_say` 并回发 `:party_say` 命令。

---

## 4. 青岚 4 人创世拓荒小社会编制方案

全部 4 人驻扎 Scene 1 西门台地（`y=516`），加入同一队伍 `qinglan_pioneers`（**青岚拓荒队**），全员经 `World.material_supply/4` 补足全部非相态生产材料（各 `1_000_000_000_000` 单位）：

| 角色 | 永久职务（`roles`） | 核心能力 | 职责定位 |
|---|---|---|---|
| **岳衡** | `terrain_and_roads`（整地与路政官） | `genesis: true`（`fill_box`/`set_cells`）+ `build`/`dig_cell`/`travel` | 清理荒野坡地、平整西门台地与工坊地基、铺通石路，完成后在队内广播已平整坐标 |
| **石砚** | `settlement_construction`（营地营造总工） | `build`/`dig_cell`/`expand`/`travel` + 预置图纸（`stone steps`） | 沿平整好的路肩与工坊地基砌筑石阶、工坊石构与民居基础，专注营造无需采料 |
| **柳莺** | `camp_coordination_and_welcome`（营地司务与迎新官，队长） | `travel`/`build` + 高外向对话 | 西门迎新接待玩家、通过队内频道同步各工地进度与协调衔接、关照同伴 |
| **林眺** | `frontier_survey_and_watch`（勘测与守望者） | `travel`/`dig_cell`/`survey`/`look` | 巡查西坡与周边荒野、标记下一阶段可开发平地与地形变化，向队内汇报勘测记录 |

---

## 5. 测试矩阵（遵循 `../Voxim/Docs/Testing.md`）

1. **T0 纯规则单测（`world_server`）**：
   - `PARTY-CHAT-1`：`Party.Chat` 文本校验、频控（2s）、NPC 新话题冷却（300s）、连续 NPC 8 句上限、玩家插话重置计数、幂等重放与冲突拒收、空闲过期（先 RED 后 GREEN）。
   - `PARTY-CORE-1`：`WorldServer.Party` 建队、`slug` 幂等 `ensure_party`、单角色单队互斥、退队自动移交队长/末人解散、跨距离向全队在线成员投递 `{:mmo_party, msg}`、非成员发言拒收 `:not_in_party`。
2. **T1 持久与在线路由单测（`data_service` / `world_server`）**：
   - `PARTY-PG-1`（可选/有 PG 时）：`DataService.Parties` 持久化写入、唯一性约束、冷重启重加载。
   - `SESSION-ETS-1`：`WorldServer.Session.lookup_owners/1` 随 `claim` / `commit_transfer` / 进程退出实时更新，无陈旧 PID。
3. **T0/T1 MindCore 与 Body 联测（`npc_server`）**：
   - `PARTY-MC-1`：`Formats.outer_tools/1` 包含 `party_say` 且 `strict_problems/1 == []`；`Render.mind/4` 渲染 `# Right now` 的 `- Party:` 行与紧凑创世余额摘要（且 `<=12` 种材料保持原格式）。
   - `PARTY-MC-2`（防风暴核心不变量）：收到队友队内群发（`channel: :party, target_id: 0, speaker_kind: 1`）写入 `:heard` 且 `judged: true`，**不触发** Jev/outer 唤醒；收到点名（`target_id == cid`）或真人玩家（`speaker_kind == 0`）队聊触发唤醒，`answer_while_working` 自动发出 `verb: :party_say`。
   - `PARTY-BODY-1`：`NpcServer.Body` 正确执行 `verb: :party_say` 并投递 `{:mmo_party, msg}` 回调至 Brain。
   - `QINGLAN-PKG-1`：`qinglan_mind_core_package_test.exs` 校验 4 人编制、`party` 区块、`genesis_supply` 配置与 `Registry.brain("mind_core", _)` 严格模式零违例。
4. **真机短跑验收（WSL Hello 57 prod release + 真 DeepSeek + Hindsight + PG）**：
   - 用更新后的 `deploy/npc/qinglan/register_mind_core.exs` 一键注册 4 人、自动建队 `qinglan_pioneers`、自动幂等补满全生产材料；
   - 跑 1 轮真 DeepSeek 短跑（约 6–8 分钟）验证：① 4 人均拿到丰裕材料且余额渲染紧凑、0 找料卡顿；② 真实触发至少 1 次跨距离 `party_say` 并由队友无损接收，无聊天风暴；③ `error_lines=0 / crashes=0 / slot_busy=0`，全量清理 0 残留容器。

---

## 6. 实施与验收证据（2026-12-05）

### 6.1 自动化测试（WSL Linux，OTP 29.1.2 / Elixir 1.20.5）
- `mix format --check-formatted` 全量通过、`MIX_ENV=test mix compile --warnings-as-errors` **0 警告**；
- `world_server`（`party_test.exs` + `session_test.exs`）：**6/6 全绿**（覆盖 `PARTY-CHAT-1`、`PARTY-CORE-1`、`SESSION-LOOKUP-1`）；
- `npc_server`（8 文件含 `party_mind_core_test.exs`、`qinglan_mind_core_package_test.exs`、全套 `mind_core_*`、`npc_body_events_test.exs`）：**128/128 全绿**。

### 6.2 4 人创世拓荒小社会真实 DeepSeek + Hindsight + PG 端到端冒烟（`.demo/observe/npc-party-pioneers-smoke-20261205/`）
- **环境**：Hello 57 WSL 生产 release（`~/npc-mindcore-ue-20261202/voxim_server`）+ 隔离 PG16（含新迁移 `20261205000001_create_parties.exs`）+ Hindsight 0.10.3（`2048m`）+ 真 DeepSeek HTTP/2 + 线上 Jev，已全部清理（`docker ps` 0 残留）。
- **幂等登记与创世补料**：
  - 直接执行 `deploy/npc/qinglan/register_mind_core.exs` 两次，4 人（石砚、岳衡 `genesis: true`、柳莺、林眺）全部登记成功；
  - 每人均幂等补满 **85 种非相态生产材料**（各 `1_000_000_000_000` 单位，重跑余额不叠加），并幂等编入 `qinglan_pioneers`（`party_id=1`, `members=4`, 队长柳莺）。
- **180 秒真实建设与跨距离队内聊天**：
  - **零找料即刻开工**：石砚在开局 25 秒内直接以 `voxel_prefab_place_v1` 建成 `"stone steps"` 预制体（`seq=8`），随后赴工坊连续砌筑推动 `world_seq` 自 `10 → 99`（`+89` 笔真实世界事务）；
  - **队聊跨距离收发 + 防风暴护栏现场触发**：全队共发出 `14` 次 `party.request` → 接纳 `8` 句（`32` 次全员投递，柳莺、石砚、林眺跨距离交互），第 9–14 句全部被 `:conversation_limit` 精确拦下，无聊天风暴；
  - **运行健康与账单**：运行期与 `boot2` 零错误、`crashes=0 / slot_busy=0 / pool_timeout=0 / memory_retain_failed=0`（`boot1` 关机瞬间有 1 行 Finch 停池竞态日志）；4 人 180 秒总实耗 **`0.47 CNY`**（DeepSeek 余额 `32.90 → 32.43 CNY`）。
- **冷重启持久化验证（`stop → start 2`）**：
  - `NpcServer.Bootstrap.status()` = `%{enabled: 4, running: 4, status: :running}`；
  - `WorldServer.Party` 从 PG 无损恢复 `qinglan_pioneers`（`party_id=1`, `members=4`），4 个重启后的 Body 全部自动同步 `body_party_ids=[1, 1, 1, 1]`。

### 6.3 6h 实跑反馈收口 + Hello 58 对齐复验（`4d35ff35` + `fa6efa99`）
- **6h 实跑（`.demo/observe/npc-party-pioneers-live6h-20261205/report.md`）**：4 人零采料推动 `world_seq 7 → 980`（石阶 + 工坊青灰方砖地坪 + 20 格料台 + 19 格主石路），队聊 41 句协作形成禁工线与营地地志；同步暴露 2 点并已收口：
  1. 新增节点级 Hindsight 并发限流器 `NpcServer.MindCore.MemoryLimiter`（默认 2 路 + monitor 自动防泄漏，`memory_limiter_test.exs` 3/3 全绿），`Memory.recall/4` 与 `retain_batch/3` 经限流器接入；
  2. `NpcServer.Body` 新增独立异步余额预取（`claim/1` + `Body.refresh_balances/1`，不阻塞串行 `world_calls` FIFO），`register_mind_core.exs` 发料后立即刷新全员余额缓存；
- **合并 `origin/master`（Hello 58：`dialogue-ui` 私聊 + 无锁在线 ETS + `NpcStatus`）进 `npc-life-20261111`（`fa6efa99`）**：
  - `WorldServer.Session` 融合 Ruyuan 异步 `active_claims/pending_commits` 与 Hello 58 无锁 `online_table` ETS；`Scene` 合并 `npc_status` 与 `source_scene_id`；`Body` 合并 `scene_ref`/`push_npc_status` 与 `party`/余额预取；
  - 跨 app 回归全绿（0 警告）：`mmo_contracts` 31/31、`gate_server` 11/11、`world_server` 7/7、`scene_server` 全绿、`npc_server` 87/87；
  - **Hello 58 4 人真 DeepSeek + Hindsight `2048m` + 冷重启复验**（`.demo/observe/npc-party-pioneers-smoke-20261205/smoke-result.json`，实耗 `0.69 CNY`）：`protocol=58`、`error_lines=0 / crashes=0 / slot_busy=0 / pool_timeout=0`；`MemoryLimiter` 将 `memory_retain_failed` 压至 **`0`**（`14/14`）、`memory_recall_failed` 降至 **`1`**；全员重启前后 `npc_balances_nonempty=true`、`party_id=1`、`Bootstrap 4/4`，`prefab_placed=1`、`voxel_place_ok=41`，队聊接纳 10 句（40 次投递）。


