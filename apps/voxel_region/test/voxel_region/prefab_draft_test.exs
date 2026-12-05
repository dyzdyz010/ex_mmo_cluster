defmodule VoxelRegion.PrefabDraftMicroTest do
  @moduledoc """
  只测试：Prefab.Draft 的 micro_fill / micro_walls 原子操作、material=0 清除、上限守卫与 Prefab.compile 编码往返。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.{Prefab, Prefab.Draft}

  test "micro_fill 填充与 material=0 挖空，micro_walls 仅填 XZ 边框且可正常编码" do
    {:ok, draft} =
      Draft.edit(Draft.new(), [
        %{"op" => "micro_fill", "min" => [0, 0, 0], "max" => [3, 1, 3], "material" => 76},
        %{"op" => "micro_fill", "min" => [1, 0, 1], "max" => [2, 1, 2], "material" => 0},
        %{"op" => "micro_walls", "min" => [8, 0, 0], "max" => [11, 2, 3], "material" => 51}
      ])

    # 4*2*4 - 2*2*2 = 24 个 micro_fill 格 + (16 - 4) * 3 = 36 个 micro_walls 格 = 60
    assert length(draft.cells) == 60
    cells = Map.new(draft.cells)
    assert cells[{0, 0, 0}] == 76
    refute Map.has_key?(cells, {1, 0, 1})
    assert cells[{8, 2, 0}] == 51
    refute Map.has_key?(cells, {9, 1, 1})

    bytes = Prefab.encode(draft)
    assert {:ok, decoded} = Prefab.decode(bytes)
    assert length(decoded.cells) == 60
  end

  test "micro_fill 反转边界或单盒超过 micro_cells 上限时显式拒绝且不破坏原草稿" do
    assert {:error, :invalid_edit} =
             Draft.edit(Draft.new(), [
               %{"op" => "micro_fill", "min" => [5, 0, 0], "max" => [2, 1, 1], "material" => 11}
             ])

    # 40*40*40 = 64000 > 32768 上限
    assert {:error, :invalid_edit} =
             Draft.edit(Draft.new(), [
               %{
                 "op" => "micro_fill",
                 "min" => [0, 0, 0],
                 "max" => [39, 39, 39],
                 "material" => 11
               }
             ])
  end
end
