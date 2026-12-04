Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldServer.MarketOrderBookIntegrationTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E3）：真实 PostgreSQL（`DataService.Economy` + `DataService.Market`）+
  真实 `VoxelRegion.World` + `WorldServer.Market` + `WorldServer.Market.Maintainer` 端到端闭环：
  1. NPC 种子挂单幂等补量与即时吃单（`:faucet` 出资 + Sales Tax 入 `:sink`）；
  2. 价格优先 / 时间优先撮合：玩家挂更高收购价买单时，即时卖出优先成交给玩家而非 NPC；
  3. 玩家挂限价卖单（World 扣料 + Broker Fee 入 `:sink`）、离线部分成交收款、撤单退余货与买单撤单退 Escrow（不退 Broker Fee）；
  4. 待领交付箱 `claim_delivery` 崩溃重试幂等（绝不重复刷料）；
  5. 到期清扫自动退款/退货，以及枢纽距离 > 6.0 m / 错误 Scene 显式拒绝；
  6. 全流程结束后 `DataService.Economy.audit_zero_sum/0` 严格零和、零负余额。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Market, Repo}
  alias VoxelRegion.{OverlayLog, World}
  alias WorldServer.Market, as: HubMarket
  alias WorldServer.Market.Maintainer

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      "TRUNCATE TABLE reputation_entries, character_reputations, economy_contracts, market_deliveries, market_orders, economy_entries, economy_transactions, economy_settlements, economy_accounts, org_standings, orgs, characters RESTART IDENTITY CASCADE",
      []
    )

    root =
      Path.join(
        System.tmp_dir!(),
        "world_server_market_#{System.pid()}_#{System.unique_integer([:positive])}"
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

  test "完整闭环：NPC 种子单 + 玩家限价优先撮合 + 离线收款 + 待领箱幂等领取 + 零和审计", %{world: world} do
    # 1. 启动守护进程执行两轮补单，验证 NPC 种子挂单幂等无重复
    {:ok, maintainer} = Maintainer.start_link(auto: false)
    on_exit(fn -> if Process.alive?(maintainer), do: GenServer.stop(maintainer) end)
    assert {:ok, %{expired: 0}} = Maintainer.sweep_once(maintainer)
    assert {:ok, %{expired: 0}} = Maintainer.sweep_once(maintainer)

    in_range = [scene_id: 1, position: {17.5, 517.0, 30.0}, world_ref: world]

    {:ok, view0} =
      HubMarket.query("qinglan_market", 101, in_range ++ [asset_kind: 1, asset_id: 16])

    assert [%{unit_price: 25, owner_kind: "npc_seed", qty_remaining: 200}] = view0.buy_orders
    assert [%{unit_price: 45, owner_kind: "npc_seed", qty_remaining: 100}] = view0.sell_orders

    # 2. 玩家 A(101) 挖到 10 份铜精矿(16)，先吃 NPC 种子买单（单价 25）卖出 4 份 → 毛额 100，交易税 2.5% = 2，实收 98
    grant_material!(world, 101, 16, 10 * 4096, "a_ore")

    assert {:ok, %{filled_qty: 4, balance: 98, world_seq: seq1}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 1,
                 action: :instant_sell,
                 asset_id: 16,
                 quantity: 4
               },
               in_range
             )

    assert seq1 > 0
    assert balance_of(world, 101, 16) == 6 * 4096
    assert Economy.balance({:character, 101}) == 98
    assert Economy.balance({:system, :faucet}) == -100
    assert Economy.balance({:system, :sink}) == 2

    # 3. 给玩家 A 补发 1000 维尔，让玩家 A 挂高于 NPC 收购价的买单（单价 35，求购 5 份，总价 175，Broker Fee 1.5% = 2）
    assert {:ok, _} = Economy.grant("test_grant_a", {:character, 101}, 1_000)

    assert {:ok, %{order_id: buy_order_id, balance: 921}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :place_buy,
                 asset_id: 16,
                 unit_price: 35,
                 quantity: 5
               },
               in_range
             )

    # 1098 - (175 + 2) = 921，其中 175 进订单 Escrow、2 进 :sink
    assert Economy.balance({:escrow, "market_buy:#{buy_order_id}"}) == 175
    assert Economy.balance({:system, :sink}) == 4

    # 4. 玩家 B(202) 带着 6 份铜精矿即时卖出：应按价格优先先吃光玩家 A 的 5 份(@35)，再吃 NPC 种子 1 份(@25)！
    grant_material!(world, 202, 16, 6 * 4096, "b_ore")

    assert {:ok, %{filled_qty: 6, world_seq: seq2}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 3,
                 action: :instant_sell,
                 asset_id: 16,
                 quantity: 6
               },
               in_range
             )

    assert seq2 > seq1
    assert balance_of(world, 202, 16) == 0
    # 5 * 35 = 175 (tax 4, net 171) + 1 * 25 = 25 (tax 0, net 25) => B 实收 196
    assert Economy.balance({:character, 202}) == 196
    assert Economy.balance({:escrow, "market_buy:#{buy_order_id}"}) == 0

    # 5. 玩家 A 查询待领交付箱，并模拟“World 成功入包但 PG 崩溃未标记 claimed”后重试领取：幂等不刷料！
    {:ok, view_a} = HubMarket.query("qinglan_market", 101, in_range)

    assert [%{delivery_id: deliv_id, asset_id: 16, amount: 20_480, source_kind: "buy_fill"}] =
             view_a.deliveries

    # 模拟崩溃故障注入：先执行 begin_claim_delivery + World.settle_trade，但故意不调 finish_claim_delivery
    {:ok, claiming} = Market.begin_claim_delivery("qinglan_market", 101, deliv_id)

    {:ok, first_claim_seq} =
      World.settle_trade(
        world,
        claiming.claim_settlement_id,
        [%{from: :system, to: 101, asset: {:material, 16, claiming.amount}}],
        %{kind: "market_claim"}
      )

    assert balance_of(world, 101, 16) == 11 * 4096

    # 客户端重试 claim_delivery：复用同一 claim_settlement_id，World 直接返回原 seq 且不再增发材料，PG 终结为 claimed
    assert {:ok, %{order_id: ^deliv_id, filled_qty: 20_480, world_seq: ^first_claim_seq}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 4,
                 action: :claim_delivery,
                 order_id: deliv_id
               },
               in_range
             )

    assert balance_of(world, 101, 16) == 11 * 4096
    # 再次重复领取显式拒绝
    assert {:error, :already_claimed} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 5,
                 action: :claim_delivery,
                 order_id: deliv_id
               },
               in_range
             )

    # 6. 玩家 A 挂限价卖单（6 份铜精矿 @ 40，低于 NPC 卖单 45）：扣料 + Broker Fee(3) 进 :sink
    assert {:ok, %{order_id: sell_order_id}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 6,
                 action: :place_sell,
                 asset_id: 16,
                 unit_price: 40,
                 quantity: 6
               },
               in_range
             )

    assert balance_of(world, 101, 16) == 5 * 4096

    # 7. 玩家 C(303) 即时买入 2 份：优先吃玩家 A 的低价卖单(@40)，A 离线直接收到净额 (80 - 2 = 78)，货进 C 待领箱
    assert {:ok, _} = Economy.grant("test_grant_c", {:character, 303}, 500)
    a_before = Economy.balance({:character, 101})

    assert {:ok, %{filled_qty: 2, order_id: c_deliv_id, balance: 420}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 7,
                 action: :instant_buy,
                 asset_id: 16,
                 quantity: 2
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == a_before + 78

    assert {:ok, %{filled_qty: 8192}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 8,
                 action: :claim_delivery,
                 order_id: c_deliv_id
               },
               in_range
             )

    assert balance_of(world, 303, 16) == 2 * 4096

    # 8. 玩家 A 撤回剩余 4 份卖单 → 余货入待领箱 → 领回背包
    assert {:ok, %{order_id: ^sell_order_id}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 9,
                 action: :cancel_order,
                 order_id: sell_order_id
               },
               in_range
             )

    {:ok, view_a2} = HubMarket.query("qinglan_market", 101, in_range)

    assert [%{delivery_id: return_deliv_id, amount: 16_384, source_kind: "sell_cancel"}] =
             view_a2.deliveries

    assert {:ok, %{filled_qty: 16_384}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 10,
                 action: :claim_delivery,
                 order_id: return_deliv_id
               },
               in_range
             )

    assert balance_of(world, 101, 16) == 9 * 4096

    # 9. 全库零和审计：无论经历多少笔挂单、吃单、撤单、税费，账本绝对零和、零孤儿托管
    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end

  test "买单撤单退剩余 Escrow（不退 Broker Fee）、到期清扫与距离/Scene 越界拒绝", %{world: world} do
    assert {:ok, %{position: {16.0, 517.0, 32.0}, scene_id: 1, radius_m: 6.0}} =
             HubMarket.fetch_hub("qinglan_market")

    in_range = [scene_id: 1, position: {16.0, 517.0, 32.0}, world_ref: world]
    far_away = [scene_id: 1, position: {25.5, 517.0, 32.0}, world_ref: world]
    old_buried_pos = [scene_id: 1, position: {0.0, 512.0, 0.0}, world_ref: world]
    wrong_scene = [scene_id: 2, position: {16.0, 517.0, 32.0}, world_ref: world]

    assert {:error, :hub_out_of_range} = HubMarket.query("qinglan_market", 101, far_away)
    assert {:error, :hub_out_of_range} = HubMarket.query("qinglan_market", 101, old_buried_pos)
    assert {:error, :wrong_hub_scene} = HubMarket.query("qinglan_market", 101, wrong_scene)

    assert {:ok, _} = Economy.grant("test_cancel_buy", {:character, 101}, 1_000)

    # 挂买单 10 份 @ 50 = 500，Broker Fee 1.5% = 7；扣 507，剩 493
    assert {:ok, %{order_id: oid, balance: 493}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 1,
                 action: :place_buy,
                 asset_id: 11,
                 unit_price: 50,
                 quantity: 10
               },
               in_range
             )

    # 撤单只退 500 Escrow，不退 7 Broker Fee → 余额 993，:sink 保留 7
    assert {:ok, %{order_id: ^oid, balance: 993}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :cancel_order,
                 order_id: oid
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == 993

    # E4a 枢纽分润（20%）：Broker Fee = 7 按整数拆为 1 入青岚枢纽金库 {:org, 1}，6 入 :sink（合计 7 严格零和）
    assert Economy.balance({:org, 1}) == 1
    assert Economy.balance({:system, :sink}) == 6

    # 到期清扫测试：放置一个 1 秒后过期的买单，推进时间清扫后自动退回 Escrow
    now = DateTime.utc_now()

    assert {:ok, %{order_id: exp_oid}} =
             Market.place_buy_order(%{
               hub_id: "qinglan_market",
               cid: 101,
               asset_id: 11,
               unit_pack: 4096,
               unit_price: 20,
               quantity: 5,
               broker_fee_bps: 150,
               ttl_seconds: 1,
               now: now
             })

    assert Economy.balance({:escrow, "market_buy:#{exp_oid}"}) == 100
    assert Market.expire_due_orders(DateTime.add(now, 5, :second)) == 1
    assert Economy.balance({:escrow, "market_buy:#{exp_oid}"}) == 0
    assert Economy.balance({:character, 101}) == 992

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end
end
