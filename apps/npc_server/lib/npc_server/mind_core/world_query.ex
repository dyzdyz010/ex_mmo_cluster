defmodule NpcServer.MindCore.WorldQuery do
  @moduledoc """
  四层心智（MindCore）真实世界只读查询与槽位候选上下文补齐器（P3-A L-2 / L-3）。

  本模块仅通过 `NpcServer.Perception`、`NpcServer.Route`、`NpcServer.Skills.Expand`、
  `VoxelRegion.World` 与 `VoxelRegion.EditBounds` 的公开只读接口查询实时世界状态，
  不读取进程内部状态、不写世界、不缓存副本，并统一经 `NpcServer.Context.plain/1`
  输出 100% 可 `Jason.encode!` 的结构：
  - `resolve_world/3`：按 `profile[:world_ref]` → 路由模块（`profile[:router]` / `WorldServer.Movement`）
    → 本节点 `VoxelRegion.World` 的固定顺序解析权威世界服务；
  - `run/6`：供表思考（`DeepSeek.run_session/7`）调用的只读查询执行器，支持
    `look`、`survey`、`inspect`、`query_balances`、`read_catalog`、`find_route`、`find_places`；
  - `enrich_candidates_ctx/6`：按当前待绑槽位 `spec.sem` 惰性补齐 `Candidates.list/2`
    所需的实时目录、感知、选址、路线或地表来源，仅拉取该语义真正需要的数据。
  """

  require Logger

  alias NpcServer.{Context, Perception, Route}
  alias NpcServer.MindCore.Store
  alias NpcServer.Skills.Expand
  alias VoxelRegion.{EditBounds, World}

  @default_movement_profile %{half_height: 0.9, step_height: 1.0, speed: 5.0, radius: 0.35}
  @default_place_spacing 1

  @doc """
  解析当前 NPC 对应的权威 `world_ref`：
  1. 优先使用 `profile[:world_ref]`；
  2. 经 `profile[:router]`（缺省 `WorldServer.Movement`）以 `scene_id` 调用 `route/1` 取 `world_ref`；
  3. 回退查找本节点已注册的 `VoxelRegion.World`。
  """
  @spec resolve_world(map(), map() | nil, Store.t() | nil) :: GenServer.server() | nil
  def resolve_world(profile, observe \\ nil, store \\ nil) when is_map(profile) do
    case Map.get(profile, :world_ref) do
      ref when not is_nil(ref) ->
        ref

      nil ->
        resolve_via_router(profile, observe, store) || Process.whereis(VoxelRegion.World)
    end
  end

  @doc """
  对真实 `world` 服务执行一次表思考只读查询，返回 `{:ok, plain_json_map}` 或 `{:error, reason}`。

  支持工具名：`look`、`survey`、`inspect`、`query_balances`、`read_catalog`、`find_route`、`find_places`。
  所有成功结果均经 `NpcServer.Context.plain/1` 转为纯 JSON 安全结构。
  """
  @spec run(
          GenServer.server() | nil,
          integer() | nil,
          tuple() | [number()] | nil,
          map(),
          String.t(),
          map()
        ) ::
          {:ok, map()} | {:error, term()}
  def run(nil, _cid, _position, _profile, _tool_name, _args), do: {:error, :world_unavailable}

  def run(world, cid, position, profile, tool_name, args)
      when is_map(profile) and is_binary(tool_name) and is_map(args) do
    pos = normalize_position(position)
    cid = cid || Map.get(profile, :cid) || 0

    try do
      do_run(world, cid, pos, profile, tool_name, args)
    catch
      :exit, reason ->
        Logger.warning(
          "npc_mind_core_world_query_exit cid=#{inspect(cid)} tool=#{tool_name} reason=#{inspect(reason)}"
        )

        {:error, {:world_call_failed, reason}}
    end
  end

  @doc """
  按槽位语义 `spec.sem` 惰性补齐 `Candidates.list/2` 所需上下文（已存在的字段不重复拉取）：
  - `:held_material` / `:recipe_product` / `:material` → `materials`（`:held_material` 同时在 `observe.balances` 为 `nil` 时补齐余额）；
  - `:prefab` → `prefabs`；
  - `:target_handle` / `:instance` / `:cell` → `inspect`；
  - `:site` → `inspect` + `edit_bounds` + `sites`（经 `find_places`）；
  - `:route` → `routes`（经 `find_route`）；
  - `:source` → `materials` + `sources`（经绑定区域 `survey` 地表天然格汇总）。
  """
  @spec enrich_candidates_ctx(
          map(),
          map(),
          GenServer.server() | nil,
          integer() | nil,
          tuple() | [number()] | nil,
          map()
        ) :: map()
  def enrich_candidates_ctx(_spec, ctx, nil, _cid, _position, _profile) when is_map(ctx), do: ctx

  def enrich_candidates_ctx(%{sem: sem} = spec, ctx, world, cid, position, profile)
      when is_map(ctx) and is_map(profile) do
    pos = normalize_position(position) || extract_observe_position(ctx)
    cid = cid || Map.get(profile, :cid) || extract_observe_cid(ctx) || 0
    q_profile = with_movement_profile(profile, Map.get(ctx, :observe))

    case sem do
      :held_material ->
        ctx
        |> ensure_materials(world, cid, pos, q_profile)
        |> ensure_observe_balances(world, cid)

      sem when sem in [:recipe_product, :material] ->
        ensure_materials(ctx, world, cid, pos, q_profile)

      :prefab ->
        ensure_prefabs(ctx, world, cid, pos, q_profile)

      sem when sem in [:target_handle, :instance, :cell] ->
        ensure_inspect(ctx, world, cid, pos, q_profile)

      :site ->
        ctx
        |> ensure_inspect(world, cid, pos, q_profile)
        |> ensure_edit_bounds(q_profile)
        |> ensure_sites(spec, world, cid, pos, q_profile)

      :route ->
        ensure_routes(ctx, spec, world, cid, pos, q_profile)

      :source ->
        ctx
        |> ensure_materials(world, cid, pos, q_profile)
        |> ensure_sources(spec, world, cid, pos, q_profile)

      _ ->
        ctx
    end
  end

  # ---------------------------------------------------------------- 内部：各类只读查询分发

  defp do_run(world, cid, _pos, _profile, "query_balances", _args) do
    rows =
      world
      |> World.material_balances(cid)
      |> Enum.filter(&(Map.get(&1, :balance, 0) > 0))
      |> Enum.sort_by(& &1.material)

    {:ok, Context.plain(%{balances: rows})}
  end

  defp do_run(world, cid, _pos, _profile, "read_catalog", args) do
    with {:ok, what_atom} <- parse_catalog_kind(arg(args, "what")),
         {:ok, def_bytes} <- parse_catalog_definition(what_atom, arg(args, "definition")),
         {:ok, data} <- Perception.read(world, cid, {:catalog, what_atom, def_bytes}) do
      {:ok, Context.plain(data)}
    end
  end

  defp do_run(_world, _cid, nil, _profile, tool_name, _args)
       when tool_name in ["look", "survey", "inspect", "find_route", "find_places"],
       do: {:error, :position_unavailable}

  defp do_run(world, cid, pos, _profile, "look", args) do
    with {:ok, {x0, y0, z0, x1, y1, z1}} <- parse_box3(args),
         {:look, cells} <-
           Perception.prepare(pos, %{verb: :look, min: {x0, y0, z0}, max: {x1, y1, z1}}),
         {:ok, raw} <- Perception.read(world, cid, {:look, cells}) do
      [%{data: projected}] =
        Perception.project(%{verb: :look, status: :done, data: raw}, [], pos)

      {:ok, Context.plain(projected)}
    else
      nil -> {:error, :out_of_range_or_invalid_args}
      {:error, _} = err -> err
    end
  end

  defp do_run(world, cid, pos, profile, "survey", args) do
    clearance = movement_profile(profile) |> Context.clearance()

    with {:ok, {x0, z0, x1, z1}} <- parse_box2(args),
         {:survey, range} <-
           Perception.prepare(pos, %{verb: :survey, min: {x0, z0}, max: {x1, z1}}, clearance),
         {:ok, raw} <- Perception.read(world, cid, {:survey, range}) do
      [%{data: projected}] =
        Perception.project(%{verb: :survey, status: :done, data: raw}, [], pos)

      {:ok, Context.plain(projected)}
    else
      nil -> {:error, :out_of_range_or_invalid_args}
      {:error, _} = err -> err
    end
  end

  defp do_run(world, cid, pos, _profile, "inspect", _args) do
    {:inspect, box} = Perception.prepare(pos, %{verb: :inspect})
    {:ok, raw} = Perception.read(world, cid, {:inspect, box})

    [%{data: projected}] =
      Perception.project(%{verb: :inspect, status: :done, data: raw}, [], pos)

    {:ok, Context.plain(projected)}
  end

  defp do_run(world, cid, pos, profile, "find_route", args) do
    mp = movement_profile(profile)
    tool_id = arg(args, "tool_id")

    with {:ok, {x0, z0, x1, z1}} <- parse_box2(args),
         true <- is_integer(tool_id) || {:error, :invalid_tool_id},
         {:route, plan} <-
           Route.prepare(pos, mp, %{
             verb: :find_route,
             min: {x0, z0},
             max: {x1, z1},
             tool_id: tool_id
           }),
         {:ok, answer} <- Route.find(world, cid, plan) do
      {:ok, Context.plain(answer)}
    else
      nil -> {:error, :invalid_route_args}
      {:error, _} = err -> err
    end
  end

  defp do_run(world, cid, pos, profile, "find_places", args) do
    mp = movement_profile(profile)
    clearance = Context.clearance(mp)

    spacing =
      case arg(args, "spacing") do
        s when is_integer(s) and s >= 0 -> s
        _ -> @default_place_spacing
      end

    with {:ok, {x0, z0, x1, z1}} <- parse_box2(args),
         {:ok, def_id, def_hex} <- decode_definition_id(arg(args, "definition")),
         {:ok, %{bounds_micro: bounds_micro}} <-
           Perception.read(world, cid, {:catalog, :prefab, def_id}) do
      spec = Expand.spec(bounds_micro, spacing, clearance)
      {px, _py, pz} = pos
      plots = Expand.plots({{x0, z0}, {x1, z1}}, spec, {px, pz})

      margin = max(spacing, 2)

      columns_map =
        survey_columns_window(
          world,
          cid,
          pos,
          clearance,
          {x0 - margin, z0 - margin},
          {x1 + margin, z1 + margin}
        )

      protections =
        case do_run(world, cid, pos, profile, "inspect", %{}) do
          {:ok, inspect_data} -> Map.get(inspect_data, :protection, []) || []
          _ -> []
        end

      edit_bounds =
        Map.get(profile, :edit_bounds, Application.get_env(:voxel_region, :edit_bounds))

      valid_sites =
        Enum.flat_map(plots, fn plot ->
          evaluate_plot(
            world,
            cid,
            def_id,
            plot,
            spec,
            {px, pz},
            columns_map,
            protections,
            edit_bounds
          )
        end)

      {:ok,
       Context.plain(%{
         definition: def_hex,
         region: [x0, z0, x1, z1],
         sites: valid_sites,
         total: length(valid_sites)
       })}
    end
  end

  defp do_run(_world, _cid, _pos, _profile, tool_name, _args),
    do: {:error, {:unknown_query_tool, tool_name}}

  # ---------------------------------------------------------------- 内部：find_places 地块扫描与过滤

  # 在感知距离与单次 survey 列数上限内分块勘察，返回按 `{x, z}` 索引的列结果表。
  defp survey_columns_window(world, cid, {px, _py, pz} = pos, clearance, {wx0, wz0}, {wx1, wz1}) do
    reach = Perception.reach()
    max_cols = Perception.survey_columns()

    cx0 = max(wx0, ceil(px - reach))
    cx1 = min(wx1, floor(px + reach))
    cz0 = max(wz0, ceil(pz - reach))
    cz1 = min(wz1, floor(pz + reach))

    if cx0 <= cx1 and cz0 <= cz1 do
      x_chunks = chunk_range(cx0, cx1, max_cols)
      z_chunks = chunk_range(cz0, cz1, max_cols)

      for {sx0, sx1} <- x_chunks,
          {sz0, sz1} <- z_chunks,
          {:survey, range} <-
            [
              Perception.prepare(
                pos,
                %{verb: :survey, min: {sx0, sz0}, max: {sx1, sz1}},
                clearance
              )
            ],
          {:ok, %{columns: cols}} <- [Perception.read(world, cid, {:survey, range})],
          col <- cols,
          into: %{} do
        {List.to_tuple(col.column), col}
      end
    else
      %{}
    end
  end

  defp chunk_range(lo, hi, step) do
    lo..hi//step
    |> Enum.map(fn a -> {a, min(a + step - 1, hi)} end)
  end

  defp evaluate_plot(
         world,
         cid,
         def_id,
         {fx0, fz0} = plot,
         %{size: {wx, h, wz}, spacing: s} = spec,
         from,
         columns_map,
         protections,
         edit_bounds
       ) do
    e = max(s, 2)

    window_covered? =
      Enum.all?((fx0 - e)..(fx0 + wx - 1 + e), fn x ->
        Enum.all?((fz0 - e)..(fz0 + wz - 1 + e), fn z ->
          Map.has_key?(columns_map, {x, z})
        end)
      end)

    if not window_covered? do
      []
    else
      case Expand.site(columns_map, plot, spec, from) do
        {:ok, found} ->
          footprint_cells =
            for x <- fx0..(fx0 + wx - 1),
                y <- (found.ground + 1)..(found.ground + h),
                z <- fz0..(fz0 + wz - 1),
                do: [x, y, z]

          protected? = cells_protected_by_other?(footprint_cells, protections, cid)

          within_bounds? =
            case edit_bounds do
              {{_, _, _}, {_, _, _}} = bounds ->
                req = %{
                  definition_id: def_id,
                  anchor: List.to_tuple(found.anchor_micro),
                  orientation: found.orientation
                }

                EditBounds.prefab_within?(world, :voxel_prefab_place_v1, req, bounds)

              _ ->
                true
            end

          if not protected? and within_bounds? do
            [sx, sz] = found.stand

            [
              %{
                anchor_micro: found.anchor_micro,
                orientation: found.orientation,
                stand: found.stand,
                stand_x: sx,
                stand_z: sz,
                site_cell: found.site_cell,
                ground: found.ground,
                footprint_cells: footprint_cells
              }
            ]
          else
            []
          end

        {:error, _reason} ->
          []
      end
    end
  end

  defp cells_protected_by_other?(cells, protections, self_cid) do
    Enum.any?(protections, fn prot ->
      holder = Map.get(prot, :holder) || Map.get(prot, "holder")
      foreign_holder?(holder, self_cid) and Enum.any?(cells, &cell_in_protection?(&1, prot))
    end)
  end

  defp foreign_holder?(nil, _self_cid), do: false
  defp foreign_holder?(:reserved, _self_cid), do: true
  defp foreign_holder?("reserved", _self_cid), do: true
  defp foreign_holder?({:character, cid}, self_cid), do: self_cid == nil or cid != self_cid
  defp foreign_holder?(["character", cid], self_cid), do: self_cid == nil or cid != self_cid
  defp foreign_holder?(cid, self_cid) when is_integer(cid), do: self_cid == nil or cid != self_cid
  defp foreign_holder?(_other, _self_cid), do: true

  defp cell_in_protection?([x, y, z], prot) do
    min_v = Map.get(prot, :min) || Map.get(prot, "min")
    max_v = Map.get(prot, :max) || Map.get(prot, "max")

    case {to_list(min_v), to_list(max_v)} do
      {[x0, z0], [x1, z1]} -> x in x0..x1 and z in z0..z1
      {[x0, y0, z0], [x1, y1, z1]} -> x in x0..x1 and y in y0..y1 and z in z0..z1
      _ -> false
    end
  end

  defp to_list(v) when is_tuple(v), do: Tuple.to_list(v)
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: nil

  # ---------------------------------------------------------------- 内部：候选上下文惰性补齐

  defp ensure_materials(ctx, world, cid, pos, profile) do
    if Map.get(ctx, :materials) != nil do
      ctx
    else
      case run(world, cid, pos, profile, "read_catalog", %{
             "what" => "materials",
             "definition" => nil
           }) do
        {:ok, %{materials: rows}} -> Map.put(ctx, :materials, rows)
        _ -> ctx
      end
    end
  end

  defp ensure_observe_balances(ctx, world, cid) do
    obs = Map.get(ctx, :observe)

    if is_map(obs) and Map.get(obs, :balances) == nil and Map.get(obs, "balances") == nil do
      try do
        rows = World.material_balances(world, cid)
        Map.put(ctx, :observe, Map.put(obs, :balances, Context.plain(rows)))
      catch
        :exit, _ -> ctx
      end
    else
      ctx
    end
  end

  defp ensure_prefabs(ctx, world, cid, pos, profile) do
    if Map.get(ctx, :prefabs) != nil do
      ctx
    else
      case run(world, cid, pos, profile, "read_catalog", %{
             "what" => "prefabs",
             "definition" => nil
           }) do
        {:ok, %{prefabs: rows}} -> Map.put(ctx, :prefabs, rows)
        _ -> ctx
      end
    end
  end

  defp ensure_inspect(ctx, world, cid, pos, profile) do
    if Map.get(ctx, :inspect) != nil or pos == nil do
      ctx
    else
      case run(world, cid, pos, profile, "inspect", %{}) do
        {:ok, data} -> Map.put(ctx, :inspect, data)
        _ -> ctx
      end
    end
  end

  defp ensure_edit_bounds(ctx, profile) do
    if Map.has_key?(ctx, :edit_bounds) do
      ctx
    else
      bounds = Map.get(profile, :edit_bounds, Application.get_env(:voxel_region, :edit_bounds))
      Map.put(ctx, :edit_bounds, bounds)
    end
  end

  defp ensure_sites(ctx, spec, world, cid, pos, profile) do
    if Map.get(ctx, :sites) != nil or pos == nil do
      ctx
    else
      case bound_region(spec, ctx) do
        {[x0, z0], [x1, z1]} ->
          case bound_or_known_prefab(ctx, profile) do
            def_hex when is_binary(def_hex) ->
              case run(world, cid, pos, profile, "find_places", %{
                     "definition" => def_hex,
                     "x0" => x0,
                     "z0" => z0,
                     "x1" => x1,
                     "z1" => z1
                   }) do
                {:ok, %{sites: sites}} -> Map.put(ctx, :sites, sites)
                _ -> ctx
              end

            nil ->
              # 尚无已选预制件（例如 design_house 从零设计新建筑）时，从区域地表勘察生成平坦可建锚点候选。
              sites = design_sites_in_region(world, cid, pos, profile, {x0, z0}, {x1, z1})
              if sites == [], do: ctx, else: Map.put(ctx, :sites, sites)
          end

        _ ->
          ctx
      end
    end
  end

  defp design_sites_in_region(world, cid, pos, profile, {x0, z0}, {x1, z1}) do
    clearance = movement_profile(profile) |> Context.clearance()
    cols = survey_columns_window(world, cid, pos, clearance, {x0, z0}, {x1, z1})

    solid_cols =
      for {{x, z}, col} <- cols,
          is_integer(col.y),
          is_integer(col.material) and col.material != 0,
          MmoContracts.VoxelMaterialCatalog.blocks_movement?(col.material),
          col.placed_by == nil and not col.refined,
          into: %{},
          do: {{x, z}, col.y}

    flat_patch = fn span ->
      for {{x, z}, y} <- solid_cols,
          rem(x - x0, max(1, div(span, 2))) == 0 and rem(z - z0, max(1, div(span, 2))) == 0,
          Enum.all?(x..(x + span - 1), fn xx ->
            Enum.all?(z..(z + span - 1), &(Map.get(solid_cols, {xx, &1}) == y))
          end),
          do: {x, y, z}
    end

    anchors =
      case flat_patch.(6) do
        [] ->
          case flat_patch.(3) do
            [] ->
              for {{x, z}, y} <- solid_cols,
                  rem(x - x0, 2) == 0 and rem(z - z0, 2) == 0,
                  do: {x, y, z}

            list ->
              list
          end

        list ->
          list
      end

    micro = VoxelRegion.Spatial.micro_resolution()

    anchors
    |> Enum.sort()
    |> Enum.map(fn {x, y, z} ->
      %{
        anchor_micro: [x * micro, (y + 1) * micro, z * micro],
        orientation: 0,
        stand: [x - 1, z],
        stand_x: x - 1,
        stand_z: z,
        site_cell: [x, y + 1, z],
        ground: y,
        footprint_cells: [[x, y + 1, z]]
      }
    end)
  end

  defp ensure_routes(ctx, spec, world, cid, pos, profile) do
    if Map.get(ctx, :routes) != nil or pos == nil do
      ctx
    else
      with {[x0, z0], [x1, z1]} <- bound_region(spec, ctx),
           tool_id when is_integer(tool_id) <- bound_or_default_tool(ctx, profile),
           {:ok, %{routes: routes}} <-
             run(world, cid, pos, profile, "find_route", %{
               "x0" => x0,
               "z0" => z0,
               "x1" => x1,
               "z1" => z1,
               "tool_id" => tool_id
             }) do
        Map.put(ctx, :routes, routes)
      else
        _ -> ctx
      end
    end
  end

  defp ensure_sources(ctx, spec, world, cid, pos, profile) do
    if Map.get(ctx, :sources) != nil or pos == nil do
      ctx
    else
      case bound_region(spec, ctx) do
        {[x0, z0], [x1, z1]} ->
          clearance = movement_profile(profile) |> Context.clearance()
          cols = survey_columns_window(world, cid, pos, clearance, {x0, z0}, {x1, z1})
          sources = surface_sources_from_columns(cols)
          Map.put(ctx, :sources, sources)

        _ ->
          ctx
      end
    end
  end

  defp surface_sources_from_columns(columns_map) do
    columns_map
    |> Map.values()
    |> Enum.filter(fn col ->
      is_integer(col.y) and is_integer(col.material) and col.material != 0 and
        col.placed_by == nil and not col.refined
    end)
    |> Enum.group_by(& &1.material)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {material, cols} ->
      xs = Enum.map(cols, fn %{column: [x, _]} -> x end)
      ys = Enum.map(cols, & &1.y)
      zs = Enum.map(cols, fn %{column: [_, z]} -> z end)

      %{
        name: "surface",
        material: material,
        box: [
          [Enum.min(xs), Enum.min(ys), Enum.min(zs)],
          [Enum.max(xs), Enum.max(ys), Enum.max(zs)]
        ],
        note: "#{length(cols)} columns"
      }
    end)
  end

  defp bound_region(%{region_from: rf}, ctx) when is_binary(rf) do
    case get_in(ctx, [:bound, rf]) do
      %{"region" => %{"min" => [x0, z0], "max" => [x1, z1]}}
      when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) ->
        {[min(x0, x1), min(z0, z1)], [max(x0, x1), max(z0, z1)]}

      _ ->
        nil
    end
  end

  defp bound_region(_spec, _ctx), do: nil

  defp bound_or_known_prefab(ctx, profile) do
    bound = Map.get(ctx, :bound, %{}) || %{}

    from_bound =
      Enum.find_value(bound, fn
        {_slot, %{"definition" => id}} when is_binary(id) -> id
        {_slot, %{"definition_id" => id}} when is_binary(id) -> id
        _ -> nil
      end)

    from_bound || first_design_id(ctx, profile)
  end

  defp first_design_id(ctx, profile) do
    designs =
      case Map.get(ctx, :store) do
        %Store{boot: %{designs: list}} when is_list(list) and list != [] -> list
        _ -> Map.get(profile, :designs, []) || []
      end

    Enum.find_value(designs, fn
      id when is_binary(id) -> id
      %{definition_id: id} when is_binary(id) -> id
      %{"definition_id" => id} when is_binary(id) -> id
      %{id: id} when is_binary(id) -> id
      %{"id" => id} when is_binary(id) -> id
      _ -> nil
    end)
  end

  defp bound_or_default_tool(ctx, profile) do
    bound = Map.get(ctx, :bound, %{}) || %{}

    from_bound =
      Enum.find_value(bound, fn
        {_slot, %{"tool_id" => id}} when is_integer(id) -> id
        _ -> nil
      end)

    from_bound ||
      profile
      |> Map.get(:tools, %{})
      |> Map.keys()
      |> Enum.filter(&is_integer/1)
      |> Enum.sort()
      |> List.first()
  end

  # ---------------------------------------------------------------- 内部：路由、参数与移动 profile 解析

  defp resolve_via_router(profile, observe, store) do
    router = Map.get(profile, :router, WorldServer.Movement)

    scene_id =
      get_in(observe || %{}, [:self, :scene_id]) ||
        get_in(observe || %{}, ["self", "scene_id"]) ||
        Map.get(profile, :scene_id) ||
        case store do
          %Store{boot: %{scene_id: id}} when is_integer(id) -> id
          _ -> nil
        end

    if is_integer(scene_id) and is_atom(router) and Code.ensure_loaded?(router) and
         function_exported?(router, :route, 1) do
      try do
        case router.route(scene_id) do
          {:ok, %{world_ref: ref}} when not is_nil(ref) -> ref
          _ -> nil
        end
      rescue
        ArgumentError -> nil
      end
    else
      nil
    end
  end

  defp with_movement_profile(profile, observe) do
    if Map.has_key?(profile, :movement_profile) do
      profile
    else
      Map.put(profile, :movement_profile, movement_profile_from_observe(observe))
    end
  end

  defp movement_profile(profile) do
    case Map.get(profile, :movement_profile) do
      %{half_height: h, step_height: s, speed: v} = mp
      when is_number(h) and is_number(s) and is_number(v) and v > 0 ->
        mp

      _ ->
        @default_movement_profile
    end
  end

  defp movement_profile_from_observe(obs) when is_map(obs) do
    body = get_in(obs, [:self, :body]) || get_in(obs, ["self", "body"]) || %{}

    %{
      half_height:
        Map.get(body, :half_height_m) || Map.get(body, "half_height_m") ||
          @default_movement_profile.half_height,
      step_height:
        Map.get(body, :step_height_m) || Map.get(body, "step_height_m") ||
          @default_movement_profile.step_height,
      speed:
        Map.get(body, :walk_speed_m_s) || Map.get(body, "walk_speed_m_s") ||
          @default_movement_profile.speed,
      radius:
        Map.get(body, :radius_m) || Map.get(body, "radius_m") ||
          @default_movement_profile.radius
    }
  end

  defp movement_profile_from_observe(_), do: @default_movement_profile

  defp parse_catalog_kind("materials"), do: {:ok, :materials}
  defp parse_catalog_kind(:materials), do: {:ok, :materials}
  defp parse_catalog_kind("tools"), do: {:ok, :tools}
  defp parse_catalog_kind(:tools), do: {:ok, :tools}
  defp parse_catalog_kind("prefabs"), do: {:ok, :prefabs}
  defp parse_catalog_kind(:prefabs), do: {:ok, :prefabs}
  defp parse_catalog_kind("prefab"), do: {:ok, :prefab}
  defp parse_catalog_kind(:prefab), do: {:ok, :prefab}
  defp parse_catalog_kind(_), do: {:error, :invalid_catalog_kind}

  defp parse_catalog_definition(:prefab, def_val) do
    with {:ok, bytes, _hex} <- decode_definition_id(def_val), do: {:ok, bytes}
  end

  defp parse_catalog_definition(_other, _def_val), do: {:ok, nil}

  defp decode_definition_id(<<_::256>> = bytes),
    do: {:ok, bytes, Base.encode16(bytes, case: :lower)}

  defp decode_definition_id(str) when is_binary(str) do
    case Base.decode16(str, case: :mixed) do
      {:ok, <<_::256>> = bytes} -> {:ok, bytes, String.downcase(str)}
      _ -> {:error, :invalid_definition_id}
    end
  end

  defp decode_definition_id(_), do: {:error, :invalid_definition_id}

  defp parse_box3(args) do
    coords = for k <- ~w(x0 y0 z0 x1 y1 z1), do: arg(args, k)

    case coords do
      [x0, y0, z0, x1, y1, z1]
      when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
             is_integer(y1) and is_integer(z1) ->
        {:ok, {min(x0, x1), min(y0, y1), min(z0, z1), max(x0, x1), max(y0, y1), max(z0, z1)}}

      _ ->
        {:error, :invalid_box3}
    end
  end

  defp parse_box2(args) do
    coords = for k <- ~w(x0 z0 x1 z1), do: arg(args, k)

    case coords do
      [x0, z0, x1, z1]
      when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) ->
        {:ok, {min(x0, x1), min(z0, z1), max(x0, x1), max(z0, z1)}}

      _ ->
        {:error, :invalid_box2}
    end
  end

  defp arg(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp normalize_position({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {x, y, z}

  defp normalize_position([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
    do: {x, y, z}

  defp normalize_position(_), do: nil

  defp extract_observe_position(ctx) do
    obs = Map.get(ctx, :observe) || %{}

    (Map.get(obs, :position) || get_in(obs, [:self, :position]) ||
       get_in(obs, ["self", "position"]))
    |> normalize_position()
  end

  defp extract_observe_cid(ctx) do
    obs = Map.get(ctx, :observe) || %{}

    Map.get(obs, :cid) || get_in(obs, [:self, :entity_id]) || get_in(obs, ["self", "entity_id"])
  end
end
