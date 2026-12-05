defmodule SceneServer.Movement.FallContactTest do
  @moduledoc """
  分类：Test-only（真实模块集成测试，Testing.md §2.2）。
  真实 `Player` + 生产 `VoximMovement` NIF + 真实 `Body`：
  证明高台跌落触发恰一次 `NewImpact` → 当拍扣腿伤 + 立即发布 `SpeedScale`（不等 1 Hz body_tick）+ 立即下发 `BodyState`；
  空中按住 `brace` 减伤并触发 0.35 s 收势限速（21 ticks 后自动恢复）；平地起跳与 4 m 矮台落地零假伤。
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

  defp player_at_height(body_store, height_above_floor, cid) do
    # y=0 层铺满实心（顶面 y = 1.0 m），胶囊中心位于 1.0 + half_height + height_above_floor。
    cells =
      for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 0, do: 1, else: 0)>>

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
        probe: {3.0, 4.0, 3.0}
      )

    grounded = if height_above_floor == 0.0, do: 1, else: 0

    %{
      state
      | state: %Session.State{
          position: {8.0, 1.0 + 0.9 + 0.01 + height_above_floor, 8.0},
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

  defp step_ticks(state, ticks, flags_fn \\ fn _ -> 0 end) do
    Enum.reduce(ticks, state, fn t, acc ->
      frame = %Movement.InputFrame{
        input_seq: t,
        axis_x: 0,
        axis_z: 0,
        yaw: 0,
        action_flags: flags_fn.(t)
      }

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

  defp drain_messages(acc \\ []) do
    receive do
      msg -> drain_messages([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "10 m 高台跌落产生恰一次腿伤，当拍立即发布 SpeedScale 与 BodyState 并记录 movement_contact 日志", ctx do
    {final, log} =
      with_log([level: :info], fn ->
        player_at_height(ctx.body_store, 10.0, 20) |> step_ticks(1..120)
      end)

    assert final.state.grounded == 1
    assert final.body.traumas[:legs] != nil
    assert_in_delta final.body.traumas[:legs].depth, 0.364, 0.03
    assert Body.life(final.body) in 60..68
    expected_factor = Body.movement_factor(final.body)
    assert expected_factor < 0.80

    msgs = drain_messages()

    scales =
      for {:reliable, _, :voxel, %Movement.SpeedScale{} = s} <- msgs, do: s

    bodies =
      for {:reliable, _, :control, %Session.BodyState{} = b} <- msgs, do: b

    # 未调用任何 body_tick，受伤当拍就立即发布了 SpeedScale 与 BodyState。
    assert [%Movement.SpeedScale{factor: factor, input_limit: 1.0}] = scales
    assert_in_delta factor, expected_factor, 1.0e-12
    assert [%Session.BodyState{life: life}] = bodies
    assert life == Body.life(final.body)

    contact_events =
      log
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/(\{.*"event":"movement_contact".*\})/, line) do
          [_, json] -> [Jason.decode!(json)]
          _ -> []
        end
      end)

    assert [event] = contact_events
    assert event["part"] == "legs"
    assert event["contact_kind"] == "new_impact"
    assert event["source"] == "kcc_effective_estimate"
    assert event["braced"] == false
    assert event["body_depth"] > 0.3
    assert event["life_before"] == 100
    assert event["life_after"] == Body.life(final.body)

    # observe 暴露 mass_kg 与更新后的 movement_factor。
    {:reply, observed, _} = Player.handle_call(:observe, nil, final)
    assert observed.mass_kg == 74.4
    assert_in_delta observed.movement_factor, expected_factor, 1.0e-12
  end

  test "10 m 空中按住 brace 下落显著减伤，并触发 21 ticks（0.35 s）收势限速后自动恢复", ctx do
    normal = player_at_height(ctx.body_store, 10.0, 21) |> step_ticks(1..120)
    drain_messages()

    brace_flag = Movement.Codec.action_brace()

    braced =
      player_at_height(ctx.body_store, 10.0, 22)
      |> step_ticks(1..150, fn _ -> brace_flag end)

    assert braced.body.traumas[:legs] != nil
    assert braced.body.traumas[:legs].depth < normal.body.traumas[:legs].depth
    assert Body.life(braced.body) > Body.life(normal.body)

    msgs = drain_messages()
    scales = for {:reliable, _, :voxel, %Movement.SpeedScale{} = s} <- msgs, do: s

    # 落地触发收势（input_limit: 0.35），21 ticks 后恢复（input_limit: 1.0）。
    assert [
             %Movement.SpeedScale{apply_tick: t_hit, factor: f1, input_limit: 0.35},
             %Movement.SpeedScale{apply_tick: t_recover, factor: f2, input_limit: 1.0}
           ] = scales

    assert t_recover - t_hit == 21
    assert_in_delta f1, f2, 1.0e-12
    assert braced.brace_recover_until_tick == nil
  end

  test "有效的自身促愈只推进当前摔伤的修复步，照常消耗身体储备", ctx do
    world = self()

    injured =
      ctx.body_store
      |> player_at_height(10.0, 25)
      |> Map.put(:authority_ref, world)
      |> step_ticks(1..120)

    assert injured.body.traumas[:legs].heal == 0.0

    assert {:noreply, ^injured} =
             Player.handle_info({:body_repair, world, injured.life_generation - 1, 2.5, 0.5}, injured)

    assert {:noreply, ^injured} =
             Player.handle_info({:body_repair, make_ref(), injured.life_generation, 2.5, 0.5}, injured)

    {:noreply, natural} = Player.handle_info(:body_tick, injured)

    {:noreply, primed} =
      Player.handle_info({:body_repair, world, injured.life_generation, 2.5, 0.5}, injured)

    {boosted, log} =
      with_log([level: :info], fn ->
        {:noreply, result} = Player.handle_info(:body_tick, primed)
        result
      end)

    assert_in_delta boosted.body.traumas[:legs].heal, natural.body.traumas[:legs].heal * 1.75, 1.0e-12
    assert boosted.body.protein_g < natural.body.protein_g
    assert boosted.body.reserve_j < natural.body.reserve_j
    assert log =~ ~s("repair_factor":1.75)

    {_, log} = with_log([level: :info], fn -> Player.handle_info(:body_tick, boosted) end)
    assert log =~ ~s("repair_factor":1.0)
  end

  test "4 m 矮台跌落与平地起跳落地零伤且不发布 SpeedScale", ctx do
    low_fall = player_at_height(ctx.body_store, 4.0, 23) |> step_ticks(1..90)
    assert low_fall.state.grounded == 1
    assert low_fall.body.traumas == %{}
    assert Body.life(low_fall.body) == 100

    assert [] ==
             for({:reliable, _, :voxel, %Movement.SpeedScale{} = s} <- drain_messages(), do: s)

    jump_flag = Movement.Codec.action_jump()

    jumped =
      player_at_height(ctx.body_store, 0.0, 24)
      |> step_ticks(1..120, fn t -> if t == 1, do: jump_flag, else: 0 end)

    assert jumped.state.grounded == 1
    assert jumped.body.traumas == %{}
    assert Body.life(jumped.body) == 100

    assert [] ==
             for({:reliable, _, :voxel, %Movement.SpeedScale{} = s} <- drain_messages(), do: s)
  end
end
