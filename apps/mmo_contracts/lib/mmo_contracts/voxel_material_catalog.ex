defmodule MmoContracts.VoxelMaterialCatalog do
  @moduledoc """
  Voxim 世界线上的材质契约。

  材料 id/name 与 Voxim 的 `EVoxelMaterial` 枚举一致；随应用发布的 JSON 独占
  移动阻挡、附件支撑与表面响应分类元数据。本模块从它编译，供 manifest、兼容身份与信任边界共同使用。
  """

  import Bitwise

  @resource Path.expand("../../priv/voxim_materials.json", __DIR__)
  @external_resource @resource

  @water_material_id 21
  @water_cell_flag 0x80

  @raw @resource |> File.read!() |> Jason.decode!()
  @surface_responses_raw Map.fetch!(@raw, "surface_responses")
  @materials Map.fetch!(@raw, "materials")

  @surface_responses Enum.map(
                       @surface_responses_raw,
                       fn %{
                            "id" => id,
                            "name" => name,
                            "friction_mu" => friction_mu,
                            "traction_scale" => traction_scale,
                            "restitution" => restitution,
                            "stop_dist_m" => stop_dist_m
                          }
                          when is_integer(id) and id in 1..127 and is_binary(name) and
                                 is_number(friction_mu) and friction_mu >= 0 and
                                 is_number(traction_scale) and traction_scale >= 0 and
                                 is_number(restitution) and restitution >= 0 and
                                 is_number(stop_dist_m) and stop_dist_m >= 0 ->
                         %{
                           id: id,
                           name: name,
                           friction_mu: if(friction_mu == 0, do: 0.0, else: friction_mu * 1.0),
                           traction_scale:
                             if(traction_scale == 0, do: 0.0, else: traction_scale * 1.0),
                           restitution: if(restitution == 0, do: 0.0, else: restitution * 1.0),
                           stop_dist_m: if(stop_dist_m == 0, do: 0.0, else: stop_dist_m * 1.0)
                         }
                       end
                     )

  @surface_response_ids Enum.map(@surface_responses, & &1.id)
  if @surface_response_ids != Enum.to_list(1..length(@surface_responses)) do
    raise "surface_responses IDs must be contiguous 1..N"
  end

  @surface_response_by_id Map.new(@surface_responses, &{&1.id, &1})
  @surface_stop_m Map.new(@surface_responses, &{&1.id, &1.stop_dist_m})

  @blocking Map.new(@materials, fn %{"id" => id, "blocks_movement" => blocks}
                                   when is_boolean(blocks) ->
              {id, blocks}
            end)
  @support Map.new(@materials, fn %{"id" => id, "supports_attachments" => supports}
                                  when is_boolean(supports) ->
             {id, supports}
           end)
  @surface_class Map.new(
                   @materials,
                   fn %{
                        "id" => id,
                        "blocks_movement" => blocks,
                        "surface_class" => surface_class
                      }
                      when is_integer(surface_class) and surface_class in 0..127 ->
                     cond do
                       not blocks and surface_class != 0 ->
                         raise "non-blocking material #{id} must have surface_class 0"

                       blocks and not Map.has_key?(@surface_response_by_id, surface_class) ->
                         raise "blocking material #{id} has unknown surface_class #{surface_class}"

                       true ->
                         {id, surface_class}
                     end
                   end
                 )

  # 复用 Session 的 blocking_hash 身份槽；v3 承诺表面响应表、移动阻挡、附件支撑与每材质 surface_class，任一变化均失配。
  @blocking_bytes IO.iodata_to_binary([
                    "voxim-blocking-v3\n",
                    <<length(@surface_responses)::16-big>>,
                    for(
                      sr <- Enum.sort_by(@surface_responses, & &1.id),
                      do:
                        <<sr.id::8, sr.friction_mu::float-big-64, sr.traction_scale::float-big-64,
                          sr.restitution::float-big-64, sr.stop_dist_m::float-big-64>>
                    ),
                    <<map_size(@blocking)::16-big>>,
                    for(
                      {id, blocks} <- Enum.sort(@blocking),
                      do:
                        <<id::16-big, if(blocks, do: 1, else: 0),
                          if(Map.fetch!(@support, id), do: 1, else: 0),
                          Map.fetch!(@surface_class, id)::8>>
                    )
                  ])
  @blocking_hash :crypto.hash(:sha256, @blocking_bytes)

  @pairs @materials
         |> Enum.map(fn %{"id" => id, "name" => name} -> {id, name} end)

  @table Enum.map(@pairs, fn {id, name} -> %{"id" => id, "name" => name} end)
  @identity_bytes Jason.encode!(Enum.map(@pairs, &Tuple.to_list/1))
  @valid_ids MapSet.new(Enum.map(@pairs, &elem(&1, 0)))

  @spec table() :: [map()]
  def table, do: @table

  @spec identity_bytes() :: binary()
  def identity_bytes, do: @identity_bytes

  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: MapSet.member?(@valid_ids, id)

  @doc "地面花草（32..39）：非实体格，可被建造 / 液体替换，失去下方支撑即消失，粗 LOD 上当空气。"
  def flora?(id), do: id in 32..39

  @doc "全局系统功能：与客户端 MaterialIsTrunk 相同的目录语义。"
  def trunk?(id), do: id == 19 or id in 25..27 or id in [57, 59, 61, 63]

  @doc "ReduceCellV2 水平薄层资格：非空、非液体、非透明、非叶/花草、非树干、非植物装饰；不等同移动阻挡。"
  def lod_dry_sheet?(id) do
    id != 0 and id not in [20, 21, 22, 44, 50, 74, 87] and
      id not in 28..39 and id not in [58, 60, 61, 62, 64] and
      not trunk?(id) and id not in 65..73
  end

  @doc "Movement blocking projected from the catalog metadata; unknown IDs are not terrain."
  def blocks_movement?(id), do: Map.fetch!(@blocking, id)

  @doc "附件支撑资格独立于移动阻挡；未知 ID 在目录接纳边界外。"
  def supports_attachments?(id), do: Map.fetch!(@support, id)

  @doc "表面响应表（按 id 升序）。"
  @spec surface_responses() :: [map()]
  def surface_responses, do: @surface_responses

  @doc "材质对应的表面响应分类 ID（非阻挡材质为 0，阻挡材质为 1..127）。"
  @spec surface_class(non_neg_integer()) :: 0..127
  def surface_class(id), do: Map.fetch!(@surface_class, id)

  @doc "表面响应分类详情（1..N）。"
  @spec surface_response(pos_integer()) :: map()
  def surface_response(class_id), do: Map.fetch!(@surface_response_by_id, class_id)

  @doc "表面缓冲停止距离 d_surface（米）；0 类返回 0.0。"
  @spec surface_stop_m(non_neg_integer()) :: float()
  def surface_stop_m(0), do: 0.0
  def surface_stop_m(class_id), do: Map.fetch!(@surface_stop_m, class_id)

  @doc "水体 8 层量化深度转 ChunkOccupancy 单字节编码：`0x80 | clamp(layers, 1, 8)`（129..136）。"
  @spec water_cell_code(integer()) :: 129..136
  def water_cell_code(layers) when is_integer(layers) do
    clamped = layers |> max(1) |> min(8)
    bor(@water_cell_flag, clamped)
  end

  @doc """
  将材质与可选液体量投影为 `ChunkOccupancy.cells` 单字节编码：
  - `0`：空气与非阻挡非水材料
  - `1..127`：阻挡实体的 `surface_class`
  - `129..136`（`0x80 | layers`，`layers ∈ 1..8`）：非阻挡水体（`water` 21），满水或无液体槽默认 8 层（`136`）。
  """
  @spec cell_code(non_neg_integer(), integer() | nil, integer() | nil) :: 0..136
  def cell_code(material_id, liquid_units \\ nil, liquid_capacity \\ 0)

  def cell_code(@water_material_id, liquid_units, liquid_capacity)
      when is_integer(liquid_units) and is_integer(liquid_capacity) and liquid_capacity > 0 do
    layers = div(liquid_units * 8 + liquid_capacity - 1, liquid_capacity)
    water_cell_code(layers)
  end

  def cell_code(@water_material_id, _liquid_units, _liquid_capacity), do: water_cell_code(8)
  def cell_code(material_id, _liquid_units, _liquid_capacity), do: surface_class(material_id)

  def blocking_bytes, do: @blocking_bytes
  def blocking_hash, do: @blocking_hash
end
