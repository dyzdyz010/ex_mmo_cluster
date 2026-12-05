defmodule NpcServer.NpcBodyEventsTest do
  @moduledoc """
  只测试：`NpcServer.Body` 协议下行事件接管、`g=6` 范围工具结果映射、`Body.observe/1` 可观测字段，
  以及全部既有 Brain 对新事件（`:hit` / `:projectile_hit` / `:body_changed`）的向后兼容。

  采用声明范围的进程替身（claims / Player / World 读口由测试进程扮演），不依赖 PG 或真实 World，
  在 `mix test --no-start` 下快速执行。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias MmoContracts.{Movement, Session, Voxel}
  alias NpcServer.Body
  alias NpcServer.Brain.{Llm, Patrol, Routine, Social, Tree}

  @npc 9501
  @identity %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defmodule Route do
    def route(_scene_id),
      do:
        {:ok,
         %{scene_ref: nil, world_ref: Process.whereis(:npc_body_events_owner), scene_epoch: 1}}
  end

  # 只测试：把经过 Runtime 送达 Brain 的每个事件原样转发给测试进程；自己不发命令。
  defmodule Relay do
    @behaviour NpcServer.Brain
    def init(%{owner: owner}), do: owner

    def handle_event(event, owner) do
      send(owner, {:brain_event, event})
      {[], owner}
    end
  end

  setup do
    Process.register(self(), :npc_body_events_owner)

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

    assert_receive {:"$gen_call", from, {:claim_deadline, _, _, _, _, %{id: @npc, kind: "npc"}}},
                   2_000

    GenServer.reply(from, {@identity, {:ok, player}})
    assert_receive {:player, ^player, {:"$gen_cast", {:time_probe, @identity, _}}}, 2_000

    %{body: body, player: player}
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

  defp session_state(pos, vel \\ {0.0, 0.0, 0.0}) do
    %Session.State{position: pos, velocity: vel, grounded: 1, yaw: 0}
  end

  defp start_input_loop(body, player, pos) do
    start_state = session_state(pos)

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

    # 排空首批零输入与初始观察，便于后续断言聚焦被测事件。
    drain_inputs(player)
    assert_receive {:brain_event, {:observation, _}}, 2_000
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

  defp await_path_ready(body, retries \\ 40) do
    case Body.observe(body).move do
      %{path: path} when is_list(path) ->
        :ok

      _ when retries > 0 ->
        Process.sleep(10)
        await_path_ready(body, retries - 1)

      other ->
        flunk("expected active planned path, got move=#{inspect(other)}")
    end
  end

  defp reply_flat_ground(floor_y) do
    assert_receive {:"$gen_call", prep_from, {:page_request, _ref, {:prepare, _keys}}}, 2_000
    GenServer.reply(prep_from, {make_ref(), nil, nil, []})

    assert_receive {:"$gen_call", from,
                    {:page_request, _ref, {:material_snapshot, [@npc], cells}}},
                   2_000

    occupancy =
      for {x, y, z} <- cells do
        %{
          cell: [x, y, z],
          material: if(y == floor_y, do: 1, else: 0),
          refined: false,
          slots: []
        }
      end

    GenServer.reply(from, %{seq: 1, probe_occupancy: occupancy})

    receive do
      {:"$gen_cast", {:release_preparation, _, _}} -> :ok
    after
      200 -> :ok
    end
  end

  defp body_state_msg(attrs) do
    defaults = %{
      identity: @identity,
      life: 100.0,
      recoverable: 100.0,
      status: 0,
      core_k: 310.15,
      skin_k: 306.15,
      protein_g: 200.0,
      injuries: []
    }

    struct!(Session.BodyState, Map.merge(defaults, attrs))
  end

  describe "g=6 area tool outcome" do
    test "area tool {:area, seq, receipts} completes without CaseClauseError and projects public receipts",
         %{body: body, player: player} do
      Body.command(body, %{
        id: :slash,
        verb: :use_tool,
        tool_id: 21,
        direction: {1.0, 0.0, 0.0},
        target: %{granularity: 6, micro: {0, 0, 0}, incarnation: 0, owner: {0, 0}, material: 0}
      })

      assert_receive {:player, ^player,
                      {:"$gen_call", auth_from, {:authorize_tool, @identity, request, _ingress}}},
                     2_000

      assert request.granularity == 6

      raw_receipt = %{
        source_id: @npc,
        source_session: 1,
        source_life: 1,
        action_seq: 1,
        target_id: 2001,
        target_life: 3,
        part: :torso,
        body: %{life: 82.0, recoverable: 90.0}
      }

      GenServer.reply(auth_from, {:done, {:area, 77, [raw_receipt]}})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :slash,
                         verb: :use_tool,
                         status: :done,
                         reason: nil,
                         data: %{
                           seq: 77,
                           receipts: [
                             %{
                               source_id: @npc,
                               target_id: 2001,
                               target_life: 3,
                               part: "torso",
                               life: 82.0,
                               recoverable: 90.0
                             }
                           ]
                         }
                       }}},
                     2_000

      assert Process.alive?(body)
    end

    test "area tool whiff {:area, seq, []} completes with empty receipts",
         %{body: body, player: player} do
      Body.command(body, %{
        id: :whiff,
        verb: :use_tool,
        tool_id: 21,
        direction: {1.0, 0.0, 0.0},
        target: %{granularity: 6, micro: {0, 0, 0}, incarnation: 0, owner: {0, 0}, material: 0}
      })

      assert_receive {:player, ^player,
                      {:"$gen_call", auth_from, {:authorize_tool, @identity, _, _}}},
                     2_000

      GenServer.reply(auth_from, {:done, {:area, 78, []}})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :whiff,
                         verb: :use_tool,
                         status: :done,
                         reason: nil,
                         data: %{seq: 78, receipts: []}
                       }}},
                     2_000
    end
  end

  describe "downlink hit and projectile events" do
    test "Session.ToolState notifies brain with {:hit, receipt} and is bounded in Body.observe/1",
         %{body: body} do
      hit = %Session.ToolState{
        identity: @identity,
        request_id: 10,
        source_id: 42,
        source_session: 2,
        source_life: 1,
        action_seq: 5,
        target_id: @npc,
        target_life: 1,
        part: "torso",
        life: 85.0,
        recoverable: 92.0
      }

      send(body, {:mmo_reliable, @identity, 1, hit})

      assert_receive {:brain_event,
                      {:hit,
                       %{
                         source_id: 42,
                         target_id: @npc,
                         part: "torso",
                         action_seq: 5,
                         life: 85.0,
                         recoverable: 92.0
                       } = received}},
                     2_000

      refute Map.has_key?(received, :identity)
      assert [%{action_seq: 5, source_id: 42}] = Body.observe(body).recent_hits

      # 过期会话的 ToolState 忽略。
      stale_id = %{@identity | session_epoch: 999}
      send(body, {:mmo_reliable, stale_id, 1, %{hit | identity: stale_id, action_seq: 999}})
      refute_receive {:brain_event, {:hit, %{action_seq: 999}}}, 150

      # 连续受击超过 16 次时保留最近 16 条（有界）。
      for seq <- 6..25 do
        send(body, {:mmo_reliable, @identity, 1, %{hit | action_seq: seq}})
        assert_receive {:brain_event, {:hit, %{action_seq: ^seq}}}, 2_000
      end

      recent = Body.observe(body).recent_hits
      assert length(recent) == 16
      assert Enum.map(recent, & &1.action_seq) == Enum.to_list(10..25)
    end

    test "Session.ProjectileHit notifies brain with {:projectile_hit, receipt} and records in observe/1",
         %{body: body} do
      hit = %Session.ProjectileHit{
        identity: @identity,
        world_seq: 120,
        projectile_seq: 118,
        projectile_n: 0,
        source_id: 77,
        source_life: 1,
        target_id: @npc,
        target_life: 1,
        q_j: 450.0,
        position: {1.5, 2.2, 3.5}
      }

      send(body, {:mmo_reliable, @identity, 1, hit})

      assert_receive {:brain_event,
                      {:projectile_hit,
                       %{
                         world_seq: 120,
                         projectile_seq: 118,
                         source_id: 77,
                         target_id: @npc,
                         q_j: 450.0,
                         position: {1.5, 2.2, 3.5}
                       } = received}},
                     2_000

      refute Map.has_key?(received, :identity)
      assert [%{world_seq: 120, q_j: 450.0}] = Body.observe(body).recent_hits
    end
  end

  describe "0x83 caster state downlink" do
    test "decodes 0x83 voxel_caster_state and exposes caster via Body.observe/1; ignores malformed bytes",
         %{body: body} do
      caster = %{
        request_id: 0,
        seq: 10,
        energy_j: 898_000.0,
        capacity_j: 5.0e6,
        resolution_eff: 16.0,
        quote_j: 0.0,
        quote_s: 0.0,
        spent_j: 0.0,
        quote_windup_s: 0.0,
        x0: 0.0,
        x_star: 0.0,
        e_min_j: 0.0,
        p_maint_w: 0.0,
        life_s: 0.0,
        detect_w: 0.0,
        fail_step: 0,
        rejects: [],
        entries_charge: 0,
        entries_spoof: 0,
        first_tick_min_j: 0.0
      }

      {:ok, bytes} = Voxel.Codec.encode({:voxel_caster_state, caster})
      send(body, {:mmo_voxel_bytes, @identity, IO.iodata_to_binary(bytes)})

      assert %{energy_j: 898_000.0, capacity_j: 5.0e6, resolution_eff: 16.0} ==
               Body.observe(body).caster

      # 畸形 0x83 不崩 Body，也不破坏既有缓存。
      send(body, {:mmo_voxel_bytes, @identity, <<0x83, 1, 2, 3>>})
      assert Process.alive?(body)

      assert %{energy_j: 898_000.0, capacity_j: 5.0e6, resolution_eff: 16.0} ==
               Body.observe(body).caster
    end
  end

  describe "Voxel.Relocate cancels active move_to" do
    test "cancels active move_to with :rejected :relocated, clears move and stops steering to old target",
         %{body: body, player: player} do
      start_input_loop(body, player, {10.5, 1.9, 10.5})

      Body.command(body, %{id: :walk, verb: :move_to, position: {20.5, 10.5}, tolerance: 0.5})
      reply_flat_ground(0)
      await_path_ready(body)

      # 等 Body 收到寻路结果并开始朝目标送方向帧。
      send(
        body,
        {:mmo_datagram, @identity,
         %Movement.OwnerAck{
           identity: @identity,
           server_tick: 2,
           processed_input_seq: 1,
           collision_revision: 1,
           state: session_state({10.5, 1.9, 10.5}),
           substituted_through_seq: 0
         }}
      )

      frames_before = collect_input_frames(player)
      assert Enum.any?(frames_before, &(&1.axis_x != 0 or &1.axis_z != 0))
      assert Body.observe(body).move != nil

      relocate = %Voxel.Relocate{
        identity: @identity,
        apply_tick: 3,
        state: session_state({0.5, 1.9, 0.5})
      }

      send(body, {:mmo_reliable, @identity, 2, relocate})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :walk,
                         verb: :move_to,
                         status: :rejected,
                         reason: :relocated,
                         data: %{position: {0.5, 1.9, 0.5}}
                       }}},
                     2_000

      obs = Body.observe(body)
      assert obs.move == nil
      assert obs.position == {0.5, 1.9, 0.5}

      # 后续 ACK 不再朝旧目标输出方向帧。
      send(
        body,
        {:mmo_datagram, @identity,
         %Movement.OwnerAck{
           identity: @identity,
           server_tick: 4,
           processed_input_seq: 3,
           collision_revision: 1,
           state: session_state({0.5, 1.9, 0.5}),
           substituted_through_seq: 0
         }}
      )

      frames_after = collect_input_frames(player)
      assert frames_after != []
      assert Enum.all?(frames_after, &(&1.axis_x == 0 and &1.axis_z == 0))
    end
  end

  describe "Session.BodyState transitions and observe/1" do
    test "exposes body_state in observe/1 and notifies brain only on significant transitions",
         %{body: body} do
      # 首帧只建缓存，不触发跃迁事件。
      send(body, {:mmo_reliable, @identity, 1, body_state_msg(%{life: 100.0, status: 0})})
      assert %{life: 100.0, status: 0, injuries: []} = Body.observe(body).body_state
      refute_receive {:brain_event, {:body_changed, _}}, 150

      # 小幅波动不刷屏。
      send(body, {:mmo_reliable, @identity, 1, body_state_msg(%{life: 99.0, status: 0})})
      assert %{life: 99.0} = Body.observe(body).body_state
      refute_receive {:brain_event, {:body_changed, _}}, 150

      # 新增伤病（如 nutrition.hunger）触发通知。
      hunger = %Session.BodyInjury{tag: "nutrition.hunger", severity: 1, heal: 0, remaining_s: 0}

      send(
        body,
        {:mmo_reliable, @identity, 1,
         body_state_msg(%{life: 99.0, status: 0, injuries: [hunger]})}
      )

      assert_receive {:brain_event,
                      {:body_changed,
                       %{
                         previous: %{injuries: []},
                         current: %{injuries: [%{tag: "nutrition.hunger", severity: 1}]}
                       }}},
                     2_000

      # 同一伤病仅愈合进度 / 剩余秒数变化，不刷屏。
      hunger_tick = %{hunger | heal: 25, remaining_s: 30}

      send(
        body,
        {:mmo_reliable, @identity, 1,
         body_state_msg(%{life: 99.0, status: 0, injuries: [hunger_tick]})}
      )

      refute_receive {:brain_event, {:body_changed, _}}, 150

      # 生命单次显著下降（>= 5.0）触发通知。
      send(
        body,
        {:mmo_reliable, @identity, 1,
         body_state_msg(%{life: 93.5, status: 0, injuries: [hunger_tick]})}
      )

      assert_receive {:brain_event,
                      {:body_changed, %{previous: %{life: 99.0}, current: %{life: 93.5}}}},
                     2_000

      # 状态切换（存活 -> 濒死 -> 死亡）各触发一次通知。
      send(
        body,
        {:mmo_reliable, @identity, 1,
         body_state_msg(%{life: 93.5, status: 1, injuries: [hunger_tick]})}
      )

      assert_receive {:brain_event,
                      {:body_changed, %{previous: %{status: 0}, current: %{status: 1}}}},
                     2_000

      send(
        body,
        {:mmo_reliable, @identity, 1,
         body_state_msg(%{life: 0.0, status: 2, injuries: [hunger_tick]})}
      )

      assert_receive {:brain_event,
                      {:body_changed, %{previous: %{status: 1}, current: %{status: 2}}}},
                     2_000
    end
  end

  describe "Movement.SpeedScale caching and governing" do
    test "caches SpeedScale and scales govern speed and input_limit cleanly",
         %{body: body, player: player} do
      start_input_loop(body, player, {0.5, 1.9, 0.5})

      scale = %Movement.SpeedScale{
        identity: @identity,
        apply_tick: 2,
        factor: 0.5,
        input_limit: 0.35
      }

      send(body, {:mmo_reliable, @identity, 2, scale})

      assert %{apply_tick: 2, factor: 0.5, input_limit: 0.35} ==
               Body.observe(body).speed_scale

      Body.command(body, %{id: :walk, verb: :move_to, position: {15.5, 0.5}, tolerance: 0.5})
      reply_flat_ground(0)
      await_path_ready(body)

      # 起步静止时：方向输入按 input_limit (0.35) 限幅，不发满幅 32767。
      send(
        body,
        {:mmo_datagram, @identity,
         %Movement.OwnerAck{
           identity: @identity,
           server_tick: 2,
           processed_input_seq: 1,
           collision_revision: 1,
           state: session_state({0.5, 1.9, 0.5}, {0.0, 0.0, 0.0}),
           substituted_through_seq: 0
         }}
      )

      frames = collect_input_frames(player)
      active = Enum.filter(frames, &(&1.axis_x != 0 or &1.axis_z != 0))
      assert active != []
      expected_axis = round(32767 * 0.35)
      assert Enum.all?(active, &(&1.axis_x == expected_axis and &1.axis_z == 0))

      # 下一未来槽（sent=10, due=3 -> 仅产生 seq 11 未来槽）：未限速时 limit=sqrt(2*30*1.5)≈9.49 > 3.0 会继续加速；
      # 按 scale=0.5*0.35=0.175 折算后 effective_limit≈1.66 < 3.0，govern 将该未来槽夹成零输入减速。
      send(
        body,
        {:mmo_datagram, @identity,
         %Movement.OwnerAck{
           identity: @identity,
           server_tick: 3,
           processed_input_seq: 10,
           collision_revision: 1,
           state: session_state({14.0, 1.9, 0.5}, {3.0, 0.0, 0.0}),
           substituted_through_seq: 0
         }}
      )

      braking_frames = collect_input_frames(player)
      assert [%{input_seq: 11, axis_x: 0, axis_z: 0}] = braking_frames
    end
  end

  describe "1b authoritative embedded consumption" do
    test "Body 接收 Player 权威 {:mmo_embedded, identity, true} 时立刻以 :start_embedded 终止在途 move_to 并在 observe/observation 暴露 embedded",
         %{body: body, player: player} do
      start_input_loop(body, player, {0.5, 1.9, 0.5})
      assert Body.observe(body).embedded == false

      Body.command(body, %{id: :walk_embed, verb: :move_to, position: {15.5, 0.5}, tolerance: 0.5})

      reply_flat_ground(0)
      await_path_ready(body)

      send(body, {:mmo_embedded, @identity, true})

      assert_receive {:brain_event,
                      {:outcome,
                       %{
                         id: :walk_embed,
                         verb: :move_to,
                         status: :rejected,
                         reason: :start_embedded,
                         data: %{authority_embedded: true}
                       }}},
                     2_000

      assert Body.observe(body).embedded == true

      send(
        body,
        {:mmo_datagram, @identity,
         %Movement.OwnerAck{
           identity: @identity,
           server_tick: 2,
           processed_input_seq: 1,
           collision_revision: 2,
           state: session_state({0.5, 1.9, 0.5}, {0.0, 0.0, 0.0}),
           substituted_through_seq: 0
         }}
      )

      assert_receive {:brain_event, {:observation, %{self: %{embedded: true}}}}, 2_000

      send(body, {:mmo_embedded, @identity, false})
      assert Body.observe(body).embedded == false
    end
  end

  describe "existing Brains safely ignore new events" do
    test "Patrol, Routine, Tree, Social and Llm do not crash on :hit, :projectile_hit, :body_changed" do
      events = [
        {:hit, %{source_id: 1, target_id: @npc, part: "torso", life: 80.0, recoverable: 90.0}},
        {:projectile_hit, %{source_id: 2, target_id: @npc, q_j: 200.0, world_seq: 9}},
        {:body_changed, %{previous: %{status: 0}, current: %{status: 1}}}
      ]

      patrol = Patrol.init(%{route: [{1.0, 0.0}, {5.0, 0.0}]})
      routine = Routine.init(%{steps: []})
      tree_profile = %{groups: [:move], tree: fn _ -> {{:wait, 10}, %{}} end}
      tree = Tree.init(tree_profile)
      social = Social.init(tree_profile)

      for event <- events do
        assert {[], ^patrol} = Patrol.handle_event(event, patrol)
        assert {[], ^routine} = Routine.handle_event(event, routine)
        assert {[], ^tree} = Tree.handle_event(event, tree)
        assert {[], ^social} = Social.handle_event(event, social)
      end

      llm =
        Llm.init(%{
          goal: "test",
          tools: %{},
          groups: [:move],
          cadence: :manual,
          endpoint: %{url: "http://127.0.0.1:1", key: "k", model: "m"}
        })

      for event <- events do
        assert {[], ^llm} = Llm.handle_event(event, llm)
      end

      # 确认 Llm 进程把新事件从邮箱正常消费（不积压、不崩溃），随后仍可响应 step 调用。
      assert :ok = Llm.step(llm, self(), :ping)
      assert Process.alive?(llm)
      assert {:message_queue_len, 0} == Process.info(llm, :message_queue_len)
    end
  end

  describe "P0-B Body 观测世界序号透传" do
    test "B-WS-1: Body 将 SessionStart / OwnerAck / TimelineFence 中的 world_seq 与 collision_revision 透传到 {:observation, obs}",
         %{body: body, player: player} do
      {:brain_event, {:observation, obs0}} =
        start_input_loop(body, player, {10.5, 512.91, 10.5})

      # 首帧 InputStart 观测应带入 baseline_transaction_seq 与 collision_revision
      assert obs0.world_seq == 1
      assert obs0.collision_revision == 1

      # 收到 Voxel.TimelineFence 更新 world_seq 与 collision_revision
      send(
        body,
        {:mmo_reliable, @identity, 2,
         %Voxel.TimelineFence{
           identity: @identity,
           server_tick: 12,
           transaction_seq: 42,
           collision_revision: 7
         }}
      )

      # 收到 OwnerAck 带更新后的 collision_revision 并推动新观测
      send(
        body,
        {:mmo_datagram, @identity,
         %Movement.OwnerAck{
           identity: @identity,
           server_tick: 13,
           processed_input_seq: 1,
           substituted_through_seq: 0,
           collision_revision: 9,
           state: session_state({10.5, 512.91, 10.5})
         }}
      )

      assert_receive {:brain_event, {:observation, obs1}}, 2_000
      assert obs1.world_seq == 42
      assert obs1.collision_revision == 9
    end
  end
end
