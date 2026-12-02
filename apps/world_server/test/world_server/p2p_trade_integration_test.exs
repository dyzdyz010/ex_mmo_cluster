Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldServer.P2pTradeIntegrationTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E2）：真实 PostgreSQL（`DataService.Economy`）+
  真实 `VoxelRegion.World` + `SceneServer.Trade` + `WorldServer.Economy` 端到端闭环：
  1. 完整面对面双边「钱 ↔ 材料」交易（含改价解锁后重锁确认）：货币与材料精确守恒、账本零和；
  2. 买方余额不足或卖方材料不足：原子回滚，零改动、无资金泄漏、交易回归终态；
  3. 单向纯材料给予（`gross_currency == 0`）：无需货币变动即原子划转材料并持久化收据。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Repo}
  alias MmoContracts.Session
  alias SceneServer.Trade
  alias VoxelRegion.{OverlayLog, World}
  alias WorldServer.Economy, as: Settlement

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      "TRUNCATE TABLE economy_entries, economy_transactions, economy_settlements, economy_accounts RESTART IDENTITY CASCADE",
      []
    )

    root =
      Path.join(
        System.tmp_dir!(),
        "world_server_p2p_trade_#{System.pid()}_#{System.unique_integer([:positive])}"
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
        production_materials: [11, 19]
      )

    on_exit(fn -> if Process.alive?(world), do: GenServer.stop(world) end)
    %{world: world}
  end

  defp id(epoch), do: %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}

  defp actor(cid, pos),
    do: %{id: cid, epoch: cid, kind: 0, name: "玩家#{cid}", position: pos, available: true}

  defp mat(m, u), do: %Session.TradeAsset{kind: 1, id: m, amount: u}

  defp req(who, action, attrs) do
    Map.merge(
      %{
        identity: who,
        request_id: 1,
        trade_id: 0,
        action: action,
        target_id: 0,
        revision: 0,
        currency: 0,
        assets: []
      },
      attrs
    )
  end

  defp material_balance(world, cid, mat_id) do
    world
    |> World.material_balances(cid)
    |> Enum.find(&(&1.material == mat_id))
    |> Map.fetch!(:balance)
  end

  defp run_full_negotiation(state, a, b, roster, a_offer, b_offer) do
    {state, {:ok, %{trade_id: tid}}, _} =
      Trade.handle(state, a, req(a, 1, %{target_id: roster[b].id}), roster, 1000)

    {state, {:ok, %{revision: rev}}, _} =
      Trade.handle(state, b, req(b, 2, %{trade_id: tid}), roster, 1100)

    {state, {:ok, %{revision: rev}}, _} =
      if a_offer != %{} do
        Trade.handle(state, a, req(a, 3, Map.put(a_offer, :trade_id, tid)), roster, 1200)
      else
        {state, {:ok, %{revision: rev}}, []}
      end

    {state, {:ok, %{revision: rev}}, _} =
      if b_offer != %{} do
        Trade.handle(state, b, req(b, 3, Map.put(b_offer, :trade_id, tid)), roster, 1300)
      else
        {state, {:ok, %{revision: rev}}, []}
      end

    {state, {:ok, _}, _} =
      Trade.handle(state, a, req(a, 4, %{trade_id: tid, revision: rev}), roster, 1400)

    {state, {:ok, _}, _} =
      Trade.handle(state, b, req(b, 4, %{trade_id: tid, revision: rev}), roster, 1500)

    {state, {:ok, _}, _} =
      Trade.handle(state, a, req(a, 5, %{trade_id: tid, revision: rev}), roster, 1600)

    Trade.handle(state, b, req(b, 5, %{trade_id: tid, revision: rev}), roster, 1700)
  end

  test "真实 PG + 真实 World 面对面双边交换与零和守恒", %{world: world} do
    # 合法投放初始材料与货币
    {:ok, _} = World.material_supply(world, 10, "seed:p2p:mat:10", %{11 => 5000})
    {:ok, _} = Economy.grant("seed:p2p:cur:20", {:character, 20}, 3000)

    a = id(1)
    b = id(2)
    roster = %{a => actor(10, {0.0, 0.0, 0.0}), b => actor(20, {2.0, 0.0, 0.0})}
    state = Trade.new(scene_id: 1, tax_bps: 250)

    {state, {:settle, plan}, _} =
      run_full_negotiation(
        state,
        a,
        b,
        roster,
        %{assets: [mat(11, 4096)]},
        %{currency: 2000}
      )

    {:ok, receipt} = Settlement.settle(Map.put(plan, :world_ref, world))

    {state, final_updates} =
      Trade.finish_settlement(state, plan.trade_id, plan.revision, {:ok, receipt})

    assert Enum.all?(final_updates, fn {_id, u} -> u.state == 4 and u.reason == "ok" end)
    assert Trade.observe(state).settled == 1
    assert Trade.observe(state).active_trades == 0

    # 2000 * 2.5% = 50 维尔税入 :sink，卖方实收 1950
    assert Economy.balance({:character, 20}) == 1000
    assert Economy.balance({:character, 10}) == 1950
    assert Economy.balance({:system, :sink}) == 50
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()

    assert material_balance(world, 10, 11) == 904
    assert material_balance(world, 20, 11) == 4096
  end

  test "材料不足或余额不足时原子回滚，无资金或材料泄漏", %{world: world} do
    {:ok, _} = World.material_supply(world, 10, "seed:p2p:fail:mat", %{11 => 100})
    {:ok, _} = Economy.grant("seed:p2p:fail:cur", {:character, 20}, 1000)

    a = id(1)
    b = id(2)
    roster = %{a => actor(10, {0.0, 0.0, 0.0}), b => actor(20, {1.5, 0.0, 0.0})}
    state = Trade.new(scene_id: 1)

    # 1) 卖方材料不足（要出 4096，实际只有 100）
    {state, {:settle, plan1}, _} =
      run_full_negotiation(state, a, b, roster, %{assets: [mat(11, 4096)]}, %{currency: 500})

    assert {:error, :insufficient_material} = Settlement.settle(Map.put(plan1, :world_ref, world))

    {state, updates1} =
      Trade.finish_settlement(
        state,
        plan1.trade_id,
        plan1.revision,
        {:error, :insufficient_material}
      )

    assert Enum.all?(updates1, fn {_id, u} ->
             u.state == 5 and u.reason == "insufficient_material"
           end)

    assert Economy.balance({:character, 20}) == 1000
    assert material_balance(world, 10, 11) == 100
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()

    # 2) 买方余额不足（要出 5000，实际只有 1000）
    {state, {:settle, plan2}, _} =
      run_full_negotiation(state, a, b, roster, %{assets: [mat(11, 50)]}, %{currency: 5000})

    assert {:error, :insufficient_funds} = Settlement.settle(Map.put(plan2, :world_ref, world))

    {state, updates2} =
      Trade.finish_settlement(
        state,
        plan2.trade_id,
        plan2.revision,
        {:error, :insufficient_funds}
      )

    assert Enum.all?(updates2, fn {_id, u} ->
             u.state == 5 and u.reason == "insufficient_funds"
           end)

    assert Economy.balance({:character, 20}) == 1000
    assert material_balance(world, 10, 11) == 100
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
    assert Trade.observe(state).cancelled == 2
  end

  test "单向纯材料给予（gross_currency == 0）端到端原子完成", %{world: world} do
    {:ok, _} = World.material_supply(world, 10, "seed:p2p:gift", %{19 => 1000})

    a = id(1)
    b = id(2)
    roster = %{a => actor(10, {0.0, 0.0, 0.0}), b => actor(20, {1.0, 0.0, 0.0})}
    state = Trade.new(scene_id: 1)

    {state, {:settle, plan}, _} =
      run_full_negotiation(state, a, b, roster, %{assets: [mat(19, 600)]}, %{})

    assert plan.gross_currency == 0
    {:ok, receipt} = Settlement.settle(Map.put(plan, :world_ref, world))
    {state, _} = Trade.finish_settlement(state, plan.trade_id, plan.revision, {:ok, receipt})

    assert material_balance(world, 10, 19) == 400
    assert material_balance(world, 20, 19) == 600
    assert Trade.observe(state).settled == 1
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end
end
