defmodule SceneServer.Movement.ReviveRelocationTest do
  @moduledoc """
  只测试：身体闭环 H2 死亡 → 复活回会话出生点（Voxim Docs/Magic.md §6.10），经真实 Scene + Player。

  世界：y = 500 一层地面，出生柱 (40, 558, 40)，入场按同一 `find_spawn` 落到地面上（SessionStart.state = 会话出生点）。
  玩家先按 +x 走 12 帧离开出生点，再把身体置为濒死最后 0.5 s（核心 20 °C、循环与神经为 0，夹具经 `:sys.replace_state`
  写入会话内身体；climate 同法给 20 °C 全局空气，因为本夹具的快照不带属性上下文）。期望（独立依据）：

  - 死亡那一秒下发 BodyState status 2；下一秒复活身体：生命 1 − √(0.15² + 0²) = 0.85 → 85（恍惚只降相干度，不进生命），伤病 = 饥饿 + 虚弱（剩 119 s）
    + 恍惚（剩 39 s）（复活后已推进 1 s）。
  - Relocate.state 的位置 / 速度 / 着地 = SessionStart.state（出生柱不变、世界不变 → 同一落脚点）；
    apply_tick 起从它推进：位置 = 在同一世界从出生点用该 tick 的输入走一步（native `step_characters`）。
  - 非流送：apply_tick = 死亡时模拟 tick + 1；流送：先收到同一 apply_tick 的 Relocate 再收到覆盖出生点的新窗口，
    并且 World（authority）收到 `{:body_death, cid, 脚位}` 与每秒携带 gate/identity 的 `body_coherence`（死亡身体核心 20 °C 神经 0 → 系数 0）。
  """
  use ExUnit.Case, async: false
  alias SceneServer.Body
  alias SceneServer.Movement.{Scene, Player, CollisionUpdates}
  alias MmoContracts.{Session, Movement, Voxel}

  defmodule Clock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_ref, _pid, _delay), do: :ok
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, message),
      do: send(pid, {:reliable, identity, purpose, message})

    def datagram(pid, identity, message), do: send(pid, {:datagram, identity, message})
    def close(pid, identity, reason), do: send(pid, {:closed, identity, reason})
  end

  # 同一进程既是 Scene 的 world_ref（初始快照）也是流送窗口的 authority（`VoxelRegion.World` 的 prepare / canonical_snapshot 调用形状）；
  # 身体消息转给测试进程。
  defmodule Source do
    use MmoTest.WorldAuthorityDouble
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, opts}
    def authority_ref(pid), do: pid

    def canonical_snapshot_and_subscribe(pid, box, subscriber, ref, _include_chunks \\ true),
      do: GenServer.call(pid, {:canonical_snapshot, box, subscriber, ref, true})

    def ensure(_state, _level, _region), do: :ok

    def world_call(:hold_windows, _, state), do: {:reply, :ok, Map.put(state, :hold, true)}

    def world_call(:window_contributions, _, state),
      do: {:reply, Map.get(state, :window_contributions, %{}), state}

    def world_call(:release_windows, _, state) do
      for {subscriber, ref, box} <- Map.get(state, :held_windows, []),
          do:
            send(
              subscriber,
              {:canonical_snapshot, ref, SceneServer.Movement.ReviveRelocationTest.snapshot(box)}
            )

      {:reply, :ok, Map.merge(state, %{hold: false, held_windows: []})}
    end

    def world_call({:canonical_snapshot, box, subscriber, ref, _}, _, %{hold: true} = state) do
      send(state.owner, {:window_held, subscriber, box})

      {:reply, :ok,
       Map.update(state, :held_windows, [{subscriber, ref, box}], &[{subscriber, ref, box} | &1])}
    end

    def world_call({:canonical_snapshot, box, subscriber, ref, _}, _, state) do
      send(
        subscriber,
        {:canonical_snapshot, ref, SceneServer.Movement.ReviveRelocationTest.snapshot(box)}
      )

      {:reply, :ok, state}
    end

    # 只测试世界数据与接纳回执；窗口生命周期仍由真实 Player 和 CollisionStream 维护。
    def handle_info({:simulation_windows, source, boxes, ref}, state) do
      send(source, {:simulation_windows_result, ref, :ok})

      {:noreply,
       Map.update(state, :window_contributions, %{source => boxes}, &Map.put(&1, source, boxes))}
    end

    def handle_info({:body_detach, _cid, player, ref}, state) do
      send(player, {:body_detached, ref})
      send(state.owner, {:body_detach_seen, player})
      {:noreply, state}
    end

    def handle_info(message, state) do
      send(state.owner, {:authority, message})
      {:noreply, state}
    end
  end

  @probe [40.0, 558.0, 40.0]

  def snapshot({{x0, y0, z0}, {x1, y1, z1}} = box) do
    floor =
      for _z <- 0..15,
          cy <- 0..15,
          _x <- 0..15,
          into: <<>>,
          do: <<if(31 * 16 + cy == 500, do: 1, else: 0)>>

    chunks =
      for x <- (x0 * 4)..(x1 * 4 - 1),
          y <- (y0 * 4)..(y1 * 4 - 1),
          z <- (z0 * 4)..(z1 * 4 - 1),
          y == 31 do
        %Voxel.ChunkOccupancy{
          coord: {x, y, z},
          n: 16,
          scale_m: 1.0,
          origin_m: {x * 16.0, y * 16.0, z * 16.0},
          cells: floor
        }
      end

    %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: 0,
      l0_min: elem(box, 0),
      l0_max_exclusive: elem(box, 1),
      chunks: chunks,
      regions: for(x <- x0..(x1 - 1), y <- y0..(y1 - 1), z <- z0..(z1 - 1), do: {{x, y, z}, <<>>})
    }
  end

  defp config(radius) do
    path = Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)

    profile =
      File.read!(path) |> Jason.decode!() |> Map.fetch!("profile") |> Map.put("fixed_hz", 60)

    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, 7, -1],
      "l0_max_exclusive" => [2, 10, 2],
      "travel_min_m" => [-48.0, 464.0, -48.0],
      "travel_max_exclusive_m" => [112.0, 624.0, 112.0],
      "spawn_probes_m" => [@probe],
      "spawn_min_y_m" => 464.0,
      "profile" => profile,
      "collision_window_radius_tiles" => radius
    }
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

  defp setup_scene(radius, overrides \\ %{}) do
    clock = :atomics.new(1, signed: true)
    source = start_supervised!({Source, %{owner: self()}})
    body_store = start_supervised!({MmoTest.BodyStore, []})

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_ref: source,
           config: Map.merge(config(radius), overrides),
           clock: {Clock, clock},
           sink: Sink,
           body_store: {MmoTest.BodyStore, store: body_store},
           world_api: Source
         ]}
      )

    wait(fn -> Scene.observe(scene).initialized end)
    %{scene: scene, clock: clock, radius: radius, source: source, body_store: body_store}
  end

  defp wait(fun, attempts \\ 4000) do
    if value = fun.(),
      do: value,
      else:
        (
          assert(attempts > 0)
          Process.sleep(1)
          wait(fun, attempts - 1)
        )
  end

  defp tick(ctx, tick) do
    :atomics.put(ctx.clock, 1, div(tick * 1_000_000 + 59, 60))
    send(ctx.scene, :tick)
    wait(fn -> Scene.observe(ctx.scene).tick >= tick end)
  end

  defp frame(seq, axis_x),
    do: %Movement.InputFrame{input_seq: seq, axis_x: axis_x, axis_z: 0, yaw: 0, action_flags: 0}

  defp step(ctx, p, seq, axis_x) do
    Player.input(p, identity(), %Movement.InputBatch{
      identity: identity(),
      frames: [frame(seq, axis_x)]
    })

    tick(ctx, seq + ctx.origin - 1)
    wait(fn -> Player.observe(p).processed_input_seq == seq end)
  end

  # 入场、就绪，按 +x 走 12 帧（模拟 tick = origin + 11）。
  defp walk(ctx) do
    {:ok, p} = Scene.join(ctx.scene, identity(), %{id: 20}, self())
    if ctx.radius == 0, do: wait(fn -> Scene.observe(ctx.scene).queue_length > 0 end)
    tick(ctx, 1)
    assert_receive {:reliable, _, :control, %Session.SessionStart{} = start}, 2000
    # P0 入场即报告身体；它与本例随后触发的死亡、复活报告分别核对。
    assert_receive {:reliable, _, :control,
                    %Session.BodyState{status: 0, life: 100, protein_g: 100.0}},
                   2000

    Player.time_probe(p, identity(), %Session.TimeProbe{request_id: 1, client_send_us: 1})
    %{baseline: {seq, revision}} = :sys.get_state(p)
    Player.ready(p, identity(), seq, revision)
    tick(ctx, 3)
    assert_receive {:reliable, _, :control, %Session.InputStart{origin_tick: origin}}, 2000
    ctx = Map.put(ctx, :origin, origin)
    tick(ctx, origin - 1)
    wait(fn -> Player.observe(p).simulation_tick == origin - 1 end)
    for seq <- 1..12, do: step(ctx, p, seq, 32767)
    assert Player.observe(p).simulation_tick == origin + 11
    {ctx, p, start}
  end

  defp kill(p) do
    :sys.replace_state(p, fn s ->
      %{
        s
        | climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []},
          body: %{Body.new() | core_k: 293.15, status: :dying, lethal_s: 129.5}
      }
    end)

    send(p, :body_tick)
    assert_receive {:reliable, _, :control, %Session.BodyState{status: 2}}, 2000
  end

  defp stepped(start, spawned, axis_x) do
    native = SceneServer.Native.VoximMovement

    world =
      native.set_chunks(
        native.new_world(),
        CollisionUpdates.operations(snapshot({{-1, 7, -1}, {2, 10, 2}}).chunks)
      )

    profile_bytes = Session.Codec.profile_float_bytes()
    <<bytes::binary-size(^profile_bytes), 60::16>> = Session.Codec.encode_profile(start.profile)
    profile = for(<<v::float-64 <- bytes>>, do: v) |> List.to_tuple()
    {x, z} = Movement.Codec.axes(frame(0, axis_x))

    [{20, next, _, _}] =
      native.step_characters(world, profile, [
        {20, {spawned.position, spawned.velocity, spawned.grounded}, {x, z, 0}, 1.0, 1.0, []}
      ])

    next
  end

  defp revived(p) do
    send(p, :body_tick)
    assert_receive {:reliable, _, :control, %Session.BodyState{status: 0} = revived}, 2000
    assert revived.life == 85
    assert {"recovery.weakness", 119.0} in Enum.map(revived.injuries, &{&1.tag, &1.remaining_s})
    assert {"nervous.daze", 39.0} in Enum.map(revived.injuries, &{&1.tag, &1.remaining_s})
    assert "nutrition.hunger" in Enum.map(revived.injuries, & &1.tag)
  end

  defp same_spot?(a, b),
    do: {a.position, a.velocity, a.grounded} == {b.position, b.velocity, b.grounded}

  @tag :simulation_windows
  test "正常跨窗保留旧窗和请求窗，收到快照仍保留，到模拟 tick 消费后才退休" do
    {ctx, player, _} = walk(setup_scene(1))
    old = {{-1, 7, -1}, {2, 10, 2}}

    # X 越过滞回边界时三轴一起重新居中；站在 y≈501，故新 Y 中心是第 7 页。
    next = {{0, 6, -1}, {3, 9, 2}}

    contributions = fn ->
      GenServer.call(ctx.source, :window_contributions)
      |> Map.values()
      |> List.flatten()
      |> Enum.sort()
    end

    assert contributions.() == [old]
    assert :ok = GenServer.call(ctx.source, :hold_windows)

    last =
      Enum.reduce_while(13..1_500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) > 80.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    assert is_integer(last)
    assert_receive {:window_held, _stream, ^next}, 2_000
    assert contributions.() == [old, next]
    assert :ok = GenServer.call(ctx.source, :release_windows)
    wait(fn -> Player.observe(player).collision_queue_length > 0 end)
    assert Player.observe(player).simulation_windows == [old, next]
    assert contributions.() == [old, next]
    step(ctx, player, last + 1, 0)
    wait(fn -> contributions.() == [next] end)
    assert Player.observe(player).simulation_windows == [next]
  end

  @tag :simulation_windows
  @tag :simulation_handoff
  test "真实 seal/import 保留已接纳请求，prepared Player 提前安装也不退休未消费的旧域" do
    combat = [[-48.0, 464.0, -48.0], [240.0, 624.0, 112.0]]

    ctx =
      setup_scene(1, %{
        "travel_max_exclusive_m" => [80.0, 624.0, 112.0],
        "test_combat_bounds_m" => combat
      })

    target_config =
      Map.merge(config(1), %{
        "travel_min_m" => [80.0, 464.0, -48.0],
        "travel_max_exclusive_m" => [240.0, 624.0, 112.0],
        "spawn_probes_m" => [[100.0, 558.0, 40.0]],
        "test_combat_bounds_m" => combat
      })

    target =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 7,
             world_ref: ctx.source,
             config: target_config,
             clock: {Clock, ctx.clock},
             sink: Sink,
             body_store: {MmoTest.BodyStore, store: ctx.body_store},
             world_api: Source
           ]},
          id: :scope_target_scene
        )
      )

    wait(fn -> Scene.observe(target).initialized end)
    {:ok, endpoint} = Scene.neighbour_endpoint(target)
    :ok = Scene.connect_neighbour(ctx.scene, endpoint.pid, 0, endpoint)
    {ctx, player, _} = walk(ctx)

    # 只测试作用接缝：经真实目标 owner 接纳工具伤害，World 授权/几何不在本例验证范围。
    {:ok, target_context} = Player.hit_context(player)

    hit = %{
      key: {identity(), 11},
      target: target_context,
      request_id: 42,
      part: :torso,
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt},
      actor: %{
        identity: identity(),
        position: target_context.position,
        cid: 999,
        life_generation: 1
      }
    }

    assert {:ok, receipt} = Player.receive_effect(player, hit)
    old = {{-1, 7, -1}, {2, 10, 2}}
    next_box = {{0, 6, -1}, {3, 9, 2}}
    [stream] = Map.keys(GenServer.call(ctx.source, :window_contributions))
    :ok = GenServer.call(ctx.source, :hold_windows)
    :sys.suspend(stream)
    next_identity = %Session.Identity{session_epoch: 2, scene_id: 2, scene_epoch: 7}

    {cut, imported} =
      try do
        last =
          Enum.reduce_while(13..1_500, nil, fn seq, _ ->
            step(ctx, player, seq, 32767)

            if elem(Player.observe(player).state.position, 0) >= 80.0,
              do: {:halt, seq},
              else: {:cont, nil}
          end)

        assert is_integer(last)
        who = identity()
        assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2_000
        sealing = Task.async(fn -> Player.seal(player, who) end)
        assert_receive {:body_detach_seen, ^player}, 2_000
        # 流尚未接纳新请求，不能提前交出声称 window_pending 的 cut。
        assert Task.yield(sealing, 100) == nil
        :sys.suspend(ctx.source)

        try do
          :sys.resume(stream)
          assert {:ok, cut} = Task.await(sealing, 2_000)
          assert cut.window_pending and cut.requested_window == next_box
          assert cut.effect_receipts[hit.key] == receipt
          assert {:ok, imported} = Scene.prepare_transfer(target, next_identity, cut, self())
          assert Player.observe(imported).simulation_windows == [old, next_box]
          saved_body = Player.body_snapshot(imported)
          assert saved_body.effect_receipts[hit.key] == receipt
          assert {:ok, ^receipt} = Player.receive_effect(imported, hit)
          assert Player.body_snapshot(imported) == saved_body
          {cut, imported}
        after
          :sys.resume(ctx.source)
        end
      after
        :sys.resume(stream)
      end

    assert_receive {:window_held, ^stream, ^next_box}, 2_000
    :ok = GenServer.call(ctx.source, :release_windows)
    wait(fn -> Player.observe(imported).collision_queue_length > 0 end)
    tick(%{ctx | scene: target}, cut.published_tick + 1)
    wait(fn -> Player.observe(imported).collision_queue_length == 0 end)
    prepared = Player.observe(imported)
    assert prepared.published_tick > prepared.simulation_tick
    assert prepared.simulation_windows == [old, next_box]
    assert :ok = VoxelRegion.CollisionStream.synchronize(stream)
    assert GenServer.call(ctx.source, :window_contributions)[stream] == [old, next_box]
    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, identity(), next_identity)
    assert :ok = Scene.activate_transfer(target, next_identity, observer)
    wait(fn -> GenServer.call(ctx.source, :window_contributions)[stream] == [next_box] end)
    assert Player.observe(imported).simulation_windows == [next_box]
    assert Map.keys(GenServer.call(ctx.source, :window_contributions)) == [stream]
  end

  test "非流送：死亡下发 status 2 与 Relocate（apply_tick = 死亡时模拟 tick + 1，出生点 = SessionStart），该 tick 从出生点推进；下一秒复活身体" do
    {ctx, p, start} = walk(setup_scene(0))
    refute same_spot?(Player.observe(p).state, start.state)
    # Test-only owner fixture: emulate a generation imported from a different node.
    :sys.replace_state(p, &%{&1 | life_generation: 1_000_000_000_000})
    kill(p)
    apply_tick = ctx.origin + 12

    assert_receive {:reliable, _, :voxel,
                    %Voxel.Relocate{apply_tick: ^apply_tick, state: spawned}},
                   2000

    assert same_spot?(spawned, start.state)
    step(ctx, p, 13, 0)

    assert Player.observe(p).state |> then(&{&1.position, &1.velocity, &1.grounded}) ==
             stepped(start, spawned, 0)

    revived(p)
    assert :sys.get_state(p).life_generation == 1_000_000_000_001
  end

  test "流送：死亡请求覆盖出生点的新窗口，Relocate 先于同一 apply_tick 的 CollisionWindow；World 收到死亡脚位与相干度系数" do
    {ctx, p, start} = walk(setup_scene(1))
    dead_at = Player.observe(p).state.position
    refute same_spot?(Player.observe(p).state, start.state)
    kill(p)
    {x, y, z} = dead_at
    half = start.profile.half_height
    assert_receive {:authority, {:body_death, 20, {^x, feet_y, ^z}}}, 2000
    assert_in_delta feet_y, y - half, 1.0e-12
    gate = self()
    identity = start.identity

    # 上报者带自身 Player PID，World 据此监视并清理施法者缓存（决策稿 §4.2 第 4 条 caster_monitors）。
    assert_receive {:authority, {:body_coherence, 20, ^p, factor, ^gate, ^identity}}, 2000
    assert factor == 0.0

    # 覆盖出生点的窗口异步到达：等它排进 Player 的 FIFO 再推进 tick，窗口在下一个 tick 安装。
    wait(fn ->
      s = :sys.get_state(p)
      s.revive == :window and :queue.len(s.updates.queue) > 0
    end)

    # 中性输入须在该 tick 截止前到达；先 tick 再送同 tick 输入只会保留旧 +x，不能证明复活后的中性积分。
    step(ctx, p, 13, 0)

    assert_receive {:reliable, _, :voxel,
                    %Voxel.Relocate{apply_tick: apply_tick, state: spawned}},
                   2000

    assert_receive {:reliable, _, :voxel,
                    %Voxel.CollisionWindow{apply_tick: ^apply_tick, l0_min: {-1, 7, -1}}},
                   2000

    assert apply_tick == ctx.origin + 12
    assert same_spot?(spawned, start.state)

    assert Player.observe(p).state |> then(&{&1.position, &1.velocity, &1.grounded}) ==
             stepped(start, spawned, 0)

    assert :sys.get_state(p).revive == nil
    revived(p)
  end
end
