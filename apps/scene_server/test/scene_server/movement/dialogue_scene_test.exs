defmodule SceneServer.Movement.DialogueSceneTest do
  use ExUnit.Case, async: false
  alias MmoContracts.{Session, Voxel}
  alias SceneServer.Movement.{Scene, Player}

  # 只测试：时钟、canonical输入和身体持久化依赖使用本次测试独占替身；Scene、Player和碰撞NIF为真实模块。
  defmodule Clock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_, _, _), do: :ok
  end

  defmodule Source do
    use GenServer
    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)
    def init(snapshot), do: {:ok, snapshot}

    def canonical_snapshot_and_subscribe(pid, _, subscriber, ref, _),
      do: GenServer.call(pid, {:snapshot, subscriber, ref})

    def handle_call({:snapshot, subscriber, ref}, _, snapshot) do
      send(subscriber, {:canonical_snapshot, ref, snapshot})
      {:reply, :ok, snapshot}
    end
  end

  defp identity(epoch), do: %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 7}

  defp request(identity, target \\ 0, conversation \\ 0),
    do: %Session.Say{
      identity: identity,
      request_id: 1,
      target_id: target,
      conversation_id: conversation,
      text: "你好，附近的朋友"
    }

  setup tags do
    profile =
      Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    config = %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, -1, -1],
      "l0_max_exclusive" => [1, 1, 1],
      "travel_min_m" => [-30.0, -30.0, -30.0],
      "travel_max_exclusive_m" => [30.0, 30.0, 30.0],
      "spawn_probes_m" => [[2.0, 10.0, 2.0], [3.0, 10.0, 2.0], [27.0, 10.0, 2.0]],
      "spawn_min_y_m" => -20.0,
      "profile" => profile
    }

    config =
      if tags[:transfer],
        do: %{
          config
          | "travel_max_exclusive_m" => [3.0, 30.0, 30.0],
            "spawn_probes_m" => [[2.0, 10.0, 2.0]]
        },
        else: config

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: 0,
      l0_min: {-1, -1, -1},
      l0_max_exclusive: {1, 1, 1},
      chunks:
        for(
          x <- 0..1,
          do: %Voxel.ChunkOccupancy{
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
        ),
      regions: for(x <- -1..0, y <- -1..0, z <- -1..0, do: {{x, y, z}, <<>>})
    }

    clock = :atomics.new(1, signed: true)
    source = start_supervised!({Source, snapshot})
    store = start_supervised!({MmoTest.BodyStore, []})

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_ref: source,
           world_api: Source,
           config: config,
           clock: {Clock, clock},
           body_store: {MmoTest.BodyStore, store: store}
         ]}
      )

    await(fn -> Scene.observe(scene).initialized end)
    %{scene: scene, clock: clock, config: config, source: source, store: store}
  end

  test "真实join与Ready经唯一Scene广播，离场重连不重放旧身份", ctx do
    a = identity(1)
    b = identity(2)
    far = identity(3)
    {pa, sa} = join(ctx, a, 10, "玩家甲", "player")
    assert {:error, :not_ready} = Scene.say(ctx.scene, a, request(a))
    ready(ctx, a, pa, sa)
    {pb, sb} = join(ctx, b, 20, "NPC乙", "npc")
    ready(ctx, b, pb, sb)
    {pf, sf} = join(ctx, far, 30, "远方玩家", "player")
    ready(ctx, far, pf, sf)

    assert {:error, :invalid_session} = Scene.say(ctx.scene, a, request(b))
    accepted_request = %{request(a, 20) | request_id: 2}
    assert {:ok, speech} = Scene.say(ctx.scene, a, accepted_request)
    assert speech.speaker_name == "玩家甲"
    assert speech.speaker_kind == 0
    assert speech.turn == 1
    conversation = speech.conversation_id
    assert conversation > 0

    assert_receive {:mmo_reliable, ^a, 1,
                    %Session.Speech{
                      identity: ^a,
                      conversation_id: ^conversation,
                      turn: 1,
                      speaker_id: 10,
                      target_id: 20
                    }}

    assert_receive {:mmo_reliable, ^b, 1,
                    %Session.Speech{
                      identity: ^b,
                      conversation_id: ^conversation,
                      turn: 1,
                      speaker_id: 10,
                      target_id: 20
                    }}

    refute_receive {:mmo_reliable, ^far, 1, %Session.Speech{}}, 20

    assert {:ok, ^speech} = Scene.say(ctx.scene, a, accepted_request)
    refute_receive {:mmo_reliable, _, 1, %Session.Speech{}}, 20

    assert {:ok, %{turn: 2, speaker_kind: 1, speaker_name: "NPC乙"}} =
             Scene.say(ctx.scene, b, request(b, 10, conversation))

    assert_receive {:mmo_reliable, ^a, 1, %Session.Speech{turn: 2}}
    assert_receive {:mmo_reliable, ^b, 1, %Session.Speech{turn: 2}}

    :ok = Scene.leave(ctx.scene, b)
    assert {:error, :invalid_session} = Scene.say(ctx.scene, b, request(b, 10, conversation))
    next = identity(4)
    {pn, sn} = join(ctx, next, 20, "NPC乙", "npc")
    ready(ctx, next, pn, sn)

    assert {:error, :conversation_forbidden} =
             Scene.say(ctx.scene, next, request(next, 10, conversation))

    assert Scene.observe(ctx.scene).dialogue.accepted == 2
  end

  test "没有后续发言时，Scene自有到期消息退休会话", ctx do
    who = identity(1)
    {player, start} = join(ctx, who, 10, "玩家甲", "player")
    ready(ctx, who, player, start)
    assert {:ok, _} = Scene.say(ctx.scene, who, request(who))
    assert Scene.observe(ctx.scene).dialogue.active_conversations == 1

    # 只测试：读取实际已安装的计时器并提前交付其到期信号；不回填任何权威角色或对话状态。
    {timer, deadline} = :sys.get_state(ctx.scene).dialogue_timer
    assert is_integer(Process.read_timer(timer))
    :atomics.add_get(ctx.clock, 1, 2_000_000)
    assert {:ok, _} = Scene.say(ctx.scene, who, %{request(who) | request_id: 2})
    {next_timer, next_deadline} = :sys.get_state(ctx.scene).dialogue_timer
    :atomics.put(ctx.clock, 1, deadline * 1000)
    send(ctx.scene, {:timeout, timer, :dialogue_expire})
    assert Scene.observe(ctx.scene).dialogue.active_conversations == 2
    :atomics.put(ctx.clock, 1, next_deadline * 1000)
    send(ctx.scene, {:timeout, next_timer, :dialogue_expire})
    assert Scene.observe(ctx.scene).dialogue.active_conversations == 1
    {last_timer, last_deadline} = :sys.get_state(ctx.scene).dialogue_timer
    :atomics.put(ctx.clock, 1, last_deadline * 1000)
    send(ctx.scene, {:timeout, last_timer, :dialogue_expire})
    assert Scene.observe(ctx.scene).dialogue.active_conversations == 0
    assert Scene.observe(ctx.scene).dialogue.accepted == 2
  end

  test "新话题只列 Scene 内可接收的近处对象，冷却时资格关闭", ctx do
    who = identity(1)
    near = identity(2)
    far = identity(3)

    targets = fn -> Scene.dialogue_topic_targets(ctx.scene, 10) end

    {player, start} = join(ctx, who, 10, "NPC甲", "npc")
    assert [] = targets.()
    ready(ctx, who, player, start)

    {near_player, near_start} = join(ctx, near, 20, "附近玩家", "player")
    {far_player, far_start} = join(ctx, far, 30, "远方玩家", "player")
    ready(ctx, far, far_player, far_start)
    assert [] = targets.()

    ready(ctx, near, near_player, near_start)
    assert [{20, 2}] = targets.()
    assert {:ok, _} = Scene.say(ctx.scene, who, request(who, 20))

    :atomics.add_get(ctx.clock, 1, 299_999_000)
    assert [] = targets.()

    :atomics.add_get(ctx.clock, 1, 1000)
    assert [{20, 2}] = targets.()
    assert %{accepted: 1, rejected: 0} = Scene.observe(ctx.scene).dialogue
  end

  @tag :transfer
  test "真实移动触发移交后，缓存权威观察明确拒绝新发言", ctx do
    config = %{
      ctx.config
      | "travel_min_m" => [3.0, -30.0, -30.0],
        "travel_max_exclusive_m" => [30.0, 30.0, 30.0],
        "spawn_probes_m" => [[5.0, 10.0, 2.0]]
    }

    other =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 7,
             world_ref: ctx.source,
             world_api: Source,
             config: config,
             clock: {Clock, ctx.clock},
             body_store: {MmoTest.BodyStore, store: ctx.store}
           ]},
          id: :other_scene
        )
      )

    await(fn -> Scene.observe(other).initialized end)
    {:ok, endpoint} = Scene.neighbour_endpoint(other)
    :ok = Scene.connect_neighbour(ctx.scene, endpoint.pid, 0, endpoint)
    who = identity(1)
    {player, start} = join(ctx, who, 10, "移动玩家", "player")
    ready(ctx, who, player, start)
    info = Player.observe(player)
    for _ <- (Scene.observe(ctx.scene).tick + 1)..(info.origin_tick - 1), do: tick(ctx)

    frames =
      for seq <- 1..60,
          do: %MmoContracts.Movement.InputFrame{
            input_seq: seq,
            axis_x: 32767,
            axis_z: 0,
            yaw: 0,
            action_flags: 0
          }

    for batch <- Enum.chunk_every(frames, 6),
        do:
          Player.input(player, who, %MmoContracts.Movement.InputBatch{
            identity: who,
            frames: batch
          })

    Player.observe(player)
    for _ <- 1..60, do: tick(ctx)
    assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2000

    await(fn ->
      Enum.any?(
        Scene.observe(ctx.scene).characters,
        &(&1.identity == who and not &1.dialogue_available)
      )
    end)

    assert {:error, :not_ready} = Scene.say(ctx.scene, who, request(who))
    assert Scene.observe(ctx.scene).dialogue.accepted == 0
  end

  test "两个玩家并发叫同一NPC，全部听众得到相同序号与归属", ctx do
    a = identity(1)
    b = identity(2)
    npc = identity(3)

    for {who, id, name, kind, spawn} <- [
          {a, 10, "玩家甲", "player", nil},
          {b, 20, "玩家乙", "player", nil},
          {npc, 30, "NPC丙", "npc", {4.0, 10.0, 2.0}}
        ] do
      {player, start} = join(ctx, who, id, name, kind, spawn)
      ready(ctx, who, player, start)
    end

    assert {:ok, %{conversation_id: conversation}} = Scene.say(ctx.scene, npc, request(npc))
    for who <- [a, b, npc], do: assert_receive({:mmo_reliable, ^who, 1, %Session.Speech{turn: 1}})

    tasks =
      for who <- [a, b],
          do: Task.async(fn -> Scene.say(ctx.scene, who, request(who, 30, conversation)) end)

    speeches =
      for task <- tasks,
          do:
            (
              assert {:ok, speech} = Task.await(task)
              speech
            )

    assert Enum.sort(Enum.map(speeches, & &1.turn)) == [2, 3]
    assert Enum.sort(Enum.map(speeches, & &1.speaker_id)) == [10, 20]

    for expected <- Enum.sort_by(speeches, & &1.turn), who <- [a, b, npc] do
      assert_receive {:mmo_reliable, ^who, 1, %Session.Speech{} = received}
      assert Map.delete(Map.from_struct(received), :identity) == expected
    end
  end

  test "密语私聊超越 12m 送达目标与回声、旁观者收不到，支持离线拒绝与跨 Scene 投递", ctx do
    a = identity(1)
    near_bystander = identity(2)
    far_target = identity(3)

    {pa, sa} = join(ctx, a, 10, "玩家甲", "player")
    ready(ctx, a, pa, sa)
    {pb, sb} = join(ctx, near_bystander, 20, "旁观者", "player")
    ready(ctx, near_bystander, pb, sb)
    {pf, sf} = join(ctx, far_target, 30, "远方好友", "player")
    ready(ctx, far_target, pf, sf)

    # a 在 x=2，near_bystander 在 x=3（1m），far_target 在 x=27（25m > 12m）
    whisper = %{request(a, 30) | request_id: 1, channel: 1, text: "只有你能听到"}
    assert {:ok, speech} = Scene.say(ctx.scene, a, whisper)
    assert speech.channel == 1

    assert_receive {:mmo_reliable, ^a, 1,
                    %Session.Speech{
                      identity: ^a,
                      channel: 1,
                      speaker_id: 10,
                      target_id: 30,
                      text: "只有你能听到"
                    }}

    assert_receive {:mmo_reliable, ^far_target, 1,
                    %Session.Speech{
                      identity: ^far_target,
                      channel: 1,
                      speaker_id: 10,
                      target_id: 30,
                      text: "只有你能听到"
                    }}

    refute_receive {:mmo_reliable, ^near_bystander, 1, %Session.Speech{}}, 30

    # target_id=0 拒绝 invalid_target；离线目标拒绝 target_offline
    :atomics.add_get(ctx.clock, 1, 2_000_000)

    assert {:error, :invalid_target} =
             Scene.say(ctx.scene, a, %{request(a, 0) | request_id: 2, channel: 1})

    assert {:error, :target_offline} =
             Scene.say(ctx.scene, a, %{request(a, 999) | request_id: 3, channel: 1})
  end

  test "跨 Scene 密语经只读 online_lookup 送达远端网关与发送者回声", ctx do
    remote_id = %Session.Identity{session_epoch: 88, scene_id: 2, scene_epoch: 9}
    remote_gate = self()

    scene =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 1,
             scene_epoch: 7,
             world_ref: ctx.source,
             world_api: Source,
             config: ctx.config,
             clock: {Clock, ctx.clock},
             body_store: {MmoTest.BodyStore, store: ctx.store},
             online_lookup: fn
               888 -> %{pid: remote_gate, identity: remote_id, scene: Scene}
               _ -> nil
             end
           ]},
          id: :cross_scene_whisper
        )
      )

    await(fn -> Scene.observe(scene).initialized end)
    local_ctx = %{ctx | scene: scene}
    a = identity(1)
    {pa, sa} = join(local_ctx, a, 10, "玩家甲", "player")
    ready(local_ctx, a, pa, sa)

    assert {:ok, speech} =
             Scene.say(scene, a, %{request(a, 888) | request_id: 1, channel: 1, text: "跨区问好"})

    assert speech.channel == 1

    assert_receive {:mmo_reliable, ^a, 1, %Session.Speech{identity: ^a, channel: 1, text: "跨区问好"}}

    assert_receive {:mmo_reliable, ^remote_id, 1,
                    %Session.Speech{
                      identity: ^remote_id,
                      channel: 1,
                      speaker_id: 10,
                      target_id: 888,
                      text: "跨区问好"
                    }}
  end

  test "Scene.update_npc_status 变更广播给同 Scene 可用玩家，新玩家 ready 入场时补推非空状态", ctx do
    p1 = identity(1)
    npc1 = identity(2)
    npc_idle = identity(3)
    p2 = identity(4)

    {pp1, sp1} = join(ctx, p1, 10, "玩家一", "player")
    ready(ctx, p1, pp1, sp1)

    {pn1, sn1} = join(ctx, npc1, 20, "铁匠", "npc", {4.0, 10.0, 2.0})
    ready(ctx, npc1, pn1, sn1)

    {pn2, sn2} = join(ctx, npc_idle, 21, "路人NPC", "npc", {5.0, 10.0, 2.0})
    ready(ctx, npc_idle, pn2, sn2)

    # 1. NPC1 状态变更 -> 广播给可用玩家 p1，不发给其他 NPC
    :ok = Scene.update_npc_status(ctx.scene, npc1, %{thinking: true, activity: "采石中"})

    assert_receive {:mmo_reliable, ^p1, 1,
                    %Session.NpcStatus{
                      identity: ^p1,
                      entity_id: 20,
                      entity_epoch: 2,
                      flags: 1,
                      activity: "采石中"
                    }},
                   1000

    refute_receive {:mmo_reliable, ^npc1, 1, %Session.NpcStatus{}}, 20
    refute_receive {:mmo_reliable, ^npc_idle, 1, %Session.NpcStatus{}}, 20

    # 2. 相同状态不重复广播
    :ok = Scene.update_npc_status(ctx.scene, npc1, %{thinking: true, activity: "采石中"})
    refute_receive {:mmo_reliable, ^p1, 1, %Session.NpcStatus{}}, 30

    # 3. 新玩家 p2 ready 入场时补推非空状态 NPC1，不推空闲 NPC2
    {pp2, sp2} = join(ctx, p2, 30, "玩家二", "player")
    refute_receive {:mmo_reliable, ^p2, 1, %Session.NpcStatus{}}, 20
    ready(ctx, p2, pp2, sp2)

    assert_receive {:mmo_reliable, ^p2, 1,
                    %Session.NpcStatus{
                      identity: ^p2,
                      entity_id: 20,
                      entity_epoch: 2,
                      flags: 1,
                      activity: "采石中"
                    }},
                   1000

    refute_receive {:mmo_reliable, ^p2, 1, %Session.NpcStatus{entity_id: 21}}, 30

    # 4. NPC1 恢复空闲时两个玩家都收到清零帧
    :ok = Scene.update_npc_status(ctx.scene, npc1, %{thinking: false, activity: ""})

    for player <- [p1, p2] do
      assert_receive {:mmo_reliable, ^player, 1,
                      %Session.NpcStatus{
                        identity: ^player,
                        entity_id: 20,
                        entity_epoch: 2,
                        flags: 0,
                        activity: ""
                      }},
                     1000
    end
  end

  defp join(ctx, who, id, name, kind, spawn \\ nil) do
    profile = %{MmoContracts.Relation.blank() | name: name}

    {:ok, player} =
      Scene.join(ctx.scene, who, %{id: id, kind: kind, profile: profile, spawn: spawn}, self())

    await(fn -> Scene.observe(ctx.scene).queue_length > 0 end)
    tick(ctx)
    assert_receive {:mmo_reliable, ^who, 1, %Session.SessionStart{} = start}, 2000
    {player, start}
  end

  defp ready(ctx, who, player, start) do
    Player.time_probe(player, who, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    Player.ready(player, who, start.baseline_transaction_seq, start.collision_revision)
    Player.observe(player)
    tick(ctx)

    await(fn ->
      Enum.any?(
        Scene.observe(ctx.scene).characters,
        &(&1.identity == who and Map.get(&1, :dialogue_available, false))
      )
    end)
  end

  defp tick(ctx) do
    target = Scene.observe(ctx.scene).tick + 1
    :atomics.put(ctx.clock, 1, div(target * 1_000_000 + 59, 60))
    send(ctx.scene, :tick)
    await(fn -> Scene.observe(ctx.scene).tick == target end)
  end

  defp await(predicate, attempts \\ 1000) do
    if predicate.() do
      :ok
    else
      assert attempts > 0
      Process.sleep(1)
      await(predicate, attempts - 1)
    end
  end
end
