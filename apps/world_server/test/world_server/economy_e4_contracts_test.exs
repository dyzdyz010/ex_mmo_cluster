Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldServer.EconomyE4ContractsTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E4b）：
  真实 PostgreSQL + 真实 `VoxelRegion.World` + `WorldServer.Contracts` + `WorldServer.Market` +
  `WorldServer.Market.Maintainer`：
  1. 多物料打包出售（2 种材料换 1000 维尔）：发起扣料+挂单费 → 承接付币 → 双方经统一待领交付箱领取材料；
  2. 定向私密求购合约（托管货币求购多物料）：拦截非指定人、拦截自承接、指定人承接后扣料领钱、发起人领货；
  3. 撤销合约退回剩余 Escrow（不退挂单费）与打包材料至待领箱；
  4. `Maintainer` 过期自动清扫合约退回 Escrow 与材料；
  5. 并发承接抢单防吞料：后到者已扣 `World` 材料时自动写入 `contract_refund` 待领箱退料；
  6. 全流程 `audit_zero_sum/0` 严格零和、零孤儿托管。
  """
  use ExUnit.Case, async: false

  alias DataService.{Contracts, Economy, Market, Orgs, Repo, Reputation}
  alias DataService.Schema.Character
  alias VoxelRegion.{OverlayLog, World}
  alias WorldServer.Contracts, as: HubContracts
  alias WorldServer.Market, as: HubMarket
  alias WorldServer.Market.Maintainer

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      TRUNCATE TABLE reputation_entries, character_reputations, economy_contracts,
                     market_deliveries, market_orders, economy_entries,
                     economy_transactions, economy_settlements, economy_accounts,
                     org_standings, orgs, characters
      RESTART IDENTITY CASCADE
      """,
      []
    )

    root =
      Path.join(
        System.tmp_dir!(),
        "world_server_e4_contracts_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, world} =
      World.start_link(
        source: VoxelRegion.TestSupport.Source,
        root: root,
        observer: self(),
        name: nil,
        log: OverlayLog.File,
        production_materials: [11, 15, 16, 24]
      )

    on_exit(fn -> if Process.alive?(world), do: GenServer.stop(world) end)
    %{world: world}
  end

  defp insert_char!(id, name) do
    %Character{}
    |> Character.changeset(%{
      id: id,
      account: id,
      name: name,
      base_attrs: %{},
      battle_attrs: %{}
    })
    |> Repo.insert!()
  end

  defp balance_of(world, cid, mat) do
    World.material_balances(world, cid)
    |> Enum.find_value(0, fn row -> if row.material == mat, do: row.balance end)
  end

  defp grant_material!(world, cid, mat, units, tag) do
    {:ok, _seq} =
      World.settle_trade(
        world,
        "test_grant:#{tag}:#{cid}:#{mat}",
        [%{from: :system, to: cid, asset: {:material, mat, units}}],
        %{kind: "test_grant"}
      )
  end

  test "公开多物料打包出售 + 定向私密求购 + 撤单 + 过期自动清扫 + 统一待领箱入包", %{world: world} do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    insert_char!(101, "alice")
    insert_char!(202, "bob")
    insert_char!(303, "charlie")

    in_range = [scene_id: 1, position: {16.0, 517.0, 32.0}, world_ref: world]

    assert {:ok, _} = Economy.grant("c-seed-101", {:character, 101}, 5_000)
    assert {:ok, _} = Economy.grant("c-seed-202", {:character, 202}, 5_000)
    grant_material!(world, 101, 16, 8_192, "a_mat16")
    grant_material!(world, 101, 24, 4_096, "a_mat24")

    # 1. Alice 创建公开打包出售合约：出 2 份材料 16 + 1 份材料 24，要价 1000 维尔
    #    挂单费 1.5% = 15（3 入青岚金库，12 入 :sink）
    assert {:ok, %{contract_id: cid1, balance: 4_985, world_seq: seq1}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 1,
                 action: :create,
                 assignee_cid: 0,
                 offer_currency: 0,
                 ask_currency: 1_000,
                 offer_assets: [
                   %{kind: 1, id: 16, amount: 8_192},
                   %{kind: 1, id: 24, amount: 4_096}
                 ],
                 ask_assets: [],
                 ttl_hours: 24
               },
               in_range
             )

    assert seq1 > 0
    assert balance_of(world, 101, 16) == 0
    assert balance_of(world, 101, 24) == 0
    assert Economy.balance({:org, qinglan.id}) == 3
    assert Economy.balance({:system, :sink}) == 12

    # 自承接显式拒绝
    assert {:error, :cannot_accept_own_contract} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :accept,
                 contract_id: cid1
               },
               in_range
             )

    # Bob（非青岚成员）查询可见合约：看到 issuer_name="alice"，但市集金库余额对外部访客脱敏为 0（防经济侦察）
    {:ok, cview} = HubContracts.query("qinglan_market", 202, in_range)
    assert cview.hub_org_balance == 0
    assert [%{contract_id: ^cid1, issuer_name: "alice", ask_currency: 1_000}] = cview.contracts

    # Bob 承接：付 1000 维尔（税 2.5%=25：5 入青岚金库、20 入 :sink；Alice 实收 975）
    assert {:ok, %{contract_id: ^cid1, balance: 4_000}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 3,
                 action: :accept,
                 contract_id: cid1
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == 4_985 + 975
    assert Reputation.score(101, qinglan.id) > 0
    assert Reputation.score(202, qinglan.id) > 0

    # Bob 从既有统一市集待领交付箱中一键领取合约交付的 2 种材料
    {:ok, mview_bob} = HubMarket.query("qinglan_market", 202, in_range)
    assert length(mview_bob.deliveries) == 2
    assert Enum.all?(mview_bob.deliveries, &(&1.source_kind == "contract_offer"))

    for d <- mview_bob.deliveries do
      assert {:ok, _} =
               HubMarket.execute(
                 %{
                   hub_id: "qinglan_market",
                   cid: 202,
                   request_id: 10 + d.delivery_id,
                   action: :claim_delivery,
                   order_id: d.delivery_id
                 },
                 in_range
               )
    end

    assert balance_of(world, 202, 16) == 8_192
    assert balance_of(world, 202, 24) == 4_096

    # 2. Alice 发起定向给 Bob 的私密求购合约：出 1000 维尔求购材料 16(4096) + 24(4096)
    assert {:ok, %{contract_id: cid2}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 4,
                 action: :create,
                 assignee_cid: 202,
                 offer_currency: 1_000,
                 ask_currency: 0,
                 offer_assets: [],
                 ask_assets: [
                   %{kind: 1, id: 16, amount: 4_096},
                   %{kind: 1, id: 24, amount: 4_096}
                 ],
                 ttl_hours: 12
               },
               in_range
             )

    # Charlie 既看不到定向给 Bob 的合约，也无法强行承接
    {:ok, cview_c} = HubContracts.query("qinglan_market", 303, in_range)
    assert cview_c.contracts == []

    assert {:error, :not_contract_assignee} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 5,
                 action: :accept,
                 contract_id: cid2
               },
               in_range
             )

    # 活跃合约 Escrow 必须通过零和与孤儿托管审计
    assert %{ok: true, orphan_escrows: 0} = Economy.audit_zero_sum()

    # Bob 承接私密求购：World 扣 Bob 的材料，Escrow 放款给 Bob，材料进入 Alice 待领箱
    bob_bal_before = Economy.balance({:character, 202})

    assert {:ok, %{contract_id: ^cid2, world_seq: seq2}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 6,
                 action: :accept,
                 contract_id: cid2
               },
               in_range
             )

    assert seq2 > seq1
    assert balance_of(world, 202, 16) == 4_096
    assert balance_of(world, 202, 24) == 0
    assert Economy.balance({:character, 202}) > bob_bal_before

    {:ok, mview_alice} = HubMarket.query("qinglan_market", 101, in_range)
    assert length(mview_alice.deliveries) == 2
    assert Enum.all?(mview_alice.deliveries, &(&1.source_kind == "contract_ask"))

    # 3. 撤单退 Escrow（不退挂单费）
    alice_before_cancel_create = Economy.balance({:character, 101})

    assert {:ok, %{contract_id: cid3}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 7,
                 action: :create,
                 assignee_cid: 0,
                 offer_currency: 1_000,
                 ask_currency: 0,
                 offer_assets: [],
                 ask_assets: [%{kind: 1, id: 16, amount: 4_096}],
                 ttl_hours: 12
               },
               in_range
             )

    # 非发起人不得撤销
    assert {:error, :not_contract_issuer} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 8,
                 action: :cancel,
                 contract_id: cid3
               },
               in_range
             )

    assert {:ok, %{contract_id: ^cid3}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 9,
                 action: :cancel,
                 contract_id: cid3
               },
               in_range
             )

    # 退回 1000 Escrow，仅净支出挂单费 15
    assert Economy.balance({:character, 101}) == alice_before_cancel_create - 15

    # 4. 过期自动清扫（Maintainer）退回 Escrow 与托管材料
    {:ok, expired_res} =
      Contracts.create_contract(%{
        hub_id: "qinglan_market",
        issuer_cid: 101,
        assignee_cid: 0,
        offer_currency: 200,
        ask_currency: 0,
        offer_assets: [%{kind: 1, id: 16, amount: 4_096}],
        ask_assets: [],
        ttl_hours: 1,
        broker_fee_bps: 0,
        settlement_id: "expire-test-1",
        now: DateTime.add(DateTime.utc_now(), -7200, :second)
      })

    {:ok, maintainer} = Maintainer.start_link(auto: false)
    on_exit(fn -> if Process.alive?(maintainer), do: GenServer.stop(maintainer) end)

    assert {:ok, %{expired_contracts: 1}} = Maintainer.sweep_once(maintainer)
    assert Contracts.get_contract(expired_res.contract_id).status == "expired"
    assert Economy.balance({:escrow, "contract:#{expired_res.contract_id}"}) == 0

    # 5. 并发抢单退料保护：模拟合约已被他人承接后，后到者带着已扣的 held_ask_assets 进 PG 事务，必须退料入待领箱
    assert {:error, :contract_not_open} =
             Contracts.accept_contract(%{
               hub_id: "qinglan_market",
               acceptor_cid: 303,
               contract_id: cid1,
               sales_tax_bps: 250,
               settlement_id: "race-accept-303",
               held_ask_assets: [%{kind: 1, id: 16, amount: 4_096}]
             })

    mview_c = Market.query_hub("qinglan_market", 303)
    assert [%{asset_id: 16, amount: 4_096, source_kind: "contract_refund"}] = mview_c.deliveries

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end
end
