defmodule NpcServer.NpcStrikeTest do
  @moduledoc """
  只测试：NPC g=6 近战/范围战斗能力 `strike` 的完整契约闭环——
  1) `Abilities` 译码与 strict schema（支持 `target_id` 与水平 `direction` 可空组合）；
  2) `WorldRequest.horizontal_toward/2` / `build(:strike)` 产出的 0x7D g=6 帧通过 `Codec.intent?/1` 且与 `AreaTool.facing?/3` 八方向数学一致；
  3) `MindCore.Formats` + `MindCore.Candidates` 对 `strike` 的 `:tool` / `:person` / `:direction` 槽位正常列举；
  4) `NpcServer.Body` 在已朝向目标时直接出招、未朝向目标时先发零输入对齐权威 yaw 再出招，以及不可见目标/非法方向的显式拒绝。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias MmoContracts.{Movement, Session}
  alias MmoContracts.Voxel.Codec
  alias NpcServer.{Abilities, Body, WorldRequest}
  alias NpcServer.MindCore.{Candidates, Formats, Store}
  alias VoxelRegion.World.AreaTool

  @npc 9520
  @identity %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  @profile %{
    groups: [:act],
    tools: %{1 => "Pickaxe", 22 => "近战击打", 23 => "前方重击"}
  }

  defmodule Route do
    def route(_scene_id),
      do:
        {:ok,
         %{scene_ref: nil, world_ref: Process.whereis(:npc_strike_test_owner), scene_epoch: 1}}
  end

  defmodule Relay do
    @behaviour NpcServer.Brain
    def init(%{owner: owner}), do: owner

    def handle_event(event, owner) do
      send(owner, {:brain_event, event})
      {[], owner}
    end
  end

  test "strike 支持按 target_id 或 direction 单独译码，且生成的 g=6 帧在八方向与 AreaTool.facing?/3 一致" do
    assert %{id: 1, verb: :strike, tool_id: 22, target_id: 77} ==
             Abilities.command(
               "strike",
               %{"tool_id" => 22, "target_id" => 77, "direction" => nil},
               1,
               @profile
             )

    assert %{id: 2, verb: :strike, tool_id: 23, direction: {0.0, 0.0, -1.0}} ==
             Abilities.command(
               "strike",
               %{"tool_id" => 23, "target_id" => nil, "direction" => [0, 0, -2]},
               2,
               @profile
             )

    # 八方向水平单位向量与 yaw_for 一一对齐 AreaTool.facing?/3
    for {dx, dz} <- [{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}] do
      dir = WorldRequest.horizontal_toward({10.0, 5.0, 10.0}, {10.0 + dx, 8.0, 10.0 + dz})
      assert {hx, hy, hz} = dir
      assert hy == 0.0
      yaw = rem(round(:math.atan2(hz, hx) * 65536 / (2 * :math.pi())) + 65536, 65536)
      assert AreaTool.facing?(yaw, dir, 45)

      assert {:voxel_tool_intent, req} =
               WorldRequest.build(
                 %{verb: :strike, tool_id: 23, direction: dir},
                 %{seq: 7, scene_id: 1, eye: nil}
               )

      assert req.granularity == 6
      assert Codec.intent?({:voxel_tool_intent, req})
    end
  end

  test "MindCore Formats 与 Candidates 正确识别 strike 的 tool/person/direction 槽位" do
    store = Store.new()
    slots = Formats.way_slots(store, "strike", @profile)
    by_name = Map.new(slots, &{&1.slot, &1})

    assert by_name["tool_id"].sem == :tool
    assert by_name["person"].sem == :person
    assert by_name["person"].params == ["target_id"]
    assert by_name["direction"].sem == :direction

    ctx = %{
      profile: @profile,
      store: store,
      observe: %{
        self: %{entity_id: 1, position: {10.0, 513.9, 10.0}},
        entities: [%{entity_id: 88, name: "赤冶", position: {10.0, 513.9, 8.5}}]
      }
    }

    tools = Candidates.list(by_name["tool_id"], ctx)
    assert Enum.any?(tools.listed, &(&1.args == %{"tool_id" => 22}))
    assert Enum.any?(tools.listed, &(&1.args == %{"tool_id" => 23}))

    people = Candidates.list(by_name["person"], ctx)
    assert Enum.any?(people.listed, &(&1.args == %{"target_id" => 88}))

    dirs = Candidates.list(by_name["direction"], ctx)
    assert Enum.any?(dirs.listed, &(&1.args == %{"direction" => [1, 0, 0]}))
  end

  test "Registry.brain mind_core 对法术带执行 IR v2 十六进制解码（与 llm 入口同口径）" do
    # 验证注册边界把十六进制字符串解成原始字节，不再把 ASCII 字节传给 World 报 {:version, 48}
    assert %{"gather_50kj" => <<2, 0, 1, 0, 0x3D, 0x21, 0xF4>>} ==
             NpcServer.Spells.decode!(%{"gather_50kj" => "020001003d21f4"})
  end

  describe "Body strike 权威 yaw 对齐与执行" do
    setup do
      Process.register(self(), :npc_strike_test_owner)

      body =
        start_supervised!(
          {Body,
           claims: self(),
           route_module: Route,
           scene_id: 1,
           cid: @npc,
           spawn: {0.5, 2.0, 0.5},
           brain: {Relay, %{owner: self()}}},
          restart: :temporary
        )

      player = stand_in()

      # 会话登记处替身：`WorldServer.Session.claim/5` 发 `{:claim_deadline, req_ref, deadline_ms, scene, route, character}`。
      assert_receive {:"$gen_call", from,
                      {:claim_deadline, _, _, _, _, %{id: @npc, kind: "npc"}}},
                     2_000

      GenServer.reply(from, {@identity, {:ok, player}})
      assert_receive {:player, ^player, {:"$gen_cast", {:time_probe, @identity, _}}}, 2_000

      start_input_loop(body, player, {0.5, 2.0, 0.5})
      %{body: body, player: player}
    end

    test "已朝向目标方向时立即提交 g=6 工具意图并回报受击回执", %{body: body, player: player} do
      Body.command(body, %{id: :east_hit, verb: :strike, tool_id: 23, direction: {1.0, 0.0, 0.0}})

      assert_receive {:player, ^player,
                      {:"$gen_call", auth_from, {:authorize_tool, @identity, request, _ingress}}},
                     2_000

      assert request.action == 1
      assert request.granularity == 6
      assert request.tool_id == 23
      assert request.direction == {1.0, 0.0, 0.0}

      raw_receipt = %{
        source_id: @npc,
        source_session: 1,
        source_life: 1,
        action_seq: 1,
        target_id: 88,
        target_life: 1,
        part: :torso,
        body: %{life: 84.0, recoverable: 92.0}
      }

      GenServer.reply(auth_from, {:done, {:area, 88, [raw_receipt]}})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :east_hit,
                         verb: :strike,
                         status: :done,
                         data: %{seq: 88, receipts: [%{target_id: 88, part: "torso", life: 84.0}]}
                       }}},
                     2_000
    end

    test "按 target_id 出招且当前背离目标时，先发送对齐 yaw 的零输入帧，待权威确认后再提交 g=6", %{
      body: body,
      player: player
    } do
      # 注入附近目标 88 位于正北 (-Z)，与当前 confirmed_yaw=0 (+X) 偏差 90°
      send(
        body,
        {:mmo_reliable, @identity, 1,
         %Session.EntityEnter{
           identity: @identity,
           interest_generation: 1,
           entity_id: 88,
           entity_epoch: 1,
           kind: :npc,
           name: "赤冶",
           guild_name: "",
           nation_name: "",
           relation: :neutral,
           relation_source: :default,
           life_generation: 1,
           body_status: 0,
           server_tick: 1,
           state: session_state({0.5, 2.0, -1.5}, 0)
         }}
      )

      Body.command(body, %{id: :north_hit, verb: :strike, tool_id: 22, target_id: 88})

      # 尚未对齐 yaw，不能抢跑提交 authorize_tool
      refute_receive {:player, ^player, {:"$gen_call", _, {:authorize_tool, _, _, _}}}, 80

      # 推进一次 OwnerAck 触发 steering 写出携带目标 yaw 的零输入帧
      send_ack(body, 2, 1, 0)
      frames = collect_input_frames(player)
      assert frames != []
      turn_frame = List.last(frames)
      assert turn_frame.axis_x == 0 and turn_frame.axis_z == 0
      assert AreaTool.facing?(turn_frame.yaw, {0.0, 0.0, -1.0}, 45)

      # 权威确认已处理该转向帧，Body 自动发出 g=6 攻击
      send_ack(body, turn_frame.input_seq + 1, turn_frame.input_seq, turn_frame.yaw)

      assert_receive {:player, ^player,
                      {:"$gen_call", auth_from, {:authorize_tool, @identity, request, _ingress}}},
                     2_000

      assert request.action == 1
      assert request.granularity == 6
      assert request.tool_id == 22
      assert request.direction == {0.0, 0.0, -1.0}

      GenServer.reply(auth_from, {:done, {:area, 99, []}})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :north_hit,
                         verb: :strike,
                         status: :done,
                         data: %{seq: 99, receipts: []}
                       }}},
                     2_000
    end

    test "不可见目标或非法方向显式拒绝", %{body: body} do
      Body.command(body, %{id: :missing_target, verb: :strike, tool_id: 22, target_id: 9999})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :missing_target,
                         verb: :strike,
                         status: :rejected,
                         reason: :target_not_visible
                       }}},
                     2_000

      Body.command(body, %{
        id: :vertical_only,
        verb: :strike,
        tool_id: 23,
        direction: {0.0, 1.0, 0.0}
      })

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :vertical_only,
                         verb: :strike,
                         status: :rejected,
                         reason: :invalid_command
                       }}},
                     2_000

      Body.command(body, %{id: :no_aim, verb: :strike, tool_id: 22})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :no_aim,
                         verb: :strike,
                         status: :rejected,
                         reason: :invalid_command
                       }}},
                     2_000
    end
  end

  defp stand_in do
    owner = self()

    spawn(fn ->
      monitor = Process.monitor(owner)
      forward(owner, monitor)
    end)
  end

  defp forward(owner, monitor) do
    receive do
      {:DOWN, ^monitor, _, _, _} ->
        :ok

      message ->
        send(owner, {:player, self(), message})
        forward(owner, monitor)
    end
  end

  defp profile do
    %Session.Profile{
      radius: 0.35,
      half_height: 0.9,
      speed: 8.0,
      acceleration: 40.0,
      braking: 30.0,
      air_braking: 5.0,
      friction: 6.0,
      braking_friction_factor: 1.0,
      air_control: 0.3,
      gravity: 24.0,
      jump_speed: 8.0,
      step_height: 1.0,
      snap_distance: 0.1,
      skin: 0.02,
      slope_radians: 0.8,
      mass_kg: 70.0,
      ground_slide_friction: 0.4,
      air_drag_coeff: 0.01,
      max_speed_mps: 30.0,
      fixed_hz: 60
    }
  end

  defp session_state(pos, yaw) do
    %Session.State{position: pos, velocity: {0.0, 0.0, 0.0}, grounded: 1, yaw: yaw}
  end

  defp start_input_loop(body, player, pos) do
    start_state = session_state(pos, 0)

    send(
      body,
      {:mmo_reliable, @identity, 1,
       %Session.SessionStart{
         identity: @identity,
         entity_id: @npc,
         entity_epoch: 1,
         server_tick: 1,
         server_time_us: 1_000,
         content_version: 1,
         collision_revision: 1,
         baseline_transaction_seq: 1,
         state: start_state,
         profile: profile()
       }}
    )

    assert_receive {:player, ^player, {:"$gen_cast", {:ready, @identity, 1, 1}}}, 2_000

    send(
      body,
      {:mmo_reliable, @identity, 1,
       %Session.InputStart{
         identity: @identity,
         anchor_tick: 1,
         transaction_seq: 1,
         collision_revision: 1,
         state: start_state,
         origin_tick: 1,
         first_input_seq: 1,
         prediction_lead_ticks: 8
       }}
    )

    drain_inputs(player)
    assert_receive {:brain_event, {:observation, _}}, 2_000
  end

  defp send_ack(body, server_tick, processed_seq, yaw) do
    send(
      body,
      {:mmo_datagram, @identity,
       %Movement.OwnerAck{
         identity: @identity,
         server_tick: server_tick,
         processed_input_seq: processed_seq,
         collision_revision: 1,
         state: session_state({0.5, 2.0, 0.5}, yaw),
         substituted_through_seq: 0
       }}
    )
  end

  defp drain_inputs(player) do
    receive do
      {:player, ^player, {:"$gen_cast", {:input, @identity, _, _}}} -> drain_inputs(player)
    after
      50 -> :ok
    end
  end

  defp collect_input_frames(player, acc \\ []) do
    receive do
      {:player, ^player,
       {:"$gen_cast", {:input, @identity, %Movement.InputBatch{frames: frames}, _}}} ->
        collect_input_frames(player, acc ++ frames)
    after
      100 -> acc
    end
  end
end
