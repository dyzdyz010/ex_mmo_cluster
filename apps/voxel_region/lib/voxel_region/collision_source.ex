defmodule VoxelRegion.CollisionSource do
  @moduledoc "canonical 格到完整 chunk 占用的纯投影；载荷与 World 读取共用同一算法，不持有地形状态。"

  import Bitwise

  alias MmoContracts.Voxel.{ChunkOccupancy, Payload}
  alias MmoContracts.VoxelMaterialCatalog

  @chunk_size VoxelRegion.Spatial.chunk_size()
  @micro VoxelRegion.Spatial.micro_resolution()
  @region_size Payload.extent() - 2
  @water_material_id 21
  @water_full_code VoxelMaterialCatalog.water_cell_code(8)
  @water_micro_code VoxelMaterialCatalog.water_cell_code(1)

  # 全局系统功能：由唯一材质目录编译密集增强 u8 占用投影（0 空气/非阻挡非水、1..127 surface_class、129..136 水体 8 层深度）。
  @macro_code VoxelMaterialCatalog.table()
              |> Enum.map(fn %{"id" => id} -> VoxelMaterialCatalog.cell_code(id) end)
              |> List.to_tuple()
  @micro_code VoxelMaterialCatalog.table()
              |> Enum.map(fn %{"id" => id} ->
                if id == @water_material_id,
                  do: @water_micro_code,
                  else: VoxelMaterialCatalog.surface_class(id)
              end)
              |> List.to_tuple()
  @compile {:inline, macro_code: 1, micro_code: 1, cell_code: 3}
  defp macro_code(material), do: elem(@macro_code, material)
  defp micro_code(material), do: elem(@micro_code, material)

  defp cell_code(@water_material_id, quantity, capacity)
       when is_integer(quantity) and is_integer(capacity) and capacity > 0 do
    VoxelMaterialCatalog.cell_code(@water_material_id, quantity, capacity)
  end

  defp cell_code(material, _quantity, _capacity), do: macro_code(material)

  @doc "返回半开 L0 区域盒 `[min, max)` 内的全部区域坐标；任一轴为空（`min >= max`）时返回空列表。"
  def regions({{x0, y0, z0}, {x1, y1, z1}}) do
    for x <- x0..(x1 - 1)//1, y <- y0..(y1 - 1)//1, z <- z0..(z1 - 1)//1, do: {x, y, z}
  end

  def chunk_coord({x, y, z}) do
    {Integer.floor_div(x, @chunk_size), Integer.floor_div(y, @chunk_size),
     Integer.floor_div(z, @chunk_size)}
  end

  def region_coord({x, y, z}) do
    n = div(@region_size, @chunk_size)
    {Integer.floor_div(x, n), Integer.floor_div(y, n), Integer.floor_div(z, n)}
  end

  @doc "窗口快照的碰撞 chunk：按多核并发解码 L0 载荷字节并按 chunk 粒度快路径投影全部 chunk，按坐标排序。"
  def snapshot_chunks(regions, capacity) do
    concurrency = max(1, min(length(regions), System.schedulers_online()))

    regions
    |> Task.async_stream(
      fn {_coord, bytes} ->
        {:ok, payload} = Payload.decode(bytes)
        capture_region_chunks(payload, capacity)
      end,
      ordered: false,
      max_concurrency: concurrency,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, chunks} -> chunks end)
    |> Enum.sort_by(& &1.coord)
  end

  # 按单个 L0 区域一次性将稀疏细化与有限数量分桶到 4³ chunk：无细化/液体的普通 chunk 直接走连续行快路径，
  # 含细化/液体的少数 chunk 也复用同一连续行底图，只叠加稀疏槽位或水层覆写（非阻挡水绝不触发 128³ 细化）。
  defp capture_region_chunks(%Payload{level: 0} = payload, capacity) do
    buckets = chunk_detail_buckets(payload, capacity)
    {rx, ry, rz} = payload.region
    n = div(@region_size, @chunk_size)

    for dx <- 0..(n - 1),
        dy <- 0..(n - 1),
        dz <- 0..(n - 1) do
      coord = {rx * n + dx, ry * n + dy, rz * n + dz}
      blocks = fast_blocks(payload, coord)
      build_payload_chunk(coord, blocks, Map.get(buckets, {dx, dy, dz}))
    end
  end

  defp build_payload_chunk({cx, cy, cz} = coord, blocks, nil) do
    %ChunkOccupancy{
      coord: coord,
      n: @chunk_size,
      scale_m: 1.0,
      origin_m: {cx * @chunk_size * 1.0, cy * @chunk_size * 1.0, cz * @chunk_size * 1.0},
      cells: blocks
    }
  end

  defp build_payload_chunk(coord, blocks, {refined, water_overrides}) do
    blocks = patch_blocks(blocks, water_overrides)

    if map_size(refined) == 0 do
      build_payload_chunk(coord, blocks, nil)
    else
      capture_prepared(coord, blocks, refined)
    end
  end

  defp patch_blocks(blocks, overrides) when map_size(overrides) == 0, do: blocks

  defp patch_blocks(blocks, overrides) do
    updates =
      for {{mx, my, mz}, code} <- overrides do
        {mx + @chunk_size * (my + @chunk_size * mz), code}
      end

    {parts, pos} =
      Enum.reduce(Enum.sort(updates), {[], 0}, fn {index, value}, {parts, pos} ->
        {[<<value>>, binary_part(blocks, pos, index - pos) | parts], index + 1}
      end)

    IO.iodata_to_binary(Enum.reverse([binary_part(blocks, pos, byte_size(blocks) - pos) | parts]))
  end

  defp chunk_detail_buckets(%Payload{refined: refined, liquid_units: quantities}, _capacity)
       when map_size(refined) == 0 and map_size(quantities) == 0,
       do: %{}

  defp chunk_detail_buckets(%Payload{cells: cells, refined: refined, liquid_units: quantities}, capacity) do
    extent = Payload.extent()
    plane = extent * extent
    indices = MapSet.union(MapSet.new(Map.keys(refined)), MapSet.new(Map.keys(quantities)))

    Enum.reduce(indices, %{}, fn index, acc ->
      lz = div(index, plane)
      rem_xy = rem(index, plane)
      ly = div(rem_xy, extent)
      lx = rem(rem_xy, extent)

      if lx >= 1 and lx <= @region_size and ly >= 1 and ly <= @region_size and lz >= 1 and
           lz <= @region_size do
        <<material::little-16>> = binary_part(cells, 2 * index, 2)
        quantity = Map.get(quantities, index)
        slots = phase_slots(material, Map.get(refined, index, %{}), quantity, capacity)
        has_slots? = Enum.count(slots) > 0

        water_override =
          if material == @water_material_id and is_integer(quantity) and is_integer(capacity) and
               capacity > 0 do
            code = cell_code(material, quantity, capacity)
            if code != @water_full_code, do: code, else: nil
          else
            nil
          end

        if not has_slots? and water_override == nil do
          acc
        else
          {ix, iy, iz} = {lx - 1, ly - 1, lz - 1}
          chunk_offset = {div(ix, @chunk_size), div(iy, @chunk_size), div(iz, @chunk_size)}
          local_cell = {rem(ix, @chunk_size), rem(iy, @chunk_size), rem(iz, @chunk_size)}

          Map.update(
            acc,
            chunk_offset,
            {if(has_slots?, do: %{local_cell => slots}, else: %{}),
             if(water_override != nil, do: %{local_cell => water_override}, else: %{})},
            fn {ref_map, water_map} ->
              {if(has_slots?, do: Map.put(ref_map, local_cell, slots), else: ref_map),
               if(water_override != nil,
                 do: Map.put(water_map, local_cell, water_override),
                 else: water_map
               )}
            end
          )
        end
      else
        acc
      end
    end)
  end

  defp fast_blocks(%Payload{level: 0} = payload, {cx, cy, cz}) do
    {lx, ly, lz} =
      Payload.local(payload.region, {cx * @chunk_size, cy * @chunk_size, cz * @chunk_size})

    for z <- 0..(@chunk_size - 1), y <- 0..(@chunk_size - 1), into: <<>> do
      row = binary_part(payload.cells, 2 * Payload.cell_index({lx, ly + y, lz + z}), 2 * @chunk_size)

      for <<material::little-16 <- row>>,
          into: <<>>,
          do: <<macro_code(material)>>
    end
  end

  def in_box?(coord, {{x0, y0, z0}, {x1, y1, z1}}) do
    {x, y, z} = region_coord(coord)
    x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1
  end

  def chunk_coords({rx, ry, rz}) do
    n = div(@region_size, @chunk_size)

    for x <- 0..(n - 1),
        y <- 0..(n - 1),
        z <- 0..(n - 1),
        do: {rx * n + x, ry * n + y, rz * n + z}
  end

  @doc "将有限宏格数量投影为向上取整的微格阻挡层，原细化槽覆盖对应位置。"
  # 派生碰撞层最多向上多覆盖不足 1/8m；实际显示高度仍为 quantity/capacity。
  # 有数量记录的实体宏格（相态固体、熔岩与 R8-07 散体）都按同一规则取整；水不挡移动，走宏格 0x80|layers 不触发 128³ 细化。
  def phase_slots(material, slots, quantity, capacity) when material not in [0,21] and is_integer(quantity) and quantity < capacity do
    layers=div(quantity*@micro+capacity-1,capacity)
    Map.new(0..(@micro*@micro*@micro-1),fn slot ->
      {slot,{if(rem(div(slot,@micro),@micro)<layers,do: material,else: 0),{0,0}}}
    end) |> then(&Enum.into(slots, &1))
  end
  def phase_slots(_material,slots,_quantity,_capacity),do: slots

  @doc "从完整 L0 载荷或世界格读取器投影相同完整 chunk 占用。"
  def capture(payload, coord, capacity \\ 0)

  def capture(%Payload{level: 0, refined: refined, liquid_units: quantities} = payload, {cx, cy, cz} = coord, _capacity)
      when map_size(refined) == 0 and map_size(quantities) == 0 do
    %ChunkOccupancy{
      coord: coord,
      n: @chunk_size,
      scale_m: 1.0,
      origin_m: {cx * @chunk_size * 1.0, cy * @chunk_size * 1.0, cz * @chunk_size * 1.0},
      cells: fast_blocks(payload, coord)
    }
  end

  def capture(%Payload{level: 0} = payload, {cx, cy, cz} = coord, capacity) do
    {rx, ry, rz} = payload.region
    n = div(@region_size, @chunk_size)
    offset = {cx - rx * n, cy - ry * n, cz - rz * n}
    blocks = fast_blocks(payload, coord)
    build_payload_chunk(coord, blocks, Map.get(chunk_detail_buckets(payload, capacity), offset))
  end

  def capture(coord, value_at, _capacity) when is_function(value_at, 1) do
    {blocks, refined} = prepare_chunk(coord, value_at)
    capture_prepared(coord, blocks, refined)
  end

  @doc """
  提交已给出此 chunk 的完整、不重复变化宏格集合；仅实际增强 u8 占用或分辨率变化时构造 new。

  未列出的宏格由提交 owner 保证相同，旧侧只读取变化宏格。判定与完整捕获共用实际增强 u8 投影
  （含 `surface_class` 换料与水体 8 层变化），不能用材质 ID／owner／原槽表结构替代增强占用相等。
  """
  def capture_changed({cx, cy, cz} = coord, before_at, after_at, changed_cells) do
    {blocks, refined} = prepare_chunk(coord, after_at)

    old_count =
      Enum.reduce_while(changed_cells, map_size(refined), fn {x, y, z} = cell, count ->
        local = {x - cx * @chunk_size, y - cy * @chunk_size, z - cz * @chunk_size}
        {lx, ly, lz} = local
        new_code = :binary.at(blocks, lx + @chunk_size * (ly + @chunk_size * lz))
        new_slots = Map.get(refined, local, %{})
        {old_code, old_slots} = decode_cell(before_at.(cell))
        old_refined = Enum.count(old_slots) > 0
        new_refined = Enum.count(new_slots) > 0

        same? =
          if not old_refined and not new_refined do
            old_code == new_code
          else
            macro_cells(old_code, old_slots) == macro_cells(new_code, new_slots)
          end

        if same? do
          {:cont, count + if(old_refined, do: 1, else: 0) - if(new_refined, do: 1, else: 0)}
        else
          {:halt, :changed}
        end
      end)

    # 局部占用相等仍不能忽略首个／最后一个非空槽引起的 16³ ↔ 128³ 输出变化。
    if old_count == :changed or (old_count == 0) != (map_size(refined) == 0),
      do: capture_prepared(coord, blocks, refined), else: nil
  end

  defp decode_cell({material, slots}), do: {macro_code(material), slots}
  defp decode_cell({material, slots, quantity, capacity}), do: {cell_code(material, quantity, capacity), slots}

  defp prepare_chunk({cx, cy, cz}, value_at) do
    {ox, oy, oz} = {cx * @chunk_size, cy * @chunk_size, cz * @chunk_size}
    # 读取器回答世界格的 {terrain 材质, 实际微格占用} 或 {材质, 槽, 液体量, 容量}；编辑不经过 wire 往返。
    {blocks, refined} =
      for z <- 0..(@chunk_size - 1),
          y <- 0..(@chunk_size - 1),
          x <- 0..(@chunk_size - 1),
          reduce: {[], %{}} do
        {blocks, refined} ->
          {code, slots} = decode_cell(value_at.({ox + x, oy + y, oz + z}))
          # 普通 map 与紧凑槽均提供常数时间计数；判空不提前解码首槽。
          refined = if Enum.count(slots) == 0, do: refined, else: Map.put(refined, {x, y, z}, slots)
          {[<<code>> | blocks], refined}
      end

    {blocks |> Enum.reverse() |> IO.iodata_to_binary(), refined}
  end

  defp capture_prepared({cx, cy, cz} = coord, blocks, refined) do
    n = if map_size(refined) == 0, do: @chunk_size, else: @chunk_size*@micro
    sampling = if n == @chunk_size, do: 1, else: @micro
    %ChunkOccupancy{
      coord: coord,
      n: n,
      scale_m: 1.0/sampling,
      origin_m: {cx * @chunk_size * 1.0, cy * @chunk_size * 1.0, cz * @chunk_size * 1.0},
      cells: occupancy_cells(blocks, refined, @chunk_size, sampling)
    }
  end

  defp macro_cells(code, slots) do
    occupancy_cells(<<code>>, %{{0, 0, 0} => slots}, 1, @micro)
  end

  # 完整 chunk 与单宏格比较共用此投影；只改变自然输入尺寸，不另定义材料或覆盖规则。
  defp occupancy_cells(blocks, refined, extent, sampling) do
    n = extent * sampling

    cells =
      if sampling == 1 do
        blocks
      else
        for z <- 0..(extent - 1), into: <<>> do
          slab =
            for y <- 0..(extent - 1), into: <<>> do
              row_bytes = binary_part(blocks, extent * (y + extent * z), extent)
              expand_macro_row(row_bytes, sampling)
            end

          :binary.copy(slab, sampling)
        end
      end

    updates =
      for {{mx, my, mz}, slots} <- refined, {slot, {material, _}} <- slots do
        x = mx * @micro + rem(slot, @micro)
        y = my * @micro + rem(div(slot, @micro), @micro)
        z = mz * @micro + div(slot, @micro * @micro)
        {x + n * (y + n * z), micro_code(material)}
      end

    {parts, pos} =
      Enum.reduce(Enum.sort(updates), {[], 0}, fn {index, value}, {parts, pos} ->
        {[<<value>>, binary_part(cells, pos, index - pos) | parts], index + 1}
      end)

    IO.iodata_to_binary(Enum.reverse([binary_part(cells, pos, byte_size(cells) - pos) | parts]))
  end

  defp expand_macro_row(row_bytes, sampling) do
    if has_water_byte?(row_bytes) do
      for dy <- 0..(sampling - 1), into: <<>> do
        for <<code <- row_bytes>>, into: <<>> do
          byte =
            if code >= 128 do
              if dy < band(code, 0x7F), do: @water_micro_code, else: 0
            else
              code
            end

          :binary.copy(<<byte>>, sampling)
        end
      end
    else
      row = for <<code <- row_bytes>>, into: <<>>, do: :binary.copy(<<code>>, sampling)
      :binary.copy(row, sampling)
    end
  end

  defp has_water_byte?(<<>>), do: false
  defp has_water_byte?(<<code, _rest::binary>>) when code >= 128, do: true
  defp has_water_byte?(<<_code, rest::binary>>), do: has_water_byte?(rest)
end
