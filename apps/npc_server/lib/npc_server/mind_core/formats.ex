defmodule NpcServer.MindCore.Formats do
  @moduledoc """
  四层心智（MindCore）唯一能力表（SSOT）格式派生器（P-3 / P-4 / P-5 / D-1 / D-2 / D-4）。

  本模块直接从 `NpcServer.Abilities.atom_specs/1` 实时派生全部工具表、树节点 schema 与槽位定义，
  零静态 `atoms.json`、零 `en_atoms*.json`、零手抄 `arg_sources`、零硬编码 `DISALLOWED_IN_WAYS`：
  - `profile_atoms/1`：从 `Abilities.atom_specs/1` 实时裁剪当前 `profile` 允许的心智原子（排除 `:memory`、`:select`、`"speak"`、`"find_route"`）；
  - `outer_tools/1`：10 个表思考心智工具 + 按 `profile` 动态派生的只读查询工具（含 `find_places` 及启用时的 `find_route`）；
    `write_experience` 树节点涵盖 `profile_atoms/1` 全部非列举原子（彻底解放 `move_to`/`place`/`dig_cell`/`pour`/`attach`/`detach`/`scoop`/`prefab`）；
  - `inner_tools/0`：3 个里思考工具（`evaluate_experience`、`retire_experience`、`write_understanding`）；
  - `for_api/1` 与 `strict_problems/1`：DeepSeek `/beta` 严格模式改写与离线自检（0 违例门禁）；
  - `way_slots/3`：面向经验与直接原子的统一纯函数槽位分组器，自动在 `:source`、`:site`、`:route` 前插入合成 `"region for <slot>"` 槽。
  """

  alias NpcServer.Abilities
  alias NpcServer.MindCore.Store

  @excluded_groups [:memory, :select]
  @excluded_atom_names ["speak", "find_route"]
  @query_atom_names ["look", "survey", "inspect", "read_catalog", "query_balances"]
  @scalars ["string", "number", "integer", "boolean", "null"]
  @region_bearing_sems [:source, :site, :route]

  @max_tree_depth 6
  @max_tree_steps 40
  @max_repeat_times 20
  @max_wait_seconds 86_400
  @understanding_limit 2000

  @name_pattern "^[a-z][a-z0-9_]{0,30}$"
  @hhmm_pattern "^([01][0-9]|2[0-3]):[0-5][0-9]$|^24:00$"

  @point_schema %{
    "type" => "array",
    "items" => %{"type" => "integer"},
    "minItems" => 3,
    "maxItems" => 3
  }

  @box_schema %{
    "type" => "array",
    "items" => @point_schema,
    "minItems" => 2,
    "maxItems" => 2
  }

  @param_ref_schema %{
    "type" => "object",
    "properties" => %{"$param" => %{"type" => "string"}},
    "required" => ["$param"],
    "additionalProperties" => false
  }

  @result_ref_schema %{
    "type" => "object",
    "properties" => %{
      "$result" => %{"type" => "string"},
      "path" => %{"type" => "array", "items" => %{"type" => "string"}}
    },
    "required" => ["$result", "path"],
    "additionalProperties" => false
  }

  @binding_value_schema %{
    "anyOf" => [
      %{"type" => "string"},
      %{"type" => "number"},
      %{"type" => "boolean"},
      %{"type" => "null"},
      @point_schema,
      @box_schema
    ],
    "description" =>
      "Value bound to param: string, number, boolean, null, [x,y,z] cell point, or [[x0,y0,z0],[x1,y1,z1]] cell box."
  }

  @type slot_spec :: %{
          slot: String.t(),
          sem: atom(),
          fields: %{optional(atom() | String.t()) => String.t()},
          params: [String.t()],
          synthetic?: boolean(),
          region_from: String.t() | nil,
          narrows: String.t() | nil
        }

  # ---------------------------------------------------------------- 常量与基础查询

  @doc "返回经验树最大允许深度（#{@max_tree_depth}）。"
  @spec max_tree_depth() :: pos_integer()
  def max_tree_depth, do: @max_tree_depth

  @doc "返回经验树与一次性指令的最大原子步骤数（#{@max_tree_steps}）。"
  @spec max_tree_steps() :: pos_integer()
  def max_tree_steps, do: @max_tree_steps

  @doc "返回 `write_understanding` 允许的最大字符数（#{@understanding_limit}）。"
  @spec understanding_limit() :: pos_integer()
  def understanding_limit, do: @understanding_limit

  @doc "返回节点预绑定与 `fill_slot.values` 使用的 `BINDING_VALUE` schema（支持标量、null、1D 3 元 POINT 与 2×3 BOX）。"
  @spec binding_value_schema() :: map()
  def binding_value_schema, do: @binding_value_schema

  @doc """
  从 `NpcServer.Abilities.atom_specs(profile)` 实时过滤并规范化当前 `profile` 允许的心智原子列表。

  自动排除非心智/元能力（`:memory`、`:select`、`"speak"`）与系统列举查询（`"find_route"`），
  并将每个条目的 `parameters` 与 `result_schema` 统一规范化为 JSON 字符串键。
  """
  @spec profile_atoms(map()) :: [map()]
  def profile_atoms(profile) do
    profile
    |> Abilities.atom_specs()
    |> Enum.reject(fn spec ->
      spec.group in @excluded_groups or spec.name in @excluded_atom_names
    end)
    |> Enum.map(&normalize_atom_spec/1)
  end

  @doc """
  实时派生表思考（`:outer`）完整工具列表：
  - 固定 10 个心智操作工具（`write_journal`、`add_plan_item`、`close_plan_item`、`write_experience`、
    `retire_experience`、`say`、`note_region`、`note_source`、`add_command`、`fill_slot`）；
  - 按 `profile` 动态派生的只读查询工具（`look`、`survey`、`inspect`、`read_catalog`、`query_balances`，
    若 `profile` 含 `find_route` 则自动纳入，外加系统查询 `find_places`）。
  """
  @spec outer_tools(map()) :: [map()]
  def outer_tools(profile) do
    atoms = profile_atoms(profile)
    all_specs = profile |> Abilities.atom_specs() |> Enum.map(&normalize_atom_spec/1)

    mind_ops(atoms, all_specs) ++ query_ops(all_specs)
  end

  @doc "返回里思考（`:inner`）的 4 个工具列表：`evaluate_experience`、`retire_experience`、`write_understanding`、`recall_memory`。"
  @spec inner_tools() :: [map()]
  def inner_tools do
    [
      tool_def(
        "evaluate_experience",
        "Record how far I trust one of my own ways (not one given at start): name, version, confidence 1..10, and reason.",
        strict_obj(%{
          "name" => %{"type" => "string"},
          "version" => %{"type" => "integer"},
          "confidence" => %{"type" => "integer", "minimum" => 1, "maximum" => 10},
          "reason" => %{"type" => "string"}
        })
      ),
      retire_experience_tool(),
      tool_def(
        "write_understanding",
        "Replace my whole understanding section with this text (at most #{@understanding_limit} characters).",
        strict_obj(%{"text" => %{"type" => "string"}})
      ),
      recall_memory_tool()
    ]
  end

  # ---------------------------------------------------------------- DeepSeek /beta 严格模式改写与校验

  @doc """
  将工具列表或单个 JSON Schema 改写为满足 DeepSeek `/beta` 严格模式规范的形态：
  1. 含 `"object"` 或 `"array"` 的 `type` 数组改写为 `anyOf` 分支；
  2. `anyOf` 中每条分支必须带显式标量/单一 `"type"`（展平嵌套 `anyOf`，拆分如 `["string", "null"]` 的类型数组）；
  3. 每个 `"object"` 补齐 `"additionalProperties" => false` 并将全部属性写入 `"required"`；
  4. 递归处理 `"$def"` / `"$defs"`、`"properties"`、`"items"`、`"anyOf"` 与工具包装层的 `"function"."parameters"`。
  """
  @spec for_api(term()) :: term()
  def for_api(list) when is_list(list), do: Enum.map(list, &for_api/1)

  def for_api(%{"type" => "function", "function" => %{"parameters" => params} = func} = tool) do
    %{tool | "function" => %{func | "parameters" => for_api(params)}}
  end

  def for_api(schema) when is_map(schema) do
    schema
    |> Map.new(fn {k, v} -> {to_string(k), rewrite_child(to_string(k), v)} end)
    |> ensure_object_strict()
    |> rewrite_any_of()
    |> rewrite_non_scalar_type_array()
  end

  def for_api(other), do: other

  @doc """
  离线校验工具列表或 JSON Schema 是否完全满足 DeepSeek `/beta` 严格模式约束。
  返回 `[]` 表示零违例；否则返回描述所有违例路径与原因的字符串列表。
  """
  @spec strict_problems(term(), String.t()) :: [String.t()]
  def strict_problems(schema, path \\ "$")

  def strict_problems(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, idx} -> strict_problems(item, "#{path}[#{idx}]") end)
  end

  def strict_problems(%{"type" => "function", "function" => %{} = func}, path) do
    name = Map.get(func, "name", "unnamed")

    errs =
      if Map.get(func, "strict") == true, do: [], else: ["#{path}[#{name}]: strict is not true"]

    case Map.fetch(func, "parameters") do
      {:ok, params} -> errs ++ strict_problems(params, "#{path}[#{name}].parameters")
      :error -> errs ++ ["#{path}[#{name}]: missing parameters"]
    end
  end

  def strict_problems(schema, path) when is_map(schema) do
    errs = []
    t = Map.get(schema, "type")

    errs =
      if is_list(t) and not Enum.all?(t, &(&1 in @scalars)) do
        errs ++ ["#{path}: type array with non-scalar type #{inspect(t)}"]
      else
        errs
      end

    errs =
      case Map.get(schema, "anyOf") do
        nil ->
          errs

        [] ->
          errs ++ ["#{path}.anyOf: empty anyOf"]

        branches when is_list(branches) ->
          branches
          |> Enum.with_index()
          |> Enum.reduce(errs, fn {b, i}, acc ->
            cond do
              not is_map(b) or not Map.has_key?(b, "type") ->
                acc ++ ["#{path}.anyOf[#{i}]: branch without explicit type"]

              is_list(b["type"]) ->
                acc ++ ["#{path}.anyOf[#{i}]: branch type cannot be array #{inspect(b["type"])}"]

              true ->
                acc
            end
          end)
      end

    errs =
      if t == "object" or (is_list(t) and "object" in t) do
        props = Map.get(schema, "properties")
        req = Map.get(schema, "required", [])

        e1 =
          if is_map(props) and map_size(props) > 0,
            do: [],
            else: ["#{path}: object with empty or missing properties"]

        e2 =
          if Map.get(schema, "additionalProperties") === false,
            do: [],
            else: ["#{path}: additionalProperties is not false"]

        e3 =
          if is_map(props) and is_list(req) and MapSet.new(req) == MapSet.new(Map.keys(props)),
            do: [],
            else: ["#{path}: not every property is required"]

        errs ++ e1 ++ e2 ++ e3
      else
        errs
      end

    child_errs =
      Enum.flat_map(schema, fn
        {k, v} when k in ["properties", "$def", "$defs"] and is_map(v) ->
          Enum.flat_map(v, fn {pk, pv} -> strict_problems(pv, "#{path}.#{k}.#{pk}") end)

        {k, v} when k in ["items", "anyOf"] ->
          strict_problems(v, "#{path}.#{k}")

        _ ->
          []
      end)

    errs ++ child_errs
  end

  def strict_problems(_other, _path), do: []

  # ---------------------------------------------------------------- 统一槽位派生（way_slots）

  @doc """
  为指定方式（`store.experiences` 中的未退役经验，或 `profile_atoms(profile)` 中的直接原子）生成规范槽位规格列表。

  自动将多角色语义参数归组（如 `place` = `x+z`、`cell` = `x+y+z`、`source` = `box+material`、
  `site` = `anchor_micro+orientation+stand_x+stand_z`、`person` = `entity_id+entity_epoch`、
  `region_cells` = `x0..z1` / `min+max`、`region_columns` = `x0..z1`、`attachment_slot` = `kind+axis+size+x+y+z`），
  并在每个 `:source`、`:site`、`:route` 槽前自动插入合成区域槽 `"region for <slot>"`（`sem: :region`）。
  未知或已退役方式返回 `[]`。
  """
  @spec way_slots(Store.t(), String.t(), map()) :: [slot_spec()]
  def way_slots(%Store{} = store, way_name, profile) when is_binary(way_name) do
    case fetch_way_params(store, way_name, profile) do
      nil ->
        []

      ordered_params ->
        ordered_params
        |> group_params_into_slots()
        |> prepend_synthetic_region_slots()
    end
  end

  @doc """
  返回指定方式（经验或直接原子）的全部参数 JSON Schema 映射 `%{param_name => schema}`；
  方式不存在或已退役时返回 `nil`。
  """
  @spec way_param_schemas(Store.t(), String.t(), map()) :: %{optional(String.t()) => map()} | nil
  def way_param_schemas(%Store{} = store, way_name, profile) when is_binary(way_name) do
    case fetch_way_params(store, way_name, profile) do
      nil -> nil
      ordered_params -> Map.new(ordered_params, fn {name, schema, _sem} -> {name, schema} end)
    end
  end

  # ---------------------------------------------------------------- 本地值校验与类型相符（fits）

  @doc "按本地 JSON Schema 校验单个值，返回错误列表（`[]` 表示合法）。"
  @spec validate_value(map(), term(), String.t()) :: [String.t()]
  def validate_value(schema, value, path \\ "$")

  def validate_value(%{"anyOf" => branches}, value, path) when is_list(branches) do
    if Enum.any?(branches, &(validate_value(&1, value, path) == [])) do
      []
    else
      ["#{path}: matches none of allowed anyOf branches"]
    end
  end

  def validate_value(schema, value, path) when is_map(schema) do
    type_spec = Map.get(schema, "type")
    allowed_types = if is_list(type_spec), do: type_spec, else: List.wrap(type_spec)

    if allowed_types != [] and not Enum.any?(allowed_types, &type_matches?(&1, value)) do
      ["#{path}: expected #{inspect(type_spec)}, got #{inspect(value)}"]
    else
      []
      |> check_enum(schema, value, path)
      |> check_number_bounds(schema, value, path)
      |> check_string_pattern(schema, value, path)
      |> check_array(schema, value, path)
      |> check_object(schema, value, path)
    end
  end

  @doc "检查 `$param` 声明 schema `have` 是否与使用处参数 schema `need` 结构相容。"
  @spec fits?(map(), map()) :: boolean()
  def fits?(have, need) when is_map(have) and is_map(need) do
    ht = schema_types(have)
    nt = schema_types(need)

    type_ok =
      ht != [] and nt != [] and
        Enum.all?(ht, fn t -> t in nt or (t == "integer" and "number" in nt) end)

    cond do
      not type_ok ->
        false

      Map.has_key?(have, "enum") ->
        Enum.all?(have["enum"], &(validate_value(need, &1) == []))

      "array" in ht ->
        items_ok =
          case {Map.get(have, "items"), Map.get(need, "items")} do
            {_, nil} -> true
            {nil, _} -> false
            {hi, ni} -> fits?(hi, ni)
          end

        min_ok = Map.get(have, "minItems", 0) >= Map.get(need, "minItems", 0)

        max_ok =
          case {Map.get(have, "maxItems"), Map.get(need, "maxItems")} do
            {_, nil} -> true
            {nil, _} -> false
            {hm, nm} -> hm <= nm
          end

        items_ok and min_ok and max_ok

      "object" in ht ->
        hp = Map.get(have, "properties", %{})
        np = Map.get(need, "properties", %{})

        cond do
          map_size(np) == 0 ->
            true

          map_size(hp) == 0 ->
            false

          true ->
            req_ok =
              MapSet.subset?(
                MapSet.new(Map.get(need, "required", [])),
                MapSet.new(Map.get(have, "required", []))
              )

            props_ok =
              Enum.all?(np, fn {k, ns} ->
                case Map.fetch(hp, k) do
                  {:ok, hs} -> fits?(hs, ns)
                  :error -> true
                end
              end)

            req_ok and props_ok
        end

      true ->
        numeric_bounds_compatible?(have, need)
    end
  end

  def fits?(_, _), do: false

  @doc """
  检查 `$result` 产出路径的 schema `have`（含 `:any` 动态对象字段）是否可赋值给目标参数 schema `need`。
  允许运行期粒度枚举交集（如 `probe_toward` 的 `[0,1,2,3]` 传给 `scoop` 的 `[0]`、`detach` 的 `[3]`、`cast_spell` 的 `[0,1,2]`）。
  """
  @spec result_fits?(map() | :any, map()) :: boolean()
  def result_fits?(:any, _need), do: true

  def result_fits?(have, need) when is_map(have) and is_map(need) do
    ht = schema_types(have)
    nt = schema_types(need)

    type_ok =
      ht != [] and nt != [] and
        Enum.all?(ht, fn t -> t in nt or (t == "integer" and "number" in nt) end)

    cond do
      not type_ok ->
        false

      Map.has_key?(have, "enum") and Map.has_key?(need, "enum") ->
        Enum.any?(have["enum"], &(&1 in need["enum"]))

      "array" in ht ->
        case {Map.get(have, "items"), Map.get(need, "items")} do
          {_, nil} -> true
          {nil, _} -> false
          {hi, ni} -> result_fits?(hi, ni)
        end

      "object" in ht ->
        hp = Map.get(have, "properties", %{})
        np = Map.get(need, "properties", %{})

        cond do
          map_size(np) == 0 or map_size(hp) == 0 ->
            true

          true ->
            Enum.all?(np, fn {k, ns} ->
              case Map.fetch(hp, k) do
                {:ok, hs} -> result_fits?(hs, ns)
                :error -> false
              end
            end)
        end

      true ->
        true
    end
  end

  def result_fits?(_, _), do: false

  @doc """
  在生产者原子的 `result_schema` 中解析 `$result` 路径 `path`。
  - 精确命中声明路径时返回 `{:ok, schema}`；
  - 若某前缀命中声明路径且后续片段可合法穿透数组索引（非负整数字符串）或开放对象，返回 `{:ok, schema | :any}`；
  - 其余返回 `:error`。
  """
  @spec resolve_result_path(map(), [String.t()]) :: {:ok, map() | :any} | :error
  def resolve_result_path(result_schema, path)
      when is_map(result_schema) and is_list(path) and path != [] do
    case Map.fetch(result_schema, path) do
      {:ok, schema} ->
        {:ok, schema}

      :error ->
        result_schema
        |> Enum.find_value(:error, fn {prefix, schema} ->
          if is_list(prefix) and List.starts_with?(path, prefix) do
            rest = Enum.drop(path, length(prefix))

            case walk_schema_path(schema, rest) do
              {:ok, _} = ok -> ok
              :error -> nil
            end
          end
        end)
    end
  end

  def resolve_result_path(_, _), do: :error

  @doc "判断值是否为 `%{\"$param\" => name}` 引用。"
  @spec param_ref?(term()) :: boolean()
  def param_ref?(%{"$param" => name} = m) when is_binary(name) and map_size(m) == 1, do: true
  def param_ref?(_), do: false

  @doc "判断值是否为 `%{\"$result\" => name, \"path\" => [...]}` 引用。"
  @spec result_ref?(term()) :: boolean()
  def result_ref?(%{"$result" => name, "path" => path} = m)
      when is_binary(name) and is_list(path) and map_size(m) == 2 do
    Enum.all?(path, &is_binary/1)
  end

  def result_ref?(_), do: false

  @doc "判断 schema 是否允许 `null`。"
  @spec nullable_schema?(map()) :: boolean()
  def nullable_schema?(schema) when is_map(schema), do: "null" in schema_types(schema)
  def nullable_schema?(_), do: false

  # ---------------------------------------------------------------- 内部：工具表构造

  defp mind_ops(atoms, all_specs) do
    say_params =
      case Enum.find(all_specs, &(&1.name == "say")) do
        %{parameters: params} ->
          params

        nil ->
          strict_obj(%{
            "text" => %{"type" => "string"},
            "target_id" => %{"type" => ["integer", "null"]},
            "conversation_id" => %{"type" => ["integer", "null"]}
          })
      end

    [
      tool_def(
        "write_journal",
        "Write a few lines in my journal about someone or something to recall when I think later.",
        strict_obj(%{
          "about" => %{"type" => "string"},
          "text" => %{"type" => "string"}
        })
      ),
      tool_def(
        "add_plan_item",
        "Add a plan item (todo when window is null, schedule entry when window is given, or subgoal when parent is given). " <>
          "Use bindings [] to bind at run time or [{param, value}, ...] to pre-bind non-handle slots. Window and not_before are mutually exclusive. " <>
          "Optionally set for to a duty/role id or active concern id that this item serves.",
        strict_obj(%{
          "what" => %{"type" => "string"},
          "why" => %{"type" => "string"},
          "for" => %{
            "type" => ["string", "null"],
            "description" =>
              "Optional duty/role id or active concern id (e.g. east_watch or k1) this item serves, or null."
          },
          "how" => how_schema(),
          "bindings" => bindings_schema(),
          "window" => window_schema(),
          "not_before" => not_before_schema(),
          "parent" => %{
            "type" => ["string", "null"],
            "description" => "Parent item id if this is a subgoal, or null."
          },
          "after" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Predecessor item ids that must finish first, or []."
          }
        })
      ),
      tool_def(
        "close_plan_item",
        "Close a plan item (schedule entry, todo, subgoal, or command) as done or given_up.",
        strict_obj(%{
          "item" => %{"type" => "string", "description" => "Item id, e.g. s1, t2, g3, c4."},
          "outcome" => %{"type" => "string", "enum" => ["done", "given_up"]},
          "note" => %{"type" => "string"}
        })
      ),
      write_experience_tool(atoms),
      retire_experience_tool(),
      tool_def(
        "say",
        "Say one line aloud right now to someone near me (target_id) or whoever is near (null).",
        say_params
      ),
      tool_def(
        "party_say",
        "Send one line in my party chat channel right now (reaches all teammates at any distance, no need to walk over). " <>
          "Leave target_id null to post a quiet status update without interrupting teammates; set target_id to a teammate's cid only when you want a direct reply.",
        strict_obj(%{
          "text" => %{"type" => "string"},
          "target_id" => %{"type" => ["integer", "null"]},
          "conversation_id" => %{"type" => ["integer", "null"]}
        })
      ),
      tool_def(
        "note_region",
        "Note a named column region by two opposite corners (x0 <= x1, z0 <= z1).",
        strict_obj(%{
          "name" => %{"type" => "string"},
          "x0" => %{"type" => "integer"},
          "z0" => %{"type" => "integer"},
          "x1" => %{"type" => "integer"},
          "z1" => %{"type" => "integer"}
        })
      ),
      tool_def(
        "note_source",
        "Note a named material source by an inclusive 3D cell box [[x0,y0,z0],[x1,y1,z1]] and material id.",
        strict_obj(%{
          "name" => %{"type" => "string"},
          "box" => @box_schema,
          "material" => %{"type" => "integer"}
        })
      ),
      tool_def(
        "add_command",
        "Add a one-time command: an ordered list of literal atomic calls executed once without saving as a way.",
        strict_obj(%{
          "what" => %{"type" => "string"},
          "why" => %{"type" => "string"},
          "for" => %{
            "type" => ["string", "null"],
            "description" =>
              "Optional duty/role id or active concern id this command serves, or null."
          },
          "calls" => %{
            "type" => "array",
            "items" => %{"anyOf" => atom_step_branches(atoms, false, false)},
            "description" => "Ordered literal atomic action calls."
          },
          "after" => %{"type" => "array", "items" => %{"type" => "string"}}
        })
      ),
      tool_def(
        "add_concern",
        "Record a self-chosen long-term direction, promise, or ongoing concern (title and brief phase/context only — no steps, windows, or how; at most #{Store.max_active_concerns()} active).",
        strict_obj(%{
          "title" => %{
            "type" => "string",
            "description" => "Short direction, commitment, or ongoing project title."
          },
          "note" => %{
            "type" => "string",
            "description" => "Current phase or brief context (no step lists or schedule times)."
          }
        })
      ),
      tool_def(
        "update_concern",
        "Update the status (active, paused, resolved, dropped) or phase note of one of my own concerns (k1..). Fixed boot duties/roles cannot be modified or closed.",
        strict_obj(%{
          "id" => %{"type" => "string", "description" => "Concern id, e.g. k1."},
          "status" => %{
            "type" => "string",
            "enum" => ["active", "paused", "resolved", "dropped"]
          },
          "note" => %{"type" => "string", "description" => "Updated phase or closing note."}
        })
      ),
      tool_def(
        "fill_slot",
        "Fill the currently open parameter slot of a waiting plan item using either pick (v1..vN) or direct values (never both).",
        strict_obj(%{
          "item" => %{"type" => "string"},
          "slot" => %{"type" => "string"},
          "pick" => %{"type" => ["string", "null"]},
          "values" => %{
            "anyOf" => [
              %{"type" => "null"},
              %{"type" => "array", "items" => binding_entry_schema()}
            ]
          }
        })
      )
    ]
  end

  defp query_ops(all_specs) do
    by_name = Map.new(all_specs, &{&1.name, &1})

    profile_queries =
      for name <- @query_atom_names ++ ["find_route"],
          spec = Map.get(by_name, name),
          spec != nil do
        params =
          if has_properties?(spec.parameters) do
            spec.parameters
          else
            # DeepSeek 严格模式禁止空属性对象：无参查询工具以枚举 atom 字段闭合。
            strict_obj(%{"atom" => %{"type" => "string", "enum" => [name]}})
          end

        tool_def(
          name,
          spec.en_description <> " (Read-only query answered from the world right now.)",
          params
        )
      end

    find_places =
      tool_def(
        "find_places",
        "List valid build sites inside an inclusive column range (x0,z0)-(x1,z1) for a published prefab definition. (Read-only system query.)",
        strict_obj(%{
          "definition" => %{"type" => "string"},
          "x0" => %{"type" => "integer"},
          "z0" => %{"type" => "integer"},
          "x1" => %{"type" => "integer"},
          "z1" => %{"type" => "integer"}
        })
      )

    profile_queries ++ [find_places, recall_memory_tool()]
  end

  defp recall_memory_tool do
    tool_def(
      "recall_memory",
      "Search my long-term episodic memory for past events, people, places, or promises related to what I see, hear, or think right now. (Read-only subjective memory query; pass null for actor_id or place when not filtering.)",
      strict_obj(%{
        "query" => %{"type" => "string"},
        "actor_id" => %{"type" => ["integer", "null"]},
        "place" => %{"type" => ["string", "null"]}
      })
    )
  end

  defp write_experience_tool(atoms) do
    node_ref = %{"$ref" => "#/$def/node"}

    param_decl =
      strict_obj(%{
        "name" => %{"type" => "string", "pattern" => @name_pattern},
        "type" => %{
          "type" => "string",
          "enum" => ["integer", "number", "string", "boolean", "point", "box", "calls"]
        },
        "sem" => %{
          "type" => "string",
          "enum" => Enum.map(Abilities.sem_types(), &Atom.to_string/1)
        },
        "description" => %{"type" => "string"},
        "minimum" => %{"type" => ["number", "null"]},
        "maximum" => %{"type" => ["number", "null"]}
      })

    params_schema = %{
      "type" => "object",
      "$def" => %{"node" => node_schema(atoms)},
      "properties" => %{
        "name" => %{"type" => "string", "pattern" => @name_pattern},
        "intent" => %{"type" => "string"},
        "params" => %{"type" => "array", "items" => param_decl},
        "steps" => node_ref,
        "based_on" => %{"type" => ["integer", "null"]},
        "note" => %{"type" => "string"}
      },
      "required" => ["name", "intent", "params", "steps", "based_on", "note"],
      "additionalProperties" => false
    }

    tool_def(
      "write_experience",
      "Write a reusable way composed of profile atoms. Spatial, material, tool, prefab and spell parameters must use {\"$param\": name} or {\"$result\": ref, \"path\": [...]}.",
      params_schema
    )
  end

  defp retire_experience_tool do
    tool_def(
      "retire_experience",
      "Drop a way I no longer want to use: name, based_on (current version), and reason.",
      strict_obj(%{
        "name" => %{"type" => "string"},
        "based_on" => %{"type" => "integer"},
        "reason" => %{"type" => "string"}
      })
    )
  end

  defp node_schema(atoms) do
    node_ref = %{"$ref" => "#/$def/node"}
    repeat_times = %{"type" => "integer", "minimum" => 1, "maximum" => @max_repeat_times}
    wait_seconds = %{"type" => "integer", "minimum" => 1, "maximum" => @max_wait_seconds}

    %{
      "anyOf" =>
        [
          strict_obj(%{"do_in_order" => %{"type" => "array", "items" => node_ref}}),
          strict_obj(%{"try_in_order" => %{"type" => "array", "items" => node_ref}}),
          strict_obj(%{
            "repeat" =>
              strict_obj(%{
                "times" => value_schema(repeat_times, atoms, true, true),
                "body" => node_ref
              })
          }),
          strict_obj(%{"wait_seconds" => value_schema(wait_seconds, atoms, true, true)}),
          strict_obj(%{"do_listed" => @param_ref_schema})
        ] ++ atom_step_branches(atoms, true, true)
    }
  end

  defp atom_step_branches(atoms, in_tree?, allow_params?) do
    Enum.flat_map(atoms, fn atom ->
      name_schema = %{"type" => "string", "enum" => [atom.name]}

      base_props =
        if has_properties?(atom.parameters) do
          props =
            Map.new(atom.parameters["properties"], fn {k, v} ->
              {k, value_schema(v, atoms, in_tree?, allow_params?)}
            end)

          args_schema = %{
            "type" => "object",
            "properties" => props,
            "required" => Map.keys(props) |> Enum.sort(),
            "additionalProperties" => false
          }

          %{"atom" => name_schema, "args" => args_schema}
        else
          # 无参原子不生成空 args 对象，满足 DeepSeek 严格模式规则 3。
          %{"atom" => name_schema}
        end

      base_branch = strict_obj(base_props)

      if in_tree? and map_size(atom.result_schema) > 0 do
        as_branch =
          strict_obj(Map.put(base_props, "as", %{"type" => "string", "pattern" => @name_pattern}))

        [base_branch, as_branch]
      else
        [base_branch]
      end
    end)
  end

  defp value_schema(schema, _atoms, false, false), do: schema

  defp value_schema(schema, atoms, in_tree?, allow_params?) do
    alts =
      []
      |> then(fn acc -> if allow_params?, do: acc ++ [@param_ref_schema], else: acc end)
      |> then(fn acc ->
        if in_tree? and any_result_producer?(atoms, schema),
          do: acc ++ [@result_ref_schema],
          else: acc
      end)

    if alts == [] do
      schema
    else
      own = for_api(schema)
      own_branches = if Map.has_key?(own, "anyOf"), do: own["anyOf"], else: [own]
      %{"anyOf" => own_branches ++ alts}
    end
  end

  defp any_result_producer?(atoms, target_schema) do
    Enum.any?(atoms, fn atom ->
      Enum.any?(atom.result_schema, fn {_path, res_schema} ->
        result_fits?(res_schema, target_schema) or nested_object_array?(res_schema)
      end)
    end)
  end

  # 如 inspect.attachments / inspect.components / inspect.cells 为开放对象数组，可按索引取出嵌套句柄/实例。
  defp nested_object_array?(%{"type" => "array", "items" => %{"type" => "object"} = item}) do
    not Map.has_key?(item, "properties")
  end

  defp nested_object_array?(_), do: false

  defp how_schema do
    %{
      "anyOf" => [
        %{"type" => "null"},
        strict_obj(%{"way" => %{"type" => "string"}}),
        strict_obj(%{
          "sleep_until" =>
            Map.put(
              strict_obj(%{
                "day" => day_schema(),
                "time" => hhmm_schema()
              }),
              "description",
              "Rest/sleep until the given wake time (e.g. tomorrow 06:00). If planned more than 12 game hours before wake time, attach an evening window (e.g. 20:00-23:59) or not_before."
            )
        })
      ]
    }
  end

  defp window_schema do
    %{
      "anyOf" => [
        %{"type" => "null"},
        strict_obj(%{
          "day" => day_schema(),
          "from" => hhmm_schema(),
          "to" => hhmm_schema()
        })
      ]
    }
  end

  defp not_before_schema do
    %{
      "type" => ["object", "null"],
      "properties" => %{"day" => day_schema(), "time" => hhmm_schema()},
      "required" => ["day", "time"],
      "additionalProperties" => false
    }
  end

  defp binding_entry_schema do
    strict_obj(%{
      "param" => %{"type" => "string"},
      "value" => @binding_value_schema
    })
  end

  defp bindings_schema do
    %{"type" => "array", "items" => binding_entry_schema()}
  end

  defp day_schema, do: %{"type" => "string", "enum" => ["today", "tomorrow"]}
  defp hhmm_schema, do: %{"type" => "string", "pattern" => @hhmm_pattern}

  defp strict_obj(props) when is_map(props) do
    %{
      "type" => "object",
      "properties" => props,
      "required" => props |> Map.keys() |> Enum.sort(),
      "additionalProperties" => false
    }
  end

  defp tool_def(name, description, parameters) do
    %{
      "type" => "function",
      "function" => %{
        "name" => name,
        "description" => description,
        "strict" => true,
        "parameters" => parameters
      }
    }
  end

  # ---------------------------------------------------------------- 内部：for_api 改写辅助

  defp rewrite_child(key, val) when key in ["properties", "$def", "$defs"] and is_map(val) do
    Map.new(val, fn {k, v} -> {to_string(k), for_api(v)} end)
  end

  defp rewrite_child(key, val) when key in ["items", "anyOf"], do: for_api(val)
  defp rewrite_child(_key, val), do: val

  defp ensure_object_strict(schema) do
    t = Map.get(schema, "type")
    is_obj = t == "object" or (is_list(t) and "object" in t)

    if is_obj and is_map(Map.get(schema, "properties")) do
      props = schema["properties"]
      existing = Map.get(schema, "required", [])
      missing = props |> Map.keys() |> Enum.sort() |> Enum.reject(&(&1 in existing))

      schema
      |> Map.put("required", existing ++ missing)
      |> Map.put("additionalProperties", false)
    else
      schema
    end
  end

  defp rewrite_any_of(%{"anyOf" => branches} = schema) when is_list(branches) do
    flattened =
      branches
      |> Enum.flat_map(&expand_any_of_branch/1)
      |> Enum.uniq()

    %{schema | "anyOf" => flattened}
  end

  defp rewrite_any_of(schema), do: schema

  defp expand_any_of_branch(%{"anyOf" => inner}) when is_list(inner) do
    Enum.flat_map(inner, &expand_any_of_branch/1)
  end

  defp expand_any_of_branch(%{"type" => types} = branch) when is_list(types) do
    rest = Map.delete(branch, "type")

    Enum.map(types, fn
      "null" ->
        %{"type" => "null"}

      other ->
        rest
        |> Map.put("type", other)
        |> strip_nil_from_enum()
    end)
  end

  defp expand_any_of_branch(branch), do: [branch]

  defp rewrite_non_scalar_type_array(%{"type" => types} = schema) when is_list(types) do
    if Enum.all?(types, &(&1 in @scalars)) do
      schema
    else
      {desc, base} = Map.pop(schema, "description")
      rest = Map.delete(base, "type")

      branches =
        Enum.map(types, fn
          "null" ->
            %{"type" => "null"}

          other ->
            rest
            |> Map.put("type", other)
            |> strip_nil_from_enum()
        end)

      out = %{"anyOf" => branches}
      if is_binary(desc), do: Map.put(out, "description", desc), else: out
    end
  end

  defp rewrite_non_scalar_type_array(schema), do: schema

  defp strip_nil_from_enum(%{"enum" => values} = schema) when is_list(values) do
    %{schema | "enum" => Enum.reject(values, &is_nil/1)}
  end

  defp strip_nil_from_enum(schema), do: schema

  # ---------------------------------------------------------------- 内部：原子与经验规范化

  defp normalize_atom_spec(spec) do
    %{
      name: spec.name,
      group: spec.group,
      en_description: spec.en_description,
      parameters: normalize_json(spec.parameters),
      sem: spec.sem,
      result_schema: Map.new(spec.result_schema, fn {path, s} -> {path, normalize_json(s)} end),
      read_only?: spec.read_only?
    }
  end

  defp normalize_json(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), normalize_json(v)} end)
  end

  defp normalize_json(list) when is_list(list), do: Enum.map(list, &normalize_json/1)
  defp normalize_json(val), do: val

  defp has_properties?(%{"properties" => props}) when is_map(props) and map_size(props) > 0,
    do: true

  defp has_properties?(_), do: false

  # ---------------------------------------------------------------- 内部：way_slots 参数提取与归组

  defp fetch_way_params(store, way_name, profile) do
    case Map.get(store.experiences, way_name) do
      %{retired: false, params: params} ->
        params
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {name, spec} ->
          sem = Map.get(spec, :sem) || :open
          schema = spec |> Map.delete(:sem) |> normalize_json()
          {name, schema, sem}
        end)

      _ ->
        case Enum.find(profile_atoms(profile), &(&1.name == way_name)) do
          nil ->
            nil

          atom ->
            props = Map.get(atom.parameters, "properties", %{})
            order = Map.get(atom.parameters, "required", Map.keys(props))
            sem_by_str = Map.new(atom.sem, fn {k, v} -> {Atom.to_string(k), v} end)

            Enum.map(order, fn name ->
              {name, Map.fetch!(props, name), Map.get(sem_by_str, name, :open)}
            end)
        end
    end
  end

  defp group_params_into_slots(ordered_params) do
    {groups, order_keys} =
      Enum.reduce(ordered_params, {%{}, []}, fn {param_name, _schema, sem}, {acc, keys} ->
        {group_key, role} = classify_param_role(sem, param_name)

        case Map.fetch(acc, group_key) do
          {:ok, existing} ->
            updated = %{
              existing
              | fields: Map.put(existing.fields, role, param_name),
                params: existing.params ++ [param_name]
            }

            {Map.put(acc, group_key, updated), keys}

          :error ->
            entry = %{
              sem: sem,
              group_key: group_key,
              fields: %{role => param_name},
              params: [param_name]
            }

            {Map.put(acc, group_key, entry), keys ++ [group_key]}
        end
      end)

    order_keys
    |> Enum.map(&Map.fetch!(groups, &1))
    |> Enum.map(&finalize_slot_name/1)
    |> sort_slots_for_binding()
  end

  # 多角色语义类型按标准角色与前后缀归组；单角色语义类型每参独立成槽。
  defp classify_param_role(:place, name) do
    case split_axis_role(name, ["x", "y", "z"]) do
      {role, tag} -> {{:place, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:cell, name) do
    case split_axis_role(name, ["x", "y", "z"]) do
      {role, tag} -> {{:cell, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:source, name) do
    case split_named_role(name, ["box", "material"]) do
      {role, tag} -> {{:source, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:site, name) do
    case split_named_role(name, [
           "anchor_micro",
           "orientation",
           "stand_x",
           "stand_z",
           "x",
           "y",
           "z"
         ]) do
      {role, tag} -> {{:site, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:person, name) do
    case split_named_role(name, ["entity_id", "entity_epoch", "target_id"]) do
      {role, tag} -> {{:person, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:region_cells, name) do
    case split_named_role(name, ["x0", "y0", "z0", "x1", "y1", "z1", "min", "max"]) do
      {role, tag} -> {{:region_cells, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:region_columns, name) do
    case split_named_role(name, ["x0", "z0", "x1", "z1", "region"]) do
      {role, tag} -> {{:region_columns, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(:attachment_slot, name) do
    case split_named_role(name, ["kind", "axis", "size", "x", "y", "z"]) do
      {role, tag} -> {{:attachment_slot, tag}, role}
      :other -> {{:single, name}, name}
    end
  end

  defp classify_param_role(_sem, name), do: {{:single, name}, name}

  defp split_axis_role(name, axes) do
    cond do
      name in axes ->
        {String.to_atom(name), ""}

      match =
          Enum.find_value(axes, fn a ->
            cond do
              String.ends_with?(name, "_" <> a) ->
                {String.to_atom(a), String.trim_trailing(name, "_" <> a)}

              String.starts_with?(name, a <> "_") ->
                {String.to_atom(a), String.trim_leading(name, a <> "_")}

              byte_size(name) == 2 and String.ends_with?(name, a) ->
                {String.to_atom(a), String.first(name)}

              true ->
                nil
            end
          end) ->
        match

      true ->
        :other
    end
  end

  defp split_named_role(name, roles) do
    cond do
      name in roles ->
        {String.to_atom(name), ""}

      match =
          Enum.find_value(roles, fn r ->
            cond do
              String.starts_with?(name, r <> "_") ->
                {String.to_atom(r), String.trim_leading(name, r <> "_")}

              String.ends_with?(name, "_" <> r) ->
                {String.to_atom(r), String.trim_trailing(name, "_" <> r)}

              true ->
                nil
            end
          end) ->
        match

      true ->
        :other
    end
  end

  defp finalize_slot_name(%{
         sem: sem,
         group_key: {:single, param_name},
         fields: fields,
         params: params
       }) do
    %{
      slot: param_name,
      sem: sem,
      fields: fields,
      params: params,
      synthetic?: false,
      region_from: nil,
      narrows: nil
    }
  end

  defp finalize_slot_name(%{sem: sem, group_key: {sem, tag}, fields: fields, params: params}) do
    slot_name =
      cond do
        # 单参数 :cell（如 move_to.y）保留参数原名，便于模型直觉引用。
        sem == :cell and length(params) == 1 ->
          hd(params)

        tag == "" ->
          Atom.to_string(sem)

        true ->
          "#{sem}_#{tag}"
      end

    %{
      slot: slot_name,
      sem: sem,
      fields: fields,
      params: params,
      synthetic?: false,
      region_from: nil,
      narrows: nil
    }
  end

  # 确保 :prefab 排在 :site 之前（选址列举需要已绑定的 prefab definition）。
  defp sort_slots_for_binding(slots) do
    {prefabs, rest} = Enum.split_with(slots, &(&1.sem == :prefab))
    prefabs ++ rest
  end

  defp prepend_synthetic_region_slots(slots) do
    Enum.flat_map(slots, fn slot ->
      if slot.sem in @region_bearing_sems do
        region_name = "region for #{slot.slot}"

        region_slot = %{
          slot: region_name,
          sem: :region,
          fields: %{},
          params: [],
          synthetic?: true,
          region_from: nil,
          narrows: slot.slot
        }

        [region_slot, %{slot | region_from: region_name}]
      else
        [slot]
      end
    end)
  end

  # ---------------------------------------------------------------- 内部：schema 校验与类型推导辅助

  defp schema_types(%{"anyOf" => branches}) when is_list(branches) do
    branches |> Enum.flat_map(&schema_types/1) |> Enum.uniq()
  end

  defp schema_types(%{"type" => t}) when is_list(t), do: t
  defp schema_types(%{"type" => t}) when is_binary(t), do: [t]
  defp schema_types(_), do: []

  defp type_matches?("null", nil), do: true
  defp type_matches?("boolean", v), do: is_boolean(v)
  defp type_matches?("integer", v), do: is_integer(v)
  defp type_matches?("number", v), do: is_number(v)
  defp type_matches?("string", v), do: is_binary(v)
  defp type_matches?("array", v), do: is_list(v)
  defp type_matches?("object", v), do: is_map(v)
  defp type_matches?(_, _), do: false

  defp check_enum(errs, %{"enum" => allowed}, val, path) when is_list(allowed) do
    if val in allowed,
      do: errs,
      else: errs ++ ["#{path}: #{inspect(val)} not in #{inspect(allowed)}"]
  end

  defp check_enum(errs, _, _, _), do: errs

  defp check_number_bounds(errs, schema, val, path) when is_number(val) do
    errs =
      case Map.get(schema, "minimum") do
        min when is_number(min) and val < min -> errs ++ ["#{path}: #{val} < minimum #{min}"]
        _ -> errs
      end

    case Map.get(schema, "maximum") do
      max when is_number(max) and val > max -> errs ++ ["#{path}: #{val} > maximum #{max}"]
      _ -> errs
    end
  end

  defp check_number_bounds(errs, _, _, _), do: errs

  defp check_string_pattern(errs, %{"pattern" => pat}, val, path)
       when is_binary(pat) and is_binary(val) do
    case Regex.compile(pat) do
      {:ok, regex} ->
        if Regex.match?(regex, val), do: errs, else: errs ++ ["#{path}: does not match #{pat}"]

      _ ->
        errs
    end
  end

  defp check_string_pattern(errs, _, _, _), do: errs

  defp check_array(errs, schema, val, path) when is_list(val) do
    len = length(val)

    errs =
      case Map.get(schema, "minItems") do
        min when is_integer(min) and len < min -> errs ++ ["#{path}: length #{len} < #{min}"]
        _ -> errs
      end

    errs =
      case Map.get(schema, "maxItems") do
        max when is_integer(max) and len > max -> errs ++ ["#{path}: length #{len} > #{max}"]
        _ -> errs
      end

    case Map.get(schema, "items") do
      item_schema when is_map(item_schema) ->
        val
        |> Enum.with_index()
        |> Enum.reduce(errs, fn {item, idx}, acc ->
          acc ++ validate_value(item_schema, item, "#{path}[#{idx}]")
        end)

      _ ->
        errs
    end
  end

  defp check_array(errs, _, _, _), do: errs

  defp check_object(errs, schema, val, path) when is_map(val) do
    props = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])

    errs =
      Enum.reduce(required, errs, fn k, acc ->
        if Map.has_key?(val, k), do: acc, else: acc ++ ["#{path}: missing required key #{k}"]
      end)

    errs =
      if Map.get(schema, "additionalProperties") === false do
        Enum.reduce(Map.keys(val), errs, fn k, acc ->
          if Map.has_key?(props, k), do: acc, else: acc ++ ["#{path}: unexpected key #{k}"]
        end)
      else
        errs
      end

    Enum.reduce(props, errs, fn {k, prop_schema}, acc ->
      case Map.fetch(val, k) do
        {:ok, v} -> acc ++ validate_value(prop_schema, v, "#{path}.#{k}")
        :error -> acc
      end
    end)
  end

  defp check_object(errs, _, _, _), do: errs

  defp numeric_bounds_compatible?(have, need) do
    h_min = Map.get(have, "minimum")
    h_max = Map.get(have, "maximum")
    n_min = Map.get(need, "minimum")
    n_max = Map.get(need, "maximum")

    cond do
      is_number(h_min) and is_number(n_max) and h_min > n_max -> false
      is_number(h_max) and is_number(n_min) and h_max < n_min -> false
      true -> true
    end
  end

  defp walk_schema_path(schema, []), do: {:ok, schema}
  defp walk_schema_path(:any, _rest), do: {:ok, :any}

  defp walk_schema_path(%{"type" => "array", "items" => items}, [seg | rest]) do
    case Integer.parse(seg) do
      {idx, ""} when idx >= 0 -> walk_schema_path(items, rest)
      _ -> :error
    end
  end

  defp walk_schema_path(%{"type" => "object", "properties" => props}, [seg | rest])
       when is_map(props) do
    case Map.fetch(props, seg) do
      {:ok, sub} -> walk_schema_path(sub, rest)
      :error -> :error
    end
  end

  defp walk_schema_path(%{"type" => "object"}, [_seg | rest]), do: walk_schema_path(:any, rest)
  defp walk_schema_path(_, _), do: :error
end
