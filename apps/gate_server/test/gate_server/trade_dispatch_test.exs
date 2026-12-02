defmodule GateServer.TradeDispatchTest do
  @moduledoc """
  只测试（T0，经济切片 E2）：正式 Gate 分帧/分发配 Scene 与 Economy 替身，
  验证 TradeAction 路由、身份/移交拒绝、结算编排调用、终态回填与双端 WalletState + 材料余额刷新。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias GateServer.Session.{Dispatch, QuicConnection, Sink}
  alias MmoContracts.Session

  defmodule FakeScene do
    def trade_action(owner, identity, request) do
      send(owner, {:scene_trade_action, identity, request})
      Process.get(:fake_scene_reply)
    end

    def finish_trade_settlement(owner, trade_id, revision, result) do
      send(owner, {:scene_trade_finished, trade_id, revision, result})
      :ok
    end
  end

  defmodule FakeWorld do
    def material_balances(_world_ref, cid) do
      [
        %{
          seq: 9,
          material: 16,
          balance: if(cid == 10, do: 0, else: 4096),
          cost: 2_097_152
        }
      ]
    end
  end

  defp id_a, do: %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  defp id_b, do: %Session.Identity{session_epoch: 4, scene_id: 2, scene_epoch: 3}

  defp action_msg(identity \\ id_a(), attrs \\ %{}) do
    struct!(
      Session.TradeAction,
      Map.merge(
        %{
          identity: identity,
          request_id: 77,
          trade_id: 9,
          action: 5,
          target_id: 0,
          revision: 6,
          currency: 0,
          assets: []
        },
        attrs
      )
    )
  end

  test "Dispatch 在 Scene 返回 {:settle, plan} 时执行结算、回填 Scene 并向双端推送最新钱包与材料余额" do
    plan = %{
      settlement_id: "p2p:2:9:6",
      kind: "p2p_trade",
      scene_id: 2,
      trade_id: 9,
      revision: 6,
      payer_cid: 20,
      payee_cid: 10,
      gross_currency: 1000,
      tax_bps: 0,
      transfers: [%{from: 10, to: 20, asset: {:material, 16, 4096}}],
      peers: [
        %{identity: id_a(), cid: 10, gate: self()},
        %{identity: id_b(), cid: 20, gate: self()}
      ],
      meta: %{}
    }

    Process.put(:fake_scene_reply, {:settle, plan})
    owner = self()

    ctx = %{
      status: :in_scene,
      cid: 20,
      identity: id_b(),
      scene: FakeScene,
      scene_ref: owner,
      world_ref: :fake_world,
      world_mod: FakeWorld,
      sink: Sink.quic(self(), make_ref()),
      economy_wallet_reader: fn
        10 -> %{balance: 1000, revision: 2}
        20 -> %{balance: 500, revision: 3}
      end,
      economy_settler: fn req ->
        send(owner, {:economy_settle_called, req.settlement_id, req.world_ref})
        {:ok, %{settlement_id: req.settlement_id, world_seq: 321}}
      end
    }

    assert {:ok, ^ctx} = Dispatch.handle({:trade_action, action_msg(id_b())}, ctx)

    assert_receive {:scene_trade_action, _, %Session.TradeAction{request_id: 77}}
    assert_receive {:economy_settle_called, "p2p:2:9:6", :fake_world}
    assert_receive {:scene_trade_finished, 9, 6, {:ok, %{world_seq: 321}}}

    # 请求方收到 settled 回执
    assert_receive {:mmo_reliable, _, 1,
                    %Session.TradeResult{
                      request_id: 77,
                      trade_id: 9,
                      status: 2,
                      reason: "ok",
                      world_seq: 321
                    }}

    # 双端均收到最新 WalletState 与 0x81 材料余额帧
    assert_receive {:mmo_reliable, _, 1, %Session.WalletState{balance: 1000, revision: 2}}
    assert_receive {:mmo_reliable, _, 1, %Session.WalletState{balance: 500, revision: 3}}
    assert_receive {:mmo_voxel_bytes, _, <<0x81, _::binary>>}
    assert_receive {:mmo_voxel_bytes, _, <<0x81, _::binary>>}
  end

  test "QuicConnection 校验 TradeAction 身份与移交态，合法帧经异步 worker 转发" do
    owner = self()

    defmodule InlineScene do
      def trade_action(dest, _identity, req) do
        send(dest, {:worker_trade_action, req.request_id})
        {:ok, %{trade_id: 12, state: :invited, revision: 1}}
      end
    end

    {:ok, state} =
      QuicConnection.init(
        conn: :test_connection,
        listener: self(),
        hello: :unused,
        scene_module: InlineScene
      )

    state = %{
      state
      | identity: id_a(),
        cid: 10,
        hello_seen: true,
        route: %{scene_ref: owner, world_ref: :unused},
        streams: %{control: %{purpose: 1, buffer: <<>>, started: true}}
    }

    {:ok, bytes} =
      Session.Codec.encode(action_msg(id_a(), %{action: 1, target_id: 20, trade_id: 0}))

    assert {:noreply, next} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
               state
             )

    Process.unlink(next.edit_worker)

    on_exit(fn ->
      if Process.alive?(next.edit_worker), do: Process.exit(next.edit_worker, :kill)
    end)

    assert_receive {:worker_trade_action, 77}

    assert_receive {:mmo_reliable, _, 1,
                    %Session.TradeResult{request_id: 77, trade_id: 12, status: 0, reason: "ok"}}

    # 过期身份不派发且立即返回 rejected
    stale = action_msg(%{id_a() | session_epoch: 999}, %{request_id: 78})
    {:ok, stale_bytes} = Session.Codec.encode(stale)

    assert {:noreply, rejected} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(stale_bytes)::32, stale_bytes::binary>>, :control, %{}},
               state
             )

    assert rejected.edit_pending == 0
    refute_receive {:worker_trade_action, 78}
  end
end
