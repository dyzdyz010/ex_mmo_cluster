defmodule VoxelRegion.EditBounds do
  @moduledoc "玩家与 NPC 共用的部署编辑范围，世界合法性仍由 World 裁决。"

  @doc """
  Prefab 请求涉及的 macro 格是否都在部署的编辑盒内；玩家连接与 NPC Body 共用。
  算不出格（未知定义 / 实例）时放行，由 World 给出原因。
  """
  def prefab_within?(world_ref, kind, request, {{_, _, _}, {_, _, _}} = bounds) do
    cells =
      case kind do
        :voxel_prefab_place_v1 ->
          with {:ok, cells} <-
                 VoxelRegion.World.prefab_cells(
                   world_ref,
                   request.definition_id,
                   request.anchor,
                   request.orientation
                 ),
               do:
                 {:ok,
                  Enum.map(cells, fn {micro, _} ->
                    elem(VoxelRegion.Prefab.macro_slot(micro), 0)
                  end)}

        :voxel_prefab_remove_v1 ->
          VoxelRegion.World.instance_cells(world_ref, request.instance_id)

        :voxel_prefab_replace_v1 ->
          VoxelRegion.World.replacement_cells(
            world_ref,
            request.instance_id,
            request.definition_id
          )
      end

    case cells do
      {:ok, cells} -> Enum.all?(cells, &within?(&1, bounds))
      {:error, _} -> true
    end
  end

  @doc "macro 格是否在部署编辑盒（半开区间 `{min, max}`）内；prefab 门与 NPC 创世编辑（`NpcServer.Genesis`）共用。"
  def within?({x, y, z}, {{a, b, c}, {d, e, f}}),
    do: x >= a and y >= b and z >= c and x < d and y < e and z < f

  @doc """
  解析部署环境变量 `VOXIM_EDIT_BOUNDS`（格式 `"x0,y0,z0,x1,y1,z1"`，半开宏格区间，要求每轴 `min < max`）。

  将可编辑/Prefab 范围与主 Scene 的固定 `l0` 碰撞盒解耦；非法格式在启动信任边界直接报错。
  """
  @spec parse_env!(String.t()) :: {{integer(), integer(), integer()}, {integer(), integer(), integer()}}
  def parse_env!(raw) when is_binary(raw) do
    parts =
      raw
      |> String.split(",")
      |> Enum.map(&String.trim/1)

    case parts do
      [x0, y0, z0, x1, y1, z1] ->
        [a, b, c, d, e, f] = Enum.map([x0, y0, z0, x1, y1, z1], &String.to_integer/1)

        if a < d and b < e and c < f do
          {{a, b, c}, {d, e, f}}
        else
          raise ArgumentError, "invalid VOXIM_EDIT_BOUNDS (requires min < max on all axes): #{inspect(raw)}"
        end

      _ ->
        raise ArgumentError, "invalid VOXIM_EDIT_BOUNDS (expected 6 comma-separated integers): #{inspect(raw)}"
    end
  end
end
