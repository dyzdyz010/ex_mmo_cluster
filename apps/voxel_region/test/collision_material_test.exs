defmodule VoxelRegion.CollisionMaterialTest do
  # 只测试：完整目录与宏格/微格占用投影的接缝。
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Voxel.Payload
  alias MmoContracts.VoxelMaterialCatalog, as: Catalog
  alias VoxelRegion.CollisionSource

  test "negative region and row boundaries preserve every catalog material's blocking" do
    ids = Catalog.table() |> Enum.map(& &1["id"]) |> List.to_tuple()
    n = Payload.extent()
    cells = for i <- 0..(n*n*n-1), into: <<>>, do: <<elem(ids, rem(i, tuple_size(ids)))::little-16>>
    p = %Payload{region: {-1, 2, -3}, cells: cells}
    for coord <- [{-4, 8, -12}, {-1, 11, -9}] do
      chunk = CollisionSource.capture(p, coord)
      {cx, cy, cz} = coord
      expected = for z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        material = Payload.material(p, Payload.local(p.region, {cx*16+x, cy*16+y, cz*16+z}))
        <<Catalog.cell_code(material)>>
      end
      assert chunk.n == 16
      assert chunk.cells == expected
      assert CollisionSource.capture(coord, fn cell ->
        {Payload.material(p, Payload.local(p.region, cell)), %{}}
      end) == chunk
    end
  end

  test "refined slots use the same catalog, including air and nonblocking water" do
    slots = Map.new(Catalog.table(), fn %{"id" => id} -> {id, {id, {1, 0}}} end)
    p = %Payload{cells: :binary.copy(<<0, 0>>, Payload.extent()**3),
      refined: %{Payload.cell_index({1, 1, 1}) => slots}}
    chunk = CollisionSource.capture(p, {0, 0, 0})
    assert chunk.n == 128
    assert chunk.scale_m == 0.125
    assert byte_size(chunk.cells) == 128**3
    expected = for {%{"id" => id}, slot} <- Enum.with_index(Catalog.table()), into: %{} do
      {rem(slot, 8) + 128 * (rem(div(slot, 8), 8) + 128 * div(slot, 64)),
       if(id == 21, do: Catalog.water_cell_code(1), else: Catalog.surface_class(id))}
    end
    for {index, value} <- expected, do: assert(:binary.at(chunk.cells, index) == value)
    assert Enum.sum(:binary.bin_to_list(chunk.cells)) == Enum.sum(Map.values(expected))
  end

  test "空半开盒返回空区域列表，非空正负 XYZ 盒与 in_box?/2 一致" do
    assert CollisionSource.regions({{0, 0, 0}, {0, 0, 0}}) == []
    assert CollisionSource.regions({{-1, 2, 0}, {1, 2, 2}}) == []
    assert CollisionSource.regions({{3, 0, 0}, {1, 2, 2}}) == []

    box = {{-1, -2, 0}, {1, 0, 2}}
    regions = CollisionSource.regions(box)
    assert length(regions) == 8

    for {rx, ry, rz} = coord <- regions do
      assert CollisionSource.in_box?({rx * 4, ry * 4, rz * 4}, box)
      assert coord in regions
    end

    refute CollisionSource.in_box?({4, 0, 0}, box)
  end
end
