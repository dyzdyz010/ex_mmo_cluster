defmodule MmoContracts.Weather do
  @moduledoc """
  分类：全局系统功能（全服权威天气与四季外观的纯算法契约，决策稿 `docs/10-active/cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md`）。

  无状态纯模块，不持有进程状态、不碰数据库与网络：
  - 配置加载、一次校验与序列化委托给 `MmoContracts.Weather.Config`；
  - 计数器式 `SplitMix64` 与按月查表半马尔可夫段表生成（`extend/4`、`trim/2`），与客户端冻结金样 `GoldenP0`、`GoldenMonths` 逐字段一致，并支持 `calendar_rate = 1` 公历查月；
  - 空间前向查询抽象 `sample_climatology/4`（一期忽略平面坐标 `x_m, z_m`，二期接入区域气候网格无需改上层）；
  - 语义天气与四季外观求值（`evaluate/8`、`evaluate_at/4`），云／雾／沙尘／雷电统一为 `0.0..1.0` 归一化强度，降水率 `mm/h` 与风速 `m/s` 为物理语义量；
  - 关键帧区间插值（`interpolate/5`），风向按 360°、四季相位按 4.0 走最短弧。
  """

  import Bitwise
  alias MmoContracts.Weather.Config
  alias MmoContracts.Weather.RymesMyers
  alias MmoContracts.WorldTime

  @generator_fingerprint "p1-semi-markov-7-v1"
  @u64_mask 0xFFFFFFFFFFFFFFFF
  @stream_successor 0
  @stream_duration 1
  @stream_variant 2
  @stream_count 3
  # 风向蜿蜒计数器取 u64 空间顶端（MAX_uint64 - 2），与段流不相交（VoxelWeather.cpp:17）。
  @meander_counter 0xFFFFFFFFFFFFFFFD
  @golden 1.6180339887498949
  @two_pi 2.0 * :math.pi()
  @days_per_year 365
  @month_mids {15.5, 45.0, 74.5, 105.0, 135.5, 166.0, 196.5, 227.5, 258.0, 288.5, 319.0, 349.5}
  # 365 日平年中 4 月 15 日的年内日下标（31 + 28 + 31 + 14 = 104），与 RealWorldSeasonPhase 对齐。
  @spring_peak_day_365 104.0
  # 湿日降水量基准阈值（New et al. 2002 §2.3，与 Sekai WET_DAY_THRESHOLD_MM 同源 SSOT），
  # 用于水平降水倾向比 `(P_local + P0) / (P_ref + P0)` 防零除且保持 P_local == P_ref 恒等于 1。
  @wet_day_threshold_mm 0.1

  @type segment :: %{
          index: non_neg_integer(),
          start_minute: integer(),
          duration_minutes: pos_integer(),
          regime: 0..6,
          variant: non_neg_integer()
        }

  @type track :: [segment()]

  @doc "当前权威天气生成器的版本指纹，写入 `weather_climate.json` 防止导出与运行时算法失配。"
  @spec generator_fingerprint() :: String.t()
  def generator_fingerprint, do: @generator_fingerprint

  @doc "P1 基准作者参数（云／雾／沙尘／雷电已规范为 `0.0..1.0`，降水保持原始包络等级 `0..10`）。"
  @spec default_params() :: map()
  def default_params do
    %{
      wind_meander_amplitude_deg: 15.0,
      wind_meander_period_hours: 24.0,
      in_segment_variation: 0.15,
      variation_period_hours: 6.0,
      snow_threshold_c: 1.0,
      snow_blend_half_width_c: 1.0,
      warmest_hour: 15.0,
      morning_center_hour: 6.0,
      afternoon_center_hour: 15.0,
      diurnal_half_width_hours: 4.0,
      regimes: [
        # A 高压晴
        regime_param(
          120,
          env(0.2, 0.0, 0.0, 0.0, 0.0, 0.8, 0.0, 0.15),
          env(0.15, 0.0, 0.0, 0.0, 0.0, 0.8, 0.0, 0.15),
          0.0,
          0.0
        ),
        # B 静稳
        regime_param(
          90,
          env(0.3, 0.0, 0.4, 0.0, 0.0, 0.3, 0.0, 0.05),
          env(0.3, 0.0, 0.3, 0.0, 0.0, 0.3, 0.0, 0.05),
          0.8,
          0.0
        ),
        # C 锋前
        regime_param(
          90,
          env(0.4, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.2),
          env(0.8, 0.5, 0.0, 0.0, 0.0, 1.6, -40.0, 0.35),
          0.0,
          0.0
        ),
        # D 锋面降水
        regime_param(
          90,
          env(0.9, 6.0, 0.1, 0.0, 0.1, 2.0, -40.0, 0.5),
          env(0.95, 7.0, 0.1, 0.0, 0.1, 2.2, 20.0, 0.5),
          0.0,
          0.0
        ),
        # E 锋后
        regime_param(
          60,
          env(0.6, 3.0, 0.0, 0.0, 0.0, 1.8, 30.0, 0.7),
          env(0.3, 0.5, 0.0, 0.0, 0.0, 1.1, 0.0, 0.4),
          0.0,
          0.3
        ),
        # F 对流
        regime_param(
          60,
          env(0.4, 1.0, 0.0, 0.0, 0.2, 0.8, 0.0, 0.4),
          env(0.6, 3.0, 0.0, 0.0, 0.4, 1.0, 0.0, 0.5),
          0.0,
          0.8
        ),
        # G 层云阴雨
        regime_param(
          120,
          env(0.9, 2.0, 0.2, 0.0, 0.0, 0.7, 0.0, 0.1),
          env(0.85, 1.5, 0.2, 0.0, 0.0, 0.7, 0.0, 0.1),
          0.3,
          0.0
        )
      ]
    }
  end

  @doc "默认时钟参数（昼夜基准直接复用 `WorldTime.params/0`，杜绝字面量重复）。"
  @spec default_clock() :: map()
  def default_clock do
    wt = WorldTime.params()

    %{
      epoch_us: wt.epoch_us,
      game0_us: wt.game0,
      day_duration_s: wt.day_duration_s,
      weather_rate: 12,
      calendar_rate: 1,
      seed: 20_261_027
    }
  end

  @doc "计数器式 SplitMix64：以 `seed` 为初态的标准序列第 `counter + 1` 个无符号 64 位输出。"
  @spec splitmix64(integer(), non_neg_integer()) :: non_neg_integer()
  def splitmix64(seed, counter) when is_integer(seed) and is_integer(counter) and counter >= 0 do
    z = seed + (counter + 1) * 0x9E3779B97F4A7C15 &&& @u64_mask
    z = bxor(z, z >>> 30) * 0xBF58476D1CE4E5B9 &&& @u64_mask
    z = bxor(z, z >>> 27) * 0x94D049BB133111EB &&& @u64_mask
    bxor(z, z >>> 31) &&& @u64_mask
  end

  @doc "按纪元或当前已知段表顺序续算，直到末段终点严格大于 `until_minute`。"
  @spec extend(track(), map(), map(), integer()) :: track()
  def extend(track, clock, climate, until_minute)
      when is_list(track) and is_integer(until_minute) do
    rev =
      case track do
        [] -> [make_segment(clock, climate, 0, 0, 0)]
        list -> Enum.reverse(list)
      end

    rev
    |> extend_rev(clock, climate, until_minute)
    |> Enum.reverse()
  end

  @doc "裁去 `minute` 所在段的前一段之前的全部历史段（段首过渡仅需前一段）。"
  @spec trim(track(), integer()) :: track()
  def trim(track, minute) when is_list(track) and is_integer(minute) do
    idx = find_segment_index(track, minute)
    drop = max(idx - 1, 0)
    Enum.drop(track, drop)
  end

  @doc "雨雪相态：返回雪占总降水的份额 `[0.0, 1.0]`；采用 `smoothstep` S 型过渡（Jennings et al. 2018），端点导数为零且免疫极小半宽溢出。"
  @spec snow_share(map(), number()) :: float()
  def snow_share(%{snow_threshold_c: threshold, snow_blend_half_width_c: half_width}, air_c) do
    cond do
      air_c <= threshold - half_width -> 1.0
      air_c >= threshold + half_width -> 0.0
      true -> smoothstep(threshold + half_width, threshold - half_width, air_c)
    end
  end

  @doc """
  由当地气候温湿曲线（`daily_temperature_c` 与 12 月降水）与年内日物理派生视觉四季外观。
  配置已在信任边界完成校验；空间海拔降温复用 `evaluate_season_appearance_local/5`。
  """
  @spec evaluate_season_appearance(map(), number()) :: map()
  def evaluate_season_appearance(climate, day_of_year) do
    daily_t = climate.daily_temperature_c
    d = fmod_pos(day_of_year, 365.0)
    t = daily_scalar(daily_t, d)
    t_prev = daily_scalar(daily_t, fmod_pos(d - 20.0, 365.0))
    t_next = daily_scalar(daily_t, fmod_pos(d + 20.0, 365.0))
    precip = month_interp(climate.month_precip_mm_day, d)
    evaluate_season_appearance_local(t, t_prev, t_next, climate.daily_temp_min_c, precip)
  end

  @doc """
  由局部日气温 `(t, t_prev, t_next)`、局部年最低日均温 `t_min` 与局部日降水 `precip_mm_day`
  物理派生视觉四季权重（求和严格为 1）、霜冻与干旱度（单站点与空间海拔/多气候带共用唯一公式）。
  """
  @spec evaluate_season_appearance_local(float(), float(), float(), float(), float()) :: map()
  def evaluate_season_appearance_local(t, t_prev, t_next, t_min, precip_mm_day) do
    slope = t_next - t_prev
    warming = smoothstep(-2.0, 2.0, slope)
    spring_trend = smoothstep(0.5, 3.0, slope)

    cold_season = smoothstep(13.0, 5.0, t_min)
    raw_winter = smoothstep(7.0, 1.0, t)
    frost = smoothstep(3.5, -1.5, t)
    raw_autumn = (1.0 - warming) * smoothstep(20.0, 11.0, t) * (1.0 - raw_winter) * cold_season

    raw_spring =
      spring_trend * smoothstep(5.0, 12.0, t) * smoothstep(22.0, 14.0, t) * (1.0 - raw_winter) *
        (0.25 + 0.75 * cold_season)

    non_sum = raw_spring + raw_autumn + raw_winter

    {w_sp, w_su, w_au, w_wi} =
      if non_sum > 1.0 do
        {raw_spring / non_sum, 0.0, raw_autumn / non_sum, raw_winter / non_sum}
      else
        {raw_spring, 1.0 - non_sum, raw_autumn, raw_winter}
      end

    aridity = smoothstep(1.6, 0.3, precip_mm_day)

    %{
      season_spring: w_sp,
      season_summer: w_su,
      season_autumn: w_au,
      season_winter: w_wi,
      season_frost: frost,
      season_aridity: aridity
    }
  end

  @doc """
  计算连续四季相位 `[0.0, 4.0)`（0=春峰 4/15、1=夏、2=秋、3=冬；南半球自动偏移半年）。
  统一消费同一 `effective_us` 与同一 `calendar_rate`，确保与 `season_weights` 同源。
  """
  @spec season_phase(integer(), non_neg_integer(), float(), float()) :: float()
  def season_phase(effective_us, 1, anchor_lat_deg, _day_of_year) do
    sec = Integer.floor_div(effective_us, 1_000_000)
    frac_sec = (effective_us - sec * 1_000_000) / 1_000_000.0
    dt = DateTime.from_unix!(sec)
    year_start = DateTime.new!(Date.new!(dt.year, 1, 1), ~T[00:00:00], "Etc/UTC")
    spring_peak = DateTime.new!(Date.new!(dt.year, 4, 15), ~T[00:00:00], "Etc/UTC")
    year_days = if Calendar.ISO.leap_year?(dt.year), do: 366.0, else: 365.0
    doy = (DateTime.diff(dt, year_start, :second) + frac_sec) / 86_400.0
    spring_peak_day = DateTime.diff(spring_peak, year_start, :second) / 86_400.0
    shifted = doy - spring_peak_day + if(anchor_lat_deg < 0.0, do: year_days * 0.5, else: 0.0)
    fmod_pos(shifted / (year_days * 0.25), 4.0)
  end

  def season_phase(_effective_us, _calendar_rate, anchor_lat_deg, day_of_year) do
    shifted =
      day_of_year - @spring_peak_day_365 + if(anchor_lat_deg < 0.0, do: 182.5, else: 0.0)

    fmod_pos(shifted / (365.0 * 0.25), 4.0)
  end

  @doc """
  空间气候背景查询（O(1) 规则网格双线性插值 + 正交矢量风插值 + Rymes–Myers 线性基，无网格时退化为单站点均值）。
  气温已由导出阶段折算至公共参考海拔 `reference_elevation_m`（Liston & Elder 2006 MicroMet §2a），
  避免水平插值与垂向海拔递减重复计数。
  """
  @spec sample_climatology(map(), number(), number(), float()) :: map()
  def sample_climatology(climate, x_m, z_m, day_of_year) do
    d = fmod_pos(day_of_year, 365.0)
    ref_precip = month_interp(climate.month_precip_mm_day, d)
    ref_rh = month_interp(climate.month_rh, d)
    ref_elev = Map.get(climate, :reference_elevation_m, 0.0)

    case get_in(climate, [:spatial, :grid]) do
      nil ->
        t = daily_scalar(climate.daily_temperature_c, d)
        t_prev = daily_scalar(climate.daily_temperature_c, fmod_pos(d - 20.0, 365.0))
        t_next = daily_scalar(climate.daily_temperature_c, fmod_pos(d + 20.0, 365.0))

        %{
          temperature_c: t,
          diurnal_range_c: daily_scalar(climate.daily_diurnal_range_c, d),
          wind_speed_mps: daily_scalar(climate.daily_wind_speed_mps, d),
          wind_direction_deg: daily_angle(climate.daily_wind_direction_deg, d),
          relative_humidity: ref_rh,
          precipitation_mm_day: ref_precip,
          ref_precipitation_mm_day: ref_precip,
          ref_relative_humidity: ref_rh,
          cell_elevation_m: ref_elev,
          daily_temp_prev_c: t_prev,
          daily_temp_next_c: t_next,
          daily_temp_min_c: climate.daily_temp_min_c,
          season_appearance:
            evaluate_season_appearance_local(t, t_prev, t_next, climate.daily_temp_min_c, ref_precip)
        }

      grid ->
        sample_grid_climatology(climate, grid, x_m * 1.0, z_m * 1.0, d, ref_precip, ref_rh)
    end
  end

  @doc "判断配置是否启用了任何空间调制（垂向海拔或水平气候网格），供运行时决定是否开启移动触发推帧。"
  @spec spatial_active?(map()) :: boolean()
  def spatial_active?(%{spatial: %{enabled: true} = sp}) do
    sp.grid != nil or sp.lapse_rate_c_per_m > 0.0 or sp.wind_elevation_gain_per_km > 0.0 or
      sp.precip_elevation_chi_per_km > 0.0
  end

  def spatial_active?(_), do: false

  @doc """
  单段降水包络等级（`0.0..10.0`），供运行时 `envelope_at` 与离线 `Calibration` 共同调用（唯一事实源，消除重复公式）。
  """
  @spec precipitation_level(map(), map(), float(), segment(), float(), float()) :: float()
  def precipitation_level(params, regime_param, scale, seg, minute, hour) do
    t = clamp((minute - seg.start_minute) / seg.duration_minutes, 0.0, 1.0)
    base = lerp(regime_param.begin.precipitation, regime_param.end.precipitation, t)

    v =
      1.0 +
        params.in_segment_variation *
          slow_noise(seg.variant, minute, params.variation_period_hours * 60.0)

    afternoon =
      1.0 - regime_param.precipitation_afternoon_share +
        regime_param.precipitation_afternoon_share *
          bump(hour, params.afternoon_center_hour, params.diurnal_half_width_hours)

    min(base * v * afternoon * scale, 10.0)
  end

  @doc "三次 Hermite 平滑阶跃（支持正向与反向边界），与运行时段过渡及四季斜坡共用。"
  @spec smoothstep(float(), float(), float()) :: float()
  def smoothstep(edge0, edge1, x) do
    u = clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0)
    u * u * (3.0 - 2.0 * u)
  end

  @doc """
  纯函数宏观天气学求值（与 3D 位置解耦）：返回 `{macro_endpoint, meta}`，供服务端经 `:pg` 广播，
  再由各 `Player` 与 `NpcServer` 调用 `evaluate_from_macro/4` 按各自 3D 位置无锁投影。
  """
  @spec evaluate_macro(map(), map(), map(), track(), float(), float(), integer()) :: {map(), map()}
  def evaluate_macro(clock, params, climate, track, minute, hour, effective_us) do
    minute_int = floor(minute)
    {prev_seg, seg} = find_segment_pair(track, minute_int)
    env_cur = envelope_at(clock, params, climate, seg, minute, hour)
    elapsed = minute - seg.start_minute
    trans_in = Enum.at(params.regimes, seg.regime).transition_in_minutes

    env =
      if prev_seg != nil and elapsed < trans_in do
        env_prev = envelope_at(clock, params, climate, prev_seg, minute, hour)
        mix_envelope(env_prev, env_cur, smoothstep(0.0, trans_in * 1.0, elapsed))
      else
        env_cur
      end

    doy =
      WorldTime.calendar_day_of_year(
        clock.epoch_us,
        clock.weather_rate,
        clock.calendar_rate,
        climate.epoch_day_of_year,
        minute
      )

    meander =
      params.wind_meander_amplitude_deg *
        slow_noise(
          splitmix64(clock.seed, @meander_counter),
          minute,
          params.wind_meander_period_hours * 60.0
        )

    month =
      WorldTime.calendar_month(
        clock.epoch_us,
        clock.weather_rate,
        clock.calendar_rate,
        climate.epoch_day_of_year,
        minute_int
      ) + 1

    phase = season_phase(effective_us, clock.calendar_rate, climate.anchor_lat_deg, doy)

    macro = %{
      month: month,
      doy: doy,
      hour: hour,
      minute: minute,
      env: env,
      meander_deg: meander,
      season_phase: phase,
      override_fields: %{}
    }

    meta = %{
      segment_index: seg.index,
      regime: seg.regime,
      variant: seg.variant,
      weather_minutes: minute,
      day_of_year: doy
    }

    {macro, meta}
  end

  @doc """
  便捷入口：按生效时刻 `effective_us` 续算、裁剪段表并输出宏观天气学端点 `{track, macro, meta}`。
  """
  @spec evaluate_macro_at(map(), track(), integer()) :: {track(), map(), map()}
  def evaluate_macro_at(config, track, effective_us) do
    clock = config.clock
    clamped_us = max(effective_us, clock.epoch_us)
    minute_i = max(WorldTime.weather_minute(clamped_us, clock.epoch_us, clock.weather_rate), 0)
    minute_f = max(WorldTime.weather_minutes(clamped_us, clock.epoch_us, clock.weather_rate), 0.0)

    base_track =
      case track do
        [%{index: idx, start_minute: s} | _] when minute_i < s or (idx > 0 and minute_i == s) ->
          []

        other ->
          other
      end

    track = base_track |> extend(clock, config.climate, minute_i) |> trim(minute_i)
    day_params = %{
      epoch_us: clock.epoch_us,
      game0: clock.game0_us,
      day_duration_s: clock.day_duration_s
    }
    hour = WorldTime.hour_of_day(effective_us, day_params)

    {macro, meta} =
      evaluate_macro(clock, config.params, config.climate, track, minute_f, hour, clamped_us)

    {track, macro, meta}
  end

  @doc """
  唯一空间投影入口（Player 与 NPC 100% 同源）：将宏观天气学端点 `macro` 结合局部 3D canonical 位置
  `{x_m, y_m, z_m}` 投影为满足 Hello 56 线协议域的权威 `WeatherSample`（含内部 `relative_humidity`）。
  - 垂直海拔：U.S. Standard Atmosphere 1976 递减率 + Liston & Elder (2006) MicroMet 去趋势与次网格地形雨/风修正；
  - 水平多气候带：规则网格双线性插值 + 矢量风 + RH 云雾沙尘调制；
  - GM 覆写层：被覆写键直接锁定，仅覆写 `air_temperature_c` 而未覆写 `snow_share` 时自动联动重算相态。
  """
  @spec evaluate_from_macro(map(), map(), map(), {number(), number(), number()}) :: map()
  def evaluate_from_macro(macro, params, climate, {x_m, y_m, z_m}) do
    bg = sample_climatology(climate, x_m, z_m, macro.doy)
    env = macro.env
    hemisphere = if climate.anchor_lat_deg >= 0.0, do: 1.0, else: -1.0
    diurnal = 0.5 * bg.diurnal_range_c * :math.cos(@two_pi * (macro.hour - params.warmest_hour) / 24.0)
    spatial = Map.get(climate, :spatial)

    {air_c, season, precip_mm_h, wind_speed, cloud, fog, dust} =
      if spatial != nil and spatial.enabled do
        delta_z_local = (y_m * 1.0 - spatial.world_reference_y_m) * spatial.vertical_scale
        delta_t_elev = spatial.lapse_rate_c_per_m * delta_z_local
        ref_elev = Map.get(climate, :reference_elevation_m, 0.0)
        delta_z_sub = delta_z_local - (bg.cell_elevation_m - ref_elev)

        local_air_c = clamp(bg.temperature_c + diurnal - delta_t_elev, -100.0, 100.0)

        local_season =
          evaluate_season_appearance_local(
            bg.temperature_c - delta_t_elev,
            bg.daily_temp_prev_c - delta_t_elev,
            bg.daily_temp_next_c - delta_t_elev,
            bg.daily_temp_min_c - delta_t_elev,
            bg.precipitation_mm_day
          )

        precip_ratio =
          clamp(
            (bg.precipitation_mm_day + @wet_day_threshold_mm) /
              (bg.ref_precipitation_mm_day + @wet_day_threshold_mm),
            0.0,
            4.0
          )

        # Liston & Elder (2006) MicroMet Eq. 33：次网格地形降水修正，钳位在 [0.5, 2.0] 防发散。
        chi_dz = clamp(spatial.precip_elevation_chi_per_km * (delta_z_sub / 1000.0), -0.333333, 0.333333)
        f_oro = clamp((1.0 + chi_dz) / (1.0 - chi_dz), 0.5, 2.0)

        local_precip =
          clamp(
            env.precipitation * climate.precipitation_mm_per_level_hour * precip_ratio * f_oro,
            0.0,
            10_000.0
          )

        # 高程风速暴露修正（Stull 1988 / MicroMet §2e）。
        f_wind = clamp(1.0 + spatial.wind_elevation_gain_per_km * (delta_z_local / 1000.0), 0.7, 1.8)
        local_wind = clamp(bg.wind_speed_mps * env.wind_speed_factor * f_wind, 0.0, 500.0)

        # Slingo (1987) 相对湿度云量调制；单站点时 rh - ref_rh == 0 严格恒等。
        local_cloud =
          clamp(
            env.cloud_coverage + spatial.cloud_rh_gain * (bg.relative_humidity - bg.ref_relative_humidity),
            0.0,
            1.0
          )

        local_fog =
          if spatial.grid != nil do
            fog_ratio =
              clamp(
                smoothstep(0.45, 0.75, bg.relative_humidity) /
                  max(smoothstep(0.45, 0.75, bg.ref_relative_humidity), 0.05),
                0.0,
                1.5
              )

            clamp(env.fog * fog_ratio, 0.0, 1.0)
          else
            clamp(env.fog, 0.0, 1.0)
          end

        # 干旱区风沙起尘（Bagnold 1941 / Marticorena & Bergametti 1995），仅多格干旱区启用。
        local_dust =
          if spatial.grid != nil and spatial.dust_aridity_gain > 0.0 do
            arid_wind_dust =
              spatial.dust_aridity_gain *
                smoothstep(0.35, 0.20, bg.relative_humidity) *
                smoothstep(0.70, 0.95, local_season.season_aridity) *
                (1.0 - smoothstep(0.0, 0.5, local_precip)) *
                smoothstep(6.0, 16.0, local_wind)

            clamp(env.dust + arid_wind_dust, 0.0, 1.0)
          else
            clamp(env.dust, 0.0, 1.0)
          end

        {local_air_c, local_season, local_precip, local_wind, local_cloud, local_fog, local_dust}
      else
        {
          clamp(bg.temperature_c + diurnal, -100.0, 100.0),
          bg.season_appearance,
          clamp(env.precipitation * climate.precipitation_mm_per_level_hour, 0.0, 10_000.0),
          clamp(bg.wind_speed_mps * env.wind_speed_factor, 0.0, 500.0),
          clamp(env.cloud_coverage, 0.0, 1.0),
          clamp(env.fog, 0.0, 1.0),
          clamp(env.dust, 0.0, 1.0)
        }
      end

    wind_dir = fmod_pos(bg.wind_direction_deg + macro.meander_deg + hemisphere * env.wind_offset_deg, 360.0)
    snow = snow_share(params, air_c)

    base = %{
      month: macro.month,
      air_temperature_c: air_c,
      precipitation_mm_per_h: precip_mm_h,
      snow_share: snow,
      wind_direction_deg: wind_dir,
      wind_speed_mps: wind_speed,
      wind_gust_intensity: clamp(env.gust_intensity, 0.0, 1.0),
      cloud_coverage: cloud,
      fog: fog,
      dust: dust,
      thunder_lightning: clamp(env.thunder_lightning, 0.0, 1.0),
      season_phase: macro.season_phase,
      season_spring: season.season_spring,
      season_summer: season.season_summer,
      season_autumn: season.season_autumn,
      season_winter: season.season_winter,
      season_frost: season.season_frost,
      season_aridity: season.season_aridity,
      relative_humidity: bg.relative_humidity
    }

    apply_macro_overrides(base, Map.get(macro, :override_fields, %{}), params)
  end

  @doc """
  纯函数语义求值：给定配置、已覆盖 `minute` 的段表、天气分钟、位置、昼夜小时与生效微秒，
  返回 `{sample, meta}`。直接复用 `evaluate_macro/7` 与 `evaluate_from_macro/4`（单一事实源）。
  """
  @spec evaluate(
          map(),
          map(),
          map(),
          track(),
          float(),
          {number(), number(), number()},
          float(),
          integer()
        ) :: {map(), map()}
  def evaluate(clock, params, climate, track, minute, position, hour, effective_us) do
    {macro, meta} = evaluate_macro(clock, params, climate, track, minute, hour, effective_us)
    {evaluate_from_macro(macro, params, climate, position), meta}
  end

  @doc """
  便捷入口：按生效时刻 `effective_us` 与位置自动续算、裁剪段表并求值，返回 `{track, sample, meta}`。
  - 若请求早于当前缓存段表首段（如时钟回拨），自动从纪元确定性重建段表，绝不静默返回未来错段；
  - 纪元前求值时 `season_phase` 与天气分钟同步钳位到 `clock.epoch_us`，确保相位与四季权重同源。
  """
  @spec evaluate_at(map(), track(), integer(), {number(), number(), number()}) ::
          {track(), map(), map()}
  def evaluate_at(config, track, effective_us, position \\ {0.0, 0.0, 0.0}) do
    {track, macro, meta} = evaluate_macro_at(config, track, effective_us)
    sample = evaluate_from_macro(macro, config.params, config.climate, position)
    {track, sample, meta}
  end

  @doc """
  在关键帧区间 `[t0_us, t1_us]` 上对两个语义样本做确定性插值（超界自动钳位在端点）：
  - 标量线性插值；
  - `wind_direction_deg` 按 360° 最短弧插值；
  - `season_phase` 按 4.0 最短弧插值（防 3.99 → 0.01 倒扫）；
  - `month` 为离散近似标识，在区间中点切换。
  """
  @spec interpolate(map(), map(), integer(), integer(), integer()) :: map()
  def interpolate(from, to, t0_us, t1_us, t_us) when t1_us > t0_us do
    alpha = clamp((t_us - t0_us) / (t1_us - t0_us), 0.0, 1.0)
    interpolate_alpha(from, to, alpha)
  end

  @doc "按归一化因子 `alpha ∈ [0.0, 1.0]` 插值两个语义样本。"
  @spec interpolate_alpha(map(), map(), float()) :: map()
  def interpolate_alpha(from, to, alpha) do
    a = clamp(alpha * 1.0, 0.0, 1.0)

    base = %{
      month: if(a < 0.5, do: from.month, else: to.month),
      air_temperature_c: lerp(from.air_temperature_c, to.air_temperature_c, a),
      precipitation_mm_per_h: lerp(from.precipitation_mm_per_h, to.precipitation_mm_per_h, a),
      snow_share: lerp(from.snow_share, to.snow_share, a),
      wind_direction_deg: lerp_circular(from.wind_direction_deg, to.wind_direction_deg, a, 360.0),
      wind_speed_mps: lerp(from.wind_speed_mps, to.wind_speed_mps, a),
      wind_gust_intensity: lerp(from.wind_gust_intensity, to.wind_gust_intensity, a),
      cloud_coverage: lerp(from.cloud_coverage, to.cloud_coverage, a),
      fog: lerp(from.fog, to.fog, a),
      dust: lerp(from.dust, to.dust, a),
      thunder_lightning: lerp(from.thunder_lightning, to.thunder_lightning, a),
      season_phase: lerp_circular(from.season_phase, to.season_phase, a, 4.0),
      season_spring: lerp(from.season_spring, to.season_spring, a),
      season_summer: lerp(from.season_summer, to.season_summer, a),
      season_autumn: lerp(from.season_autumn, to.season_autumn, a),
      season_winter: lerp(from.season_winter, to.season_winter, a),
      season_frost: lerp(from.season_frost, to.season_frost, a),
      season_aridity: lerp(from.season_aridity, to.season_aridity, a)
    }

    if Map.has_key?(from, :relative_humidity) and Map.has_key?(to, :relative_humidity) do
      Map.put(base, :relative_humidity, lerp(from.relative_humidity, to.relative_humidity, a))
    else
      base
    end
  end

  @doc "移除仅限服务端内部使用的字段，得到线协议 `Session.WeatherSample` 字段集合。"
  @spec to_wire_sample(map()) :: map()
  def to_wire_sample(sample), do: Map.delete(sample, :relative_humidity)

  @doc "从 JSON 字符串加载并一次校验 `weather_climate.json`（委托给 `MmoContracts.Weather.Config`）。"
  defdelegate from_json(json), to: Config

  @doc "从磁盘路径读取并一次校验 `weather_climate.json`（委托给 `MmoContracts.Weather.Config`）。"
  defdelegate load_file(path), to: Config

  @doc "将已校验配置序列化为格式化 JSON（委托给 `MmoContracts.Weather.Config`）。"
  defdelegate to_json(config), to: Config

  @doc "信任边界一次校验配置（委托给 `MmoContracts.Weather.Config`）。"
  defdelegate validate_config(raw), to: Config

  @doc "校验时钟子结构（委托给 `MmoContracts.Weather.Config`）。"
  defdelegate validate_clock(clock), to: Config

  @doc "按天气倍率计算自适应推帧周期（秒）与覆盖窗口（秒），正式 ×12 为 15s/30s，Test-only ×240 为 1s/2s。"
  @spec frame_cadence(pos_integer()) :: {pos_integer(), pos_integer()}
  def frame_cadence(weather_rate) when is_integer(weather_rate) and weather_rate > 0 do
    step_s =
      (180.0 / weather_rate)
      |> round()
      |> max(1)
      |> min(15)

    {step_s, step_s * 2}
  end

  # ---- 内部空间双线性网格插值与 GM 覆写合成 ----

  defp apply_macro_overrides(sample, overrides, _params) when map_size(overrides) == 0, do: sample

  defp apply_macro_overrides(sample, overrides, params) do
    merged = Map.merge(sample, overrides)

    # GM 仅覆写气温而未显式指定 snow_share 时，自动按新气温重算雨雪相态，杜绝低温液雨。
    if Map.has_key?(overrides, :air_temperature_c) and not Map.has_key?(overrides, :snow_share) do
      %{merged | snow_share: snow_share(params, merged.air_temperature_c)}
    else
      merged
    end
  end

  defp sample_grid_climatology(climate, grid, x_m, z_m, d, ref_precip, ref_rh) do
    nx = grid.nx
    nz = grid.nz
    gx = clamp((x_m - grid.min_x_m) / (grid.max_x_m - grid.min_x_m), 0.0, 1.0) * (nx - 1)
    gz = clamp((z_m - grid.min_z_m) / (grid.max_z_m - grid.min_z_m), 0.0, 1.0) * (nz - 1)

    ix0 = min(trunc(gx), nx - 2)
    iz0 = min(trunc(gz), nz - 2)
    tx = gx - ix0
    tz = gz - iz0

    w00 = (1.0 - tx) * (1.0 - tz)
    w10 = tx * (1.0 - tz)
    w01 = (1.0 - tx) * tz
    w11 = tx * tz

    nodes = grid.nodes
    n00 = elem(nodes, iz0 * nx + ix0)
    n10 = elem(nodes, iz0 * nx + ix0 + 1)
    n01 = elem(nodes, (iz0 + 1) * nx + ix0)
    n11 = elem(nodes, (iz0 + 1) * nx + ix0 + 1)

    elev = bilerp_scalar(n00.elevation_m, n10.elevation_m, n01.elevation_m, n11.elevation_m, w00, w10, w01, w11)

    t_min =
      bilerp_scalar(
        n00.daily_temp_min_ref_c,
        n10.daily_temp_min_ref_c,
        n01.daily_temp_min_ref_c,
        n11.daily_temp_min_ref_c,
        w00,
        w10,
        w01,
        w11
      )

    m_temp = bilerp_tuple12(n00.month_temp_ref_c, n10.month_temp_ref_c, n01.month_temp_ref_c, n11.month_temp_ref_c, w00, w10, w01, w11)
    m_dtr = bilerp_tuple12(n00.month_dtr_c, n10.month_dtr_c, n01.month_dtr_c, n11.month_dtr_c, w00, w10, w01, w11)
    m_precip = bilerp_tuple12(n00.month_precip_mm_day, n10.month_precip_mm_day, n01.month_precip_mm_day, n11.month_precip_mm_day, w00, w10, w01, w11)
    m_rh = bilerp_tuple12(n00.month_rh, n10.month_rh, n01.month_rh, n11.month_rh, w00, w10, w01, w11)
    m_ux = bilerp_tuple12(n00.month_wind_ux_mps, n10.month_wind_ux_mps, n01.month_wind_ux_mps, n11.month_wind_ux_mps, w00, w10, w01, w11)
    m_uz = bilerp_tuple12(n00.month_wind_uz_mps, n10.month_wind_uz_mps, n01.month_wind_uz_mps, n11.month_wind_uz_mps, w00, w10, w01, w11)

    t = RymesMyers.eval_continuous(m_temp, d)
    t_prev = RymesMyers.eval_continuous(m_temp, fmod_pos(d - 20.0, 365.0))
    t_next = RymesMyers.eval_continuous(m_temp, fmod_pos(d + 20.0, 365.0))
    dtr = max(RymesMyers.eval_continuous(m_dtr, d), 0.0)
    precip = max(month_interp(m_precip, d), 0.0)
    rh = clamp(month_interp(m_rh, d), 0.0, 1.0)

    # WMO (2018) 矢量风正交分量插值，免疫 0°/360° 环绕跳变。
    ux = month_interp(m_ux, d)
    uz = month_interp(m_uz, d)
    speed = :math.sqrt(ux * ux + uz * uz)

    dir =
      if speed > 1.0e-9 do
        fmod_pos(:math.atan2(uz, ux) * 180.0 / :math.pi(), 360.0)
      else
        daily_angle(climate.daily_wind_direction_deg, d)
      end

    %{
      temperature_c: t,
      diurnal_range_c: dtr,
      wind_speed_mps: speed,
      wind_direction_deg: dir,
      relative_humidity: rh,
      precipitation_mm_day: precip,
      ref_precipitation_mm_day: ref_precip,
      ref_relative_humidity: ref_rh,
      cell_elevation_m: elev,
      daily_temp_prev_c: t_prev,
      daily_temp_next_c: t_next,
      daily_temp_min_c: t_min,
      season_appearance: evaluate_season_appearance_local(t, t_prev, t_next, t_min, precip)
    }
  end

  defp bilerp_scalar(v00, v10, v01, v11, w00, w10, w01, w11) do
    w00 * v00 + w10 * v10 + w01 * v01 + w11 * v11
  end

  defp bilerp_tuple12(t00, t10, t01, t11, w00, w10, w01, w11) do
    {
      w00 * elem(t00, 0) + w10 * elem(t10, 0) + w01 * elem(t01, 0) + w11 * elem(t11, 0),
      w00 * elem(t00, 1) + w10 * elem(t10, 1) + w01 * elem(t01, 1) + w11 * elem(t11, 1),
      w00 * elem(t00, 2) + w10 * elem(t10, 2) + w01 * elem(t01, 2) + w11 * elem(t11, 2),
      w00 * elem(t00, 3) + w10 * elem(t10, 3) + w01 * elem(t01, 3) + w11 * elem(t11, 3),
      w00 * elem(t00, 4) + w10 * elem(t10, 4) + w01 * elem(t01, 4) + w11 * elem(t11, 4),
      w00 * elem(t00, 5) + w10 * elem(t10, 5) + w01 * elem(t01, 5) + w11 * elem(t11, 5),
      w00 * elem(t00, 6) + w10 * elem(t10, 6) + w01 * elem(t01, 6) + w11 * elem(t11, 6),
      w00 * elem(t00, 7) + w10 * elem(t10, 7) + w01 * elem(t01, 7) + w11 * elem(t11, 7),
      w00 * elem(t00, 8) + w10 * elem(t10, 8) + w01 * elem(t01, 8) + w11 * elem(t11, 8),
      w00 * elem(t00, 9) + w10 * elem(t10, 9) + w01 * elem(t01, 9) + w11 * elem(t11, 9),
      w00 * elem(t00, 10) + w10 * elem(t10, 10) + w01 * elem(t01, 10) + w11 * elem(t11, 10),
      w00 * elem(t00, 11) + w10 * elem(t10, 11) + w01 * elem(t01, 11) + w11 * elem(t11, 11)
    }
  end

  # ---- 内部段表与求值助手 ----

  defp extend_rev([last | _] = rev, clock, climate, until_minute) do
    start = last.start_minute + last.duration_minutes

    if start > until_minute do
      rev
    else
      weights =
        table_at(clock, climate, start) |> elem(last.regime) |> Map.fetch!(:successor_weights)

      next_regime = pick_successor(weights, draw(clock.seed, last.index + 1, @stream_successor))
      seg = make_segment(clock, climate, last.index + 1, start, next_regime)
      extend_rev([seg | rev], clock, climate, until_minute)
    end
  end

  defp make_segment(clock, climate, index, start, regime) do
    row = table_at(clock, climate, start) |> elem(regime)
    low = row.min_duration_hours * 60
    span = (row.max_duration_hours - row.min_duration_hours) * 60 + 1
    dur = low + rem(draw(clock.seed, index, @stream_duration), span)
    variant = draw(clock.seed, index, @stream_variant) >>> 32

    %{
      index: index,
      start_minute: start,
      duration_minutes: dur,
      regime: regime,
      variant: variant
    }
  end

  defp table_at(clock, climate, start_minute) do
    table_entry_at(clock, climate, start_minute).regimes
  end

  defp table_entry_at(clock, climate, start_minute) do
    m =
      WorldTime.calendar_month(
        clock.epoch_us,
        clock.weather_rate,
        clock.calendar_rate,
        climate.epoch_day_of_year,
        start_minute
      )

    elem(climate.tables, m)
  end

  defp draw(seed, index, stream), do: splitmix64(seed, index * @stream_count + stream)

  defp pick_successor(weights, random) do
    total = Enum.sum(weights)
    target = rem(random, total)
    pick_successor_loop(weights, target, 0)
  end

  defp pick_successor_loop([w | rest], x, idx) do
    x2 = x - w
    if x2 < 0, do: idx, else: pick_successor_loop(rest, x2, idx + 1)
  end

  defp find_segment_index(track, minute), do: find_segment_index(track, minute, 0, 0)
  defp find_segment_index([], _minute, _idx, last_match), do: last_match

  defp find_segment_index([seg | rest], minute, idx, last_match) do
    if seg.start_minute <= minute do
      find_segment_index(rest, minute, idx + 1, idx)
    else
      last_match
    end
  end

  defp find_segment_pair([first | rest], minute),
    do: find_segment_pair_loop(nil, first, rest, minute)

  defp find_segment_pair_loop(prev, cur, [next | rest], minute) do
    if next.start_minute <= minute do
      find_segment_pair_loop(cur, next, rest, minute)
    else
      {prev, cur}
    end
  end

  defp find_segment_pair_loop(prev, cur, [], _minute), do: {prev, cur}

  defp envelope_at(clock, params, climate, seg, minute, hour) do
    r = Enum.at(params.regimes, seg.regime)
    table = table_entry_at(clock, climate, seg.start_minute)
    t = clamp((minute - seg.start_minute) / seg.duration_minutes, 0.0, 1.0)
    e = mix_envelope(r.begin, r.end, t)

    v =
      1.0 +
        params.in_segment_variation *
          slow_noise(seg.variant, minute, params.variation_period_hours * 60.0)

    morning =
      1.0 - r.fog_morning_share +
        r.fog_morning_share *
          bump(hour, params.morning_center_hour, params.diurnal_half_width_hours)

    afternoon =
      1.0 - r.precipitation_afternoon_share +
        r.precipitation_afternoon_share *
          bump(hour, params.afternoon_center_hour, params.diurnal_half_width_hours)

    fog_permille = elem(table.regimes, seg.regime).fog_permille
    fog? = rem(splitmix64(seg.variant, 0), 1000) < fog_permille

    %{
      e
      | cloud_coverage: min(e.cloud_coverage * v, 1.0),
        precipitation:
          precipitation_level(params, r, table.precipitation_scale, seg, minute, hour),
        fog: if(fog?, do: min(e.fog * v * morning, 1.0), else: 0.0),
        thunder_lightning: min(e.thunder_lightning * afternoon, 1.0)
    }
  end

  defp mix_envelope(a, b, t) do
    %{
      cloud_coverage: lerp(a.cloud_coverage, b.cloud_coverage, t),
      precipitation: lerp(a.precipitation, b.precipitation, t),
      fog: lerp(a.fog, b.fog, t),
      dust: lerp(a.dust, b.dust, t),
      thunder_lightning: lerp(a.thunder_lightning, b.thunder_lightning, t),
      wind_speed_factor: lerp(a.wind_speed_factor, b.wind_speed_factor, t),
      wind_offset_deg: lerp(a.wind_offset_deg, b.wind_offset_deg, t),
      gust_intensity: lerp(a.gust_intensity, b.gust_intensity, t)
    }
  end

  defp slow_noise(bits, minute, period_minutes) do
    p1 = (bits &&& 0xFFFF) / 65_536.0 * @two_pi
    p2 = (bits >>> 16 &&& 0xFFFF) / 65_536.0 * @two_pi

    0.5 *
      (:math.sin(@two_pi * minute / period_minutes + p1) +
         :math.sin(@two_pi * minute / (period_minutes * @golden) + p2))
  end

  defp bump(hour, center, half_width) do
    d = abs(fmod_pos(hour - center + 36.0, 24.0) - 12.0)
    if d < half_width, do: 0.5 * (1.0 + :math.cos(:math.pi() * d / half_width)), else: 0.0
  end

  defp daily_scalar(series_tuple, day_of_year) do
    x = day_of_year - 0.5
    low = floor(x)
    i = Integer.mod(low, @days_per_year)
    j = Integer.mod(i + 1, @days_per_year)
    lerp(elem(series_tuple, i), elem(series_tuple, j), x - low)
  end

  defp daily_angle(series_tuple, day_of_year) do
    x = day_of_year - 0.5
    low = floor(x)
    i = Integer.mod(low, @days_per_year)
    j = Integer.mod(i + 1, @days_per_year)
    a = elem(series_tuple, i)
    b = elem(series_tuple, j)
    a + delta_circular(a, b, 360.0) * (x - low)
  end

  defp month_interp(month_tuple, d) when tuple_size(month_tuple) == 12 do
    d = fmod_pos(d, 365.0)
    {m0, m1, span, offset} = find_month_mid_span(d, 0)
    lerp(elem(month_tuple, m0), elem(month_tuple, m1), offset / span)
  end

  defp find_month_mid_span(d, m) when m < 11 do
    lo = elem(@month_mids, m)
    hi = elem(@month_mids, m + 1)

    if d >= lo and d < hi do
      {m, m + 1, hi - lo, d - lo}
    else
      find_month_mid_span(d, m + 1)
    end
  end

  defp find_month_mid_span(d, 11) do
    mid11 = elem(@month_mids, 11)
    mid0 = elem(@month_mids, 0)
    span = 365.0 - mid11 + mid0
    offset = if d >= mid11, do: d - mid11, else: d + 365.0 - mid11
    {11, 0, span, offset}
  end

  defp lerp(a, b, t), do: a + (b - a) * t

  defp delta_circular(a, b, period) do
    half = period * 0.5
    fmod_pos(b - a + half, period) - half
  end

  defp lerp_circular(a, b, t, period) do
    fmod_pos(a + delta_circular(a, b, period) * t, period)
  end

  defp fmod_pos(x, period) do
    r = x - Float.floor(x / period) * period
    if r >= period or r < 0.0, do: 0.0, else: r
  end

  defp clamp(x, lo, _hi) when x < lo, do: lo
  defp clamp(x, _lo, hi) when x > hi, do: hi
  defp clamp(x, _lo, _hi), do: x

  defp env(cloud, precip, fog, dust, thunder, speed_f, wind_off, gust) do
    %{
      cloud_coverage: cloud,
      precipitation: precip,
      fog: fog,
      dust: dust,
      thunder_lightning: thunder,
      wind_speed_factor: speed_f,
      wind_offset_deg: wind_off,
      gust_intensity: gust
    }
  end

  defp regime_param(trans_in, begin_env, end_env, fog_morning, precip_afternoon) do
    %{
      transition_in_minutes: trans_in,
      begin: begin_env,
      end: end_env,
      fog_morning_share: fog_morning,
      precipitation_afternoon_share: precip_afternoon
    }
  end
end
