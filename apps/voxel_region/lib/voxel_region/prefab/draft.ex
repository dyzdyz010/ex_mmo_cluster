defmodule VoxelRegion.Prefab.Draft do
  @moduledoc """
  全局系统功能：无状态 prefab 编辑内核。草稿就是 decoded VXPD v3 定义，无独立操作历史或世界进度。
  宏格盒沿用 Blueprint；目录部件按 slot 增改删，锚点是 micro 坐标。编辑暂存可留空或未通过结构检查，
  发布时统一交给 Prefab.compile 的展开预算、对齐、占用与支撑检查。玩家与 NPC 可共用这些纯函数。
  """
  alias MmoContracts.VoxelMaterialCatalog
  alias VoxelRegion.Prefab

  # 编辑中间态的操作预算，独立于蓝图的空间范围；沿用原有 4096 格预算。
  @scratch_cells 4096

  @doc "新建可编辑的空定义。"
  def new, do: %{cells: [], macro_cells: [], children: [], attachments: []}

  @doc "原子执行有序操作；错误不返回半成品。材料 0 的 micro 操作删除该格。"
  def edit(draft, ops) when is_list(ops) do
    Enum.reduce_while(ops, {:ok, draft}, fn op, {:ok, current} ->
      case operation(current, op) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  def edit(_, _), do: {:error, :invalid_edit}

  defp operation(d, %{"op" => op, "min" => lo, "max" => hi} = box)
       when op in ["fill", "walls", "clear"] do
    with true <- coord?(lo) and coord?(hi),
         true <- op == "clear" or material?(box["material"]),
         {:ok, cells} <- VoxelRegion.Blueprint.edit(Map.new(d.macro_cells), box, @scratch_cells),
         true <- map_size(cells) <= @scratch_cells do
      {:ok, %{d | macro_cells: Enum.sort(cells)}}
    else
      _ -> {:error, :invalid_edit}
    end
  end

  defp operation(d, %{"op" => "micro", "cell" => cell, "material" => m}) do
    with true <- coord?(cell) and (m == 0 or material?(m)),
         cells = Map.new(d.cells),
         point = List.to_tuple(cell),
         cells = if(m == 0, do: Map.delete(cells, point), else: Map.put(cells, point, m)),
         true <- map_size(cells) <= Prefab.limits().micro_cells do
      {:ok, %{d | cells: Enum.sort(cells)}}
    else
      _ -> {:error, :invalid_edit}
    end
  end

  defp operation(d, %{
         "op" => op,
         "min" => [x0, y0, z0] = lo,
         "max" => [x1, y1, z1] = hi,
         "material" => m
       })
       when op in ["micro_fill", "micro_walls"] do
    limit = Prefab.limits().micro_cells

    with true <- coord?(lo) and coord?(hi) and x0 <= x1 and y0 <= y1 and z0 <= z1,
         true <- m == 0 or material?(m),
         dx = x1 - x0 + 1,
         dy = y1 - y0 + 1,
         dz = z1 - z0 + 1,
         est =
           if(op == "micro_fill",
             do: dx * dy * dz,
             else: (dx * dz - max(0, dx - 2) * max(0, dz - 2)) * dy
           ),
         true <- est <= limit do
      points =
        if op == "micro_fill" do
          for x <- x0..x1, y <- y0..y1, z <- z0..z1, do: {x, y, z}
        else
          for x <- x0..x1,
              y <- y0..y1,
              z <- z0..z1,
              x == x0 or x == x1 or z == z0 or z == z1,
              do: {x, y, z}
        end

      cells =
        Enum.reduce(points, Map.new(d.cells), fn pt, acc ->
          if m == 0, do: Map.delete(acc, pt), else: Map.put(acc, pt, m)
        end)

      if map_size(cells) <= limit,
        do: {:ok, %{d | cells: Enum.sort(cells)}},
        else: {:error, :invalid_edit}
    else
      _ -> {:error, :invalid_edit}
    end
  end

  defp operation(d, %{
         "op" => "prefab",
         "slot" => slot,
         "id" => id,
         "anchor_micro" => anchor,
         "orientation" => o
       }) do
    with true <- slot?(slot) and coord?(anchor) and is_integer(o) and o in 0..23 and is_binary(id),
         {:ok, <<definition::binary-size(32)>>} <- Base.decode16(id, case: :mixed),
         child = %{
           slot: slot,
           definition_id: definition,
           anchor: List.to_tuple(anchor),
           orientation: o
         },
         children = [child | Enum.reject(d.children, &(&1.slot == slot))],
         true <- length(children) < Prefab.limits().nodes do
      {:ok, %{d | children: Enum.sort_by(children, & &1.slot)}}
    else
      _ -> {:error, :invalid_edit}
    end
  end

  defp operation(d, %{"op" => "remove_prefab", "slot" => slot}) do
    if Enum.any?(d.children, &(&1.slot == slot)),
      do: {:ok, %{d | children: Enum.reject(d.children, &(&1.slot == slot))}},
      else: {:error, :component_not_found}
  end

  defp operation(_, _), do: {:error, :invalid_edit}

  defp coord?([x, y, z]),
    do: Enum.all?([x, y, z], &(is_integer(&1) and &1 >= -2_147_483_648 and &1 <= 2_147_483_647))

  defp coord?(_), do: false
  defp slot?(s), do: is_integer(s) and s >= 0 and s <= 4_294_967_295
  defp material?(m), do: is_integer(m) and m > 0 and VoxelMaterialCatalog.valid_id?(m)
end
