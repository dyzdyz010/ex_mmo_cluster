defmodule NpcServer.NpcRuntimeWeatherTest do
  @moduledoc """
  只测试（2.2 NPC 观察天气与世界钟同源集成）：真实 `VoxelRegion.Weather` + 常驻只读 ETS 无锁采样 +
  真实 `NpcServer.Runtime`。验证非默认 `day_rate: 48` 下 NPC `world_time` 与客户端 `WorldClock` 完全同源、
  无锁 ETS 即时感知 GM 局部覆写，以及未启动 Weather 时优雅返回 `nil`。
  """

  use ExUnit.Case, async: false

  alias MmoContracts.Weather.Calibration
  alias MmoContracts.WorldTime
  alias VoxelRegion.Weather, as: WeatherServer

  defmodule Spy do
    def init(profile), do: profile

    def handle_event(event, state) do
      send(state.owner, {:event, event})
      {[], state}
    end
  end

  defp sample_weather_config do
    caps = [
      %{
        "id" => "steering_wind",
        "availability" => "available",
        "reason" => nil,
        "substitute" => nil
      },
      %{
        "id" => "eady_growth_rate",
        "availability" => "available",
        "reason" => nil,
        "substitute" => nil
      },
      %{
        "id" => "relative_humidity",
        "availability" => "available",
        "reason" => nil,
        "substitute" => nil
      }
    ]

    months =
      for i <- 0..11 do
        %{
          "month" => i + 1,
          "air_temperature_c" => 15.0 - 12.0 * :math.cos(2.0 * :math.pi() * i / 12.0),
          "precipitation_mm_day" => 2.0,
          "relative_humidity" => 0.65,
          "near_surface_wind_en_m_s" => [1.5, 2.0],
          "steering_flow_toward_bearing_deg" => 90.0,
          "eady_growth_rate_per_day" => 0.8,
          "wind_shear_en_m_s" => [15.0, 2.0]
        }
      end

    export = %{
      "schema_version" => 2,
      "source" => %{
        "terrain_source" => "civ_atlas",
        "world_seed" => 42,
        "surface_fingerprint" => "sf",
        "global_circulation_fingerprint" => "gcf",
        "build_result_hash" => "brh",
        "climate_profile" => "diagnostic_seasonal_v1",
        "quality_profile" => "standard",
        "sekai_package_version" => "0.1.1"
      },
      "region" => %{
        "anchor_cell" => 100,
        "anchor_lat_deg" => 35.0,
        "anchor_lon_deg" => 106.0,
        "heading_deg" => 0.0,
        "scale" => 1.0,
        "elevation_m" => %{"mean" => 850.0, "min" => 500.0, "max" => 1200.0}
      },
      "capabilities" => caps,
      "months" => months
    }

    {:ok, config, _report} =
      Calibration.build_from_export(export, String.duplicate("c", 64),
        years: 1,
        k: :auto,
        world_reference_y_m: 0.0
      )

    config
  end

  defp with_world_clock(clock_map) do
    prev = Application.get_env(:mmo_contracts, :world_clock)
    Application.put_env(:mmo_contracts, :world_clock, clock_map)

    on_exit(fn ->
      if prev == nil,
        do: Application.delete_env(:mmo_contracts, :world_clock),
        else: Application.put_env(:mmo_contracts, :world_clock, prev)
    end)
  end

  test "非默认 day_duration_s=1800 与偏移下，NPC world_time 与客户端 WorldClock 严格同源，且经只读 ETS 无锁读取天气与覆写" do
    epoch_us = WorldTime.params().epoch_us

    # 纪元后 15 分钟（900s），初相 6:00，day_duration_s=1800（30min/日 = ×48）→ 推进 12 小时 → 必须为 18:00（1080 分）！
    with_world_clock(%{
      epoch_us: epoch_us,
      game0_us: 6 * 3_600_000_000,
      day_duration_s: 1_800,
      offset_us: 0
    })

    pg_scope = :"npc_weather_pg_#{System.unique_integer([:positive])}"
    ets_table = :"npc_weather_ets_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: pg_scope, start: {:pg, :start_link, [pg_scope]}})
    :ok = WeatherServer.ensure_table(ets_table)
    on_exit(fn -> if :ets.whereis(ets_table) != :undefined, do: :ets.delete(ets_table) end)

    t_us = epoch_us + 900_000_000
    clock_ref = :atomics.new(1, signed: true)
    :atomics.put(clock_ref, 1, t_us)

    weather_pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: sample_weather_config(),
         pg_scope: pg_scope,
         ets_table: ets_table,
         now_us_fn: fn -> :atomics.get(clock_ref, 1) end,
         auto_tick: false}
      )

    # 核对客户端 WorldClock 与配置一致
    {:ok, {wire_clock, _wire_frame}} = WeatherServer.wire_snapshot(weather_pid)
    assert wire_clock.day_duration_s == 1_800

    runtime =
      NpcServer.Runtime.init(
        {Spy,
         %{
           owner: self(),
           weather_ref: ets_table,
           now_us_fn: fn -> :atomics.get(clock_ref, 1) end
         }}
      )

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 1, tick: 1, position: {10.0, 5.0, -3.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs}}, 2_000
    assert obs.world_time == %{day: 0, minute_of_day: 1080, weekday: 0}
    assert is_map(obs.weather)
    assert obs.weather.month in 1..12

    # 施加暴雨局部覆写并推进到过渡终点，只读 ETS 无锁读立刻反映
    assert {:ok, _} =
             WeatherServer.set_override(
               weather_pid,
               %{precipitation_mm_per_h: 15.0, wind_speed_mps: 20.0},
               transition_s: 5
             )

    :atomics.put(clock_ref, 1, t_us + 5_000_000)

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 1, tick: 2, position: {10.0, 5.0, -3.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs2}}, 2_000
    assert_in_delta obs2.weather.precipitation_mm_per_h, 15.0, 1.0e-9
    assert_in_delta obs2.weather.wind_speed_mps, 20.0, 1.0e-9
  end

  test "未配置或 ETS 表为空时 NPC 观察中 weather 显式为 nil 且不崩溃" do
    runtime =
      NpcServer.Runtime.init(
        {Spy, %{owner: self(), weather_ref: :nonexistent_weather_ets_for_test}}
      )

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 2, tick: 1, position: {0.0, 0.0, 0.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs}}, 2_000
    assert obs.weather == nil
    assert is_map(obs.world_time)
  end

  test "同刻山谷与山顶 NPC 通过只读 ETS 观察到精确海拔递减天气，与 WeatherServer.sample_at 同源" do
    pg_scope = :"npc_spatial_pg_#{System.unique_integer([:positive])}"
    ets_table = :"npc_spatial_ets_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: pg_scope, start: {:pg, :start_link, [pg_scope]}})
    :ok = WeatherServer.ensure_table(ets_table)
    on_exit(fn -> if :ets.whereis(ets_table) != :undefined, do: :ets.delete(ets_table) end)

    t_us = WorldTime.params().epoch_us + 3_600_000_000
    clock_ref = :atomics.new(1, signed: true)
    :atomics.put(clock_ref, 1, t_us)

    _weather_pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: sample_weather_config(),
         pg_scope: pg_scope,
         ets_table: ets_table,
         now_us_fn: fn -> :atomics.get(clock_ref, 1) end,
         auto_tick: false}
      )

    runtime =
      NpcServer.Runtime.init(
        {Spy,
         %{
           owner: self(),
           weather_ref: ets_table,
           now_us_fn: fn -> :atomics.get(clock_ref, 1) end
         }}
      )

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 10, tick: 1, position: {0.0, 0.0, 0.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs_valley}}, 2_000

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 11, tick: 1, position: {0.0, 1000.0, 0.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs_summit}}, 2_000

    assert_in_delta obs_valley.weather.air_temperature_c - obs_summit.weather.air_temperature_c,
                    6.5,
                    1.0e-6

    {:ok, ref_summit} = WeatherServer.sample_at(ets_table, {0.0, 1000.0, 0.0}, t_us)
    assert_in_delta obs_summit.weather.air_temperature_c, ref_summit.air_temperature_c, 1.0e-9
    assert_in_delta obs_summit.weather.snow_share, ref_summit.snow_share, 1.0e-9
  end
end
