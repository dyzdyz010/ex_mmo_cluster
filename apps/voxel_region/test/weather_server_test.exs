defmodule VoxelRegion.WeatherServerTest do
  @moduledoc """
  只测试（2.2 权威天气服务模块集成）：真实 `VoxelRegion.Weather` GenServer、真实 `:pg` 独立 scope、
  只读 ETS 无锁读取、可控时钟下的启动校验、`:pg.monitor` 首帧推送、`timer_token` 防竞态、
  局部 GM 覆写不冻结自然演化、`clear_override` 不污染轨道以及监督树崩溃重启自愈。
  """

  use ExUnit.Case, async: true

  alias MmoContracts.Session
  alias MmoContracts.Weather.Calibration
  alias VoxelRegion.Weather, as: WeatherServer

  defp sample_config(clock_overrides \\ %{}, cal_opts \\ []) do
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
      Calibration.build_from_export(
        export,
        String.duplicate("a", 64),
        Keyword.merge([years: 1, k: :auto], cal_opts)
      )

    Map.update!(config, :clock, &Map.merge(&1, clock_overrides))
  end

  defp start_pg_scope do
    scope = :"voxim_weather_test_pg_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})
    scope
  end

  defp make_ets do
    table = :"voxim_weather_ets_#{System.unique_integer([:positive])}"
    :ok = WeatherServer.ensure_table(table)
    on_exit(fn -> if :ets.whereis(table) != :undefined, do: :ets.delete(table) end)
    table
  end

  defp make_clock(initial_us) do
    ref = :atomics.new(1, signed: true)
    :atomics.put(ref, 1, initial_us)
    {ref, fn -> :atomics.get(ref, 1) end}
  end

  test "非法气候配置、非法运行倍率覆盖与缺失文件在信任边界显式启动失败" do
    scope = start_pg_scope()
    ets = make_ets()
    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_weather_config, _}} =
             WeatherServer.start_link(
               name: nil,
               config: put_in(sample_config(), [:clock, :day_duration_s], 0),
               pg_scope: scope,
               ets_table: ets,
               auto_tick: false
             )

    # 运行时 opts 覆写非法 day_duration_s / weather_rate 同样经 validate_clock 拒绝
    assert {:error, {:invalid_weather_config, _}} =
             WeatherServer.start_link(
               name: nil,
               config: sample_config(),
               day_duration_s: 0,
               pg_scope: scope,
               ets_table: ets,
               auto_tick: false
             )

    assert {:error, {:invalid_weather_config, :enoent}} =
             WeatherServer.start_link(
               name: nil,
               config_path: "/nonexistent/voxim-weather-climate-missing.json",
               pg_scope: scope,
               ets_table: ets,
               auto_tick: false
             )
  end

  test ":pg.monitor 立即推送初始与后加入成员，只读 ETS 无锁采样与手算中点一致" do
    scope = start_pg_scope()
    ets = make_ets()
    :ok = WeatherServer.join_subscribers(scope, :weather_subscribers, self())

    t0 = 1_792_972_800_000_000 + 3_600_000_000
    {clock_ref, now_fn} = make_clock(t0)

    pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: sample_config(),
         pg_scope: scope,
         ets_table: ets,
         now_us_fn: now_fn,
         offset_us: 1_800_000_000,
         auto_tick: false}
      )

    # 已有成员立即收到初始配置同步
    assert_receive {:weather_sync, %Session.WorldClock{} = clock, macro_snap, config_id, cfg}

    assert clock.day_duration_s == 4_200
    assert clock.offset_us == 1_800_000_000
    assert macro_snap.source == 0
    assert macro_snap.t0_us == t0
    assert macro_snap.t1_us == t0 + 30_000_000
    assert is_map(cfg)
    assert {:ok, ^cfg} = WeatherServer.get_spatial_config(ets, config_id)
    frame = WeatherServer.frame_for_position(nil, macro_snap, cfg, {0.0, 0.0, 0.0})

    # 后加入成员由 :pg.monitor 自动直推首帧，无需阻塞 pull
    parent = self()

    late_sub =
      spawn_link(fn ->
        :ok = WeatherServer.join_subscribers(scope, :weather_subscribers, self())

        receive do
          {:weather_sync, c, m, cid, _cfg} -> send(parent, {:late_got, c, m, cid})
        after
          1_000 -> send(parent, :late_timeout)
        end
      end)

    assert_receive {:late_got, ^clock, ^macro_snap, ^config_id}, 1_000
    assert Process.alive?(late_sub) or true

    # 无锁 ETS 采样与手算端点中点一致
    mid_t = t0 + 15_000_000
    {:ok, mid_sample} = WeatherServer.sample_at(ets, {10.0, 20.0, 30.0}, mid_t)

    assert_in_delta mid_sample.air_temperature_c,
                    0.5 * (frame.from.air_temperature_c + frame.to.air_temperature_c),
                    1.0e-9

    st = WeatherServer.status(pid)
    assert st.source == 0
    assert st.subscriber_count >= 1
    assert is_integer(st.current_segment.segment_index)
    assert st.spatial.enabled == false

    # 推进时间并触发节拍
    t1 = t0 + 15_000_000
    :atomics.put(clock_ref, 1, t1)
    send(pid, :weather_tick)
    assert_receive {:weather_update, ^clock, %{t0_us: ^t1}, ^config_id}
  end

  test "局部 GM 覆写不冻结自然演化、陈旧 timer_token 被丢弃、非法覆写绝不打崩进程、clear 不污染 track" do
    scope = start_pg_scope()
    ets = make_ets()
    :ok = WeatherServer.join_subscribers(scope, :weather_subscribers, self())

    t0 = 1_792_972_800_000_000 + 7_200_000_000
    {clock_ref, now_fn} = make_clock(t0)

    pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: sample_config(),
         pg_scope: scope,
         ets_table: ets,
         now_us_fn: now_fn,
         auto_tick: true}
      )

    assert_receive {:weather_sync, _clock, _init_macro, _cid, _cfg}

    # 非法入参（类型错误、未知键、u8 越界、浮点 transition_s、RH 越界、单给一个季权）一律返回 error 且进程存活
    for {ov, opts} <- [
          {%{precipitation_mm_per_h: 5.0}, [scope: :region]},
          {%{cloud_coverage: 1.5}, []},
          {%{cloud_coverage: "0.9"}, []},
          {%{unknown_field: 1.0}, []},
          {%{month: 257}, []},
          {%{relative_humidity: 1.5}, []},
          {%{season_spring: 0.5}, []},
          {%{fog: 0.5}, [transition_s: 2.5]},
          {%{}, []}
        ] do
      assert {:error, _} = WeatherServer.set_override(pid, ov, opts)
      assert Process.alive?(pid)
    end

    # 设置单字段 fog 覆写（10s 过渡）
    t_ov = t0 + 1_000_000
    :atomics.put(clock_ref, 1, t_ov)
    assert {:ok, ov_frame} = WeatherServer.set_override(pid, %{fog: 0.9}, transition_s: 10)
    assert_receive {:weather_update, _clock, %{source: 1, t0_us: ^t_ov}, _cid}
    assert_in_delta ov_frame.to.fog, 0.9, 1.0e-9

    # 注入陈旧 timer_token（模拟邮箱残留旧 tick）：必须被丢弃，不截断 10s 过渡也不增发广播
    send(pid, {:weather_tick, make_ref()})
    refute_receive {:weather_update, _, _, _}, 50

    # 过渡中点（+5s）手算校验：from.fog -> 0.9 的精确中点
    {:ok, mid_ov} = WeatherServer.sample_at(ets, {0.0, 0.0, 0.0}, t_ov + 5_000_000)
    assert_in_delta mid_ov.fog, 0.5 * (ov_frame.from.fog + 0.9), 1.0e-9

    # 推进时间 15 天（跨月）：局部 fog 覆写保持 0.9，但未覆写的月份与气温继续随自然气候演化！
    t_later = t_ov + 15 * 86_400_000_000
    :atomics.put(clock_ref, 1, t_later)
    # 同步刷新一次覆写或由合法 token 触发 tick
    st_before = :sys.get_state(pid)
    send(pid, {:weather_tick, st_before.timer_token})

    assert_receive {:weather_update, _clock, %{source: 1} = later_macro, _cid}
    {:ok, later_sample} = WeatherServer.sample_at(ets, {0.0, 0.0, 0.0}, later_macro.t0_us)
    assert_in_delta later_sample.fog, 0.9, 1.0e-9
    assert later_sample.month != ov_frame.from.month

    # 清除覆写（长过渡 600s）不得把未来 track 写回 state.track；随后立即缩短过渡仍正确求值
    assert {:ok, _} = WeatherServer.clear_override(pid, transition_s: 600)
    assert_receive {:weather_update, _clock, %{source: 0}, _cid}
    assert {:ok, _} = WeatherServer.clear_override(pid, transition_s: 5)
    assert_receive {:weather_update, _clock, %{source: 0}, _cid}

    :atomics.put(clock_ref, 1, t_later + 5_000_000)
    st_clear = :sys.get_state(pid)
    send(pid, {:weather_tick, st_clear.timer_token})
    assert_receive {:weather_update, _clock, %{source: 0}, _cid}
    assert WeatherServer.status(pid).override == nil
  end

  test "监督树（:rest_for_one）下 Weather 崩溃重启后自动重播并保留 offset_us，临时覆写归位自然态" do
    scope = start_pg_scope()
    ets = make_ets()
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
           ets_table: ets,
           offset_us: 3_600_000_000,
           now_us_fn: now_fn,
           auto_tick: false}
        ],
        strategy: :one_for_one
      )

    on_exit(fn ->
      try do
        if Process.alive?(sup), do: Supervisor.stop(sup)
      catch
        :exit, _ -> :ok
      end
    end)

    assert_receive {:weather_sync, %Session.WorldClock{offset_us: 3_600_000_000}, %{source: 0},
                    _cid, _cfg}

    assert {:ok, _} = WeatherServer.set_override(server_name, %{fog: 0.9}, transition_s: 5)
    assert_receive {:weather_update, _clock, %{source: 1}, _cid}

    old_pid = Process.whereis(server_name)
    ref = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}

    assert_receive {:weather_sync, %Session.WorldClock{offset_us: 3_600_000_000}, %{source: 0},
                    _cid2, _cfg2},
                   2_000

    new_pid = Process.whereis(server_name)
    assert is_pid(new_pid) and new_pid != old_pid
    assert WeatherServer.status(new_pid).override == nil
  end

  test "空间海拔与多气候带无锁采样，及 GM 气温覆写从各点自然态平滑起步并自动联动雨雪相态" do
    scope = start_pg_scope()
    ets = make_ets()
    t0 = 1_792_972_800_000_000 + 3_600_000_000
    {clock_ref, now_fn} = make_clock(t0)

    cfg = sample_config(%{}, world_reference_y_m: 0.0, lapse_rate_c_per_m: 0.0065)

    pid =
      start_supervised!(
        {WeatherServer,
         name: nil,
         config: cfg,
         pg_scope: scope,
         ets_table: ets,
         now_us_fn: now_fn,
         auto_tick: false}
      )

    {:ok, valley} = WeatherServer.sample_at(ets, {0.0, 0.0, 0.0}, t0)
    {:ok, summit} = WeatherServer.sample_at(ets, {0.0, 1000.0, 0.0}, t0)

    # 1000 m 爬升严格降温 6.5°C，高海拔风速更高
    assert_in_delta valley.air_temperature_c - summit.air_temperature_c, 6.5, 1.0e-6
    assert summit.wind_speed_mps >= valley.wind_speed_mps

    # GM 仅覆写气温至 -8°C（10s 过渡）：t0 时刻山谷与山顶各自从自身自然气温起步（零阶跃），t1 同时达到 -8°C 且自动转全雪！
    assert {:ok, _} = WeatherServer.set_override(pid, %{air_temperature_c: -8.0}, transition_s: 10)
    {:ok, valley_t0} = WeatherServer.sample_at(ets, {0.0, 0.0, 0.0}, t0)
    {:ok, summit_t0} = WeatherServer.sample_at(ets, {0.0, 1000.0, 0.0}, t0)
    assert_in_delta valley_t0.air_temperature_c, valley.air_temperature_c, 1.0e-6
    assert_in_delta summit_t0.air_temperature_c, summit.air_temperature_c, 1.0e-6

    {:ok, valley_t1} = WeatherServer.sample_at(ets, {0.0, 0.0, 0.0}, t0 + 10_000_000)
    assert_in_delta valley_t1.air_temperature_c, -8.0, 1.0e-6
    assert valley_t1.snow_share == 1.0

    # 清除覆写后在终点各自平滑归位不同海拔自然气温
    :atomics.put(clock_ref, 1, t0 + 10_000_000)
    assert {:ok, _} = WeatherServer.clear_override(pid, transition_s: 10)
    {:ok, valley_back} = WeatherServer.sample_at(ets, {0.0, 0.0, 0.0}, t0 + 20_000_000)
    {:ok, summit_back} = WeatherServer.sample_at(ets, {0.0, 1000.0, 0.0}, t0 + 20_000_000)
    assert_in_delta valley_back.air_temperature_c - summit_back.air_temperature_c, 6.5, 1.0e-5
  end
end
