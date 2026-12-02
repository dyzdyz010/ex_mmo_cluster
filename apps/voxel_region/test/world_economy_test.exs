defmodule VoxelRegion.WorldEconomyTest do
  @moduledoc """
  只测试（真实模块集成，真实 `VoxelRegion.World` + 文件日志 + 冷重启）：
  验证 `World.settle_trade/4` 与 `World.cancel_trade_receipt/2`：
  - 多材料原子划转、同 `settlement_id` 重放幂等；
  - 聚合扣减不足与非法资产整笔拒绝且 World 零改动；
  - `cancel_trade_receipt` 写入 `:cancelled` 墓碑防迟到重放刷料，且不覆盖已提交收据；
  - 经过日志重放与 `World.compact/1` 页表切点冷重启后，材料余额与 `trade_receipts` 均完整恢复。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{OverlayLog, TestSupport, World}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_economy_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp world_opts(root) do
    [
      source: TestSupport.Source,
      root: root,
      observer: self(),
      name: nil,
      log: OverlayLog.File,
      production_materials: [11, 19]
    ]
  end

  defp balance_map(world, cid) do
    world
    |> World.material_balances(cid)
    |> Map.new(&{&1.material, &1.balance})
  end

  test "settle_trade 原子划转、幂等重放、聚合超额拒绝与错误语义", %{root: root} do
    w = start_supervised!({World, world_opts(root)})
    assert {:ok, _} = World.material_supply(w, 1001, "seed-1001", %{11 => 100, 19 => 50})
    assert {:ok, _} = World.material_supply(w, 1002, "seed-1002", %{19 => 20})

    transfers = [
      %{from: 1001, to: 1002, asset: {:material, 11, 40}},
      %{from: 1002, to: 1001, asset: {:material, 19, 10}}
    ]

    assert {:ok, seq} = World.settle_trade(w, "settle-1", transfers, %{kind: "p2p_trade"})
    assert balance_map(w, 1001) == %{11 => 60, 19 => 60}
    assert balance_map(w, 1002) == %{11 => 40, 19 => 10}

    # 同一 settlement_id 重放直接返回原 seq，不重复扣料也不推进 seq
    assert {:ok, ^seq} = World.settle_trade(w, "settle-1", transfers, %{kind: "p2p_trade"})
    assert World.seq(w) == seq
    assert balance_map(w, 1001) == %{11 => 60, 19 => 60}
    assert balance_map(w, 1002) == %{11 => 40, 19 => 10}

    # 同一笔两条转出聚合超额（40 + 40 > 60）：整笔拒绝且 World 零改动
    assert {:error, :insufficient_material} =
             World.settle_trade(w, "settle-over", [
               %{from: 1001, to: 1002, asset: {:material, 11, 40}},
               %{from: 1001, to: 1002, asset: {:material, 11, 40}}
             ])

    assert World.seq(w) == seq
    assert balance_map(w, 1001) == %{11 => 60, 19 => 60}

    # 非生产材料 / 预留物品 / 非法转移显式拒绝
    assert {:error, :unknown_resource} =
             World.settle_trade(w, "settle-bad-mat", [
               %{from: 1001, to: 1002, asset: {:material, 99, 1}}
             ])

    assert {:error, :item_not_implemented} =
             World.settle_trade(w, "settle-item", [
               %{from: 1001, to: 1002, asset: {:item, 1, [], 1}}
             ])

    assert {:error, :invalid_transfer} =
             World.settle_trade(w, "settle-same", [
               %{from: 1001, to: 1001, asset: {:material, 11, 1}}
             ])

    assert World.seq(w) == seq
  end

  test "cancel_trade_receipt 墓碑防迟到重放，不覆盖已提交收据，且跨冷重启与页表切点持久保留", %{root: root} do
    w1 = start_supervised!({World, world_opts(root)})
    assert {:ok, _} = World.material_supply(w1, 1001, "seed-restart", %{11 => 50})

    transfer = [%{from: 1001, to: 1002, asset: {:material, 11, 20}}]
    assert {:ok, committed_seq} = World.settle_trade(w1, "sid-ok", transfer, %{kind: "p2p_trade"})

    # 已提交的收据不可被取消覆盖
    assert {:already_committed, ^committed_seq} = World.cancel_trade_receipt(w1, "sid-ok")

    # 未执行过的结算单取消后持久化 :cancelled 墓碑
    assert :cancelled = World.cancel_trade_receipt(w1, "sid-cancelled")
    seq_after_cancel = World.seq(w1)
    # 重复取消幂等且不再推进 seq
    assert :cancelled = World.cancel_trade_receipt(w1, "sid-cancelled")
    assert World.seq(w1) == seq_after_cancel

    # 迟到的 settle_trade 被墓碑拦截，绝不扣料
    assert {:error, :settlement_cancelled} = World.settle_trade(w1, "sid-cancelled", transfer)
    assert balance_map(w1, 1001) == %{11 => 30, 19 => 0}
    assert balance_map(w1, 1002) == %{11 => 20, 19 => 0}

    # 第一次冷重启（经日志后缀重放）
    stop_supervised!(World)
    w2 = start_supervised!({World, world_opts(root)})
    assert balance_map(w2, 1001) == %{11 => 30, 19 => 0}
    assert balance_map(w2, 1002) == %{11 => 20, 19 => 0}
    assert {:ok, ^committed_seq} = World.settle_trade(w2, "sid-ok", transfer)
    assert {:already_committed, ^committed_seq} = World.cancel_trade_receipt(w2, "sid-ok")
    assert {:error, :settlement_cancelled} = World.settle_trade(w2, "sid-cancelled", transfer)

    # 发布页表切点后第二次冷重启（验证 globals 中的 trade_receipts 持久恢复）
    assert :ok = World.compact(w2)
    stop_supervised!(World)

    w3 = start_supervised!({World, world_opts(root)})
    assert balance_map(w3, 1001) == %{11 => 30, 19 => 0}
    assert balance_map(w3, 1002) == %{11 => 20, 19 => 0}
    assert {:ok, ^committed_seq} = World.settle_trade(w3, "sid-ok", transfer)
    assert {:error, :settlement_cancelled} = World.settle_trade(w3, "sid-cancelled", transfer)
  end
end
