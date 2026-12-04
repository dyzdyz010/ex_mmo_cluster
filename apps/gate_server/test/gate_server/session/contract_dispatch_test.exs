defmodule GateServer.Session.ContractDispatchTest do
  @moduledoc """
  只测试（T0/组件集成，经济切片 E4）：验证 `GateServer.Session.Dispatch` 分发
  `ContractQuery` / `ContractAction`：
  - 查询成功返回完整 `ContractView`（声望/档位/有效费率/公会税/金库余额/合约列表）；
  - 敌对声望被拒绝时透传 `ContractResult(status=1, reason="hub_hostile_access_denied")`；
  - 合约动作成功后同步下发 `ContractResult`、`WalletState` 与材料余额帧。
  """
  use ExUnit.Case, async: true

  alias GateServer.Session.{Dispatch, Sink}
  alias MmoContracts.Session

  defmodule FakeContracts do
    def query("qinglan_market", 202, _opts), do: {:error, :hub_hostile_access_denied}

    def query("qinglan_market", 101, _opts) do
      {:ok,
       %{
         hub_id: "qinglan_market",
         reputation_score: 2_500,
         standing_tier: :friendly,
         standing_tier_code: 4,
         broker_fee_bps: 112,
         sales_tax_bps: 187,
         guild_tax_bps: 500,
         hub_org_share_bps: 2_000,
         hub_org_balance: 9_000,
         guild_org_balance: 1_500,
         contracts: [
           %{
             contract_id: 501,
             status: "open",
             issuer_cid: 101,
             issuer_name: "lin",
             assignee_cid: nil,
             offer_currency: 0,
             ask_currency: 800,
             offer_assets: [%{kind: 1, id: 16, amount: 4096}],
             ask_assets: [],
             expires_at: DateTime.from_unix!(1_750_000_000)
           }
         ]
       }}
    end

    def execute(%{action: 1}, _opts) do
      {:ok, %{contract_id: 502, balance: 4_800, world_seq: 99}}
    end
  end

  defmodule FakeWorld do
    def material_balances(_ref, 101),
      do: [%{material: 16, balance: 4096, cost: 4096, seq: 99}]
  end

  defp base_state(cid) do
    identity = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    %{
      status: :in_scene,
      cid: cid,
      identity: identity,
      sink: Sink.quic(self(), identity),
      contracts_mod: FakeContracts,
      world_mod: FakeWorld,
      world_ref: :fake_world,
      economy_wallet_reader: fn _cid -> %{balance: 4_800, revision: 7} end
    }
  end

  test "ContractQuery 正常下发 ContractView；敌对角色下发 hub_hostile_access_denied" do
    state = base_state(101)
    identity = state.identity

    req = %Session.ContractQuery{
      identity: identity,
      request_id: 11,
      hub_id: "qinglan_market",
      scope: 0
    }

    assert {:ok, _} = Dispatch.handle({:contract_query, req}, state)

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ContractView{
                      request_id: 11,
                      reputation_score: 2_500,
                      standing_tier: 4,
                      broker_fee_bps: 112,
                      sales_tax_bps: 187,
                      guild_tax_bps: 500,
                      hub_org_balance: 9_000,
                      guild_org_balance: 1_500,
                      contracts: [%Session.ContractEntry{contract_id: 501, issuer_name: "lin"}]
                    }}

    hostile_state = base_state(202)
    assert {:ok, _} = Dispatch.handle({:contract_query, req}, hostile_state)

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ContractResult{
                      request_id: 11,
                      status: 1,
                      reason: "hub_hostile_access_denied"
                    }}
  end

  test "ContractAction 成功后同步下发 ContractResult + WalletState + 材料余额帧" do
    state = base_state(101)
    identity = state.identity

    req = %Session.ContractAction{
      identity: identity,
      request_id: 12,
      hub_id: "qinglan_market",
      action: 1,
      contract_id: 0,
      assignee_cid: 0,
      offer_currency: 0,
      ask_currency: 800,
      offer_assets: [%Session.TradeAsset{kind: 1, id: 16, amount: 4096}],
      ask_assets: [],
      ttl_hours: 24
    }

    assert {:ok, _} = Dispatch.handle({:contract_action, req}, state)

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ContractResult{
                      request_id: 12,
                      status: 0,
                      reason: "ok",
                      contract_id: 502,
                      balance: 4_800,
                      world_seq: 99
                    }}

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.WalletState{balance: 4_800, revision: 7}}

    assert_receive {:mmo_voxel_bytes, ^identity, <<0x81, _::binary>>}
  end
end
