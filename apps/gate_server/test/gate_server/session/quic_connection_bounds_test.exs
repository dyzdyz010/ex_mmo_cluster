defmodule GateServer.Session.QuicConnectionBoundsTest do
  @moduledoc """
  只测试 Slice 4 的 Gate 连接内存边界不变量（纯状态机 T0）：
  1. 慢消费者可靠出站队列超过 `max_reliable_queue_bytes` 时立即清空积压并显式断连（`:transport_closed`）；
  2. Scene 移交 `:prepared` 后超过 Ready 截止时间未收到 Ready，显式调用目标 `scene.leave` 释放预留并断连，过期定时器不误伤。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  import ExUnit.CaptureLog
  alias GateServer.Session.QuicConnection
  alias MmoContracts.Session

  defmodule FakeScene do
    def leave(owner, identity) do
      send(owner, {:scene_leave, identity})
      :ok
    end
  end

  defp id(scene_id, epoch),
    do: %Session.Identity{session_epoch: epoch, scene_id: scene_id, scene_epoch: 1}

  defp base_state(opts) do
    {:ok, state} =
      QuicConnection.init(
        Keyword.merge(
          [
            conn: :test_connection,
            listener: self(),
            hello: :unused,
            scene_module: FakeScene
          ],
          opts
        )
      )

    %{
      state
      | identity: id(1, 1),
        cid: 1001,
        hello_seen: true,
        route: %{scene_ref: self(), world_ref: :unused},
        # 模拟 voxel 流（purpose 2）处于 busy 状态，后续可靠消息只能排队。
        purposes: %{1 => :ctrl, 2 => :vox},
        streams: %{
          ctrl: %{purpose: 1, buffer: <<>>, started: true},
          vox: %{purpose: 2, buffer: <<>>, started: true}
        },
        busy: MapSet.new([1, 2])
    }
  end

  test "1. 慢消费者可靠队列超过字节上限时释放积压并显式断连" do
    state = base_state(max_reliable_queue_bytes: 100)
    payload_60 = :binary.copy(<<1>>, 60)

    assert {:noreply, s1} =
             QuicConnection.handle_info({:mmo_voxel_bytes, state.identity, payload_60}, state)

    assert s1.closing == false
    assert s1.reliable_bytes == 60
    assert {:reply, stats, _} = QuicConnection.handle_call(:stats, {self(), make_ref()}, s1)
    assert stats.reliable_bytes == 60
    assert stats.max_reliable_queue_bytes == 100

    # 第二条 60 B 将使可靠队列达 120 B > 100 B，必须立即清空 voxel 积压并断连
    log =
      capture_log(fn ->
        assert {:noreply, s2} =
                 QuicConnection.handle_info({:mmo_voxel_bytes, s1.identity, payload_60}, s1)

        assert s2.closing == true
        assert s2.end_reason == :transport_closed
        assert :queue.is_empty(s2.reliable[2])
        # 控制流只剩下关连用的单条 SessionEnd 帧，不再携带 60 B 积压
        assert s2.reliable_bytes < 60
      end)

    assert log =~ "reliable_queue_overflow"
  end

  test "2. 移交 :prepared Ready 超时显式撤销目标 Scene 预留并断连，旧定时器不误伤" do
    fresh = id(2, 2)
    stale = id(2, 99)

    pending = %{
      identity: fresh,
      route: %{scene_ref: self(), world_ref: :unused},
      player: self(),
      cid: 1001,
      transaction_seq: 10,
      collision_revision: 1,
      cut_tick: 100,
      processed_input_seq: 5,
      started_us: 0,
      input_batches: 0,
      ready_timer: nil
    }

    state = %{base_state(transfer_ready_timeout_ms: 50) | pending_transfer: pending}

    # 不匹配当前 pending identity 的旧定时器直接忽略
    assert {:noreply, unchanged} =
             QuicConnection.handle_info({:transfer_ready_timeout, stale}, state)

    assert unchanged.closing == false
    assert unchanged.pending_transfer == pending
    refute_received {:scene_leave, _}

    # 匹配当前 pending identity 的超时触发 leave + close
    log =
      capture_log(fn ->
        assert {:noreply, closed} =
                 QuicConnection.handle_info({:transfer_ready_timeout, fresh}, state)

        assert closed.closing == true
        assert closed.end_reason == :transport_closed
        assert closed.pending_transfer == nil
      end)

    assert_receive {:scene_leave, ^fresh}
    assert log =~ "mmo_transfer_ready_timeout"
  end

  test "3. 空闲控制流关闭先发 SessionEnd+FIN 不立即硬掐连接，等待 send_shutdown_complete 或兜底超时；阻塞/发送失败则立即硬关" do
    me = self()

    send_ok = fn stream, iolist, flags ->
      send(me, {:quicer_send, stream, IO.iodata_to_binary(iolist), flags})
      {:ok, IO.iodata_length(iolist)}
    end

    shutdown_spy = fn conn, flags, code ->
      send(me, {:quicer_shutdown, conn, flags, code})
      :ok
    end

    # 场景 A：控制流空闲（purpose 1 不在 busy 中）——优雅发 SessionEnd(flags=4|0x1000)，不得立即 async_shutdown_connection
    idle_state = %{
      base_state(quicer_send: send_ok, quicer_shutdown: shutdown_spy)
      | busy: MapSet.new([2])
    }

    capture_log(fn ->
      assert {:noreply, closing} =
               QuicConnection.handle_info({:mmo_close, idle_state.identity, 1}, idle_state)

      assert closing.closing == true
      assert is_reference(closing.shutdown_timer)
      assert_receive {:quicer_send, :ctrl, _bytes, 0x1004}
      refute_receive {:quicer_shutdown, _, _, _}, 30

      # 非控制流的 send_shutdown_complete 不得误取消控制流关闭兜底定时器
      assert {:noreply, still_armed} =
               QuicConnection.handle_info({:quic, :send_shutdown_complete, :vox, true}, closing)

      assert still_armed.shutdown_timer == closing.shutdown_timer
      refute_receive {:quicer_shutdown, _, _, _}, 30

      # 收到控制流的 send_shutdown_complete 后才关闭传输层并取消兜底定时器
      assert {:noreply, done} =
               QuicConnection.handle_info(
                 {:quic, :send_shutdown_complete, :ctrl, true},
                 still_armed
               )

      assert done.shutdown_timer == nil
      assert_receive {:quicer_shutdown, :test_connection, 0, 0}
    end)

    # 场景 B：控制流存在但正有普通在途帧（busy）——SessionEnd+FIN 排队等待在途帧完成并挂兜底定时器，不得立即硬掐断；
    # 在途帧 send_complete 后冲出 SessionEnd+FIN；若对端无响应则 :force_shutdown 兜底硬关
    busy_state = base_state(quicer_send: send_ok, quicer_shutdown: shutdown_spy)

    capture_log(fn ->
      assert {:noreply, closing} =
               QuicConnection.handle_info({:mmo_close, busy_state.identity, 1}, busy_state)

      assert closing.closing == true
      assert is_reference(closing.shutdown_timer)
      refute_receive {:quicer_shutdown, _, _, _}, 30

      # 在途帧完成后立刻冲出 SessionEnd+FIN
      assert {:noreply, flushed} =
               QuicConnection.handle_info({:quic, :send_complete, :ctrl, false}, closing)

      assert_receive {:quicer_send, :ctrl, _bytes, 0x1004}

      # 模拟对端失联：:force_shutdown 触发硬关并清空定时器
      assert {:noreply, forced} = QuicConnection.handle_info(:force_shutdown, flushed)
      assert forced.shutdown_timer == nil
      assert_receive {:quicer_shutdown, :test_connection, 0, 0}
    end)

    # 场景 C：控制流缺失（未开流）或空闲控制流 async_send 立即失败——必须立即硬关
    missing_ctrl = %{
      base_state(quicer_send: send_ok, quicer_shutdown: shutdown_spy)
      | purposes: %{2 => :vox}
    }

    capture_log(fn ->
      assert {:noreply, closing} =
               QuicConnection.handle_info({:mmo_close, missing_ctrl.identity, 1}, missing_ctrl)

      assert closing.closing == true
      assert closing.shutdown_timer == nil
      assert_receive {:quicer_shutdown, :test_connection, 0, 0}
    end)

    send_closed = fn _stream, _iolist, _flags -> {:error, :closed} end

    failed_state = %{
      base_state(quicer_send: send_closed, quicer_shutdown: shutdown_spy)
      | busy: MapSet.new([2])
    }

    capture_log(fn ->
      assert {:noreply, closing} =
               QuicConnection.handle_info({:mmo_close, failed_state.identity, 1}, failed_state)

      assert closing.closing == true
      assert_receive {:quicer_shutdown, :test_connection, 0, 0}
    end)
  end

  test "4. 空闲已开流允许单条大于等待配额的大帧直接下发，积压时仍严格按等待配额断连" do
    me = self()

    send_ok = fn stream, iolist, _flags ->
      send(me, {:sent, stream, IO.iodata_length(iolist)})
      {:ok, IO.iodata_length(iolist)}
    end

    idle_vox = %{
      base_state(max_reliable_queue_bytes: 100, quicer_send: send_ok)
      | busy: MapSet.new([1])
    }

    big_frame = :binary.copy(<<7>>, 250)

    # 空闲已开流直接提交，不误杀首次大帧
    assert {:noreply, s1} =
             QuicConnection.handle_info(
               {:mmo_voxel_bytes, idle_vox.identity, big_frame},
               idle_vox
             )

    assert s1.closing == false
    assert MapSet.member?(s1.busy, 2)
    assert s1.reliable_bytes == 0
    assert_receive {:sent, :vox, _}

    # 此时 purpose 2 已 busy，后续排队超过 100 B 必须显式溢出断连
    log =
      capture_log(fn ->
        assert {:noreply, s2} =
                 QuicConnection.handle_info({:mmo_voxel_bytes, s1.identity, big_frame}, s1)

        assert s2.closing == true
        assert s2.end_reason == :transport_closed
      end)

    assert log =~ "reliable_queue_overflow"
  end

  defmodule FakeJoinAuth do
    def join(join, _hello), do: {:ok, %{id: join.cid, name: "join_test"}, nil}
  end

  defmodule FakeJoinRouter do
    def route(1), do: {:ok, %{scene_ref: :fake_scene, world_ref: :fake_world, scene_epoch: 1}}
  end

  test "5. Join 收到异步 claim 的 :stale_owner / :join_failed / :claim_timeout 均显式关连而非抛 CaseClauseError" do
    me = self()

    send_ok = fn stream, iolist, flags ->
      send(me, {:quicer_send, stream, IO.iodata_length(iolist), flags})
      {:ok, IO.iodata_length(iolist)}
    end

    shutdown_spy = fn conn, flags, code ->
      send(me, {:quicer_shutdown, conn, flags, code})
      :ok
    end

    join_msg = %Session.Join{request_id: 1, username: "u", token: "t", cid: 501, scene_id: 1}
    {:ok, join_payload} = Session.Codec.encode(join_msg)
    join_bytes = IO.iodata_to_binary(join_payload)
    join_frame = <<1, byte_size(join_bytes)::32, join_bytes::binary>>

    for {reply, expected_reason} <- [
          {{%Session.Identity{session_epoch: 10, scene_id: 1, scene_epoch: 1},
            {:error, :stale_owner}}, :duplicate_character},
          {{%Session.Identity{session_epoch: 11, scene_id: 1, scene_epoch: 1},
            {:error, {:join_failed, {:timeout, :scene_stalled}}}}, :scene_unavailable},
          {{nil, {:error, {:claim_timeout, {:timeout, :registry_busy}}}}, :scene_unavailable}
        ] do
      listener =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:claim_deadline, _, _, _, _, %{id: 501}}} ->
              GenServer.reply(from, reply)

            {:"$gen_call", from, {:claim, _, _, %{id: 501}}} ->
              GenServer.reply(from, reply)
          end
        end)

      pre_join = %{
        base_state(quicer_send: send_ok, quicer_shutdown: shutdown_spy)
        | hello_seen: true,
          hello: %{account_id: 1},
          identity: nil,
          cid: nil,
          listener: listener,
          auth: FakeJoinAuth,
          router: FakeJoinRouter,
          scene: :fake_scene_mod,
          busy: MapSet.new(),
          purposes: %{},
          streams: %{:ctrl => %{purpose: nil, buffer: <<>>, started: false}}
      }

      capture_log(fn ->
        assert {:noreply, closed} =
                 QuicConnection.handle_info({:quic, join_frame, :ctrl, 0}, pre_join)

        assert closed.closing == true
        assert closed.end_reason == expected_reason
      end)
    end
  end
end
