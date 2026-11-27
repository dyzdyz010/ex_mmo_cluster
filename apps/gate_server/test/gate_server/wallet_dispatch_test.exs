defmodule GateServer.WalletDispatchTest do
  @moduledoc "只测试（T0）：正式 Gate 分帧/分发配 Economy 替身，验证 WalletQuery 路由、身份校验与 WalletState 下发。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias GateServer.Session.{Dispatch, QuicConnection, Sink}
  alias MmoContracts.Session

  defmodule FakeEconomy do
    def wallet_state(cid) do
      send(Process.get(:test_owner) || self(), {:economy_wallet_state, cid})
      %{balance: 8_888, revision: 5}
    end
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  defp query,
    do: %Session.WalletQuery{
      identity: identity(),
      request_id: 42
    }

  defp context(economy) do
    %{
      status: :in_scene,
      cid: 1001,
      identity: identity(),
      economy: economy,
      sink: Sink.quic(self(), make_ref())
    }
  end

  test "Dispatch 处理 WalletQuery 经控制流下发权威 WalletState" do
    Process.put(:test_owner, self())
    ctx = context(FakeEconomy)
    assert {:ok, ^ctx} = Dispatch.handle({:wallet_query, query()}, ctx)
    assert_receive {:economy_wallet_state, 1001}

    assert_receive {:mmo_reliable, _, 1,
                    %Session.WalletState{identity: id, balance: 8_888, revision: 5}}

    assert id == identity()
    refute_receive {:mmo_voxel_bytes, _, _}
  end

  test "QuicConnection 接纳合法 WalletQuery 经异步 worker 返回 WalletState，并拒绝过期身份或移交中请求" do
    owner = self()

    economy = fn cid ->
      send(owner, {:worker_wallet_query, cid})
      %{balance: 1_234, revision: 9}
    end

    {:ok, state} =
      QuicConnection.init(
        conn: :test_connection,
        listener: self(),
        hello: :unused,
        economy_wallet_reader: economy
      )

    state = %{
      state
      | identity: identity(),
        cid: 1001,
        hello_seen: true,
        route: %{scene_ref: self(), world_ref: :unused},
        streams: %{control: %{purpose: 1, buffer: <<>>, started: true}}
    }

    {:ok, bytes} = Session.Codec.encode(query())

    assert {:noreply, next} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
               state
             )

    Process.unlink(next.edit_worker)

    on_exit(fn ->
      if Process.alive?(next.edit_worker), do: Process.exit(next.edit_worker, :kill)
    end)

    assert next.edit_pending == 1
    assert_receive {:worker_wallet_query, 1001}

    assert_receive {:mmo_reliable, _, 1,
                    %Session.WalletState{identity: id, balance: 1_234, revision: 9}}

    assert id == identity()

    # 过期 identity 与 transfer 中不得派发查询
    stale = %{query() | identity: %{identity() | session_epoch: 99}}
    {:ok, stale_bytes} = Session.Codec.encode(stale)

    assert {:noreply, rejected} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(stale_bytes)::32, stale_bytes::binary>>, :control, %{}},
               state
             )

    assert rejected.edit_pending == 0

    assert {:noreply, transferring} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
               %{state | pending_transfer: %{identity: identity()}}
             )

    assert transferring.edit_pending == 0
    refute_receive {:worker_wallet_query, _}
  end
end
