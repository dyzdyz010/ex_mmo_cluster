defmodule SceneServer.Movement.WeatherSyncTest do
  @moduledoc """
  只测试（2.2 场景与玩家天气推送集成）：真实 `VoxelRegion.Weather` + 真实 `:pg`（`:rest_for_one` 监督）+
  真实 `SceneServer.Movement.Scene` + 真实 `SceneServer.Movement.Player`。
  验证 `:pg.monitor` 非阻塞首帧推送、玩家登录下发、无天气时仍发 `WorldClock`、NPC 跳过控制流、
  在线推送时钟去重、`Weather` 与 `:pg` scope 重启自愈、以及真实移动触发跨 Scene 移交。
  """

  use ExUnit.Case, async: false

  alias MmoContracts.{Movement, Session, Voxel}
  alias MmoContracts.Weather.Calibration
  alias SceneServer.Movement.{Player, Scene}
  alias VoxelRegion.Weather, as: WeatherServer

  defmodule TestClock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_, _, _), do: :ok
  end

  defmodule TestSource do
    use GenServer
    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)
    def init(snapshot), do: {:ok, snapshot}

    def canonical_snapshot_and_subscribe(pid, _, subscriber, ref, _),
      do: GenServer.call(pid, {:snapshot, subscriber, ref})

    def canonical_deltas_after(_pid, _seq), do: []

    def handle_call({:snapshot, subscriber, ref}, _, snapshot) do
      send(subscriber, {:canonical_snapshot, ref, snapshot})
      {:reply, :ok, snapshot}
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
          "air_temperature_c" => 15.0 - 10.0 * :math.cos(2.0 * :math.pi() * i / 12.0),
          "precipitation_mm_day" => 2.0,
          "relative_humidity" => 0.65,
          "near_surface_wind_en_m_s" => [1.0, 1.5],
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
      Calibration.build_from_export(export, String.duplicate("b", 64),
        years: 1,
        k: :auto,
        world_reference_y_m: 0.0
      )

    config
  end

  defp scene_config(overrides \\ %{}) do
    Map.merge(
      %{
        "schema" => "voxim-m1-demo-v1",
        "l0_min" => [-1, -1, -1],
        "l0_max_exclusive" => [1, 1, 1],
        "travel_min_m" => [-30.0, -30.0, -30.0],
        "travel_max_exclusive_m" => [30.0, 30.0, 30.0],
        "spawn_probes_m" => [[2.0, 10.0, 2.0], [3.0, 10.0, 2.0]],
        "spawn_min_y_m" => -20.0,
        "profile" => %{
          "radius" => 0.34,
          "half_height" => 0.88,
          "speed" => 6.0,
          "acceleration" => 20.0,
          "braking" => 20.0,
          "air_braking" => 2.0,
          "friction" => 8.0,
          "braking_friction_factor" => 1.0,
          "air_control" => 0.35,
          "gravity" => 9.8,
          "jump_speed" => 5.0,
          "step_height" => 0.45,
          "snap_distance" => 0.1,
          "skin" => 0.02,
          "slope_radians" => 0.7853981633974483,
          "mass_kg" => 70.0,
          "ground_slide_friction" => 0.4,
          "air_drag_coeff" => 0.02,
          "max_speed_mps" => 50.0,
          "fixed_hz" => 60
        }
      },
      overrides
    )
  end

  defp test_snapshot do
    %Voxel.CanonicalSnapshot{
      content_version: 11,
      transaction_seq: 0,
      l0_min: {-1, -1, -1},
      l0_max_exclusive: {1, 1, 1},
      chunks:
        for x <- 0..1 do
          %Voxel.ChunkOccupancy{
            coord: {x, 0, 0},
            n: 16,
            scale_m: 1.0,
            origin_m: {x * 16.0, 0.0, 0.0},
            cells:
              for(
                _z <- 0..15,
                y <- 0..15,
                _x <- 0..15,
                into: <<>>,
                do: <<if(y == 0, do: 1, else: 0)>>
              )
          }
        end,
      regions: for(x <- -1..0, y <- -1..0, z <- -1..0, do: {{x, y, z}, <<>>})
    }
  end

  defp tick(scene, clock) do
    target = Scene.observe(scene).tick + 1
    :atomics.put(clock, 1, div(target * 1_000_000 + 59, 60))
    send(scene, :tick)
    await(fn -> Scene.observe(scene).tick == target end)
  end

  defp await(fun, attempts \\ 1000)
  defp await(_fun, 0), do: flunk("等待条件超时")

  defp await(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(1)
      await(fun, attempts - 1)
    end
  end

  defp join_and_anchor(scene, clock, identity, cid, kind) do
    {:ok, player} = Scene.join(scene, identity, %{id: cid, kind: kind}, self())
    await(fn -> Scene.observe(scene).queue_length > 0 end)
    tick(scene, clock)
    assert_receive {:mmo_reliable, ^identity, 1, %Session.SessionStart{} = start}, 2_000
    {player, start}
  end

  setup tags do
    pg_scope = :"scene_weather_pg_#{System.unique_integer([:positive])}"
    ets_table = :"scene_weather_ets_#{System.unique_integer([:positive])}"
    :ok = WeatherServer.ensure_table(ets_table)
    on_exit(fn -> if :ets.whereis(ets_table) != :undefined, do: :ets.delete(ets_table) end)

    t0 = 1_792_972_800_000_000 + 3_600_000_000
    wclock = :atomics.new(1, signed: true)
    :atomics.put(wclock, 1, t0)
    weather_name = :"scene_weather_srv_#{System.unique_integer([:positive])}"

    # 使用与生产一致的 :rest_for_one 监督策略（:pg scope 在前，Weather 在后）
    {:ok, weather_sup} =
      Supervisor.start_link(
        [
          %{id: pg_scope, start: {:pg, :start_link, [pg_scope]}},
          {WeatherServer,
           name: weather_name,
           config: sample_weather_config(),
           pg_scope: pg_scope,
           ets_table: ets_table,
           now_us_fn: fn -> :atomics.get(wclock, 1) end,
           auto_tick: false}
        ],
        strategy: :rest_for_one
      )

    on_exit(fn -> if Process.alive?(weather_sup), do: Supervisor.stop(weather_sup) end)

    cfg =
      if tags[:transfer] do
        scene_config(%{
          "travel_max_exclusive_m" => [3.0, 30.0, 30.0],
          "spawn_probes_m" => [[2.0, 10.0, 2.0]]
        })
      else
        scene_config()
      end

    clock = :atomics.new(1, signed: true)
    source = start_supervised!({TestSource, test_snapshot()})
    store = start_supervised!({MmoTest.BodyStore, []})

    scene =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 1,
             scene_epoch: 7,
             world_ref: source,
             world_api: TestSource,
             weather_ref: weather_name,
             weather_pg_scope: pg_scope,
             weather_ets_table: ets_table,
             config: cfg,
             clock: {TestClock, clock},
             body_store: {MmoTest.BodyStore, store: store}
           ]},
          id: :scene_1
        )
      )

    await(fn -> Scene.observe(scene).initialized and :sys.get_state(scene).weather != nil end)

    %{
      scene: scene,
      clock: clock,
      source: source,
      store: store,
      pg_scope: pg_scope,
      ets_table: ets_table,
      weather_name: weather_name,
      wclock: wclock,
      t0: t0
    }
  end

  test "登录收 WorldClock+WeatherFrame、NPC 跳过、时钟去重、Weather 重启与 :pg scope 重启双自愈", ctx do
    player_id = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}
    npc_id = %Session.Identity{session_epoch: 2, scene_id: 1, scene_epoch: 7}

    {_player, _start} = join_and_anchor(ctx.scene, ctx.clock, player_id, 101, "player")

    assert_receive {:mmo_reliable, ^player_id, 1,
                    %Session.WorldClock{identity: ^player_id, day_duration_s: 4_200}},
                   2_000

    assert_receive {:mmo_reliable, ^player_id, 1,
                    %Session.WeatherFrame{identity: ^player_id, source: 0} = f1},
                   2_000

    assert f1.t0_us == ctx.t0

    # NPC 不收控制流 WorldClock / WeatherFrame
    {_npc, _npc_start} = join_and_anchor(ctx.scene, ctx.clock, npc_id, 202, "npc")
    refute_receive {:mmo_reliable, ^npc_id, 1, %Session.WorldClock{}}, 50
    refute_receive {:mmo_reliable, ^npc_id, 1, %Session.WeatherFrame{}}, 50

    # 在线推帧且时钟未变时不重发 WorldClock
    t2 = ctx.t0 + 15_000_000
    :atomics.put(ctx.wclock, 1, t2)
    send(Process.whereis(ctx.weather_name), :weather_tick)

    assert_receive {:mmo_reliable, ^player_id, 1,
                    %Session.WeatherFrame{identity: ^player_id, t0_us: ^t2}},
                   2_000

    refute_receive {:mmo_reliable, ^player_id, 1, %Session.WorldClock{}}, 50

    # 1) 强杀 Weather 进程：自动重启并向 :pg 广播
    old_weather = Process.whereis(ctx.weather_name)
    t3 = ctx.t0 + 30_000_000
    :atomics.put(ctx.wclock, 1, t3)
    Process.exit(old_weather, :kill)

    assert_receive {:mmo_reliable, ^player_id, 1,
                    %Session.WeatherFrame{identity: ^player_id, t0_us: ^t3}},
                   2_000

    # 2) 强杀 :pg scope 进程（清空成员表 + :rest_for_one 重启 Weather）：Scene 监视恢复重加组并自动收到最新帧！
    pg_pid = Process.whereis(ctx.pg_scope)
    t4 = ctx.t0 + 45_000_000
    :atomics.put(ctx.wclock, 1, t4)
    Process.exit(pg_pid, :kill)

    assert_receive {:mmo_reliable, ^player_id, 1,
                    %Session.WeatherFrame{identity: ^player_id, t0_us: ^t4}},
                   2_000
  end

  test "未启用天气进程的 Scene 仍向人类玩家无条件下发 WorldClock（与天气正交解耦）", ctx do
    no_weather_scene =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 3,
             scene_epoch: 1,
             world_ref: ctx.source,
             world_api: TestSource,
             config: scene_config(),
             clock: {TestClock, ctx.clock},
             body_store: {MmoTest.BodyStore, store: ctx.store}
           ]},
          id: :scene_no_weather
        )
      )

    await(fn -> Scene.observe(no_weather_scene).initialized end)
    pid = %Session.Identity{session_epoch: 99, scene_id: 3, scene_epoch: 1}
    {_p, _start} = join_and_anchor(no_weather_scene, ctx.clock, pid, 909, "player")

    assert_receive {:mmo_reliable, ^pid, 1,
                    %Session.WorldClock{identity: ^pid, day_duration_s: 4_200}},
                   2_000
  end

  @tag :transfer
  test "跨 Scene 移交：准备态不提前发新 identity 天气帧，激活后立即以新 identity 下发最新时钟与天气", ctx do
    cfg2 =
      scene_config(%{
        "travel_min_m" => [3.0, -30.0, -30.0],
        "spawn_probes_m" => [[5.0, 10.0, 2.0]]
      })

    scene2 =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 9,
             world_ref: ctx.source,
             world_api: TestSource,
             weather_ref: ctx.weather_name,
             weather_pg_scope: ctx.pg_scope,
             weather_ets_table: ctx.ets_table,
             config: cfg2,
             clock: {TestClock, ctx.clock},
             body_store: {MmoTest.BodyStore, store: ctx.store}
           ]},
          id: :scene_2
        )
      )

    await(fn -> Scene.observe(scene2).initialized and :sys.get_state(scene2).weather != nil end)
    {:ok, endpoint} = Scene.neighbour_endpoint(scene2)
    :ok = Scene.connect_neighbour(ctx.scene, endpoint.pid, 0, endpoint)

    old_id = %Session.Identity{session_epoch: 10, scene_id: 1, scene_epoch: 7}
    new_id = %Session.Identity{session_epoch: 11, scene_id: 2, scene_epoch: 9}

    {p1, start} = join_and_anchor(ctx.scene, ctx.clock, old_id, 301, "player")
    assert_receive {:mmo_reliable, ^old_id, 1, %Session.WorldClock{}}, 2_000
    assert_receive {:mmo_reliable, ^old_id, 1, %Session.WeatherFrame{}}, 2_000

    Player.time_probe(p1, old_id, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    Player.ready(p1, old_id, start.baseline_transaction_seq, start.collision_revision)
    Player.observe(p1)
    tick(ctx.scene, ctx.clock)
    assert_receive {:mmo_reliable, ^old_id, 1, %Session.InputStart{}}, 2_000

    info = Player.observe(p1)

    for _ <- (Scene.observe(ctx.scene).tick + 1)..(info.origin_tick - 1),
        do: tick(ctx.scene, ctx.clock)

    frames =
      for seq <- 1..60 do
        %Movement.InputFrame{input_seq: seq, axis_x: 32767, axis_z: 0, yaw: 0, action_flags: 0}
      end

    for batch <- Enum.chunk_every(frames, 6) do
      Player.input(p1, old_id, %Movement.InputBatch{identity: old_id, frames: batch})
    end

    Player.observe(p1)
    for _ <- 1..60, do: tick(ctx.scene, ctx.clock)
    assert_receive {:mmo_transfer_request, ^old_id, ^p1, 2}, 2_000

    {:ok, cut} = Player.seal(p1, old_id)
    {:ok, _p2} = Scene.prepare_transfer(scene2, new_id, cut, self())

    assert {:ok, _} =
             WeatherServer.set_override(ctx.weather_name, %{precipitation_mm_per_h: 9.0},
               transition_s: 10
             )

    refute_receive {:mmo_reliable, ^new_id, 1, %Session.WeatherFrame{}}, 100

    {:ok, observer} = Scene.detach_transfer(ctx.scene, old_id, new_id)
    :ok = Scene.activate_transfer(scene2, new_id, observer)

    assert_receive {:mmo_reliable, ^new_id, 1, %Session.WorldClock{identity: ^new_id}}, 2_000

    assert_receive {:mmo_reliable, ^new_id, 1,
                    %Session.WeatherFrame{identity: ^new_id, source: 1} = transferred},
                   2_000

    assert_in_delta transferred.to.precipitation_mm_per_h, 9.0, 1.0e-9
  end

  test "空间平滑同步：不同海拔玩家收到不同局部 WeatherFrame 且与 NPC 同源，移动超阈值链式续推零跳变", ctx do
    # 建一个有高低两层地面的测试场景：x=0..15 在 y=0（山谷），x=16..31 在 y=15（高台，差 15m > 10m 阈值）
    high_low_snapshot = %Voxel.CanonicalSnapshot{
      content_version: 12,
      transaction_seq: 0,
      l0_min: {-1, -1, -1},
      l0_max_exclusive: {1, 1, 1},
      chunks: [
        %Voxel.ChunkOccupancy{
          coord: {0, 0, 0},
          n: 16,
          scale_m: 1.0,
          origin_m: {0.0, 0.0, 0.0},
          cells:
            for(_z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 0, do: 1, else: 0)>>)
        },
        %Voxel.ChunkOccupancy{
          coord: {1, 0, 0},
          n: 16,
          scale_m: 1.0,
          origin_m: {16.0, 0.0, 0.0},
          cells:
            for(_z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 14, do: 1, else: 0)>>)
        }
      ],
      regions: for(x <- -1..0, y <- -1..0, z <- -1..0, do: {{x, y, z}, <<>>})
    }

    sp_clock = :atomics.new(1, signed: true)
    sp_source = start_supervised!(Supervisor.child_spec({TestSource, high_low_snapshot}, id: :sp_src))

    sp_cfg =
      scene_config(%{
        "spawn_probes_m" => [[2.0, 8.0, 2.0], [20.0, 25.0, 2.0]],
        "travel_max_exclusive_m" => [30.0, 30.0, 30.0]
      })

    sp_scene =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 9,
             scene_epoch: 1,
             world_ref: sp_source,
             world_api: TestSource,
             weather_ref: ctx.weather_name,
             weather_pg_scope: ctx.pg_scope,
             weather_ets_table: ctx.ets_table,
             config: sp_cfg,
             clock: {TestClock, sp_clock},
             body_store: {MmoTest.BodyStore, store: ctx.store}
           ]},
          id: :scene_spatial
        )
      )

    await(fn -> Scene.observe(sp_scene).initialized and :sys.get_state(sp_scene).weather != nil end)

    low_id = %Session.Identity{session_epoch: 51, scene_id: 9, scene_epoch: 1}
    high_id = %Session.Identity{session_epoch: 52, scene_id: 9, scene_epoch: 1}

    {p_low, _} = join_and_anchor(sp_scene, sp_clock, low_id, 501, "player")
    assert_receive {:mmo_reliable, ^low_id, 1, %Session.WorldClock{}}, 2_000
    assert_receive {:mmo_reliable, ^low_id, 1, %Session.WeatherFrame{} = f_low}, 2_000

    {p_high, _} = join_and_anchor(sp_scene, sp_clock, high_id, 502, "player")
    assert_receive {:mmo_reliable, ^high_id, 1, %Session.WorldClock{}}, 2_000
    assert_receive {:mmo_reliable, ^high_id, 1, %Session.WeatherFrame{} = f_high}, 2_000

    pos_low = Player.observe(p_low).state.position
    pos_high = Player.observe(p_high).state.position
    dy = elem(pos_high, 1) - elem(pos_low, 1)
    assert dy > 10.0

    # 高海拔玩家比低海拔玩家精确更冷 0.0065 * dy，且两者各自与 NPC 无锁 ETS sample_at 逐位一致！
    assert_in_delta f_low.from.air_temperature_c - f_high.from.air_temperature_c,
                    0.0065 * dy,
                    1.0e-5

    {:ok, npc_low} = WeatherServer.sample_at(ctx.ets_table, pos_low, f_low.t0_us)
    {:ok, npc_high} = WeatherServer.sample_at(ctx.ets_table, pos_high, f_high.t0_us)
    assert_in_delta f_low.from.air_temperature_c, npc_low.air_temperature_c, 1.0e-9
    assert_in_delta f_high.from.air_temperature_c, npc_high.air_temperature_c, 1.0e-9

    # 静止推进 2 秒（120 tick）：两玩家均不触发额外空间包
    for _ <- 1..120, do: tick(sp_scene, sp_clock)
    refute_receive {:mmo_reliable, ^low_id, 1, %Session.WeatherFrame{}}, 50
    refute_receive {:mmo_reliable, ^high_id, 1, %Session.WeatherFrame{}}, 50

    # 模拟玩家爬升 +20 m（> 10 m 死区且仍在 travel 边界内）：下一拍立即链式推 2s 过渡帧，from 与上一帧在 t0 处插值零跳变，to 降温 0.13°C
    :sys.replace_state(p_low, fn st ->
      put_in(st.state.position, {elem(pos_low, 0), elem(pos_low, 1) + 20.0, elem(pos_low, 2)})
    end)

    for _ <- 1..3, do: tick(sp_scene, sp_clock)
    assert_receive {:mmo_reliable, ^low_id, 1, %Session.WeatherFrame{} = f_moved}, 2_000

    expected_from =
      MmoContracts.Weather.interpolate(
        f_low.from,
        f_low.to,
        f_low.t0_us,
        f_low.t1_us,
        f_moved.t0_us
      )

    assert_in_delta f_moved.from.air_temperature_c, expected_from.air_temperature_c, 1.0e-9
    assert f_moved.t1_us - f_moved.t0_us == 2_000_000
    assert_in_delta expected_from.air_temperature_c - f_moved.to.air_temperature_c, 0.0065 * 20.0, 0.02

    # 推进 2.1 秒（126 tick）到达 settle 终点，补发 1 帧稳态帧覆盖剩余宏观周期，之后静默
    for _ <- 1..126, do: tick(sp_scene, sp_clock)
    assert_receive {:mmo_reliable, ^low_id, 1, %Session.WeatherFrame{} = f_settled}, 2_000
    assert f_settled.t1_us >= f_settled.t0_us + 1_000_000
    for _ <- 1..15, do: tick(sp_scene, sp_clock)
    refute_receive {:mmo_reliable, ^low_id, 1, %Session.WeatherFrame{}}, 50
  end
end
