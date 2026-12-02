defmodule VoxelRegion.WorldBurstsTest do
  @moduledoc """
  只测试：能量爆发的纯规则 `VoxelRegion.World.Bursts` 与窗口投影（Hello 49，决策稿
  `docs/10-active/magic/2026-11-29-burst-event-hello49.md`）。

  - 期望取决策稿：门槛 25 kJ；R = 5 m × (E / 1 MJ)^(1/3)，即 125 kJ → 2.5 m、1 MJ → 5 m、5.832 MJ → 9 m（V8 三档）、
    25 kJ → 1.462 m；法杖光弹的 5 cm 球储能上限 8.4 kJ（报价样本 `staff_bolt_massless` 的 e_cap）不到门槛。
  - World 接线（同一笔事务、不落盘、完整快照不带）在 `magic_structure_world_test.exs`。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.PropertyObservation
  alias VoxelRegion.World.Bursts

  @quotes Path.expand("fixtures/magic/quote-v2-samples.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  test "半径律：V8 三档 2.5 / 5 / 9 m 与门槛处 1.462 m" do
    for {mj, r} <- [
          {125_000_000, 2.5},
          {1_000_000_000, 5.0},
          {5_832_000_000, 9.0},
          {25_000_000, 1.462}
        ],
        do: assert_in_delta(Bursts.radius_m(mj), r, 5.0e-4)
  end

  test "门槛 25 kJ：差 1 mJ 不爆发，恰好门槛爆发；字段即线上形状（浮点坐标、整数 mJ）" do
    assert Bursts.threshold_mj() == 25_000_000
    assert Bursts.structure_release({7, 0}, {1, 2, 3}, 24_999_999, 2000.0, 9) == %{}

    assert %{{:structure, {7, 0}} => burst} =
             Bursts.structure_release({7, 0}, {1, 2, 3}, 25_000_000, 0, 9)

    assert burst == %{
             t0_us: 9,
             center: {1.0, 2.0, 3.0},
             radius_m: Bursts.radius_m(25_000_000),
             energy_mj: 25_000_000,
             temperature_k: 0.0
           }

    # 字段满足 codec 的约束（编码不抛错）。
    assert byte_size(MmoContracts.Voxel.Codec.encode_bursts(%{{:structure, {7, 0}} => burst})) == 69
  end

  test "法杖光弹的储能上限（5 cm 球）不到门槛：小结构永远不产生爆发" do
    bolt = Enum.find(@quotes["presets"], &(&1["id"] == "staff_bolt_massless"))
    assert bolt["quote"]["e_cap_mj"] < Bursts.threshold_mj()
  end

  test "窗口投影：按爆发中心所在宏格保留，窗口外的丢弃；无爆发键的事务不变" do
    inside = %{t0_us: 1, center: {0.5, 0.5, 0.5}, radius_m: 2.0, energy_mj: 30_000_000, temperature_k: 0.0}
    outside = %{inside | center: {-1.0e4, 0.5, 0.5}}
    box = {{0, 0, 0}, {1, 1, 1}}

    projected =
      PropertyObservation.project(
        %{bursts: %{{:structure, {1, 0}} => inside, {:structure, {2, 0}} => outside}},
        box
      )

    assert projected.bursts == %{{:structure, {1, 0}} => inside}
    refute Map.has_key?(PropertyObservation.project(%{}, box), :bursts)
  end
end
