defmodule SceneServer.Movement.StructureCollisionTest do
  @moduledoc """
  分类：Test-only（真实模块集成测试，Testing.md §2.2）。
  真实 `CollisionUpdates` + 真实 `Player` + 生产 `VoximMovement` NIF：
  1. `CollisionUpdates` 从 `CanonicalSnapshot.solids` 初始化、消费 `CanonicalDelta.solid_ops`
     （`:set` / `:remove`）并推进 `collision_revision`，同时在常规与流送 checkpoint 导入导出中完整保留。
  2. 玩家走向静止 `contact_shield` 被物理阻挡，并单向汇报 `{:structure_contact_load, cid, ref, loads}`（含 `impulse_ns > 0` 与 `weight_n`）。
  3. 玩家站立在静止 `semblance_bridge` 上持续获得支撑并汇报 `support_ticks > 0`；收到 `SolidOp(:remove)` 后
     下发带 `solid_ops` 的 `CollisionApplied`，随后玩家自由坠落至桥面以下。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias MmoContracts.{Movement, Session, Voxel}

  alias MmoContracts.Voxel.{
    CanonicalDelta,
    CanonicalSnapshot,
    ChunkOccupancy,
    SolidCollider,
    SolidOp
  }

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

  defmodule Clock do
    def now(_), do: 200_000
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

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp floor_chunk do
    # y=0 层铺满实心（顶面 y = 1.0 m，覆盖 x,z ∈ [0, 16)）。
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

  defp supported_at?(updates, tick, {x, y, z}, min_y) do
    {world, _rev} = CollisionUpdates.at_tick(updates, tick)
    match?({:ok, _}, Physics.find_spawn(world, @profile_tuple, {x, y, z}, min_y))
  end

  defp spawn_player(body_store, cid, solids, position, grounded) do
    snapshot = make_snapshot(0, [floor_chunk()], solids)
    updates = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      profile: %{
        half_height: 0.9,
        radius: 0.35,
        slope_radians: 0.7812980937412168,
        mass_kg: 74.4,
        gravity: 9.8
      },
      profile_tuple: @profile_tuple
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
        clock: {Clock, nil},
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

  defp drain_contact_loads(acc \\ []) do
    receive do
      {:structure_contact_load, cid, pid, loads} ->
        drain_contact_loads([{cid, pid, loads} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "CollisionUpdates 初始化 solids、按 solid_ops 推进版本，且常规与流送 checkpoint 完整往返" do
    bridge1 = %SolidCollider{seq: 10, n: 0, center_m: {8.0, 5.0, 8.0}, half_m: {2.0, 0.15, 0.8}}
    bridge2 = %SolidCollider{seq: 20, n: 0, center_m: {14.0, 5.0, 8.0}, half_m: {2.0, 0.15, 0.8}}

    baseline =
      CollisionUpdates.new(Physics)
      |> CollisionUpdates.initialize(make_snapshot(0, [], [bridge1]))

    assert supported_at?(baseline, 1, {8.0, 7.0, 8.0}, 3.0)
    refute supported_at?(baseline, 1, {14.0, 7.0, 8.0}, 3.0)

    # 仅 solid_ops(:set) 无 chunk 变化也必须推进 collision_revision
    {u1, [{:delta, _, 2, _}]} =
      publish(
        baseline,
        5,
        make_delta(1, [
          %SolidOp{op: :set, seq: 20, n: 0, center_m: bridge2.center_m, half_m: bridge2.half_m}
        ])
      )

    assert u1.revision == 2
    refute supported_at?(u1, 4, {14.0, 7.0, 8.0}, 3.0)
    assert supported_at?(u1, 5, {14.0, 7.0, 8.0}, 3.0)

    # 移除 bridge1
    {u2, [{:delta, _, 3, _}]} =
      publish(u1, 9, make_delta(2, [%SolidOp{op: :remove, seq: 10, n: 0}]))

    assert u2.revision == 3
    assert supported_at?(u2, 5, {8.0, 7.0, 8.0}, 3.0)
    refute supported_at?(u2, 9, {8.0, 7.0, 8.0}, 3.0)
    assert supported_at?(u2, 9, {14.0, 7.0, 8.0}, 3.0)

    # 常规 checkpoint 导出并导入到 baseline
    checkpoint = CollisionUpdates.export_checkpoint(u2, 5)
    assert {:ok, imported} = CollisionUpdates.import_checkpoint(baseline, checkpoint)
    assert {imported.transaction_seq, imported.revision} == {2, 3}
    assert supported_at?(imported, 5, {8.0, 7.0, 8.0}, 3.0)
    refute supported_at?(imported, 9, {8.0, 7.0, 8.0}, 3.0)
    assert supported_at?(imported, 9, {14.0, 7.0, 8.0}, 3.0)

    # 流送 checkpoint 导出并导入同样保留静止碰撞体
    stream_src =
      CollisionUpdates.new(Physics)
      |> CollisionUpdates.initialize_stream(make_snapshot(0, [], [bridge1]))

    {stream_src, _} =
      publish(
        stream_src,
        5,
        make_delta(1, [
          %SolidOp{op: :set, seq: 20, n: 0, center_m: bridge2.center_m, half_m: bridge2.half_m}
        ])
      )

    stream_cp = CollisionUpdates.export_stream_checkpoint(stream_src, 5)

    stream_imp =
      CollisionUpdates.import_stream_checkpoint(CollisionUpdates.new(Physics), stream_cp)

    assert supported_at?(stream_imp, 5, {8.0, 7.0, 8.0}, 3.0)
    assert supported_at?(stream_imp, 5, {14.0, 7.0, 8.0}, 3.0)
  end

  test "玩家走向静止 contact_shield 被物理阻挡并回报含 impulse_ns 与 weight_n 的结构接触载荷", %{
    body_store: body_store
  } do
    # 护盾中心 x = 8.5, half_x = 0.9 → 西侧墙面在 x = 7.6；玩家胶囊半径 0.35 → 中心无法穿过 x ≈ 7.25
    shield = %SolidCollider{seq: 100, n: 0, center_m: {8.5, 2.2, 8.0}, half_m: {0.9, 1.2, 0.9}}
    state = spawn_player(body_store, 5001, [shield], {6.0, 1.91, 8.0}, 1)

    final = step_player(state, 1..45, fn _ -> {32_767, 0, 0} end)
    {x_end, _y_end, _z_end} = final.state.position
    assert x_end > 6.5 and x_end < 7.4

    msgs = drain_contact_loads()
    assert msgs != []

    shield_entries =
      for {5001, _pid, loads} <- msgs,
          entry = Map.get(loads, {100, 0}),
          entry != nil,
          do: entry

    assert shield_entries != []
    total_impulse = Enum.reduce(shield_entries, 0.0, &(&1.impulse_ns + &2))
    assert total_impulse > 0.0
    assert_in_delta hd(shield_entries).weight_n, 74.4 * 9.8, 1.0e-3
  end

  test "玩家站立 semblance_bridge 持续支撑并回报 support_ticks；收到 SolidOp(:remove) 下发 CollisionApplied 并坠落",
       %{body_store: body_store} do
    # 桥中心 (8.0, 5.0, 8.0), half (2.0, 0.15, 0.8) → 桥面顶在 y = 5.15 m
    bridge = %SolidCollider{seq: 200, n: 0, center_m: {8.0, 5.0, 8.0}, half_m: {2.0, 0.15, 0.8}}
    state = spawn_player(body_store, 5002, [bridge], {8.0, 5.15 + 0.9 + 0.05, 8.0}, 0)

    # 先站在桥上 35 拍（~0.58 s）
    on_bridge = step_player(state, 1..35)
    {_x, y_on, _z} = on_bridge.state.position
    assert y_on >= 6.0 and y_on <= 6.2
    assert on_bridge.state.grounded == 1

    msgs = drain_contact_loads()

    bridge_entries =
      for {5002, _pid, loads} <- msgs,
          entry = Map.get(loads, {200, 0}),
          entry != nil,
          do: entry

    assert bridge_entries != []
    total_support = Enum.reduce(bridge_entries, 0, &(&1.support_ticks + &2))
    assert total_support > 0
    assert_in_delta hd(bridge_entries).weight_n, 74.4 * 9.8, 1.0e-3

    # 在 tick 36 发布移除桥面的 CanonicalDelta（模拟 Scene 时间线发布到 Player）
    remove_op = %SolidOp{op: :remove, seq: 200, n: 0}
    delta = make_delta(1, [remove_op])
    {scene_updates, [{:delta, ^delta, new_rev, _}]} = publish(on_bridge.updates, 36, delta)
    versions = Enum.take_while(scene_updates.revisions, fn {t, _, _} -> t == 36 end)

    tx_payload = Voxel.Codec.encode_transaction(delta.transaction) |> IO.iodata_to_binary()
    events = [{tx_payload, delta.transaction_seq, new_rev, [], delta}]

    frame36 = %Movement.InputFrame{input_seq: 36, axis_x: 0, axis_z: 0, yaw: 0, action_flags: 0}

    {:noreply, after_input36} =
      Player.handle_cast(
        {:input, on_bridge.identity,
         %Movement.InputBatch{identity: on_bridge.identity, frames: [frame36]},
         div(35 * 1_000_000, 60)},
        on_bridge
      )

    {:noreply, after_remove} =
      Player.handle_info(
        {:timeline, 36, delta.transaction_seq, new_rev, versions, events},
        after_input36
      )

    # Player 必须向客户端可靠通道下发包含 solid_ops: [remove_op] 的 CollisionApplied
    assert_receive {:reliable, _, :voxel,
                    %Voxel.CollisionApplied{
                      transaction_seq: 1,
                      collision_revision: ^new_rev,
                      changed_chunks: [],
                      solid_ops: [^remove_op]
                    }}

    # 再推进 45 拍（0.75 s）：失去桥面支撑后应自由坠落至桥面以下
    after_fall = step_player(after_remove, 37..81)
    {_xf, y_after, _zf} = after_fall.state.position
    assert y_after < 4.5
  end
end
