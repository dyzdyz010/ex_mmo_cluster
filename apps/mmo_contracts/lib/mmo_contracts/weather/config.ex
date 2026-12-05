defmodule MmoContracts.Weather.Config do
  @moduledoc """
  分类：全局系统功能（权威天气配置信任边界一次校验与序列化）。

  在配置进入运行时可信链路前完成一次严格校验，不合法即显式返回 `{:error, reason}`、不静默兜底：
  - 校验 `schema_version` 与 `generator_fingerprint`；
  - 校验时钟参数满足线协议位宽（`:i64`、`:u32`）与公历可表示年份；
  - 联合校验 `daily_temperature_c ± 0.5 * daily_diurnal_range_c ∈ [-100.0, 100.0]`，确保运行时产出永远满足线协议边界；
  - 校验周期与融雪半宽 `>= 0.01`（对齐 C++ `ClampMin="0.01"`），杜绝次正规浮点溢出。
  """

  import Bitwise

  alias MmoContracts.Weather
  alias MmoContracts.Weather.RymesMyers

  @u64_mask 0xFFFFFFFFFFFFFFFF
  @u32_max 4_294_967_295
  # 落在 DateTime.from_unix! 安全公历年份范围（1970..4000 年）内且远小于 :i64 极值。
  @epoch_min_us 0
  @epoch_max_us 64_060_588_800_000_000
  @day_us 86_400_000_000
  @days_per_year 365
  @regime_count 7
  @max_grid_dim 65
  @default_lapse_rate_c_per_m 0.0065
  @default_wind_elevation_gain_per_km 0.20
  @default_precip_elevation_chi_per_km 0.20
  @default_cloud_rh_gain 0.60
  @default_dust_aridity_gain 0.45

  @doc "默认空间气候参数（U.S. Standard Atmosphere 1976 递减率与 Liston & Elder 2006 MicroMet 参数）。"
  @spec default_spatial() :: map()
  def default_spatial do
    %{
      enabled: true,
      world_reference_y_m: 0.0,
      vertical_scale: 1.0,
      lapse_rate_c_per_m: @default_lapse_rate_c_per_m,
      wind_elevation_gain_per_km: @default_wind_elevation_gain_per_km,
      precip_elevation_chi_per_km: @default_precip_elevation_chi_per_km,
      cloud_rh_gain: @default_cloud_rh_gain,
      dust_aridity_gain: @default_dust_aridity_gain,
      grid: nil
    }
  end

  @doc "关闭空间调制时的零偏移配置（用于向下兼容 schema_version = 1 单站点配置）。"
  @spec disabled_spatial() :: map()
  def disabled_spatial do
    %{
      enabled: false,
      world_reference_y_m: 0.0,
      vertical_scale: 1.0,
      lapse_rate_c_per_m: 0.0,
      wind_elevation_gain_per_km: 0.0,
      precip_elevation_chi_per_km: 0.0,
      cloud_rh_gain: 0.0,
      dust_aridity_gain: 0.0,
      grid: nil
    }
  end

  @doc "从 JSON 字符串加载并一次校验 `weather_climate.json`。"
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

  @doc "将已校验配置序列化为格式化 JSON（启用空间配置或携带网格时输出 schema_version = 2，否则输出 1）。"
  @spec to_json(map()) :: {:ok, binary()} | {:error, term()}
  def to_json(config) when is_map(config) do
    spatial = Map.get(config, :spatial, disabled_spatial())
    schema_v = if spatial.enabled or spatial.grid != nil, do: 2, else: 1

    base = %{
      "schema_version" => schema_v,
      "generator_fingerprint" => config.generator_fingerprint,
      "source" => serialize_source(config.source),
      "region" => serialize_region(config.region),
      "clock" => serialize_clock(config.clock),
      "params" => serialize_params(config.params),
      "climate" => serialize_climate(config.climate)
    }

    payload =
      if schema_v == 2 do
        Map.put(base, "spatial", serialize_spatial(spatial))
      else
        base
      end

    Jason.encode(payload, pretty: true)
  end

  @doc """
  信任边界一次校验并构造类型化不可变天气配置（字符串键或原子键输入均可，对已构造元组幂等）。
  校验失败返回 `{:error, reason}`，不静默兜底。
  """
  @spec validate_config(map()) :: {:ok, map()} | {:error, term()}
  def validate_config(raw) when is_map(raw) do
    fp = Weather.generator_fingerprint()

    with {:ok, schema_v} <- check_schema_version(fetch_any(raw, "schema_version")),
         :ok <- check_generator_fingerprint(fetch_any(raw, "generator_fingerprint"), fp),
         {:ok, source} <- validate_source(fetch_any(raw, "source")),
         {:ok, region} <- validate_region(fetch_any(raw, "region")),
         {:ok, clock} <- validate_clock(fetch_any(raw, "clock")),
         {:ok, params} <- validate_params(fetch_any(raw, "params")),
         {:ok, spatial} <- validate_spatial(fetch_any(raw, "spatial"), schema_v),
         {:ok, climate} <- validate_climate(fetch_any(raw, "climate"), region, spatial) do
      {:ok,
       %{
         schema_version: schema_v,
         generator_fingerprint: fp,
         source: source,
         region: region,
         clock: clock,
         params: params,
         spatial: spatial,
         climate: climate
       }}
    end
  end

  def validate_config(_), do: {:error, :invalid_config}

  @doc "校验时钟配置（供配置加载与运行期 Test-only 倍率覆盖共用同一校验入口）。"
  @spec validate_clock(map()) :: {:ok, map()} | {:error, term()}
  def validate_clock(clk) when is_map(clk) do
    with {:ok, epoch_us} <- req_int_range(clk, "epoch_us", @epoch_min_us, @epoch_max_us),
         {:ok, game0_us} <- req_int_range(clk, "game0_us", 0, @day_us - 1),
         {:ok, day_duration_s} <- req_int_range(clk, "day_duration_s", 1, @u32_max),
         {:ok, weather_rate} <- req_int_range(clk, "weather_rate", 1, @u32_max),
         {:ok, calendar_rate} <- req_int_range(clk, "calendar_rate", 0, @u32_max),
         {:ok, seed} <- req_int(clk, "seed") do
      {:ok,
       %{
         epoch_us: epoch_us,
         game0_us: game0_us,
         day_duration_s: day_duration_s,
         weather_rate: weather_rate,
         calendar_rate: calendar_rate,
         seed: seed &&& @u64_mask
       }}
    end
  end

  def validate_clock(_), do: {:error, :invalid_clock}

  # ---- 内部校验实现 ----

  defp check_schema_version(1), do: {:ok, 1}
  defp check_schema_version(2), do: {:ok, 2}
  defp check_schema_version(v), do: {:error, {:unsupported_schema_version, v}}

  defp check_generator_fingerprint(fp, fp), do: :ok

  defp check_generator_fingerprint(fp, expected),
    do: {:error, {:generator_fingerprint_mismatch, fp, expected}}

  defp validate_source(src) when is_map(src) do
    with {:ok, blake3} <- req_non_empty_string(src, "export_blake3"),
         {:ok, terrain} <- req_non_empty_string(src, "terrain_source"),
         {:ok, world_seed} <- req_string_or_int(src, "world_seed"),
         {:ok, surface_fp} <- req_string(src, "surface_fingerprint"),
         {:ok, circ_fp} <- req_string(src, "global_circulation_fingerprint"),
         {:ok, build_hash} <- req_string(src, "build_result_hash"),
         {:ok, climate_profile} <- req_non_empty_string(src, "climate_profile"),
         {:ok, quality_profile} <- req_non_empty_string(src, "quality_profile"),
         {:ok, pkg_ver} <- req_string(src, "sekai_package_version") do
      {:ok,
       %{
         export_blake3: blake3,
         terrain_source: terrain,
         world_seed: world_seed,
         surface_fingerprint: surface_fp,
         global_circulation_fingerprint: circ_fp,
         build_result_hash: build_hash,
         climate_profile: climate_profile,
         quality_profile: quality_profile,
         sekai_package_version: pkg_ver
       }}
    end
  end

  defp validate_source(_), do: {:error, :invalid_source}

  defp validate_region(reg) when is_map(reg) do
    with {:ok, anchor_cell} <- req_int(reg, "anchor_cell"),
         {:ok, lat} <- req_float(reg, "anchor_lat_deg", -90.0, 90.0),
         {:ok, lon} <- req_float(reg, "anchor_lon_deg", -180.0, 180.0),
         {:ok, heading} <- req_float(reg, "heading_deg", -360.0, 360.0),
         {:ok, scale} <- req_pos_float(reg, "scale"),
         {:ok, ref_elev} <- req_float(reg, "reference_elevation_m", -12_000.0, 20_000.0) do
      {:ok,
       %{
         anchor_cell: anchor_cell,
         anchor_lat_deg: lat,
         anchor_lon_deg: lon,
         heading_deg: heading,
         scale: scale,
         reference_elevation_m: ref_elev
       }}
    end
  end

  defp validate_region(_), do: {:error, :invalid_region}

  defp validate_params(p) when is_map(p) do
    with {:ok, meander_amp} <- req_float(p, "wind_meander_amplitude_deg", 0.0, 180.0),
         {:ok, meander_period} <- req_float(p, "wind_meander_period_hours", 0.01, 10_000.0),
         {:ok, variation} <- req_float(p, "in_segment_variation", 0.0, 1.0),
         {:ok, var_period} <- req_float(p, "variation_period_hours", 0.01, 10_000.0),
         {:ok, snow_t} <- req_float(p, "snow_threshold_c", -50.0, 50.0),
         {:ok, snow_w} <- req_float(p, "snow_blend_half_width_c", 0.01, 50.0),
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
         {:ok, speed_f} <- req_float(e, "wind_speed_factor", 0.0, 20.0),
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

  defp validate_spatial(nil, 1), do: {:ok, disabled_spatial()}
  defp validate_spatial(nil, 2), do: {:ok, default_spatial()}

  defp validate_spatial(sp, _schema_v) when is_map(sp) do
    with {:ok, enabled} <- opt_bool(sp, "enabled", true),
         {:ok, ref_y} <- opt_float(sp, "world_reference_y_m", -10_000.0, 20_000.0, 0.0),
         {:ok, v_scale} <- opt_pos_float(sp, "vertical_scale", 20.0, 1.0),
         {:ok, lapse} <-
           opt_float(sp, "lapse_rate_c_per_m", 0.0, 0.02, @default_lapse_rate_c_per_m),
         {:ok, wind_gain} <-
           opt_float(
             sp,
             "wind_elevation_gain_per_km",
             0.0,
             2.0,
             @default_wind_elevation_gain_per_km
           ),
         {:ok, precip_chi} <-
           opt_float(
             sp,
             "precip_elevation_chi_per_km",
             0.0,
             0.5,
             @default_precip_elevation_chi_per_km
           ),
         {:ok, cloud_gain} <- opt_float(sp, "cloud_rh_gain", 0.0, 2.0, @default_cloud_rh_gain),
         {:ok, dust_gain} <-
           opt_float(sp, "dust_aridity_gain", 0.0, 1.0, @default_dust_aridity_gain),
         {:ok, grid} <- validate_spatial_grid(fetch_any(sp, "grid")) do
      {:ok,
       %{
         enabled: enabled,
         world_reference_y_m: ref_y,
         vertical_scale: v_scale,
         lapse_rate_c_per_m: lapse,
         wind_elevation_gain_per_km: wind_gain,
         precip_elevation_chi_per_km: precip_chi,
         cloud_rh_gain: cloud_gain,
         dust_aridity_gain: dust_gain,
         grid: grid
       }}
    end
  end

  defp validate_spatial(_, _), do: {:error, :invalid_spatial}

  defp validate_spatial_grid(nil), do: {:ok, nil}

  defp validate_spatial_grid(g) when is_map(g) do
    with {:ok, nx} <- req_int_range(g, "nx", 2, @max_grid_dim),
         {:ok, nz} <- req_int_range(g, "nz", 2, @max_grid_dim),
         {:ok, min_x} <- req_float(g, "min_x_m", -10_000_000.0, 10_000_000.0),
         {:ok, max_x} <- req_float(g, "max_x_m", -10_000_000.0, 10_000_000.0),
         true <- max_x > min_x || {:error, :invalid_grid_x_bounds},
         {:ok, min_z} <- req_float(g, "min_z_m", -10_000_000.0, 10_000_000.0),
         {:ok, max_z} <- req_float(g, "max_z_m", -10_000_000.0, 10_000_000.0),
         true <- max_z > min_z || {:error, :invalid_grid_z_bounds},
         {:ok, nodes} <- validate_grid_nodes(fetch_any(g, "nodes"), nx * nz) do
      {:ok,
       %{
         nx: nx,
         nz: nz,
         min_x_m: min_x,
         max_x_m: max_x,
         min_z_m: min_z,
         max_z_m: max_z,
         nodes: List.to_tuple(nodes)
       }}
    else
      {:error, _} = err -> err
    end
  end

  defp validate_spatial_grid(_), do: {:error, :invalid_spatial_grid}

  defp validate_grid_nodes(tuple, expected) when is_tuple(tuple),
    do: validate_grid_nodes(Tuple.to_list(tuple), expected)

  defp validate_grid_nodes(list, expected) when is_list(list) and length(list) == expected do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {node, idx}, {:ok, acc} ->
      case validate_one_grid_node(node) do
        {:ok, valid} -> {:cont, {:ok, [valid | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_grid_node, idx, reason}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp validate_grid_nodes(_, _), do: {:error, :invalid_grid_nodes_count}

  defp validate_one_grid_node(n) when is_map(n) do
    with {:ok, elev} <- req_float(n, "elevation_m", -12_000.0, 20_000.0),
         {:ok, t_ref} <- req_float_series(n, "month_temp_ref_c", 12, -100.0, 100.0),
         {:ok, precip} <- req_float_series(n, "month_precip_mm_day", 12, 0.0, 10_000.0),
         {:ok, rh} <- req_float_series(n, "month_rh", 12, 0.0, 1.0),
         {:ok, ux} <- req_float_series(n, "month_wind_ux_mps", 12, -150.0, 150.0),
         {:ok, uz} <- req_float_series(n, "month_wind_uz_mps", 12, -150.0, 150.0),
         {:ok, dtr} <- opt_float_series(n, "month_dtr_c", 12, 0.0, 60.0, List.duplicate(10.0, 12)) do
      t_tuple = List.to_tuple(t_ref)

      {:ok,
       %{
         elevation_m: elev,
         month_temp_ref_c: t_tuple,
         daily_temp_min_ref_c: RymesMyers.min_daily(t_tuple),
         month_precip_mm_day: List.to_tuple(precip),
         month_rh: List.to_tuple(rh),
         month_wind_ux_mps: List.to_tuple(ux),
         month_wind_uz_mps: List.to_tuple(uz),
         month_dtr_c: List.to_tuple(dtr)
       }}
    end
  end

  defp validate_one_grid_node(_), do: {:error, :not_a_map}

  defp validate_climate(cl, region, spatial) when is_map(cl) do
    with {:ok, epoch_doy} <- req_int_range(cl, "epoch_day_of_year", 0, 364),
         {:ok, k} <- req_float(cl, "precipitation_mm_per_level_hour", 1.0e-6, 1_000.0),
         {:ok, cal_years} <- req_pos_int(cl, "calibration_years"),
         {:ok, tables} <- validate_tables(fetch_any(cl, "tables")),
         {:ok, daily_t} <-
           req_float_series(cl, "daily_temperature_c", @days_per_year, -100.0, 100.0),
         {:ok, daily_dtr} <-
           req_float_series(cl, "daily_diurnal_range_c", @days_per_year, 0.0, 60.0),
         :ok <- check_diurnal_temperature_bounds(daily_t, daily_dtr),
         {:ok, daily_u} <-
           req_float_series(cl, "daily_wind_speed_mps", @days_per_year, 0.0, 150.0),
         {:ok, daily_dir} <-
           req_float_series(cl, "daily_wind_direction_deg", @days_per_year, 0.0, 360.0),
         {:ok, months} <- validate_climate_months(fetch_any(cl, "months")) do
      {:ok,
       %{
         anchor_lat_deg: region.anchor_lat_deg,
         reference_elevation_m: region.reference_elevation_m,
         spatial: spatial,
         epoch_day_of_year: epoch_doy,
         precipitation_mm_per_level_hour: k,
         calibration_years: cal_years,
         months: months,
         month_precip_mm_day: months |> Enum.map(& &1.precipitation_mm_day) |> List.to_tuple(),
         month_rh: months |> Enum.map(& &1.relative_humidity) |> List.to_tuple(),
         tables: List.to_tuple(tables),
         daily_temperature_c: List.to_tuple(daily_t),
         daily_temp_min_c: Enum.min(daily_t),
         daily_diurnal_range_c: List.to_tuple(daily_dtr),
         daily_wind_speed_mps: List.to_tuple(daily_u),
         daily_wind_direction_deg: List.to_tuple(daily_dir)
       }}
    end
  end

  defp validate_climate(_, _, _), do: {:error, :invalid_climate}

  # 联合校验日均温叠加日较差后仍严格落在客户端线协议允许区间 [-100.0, 100.0] 内，避免运行时自产非法帧。
  defp check_diurnal_temperature_bounds(daily_t, daily_dtr) do
    daily_t
    |> Enum.zip(daily_dtr)
    |> Enum.with_index()
    |> Enum.find(fn {{t, dtr}, _day} -> t - 0.5 * dtr < -100.0 or t + 0.5 * dtr > 100.0 end)
    |> case do
      nil -> :ok
      {{t, dtr}, day} -> {:error, {:temperature_diurnal_out_of_wire_bounds, day, t, dtr}}
    end
  end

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

  defp validate_climate_months(list) when is_list(list) and length(list) == 12 do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {m, idx}, {:ok, acc} ->
      with {:ok, t} <- req_float(m, "air_temperature_c", -100.0, 100.0),
           {:ok, p} <- req_non_neg_float(m, "precipitation_mm_day"),
           {:ok, rh} <- req_float(m, "relative_humidity", 0.0, 1.0) do
        {:cont,
         {:ok, [%{air_temperature_c: t, precipitation_mm_day: p, relative_humidity: rh} | acc]}}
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

  # ---- 原始字段读取助手 ----

  defp fetch_any(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp req_string(map, key) do
    case fetch_any(map, key) do
      v when is_binary(v) -> {:ok, v}
      _ -> {:error, {:invalid_string, key}}
    end
  end

  defp req_non_empty_string(map, key) do
    case fetch_any(map, key) do
      v when is_binary(v) and byte_size(v) > 0 -> {:ok, v}
      _ -> {:error, {:missing_or_empty_string, key}}
    end
  end

  defp req_string_or_int(map, key) do
    case fetch_any(map, key) do
      v when is_binary(v) and byte_size(v) > 0 -> {:ok, v}
      v when is_integer(v) -> {:ok, Integer.to_string(v)}
      _ -> {:error, {:invalid_string_or_int, key}}
    end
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

  defp opt_bool(map, key, default) do
    case fetch_any(map, key) do
      nil -> {:ok, default}
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, {:invalid_bool, key}}
    end
  end

  defp opt_float(map, key, lo, hi, default) do
    case fetch_any(map, key) do
      nil -> {:ok, default}
      v when is_number(v) and v >= lo and v <= hi -> {:ok, v * 1.0}
      _ -> {:error, {:out_of_range_float, key}}
    end
  end

  defp opt_pos_float(map, key, hi, default) do
    case fetch_any(map, key) do
      nil -> {:ok, default}
      v when is_number(v) and v > 0 and v <= hi -> {:ok, v * 1.0}
      _ -> {:error, {:out_of_range_pos_float, key}}
    end
  end

  defp opt_float_series(map, key, expected_len, lo, hi, default) do
    case fetch_any(map, key) do
      nil -> {:ok, default}
      _ -> req_float_series(map, key, expected_len, lo, hi)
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
      "day_duration_s" => c.day_duration_s,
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

  defp serialize_spatial(sp) do
    %{
      "enabled" => sp.enabled,
      "world_reference_y_m" => sp.world_reference_y_m,
      "vertical_scale" => sp.vertical_scale,
      "lapse_rate_c_per_m" => sp.lapse_rate_c_per_m,
      "wind_elevation_gain_per_km" => sp.wind_elevation_gain_per_km,
      "precip_elevation_chi_per_km" => sp.precip_elevation_chi_per_km,
      "cloud_rh_gain" => sp.cloud_rh_gain,
      "dust_aridity_gain" => sp.dust_aridity_gain,
      "grid" => serialize_spatial_grid(sp.grid)
    }
  end

  defp serialize_spatial_grid(nil), do: nil

  defp serialize_spatial_grid(g) do
    %{
      "nx" => g.nx,
      "nz" => g.nz,
      "min_x_m" => g.min_x_m,
      "max_x_m" => g.max_x_m,
      "min_z_m" => g.min_z_m,
      "max_z_m" => g.max_z_m,
      "nodes" =>
        g.nodes
        |> Tuple.to_list()
        |> Enum.map(fn n ->
          %{
            "elevation_m" => n.elevation_m,
            "month_temp_ref_c" => Tuple.to_list(n.month_temp_ref_c),
            "month_precip_mm_day" => Tuple.to_list(n.month_precip_mm_day),
            "month_rh" => Tuple.to_list(n.month_rh),
            "month_wind_ux_mps" => Tuple.to_list(n.month_wind_ux_mps),
            "month_wind_uz_mps" => Tuple.to_list(n.month_wind_uz_mps),
            "month_dtr_c" => Tuple.to_list(n.month_dtr_c)
          }
        end)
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
