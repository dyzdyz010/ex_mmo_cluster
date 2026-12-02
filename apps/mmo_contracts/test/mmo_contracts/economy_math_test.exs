defmodule MmoContracts.EconomyMathTest do
  @moduledoc """
  只测试（T0 算法层，无 DB / 无网络 / 无 World）：
  验证统一货币显示配置、整数基点税费舍入与守恒、复式记账零和校验、账户键与资产/划转合法性校验。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Economy

  test "默认货币显示名为维尔 / Vael，底层键为中性 currency" do
    assert %{zh: "维尔", en: "Vael", key: "currency"} = Economy.currency_display()
  end

  test "基点税费全程整数向下取整且 net + fee == gross" do
    assert {:ok, %{fee: 0, net: 0}} = Economy.fee_and_net(0, 250)
    assert {:ok, %{fee: 0, net: 1_000}} = Economy.fee_and_net(1_000, 0)
    assert {:ok, %{fee: 250, net: 9_750}} = Economy.fee_and_net(10_000, 250)

    # 999 * 250 / 10_000 = 24.975 -> 整数向下取整 24，卖方实收 975，守恒 24 + 975 == 999
    assert {:ok, %{fee: 24, net: 975}} = Economy.fee_and_net(999, 250)
    assert {:ok, %{fee: 500, net: 0}} = Economy.fee_and_net(500, 10_000)

    assert {:error, :invalid_amount} = Economy.fee_and_net(-1, 100)
    assert {:error, :invalid_amount} = Economy.fee_and_net(100.5, 100)
    assert {:error, :invalid_bps} = Economy.fee_and_net(100, -1)
    assert {:error, :invalid_bps} = Economy.fee_and_net(100, 10_001)
    assert {:error, :invalid_bps} = Economy.fee_and_net(100, 2.5)
  end

  test "复式分录校验：合法零和通过；非零和、零分录、浮点、非法账户显式拒绝" do
    entries = [
      {{:character, 1001}, -1_000},
      {{:character, 1002}, 975},
      {{:system, :sink}, 25}
    ]

    assert {:ok, normalized} = Economy.validate_entries(entries)
    assert Enum.sum(Enum.map(normalized, &elem(&1, 1))) == 0

    # 同一账户两条分录会合并；合并后净变化非零则保留，净变化为零则不允许整笔为空
    assert {:ok, merged} =
             Economy.validate_entries([
               {{:character, 1001}, -400},
               {{:character, 1001}, -600},
               {{:escrow, "settle-1"}, 1_000}
             ])

    assert Map.new(merged) == %{{:character, 1001} => -1_000, {:escrow, "settle-1"} => 1_000}

    assert {:error, :empty_entries} = Economy.validate_entries([])

    assert {:error, :empty_entries} =
             Economy.validate_entries([{{:character, 1}, 10}, {{:character, 1}, -10}])

    assert {:error, :unbalanced_entries} =
             Economy.validate_entries([{{:character, 1}, -100}, {{:character, 2}, 99}])

    assert {:error, :invalid_delta} =
             Economy.validate_entries([{{:character, 1}, 0}, {{:character, 2}, 0}])

    assert {:error, :invalid_delta} =
             Economy.validate_entries([{{:character, 1}, -10.0}, {{:character, 2}, 10.0}])

    for bad_account <- [
          {:character, 0},
          {:character, -5},
          {:system, :mint},
          {:escrow, ""},
          {:org, 0},
          :unknown
        ] do
      assert {:error, :invalid_account} =
               Economy.validate_entries([{bad_account, -10}, {{:system, :sink}, 10}])
    end
  end

  test "资产与划转校验：接纳正整数材料；预留物品显式拒 item_not_implemented；拒浮点与非法条目" do
    assert :ok = Economy.validate_asset({:material, 11, 512})
    assert {:error, :item_not_implemented} = Economy.validate_asset({:item, 1, [], 1})

    for bad <- [
          {:material, 0, 1},
          {:material, 11, 0},
          {:material, 11, -5},
          {:material, 11, 1.5},
          {:gold, 10},
          "copper"
        ] do
      assert {:error, :invalid_asset} = Economy.validate_asset(bad)
    end

    assert :ok =
             Economy.validate_transfers([
               %{from: 1001, to: 1002, asset: {:material, 11, 64}},
               %{from: 1002, to: 1001, asset: {:material, 19, 8}}
             ])

    assert {:error, :item_not_implemented} =
             Economy.validate_transfers([%{from: 1001, to: 1002, asset: {:item, 2, [], 1}}])

    assert {:error, :invalid_transfer} =
             Economy.validate_transfers([%{from: 1001, to: 1001, asset: {:material, 11, 1}}])

    assert {:error, :invalid_transfer} =
             Economy.validate_transfers([
               %{from: :system, to: :system, asset: {:material, 11, 1}}
             ])

    assert {:error, :invalid_transfer} =
             Economy.validate_transfers([%{from: 0, to: 1002, asset: {:material, 11, 1}}])
  end
end
