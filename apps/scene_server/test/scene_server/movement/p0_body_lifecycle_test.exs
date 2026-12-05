defmodule SceneServer.Movement.P0BodyLifecycleTest do
  @moduledoc "只测试：真实 Player、Native、PostgreSQL 的恢复切点。World 热/收据与 Gate 下行/进程生命周期为显式替身；不冒充完整 World 或客户端链路。"
  use ExUnit.Case, async: false
  alias MmoContracts.{Session, Voxel}
  alias SceneServer.Movement.{Player, CollisionUpdates, Replication}
  alias SceneServer.Body

  setup do
    MmoTest.Database.start!()

    # 身体经 DataService.BodyStore 落到 character_bodies（主键 cid，bigint）。测试库可由 MMO_TEST_DB_NAME 显式跨次共用，
    # 而 System.unique_integer 每个 VM 从头计数，跨次会撞上上一轮留下的行（:stale_owner 或读到旧身体）。
    # 取微秒系统时间（同 config/test.exs 默认测试库名的跨次唯一做法）：每次运行、每个用例各有自己的角色，
    # VM 内不回退且用例串行（async: false）；约 1.8e15，在 bigint 与 u64 线协议 / NIF 位宽之内。
    cid = System.system_time(:microsecond)
    replication = start_supervised!({Replication, [sink: MmoContracts.Session.Outbound]})

    profile =
      File.read!(Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__))
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    raw = %{
      "schema" => "voxim-m1-demo-v1",
      "profile" => profile,
      "l0_min" => [0, 0, 0],
      "l0_max_exclusive" => [1, 1, 1],
      "travel_min_m" => [2, 2, 2],
      "travel_max_exclusive_m" => [14, 14, 14],
      "test_combat_bounds_m" => [[2, 2, 2], [14, 14, 14]],
      "spawn_probes_m" => [[4, 10, 4]],
      "spawn_min_y_m" => 3
    }

    path = Path.join(System.tmp_dir!(), "body-config-#{cid}.json")
    File.write!(path, Jason.encode!(raw))
    on_exit(fn -> File.rm!(path) end)
    config = SceneServer.Movement.Scene.load_config!(path)

    cells =
      for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 3, do: 1, else: 0)>>

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 731,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      regions: [{{0, 0, 0}, <<>>}],
      chunks: [
        %Voxel.ChunkOccupancy{
          coord: {0, 0, 0},
          n: 16,
          scale_m: 1.0,
          origin_m: {0.0, 0.0, 0.0},
          cells: cells
        }
      ]
    }

    %{cid: cid, replication: replication, config: config, snapshot: snapshot}
  end

  defp open(ctx, epoch, snapshot \\ nil) do
    identity = %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}
    snapshot = snapshot || ctx.snapshot

    updates =
      CollisionUpdates.new(SceneServer.Native.VoximMovement)
      |> CollisionUpdates.initialize(snapshot)

    now = System.monotonic_time(:microsecond)

    opts = [
      id: ctx.cid,
      epoch: epoch,
      kind: 0,
      scene: self(),
      gate: Map.get(ctx, :gate, self()),
      replication: ctx.replication,
      identity: identity,
      config: ctx.config,
      probe: {4.0, 10.0, 4.0},
      updates: updates,
      content_version: snapshot.content_version,
      authority_ref: Map.get(ctx, :authority_ref),
      scene_id: 1,
      scene_epoch: 1,
      sink: MmoContracts.Session.Outbound,
      clock: {SceneServer.Movement.Clock, nil},
      mono_origin: now,
      time_mono_origin: now,
      time_origin: System.system_time(:microsecond),
      body_store: {DataService.BodyStore, []}
    ]

    player = start_supervised!(Supervisor.child_spec({Player, opts}, id: {:player, epoch}))
    send(player, {:anchor, 0, updates, snapshot.content_version, snapshot})
    assert_receive {:mmo_reliable, ^identity, 1, %Session.SessionStart{}}, 2000
    Player.ready(player, identity, snapshot.transaction_seq, 1)
    Player.observe(player)
    {player, identity}
  end

  defp wound(player, identity) do
    {:ok, target} = Player.hit_context(player)

    hit = %{
      target: target,
      key: {identity, 1},
      request_id: 1,
      part: :legs,
      # 动量切片 1c（I7）：腿部机械外伤能量输入，通过唯一外伤曲线产生创伤。
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt},
      actor: %{position: target.position, cid: 999, life_generation: 1, identity: identity}
    }

    assert {:ok, receipt} = Player.receive_effect(player, hit)
    receipt
  end

  defp forward_gate(receiver) do
    receive do
      :shutdown ->
        :ok

      message ->
        send(receiver, message)
        forward_gate(receiver)
    end
  end

  test "伤后重登保留身体和已扣食物，重复快照不重吃，停机时间不推进身体", ctx do
    {player, old} = open(ctx, 1)
    receipt = wound(player, old)
    assert receipt.body.life < 100
    expected_depth = Player.body_snapshot(player).body.traumas.legs.depth
    assert expected_depth > 0.1

    # 仅 World 发送者替身：提交序号及营养量为手写小例，不调用被测算法构造期望。
    food = %{ctx.cid => %{9 => %{protein_g: 0.0, energy_j: 1000.0}}}
    snapshot = Map.put(ctx.snapshot, :food_receipts, food)
    assert :ok = Player.stop(player)
    {fresh, _} = open(ctx, 2, snapshot)
    saved = Player.body_snapshot(fresh)
    assert saved.body.traumas.legs.depth == expected_depth
    assert saved.body.traumas.legs.heal == 0.0
    assert saved.food_cursors == %{731 => 9}
    assert_in_delta Body.heat_content_j(saved.body), Body.heat_content_j(Body.new()), 1.0e-6
    assert saved.body.fat_reserve_j == Body.new().fat_reserve_j + 1000.0
    assert :ok = Player.stop(fresh)
    {again, _} = open(ctx, 3, snapshot)
    assert Player.body_snapshot(again) == saved
    assert :ok = Player.stop(again)
  end

  test "已回复的伤害在 owner 被kill后仍可恢复", ctx do
    {player, identity} = open(ctx, 1)
    wound(player, identity)
    expected_depth = Player.body_snapshot(player).body.traumas.legs.depth
    assert expected_depth > 0.1
    ref = Process.monitor(player)
    Process.exit(player, :kill)
    assert_receive {:DOWN, ^ref, :process, ^player, :killed}
    {restored, _} = open(ctx, 2)
    assert Player.body_snapshot(restored).body.traumas.legs.depth == expected_depth
    assert :ok = Player.stop(restored)
  end

  test "两个停止请求共用一次 World fence，确认前收到的热量随身体恢复", ctx do
    cid = ctx.cid
    {player, _} = open(Map.put(ctx, :authority_ref, self()), 1)
    monitor = Process.monitor(player)
    first = Task.async(fn -> Player.stop(player) end)
    assert_receive {:body_detach, ^cid, ^player, fence}

    # 第二个真实 GenServer 请求与后续只读调用来自同一发送者：读回是已处理第二个 stop 的屏障。
    # 不能仅启动第二个 Task 就发 fence，否则它可能在 Player 已退出后才调用 stop，产生假通过。
    second = :gen_server.send_request(player, :stop)
    Player.body_snapshot(player)
    refute_receive {:body_detach, ^cid, ^player, _}, 0
    assert :timeout = :gen_server.wait_response(second, 0)
    assert Task.yield(first, 0) == nil

    # World 发送者替身：同一发送者保证最后一笔 90 J 热作用先于 detach 确认。
    send(
      player,
      {:body_heat,
       %{
         q_j: 90.0,
         tissue_j: 30.0,
         max_contact_k: 320.0,
         sole_k: 315.0,
         immersed: 0.25,
         dt_s: 0.5,
         seq: 11
       }}
    )

    send(player, {:body_detached, fence})
    assert :ok = Task.await(first)
    assert {:reply, :ok} = :gen_server.wait_response(second, 1000)
    assert_receive {:DOWN, ^monitor, :process, ^player, :normal}
    refute_receive {:body_detach, ^cid, ^player, _}, 0

    {restored, _} = open(ctx, 2)
    saved = Player.body_snapshot(restored)
    assert saved.body_exchange_j == 90.0

    assert saved.body_heat == %{
             q_j: 90.0,
             tissue_j: 30.0,
             max_contact_k: 320.0,
             sole_k: 315.0,
             immersed: 0.25
           }

    assert :ok = Player.stop(restored)
  end

  test "Gate 进程 DOWN 开始的退出可接纳 stop 等待者，收到原 fence 才结束", ctx do
    cid = ctx.cid
    receiver = self()
    gate = spawn(fn -> forward_gate(receiver) end)
    on_exit(fn -> if Process.alive?(gate), do: Process.exit(gate, :kill) end)
    {player, _} = open(ctx |> Map.put(:gate, gate) |> Map.put(:authority_ref, self()), 1)
    monitor = Process.monitor(player)
    send(gate, :shutdown)
    assert_receive {:body_detach, ^cid, ^player, fence}

    waiter = :gen_server.send_request(player, :stop)
    Player.body_snapshot(player)
    assert :timeout = :gen_server.wait_response(waiter, 0)
    refute_receive {:body_detach, ^cid, ^player, _}, 0
    send(player, {:body_detached, fence})
    assert {:reply, :ok} = :gen_server.wait_response(waiter, 1000)
    assert_receive {:DOWN, ^monitor, :process, ^player, :normal}
  end

  test "相同收据序号按 content_version 分开消费，回到原世界不会重吃", ctx do
    first_world =
      Map.put(ctx.snapshot, :food_receipts, %{
        ctx.cid => %{9 => %{protein_g: 0.0, energy_j: 1000.0}}
      })

    second_world =
      %{ctx.snapshot | content_version: 732}
      |> Map.put(:food_receipts, %{ctx.cid => %{9 => %{protein_g: 0.0, energy_j: 2000.0}}})

    {first, _} = open(ctx, 1, first_world)
    assert :ok = Player.stop(first)
    {second, _} = open(ctx, 2, second_world)
    saved = Player.body_snapshot(second)
    assert saved.food_cursors == %{731 => 9, 732 => 9}
    assert saved.body.fat_reserve_j == Body.new().fat_reserve_j + 3000.0
    assert :ok = Player.stop(second)
    {returned, _} = open(ctx, 3, first_world)
    assert Player.body_snapshot(returned) == saved
    assert :ok = Player.stop(returned)
  end

  test "吸收进食收据并持久化游标后向 authority_ref 回执退休，墓碑 delta 不报错也不重复回执", ctx do
    cid = ctx.cid

    snapshot =
      Map.put(ctx.snapshot, :food_receipts, %{
        cid => %{9 => %{protein_g: 0.0, energy_j: 1000.0}}
      })

    {player, _} = open(Map.put(ctx, :authority_ref, self()), 1, snapshot)
    assert_receive {:food_receipt_ack, ^cid, 9}

    stopping = Task.async(fn -> Player.stop(player) end)
    assert_receive {:body_detach, ^cid, ^player, fence}
    send(player, {:body_detached, fence})
    assert :ok = Task.await(stopping)

    # 重入若遇到仅含 nil 墓碑的快照，Player 不应崩溃也不应重复发送 ack
    tombstone_snapshot = Map.put(ctx.snapshot, :food_receipts, %{cid => %{9 => nil}})
    {player2, _} = open(Map.put(ctx, :authority_ref, self()), 2, tombstone_snapshot)
    _ = Player.body_snapshot(player2)
    refute_receive {:food_receipt_ack, ^cid, _}, 50

    stopping2 = Task.async(fn -> Player.stop(player2) end)
    assert_receive {:body_detach, ^cid, ^player2, fence2}
    send(player2, {:body_detached, fence2})
    assert :ok = Task.await(stopping2)
  end

  test "移交 :prepared 预备态不提前回执 food_receipts；激活持久化游标后才回执，未激活取消不丢食物", ctx do
    cid = ctx.cid
    {source, id1} = open(Map.put(ctx, :authority_ref, self()), 1, ctx.snapshot)

    # 模拟源 Player 进入 :requested 状态后正常 seal 导出移交 cut
    :sys.replace_state(source, fn s ->
      %{s | transfer: :requested, origin: 0, slots: SceneServer.Movement.InputSlots.new(id1, 0)}
    end)

    sealing = Task.async(fn -> Player.seal(source, id1) end)
    assert_receive {:body_detach, ^cid, ^source, fence}
    send(source, {:body_detached, fence})
    assert {:ok, cut} = Task.await(sealing)

    # 目标 Player 以 :prepared 态导入带进食收据的 tail delta（此时 body_owned == false）
    id2 = %Session.Identity{session_epoch: 2, scene_id: 1, scene_epoch: 1}

    updates =
      CollisionUpdates.new(SceneServer.Native.VoximMovement)
      |> CollisionUpdates.initialize(ctx.snapshot)

    now = System.monotonic_time(:microsecond)

    food_delta = %Voxel.CanonicalDelta{
      transaction_seq: 1,
      transaction: %{
        seq: 1,
        entries: [],
        coarse: [],
        food_receipts: %{cid => %{1 => %{protein_g: 2.0, energy_j: 500.0}}}
      },
      chunks: []
    }

    target_opts = [
      id: cid,
      epoch: 2,
      kind: 0,
      scene: self(),
      gate: self(),
      replication: ctx.replication,
      identity: id2,
      config: ctx.config,
      probe: {4.0, 10.0, 4.0},
      updates: updates,
      content_version: ctx.snapshot.content_version,
      authority_ref: self(),
      scene_id: 1,
      scene_epoch: 1,
      sink: MmoContracts.Session.Outbound,
      clock: {SceneServer.Movement.Clock, nil},
      time_origin: MmoContracts.ServerTime.server_us(),
      time_mono_origin: now,
      mono_origin: now,
      import: cut,
      tick: 0,
      tail: [food_delta]
    ]

    prepared = start_supervised!({Player, target_opts}, id: :prepared_food_abort)
    # 推一拍 timeline 让 :prepared 态在内存消费 tail 里的进食收据
    send(prepared, {:timeline, 1, 1, 1, [], []})
    assert Player.body_snapshot(prepared).food_cursors == %{731 => 1}

    # 关键不变量：未激活（body_owned == false）时绝不能向 World 发 ack！
    refute_receive {:food_receipt_ack, ^cid, _}, 50

    # 模拟 Ready 超时取消移交：直接停掉预备 Player，DB 中 cursor 仍为空、World 未收到 ack
    assert :ok = Player.stop(prepared)
    refute_receive {:food_receipt_ack, ^cid, _}, 50

    # 再开一个预备 Player，在 :prepared 态消费收据（仍不 ack），正式 activate 持久化后立即补发 {:food_receipt_ack, cid, 1}
    id3 = %Session.Identity{session_epoch: 3, scene_id: 1, scene_epoch: 1}

    prepared2 =
      start_supervised!(
        {Player, Keyword.put(target_opts, :identity, id3) |> Keyword.put(:epoch, 3)},
        id: :prepared_food_activate
      )

    send(prepared2, {:timeline, 1, 1, 1, [], []})
    assert Player.body_snapshot(prepared2).food_cursors == %{731 => 1}
    refute_receive {:food_receipt_ack, ^cid, _}, 50

    assert :ok = Player.activate(prepared2, id3)
    assert_receive {:food_receipt_ack, ^cid, 1}, 200

    stopping = Task.async(fn -> Player.stop(prepared2) end)
    assert_receive {:body_detach, ^cid, ^prepared2, fence2}
    send(prepared2, {:body_detached, fence2})
    assert :ok = Task.await(stopping)
    assert :ok = Player.stop(source)
  end

  test "跨 Scene 顶号重连遭遇延迟 body_detach 时，旧 Player 落盘收到 :stale_owner 优雅停机不击穿调用方", ctx do
    cid = ctx.cid
    {old_player, _} = open(Map.put(ctx, :authority_ref, self()), 1, ctx.snapshot)

    # 旧 Player 开始停机并卡在 body_detach 围栏；此时新 Scene 抢先以更高 session_epoch=2 完成 BodyStore.claim
    stopping = Task.async(fn -> Player.stop(old_player) end)
    assert_receive {:body_detach, ^cid, ^old_player, fence}

    {new_player, _} = open(Map.put(ctx, :authority_ref, self()), 2, ctx.snapshot)
    assert Player.running?(new_player)

    # 放行旧 Player 的延迟 body_detach：persist_body 命中 {:error, :stale_owner} 必须优雅退让、Player.stop 返回 :ok
    send(old_player, {:body_detached, fence})
    assert :ok = Task.await(stopping)
    refute Player.running?(old_player)

    stopping_new = Task.async(fn -> Player.stop(new_player) end)
    assert_receive {:body_detach, ^cid, ^new_player, fence2}
    send(new_player, {:body_detached, fence2})
    assert :ok = Task.await(stopping_new)
  end
end
