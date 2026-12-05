# 空间与时间双维度气候驱动天气平滑切换设计（决策稿 v1）

> 分类：全局系统功能（气候与天气基础设施）；Sekai 多格导出、离线标定与联调验收工具为只测试／离线工具（`MIX_ENV=prod` 不编译、不进分发）。
>
> 状态：**设计对齐中（待用户确认后分片实施 S1–S4）。**
>
> 基线工作树与分支（严格不改主工作树 `D:/hemifuture/{ex_mmo_cluster,Voxim}`）：
> - 服务端：`C:/Users/DYZ/orca/workspaces/ex_mmo_cluster/weather-authority-hello55`（分支 `dyzdyz010/weather-authority-hello55`，Hello 56 S1–S4 已收口）
> - 客户端：`C:/Users/DYZ/orca/workspaces/Voxim/weather-authority-hello56`（分支 `dyzdyz010/weather-authority-hello56`，Hello 56 S3–S4 已收口）
> - 行星气候源：`D:/hemifuture/sekai`（`DiagnosticSeasonalV1` / `SiteClimatology` v2）
>
> 关联真相源：
> - 前置决策稿（Hello 56）：[`2026-11-26-server-authoritative-weather-and-clock-design.md`](2026-11-26-server-authoritative-weather-and-clock-design.md)
> - 服务端天气纯契约与运行时：[`apps/mmo_contracts/lib/mmo_contracts/weather.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/weather.ex)、[`apps/mmo_contracts/lib/mmo_contracts/weather/config.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/weather/config.ex)、[`apps/voxel_region/lib/voxel_region/weather.ex`](../../../apps/voxel_region/lib/voxel_region/weather.ex)
> - 服务端热模拟气候 5 条契约：[`apps/voxel_region/lib/voxel_region/climate.ex`](../../../apps/voxel_region/lib/voxel_region/climate.ex)
> - 客户端纯消费实现：[`Voxim/Source/Voxim/Weather/{VoxelWeather,VoximEnvironmentSubsystem}.{h,cpp}`](../../../../Voxim/Source/Voxim/Weather/VoximEnvironmentSubsystem.cpp)、[`Voxim/Docs/Weather.md`](../../../../Voxim/Docs/Weather.md)
> - 系统正交纲领与测试规则：[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)、[`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 1. 目标与核心架构决策汇总（T1–T6）

在 Hello 56（全服唯一天气权威 + 客户端零气候算法）基础上，补齐**时间/季节连续性缺陷修复**与**垂直海拔 + 水平多气候带连续平滑切换**，确保**同位置双端画面一致、NPC 与玩家 100% 同源、零跨区边界硬跳变**。

| 权衡项 | 推荐裁定 | 备选方案与取舍依据 |
|---|---|---|
| **T1：线协议是否升版？** | **不升版，维持 Hello 56（kind 34 / 35）零协议改动** | 备选：升 Hello 57 新增 `SpatialClimateGrid`（kind 36）下发气候网格到客户端做本地调制。<br>**取舍**：Hello 56 的 `WeatherFrame` 已包含全部 18 项空间调制输出通道（气温、降水、雪占比、风向/风速/阵风、云/雾/沙尘/雷电、四季权重/霜冻/干旱）。改由服务端按玩家所在 3D 位置在 `Player` 进程求值并沿有序 `:control` 流推送标准 `WeatherFrame`，**客户端继续保持零气候算法与零网格解码（SSOT/DRY）**，避免与主工作树经济 E4（Hello 55）再增协议版本摩擦。 |
| **T2：双端同步与带宽边界** | **全局宏观帧 `:pg` 广播（15 s）+ `Player` 进程按位置阈值（`|\Delta y| \ge 10\text{ m}` 或 `|\Delta xz| \ge 64\text{ m}`，限频 `<= 1\text{ Hz}`）链式平滑推帧** | 静止玩家保持 **~22 B/s**（与 Hello 56 一致）；爬山/奔跑玩家峰值 **<= 324 B/s**（仅占 6 m/s 体素流送带宽 53.4 KB/s 的 0.6%）；每玩家求值纯算术耗时 ~10 µs，零阻塞 `VoxelRegion.Weather` 或 `VoxelRegion.World`。NPC 经本地只读 ETS 调用同一纯函数 `evaluate_from_macro/3`，与同位置玩家逐位同源。 |
| **T3：垂直海拔递减模型** | **U.S. Standard Atmosphere (1976) / Sekai SSOT 标准递减率 `\Gamma = 0.0065\text{ °C/m}` + Liston & Elder (2006) MicroMet 公共参考面去趋势 + 可选高程降水/风速修正** | 先将各水平气候格气温折算至公共参考海拔 `h_ref` 做水平插值，再按游戏局部高程差 `\Delta z_{\text{local}} = (y - y_{\text{ref}}) s_v` 施加递减，**严格消除与 Sekai 宏观地形冷却的重复计数**；局部气温直接驱动 `snow_share` 与 `evaluate_season_appearance`（自动涌现山地雨→雨夹雪→雪线与高山霜冻/早冬分带）。 |
| **T4：Sekai 多格导出格式** | **保留 `schema_version = 2` 单站点导出零破坏；新增纯函数导出 `schema_version = 3` 附带规则网格 `spatial_grid`（游戏切平面 `N_x \times N_z` 节点）** | 备选：导出不规则 Voronoi 多边形子图，服务端建空间索引。<br>**取舍**：在 Sekai 导出侧直接用现有 `gnomonic_inverse` + 球面高斯核将 Voronoi 气候重采样到规则 `N_x \times N_z` 游戏切平面网格，运行时查表退化为 **$O(1)$ 四角双线性插值**，天然 $C^0$ 连续、严格保凸不超界；风场按正交矢量 `(u_x, u_z)` 插值防 0°/360° 跳变。 |
| **T5：空间逐日气候算子（Rymes–Myers 线性基）** | **离线/启动预计算 12 组 Rymes–Myers 单位基向量 `B_{0..11}[365]`，运行时对双线性插值出的 12 月均值做 12 次乘加** | Rymes–Myers (2001) 是纯线性算子，`\text{RM}(\sum w_k M^{(k)}) \equiv \sum w_k \text{RM}(M^{(k)})` 精确至 `< 10^{-11}`。`weather_climate.json` 仅存每格 12 月值（9×9 网格仅 ~40 KB），无需为每个格存 365 日数组，启动耗时 `< 2 ms`，且与单站点逐位等价。 |
| **T6：与 `VoxelRegion.Climate` 热模拟的边界** | **本期不联动体素热模拟，保持严格正交；写明 P3 离散绝热分带接缝** | `VoxelRegion.Climate` 契约 3 硬要求相邻静止格不得存在连续温差（否则两个无限大气热库间永久导热、热模拟永不落定），且变更需触发 World $O(N)$ `ambient_reference/5` 重标。本期无体素热模拟玩法调用方，按 `AGENTS.md §2.2 #1/#7` 不提前耦合；身体热环境亦维持与体素热账同源。 |

---

## 2. 架构与自然数据流拓扑

```mermaid
flowchart TB
  subgraph Offline["离线构建（Sekai + mix voxim.weather.export）"]
    Sekai["Sekai DiagnosticSeasonalV1 / C2<br/>单站点 v2 或规则网格 v3 (spatial_grid)"] --> Export["mix voxim.weather.export<br/>校验 · 200年标定 · 高程去趋势"]
    Export --> JSON["weather_climate.json<br/>(v1 单站点兼容 / v2 含 spatial)"]
  end

  subgraph Contracts["apps/mmo_contracts（唯一算法 SSOT，无状态纯函数）"]
    Basis["Rymes–Myers 12 基向量 B[12][365]"]
    SC["sample_climatology(climate, x_m, z_m, doy)<br/>O(1) 双线性插值 + 矢量风 + 单站点退化"]
    EM["evaluate_macro(...) → macro_endpoint<br/>7型半马尔可夫 · smoothstep · 昼夜窗 · GM覆写层"]
    EFM["evaluate_from_macro(macro, config, pos)<br/>去趋势海拔递减 · 雨雪相态 · 云雾沙尘 · 四季外观"]
    Basis --> SC
    SC --> EFM
    EM --> EFM
  end

  subgraph Master["主节点（VoxelRegion.WeatherSupervisor :rest_for_one）"]
    JSON --> VW["VoxelRegion.Weather<br/>唯一天气学轨道 + GM覆写 Owner"]
    ETS_M[":voxim_weather_state ETS<br/>{clock, macro_snapshot, spatial_config}"]
    PG_M[":pg (:voxim_weather_pg)"]
    VW -->|原子写入| ETS_M
    ETS_M -->|无锁 sample_at(ets, npc_pos, t)| NPC["NpcServer.Runtime (20 Hz)"]
    VW -->|join: weather_sync 含配置<br/>tick 15s: weather_macro ~400B| PG_M
  end

  subgraph SceneNode["Master / M4a Peer 节点（SceneServer）"]
    PG_P[":pg (:voxim_weather_pg)"]
    ETS_P["本节点 :voxim_weather_state ETS<br/>存不可变 spatial_config（零每玩家拷贝）"]
    Scene["SceneServer.Movement.Scene<br/>写本节点 ETS · 转发轻量 macro"]
    Player["SceneServer.Movement.Player<br/>监听位置变化 |dy|>=10m 或 |dxz|>=64m (<=1Hz)<br/>链式平滑求值 → Hello 56 WeatherFrame (324B)"]
    PG_M <-->|OTP 分布式同步| PG_P
    PG_P --> Scene
    Scene -->|写配置一次| ETS_P
    Scene -->|转发 macro| Player
    ETS_P -.->|只读查配置| Player
  end

  subgraph Client["Voxim UE 5.8（Hello 56 纯呈现消费，零气候算法）"]
    M1["VoxelM1Client (:control 有序流)"]
    Env["UVoximEnvironmentSubsystem<br/>区间插值 (风向360°/季相4.0最短弧)<br/>+ 修复 SeasonWeights MPC 刷新判定"]
    Curve["DA_WeatherClimate<br/>PCHIP 单调三次 Hermite 表现曲线"]
    M1 --> Env
    Curve --> Env
    Env --> Out["BP_WeatherDriver → UDS/UDW · WindSource · MPC_VoxelWorld"]
  end

  Player -->|QUIC :control 流 (Hello 56 kind 34/35)| M1
```

---

## 3. 需求一：时间/季节维度复核结论与最小正交修法

逐行复核 `MmoContracts.Weather`、`VoxelRegion.Weather`、`VoxelWeather.cpp`、`VoximEnvironmentSubsystem.cpp` 与 `DA_WeatherClimate` 后，确认以下**可观察阶跃/缺陷**与**已确认平滑项**：

### 3.1 发现的真实缺陷与最小修法

1. **`UVoximEnvironmentSubsystem::SyncSeasonMpc()` 遗漏 `SeasonWeights` 导致四季材质阶跃／冻结（高优先）**：
   - 现状（`VoximEnvironmentSubsystem.cpp:487-493`）：`SeasonBucket` 仅打包 `SeasonPhase`、`SeasonFrost`、`SeasonAridity`，**完全未包含 `SeasonWeights`（RGBA）**。
   - 后果：
     - 时间维：GM 覆写 `season_spring..winter` 或 `calendar_rate = 1` 下 `SeasonPhase` 尚未跨过 `0.005` 桶（约 11 真实小时）时，树叶/草地四季权重变化被静默丢弃；
     - 空间维：玩家在同一时刻爬山或跨气候带移动时，`SeasonPhase` 恒定不变、`T > 3.5 °C` 时 `SeasonFrost == 0`，导致 `MPC_VoxelWorld.SeasonWeights` **完全不刷新**！
   - 最小修法：改用与同文件 `SyncWindSource()` 一致的**分通道增量阈值**（`LastSeasonPhase` `>= 0.005`、`LastSeasonWeights` 四分量最大差 `>= 0.005`、`LastSeasonFrost` `>= 0.02`、`LastSeasonAridity` `>= 0.02`），零额外 VSM/材质重建开销且时间/空间/GM 覆写全部即时生效。
2. **雨雪相态 `snow_share` 线性折点与 GM 覆写气温时的相态脱节**：
   - 现状：`snow_share/2` 为分段线性（`0 °C` 与 `2 °C` 处斜率突变）；且 `VoxelRegion.Weather` 在 GM 仅覆写 `air_temperature_c` 而未显式指定 `snow_share` 时保留自然 `snow_share`（出现 `-5 °C` 下液态雨）。
   - 最小修法：
     - `snow_share/2` 改为 `smoothstep(threshold + half_width, threshold - half_width, air_c)`，保持端点 `0 °C -> 1.0`、中点 `1 °C -> 0.5`、`2 °C -> 0.0` 不变，消除斜率拐点，贴合 Jennings et al. (2018) 观测的 S 型降雪概率曲线；
     - 在 `evaluate_from_macro/3` 叠加 GM 覆写层时：若覆写了 `air_temperature_c` 但未显式覆写 `snow_share`，自动由最终 `air_temperature_c` 重算 `snow_share`。
3. **降水表现曲线 `PrecipitationLevelByMmPerHour` 拐点平滑**：
   - 现状（`weather_assets.py:28`）：`[(0,0), (0.1,1.5), (0.5,3.0), (2.5,5.0), (7.6,8.0), (20.0,10.0)]` 使用 `RCIM_Linear`，在 `0.1 mm/h` 处斜率骤降 4 倍（`15.0 -> 3.75`）。
   - 最小修法：保持 6 个 AMS Glossary 锚点值不变，改用 **Fritsch–Carlson (1980) 单调三次 Hermite（PCHIP）** 计算切线并写入 `RCIM_Cubic + RCTM_User`，保证严格单调、零过冲且全程 $C^1$ 光滑。

### 3.2 已复核确认平滑（不增额外逻辑）

- Rymes–Myers 365 日序列、跨年（12/31 ↔ 1/1）与闰年缩放均连续无阶跃；
- 跨月段固定起点月 `scale`，进入新段时由 `smoothstep`（60–120 天气分钟 = 5–10 真实分钟）自然衔接；
- `wind_direction_deg`（mod 360°）与 `season_phase`（mod 4.0）双端均已走最短弧；
- `BP_WeatherDriver` 风向 4 s 平滑与太阳 `2.0` ToD（`0.30°`）分桶 VSM 防抖无需改动。

---

## 4. 需求二：空间维度平滑模型（垂直海拔 + 水平多气候带）

### 4.1 垂直海拔模型与权威气象学出处

游戏 canonical 垂向坐标 `y_m`（Y-up，米）通过显式配置基准 `world_reference_y_m` 与 `vertical_scale`（默认 `1.0`）映射为相对参考面的物理高程差：

$$\Delta z_{\text{local}}(x, y, z) = (y - y_{\text{ref}}) \cdot s_v$$

在水平多格气候场景中，各 Sekai 网格节点存储的月均气温 $T_{\text{cell},m}$ 已在 Sekai 内减去各自网格高程的递减冷却。遵循 **Liston & Elder (2006, MicroMet, *J. Hydrometeorol.* 7(2), §2a Eq. 2–3)** 的高程去趋势水平插值规范，导出阶段先将各节点气温折算到区域公共参考海拔 $h_{\text{ref}}$：

$$T_{\text{ref},m}(x_i, z_j) = T_{\text{cell},m}(x_i, z_j) + \Gamma \cdot \big(h_{\text{cell}}(x_i, z_j) - h_{\text{ref}}\big)$$

运行时先对 $T_{\text{ref},m}$ 做水平双线性插值（保证在等海拔参考面上平滑，**绝不与 Sekai 宏观高程冷却重复计算**），再按玩家/NPC 实际所在高程施加垂直递减：

| 物理通道 | 公式与边界 | 权威出处 |
|---|---|---|
| **气温 `T_local`** | $T_{\text{local}} = T_{\text{ref}}(x, z, \text{doy}) + \frac{1}{2}\text{DTR}(x, z, \text{doy})\cos\!\left(\frac{2\pi(h - h_{\text{warm}})}{24}\right) - \Gamma \cdot \Delta z_{\text{local}}$，默认 $\Gamma = 0.0065\text{ °C/m}$，钳位 `[-100, 100]` | **U.S. Standard Atmosphere (1976)** / **ISO 2533:1975**（与 Sekai `CLIMATE_OROGRAPHIC_LAPSE_RATE_C_PER_M = 0.0065` 同源 SSOT）；**Liston & Elder (2006)** §2a |
| **雨雪相态 `snow_share`** | $f_s = \text{smoothstep}(T_s + w,\ T_s - w,\ T_{\text{local}})$，默认 $T_s = 1.0\text{ °C},\ w = 1.0\text{ °C}$ | **Jennings et al. (2018)**, *Nat. Commun.* 9:1148 |
| **四季与冬季霜冻** | 以 $T_{\text{daily,local}}(d) = T_{\text{daily,ref}}(x, z, d) - \Gamma \Delta z_{\text{local}}$ 及 $T_{\min,\text{local}} = T_{\min,\text{ref}}(x, z) - \Gamma \Delta z_{\text{local}}$ 调用既有 `evaluate_season_appearance`；升/降温斜率 `slope` 自动消去常数高程偏移，高海拔自然呈现早冬与霜冻 `season_frost` 渐增 | 沿用既有气候驱动四季公式 + 垂直气候带分异（Körner 2007） |
| **地形降水修正（可选配置）** | $f_{\text{oro}} = \text{clamp}\!\left(\dfrac{1 + \chi \Delta z_{\text{sub,km}}}{1 - \chi \Delta z_{\text{sub,km}}},\ 0.5,\ 2.0\right)$，其中 $\Delta z_{\text{sub}} = \Delta z_{\text{local}} - (h_{\text{cell}}(x, z) - h_{\text{ref}})$ 为次网格相对起伏，默认 $\chi = 0.20\text{ km}^{-1}$（设 `0.0` 关闭） | **Thornton, Running & White (1997)**, *J. Hydrol.* 190；**Liston & Elder (2006)** MicroMet §2f Eq. 33（仅作用于次网格起伏，避免重复计入 Sekai 宏观地形雨） |
| **海拔风速修正（可选配置）** | $f_u = \text{clamp}(1 + \alpha_u \cdot \Delta z_{\text{local,km}},\ 0.7,\ 1.8)$，默认 $\alpha_u = 0.20\text{ km}^{-1}$（设 `0.0` 关闭） | **Stull (1988)** 边界层风廓线 / **Liston & Elder (2006)** §2e 地形风暴露度 |

### 4.2 水平跨气候带模型与 Sekai 网格导出

#### Sekai 导出扩展（`schema_version = 3`，保持 v2 零破坏）

- 在 `sekai/src/world/natural/site_climatology.rs` 与 `sekai/src/generators/natural/site_climatology.rs` 新增：
  - `SiteClimatologyGrid` 与 `SiteClimatologyGridNode` 类型；
  - 纯函数 `sample_site_climatology_grid(inputs, region, source, grid_dims)`（`nx >= 2, nz >= 2`）：
    - 在游戏切平面 `[-half_extent_m, +half_extent_m]^2` 上按规则步长生成 `nx * nz` 个节点；
    - 复用 `SiteFootprint` 的 `gnomonic_inverse`（结合 `scale` 与 `heading_deg`，**Snyder 1987 §22**）映射到行星球面点 $\mathbf{p}_{ij}$；
    - 以球面测地距离高斯核 $w_c = A_c \exp\!\left(-d(\mathbf{p}_{ij}, \mathbf{c})^2 / (2\sigma^2)\right)$（$\sigma = 0.5 \cdot \text{climate\_spacing\_m}$，仅遍历锚点局部 BFS 邻域内已发布 Voronoi 单元）聚合每个节点的 `elevation_m`、`land_fraction` 与 12 个月 `air_temperature_c`、`precipitation_mm_day`、`relative_humidity`、`near_surface_wind_en_m_s`、`steering_flow_toward_bearing_deg`；
    - 导出 `schema_version = 3`（顶层 `months` 仍保留区域均值，新增 `spatial_grid` 节点数组，纯字节 BLAKE3 身份规则不变）。
  - 现有 `sample_site_climatology(...)`（`schema_version = 2`）**一行不改**，所有既有 Sekai 测试与导出零回归。

#### 服务端 `weather_climate.json`（`schema_version: 2`，向下兼容 v1）

- `MmoContracts.Weather.Config` 在信任边界一次性校验并构造：
  - `schema_version == 1`：无 `spatial` 段，默认 `spatial: %{enabled: false, grid: nil, ...}`，与 Hello 56 现有行为与单测逐字节一致；
  - `schema_version == 2`：新增 `spatial` 对象：
    - `world_reference_y_m`（默认 `0.0`）、`vertical_scale`（`> 0`，默认 `1.0`）、`lapse_rate_c_per_m`（`[0.0, 0.02]`，默认 `0.0065`）、`wind_elevation_gain_per_km`（`[0.0, 2.0]`，默认 `0.20`）、`precip_elevation_chi_per_km`（`[0.0, 0.5]`，默认 `0.20`）、`cloud_rh_gain`（`[0.0, 2.0]`，默认 `0.60`）、`dust_aridity_gain`（`[0.0, 1.0]`，默认 `0.45`）；
    - `grid`: `nil`（纯单站点 + 海拔平滑）或 `%{nx, nz, min_x_m, max_x_m, min_z_m, max_z_m, nodes}`（行主序 `nx * nz` 节点，校验 `nx >= 2, nz >= 2, max > min`，每节点含 `elevation_m`、`month_temp_ref_c[12]`、`month_precip_mm_day[12]`、`month_rh[12]`、`month_wind_ux_mps[12]`、`month_wind_uz_mps[12]` 及可选 `month_dtr_c[12]`；启动时用 Rymes–Myers 基一次派生每节点 `daily_temp_min_ref_c`）。

#### 运行时 `sample_climatology(climate, x_m, z_m, day_of_year)` 与空间调制

1. **水平双线性插值（越界自然钳位在网格边界，无外推发散）**：
   - 将 `(x_m, z_m)` 映射到网格连续坐标 `(gx, gz) ∈ [0, nx-1] × [0, nz-1]`，取四角权重 `w00..w11`；
   - 标量（`elevation_m`、`month_temp_ref_c[12]`、`month_precip_mm_day[12]`、`month_rh[12]`、`daily_temp_min_ref_c`）按四角线性加权；
   - **风场按正交矢量 `(u_x, u_z)` 插值**（**WMO 2018** 气候实践指南），再由 `atan2(u_z, u_x)` 与 `\sqrt{u_x^2 + u_z^2}` 恢复风向与风速，免疫 0°/360° 环绕跳变与静风奇点；
   - 通过预计算的 **Rymes–Myers 12 维线性基**在 `day_of_year`、`day_of_year ± 20` 求得局部逐日气温与风速（12 次乘加）。
2. **水平气候对天气学包络的连续调制（单站点或格点等于锚点时严格退化为恒等映射）**：
   - **降水倾向比**：
     $$\rho_P = \text{clamp}\!\left(\frac{P_{\text{local}}(x, z, \text{doy}) + P_0}{P_{\text{ref}}(\text{doy}) + P_0},\ 0.0,\ 4.0\right), \quad P_0 = 0.1\text{ mm/day}$$
     （`P_0 = WET_DAY_THRESHOLD_MM`，**New et al. 2002 §2.3**；当 $P_{\text{local}} = P_{\text{ref}}$ 时恒等于 `1.0`；$P_{\text{ref}} = 0$ 时永不除零；进入极干荒漠时自动压制降水）；
   - **云量湿度调制**：`cloud = clamp(env.cloud_coverage + cloud_rh_gain * (rh_local - rh_ref), 0.0, 1.0)`（**Slingo 1987** 相对湿度云量参数化动机；单站点 $\Delta RH = 0$ 时恒等不变）；
   - **雾湿度门控**：在单站点时不变；在水平网格模式下按 `smoothstep(0.45, 0.75, rh_local) / max(smoothstep(0.45, 0.75, rh_ref), 0.05)` 钳位至 `[0.0, 1.5]` 调制 `env.fog`（干旱荒漠不出现晨雾）；
   - **干旱风沙尘**：仅在干旱区（`rh_local < 0.35` 且 `aridity_local > 0.7`）大风起沙（`smoothstep(6.0, 16.0, wind_speed_mps)`，**Bagnold 1941** / **Marticorena & Bergametti 1995**）且无明显降水时平滑叠加入 `dust`。

---

## 5. 服务端运行时与客户端接线细节

### 5.1 服务端（`:pg` 自维护活性 + 无锁 ETS + 玩家链式平滑推帧）

```mermaid
sequenceDiagram
  participant VW as VoxelRegion.Weather (Master)
  participant PG as :pg (:voxim_weather_pg)
  participant SC as Scene (Master / Peer)
  participant ETS as 本节点 :voxim_weather_state ETS
  participant PL as Movement.Player
  participant CL as Voxim 客户端 (Hello 56)

  VW->>PG: :pg.monitor 发现新/既有 Scene
  VW->>SC: {:weather_sync, clock, macro_snapshot, spatial_config}
  SC->>ETS: 原子写入 {:spatial_config, config_id, spatial_config}
  SC->>PL: {:weather_update, clock, macro_snapshot, config_id}
  PL->>ETS: 无锁读 spatial_config
  PL->>CL: WeatherFrame(pos_spawn, t0..t1) [Hello 56 kind 35]

  loop 玩家爬山/跨区移动 (|dy|>=10m 或 |dxz|>=64m, <=1Hz)
    PL->>PL: from = interpolate(last_frame, now)<br/>to = evaluate_spatial(macro, cfg, cur_pos, now+2s)
    PL->>CL: WeatherFrame(now, now+2s, from, to)
  end
  Note over PL,CL: 停步 2s 后发 1 帧稳态 [t1, macro.t1]，之后回落 15s 宏观节奏 (~22 B/s)

  loop 每 15s 宏观拍 / GM 覆写
    VW->>SC: {:weather_macro, clock, macro_snapshot} (~400B, 不重传网格)
    SC->>PL: {:weather_update, clock, macro_snapshot, config_id}
    PL->>CL: WeatherFrame(cur_pos, t0..t1)
  end
```

- **单进程 / 零热点**：`VoxelRegion.Weather` 仍只管全局宏观时间轴（每 15 s 广播一次 ~400 B）；空间求值分散在各 `Player` 进程（各自每移动阈值最多 1 Hz）与 NPC 无锁直读 Master ETS（`VoxelRegion.Weather.sample_at/3`）。
- **防跳变链式过渡**：玩家移动触发推帧时，`from` 取 `Weather.interpolate(last_sent_frame, now_us)`，`to` 取新位置在 `now_us + 2s` 的权威求值；瞬移（`Voxel.Relocate`，位移 `>= 256 m`）立即在 1 s 内收敛至目标地气候（恰在 `TravelLoading` 加载盖卡内完成）。
- **跨 Scene 移交（M4a）**：目标 Scene 已在本地 ETS 持有同一 `spatial_config`，`Player.activate/2` 立即以激活位置求值下发 `WorldClock` + `WeatherFrame`。
- **可观测面（`AGENTS.md §3.2`）**：
  - `VoxelRegion.Weather.status/1` 新增 `spatial: %{enabled, world_reference_y_m, vertical_scale, lapse_rate_c_per_m, grid_dims, bounds_m}`；
  - `Player` 在空间天气帧触发时记录结构化 debug 日志（位置、高程差、局部气温/雪占比/四季权重），并在 `Scene.observe` / 探针可直接读取；
  - `NpcServer.Runtime` 观察里的 `weather` 自动随 NPC 实时 3D 位置 `(x, y, z)` 反映海拔与气候带差异。

### 5.2 客户端（Voxim UE 5.8）

- **不改线协议、不引入气候算法**：继续消费 Hello 56 `WorldClock` (34) + `WeatherFrame` (35)。
- **`UVoximEnvironmentSubsystem`**：
  - 修复 `SyncSeasonMpc()` 缺失 `SeasonWeights` 刷新判定的缺陷（分通道阈值判定）；
  - 保留 `StepFromServerTimeUs(ServerTimeUs, CanonicalPosition)` 接口并将 `AVoxelWorldActor` 当前 `ViewerCanonical` 传入（供日志/诊断对齐，不另算第二真值）。
- **`DA_WeatherClimate`**：用 `weather_assets.py` 将 `PrecipitationLevelByMmPerHour` 升级为 Fritsch–Carlson 单调三次 Hermite 曲线（零过冲、$C^1$ 连续）。

---

## 6. 与 `VoxelRegion.Climate`（体素热模拟）的边界

- **本期边界：严格解耦，不联动 `VoxelRegion.Climate`**。
  - 原因 1（契约 3 绝热分区）：本期的垂直海拔与水平气候场为**连续场**，直接输入 `VoxelRegion.Climate.air_k/2` 会使相邻 1 m 高差的未记录体素格构成两个不同温度的无限大气热库，导致热传导永不落定。
  - 原因 2（成本与需求纪律）：体素热模拟变更环境温度需要 `World` 执行 $O(N)$ `ParameterEvolution.ambient_reference/5` 重标与 `rebuild_thermal_work/1`，当前无玩法消费者（`AGENTS.md §2.2 #1/#7`）。
  - 身体热环境（`SceneServer.Body.Thermo`）保持与 `VoxelRegion.Climate` 同源，避免角色体温与脚下体素出现两套气温真值。
- **P3 预留接缝**：未来需要玩法级“暴风雪冻土/降温”时，由 `VoxelRegion.Weather` 作为唯一天气源，按**滞回温度纪元（如 `|\Delta T| \ge 3\text{ K}`）+ 离散海拔/水平分区（如 250 m 高程带 + 气候带 ID 映射到 `Climate.region/2`）**通知 `VoxelRegion.World` 重标，完全满足 `climate.ex` 全部 5 条契约。

---

## 7. 分片实施计划与最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

| 切片 | 仓库与范围 | 完成判据 |
|---|---|---|
| **S1：Sekai 网格导出 + 服务端纯算法与空间插值** | `sekai`（`site_climatology` v3 规则网格导出）+ `ex_mmo_cluster`（`MmoContracts.Weather`、`Config`、`Calibration`、`mix voxim.weather.export`） | Sekai 规则网格导出单测（含 v2 零回归、坐标旋转、高程与核平滑）全绿；Elixir Rymes–Myers 线性基等价性（`< 1e-11`）、双线性插值 + 矢量风跨 0°/360°、去趋势海拔递减（无重复计数）、雨雪 `smoothstep`、高山霜冻/荒漠干旱/单站点 v1 兼容与反例单测全绿 |
| **S2：服务端运行时空间接线（WSL Linux 编译零告警）** | `ex_mmo_cluster`（`VoxelRegion.Weather`、`SceneServer.Movement.{Scene,Player}`、`NpcServer.Runtime`） | `:pg` 同步配置 + 本地 ETS 零拷贝、Player 移动阈值链式平滑推帧 + 停步稳态 + 瞬移立即收敛、NPC `sample_at/3` 与 Player 同位置逐位一致、GM 覆写气温联动 `snow_share`、WSL Linux `--warnings-as-errors` 编译与集成测试全绿 |
| **S3：Voxim 客户端修复与 Automation** | `Voxim`（`VoximEnvironmentSubsystem`、`weather_assets.py`、`VoxelWeatherTests`） | `SyncSeasonMpc()` 修复验证（固定 `SeasonPhase` 仅改 `SeasonWeights` 立即刷新 MPC，改前红/改后绿）、PCHIP 降水表现曲线单调与 $C^1$ 无过冲测试、高频空间帧链式平滑消费测试，UE 5.8 Automation 全绿 |
| **S4：WSL 原生服 + UE 5.8 双端真实走动/爬山/跨区实景验收** | 双仓联调（WSL 原生 `voxim_server` release + UE 5.8 `-game` 双客户端 `L_Qinglan`） | 用 Sekai `DiagnosticSeasonalV1` 真实多格网格导出配置启动 WSL 服；验证：① 同点双端 + NPC 逐通道一致；② 爬山过程（谷底雨 → 半山雨夹雪 → 山顶雪 + 霜冻渐增）无阶跃；③ 水平跨气候带（湿润林地 → 干旱区，云/雨/干旱草色/风沙平滑过渡）；④ GM 覆写/清除平滑无跳变；⑤ 分阶段实景截图逐张人工目视核验 |

### 最小充分测试矩阵（按 `Voxim/Docs/Testing.md §2` 三层）

- **2.1 算法与协议层（无 DB / 网络 / 渲染）**：
  - Sekai `site_climatology` 单测：手算多格球面夹具验证规则网格坐标、高程与风矢量投影、v2 导出逐字节不变；反例：`nx < 2` 或非法范围显式返回 `Err`。
  - Elixir `weather_test.exs`：
    - Rymes–Myers 12 基向量重建 vs 直接迭代差 `< 1e-11`；
    - 垂直海拔递减：同水平点 `y = y_ref` 恒等、爬升 500 m 降温 `3.25 °C`、穿过 `2°C -> 1°C -> 0°C` 时 `snow_share` 严格光滑单调 `0.0 -> 0.5 -> 1.0`、`season_frost` 同步抬升；
    - 去趋势无重复计数验证：在含地形坡度的 2×2 网格上，当玩家高度与 Sekai 网格高程一致时输出气温严格等于该格原生气温；
    - 水平跨带平滑：2×2 气候带（湿冷山地 ↔ 暖干荒漠）沿直线采样 100 点，验证温度、降水、云量、风矢量（含 355° ↔ 5° 跨零度）、四季权重、霜冻、干旱相邻步进连续无跳变，且 `sum(season_weights) == 1.0`；
    - 信任边界反例：`lapse_rate < 0`、`vertical_scale <= 0`、`nx < 2`、节点数不等于 `nx * nz`、越界温度/湿度全部拒绝；v1 旧配置逐字节兼容。
  - Voxim `VoxelWeatherTests.cpp`：
    - `SyncSeasonMpc` 回归用例（仅变 `SeasonWeights`、固定 `SeasonPhase/Frost/Aridity` 必须触发刷新，含改前会失败的判定）；
    - PCHIP 降水曲线在 6 个锚点精确匹配且 1000 个密采样点严格单调非负；
    - 连续空间帧链式切换平滑无跳变。
- **2.2 真实模块集成层**：
  - `weather_server_test.exs` & `weather_sync_test.exs`：真实 `Weather` + `Scene` + `Player` + 捕获 sink + 独立 `:pg` scope，覆盖双玩家分处低谷/山顶收到各自正确本地 `WeatherFrame`、同一位置双玩家帧一致、移动触发平滑链式推帧与停步回落稳态、GM 覆写气温自动联动 `snow_share` 与清除恢复、Weather 崩溃重启后自动重同步 `spatial_config`。
  - `npc_runtime_weather_test.exs`：真实 `Weather` + `NpcServer.Runtime`，验证处于低谷与山顶的两个 NPC 观察到的 `weather` 分别与同位置玩家 `WeatherFrame` 精确一致。
- **2.3 短小真实客户端场景（S4，≤ 10 分钟）**：
  - 真实 WSL 原生 Hello 56 `voxim_server` + 双 UE 5.8 `-game` 客户端 `L_Qinglan` + 在线 NPC；覆盖同点双端/NPC 对齐、真实爬山雨转雪与霜冻渐变、水平跨气候带材质与天色渐变、GM 覆写/清除及分阶段截图人工目视确认。

---

## 8. 进度与验收日志

- **2026-12-03（方案确认）**：设计决策稿落盘并经用户批准（采用纯离散/逐帧服务端权威空间求值、Hello 56 零协议升版、`VoxelRegion.Climate` 严格解耦、S1–S4 分片推进）。
- **2026-12-03（S1a — Sekai 空间气候网格导出完成）**：
  - 修改 `D:/hemifuture/sekai/src/{world,generators}/natural/{site_climatology.rs,mod.rs}` 与 `tests/site_climatology.rs`，新增 `SITE_CLIMATOLOGY_GRID_SCHEMA_VERSION = 3`、`SiteClimatologyGrid` 及 `sample_site_climatology_grid/5`（逆日晷投影 + 测地高斯核平滑，`schema_version = 2` 单站点导出逐字节不变）。
  - 验证：`cargo test --manifest-path D:/hemifuture/sekai/Cargo.toml --test site_climatology` → **4 passed, 0 failed, 1 ignored**。
- **2026-12-03（S1b — 服务端纯算法与空间插值核心完成）**：
  - 新增 `apps/mmo_contracts/lib/mmo_contracts/weather/rymes_myers.ex`（编译期 12 维线性基算子，精度 `< 1e-9`、月均值守恒 `< 1e-10`）。
  - 更新 `weather.ex`、`weather/config.ex`、`tools_lib/.../calibration.ex` 与 `mix voxim.weather.export`：支持 schema v1/v2、`sample_climatology/4` 双线性网格插值 + WMO 矢量风、Liston & Elder (2006) MicroMet 去趋势海拔递减 + Eq. 33 次网格地形降水 + Slingo RH 云量/风沙调制、Jennings (2018) `smoothstep` 雨雪相态、以及 GM 覆写气温自动联动 `snow_share`。
  - 验证（WSL Linux 原生 OTP 29.1.2 / Elixir 1.20.5）：`MIX_ENV=test mix compile --warnings-as-errors`、`MIX_ENV=prod mix compile --warnings-as-errors` 均零告警；`weather_test.exs` + `weather_wire_test.exs` **20/20 passed**。
- **2026-12-03（S2 — 服务端运行时空间接线完成）**：
  - 更新 `VoxelRegion.Weather`、`SceneServer.Movement.Scene`、`SceneServer.Movement.Player`：`:pg` 首次加入/重启同步一次 `spatial_config` 写入本节点只读 ETS（主节点与 M4a 跨节点共享零按玩家拷贝），`Player` 按 20 Hz 位移阈值（`|Δy| ≥ 10 m` 或 `Δxz ≥ 64 m`，瞬移 `≥ 256 m` 即时触发）链式续推 Hello 56 `WeatherFrame` 并在停步后发 1 帧稳态帧，与 `VoxelRegion.Weather.sample_at/3`（NPC）共用唯一 `evaluate_snapshot_endpoints/3` SSOT；GM 覆写从各空间点自身自然态平滑起步，无阶跃。
  - 验证（WSL Linux 原生 OTP 29.1.2 / Elixir 1.20.5，`--warnings-as-errors` 零告警）：`weather_server_test.exs` **5/5 passed**、`weather_sync_test.exs` **4/4 passed**、`npc_runtime_weather_test.exs` **3/3 passed**。
- **2026-12-03（S3 — Voxim 客户端修复与 Automation 完成）**：
  - 修复 `UVoximEnvironmentSubsystem::SyncSeasonMpc()` 缺失 `SeasonWeights` 刷新判定的缺陷（改为分通道增量阈值 + 4.0 周期最短差），在 `TryImmediateStepFromWorldActor()` 传入 `AVoxelWorldActor::ViewerCanonical()`；升级 `Docs/Weather/tools/weather_assets.py` 的 `PrecipitationLevelByMmPerHour` 为 Fritsch–Carlson (1980) 保单调三次 Hermite（PCHIP）曲线；在 `VoxelWeatherTests.cpp` 新增 `Voxim.Weather.SpatialMpcAndChaining` 回归用例与曲线单调性检验。
  - 验证：`VoximEditor Win64 Development` 编译通过；`python Docs/R5/tools/run_tests.py filter=Voxim.Weather.` → **14/14 passed（0 failed, 0 missing）**。
- **2026-12-03（S4 — WSL 原生服 + 双 UE 5.8 `-game` 客户端联调与实景截屏核验完成）**：
  - 导出 Sekai v3 空间网格配置经 `mix voxim.weather.export --world-ref-y 515.0 --vertical-scale 4.0 --lapse-rate 0.0065` 生成 `weather_climate.json`（`schema_version: 2`, `3×3` 空间网格），在 WSL 构建 `MIX_ENV=prod` `voxim_server` release 并启动真实 QUIC Hello 56 服务（端口 `25680/25683`）。
  - 实跑双客户端 `s4_spatial_a` / `s4_spatial_b`（证据：`Saved/Weather/s4-spatial-weather/run-20261203_075535/s4-spatial-verdict.json`，截图：`Captures/Weather/2026-12-03/s4-spatial-weather/`）：
    1. **双端 + NPC 同源**：山谷出生点 `(20, 514, 32)` `A = 6.74°C, B = 6.77°C, NPC(ETS) = 6.75°C`，同降雨 `rain = 4.70, snow = 0.00`；
    2. **同 Scene 空间分化 + 自然雨→雨夹雪→雪**：玩家 A 移动至北侧高寒位点 `(20, 518.9, 96)` 后自然转入纯雪（`T = -4.09°C, rain = 0.00, snow = 5.06, frost = 1.00`，`MPC_VoxelWorld.SeasonWeights` 同墙钟实时刷新为 `[0, 0, 0, 1]`），期间 `weather.jsonl` 录得 9 帧连续雨夹雪过渡（`rain: 4.47→0.24, snow: 0.38→4.81`）；同一时刻留在山谷的玩家 B 仍为自然降雨（`T = +6.73°C, rain = 4.71, snow = 0.00, MPC SeasonWeights = [0, 0.009, 0.039, 0.951]`）；
    3. **GM 覆写自动联动降雪与平滑归位**：`set_override(%{air_temperature_c: -6.0, precipitation_mm_per_h: 8.0, wind_speed_mps: 16.0})`（未显式指定 `snow_share`）双端平滑收敛至 `-6.00°C / snow = 8.06 / wind = 16.0`；`clear_override` 后 A 平滑归位自然雪（`-4.21°C / snow = 5.08`）、B 平滑归位自然雨（`+6.61°C / rain = 4.73`）；
    4. **人工目视核验**：已逐张读取检查 `01a-valley-rain.png`、`01b-valley-rain.png`、`02a-midslope-sleet.png`、`02b-alpine-snow.png`、`03b-valley-while-a-arid.png`、`04a-gm-blizzard-a.png`、`04b-gm-blizzard-b.png`、`05a-cleared-return-a.png`，确认雨丝、飘雪、积雪霜冻及双端差异清晰可辨且无黑帧。
- **2026-12-03（S3/S4 收口补完 — PCHIP 资产落盘 + 四带含暖干荒漠带全自然实景核验）**：
  - 通过无头 Unreal Editor MCP（`-ModelContextProtocolPort=8012`）运行 `Docs/Weather/tools/weather_assets.py`，将 Fritsch–Carlson (1980) PCHIP 保单调三次样条降水曲线正式写入并保存至 `Content/Voxel/Weather/DA_WeatherClimate.uasset`，经 `Voxim.Weather.PresentationAsset` 200 点单调无过冲验证通过（`1/1`）。
  - 使用落盘后的 PCHIP 资产与正午降水窗口执行 S4 两跳跨带联调（`Saved/Weather/s4-spatial-weather/run-20261203_084318/s4-spatial-verdict.json`）：
    1. **山谷双端 + NPC 同源**：`(20, 514, 32)` `A = 5.26°C, B = 5.24°C, NPC = 5.26°C, rain = 4.81, snow = 0.00`；
    2. **中坡自然雨夹雪**：`(-44, 507.9, 56)` `A = +1.51°C, rain = 4.14, snow = 0.75`；
    3. **北侧自然高寒降雪**：`(20, 518.9, 96)` `A = -2.11°C, frost = 1.00, MPC SeasonWeights = [0, 0, 0, 1]`；
    4. **两跳南侧自然暖干荒漠带 vs 同刻玩家 B 山谷降雨**：`(20, 513.9, -40)` 玩家 A 实测 `T = +20.56°C, arid = 1.00, dust = 4.03, cloud = 5.21, MPC SeasonWeights = [0, 1, 0, 0]`，同一时刻玩家 B 在山谷仍为阴雨 `T = +5.63°C, rain = 4.80, arid = 0.00, MPC SeasonWeights = [0, 0.009, 0.037, 0.954]`；
    5. **GM 暴风雪覆写与各自归位**：覆写后双端 `-6.00°C / snow = 8.11 / wind = 16.0`；清除后 A 回到 `+20.77°C` 蓝天暖干（`snow = 0.00, arid = 1.00`）、B 回到 `+5.85°C` 山谷降雨（`rain = 4.79, arid = 0.00`）。
  - 人工目视核验 `02a-midslope-sleet.png`、`03a-arid-lowland.png`（晴暖薄云沙尘）、`03b-valley-while-a-arid.png`（同刻阴雨）、`04a-gm-blizzard-a.png`（覆写飘雪）、`05a-cleared-return-a.png`（清除后蓝天破云），全部清晰无异常。
- **残余项与后续**：
  1. 两仓分支（`dyzdyz010/weather-authority-hello55` 与 `dyzdyz010/weather-authority-hello56`）合入主干前仍需与主工作树未提交的经济 E4（Hello 55）完成变基合并；主工作树 `D:/hemifuture/ex_mmo_cluster` 与 `D:/hemifuture/Voxim` 全程未改动。
