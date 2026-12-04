defmodule SceneServer.Movement.KinematicStructureTest do
  @moduledoc """
  分类：Test-only（真实模块集成测试，Testing.md §2.2）。
  动量切片 4b（C5 运动学结构支撑与推挡，Hello 55）端到端验证：
  真实生产 `VoximMovement` Rustler NIF + `CollisionUpdates` + `Player` + `Clock` + `Body`：
  1. 线性升降浮板（`:linear`, `vel_mps: {0, 3, 0}`）：零滑移上升、累计正 `work_mj` 机械功并汇报 World、起跳继承向上速度。
  2. 线性水平冲刺滑板（`:linear`, `vel_mps: {7, 0, 0}`）：刚性随行零滑移、起跳继承 7 m/s 水平速度。
  3. 旋转推门（`:revolute`）：高速扫掠推出静止角色不穿模、触发 `NewImpact` 与 `Body` 机械外伤、回报 `impulse_ns > 0` 与 `work_mj > 0`。
  4. `SessionStart` 与 `Transfer` 携带位精确 `timeline_origin_us == Clock.origin_us(state)` 及 `Clock.step_time_us/2` 整数对齐。
  5. `CollisionUpdates` 的 `apply_solid_ops` / `diff_solids` / `replace_window` / checkpoint 往返完整保留 `:linear` 与 `:revolute` 轨迹并更新 NIF 速度上界。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias MmoContracts.{Movement, Session}

  alias MmoContracts.Voxel.{
    CanonicalDelta,
    CanonicalSnapshot,
    ChunkOccupancy,
    SolidCollider,
    SolidOp
  }

  alias SceneServer.Body
  alias SceneServer.Movement.{Clock, CollisionUpdates, InputSlots, Player}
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

  @timeline_origin_us 1_700_000_000_000_000

  defmodule FixedClock do
    def now(_), do: 500_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  setup do
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  defp identity(epoch \\ 1, scene_id \\ 1),
    do: %Session.Identity{session_epoch: epoch, scene_id: scene_id, scene_epoch: 1}

  defp floor_chunk do
    cells =
      for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 0, do: 1, else: 0)>>

    %ChunkOccupancy{
      coord: {0, 0, 0},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 0.0, 0.0},
      cells: cells
    }
  end

  defp make_snapshot(seq, chunks, solids) do
    %CanonicalSnapshot{
      content_version: 1,
      transaction_seq: seq,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      chunks: chunks,
      regions: [],
      solids: solids
    }
  end

  defp make_delta(seq, solid_ops) do
    %CanonicalDelta{
      transaction_seq: seq,
      transaction: %{seq: seq, entries: [], coarse: []},
      chunks: [],
      solid_ops: solid_ops
    }
  end

  defp publish(updates, tick, delta) do
    {updates, events} =
      updates
      |> CollisionUpdates.enqueue(delta, tick)
      |> CollisionUpdates.consume(tick)

    {CollisionUpdates.record_tick(updates, tick, events), events}
  end

  defp spawn_player(body_store, cid, solids, position, grounded, opts \\ []) do
    origin_us = Keyword.get(opts, :origin_us, @timeline_origin_us)
    mono_origin = Keyword.get(opts, :mono_origin, 500_000)
    time_mono_origin = Keyword.get(opts, :time_mono_origin, 500_000)
    time_origin = origin_us - (mono_origin - time_mono_origin)

    snapshot = make_snapshot(0, [floor_chunk()], solids)
    updates = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      profile: @profile_struct,
      profile_tuple: @profile_tuple,
      spawn_min_y: -50.0
    }

    {:ok, state} =
      Player.init(
        id: cid,
        body_store: body_store,
        authority_ref: self(),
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
        time_origin: time_origin,
        time_mono_origin: time_mono_origin,
        mono_origin: mono_origin,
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

  defp step_player(state, ticks, input_fn \\ fn _ -> {0, 0, 0} end) do
    Enum.reduce(ticks, state, fn t, acc ->
      {ax, az, flags} = input_fn.(t)

      frame = %Movement.InputFrame{
        input_seq: t,
        axis_x: ax,
        axis_z: az,
        yaw: 0,
        action_flags: flags
      }

      arrived = acc.mono_origin + div((t - 1) * 1_000_000, 60)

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

  defp drain_contact_loads(acc \\ []) do
    receive do
      {:structure_contact_load, cid, pid, loads} ->
        drain_contact_loads([{cid, pid, loads} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "线性升降平台：零滑移上升、累计正 work_mj 并汇报 World、起跳继承向上速度", %{
    body_store: body_store
  } do
    # 升降板：t0 = timeline_origin_us 起以 3.0 m/s 沿 +Y 升起 6 m（2 s）。
    lift = %SolidCollider{
      seq: 301,
      n: 0,
      center_m: {8.0, 5.0, 8.0},
      half_m: {2.0, 0.15, 0.8},
      motion_kind: :linear,
      vel_mps: {0.0, 3.0, 0.0},
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 2_000_000
    }

    # tick 1 时平台位于 y = 5.0 + 3.0 * (1/60) = 5.05 m，顶面 5.20 m；步初站立在 t0 顶面 y = 5.15 m 上。
    start_y = 5.15 + 0.9 + 0.01
    state = spawn_player(body_store, 6001, [lift], {8.0, start_y, 8.0}, 1)

    assert_in_delta Physics.kinematic_dv_bound(state.updates.world), 3.0, 1.0e-9

    # 推进 60 拍（1.0 s），零输入稳站升降板。
    after_ride = step_player(state, 1..60)
    {x_ride, y_ride, z_ride} = after_ride.state.position
    {_vx_ride, vy_ride, _vz_ride} = after_ride.state.velocity

    assert after_ride.state.grounded == 1
    assert_in_delta x_ride, 8.0, 1.0e-3
    assert_in_delta z_ride, 8.0, 1.0e-3
    # 1.0 s 应抬升约 3.0 m（从 ~6.06 m 升至 ~9.06 m）。
    assert_in_delta y_ride - start_y, 3.0, 0.12
    assert_in_delta vy_ride, 3.0, 0.15

    # 验证单向载荷回报中包含正的 work_mj（手算 1 s：m·g·Δy ≈ 74.4 * 9.8 * 3.0 ≈ 2_187_360 mJ）。
    msgs = drain_contact_loads()

    lift_entries =
      for {6001, _pid, loads} <- msgs,
          entry = Map.get(loads, {301, 0}),
          entry != nil,
          do: entry

    assert lift_entries != []
    total_work_mj = Enum.reduce(lift_entries, 0, &(&1.work_mj + &2))
    total_support = Enum.reduce(lift_entries, 0, &(&1.support_ticks + &2))
    assert total_support >= 45
    assert total_work_mj > 1_500_000
    assert total_work_mj < 2_500_000

    # 第 61 拍起跳：应继承平台 3.0 m/s 向上速度，使离地 vy 明显高于静地起跳（7.0 - g*dt ≈ 6.84 m/s）。
    after_jump = step_player(after_ride, [61], fn _ -> {0, 0, 1} end)
    {_vx_j, vy_j, _vz_j} = after_jump.state.velocity
    assert after_jump.state.grounded == 0
    assert vy_j > 9.0
  end

  test "线性水平冲刺滑板：7 m/s 刚性随行零滑移，起跳继承 7 m/s 水平速度", %{
    body_store: body_store
  } do
    glider = %SolidCollider{
      seq: 302,
      n: 0,
      center_m: {8.0, 5.0, 8.0},
      half_m: {2.0, 0.15, 0.8},
      motion_kind: :linear,
      vel_mps: {7.0, 0.0, 0.0},
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 2_000_000
    }

    start_y = 5.15 + 0.9 + 0.01
    state = spawn_player(body_store, 6002, [glider], {8.0, start_y, 8.0}, 1)

    # 前 20 拍经脚底摩擦追平到 7.0 m/s，随后第 21..60 拍（40 拍 = 2/3 s）稳态零滑移随行 Δx = 7.0 * 40 / 60。
    after_catchup = step_player(state, 1..20)
    {x_20, _y_20, _z_20} = after_catchup.state.position
    assert after_catchup.state.grounded == 1
    assert_in_delta elem(after_catchup.state.velocity, 0), 7.0, 0.05

    after_ride = step_player(after_catchup, 21..60)
    {x_ride, y_ride, z_ride} = after_ride.state.position
    {vx_ride, _vy_ride, vz_ride} = after_ride.state.velocity

    assert after_ride.state.grounded == 1
    assert_in_delta x_ride - x_20, 7.0 * (40 / 60), 1.0e-3
    assert_in_delta y_ride, start_y, 0.05
    assert_in_delta z_ride, 8.0, 1.0e-3
    assert_in_delta vx_ride, 7.0, 1.0e-3
    assert_in_delta vz_ride, 0.0, 1.0e-3

    # 第 61 拍起跳：空中仍继承约 7.0 m/s 水平速度。
    after_jump = step_player(after_ride, [61], fn _ -> {0, 0, 1} end)
    {vx_j, vy_j, _vz_j} = after_jump.state.velocity
    assert after_jump.state.grounded == 0
    assert vx_j > 6.7 and vx_j < 7.2
    assert vy_j > 6.5
  end

  test "旋转推门：高速扫掠推出静止角色不穿模，触发 NewImpact 机械外伤并回报正冲量与正机械功", %{
    body_store: body_store
  } do
    # 绕 +Y 轴以 -9.0 rad/s 旋转的推门：pivot = (6.0, 2.2, 8.0)，arm = (1.2, 0, 0)，half = (1.2, 1.2, 0.12)。
    # t = 0 时门在 z = 8.0 沿 +X 伸展到 x = 8.4；omega < 0 使门向 +Z 方向横扫，r = 2.0 m 处线速度 18 m/s。
    door = %SolidCollider{
      seq: 303,
      n: 0,
      center_m: {6.0, 2.2, 8.0},
      half_m: {1.2, 1.2, 0.12},
      motion_kind: :revolute,
      arm_m: {1.2, 0.0, 0.0},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 0.0,
      omega_rad_s: -9.0,
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 400_000
    }

    # 角色静止站在地板 (y = 1.91) 上、位于门扇扫掠弧内 z = 8.75。
    state = spawn_player(body_store, 6003, [door], {8.0, 1.91, 8.75}, 1)
    assert Physics.kinematic_dv_bound(state.updates.world) > 15.0
    life_before = Body.life(state.body)

    after_push = step_player(state, 1..20)
    {_x_end, _y_end, z_end} = after_push.state.position

    # 角色必须被沿 +Z 推出扫掠区（未穿模停在原地）。
    assert z_end > 9.5

    # 相对速度系高速撞击产生 NewImpact 与机械外伤。
    assert after_push.body.traumas != state.body.traumas
    assert Body.life(after_push.body) < life_before

    # 必须向 World 单向汇报该旋转门的冲量与正机械功载荷。
    msgs = drain_contact_loads()

    door_entries =
      for {6003, _pid, loads} <- msgs,
          entry = Map.get(loads, {303, 0}),
          entry != nil,
          do: entry

    assert door_entries != []
    total_impulse = Enum.reduce(door_entries, 0.0, &(&1.impulse_ns + &2))
    total_work_mj = Enum.reduce(door_entries, 0, &(&1.work_mj + &2))
    assert total_impulse > 100.0
    assert total_work_mj > 0
  end

  test "SessionStart 与 Transfer 携带精确 timeline_origin_us == Clock.origin_us(state)，且 Clock.step_time_us 整数对齐",
       %{body_store: body_store} do
    expected_origin = 1_700_000_123_456_789
    mono_origin = 623_456
    time_mono_origin = 500_000
    time_origin = expected_origin - (mono_origin - time_mono_origin)

    snapshot = make_snapshot(0, [floor_chunk()], [])
    updates = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      profile: @profile_struct,
      profile_tuple: @profile_tuple,
      spawn_min_y: -50.0
    }

    {:ok, initial} =
      Player.init(
        id: 6004,
        body_store: body_store,
        authority_ref: self(),
        epoch: 1,
        kind: 0,
        identity: identity(1, 1),
        scene: self(),
        gate: self(),
        replication: self(),
        scene_id: 1,
        scene_epoch: 1,
        sink: Sink,
        clock: {FixedClock, nil},
        time_origin: time_origin,
        time_mono_origin: time_mono_origin,
        mono_origin: mono_origin,
        updates: updates,
        config: config,
        content_version: 1,
        probe: {3.0, 4.0, 3.0}
      )

    assert Clock.origin_us(initial) == expected_origin
    assert Clock.step_time_us(initial, 0) == expected_origin
    assert Clock.step_time_us(initial, 60) == expected_origin + 1_000_000
    assert Clock.step_time_us(initial, 7) == expected_origin + div(7 * 1_000_000, 60)

    # anchor 入场发出的 SessionStart 必须精确携带 timeline_origin_us，并能通过 Hello 55 编解码往返。
    {:noreply, anchored} = Player.handle_info({:anchor, 10, updates, 1, snapshot}, initial)

    assert_receive {:reliable, _, :control, %Session.SessionStart{} = start}
    assert start.timeline_origin_us == expected_origin
    assert {:ok, start_bytes} = Session.Codec.encode(start)
    assert {:ok, ^start} = Session.Codec.decode(start_bytes)

    # 封存移交切点 cut 必须携带 timeline_origin_us，并能组装为 Hello 55 Session.Transfer 完整往返。
    ready_state = %{
      anchored
      | origin: 1,
        slots: %{InputSlots.new(identity(1, 1), 1) | processed_input_seq: 10},
        transfer: :requested,
        authority_ref: nil
    }

    ref = make_ref()
    {:noreply, _sealed} = Player.handle_call({:seal, identity(1, 1)}, {self(), ref}, ready_state)
    assert_receive {^ref, {:ok, cut}}
    assert cut.timeline_origin_us == expected_origin

    transfer = %Session.Transfer{
      identity: identity(1, 1),
      next_identity: identity(2, 2),
      cut_tick: cut.simulation_tick,
      processed_input_seq: cut.slots.processed_input_seq,
      transaction_seq: cut.transaction_seq,
      collision_revision: cut.simulation_revision,
      state: cut.state,
      timeline_origin_us: cut.timeline_origin_us
    }

    assert transfer.timeline_origin_us == expected_origin
    assert {:ok, transfer_bytes} = Session.Codec.encode(transfer)
    assert {:ok, ^transfer} = Session.Codec.decode(transfer_bytes)
  end

  test "CollisionUpdates 完整保留 :linear 与 :revolute 轨迹，diff_solids 与 checkpoint/replace_window 往返正确且 NIF 校验非法运动体" do
    glider = %SolidCollider{
      seq: 401,
      n: 0,
      center_m: {8.0, 5.0, 8.0},
      half_m: {2.0, 0.15, 0.8},
      motion_kind: :linear,
      vel_mps: {7.0, 0.0, 0.0},
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 2_000_000
    }

    hinge_v1 = %SolidCollider{
      seq: 402,
      n: 0,
      center_m: {6.0, 2.2, 8.0},
      half_m: {1.2, 1.2, 0.12},
      motion_kind: :revolute,
      arm_m: {1.2, 0.0, 0.0},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 0.0,
      omega_rad_s: 2.0,
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 1_000_000
    }

    # 同一 (402, 0) 更改轨迹段（角速度增至 10.0 rad/s、时间段更新）。
    hinge_v2_op = %SolidOp{
      op: :set,
      seq: 402,
      n: 0,
      center_m: {6.0, 2.2, 8.0},
      half_m: {1.2, 1.2, 0.12},
      motion_kind: :revolute,
      arm_m: {1.2, 0.0, 0.0},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 0.5,
      omega_rad_s: 10.0,
      t0_us: @timeline_origin_us + 1_000_000,
      t1_us: @timeline_origin_us + 2_000_000
    }

    hinge_v2 = %SolidCollider{
      seq: 402,
      n: 0,
      center_m: hinge_v2_op.center_m,
      half_m: hinge_v2_op.half_m,
      motion_kind: :revolute,
      arm_m: hinge_v2_op.arm_m,
      axis: hinge_v2_op.axis,
      angle0_rad: hinge_v2_op.angle0_rad,
      omega_rad_s: hinge_v2_op.omega_rad_s,
      t0_us: hinge_v2_op.t0_us,
      t1_us: hinge_v2_op.t1_us
    }

    baseline =
      CollisionUpdates.new(Physics)
      |> CollisionUpdates.initialize(make_snapshot(0, [], [glider, hinge_v1]))

    assert CollisionUpdates.solids(baseline) == %{{401, 0} => glider, {402, 0} => hinge_v1}
    bound_v1 = Physics.kinematic_dv_bound(baseline.world)
    assert_in_delta bound_v1, 7.0, 1.0e-6

    # 通过 CanonicalDelta 更新铰链轨迹段。
    {u1, [{:delta, _, 2, _}]} = publish(baseline, 5, make_delta(1, [hinge_v2_op]))
    assert CollisionUpdates.solids(u1) == %{{401, 0} => glider, {402, 0} => hinge_v2}
    bound_v2 = Physics.kinematic_dv_bound(u1.world)
    # omega=10 * (|arm|=1.2 + |half|≈1.701) ≈ 29.01 m/s
    assert bound_v2 > 28.0

    # 常规 checkpoint 导出并导入：历史与最新两个版本的运动学轨迹及速度上界都必须完整恢复。
    cp = CollisionUpdates.export_checkpoint(u1, 1)
    assert {:ok, imported} = CollisionUpdates.import_checkpoint(baseline, cp)
    assert CollisionUpdates.solids(imported) == %{{401, 0} => glider, {402, 0} => hinge_v2}
    {w_rev1, 1} = CollisionUpdates.at_tick(imported, 1)
    {w_rev2, 2} = CollisionUpdates.at_tick(imported, 5)
    assert_in_delta Physics.kinematic_dv_bound(w_rev1), bound_v1, 1.0e-9
    assert_in_delta Physics.kinematic_dv_bound(w_rev2), bound_v2, 1.0e-9

    # 流送 replace_window 仅改变铰链轨迹段时，diff_solids 必须识别差异并更新 NIF，且流送 checkpoint 完整往返。
    stream0 =
      CollisionUpdates.new(Physics)
      |> CollisionUpdates.initialize_stream(make_snapshot(0, [], [glider, hinge_v1]))

    stream1 =
      CollisionUpdates.replace_window(stream0, make_snapshot(0, [], [glider, hinge_v2]), 10)

    assert CollisionUpdates.solids(stream1) == %{{401, 0} => glider, {402, 0} => hinge_v2}
    assert_in_delta Physics.kinematic_dv_bound(stream1.world), bound_v2, 1.0e-9

    stream_cp = CollisionUpdates.export_stream_checkpoint(stream1, 10)

    stream_imp =
      CollisionUpdates.import_stream_checkpoint(CollisionUpdates.new(Physics), stream_cp)

    assert CollisionUpdates.solids(stream_imp) == %{{401, 0} => glider, {402, 0} => hinge_v2}
    assert_in_delta Physics.kinematic_dv_bound(stream_imp.world), bound_v2, 1.0e-9

    # query_bounds/4 按 kinematic_dv_bound 扩展保守查询域。
    s = {{0.0, 2.0, 0.0}, {0.0, 0.0, 0.0}, 1}
    {{x0_min, _, _}, {x0_max, _, _}} = Physics.query_bounds(@profile_tuple, s, 0.0, 0.0)
    {{xk_min, _, _}, {xk_max, _, _}} = Physics.query_bounds(@profile_tuple, s, 0.0, 30.0)
    assert xk_min < x0_min and xk_max > x0_max

    # NIF 边界校验：非法 motion_kind / t1 < t0 / 越界速率 / 非单位轴 / 负 kinematic_dv_bound 全部拒收。
    empty = Physics.new_world()

    for bad_op <- [
          {:set, 1, 0, :linear, {0.0, 0.0, 0.0}, {1.0, 1.0, 1.0}, {1.0, 0.0, 0.0},
           {0.0, 1.0, 0.0}, 0.0, 0.0, 200, 100},
          {:set, 1, 0, :linear, {0.0, 0.0, 0.0}, {1.0, 1.0, 1.0}, {61.0, 0.0, 0.0},
           {0.0, 1.0, 0.0}, 0.0, 0.0, 100, 200},
          {:set, 1, 0, :revolute, {0.0, 0.0, 0.0}, {1.0, 1.0, 1.0}, {1.0, 0.0, 0.0},
           {0.0, 2.0, 0.0}, 0.0, 5.0, 100, 200},
          {:set, 1, 0, :revolute, {0.0, 0.0, 0.0}, {1.0, 1.0, 1.0}, {1.0, 0.0, 0.0},
           {0.0, 1.0, 0.0}, 0.0, 21.0, 100, 200},
          {:set, 1, 0, :unknown, {0.0, 0.0, 0.0}, {1.0, 1.0, 1.0}, {0.0, 0.0, 0.0},
           {0.0, 1.0, 0.0}, 0.0, 0.0, 100, 200}
        ] do
      assert_raise ArgumentError, fn -> Physics.set_structures(empty, [bad_op]) end
    end

    assert_raise ArgumentError, fn -> Physics.query_bounds(@profile_tuple, s, 0.0, -1.0) end
  end
end
