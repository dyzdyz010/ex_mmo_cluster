# 全服权威天气与世界钟统一设计（决策稿 v2，Hello 56）

> 分类：全局系统功能（世界基础设施与协议契约）；Test-only 时钟偏移／倍速、离线导出与验证工具（`apps/mmo_contracts/tools_lib/`）为只测试／离线工具（`MIX_ENV=prod` 不编译、不进分发）。
>
> 状态：**S1 + S2 已实现并通过三模型对抗审查与 WSL Linux 全套验收（2026-12-03，分支 `dyzdyz010/weather-authority-hello55`；协议号因主工作树未合入经济 E4 占用 Hello 55 kind 30..33 而顺延至 Hello 56 kind 34 / 35）。**
> 关联真相源：
> - 现行协议基线（本分支升至 Hello 56，control kind 34/35；预留 30..33 给经济 E4）：[`apps/mmo_contracts/lib/mmo_contracts/session/codec.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/session/codec.ex)
> - 世界钟第一阶段实现：[`apps/mmo_contracts/lib/mmo_contracts/world_time.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/world_time.ex) 与 [`2026-11-13-world-clock-design.md`](2026-11-13-world-clock-design.md)
> - 服务端热模拟气候查询与 5 条契约：[`apps/voxel_region/lib/voxel_region/climate.ex`](../../../apps/voxel_region/lib/voxel_region/climate.ex) 与 [`parameter_evolution.ex`](../../../apps/voxel_region/lib/voxel_region/parameter_evolution.ex)
> - 现行客户端 P0/P1 天气与四季材质实现：[`Voxim/Docs/Weather.md`](../../../../Voxim/Docs/Weather.md)、[`Voxim/Docs/Materials/TreeSeasons.md`](../../../../Voxim/Docs/Materials/TreeSeasons.md)、`Voxim/Source/Voxim/Weather/{VoxelWeather,VoximEnvironmentSubsystem}.{h,cpp}`
> - Sekai 最新气候规格与站点导出：[`sekai/docs/superpowers/specs/2026-11-30-atlas-diagnostic-climate-design.md`](../../../../sekai/docs/superpowers/specs/2026-11-30-atlas-diagnostic-climate-design.md)、[`sekai/src/world/natural/site_climatology.rs`](../../../../sekai/src/world/natural/site_climatology.rs)
> - 系统正交纲领与测试规则：[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)、[`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 1. 背景、三层边界与一期目标

### 1.1 三层职责边界（与 Sekai / Opus 5.5 达成一致）

遵循统计降尺度经典分工（Wilks & Wilby 1999）：

- **Sekai（离线行星气候真值 · 月尺度）**：输出物理闭合的月均背景场与预报因子。推荐以 Atlas **`DiagnosticSeasonalV1`（~122 km 来源 Voronoi 格直算，23/23 质量门）** 作为主来源，替代旧 Formation Draft C2（384 km）。`wet_day_statistics`、`diurnal_temperature_range`、`wind_variability`、`cloud_cover`、`convective_precipitation_share`、`tropical_cyclones` 均不在 Sekai 近期范围内（且 Sekai 明确否决导出内部 `p_conv` 冒充对流占比），长期归服务端天气模型补齐。
- **`ex_mmo_cluster`（唯一服务端权威 · 月以下动态）**：持有世界钟、气候配置、天气生成器、语义求值器（含四季视觉外观派生）、GM／事件覆写层与面向 NPC／未来物理的统一查询面。
- **Voxim（UE 5.8 纯呈现）**：彻底移除本地气候表、段表生成器与天气求值器，由 `UVoximEnvironmentSubsystem` 消费服务端 `WorldClock` 与 `WeatherFrame`，仅执行区间插值与表现曲线映射，驱动 UDS / UDW、`AWindDirectionalSource`、`MPC_VoxelWorld`（四季树叶材质）与既有风场／音频链路。

### 1.2 一期目标与明确非目标

**一期目标（先权威化 + 切耦合，两步切换新气候）：**

1. **全服唯一权威（含 2026-11-29 `CalendarClockMultiplier` 与 `TreeSeasons` 对齐）**：将 P1 7 型半马尔可夫生成器、三时钟日历（`day_rate`、`weather_rate`、`calendar_rate`）、语义求值器及 `EvaluateSeasonAppearance`（四季权重／霜冻／干旱／季节相位）全部迁至服务端，客户端零气候算法。
2. **协议升至 Hello 56（kind 34 / 35）且零模型耦合**：`Session.WorldClock`（kind 34）与 `Session.WeatherFrame`（kind 35）预留 kind 30..33 避免与经济 E4 冲突，彻底去除 7 型 `regime`／`segment_index` 与冗余全局 `revision`，保证二期重构多气候带模型无需破坏线协议。
3. **自维护活性与单源标定**：使用 `:rest_for_one` `VoxelRegion.WeatherSupervisor`（包裹 OTP `:pg` 与 `VoxelRegion.Weather`）+ `:pg.monitor` 主动推送取代订阅方同步阻塞拉取与定时重连；使用 `mix voxim.weather.export`（位于 `tools_lib/`，不入 prod）直接复用权威 `MmoContracts.Weather` 做单轮 200 年模拟标定并记录 `generator_fingerprint`，彻底消灭第三份生成器实现。
4. **两步切换 Sekai `DiagnosticSeasonalV1`**：先用冻结 `48b3028f` 夹具验证 Elixir 移植与 `GoldenP0`／`GoldenMonths` 及新增 `calendar=1` 金样逐字节一致；移植闭环后立刻用新 Atlas `DiagnosticSeasonalV1` 现有 V2 导出重导青岚并复验，不阻塞等待 Sekai V3。
5. **同源 NPC 与运维控制**：`NpcServer.Runtime` 消费同源 `sample_at` 天气与带偏移 `world_time`；提供服务端 GM 覆写层（`scope: :world`）与 Test-only 偏移／倍速开关，淘汰客户端 `DA_WeatherClimate_TestOnly`。

**明确非目标（后置至二期／三期）：**

- **二期（多气候带 NHMM + P2 空间天气 + Sekai V3）**：待需覆盖多气候带或大地图（>100 km）时，向 Sekai 提 V3 需求单（蒸散、ASR/OLR、PET、沿海 SST+洋流、静态反照率、植被/柯本/季风反转摘要、递减率元数据及切平面 Voronoi 子图），将生成器升级为 NHMM 气候无关物理原型（锋面软饱和 + 纬度门控 + 经验对流 + 干湿沙尘），空间天气采用“宏观帧 + 服务端权威天气对象（锋线／对流单体）+ 双端同源纯函数 `modulate(宏观, 对象[], 位置, 高程)`”。
- **三期（P3 `VoxelRegion.Climate` 耦合）**：待有玩法调用方并实测 `ParameterEvolution.ambient_reference/5` 的 $O(N)$ 重标开销后立项；届时由同一 `VoxelRegion.Weather` 以“阶梯式环境纪元（滞回触发 + 纪元累计降水）”向 `VoxelRegion.World` 提交，满足 `Climate` 5 条契约。
- **不持久化自然天气或运维 GM 覆写**：自然演化由墙钟 + 种子无损恢复；Weather 进程崩溃重启丢失临时 GM 覆写并记录日志（未来玩法级魔法天气再接入持久化账本）。

---

## 2. 核心架构决策（D1–D5 全量落定）

### 2.1 决策汇总

| 编号 | 决策 | 依据与取舍 |
|---|---|---|
| **D1** | 一期原样迁移 P1 7 型模型（含 `CalendarClockMultiplier` 与 `EvaluateSeasonAppearance`），二期再重构多气候带 NHMM | 迁移与换模型正交（`AGENTS.md §2.2 #5`）；保留 `GoldenP0`/`GoldenMonths` 作为逐字节 oracle；先旧夹具验移植、后切新 Atlas V2 导出不混淆 |
| **D2** | `WeatherFrame` 线协议彻底删除 `regime` 与 `segment_index`，只传物理与四季呈现语义通道 | 客户端 UDS/UDW 不消费天气型；调试看段号与天气型走服务端 `VoxelRegion.Weather.status/1` 与结构化日志（`AGENTS.md §3.1`） |
| **D3** | 订阅采用 OTP `:pg` 进程组 + `Weather` 启动／重启主动广播；帧序依赖有序 QUIC `:control` 流“最后到达即生效”，删去全局单调 `revision` | QUIC 单流保证 FIFO（RFC 9000 §2.2），切 Scene 另有 `identity` 隔离；避免 NTP 回拨／重启丢 `prev` 导致的假单调与第二套正确性协议（`AGENTS.md §2.2 #9`）；`:pg` 由 owner 自维护活性（`AGENTS.md §2.1 #2`） |
| **D4** | 离线降水标定迁入 `mix voxim.weather.export`，直接复用 `MmoContracts.Weather`（一期沿用 200 年模拟同口径，二期可换半马尔可夫解析式） | 删除客户端 C++ 生成器后 UE `Simulate` 不复存在；用 `mix` 复用唯一权威模块严格遵守 DRY/SSOT，并写入 `generator_fingerprint` |
| **D5** | P2 空间天气采用“宏观帧 + 权威天气对象 + 双端纯函数 `modulate()`”；一期不预写 P2 代码、不预留空字节，仅固定三处低成本边界 | ① 帧语义标注为参考海拔 `z_ref` 的宏观背景值；② 服务端拆出 `sample_climatology(climate, x_m, z_m, doy)` 与 `sample_at(server, pos, t_us)`（一期忽略坐标）；③ GM 覆写建模为覆写层（`scope: :world`） |

### 2.2 模块与数据流拓扑

```mermaid
flowchart TB
  subgraph Offline["离线气候构建（唯一权威算法）"]
    Sekai["sekai site-climatology.json (V1/V2)"] --> MixTask["mix voxim.weather.export<br/>复用 MmoContracts.Weather（200 年标定）"]
    MixTask --> Json["weather_climate.json<br/>（含 export_blake3 + generator_fingerprint）"]
  end

  subgraph Contracts["apps/mmo_contracts（无状态纯契约）"]
    WT["MmoContracts.WorldTime<br/>昼夜钟（floor）· 天气钟 · 日历钟"]
    MW["MmoContracts.Weather / Weather.Config<br/>一次校验 · SplitMix64 · 段表 · Rymes–Myers<br/>气候映射 · 语义与四季求值 · 区间插值"]
    SC["MmoContracts.Session.Codec / Wire<br/>Hello 56 · :i64 · WorldClock (34) · WeatherFrame (35)"]
  end

  subgraph Master["主节点（VoxelRegion.Application）"]
    ETS[":voxim_weather_state ETS<br/>read_concurrency，应用进程持有"]
    PG1[":pg scope（:voxim_weather_pg）<br/>与 Weather 同属 :rest_for_one 子树"]
    Json --> VW["VoxelRegion.Weather（独立 GenServer）<br/>:pg.monitor 自动对现存与新入成员推首帧"]
    WT --> VW
    MW --> VW
    VW -->|原子写入最新帧| ETS
    ETS -->|无锁直读 sample_at| NPC["NpcServer.Runtime"]
    VW -->|向 :pg 组成员有序推送| PG1
  end

  subgraph Peer["local / M4a peer 节点（均启同名 :pg scope）"]
    PG2[":pg scope（:voxim_weather_pg）"]
    Scene["SceneServer.Movement.Scene<br/>非阻塞 join :pg + 监视 pg_scope 重启重入"]
    Player["SceneServer.Movement.Player"]
    PG1 <-->|OTP 分布式同步| PG2
    PG2 --> Scene
    Scene --> Player
  end

  subgraph Client["Voxim UE 5.8（零气候算法 · 纯呈现）"]
    M1["VoxelM1Client（有序 :control 流，最后到达生效）"]
    Env["UVoximEnvironmentSubsystem<br/>区间插值（风向 360° / 季相 4.0 最短弧）+ 表现曲线"]
    Asset["DA_WeatherClimate（仅 Wind / Precip 表现曲线）"] --> Env
    M1 --> Env
    Env --> UDW["BP_WeatherDriver → UDS / UDW · WindSource · MPC_VoxelWorld"]
  end

  Player -->|QUIC 有序 :control 流| M1
```

---

## 3. 协议与数据契约（Hello 56）

### 3.1 基线与基础类型

- 基线：升级为 **Hello 56**（精确版本匹配，无向后兼容协商）；control kind 30..33 预留给未合入的经济 E4，本特性使用 **kind 34 / 35**（稀疏映射，合入无编号冲突）。
- 新增线类型：`MmoContracts.Session.Wire` 与 Voxim `MmoWire` 新增有符号 64 位大端整数 `:i64`（`<<value::signed-big-64>>` / `int64`）。

### 3.2 Kind 34：`Session.WorldClock`

经核查 `Voxim/Source/Voxim/Weather/`，客户端不再计算天气段表或日历年历，仅需用 `WorldClock` 推导 UDS `Time of Day`（无其他日期消费者），因此线协议精简为 5 字段（共 61 B 含信封头）：

| 字段 | 类型 | 语义与信任边界校验（解码入口一次性校验） |
|---|---|---|
| `identity` | `:identity` | 会话身份（`session_epoch`, `scene_id`, `scene_epoch`） |
| `epoch_us` | `:i64` | 世界纪元 Unix 微秒（默认 `1_792_972_800_000_000`，即 `2026-10-26T00:00:00Z`） |
| `game0_us` | `:i64` | 纪元时刻的日内初始偏移微秒，`0 <= game0_us < 86_400_000_000`（默认 6h = `21_600_000_000`） |
| `day_rate` | `:u32` | 昼夜钟倍率，严格 `> 0`（默认 `24`，60 真实分钟一天） |
| `offset_us` | `:i64` | 生效时钟偏移微秒（生产恒为 `0`；Test-only 由 `VOXIM_TEST_WORLD_CLOCK_OFFSET_S` 注入） |

客户端昼夜换算统一采用**向下取整除模**（与 `MmoContracts.WorldTime` 逐微秒等价，根治纪元前负数 `%` 缺陷）：

```
effective_us = server_time_us + offset_us
game_us      = game0_us + (effective_us - epoch_us) * day_rate
day_mod_us   = ((game_us % 86_400_000_000) + 86_400_000_000) % 86_400_000_000
time_of_day  = (day_mod_us / 3_600_000_000.0) * 100.0    // [0.0, 2400.0)
```

### 3.3 Kind 35：`Session.WeatherFrame`

语义声明：本帧承载**参考海拔 `z_ref` 的宏观背景天气与四季呈现语义（未做 P2 局地空间调制）**。

| 字段 | 类型 | 信任边界校验 |
|---|---|---|
| `identity` | `:identity` | 会话身份 |
| `source` | `:u8` | `0 = natural`（自然气候演化），`1 = override`（GM／事件覆写）；其余拒绝 |
| `t0_us` | `:i64` | 区间起点权威服务器时间微秒（统一取自 `MmoContracts.ServerTime.server_us/0`，与 `SessionStart.server_time_us` / 客户端 `ServerTimeUs` 同一条时间线，不叠加 `offset_us`） |
| `t1_us` | `:i64` | 区间终点权威服务器时间微秒，必须满足 `0 < t1_us - t0_us <= 86_400_000_000`（≤ 24 h） |
| `from` | `:weather_sample` | `t0_us` 时刻权威语义状态 |
| `to` | `:weather_sample` | `t1_us` 时刻权威语义状态 |

其中内嵌结构 `:weather_sample`（`Session.WeatherSample`，137 字节；整帧 324 字节，正式 15 s 步长下平均带宽 **~22 B/s/玩家**）：

| 字段 | 类型 | 信任边界校验（解码入口一次校验） | 客户端呈现映射 |
|---|---|---|---|
| `month` | `:u8` | `1..12` | 日志／HUD 通用日历月 |
| `air_temperature_c` | `:f64` | 有限数，`-100.0 <= t <= 100.0` | 气温语义（°C） |
| `precipitation_mm_per_h` | `:f64` | 有限数，`0.0 <= p <= 10_000.0` | 查 `PrecipitationLevelByMmPerHour` → 按 `snow_share` 拆 UDW Rain/Snow |
| `snow_share` | `:f64` | 有限数，`0.0 <= s <= 1.0` | 降水相态份额 |
| `wind_direction_deg` | `:f64` | 有限数，`0.0 <= d < 360.0` | 最短弧插值（mod 360）→ UDW `Change Wind Direction` & `AWindDirectionalSource` |
| `wind_speed_mps` | `:f64` | 有限数，`0.0 <= w <= 500.0` | 查 `WindIntensityByMps` → UDW Wind Intensity；直供 `FVoxelWindField` / Cloth |
| `wind_gust_intensity` | `:f64` | 有限数，`0.0 <= g <= 1.0` | UDW `Wind Gust Intensity` & `AWindDirectionalSource` |
| `cloud_coverage` | `:f64` | 有限数，`0.0 <= v <= 1.0` | `× 10` → UDW Cloud Coverage |
| `fog` | `:f64` | 有限数，`0.0 <= v <= 1.0` | `× 10` → UDW Fog（语义强度） |
| `dust` | `:f64` | 有限数，`0.0 <= v <= 1.0` | `× 10` → UDW Dust（语义强度） |
| `thunder_lightning` | `:f64` | 有限数，`0.0 <= v <= 1.0` | `× 10` → UDW Thunder/Lightning |
| `season_phase` | `:f64` | 有限数，`0.0 <= p < 4.0` | **最短弧插值（mod 4）** → `MPC_VoxelWorld.SeasonPhase` |
| `season_spring` | `:f64` | 有限数，`0.0 <= w <= 1.0` | `MPC_VoxelWorld.SeasonWeights.R` |
| `season_summer` | `:f64` | 有限数，`0.0 <= w <= 1.0` | `MPC_VoxelWorld.SeasonWeights.G` |
| `season_autumn` | `:f64` | 有限数，`0.0 <= w <= 1.0` | `MPC_VoxelWorld.SeasonWeights.B` |
| `season_winter` | `:f64` | 有限数，`0.0 <= w <= 1.0`，且 `abs(sp+su+au+wi - 1.0) <= 1.0e-6` | `MPC_VoxelWorld.SeasonWeights.A` |
| `season_frost` | `:f64` | 有限数，`0.0 <= v <= 1.0` | `MPC_VoxelWorld.SeasonFrost` |
| `season_aridity` | `:f64` | 有限数，`0.0 <= v <= 1.0` | `MPC_VoxelWorld.SeasonAridity` |

> **关键不变量**：`season_phase` 与 `wind_direction_deg` 同为循环量，客户端插值**必须**走最短弧（`season_phase` 模 4：`delta = rem_euclid(to - from + 2.0, 4.0) - 2.0`，防 `3.99 → 0.01` 倒扫）；`season_spring..winter` 线性插值后自动保持和为 1。

---

## 4. 必须守住的 5 个边界陷阱与明确裁定（Opus 5.5 审定）

1. **陷阱 A（`calendar_rate = 1` 公历查月契约）**：
   - 现行 `VoxelWeather.cpp:27,150-163` 的段表查月走 `CalendarMonthOfMinute`：`calendar_rate == 0` 走 365 日平年 `MonthOfMinute`；`calendar_rate == 1` 按真实 UTC 公历取月（`epoch_sec = floor_div(epoch_us, 1_000_000)`，`delta_sec = trunc_div(minute * 60, weather_rate)`，`DateTime.from_unix!(epoch_sec + delta_sec).month - 1`）；`calendar_rate > 1` 走 `MonthOfMinute(epoch_day_of_year, trunc_div(minute * calendar_rate, weather_rate))`。
   - **要求**：Elixir 逐字节复现三种模式，除复用 `GoldenP0`/`GoldenMonths`（`calendar_rate = 0`）外，**必须新增 `calendar_rate = 1`（含跨 2028 闰年 2/28→2/29→3/1）冻结金样**。
2. **陷阱 B（闰年 `CalendarMonthOfMinute` 与 `CalendarDayOfYear` 的 ~1 日差异）**：
   - `calendar_rate == 1` 时，月表按真公历月份，逐日曲线 `CalendarDayOfYear` 按 `day_in_year * 365.0 / year_days` 映射至 `[0, 365)`，闰年月界可与 `MonthStart` 错开约 1 天。
   - **裁定**：一期忠实复现现行 C++ 行为并用单测钉死，保证跨端零偏差。
3. **陷阱 C（`weather_rate = 12`、`calendar_rate = 1` 下的标定时间基准）**：
   - 200 年模拟标定始终在**天气年历基准（`calendar_rate = 0`）**下以 10 天气分钟步长执行，对每个月按段起点月归属求平均每天气小时降水率，使标定后每天气日均量严格等于 Sekai `P_m`（mm/日，即每天气小时 `P_m / 24`）。由于当月平均降水率仅取决于 `Tables[m]` 与 `scale_m`，无论生产运行 `calendar_rate = 1` 还是 `0`，语义降水率均值均与 `P_m` 严格一致。
4. **陷阱 D（`season_phase` 循环最短弧插值）**：
   - 已在 §3.3 明确为客户端强制契约，并列入双端算法单测。
5. **陷阱 E（`SeasonPhase` 与 `SeasonWeights` 统一同源）**：
   - 现行客户端 `RealWorldSeasonPhase` 直接读墙钟，忽略 `offset_us` 与 `calendar_rate`。
   - **裁定**：迁至服务端后统一输入 `effective_us = t_us + offset_us` 与同一 `calendar_rate`：`calendar_rate == 1` 时按 `RealWorldSeasonPhase(effective_us, anchor_lat_deg)`（保持与现行 `TreeSeasons` 生产值逐位一致）；`calendar_rate != 1` 时由 `CalendarDayOfYear` 经春峰日（平年 4/15 = 第 104 日）与南半球 +182.5 日偏移换算至 `[0, 4)`，彻底消除测试加速／偏移下 `SeasonPhase` 与 `SeasonWeights` 脱节。

---

## 5. 服务端气候配置、离线标定与运行时设计

### 5.1 `weather_climate.json`（`schema_version: 1`）

由 `mix voxim.weather.export <site-climatology.json> --out <weather_climate.json>` 生成，经 `VOXIM_WEATHER_CLIMATE_PATH` 注入服务端，启动时在信任边界做一次完整结构校验（不合法直接启动失败，无静默兜底）：

- `schema_version`: `1`
- `generator_fingerprint`: 当前 `MmoContracts.Weather` 契约与映射算法指纹（如 `"p1-semi-markov-7-v1"`，版本不匹配显式拒绝加载）
- `source`: `export_blake3`、`terrain_source`、`world_seed`（字符串防精度丢失）、`surface_fingerprint`、`global_circulation_fingerprint`、`build_result_hash`、`climate_profile`、`quality_profile`、`sekai_package_version`
- `region`: `anchor_cell`、`anchor_lat_deg`、`anchor_lon_deg`、`heading_deg`、`scale`、`reference_elevation_m`（取自 `region.elevation_m.mean`）
- `clock`: `epoch_us`、`game0_us`、`day_rate`（默认 `24`）、`weather_rate`（默认 `12`）、`calendar_rate`（默认 `1`）、`seed`（`20261027`）
- `params`: 风向蜿蜒、段内慢变化、雨雪阈值/半宽、最暖/晨/午窗参数及 7 型表现包络（`cloud_coverage/fog/dust/thunder_lightning` 规范为 `0..1`，`precipitation` 保持包络等级）
- `climate`: `epoch_day_of_year`（`90`）、`precipitation_mm_per_level_hour`（`k`，支持自动试导钉定或指定固定 `k`）、`calibration_years`（`200`）、`months[12]`（保留 `air_temperature_c`、`precipitation_mm_day`、`relative_humidity` 等原值供 `EvaluateSeasonAppearance` 与诊断）、`tables[12]`（12 张整数月表 + 标定后 `precipitation_scale`）、`daily_temperature_c[365]`、`daily_diurnal_range_c[365]`、`daily_wind_speed_mps[365]`、`daily_wind_direction_deg[365]`

> **Sekai V1/V2 导入校验（含 `DiagnosticSeasonalV1` 护栏）**：接受 `schema_version` 1 或 2；按 `capabilities` 判断可用性，不硬编码 `methods.eady_growth_rate` 字符串；校验所有月 Eady 有限且年均 `> 0`；检测风切变模是否触及 `120 m/s` 海岸尖峰上限并显式报告告警。

### 5.2 运行时 Owner、`:pg` 活性与空间前向接口

- **进程与组合根**：
  - `VoxelRegion.Application` 启动时创建由应用进程持有的长寿命只读缓存表 `:voxim_weather_state`（ETS，`read_concurrency: true`），并在 **master 与 `:replica` peer 节点均以 `:rest_for_one` 的 `VoxelRegion.WeatherSupervisor`** 监管 `:pg` scope（默认 `:voxim_weather_pg`）及主节点可选的 `VoxelRegion.Weather`。`:pg` 重启时自动联动重启 `Weather` 而不影响 `VoxelRegion.World`。
  - `VoxelRegion.Weather` 仅在主节点由组合根显式配置启动（`:voxel_region, :weather`），与 `VoxelRegion.World` 平级，绝不阻塞体素热路径。
  - `config/runtime.exs` 无条件解析 Test-only 时钟偏移／倍速并写入唯一配置真相源 `:mmo_contracts, :world_clock`（`WorldTime.configured/0`）；`WorldServer.Topology` 将 `:mmo_contracts` 配置透传至 `:peer` 节点，确保世界钟与是否启用天气正交解耦。
- **活性与同步不变量**：
  - `VoxelRegion.Weather` 在 `init/1` 经 `:pg.monitor(pg_scope, group)` 一次性拿到既有成员并持续订阅成员加入事件，对现存成员与每个新加入成员在同一条有序消息流上直接推送 `{:weather_update, clock, frame}`，同时原子写入 ETS 表 `:voxim_weather_state`（退出时清空 `{:current}`）。
  - `SceneServer.Movement.Scene` 在 `init/1` 先紧邻采样移动时钟锚点（`monotonic` + `ServerTime.server_us/0`），再非阻塞加入本地 `:pg` 组并 `Process.monitor(pg_scope)`；若 `:pg` scope 重启则延迟自愈重入。无阻塞跨节点 RPC，彻底消除移动时钟锚点污染与双通道竞态。
  - `Scene` 持有当前 `{clock, frame}`；玩家登录（`SessionStart` → `CanonicalBootstrap` → `TimelineFence` → `BodyState` 之后）与跨 Scene 移交激活时，经有序 `:control` 流下发 `WorldClock`（即使未启用天气也必发）与 `WeatherFrame`；收到广播时转发在线人类玩家（`kind == 0`，`WorldClock` 仅在变更时重发）。
- **自适应关键帧步长与定时器防分裂**：
  - `step_s = clamp(round(180 / weather_rate), 1, 15)`，`horizon_s = 2 * step_s`（正式 `×12` 为 `15s / 30s`；Test-only `×240` 为 `1s / 2s`）。
  - `t0_us = ServerTime.server_us()`、`t1_us = t0_us + horizon_s * 1_000_000`；求值输入 `effective_us = t_us + offset_us`。
  - 每次 `Process.send_after` 携带唯一 `make_ref()` 令牌 `{:weather_tick, token}`，过期 tick 静默丢弃，杜绝 GM 覆写或时间跳转导致定时器链分裂。
- **空间前向抽象（D5）**：
  - `MmoContracts.Weather.sample_climatology(climate, x_m, z_m, day_of_year)`（一期忽略 `x_m, z_m` 返回单站点气候）
  - `VoxelRegion.Weather.sample_at(table_or_server, position, t_us)`（一期忽略 `position`，生产直读 `:voxim_weather_state` ETS，无锁、零 GenServer 阻塞，供 `NpcServer.Runtime` 与未来 P2/P3 统一调用）
- **GM 覆写层（不冻结未覆写字段）与 Test-only 开关**：
  - `set_override(server, overrides, scope: :world, transition_s: 10)` 与 `clear_override(server, scope: :world, transition_s: 10)` 在入口按白名单校验字段名、类型与合法域；局部覆写仅覆写指定字段，其余字段（如气温、月份、季相、风速）在每拍继续沿自然轨道演化；`clear_override` 过渡终点求值绝不把未来裁剪后的段表写回 `state.track`。
  - `config/runtime.exs` 解析 `VOXIM_TEST_WORLD_CLOCK_OFFSET_S`、`VOXIM_TEST_DAY_CLOCK_MULTIPLIER`、`VOXIM_TEST_WEATHER_CLOCK_MULTIPLIER`、`VOXIM_TEST_CALENDAR_CLOCK_MULTIPLIER`（含 `:i64`/`:u32` 边界校验，非默认即打 warning 日志，生产禁设）。
- **可观测面（`AGENTS.md §3.2`）**：
  - `VoxelRegion.Weather.status/1` 返回 `source`、`clock`、`current_segment`（含内部 `index`、`regime`、`variant`）、`current_sample`、`frame`、`subscriber_count`、`climate_blake3`、`generator_fingerprint`、`override`。
  - 结构化日志覆盖：启动气候身份与指纹、段切换（记 `index`、`regime`、`month`）、GM 覆写设置/清除、Weather 重启广播、Test-only 开关告警。
  - `NpcServer.Runtime` 观察增加 `weather`（经 ETS 无锁 `sample_at` 读取，含 `month`、`air_temperature_c`、`precipitation_mm_per_h`、`snow_share`、`wind_speed_mps`、`wind_direction_deg`、`cloud_coverage`、`fog`、`thunder_lightning`、`relative_humidity`），并与 `WorldClock` 共享 `WorldTime.configured()` 与 `ServerTime.server_us/0`。

---

## 6. 分阶段实施切片与最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

| 切片 | 仓库与范围 | 完成判据 |
|---|---|---|
| **S1：纯算法、金样对拍与 `mix` 标定工具** | `ex_mmo_cluster` (`mmo_contracts` + `mix voxim.weather.export`) | `MmoContracts.WorldTime` 补齐天气/日历/向下取整昼夜；`MmoContracts.Weather` 通过 `GoldenP0`、`GoldenMonths`、`calendar=1`（含闰年）金样、四季外观、Rymes–Myers 与短弧插值单测；`mix voxim.weather.export` 复现旧冻结导出标定并能导入新 Atlas `DiagnosticSeasonalV1` V2 导出 |
| **S2：Hello 56 协议、`:pg` Owner 与 Scene/NPC 接线** | `ex_mmo_cluster` (`mmo_contracts`, `voxel_region`, `scene_server`, `world_server`, `npc_server`, `config`) | Hello 54 → 56（`:i64`、kind 34/35，产出 324 B 逐字段字节验证）；`:rest_for_one` + `:pg.monitor` + ETS + `VoxelRegion.Weather` + Scene 订阅/自愈/移交 + Player 下发 + GM 覆写 + NPC 无锁观察全绿 |
| **S3：客户端协议消费与去算法瘦身** | `Voxim` (`Net`, `Movement`, `Weather`, `VoximEnvironmentSubsystem`, `BP_WeatherDriver`, `DA_WeatherClimate`) | 升 Hello 56 并对拍 golden 字节；移除客户端生成器与 `DA_WeatherClimate_TestOnly`；`UVoximEnvironmentSubsystem` 纯消费插值（含风向 360° & 季相 4.0 最短弧）驱动 UDS/UDW/Cloth/`MPC_VoxelWorld` |
| **S4：真实双端与新 Atlas 青岚验收** | 双仓联调（WSL 原生服 + UE 5.8 双客户端） | 先旧夹具验证、后切新 Atlas `DiagnosticSeasonalV1` 导出；覆盖双端一致、重连、GM 覆写、NPC 同源、`TreeSeasons` 四季材质、A3 control mask 与 A6 零 Test-only 依赖 |

### 测试矩阵（按 `Testing.md §2` 三层）

- **2.1 算法与协议（无 DB / 网络 / 渲染）**：
  - `world_time_test.exs`：手算昼夜（含纪元前负时刻 floor）、天气分钟、平年与公历 `calendar_rate = 0/1/>1`（含 2028 闰年 2/28→2/29→3/1）；反例：非法环境变量 raise。
  - `weather_test.exs`：SplitMix64 Rosetta 公开向量、冻结 `GoldenP0`（20 段）、冻结 `GoldenMonths`（40 段）逐字段相等、新增 `calendar_rate = 1` 跨闰年冻结金样、Rymes–Myers 保均值与阶梯反例、风向 360° 与 `season_phase` 4.0 最短弧插值、四季权重和为 1 与南半球反转、气候一次校验反例（权重和为 0、Eady 非法、错指纹、`min > max`）。
  - `session_codec_test.exs`：Hello 56、`:i64`、kind 34 `WorldClock`、kind 35 `WeatherFrame` 往返编解码与跨语言 golden 字节导出（保留 kind 30..33 避让经济 E4）；反例：`day_rate=0`、`game0_us<0/>=86400s`、`source=2`、`t1<=t0`、`month=0/13`、`wind_dir=360`、`season_phase=4.0`、四季权重和偏离 1、`NaN/Inf`、截断/多余字节全部拒绝。
- **2.2 真实模块集成**：
  - `weather_server_test.exs`：独立 `:pg` scope，覆盖合法启动、非法 JSON 启动即失败、自适应步长推帧、GM 覆写平滑过渡与清除、进程被 kill 重启后主动广播恢复（并清覆写打日志）、`sample_at` 与 `status/1`。
  - `weather_sync_test.exs`：真实 `Weather` + `Scene` + `Player` + 捕获 sink，覆盖登录下发 `WorldClock` + `WeatherFrame`、实时广播推送、Weather 重启自动恢复同步、新启 Scene 主动拉取不丢首态、双 Scene 移交同源同步。
  - `npc_runtime_weather_test.exs`：真实 `Weather` + `NpcServer.Runtime`，验证观察里的 `weather` 与带偏移 `world_time` 同源，GM 覆写即时可见。
- **2.3 短小真实客户端场景（S4，≤ 10 分钟）**：双端一致 + 中途重连 + GM 覆写 + NPC 对齐 + `TreeSeasons` MPC 读回 + A3/A6。

---

## 7. 进度日志

- **2026-11-26**：首版权威天气与世界钟设计稿（Hello 45→46）。
- **2026-12-02**：结合 Sekai `DiagnosticSeasonalV1` 现状与 Voxim `CalendarClockMultiplier`/`TreeSeasons`/`UVoximEnvironmentSubsystem`，经与 `sekai` 代理、Claude Opus 5.5 (high) 多轮收敛后修订为最终可执行稿（v2），落定 D1–D5 与 5 个边界陷阱，在独立分支 `dyzdyz010/weather-authority-hello55` 完成 S1 + S2 初版（`9bbade2a`）。
- **2026-12-03（S1 + S2 对抗审查修复与收口）**：经 Antigravity + Claude Opus 5.5 (`high`) + GPT-6.2 Astra (`xhigh`) 两轮三模型对抗审查后，完成全部 P0/P1/P2 修复与收口：① 协议顺延至 **Hello 56（kind 34/35）** 避让主工作树未合入经济 E4（Hello 55 kind 30..33）；② 时间基准全线收敛至 `MmoContracts.ServerTime` 与 `WorldTime.configured()`（含 `runtime.exs` 与 `Topology` peer 透传）；③ `Weather.Config` 拆出单次信任边界校验，离线标定/导出/Blake3 移入 `apps/mmo_contracts/tools_lib/` 并经 `MIX_ENV=prod` 证实不入生产；④ `VoxelRegion.WeatherSupervisor`（`:rest_for_one`）+ `:pg.monitor` + `:voxim_weather_state` ETS 无锁读 + `timer_token` 防分裂 + 不冻结未覆写字段的局部 GM 覆写 + `Scene` 非阻塞 `:pg` 订阅与锚点修复；⑤ 在 WSL Linux 原生 OTP 29.1.2 / Elixir 1.20.5 下通过 `--warnings-as-errors` 编译、全套单测/集成/QUIC Hello 56 握手与青岚 200 年单轮 `--auto-k` 导出冒烟。
- **2026-12-03（S3 + S4 联调与验收完成）**：
  - **S3（Voxim 客户端 `dyzdyz010/weather-authority-hello56`）**：完成 Hello 56（kind 34/35 + 大端 `int64`）编解码与 golden 字节对拍；删除客户端生成器与 `DA_WeatherClimate_TestOnly`；`UVoximEnvironmentSubsystem` 转为纯服务端消费者；无头重建 `BP_WeatherDriver`（`warnings_as_errors=True`）并实测修复了 `Step` 图双平级 `Branch` 被图 DSL 静默拒收导致空图的缺陷（改为 `Sun` 内自检 `has_clock`、单链 `Step` + 节点数硬断言）；UE 5.8 Automation `32/32 Success`、A6 `L_Qinglan` 零 Test-only 依赖通过。
  - **S4（WSL 原生 Hello 56 `voxim_server` release + 双真实 UE 5.8 `-game` 客户端 `L_Qinglan`）**：导出青岚冻结气候 `48b3028f`（`--years 200 --auto-k`，`k=0.6144703039014773`）并在 WSL 原生构建 `MIX_ENV=prod` release（端口 `25680/25683`）；双端 `s4_alpha`/`s4_beta` + 暴风雨中途断线重连 `b2` + 在线巡逻 NPC `s4_weather_npc` 实跑全绿（`Saved/Weather/s4-hello56/run-20261203_042024/s4-verdict.json`）：A3 11 项控制掩码全过、Hello 56 线日志 `world_clock`+`weather_frame` 正常（0 `property_catalog_mismatch`）、4 组双端稳态/重连一致（≤150 ms 配对：`natural` `cloud≤0.0006, wind_deg≤0.0016°, season_phase=0.0`；`storm settled`/`reconnect` `cloud=0.0, rain=0.0, wind=0.0`；`cleared settled` `cloud≤0.00013`）、`AWindDirectionalSource`（`18.0 m/s @ 135°`）与 `MPC_VoxelWorld`（`UseGlobalSeason=1.0, sum(weights)=1.0`）同步、NPC 同源 ETS/世界钟对齐，且 7 张分阶段实景截图（`Captures/Weather/2026-12-03/s4-hello56/`）已逐张人工目视确认晴→暴风雨→重连暴风雨→回晴连续日影变化。
  - **后续项**：待新 Sekai Atlas `DiagnosticSeasonalV1` 青岚站点 JSON 导出产出后，运行 `mix voxim.weather.export --input <atlas_v2.json> --years 200 --auto-k` 替换当前冻结夹具 `48b3028f` 即可无缝切换；两仓分支合入主干前需与主工作树未提交的经济 E4（Hello 55 kind 30..33）完成变基合并。
