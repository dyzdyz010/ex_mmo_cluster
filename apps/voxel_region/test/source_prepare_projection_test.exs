defmodule VoxelRegion.SourcePrepareProjectionTest do
  @moduledoc """
  只测试（2.1）：验证 `GeneratedStore.project_view/2` 按请求列投影避免全图拷贝，
  以及 `EditBounds.parse_env!/1` 在信任边界的一次性合法校验。
  """
  use ExUnit.Case, async: true

  alias VoxelRegion.{EditBounds, GeneratedStore}

  @moduletag :t0

  test "GeneratedStore.project_view/2 只保留本批键涉及的列，不携带全世界其余列" do
    bounds =
      for level <- 1..3, rx <- -4..4, rz <- -4..4, into: %{} do
        {{level, rx, rz}, {0, 10, 20, 30}}
      end

    store = %{extent: 8192, index: %{extent: 8192, bounds: bounds}}
    keys = [{1, {2, 0, -3}}, {2, {-1, 4, 1}}]
    projected = GeneratedStore.project_view(store, keys)

    assert map_size(projected.index.bounds) == 2
    assert Map.has_key?(projected.index.bounds, {1, 2, -3})
    assert Map.has_key?(projected.index.bounds, {2, -1, 1})
    assert GeneratedStore.project_view(store, []).index.bounds == %{}
    assert GeneratedStore.project_view(%{index: nil}, keys) == %{index: nil}
  end

  test "EditBounds.parse_env!/1 接受合法六元组并拒绝非法范围或格式" do
    assert EditBounds.parse_env!("-8192, -512, -8192, 8192, 512, 8192") ==
             {{-8192, -512, -8192}, {8192, 512, 8192}}

    assert_raise ArgumentError, fn -> EditBounds.parse_env!("0,0,0,0,10,10") end
    assert_raise ArgumentError, fn -> EditBounds.parse_env!("10,0,0,5,10,10") end
    assert_raise ArgumentError, fn -> EditBounds.parse_env!("1,2,3") end
    assert_raise ArgumentError, fn -> EditBounds.parse_env!("a,0,0,1,1,1") end
  end
end
