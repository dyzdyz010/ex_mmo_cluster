defmodule VoxelRegion.World.BodyAdmission do
  @moduledoc """
  全局系统功能：实心体素 / Prefab 放置的在场角色胶囊相交准入（1a 根因修复）。

  不变量：在 World 提交边界已知的角色胶囊快照（含施动者自身，按 `radius + skin` 外扩、
  竖直轴段半长 `half_height - radius`，与 `VoximMovement::character_shape` 几何同源）下，
  本事务新增的阻挡体积（`VoxelMaterialCatalog.blocks_movement?/1 == true`）不得与任何胶囊正体积相交；
  相交时在扣料与写入前原子拒绝 `{:error, :occupied_by_body}`。

  非阻挡材料（花草等）、仅切合 `skin` 间隙的脚下支撑格与格心四邻围墙（交集为 0）一律放行；
  无角色姿态的作者/运维写入或仅传眼点的遗留单测夹具跳过。
  """
  require Logger
  alias MmoContracts.VoxelMaterialCatalog

  @micro VoxelRegion.Spatial.micro_resolution()
  # 允许恰好贴在 skin 表面（例如脚踩地面 y=512.9101 或紧贴墙面 z=22.36）的浮点误差，不误拒合法邻格。
  @surface_eps 1.0e-6

  @doc "校验单个宏格实心放置是否与在场角色胶囊相交。"
  @spec check_macro(map() | nil, {integer(), integer(), integer()}, non_neg_integer()) ::
          :ok | {:error, :occupied_by_body}
  def check_macro(nil, _coord, _material), do: :ok

  def check_macro(actor, {x, y, z} = coord, material) do
    if VoxelMaterialCatalog.blocks_movement?(material) do
      aabb = {x * 1.0, y * 1.0, z * 1.0, (x + 1) * 1.0, (y + 1) * 1.0, (z + 1) * 1.0}
      check_aabbs(actor, [{coord, aabb}], :macro)
    else
      :ok
    end
  end

  @doc "校验 Prefab 新增的阻挡宏格与微格是否与在场角色胶囊相交。"
  @spec check_prefab(map() | nil, map(), list()) :: :ok | {:error, :occupied_by_body}
  def check_prefab(nil, _macro_additions, _nodes), do: :ok

  def check_prefab(actor, macro_additions, nodes) do
    case bodies(actor) do
      [] ->
        :ok

      capsules ->
        macro_aabbs =
          for {{x, y, z} = cell, {material, _owner}} <- macro_additions,
              VoxelMaterialCatalog.blocks_movement?(material) do
            {cell, {x * 1.0, y * 1.0, z * 1.0, (x + 1) * 1.0, (y + 1) * 1.0, (z + 1) * 1.0}}
          end

        inv = 1.0 / @micro

        micro_aabbs =
          for {_owner, _instance, cells} <- nodes,
              {{mx, my, mz} = micro, material} <- cells,
              VoxelMaterialCatalog.blocks_movement?(material) do
            {micro,
             {mx * inv, my * inv, mz * inv, (mx + 1) * inv, (my + 1) * inv, (mz + 1) * inv}}
          end

        check_aabbs_against(actor, capsules, macro_aabbs ++ micro_aabbs, :prefab)
    end
  end

  @doc "提取用于本次提交判定的去重角色胶囊列表；施动者自身始终以最新刷新的 `actor` 姿态覆盖。"
  @spec bodies(map()) :: [map()]
  def bodies(actor) when is_map(actor) do
    self_body = to_body(actor, Map.get(actor, :cid))
    raw = Map.get(actor, :body_capsules, [])

    others =
      for entry <- raw,
          body = to_body(entry, Map.get(entry, :cid) || Map.get(entry, :id)),
          body != nil,
          self_body == nil or body.cid != self_body.cid do
        body
      end

    if self_body != nil, do: [self_body | others], else: others
  end

  def bodies(_), do: []

  @doc """
  竖直胶囊与轴对齐盒（AABB）的正体积相交判定。

  胶囊几何与 `VoximMovement` (`character_shape`) 完全一致：
  - 中心 `{px, py, pz}`；
  - 竖直轴段 `[py - hs, py + hs]`，其中 `hs = max(0.0, half_height - radius)`；
  - 有效半径 `r_eff = radius + skin - @surface_eps`。
  """
  @spec capsule_overlaps_aabb?(
          map(),
          {number(), number(), number(), number(), number(), number()}
        ) ::
          boolean()
  def capsule_overlaps_aabb?(
        %{position: {px, py, pz}, profile: %{radius: r, half_height: hh} = profile},
        {x0, y0, z0, x1, y1, z1}
      ) do
    skin = Map.get(profile, :skin, 0.0)
    hs = max(0.0, hh - r)
    y_lo = py - hs
    y_hi = py + hs

    dx = axis_gap(px, px, x0, x1)
    dy = axis_gap(y_lo, y_hi, y0, y1)
    dz = axis_gap(pz, pz, z0, z1)

    r_eff = max(0.0, r + skin - @surface_eps)
    dx * dx + dy * dy + dz * dz < r_eff * r_eff
  end

  defp axis_gap(a_lo, a_hi, b_lo, b_hi) do
    cond do
      a_hi < b_lo -> b_lo - a_hi
      b_hi < a_lo -> a_lo - b_hi
      true -> 0.0
    end
  end

  defp to_body(
         %{position: {px, py, pz}, profile: %{radius: r, half_height: hh} = profile} = map,
         cid
       )
       when is_number(px) and is_number(py) and is_number(pz) and is_number(r) and is_number(hh) do
    %{
      cid: cid,
      position: {px * 1.0, py * 1.0, pz * 1.0},
      profile: profile,
      sim_tick: Map.get(map, :sim_tick)
    }
  end

  defp to_body(_, _), do: nil

  defp check_aabbs(actor, tagged_aabbs, source) do
    case bodies(actor) do
      [] -> :ok
      capsules -> check_aabbs_against(actor, capsules, tagged_aabbs, source)
    end
  end

  defp check_aabbs_against(actor, capsules, tagged_aabbs, source) do
    hit =
      Enum.find_value(tagged_aabbs, fn {coord, aabb} ->
        Enum.find_value(capsules, fn body ->
          if capsule_overlaps_aabb?(body, aabb), do: {coord, body}
        end)
      end)

    case hit do
      nil ->
        :ok

      {coord, body} ->
        Logger.info(
          "voxel_body_admission_rejected source=#{source} cid=#{inspect(Map.get(actor, :cid))} hit_cid=#{inspect(body.cid)} sim_tick=#{inspect(body.sim_tick)} coord=#{inspect(coord)}"
        )

        {:error, :occupied_by_body}
    end
  end
end
