defmodule MmoContracts.Weather.Calibration do
  @moduledoc """
  分类：只测试／离线作者工具模块。
  将 Sekai 站点气候导出（`site-climatology-*.json`，schema v1/v2）映射为服务端权威
  `weather_climate.json`，并复用唯一的 `MmoContracts.Weather` 完成 200 年模拟降水标定（决策稿 D4）。

  - 保均值插值：Rymes & Myers (2001) 逐日序列；
  - 月表映射：复用 `Voxim/Docs/Weather/tools/climatology_map.py` 冻结基准（`γ_Eady = 1.0`, `γ_P = 1.0`）；
  - 降水标定：严格按天气年历基准（`calendar_rate = 0`、10 天气分钟步长、按段起点月归属，含段首过渡前段归属拆分），
    保证标定后的每天气日均降水率严格匹配 Sekai `precipitation_mm_day`。
  """

  import Bitwise
  alias MmoContracts.Weather
  alias MmoContracts.Weather.Blake3
  alias MmoContracts.WorldTime

  @month_days [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  @month_mids [15.5, 45.0, 74.5, 105.0, 135.5, 166.0, 196.5, 227.5, 258.0, 288.5, 319.0, 349.5]
  @epoch_day_of_year 90
  @diurnal_range_author_c 10.0
  @speed_from_vector_factor 1.0
  @default_k 0.6147900472889447
  @default_years 200
  @rm_tolerance 1.0e-9
  @fog_rh_low 0.5
  @fog_rh_high 0.9
  # Sekai DiagnosticSeasonalV1 热成风切变上限（120 m/s），海岸带触顶时打告警提醒。
  @coastal_shear_cap_mps 119.5
  @golden 1.6180339887498949
  @two_pi 2.0 * :math.pi()

  # P1 基准转移图与时长范围（权重 ×100，按 A..G；时长单位：天气小时）。
  @baseline [
    {%{1 => 300, 2 => 500, 5 => 200}, {18, 60}},
    {%{0 => 400, 2 => 600}, {6, 18}},
    {%{3 => 100}, {6, 12}},
    {%{4 => 500, 6 => 500}, {4, 10}},
    {%{0 => 600, 5 => 400}, {6, 18}},
    {%{0 => 500, 2 => 500}, {3, 8}},
    {%{4 => 600, 0 => 400}, {8, 24}}
  ]

  @doc "默认降水单位系数 `k`（冻结青岚行星 48b3028f 试导钉定值）。"
  @spec default_k() :: float()
  def default_k, do: @default_k

  @doc "按四舍五入（`floor(x + 0.5)`）取整，与 `climatology_map.py::rnd` 逐值一致。"
  @spec rnd(number()) :: integer()
  def rnd(x), do: floor(x + 0.5)

  @doc "Rymes–Myers (2001) 单轮三点循环平滑并逐月恢复均值。"
  @spec rm_round([float()], [float()], [pos_integer()]) :: [float()]
  def rm_round(series, means, lengths \\ @month_days) do
    t = List.to_tuple(series)
    n = tuple_size(t)

    smoothed =
      for d <- 0..(n - 1) do
        prev = elem(t, Integer.mod(d - 1, n))
        cur = elem(t, d)
        nxt = elem(t, Integer.mod(d + 1, n))
        (prev + cur + nxt) / 3.0
      end

    {out_rev, []} =
      Enum.zip(means, lengths)
      |> Enum.reduce({[], smoothed}, fn {mean, len}, {acc, rest} ->
        {part, tail} = Enum.split(rest, len)
        c = mean - Enum.sum(part) / len
        shifted = Enum.map(part, &(&1 + c))
        {[shifted | acc], tail}
      end)

    out_rev |> Enum.reverse() |> List.flatten()
  end

  @doc "Rymes–Myers (2001) 保均值逐日序列插值，迭代至最大变化 `< 1e-9`。"
  @spec rymes_myers([float()], [pos_integer()]) :: [float()]
  def rymes_myers(means, lengths \\ @month_days) do
    init =
      Enum.zip(means, lengths)
      |> Enum.flat_map(fn {m, len} -> List.duplicate(m * 1.0, len) end)

    rm_loop(init, means, lengths)
  end

  @doc "地理去向方位 `β`（北 = 0°、顺时针）→ canonical 去向角 `φ = (β - 90 - ρ) mod 360`。"
  @spec canonical_heading(number(), number()) :: float()
  def canonical_heading(bearing_deg, rho_deg), do: fmod_pos(bearing_deg - 90.0 - rho_deg, 360.0)

  @doc "12 个月中点去向角最短弧线性插值到 365 日中点 `d + 0.5`。"
  @spec daily_direction([number()]) :: [float()]
  def daily_direction(phis) when length(phis) == 12 do
    phi_t = List.to_tuple(Enum.map(phis, &(&1 * 1.0)))
    mids_t = List.to_tuple(@month_mids)

    for d <- 0..364 do
      x = d + 0.5
      j = Enum.count(@month_mids, &(&1 <= x))

      {lo, hi} =
        cond do
          j == 0 -> {elem(mids_t, 11) - 365.0, elem(mids_t, 0)}
          j == 12 -> {elem(mids_t, 11), elem(mids_t, 0) + 365.0}
          true -> {elem(mids_t, j - 1), elem(mids_t, j)}
        end

      prev = Integer.mod(j - 1, 12)
      nxt = Integer.mod(j, 12)
      p0 = elem(phi_t, prev)
      p1 = elem(phi_t, nxt)
      fmod_pos(p0 + (x - lo) / (hi - lo) * delta_angle(p0, p1), 360.0)
    end
  end

  @doc "将相对湿度映射为 B 型（静稳）出雾千分比 `0..1000`。"
  @spec fog_permille(number()) :: 0..1000
  def fog_permille(rh) do
    u = clamp((rh - @fog_rh_low) / (@fog_rh_high - @fog_rh_low), 0.0, 1.0)
    rnd(1000.0 * u)
  end

  @doc "按月 Eady 相对比 `r`、降水相对比 `q` 与静稳出雾千分比生成单月转移表（`scale = 1.0`）。"
  @spec month_table(number(), number(), 0..1000) :: map()
  def month_table(r, q, fog_b) do
    regimes =
      @baseline
      |> Enum.with_index()
      |> Enum.map(fn {{succ, {lo, hi}}, i} ->
        weights =
          for j <- 0..6 do
            base = Map.get(succ, j, 0)

            cond do
              j == 2 and i in [0, 1, 5] -> rnd(base * r * q)
              j == 5 and i in [0, 4] -> rnd(base * q)
              true -> base
            end
          end

        %{
          successor_weights: weights,
          min_duration_hours: lo,
          max_duration_hours: hi,
          fog_permille: if(i == 1, do: fog_b, else: 1000)
        }
      end)

    %{regimes: regimes, precipitation_scale: 1.0}
  end

  @doc """
  从 Sekai 站点气候导出文件（`site-climatology-*.json`，schema v1 或 v2）生成完整的服务端权威配置并完成降水标定。

  选项：
  - `:k` — 固定降水单位系数 `k`（缺省为 `#{@default_k}`），传 `:auto` 则先以 `k = 1.0` 试导并自动钉为 `max(scale_m)`；
  - `:years` — 标定窗天气年数（默认 `200`）；
  - `:calendar_rate` — 输出配置运行时使用的日历倍率（默认 `1`，正式 1:1 真实 UTC 公历；标定始终在天气年历基准下进行）；
  - `:clock` / `:params` — 覆盖默认时钟或包络参数；
  - `:verify_filename` — 若为 `true`（默认），文件名形如 `site-climatology-<16hex>.json` 时校验 BLAKE3 前缀。

  返回 `{:ok, config, report}` 或 `{:error, reason}`。
  """
  @spec build_from_file(Path.t(), keyword()) :: {:ok, map(), map()} | {:error, term()}
  def build_from_file(path, opts \\ []) do
    with {:ok, bytes} <- File.read(path),
         digest = Blake3.hex(bytes),
         :ok <- maybe_verify_filename(path, digest, Keyword.get(opts, :verify_filename, true)),
         {:ok, export} <- Jason.decode(bytes) do
      build_from_export(export, digest, opts)
    end
  end

  @doc "从已解码的 Sekai 导出 map 与 BLAKE3 十六进制指纹构建并标定服务端天气配置。"
  @spec build_from_export(map(), String.t(), keyword()) :: {:ok, map(), map()} | {:error, term()}
  def build_from_export(export, export_blake3, opts \\ []) when is_map(export) do
    with :ok <- validate_sekai_export(export),
         {:ok, base_raw, warnings} <- map_sekai_to_raw(export, export_blake3, opts),
         {:ok, uncalibrated} <- Weather.validate_config(base_raw) do
      years = Keyword.get(opts, :years, @default_years)
      k_opt = Keyword.get(opts, :k, @default_k)

      {final_config, scales, k_used, sim_totals} =
        case k_opt do
          :auto ->
            trial = put_in(uncalibrated, [:climate, :precipitation_mm_per_level_hour], 1.0)
            {trial_scales, _totals} = calibrate_scales(trial, years)
            pinned_k = Enum.max(trial_scales)
            pinned_k = if pinned_k > 0.0, do: pinned_k, else: 1.0
            with_k = put_in(uncalibrated, [:climate, :precipitation_mm_per_level_hour], pinned_k)
            {final_scales, totals} = calibrate_scales(with_k, years)
            {apply_scales(with_k, final_scales), final_scales, pinned_k, totals}

          k when is_number(k) and k > 0 ->
            with_k = put_in(uncalibrated, [:climate, :precipitation_mm_per_level_hour], k * 1.0)
            {final_scales, totals} = calibrate_scales(with_k, years)
            {apply_scales(with_k, final_scales), final_scales, k * 1.0, totals}
        end

      report = %{
        export_blake3: export_blake3,
        generator_fingerprint: Weather.generator_fingerprint(),
        climate_profile: final_config.source.climate_profile,
        k: k_used,
        calibration_years: years,
        scales: scales,
        simulated_start_month_mm_at_scale_1: sim_totals,
        warnings: warnings
      }

      {:ok, final_config, report}
    end
  end

  @doc """
  按段起点月归属执行标定窗 `[years, 2 * years)` 的天气年历模拟（`calendar_rate = 0`，10 天气分钟步长），
  返回 `{scales_12, totals_mm_12}`，算法与 `VoxelWeatherClimateStats::Simulate` 严格等价。
  """
  @spec calibrate_scales(map(), pos_integer()) :: {[float()], [float()]}
  def calibrate_scales(config, years \\ @default_years)
      when is_integer(years) and years > 0 do
    cal_clock = %{config.clock | calendar_rate: 0}
    totals = simulate_start_month_precip(cal_clock, config.params, config.climate, years, years)
    target_ps = Enum.map(config.climate.months, & &1.precipitation_mm_day)

    scales =
      Enum.zip([target_ps, @month_days, totals])
      |> Enum.map(fn {p_m, d_m, a_m} ->
        if p_m <= 0.0 or a_m <= 0.0, do: 0.0, else: p_m * d_m * years / a_m
      end)

    {scales, totals}
  end

  @doc """
  在标定窗 `[first_year, first_year + years)` 内按 10 天气分钟步长统计每个段起点月的累计降水（mm）。
  逐项复现 `VoxelWeatherClimateStats::Simulate` 的过渡前段归属规则，并沿段表线性推进避免重复查找。
  """
  @spec simulate_start_month_precip(map(), map(), map(), non_neg_integer(), pos_integer()) ::
          [float()]
  def simulate_start_month_precip(clock, params, climate, first_year, years) do
    begin_min = first_year * 365 * 1440
    end_min = (first_year + years) * 365 * 1440
    cal_clock = %{clock | calendar_rate: 0}
    track = Weather.extend([], cal_clock, climate, end_min)
    track_t = List.to_tuple(track)
    n_segs = tuple_size(track_t)
    regimes_t = List.to_tuple(params.regimes)
    k = climate.precipitation_mm_per_level_hour
    hours_per_sample = 10.0 / 60.0
    in_var = params.in_segment_variation
    var_period_min = params.variation_period_hours * 60.0
    aft_center = params.afternoon_center_hour
    diurnal_hw = params.diurnal_half_width_hours
    epoch_doy = climate.epoch_day_of_year
    epoch_us = cal_clock.epoch_us
    w_mul = cal_clock.weather_rate
    day_params = %{epoch_us: epoch_us, game0: cal_clock.game0_us, rate: cal_clock.day_rate}

    # 预先缓存每段起点月，避免在千万次采样中重复计算。
    seg_months =
      for i <- 0..(n_segs - 1) do
        s = elem(track_t, i)
        WorldTime.month_of_minute(epoch_doy, s.start_minute)
      end
      |> List.to_tuple()

    init_idx = find_initial_seg_idx(track_t, 0, n_segs, begin_min + 5)
    acc0 = Tuple.duplicate(0.0, 12)

    {acc, _idx} =
      sim_loop(
        begin_min + 5,
        end_min,
        init_idx,
        track_t,
        seg_months,
        n_segs,
        regimes_t,
        climate.tables,
        k,
        hours_per_sample,
        in_var,
        var_period_min,
        aft_center,
        diurnal_hw,
        epoch_us,
        w_mul,
        day_params,
        acc0
      )

    Tuple.to_list(acc)
  end

  # ---- 内部模拟热循环 ----

  defp sim_loop(
         minute,
         end_min,
         idx,
         _track_t,
         _seg_months,
         _n_segs,
         _regimes_t,
         _tables_t,
         _k,
         _hps,
         _in_var,
         _var_period,
         _aft_center,
         _diurnal_hw,
         _epoch_us,
         _w_mul,
         _day_params,
         acc
       )
       when minute >= end_min do
    {acc, idx}
  end

  defp sim_loop(
         minute,
         end_min,
         idx,
         track_t,
         seg_months,
         n_segs,
         regimes_t,
         tables_t,
         k,
         hps,
         in_var,
         var_period,
         aft_center,
         diurnal_hw,
         epoch_us,
         w_mul,
         day_params,
         acc
       ) do
    idx = advance_seg_idx(track_t, idx, n_segs, minute)
    seg = elem(track_t, idx)
    start_m = elem(seg_months, idx)
    minute_f = minute * 1.0
    us = epoch_us + div(minute * 60_000_000, w_mul)
    hour = WorldTime.hour_of_day(us, day_params)

    cur_p =
      seg_precip(
        seg,
        start_m,
        regimes_t,
        tables_t,
        minute_f,
        hour,
        in_var,
        var_period,
        aft_center,
        diurnal_hw
      )

    elapsed = minute_f - seg.start_minute
    trans_in = elem(regimes_t, seg.regime).transition_in_minutes

    acc =
      if idx > 0 and elapsed < trans_in do
        w = smoothstep(0.0, trans_in * 1.0, elapsed)
        prev_seg = elem(track_t, idx - 1)
        prev_m = elem(seg_months, idx - 1)

        prev_p =
          seg_precip(
            prev_seg,
            prev_m,
            regimes_t,
            tables_t,
            minute_f,
            hour,
            in_var,
            var_period,
            aft_center,
            diurnal_hw
          )

        cur_mm = cur_p * w * k * hps
        prev_mm = prev_p * (1.0 - w) * k * hps

        # 注意：prev_m 与 start_m 相同时必须先累加 cur_mm 再基于新 acc 累加 prev_mm。
        acc = put_elem(acc, start_m, elem(acc, start_m) + cur_mm)
        put_elem(acc, prev_m, elem(acc, prev_m) + prev_mm)
      else
        mm = cur_p * k * hps
        put_elem(acc, start_m, elem(acc, start_m) + mm)
      end

    sim_loop(
      minute + 10,
      end_min,
      idx,
      track_t,
      seg_months,
      n_segs,
      regimes_t,
      tables_t,
      k,
      hps,
      in_var,
      var_period,
      aft_center,
      diurnal_hw,
      epoch_us,
      w_mul,
      day_params,
      acc
    )
  end

  defp seg_precip(
         seg,
         start_m,
         regimes_t,
         tables_t,
         minute_f,
         hour,
         in_var,
         var_period,
         aft_center,
         diurnal_hw
       ) do
    r = elem(regimes_t, seg.regime)
    b_p = r.begin.precipitation
    e_p = r.end.precipitation

    if b_p == 0.0 and e_p == 0.0 do
      0.0
    else
      t = clamp((minute_f - seg.start_minute) / seg.duration_minutes, 0.0, 1.0)
      base = b_p + (e_p - b_p) * t
      v = 1.0 + in_var * slow_noise(seg.variant, minute_f, var_period)

      afternoon =
        if r.precipitation_afternoon_share == 0.0 do
          1.0
        else
          1.0 - r.precipitation_afternoon_share +
            r.precipitation_afternoon_share * bump(hour, aft_center, diurnal_hw)
        end

      scale = elem(tables_t, start_m).precipitation_scale
      min(base * v * afternoon * scale, 10.0)
    end
  end

  defp find_initial_seg_idx(track_t, idx, n_segs, minute) do
    if idx + 1 < n_segs and elem(track_t, idx + 1).start_minute <= minute do
      find_initial_seg_idx(track_t, idx + 1, n_segs, minute)
    else
      idx
    end
  end

  defp advance_seg_idx(track_t, idx, n_segs, minute) do
    if idx + 1 < n_segs and elem(track_t, idx + 1).start_minute <= minute do
      advance_seg_idx(track_t, idx + 1, n_segs, minute)
    else
      idx
    end
  end

  # ---- Sekai 导入与校验 ----

  defp maybe_verify_filename(_path, _digest, false), do: :ok

  defp maybe_verify_filename(path, digest, true) do
    base = Path.basename(path)

    case Regex.run(~r/^site-climatology-([0-9a-f]{16})\.json$/, base) do
      [_, prefix] ->
        if String.starts_with?(digest, prefix) do
          :ok
        else
          {:error, {:blake3_filename_mismatch, prefix, String.slice(digest, 0, 16)}}
        end

      _ ->
        :ok
    end
  end

  defp validate_sekai_export(export) do
    schema = Map.get(export, "schema_version")
    months = Map.get(export, "months")
    caps = Map.get(export, "capabilities")

    cond do
      schema not in [1, 2] ->
        {:error, {:unsupported_sekai_schema_version, schema}}

      not is_list(months) or length(months) != 12 ->
        {:error, :invalid_sekai_months}

      not is_list(caps) ->
        {:error, :missing_sekai_capabilities}

      not is_map(Map.get(export, "source")) or not is_map(Map.get(export, "region")) ->
        {:error, :missing_sekai_metadata}

      true ->
        :ok
    end
  end

  defp map_sekai_to_raw(export, export_blake3, opts) do
    caps = Map.new(export["capabilities"], &{&1["id"], &1})
    months = export["months"]
    src = export["source"]
    region = export["region"]
    rho = region["heading_deg"] * 1.0

    eady_avail = cap_available?(caps["eady_growth_rate"])
    rh_avail = cap_available?(caps["relative_humidity"])

    with {:ok, r_list, warnings} <- compute_eady_ratios(months, eady_avail),
         {:ok, q_list} <- compute_precip_ratios(months) do
      fogs =
        Enum.map(months, fn m ->
          if rh_avail and is_number(m["relative_humidity"]),
            do: fog_permille(m["relative_humidity"]),
            else: 1000
        end)

      speeds =
        Enum.map(months, fn m ->
          [e, n] = m["near_surface_wind_en_m_s"]
          :math.sqrt(e * e + n * n) * @speed_from_vector_factor
        end)

      daily_speed = rymes_myers(speeds)

      if Enum.min(daily_speed) < 0.0 do
        {:error, :negative_daily_wind_speed}
      else
        diurnal = List.duplicate(@diurnal_range_author_c, 12)
        daily_temp = rymes_myers(Enum.map(months, &(&1["air_temperature_c"] * 1.0)))
        daily_dtr = rymes_myers(diurnal)

        daily_dir =
          months
          |> Enum.map(&canonical_heading(&1["steering_flow_toward_bearing_deg"], rho))
          |> daily_direction()

        tables =
          for i <- 0..11 do
            month_table(Enum.at(r_list, i), Enum.at(q_list, i), Enum.at(fogs, i))
          end

        clock =
          Weather.default_clock()
          |> Map.merge(Keyword.get(opts, :clock, %{}))
          |> then(fn c ->
            case Keyword.fetch(opts, :calendar_rate) do
              {:ok, rate} -> Map.put(c, :calendar_rate, rate)
              :error -> c
            end
          end)

        params = Keyword.get(opts, :params, Weather.default_params())
        years = Keyword.get(opts, :years, @default_years)
        ref_elev = get_in(region, ["elevation_m", "mean"]) || 0.0

        raw = %{
          schema_version: 1,
          generator_fingerprint: Weather.generator_fingerprint(),
          source: %{
            export_blake3: export_blake3,
            terrain_source: Map.get(src, "terrain_source", "formation"),
            world_seed: to_string(Map.get(src, "world_seed", "0")),
            surface_fingerprint: Map.get(src, "surface_fingerprint", ""),
            global_circulation_fingerprint: Map.get(src, "global_circulation_fingerprint", ""),
            build_result_hash: Map.get(src, "build_result_hash", ""),
            climate_profile: Map.get(src, "climate_profile", "unknown"),
            quality_profile: Map.get(src, "quality_profile", "unknown"),
            sekai_package_version: Map.get(src, "sekai_package_version", "")
          },
          region: %{
            anchor_cell: region["anchor_cell"] || 0,
            anchor_lat_deg: region["anchor_lat_deg"] * 1.0,
            anchor_lon_deg: region["anchor_lon_deg"] * 1.0,
            heading_deg: rho,
            scale: region["scale"] * 1.0,
            reference_elevation_m: ref_elev * 1.0
          },
          clock: clock,
          params: params,
          climate: %{
            epoch_day_of_year: @epoch_day_of_year,
            precipitation_mm_per_level_hour: @default_k,
            calibration_years: years,
            months:
              Enum.map(months, fn m ->
                %{
                  air_temperature_c: m["air_temperature_c"] * 1.0,
                  precipitation_mm_day: m["precipitation_mm_day"] * 1.0,
                  relative_humidity:
                    if(rh_avail and is_number(m["relative_humidity"]),
                      do: m["relative_humidity"] * 1.0,
                      else: 0.0
                    )
                }
              end),
            tables: tables,
            daily_temperature_c: daily_temp,
            daily_diurnal_range_c: daily_dtr,
            daily_wind_speed_mps: daily_speed,
            daily_wind_direction_deg: daily_dir
          }
        }

        {:ok, raw, warnings}
      end
    end
  end

  defp cap_available?(nil), do: false
  defp cap_available?(%{"availability" => "available"}), do: true
  defp cap_available?(%{"substitute" => s}) when not is_nil(s), do: true
  defp cap_available?(_), do: false

  defp compute_eady_ratios(_months, false), do: {:ok, List.duplicate(1.0, 12), []}

  defp compute_eady_ratios(months, true) do
    values = Enum.map(months, & &1["eady_growth_rate_per_day"])

    cond do
      not Enum.all?(values, &(is_number(&1) and &1 >= 0)) ->
        {:error, :invalid_eady_values}

      Enum.sum(values) <= 0.0 ->
        {:error, :non_positive_mean_eady}

      true ->
        mean = Enum.sum(values) / 12.0
        ratios = Enum.map(values, &(&1 / mean))

        # 核查 DiagnosticSeasonalV1 海岸切变是否触及 120 m/s 上限（Sekai / Opus 5.5 提示的护栏）。
        warnings =
          months
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {m, month_num} ->
            case m["wind_shear_en_m_s"] do
              [e, n] when is_number(e) and is_number(n) ->
                mag = :math.sqrt(e * e + n * n)

                if mag >= @coastal_shear_cap_mps do
                  [
                    "month #{month_num} wind_shear magnitude #{Float.round(mag, 2)} m/s approaches 120 m/s coastal cap"
                  ]
                else
                  []
                end

              _ ->
                []
            end
          end)

        {:ok, ratios, warnings}
    end
  end

  defp compute_precip_ratios(months) do
    values = Enum.map(months, & &1["precipitation_mm_day"])

    cond do
      not Enum.all?(values, &(is_number(&1) and &1 >= 0)) ->
        {:error, :invalid_precipitation_values}

      Enum.sum(values) <= 0.0 ->
        {:ok, List.duplicate(0.0, 12)}

      true ->
        mean = Enum.sum(values) / 12.0
        {:ok, Enum.map(values, &(&1 / mean))}
    end
  end

  defp apply_scales(config, scales) do
    updated_tables =
      config.climate.tables
      |> Tuple.to_list()
      |> Enum.zip(scales)
      |> Enum.map(fn {t, s} -> %{t | precipitation_scale: s} end)
      |> List.to_tuple()

    put_in(config, [:climate, :tables], updated_tables)
  end

  defp rm_loop(t, means, lengths) do
    u = rm_round(t, means, lengths)

    max_diff =
      Enum.zip(u, t)
      |> Enum.reduce(0.0, fn {a, b}, acc -> max(acc, abs(a - b)) end)

    if max_diff < @rm_tolerance, do: u, else: rm_loop(u, means, lengths)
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

  defp delta_angle(a, b), do: fmod_pos(b - a + 180.0, 360.0) - 180.0

  defp fmod_pos(x, period) do
    r = x - Float.floor(x / period) * period
    if r >= period or r < 0.0, do: 0.0, else: r
  end

  defp clamp(x, lo, _hi) when x < lo, do: lo
  defp clamp(x, _lo, hi) when x > hi, do: hi
  defp clamp(x, _lo, _hi), do: x
end
