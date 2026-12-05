defmodule MmoContracts.Weather.Calibration do
  @moduledoc """
  分类：只测试／离线作者工具模块（仅在 `:dev` 与 `:test` 编译，不进入生产 release）。
  将 Sekai 站点气候导出（`site-climatology-*.json`，schema v1/v2）映射为服务端权威
  `weather_climate.json`，并直接复用 `MmoContracts.Weather`（`extend/4`、`precipitation_level/6`、
  `smoothstep/3`）完成 200 年模拟降水标定（决策稿 D4）。
  """

  alias MmoContracts.Weather
  alias MmoContracts.Weather.Blake3
  alias MmoContracts.Weather.Config
  alias MmoContracts.Weather.RymesMyers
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

  @doc "Rymes–Myers (2001) 单轮三点循环平滑并逐月恢复均值（复用 `MmoContracts.Weather.RymesMyers.rm_round/3`）。"
  @spec rm_round([float()], [float()], [pos_integer()]) :: [float()]
  def rm_round(series, means, lengths \\ @month_days),
    do: RymesMyers.rm_round(series, means, lengths)

  @doc "Rymes–Myers (2001) 保均值逐日序列插值，迭代至最大变化 `< 1e-9`。"
  @spec rymes_myers([float()], [pos_integer()]) :: [float()]
  def rymes_myers(means, lengths \\ @month_days) do
    RymesMyers.compute_series(means, lengths, @rm_tolerance)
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
    years = Keyword.get(opts, :years, @default_years)
    k_opt = Keyword.get(opts, :k, @default_k)

    with :ok <- validate_years(years),
         :ok <- validate_k_opt(k_opt),
         {:ok, ordered_months} <- validate_sekai_export(export),
         {:ok, base_raw, warnings} <-
           map_sekai_to_raw(export, ordered_months, export_blake3, opts),
         {:ok, uncalibrated} <- Weather.validate_config(base_raw) do
      # k 仅在线性终步乘入（不进包络 min(..., 10.0)），因此无论 :auto 还是固定 k，全量模拟只需跑一轮！
      unit_cfg = put_in(uncalibrated, [:climate, :precipitation_mm_per_level_hour], 1.0)
      {unit_scales, unit_totals} = calibrate_scales(unit_cfg, years)

      {k_used, scales, sim_totals} =
        case k_opt do
          :auto ->
            pinned_k = Enum.max(unit_scales)
            pinned_k = if pinned_k > 0.0, do: pinned_k, else: 1.0

            {pinned_k, Enum.map(unit_scales, &(&1 / pinned_k)),
             Enum.map(unit_totals, &(&1 * pinned_k))}

          k ->
            kf = k * 1.0
            {kf, Enum.map(unit_scales, &(&1 / kf)), Enum.map(unit_totals, &(&1 * kf))}
        end

      final_config =
        uncalibrated
        |> put_in([:climate, :precipitation_mm_per_level_hour], k_used)
        |> apply_scales(scales)

      cal_warnings = calibration_warnings(final_config, scales, sim_totals)

      report = %{
        export_blake3: export_blake3,
        generator_fingerprint: Weather.generator_fingerprint(),
        climate_profile: final_config.source.climate_profile,
        k: k_used,
        calibration_years: years,
        scales: scales,
        simulated_start_month_mm_at_scale_1: sim_totals,
        warnings: warnings ++ cal_warnings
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
  直接复用 `MmoContracts.Weather.precipitation_level/6` 与 `smoothstep/3`，避免与运行时双份公式漂移。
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

    seg_months =
      for i <- 0..(n_segs - 1) do
        s = elem(track_t, i)
        WorldTime.month_of_minute(climate.epoch_day_of_year, s.start_minute)
      end
      |> List.to_tuple()

    ctx = %{
      end_min: end_min,
      track_t: track_t,
      seg_months: seg_months,
      n_segs: n_segs,
      params: params,
      regimes_t: List.to_tuple(params.regimes),
      tables_t: climate.tables,
      k_hps: climate.precipitation_mm_per_level_hour * (10.0 / 60.0),
      epoch_us: cal_clock.epoch_us,
      w_mul: cal_clock.weather_rate,
      day_params: %{
        epoch_us: cal_clock.epoch_us,
        game0: cal_clock.game0_us,
        day_duration_s: cal_clock.day_duration_s
      }
    }

    init_idx = advance_seg_idx(track_t, 0, n_segs, begin_min + 5)
    {acc, _idx} = sim_loop(begin_min + 5, init_idx, ctx, Tuple.duplicate(0.0, 12))
    Tuple.to_list(acc)
  end

  # ---- 内部模拟热循环（单一不可变 ctx，直接复用 Weather.precipitation_level/6） ----

  defp sim_loop(minute, idx, %{end_min: end_min}, acc) when minute >= end_min, do: {acc, idx}

  defp sim_loop(minute, idx, ctx, acc) do
    idx = advance_seg_idx(ctx.track_t, idx, ctx.n_segs, minute)
    seg = elem(ctx.track_t, idx)
    start_m = elem(ctx.seg_months, idx)
    minute_f = minute * 1.0
    us = ctx.epoch_us + div(minute * 60_000_000, ctx.w_mul)
    hour = WorldTime.hour_of_day(us, ctx.day_params)

    cur_r = elem(ctx.regimes_t, seg.regime)
    cur_scale = elem(ctx.tables_t, start_m).precipitation_scale
    cur_p = Weather.precipitation_level(ctx.params, cur_r, cur_scale, seg, minute_f, hour)

    elapsed = minute_f - seg.start_minute
    trans_in = cur_r.transition_in_minutes

    acc =
      if idx > 0 and elapsed < trans_in do
        alpha = Weather.smoothstep(0.0, trans_in * 1.0, elapsed)
        prev_seg = elem(ctx.track_t, idx - 1)
        prev_m = elem(ctx.seg_months, idx - 1)
        prev_r = elem(ctx.regimes_t, prev_seg.regime)
        prev_scale = elem(ctx.tables_t, prev_m).precipitation_scale

        prev_p =
          Weather.precipitation_level(ctx.params, prev_r, prev_scale, prev_seg, minute_f, hour)

        acc = put_elem(acc, start_m, elem(acc, start_m) + alpha * cur_p * ctx.k_hps)
        put_elem(acc, prev_m, elem(acc, prev_m) + (1.0 - alpha) * prev_p * ctx.k_hps)
      else
        put_elem(acc, start_m, elem(acc, start_m) + cur_p * ctx.k_hps)
      end

    sim_loop(minute + 10, idx, ctx, acc)
  end

  defp advance_seg_idx(track_t, idx, n_segs, minute) do
    if idx + 1 < n_segs and elem(track_t, idx + 1).start_minute <= minute do
      advance_seg_idx(track_t, idx + 1, n_segs, minute)
    else
      idx
    end
  end

  # ---- 标定诊断与 Sekai 校验 ----

  defp validate_years(y) when is_integer(y) and y > 0, do: :ok
  defp validate_years(y), do: {:error, {:invalid_years, y}}

  defp validate_k_opt(:auto), do: :ok
  defp validate_k_opt(k) when is_number(k) and k > 0, do: :ok
  defp validate_k_opt(k), do: {:error, {:invalid_k, k}}

  defp calibration_warnings(config, scales, sim_totals) do
    max_raw_level = 7.0 * (1.0 + config.params.in_segment_variation)
    sat_threshold = 10.0 / max_raw_level

    Enum.zip([1..12, config.climate.months, scales, sim_totals])
    |> Enum.flat_map(fn {month_num, m, scale, sim_mm} ->
      cond do
        m.precipitation_mm_day > 0.0 and sim_mm <= 0.0 ->
          [
            "month #{month_num} target #{m.precipitation_mm_day} mm/day has 0 simulated precipitation (scale=0)"
          ]

        scale > sat_threshold ->
          [
            "month #{month_num} precipitation_scale=#{Float.round(scale, 4)} exceeds linear cap #{Float.round(sat_threshold, 3)} (10.0 level ceiling); consider --auto-k"
          ]

        true ->
          []
      end
    end)
  end

  defp maybe_verify_filename(_path, _digest, false), do: :ok

  defp maybe_verify_filename(path, digest, true) do
    base = Path.basename(path)

    case Regex.run(~r/^site-climatology-([0-9a-f]{16})\.json$/, base) do
      [_, prefix] ->
        if String.starts_with?(digest, prefix),
          do: :ok,
          else: {:error, {:blake3_filename_mismatch, prefix, String.slice(digest, 0, 16)}}

      _ ->
        :ok
    end
  end

  defp validate_sekai_export(export) do
    schema = Map.get(export, "schema_version")
    months = Map.get(export, "months")
    caps = Map.get(export, "capabilities")
    src = Map.get(export, "source")
    region = Map.get(export, "region")

    cond do
      schema not in [1, 2, 3] ->
        {:error, {:unsupported_sekai_schema_version, schema}}

      not is_list(months) or length(months) != 12 ->
        {:error, :invalid_sekai_months}

      not is_list(caps) ->
        {:error, :missing_sekai_capabilities}

      not is_map(src) or not is_map(region) ->
        {:error, :missing_sekai_metadata}

      true ->
        order_and_validate_months(months)
    end
  end

  # 校验 Sekai 月份表覆盖唯一 1..12 月并按月排序，防止乱序导出悄悄交换季节。
  defp order_and_validate_months(months) do
    if Enum.all?(months, &(is_map(&1) and is_integer(&1["month"]) and &1["month"] in 1..12)) do
      sorted = Enum.sort_by(months, & &1["month"])

      if Enum.map(sorted, & &1["month"]) == Enum.to_list(1..12) do
        {:ok, sorted}
      else
        {:error, :duplicate_or_missing_sekai_month}
      end
    else
      {:error, :invalid_sekai_month_index}
    end
  end

  defp map_sekai_to_raw(export, months, export_blake3, opts) do
    caps = Map.new(export["capabilities"], &{&1["id"], &1})
    src = export["source"]
    region = export["region"]
    eady_avail = cap_available?(caps["eady_growth_rate"])
    rh_avail = cap_available?(caps["relative_humidity"])

    with {:ok, rho} <- req_num(region, "heading_deg"),
         {:ok, lat} <- req_num(region, "anchor_lat_deg"),
         {:ok, lon} <- req_num(region, "anchor_lon_deg"),
         {:ok, scale} <- req_num(region, "scale"),
         {:ok, ref_elev} <- extract_reference_elevation(region),
         {:ok, r_list, eady_warnings} <- compute_eady_ratios(months, eady_avail),
         {:ok, q_list} <- compute_precip_ratios(months),
         {:ok, speeds} <- extract_wind_speeds(months),
         {:ok, temps} <- extract_month_numbers(months, "air_temperature_c"),
         {:ok, bearings} <- extract_month_numbers(months, "steering_flow_toward_bearing_deg"),
         {:ok, rhs, rh_warnings} <- extract_relative_humidity(months, rh_avail),
         {:ok, spatial, grid_warnings} <-
           build_spatial_section(export, ref_elev, rho, rh_avail, opts),
         daily_speed = rymes_myers(speeds),
         true <- Enum.min(daily_speed) >= 0.0 || {:error, :negative_daily_wind_speed} do
      fogs =
        if rh_avail,
          do: Enum.map(rhs, &fog_permille/1),
          else: List.duplicate(1000, 12)

      daily_temp = rymes_myers(temps)
      daily_dtr = rymes_myers(List.duplicate(@diurnal_range_author_c, 12))
      daily_dir = bearings |> Enum.map(&canonical_heading(&1, rho)) |> daily_direction()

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

      schema_version = if spatial.enabled or spatial.grid != nil, do: 2, else: 1

      raw = %{
        schema_version: schema_version,
        generator_fingerprint: Weather.generator_fingerprint(),
        source: %{
          export_blake3: export_blake3,
          terrain_source: to_string(Map.get(src, "terrain_source") || "formation"),
          world_seed: to_string(Map.get(src, "world_seed") || "0"),
          surface_fingerprint: to_string(Map.get(src, "surface_fingerprint") || ""),
          global_circulation_fingerprint:
            to_string(Map.get(src, "global_circulation_fingerprint") || ""),
          build_result_hash: to_string(Map.get(src, "build_result_hash") || ""),
          climate_profile: to_string(Map.get(src, "climate_profile") || "c2_layered_v1"),
          quality_profile: to_string(Map.get(src, "quality_profile") || "standard"),
          sekai_package_version: to_string(Map.get(src, "sekai_package_version") || "")
        },
        region: %{
          anchor_cell: Map.get(region, "anchor_cell", 0),
          anchor_lat_deg: lat,
          anchor_lon_deg: lon,
          heading_deg: rho,
          scale: scale,
          reference_elevation_m: ref_elev
        },
        clock: clock,
        params: params,
        spatial: spatial,
        climate: %{
          epoch_day_of_year: @epoch_day_of_year,
          precipitation_mm_per_level_hour: @default_k,
          calibration_years: years,
          months:
            Enum.zip([months, rhs])
            |> Enum.map(fn {m, rh} ->
              %{
                air_temperature_c: m["air_temperature_c"] * 1.0,
                precipitation_mm_day: m["precipitation_mm_day"] * 1.0,
                relative_humidity: rh
              }
            end),
          tables: tables,
          daily_temperature_c: daily_temp,
          daily_diurnal_range_c: daily_dtr,
          daily_wind_speed_mps: daily_speed,
          daily_wind_direction_deg: daily_dir
        }
      }

      {:ok, raw, eady_warnings ++ rh_warnings ++ grid_warnings}
    else
      {:error, _} = err -> err
    end
  end

  # ---- Sekai v3 规则空间网格映射（高程去趋势折算至公共参考面 h_ref + 正交矢量风） ----

  defp build_spatial_section(export, ref_elev, rho, rh_avail, opts) do
    raw_grid = Map.get(export, "spatial_grid")
    spatial_opt = Keyword.get(opts, :spatial)

    base_spatial =
      cond do
        spatial_opt == false ->
          Config.disabled_spatial()

        is_map(spatial_opt) ->
          Map.merge(Config.default_spatial(), spatial_opt)

        raw_grid != nil ->
          Config.default_spatial()

        Keyword.has_key?(opts, :world_reference_y_m) or Keyword.has_key?(opts, :vertical_scale) or
            Keyword.has_key?(opts, :lapse_rate_c_per_m) ->
          Config.default_spatial()

        true ->
          Config.disabled_spatial()
      end
      |> maybe_put_spatial(opts, :world_reference_y_m)
      |> maybe_put_spatial(opts, :vertical_scale)
      |> maybe_put_spatial(opts, :lapse_rate_c_per_m)

    case raw_grid do
      nil ->
        {:ok, base_spatial, []}

      grid_map when is_map(grid_map) ->
        lapse =
          case Map.get(grid_map, "lapse_rate_c_per_m") do
            v when is_number(v) and v >= 0.0 and v <= 0.02 -> v * 1.0
            _ -> base_spatial.lapse_rate_c_per_m
          end

        with {:ok, mapped_grid, warnings} <-
               map_sekai_spatial_grid(grid_map, ref_elev, rho, rh_avail, lapse) do
          {:ok, %{base_spatial | enabled: true, lapse_rate_c_per_m: lapse, grid: mapped_grid},
           warnings}
        end

      _ ->
        {:error, :invalid_sekai_spatial_grid}
    end
  end

  defp maybe_put_spatial(map, opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, val} -> Map.put(map, key, val)
      :error -> map
    end
  end

  defp map_sekai_spatial_grid(grid, ref_elev, rho, rh_avail, lapse_rate) do
    nx = Map.get(grid, "nx")
    nz = Map.get(grid, "nz")
    nodes = Map.get(grid, "nodes")

    with true <- (is_integer(nx) and nx >= 2 and is_integer(nz) and nz >= 2) || {:error, :invalid_grid_dims},
         {:ok, min_x} <- req_num(grid, "min_x_m"),
         {:ok, max_x} <- req_num(grid, "max_x_m"),
         {:ok, min_z} <- req_num(grid, "min_z_m"),
         {:ok, max_z} <- req_num(grid, "max_z_m"),
         true <- (is_list(nodes) and length(nodes) == nx * nz) || {:error, :invalid_grid_nodes_count},
         {:ok, mapped_nodes, warnings} <-
           map_sekai_grid_nodes(nodes, ref_elev, rho, rh_avail, lapse_rate) do
      {:ok,
       %{
         nx: nx,
         nz: nz,
         min_x_m: min_x,
         max_x_m: max_x,
         min_z_m: min_z,
         max_z_m: max_z,
         nodes: mapped_nodes
       }, warnings}
    else
      {:error, _} = err -> err
    end
  end

  defp map_sekai_grid_nodes(nodes, ref_elev, rho, rh_avail, lapse_rate) do
    nodes
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], []}, fn {node, idx}, {:ok, acc, warns} ->
      case map_one_sekai_grid_node(node, ref_elev, rho, rh_avail, lapse_rate) do
        {:ok, mapped, node_warns} -> {:cont, {:ok, [mapped | acc], node_warns ++ warns}}
        {:error, reason} -> {:halt, {:error, {:invalid_sekai_grid_node, idx, reason}}}
      end
    end)
    |> case do
      {:ok, rev_nodes, rev_warns} -> {:ok, Enum.reverse(rev_nodes), Enum.reverse(rev_warns)}
      err -> err
    end
  end

  defp map_one_sekai_grid_node(node, ref_elev, rho, rh_avail, lapse_rate) when is_map(node) do
    with {:ok, elev} <- req_num(node, "elevation_m"),
         months when is_list(months) and length(months) == 12 <- Map.get(node, "months"),
         {:ok, ordered} <- order_and_validate_months(months),
         {:ok, raw_temps} <- extract_month_numbers(ordered, "air_temperature_c"),
         {:ok, precips} <- extract_month_numbers(ordered, "precipitation_mm_day"),
         {:ok, rhs, rh_warns} <- extract_relative_humidity(ordered, rh_avail),
         {:ok, speeds} <- extract_wind_speeds(ordered),
         {:ok, bearings} <- extract_month_numbers(ordered, "steering_flow_toward_bearing_deg") do
      # Liston & Elder (2006) MicroMet §2a：先将节点月均气温折算至公共参考海拔 h_ref，消除与垂向递减的重复计数。
      elev_shift = lapse_rate * (elev - ref_elev)
      temps_ref = Enum.map(raw_temps, &clamp(&1 + elev_shift, -100.0, 100.0))

      {uxs, uzs} =
        Enum.zip(speeds, bearings)
        |> Enum.map(fn {spd, brg} ->
          phi = canonical_heading(brg, rho) * :math.pi() / 180.0
          {spd * :math.cos(phi), spd * :math.sin(phi)}
        end)
        |> Enum.unzip()

      {:ok,
       %{
         elevation_m: elev,
         month_temp_ref_c: temps_ref,
         month_precip_mm_day: Enum.map(precips, &max(&1, 0.0)),
         month_rh: rhs,
         month_wind_ux_mps: uxs,
         month_wind_uz_mps: uzs,
         month_dtr_c: List.duplicate(@diurnal_range_author_c, 12)
       }, rh_warns}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_grid_node_months}
    end
  end

  defp map_one_sekai_grid_node(_, _, _, _, _), do: {:error, :not_a_map}

  defp req_num(map, key) do
    case Map.get(map, key) do
      v when is_number(v) -> {:ok, v * 1.0}
      _ -> {:error, {:missing_or_invalid_number, key}}
    end
  end

  defp extract_reference_elevation(region) do
    case get_in(region, ["elevation_m", "mean"]) do
      v when is_number(v) -> {:ok, v * 1.0}
      nil -> {:ok, 0.0}
      other -> {:error, {:invalid_reference_elevation_m, other}}
    end
  end

  defp extract_wind_speeds(months) do
    if Enum.all?(months, fn m ->
         match?([e, n] when is_number(e) and is_number(n), m["near_surface_wind_en_m_s"])
       end) do
      {:ok,
       Enum.map(months, fn %{"near_surface_wind_en_m_s" => [e, n]} ->
         :math.sqrt(e * e + n * n) * @speed_from_vector_factor
       end)}
    else
      {:error, :invalid_near_surface_wind_en_m_s}
    end
  end

  defp extract_month_numbers(months, key) do
    if Enum.all?(months, &is_number(&1[key])) do
      {:ok, Enum.map(months, &(&1[key] * 1.0))}
    else
      {:error, {:invalid_month_field, key}}
    end
  end

  # Sekai 相对湿度能力可用时要求 12 月全有合法数值（饱和微超 1.0 如青岚 1.042 显式钳位并记告警）；
  # 不可用时记告警并以中性 0.5 占位而非伪造极干 0.0。
  defp extract_relative_humidity(_months, false),
    do:
      {:ok, List.duplicate(0.5, 12),
       ["relative_humidity capability unavailable; using neutral 0.5 placeholder"]}

  defp extract_relative_humidity(months, true) do
    if Enum.all?(
         months,
         &(is_number(&1["relative_humidity"]) and &1["relative_humidity"] >= 0.0 and
             &1["relative_humidity"] <= 1.5)
       ) do
      {rhs, warnings} =
        months
        |> Enum.map_reduce([], fn m, warn_acc ->
          raw_rh = m["relative_humidity"] * 1.0

          if raw_rh > 1.0 do
            {1.0, ["month #{m["month"]} relative_humidity=#{raw_rh} clamped to 1.0" | warn_acc]}
          else
            {raw_rh, warn_acc}
          end
        end)

      {:ok, rhs, Enum.reverse(warnings)}
    else
      {:error, :invalid_relative_humidity}
    end
  end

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

        warnings =
          Enum.flat_map(months, fn m ->
            case m["wind_shear_en_m_s"] do
              [e, n] when is_number(e) and is_number(n) ->
                mag = :math.sqrt(e * e + n * n)

                if mag >= @coastal_shear_cap_mps do
                  [
                    "month #{m["month"]} wind_shear magnitude #{Float.round(mag, 2)} m/s approaches 120 m/s coastal cap"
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

  defp delta_angle(a, b), do: fmod_pos(b - a + 180.0, 360.0) - 180.0

  defp fmod_pos(x, period) do
    r = x - Float.floor(x / period) * period
    if r >= period or r < 0.0, do: 0.0, else: r
  end

  defp clamp(x, lo, _hi) when x < lo, do: lo
  defp clamp(x, _lo, hi) when x > hi, do: hi
  defp clamp(x, _lo, _hi), do: x
end
