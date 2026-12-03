defmodule NpcServer.NpcRuntimeWeatherTest do
  @moduledoc """
  只测试（2.2 NPC 观察天气集成）：真实 `VoxelRegion.Weather` + 真实 `NpcServer.Runtime`，
  验证 NPC 观察携带权威 `weather` 字段、与 `world_time` 共享 Test-only 世界钟偏移、
  即时感知 GM 覆写，以及未启动 `Weather` 时优雅返回 `nil`。
  """

  use ExUnit.Case, async: false

  alias MmoContracts.WorldTime
  alias MmoContracts.Weather.Calibration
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
      Calibration.build_from_export(export, String.duplicate("c", 64), years: 1, k: :auto)

    config
  end

  defp with_offset(offset_us) do
    previous = Application.get_env(:npc_server, :world_clock_test_offset_us)
    Application.put_env(:npc_server, :world_clock_test_offset_us, offset_us)
    on_exit(fn -> Application.put_env(:npc_server, :world_clock_test_offset_us, previous) end)
  end

  test "NPC 观察携带权威 weather 快照，共享偏移且即时反映 GM 覆写" do
    offset_us = 1_800 * 1_000_000
    with_offset(offset_us)

    pg_scope = :"npc_weather_pg_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: pg_scope, start: {:pg, :start_link, [pg_scope]}})

    t_ms = 1_792_972_800_000 + 3_600_000
    clock_ref = :atomics.new(1, signed: true)
    :atomics.put(clock_ref, 1, t_ms)

    weather_pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: sample_weather_config(),
         pg_scope: pg_scope,
         offset_us: offset_us,
         now_us_fn: fn -> :atomics.get(clock_ref, 1) * 1000 end,
         auto_tick: false}
      )

    runtime =
      NpcServer.Runtime.init(
        {Spy,
         %{
           owner: self(),
           weather_ref: weather_pid,
           now_ms_fn: fn -> :atomics.get(clock_ref, 1) end
         }}
      )

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 1, tick: 1, position: {10.0, 5.0, -3.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs}}, 2_000
    assert obs.world_time == WorldTime.at(t_ms * 1000 + offset_us)
    assert is_map(obs.weather)
    assert obs.weather.month in 1..12

    {:ok, direct} = WeatherServer.sample_at(weather_pid, {10.0, 5.0, -3.0}, t_ms * 1000)
    assert_in_delta obs.weather.air_temperature_c, direct.air_temperature_c, 1.0e-9
    assert_in_delta obs.weather.relative_humidity, direct.relative_humidity, 1.0e-9

    # 施加暴雨覆写并推进到过渡终点，NPC 立刻感知
    assert {:ok, _} =
             WeatherServer.set_override(
               weather_pid,
               %{precipitation_mm_per_h: 15.0, wind_speed_mps: 20.0},
               transition_s: 5
             )

    :atomics.put(clock_ref, 1, t_ms + 5_000)

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 1, tick: 2, position: {10.0, 5.0, -3.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs2}}, 2_000
    assert_in_delta obs2.weather.precipitation_mm_per_h, 15.0, 1.0e-9
    assert_in_delta obs2.weather.wind_speed_mps, 20.0, 1.0e-9
  end

  test "未配置或未启动 Weather 时 NPC 观察中 weather 显式为 nil 且不崩溃" do
    with_offset(0)

    runtime =
      NpcServer.Runtime.init(
        {Spy, %{owner: self(), weather_ref: :nonexistent_weather_process_for_test}}
      )

    NpcServer.Runtime.handle_event(
      {:observation, %{self: %{entity_id: 2, tick: 1, position: {0.0, 0.0, 0.0}}}},
      runtime
    )

    assert_receive {:event, {:observation, obs}}, 2_000
    assert obs.weather == nil
    assert is_map(obs.world_time)
  end
end
