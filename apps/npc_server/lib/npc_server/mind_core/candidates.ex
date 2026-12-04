defmodule NpcServer.MindCore.Candidates do
  @moduledoc """
  四层心智（MindCore）纯函数候选列举器（P-5 / P2-3 / P2-5）。

  根据 `Formats.way_slots/3` 产出的 `slot_spec` 与纯只读上下文 `ctx`，为全部规范语义类型（`Abilities.sem_types/0`
  与合成 `:region`）确定性地列举候选列表（截断上限 `8` 项，键 `v1..vN`）：
  - `:held_material`（修 P2-3）：进食方式（`eat`、含 `eat.$param` 的经验或 `edible_only: true`）严格过滤目录中
    `edible != nil` 的材料，绝不向进食槽提供石头或泥土；
  - `:site`（修 P2-5）：同时过滤他人持有的保护区（`inspect.protection`）与编辑盒（`edit_bounds`）外选址；
  - `:target_handle` / `:instance` / `:prefab` / `:tool`：直接读取 `inspect`、启动设计 + 运行时 `prefabs` 目录与
    `profile.tools` 工具带，彻底消除旧原型硬编码。
  """

  alias NpcServer.Abilities
  alias NpcServer.MindCore.{Formats, Store}

  @list_cap 8

  @type candidate :: %{key: String.t(), text: String.t(), args: map()}
  @type listing :: %{
          listed: [candidate()],
          total: non_neg_integer(),
          note: String.t() | nil,
          none_because: nil | :region_unknown | :none_listed
        }

  @doc "返回候选列表单次展示上限（#{@list_cap}）。"
  @spec list_cap() :: pos_integer()
  def list_cap, do: @list_cap

  @doc """
  按槽位规格 `slot_spec` 与纯上下文 `ctx` 确定性列举候选，返回 `%{listed, total, note, none_because}`。

  `:open` 恒返回 `listed: [], total: 0, none_because: nil`，以便 `Decide` 直接转入 `slot_open`。
  """
  @spec list(map(), map()) :: listing()
  def list(%{sem: sem} = spec, ctx) when is_map(ctx) do
    case sem do
      :open -> %{listed: [], total: 0, note: nil, none_because: nil}
      :text -> %{listed: [], total: 0, note: "Free text value.", none_because: nil}
      :region -> list_region(spec, ctx)
      :held_material -> list_held_material(spec, ctx)
      :site -> list_site(spec, ctx)
      :target_handle -> list_target_handle(spec, ctx)
      :instance -> list_instance(spec, ctx)
      :prefab -> list_prefab(spec, ctx)
      :tool -> list_tool(spec, ctx)
      :person -> list_person(spec, ctx)
      :spell -> list_spell(spec, ctx)
      :conversation -> list_conversation(spec, ctx)
      :place -> list_place(spec, ctx)
      :cell -> list_cell(spec, ctx)
      :region_cells -> list_region_cells(spec, ctx)
      :region_columns -> list_region_columns(spec, ctx)
      :source -> list_source(spec, ctx)
      :route -> list_route(spec, ctx)
      :quantity -> list_quantity(spec, ctx)
      :duration -> list_duration(spec, ctx)
      :count -> list_count(spec, ctx)
      :recipe_product -> list_recipe_product(spec, ctx)
      :material -> list_material(spec, ctx)
      :direction -> list_direction(spec, ctx)
      :attachment_slot -> list_attachment_slot(spec, ctx)
      :catalog_kind -> list_catalog_kind(spec, ctx)
      :op -> list_op(spec, ctx)
      _ -> %{listed: [], total: 0, note: nil, none_because: :none_listed}
    end
  end

  # ---------------------------------------------------------------- 合成区域槽与空间槽

  defp list_region(_spec, ctx) do
    store = Map.get(ctx, :store)
    tried = Map.get(ctx, :tried_regions, [])

    named =
      if match?(%Store{}, store) do
        store
        |> Store.named_regions()
        |> Map.values()
        |> Enum.sort_by(& &1.name)
        |> Enum.map(fn r ->
          %{name: r.name, min: to_int_pair(r.min), max: to_int_pair(r.max), note: r.note}
        end)
      else
        []
      end

    named_boxes = MapSet.new(named, fn r -> {r.min, r.max} end)

    queried =
      if match?(%Store{}, store) do
        store.regions_queried
        |> Enum.reverse()
        |> Enum.map(fn r ->
          min_p = to_int_pair(r.min)
          max_p = to_int_pair(r.max)
          %{name: "queried #{format_box2(min_p, max_p)}", min: min_p, max: max_p, note: ""}
        end)
        |> Enum.uniq_by(&{&1.min, &1.max})
        |> Enum.reject(&MapSet.member?(named_boxes, {&1.min, &1.max}))
      else
        []
      end

    items =
      (named ++ queried)
      |> Enum.reject(&region_tried?(&1, tried))
      |> Enum.map(fn r ->
        note_part = if r.note != "", do: " — #{r.note}", else: ""

        %{
          text: "#{r.name} #{format_box2(r.min, r.max)}#{note_part}",
          args: %{"region" => %{"name" => r.name, "min" => r.min, "max" => r.max}}
        }
      end)

    pack(items, "No untried regions known.")
  end

  defp list_site(spec, ctx) do
    with {:ok, region_filter} <- fetch_region_filter(spec, ctx) do
      sites = Map.get(ctx, :sites, [])
      inspect_data = Map.get(ctx, :inspect, %{}) || %{}
      protections = get_field(inspect_data, :protection, []) || []
      edit_bounds = Map.get(ctx, :edit_bounds)
      self_cid = self_cid(ctx)
      self_pos = observe_position(ctx)

      items =
        sites
        |> Enum.filter(fn site ->
          site_in_region?(site, region_filter) and
            not site_protected_by_other?(site, protections, self_cid) and
            site_within_edit_bounds?(site, edit_bounds)
        end)
        |> Enum.sort_by(fn site ->
          anchor = site_anchor_micro(site)
          dist = distance_from_micro(anchor, self_pos)
          {dist, anchor, get_field(site, :orientation, 0)}
        end)
        |> Enum.map(fn site ->
          anchor = site_anchor_micro(site)
          ori = get_field(site, :orientation, 0)
          stand_x = get_field(site, :stand_x)
          stand_z = get_field(site, :stand_z)

          args = build_site_args(spec, anchor, ori, stand_x, stand_z)

          stand_desc =
            if is_number(stand_x) and is_number(stand_z),
              do: ", stand=(#{stand_x}, #{stand_z})",
              else: ""

          %{
            text: "anchor=#{inspect(anchor)} ori=#{ori}#{stand_desc}",
            args: args
          }
        end)

      pack(items, "No valid build sites available.")
    end
  end

  defp list_source(spec, ctx) do
    with {:ok, region_filter} <- fetch_region_filter(spec, ctx) do
      store = Map.get(ctx, :store)
      materials = material_names(ctx)

      noted =
        if match?(%Store{}, store) do
          store
          |> Store.named_sources()
          |> Map.values()
          |> Enum.sort_by(& &1.name)
          |> Enum.map(fn s ->
            %{name: s.name, box: s.box, material: s.material, note: Map.get(s, :note, "")}
          end)
        else
          []
        end

      extra =
        ctx
        |> Map.get(:sources, [])
        |> Enum.map(fn s ->
          %{
            name: get_field(s, :name, "source"),
            box: get_field(s, :box),
            material: get_field(s, :material),
            note: get_field(s, :note, "")
          }
        end)

      items =
        (noted ++ extra)
        |> Enum.filter(fn s ->
          is_list(s.box) and is_integer(s.material) and source_in_region?(s.box, region_filter)
        end)
        |> Enum.uniq_by(&{&1.box, &1.material})
        |> Enum.map(fn s ->
          mat_name = Map.get(materials, s.material, "mat##{s.material}")
          box_p = Map.get(spec.fields, :box, "box")
          mat_p = Map.get(spec.fields, :material, "material")
          note_part = if s.note != "", do: " (#{s.note})", else: ""

          %{
            text: "#{s.name}: #{mat_name} (#{s.material}) at #{inspect(s.box)}#{note_part}",
            args: %{box_p => s.box, mat_p => s.material}
          }
        end)

      pack(items, "No matching material sources in region.")
    end
  end

  defp list_route(spec, ctx) do
    with {:ok, _region_filter} <- fetch_region_filter(spec, ctx) do
      param_name = single_param(spec)
      routes = Map.get(ctx, :routes, [])

      items =
        routes
        |> Enum.map(fn route ->
          kind = get_field(route, :kind, :walk)
          calls = route |> get_field(:calls, []) |> Enum.map(&stringify_map/1)
          moves = get_field(route, :moves, length(calls))
          est = get_field(route, :estimated_seconds, 0.0)
          est_str = Float.round(est * 1.0, 1)

          %{
            text: "#{kind} route: #{moves} moves, #{length(calls)} calls (~#{est_str}s)",
            args: %{param_name => calls}
          }
        end)

      pack(items, "No route available for chosen region.")
    end
  end

  # ---------------------------------------------------------------- 背包、目录与角色能力槽

  defp list_held_material(spec, ctx) do
    param_name = single_param(spec)
    materials = Map.get(ctx, :materials, [])
    names = material_names(ctx)
    edible_only? = edible_only_slot?(spec, ctx)

    edible_ids =
      materials
      |> Enum.filter(&(get_field(&1, :edible) != nil))
      |> MapSet.new(&get_field(&1, :material))

    items =
      ctx
      |> observe_balances()
      |> Enum.filter(fn {_id, bal, _cost} -> bal > 0 end)
      |> Enum.filter(fn {id, _bal, _cost} ->
        not edible_only? or MapSet.member?(edible_ids, id)
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {id, bal, cost} ->
        name = Map.get(names, id, "material##{id}")
        cost_str = if is_integer(cost) and cost > 0, do: " (cost #{cost}/unit)", else: ""

        %{
          text: "#{name} (id=#{id}): balance #{bal}#{cost_str}",
          args: %{param_name => id}
        }
      end)

    empty_note =
      if edible_only?,
        do: "No edible material carried in balances.",
        else: "No non-zero material balances."

    pack(items, empty_note)
  end

  defp list_target_handle(spec, ctx) do
    param_name = single_param(spec)
    inspect_data = Map.get(ctx, :inspect, %{}) || %{}
    self_pos = observe_position(ctx)
    allowed_g = allowed_target_granularities(ctx)
    names = material_names(ctx)

    raw_rows =
      (get_field(inspect_data, :cells, []) || []) ++
        (get_field(inspect_data, :attachments, []) || []) ++
        (get_field(inspect_data, :components, []) || [])

    items =
      raw_rows
      |> Enum.flat_map(fn row ->
        case normalize_target_handle(get_field(row, :target)) do
          nil ->
            []

          handle ->
            g = handle["granularity"]

            if allowed_g == nil or g in allowed_g do
              [{row, handle}]
            else
              []
            end
        end
      end)
      |> Enum.uniq_by(fn {_row, h} ->
        {h["granularity"], h["micro"], h["owner"], h["incarnation"]}
      end)
      |> Enum.sort_by(fn {_row, h} ->
        {distance_from_micro(h["micro"], self_pos), h["granularity"], h["micro"], h["owner"]}
      end)
      |> Enum.map(fn {row, h} ->
        mat_id = h["material"]
        mat_name = Map.get(names, mat_id, "mat##{mat_id}")
        kind_tag = target_kind_label(h["granularity"], row)

        %{
          text: "#{kind_tag} #{mat_name} (g=#{h["granularity"]}, micro=#{inspect(h["micro"])})",
          args: %{param_name => h}
        }
      end)

    pack(items, "No matching nearby targets in inspect.")
  end

  defp list_instance(spec, ctx) do
    param_name = single_param(spec)
    inspect_data = Map.get(ctx, :inspect, %{}) || %{}
    names = material_names(ctx)

    if spec.slot == "semblance" do
      semblances = get_field(inspect_data, :semblances, []) || []

      items =
        semblances
        |> Enum.flat_map(fn s ->
          case to_int_pair(get_field(s, :id)) do
            [seq, n] ->
              caster = get_field(s, :caster)

              [
                %{
                  text: "semblance [#{seq}, #{n}] (caster=#{inspect(caster)})",
                  args: %{param_name => [seq, n]}
                }
              ]

            _ ->
              []
          end
        end)
        |> Enum.uniq_by(& &1.args[param_name])

      pack(items, "No active semblances in inspect.")
    else
      components = get_field(inspect_data, :components, []) || []

      items =
        components
        |> Enum.flat_map(fn comp ->
          case to_int_pair(get_field(comp, :instance)) do
            [birth, occ] ->
              mat_id = get_field(comp, :material)
              mat_name = Map.get(names, mat_id, "mat##{mat_id}")

              [
                %{
                  sort_key: [birth, occ],
                  text: "instance [#{birth}, #{occ}] (#{mat_name})",
                  args: %{param_name => [birth, occ]}
                }
              ]

            _ ->
              []
          end
        end)
        |> Enum.uniq_by(& &1.sort_key)
        |> Enum.sort_by(& &1.sort_key)
        |> Enum.map(&Map.delete(&1, :sort_key))

      pack(items, "No prefab instances in inspect.")
    end
  end

  defp list_prefab(spec, ctx) do
    param_name = single_param(spec)
    store = Map.get(ctx, :store)

    boot_designs =
      case store do
        %Store{boot: %{designs: designs}} when is_list(designs) -> designs
        _ -> []
      end

    runtime_prefabs = Map.get(ctx, :prefabs, []) || []

    entries =
      (boot_designs ++ runtime_prefabs)
      |> Enum.flat_map(&normalize_prefab_entry/1)
      |> Enum.reduce({[], MapSet.new()}, fn entry, {acc, seen} ->
        if MapSet.member?(seen, entry.id) do
          {acc, seen}
        else
          {acc ++ [entry], MapSet.put(seen, entry.id)}
        end
      end)
      |> elem(0)

    items =
      Enum.map(entries, fn e ->
        short_id = String.slice(e.id, 0, 12)
        label = if e.name != "", do: "#{e.name} (#{short_id}…)", else: "#{short_id}…"
        %{text: label, args: %{param_name => e.id}}
      end)

    pack(items, "No prefab definitions known.")
  end

  defp list_tool(spec, ctx) do
    param_name = single_param(spec)
    tools = ctx |> Map.get(:profile, %{}) |> Map.get(:tools, %{})

    items =
      tools
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {tool_id, label} ->
        %{
          text: "tool #{tool_id} (#{label})",
          args: %{param_name => tool_id}
        }
      end)

    pack(items, "No tools in belt.")
  end

  defp list_person(spec, ctx) do
    self_cid = self_cid(ctx)
    self_pos = observe_position(ctx)

    items =
      ctx
      |> observe_people()
      |> Enum.reject(fn p -> self_cid != nil and p.entity_id == self_cid end)
      |> Enum.sort_by(fn p -> {distance_3d(p.position, self_pos), p.entity_id} end)
      |> Enum.map(fn p ->
        dist = distance_3d(p.position, self_pos)
        dist_str = if is_number(dist), do: " #{Float.round(dist * 1.0, 1)}m", else: ""
        name = if p.name in [nil, ""], do: "actor #{p.entity_id}", else: p.name

        args = build_person_args(spec, p)

        %{
          text: "#{name} (id=#{p.entity_id}, epoch=#{p.entity_epoch}, #{p.relation}#{dist_str})",
          args: args
        }
      end)

    pack(items, "No other people nearby.")
  end

  defp list_spell(spec, ctx) do
    param_name = single_param(spec)
    spells = ctx |> Map.get(:profile, %{}) |> Map.get(:spells, %{})

    items =
      spells
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(fn spell_name ->
        %{text: "spell #{spell_name}", args: %{param_name => spell_name}}
      end)

    pack(items, "No spells prepared.")
  end

  defp list_conversation(spec, ctx) do
    param_name = single_param(spec)
    dialogue = observe_dialogue(ctx)

    items =
      dialogue
      |> Enum.reverse()
      |> Enum.filter(fn msg ->
        cid = get_field(msg, :conversation_id)
        is_integer(cid) and cid > 0
      end)
      |> Enum.uniq_by(&get_field(&1, :conversation_id))
      |> Enum.map(fn msg ->
        cid = get_field(msg, :conversation_id)
        speaker = get_field(msg, :speaker_name) || "actor #{get_field(msg, :speaker_id)}"
        snippet = msg |> get_field(:text, "") |> String.slice(0, 48)

        %{
          text: "conversation #{cid} with #{speaker}: \"#{snippet}\"",
          args: %{param_name => cid}
        }
      end)

    pack(items, "No active conversations.")
  end

  # ---------------------------------------------------------------- 通用坐标、标量与枚举槽

  defp list_place(spec, ctx) do
    store = Map.get(ctx, :store)
    self_pos = observe_position(ctx)

    region_centers =
      if match?(%Store{}, store) do
        store
        |> Store.named_regions()
        |> Map.values()
        |> Enum.sort_by(& &1.name)
        |> Enum.map(fn r ->
          [x0, z0] = to_int_pair(r.min)
          [x1, z1] = to_int_pair(r.max)
          cx = (x0 + x1) / 2.0
          cz = (z0 + z1) / 2.0
          {"center of #{r.name} (#{cx}, #{cz})", cx, cz, nil}
        end)
      else
        []
      end

    here =
      case self_pos do
        {px, py, pz} ->
          [{"here (#{Float.round(px * 1.0, 1)}, #{Float.round(pz * 1.0, 1)})", px, pz, floor(py)}]

        _ ->
          []
      end

    items =
      (region_centers ++ here)
      |> Enum.map(fn {label, x, z, y} ->
        %{text: label, args: build_place_args(spec, x, z, y)}
      end)

    pack(items, "No known places.")
  end

  defp list_cell(spec, ctx) do
    inspect_data = Map.get(ctx, :inspect, %{}) || %{}
    self_pos = observe_position(ctx)

    inspect_cells =
      (get_field(inspect_data, :cells, []) || [])
      |> Enum.flat_map(fn row ->
        case to_int_triple(get_field(row, :micro)) do
          [mx, my, mz] ->
            [cx, cy, cz] = [
              Integer.floor_div(mx, 8),
              Integer.floor_div(my, 8),
              Integer.floor_div(mz, 8)
            ]

            [{"cell (#{cx}, #{cy}, #{cz}) mat=#{get_field(row, :material)}", cx, cy, cz}]

          _ ->
            []
        end
      end)

    foot_cell =
      case self_pos do
        {px, py, pz} ->
          [cx, cy, cz] = [floor(px), floor(py), floor(pz)]
          [{"current cell (#{cx}, #{cy}, #{cz})", cx, cy, cz}]

        _ ->
          []
      end

    items =
      (inspect_cells ++ foot_cell)
      |> Enum.uniq_by(fn {_, x, y, z} -> {x, y, z} end)
      |> Enum.map(fn {label, x, y, z} ->
        %{text: label, args: build_cell_args(spec, x, y, z)}
      end)

    pack(items, "No candidate cells.")
  end

  defp list_region_cells(spec, ctx) do
    store = Map.get(ctx, :store)
    self_pos = observe_position(ctx)

    base_y =
      case self_pos do
        {_, py, _} -> floor(py)
        _ -> 64
      end

    from_regions =
      if match?(%Store{}, store) do
        store
        |> Store.named_regions()
        |> Map.values()
        |> Enum.sort_by(& &1.name)
        |> Enum.map(fn r ->
          [x0, z0] = to_int_pair(r.min)
          [x1, z1] = to_int_pair(r.max)
          cx = div(x0 + x1, 2)
          cz = div(z0 + z1, 2)
          {r.name, {cx - 2, base_y - 1, cz - 2}, {cx + 2, base_y + 2, cz + 2}}
        end)
      else
        []
      end

    around_self =
      case self_pos do
        {px, py, pz} ->
          {cx, cy, cz} = {floor(px), floor(py), floor(pz)}
          [{"around me", {cx - 2, cy - 1, cz - 2}, {cx + 2, cy + 2, cz + 2}}]

        _ ->
          []
      end

    items =
      (around_self ++ from_regions)
      |> Enum.map(fn {name, {x0, y0, z0}, {x1, y1, z1}} ->
        args = build_region_cells_args(spec, x0, y0, z0, x1, y1, z1)
        %{text: "#{name} (#{x0},#{y0},#{z0})-(#{x1},#{y1},#{z1})", args: args}
      end)

    pack(items, "No 3D cell region candidates.")
  end

  defp list_region_columns(spec, ctx) do
    store = Map.get(ctx, :store)
    self_pos = observe_position(ctx)

    named =
      if match?(%Store{}, store) do
        store
        |> Store.named_regions()
        |> Map.values()
        |> Enum.sort_by(& &1.name)
        |> Enum.map(fn r ->
          [x0, z0] = to_int_pair(r.min)
          [x1, z1] = to_int_pair(r.max)
          {r.name, x0, z0, x1, z1}
        end)
      else
        []
      end

    around_self =
      case self_pos do
        {px, _py, pz} ->
          {cx, cz} = {floor(px), floor(pz)}
          [{"around me", cx - 4, cz - 4, cx + 4, cz + 4}]

        _ ->
          []
      end

    items =
      (named ++ around_self)
      |> Enum.map(fn {name, x0, z0, x1, z1} ->
        args = build_region_columns_args(spec, x0, z0, x1, z1)
        %{text: "#{name} (#{x0},#{z0})-(#{x1},#{z1})", args: args}
      end)

    pack(items, "No column region candidates.")
  end

  defp list_quantity(spec, _ctx) do
    param_name = single_param(spec)

    items =
      Enum.map([1, 4, 8, 16, 32, 64], fn q ->
        %{text: "#{q} units", args: %{param_name => q}}
      end)

    pack(items)
  end

  defp list_duration(spec, ctx) do
    param_name = single_param(spec)
    {min_bound, max_bound} = duration_schema_bounds(param_name, ctx)
    max_window = max_window_seconds(ctx)

    upper =
      case {max_bound, max_window} do
        {b, w} when is_integer(b) and is_integer(w) and w > 0 -> min(b, w)
        {b, _} when is_integer(b) -> b
        {_, w} when is_integer(w) and w > 0 -> w
        _ -> nil
      end

    base = [30, 60, 180, 300, 600, 1800]

    filtered =
      Enum.filter(base, fn s ->
        (not is_integer(min_bound) or s >= min_bound) and
          (not is_integer(upper) or s <= upper)
      end)

    vals =
      cond do
        filtered != [] ->
          filtered

        is_integer(upper) and upper > 0 and (not is_integer(min_bound) or upper >= min_bound) ->
          [upper]

        is_integer(min_bound) and min_bound > 0 and (upper == nil or min_bound <= upper) ->
          [min_bound]

        true ->
          []
      end

    items =
      Enum.map(vals, fn s ->
        %{text: "#{s} game seconds", args: %{param_name => s}}
      end)

    pack(items, "No duration fits the allowed bounds.")
  end

  # 从方式参数 schema 读出时长上下界（如 daydream_or_rest 的 60..1800 秒），避免候选列举越界。
  defp duration_schema_bounds(param_name, %{store: %Store{} = store, way: way} = ctx)
       when is_binary(way) do
    profile = Map.get(ctx, :profile, %{})

    case Formats.way_param_schemas(store, way, profile) do
      %{^param_name => schema} when is_map(schema) ->
        min_v = Map.get(schema, "minimum") || Map.get(schema, :minimum)
        max_v = Map.get(schema, "maximum") || Map.get(schema, :maximum)
        {if(is_integer(min_v), do: min_v), if(is_integer(max_v), do: max_v)}

      _ ->
        {nil, nil}
    end
  end

  defp duration_schema_bounds(_param_name, _ctx), do: {nil, nil}

  defp list_count(spec, _ctx) do
    param_name = single_param(spec)

    items =
      Enum.map([1, 2, 3, 5, 10], fn c ->
        %{text: "#{c} times", args: %{param_name => c}}
      end)

    pack(items)
  end

  defp list_recipe_product(spec, ctx) do
    param_name = single_param(spec)
    materials = Map.get(ctx, :materials, [])

    items =
      materials
      |> Enum.filter(&(get_field(&1, :recipe) != nil))
      |> Enum.sort_by(&get_field(&1, :material))
      |> Enum.map(fn m ->
        id = get_field(m, :material)
        name = get_field(m, :name, "mat##{id}")
        %{text: "#{name} (id=#{id}, craftable)", args: %{param_name => id}}
      end)

    pack(items, "No craftable recipe products in catalog.")
  end

  defp list_material(spec, ctx) do
    param_name = single_param(spec)
    materials = Map.get(ctx, :materials, [])

    items =
      materials
      |> Enum.sort_by(&get_field(&1, :material))
      |> Enum.map(fn m ->
        id = get_field(m, :material)
        name = get_field(m, :name, "mat##{id}")
        %{text: "#{name} (id=#{id})", args: %{param_name => id}}
      end)

    pack(items, "No materials in catalog.")
  end

  defp list_direction(spec, _ctx) do
    param_name = single_param(spec)

    dirs = [
      {"+X east [1, 0, 0]", [1, 0, 0]},
      {"-X west [-1, 0, 0]", [-1, 0, 0]},
      {"+Z south [0, 0, 1]", [0, 0, 1]},
      {"-Z north [0, 0, -1]", [0, 0, -1]},
      {"+Y up [0, 1, 0]", [0, 1, 0]},
      {"-Y down [0, -1, 0]", [0, -1, 0]}
    ]

    items = Enum.map(dirs, fn {label, vec} -> %{text: label, args: %{param_name => vec}} end)
    pack(items)
  end

  defp list_attachment_slot(spec, ctx) do
    slots = Map.get(ctx, :attachment_slots, [])

    items =
      Enum.map(slots, fn s ->
        kind = get_field(s, :kind, "face")
        axis = get_field(s, :axis, "y")
        size = get_field(s, :size, 8)
        x = get_field(s, :x, 0)
        y = get_field(s, :y, 0)
        z = get_field(s, :z, 0)

        args =
          spec.fields
          |> Enum.reduce(%{}, fn
            {:kind, p}, acc -> Map.put(acc, p, kind)
            {:axis, p}, acc -> Map.put(acc, p, axis)
            {:size, p}, acc -> Map.put(acc, p, size)
            {:x, p}, acc -> Map.put(acc, p, x)
            {:y, p}, acc -> Map.put(acc, p, y)
            {:z, p}, acc -> Map.put(acc, p, z)
            _, acc -> acc
          end)

        %{text: "#{kind} axis=#{axis} size=#{size} at (#{x},#{y},#{z})", args: args}
      end)

    pack(items, "No attachment slots available.")
  end

  defp list_catalog_kind(spec, _ctx) do
    param_name = single_param(spec)

    items =
      Enum.map(["materials", "tools", "prefabs", "prefab"], fn k ->
        %{text: "catalog: #{k}", args: %{param_name => k}}
      end)

    pack(items)
  end

  defp list_op(spec, _ctx) do
    param_name = single_param(spec)

    items =
      Enum.map(["place", "remove", "replace"], fn op ->
        %{text: "op: #{op}", args: %{param_name => op}}
      end)

    pack(items)
  end

  # ---------------------------------------------------------------- 内部：包装与判定辅助

  defp pack(items, empty_note \\ nil)

  defp pack([], empty_note),
    do: %{listed: [], total: 0, note: empty_note, none_because: :none_listed}

  defp pack(items, _empty_note) do
    total = length(items)

    listed =
      items
      |> Enum.take(@list_cap)
      |> Enum.with_index(1)
      |> Enum.map(fn {item, idx} ->
        %{key: "v#{idx}", text: item.text, args: item.args}
      end)

    note = if total > @list_cap, do: "Showing #{@list_cap} of #{total} candidates.", else: nil
    %{listed: listed, total: total, note: note, none_because: nil}
  end

  defp fetch_region_filter(%{region_from: nil}, _ctx), do: {:ok, nil}

  defp fetch_region_filter(%{region_from: rf}, ctx) do
    bound = Map.get(ctx, :bound, %{})

    case Map.fetch(bound, rf) do
      :error ->
        {:error, :region_unknown}

      {:ok, %{"region" => nil}} ->
        {:ok, nil}

      {:ok, %{"region" => %{"min" => min_p, "max" => max_p}}} ->
        {:ok, {to_int_pair(min_p), to_int_pair(max_p)}}

      {:ok, _} ->
        {:ok, nil}
    end
    |> case do
      {:ok, filter} ->
        {:ok, filter}

      {:error, :region_unknown} ->
        %{listed: [], total: 0, note: "Region not yet chosen.", none_because: :region_unknown}
    end
  end

  # P2-3 核心判定：显式标记、直接原子 eat，或经验步骤中把本槽参数送给 eat.material。
  defp edible_only_slot?(spec, ctx) do
    way = Map.get(ctx, :way)
    store = Map.get(ctx, :store)

    cond do
      Map.get(ctx, :edible_only, false) == true ->
        true

      way == "eat" ->
        true

      match?(%Store{}, store) and is_binary(way) ->
        case Map.get(store.experiences, way) do
          %{steps: steps} -> steps_use_eat_param?(steps, MapSet.new(spec.params))
          _ -> false
        end

      true ->
        false
    end
  end

  defp steps_use_eat_param?(
         %{"atom" => "eat", "args" => %{"material" => %{"$param" => p}}},
         params
       ),
       do: MapSet.member?(params, p)

  defp steps_use_eat_param?(%{"do_in_order" => list}, params) when is_list(list),
    do: Enum.any?(list, &steps_use_eat_param?(&1, params))

  defp steps_use_eat_param?(%{"try_in_order" => list}, params) when is_list(list),
    do: Enum.any?(list, &steps_use_eat_param?(&1, params))

  defp steps_use_eat_param?(%{"repeat" => %{"body" => body}}, params),
    do: steps_use_eat_param?(body, params)

  defp steps_use_eat_param?(_, _), do: false

  # P2-5 核心过滤：选址区域、他人保护区与编辑盒校验。
  defp site_in_region?(_site, nil), do: true

  defp site_in_region?(site, {[rx0, rz0], [rx1, rz1]}) do
    [ax, _ay, az] = site_anchor_macro(site)
    ax in rx0..rx1 and az in rz0..rz1
  end

  defp site_protected_by_other?(site, protections, self_cid) do
    cells = site_macro_cells(site)

    Enum.any?(protections, fn prot ->
      holder = get_field(prot, :holder)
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

  defp cell_in_protection?({x, y, z}, prot) do
    min_v = get_field(prot, :min)
    max_v = get_field(prot, :max)

    case {to_int_coords(min_v), to_int_coords(max_v)} do
      {[x0, z0], [x1, z1]} ->
        x in x0..x1 and z in z0..z1

      {[x0, y0, z0], [x1, y1, z1]} ->
        x in x0..x1 and y in y0..y1 and z in z0..z1

      _ ->
        false
    end
  end

  defp site_within_edit_bounds?(_site, nil), do: true

  defp site_within_edit_bounds?(site, bounds) do
    min_v = get_field(bounds, :min)
    max_v = get_field(bounds, :max)

    case {to_int_coords(min_v), to_int_coords(max_v)} do
      {[x0, y0, z0], [x1, y1, z1]} ->
        Enum.all?(site_macro_cells(site), fn {x, y, z} ->
          x in x0..x1 and y in y0..y1 and z in z0..z1
        end)

      {[x0, z0], [x1, z1]} ->
        Enum.all?(site_macro_cells(site), fn {x, _y, z} ->
          x in x0..x1 and z in z0..z1
        end)

      _ ->
        true
    end
  end

  defp site_anchor_micro(site) do
    case get_field(site, :anchor_micro) do
      nil ->
        [get_field(site, :x, 0), get_field(site, :y, 0), get_field(site, :z, 0)]

      val ->
        to_int_triple(val) || [0, 0, 0]
    end
  end

  defp site_anchor_macro(site) do
    [mx, my, mz] = site_anchor_micro(site)
    [Integer.floor_div(mx, 8), Integer.floor_div(my, 8), Integer.floor_div(mz, 8)]
  end

  defp site_macro_cells(site) do
    cond do
      is_list(get_field(site, :footprint_cells)) and get_field(site, :footprint_cells) != [] ->
        Enum.map(get_field(site, :footprint_cells), fn c ->
          [x, y, z] = to_int_triple(c)
          {x, y, z}
        end)

      is_list(get_field(site, :bounds_micro)) and length(get_field(site, :bounds_micro)) == 2 ->
        [lo, hi] = get_field(site, :bounds_micro)
        [x0, y0, z0] = to_int_triple(lo)
        [x1, y1, z1] = to_int_triple(hi)

        [
          {Integer.floor_div(x0, 8), Integer.floor_div(y0, 8), Integer.floor_div(z0, 8)},
          {Integer.floor_div(max(x0, x1 - 1), 8), Integer.floor_div(max(y0, y1 - 1), 8),
           Integer.floor_div(max(z0, z1 - 1), 8)}
        ]

      true ->
        [ax, ay, az] = site_anchor_macro(site)
        [{ax, ay, az}]
    end
  end

  defp build_site_args(spec, [ax, ay, az] = anchor, ori, stand_x, stand_z) do
    Enum.reduce(spec.fields, %{}, fn
      {:anchor_micro, p}, acc -> Map.put(acc, p, anchor)
      {:orientation, p}, acc -> Map.put(acc, p, ori)
      {:stand_x, p}, acc -> Map.put(acc, p, stand_x)
      {:stand_z, p}, acc -> Map.put(acc, p, stand_z)
      {:x, p}, acc -> Map.put(acc, p, ax)
      {:y, p}, acc -> Map.put(acc, p, ay)
      {:z, p}, acc -> Map.put(acc, p, az)
      _, acc -> acc
    end)
  end

  defp source_in_region?(_box, nil), do: true

  defp source_in_region?([[x0, _y0, z0], [x1, _y1, z1]], {[rx0, rz0], [rx1, rz1]}) do
    x1 >= rx0 and x0 <= rx1 and z1 >= rz0 and z0 <= rz1
  end

  defp source_in_region?(_, _), do: false

  defp region_tried?(region, tried) when is_list(tried) do
    Enum.any?(tried, fn item ->
      cond do
        is_binary(item) ->
          item == region.name

        is_map(item) ->
          r = Map.get(item, "region") || Map.get(item, :region) || item
          name = get_field(r, :name)
          min_p = to_int_pair(get_field(r, :min))
          max_p = to_int_pair(get_field(r, :max))

          (is_binary(name) and name == region.name) or
            (min_p == region.min and max_p == region.max)

        true ->
          false
      end
    end)
  end

  defp region_tried?(_, _), do: false

  defp allowed_target_granularities(ctx) do
    way = Map.get(ctx, :way)
    profile = Map.get(ctx, :profile, %{})

    if is_binary(way) do
      case Enum.find(Abilities.entries(profile), &(&1.name == way)) do
        %{params: fields} when is_list(fields) ->
          case Keyword.get(fields, :target) do
            {:map, t_fields} ->
              case Keyword.get(t_fields, :granularity) do
                {:enum, list} when is_list(list) -> list
                _ -> nil
              end

            _ ->
              nil
          end

        _ ->
          nil
      end
    end
  end

  defp normalize_target_handle(nil), do: nil

  defp normalize_target_handle(h) when is_map(h) do
    g = get_field(h, :granularity)
    micro = to_int_triple(get_field(h, :micro))
    inc = get_field(h, :incarnation)
    owner = to_int_pair(get_field(h, :owner))
    mat = get_field(h, :material)
    dir = normalize_vec3(get_field(h, :direction))

    if is_integer(g) and is_list(micro) and is_integer(inc) and is_list(owner) and is_integer(mat) do
      %{
        "granularity" => g,
        "micro" => micro,
        "incarnation" => inc,
        "owner" => owner,
        "material" => mat,
        "direction" => dir
      }
    else
      nil
    end
  end

  defp normalize_target_handle(_), do: nil

  defp target_kind_label(3, row),
    do: "attachment #{get_field(row, :kind, "face")}/#{get_field(row, :axis, "y")}"

  defp target_kind_label(2, _row), do: "component"
  defp target_kind_label(1, _row), do: "micro cell"
  defp target_kind_label(0, _row), do: "cell"
  defp target_kind_label(g, _row), do: "target(g=#{g})"

  defp normalize_prefab_entry(id) when is_binary(id), do: [%{id: id, name: ""}]

  defp normalize_prefab_entry(entry) when is_map(entry) do
    id = get_field(entry, :definition_id) || get_field(entry, :id)
    name = get_field(entry, :name, "")

    if is_binary(id), do: [%{id: id, name: to_string(name || "")}], else: []
  end

  defp normalize_prefab_entry(_), do: []

  defp observe_balances(ctx) do
    raw = ctx |> Map.get(:observe, %{}) |> get_field(:balances, [])

    cond do
      is_list(raw) ->
        Enum.flat_map(raw, fn row ->
          id = get_field(row, :material)
          bal = get_field(row, :balance, 0)
          cost = get_field(row, :cost, 0)
          if is_integer(id) and is_number(bal), do: [{id, bal, cost}], else: []
        end)

      is_map(raw) ->
        Enum.flat_map(raw, fn {k, v} ->
          id = if is_integer(k), do: k, else: parse_int(k)
          if is_integer(id) and is_number(v), do: [{id, v, 0}], else: []
        end)

      true ->
        []
    end
  end

  defp observe_people(ctx) do
    obs = Map.get(ctx, :observe, %{}) || %{}
    raw = get_field(obs, :people) || get_field(obs, :entities) || []

    list =
      cond do
        is_list(raw) ->
          raw

        is_map(raw) ->
          Enum.map(raw, fn {id, e} -> Map.put_new(e, :entity_id, id) end)

        true ->
          []
      end

    Enum.flat_map(list, fn p ->
      id = get_field(p, :entity_id)

      if is_integer(id) do
        [
          %{
            entity_id: id,
            entity_epoch: get_field(p, :entity_epoch, 0),
            name: get_field(p, :name),
            relation: get_field(p, :relation, :neutral),
            position: normalize_pos_tuple(get_field(p, :position))
          }
        ]
      else
        []
      end
    end)
  end

  defp observe_dialogue(ctx) do
    obs = Map.get(ctx, :observe, %{}) || %{}
    get_field(obs, :dialogue) || get_field(obs, :heard) || []
  end

  defp observe_position(ctx) do
    obs = Map.get(ctx, :observe, %{}) || %{}

    pos =
      get_field(obs, :position) || get_in(obs, [:self, :position]) ||
        get_in(obs, ["self", "position"])

    normalize_pos_tuple(pos)
  end

  defp self_cid(ctx) do
    obs = Map.get(ctx, :observe, %{}) || %{}

    Map.get(ctx, :cid) ||
      Map.get(ctx, :self_cid) ||
      get_field(obs, :cid) ||
      get_field(obs, :entity_id) ||
      get_in(obs, [:self, :entity_id]) ||
      get_in(obs, ["self", "entity_id"])
  end

  defp build_person_args(spec, p) do
    if map_size(spec.fields) == 1 and Map.has_key?(spec.fields, single_param(spec)) do
      %{single_param(spec) => p.entity_id}
    else
      Enum.reduce(spec.fields, %{}, fn
        {:entity_id, param}, acc -> Map.put(acc, param, p.entity_id)
        {:entity_epoch, param}, acc -> Map.put(acc, param, p.entity_epoch)
        {:target_id, param}, acc -> Map.put(acc, param, p.entity_id)
        _, acc -> acc
      end)
    end
  end

  defp build_place_args(spec, x, z, y) do
    Enum.reduce(spec.fields, %{}, fn
      {:x, p}, acc -> Map.put(acc, p, x)
      {:z, p}, acc -> Map.put(acc, p, z)
      {:y, p}, acc -> Map.put(acc, p, y)
      _, acc -> acc
    end)
  end

  defp build_cell_args(spec, x, y, z) do
    if spec.params == ["y"] do
      %{"y" => y}
    else
      Enum.reduce(spec.fields, %{}, fn
        {:x, p}, acc -> Map.put(acc, p, x)
        {:y, p}, acc -> Map.put(acc, p, y)
        {:z, p}, acc -> Map.put(acc, p, z)
        _, acc -> acc
      end)
    end
  end

  defp build_region_cells_args(spec, x0, y0, z0, x1, y1, z1) do
    Enum.reduce(spec.fields, %{}, fn
      {:x0, p}, acc -> Map.put(acc, p, x0)
      {:y0, p}, acc -> Map.put(acc, p, y0)
      {:z0, p}, acc -> Map.put(acc, p, z0)
      {:x1, p}, acc -> Map.put(acc, p, x1)
      {:y1, p}, acc -> Map.put(acc, p, y1)
      {:z1, p}, acc -> Map.put(acc, p, z1)
      {:min, p}, acc -> Map.put(acc, p, [x0, y0, z0])
      {:max, p}, acc -> Map.put(acc, p, [x1, y1, z1])
      _, acc -> acc
    end)
  end

  defp build_region_columns_args(spec, x0, z0, x1, z1) do
    Enum.reduce(spec.fields, %{}, fn
      {:x0, p}, acc -> Map.put(acc, p, x0)
      {:z0, p}, acc -> Map.put(acc, p, z0)
      {:x1, p}, acc -> Map.put(acc, p, x1)
      {:z1, p}, acc -> Map.put(acc, p, z1)
      {:region, p}, acc -> Map.put(acc, p, [x0, z0, x1, z1])
      _, acc -> acc
    end)
  end

  defp max_window_seconds(%{window: %{day: _, from: _, to: _} = win, now: now})
       when not is_nil(now) do
    {_from_abs, to_abs} = Store.window_bounds(win)
    rem_min = to_abs - Store.to_game_minute(now)
    if rem_min > 0, do: rem_min * 60, else: nil
  end

  defp max_window_seconds(_), do: nil

  defp material_names(ctx) do
    ctx
    |> Map.get(:materials, [])
    |> Map.new(fn m -> {get_field(m, :material), get_field(m, :name, "mat")} end)
  end

  defp single_param(%{params: [p | _]}), do: p
  defp single_param(%{slot: s}), do: s

  defp get_field(map, key, default \\ nil)

  defp get_field(map, key, default) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp get_field(_, _key, default), do: default

  defp to_int_pair({a, b}) when is_integer(a) and is_integer(b), do: [a, b]
  defp to_int_pair([a, b]) when is_integer(a) and is_integer(b), do: [a, b]
  defp to_int_pair(_), do: nil

  defp to_int_triple({a, b, c}) when is_integer(a) and is_integer(b) and is_integer(c),
    do: [a, b, c]

  defp to_int_triple([a, b, c]) when is_integer(a) and is_integer(b) and is_integer(c),
    do: [a, b, c]

  defp to_int_triple(_), do: nil

  defp to_int_coords(val) when is_tuple(val), do: Tuple.to_list(val)
  defp to_int_coords(val) when is_list(val), do: val
  defp to_int_coords(_), do: nil

  defp normalize_vec3(nil), do: nil

  defp normalize_vec3({a, b, c}) when is_number(a) and is_number(b) and is_number(c),
    do: [a, b, c]

  defp normalize_vec3([a, b, c]) when is_number(a) and is_number(b) and is_number(c),
    do: [a, b, c]

  defp normalize_vec3(_), do: nil

  defp normalize_pos_tuple({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {x, y, z}

  defp normalize_pos_tuple([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
    do: {x, y, z}

  defp normalize_pos_tuple(_), do: nil

  defp distance_from_micro([mx, my, mz], {px, py, pz}),
    do: distance_3d({mx / 8.0, my / 8.0, mz / 8.0}, {px, py, pz})

  defp distance_from_micro(_, _), do: 0.0

  defp distance_3d({x, y, z}, {px, py, pz}) do
    :math.sqrt((x - px) * (x - px) + (y - py) * (y - py) + (z - pz) * (z - pz))
  end

  defp distance_3d(_, _), do: nil

  defp format_box2([x0, z0], [x1, z1]), do: "(#{x0},#{z0})-(#{x1},#{z1})"
  defp format_box2(_, _), do: "(?)"

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  defp stringify_map(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify_map(v)} end)

  defp stringify_map(list) when is_list(list), do: Enum.map(list, &stringify_map/1)

  defp stringify_map(val) when is_tuple(val),
    do: val |> Tuple.to_list() |> Enum.map(&stringify_map/1)

  defp stringify_map(val), do: val
end
