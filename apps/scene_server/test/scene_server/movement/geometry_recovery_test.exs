defmodule SceneServer.Movement.GeometryRecoveryTest do
  @moduledoc """
  只测试（1b 几何变更触发有界恢复 + 显式 Embedded + 双端锁步对齐，Testing.md §2.1–2.2）：
  - 直接验证 `SceneServer.Native.VoximMovement.recover_geometry/4`（单雪格恢复、两格夹缝恢复/Embedded、低顶 (12,514,22) 禁穿顶）；
  - 验证 `SceneServer.Movement.Player` 在普通无几何变更帧零额外 `recover_geometry` 调用；
  - 验证几何变更把角色围堵入两格夹缝时，Player 在对应 `apply_tick` 显式进入 `embedded: true`，
    速度立即清零且持续 60 拍不累积假重力/不产假撞伤、保留输入 ACK 与转向 `yaw` 更新、向 NPC 推送权威 `{:mmo_embedded, identity, true}`；
  - 验证后续碰撞变更挖出净空后，Player 在新 `apply_tick` 脱离 `embedded` 并恢复正常运动（推 `{:mmo_embedded, identity, false}`）；
  - 验证在 `embedded: true` 期间 `teleport_to_spawn` / `Relocate` 重定位契约正常工作并清除 `embedded`。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Movement, Session, Voxel}
  alias SceneServer.Movement.{CollisionUpdates, InputSlots, Player}
  alias SceneServer.Native.VoximMovement, as: Physics

  defmodule Clock do
    def now(_), do: 200_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  defmodule CountingNative do
    defdelegate new_world(), to: Physics
    defdelegate set_chunks(world, operations), to: Physics
    defdelegate apply_updates(world, chunk_ops, solid_ops), to: Physics
    defdelegate kinematic_dv_bound(world), to: Physics
    defdelegate query_bounds(profile, state, impulse_dv_bound), to: Physics
    defdelegate query_bounds(profile, state, impulse_dv_bound, kinematic_dv_bound), to: Physics
    defdelegate constrain_travel(previous, next, travel), to: Physics
    defdelegate find_spawn(world, profile, probe, min_y), to: Physics

    def step_characters(world, profile, inputs) do
      send(self(), {:native_step, inputs})
      Physics.step_characters(world, profile, inputs)
    end

    def recover_geometry(world, profile, state, travel) do
      result = Physics.recover_geometry(world, profile, state, travel)
      send(self(), {:native_recover, state, result})
      result
    end
  end

  @profile_tuple {0.35, 0.9, 8.0, 20.48, 20.0, 15.0, 8.0, 2.0, 0.35, 9.8, 7.0, 1.0, 0.2, 0.01,
                  0.7812980937412168, 74.4, 0.6, 0.0058, 60.0}
  @travel {{-100.0, 450.0, -100.0}, {100.0, 600.0, 100.0}}

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp chunk_from_cells(coord, origin, solid_cells) do
    set = MapSet.new(solid_cells)
    {ox, oy, oz} = origin

    cells =
      for lz <- 0..15,
          ly <- 0..15,
          lx <- 0..15,
          into: <<>>,
          do: <<if(MapSet.member?(set, {ox + lx, oy + ly, oz + lz}), do: 1, else: 0)>>

    %Voxel.ChunkOccupancy{
      coord: coord,
      n: 16,
      scale_m: 1.0,
      origin_m: {ox * 1.0, oy * 1.0, oz * 1.0},
      cells: cells
    }
  end

  defp floor_chunk do
    cells = for x <- 8..15, z <- 18..27, do: {x, 511, z}
    chunk_from_cells({0, 31, 1}, {0, 496, 16}, cells)
  end

  defp upper_chunk(cells), do: chunk_from_cells({0, 32, 1}, {0, 512, 16}, cells)

  defp build_player(body_store, initial_upper_cells, start_pos) do
    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 7, 0},
      l0_max_exclusive: {1, 9, 1},
      chunks: [floor_chunk(), upper_chunk(initial_upper_cells)],
      regions: []
    }

    updates = CollisionUpdates.new(CountingNative) |> CollisionUpdates.initialize(snapshot)

    config = %{
      streaming_radius: 0,
      bounds: @travel,
      travel: @travel,
      authority: @travel,
      neighbours: [],
      spawn_min_y: 450.0,
      profile: %{half_height: 0.9, radius: 0.35},
      profile_tuple: @profile_tuple
    }

    {:ok, state} =
      Player.init(
        id: 41,
        body_store: body_store,
        epoch: 1,
        kind: 1,
        identity: identity(),
        scene: self(),
        gate: self(),
        replication: self(),
        scene_id: 1,
        scene_epoch: 1,
        sink: Sink,
        clock: {Clock, nil},
        time_origin: 0,
        time_mono_origin: 0,
        mono_origin: 0,
        updates: updates,
        config: config,
        content_version: 1,
        probe: {9.5, 516.0, 20.5}
      )

    %{
      state
      | state: %Session.State{
          position: start_pos,
          velocity: {0.0, 0.0, 0.0},
          grounded: 1,
          yaw: 0
        },
        origin: 1,
        tick: 10,
        simulation_tick: 10,
        simulation_revision: 1,
        baseline: {0, 1},
        ready: true,
        clock_ready: true,
        slots: %{InputSlots.new(identity(), 1) | processed_input_seq: 10},
        climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []}
    }
  end

  defp push_input(state, seq, axis_x, axis_z, yaw) do
    frame = %Movement.InputFrame{
      input_seq: seq,
      axis_x: axis_x,
      axis_z: axis_z,
      yaw: yaw,
      action_flags: 0
    }

    arrived = div((seq - 1) * 1_000_000, 60)

    {:noreply, next} =
      Player.handle_cast(
        {:input, state.identity, %Movement.InputBatch{identity: state.identity, frames: [frame]},
         arrived},
        state
      )

    next
  end

  defp publish_collision(state, tick, seq, revision, upper_cells) do
    chunk = upper_chunk(upper_cells)
    op = {:set, chunk.coord, chunk.n, chunk.scale_m, chunk.origin_m, chunk.cells}
    world = Physics.set_chunks(state.updates.world, [op])
    delta = %Voxel.CanonicalDelta{transaction_seq: seq, transaction: %{seq: seq}, chunks: [chunk]}
    event = {<<>>, seq, revision, [chunk], delta}

    {:noreply, next} =
      Player.handle_info(
        {:timeline, tick, seq, revision, [{tick, revision, world}], [event]},
        state
      )

    next
  end

  defp advance_tick(state, tick) do
    {:noreply, next} =
      Player.handle_info(
        {:timeline, tick, state.updates.transaction_seq, state.updates.revision, [], []},
        state
      )

    next
  end

  setup do
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  test "NIF recover_geometry 覆盖单雪格脱离、低顶禁穿顶与全围堵夹缝 Embedded 清零速度" do
    base =
      Physics.new_world()
      |> Physics.set_chunks([
        {:set, floor_chunk().coord, 16, 1.0, floor_chunk().origin_m, floor_chunk().cells}
      ])

    # 单雪格 (11,512,22) 对照：水平脱离至 x >= 12.36，速度清零，grounded=1
    single_chunk = upper_chunk([{11, 512, 22}])

    single_world =
      Physics.set_chunks(base, [
        {:set, single_chunk.coord, 16, 1.0, single_chunk.origin_m, single_chunk.cells}
      ])

    trapped = {{12.048487, 512.9101, 22.36}, {0.0, -4.0, 0.0}, 0}

    assert {:recovered, {{rx, ry, _rz}, {vx, vy, vz}, 1}} =
             Physics.recover_geometry(single_world, @profile_tuple, trapped, @travel)

    assert vx == 0.0 and vy == 0.0 and vz == 0.0
    assert rx >= 12.359
    assert_in_delta ry, 512.9101, 1.0e-6

    # 低顶 (12,514,22) + 四面围墙 + 脚下 (12,512,22)：必须进入 :embedded，速度清零且绝不穿顶
    boxed_chunk =
      upper_chunk([
        {12, 512, 22},
        {12, 514, 22},
        {11, 512, 22},
        {11, 513, 22},
        {13, 512, 22},
        {13, 513, 22},
        {12, 512, 21},
        {12, 513, 21},
        {12, 512, 23},
        {12, 513, 23}
      ])

    boxed_world =
      Physics.set_chunks(base, [
        {:set, boxed_chunk.coord, 16, 1.0, boxed_chunk.origin_m, boxed_chunk.cells}
      ])

    at_center = {{12.5, 512.9101, 22.5}, {1.0, -2.0, 0.0}, 1}

    assert {:embedded, {{12.5, 512.9101, 22.5}, {evx, evy, evz}, 0}} =
             Physics.recover_geometry(boxed_world, @profile_tuple, at_center, @travel)

    assert evx == 0.0 and evy == 0.0 and evz == 0.0
  end

  test "Player 普通无变更帧零额外 recover_geometry 调用；围堵夹缝进入 Embedded 清零速度，挖开后自然脱离", ctx do
    state = build_player(ctx.body_store, [{11, 512, 22}], {12.5, 512.9101, 22.36})

    # 普通 5 拍无碰撞版本变化：必须 0 次 recover_geometry 调用
    state =
      Enum.reduce(11..15, state, fn tick, acc ->
        acc |> push_input(tick, 0, 0, 0) |> advance_tick(tick)
      end)

    refute_received {:native_recover, _, _}
    refute state.embedded

    # 在 tick=16 发布围堵夹缝（(11,512,22)+(12,512,22)+前后墙+低顶 (11,514,22)/(12,514,22)）
    enclosed = [
      {11, 512, 22},
      {12, 512, 22},
      {11, 512, 21},
      {12, 512, 21},
      {11, 512, 23},
      {12, 512, 23},
      {11, 514, 22},
      {12, 514, 22}
    ]

    state =
      %{state | state: %{state.state | position: {12.048487, 512.9101, 22.36}}}
      |> push_input(16, 32767, 0, 16384)
      |> publish_collision(16, 1, 2, enclosed)

    assert_receive {:native_recover, _, {:embedded, _}}
    assert_receive {:mmo_embedded, _, true}
    assert state.embedded == true
    assert state.state.velocity == {0.0, 0.0, 0.0}
    assert state.state.grounded == 0
    assert state.state.yaw == 16384
    assert state.slots.processed_input_seq == 16

    # 清空之前步骤记录
    flush_messages()

    # 连续 60 拍保持同一 revision：不得重复调用 recover_geometry，不得调用 step_characters，
    # 速度严格保持 0（消灭假重力 -25.86 m/s 累积），但 yaw 与输入 ACK 照常推进！
    state =
      Enum.reduce(17..76, state, fn tick, acc ->
        acc |> push_input(tick, 32767, 0, 32768) |> advance_tick(tick)
      end)

    refute_received {:native_recover, _, _}
    refute_received {:native_step, _}
    assert state.embedded == true
    assert state.state.velocity == {0.0, 0.0, 0.0}
    assert state.state.grounded == 0
    assert state.state.yaw == 32768
    assert state.slots.processed_input_seq == 76
    assert_received {:datagram, _, %Movement.OwnerAck{processed_input_seq: 75}}

    # 在 tick=77 挖除 (12,512,22)（新 revision=3）：在 apply_tick 触发恢复并退出 embedded，0 撞伤
    dug = Enum.reject(enclosed, &(&1 == {12, 512, 22}))

    state =
      state
      |> push_input(77, 0, 0, 32768)
      |> publish_collision(77, 2, 3, dug)

    assert_receive {:native_recover, _, {:recovered, _}}
    assert_receive {:mmo_embedded, _, false}
    assert state.embedded == false
    assert state.state.grounded == 1
    assert elem(state.state.position, 0) >= 12.359
    assert state.body.traumas == %{}
  end

  test "Embedded 期间 Relocate 重定位契约正常解除 embedded 并落地安全点", ctx do
    enclosed = [
      {11, 512, 22},
      {12, 512, 22},
      {11, 512, 21},
      {12, 512, 21},
      {11, 512, 23},
      {12, 512, 23},
      {11, 514, 22},
      {12, 514, 22}
    ]

    state =
      build_player(ctx.body_store, [], {12.048487, 512.9101, 22.36})
      |> push_input(11, 0, 0, 0)
      |> publish_collision(11, 1, 2, enclosed)

    assert state.embedded == true
    assert_receive {:mmo_embedded, _, true}

    # 模拟重定位（如 teleport_to_spawn / 复活）在 tick=12 落地安全柱 (9.5, 512.91, 20.5)
    spawned = %Session.State{
      position: {9.5, 512.91, 20.5},
      velocity: {0.0, 0.0, 0.0},
      grounded: 1,
      yaw: 0
    }

    state =
      %{state | revive: {12, spawned}, relocate_reason: :teleport}
      |> push_input(12, 0, 0, 0)
      |> advance_tick(12)

    assert state.embedded == false
    assert state.state.grounded == 1
    assert_in_delta elem(state.state.position, 0), 9.5, 1.0e-3
    assert_receive {:mmo_embedded, _, false}
  end

  defp flush_messages do
    receive do
      _ -> flush_messages()
    after
      0 -> :ok
    end
  end
end
