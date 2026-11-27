Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldServer.EconomySettlementTest do
  @moduledoc """
  只测试（真实模块集成，隔离 PostgreSQL + 真实 `VoxelRegion.World` + 冷重启）：
  验证 `WorldServer.Economy` 与 `WorldServer.Economy.Reconciler` 的跨 World 原子结算闭环：
  1. 正常「钱 ↔ 材料」双边结算守恒、税入 `:sink`、冷重启后双侧一致且重放幂等；
  2. 卖方材料不足时 World 零改动拒绝，PG 自动 `:aborted` 并全额退还买方托管资金；
  3. 故障注入 1（World 已提交但跳过 Step 3）：Reconciler 恢复补发卖方净额与税额，状态转 `:committed`，不重复扣料；
  4. 故障注入 2（World 未执行即超时）：Reconciler 落 `:cancelled` 墓碑并退款，迟到 `settle_trade` 被拒，防刷料。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Repo}
  alias VoxelRegion.{OverlayLog, World}
  alias WorldServer.Economy, as: Settlement
  alias WorldServer.Economy.Reconciler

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
        "world_server_economy_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root}
  end

  defp world_opts(root) do
    [
      source: VoxelRegion.TestSupport.Source,
      root: root,
      observer: self(),
      name: nil,
      log: OverlayLog.File,
      production_materials: [11, 19]
    ]
  end

  defp material_balance(world, cid, mat) do
    world
    |> World.material_balances(cid)
    |> Enum.find(&(&1.material == mat))
    |> Map.fetch!(:balance)
  end

  test "正常钱↔料双边结算守恒含税，且冷重启后双方余额与幂等重放一致", %{root: root} do
    w1 = start_supervised!({World, world_opts(root)})
    assert {:ok, _} = Economy.grant("seed-buyer", {:character, 1001}, 5_000)
    assert {:ok, _} = World.material_supply(w1, 1002, "seed-seller-mat", %{11 => 100})

    request = %{
      settlement_id: "trade-happy-1",
      kind: "p2p_trade",
      scene_id: 1,
      payer_cid: 1001,
      payee_cid: 1002,
      gross_currency: 1_000,
      tax_bps: 250,
      transfers: [%{from: 1002, to: 1001, asset: {:material, 11, 40}}],
      world_ref: w1
    }

    assert {:ok, receipt} = Settlement.settle(request)
    assert receipt.status == "committed"
    assert is_integer(receipt.world_seq) and receipt.world_seq > 0

    assert Economy.balance({:character, 1001}) == 4_000
    assert Economy.balance({:character, 1002}) == 975
    assert Economy.balance({:system, :sink}) == 25
    assert Economy.balance({:escrow, "trade-happy-1"}) == 0
    assert material_balance(w1, 1002, 11) == 60
    assert material_balance(w1, 1001, 11) == 40
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()

    # 冷重启 World 后余额不变，且同 settlement_id 重放幂等
    stop_supervised!(World)
    w2 = start_supervised!({World, world_opts(root)})
    assert material_balance(w2, 1002, 11) == 60
    assert material_balance(w2, 1001, 11) == 40

    assert {:ok, replayed} = Settlement.settle(%{request | world_ref: w2})
    assert replayed.status == "committed"
    assert replayed.world_seq == receipt.world_seq
    assert Economy.balance({:character, 1001}) == 4_000
    assert Economy.balance({:character, 1002}) == 975
    assert material_balance(w2, 1002, 11) == 60
    assert material_balance(w2, 1001, 11) == 40
  end

  test "卖方材料不足时 World 零改动拒绝，PG 自动 aborted 并全额退回买方托管资金", %{root: root} do
    w = start_supervised!({World, world_opts(root)})
    assert {:ok, _} = Economy.grant("seed-buyer-2", {:character, 1001}, 3_000)
    assert {:ok, _} = World.material_supply(w, 1002, "seed-seller-2", %{11 => 20})
    seq_before = World.seq(w)

    assert {:error, :insufficient_material} =
             Settlement.settle(%{
               settlement_id: "trade-short-1",
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 1001,
               payee_cid: 1002,
               gross_currency: 1_000,
               tax_bps: 100,
               transfers: [%{from: 1002, to: 1001, asset: {:material, 11, 50}}],
               world_ref: w
             })

    assert %{status: "aborted", reason: "insufficient_material"} =
             Economy.get_settlement("trade-short-1")

    assert Economy.balance({:character, 1001}) == 3_000
    assert Economy.balance({:character, 1002}) == 0
    assert Economy.balance({:escrow, "trade-short-1"}) == 0
    assert World.seq(w) == seq_before
    assert material_balance(w, 1002, 11) == 20
    assert material_balance(w, 1001, 11) == 0
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end

  test "故障注入 1：World 已提交但编排器崩溃跳过 Step 3，Reconciler 补放款转 committed 且不重复扣料", %{root: root} do
    w = start_supervised!({World, world_opts(root)})
    assert {:ok, _} = Economy.grant("seed-fi1", {:character, 1001}, 2_000)
    assert {:ok, _} = World.material_supply(w, 1002, "seed-fi1-mat", %{11 => 80})

    expired = DateTime.add(DateTime.utc_now(), -5, :second)
    transfers = [%{from: 1002, to: 1001, asset: {:material, 11, 30}}]

    # Step 1：PG 托管资金
    assert {:ok, %{status: "reserved"}} =
             Economy.reserve_settlement("fi-committed-1", %{
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 1001,
               payee_cid: 1002,
               gross_currency: 1_000,
               tax_currency: 25,
               payload: %{"transfers" => []},
               expires_at: expired
             })

    # Step 2：真实 World 提交材料成功，随后模拟编排器崩溃跳过 Step 3
    assert {:ok, world_seq} = World.settle_trade(w, "fi-committed-1", transfers)
    assert Economy.balance({:escrow, "fi-committed-1"}) == 1_000
    assert Economy.balance({:character, 1002}) == 0

    # 恢复器介入：核对 World 发现已提交 → 补跑 Step 3a 放款给卖方与记税
    assert %{committed: 1, aborted: 0, deferred: 0} =
             Reconciler.reconcile_once(world_resolver: fn 1 -> {:ok, w} end)

    assert %{status: "committed", world_seq: ^world_seq} =
             Economy.get_settlement("fi-committed-1")

    assert Economy.balance({:character, 1001}) == 1_000
    assert Economy.balance({:character, 1002}) == 975
    assert Economy.balance({:system, :sink}) == 25
    assert Economy.balance({:escrow, "fi-committed-1"}) == 0
    assert material_balance(w, 1002, 11) == 50
    assert material_balance(w, 1001, 11) == 30
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end

  test "故障注入 2：World 未执行即超时，Reconciler 落 cancelled 墓碑并退款，迟到 settle_trade 被拒防刷料", %{root: root} do
    w = start_supervised!({World, world_opts(root)})
    assert {:ok, _} = Economy.grant("seed-fi2", {:character, 1001}, 2_000)
    assert {:ok, _} = World.material_supply(w, 1002, "seed-fi2-mat", %{11 => 80})

    expired = DateTime.add(DateTime.utc_now(), -5, :second)
    transfers = [%{from: 1002, to: 1001, asset: {:material, 11, 30}}]

    # Step 1：PG 托管资金，但模拟 Step 2 RPC 丢失/超时未到达 World
    assert {:ok, %{status: "reserved"}} =
             Economy.reserve_settlement("fi-timeout-1", %{
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 1001,
               payee_cid: 1002,
               gross_currency: 1_000,
               tax_currency: 25,
               payload: %{"transfers" => []},
               expires_at: expired
             })

    # 恢复器介入：先在 World 写 :cancelled 墓碑，再把 PG Escrow 全额退回买方
    assert %{committed: 0, aborted: 1, deferred: 0} =
             Reconciler.reconcile_once(world_resolver: fn 1 -> {:ok, w} end)

    assert %{status: "aborted"} = Economy.get_settlement("fi-timeout-1")
    assert Economy.balance({:character, 1001}) == 2_000
    assert Economy.balance({:character, 1002}) == 0
    assert Economy.balance({:escrow, "fi-timeout-1"}) == 0
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()

    # 迟到的原 settle_trade 请求到达 World 时被墓碑拦截，绝不扣料也不刷料
    assert {:error, :settlement_cancelled} = World.settle_trade(w, "fi-timeout-1", transfers)
    assert material_balance(w, 1002, 11) == 80
    assert material_balance(w, 1001, 11) == 0
  end
end
