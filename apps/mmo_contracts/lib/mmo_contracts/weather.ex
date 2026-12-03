defmodule MmoContracts.Weather do
  @moduledoc """
  分类：全局系统功能（全服权威天气与四季外观的纯算法契约，决策稿 `docs/10-active/cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md`）。

  无状态纯模块，不持有进程状态、不碰数据库与网络：
  - 信任边界加载与一次校验 `weather_climate.json`（`from_json/1`、`validate_config/1`）；
  - 计数器式 `SplitMix64` 与按月查表半马尔可夫段表生成（`extend/4`、`trim/2`），与客户端冻结金样 `GoldenP0`、`GoldenMonths` 逐字段一致，并支持 `calendar_rate = 1` 公历查月；
  - 空间前向查询抽象 `sample_climatology/4`（一期忽略平面坐标 `x_m, z_m`，二期接入区域气候网格无需改上层）；
  - 语义天气与四季外观求值（`evaluate/6`、`evaluate_at/4`），云／雾／沙尘／雷电统一为 `0.0..1.0` 归一化强度，降水率 `mm/h` 与风速 `m/s` 为物理语义量；
  - 关键帧区间插值（`interpolate/4`），风向按 360°、四季相位按 4.0 走最短弧。
  """

  import Bitwise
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
  @day_us 86_400_000_000
  @regime_count 7
  @month_mids {15.5, 45.0, 74.5, 105.0, 135.5, 166.0, 196.5, 227.5, 258.0, 288.5, 319.0, 349.5}
  # 365 日平年中 4 月 15 日的年内日下标（31 + 28 + 31 + 14 = 104），与 RealWorldSeasonPhase 对齐。
  @spring_peak_day_365 104.0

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

  @doc "默认时钟参数（正式：昼夜 ×24、天气 ×12、公历 1:1、纪元 2026-10-26T00:00Z + 6h 相位）。"
  @spec default_clock() :: map()
  def default_clock do
    %{
      epoch_us: 1_792_972_800_000_000,
      game0_us: 21_600_000_000,
      day_rate: 24,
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

  @doc "雨雪相态：返回雪占总降水的份额 `[0.0, 1.0]`。"
  @spec snow_share(map(), number()) :: float()
  def snow_share(%{snow_threshold_c: threshold, snow_blend_half_width_c: half_width}, air_c) do
    clamp((threshold + half_width - air_c) / (2.0 * half_width), 0.0, 1.0)
  end

  @doc """
  由当地气候温湿曲线（`daily_temperature_c` 与 `months[].precipitation_mm_day`）与年内日物理派生视觉四季外观。
  与 `VoxelWeather.cpp::EvaluateSeasonAppearance` 逐项等价。
  """
  @spec evaluate_season_appearance(map(), number()) :: map()
  def evaluate_season_appearance(climate, day_of_year) do
    daily_t = climate.daily_temperature_c

    if tuple_size(daily_t) < @days_per_year do
      %{
        season_spring: 0.0,
        season_summer: 1.0,
        season_autumn: 0.0,
        season_winter: 0.0,
        season_frost: 0.0,
        season_aridity: 0.0
      }
    else
      d = fmod_pos(day_of_year, 365.0)
      t = daily_scalar(daily_t, d)
      t_min = climate.daily_temp_min_c

      t_prev = daily_scalar(daily_t, fmod_pos(d - 20.0, 365.0))
      t_next = daily_scalar(daily_t, fmod_pos(d + 20.0, 365.0))
      slope = t_next - t_prev
      warming = ramp(-2.0, 2.0, slope)
      spring_trend = ramp(0.5, 3.0, slope)

      cold_season = ramp(13.0, 5.0, t_min)
      raw_winter = ramp(7.0, 1.0, t)
      frost = ramp(3.5, -1.5, t)
      raw_autumn = (1.0 - warming) * ramp(20.0, 11.0, t) * (1.0 - raw_winter) * cold_season

      raw_spring =
        spring_trend * ramp(5.0, 12.0, t) * ramp(22.0, 14.0, t) * (1.0 - raw_winter) *
          (0.25 + 0.75 * cold_season)

      non_sum = raw_spring + raw_autumn + raw_winter

      {w_sp, w_su, w_au, w_wi} =
        if non_sum > 1.0 do
          {raw_spring / non_sum, 0.0, raw_autumn / non_sum, raw_winter / non_sum}
        else
          {raw_spring, 1.0 - non_sum, raw_autumn, raw_winter}
        end

      aridity = compute_aridity(climate.month_precip_mm_day, d)

      %{
        season_spring: w_sp,
        season_summer: w_su,
        season_autumn: w_au,
        season_winter: w_wi,
        season_frost: frost,
        season_aridity: aridity
      }
    end
  end

  @doc """
  计算连续四季相位 `[0.0, 4.0)`（0=春峰 4/15、1=夏、2=秋、3=冬；南半球自动偏移半年）。
  统一消费 `effective_us` 与同一 `calendar_rate`：
  - `calendar_rate == 1`：按真实 UTC 日期（含闰年，与 `RealWorldSeasonPhase` 等价）；
  - 其余倍率：按同一 `day_of_year` 换算，避免测试加速／偏移下 `season_phase` 与 `season_weights` 脱节。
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
  空间前向气候背景查询接口（D5 预留边界）：按水平坐标 `(x_m, z_m)` 与年内日查背景气候。
  一期为单站点均值（忽略坐标），未来接入 Sekai V3 区域网格导出时只需替换本函数实现。
  """
  @spec sample_climatology(map(), number(), number(), float()) :: map()
  def sample_climatology(climate, _x_m, _z_m, day_of_year) do
    %{
      temperature_c: daily_scalar(climate.daily_temperature_c, day_of_year),
      diurnal_range_c: daily_scalar(climate.daily_diurnal_range_c, day_of_year),
      wind_speed_mps: daily_scalar(climate.daily_wind_speed_mps, day_of_year),
      wind_direction_deg: daily_angle(climate.daily_wind_direction_deg, day_of_year),
      relative_humidity: month_interp(climate.month_rh, day_of_year),
      season_appearance: evaluate_season_appearance(climate, day_of_year)
    }
  end

  @doc """
  纯函数语义求值：给定配置、已覆盖 `minute` 的段表、天气分钟、位置、昼夜小时与生效微秒，
  返回 `{sample, meta}`。`sample` 含全部线协议字段及内部 `relative_humidity`；`meta` 含段号与天气型供服务端诊断。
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
        ) ::
          {map(), map()}
  def evaluate(clock, params, climate, track, minute, {x_m, _y_m, z_m}, hour, effective_us) do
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

    bg = sample_climatology(climate, x_m, z_m, doy)

    air_c =
      bg.temperature_c +
        0.5 * bg.diurnal_range_c * :math.cos(@two_pi * (hour - params.warmest_hour) / 24.0)

    hemisphere = if climate.anchor_lat_deg >= 0.0, do: 1.0, else: -1.0

    meander =
      params.wind_meander_amplitude_deg *
        slow_noise(
          splitmix64(clock.seed, @meander_counter),
          minute,
          params.wind_meander_period_hours * 60.0
        )

    wind_dir = fmod_pos(bg.wind_direction_deg + meander + hemisphere * env.wind_offset_deg, 360.0)
    wind_speed = max(bg.wind_speed_mps * env.wind_speed_factor, 0.0)
    precip_mm_h = max(env.precipitation * climate.precipitation_mm_per_level_hour, 0.0)
    snow = snow_share(params, air_c)

    month =
      WorldTime.calendar_month(
        clock.epoch_us,
        clock.weather_rate,
        clock.calendar_rate,
        climate.epoch_day_of_year,
        minute_int
      ) + 1

    phase = season_phase(effective_us, clock.calendar_rate, climate.anchor_lat_deg, doy)
    season = bg.season_appearance

    sample = %{
      month: month,
      air_temperature_c: air_c,
      precipitation_mm_per_h: precip_mm_h,
      snow_share: snow,
      wind_direction_deg: wind_dir,
      wind_speed_mps: wind_speed,
      wind_gust_intensity: clamp(env.gust_intensity, 0.0, 1.0),
      cloud_coverage: clamp(env.cloud_coverage, 0.0, 1.0),
      fog: clamp(env.fog, 0.0, 1.0),
      dust: clamp(env.dust, 0.0, 1.0),
      thunder_lightning: clamp(env.thunder_lightning, 0.0, 1.0),
      season_phase: phase,
      season_spring: season.season_spring,
      season_summer: season.season_summer,
      season_autumn: season.season_autumn,
      season_winter: season.season_winter,
      season_frost: season.season_frost,
      season_aridity: season.season_aridity,
      relative_humidity: bg.relative_humidity
    }

    meta = %{
      segment_index: seg.index,
      regime: seg.regime,
      variant: seg.variant,
      weather_minutes: minute,
      day_of_year: doy
    }

    {sample, meta}
  end

  @doc """
  便捷入口：按生效墙钟 `effective_us` 与位置自动续算、裁剪段表并求值，返回 `{track, sample, meta}`。
  注意：`effective_us` 不得早于 `clock.epoch_us`（早于纪元时天气分钟钳位到 0 仅用于安全求值，昼夜仍用精确 floor）。
  """
  @spec evaluate_at(map(), track(), integer(), {number(), number(), number()}) ::
          {track(), map(), map()}
  def evaluate_at(config, track, effective_us, position \\ {0.0, 0.0, 0.0}) do
    clock = config.clock
    minute_i = max(WorldTime.weather_minute(effective_us, clock.epoch_us, clock.weather_rate), 0)

    minute_f =
      max(WorldTime.weather_minutes(effective_us, clock.epoch_us, clock.weather_rate), 0.0)

    track = track |> extend(clock, config.climate, minute_i) |> trim(minute_i)

    day_params = %{epoch_us: clock.epoch_us, game0: clock.game0_us, rate: clock.day_rate}
    hour = WorldTime.hour_of_day(effective_us, day_params)

    {sample, meta} =
      evaluate(
        clock,
        config.params,
        config.climate,
        track,
        minute_f,
        position,
        hour,
        effective_us
      )

    {track, sample, meta}
  end

  @doc """
  在关键帧区间 `[t0_us, t1_us]` 上对两个语义样本做确定性插值（超界自动钳位在端点）：
  - 标量线性插值；
  - `wind_direction_deg` 按 360° 最短弧插值；
  - `season_phase` 按 4.0 最短弧插值（防 3.99 → 0.01 倒扫）。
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

  @doc "从 JSON 字符串加载并一次校验 `weather_climate.json`（信任边界校验）。"
  @spec from_json(binary()) :: {:ok, map()} | {:error, term()}
  def from_json(json) when is_binary(json) do
    with {:ok, raw} <- Jason.decode(json) do
      validate_config(raw)
    end
  end

  @doc "从磁盘路径读取并一次校验 `weather_climate.json`。"
  @spec load_file(Path.t()) :: {:ok, map()} | {:error, term()}
  def load_file(path) when is_binary(path) do
    with {:ok, bytes} <- File.read(path) do
      from_json(bytes)
    end
  end

  @doc "将已校验配置序列化为规范 JSON（键序固定，便于 diff 与复现）。"
  @spec to_json(map()) :: {:ok, binary()} | {:error, term()}
  def to_json(config) when is_map(config) do
    payload = %{
      "schema_version" => 1,
      "generator_fingerprint" => config.generator_fingerprint,
      "source" => serialize_source(config.source),
      "region" => serialize_region(config.region),
      "clock" => serialize_clock(config.clock),
      "params" => serialize_params(config.params),
      "climate" => serialize_climate(config.climate)
    }

    Jason.encode(payload, pretty: true)
  end

  @doc """
  信任边界一次校验并构造类型化不可变天气配置（字符串键或原子键输入均可）。
  校验失败返回 `{:error, reason}`，不静默兜底。
  """
  @spec validate_config(map()) :: {:ok, map()} | {:error, term()}
  def validate_config(raw) when is_map(raw) do
    with :ok <- check_schema_version(fetch_any(raw, "schema_version")),
         :ok <- check_generator_fingerprint(fetch_any(raw, "generator_fingerprint")),
         {:ok, source} <- validate_source(fetch_any(raw, "source")),
         {:ok, region} <- validate_region(fetch_any(raw, "region")),
         {:ok, clock} <- validate_clock(fetch_any(raw, "clock")),
         {:ok, params} <- validate_params(fetch_any(raw, "params")),
         {:ok, climate} <- validate_climate(fetch_any(raw, "climate"), region) do
      {:ok,
       %{
         schema_version: 1,
         generator_fingerprint: @generator_fingerprint,
         source: source,
         region: region,
         clock: clock,
         params: params,
         climate: climate
       }}
    end
  end

  def validate_config(_), do: {:error, :invalid_config}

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
    m =
      WorldTime.calendar_month(
        clock.epoch_us,
        clock.weather_rate,
        clock.calendar_rate,
        climate.epoch_day_of_year,
        start_minute
      )

    elem(climate.tables, m).regimes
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

  defp find_segment_index(track, minute) do
    find_segment_index(track, minute, 0, 0)
  end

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
        precipitation: min(e.precipitation * v * afternoon * table.precipitation_scale, 10.0),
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

  defp smoothstep(edge0, edge1, x) do
    u = clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0)
    u * u * (3.0 - 2.0 * u)
  end

  defp ramp(edge0, edge1, x) do
    u = clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0)
    u * u * (3.0 - 2.0 * u)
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

  defp compute_aridity(nil, _d), do: 0.0

  defp compute_aridity(month_precip_tuple, d) when tuple_size(month_precip_tuple) == 12 do
    precip = month_interp(month_precip_tuple, d)
    ramp(1.6, 0.3, precip)
  end

  defp month_interp(nil, _d), do: 0.0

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

  # ---- 信任边界校验 ----

  defp check_schema_version(1), do: :ok
  defp check_schema_version(v), do: {:error, {:unsupported_schema_version, v}}

  defp check_generator_fingerprint(@generator_fingerprint), do: :ok

  defp check_generator_fingerprint(fp),
    do: {:error, {:generator_fingerprint_mismatch, fp, @generator_fingerprint}}

  defp validate_source(src) when is_map(src) do
    {:ok,
     %{
       export_blake3: to_string(fetch_any(src, "export_blake3") || ""),
       terrain_source: to_string(fetch_any(src, "terrain_source") || "unknown"),
       world_seed: to_string(fetch_any(src, "world_seed") || "0"),
       surface_fingerprint: to_string(fetch_any(src, "surface_fingerprint") || ""),
       global_circulation_fingerprint:
         to_string(fetch_any(src, "global_circulation_fingerprint") || ""),
       build_result_hash: to_string(fetch_any(src, "build_result_hash") || ""),
       climate_profile: to_string(fetch_any(src, "climate_profile") || "unknown"),
       quality_profile: to_string(fetch_any(src, "quality_profile") || "unknown"),
       sekai_package_version: to_string(fetch_any(src, "sekai_package_version") || "")
     }}
  end

  defp validate_source(_), do: {:error, :invalid_source}

  defp validate_region(reg) when is_map(reg) do
    with {:ok, lat} <- req_float(reg, "anchor_lat_deg", -90.0, 90.0),
         {:ok, lon} <- req_float(reg, "anchor_lon_deg", -180.0, 180.0),
         {:ok, heading} <- req_float(reg, "heading_deg", -360.0, 360.0),
         {:ok, scale} <- req_pos_float(reg, "scale"),
         {:ok, ref_elev} <- req_finite(reg, "reference_elevation_m", 0.0) do
      {:ok,
       %{
         anchor_cell: fetch_any(reg, "anchor_cell") || 0,
         anchor_lat_deg: lat,
         anchor_lon_deg: lon,
         heading_deg: heading,
         scale: scale,
         reference_elevation_m: ref_elev
       }}
    end
  end

  defp validate_region(_), do: {:error, :invalid_region}

  defp validate_clock(clk) when is_map(clk) do
    with {:ok, epoch_us} <- req_int(clk, "epoch_us"),
         {:ok, game0_us} <- req_int_range(clk, "game0_us", 0, @day_us - 1),
         {:ok, day_rate} <- req_pos_int(clk, "day_rate"),
         {:ok, weather_rate} <- req_pos_int(clk, "weather_rate"),
         {:ok, calendar_rate} <- req_non_neg_int(clk, "calendar_rate"),
         {:ok, seed} <- req_int(clk, "seed") do
      {:ok,
       %{
         epoch_us: epoch_us,
         game0_us: game0_us,
         day_rate: day_rate,
         weather_rate: weather_rate,
         calendar_rate: calendar_rate,
         seed: seed &&& @u64_mask
       }}
    end
  end

  defp validate_clock(_), do: {:error, :invalid_clock}

  defp validate_params(p) when is_map(p) do
    with {:ok, meander_amp} <- req_non_neg_float(p, "wind_meander_amplitude_deg"),
         {:ok, meander_period} <- req_pos_float(p, "wind_meander_period_hours"),
         {:ok, variation} <- req_float(p, "in_segment_variation", 0.0, 1.0),
         {:ok, var_period} <- req_pos_float(p, "variation_period_hours"),
         {:ok, snow_t} <- req_float(p, "snow_threshold_c", -50.0, 50.0),
         {:ok, snow_w} <- req_pos_float(p, "snow_blend_half_width_c"),
         {:ok, warmest} <- req_float(p, "warmest_hour", 0.0, 24.0),
         {:ok, morning} <- req_float(p, "morning_center_hour", 0.0, 24.0),
         {:ok, afternoon} <- req_float(p, "afternoon_center_hour", 0.0, 24.0),
         {:ok, diurnal_hw} <- req_float(p, "diurnal_half_width_hours", 0.1, 12.0),
         {:ok, regimes} <- validate_regime_params(fetch_any(p, "regimes")) do
      {:ok,
       %{
         wind_meander_amplitude_deg: meander_amp,
         wind_meander_period_hours: meander_period,
         in_segment_variation: variation,
         variation_period_hours: var_period,
         snow_threshold_c: snow_t,
         snow_blend_half_width_c: snow_w,
         warmest_hour: warmest,
         morning_center_hour: morning,
         afternoon_center_hour: afternoon,
         diurnal_half_width_hours: diurnal_hw,
         regimes: regimes
       }}
    end
  end

  defp validate_params(_), do: {:error, :invalid_params}

  defp validate_regime_params(list) when is_list(list) and length(list) == @regime_count do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, idx}, {:ok, acc} ->
      case validate_one_regime_param(item) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_regime_param, idx, reason}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp validate_regime_params(_), do: {:error, :invalid_regimes_count}

  defp validate_one_regime_param(r) when is_map(r) do
    with {:ok, trans} <- req_pos_int(r, "transition_in_minutes"),
         {:ok, b_env} <- validate_envelope(fetch_any(r, "begin")),
         {:ok, e_env} <- validate_envelope(fetch_any(r, "end")),
         {:ok, fog_m} <- req_float(r, "fog_morning_share", 0.0, 1.0),
         {:ok, prec_a} <- req_float(r, "precipitation_afternoon_share", 0.0, 1.0) do
      {:ok,
       %{
         transition_in_minutes: trans,
         begin: b_env,
         end: e_env,
         fog_morning_share: fog_m,
         precipitation_afternoon_share: prec_a
       }}
    end
  end

  defp validate_one_regime_param(_), do: {:error, :not_a_map}

  defp validate_envelope(e) when is_map(e) do
    with {:ok, cloud} <- req_float(e, "cloud_coverage", 0.0, 1.0),
         {:ok, precip} <- req_float(e, "precipitation", 0.0, 10.0),
         {:ok, fog} <- req_float(e, "fog", 0.0, 1.0),
         {:ok, dust} <- req_float(e, "dust", 0.0, 1.0),
         {:ok, thunder} <- req_float(e, "thunder_lightning", 0.0, 1.0),
         {:ok, speed_f} <- req_non_neg_float(e, "wind_speed_factor"),
         {:ok, wind_off} <- req_float(e, "wind_offset_deg", -180.0, 180.0),
         {:ok, gust} <- req_float(e, "gust_intensity", 0.0, 1.0) do
      {:ok,
       %{
         cloud_coverage: cloud,
         precipitation: precip,
         fog: fog,
         dust: dust,
         thunder_lightning: thunder,
         wind_speed_factor: speed_f,
         wind_offset_deg: wind_off,
         gust_intensity: gust
       }}
    end
  end

  defp validate_envelope(_), do: {:error, :invalid_envelope}

  defp validate_climate(cl, region) when is_map(cl) do
    with {:ok, epoch_doy} <- req_int_range(cl, "epoch_day_of_year", 0, 364),
         {:ok, k} <- req_pos_float(cl, "precipitation_mm_per_level_hour"),
         {:ok, cal_years} <- req_pos_int(cl, "calibration_years"),
         {:ok, tables} <- validate_tables(fetch_any(cl, "tables")),
         {:ok, daily_t} <-
           req_float_series(cl, "daily_temperature_c", @days_per_year, -100.0, 100.0),
         {:ok, daily_dtr} <-
           req_float_series(cl, "daily_diurnal_range_c", @days_per_year, 0.0, 60.0),
         {:ok, daily_u} <-
           req_float_series(cl, "daily_wind_speed_mps", @days_per_year, 0.0, 150.0),
         {:ok, daily_dir} <-
           req_float_series(cl, "daily_wind_direction_deg", @days_per_year, 0.0, 360.0),
         {:ok, months} <- validate_climate_months(fetch_any(cl, "months")) do
      daily_t_tuple = List.to_tuple(daily_t)

      month_precip_tuple =
        case months do
          list when length(list) == 12 ->
            list |> Enum.map(& &1.precipitation_mm_day) |> List.to_tuple()

          _ ->
            nil
        end

      month_rh_tuple =
        case months do
          list when length(list) == 12 ->
            list |> Enum.map(& &1.relative_humidity) |> List.to_tuple()

          _ ->
            nil
        end

      {:ok,
       %{
         anchor_lat_deg: region.anchor_lat_deg,
         epoch_day_of_year: epoch_doy,
         precipitation_mm_per_level_hour: k,
         calibration_years: cal_years,
         months: months,
         month_precip_mm_day: month_precip_tuple,
         month_rh: month_rh_tuple,
         tables: List.to_tuple(tables),
         daily_temperature_c: daily_t_tuple,
         daily_temp_min_c: Enum.min(daily_t),
         daily_diurnal_range_c: List.to_tuple(daily_dtr),
         daily_wind_speed_mps: List.to_tuple(daily_u),
         daily_wind_direction_deg: List.to_tuple(daily_dir)
       }}
    end
  end

  defp validate_climate(_, _), do: {:error, :invalid_climate}

  defp validate_tables(tuple) when is_tuple(tuple), do: validate_tables(Tuple.to_list(tuple))

  defp validate_tables(list) when is_list(list) and length(list) == 12 do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {table, m}, {:ok, acc} ->
      case validate_one_table(table) do
        {:ok, t} -> {:cont, {:ok, [t | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_month_table, m, reason}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp validate_tables(_), do: {:error, :invalid_tables_count}

  defp validate_one_table(t) when is_map(t) do
    with {:ok, scale} <- req_non_neg_float(t, "precipitation_scale"),
         {:ok, regimes} <- validate_table_regimes(fetch_any(t, "regimes")) do
      {:ok, %{precipitation_scale: scale, regimes: List.to_tuple(regimes)}}
    end
  end

  defp validate_one_table(_), do: {:error, :not_a_map}

  defp validate_table_regimes(tuple) when is_tuple(tuple),
    do: validate_table_regimes(Tuple.to_list(tuple))

  defp validate_table_regimes(list) when is_list(list) and length(list) == @regime_count do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {row, r}, {:ok, acc} ->
      case validate_one_table_regime(row) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_table_regime, r, reason}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp validate_table_regimes(_), do: {:error, :invalid_table_regimes_count}

  defp validate_one_table_regime(row) when is_map(row) do
    with {:ok, min_h} <- req_pos_int(row, "min_duration_hours"),
         {:ok, max_h} <- req_pos_int(row, "max_duration_hours"),
         true <- min_h <= max_h || {:error, :min_gt_max_duration},
         {:ok, fog_p} <- req_int_range(row, "fog_permille", 0, 1000),
         {:ok, weights} <- validate_weights(fetch_any(row, "successor_weights")) do
      {:ok,
       %{
         successor_weights: weights,
         min_duration_hours: min_h,
         max_duration_hours: max_h,
         fog_permille: fog_p
       }}
    else
      {:error, _} = err -> err
    end
  end

  defp validate_one_table_regime(_), do: {:error, :not_a_map}

  defp validate_weights(list) when is_list(list) and length(list) == @regime_count do
    if Enum.all?(list, &(is_integer(&1) and &1 >= 0)) and Enum.sum(list) > 0 do
      {:ok, list}
    else
      {:error, :invalid_successor_weights}
    end
  end

  defp validate_weights(_), do: {:error, :invalid_successor_weights}

  defp validate_climate_months(nil), do: {:ok, []}

  defp validate_climate_months(list) when is_list(list) and length(list) == 12 do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {m, idx}, {:ok, acc} ->
      with {:ok, t} <- req_float(m, "air_temperature_c", -100.0, 100.0),
           {:ok, p} <- req_non_neg_float(m, "precipitation_mm_day"),
           {:ok, rh} <- req_float(m, "relative_humidity", 0.0, 1.5) do
        {:cont,
         {:ok,
          [
            %{air_temperature_c: t, precipitation_mm_day: p, relative_humidity: min(rh, 1.0)}
            | acc
          ]}}
      else
        {:error, reason} -> {:halt, {:error, {:invalid_climate_month, idx, reason}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp validate_climate_months(_), do: {:error, :invalid_climate_months}

  defp fetch_any(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp req_int(map, key) do
    case fetch_any(map, key) do
      v when is_integer(v) -> {:ok, v}
      _ -> {:error, {:invalid_int, key}}
    end
  end

  defp req_pos_int(map, key) do
    case fetch_any(map, key) do
      v when is_integer(v) and v > 0 -> {:ok, v}
      _ -> {:error, {:invalid_pos_int, key}}
    end
  end

  defp req_non_neg_int(map, key) do
    case fetch_any(map, key) do
      v when is_integer(v) and v >= 0 -> {:ok, v}
      _ -> {:error, {:invalid_non_neg_int, key}}
    end
  end

  defp req_int_range(map, key, lo, hi) do
    case fetch_any(map, key) do
      v when is_integer(v) and v >= lo and v <= hi -> {:ok, v}
      _ -> {:error, {:out_of_range_int, key}}
    end
  end

  defp req_float(map, key, lo, hi) do
    case fetch_any(map, key) do
      v when is_number(v) and v >= lo and v <= hi -> {:ok, v * 1.0}
      _ -> {:error, {:out_of_range_float, key}}
    end
  end

  defp req_pos_float(map, key) do
    case fetch_any(map, key) do
      v when is_number(v) and v > 0 -> {:ok, v * 1.0}
      _ -> {:error, {:invalid_pos_float, key}}
    end
  end

  defp req_non_neg_float(map, key) do
    case fetch_any(map, key) do
      v when is_number(v) and v >= 0 -> {:ok, v * 1.0}
      _ -> {:error, {:invalid_non_neg_float, key}}
    end
  end

  defp req_finite(map, key, default) do
    case fetch_any(map, key) do
      nil -> {:ok, default * 1.0}
      v when is_number(v) -> {:ok, v * 1.0}
      _ -> {:error, {:invalid_float, key}}
    end
  end

  defp req_float_series(map, key, expected_len, lo, hi) do
    raw =
      case fetch_any(map, key) do
        tuple when is_tuple(tuple) -> Tuple.to_list(tuple)
        other -> other
      end

    case raw do
      list when is_list(list) and length(list) == expected_len ->
        if Enum.all?(list, &(is_number(&1) and &1 >= lo and &1 <= hi)) do
          {:ok, Enum.map(list, &(&1 * 1.0))}
        else
          {:error, {:invalid_series_values, key}}
        end

      _ ->
        {:error, {:invalid_series_length, key}}
    end
  end

  # ---- 序列化助手 ----

  defp serialize_source(s) do
    %{
      "export_blake3" => s.export_blake3,
      "terrain_source" => s.terrain_source,
      "world_seed" => s.world_seed,
      "surface_fingerprint" => s.surface_fingerprint,
      "global_circulation_fingerprint" => s.global_circulation_fingerprint,
      "build_result_hash" => s.build_result_hash,
      "climate_profile" => s.climate_profile,
      "quality_profile" => s.quality_profile,
      "sekai_package_version" => s.sekai_package_version
    }
  end

  defp serialize_region(r) do
    %{
      "anchor_cell" => r.anchor_cell,
      "anchor_lat_deg" => r.anchor_lat_deg,
      "anchor_lon_deg" => r.anchor_lon_deg,
      "heading_deg" => r.heading_deg,
      "scale" => r.scale,
      "reference_elevation_m" => r.reference_elevation_m
    }
  end

  defp serialize_clock(c) do
    %{
      "epoch_us" => c.epoch_us,
      "game0_us" => c.game0_us,
      "day_rate" => c.day_rate,
      "weather_rate" => c.weather_rate,
      "calendar_rate" => c.calendar_rate,
      "seed" => c.seed
    }
  end

  defp serialize_params(p) do
    %{
      "wind_meander_amplitude_deg" => p.wind_meander_amplitude_deg,
      "wind_meander_period_hours" => p.wind_meander_period_hours,
      "in_segment_variation" => p.in_segment_variation,
      "variation_period_hours" => p.variation_period_hours,
      "snow_threshold_c" => p.snow_threshold_c,
      "snow_blend_half_width_c" => p.snow_blend_half_width_c,
      "warmest_hour" => p.warmest_hour,
      "morning_center_hour" => p.morning_center_hour,
      "afternoon_center_hour" => p.afternoon_center_hour,
      "diurnal_half_width_hours" => p.diurnal_half_width_hours,
      "regimes" =>
        Enum.map(p.regimes, fn r ->
          %{
            "transition_in_minutes" => r.transition_in_minutes,
            "begin" => serialize_envelope(r.begin),
            "end" => serialize_envelope(r.end),
            "fog_morning_share" => r.fog_morning_share,
            "precipitation_afternoon_share" => r.precipitation_afternoon_share
          }
        end)
    }
  end

  defp serialize_envelope(e) do
    %{
      "cloud_coverage" => e.cloud_coverage,
      "precipitation" => e.precipitation,
      "fog" => e.fog,
      "dust" => e.dust,
      "thunder_lightning" => e.thunder_lightning,
      "wind_speed_factor" => e.wind_speed_factor,
      "wind_offset_deg" => e.wind_offset_deg,
      "gust_intensity" => e.gust_intensity
    }
  end

  defp serialize_climate(cl) do
    %{
      "epoch_day_of_year" => cl.epoch_day_of_year,
      "precipitation_mm_per_level_hour" => cl.precipitation_mm_per_level_hour,
      "calibration_years" => cl.calibration_years,
      "months" =>
        Enum.map(cl.months, fn m ->
          %{
            "air_temperature_c" => m.air_temperature_c,
            "precipitation_mm_day" => m.precipitation_mm_day,
            "relative_humidity" => m.relative_humidity
          }
        end),
      "tables" =>
        cl.tables
        |> Tuple.to_list()
        |> Enum.map(fn t ->
          %{
            "precipitation_scale" => t.precipitation_scale,
            "regimes" =>
              t.regimes
              |> Tuple.to_list()
              |> Enum.map(fn row ->
                %{
                  "successor_weights" => row.successor_weights,
                  "min_duration_hours" => row.min_duration_hours,
                  "max_duration_hours" => row.max_duration_hours,
                  "fog_permille" => row.fog_permille
                }
              end)
          }
        end),
      "daily_temperature_c" => Tuple.to_list(cl.daily_temperature_c),
      "daily_diurnal_range_c" => Tuple.to_list(cl.daily_diurnal_range_c),
      "daily_wind_speed_mps" => Tuple.to_list(cl.daily_wind_speed_mps),
      "daily_wind_direction_deg" => Tuple.to_list(cl.daily_wind_direction_deg)
    }
  end
end
