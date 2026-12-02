# NPC 架构整洁化与松动填槽：节点级可选预绑定、补槽直填、历史补丁拆除与工具表瘦身（2026-12-01）

> **分类**：NPC 心智侧架构整洁化与机制收口决策稿（定 L1/L2 参数边界、补槽回传通道、历史补丁拆除、工具表结构性瘦身、拟推翻历史决定清单、外部依据与验证方案；**不改 `apps/` 与 `.demo/` 代码，不调付费模型**）。
> **状态**：**已批准（方案 A + `close_plan_item` 对称更名 + F-O-7 回 `ready` + D-5 拟推翻 6 项决定与 O-1–O-3），M-3k 实施中**（2026-12-01 用户拍板选选项 1 / 方案 A，要求严格保持架构整洁并适时按 `AGENTS.md` 会话容量迁移）。
> **上位与前序文档**：
> - 总框架稿 [`2026-11-25-npc-four-layer-framework-decision.md`](2026-11-25-npc-four-layer-framework-decision.md)（四层框架 F-1–F-13、F-H-1–F-H-15、F-O-1–F-O-8）
> - 三循环稿 [`2026-11-23-npc-three-loop-framework-decision.md`](2026-11-23-npc-three-loop-framework-decision.md)（U-14–U-32）
> - 通用心智稿 [`2026-11-21-npc-generic-mind-decision.md`](2026-11-21-npc-generic-mind-decision.md)（U-1–U-13）
> - M-3e 稿 [`2026-11-25-npc-m3e-timeliness-and-way-sources-decision.md`](2026-11-25-npc-m3e-timeliness-and-way-sources-decision.md)（D-5、D-6、D-7、Q5–Q7、已定 ①–⑪）
> - 历史补丁稿：M-3g [`2026-11-28-npc-m3g-idle-wait-facts-and-noted-durations-decision.md`](2026-11-28-npc-m3g-idle-wait-facts-and-noted-durations-decision.md)、M-3h [`2026-11-29-npc-m3h-noted-sources-and-survey-reach-facts-decision.md`](2026-11-29-npc-m3h-noted-sources-and-survey-reach-facts-decision.md)、M-3i [`2026-11-30-npc-m3i-slot-open-write-hint-decision.md`](2026-11-30-npc-m3i-slot-open-write-hint-decision.md)
> **代码锚点（只读核查）**：M-3j 冻结版 harness `.demo/observe/npc-three-loop-m3j-20261130/harness/{formats,accept,store,decide,outer,candidates,queue_view,render,messages}.py` 与 `semantic_types.json`（指纹 `bc63c5035c542499`，契约 `contract_sha = 9962e05a46b96130`）；M-3g–M-3j 共 24 次实跑报告 `.demo/observe/npc-three-loop-m3{g,h,i,j}-*/report/{results.json,per-link.md}`。

---

## 零、一句话总览：为什么必须现在做一次“反劣化”整洁化

过去四轮（M-3g → M-3j，共 24 次隔离节点实跑）持续受困于同一条过窄的早期约束——**“表思考绝不直接给参数槽传值，连自己写计划时已知的时长、坐标、台词、料堆也必须绕弯路让 Jev 重新猜”**。为了在守住这条禁令的前提下把功能跑通，我们连续叠了 4 块特例补丁（`add_todo.how_long`、`tried_regions.at`、`note_region` 单列充当点、`outer.SLOT_ASKED_AGAIN` 写日记递纸条），结果形成典型的**补丁叠加劣化**：

1. **绕弯越绕越重**：模型明明知道精确参数，却要“写日记递纸条 → 希望 Jev 重问时读懂日记并选对”；开放槽（`open`）更成了结构性死胡同（0 候选、重问不问 Jev、必走 `slot_unfilled`）；模型为了绕过填槽摩擦，在 M-3j 中写了 **54 条 `add_command`**，其中大量本该是复用 G0 方式（`gather_and_return`、`stay_a_while`、`restock_two_and_build`）的常规动作。
2. **工具表膨胀与契约脱节**：`write_experience` 工具 schema 仍塞着 8 个契约已明令禁止写进经验的原子（占工具表 **20.7%** 字符），让每轮推理请求白扛 13.6 KB 无用语法；`add_todo` 与 `add_schedule_entry` 语义高度重叠，在删除 `how_long` 后只差一个可空时段字段。

本稿按用户 2026-12-01 核心指示（**“宽裕，按你的来，你要是觉得之前的决策有问题就提出来。注意我们的架构必须整洁，不能修修补补最后架构劣化”**），在**不破坏四层架构与 U-13 / U-25 核心不变量**的前提下，一次性完成**机制归位 + 历史补丁拆除 + 工具表瘦身**：

- **L1 模板（经验）继续 0 实参**（严守 U-13 与 `arg_sources` 契约）；
- **L2 实例（计划节点）允许可选部分实例化 `bindings`**（白名单直填，运行时动态句柄 `site`/`route`/`person` 严禁手填，严守 U-25）；
- **L3 → L2 补槽升级为显式结果回传 `fill_slot`**（经薄单写者栏 `SLOT_ANSWERS` 交由决策循环直写 `FRAME_BINDING.bound`，彻底取代“写日记递纸条”并打通 `open` 槽与 B-7 区域收窄死胡同）；
- **一次性拆除 4 块历史绕路补丁，并瘦身工具表 16.4%–20.6%**。

---

## 一、起因、实跑证据与用户指示

### 1.1 M-3g 至 M-3j（24 次实跑）暴露的四类劣化证据

全部数据来自仓库 `.demo/observe/npc-three-loop-m3{g,h,i,j}-*/report/results.json` 与 `runs/walled-3/log.jsonl` 只读复核：

| 现象 | 实跑量化证据 | 架构根因 |
|---|---|---|
| **`add_todo.how_long` 成为高频噪音字段** | M-3g 20/26（76.9%）、M-3h 38/41（92.7%）、M-3i 18/25（72.0%）、**M-3j 25/25（100%）** 的 `add_todo` 对应方式根本没有时长参数；4 轮合计 101/117（**86.3%**，M-3h+M-3j 为 **95.5%**）的必填 `how_long` 无人读取；M-3j 等待总时长中 `planned` 仅占 60/2,886 分钟（2.1%） | 为绕开“表思考不能直接给 `seconds` 传值”，强行把某一种语义类型的特例字段硬编码进所有待办的必填结构，破坏通用性（AGENTS §2.1） |
| **`tried_regions.at` 零触发僵尸代码** | M-3h、M-3i、M-3j 共 18 次实跑、17 次收窄重列（R-56：`3 + 3 + 11`），**`listing_a_tried_area = 0 / 17`**，一次都未触发 | 为让 `note_source` 间接绕过 B-7 区域黑名单而引入的时间戳特例，复杂且从未奏效 |
| **B-7 区域收窄导致 `slot_open` 认知错乱 + 滥用 `add_command`** | M-3j `walled-3 outer7`（`log.jsonl` seq 555）：`s22`（`restock_two_and_build`）的 `source_a` 试过石堆区域后被 B-7 踢回 `region for source_a`，`slot_facts` 只列出另外 3 块无关区域且不解释石堆为何消失；`walled-3 outer16`（seq 1513）：`s77`（`gather_and_return`）停在 `region for source`，模型推理困惑 `“My way gather_and_return keeps stalling on 'region for source'”`，只能弃用 `s22`/`s77` 改写 `add_command`；M-3j 全轮 `add_command` 高达 54 条，补槽 10 次后仅 4 次回到新帧（R-30） | 补槽缺直填通道 + `slot_facts` 隐藏了被收窄的目标槽与已试区域；模型被迫“关掉方式节点 → 改写一次性指令”绕开槽绑定 |
| **`open` 槽结构性死胡同 + 日记递纸条脆弱** | `decide.py:427-428` 中 `open` 类型槽恒 0 候选，重问时直接走 `_none_fits` → `slot_unfilled`，**根本不问 Jev**（M-3i 决策稿 §三 已明文确认）；M-3i 补槽写日记重问 5 次出现 1 次 Jev 反向误选（`pit-2` 把“以后避开”的日记读成选中该区域）；M-3j 仍有 3 次单列 `note_region` 仅为了给 `place` 槽造一个点坐标（R-57），污染命名区域表 | L3 不能把明确答案结构化交回 L2，只能靠自然语言日记“暗示”Jev 或用 1×1 区域冒充点位 |

### 1.2 工具表膨胀现状（M-3j 实测）

对 M-3j 冻结版 `formats.m3_tools(candidates.ROLES)`（17 个工具）直接序列化测量：

- 总大小：**65,624 字符**（Python `json.dumps` 默认格式；紧凑格式 **60,914 字符**；M-3j `results.json` R-1 记为 65,654 字符）；
- 仅 `write_experience` 一项占 **35,771 字符（54.5%）**；其中 8 个在 `accept.CONTRACT` 下必然被 `ATOM_NOT_IN_WAYS` 拒绝的原子（`attach`、`detach`、`dig_cell`、`move_to`、`place`、`pour`、`prefab`、`scoop`）白占 **13,592 字符（总工具表的 20.7%）**；
- `add_schedule_entry`（2,383 字符）与 `add_todo`（2,886 字符）合计 **5,269 字符**，完整重复了 `how_schema`、`PARENT`、`AFTER` 等结构定义。

### 1.3 用户核心指示（2026-12-01T10:21Z）

- 明确批准松动“表思考绝不直接填槽值”的硬限制，按**方案 2**起草正式决策稿：节点级可选预绑定 `bindings` + 补槽直填 `fill_slot` + 拆除旧补丁 + 剔除 `write_experience` 8 个禁用原子瘦身。
- 明确要求：**“宽裕，按你的来，你要是觉得之前的决策有问题就提出来。注意我们的架构必须整洁，不能修修补补最后架构劣化。”**

---

## 二、整洁化后的四层数据流与边界总图

```mermaid
flowchart TB
  subgraph L3["L3 表思考（LLM 会话 · 静态工具表 −16.4% ~ −20.6%）"]
    PLAN["写计划节点（含可选 bindings）<br/>add_plan_item / add_todo+add_schedule_entry"]
    FILL["补槽直填 fill_slot<br/>pick: v1..vN（全类型含 site/route）<br/>或 values: [...]（非动态句柄直填，通 open 槽）"]
    EXP["写经验 write_experience<br/>（已剔除 8 个禁用原子；0 实参，守 U-13）"]
  end

  ACC{"接纳边界 ACCEPT（信任边界校验一次）<br/>• bindings：白名单/黑名单、成组完整、schema、命名区域/料源<br/>• fill_slot：核对 pending_slot、pick/values 互斥、复用同一校验器"}

  subgraph MIND["心智存储 Store（每栏单写者）"]
    TREE[("TREE（ACCEPT 写）<br/>节点含只读 bindings")]
    SANS[("SLOT_ANSWERS（新薄栏 · ACCEPT 写）<br/>(frame_id, slot) → 规范绑定值")]
    FB[("FRAME_BINDING（DECIDE 写）<br/>bound / pending_slot / tried_regions")]
  end

  subgraph L2["L2 决策循环 DECIDE（Jev 只做剩余未绑槽选值）"]
    OPEN["开帧 _plan：<br/>1) 固定区域 region_fixed 直接绑<br/>2) 节点 bindings 直接绑（含自动消解前置区域槽）<br/>3) 仅剩余未绑槽生成 SLOT_NODE"]
    SLOT["逐槽 _slot：<br/>1) 先查 SLOT_ANSWERS → 命中即直写 bound、跳过 Jev<br/>2) 未命中 → 列举器 + Jev 选值<br/>3) none_fits/open → 记 pending_slot 发 slot_open"]
  end

  L1["L1 执行槽 SLOT（无模型，帧到终态即丢）"]

  PLAN --> ACC
  FILL --> ACC
  EXP --> ACC
  ACC -->|规范化写入| TREE
  ACC -->|规范化写入| SANS
  TREE -.快照.-> OPEN
  OPEN -->|FRAME_BINDING.bind| FB
  SANS -.快照消费.-> SLOT
  SLOT -->|FRAME_BINDING.bind| FB
  SLOT -->|"slot_open（带 [v1..vN] + B-7 透明事实）"| L3
  SLOT -->|全槽齐备 FrameStart| L1
```

**整洁性核心不变量（四条）**：

1. **模板与实例严格正交**：L1 经验模板（`EXPERIENCES`）永不存具体实参（守 U-13、`CONTRACT_SHA` 不变）；L2 计划节点（`TREE`）是任务实例，允许携带部分实例化绑定 `bindings`，但不允许冻结世界动态句柄 `site`/`route`/`person`（守 U-25）。
2. **单写者不破**：`ACCEPT` 永不写 `FRAME_BINDING`，`DECIDE` 永不写 `TREE` 或 `SLOT_ANSWERS`；`fill_slot` 经极薄单写者栏 `SLOT_ANSWERS` 跨越信任边界，由 `DECIDE._slot` 在自然调度流中消费并提交到 `FRAME_BINDING.bound`。
3. **校验一次、零重复防御（AGENTS §2.2 第 6 条）**：`bindings` 与 `fill_slot.values` 共用 `accept` 里的**同一套槽值校验器**；合法数据在接纳边界一次性规范化（含命名料源/区域核验、多角色成组核验、schema 核验），进入存储后 `DECIDE` 直接消费，不再二次猜形状或兜底。
4. **自然数据流（AGENTS §2.2 第 9 条）**：`fill_slot` 的消费放在 `Decide._slot` 入口（而非 `MindChanged` 回调 `_release` 里硬塞 `FrameStart`），天然遵守事实优先、`StepDone` 抢占边界、`way_version` 变更作废与 `out_of_reach` 过窗作废，零第二条执行通道。

---

## 三、核心决策项（D-1 至 D-5）

### D-1 节点级可选预绑定 `bindings`（区分 L1 模板与 L2 实例）

#### 1. 问题与动机

- 通用心智稿 U-13 的本质价值是**“经验（L1 模板）是带参数的函数，不写死具体实参”**；但 M-2c 起顺手把“计划条目（L2 实例）也不能带任何已知实参”一并锁死，导致“在广场待 30 分钟”必须先靠 Jev 选地点、再靠 `how_long` 特例把 1800 混进候选表再让 Jev 选一遍，“向 Mira 说一句早安”在 `open` 槽上直接死锁。
- 区分 **L1 模板（0 实参）** 与 **L2 实例（允许可选部分实参）**，可在**严格守住 U-13 与 `arg_sources` 契约**的同时，让表思考在制定计划时就能直白写下已知参数。

#### 2. 严守 U-13 与契约边界

- L1 经验结构、`semantic_types.json` 的 `arg_sources` 节、`accept.CONTRACT_SHA`（`9962e05a46b96130`）与 J-9 判定**完全不变**。
- `bindings` 仅挂在 **L2 计划节点**上（`add_todo` / `add_schedule_entry`，若采纳 D-4 合并方案则为 `add_plan_item`）；`add_command` 已有 `calls`，不带 `bindings`。
- 节点接纳后 `bindings` **只读不变**（沿用“条目只有 add / close 两种写”的不变量；改绑定照 `close_todo` 关旧开新）。

#### 3. DeepSeek 严格模式 Schema（已离线验证 `strict_problems == []`）

DeepSeek 严格模式要求所有 `object` 必须声明 `properties`、全字段 `required` 且 `additionalProperties: false`（`formats.py:34-42`），不能使用自由键字典 `{param: value}`。因此采用**必填数组（空时写 `[]`，同 `after: []` 只有一种“无”写法）**：

```json
{
  "type": "array",
  "items": {
    "type": "object",
    "properties": {
      "param": {
        "type": "string",
        "description": "Parameter name of the way, or its region/source slot name (e.g. 'region for source')."
      },
      "value": {
        "anyOf": [
          {"type": "string"},
          {"type": "number"},
          {
            "type": "array",
            "items": {
              "type": "array",
              "items": {"type": "integer"},
              "minItems": 3,
              "maxItems": 3
            },
            "minItems": 2,
            "maxItems": 2
          }
        ],
        "description": "A string, a number (or integer), or a cell box [[x0,y0,z0],[x1,y1,z1]]."
      }
    },
    "required": ["param", "value"],
    "additionalProperties": false
  },
  "description": "Optional pre-bound parameter values for this item's way, or [] to pick all when it runs. Do not pre-bind site, route or person."
}
```

> **严格模式离线核实**：经 M-3j `formats.for_api` 与 `formats.strict_problems` 实测，该 schema **`strict_problems == []`**，仅占 693 字符（紧凑 652 字符）。`value` 的 3 支联合覆盖全部白名单类型（JSON Schema 中 `number` 接受整数与浮点数，整数精度与上下界由 `Accept` 对照方式的参数 schema `F.validate` 一次校验）。

#### 4. 可预绑定白名单 vs 禁止手填黑名单（严守 U-25）

| 分类 | 语义类型 `sem` | 允许预绑定 / `fill_slot.values`？ | 写法与校验口径 | 依据 |
|---|---|---|---|---|
| **静态标量与枚举** | `duration`、`count`、`quantity`、`tool`、`prefab`、`held_material`、`recipe_product` | **允许（白名单）** | 按方式参数名写值（如 `seconds: 1800`、`units: 8388608`、`tool_id: 1`、`definition: "<64hex>"`），按方式参数 schema `F.validate` 校验 | 值本身是标量/内容哈希，规划时常已明确 |
| **开放类型** | `open`（缺 `sem` 或 `say.text` 等） | **允许（白名单）** | 按参数名写字符串（如 `text: "Good morning, Mira!"`），按参数 schema 校验（`say.text` ≤ 512 字等） | 根治 `open` 槽 0 候选死胡同 |
| **命名区域前置槽** | `region`（`site`/`route`/`source` 前的合成区域槽，如 `region`、`region for source`、`region for route`） | **允许（白名单）** | `param` 写该合成区域槽名，`value` 写命名区域名字符串（须在 `store.named_regions(snap)` 中）；开帧时按名字解析，与 M-3e D-7 同源 | 兑现 U-25 原义：“表思考写区域，系统函数在区域内列点位/路线” |
| **非句柄空间值** | `place`（`x, z`）、`region_cells`（`x0..z1`）、`region_columns`（`x0..z1`） | **允许（白名单）** | 必须提供该槽组**全部角色参数**（如 `x` 与 `z` 齐备；角坐标满足 `lo ≤ hi`），逐项过方式参数 schema | 模型在勘察与记忆中已知点位/格范围，不再被迫建 1×1 假区域或写 `add_command` |
| **料源（原值或命名引用）** | `source`（`box, material`） | **允许（白名单）** | 两种等价写法（不可混用）：① 写齐该组两参数 `box` + `material`（角次序 `lo ≤ hi`）；② **命名料源简写**：`param` 写该料源槽名（如 `source` / `source_a`），`value` 写 `store.named_sources(snap)` 中的料源名字符串 | 模型已掌握料堆坐标或已 `note_source`，可直接复用 `gather_and_return` |
| **运行时动态句柄** | **`site`**（`anchor_micro, orientation, stand_x, stand_z`）、**`route`**（`calls`）、**`person`**（`entity_id, entity_epoch`） | **严禁手填（黑名单）** | 在 `bindings` 与 `fill_slot.values` 中一律以 `binding_forbidden_sem` 拒绝；**允许预绑定 `site`/`route` 的前置 `region` 槽**；补槽阶段若已由系统列举出候选，允许经 `fill_slot(pick="vK")` 选中系统候选 | 严守 U-25（点位只来自 `site/4`）、U-31（路线只来自 `find_route`）、防实体 `entity_epoch` 过期与手算微坐标（M-3 教训） |

> **可发现性保障（推送心智）**：`render._way_lines` 为含合成区域槽的方式在对应参数行（或方式头）注明其区域槽名（例如 `[area slot: "region for source"]`），使模型无需猜测 G0 表名（`region`）与 `sem_slots` 名（`region for <first_param>`）的差异。

#### 5. 合成前置区域槽自动消解规则

`slots_for(snap, way)` 生成的槽序列中，`source` / `site` / `route` 前方均带有合成区域槽 `R`（`slot["region_from"] == R["slot"]`）。开帧（`Decide._plan`）时按以下统一规则处理：

1. **仅预绑了合成区域槽 `R`**（如 `{"param": "region for source", "value": "the stone pile beside my plot"}` 或 `{"param": "region for route", "value": "the plaza"}`）：
   - 开帧时将 `R` 从 `store.named_regions(snap)` 解析为标准区域值并写入 `FRAME_BINDING.bound[R]`（与现有 `_bind_fixed_areas` 同机制）；
   - 不为 `R` 创建 `SLOT_NODE`，跳过区域问法；
   - **只为后续 `source`/`site`/`route` 槽创建 `SLOT_NODE` 交 Jev 选值**；
   - **B-7 规则对齐**：此区域槽属“节点预绑定区域”（非 Jev 现选），其下 `source`/`site`/`route` 若 Jev 答 `none_fits`，行为与固定区域（M-3e D-7）一致——**不走 B-7 换区域回退，直接走 `slot_open` 交表思考一次**（因为表思考已明确指定了区域）。
2. **直接预绑了 `source` 槽**（无论以 `box`+`material` 原值还是命名料源名）：
   - 开帧时将 `{box_param: ..., material_param: ...}` 写入 `FRAME_BINDING.bound[source_slot]`；
   - **自动消解其前置合成区域槽 `R`**：将 `FRAME_BINDING.bound[R]` 写入占位哨兵 `{"region": None}`，既不为 `R` 也不为 `source_slot` 创建 `SLOT_NODE`；
   - `decide.call_args` 只抽取树中引用的参数名，天然忽略 `{"region": None}`；`decide._chosen_text` 与 `render._started` 跳过 `v.get("region") is None`；`set(bound) == set(params)` 仍作为“全槽就绪”唯一判据。
   - 若节点同时预绑了 `R` 与 `source`：在 `Accept` 处查 `source` 的 `box` 列范围落在 `R` 内（或直接禁止同时填，要求二选一？——**定案：允许只填 `source`；若同时填了 `R` 与 `source`，`Accept` 拒绝并提示 `binding_redundant_region`，直接预绑 `source` 即可，保持唯一简洁写法，AGENTS §2.2.1**）。
3. **方式模板已带 `region_fixed`（M-3e D-7）**：
   - `region_fixed` 由 L1 模板声明，节点 `bindings` 不得覆盖它（`binding_slot_already_fixed`）；若节点对带 `region_fixed` 的 `source` 直接预绑 `source` 盒，则其列范围必须落在 `region_fixed` 内（否则 `binding_outside_fixed_region`）。

#### 6. F-O-7 定案：带 `bindings` 的节点被打断（`interrupted`）后的状态归属

**问题**：总框架稿 F-7 / F-O-7（`2026-11-25` §3.5、§6）规定：帧被 `stop_and_think`（`GoIdle`）打断后，“执行内容里没有写死的值的节点回 `ready`（引用方式的节点、`sleep_until` 节点）；一次性指令进 `failed`”。现在引用方式的节点可带 `bindings`，被打断后应回 `ready` 还是进 `failed`？

**方案对比**：

| 方案 | 规则 | 优点 | 缺点 |
|---|---|---|---|
| **定案：回 `ready`（按节点种类 `kind` 划线）** | 所有引用方式节点（无论 `bindings` 是否为空）与 `sleep_until` 节点被打断仍回 `ready`；仅 `command`（`add_command`）被打断进 `failed` | ① **`queue_view.py:337` 零改动**，生命周期规则极简且正交（不会因为加了一个 `seconds: 1800` 就让节点对打断变脆）；② `site`/`route`/`person` 严禁预绑，每次重开帧仍按此刻世界现查；③ `mini-r2` 历史故障是因当时 `done` 非终态导致反复重放建屋锚点，在 F-7（`done`/`failed` 均终态）+ 黑名单保护下已结构性根除；④ `interrupted` 必伴随 `stop_and_think` 表思考会话，模型立即看到中断结局，如需放弃可主动 `close_todo` | 若 `gather_and_return` 采了一半被打断，重开帧时会再按绑定的 `units` 采一轮（与不带 `bindings` 时 Jev 再次选同一料堆行为一致） |
| 备选：带空间 `bindings` 进 `failed` | 按 `bindings` 里是否含空间类型决定回 `ready` 还是进 `failed` | 避免含 `source`/`place` 的节点自动重跑 | 同一 `how` 节点仅因多写一个 `(x, z)` 就分裂出两套终态语义，增加 `queue_view` 耦合与模型心智负担 |

**结论**：**采用定案（按节点种类划线，带 `bindings` 的方式节点被打断仍回 `ready`）**。同时明确：`SLOT_ANSWERS` 归属单个帧 `frame_id`，不归属节点，因此帧被打断重开新帧时不会重放旧帧的 `fill_slot` 答案。

#### 7. 单写者表与 `Accept` 一次性边界校验规则

- **单写者归属**：`TREE` 栏写者仍为 `ACCEPT`（`origins = (OUTER, FIXTURE)`），节点记录多一个不可变字段 `bindings`（以**规范化后的槽映射** `{slot_name: bound_value}` 存储，无绑定为 `{}`；同时保留原始可读摘要或由规范映射直接渲染，避免 `DECIDE` 二次解析）。
- **版本演进健壮性**：若在节点接纳后、开帧前，表思考用 `write_experience` 修改了该方式的参数签名导致节点 `bindings` 中某个槽或参数已不匹配此刻方式：开帧时 `Decide._plan` 显式写入 `cannot_start(reason_kind = "binding_stale")` 进终态 `failed`（显式失败，不静默丢弃绑定，AGENTS 铁律 8）。
- **`Accept` 一次性边界校验（新增拒绝码，纳入 `accept.RULES`）**：

| 规则码 | 触发条件 | 交回原因要点 |
|---|---|---|
| `binding_on_non_way` | `how` 为 `null` 或 `sleep_until` 却给了非空 `bindings` | 只有引用方式或基本动作的条目才能带 `bindings` |
| `binding_unknown_param` | `param` 既不是该方式的参数名，也不是其合成 `region` 槽名或 `source` 槽名 | 列出该方式合法的参数名与区域/料源槽名 |
| `binding_duplicate` | 同一参数或同一槽被绑定多次（含同时写命名料源与 `box`/`material`） | 指出重复的参数/槽名 |
| `binding_forbidden_sem` | 试图绑定黑名单类型 `site`、`route` 或 `person` 的参数 | 写明该类型须在执行时由世界列举（可预绑其前置区域槽名） |
| `binding_incomplete_group` | 多角色槽（`place`、`source`、`region_cells`、`region_columns`）只给了部分角色参数 | 写明该槽缺少的角色参数名 |
| `binding_value_invalid` | 值不满足该参数在方式中的 schema（类型/上下界/enum/pattern/角次序 `lo ≤ hi`/命名区域或料源不存在） | 原样交回 `F.validate` 错误或命名表缺失事实 |
| `binding_redundant_region` | 同时绑定了 `source` 及其前置合成 `region` 槽 | 直接绑定 `source` 会自动跳过区域槽，二者不并写 |
| `binding_slot_already_fixed` | 试图绑定方式模板已固定（`region_fixed`）的区域槽 | 指出方式已固定为该区域名 |
| `binding_outside_fixed_region` | 方式模板对 `source` 固定了区域，但节点预绑的 `source` 盒超出该区域列范围 | 写明固定区域列范围与超界事实 |

---

### D-2 补槽直填 `fill_slot`、薄栏 `SLOT_ANSWERS` 与 B-7 透明化

#### 1. 问题与动机

- 在 M-3h、M-3i、M-3j 中，`slot_open` 始终是闭环断点：表思考不能把决定好的值交给挂起的帧，只能靠 M-3i 的“写日记递纸条”祈祷 Jev 重问时读懂；对于 `open` 槽（0 候选），重问压根不问 Jev，直接判死 `slot_unfilled`。
- 在 M-3j `walled-3 outer7`（seq 555）与 `outer16`（seq 1513）中，B-7 收窄回退把已试区域静默排除后触发 `region for source` 的 `slot_open`，`slot_facts` 不说明被收窄目标槽与已试区域，直接造成模型认知错乱并放弃方式节点改写 `add_command`。

#### 2. `fill_slot` 工具定义（静态纳入 `m3_tools`，保护 89.7% 前缀缓存）

- **静态常驻**：`fill_slot` 始终位于 `formats.m3_mind_ops`（进而进入 `m3_tools`），不按 `req.reason == slot_open` 动态增删工具表，确保 DeepSeek 请求前缀 100% 稳定（保护 M-3j 实测的 **89.7%** 缓存命中率：`34,588 / 38,539`）。
- **Schema（已离线验证 `strict_problems == []`，1,153 字符）**：
  - `item`: `string` — 正等待 `slot_open` 的计划条目 id（如 `s22`、`t14`；沿用 M-3f D-3 不暴露帧号 `fN`，每个条目至多一个活着帧）。
  - `slot`: `string` — 要填写的槽名（可为当前挂起的 `pending_slot["slot"]`；若挂起槽是合成前置区域槽，**也可直接写其被收窄的目标槽名**，如 `source` / `source_a`，只要目标槽不在黑名单中）。
  - `pick`: `["string", "null"]` — 从本次 `slot_open` 列举的候选键中直接选一项（如 `"v1"`..`"v8"`）。**对全部语义类型有效，含 `site`、`route`、`person`**（因为 `v1..vN` 全部由系统函数/列举器现查产出，严守 U-25 / U-31）。
  - `values`: `["array", "null"]`（元素同 D-1 `BINDING_ENTRY`）— 直接为该槽赋值（支持白名单全部类型，包括 `open` 文本、`place`、`region_cells`、`region_columns`、`source` 原值或命名料源名、`region` 命名区域名）。**严禁用于 `site`、`route`、`person`**。
  - `pick` 与 `values` **严格互斥**（恰一项非 `null`）。

#### 3. 单写者架构：`FRAME_BINDING.pending_slot` + 新薄栏 `SLOT_ANSWERS`

为了在不破坏单写者表的前提下让 `Accept` 校验 `pick` 与 `slot`、并让 `Decide` 消费答案，只做两处极简改动：

1. **SSOT 挂起槽快照（`FRAME_BINDING.pending_slot`，写者 `DECIDE`）**：
   - `Decide._slot_open` 提交 `FRAME_BINDING.await_thought` 时，在帧记录上附写 `pending_slot = {"slot": spec["slot"], "listed": lst.record_with_args(), "narrowed": narrowed_info}`（`resume_binding` 与 `void` 时清空为 `None`；`listed` 中每项含 `key`、`text`、`args`）。
   - `outer.slot_facts` 与 `accept._check_fill_slot` 共读这一份 `pending_slot`（SSOT，零消息携带重复真值）。
2. **薄单写者栏 `SLOT_ANSWERS`（写者 `ACCEPT`，`origins = (OUTER,)`）**：
   - 结构：`{frame_id: {slot_name: {"value": canonical_bound_value, "mode": "pick" | "values", "pick": str | None, "at": int}}}`。
   - `Accept._check_fill_slot(snap, a, now)` 一次性校验：
     - `item` 存在且有活帧 `fid` 处于 `SUSPENDED_FOR_THINKING`（否则 `fill_slot_no_pending`）；
     - `pick` 与 `values` 恰一项非 `null`（否则 `fill_slot_mode_conflict`）；
     - `slot` 合法：等于 `pending_slot["slot"]`，或当 `pending_slot` 是合成区域槽且 `values` 非空时等于 `narrowed["slot"]`（否则 `fill_slot_wrong_slot`）；
     - `pick` 模式：`slot == pending_slot["slot"]` 且 `pick` 在 `pending_slot["listed"]` 键集合内（否则 `fill_slot_bad_pick`），直接取出对应候选的 `args`；
     - `values` 模式：调用与 D-1 **完全相同的共享槽值校验器**（查黑名单 `site`/`route`/`person`、成组完整性、schema、角次序、命名区域/料源存在性）。
   - 同一 `slot_open` 挂起期间若模型再次调用 `fill_slot` 修正同一槽，覆盖写入最新规范值（以会话结束时的最终意图为准）。
3. **消费落点：`Decide._slot` 入口（自然数据流，零抢占竞态）**：
   - 会话结束发 `MindChanged` → `Decide._release` **维持原有极简职责**：先查 `out_of_reach`（过窗/已关直接 `_void`），否则 `resume_binding` 将帧恢复为 `BINDING`（同时把 `pending_slot` 置 `None`）。
   - 随后在 `Decide.handle` 正常调度循环中，队列将该帧当前 `SLOT_NODE` 排到队头（天然遵守事实先判、`StepDone` 抢占边界与档位顺序）。
   - **`Decide._slot` 顶部**（`way_version` 检查之后、**调用列举器与问 Jev 之前**）：
     - 检查 `SLOT_ANSWERS` 是否有 `(fid, spec["slot"])` 的答案；若 `spec` 是合成前置区域槽，同时检查其 `narrowed["slot"]` 是否有直填答案；
     - **命中本槽答案**：直接提交 `FRAME_BINDING.bind(frame=fid, slot=spec["slot"], value=answer["value"])`，**跳过列举与 Jev 提问**；若所有槽均已绑定则走现有 `_start` 逻辑进执行槽！
     - **命中被收窄目标槽 `source` 的直填答案**：同时绑定 `FRAME_BINDING.bind(frame=fid, slot=narrowed["slot"], value=answer["value"])` 并将当前区域槽 `spec["slot"]` 绑为哨兵 `{"region": None}`，直接跳过区域与料源两问！
     - **未命中答案**（表思考选择不调用 `fill_slot`，如改写/关闭条目或什么都没写）：照现有路径执行——`open` 槽或再次 `none_fits` 走 `slot_unfilled` 进终态 `failed`，不重复请求（守 F-6 每槽至多一次 `slot_open`）。

> **为什么不在 `_release` 里直接发 `FrameStart`？**
> 在 `_release` 里若直接把最后一个槽绑完，此时若执行槽正在运行另一个帧且尚未到 `StepDone` 边界，直接发 `FrameStart` 会违反抢占步骤边界铁律（`decide.py:43`），而不发 `FrameStart` 又会让 `bound == params` 的帧滞留在 `BINDING` 态无法被 `queue_view` 拾取。放在 `Decide._slot` 入口消费则把 `fill_slot` 纳入唯一的自然调度流，所有既有不变量零例外生效。

#### 4. B-7 区域收窄透明化（根治 `walled-3 outer7/16` 认知错乱）

当 `outer.slot_facts(snap, req)` 渲染 `slot_open` 消息时，做三项清晰改造：

1. **候选行显式带键 `[v1]`..`[vN]`**：
   - `- [v1] my plot (told to me when I arrived): columns (24, 35)–(26, 37), 4.0 m from me`
   - 末尾不再写 M-3i 的 `SLOT_ASKED_AGAIN`“写日记递纸条”提示词，改为简洁陈述机制：
     - 列出了候选时：`I chose none of them. To fill this slot directly, call fill_slot for item [<id>], slot "<slot>" with pick ("v1"..) or values.`（若该槽属黑名单 `site`/`route`/`person`，只写 `with pick ("v1"..)`，不诱发被拒的 `values`）。
     - 开放槽（0 列出）时：`For <slot>, 0 of 0 values were listed. Call fill_slot for item [<id>], slot "<slot>" with values to supply it.`
2. **收窄区域槽透明呈现**：若 `pending_slot["narrowed"]` 非空（即因 B-7 回退到合成区域槽 `R`）：
   - 紧接候选列表显式写出被收窄目标槽及其参数：`This area slot narrows "<narrowed_slot>" (<narrowed_name>, params: <params>).`
   - 显式列出本次调用已试过且被排除的区域（复用 `candidates.TRIED_FOR` / `tried_text`），不再让模型去 `# Calls I have started` 里大海捞针；
   - 若 `narrowed` 类型不在黑名单（即 `source`），补一句：`You may also call fill_slot for item [<id>], slot "<narrowed_slot>" with values (box and material, or a noted source name) to skip picking an area.`
3. 效果对照 M-3j `walled-3 outer16`：模型一眼看清“是在为 `gather_and_return` 的 `source` 找区域，石堆已试过 3 选 0”，只需一次 `fill_slot(item="s77", slot="source", values=[{"param":"box","value":[[21,512,32],[23,512,32]]},{"param":"material","value":11}])` 即可原地救活 `s77`，无需弃用方式、无需写 `add_command`、无需写日记递纸条！

---

### D-3 彻底拆除 4 块历史补丁（架构减负，反劣化）

所有 4 块补丁均是“表思考绝不直接填槽”禁令催生的绕路机制；D-1 与 D-2 就位后，它们的存在理由完全消失，必须**同步彻底拆除**（AGENTS §2.2 第 1、2、7 条）：

| # | 拆除对象 | 原出处 | 劣化 / 实跑无效证据 | 拆除内容 | 替代不变量 |
|---|---|---|---|---|---|
| 1 | **`add_todo.how_long` 字段与 `planned` 时长候选** | M-3g D-3 / D-4 / D-5 | 4 轮 24 次实跑中 101/117（**86.3%**）、M-3j **25/25（100%）** 的待办对应方式没有时长参数，全是无用噪音；强行破坏待办结构通用性 | 删 `formats.HOW_LONG` 与 `add_todo` 该字段；删 `store.how_long_of` 与节点 `how_long` 字段；删 `candidates._durations` 的 `SOURCE_PLANNED` / `PLANNED_LENGTH` / `PLANNED_OUT_OF_BOUNDS`；删 `render.HOW_LONG_SEGMENT`；移除 `semantic_types.json` duration `about` 中对应句 | 需要指定时长时，直接经 D-1 `bindings: [{"param": "seconds", "value": 7200}]`（或补槽 `fill_slot`）传值；不带 `bindings` 时仍由 `_durations` 列“到时段结束”与三档供 Jev 选 |
| 2 | **`outer.SLOT_ASKED_AGAIN`“写日记递纸条”提示词** | M-3i D-1 | 让模型通过写自然语言日记向 Jev 传递槽选择，曾引发 M-3i `pit-2` 反向误选（1/5）；对 `open` 槽完全无效 | 删 `outer.SLOT_ASKED_AGAIN` 常量与拼接，替换为 D-2 清晰的 `[v1..vN]` + `fill_slot` 机制说明 | L3 通过结构化 `fill_slot` → `SLOT_ANSWERS` 直接交回槽值，日记回归纯粹情景笔记 |
| 3 | **`tried_regions.at` 时间戳特例** | M-3h D-4 第 1 条 | M-3h、M-3i、M-3j 共 18 次实跑、17 次收窄重列中触发 **0 / 17 次**；为绕过 B-7 跳过逻辑引入跨栏时间戳比较 | 删 `store.tried_regions` 记录中的 `at` 字段与 `_frame_retry_region` 中按 `at` 放行的特例；`candidates._regions` 恢复单纯按列范围跳过已试区域；`store.noted_sources_in` 去掉 `after` 参数 | B-7 触发 `slot_open` 时，经 D-2 `fill_slot` 直接给 `source` 填值（或填命名料源名），不再绕道“记料源 → 靠时间戳解锁重问区域 → 再问料源” |
| 4 | **`note_region`“1×1 单列充当点”提示词补丁** | M-3h D-4 第 2 条 | 迫使模型为“站位点”创建 1×1 假区域（M-3j 3 次，R-57），污染命名区域表（后续 `survey`/`route`/`source` 区域列举混入无意义的 1×1 站位点） | 删 `formats.OUTPUT_TEXT["note_region"]` 中的 `"Its middle is listed when a place is picked; one column notes one spot."` | 点位直接经 D-1 `bindings` 或 D-2 `fill_slot` 传 `(x, z)`；**保留 `note_region` 纯粹记命名区域、保留 `note_source` 纯粹记长期料源知识库**（M-3j 中 `note_source` 5/5 被采纳、8/9 选中，作为跨天复用知识库价值明确） |

---

### D-4 工具表结构性瘦身（−16.4% ~ −20.6%）与 `add_plan_item` 合并评估

#### 1. 必做项：从 `write_experience` schema 剔除 8 个禁用原子（立省 13,592 字符）

- **现状冲突**：`accept.CONTRACT`（源自 `semantic_types.json["arg_sources"]`，M-3e 已定 ⑤）已明令 8 个原子（`attach`、`detach`、`dig_cell`、`move_to`、`place`、`pour`、`prefab`、`scoop`）因存在无合法来源的参数（`_no_source`），**永远不能作为 `write_experience` 的步骤**；但 M-3e Q7 当时决定“暂不删工具 schema 分支”，导致每轮 DeepSeek 请求都在 `write_experience` 的递归 `$def.node.anyOf` 里重复发送这 8 个必拒原子的完整参数定义。
- **实现方式（严格守 SSOT，AGENTS §2.2 第 2、3 条）**：
  - 禁用原子集合**不硬编码在 `formats.py`**，而是由 `accept.DISALLOWED_IN_WAYS` 从 `accept.CONTRACT` 唯一派生，经参数 `disallowed_in_ways` 传入 `formats.m3_mind_ops(sem_types, disallowed_in_ways)` → `node_schema(params=True, exclude_atoms=...)`；
  - **`add_command`（`COMMAND_CALLS_SCHEMA`）与执行态树（`TREE_ROOT`）继续保留全部 24 个原子**（因为一次性指令与绑定后的 `do_listed` 合法使用 `move_to`、`dig_cell`、`place` 等）；
  - `accept.CONTRACT`、`CONTRACT_SHA`（`9962e05a46b96130`）与 `contract_problems` 保持不变（离线验证 `accept._node_value_positions` 只遍历非原子节点，不受影响）；
  - **零语义损失，反令语法约束与语义契约严格对齐**：在 DeepSeek 严格模式下，模型在语法层就不再生成 `ATOM_NOT_IN_WAYS` 违例（M-3j 仍有 1 次此类拒绝）。
- **离线实测收益**：仅此一项立省 **13,592 字符**（默认 JSON，紧凑 12,363 字符），占原工具表 **20.7%**。

#### 2. 重点评估（待用户拍板）：是否趁本次架构整洁化合并 `add_todo` + `add_schedule_entry` → `add_plan_item`（兑现 F-H-10）？

总框架稿 F-H-10（`2026-11-25` §7）指出：“日程与待办在数据上已是同一种 L2 节点”，当时因改动面大而暂缓合并。在本次 D-3 删除 `add_todo.how_long`、D-1 为两者同步新增 `bindings` 之后，两个工具的字段对比如下：

| 字段 | `add_schedule_entry` | `add_todo`（删 `how_long` 后） | 统一 `add_plan_item` |
|---|---|---|---|
| `what` / `why` / `how` / `bindings` / `parent` / `after` | 全部相同（6 项） | 全部相同（6 项） | 全部共享（只定义 1 份） |
| 时段 `{day, from, to}` | 必填（拆为 3 字段） | 无 | 可空对象 `window: {day, from, to} \| null` |
| 不早于 `{day, time}` | 无 | 可空 `not_before` | 可空对象 `not_before: {day, time} \| null`（与 `window` 互斥：有时段则 `not_before` 必为 `null`，`Accept` 拒 `window_and_not_before`） |

> **为什么不同时合并 `add_command`？**
> `add_command` 携带的是字面动作清单 `calls`（而非 `how` + `bindings`），只作根不可带 `parent`/`window`，且在 F-O-7 下被打断即进终态 `failed`（区别于方式节点回 `ready`）。合并 `add_command` 会制造一个满是互斥字段的“上帝工具”，反而破坏正交性；因此**只合并 `add_todo` + `add_schedule_entry` → `add_plan_item`，`add_command` 独立保留**。

**两种方案精确量化对比（基于 M-3j 冻结代码实测）**：

| 维度 | 方案 A（推荐）：本次同步合并为 `add_plan_item` | 方案 B：暂缓合并，保留 `add_todo` + `add_schedule_entry` |
|---|---|---|
| **表思考工具数量** | **17 个**（增 `fill_slot`、并 2 为 1，总数不涨） | 18 个（净增 1 个） |
| **工具表总字符（实测）** | **52,097 字符（−20.6%）** / 紧凑 48,577（−20.3%） | 54,893 字符（−16.4%） / 紧凑 51,252（−15.9%） |
| **额外节省** | 多省 **2,796 字符**（消灭一份重复的 `how_schema` + `bindings` + `PARENT` + `AFTER` + `OUTPUT_TEXT`） | 每次 DeepSeek 请求仍发送两份几乎完全相同的 schema |
| **DRY 与架构整洁度** | **最优**：L2 方式节点只有一个写入口；彻底消灭“同一件事该排日程还是写待办”的认知分裂（M-3j 55 次写计划会话中有 7 次同会话双写） | 删掉 `how_long` 后留下两个 90% 重复的孪生工具，违背 DRY |
| **内部存储与基线兼容性** | **零破坏**：`store.py` 继续按 `window != None` 记 `S.SCHEDULE`（`sN`）、`window == None` 记 `S.TODO`（`tN`）、`parent != None` 记 `S.SUBGOAL`（`gN`）；`queue_view`、`render`、`decide`、`slot`、J-0–J-16、R-8 `by_kind`、R-35 全部无缝兼容；仅 `R-4 by_tool` 合并为 `outer:add_plan_item` | 全部工具名不变 |
| **测试改造边际成本** | D-3 删 `how_long` **已经必须修改 ~350 处 `add_todo` 测试调用**；同步合并只需顺带改 88 处 `add_schedule_entry` 测试调用（总计一次扫完，避免日后二次大改测试） | 本轮改 ~350 处 `add_todo`；若下轮再合并，同一批测试要改第二遍 |
| **归因干扰风险** | 极低：`add_plan_item` 仅把两个字段同构的工具合二为一，`window` 非空/为空与原行为 1:1 映射，经 Stage 2 单会话探针即可验证模型用法正确 | 无新增工具名变更 |
| **配套命名：`close_todo`** | 可选保持 `close_todo`（减少 120 处无关改动）或顺手改为 `close_plan_item`（命名彻底对称；建议连同 `add_plan_item` 一起定） | 保持 `close_todo` |

**推荐意见**：**推荐方案 A（趁本次架构整洁化同步合并 `add_todo` + `add_schedule_entry` → `add_plan_item`，保留 `add_command` 独立）**。理由：D-3 删除 `how_long` 后两个工具已成为几乎逐字重复的孪生 schema，且 D-3 本身就要翻修全部 `add_todo` 测试夹具，现在合并是边际成本最低、架构最干净的窗口。是否同时把 `close_todo` 改名为 `close_plan_item` 一并交用户拍板。

---

### D-5 拟推翻 / 修订的以往用户决定清单（响应用户指示）

按照用户要求（“你要是觉得之前的决策有问题就提出来”），以下明确列出本稿拟推翻或修订的 **6 项历史决定**（其中第 6 项仅在用户批准 D-4 方案 A 时生效）：

| # | 原决定与出处 | 原决定要点 | 为何形成架构劣化 | 本稿如何以更简洁统一的不变量替代 |
|---|---|---|---|---|
| 1 | **表思考绝不直接填槽值 / 条目不带实参**（通用心智稿 U-13 条目半句；三循环稿 §3.3、U-16、U-26；M-3g §一 ②；M-3h §一 ②） | 节点 `how` 只写方式名、不带任何实参；表思考只能写间接记忆让 Jev 重选，绝不能把值直接交进槽 | 把“L1 经验模板不存实参（防经验退化）”与“L2 节点实例不带已知实参”混为一谈，迫使后续连续堆叠 4 块绕路补丁、`open` 槽永久死锁、模型大量滥用 `add_command` 绕开槽系统 | **分层解耦**：L1 模板严守 0 实参（U-13 精华保留）；L2 实例支持白名单可选预绑定 `bindings`（D-1）；L3 补槽支持 `fill_slot` 直交 `SLOT_ANSWERS`（D-2）；动态句柄 `site`/`route`/`person` 严禁手填（守 U-25） |
| 2 | **M-3g ②′ / D-3–D-5：`add_todo` 必填 `how_long`**（`2026-11-28` §一 ②′、D-3–D-5） | 待办结构强加必填字段 `how_long`，仅用于时长槽多列一个 `planned` 候选 | 4 轮实跑 86.3%（M-3j 100%）无人读取，沦为高频必填噪音；为单一 `sem` 类型破坏 L2 节点结构的通用性 | 彻底删除 `how_long`（D-3 #1），时长等所有白名单参数统一走节点可选 `bindings` |
| 3 | **M-3h D-4 第 1 条：`tried_regions.at` 时间戳特例**（`2026-11-29` D-4 #1、O-2） | `tried_regions` 记录写入时刻 `at`，若其后在该区域新记了料源则重列区域槽不跳过它 | 18 次实跑、17 次重列触发 **0 次**；靠跨栏时间戳打破 B-7 跳过规则，是典型的补丁套补丁 | 彻底删除 `tried_regions.at` 与特例（D-3 #3）；B-7 触发 `slot_open` 时透明展示目标槽与已试区域，允许 `fill_slot` 直填 `source`（D-2） |
| 4 | **M-3h D-4 第 2 条：`note_region` 单列充当点位提示词**（`2026-11-29` D-4 #2） | 在 `note_region` 约束段教模型用 1×1 单列区域的中点作为 `place` 候选 | 迫使模型为单点坐标污染命名区域表（M-3j 3 次），污染后续 `survey`/`route`/`source` 区域列举 | 删除该提示词补丁（D-3 #4）；点位直接经 `bindings` / `fill_slot` 填 `(x, z)`，`note_region` 回归纯粹记区域 |
| 5 | **M-3i ① / D-1：`outer.SLOT_ASKED_AGAIN` 写日记递纸条**（`2026-11-30` §一 ①、D-1） | 补槽消息末尾提示模型“把想要的值写进日记，重问时会被 Jev 读到” | 用自由文本日记充当跨层参数回传协议，脆弱（M-3i `pit-2` 反向误选）且对 `open` 槽完全失效 | 删除 `SLOT_ASKED_AGAIN`（D-3 #2），改用结构化 `fill_slot`（`pick` / `values`）+ `SLOT_ANSWERS`（D-2） |
| 6 | **M-3e Q7（局部修订）+ 总框架稿 F-H-10（若批准方案 A）**（`2026-11-25` M-3e Q7；总框架稿 F-H-10） | Q7：暂不从工具 schema 删除禁止分支；F-H-10：暂缓合并计划工具 | Q7 留下的 8 个必拒原子白占工具表 20.7% 字符；删 `how_long` 后 `add_todo` 与 `add_schedule_entry` 成为 90% 重复的孪生工具 | 仅剔除 `write_experience` 中 8 个 `ATOM_NOT_IN_WAYS` 禁用原子（允许原子的字面分支仍交 `accept` 查，守 `CONTRACT_SHA` 不变）；若批准方案 A，同步兑现 F-H-10 合并为 `add_plan_item`（D-4） |

> **明确保留不动的核心历史决定**：U-10（代码只给事实、不做主观判断）、U-13 模板半句（经验 0 实参）、U-15（执行槽无模型、决策只用 Jev、思考用 LLM）、U-25（选址只限区域与点位，`site` 只来自 `site/4`）、U-31（`route` 只来自 `find_route`）、U-34/U-35（四层框架、终态封闭、等待范围=请求范围、每槽至多一次 `slot_open`）、M-3h D-2（`note_source` 保留作为跨天料源知识库）。

---

## 四、D-6 外部学术与工业权威依据与原创决策清单（AGENTS §2.2 第 8 条）

### 4.1 外部权威依据（均核自本仓已验证原文摘录）

| 机制 | 权威来源 | 核对原文摘录（出自本仓 `2026-11-25` / `2026-11-23` / `2026-11-28` 原文核对记录） | 适用条件与本项目对应 | 取舍与差异 |
|---|---|---|---|---|
| **L1 模板 vs L2 实例参数代换（D-1）** | **APA**（Ghallab, Nau & Traverso, *Automated Planning and Acting*, 2024-09-16 手稿）§3.1.2 p.67；**SHOP2**（Nau et al., 2003, *JAIR* 20:379–404, arXiv:1106.4869）§2 p.380 & §6.2 p.395 | APA §3.1.2 p.67: `"An instance of a method template is given by the substitution of its variables arg1, . . . , argk by constants."`；SHOP2 §2 p.380: `"a set of methods, each of which is a prescription for how to decompose a task into subtasks..."` | 方法模板（L1 经验）只定义形式变量，任务实例（L2 节点）承载变量到常量的代换（`bindings`），二者职责严格正交 | SHOP2 为离线全量规划，一次性绑定全部变量；本项目在线运行且世界动态变化，因此只允许 L2 部分实例化静态/已知参数，把动态句柄留到开帧时晚绑定 |
| **部分实例化意图计划（D-1）** | **BDI / Jason 手册**（Bordini & Hübner, Release 0.9.5, 2007-02, §2.3 p.3）；**Rao & Georgeff 1995**（ICMAS-95 pp.312–319, p.316–317） | Jason §2.3: `"Each intention is a stack of partially instantiated plans"`；Rao & Georgeff 1995 p.316: `"Next, the agent modifies the intention and desire structures by dropping all successful desires and satisfied intentions, as well as impossible desires and unrealizable intentions."` | L2 计划节点天然允许**部分实例化**：思考时已确定的参数直接绑定在实例上，未确定的自由变量保持未绑定直到执行展开（开帧时由 Jev + 列举器补齐） | BDI 通过逻辑合一（unification）对信念库绑定自由变量；本项目心智非逻辑库，自由变量仍由代码列举候选 + Jev 封闭选择完成 |
| **Impasse 升级与子目标结果回传（D-2）** | **Soar**（Laird et al., *The Soar User's Manual* Version 9.6.5）§2.1.2 p.14、§2.7.1 p.35、§2.7.3 p.38 | §2.1.2 p.14: `"When the knowledge to perform the problem-solving functions is not directly available in productions, Soar is unable to make progress and reaches an impasse."`；§2.7.3 p.38: `"In order to resolve impasses, subgoals must generate results that allow the problem solving at higher levels to proceed."` | L2 参数槽遇 `none_fits` 或 `open` 无法推进即陷入 impasse（`slot_open`），升级到 L3 表思考（子目标）；`fill_slot` → `SLOT_ANSWERS` → `Decide._slot` 正是将子目标结果直接返回上层状态以解除 impasse，让原帧继续推进 | Soar 子状态由架构自动维护依赖并可自动 chunk；本项目不自动 chunk，结果经单写者栏 `SLOT_ANSWERS` 返回并受每槽一次 `slot_open` 封顶 |
| **槽位回填不重问与域界限（D-1 / D-2 / D-3）** | **Amazon Alexa Dialog Interface**（`Dialog.ElicitSlot`）；**PDDL 2.1**（Fox & Long 2003, *JAIR* 20, §5.2–5.3） | Alexa `Dialog.ElicitSlot`: `"be sure to set any filled slot values on the new intent to prevent Alexa from asking the user for the same values again."`；PDDL 2.1 §5.2–5.3: 域定义参数约束界限、计划实例自带选定值 | 已填妥的槽值直接写入实例/帧绑定，跳过重复提问（根治重问同槽循环）；参数合法范围由方式 schema 定义，具体取值随 L2 节点携带 | 不再保留 M-3g“表思考写下值还要绕 Jev 重选”的折中形态，回归直接回填与直接绑定 |

### 4.2 本项目约束对应与原创决策汇总（实施前报用户）

检索范围：§4.1 全部文献及总框架稿 §5.2 已核 16 项原文。下列 3 项属于本项目特定约束下的原创工程设计：

| 编号 | 原创决策 | 现有外部方案为何不直接适用 | 风险 | 核心不变量 | 验证用例 |
|---|---|---|---|---|---|
| **O-1** | **D-1 白名单 / 黑名单切分**（标量、`open`、命名 `region`/`source`、`place`/`region_cells`/`region_columns`/`source` 可直填；运行时动态句柄 `site`/`route`/`person` 严禁手填，但允许预绑其前置 `region` 且允许补槽 `pick` 系统候选） | HTN / BDI 文献不区分体素 MMO 中的静态参数与权威动态句柄（如 `site/4` 微坐标、`find_route` 路径序列、带 `entity_epoch` 的角色实体） | 模型可能把过期料堆或错位点写进 `bindings`；黑名单拒绝可能偶发增加一轮重试 | `site`/`route`/`person` 在 `bindings` 与 `fill_slot.values` 中 100% 被 `Accept` 拒绝；`pick` 只能取 `pending_slot` 系统列举键；世界变化由权威 `prepare` 显式裁决 | V-3–V-7、V-12、V-13 |
| **O-2** | **薄单写者栏 `SLOT_ANSWERS` + `Decide._slot` 入口消费**（写者 `ACCEPT`，读与消费在 `Decide._slot` 顶部而非 `_release`） | Soar 的 superstate 共享工作内存可直接写回；本项目为线程隔离 + 每栏单写者 + `StepDone` 抢占边界，不能由 `ACCEPT` 越权写 `FRAME_BINDING` 或在 `MindChanged` 回调中越界发 `FrameStart` | 帧在会话期间被关/过期/改版时答案变孤儿 | `FRAME_BINDING` 仍只有 `DECIDE` 单写；`SLOT_ANSWERS` 按唯一 `frame_id` 隔离不泄漏；抢占与 `out_of_reach` 契约零破坏 | V-11、V-14、V-15、V-16 |
| **O-3** | **合成前置区域槽自动消解与 B-7 透明直填绕行**（预绑或 `fill_slot` 直填 `source` 时，自动以 `{"region": None}` 哨兵跳过 `region for source`；`slot_facts` 透明列出被收窄目标槽与已试区域） | 合成前置区域槽与 B-7 收窄回退为本项目独有机制（M-3b B-3 / B-7） | 渲染或 `call_args` 若误读 `{"region": None}` 会出错 | `call_args` 只取树参数名永不吐出哨兵；`render._started` 与 `_chosen_text` 跳过哨兵；B-7 挂起时模型一步直填 `source` 即跳回后续槽或开跑 | V-8、V-9、V-17、V-20 |

---

## 五、D-7 按环节测试矩阵与两阶段低成本验证方案（遵循 `../Voxim/Docs/Testing.md`）

### 5.1 先明确要证明什么（`Testing.md` §1）

- **契约**：
  1. `write_experience` 严格模式 schema 剔除 8 个 `ATOM_NOT_IN_WAYS` 原子（由 `CONTRACT` 唯一派生），`add_command` 与 `TREE_ROOT` 保留全部 24 原子；`CONTRACT_SHA` 不变；全表 `strict_problems == []`；
  2. `bindings` 与 `fill_slot.values` 共享唯一校验器，黑名单（`site`/`route`/`person`）、多角色缺项、超界、非法命名区域/料源在 `Accept` 处一次拒绝并返回规则码；
  3. `Decide._plan` 直接绑定节点 `bindings` 并自动消解前置区域槽，仅对剩余未绑槽创建 `SLOT_NODE` 问 Jev；带 `bindings` 的方式节点被打断回 `ready`；
  4. `fill_slot`（`pick` / `values` 互斥）经 `SLOT_ANSWERS` 单写者写入，由 `Decide._slot` 入口消费并直写 `FRAME_BINDING.bound`，彻底跳过 Jev 重问，打通 `open` 槽与 B-7 `source` 直填绕行，且不破坏抢占边界与 `out_of_reach`；
  5. 4 块历史补丁（`how_long`、`SLOT_ASKED_AGAIN`、`tried_regions.at`、`note_region` 单列点句）完全移除，无残留引用；
  6. （若批准方案 A）`add_plan_item` 按 `window` / `parent` 准确映射 `S.SCHEDULE` / `S.TODO` / `S.SUBGOAL`，`window` 与 `not_before` 互斥。
- **不在离线测试覆盖范围**：真实 DeepSeek 在开放场景中主动使用 `bindings` / `fill_slot` 的比例与行为偏好——交第 2 步单会话探针与第 3 步 M-3k 实跑读数观测。
- **层次与依赖**：
  - 第 1 层（纯算法与 schema）：`formats`、`accept` 纯校验、`queue_view`、`render`（无网络、无桥、无模型）；
  - 第 2 层（真实模块集成）：真实 `Store` + `Acceptor` + `Decider` + `Outer` + `LoopTest` 组合，接 `fakes` 假桥与脚本化假模型；
  - 第 3 层（M-3j 真实快照离线回放）：从 M-3j `runs/*/snapshots.jsonl` 合法还原真实快照，验证 `slot_facts` 与 `fill_slot` 链路；
  - 第 4 层（两阶段低成本实跑）：Stage 2 单会话真 DeepSeek 探针（~$0.05）→ Stage 3 M-3k 完整 6 次实跑。
- **前提与生命周期**：所有测试夹具均经真实 `boot` 与 `accept.Acceptor` 合法写入 `Store`，禁止手工拼装内部快照字段。

### 5.2 按环节测试矩阵（先红后绿 + 原位变异）

| 编号 | 环节 | 失败模型 | 证伪的最小断言（改前红、改后绿） | 变异检查 | 证据字段 |
|---|---|---|---|---|---|
| **V-1** | 格式 / Schema | 工具表过不了严格模式，或 8 个禁用原子未剔除 / 误删 `add_command` | `strict_problems(m3_tools) == []`；`write_experience` `$def.node.anyOf` 恰好不含 8 个 `DISALLOWED_IN_WAYS` 原子；`add_command` 与 `TREE_ROOT` 仍含全部 24 原子；`CONTRACT_SHA == "9962e05a46b96130"`；工具表字符降幅符合预期 | 去掉 `exclude_atoms` → 抓到 | 工具表摘要、`strict_problems` |
| **V-2** | 接纳（`bindings` 合法收） | 合法白名单预绑定被拒或规范化错 | `stay_a_while` 绑 `(x, z, seconds)`、`go_and_say` 绑 `text`、`gather_and_return` 绑 `box+material` / 命名料源名 / `region for source`、`make_my_way` 绑 `region for route` → 全 `ok: true`，存储中 `node["bindings"]` 为规范槽映射 | 某白名单类型漏放行 → 抓到 | 回执、快照 `TREE` |
| **V-3** | 接纳（`bindings` 黑名单拒） | `site` / `route` / `person` 被放行 | 分别尝试预绑 `anchor_micro`、`orientation`、`route`、`entity_id`、`entity_epoch` → 全拒，`rules` 含 `binding_forbidden_sem`，节点不进树 | 黑名单删任一类型 → 抓到 | `session_end.rejected[].rules` |
| **V-4** | 接纳（`bindings` 完整性与边界拒） | 缺角色、重名、超界、非法区域/料源、非方式节点被放行 | 表驱动：只绑 `x` 缺 `z` → `binding_incomplete_group`；`seconds: 999999` / `box` 反角 / 未知区域名 / 未知料源名 → `binding_value_invalid`；`how: null` 或 `sleep_until` 带 `bindings` → `binding_on_non_way`；未知参数 → `binding_unknown_param`；重复参数 → `binding_duplicate`；同写 `region` 与 `source` → `binding_redundant_region`；覆盖 `region_fixed` → `binding_slot_already_fixed` | 任一检查分支删去 → 抓到 | `Verdict.rules`、`TREE` |
| **V-5** | 推送心智（`render`） | 预绑定或区域槽名在推送心智里看不见，或带评价词 | 有 `bindings` 的条目行含规范绑定摘要；含合成区域槽的方式行注明区域槽名；跳过 `{"region": None}` 哨兵；所有新文本过 `EVALUATION_WORDS` 与 `REMOVED_WORDING`（0 命中） | 删渲染段 → 抓到 | `render.mind` 原文 |
| **V-6** | 决策循环（开帧预绑定） | 预绑定参数仍问 Jev，或漏传执行槽 | `stay_a_while` 全预绑 `(x, z, seconds)` → 开帧 0 次 Jev 问、直接 `FrameStart`、实参精确传入执行槽；只预绑 `seconds` → 只问 Jev `place` 1 次，不问 `seconds` | 跳过预绑定写入 → Jev 次数 > 0 抓到 | `jev` 次数、`FrameStart.bound` |
| **V-7** | 决策循环（合成区域槽自动消解） | 预绑 `source` 仍问区域，或预绑区域仍问区域 / 误走 B-7 | ① 预绑 `source`（原值或命名料源名）→ `region for source` 绑为 `{"region": None}`，0 问区域、0 问料源、`call_args` 不含 `region`；② 只预绑 `region for source` → 0 问区域、只问 Jev `source`，若 Jev 答 `none_fits` 直接 `slot_open` 不走 B-7 回退 | 删自动消解 → 多 1 次区域问抓到 | `jev`、`listing`、`FrameStart.bound` |
| **V-8** | 决策循环（方式改版 `binding_stale`） | 节点接纳后方式签名改变导致未处理崩溃或静默丢绑定 | 节点预绑旧参数 → `write_experience` 改方式删除该参数 → 节点到队头 → 显式写 `cannot_start(reason_kind="binding_stale")`，节点进 `failed`，不崩溃 | 删签名校验 → 抛 `KeyError` 抓到 | `fact(cannot_start)` |
| **V-9** | 状态表（F-O-7 打断） | 带 `bindings` 的方式节点被打断后误进 `failed` | 带 `bindings` 的 `stay_a_while` / `gather_and_return` 帧 `interrupted` → `item_status == ready`；`command` 帧 `interrupted` → `failed` | 改 `queue_view` 条件 → 抓到 | `item_status` |
| **V-10** | 存储（单写者 `SLOT_ANSWERS`） | 越权写 `SLOT_ANSWERS` 或 `ACCEPT` 越权写 `FRAME_BINDING` | 非 `ACCEPT` 写 `SLOT_ANSWERS`、`INNER`/`FIXTURE` 代写 `SLOT_ANSWERS` → `WriterError`；`ACCEPT` 写 `FRAME_BINDING` → `WriterError` | 放宽 `COLUMNS` → 抓到 | `WriterError`、`write` 日志 |
| **V-11** | 接纳（`fill_slot` 收/拒） | 无挂起帧、错槽、`pick`/`values` 同填或同空、非法键、黑名单手填被放行 | 表驱动：合法 `pick="v2"`（含 `site`/`route` 槽！）→ `ok: true`；合法 `values`（`open`/`place`/`source`/命名料源/命名区域）→ `ok: true`；无 `SUSPENDED_FOR_THINKING` 帧 → `fill_slot_no_pending`；错槽 → `fill_slot_wrong_slot`；`pick` 与 `values` 同非空或同空 → `fill_slot_mode_conflict`；`pick="v99"` → `fill_slot_bad_pick`；对 `site`/`route`/`person` 用 `values` → `binding_forbidden_sem` | 任一校验删去 → 抓到 | `Verdict.rules`、`SLOT_ANSWERS` |
| **V-12** | 闭环（`fill_slot` `pick` 跳过 Jev） | 补槽 `pick` 后仍重问 Jev | `site` 槽 Jev 答 `none_fits` → `slot_open` → 假表思考 `fill_slot(pick="v1")` → `MindChanged` → `Decide._slot` 消费 `SLOT_ANSWERS`、0 次 Jev 重问、直接绑定 `v1` 对应 `site` 句柄并 `FrameStart` | 删 `_slot` 入口消费 → 多 1 次 Jev 抓到 | `jev` 次数、`frame`、`SLOT_ANSWERS` |
| **V-13** | 闭环（彻底打通 `open` 槽） | `open` 槽仍走 `slot_unfilled` 死胡同 | `go_and_say` 到 `text`（`open` 槽）→ 0 候选发 `slot_open` → 假表思考 `fill_slot(values=[{"param":"text","value":"Hello!"}])` → `MindChanged` → `Decide._slot` 直绑 `"Hello!"` → 帧执行 `say("Hello!")` `completed`；对照：假表思考不调 `fill_slot` → 仍走 `slot_unfilled` | 删 `open` 前置消费 → 进 `slot_unfilled` 抓到 | `fact`、`frame`、假桥调用 |
| **V-14** | 闭环（抢占边界 & `out_of_reach` 安全） | `fill_slot` 在另一帧步骤中途强行抢占，或对已关/过期节点发 `FrameStart` | ① 高档帧在跑（未到 `StepDone`）时低档/同档 `slot_open` 收到 `fill_slot` + `MindChanged` → 不发 `FrameStart`，待运行帧结束才消费并启动；② 会话中同时 `fill_slot` 并 `close_todo` → `_release` 直接 `_void`，不启动 | 把消费移入 `_release` 直接 `_start` → 抓到 | `frame` 事件次序 |
| **V-15** | 闭环（B-7 透明化 + 直填 `source` 绕行） | B-7 挂起 `region for source` 时 `slot_facts` 缺目标槽/已试区域，或直填 `source` 无法跳过区域槽 | 构造 `source` 试石堆 `none_fits` → B-7 回退 `region for source` → `none_fits` → `slot_open`：① `slot_facts` 含 `[v1..vN]`、被收窄槽 `source`、已试石堆记录与直填提示；② 假表思考调 `fill_slot(slot="source", values=[box, material])` → `region for source` 绑哨兵、`source` 绑目标值、0 次 Jev 重问、继续后续槽直到 `gather` 执行 | 删 `slot_facts` 透明段或直填绕行 → 抓到 | `deepseek.request`、Jev 次数、`frame` |
| **V-16** | 拆除验证（4 块历史补丁） | 历史补丁残留 | ① `add_todo`（或 `add_plan_item`）schema 与 `store` 节点不含 `how_long`，`candidates` 无 `SOURCE_PLANNED`，`render` 无 `HOW_LONG_SEGMENT`；② `outer` 无 `SLOT_ASKED_AGAIN`；③ `store.tried_regions` 无 `at` 字段，`noted_sources_in` 无 `after` 参数；④ `note_region` 说明不含 `"one column notes one spot"` | 保留任一旧符号/句 → 抓到 | AST/schema/常量断言 |
| **V-17** | M-3j 真实快照离线回放 | 真实历史 `slot_open` 快照渲染异常或 `fill_slot` 接不住 | 从 M-3j `runs/walled-3/snapshots.jsonl` 提取 `outer7`（`s22`）与 `outer16`（`s77`）对应前序状态，经真实 `Acceptor` 重建等价快照并回放 `slot_facts` + `fill_slot` → 全部正确生成透明提示并一步恢复执行 | — | `slot_facts` 原文、`frame` |
| **V-18** | （若批准 D-4 方案 A）`add_plan_item` 统一工具 | 种类映射错或 `window`/`not_before` 同时写被放行 | `window` 非空 & `parent` 空 → `S.SCHEDULE`（`sN`）；`window` 空 & `parent` 空 → `S.TODO`（`tN`）；`parent` 非空 → `S.SUBGOAL`（`gN`，可带 `window`）；`window` 与 `not_before` 同非空 → 拒 `window_and_not_before`；过期 `window` → 仍拒 `window_ended`（J-10 不变） | 删互斥检查 → 抓到 | `TREE`、`Verdict.rules` |
| **V-19** | 诊断脚本 | 新增读数 R-62–R-66 算错 | 构造日志含预绑定、Jev 槽问、`fill_slot`（`pick` / `values` / `source` 绕行）、`add_command` 分类与工具表摘要 → 诊断输出逐项精确一致 | — | `diagnose_m3e.py` 输出 |

### 5.3 三阶段低成本验证方案

1. **第 1 步（$0.00，全离线契约 + 回放 + 变异）**：
   - 在新复制目录 `.demo/observe/npc-three-loop-m3k-<日期>/` 实施，先红后绿跑通全部 `V-1`–`V-19` + 既有测试套件；
   - 跑 `run.py dry` 三种预设四项 0；整份 `test_run` 串行连跑 5 次 0 失败；
   - 逐项核对 `strict_problems == []`、工具表字符降幅与新指纹冻结。
2. **第 2 步（~$0.05，极低成本真实 DeepSeek 单会话探针）**：
   - 在开启完整 6 次长跑（~$1.3–$1.5）前，抽取 **3 个 M-3j 真实 `slot_open` 场景快照**（① `walled-3 outer7` B-7 `source_a`；② `walled-3 outer16` B-7 `source`；③ 1 个 `place` 或 `open` 槽 `slot_open`），用新版工具表与 `slot_facts` 各跑 **1 次单会话 DeepSeek 真实调用**（共 3 次会话，预计花费 ≤ **$0.05**）；
   - 门控核查：① 新工具表 DeepSeek 100% 接收（HTTP 200，0 格式错）；② 至少 2/3 探针模型主动调用 `fill_slot` 并被 `Acceptor` 接纳（而非弃用方式改写 `add_command`）；③ 观察 `bindings` 说明是否清晰无歧义。探针不通过立即调优说明，不浪费整轮实跑经费。
3. **第 3 步（M-3k 完整 6 次实跑，pit × 3 + walled × 3）**：
   - 沿用 `configs/trapped.json` 上限与 J-0–J-16 机械判定（J-12 工具表摘要更新为 M-3k 冻结值；J-9 `contract_sha` 不变）；
   - **新增 5 项核心读数（与 M-3j 基线直比）**：

| 读数 | 含义 | M-3j 基线（6 次） | 预期观察方向（不作硬判定） |
|---|---|---|---|
| **R-62 预绑定率** | 写方式节点时带非空 `bindings` 的比例，按 `sem` 类型与接受/拒绝码分列 | —（新） | 模型是否自然使用 `bindings`，黑名单拒绝是否接近 0 |
| **R-63 Jev 槽问降幅** | 每次开帧平均 Jev 参数槽问数（及总槽问数） | 246 问 / 106 帧（**2.32 问/帧**） | 预期显著下降 |
| **R-64 `fill_slot` 闭环率** | `slot_open` 会话中调 `fill_slot` 占比（分 `pick` / `values` / B-7 直填 `source`）、之后帧直接推进并完成占比 | 补槽后新帧 **4 / 10**（R-30）；`open` 槽闭环 0 | 预期大幅提升，B-7 不再导致弃用方式 |
| **R-65 `add_command` 净化度** | `add_command` 总条数，及其中仅用于绕开 `gather`/`travel`/`build` 填槽的占比 vs 真正一次性路线调用占比 | 54 条（R-10） | 预期总条数下降，回归纯粹一次性指令 |
| **R-66 工具表瘦身与前缀缓存** | 表思考工具表字符数、DeepSeek 平均 `tokens_in` 与前缀缓存命中率 | 65,654 字符；38,539 / 34,588（**89.7%**） | 工具表降 **16.4%–20.6%**，缓存命中率维持 ≥ 88% |

---

## 六、风险与缓解

| # | 风险 | 影响 | 缓解与观测 |
|---|---|---|---|
| 1 | **模型在 `bindings` 中频繁尝试手填 `site`/`route`/`person`** | 触发 `binding_forbidden_sem` 浪费思考轮次 | 工具说明明确列出黑名单 3 类型；拒因直接提示“可预绑其前置区域槽名”；读 R-62 拒绝码分布 |
| 2 | **模型在 `bindings` 写过期的 `source` 盒或 `place` 坐标** | 执行时被世界权威拒绝（`exhausted`/`out_of_reach`/`no_path`） | 符合“权威裁决 + 显式失败”铁律；帧进 `failed` 后经卡住上交表思考，不静默兜底 |
| 3 | **单会话同时 `fill_slot` 又 `close_todo` 或改写方式** | 可能产生无用 `SLOT_ANSWERS` 写入 | `_release` 优先查 `out_of_reach` 直接作废帧；`_slot` 优先查 `way_version` 不符作废帧；`SLOT_ANSWERS` 按 `frame_id` 隔离永不污染其他帧 |
| 4 | **拆掉 `how_long` 后，模型在写 `stay_a_while` 待办时忘记写 `bindings: seconds`** | 时长槽回退到 Jev 在三档（1/5/10 分钟）里选或触发一次 `slot_open` | 即使忘了，`slot_open` 现在也能通过 `fill_slot(values=[{"param":"seconds",...}])` 一轮救活，不再死锁；读 R-62 与时长槽 `none_fits` |
| 5 | **若采纳方案 A 合并 `add_plan_item`，测试夹具改动面约 440 处** | 实施工作量略增，且 M-3k 同时含机制变更与工具合并 | 拆独立串行子步实施（§七），先做合并再做 D-1/D-2 或先做 D-3 删 `how_long` 时一步到位替换，每步全绿 + 原位变异，Stage 2 探针低成本验真 |

---

## 七、建议实施次序（串行短步，每步先红后绿）

复制 M-3j 冻结版（`bc63c5035c542499`）到 `.demo/observe/npc-three-loop-m3k-<日期>/`，M-3j 目录冻结不动。每步交独立代理会话串行执行：

| 步 | 内容 | 涉及模块 | 测试 |
|---|---|---|---|
| 0 | 复制 M-3j 冻结版，基线全绿，记指纹；准备 `plan.md` 与 `steps/`（统筹） | — | 既有全量 |
| 1 | **D-3 拆除 4 块历史补丁 + D-4a 剔除 `write_experience` 8 禁用原子**（若批准方案 A，同步在同一步把 `add_todo` + `add_schedule_entry` 合并为 `add_plan_item`，一次完成测试夹具更新） | `formats`、`accept`、`store`、`candidates`、`render`、`outer`、测试 | V-1、V-16、（V-18） |
| 2 | **D-1 节点级可选预绑定 `bindings`**：schema、共享槽值校验器与 9 个拒绝码、`TREE` 存储规范化、`render` 绑定与区域槽名展示、`Decide._plan` 预绑与合成区域槽自动消解、`binding_stale`、F-O-7 验证 | `formats`、`accept`、`store`、`candidates`、`render`、`decide`、测试 | V-2–V-9 |
| 3 | **D-2 补槽直填 `fill_slot` + `SLOT_ANSWERS` + B-7 透明化**：`FRAME_BINDING.pending_slot`、`SLOT_ANSWERS` 单写者栏、`fill_slot` 工具与接纳（复用 D-1 校验器）、`outer.slot_facts` `[v1..vN]` 与 B-7 透明段、`Decide._slot` 入口消费与 `source` 直填绕行 | `formats`、`store`、`accept`、`outer`、`decide`、测试 | V-10–V-15 |
| 4 | **M-3j 真实快照回放 + 诊断读数 R-62–R-66 + 全量离线冻结**：`test_run` 串行 5 次、`run.py dry` 三预设四项 0、重算指纹冻结 | `test_run`、`scripts/diagnose_m3e.py`、`test_diagnose_m3e.py` | V-17、V-19、全部 |
| 5 | **Stage 2 极低成本真 DeepSeek 单会话探针**（3 个 M-3j `slot_open` 快照，≤ $0.05）→ 核对通过后再定 M-3k 完整 6 次实跑计划 | — | 探针 3 项门控 |

---

## 八、待统筹复核与用户拍板清单

1. **【核心取舍】D-4 方案 A vs 方案 B：`add_todo` + `add_schedule_entry` 是否趁本次合并为 `add_plan_item`？**
   - **推荐方案 A**（同步合并为 `add_plan_item`，`add_command` 保持独立）：工具总数维持 17 个不涨、工具表共瘦身 **−20.6%**（比方案 B 多省 2,796 字符）、彻底兑现总框架稿 F-H-10、且顺带借 D-3 删 `how_long` 的夹具改造一次到位；内部 `store` 仍按 `window` / `parent` 区分 `schedule`/`todo`/`subgoal`，与 M-3j 读数基线兼容。
   - **附属子题**：若采纳方案 A，`close_todo` 是否同步更名为 `close_plan_item`（命名彻底对称），还是沿用 `close_todo` 少改 120 处日志/测试引用？推荐**同步更名为 `close_plan_item`**（架构整洁优先）。
2. **D-1 F-O-7 定案确认**：带 `bindings` 的方式节点被打断（`interrupted`）后仍回 `ready`（只让 `command` 进 `failed`），因为动态句柄 `site`/`route`/`person` 严禁手填且 `done`/`failed` 已是终态。确认无异议即定案。
3. **D-5 拟推翻 / 修订的 6 项历史决定确认**：确认同意推翻/修订原“表思考绝不直接填槽”、M-3g `how_long`、M-3h `tried_regions.at` 与 `note_region` 单列点句、M-3i `SLOT_ASKED_AGAIN`、M-3e Q7（8 禁用原子）以及（若选方案 A）F-H-10 暂缓项。
4. **§4.2 原创决策 O-1–O-3 报备**（AGENTS §2.2 第 8 条）：白名单/黑名单切分、`SLOT_ANSWERS` 栏与 `_slot` 入口消费、合成区域槽自动消解与 B-7 透明绕行。

---

## 九、对现行文档的回填清单（用户拍板后由统筹执行；只加注、原文保留）

1. **通用心智稿**（`2026-11-21`）§0“条目、方式”与 U-13：加注“2026-12-01 修订：L1 经验仍严守 0 实参，L2 计划节点允许携带白名单可选 `bindings`（见本稿 D-1）”。
2. **三循环稿**（`2026-11-23`）§3.3 待办节点/调用帧、§3.5 参数槽、U-16、U-26：加注“2026-12-01 修订：L2 节点支持可选预绑定 `bindings`，`slot_open` 支持 `fill_slot` 经 `SLOT_ANSWERS` 直填（见本稿 D-1、D-2）；`site`/`route`/`person` 仍严禁手填，守 U-25”。
3. **总框架稿**（`2026-11-25`）F-3、F-7/F-O-7、F-10、F-H-10：加注 `SLOT_ANSWERS` 单写者栏、`bindings` 与 F-O-7 口径、`fill_slot` 心智原子、以及（若选方案 A）F-H-10 合并兑现。
4. **M-3e 稿**（`2026-11-25`）Q7：加注“2026-12-01 局部修订：从 `write_experience` 工具 schema 剔除 8 个 `ATOM_NOT_IN_WAYS` 禁用原子，允许原子的字面分支与 `CONTRACT_SHA` 不变”。
5. **M-3g 稿**（`2026-11-28`）D-3–D-5、**M-3h 稿**（`2026-11-29`）D-4、**M-3i 稿**（`2026-11-30`）D-1：各在对应决策项页首加注“2026-12-01 拆除，被本稿 D-1/D-2/D-3 取代”（M-3g D-1/D-2、M-3h D-1/D-2/D-3 保留有效）。

---

## 十、进度

- 2026-12-01：单独代理会话起草本稿（基于 M-3j 冻结代码与 M-3g–M-3j 共 24 次实跑证据，离线验证严格模式 schema 与瘦身字符测算）。
- 2026-12-01：用户拍板选选项 1 / **方案 A**（确认节点预绑定 `bindings`、补槽 `fill_slot` + `SLOT_ANSWERS`、拆除 4 块历史补丁、从 `write_experience` 剔除 8 个禁用原子、合并 `add_todo` + `add_schedule_entry` → `add_plan_item` 并对称更名 `close_plan_item`、F-O-7 打断回 `ready`、D-5 拟推翻 6 项历史决定与 O-1–O-3）；已完成对 7 份历史决策稿的回填加注并启动 M-3k 串行实施。
- 2026-12-01：**M-3k 第 0–4 步离线实施与第 5 步 Stage 2 真实 DeepSeek 三会话探针全部完成并验收通过**（工作目录 `.demo/observe/npc-three-loop-m3k-20261201/`，M-3j 原目录 `bc63c5035c542499` 与主仓 `apps/` 均未改动）：
  - **分步冻结验证**（均含先红后绿 + 原位变异抓红与 sha256 逐字节恢复，统一算法 `find harness -name '*.py' -o -name '*.json' ...`）：第 0 步复制基线 `bc63c5035c542499` → 第 1 步 `37c842e1ef66cd34`（D-3 拆 4 补丁、D-4a 剔 8 禁用原子、D-4 合并 `add_plan_item`/`close_plan_item`、`en_atoms_m3k.json`）→ 第 2 步 `668e898d13dffd1d`（D-1 `bindings`、合成区域槽消解、`binding_stale`、F-O-7）→ 第 3 步 `9b810826ca7c71a1`（D-2 `fill_slot`、`SLOT_ANSWERS`、`pending_slot`、B-7 透明化）→ 第 4 步 **最终冻结 `fafcb48c60e6285d`**（`config.py` 新账本 `runs/spend-ledger-m3k.json`、V-17 M-3j `walled-3` `outer7`/`outer16` 合法重构回放、5 事件切片 `node_log_slice.sh` 与 `scripts/series_m3k.sh`、V-19 `scripts/diagnose_m3e.py` `R-61.dig_cell_already_air` 隔离统计与 `R-62`–`R-66`、全 8 套 `-B` 测试共 **839 项全绿**、`run.cmd_dry` 三预设 4 项全 `0`、`test_run` 串行 5 连跑全 OK、写出 `live-plan.md`、0 `__pycache__`）。
  - **工具表实测**：表思考 **17 种、53,017 字符、`sha:4aaf602af361a3a7`**（较 M-3j 65,654 字符降 **19.2%**），里思考 **3 种、2,040 字符、`sha:df9a9f55a1d0df3a`**，两表 `strict_problems == []`。
  - **Stage 2 真实 DeepSeek 三会话探针**（`.demo/observe/npc-m3k-probe-20261201/`，DeepSeek `/beta` strict + `reasoning_effort="low"`）：3 次独立会话共 17 轮请求全部 **HTTP 200**、0 格式/schema 拒收、累计花费 **`$0.038347`**（硬上限 `$0.20`），**三条门控全部 PASS**：① `probe1_outer7_b7_source_a`（5 轮，缓存命中 81.2%，`$0.013829`）先试探 `fill_slot(source_a)` 遇 `binding_unknown_param` 后 R3 自纠接纳（`b7_bypass`），同步 `add_plan_item(bindings=3 参)` 一次接纳，离线续跑 0 次 Jev 重问到达 `FrameStart`；② `probe2_outer16_b7_source`（6 轮，92.5%，`$0.014804`）准确识别旧目标与设计不符，主动 `close_plan_item` 后一次通过 6 参 `add_plan_item.bindings`；③ `probe3_open_slot_text`（6 轮，92.3%，`$0.009714`）首轮一次通过 `fill_slot(open 槽 text)`，离线续跑 0 次 Jev 重问到达 `FrameStart`。冻结指纹校验前后均为 `fafcb48c60e6285d`；已写好 `handoff-brief.md` 待独立新会话启动 Stage 3 实跑系列。
- 2026-12-02：**M-3k Stage 3 隔离节点全部 6 次完整实跑（`k1` + `k2`）与按环节报告完成验收**（工作目录 `.demo/observe/npc-three-loop-m3k-20261201/`，冻结指纹始终保持 `fafcb48c60e6285d`，M-3j 原目录 `bc63c5035c542499` 与 `apps/` 均未改动；详细分析见 `report/per-link.md` 与 `report/results.md`）：
  - **判定与切片**：6 次实跑（`pit-1`, `walled-1`, `pit-2`, `walled-2`, `pit-3`, `walled-3`，作废 0 次）全部满足 **J-0–J-16 零违例**（16 项 `holds` + `J-6` 因 `slot_open = 0` 记 `no_reading`；`J-9` 在 `walled-3` 成立）、`unhandled_errors = 0`、`errors = []`、**R-45** 147 问 0 不一致；**P-10 五事件切片 6/6 全过**（`npc_gather_end == gather_steps` 31 = 31、`same_codes_in_order = true`、`unmatched = []`、解析字段零控制码粘连）。
  - **5 项新增读数与空气格 `dig_cell` 实测（对照 M-3j 6 次基线）**：
    - **`R-62` 预绑定率**：**91 / 92（98.9%）**，唯一未绑 `pit-1 t23` 属误把基础原子当方式名并于同会话自删替换；`add_plan_item` 111 接纳 / 17 拒绝（`binding_forbidden_sem` 6、`binding_value_invalid` 5、`binding_duplicate` 4），U-25 动态句柄禁填边界 100% 守住；
    - **`R-63` Jev 槽问/帧**：由 M-3j **246 / 106 = 2.32 问/帧** 骤降至 **2 / 118 = 0.017 问/帧（降 99.3%）**，5 次运行 0 槽问，仅 `walled-3 f18` 为 `restock_two_and_build` 留空的 `region` + `site` 问 Jev 2 次并一次建成小屋；
    - **`R-64` `fill_slot` 闭环**：因预绑定消除 `none_fits`，6 次长跑自然触发 `slot_open = 0`（对照 M-3j 4/10）；其真模型 `fill_slot`（`b7_bypass` + `open` 槽）闭环由 Stage 2 探针独立实证（2/3 接纳 + 0 次 Jev 重问推进 `FrameStart`）；
    - **`R-65` `add_command` 纯度**：共 **63 条**（对照 M-3j 54 条），其中单原子绕行 **18 条（28.6%**：`build` 10、`gather` 6、`dig_cell` 1、`travel` 1）、多步/路线查询 **45 条（71.4%）**；总数偏高主要来自 `pit-1` 24 条多步手挖采石命令与 `site` 禁填驱动的 10 条单原子 `build` 绕行（`walled-3` 单原子绕行为 0）；
    - **`R-66` 工具表瘦身与缓存**：表思考 17 工具 **53,017 字符**（较 M-3j 65,654 降 **19.2%**，`sha:4aaf602af361a3a7`），454 次请求平均 `tokens_in` 36,955 / `tokens_cached` 32,804，前缀缓存命中率 **88.77%**（对照 M-3j 89.7%），被删旧工具与 `R-50`/`R-51` 全部归零；
    - **`R-61.dig_cell_already_air`**：在 `walled-3 f58` 捕获 1 次真实空气格短路（`call="m3c-1796164825082-71"`，104 ms 返回 `done`，未中断后续 3 格实挖，严格隔离计数不污染 `R-60`/`R-61` `npc_mine`）；另 `R-61` 面心救回 3 格（全 `pit-1` `dig_cell`）、`R-59`/`R-60` 坑底 `out_of_reach` 2 次（`walled-3` 9/13 层）。
  - **关键异常根因与收尾**：
    - `walled-2` 在 137.3 s 因 `outer2` r4 seq 141 `finish_reason = length`（`tokens_out = 32,768`）早停（唯一未出坑/未建屋，`R-36` 5/6 出坑与建屋）：经核实并非推理循环（`tokens_reasoning = 12`），而是模型尝试给禁填 `anchor_micro` 填一维坐标，撞上 `/beta` strict `BINDING_VALUE` 仅允许 2×3 嵌套数组的语法约束，触发 179,364 字符空格/`\t` 死循环（`walled-3 outer1` r5 seq 44 同样出现 `anchor_micro` 空白异常但勉强凑成 2×3 闭合），已列为下轮首要候选；
    - `pit-1` 在 4,705.1 s 首次用满 30 次表思考上限（883 日手挖矿道与 4 连 `dig_cell blocked` 高频重规划，占全轮花费 37.5%）；
    - **花费与资源**：6 次账本 **`$1.6898`**（R-37 按时段复算 **`$0.9399`**，全非高峰）+ 探针 `$0.038347` + 预检 `$0.006416` = 账本口径 **`$1.7345`**（占 `$15.0` 上限 11.6%）；`reset-after-series-k2` `DONE rc=0 stop=[]`，结束实测 Windows UDP **128 行**（开跑前 144 行）、Tcpip 4266 保持 **`130995`**（新增 0）、Windows / WSL 零残留进程。
- 2026-12-02：**M-3k.1 针对性修复与真实 DeepSeek `/beta` strict 复现探针验收通过**（独立目录 `.demo/observe/npc-three-loop-m3k1-20261202/`，原冻结 M-3k 目录 `fafcb48c60e6285d`、M-3j 目录 `bc63c5035c542499` 与 `apps/` 均未改动）：
  - **最小正交修复**：① `harness/formats.py` 定义唯一真相源 `FORBIDDEN_BINDING_SEMS = ("site", "route", "person")`（`accept.py` 复用同一对象），在 `BINDING_VALUE.anyOf` 补入一维 3 元整型点 `POINT`（将 strict JSON 语法闭合与语义禁填解耦，交由唯一信任边界 `Acceptor` 拦截报 `binding_forbidden_sem`），并澄清 `add_plan_item` 说明中 `area slot` 限域与 `source` 简写/拆参边界；② `harness/render.py` `_way_lines` 按 `slots` + `F.FORBIDDEN_BINDING_SEMS` 为 `site`/`route`/`person` 参数行就近追加中性标注 `, picked at run time`（零评价词）。
  - **离线验证与新指纹**：新增 3 条先红后绿测试（均经原位变异抓红与 sha256 逐字节恢复），全 8 套 `-B` 测试共 **842 项全绿**（`test_m3` 128、`test_slot_think` 160、`test_decide` 172、`test_run` 84、`test_diagnose_m3e` 164、`test_report` 101、`test_report_m3c` 14、`test_report_m3d` 19）；`run.py dry` 三预设 `unhandled/REMOVED_WORDING/EVALUATION_WORDS/plan_texts_evaluation_words` 全 `0`；表思考工具表 17 种 / **53,492 字节** / `sha:5674807522abcc10`（仍较 M-3j 降 **18.5%**）、里思考 3 种 / 2,040 字节 / `sha:df9a9f55a1d0df3a`、`strict_problems == []`、`CONTRACT_SHA` 不变（`9962e05a46b96130`）；M-3k.1 冻结指纹 **`568121e820f6a5e5`**、`__pycache__ = 0`。
  - **真实 DeepSeek 三探针复现（`probe_m3k1.py` → `probe-m3k1-results.json`，累计花费 `$0.023932`）**：
    - `probe_a_walled2_full`（回放原崩溃现场 `walled-2 outer2` r4 `seq 141`）：`HTTP 200`、`finish_reason = "tool_calls"`（原 `"length"`）、**`tokens_out = 654`**（原 `32,768`，降 98%）、**`max_tool_arg_chars = 828`**（原 `179,364`，降 99.5%）、延迟 `4.36 s`（原 `88.41 s`）；模型以同样 `tokens_reasoning = 12` 发出 `anchor_micro: [200,4088,288]` 后合法闭合 JSON，`Acceptor` 一次显式返回 `binding_forbidden_sem`（同轮 `write_journal` 正常接纳）；
    - `probe_b_walled2_schema_only`（隔离对照，保留旧心智仅换 M-3k.1 工具表）：`HTTP 200`、`finish_reason = "tool_calls"`、`tokens_out = 651`、`max_tool_arg_chars = 828`、`3.99 s`、`Acceptor` 显式拦截 `binding_forbidden_sem`，单独证实 `BINDING_VALUE` 补 `POINT` 是根治空白死循环的关键；
    - `probe_c_walled3_full`（回放 `walled-3 outer1` r5 `seq 44`）：`HTTP 200`、`finish_reason = "tool_calls"`、`tokens_out = 472`、`max_tool_arg_chars = 906`、`2.89 s`、`format_ok = true`、`Acceptor` 显式拦截 `binding_forbidden_sem`。
