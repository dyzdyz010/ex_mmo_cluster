defmodule SceneServer.Movement.SurfaceResponseTest do
  @moduledoc """
  分类：Test-only（动量切片 4 真实模块集成测试，Testing.md §2.2）。
  真实生产 `VoximMovement` Rustler NIF + `Player` + `Body` + `CollisionUpdates`：
  1. 10 m 坠落刚性面 (`Rigid = 1`) vs 软垫 (`Cushion = 3`, `d_surface = 0.70 m`)：
     软垫经真实 `Body.mechanical_wound/1` 将外伤深度 `body_depth` 降低约 60–75%，日志带出 `surface_class` 与 `surface_stop_m`。
  2. 冰面 (`Ice = 2`) 冲刺松键滑行距离远大于刚性面 (`Rigid = 1`)，且低水平冲量（120 N·s）可推动冰面角色而被刚性面静抓地完全抗住。
  3. 深水池（3 m 满水 `136`）10 m 坠落经纯水体阻力制动至安全触底速度（零 `NewImpact` 创伤、`life == 100`），
     无浮力沉底贴地（`grounded == 1`、`water_immersion == 1.0`）；齐腰浅水（`0x80 | 7 = 135`）水平步行保持贴地且明显慢于干燥地面（`< 0.8 * speed`）。
  4. 浅水（0.375 m = 3 层 `131`）10 m 坠落仍高接近速度触底产生 `NewImpact` 腿伤。
  5. 历史版本回放：`CollisionUpdates` 在 `revision R+1` 将石面换料为冰面后，`revision R` 仍保持刚性面不变。
  """
  use ExUnit.Case, async: false
  @moduletag :t0
  import ExUnit.CaptureLog

  alias MmoContracts.{Movement, Session}
  alias MmoContracts.Voxel.{CanonicalDelta, CanonicalSnapshot, ChunkOccupancy}
  alias SceneServer.Body
  alias SceneServer.Movement.{CollisionUpdates, InputSlots, Player}
  alias SceneServer.Native.VoximMovement, as: Physics

  @profile_tuple {
    0.35,
    0.9,
    8.0,
    20.48,
    20.0,
    15.0,
    8.0,
    2.0,
    0.35,
    9.8,
    7.0,
    1.0,
    0.2,
    0.01,
    0.7812980937412168,
    74.4,
    0.6,
    0.0058,
    60.0
  }

  @profile_struct %Session.Profile{
    radius: 0.35,
    half_height: 0.9,
    speed: 8.0,
    acceleration: 20.48,
    braking: 20.0,
    air_braking: 15.0,
    friction: 8.0,
    braking_friction_factor: 2.0,
    air_control: 0.35,
    gravity: 9.8,
    jump_speed: 7.0,
    step_height: 1.0,
    snap_distance: 0.2,
    skin: 0.01,
    slope_radians: 0.7812980937412168,
    mass_kg: 74.4,
    ground_slide_friction: 0.6,
    air_drag_coeff: 0.0058,
    max_speed_mps: 60.0,
    fixed_hz: 60
  }

  defmodule FixedClock do
    def now(_), do: 200_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp layer_chunk(coord, layer_fn) do
    cells =
      for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<layer_fn.(y)::8>>

    {cx, cy, cz} = coord

    %ChunkOccupancy{
      coord: coord,
      n: 16,
      scale_m: 1.0,
      origin_m: {cx * 16.0, cy * 16.0, cz * 16.0},
      cells: cells
    }
  end

  defp floor_chunks(surface_class, coords \\ [{0, 0, 0}, {1, 0, 0}]) do
    Enum.map(coords, fn coord ->
      layer_chunk(coord, fn y -> if y == 0, do: surface_class, else: 0 end)
    end)
  end

  defp build_player(body_store, chunks, cid, position, grounded) do
    snapshot = %CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {2, 1, 1},
      chunks: chunks,
      regions: []
    }

    updates = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      combat_scope: domain,
      profile: @profile_struct,
      profile_tuple: @profile_tuple,
      spawn_min_y: -50.0
    }

    {:ok, state} =
      Player.init(
        id: cid,
        body_store: body_store,
        epoch: 1,
        kind: 0,
        identity: identity(),
        scene: self(),
        gate: self(),
        replication: self(),
        scene_id: 1,
        scene_epoch: 1,
        sink: Sink,
        clock: {FixedClock, nil},
        time_origin: 0,
        time_mono_origin: 0,
        mono_origin: 0,
        updates: updates,
        config: config,
        content_version: 1,
        probe: {3.0, 4.0, 3.0}
      )

    %{
      state
      | state: %Session.State{
          position: position,
          velocity: {0.0, 0.0, 0.0},
          grounded: grounded,
          yaw: 0
        },
        origin: 1,
        tick: 0,
        simulation_tick: 0,
        simulation_revision: 1,
        baseline: {0, 1},
        ready: true,
        clock_ready: true,
        slots: InputSlots.new(identity(), 1),
        climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []}
    }
  end

  defp step_ticks(state, ticks, input_fn \\ fn _ -> {0, 0, 0} end) do
    Enum.reduce(ticks, state, fn t, acc ->
      {ax, az, flags} = input_fn.(t)

      frame = %Movement.InputFrame{
        input_seq: t,
        axis_x: ax,
        axis_z: az,
        yaw: 0,
        action_flags: flags
      }

      arrived = div((t - 1) * 1_000_000, 60)

      {:noreply, acc} =
        Player.handle_cast(
          {:input, acc.identity, %Movement.InputBatch{identity: acc.identity, frames: [frame]},
           arrived},
          acc
        )

      {:noreply, acc} =
        Player.handle_info(
          {:timeline, t, acc.updates.transaction_seq, acc.updates.revision, [], []},
          acc
        )

      acc
    end)
  end

  defp contact_logs(log) do
    log
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/(\{.*"event":"movement_contact".*\})/, line) do
        [_, json] -> [Jason.decode!(json)]
        _ -> []
      end
    end)
  end

  test "10 m 坠落软垫（Cushion = 3, d_surface = 0.70 m）经真实 Body.mechanical_wound 减伤约 60–75%",
       %{body_store: bs} do
    start_pos = {8.0, 1.0 + 0.9 + 0.01 + 10.0, 8.0}

    {rigid_final, rigid_log} =
      with_log([level: :info], fn ->
        build_player(bs, floor_chunks(1, [{0, 0, 0}]), 8001, start_pos, 0)
        |> step_ticks(1..120)
      end)

    {cushion_final, cushion_log} =
      with_log([level: :info], fn ->
        build_player(bs, floor_chunks(3, [{0, 0, 0}]), 8002, start_pos, 0)
        |> step_ticks(1..120)
      end)

    assert rigid_final.state.grounded == 1
    assert cushion_final.state.grounded == 1

    rigid_depth = rigid_final.body.traumas[:legs].depth
    cushion_depth = cushion_final.body.traumas[:legs].depth
    reduction = 1.0 - cushion_depth / rigid_depth

    assert rigid_depth > 0.30
    assert cushion_depth > 0.05
    assert reduction >= 0.60 and reduction <= 0.75
    assert Body.life(cushion_final.body) > Body.life(rigid_final.body) + 15

    [rigid_event] = contact_logs(rigid_log)
    [cushion_event] = contact_logs(cushion_log)
    assert rigid_event["surface_class"] == 1
    assert_in_delta rigid_event["surface_stop_m"], 0.0, 1.0e-9
    assert cushion_event["surface_class"] == 3
    assert_in_delta cushion_event["surface_stop_m"], 0.70, 1.0e-9
    assert_in_delta cushion_event["water_immersion"], 0.0, 1.0e-9

    {:reply, obs_rigid, _} = Player.handle_call(:observe, nil, rigid_final)
    {:reply, obs_cushion, _} = Player.handle_call(:observe, nil, cushion_final)
    assert obs_rigid.foot_surface_class == 1
    assert obs_cushion.foot_surface_class == 3
    assert_in_delta obs_cushion.water_immersion, 0.0, 1.0e-9
  end

  test "冰面（Ice = 2）滑行距离远大于刚性面（Rigid = 1），且低水平冲量（120 N·s）在冰面可推动、刚性面抗住",
       %{body_store: bs} do
    start_pos = {2.0, 1.91, 8.0}

    # 1. 冲刺 150 拍达到满速 8 m/s 后松键滑行 150 拍：同初速下冰面低摩擦与低牵引滑行距离远大于刚性面（> 5x）。
    sprint_then_coast = fn t -> if t <= 150, do: {32767, 0, 0}, else: {0, 0, 0} end
    runway = [{0, 0, 0}, {1, 0, 0}, {2, 0, 0}]

    rigid_sprint =
      build_player(bs, floor_chunks(1, runway), 8011, start_pos, 1)
      |> step_ticks(1..150, sprint_then_coast)

    ice_sprint =
      build_player(bs, floor_chunks(2, runway), 8012, start_pos, 1)
      |> step_ticks(1..150, sprint_then_coast)

    assert_in_delta elem(rigid_sprint.state.velocity, 0), 8.0, 0.05
    assert_in_delta elem(ice_sprint.state.velocity, 0), 8.0, 0.05

    rigid_after = step_ticks(rigid_sprint, 151..300, sprint_then_coast)
    ice_after = step_ticks(ice_sprint, 151..300, sprint_then_coast)

    rigid_coast = elem(rigid_after.state.position, 0) - elem(rigid_sprint.state.position, 0)
    ice_coast = elem(ice_after.state.position, 0) - elem(ice_sprint.state.position, 0)

    assert ice_coast > rigid_coast * 5.0
    assert ice_coast > 7.0
    assert rigid_coast < 2.0

    {:reply, obs_ice, _} = Player.handle_call(:observe, nil, ice_after)
    assert obs_ice.foot_surface_class == 2

    # 2. 低水平冲量 120 N·s（介于冰面 J_brace≈12.4 与刚性面 J_brace≈148.7 之间）：
    # 经真实 Player receive_effect 投递外力冲量，刚性面纹丝不动，冰面被显著推滑。
    push_player = fn surface_class, cid ->
      p0 = build_player(bs, floor_chunks(surface_class), cid, {4.0, 1.91, 8.0}, 1)
      ref = make_ref()

      effect = %{
        key: {:ice_push_test, cid},
        actor: %{cid: 999, identity: identity(), position: {2.5, 1.9, 8.0}},
        target: %{id: cid, identity: identity(), life_generation: p0.life_generation},
        impulse_ns: {120.0, 0.0, 0.0},
        source_kind: 0,
        energy_j: 0.0
      }

      {:noreply, p1} = Player.handle_call({:receive_effect, effect}, {self(), ref}, p0)
      p_after1 = step_ticks(p1, [1])
      assert_receive {^ref, {:ok, _receipt}}, 1_000
      vx1 = elem(p_after1.state.velocity, 0)
      p2 = step_ticks(p_after1, 2..60)
      {vx1, elem(p2.state.position, 0) - 4.0}
    end

    {rigid_vx1, rigid_push_dx} = push_player.(1, 8013)
    {ice_vx1, ice_push_dx} = push_player.(2, 8014)

    assert abs(rigid_vx1) < 1.0e-6
    assert rigid_push_dx < 1.0e-6
    assert ice_vx1 > 1.2

    # 手算冰面减速 a = 20.0*0.18 + 0.05*9.8 = 4.09 m/s²，v0≈1.38 m/s 滑行约 0.23–0.25 m。
    assert ice_push_dx > 0.20
  end

  test "深水（3 m）10 m 坠落经水体阻力安全沉底零创伤（无浮力）且齐腰浅水（0x80|7）水平涉水显著减速",
       %{body_store: bs} do
    # y=0 实心池底（顶面 y=1.0 m），y=1,2,3 满水（136），水面在 y=4.0 m。
    deep_pool =
      layer_chunk({0, 0, 0}, fn
        0 -> 1
        y when y in 1..3 -> 136
        _ -> 0
      end)

    # 1. 从水面以上 10 m 坠落（胶囊底 14.0 m → 中心 14.9 m），落水后由纯水体阻力减速沉底并贴地。
    start_pos = {8.0, 4.0 + 0.9 + 10.0, 8.0}

    {settled, pool_log} =
      with_log([level: :info], fn ->
        build_player(bs, [deep_pool], 8021, start_pos, 0)
        |> step_ticks(1..300)
      end)

    assert settled.body.traumas == %{}
    assert Body.life(settled.body) == 100
    assert settled.state.grounded == 1
    assert_in_delta elem(settled.state.position, 1), 1.9, 0.1

    {:reply, obs_bottom, _} = Player.handle_call(:observe, nil, settled)
    assert_in_delta obs_bottom.water_immersion, 1.0, 1.0e-6

    # 触底接触日志中，法向接近速度 u_n 已被水体阻力制动到 ~2 m/s（远低于 9 m/s 脚部安全阈值），创伤深度为 0。
    [pool_event] = contact_logs(pool_log)
    assert pool_event["u_n"] > 0.5 and pool_event["u_n"] < 4.0
    assert_in_delta pool_event["body_depth"], 0.0, 1.0e-9
    assert_in_delta pool_event["water_immersion"], 1.0, 1.0e-6

    # 2. 齐腰浅水（0x80 | 7 = 135，水深 0.875 m）水平步行：保持贴地且稳态速度明显低于干燥地面（< 0.8 * speed）。
    runway = [{0, 0, 0}, {1, 0, 0}]

    waist_chunks =
      Enum.map(runway, fn coord ->
        layer_chunk(coord, fn
          0 -> 1
          1 -> Bitwise.bor(0x80, 7)
          _ -> 0
        end)
      end)

    walk_pos = {2.0, 1.91, 8.0}
    walk_input = fn _ -> {32767, 0, 0} end

    dry_walk =
      build_player(bs, floor_chunks(1, runway), 8022, walk_pos, 1)
      |> step_ticks(1..120, walk_input)

    wade_walk =
      build_player(bs, waist_chunks, 8023, walk_pos, 1)
      |> step_ticks(1..120, walk_input)

    assert dry_walk.state.grounded == 1
    assert wade_walk.state.grounded == 1

    dry_vx = elem(dry_walk.state.velocity, 0)
    wade_vx = elem(wade_walk.state.velocity, 0)

    assert_in_delta dry_vx, @profile_struct.speed, 0.05
    assert wade_vx > 0.5
    assert wade_vx < 0.8 * @profile_struct.speed
    assert wade_vx < 0.8 * dry_vx

    {:reply, obs_wade, _} = Player.handle_call(:observe, nil, wade_walk)
    assert obs_wade.water_immersion > 0.4 and obs_wade.water_immersion < 0.6
  end

  test "浅水（0.375 m = 3 层 131）10 m 坠落仍触底产生 NewImpact 创伤", %{body_store: bs} do
    # y=0 实心池底（顶面 y=1.0 m），y=1 为 3 层浅水（131 = 0x80 | 3，水深 0.375 m）。
    shallow_pool =
      layer_chunk({0, 0, 0}, fn
        0 -> 1
        1 -> 131
        _ -> 0
      end)

    start_pos = {8.0, 1.0 + 0.9 + 0.01 + 10.0, 8.0}
    final = build_player(bs, [shallow_pool], 8031, start_pos, 0) |> step_ticks(1..120)

    assert final.state.grounded == 1
    assert final.body.traumas[:legs] != nil
    assert final.body.traumas[:legs].depth > 0.20
    assert Body.life(final.body) < 85
  end

  test "CollisionUpdates 历史回放：revision R+1 将石面换料为冰面不改变 revision R 的历史表面响应" do
    stone_chunk = layer_chunk({0, 0, 0}, fn y -> if y == 0, do: 1, else: 0 end)
    ice_chunk = layer_chunk({0, 0, 0}, fn y -> if y == 0, do: 2, else: 0 end)

    snapshot = %CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      chunks: [stone_chunk],
      regions: []
    }

    u1 = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)

    delta = %CanonicalDelta{
      transaction_seq: 1,
      transaction: %{seq: 1, entries: [], coarse: []},
      chunks: [ice_chunk],
      solid_ops: []
    }

    {u2, events} = u1 |> CollisionUpdates.enqueue(delta, 10) |> CollisionUpdates.consume(10)
    u2 = CollisionUpdates.record_tick(u2, 10, events)

    assert u2.revision == 2

    {w_rev1, 1} = CollisionUpdates.at_tick(u2, 5)
    {w_rev2, 2} = CollisionUpdates.at_tick(u2, 10)

    stand = {{8.0, 1.91, 8.0}, {0.0, 0.0, 0.0}, 1}

    [{1, _, _, energy_rev1}] =
      Physics.step_characters(w_rev1, @profile_tuple, [{1, stand, {0.0, 0.0, 0}, 1.0, 1.0, []}])

    [{1, _, _, energy_rev2}] =
      Physics.step_characters(w_rev2, @profile_tuple, [{1, stand, {0.0, 0.0, 0}, 1.0, 1.0, []}])

    # 10-tuple EnergyTuple 末位（index 9）为 foot_surface_class：rev 1 仍为刚性(1)，rev 2 为冰面(2)。
    assert elem(energy_rev1, 9) == 1
    assert elem(energy_rev2, 9) == 2

    # 同一 120 N·s 水平冲量在 rev 1（石）被抓地吸收，在 rev 2（冰）产生明显滑移速度。
    [{1, {_, {vx_rev1, _, _}, _}, _, _}] =
      Physics.step_characters(w_rev1, @profile_tuple, [
        {1, stand, {0.0, 0.0, 0}, 1.0, 1.0, [{{120.0, 0.0, 0.0}, 0}]}
      ])

    [{1, {_, {vx_rev2, _, _}, _}, _, _}] =
      Physics.step_characters(w_rev2, @profile_tuple, [
        {1, stand, {0.0, 0.0, 0}, 1.0, 1.0, [{{120.0, 0.0, 0.0}, 0}]}
      ])

    assert abs(vx_rev1) < 1.0e-6
    assert vx_rev2 > 1.0
  end
end
