Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldServer.EconomyE4ReputationTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E4a）：
  真实 PostgreSQL + 真实 `VoxelRegion.World` + `DataService.{Reputation,Orgs,Economy,Market}` +
  `WorldServer.Market`：
  1. 个人声望幂等记账、并发累加零丢失；
  2. 个人声望 ≤ -2000 显式拒绝枢纽市集查询与操作（`:hub_hostile_access_denied`）；
  3. 友好/崇敬声望 + 同属枢纽国家享受阶梯费率折扣（最低 50%）；
  4. 枢纽征收的 Broker Fee / Sales Tax 按 `org_fee_share_bps` 实分流至 `{:org, hub_org_id}` 金库与 `:sink`；
  5. 公会成员卖出成交净收入按公会 `tax_bps` 抽成至 `{:org, guild_id}` 金库，可幂等提取且全服零和审计通过。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Orgs, Repo, Reputation}
  alias DataService.Schema.Character
  alias VoxelRegion.{OverlayLog, World}
  alias WorldServer.Contracts, as: HubContracts
  alias WorldServer.Market, as: HubMarket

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
        "world_server_e4_rep_#{System.pid()}_#{System.unique_integer([:positive])}"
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

  defp grant_material!(world, cid, mat, units, tag) do
    {:ok, _seq} =
      World.settle_trade(
        world,
        "test_grant:#{tag}:#{cid}:#{mat}",
        [%{from: :system, to: cid, asset: {:material, mat, units}}],
        %{kind: "test_grant"}
      )
  end

  test "声望幂等与并发累加；敌对拒入；崇敬+同国享 50% 折扣；枢纽金库与公会金库严格零和分润", %{
    world: world
  } do
    # 1. 建立青岚国（id=1，匹配 qinglan_market 默认 org_id: 1）与铁砧公会（税率 10% = 1000 bps）
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    assert qinglan.id == 1
    {:ok, anvil} = Orgs.ensure_guild("铁砧公会", qinglan.id)
    {:ok, _} = Orgs.set_tax_bps(anvil.id, 1000)

    insert_char!(101, "lin_guild")
    insert_char!(202, "outlaw")
    insert_char!(303, "buyer")
    {:ok, _} = Orgs.join(101, anvil.id)

    # 2. 声望幂等重放与并发累加
    assert {:ok, %{score: 100, replayed: false}} =
             Reputation.adjust("rep-idemp-1", 101, qinglan.id, 100, "quest")

    assert {:ok, %{score: 100, replayed: true}} =
             Reputation.adjust("rep-idemp-1", 101, qinglan.id, 100, "quest")

    tasks =
      for i <- 1..10 do
        Task.async(fn ->
          Reputation.adjust("rep-conc-#{i}", 101, qinglan.id, 600, "contribution")
        end)
      end

    Enum.each(tasks, &Task.await(&1, 15_000))
    # 100 + 10 * 600 = 6100 (honored)
    assert Reputation.score(101, qinglan.id) == 6_100

    # 3. 角色 202 声望跌至 -2000（敌对）→ 合约查询拒绝，市集查询严格零行情/零挂单/零费率，下单被拒
    in_range = [scene_id: 1, position: {16.5, 517.0, 32.0}, world_ref: world]

    assert {:ok, %{score: -2_000, tier: :hostile}} =
             Reputation.adjust("rep-crime-202", 202, qinglan.id, -2_000, "crime")

    assert {:error, :hub_hostile_access_denied} =
             HubContracts.query("qinglan_market", 202, in_range)

    assert {:ok, hostile_empty} = HubMarket.query("qinglan_market", 202, in_range)
    assert hostile_empty.hostile_locked == true
    assert hostile_empty.standing_tier == :hostile
    assert hostile_empty.buy_orders == []
    assert hostile_empty.sell_orders == []
    assert hostile_empty.my_orders == []
    assert hostile_empty.deliveries == []
    assert hostile_empty.broker_fee_bps == 0
    assert hostile_empty.sales_tax_bps == 0

    assert {:error, :hub_hostile_access_denied} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 1,
                 action: :place_buy,
                 asset_id: 16,
                 unit_price: 10,
                 quantity: 1
               },
               in_range
             )

    # 4. 角色 101（崇敬 + 同属青岚国）查询市集：基准 150/250 → 50% 封顶折扣为 75/125
    {:ok, view_101} = HubMarket.query("qinglan_market", 101, in_range)
    assert view_101.broker_fee_bps == 75
    assert view_101.sales_tax_bps == 125
    assert view_101.guild_tax_bps == 1000
    assert view_101.reputation_score == 6_100
    assert view_101.standing_tier == :honored

    # 5. 角色 101 挂限价卖单（10 份铜精矿 @ 1000 = 10_000 维尔）：
    #    Broker Fee = 10_000 * 75 / 10_000 = 75 → 枢纽分润 20% = 15 入 {:org, 1}，60 入 :sink
    assert {:ok, _} = Economy.grant("seed-101", {:character, 101}, 1_000)
    grant_material!(world, 101, 16, 10 * 4096, "rep_sell")

    assert {:ok, %{order_id: _oid, balance: 925}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :place_sell,
                 asset_id: 16,
                 unit_price: 1_000,
                 quantity: 10
               },
               in_range
             )

    assert Economy.balance({:org, qinglan.id}) == 15
    assert Economy.balance({:system, :sink}) == 60

    # 6. 角色 303（中立，sales_tax_bps=250）即时买入 10 份（毛额 10_000）：
    #    Sales Tax = 250 → 枢纽分润 20% = 50 入 {:org, 1}，200 入 :sink
    #    卖家 101 税后净额 = 9_750 → 铁砧公会 10% 税 = 975 入 {:org, anvil.id}，101 实收 8_775
    assert {:ok, _} = Economy.grant("seed-303", {:character, 303}, 20_000)

    assert {:ok, %{filled_qty: 10, balance: 10_000}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 3,
                 action: :instant_buy,
                 asset_id: 16,
                 quantity: 10
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == 925 + 8_775
    assert Economy.balance({:org, anvil.id}) == 975
    assert Economy.balance({:org, qinglan.id}) == 15 + 50
    assert Economy.balance({:system, :sink}) == 60 + 200
    # 角色 303 成交后自动获得青岚正声望（单笔上限 25）
    assert Reputation.score(303, qinglan.id) == 25

    # 6.5 防经济侦察：市集金库余额仅对青岚所属成员（101）可见，对外部访客（303）脱敏为 0
    {:ok, cview_101} = HubContracts.query("qinglan_market", 101, in_range)
    assert cview_101.hub_org_balance == 65
    assert cview_101.guild_org_balance == 975

    {:ok, cview_303} = HubContracts.query("qinglan_market", 303, in_range)
    assert cview_303.hub_org_balance == 0
    assert cview_303.guild_org_balance == 0

    # 7. 公会金库提取至成员，账本仍严格零和
    assert {:ok, _} = Orgs.withdraw_org_funds("withdraw-1", anvil.id, 101, 500)
    assert Economy.balance({:org, anvil.id}) == 475
    assert Economy.balance({:character, 101}) == 925 + 8_775 + 500

    # 8. 角色 303 变敌对后的资产清退边界：303 此前即时买入产生了一笔待领交付箱；
    #    声望跌入敌对后，盘口/合约仍零下发，但允许领走自己既有的待领箱货品
    assert {:ok, %{score: -2_000, tier: :hostile}} =
             Reputation.adjust("rep-crime-303", 303, qinglan.id, -2_025, "crime")

    assert {:error, :hub_hostile_access_denied} =
             HubContracts.query("qinglan_market", 303, in_range)

    assert {:ok, hostile_303} = HubMarket.query("qinglan_market", 303, in_range)
    assert hostile_303.hostile_locked == true
    assert hostile_303.buy_orders == []
    assert hostile_303.sell_orders == []
    assert hostile_303.my_orders == []
    assert hostile_303.broker_fee_bps == 0
    assert hostile_303.sales_tax_bps == 0
    assert [%{delivery_id: d303_id, asset_id: 16, amount: 40_960}] = hostile_303.deliveries

    assert {:ok, %{order_id: ^d303_id, filled_qty: 40_960, world_seq: claim_seq}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 99,
                 action: :claim_delivery,
                 order_id: d303_id
               },
               in_range
             )

    assert claim_seq > 0

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end
end
