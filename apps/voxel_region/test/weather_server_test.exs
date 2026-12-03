defmodule VoxelRegion.WeatherServerTest do
  @moduledoc """
  只测试（2.2 权威天气服务模块集成）：真实 `VoxelRegion.Weather` GenServer、真实 `:pg` 独立 scope、
  可控时钟下的启动校验、即时广播、自适应节拍、平滑 GM 覆写/归位以及监督树崩溃重启自愈。
  """

  use ExUnit.Case, async: true

  alias MmoContracts.{Session, Weather}
  alias MmoContracts.Weather.Calibration
  alias VoxelRegion.Weather, as: WeatherServer

  # 通过真实 Calibration 管线从合成 Sekai V2 导出构造合法气候配置（快速 1 年标定，不依赖外部文件路径）
  defp sample_config(clock_overrides \\ %{}) do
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
          "precipitation_mm_day" => 2.5 + 1.5 * :math.sin(2.0 * :math.pi() * i / 12.0),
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
      Calibration.build_from_export(export, String.duplicate("a", 64), years: 1, k: :auto)

    Map.update!(config, :clock, &Map.merge(&1, clock_overrides))
  end

  defp start_pg_scope do
    scope = :"voxim_weather_test_pg_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})
    scope
  end

  defp make_clock(initial_us) do
    ref = :atomics.new(1, signed: true)
    :atomics.put(ref, 1, initial_us)
    {ref, fn -> :atomics.get(ref, 1) end}
  end

  test "非法气候配置与缺失文件在信任边界显式启动失败" do
    scope = start_pg_scope()
    bad_cfg = put_in(sample_config(), [:clock, :day_rate], 0)

    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_weather_config, _}} =
             WeatherServer.start_link(
               name: nil,
               config: bad_cfg,
               pg_scope: scope,
               auto_tick: false
             )

    assert {:error, {:invalid_weather_config, :enoent}} =
             WeatherServer.start_link(
               name: nil,
               config_path: "/nonexistent/voxim-weather-climate-missing.json",
               pg_scope: scope,
               auto_tick: false
             )
  end

  test "启动即向 :pg 订阅者广播，wire_snapshot / status / sample_at 与自适应节拍一致" do
    scope = start_pg_scope()
    :ok = WeatherServer.join_subscribers(scope, :weather_subscribers, self())

    t0 = 1_792_972_800_000_000 + 3_600_000_000
    {clock_ref, now_fn} = make_clock(t0)

    pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: sample_config(),
         pg_scope: scope,
         now_us_fn: now_fn,
         offset_us: 1_800_000_000,
         auto_tick: false}
      )

    # 启动即收到一次完整广播
    assert_receive {:weather_update, %Session.WorldClock{} = clock,
                    %Session.WeatherFrame{} = frame}

    assert clock.day_rate == 24
    assert clock.offset_us == 1_800_000_000
    assert frame.source == 0
    assert frame.t0_us == t0
    # weather_rate=12 → step=15s, horizon=30s
    assert frame.t1_us == t0 + 30_000_000

    # wire_snapshot 与广播逐字段一致
    assert {:ok, {^clock, ^frame}} = WeatherServer.wire_snapshot(pid)

    # status 暴露内部段号、天气型与订阅者数
    st = WeatherServer.status(pid)
    assert st.source == 0
    assert st.subscriber_count == 1
    assert st.override == nil
    assert is_integer(st.current_segment.segment_index)
    assert st.current_segment.regime in 0..6

    # sample_at 连续插值与 MmoContracts.Weather.interpolate 一致
    mid_t = t0 + 15_000_000
    {:ok, mid_sample} = WeatherServer.sample_at(pid, {10.0, 20.0, 30.0}, mid_t)
    expected_mid = Weather.interpolate(frame.from, frame.to, frame.t0_us, frame.t1_us, mid_t)
    assert_in_delta mid_sample.air_temperature_c, expected_mid.air_temperature_c, 1.0e-9
    assert_in_delta mid_sample.wind_speed_mps, expected_mid.wind_speed_mps, 1.0e-9

    # 推进时间 15 秒并触发一次节拍，广播下一帧
    t1 = t0 + 15_000_000
    :atomics.put(clock_ref, 1, t1)
    send(pid, :weather_tick)

    assert_receive {:weather_update, ^clock, %Session.WeatherFrame{} = frame2}
    assert frame2.t0_us == t1
    assert frame2.t1_us == t1 + 30_000_000
  end

  test "平滑 GM 覆写（set_override / clear_override）与非法覆写拒收" do
    scope = start_pg_scope()
    :ok = WeatherServer.join_subscribers(scope, :weather_subscribers, self())

    t0 = 1_792_972_800_000_000 + 7_200_000_000
    {clock_ref, now_fn} = make_clock(t0)

    pid =
      start_supervised!(
        {WeatherServer,
         name: nil, config: sample_config(), pg_scope: scope, now_us_fn: now_fn, auto_tick: false}
      )

    assert_receive {:weather_update, _clock, _initial_frame}

    # 非法 scope 显式拒收
    assert {:error, {:unsupported_scope, :region}} =
             WeatherServer.set_override(pid, %{precipitation_mm_per_h: 5.0}, scope: :region)

    # 非法字段值显式拒收
    assert {:error, {:invalid_override, _}} =
             WeatherServer.set_override(pid, %{cloud_coverage: 1.5})

    # 合法暴雨覆写：立即广播 source=1，过渡窗口 10 秒
    t_ov = t0 + 5_000_000
    :atomics.put(clock_ref, 1, t_ov)

    assert {:ok, _} =
             WeatherServer.set_override(
               pid,
               %{precipitation_mm_per_h: 12.0, cloud_coverage: 0.95, thunder_lightning: 0.8},
               transition_s: 10
             )

    assert_receive {:weather_update, _clock, %Session.WeatherFrame{} = ov_frame}
    assert ov_frame.source == 1
    assert ov_frame.t0_us == t_ov
    assert ov_frame.t1_us == t_ov + 10_000_000
    assert_in_delta ov_frame.to.precipitation_mm_per_h, 12.0, 1.0e-9
    assert_in_delta ov_frame.to.cloud_coverage, 0.95, 1.0e-9
    assert_in_delta ov_frame.to.thunder_lightning, 0.8, 1.0e-9

    # 过渡完成后采样即达到目标暴雨值
    {:ok, storm} = WeatherServer.sample_at(pid, {0.0, 0.0, 0.0}, t_ov + 10_000_000)
    assert_in_delta storm.precipitation_mm_per_h, 12.0, 1.0e-9

    # 清除覆写，平滑归位自然天气（source=0）
    t_clear = t_ov + 12_000_000
    :atomics.put(clock_ref, 1, t_clear)
    assert {:ok, _} = WeatherServer.clear_override(pid, transition_s: 15)

    assert_receive {:weather_update, _clock, %Session.WeatherFrame{} = clear_frame}
    assert clear_frame.source == 0
    assert clear_frame.t0_us == t_clear
    assert clear_frame.t1_us == t_clear + 15_000_000
    assert_in_delta clear_frame.from.precipitation_mm_per_h, 12.0, 1.0e-9
    assert WeatherServer.status(pid).override.mode == :clearing

    # 归位窗口结束后的下一次 tick 彻底清空 override 状态
    :atomics.put(clock_ref, 1, t_clear + 15_000_000)
    send(pid, :weather_tick)
    assert_receive {:weather_update, _clock, %Session.WeatherFrame{source: 0}}
    assert WeatherServer.status(pid).override == nil
  end

  test "监督树下 Weather 崩溃重启后自动向 :pg 订阅者重播最新帧（临时覆写归位自然态）" do
    scope = start_pg_scope()
    :ok = WeatherServer.join_subscribers(scope, :weather_subscribers, self())

    t0 = 1_792_972_800_000_000 + 10_000_000_000
    {_clock_ref, now_fn} = make_clock(t0)
    server_name = :"weather_restart_test_#{System.unique_integer([:positive])}"

    {:ok, sup} =
      Supervisor.start_link(
        [
          {WeatherServer,
           name: server_name,
           config: sample_config(),
           pg_scope: scope,
           now_us_fn: now_fn,
           auto_tick: false}
        ],
        strategy: :one_for_one
      )

    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

    assert_receive {:weather_update, _clock, %Session.WeatherFrame{source: 0}}

    # 设置临时覆写
    assert {:ok, _} = WeatherServer.set_override(server_name, %{fog: 0.9}, transition_s: 5)
    assert_receive {:weather_update, _clock, %Session.WeatherFrame{source: 1}}

    # 强杀 Weather 进程；订阅者无需任何重新订阅，自动收到重启后的自然态广播
    old_pid = Process.whereis(server_name)
    ref = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}

    assert_receive {:weather_update, _clock, %Session.WeatherFrame{source: 0}}, 2_000
    new_pid = Process.whereis(server_name)
    assert is_pid(new_pid) and new_pid != old_pid
    assert WeatherServer.status(new_pid).override == nil
  end
end
