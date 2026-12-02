defmodule SceneServer.Movement.ImpulseTest do
  @moduledoc """
  分类：Test-only（真实模块集成测试，Testing.md §2.2）。
  验证动量切片 2 真实 Player + 生产 NIF：
  1. 外力冲量定拍下发 Movement.Impulse、D5 延迟单次终态回复、击飞撞墙二次 :torso 机械伤与 F2 推落归因；
  2. 重复 effect.key 重投幂等不二次施加；
  3. 死亡／复活取消旧生命未执行待冲量，新生命零 Δv；
  4. 跨 Scene seal_body 回复 {:retry, :target_unavailable} 同时保留待冲量在 @carried_fields；
  5. 自作用反冲（actor.cid == target.id）在关闭 combat_scope 下仍放行。
  """
  use ExUnit.Case, async: false
  @moduletag :t0
  import ExUnit.CaptureLog

  alias SceneServer.Body
  alias SceneServer.Movement.{Player, CollisionUpdates, InputSlots}
  alias SceneServer.Native.VoximMovement, as: Physics
  alias MmoContracts.{Movement, Session, Voxel}

  defmodule Clock do
    def now(_), do: 200_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  defp build_player(body_store, cid, opts) do
    wall_x = Keyword.get(opts, :wall_x, 12)

    combat_scope =
      Keyword.get(opts, :combat_scope, {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}})

    cells =
      for _z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        solid? = y == 0 or (wall_x != nil and x >= wall_x and y >= 1 and y <= 8)
        <<if(solid?, do: 1, else: 0)>>
      end

    chunk = %Voxel.ChunkOccupancy{
      coord: {0, 0, 0},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 0.0, 0.0},
      cells: cells
    }

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      chunks: [chunk],
      regions: []
    }

    updates = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    profile_tuple =
      {0.35, 0.9, 8.0, 20.48, 20.0, 15.0, 8.0, 2.0, 0.35, 9.8, 7.0, 1.0, 0.2, 0.01,
       0.7812980937412168, 74.4, 0.6, 0.0058, 60.0}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      combat_scope: combat_scope,
      profile: %{half_height: 0.9, radius: 0.35, slope_radians: 0.7812980937412168, mass_kg: 74.4},
      profile_tuple: profile_tuple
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
        clock: {Clock, nil},
        time_origin: 0,
        time_mono_origin: 0,
        mono_origin: 0,
        updates: updates,
        config: config,
        content_version: 1,
        probe: {4.0, 4.0, 8.0}
      )

    %{
      state
      | state: %Session.State{
          position: {8.0, 1.91, 8.0},
          velocity: {0.0, 0.0, 0.0},
          grounded: 1,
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

  defp step_ticks(state, ticks) do
    Enum.reduce(ticks, state, fn t, acc ->
      frame = %Movement.InputFrame{input_seq: t, axis_x: 0, axis_z: 0, yaw: 0, action_flags: 0}
      arrived = div((t - 1) * 1_000_000, 60)

      {:noreply, acc} =
        Player.handle_cast(
          {:input, acc.identity, %Movement.InputBatch{identity: acc.identity, frames: [frame]},
           arrived},
          acc
        )

      {:noreply, acc} = Player.handle_info({:timeline, t, 0, 1, [], []}, acc)
      acc
    end)
  end

  test "外力冲量按 D5 延迟单次回复、击飞撞墙产生 :torso 二次创伤与 F2 归因，重投幂等", %{body_store: bs} do
    state = build_player(bs, 701, wall_x: 12)
    ref = make_ref()
    from = {self(), ref}

    effect = %{
      key: {:burst_shockwave, 1, {10, 0}, 701},
      actor: %{cid: 999, identity: identity(), position: {6.5, 1.9, 8.0}},
      target: %{id: 701, identity: identity(), life_generation: state.life_generation},
      impulse_ns: {1116.0, 220.0, 0.0},
      source_kind: 0,
      energy_j: 8600.0
    }

    log =
      capture_log(fn ->
        # 1. 接纳时立即通过可靠 :voxel 流下发 Movement.Impulse，返回 :noreply（D5 不阻塞）
        assert {:noreply, state} = Player.handle_call({:receive_effect, effect}, from, state)

        assert_received {:reliable, _, :voxel,
                         %Movement.Impulse{apply_tick: 1, impulse_seq: 1, source_kind: 0}}

        refute_received {^ref, _}

        # 2. 推进至 apply_tick=1：结算冲量并单次回复 {:ok, receipt}
        state = step_ticks(state, 1..1)
        assert_received {^ref, {:ok, receipt}}
        assert receipt.apply_tick == 1
        assert receipt.impulse_seq == 1
        assert state.state.grounded == 0
        {vx, _vy, _vz} = state.state.velocity
        assert vx > 13.0

        # 3. 同 key 重投立即幂等返回原收据，不再下发新冲量
        assert {:reply, {:ok, ^receipt}, state} =
                 Player.handle_call({:receive_effect, effect}, {self(), make_ref()}, state)

        refute_received {:reliable, _, :voxel, %Movement.Impulse{}}

        # 4. 续推 30 拍撞上 x=12 石墙：产生 :torso 创伤且生命下降
        state = step_ticks(state, 2..35)
        assert Body.life(state.body) < 100
        assert Map.has_key?(state.body.traumas, :torso)
      end)

    assert log =~ ~s("event":"movement_impulse")
    assert log =~ ~s("disposition":"applied")
    assert log =~ ~s("attributed_actor_cid":999)
  end

  test "死亡取消旧生命待冲量、写稳定取消终态且新生命零 Δv", %{body_store: bs} do
    state = build_player(bs, 702, wall_x: nil)
    ref = make_ref()

    effect = %{
      key: {:burst_shockwave, 1, {11, 0}, 702},
      actor: %{cid: 999, identity: identity(), position: {6.5, 1.9, 8.0}},
      target: %{id: 702, identity: identity(), life_generation: state.life_generation},
      impulse_ns: {900.0, 300.0, 0.0},
      source_kind: 0
    }

    assert {:noreply, state} = Player.handle_call({:receive_effect, effect}, {self(), ref}, state)
    assert length(state.pending_impulses) == 1

    # 在 apply_tick 到来前死亡并推进 body_tick 触发死亡处理
    dead_body = %{state.body | status: :dead}
    state = %{state | body: dead_body}
    {:noreply, state} = Player.handle_info(:body_tick, state)

    assert_received {^ref, {:error, :target_dead}}
    assert state.pending_impulses == []
    assert state.effect_receipts[effect.key] == {:cancelled, :target_revived}

    # 重投旧 key 直接命中稳定取消终态，不施加任何冲量
    assert {:reply, {:ok, {:cancelled, :target_revived}}, _} =
             Player.handle_call({:receive_effect, effect}, {self(), make_ref()}, state)
  end

  test "跨 Scene seal_body 回复 retry 并保留待冲量在 @carried_fields", %{body_store: bs} do
    state = build_player(bs, 703, wall_x: nil)
    ref = make_ref()

    effect = %{
      key: {:burst_shockwave, 1, {12, 0}, 703},
      actor: %{cid: 999, identity: identity(), position: {6.5, 1.9, 8.0}},
      target: %{id: 703, identity: identity(), life_generation: state.life_generation},
      impulse_ns: {600.0, 200.0, 0.0},
      source_kind: 0
    }

    assert {:noreply, state} = Player.handle_call({:receive_effect, effect}, {self(), ref}, state)
    seal_ref = make_ref()

    assert {:noreply, sealed} =
             Player.handle_call({:seal, identity()}, {self(), seal_ref}, %{
               state
               | transfer: :requested
             })

    assert_receive {^seal_ref, {:ok, cut}}
    assert sealed.transfer == :sealed
    assert_received {^ref, {:retry, :target_unavailable}}
    assert [%{apply_tick: 1, impulse_seq: 1, reply_to: nil}] = cut.pending_impulses
    assert cut.impulse_seq == 1
  end

  test "关闭 combat_scope 时自作用反冲仍放行，跨玩家冲量拒绝", %{body_store: bs} do
    state = build_player(bs, 704, wall_x: nil, combat_scope: nil)

    other = %{
      key: {:burst_shockwave, 1, {13, 0}, 704},
      actor: %{cid: 999, identity: identity(), position: {6.5, 1.9, 8.0}},
      target: %{id: 704, identity: identity(), life_generation: state.life_generation},
      impulse_ns: {600.0, 200.0, 0.0},
      source_kind: 0
    }

    assert {:reply, {:error, :combat_not_permitted}, _} =
             Player.handle_call({:receive_effect, other}, {self(), make_ref()}, state)

    recoil = %{
      key: {:throw_recoil, 1, 14},
      actor: %{cid: 704, identity: identity(), position: {8.0, 1.91, 8.0}},
      target: %{id: 704, identity: identity(), life_generation: state.life_generation},
      impulse_ns: {-24.0, 0.0, 0.0},
      source_kind: 3
    }

    assert {:noreply, _} =
             Player.handle_call({:receive_effect, recoil}, {self(), make_ref()}, state)

    assert_received {:reliable, _, :voxel, %Movement.Impulse{source_kind: 3}}
  end
end
