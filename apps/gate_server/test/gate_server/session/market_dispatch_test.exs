defmodule GateServer.Session.MarketDispatchTest do
  @moduledoc """
  只测试（经济切片 E3）：验证 GateServer.Session.Dispatch 处理 MarketQuery / MarketAction，
  包括盘口下发、成交回执、成功后双向同步 WalletState + 0x81 材料余额，以及拒绝原因原样透传。
  """
  use ExUnit.Case, async: true

  alias GateServer.Session.{Dispatch, Sink}
  alias MmoContracts.Session

  defmodule FakeWorld do
    def material_balances(_ref, cid) do
      [%{seq: 77, material: 16, balance: cid * 4096, cost: 4096}]
    end
  end

  defmodule FakeMarket do
    def query("qinglan_market", _cid, _opts) do
      {:ok,
       %{
         hub_id: "qinglan_market",
         buy_orders: [
           %{
             order_id: 11,
             side: "buy",
             asset_kind: 1,
             asset_id: 16,
             unit_pack: 4096,
             unit_price: 35,
             qty_remaining: 50,
             owner_kind: "npc_seed",
             expires_at: ~U[2026-12-01 00:00:00Z]
           }
         ],
         sell_orders: [],
         my_orders: [],
         deliveries: [
           %{delivery_id: 21, asset_kind: 1, asset_id: 16, amount: 8192, source_kind: "buy_fill"}
         ],
         broker_fee_bps: 150,
         sales_tax_bps: 250
       }}
    end

    def query(_hub, _cid, _opts), do: {:error, :unknown_hub}

    def execute(%{hub_id: "qinglan_market", action: 4, quantity: qty}, _opts) do
      {:ok, %{order_id: 0, filled_qty: qty, balance: 8_500, world_seq: 77}}
    end

    def execute(%{hub_id: "qinglan_market", action: 5}, _opts) do
      {:error, :order_not_found}
    end
  end

  @identity %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp base_ctx do
    %{
      status: :in_scene,
      voxim_overlay: true,
      world_ref: :fake_world,
      world_mod: FakeWorld,
      market_mod: FakeMarket,
      economy_wallet_reader: fn _cid -> %{balance: 8_500, revision: 9} end,
      identity: @identity,
      cid: 1001,
      sink: Sink.quic(self(), @identity)
    }
  end

  test "MarketQuery 下发 MarketView 完整盘口与待领箱" do
    req = %Session.MarketQuery{
      identity: @identity,
      request_id: 1,
      hub_id: "qinglan_market",
      asset_kind: 1,
      asset_id: 16
    }

    assert {:ok, _} = Dispatch.handle({:market_query, req}, base_ctx())

    assert_receive {:mmo_reliable, @identity, 1, %Session.MarketView{} = view}
    assert view.request_id == 1
    assert view.hub_id == "qinglan_market"
    assert [%{order_id: 11, unit_price: 35, owner_kind: 2}] = view.buy_orders
    assert [%{delivery_id: 21, amount: 8192, source_kind: 1}] = view.deliveries
    assert view.broker_fee_bps == 150
    assert view.sales_tax_bps == 250
  end

  test "MarketAction 成交后下发 MarketResult、最新 WalletState 与 0x81 材料余额" do
    req = %Session.MarketAction{
      identity: @identity,
      request_id: 2,
      hub_id: "qinglan_market",
      action: 4,
      order_id: 0,
      asset_kind: 1,
      asset_id: 16,
      unit_price: 0,
      quantity: 3
    }

    assert {:ok, _} = Dispatch.handle({:market_action, req}, base_ctx())

    assert_receive {:mmo_reliable, @identity, 1, %Session.MarketResult{} = res}
    assert res.request_id == 2
    assert res.status == 0
    assert res.filled_qty == 3
    assert res.balance == 8_500
    assert res.world_seq == 77

    assert_receive {:mmo_reliable, @identity, 1,
                    %Session.WalletState{balance: 8_500, revision: 9}}

    assert_receive {:mmo_voxel_bytes, @identity, <<0x81, _::binary>>}
  end

  test "MarketAction 被拒时原样透传拒绝原因且不伪造成功" do
    req = %Session.MarketAction{
      identity: @identity,
      request_id: 3,
      hub_id: "qinglan_market",
      action: 5,
      order_id: 999,
      asset_kind: 0,
      asset_id: 0,
      unit_price: 0,
      quantity: 0
    }

    assert {:ok, _} = Dispatch.handle({:market_action, req}, base_ctx())

    assert_receive {:mmo_reliable, @identity, 1, %Session.MarketResult{} = res}
    assert res.request_id == 3
    assert res.status == 1
    assert res.reason == "order_not_found"
  end
end
