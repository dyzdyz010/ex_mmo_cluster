defmodule VoxelRegion.CollisionSourceSurfaceTest do
  @moduledoc """
  分类：Test-only（动量切片 4：表面响应历史与水体增强 u8 占用编码验证）。

  验证 `CollisionSource` 与 `World.Edits`：
  1. 各类材质（stone/ice/snow/moss/sand/pond_mud/leaves）及水体 1..8 层（129..136）均按目录单字节编码，
     非阻挡水保持 16³（4 KB）不触发 128³ 细化；混合细化块中水微格编码 129（0x80 | 1）。
  2. 同阻挡换料（stone <-> ice/snow）经 `capture_changed` 与 `World.Edits` 触发变更块输出（解决“换料 N 变 R 不变”），
     同类换料（stone <-> dirt）仍零冗余输出。
  3. 水体灌注与水位跨 1/8 层变化不被 `Edits` 过滤，直接产出 16³ 水深更新块。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.{ChunkOccupancy, Payload}
  alias MmoContracts.VoxelMaterialCatalog, as: Catalog
  alias VoxelRegion.{CollisionSource, OverlayLog, World}
  alias VoxelRegion.TestSupport.{Actor, Source}

  @stone 11
  @dirt 12
  @ice 20
  @snow 4
  @moss 3
  @sand 5
  @pond_mud 82
  @leaves 28
  @water 21

  defp put_u16(bin, idx, val) do
    offset = idx * 2
    <<prefix::binary-size(^offset), _::16, suffix::binary>> = bin
    <<prefix::binary, val::little-16, suffix::binary>>
  end

  defp cell_at(%ChunkOccupancy{n: n, cells: cells}, {lx, ly, lz}) do
    :binary.at(cells, lx + n * (ly + n * lz))
  end

  test "表面分类与水体 1..8 层均编码为增强 u8，非阻挡水保持 16³（4 KB）不触发 128³ 细化" do
    extent = Payload.extent()
    capacity = 512

    materials_and_expected = [
      {{0, 0, 0}, @stone, 1},
      {{1, 0, 0}, @ice, 2},
      {{2, 0, 0}, @snow, 3},
      {{3, 0, 0}, @moss, 3},
      {{4, 0, 0}, @sand, 4},
      {{5, 0, 0}, @pond_mud, 4},
      {{6, 0, 0}, @leaves, 0}
    ]

    # 水体 1..8 层（含满水 512 与无液体槽记录的默认满水 8 层），逐层核对 129..136。
    water_layers =
      for layer <- 1..8 do
        units = layer * 64
        {{layer, 1, 0}, units, 128 + layer}
      end

    cells = :binary.copy(<<0::little-16>>, extent * extent * extent)

    cells =
      Enum.reduce(materials_and_expected, cells, fn {{x, y, z}, mat, _}, acc ->
        put_u16(acc, Payload.cell_index({x + 1, y + 1, z + 1}), mat)
      end)

    cells =
      Enum.reduce(water_layers, cells, fn {{x, y, z}, _units, _code}, acc ->
        put_u16(acc, Payload.cell_index({x + 1, y + 1, z + 1}), @water)
      end)

    # {0, 1, 0} 放无液体量记录的水（默认满水 8 层 = 136）。
    cells = put_u16(cells, Payload.cell_index({1, 2, 1}), @water)

    liquid_units =
      Map.new(water_layers, fn {{x, y, z}, units, _code} ->
        {Payload.cell_index({x + 1, y + 1, z + 1}), units}
      end)

    payload = %Payload{
      level: 0,
      region: {0, 0, 0},
      cells: cells,
      liquid_units: liquid_units
    }

    chunk = CollisionSource.capture(payload, {0, 0, 0}, capacity)
    assert chunk.n == 16
    assert chunk.scale_m == 1.0
    assert byte_size(chunk.cells) == 4096

    for {local, mat, expected} <- materials_and_expected do
      assert cell_at(chunk, local) == expected
      assert Catalog.cell_code(mat) == expected
    end

    assert cell_at(chunk, {0, 1, 0}) == 136

    for {local, _units, expected} <- water_layers do
      assert cell_at(chunk, local) == expected
    end

    # snapshot_chunks 并发快路径与逐格闭包读取器必须逐字节一致。
    bytes = Payload.encode(payload, %{}, 1, 1)
    [fast | _] = CollisionSource.snapshot_chunks([{{0, 0, 0}, bytes}], capacity)
    assert fast == chunk

    reader_chunk =
      CollisionSource.capture({0, 0, 0}, fn cell ->
        local = Payload.local(payload.region, cell)
        mat = Payload.material(payload, local)
        idx = Payload.cell_index(local)
        q = Map.get(payload.liquid_units, idx)
        {mat, CollisionSource.phase_slots(mat, %{}, q, capacity), q, capacity}
      end)

    assert reader_chunk == chunk
  end

  test "128³ 混合细化块中水体宏格按层展开为 129（0x80 | 1），水微格同样编码 129" do
    extent = Payload.extent()
    capacity = 512
    cells = :binary.copy(<<0::little-16>>, extent * extent * extent)

    # (0, 0, 0) 为 3 层浅水（192/512 → 131），(1, 0, 0) 含细化槽（石 + 水微格）。
    water_idx = Payload.cell_index({1, 1, 1})
    refined_idx = Payload.cell_index({2, 1, 1})

    cells = put_u16(cells, water_idx, @water)

    payload = %Payload{
      level: 0,
      region: {0, 0, 0},
      cells: cells,
      liquid_units: %{water_idx => 192},
      refined: %{refined_idx => %{0 => {@snow, {1, 0}}, 1 => {@water, {1, 0}}}}
    }

    chunk = CollisionSource.capture(payload, {0, 0, 0}, capacity)
    assert chunk.n == 128
    assert chunk.scale_m == 0.125

    # 3 层浅水展开到 dy = 0,1,2 为 129，dy = 3..7 为 0。
    for dy <- 0..2, do: assert(cell_at(chunk, {0, dy, 0}) == 129)
    for dy <- 3..7, do: assert(cell_at(chunk, {0, dy, 0}) == 0)

    # 细化格 (1, 0, 0) 的 slot 0（snow → 3）与 slot 1（water → 129）。
    assert cell_at(chunk, {8, 0, 0}) == 3
    assert cell_at(chunk, {9, 0, 0}) == 129
    assert cell_at(chunk, {10, 0, 0}) == 0
  end

  test "同阻挡换料（stone -> ice / snow）触发 capture_changed，同类换料（stone -> dirt）返回 nil" do
    coord = {0, 0, 0}
    cell = {3, 2, 4}

    reader = fn mat ->
      fn c -> if c == cell, do: {mat, %{}}, else: {0, %{}} end
    end

    # stone (1) -> dirt (1)：同 surface_class，不发冗余变更。
    assert nil == CollisionSource.capture_changed(coord, reader.(@stone), reader.(@dirt), [cell])

    # stone (1) -> ice (2)：同阻挡但 surface_class 变化，必须产出新 chunk。
    ice_chunk = CollisionSource.capture_changed(coord, reader.(@stone), reader.(@ice), [cell])
    assert %ChunkOccupancy{n: 16} = ice_chunk
    assert cell_at(ice_chunk, cell) == 2

    # ice (2) -> snow (3)：同样产出新 chunk。
    snow_chunk = CollisionSource.capture_changed(coord, reader.(@ice), reader.(@snow), [cell])
    assert %ChunkOccupancy{n: 16} = snow_chunk
    assert cell_at(snow_chunk, cell) == 3
  end

  test "真实 World 换料（stone -> ice）与注水/水位跨层变化均产出 canonical 碰撞块（N 变 R 亦变）" do
    root =
      Path.join(
        System.tmp_dir!(),
        "collision_surface_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    catalog_path = Path.join(root, "properties.json")

    File.write!(
      catalog_path,
      Jason.encode!(%{
        schema_version: 1,
        tags: [%{id: "damage"}, %{id: "liquid.pour"}, %{id: "liquid.scoop"}],
        tools: [
          %{
            id: "pour",
            tool_id: 12,
            action: "liquid.pour",
            power: 1,
            range_macro: 6,
            interval_seconds: 0.1,
            liquid_transfer_units: 64
          },
          %{
            id: "scoop",
            tool_id: 11,
            action: "liquid.scoop",
            power: 1,
            range_macro: 6,
            interval_seconds: 0.1,
            liquid_transfer_units: 64
          }
        ],
        definitions: [],
        liquid: %{
          step_seconds: 10.0,
          gravity_units_per_step: 64,
          side_units_per_step: 64,
          side_threshold_units: 1
        },
        materials:
          for id <- 0..28 do
            %{
              material_id: id,
              max_hp_per_macro: if(id == 0, do: 0, else: 100),
              defense: 0,
              tags: [],
              responses: [%{action: "damage", multiplier: 1}]
            }
          end
      })
    )

    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         source: Source,
         log: OverlayLog.File,
         root: root,
         observer: self(),
         name: nil,
         property_catalog_path: catalog_path,
         production_materials: [@stone, @ice, @water],
         material_units_per_micro: 1,
         liquid_bounds: {{0, 0, 0}, {16, 16, 16}}}
      )

    box = {{0, 0, 0}, {1, 1, 1}}
    assert :ok = World.canonical_snapshot_and_subscribe(world, box, self(), :surface_sub, true)
    assert_receive {:canonical_snapshot, :surface_sub, %{transaction_seq: 0}}, 10_000

    # 1. 放石块 → 换为冰块（同阻挡不同表面类）：两笔都必须推送更新块！
    cell = {4, 1, 4}
    assert {:ok, 1} = World.apply_edit(world, cell, @stone)
    assert_receive {:canonical_delta, %{transaction_seq: 1, chunks: [stone_chunk]}}, 10_000
    assert stone_chunk.n == 16
    assert cell_at(stone_chunk, cell) == 1

    assert {:ok, 2} = World.apply_edit(world, cell, @ice)
    assert_receive {:canonical_delta, %{transaction_seq: 2, chunks: [ice_chunk]}}, 10_000
    assert ice_chunk.n == 16
    assert cell_at(ice_chunk, cell) == 2

    # 2. 经液体工具在封闭池底倾倒水（每次 64 单位 = 1 层，capacity = 512）：
    # 第 1 次倒水（空气 → 水 1 层 = 129）与第 2 次倒水（水 1 层 → 水 2 层 = 130，仅 liquid_dirty 变化！）均必须产出 16³ 块！
    pool_cell = {8, 1, 8}
    assert {:ok, 3} = World.apply_edit(world, {8, 0, 8}, @stone)
    assert_receive {:canonical_delta, %{transaction_seq: 3}}, 10_000

    assert {:ok, 4} = World.material_supply(world, 1001, "water-test", %{@water => 512})
    assert_receive {:canonical_delta, %{transaction_seq: 4, chunks: []}}, 10_000

    actor = %{
      cid: 1001,
      gate: self(),
      identity: :water_tester,
      eye: {8.5, 2.5, 8.5},
      tick_us: 16_667,
      refresh: &Actor.tool_context/2
    }

    actor =
      actor
      |> Map.put(:player, start_supervised!({Actor, actor}))
      |> Map.merge(%{received_us: 1_000_000, clock_node: node()})

    pour1 = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 3,
      tool_id: 12,
      coord: pool_cell,
      material: @water
    }

    assert {:ok, 5} = World.production_intent(world, actor, pour1)
    assert_receive {:canonical_delta, %{transaction_seq: 5, chunks: [w1_chunk]}}, 10_000
    assert w1_chunk.n == 16
    assert byte_size(w1_chunk.cells) == 4096
    assert cell_at(w1_chunk, pool_cell) == 129

    # 第 2 次倒水：材质同为 21（仅 liquid_units 64 -> 128），验证 edits.ex 保留 water 进 canonical_changes！
    pour2 = %{pour1 | request_id: 2, client_intent_seq: 2}
    actor2 = %{actor | received_us: 2_000_000}
    assert {:ok, 6} = World.production_intent(world, actor2, pour2)
    assert_receive {:canonical_delta, %{transaction_seq: 6, chunks: [w2_chunk]}}, 10_000
    assert w2_chunk.n == 16
    assert byte_size(w2_chunk.cells) == 4096
    assert cell_at(w2_chunk, pool_cell) == 130
  end
end
