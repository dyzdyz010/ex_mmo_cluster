defmodule NpcServer.MindCore.Accept do
  @moduledoc """
  四层心智（MindCore）纯函数原子信任边界接纳器（P-4 / P-5 / D-1 / D-2）。

  本模块不持有任何可变状态、无分步提交 TOCTOU、无并发共享字段：
  给定不可变 `%Store{}`、来源（`:outer | :inner`）、工具名、JSON 参数、游戏时刻 `now` 与角色 `profile`，
  在单一不可变快照上一次性校验全部不变量并原子产出 `{:ok, new_store, receipt}` 或 `{:error, reasons}`：
  - 全部 10 个表思考（`:outer`）心智工具与 3 个里思考（`:inner`）工具；
  - 规则派生 U-13 校验（直接读 `Abilities.atom_specs(profile)` 与 `Abilities.spatial_sems/0`，零硬编码禁用原子表）；
  - 共享槽位绑定校验器 `validate_bindings/5`（同时服务 `add_plan_item.bindings` 与 `fill_slot.values`，严格守住
    `Abilities.forbidden_binding_sems/0` 动态句柄黑名单）；
  - 直接原子 `how` 可绑/可列门禁（杜绝 P1-1 死锁）；
  - `add_plan_item` 原子写入 `tree` 与 `not_before_planned`。
  """

  alias NpcServer.Abilities
  alias NpcServer.MindCore.{Formats, QueueView, Store}

  @name_regex ~r/^[a-z][a-z0-9_]{0,30}$/
  @hhmm_regex ~r/^([01][0-9]|2[0-3]):([0-5][0-9])$/
  @reserved_exp_names ["one_time_command"]
  @not_done_terminal [:closed, :failed, :upstream_failed, :expired]
  @max_say_chars 512
  # 单次 sleep_until 从最早可起睡时刻（max(now, window.from | not_before)）至醒来时刻的最大游戏时长（12 游戏小时）：
  # 防止白天无窗提前排入次日清晨睡眠而在上午/午后直接触发 16–23 小时跨日沉睡。
  @max_sleep_span_minutes 12 * 60

  # 经验模板 U-13 禁止硬编码字面量的语义类型（由 Abilities.spatial_sems/0 与领域固定集合规则派生）。
  @u13_non_spatial_sems [:tool, :held_material, :recipe_product, :material, :prefab, :spell]

  # 运行期可由 Candidates 列举器枚举的语义类型（含 :site 的额外条件检查）。
  @enumerable_sems [
    :place,
    :region_cells,
    :region_columns,
    :source,
    :person,
    :target_handle,
    :instance,
    :route,
    :tool,
    :quantity,
    :prefab,
    :duration,
    :count,
    :held_material,
    :recipe_product,
    :region
  ]

  @type origin :: :outer | :inner
  @type reason :: atom() | {atom(), term()}

  # ---------------------------------------------------------------- 统一入口

  @doc """
  原子接纳一次心智工具调用。

  参数：
  - `store`：当前不可变 `%Store{}`；
  - `origin`：调用来源（`:outer` 表思考或 `:inner` 里思考）；
  - `tool_name`：工具名（10 个表思考心智工具或 3 个里思考工具）；
  - `args`：JSON 字符串键参数 map；
  - `now`：当前游戏时刻（`%{day, minute}` 或 `WorldTime.at/1` 形状）；
  - `profile`：当前角色能力白名单 `profile`。

  返回 `{:ok, new_store, receipt}` 或 `{:error, [reason]}`。
  """
  @spec accept(Store.t(), origin(), String.t(), map(), map(), map()) ::
          {:ok, Store.t(), map()} | {:error, [reason()]}
  def accept(%Store{} = store, origin, tool_name, args, now, profile)
      when origin in [:outer, :inner] and is_binary(tool_name) and is_map(args) and
             is_map(profile) do
    norm_now = Store.normalize_time(now)

    case {origin, tool_name} do
      {:outer, "write_journal"} ->
        accept_write_journal(store, args, norm_now)

      {:outer, "add_plan_item"} ->
        accept_add_plan_item(store, args, norm_now, profile)

      {:outer, "close_plan_item"} ->
        accept_close_plan_item(store, args, norm_now)

      {:outer, "write_experience"} ->
        accept_write_experience(store, args, norm_now, profile)

      {_, "retire_experience"} ->
        accept_retire_experience(store, args, norm_now)

      {:outer, "say"} ->
        accept_say(store, args, norm_now, :nearby)

      {:outer, "party_say"} ->
        accept_say(store, args, norm_now, :party)

      {:outer, "note_region"} ->
        accept_note_region(store, args, norm_now)

      {:outer, "note_source"} ->
        accept_note_source(store, args, norm_now)

      {:outer, "add_command"} ->
        accept_add_command(store, args, norm_now, profile)

      {:outer, "fill_slot"} ->
        accept_fill_slot(store, args, norm_now, profile)

      {:outer, "add_concern"} ->
        accept_add_concern(store, args, norm_now)

      {:outer, "update_concern"} ->
        accept_update_concern(store, args, norm_now)

      {:inner, "evaluate_experience"} ->
        accept_evaluate_experience(store, args, norm_now)

      {:inner, "write_understanding"} ->
        accept_write_understanding(store, args, norm_now)

      {_, name}
      when name in [
             "write_journal",
             "add_plan_item",
             "close_plan_item",
             "write_experience",
             "say",
             "party_say",
             "note_region",
             "note_source",
             "add_command",
             "fill_slot",
             "add_concern",
             "update_concern",
             "evaluate_experience",
             "write_understanding"
           ] ->
        {:error, [:unauthorized_origin]}

      _ ->
        {:error, [{:unknown_tool, tool_name}]}
    end
  end

  def accept(_store, _origin, _tool_name, _args, _now, _profile) do
    {:error, [:invalid_arguments]}
  end

  @doc """
  共享槽位预绑定校验器（`add_plan_item.bindings` 与 `fill_slot.values` 共用同一实现）。

  按 `Formats.way_slots(store, way_name, profile)` 一次完成：
  - 未知参数/槽拦截（`:binding_unknown_param`）；
  - 重复绑定拦截（`:binding_duplicate`）；
  - 动态句柄黑名单拦截（`Abilities.forbidden_binding_sems/0` -> `:binding_forbidden_sem`）；
  - 多角色组完整性检查（`:binding_incomplete_group`）；
  - 命名区域/命名料源解析、JSON Schema 校验与几何角次序检查（`:binding_value_invalid`）；
  - 冗余 `region` + `source` 拦截（`:binding_redundant_region`）。

  可选 `opts`：`target_slot: slot_name`（`fill_slot` 模式下限定只允许填写该槽）。
  """
  @spec validate_bindings(Store.t(), String.t(), list(), map(), keyword()) ::
          {:ok, map()} | {:error, [reason()]}
  def validate_bindings(%Store{} = store, way_name, entries, profile, opts \\ [])
      when is_binary(way_name) and is_list(entries) and is_map(profile) do
    target_slot = Keyword.get(opts, :target_slot)
    slots = Formats.way_slots(store, way_name, profile)
    param_schemas = Formats.way_param_schemas(store, way_name, profile) || %{}
    forbidden = Abilities.forbidden_binding_sems()

    by_slot = Map.new(slots, &{&1.slot, &1})

    param_to_slot =
      for s <- slots, p <- s.params, into: %{} do
        {p, s}
      end

    ctx = %{
      store: store,
      by_slot: by_slot,
      param_to_slot: param_to_slot,
      param_schemas: param_schemas,
      forbidden: forbidden,
      target_slot: target_slot
    }

    init_acc = %{
      out: %{},
      errs: [],
      seen_params: MapSet.new(),
      seen_regions: MapSet.new(),
      source_shorthand: MapSet.new(),
      slot_fields: %{}
    }

    acc = Enum.reduce(entries, init_acc, &process_binding_entry(&1, &2, ctx))
    acc = finalize_slot_fields(acc, ctx)
    acc = check_redundant_regions(acc, by_slot)

    if acc.errs == [] do
      {:ok, acc.out}
    else
      {:error, Enum.reverse(acc.errs)}
    end
  end

  @doc "从错误列表提取纯原子错误码列表，便于上层指标统计与测试断言。"
  @spec error_codes([reason()]) :: [atom()]
  def error_codes(reasons) when is_list(reasons) do
    Enum.map(reasons, fn
      code when is_atom(code) -> code
      {code, _detail} when is_atom(code) -> code
    end)
  end

  # ---------------------------------------------------------------- 10 个 :outer 工具

  defp accept_write_journal(store, args, now) do
    text = Map.get(args, "text")

    if is_binary(text) and String.trim(text) != "" do
      case Store.commit(store, :accept, :append_diary, %{text: text, at: now}) do
        {:ok, new_store} -> {:ok, new_store, %{ok: true, count: length(new_store.diary), at: now}}
        {:error, reason} -> {:error, [reason]}
      end
    else
      {:error, [:empty_journal_text]}
    end
  end

  defp accept_note_region(store, args, now) do
    name = Map.get(args, "name")
    note = Map.get(args, "note", "")

    with :ok <- check_non_empty_string(name, :invalid_region_name),
         :ok <- check_unique_region_name(store, name),
         {:ok, [x0, z0], [x1, z1]} <- parse_region_corners(args) do
      case Store.commit(store, :accept, :note_region, %{
             name: name,
             min: [x0, z0],
             max: [x1, z1],
             note: if(is_binary(note), do: note, else: ""),
             at: now
           }) do
        {:ok, new_store} -> {:ok, new_store, %{ok: true, name: name, at: now}}
        {:error, reason} -> {:error, [reason]}
      end
    end
  end

  defp accept_note_source(store, args, now) do
    name = Map.get(args, "name")
    box = Map.get(args, "box")
    material = Map.get(args, "material")
    note = Map.get(args, "note", "")

    with :ok <- check_non_empty_string(name, :invalid_source_name),
         :ok <- check_unique_source_name(store, name),
         :ok <- check_valid_box(box, :invalid_source_box),
         :ok <- if(is_integer(material), do: :ok, else: {:error, [:invalid_material]}) do
      case Store.commit(store, :accept, :note_source, %{
             name: name,
             box: box,
             material: material,
             note: if(is_binary(note), do: note, else: ""),
             at: now
           }) do
        {:ok, new_store} -> {:ok, new_store, %{ok: true, name: name, at: now}}
        {:error, reason} -> {:error, [reason]}
      end
    end
  end

  defp accept_say(store, args, now, channel) do
    text = Map.get(args, "text")
    target_id = Map.get(args, "target_id")
    conversation_id = Map.get(args, "conversation_id")

    cond do
      not is_binary(text) or String.trim(text) == "" or String.length(text) > @max_say_chars ->
        {:error, [:invalid_say_text]}

      not (is_nil(target_id) or is_integer(target_id)) ->
        {:error, [:invalid_target_id]}

      not (is_nil(conversation_id) or is_integer(conversation_id)) ->
        {:error, [:invalid_conversation_id]}

      true ->
        data =
          %{
            "target_id" => target_id,
            "conversation_id" => conversation_id,
            "channel" => Atom.to_string(channel)
          }

        case Store.commit(store, :outer, :append_fact, %{
               kind: :said,
               text: text,
               at: now,
               data: data
             }) do
          {:ok, new_store} ->
            action =
              {:say_action,
               %{
                 channel: channel,
                 text: text,
                 target_id: target_id,
                 conversation_id: conversation_id
               }}

            {:ok, new_store, %{ok: true, action: action, at: now}}

          {:error, reason} ->
            {:error, [reason]}
        end
    end
  end

  defp accept_close_plan_item(store, args, now) do
    item = Map.get(args, "item")
    outcome_str = Map.get(args, "outcome")

    with :ok <- check_non_empty_string(item, :invalid_item_id),
         {:ok, outcome} <- parse_outcome(outcome_str),
         :ok <-
           if(Map.has_key?(store.tree, item), do: :ok, else: {:error, [{:node_not_found, item}]}) do
      case Store.commit(store, :accept, :close_node, %{node_id: item, outcome: outcome, at: now}) do
        {:ok, new_store} -> {:ok, new_store, %{ok: true, item: item, outcome: outcome, at: now}}
        {:error, reason} -> {:error, [reason]}
      end
    end
  end

  defp accept_add_plan_item(store, args, now, profile) do
    what = Map.get(args, "what")
    why = Map.get(args, "why", "")
    raw_for = Map.get(args, "for")
    raw_how = Map.get(args, "how")
    raw_bindings = Map.get(args, "bindings", [])
    raw_window = Map.get(args, "window")
    raw_not_before = Map.get(args, "not_before")
    parent = Map.get(args, "parent")
    after_ids = Map.get(args, "after", [])

    errs = []
    errs = if is_binary(what) and String.trim(what) != "", do: errs, else: errs ++ [:invalid_what]
    errs = errs ++ check_for_target(store, raw_for)

    errs =
      if raw_window != nil and raw_not_before != nil,
        do: errs ++ [:window_and_not_before],
        else: errs

    {parsed_window, errs} =
      case raw_window do
        nil ->
          {nil, errs}

        w ->
          case parse_window(w, now) do
            {:ok, win} ->
              if QueueView.window_ended?(win, now),
                do: {nil, errs ++ [:window_ended]},
                else: {win, errs}

            {:error, reason} ->
              {nil, errs ++ [reason]}
          end
      end

    {parsed_nb, errs} =
      case raw_not_before do
        nil ->
          {nil, errs}

        nb ->
          case parse_game_time(nb, now) do
            {:ok, t} -> {t, errs}
            {:error, reason} -> {nil, errs ++ [reason]}
          end
      end

    errs = errs ++ check_parent(store, parent, now)
    errs = errs ++ check_after_list(store, parent, after_ids, now)

    {parsed_how, how_errs} = parse_and_check_how(store, raw_how, now, profile)
    errs = errs ++ how_errs
    errs = errs ++ check_sleep_schedule(parsed_how, parsed_window, parsed_nb, now)

    {normalized_bindings, binding_errs} =
      cond do
        not is_list(raw_bindings) ->
          {%{}, [:invalid_bindings]}

        raw_bindings == [] ->
          {%{}, []}

        raw_how == nil or match?(%{sleep_until: _}, parsed_how) ->
          {%{}, [:binding_on_non_way]}

        how_errs != [] ->
          {%{}, []}

        true ->
          case validate_bindings(store, parsed_how.way, raw_bindings, profile) do
            {:ok, bound} -> {bound, []}
            {:error, b_errs} -> {%{}, b_errs}
          end
      end

    errs = errs ++ binding_errs

    if errs != [] do
      {:error, errs}
    else
      kind =
        cond do
          parent != nil -> :subgoal
          parsed_window != nil -> :schedule
          true -> :todo
        end

      node_id = Store.next_id(store, kind)

      with {:ok, store1} <-
             Store.commit(store, :accept, :add_node, %{
               id: node_id,
               kind: kind,
               what: what,
               why: if(is_binary(why), do: why, else: ""),
               for: raw_for,
               how: parsed_how,
               bindings: normalized_bindings,
               parent: parent,
               after: after_ids,
               window: parsed_window,
               created_at: now
             }),
           {:ok, store2} <- maybe_commit_not_before(store1, node_id, parsed_nb) do
        {:ok, store2, %{ok: true, id: node_id, kind: kind, at: now}}
      else
        {:error, reason} -> {:error, [reason]}
      end
    end
  end

  defp accept_add_command(store, args, now, profile) do
    what = Map.get(args, "what")
    why = Map.get(args, "why", "")
    raw_for = Map.get(args, "for")
    calls = Map.get(args, "calls")
    after_ids = Map.get(args, "after", [])

    atoms_by_name = profile |> Formats.profile_atoms() |> Map.new(&{&1.name, &1})

    errs = []
    errs = if is_binary(what) and String.trim(what) != "", do: errs, else: errs ++ [:invalid_what]
    errs = errs ++ check_for_target(store, raw_for)

    errs =
      cond do
        not is_list(calls) or calls == [] or length(calls) > Formats.max_tree_steps() ->
          errs ++ [:command_calls]

        true ->
          errs ++ validate_command_calls(calls, atoms_by_name, profile)
      end

    errs = errs ++ check_after_list(store, nil, after_ids, now)

    if errs != [] do
      {:error, errs}
    else
      node_id = Store.next_id(store, :command)

      normalized_calls =
        Enum.map(calls, fn c ->
          %{"atom" => c["atom"], "args" => Map.get(c, "args", %{})}
        end)

      case Store.commit(store, :accept, :add_node, %{
             id: node_id,
             kind: :command,
             what: what,
             why: if(is_binary(why), do: why, else: ""),
             for: raw_for,
             how: nil,
             calls: normalized_calls,
             after: after_ids,
             created_at: now
           }) do
        {:ok, new_store} -> {:ok, new_store, %{ok: true, id: node_id, kind: :command, at: now}}
        {:error, reason} -> {:error, [reason]}
      end
    end
  end

  defp accept_fill_slot(store, args, now, profile) do
    item = Map.get(args, "item")
    slot = Map.get(args, "slot")
    pick = Map.get(args, "pick")
    values = Map.get(args, "values")

    with {:ok, fid, frame, pending} <- fetch_pending_frame(store, item, profile),
         :ok <- check_fill_slot_mode(pick, values),
         :ok <- check_fill_slot_target(pending, slot, pick),
         {:ok, mode, pick_val, canonical} <-
           resolve_fill_slot_answer(store, frame, pending, slot, pick, values, profile) do
      case Store.commit(store, :accept, :put_slot_answer, %{
             frame_id: fid,
             slot: slot,
             mode: mode,
             pick: pick_val,
             value: canonical,
             at: now
           }) do
        {:ok, new_store} ->
          {:ok, new_store, %{ok: true, frame: fid, slot: slot, mode: mode, at: now}}

        {:error, reason} ->
          {:error, [reason]}
      end
    end
  end

  defp accept_write_experience(store, args, now, profile) do
    name = Map.get(args, "name")
    intent = Map.get(args, "intent")
    raw_params = Map.get(args, "params", [])
    steps = Map.get(args, "steps")
    based_on = Map.get(args, "based_on")

    atoms_by_name = profile |> Formats.profile_atoms() |> Map.new(&{&1.name, &1})

    with :ok <- check_experience_name(name, atoms_by_name),
         :ok <- check_non_empty_string(intent, :invalid_intent),
         {:ok, store_params, param_schemas, param_sems} <- parse_experience_params(raw_params),
         :ok <- validate_experience_tree(steps, param_schemas, param_sems, atoms_by_name) do
      case Store.commit(store, :accept, :write_experience, %{
             name: name,
             intent: intent,
             params: store_params,
             steps: steps,
             based_on: based_on,
             source: :outer,
             updated_at: now
           }) do
        {:ok, new_store} ->
          ver = new_store.experiences[name].version
          {:ok, new_store, %{ok: true, name: name, version: ver, at: now}}

        {:error, reason} ->
          {:error, [reason]}
      end
    end
  end

  defp accept_retire_experience(store, args, now) do
    name = Map.get(args, "name")
    based_on = Map.get(args, "based_on")
    reason = Map.get(args, "reason", "")

    cond do
      not is_binary(name) or name == "" ->
        {:error, [:invalid_experience_name]}

      not is_integer(based_on) ->
        {:error, [:invalid_based_on]}

      true ->
        with {:ok, store1} <-
               Store.commit(store, :accept, :retire_experience, %{
                 name: name,
                 based_on: based_on,
                 updated_at: now
               }),
             {:ok, store2} <-
               Store.commit(store1, :accept, :append_way_judgment, %{
                 name: name,
                 version: based_on,
                 verdict: :dropped,
                 note: if(is_binary(reason), do: reason, else: ""),
                 at: now
               }) do
          {:ok, store2, %{ok: true, name: name, version: based_on, at: now}}
        else
          {:error, {:experience_not_found, n}} -> {:error, [{:way_unknown, n}]}
          {:error, r} -> {:error, [r]}
        end
    end
  end

  defp accept_add_concern(store, args, now) do
    forbidden = ["steps", "window", "how", "calls", "schedule", "not_before", "bindings"]
    bad_keys = Enum.filter(forbidden, &Map.has_key?(args, &1))

    if bad_keys != [] do
      {:error, [{:concern_forbids_execution_fields, bad_keys}]}
    else
      title = Map.get(args, "title")
      note = Map.get(args, "note", "")

      case Store.commit(store, :accept, :add_concern, %{
             title: title,
             note: if(is_binary(note), do: note, else: ""),
             at: now
           }) do
        {:ok, new_store} ->
          new_id = "k" <> Integer.to_string(new_store.seq.concern)
          {:ok, new_store, %{ok: true, id: new_id, at: now}}

        {:error, reason} ->
          {:error, [reason]}
      end
    end
  end

  defp accept_update_concern(store, args, now) do
    forbidden = ["steps", "window", "how", "calls", "schedule", "not_before", "bindings"]
    bad_keys = Enum.filter(forbidden, &Map.has_key?(args, &1))
    id = Map.get(args, "id")
    status_str = Map.get(args, "status")
    note = Map.get(args, "note")

    cond do
      bad_keys != [] ->
        {:error, [{:concern_forbids_execution_fields, bad_keys}]}

      not is_binary(id) or String.trim(id) == "" ->
        {:error, [:invalid_concern_id]}

      true ->
        with {:ok, status} <- parse_concern_status(status_str) do
          payload =
            %{id: id, status: status, at: now}
            |> then(fn p -> if is_binary(note), do: Map.put(p, :note, note), else: p end)

          case Store.commit(store, :accept, :update_concern, payload) do
            {:ok, new_store} ->
              {:ok, new_store, %{ok: true, id: id, status: status, at: now}}

            {:error, reason} ->
              {:error, [reason]}
          end
        end
    end
  end

  defp parse_concern_status("active"), do: {:ok, :active}
  defp parse_concern_status("paused"), do: {:ok, :paused}
  defp parse_concern_status("resolved"), do: {:ok, :resolved}
  defp parse_concern_status("dropped"), do: {:ok, :dropped}
  defp parse_concern_status(other), do: {:error, [{:invalid_concern_status, other}]}

  defp check_for_target(_store, nil), do: []

  defp check_for_target(store, ref_id) when is_binary(ref_id) do
    case Store.direction_status(store, ref_id) do
      :boot_role -> []
      {:concern, st} when st in [:active, :paused] -> []
      {:concern, _closed} -> [{:for_concern_closed, ref_id}]
      :not_found -> [{:for_target_not_found, ref_id}]
    end
  end

  defp check_for_target(_store, _other), do: [:invalid_for_target]

  # ---------------------------------------------------------------- :inner 专用工具

  defp accept_write_understanding(store, args, now) do
    text = Map.get(args, "text")

    cond do
      not is_binary(text) or String.trim(text) == "" ->
        {:error, [:empty_understanding]}

      String.length(text) > Formats.understanding_limit() ->
        {:error, [{:understanding_too_long, String.length(text)}]}

      true ->
        case Store.commit(store, :accept, :set_understanding, %{text: text}) do
          {:ok, new_store} -> {:ok, new_store, %{ok: true, at: now}}
          {:error, reason} -> {:error, [reason]}
        end
    end
  end

  defp accept_evaluate_experience(store, args, now) do
    name = Map.get(args, "name")
    version = Map.get(args, "version")
    confidence = Map.get(args, "confidence")
    reason = Map.get(args, "reason", "")

    case Map.get(store.experiences, name) do
      nil ->
        {:error, [{:way_unknown, name}]}

      %{retired: true} ->
        {:error, [{:way_unknown, name}]}

      %{source: source} when source in [:g0, :boot] ->
        {:error, [:given_at_start]}

      %{version: actual} when actual != version ->
        {:error, [{:version_mismatch, {name, actual, version}}]}

      _exp ->
        if is_integer(confidence) and confidence in 1..10 do
          note = "[confidence=#{confidence}/10] #{if is_binary(reason), do: reason, else: ""}"

          case Store.commit(store, :accept, :append_way_judgment, %{
                 name: name,
                 version: version,
                 verdict: :judged,
                 note: String.trim(note),
                 at: now
               }) do
            {:ok, new_store} ->
              {:ok, new_store, %{ok: true, name: name, version: version, at: now}}

            {:error, r} ->
              {:error, [r]}
          end
        else
          {:error, [:invalid_confidence]}
        end
    end
  end

  # ---------------------------------------------------------------- 内部：bindings 共享校验器

  defp process_binding_entry(%{"param" => p, "value" => val}, acc, ctx) when is_binary(p) do
    if MapSet.member?(acc.seen_params, p) do
      %{acc | errs: [{:binding_duplicate, p} | acc.errs]}
    else
      acc = %{acc | seen_params: MapSet.put(acc.seen_params, p)}
      s_slot = Map.get(ctx.by_slot, p)
      p_slot = Map.get(ctx.param_to_slot, p)

      cond do
        # 1. 合成前置区域槽（如 "region for source"）
        s_slot != nil and s_slot.sem == :region ->
          handle_region_binding(s_slot, p, val, acc, ctx)

        # 2. 命名料源简写（如 param: "source", value: "stone_pile"）
        s_slot != nil and s_slot.sem == :source and (p_slot == nil or is_binary(val)) ->
          handle_source_shorthand_binding(s_slot, p, val, acc, ctx)

        # 3. 常规参数绑定（归入所属槽的多角色字段集合）
        p_slot != nil ->
          handle_param_binding(p_slot, p, val, acc, ctx)

        # 4. 直接按黑名单槽名绑定（如 param: "site" / "person" / "route"）
        s_slot != nil and s_slot.sem in ctx.forbidden ->
          if ctx.target_slot != nil and s_slot.slot != ctx.target_slot do
            %{acc | errs: [{:binding_unknown_param, p} | acc.errs]}
          else
            %{acc | errs: [{:binding_forbidden_sem, p} | acc.errs]}
          end

        true ->
          %{acc | errs: [{:binding_unknown_param, p} | acc.errs]}
      end
    end
  end

  defp process_binding_entry(bad, acc, _ctx) do
    %{acc | errs: [{:binding_value_invalid, bad} | acc.errs]}
  end

  defp handle_region_binding(s_slot, p, val, acc, ctx) do
    cond do
      ctx.target_slot != nil and s_slot.slot != ctx.target_slot ->
        %{acc | errs: [{:binding_unknown_param, p} | acc.errs]}

      true ->
        acc = %{acc | seen_regions: MapSet.put(acc.seen_regions, p)}
        named = Store.named_regions(ctx.store)

        case is_binary(val) and Map.get(named, val) do
          %{} = reg ->
            region_val = %{
              "region" => %{"name" => reg.name, "min" => reg.min, "max" => reg.max}
            }

            %{acc | out: Map.put(acc.out, s_slot.slot, region_val)}

          _ ->
            %{acc | errs: [{:binding_value_invalid, p} | acc.errs]}
        end
    end
  end

  defp handle_source_shorthand_binding(s_slot, p, val, acc, ctx) do
    cond do
      ctx.target_slot != nil and s_slot.slot != ctx.target_slot ->
        %{acc | errs: [{:binding_unknown_param, p} | acc.errs]}

      Map.has_key?(acc.slot_fields, s_slot.slot) ->
        %{acc | errs: [{:binding_duplicate, p} | acc.errs]}

      true ->
        acc = %{acc | source_shorthand: MapSet.put(acc.source_shorthand, s_slot.slot)}
        named = Store.named_sources(ctx.store)

        case is_binary(val) and Map.get(named, val) do
          %{box: box, material: mat} ->
            box_p = s_slot.fields[:box]
            mat_p = s_slot.fields[:material]

            if box_p != nil and mat_p != nil and
                 Formats.validate_value(ctx.param_schemas[box_p], box) == [] and
                 Formats.validate_value(ctx.param_schemas[mat_p], mat) == [] do
              %{acc | out: Map.put(acc.out, s_slot.slot, %{box_p => box, mat_p => mat})}
            else
              %{acc | errs: [{:binding_value_invalid, p} | acc.errs]}
            end

          _ ->
            %{acc | errs: [{:binding_value_invalid, p} | acc.errs]}
        end
    end
  end

  defp handle_param_binding(p_slot, p, val, acc, ctx) do
    cond do
      ctx.target_slot != nil and p_slot.slot != ctx.target_slot ->
        %{acc | errs: [{:binding_unknown_param, p} | acc.errs]}

      p_slot.sem in ctx.forbidden ->
        %{acc | errs: [{:binding_forbidden_sem, p} | acc.errs]}

      MapSet.member?(acc.source_shorthand, p_slot.slot) ->
        %{acc | errs: [{:binding_duplicate, p} | acc.errs]}

      true ->
        updated_fields =
          Map.update(acc.slot_fields, p_slot.slot, %{p => val}, &Map.put(&1, p, val))

        %{acc | slot_fields: updated_fields}
    end
  end

  defp finalize_slot_fields(acc, ctx) do
    Enum.reduce(acc.slot_fields, acc, fn {slot_name, got}, acc ->
      s = Map.fetch!(ctx.by_slot, slot_name)
      want = MapSet.new(s.params)

      if MapSet.new(Map.keys(got)) != want do
        %{acc | errs: [{:binding_incomplete_group, slot_name} | acc.errs]}
      else
        val_errs =
          Enum.flat_map(got, fn {fp, fv} ->
            case Formats.validate_value(ctx.param_schemas[fp], fv) do
              [] -> []
              _ -> [{:binding_value_invalid, fp}]
            end
          end)

        if val_errs != [] do
          %{acc | errs: Enum.reverse(val_errs) ++ acc.errs}
        else
          case check_slot_geometry(s, got) do
            :ok -> %{acc | out: Map.put(acc.out, slot_name, got)}
            {:error, reason} -> %{acc | errs: [reason | acc.errs]}
          end
        end
      end
    end)
  end

  defp check_slot_geometry(
         %{sem: :region_columns, fields: %{x0: x0p, z0: z0p, x1: x1p, z1: z1p}} = s,
         got
       ) do
    if got[x0p] <= got[x1p] and got[z0p] <= got[z1p],
      do: :ok,
      else: {:error, {:binding_value_invalid, s.slot}}
  end

  defp check_slot_geometry(
         %{sem: :region_cells, fields: %{x0: x0p, y0: y0p, z0: z0p, x1: x1p, y1: y1p, z1: z1p}} =
           s,
         got
       ) do
    if got[x0p] <= got[x1p] and got[y0p] <= got[y1p] and got[z0p] <= got[z1p],
      do: :ok,
      else: {:error, {:binding_value_invalid, s.slot}}
  end

  defp check_slot_geometry(%{sem: :region_cells, fields: %{min: min_p, max: max_p}} = s, got) do
    case check_valid_box([got[min_p], got[max_p]], {:binding_value_invalid, s.slot}) do
      :ok -> :ok
      {:error, [r]} -> {:error, r}
    end
  end

  defp check_slot_geometry(%{sem: :source, fields: %{box: box_p}} = s, got) do
    case check_valid_box(got[box_p], {:binding_value_invalid, s.slot}) do
      :ok -> :ok
      {:error, [r]} -> {:error, r}
    end
  end

  defp check_slot_geometry(_slot, _got), do: :ok

  defp check_redundant_regions(acc, by_slot) do
    Enum.reduce(Map.keys(acc.out), acc, fn slot_name, acc ->
      rf = by_slot[slot_name].region_from

      if rf != nil and MapSet.member?(acc.seen_regions, rf) do
        %{acc | errs: [{:binding_redundant_region, rf} | acc.errs]}
      else
        acc
      end
    end)
  end

  # ---------------------------------------------------------------- 内部：plan_item / how / after 校验

  defp check_parent(_store, nil, _now), do: []

  defp check_parent(store, parent, now) when is_binary(parent) do
    case Map.get(store.tree, parent) do
      nil ->
        [{:parent_not_found, parent}]

      node ->
        cond do
          Store.closed_by(store, parent) != nil ->
            [{:parent_closed, parent}]

          node.how != nil or node.calls != nil or node.kind == :command ->
            [:parent_has_way]

          # F-2 #3 守卫：自然终态父节点（如子节点已全部 completed 令父节点进入 :done）不可再挂子目标。
          QueueView.item_status(store, parent, now).state in [
            :done,
            :closed,
            :failed,
            :upstream_failed,
            :expired
          ] ->
            [{:parent_terminal, parent}]

          true ->
            []
        end
    end
  end

  defp check_parent(_store, _other, _now), do: [:invalid_parent]

  defp check_after_list(_store, _parent, [], _now), do: []

  defp check_after_list(store, parent, after_ids, now) when is_list(after_ids) do
    if not Enum.all?(after_ids, &is_binary/1) do
      [:invalid_after_list]
    else
      item_errs =
        Enum.flat_map(after_ids, fn aid ->
          case Map.get(store.tree, aid) do
            nil ->
              [{:after_missing, aid}]

            _node ->
              st = QueueView.item_status(store, aid, now)
              if st.state in @not_done_terminal, do: [{:after_terminal, aid}], else: []
          end
        end)

      cycle_errs =
        if item_errs == [] and Store.indirect_ancestors_wait_on?(store, parent, after_ids) do
          [:after_ancestor]
        else
          []
        end

      item_errs ++ cycle_errs
    end
  end

  defp check_after_list(_store, _parent, _other, _now), do: [:invalid_after_list]

  defp parse_and_check_how(_store, nil, _now, _profile), do: {nil, []}

  defp parse_and_check_how(_store, %{"sleep_until" => raw_time}, now, _profile) do
    case parse_game_time(raw_time, now) do
      {:ok, t} -> {%{sleep_until: t}, []}
      {:error, reason} -> {nil, [reason]}
    end
  end

  defp parse_and_check_how(store, %{"way" => way_name}, _now, profile) when is_binary(way_name) do
    case Map.get(store.experiences, way_name) do
      %{retired: false} ->
        {%{way: way_name}, []}

      _ ->
        atoms = Formats.profile_atoms(profile)

        case Enum.find(atoms, &(&1.name == way_name)) do
          nil ->
            {nil, [{:way_unknown, way_name}]}

          _atom ->
            if direct_atom_bindable?(store, way_name, profile) do
              {%{way: way_name}, []}
            else
              {nil, [{:atom_not_bindable, way_name}]}
            end
        end
    end
  end

  defp parse_and_check_how(_store, _other, _now, _profile), do: {nil, [:invalid_how]}

  # 信任边界防呆（SLEEP-WIN-1）：sleep_until 醒来时刻必须晚于最早起睡时刻，且跨度不超过 12 游戏小时；
  # 若白天提前规划当晚睡眠，须附带晚间 window 或 not_before，避免作为无窗 todo 在上午/午后立即入睡。
  defp check_sleep_schedule(%{sleep_until: target}, parsed_window, parsed_nb, now) do
    now_min = Store.to_game_minute(now)
    target_min = Store.to_game_minute(target)

    earliest_start =
      cond do
        parsed_window != nil ->
          {win_from, _} = Store.window_bounds(parsed_window)
          max(now_min, win_from)

        parsed_nb != nil ->
          max(now_min, Store.to_game_minute(parsed_nb))

        true ->
          now_min
      end

    span = target_min - earliest_start

    cond do
      span <= 0 ->
        [{:sleep_until_before_start, "sleep_until wake time must be after start time"}]

      span > @max_sleep_span_minutes ->
        [
          {:sleep_duration_too_long,
           "sleep_until starts more than 12 game hours before wake time; attach an evening window (e.g. 20:00-23:59) or not_before"}
        ]

      true ->
        []
    end
  end

  defp check_sleep_schedule(_parsed_how, _parsed_window, _parsed_nb, _now), do: []

  # P1-1 修复：直接原子作为 how 时，所有必填槽必须要么可由 Candidates 列举，要么可经 BINDING_VALUE 直接绑定。
  defp direct_atom_bindable?(store, atom_name, profile) do
    slots = Formats.way_slots(store, atom_name, profile)
    param_schemas = Formats.way_param_schemas(store, atom_name, profile) || %{}
    forbidden = Abilities.forbidden_binding_sems()

    Enum.all?(slots, fn slot ->
      cond do
        slot.synthetic? ->
          true

        slot.sem == :site ->
          # :site 只要同时具备 anchor_micro 与 orientation，既可按已选 :prefab 走 find_places，
          # 也可在 design_house 从零设计新建筑时由 WorldQuery 勘察区域平坦地面列举。
          Map.has_key?(slot.fields, :anchor_micro) and
            Map.has_key?(slot.fields, :orientation)

        slot.sem in forbidden ->
          slot.sem in @enumerable_sems

        slot.sem == :region_columns ->
          true

        true ->
          Enum.all?(slot.params, fn p ->
            schema_bindable_by_binding_value?(param_schemas[p])
          end)
      end
    end)
  end

  defp schema_bindable_by_binding_value?(schema) when is_map(schema) do
    types =
      case Map.get(schema, "type") do
        list when is_list(list) -> list
        t when is_binary(t) -> [t]
        _ -> []
      end

    non_null = Enum.reject(types, &(&1 == "null"))

    Enum.all?(non_null, fn
      t when t in ["string", "number", "integer", "boolean"] ->
        true

      "array" ->
        # BINDING_VALUE 接受 1D 3 元 POINT 与 2×3 BOX（以及 3 元数值方向向量）。
        point_like?(schema) or box_like?(schema)

      _ ->
        false
    end)
  end

  defp schema_bindable_by_binding_value?(_), do: false

  defp point_like?(%{"minItems" => 3, "maxItems" => 3, "items" => %{"type" => t}})
       when t in ["integer", "number"],
       do: true

  defp point_like?(_), do: false

  defp box_like?(%{"minItems" => 2, "maxItems" => 2, "items" => inner}), do: point_like?(inner)
  defp box_like?(_), do: false

  defp maybe_commit_not_before(store, _node_id, nil), do: {:ok, store}

  defp maybe_commit_not_before(store, node_id, nb_time) do
    Store.commit(store, :accept, :set_not_before, %{node_id: node_id, at: nb_time})
  end

  # ---------------------------------------------------------------- 内部：fill_slot 辅助

  defp fetch_pending_frame(store, item, profile) when is_binary(item) do
    fid = if Map.has_key?(store.tree, item), do: Store.live_frame_of(store, item), else: nil

    cond do
      fid == nil or Store.frame_state(store, fid) != :suspended_for_thinking ->
        {:error, [:fill_slot_no_pending]}

      true ->
        frame = Map.fetch!(store.frame_binding, fid)
        pending = frame.pending_slot

        cond do
          not is_map(pending) or not is_binary(pending["slot"]) ->
            {:error, [:fill_slot_no_pending]}

          not frame_way_current?(store, frame, profile) ->
            {:error, [:fill_slot_no_pending]}

          pending_already_answered?(store, fid, pending) ->
            {:error, [:fill_slot_no_pending]}

          true ->
            {:ok, fid, frame, pending}
        end
    end
  end

  defp fetch_pending_frame(_store, _item, _profile), do: {:error, [:fill_slot_no_pending]}

  defp frame_way_current?(store, frame, profile) do
    case Map.get(store.experiences, frame.way) do
      %{retired: false, version: ver} ->
        frame.way_version == ver

      %{retired: true} ->
        false

      nil ->
        Enum.any?(Formats.profile_atoms(profile), &(&1.name == frame.way)) and
          frame.way_version in [nil, 0]
    end
  end

  defp pending_already_answered?(store, fid, pending) do
    slots = [pending["slot"] | List.wrap(narrowed_slot_of(pending))]
    Enum.any?(slots, &Map.has_key?(store.slot_answers, {fid, &1}))
  end

  defp narrowed_slot_of(pending) do
    case Map.get(pending, "narrowed_slot") do
      s when is_binary(s) -> s
      _ -> get_in(pending, ["narrowed", "slot"])
    end
  end

  defp check_fill_slot_mode(pick, values) do
    pick_given? = not is_nil(pick)
    values_given? = is_list(values) and values != []

    cond do
      pick_given? and values != nil -> {:error, [:fill_slot_mode_conflict]}
      not pick_given? and not values_given? -> {:error, [:fill_slot_mode_conflict]}
      pick_given? and not is_binary(pick) -> {:error, [:fill_slot_mode_conflict]}
      true -> :ok
    end
  end

  defp check_fill_slot_target(pending, slot, pick) when is_binary(slot) do
    p_slot = pending["slot"]
    n_slot = narrowed_slot_of(pending)

    cond do
      pick != nil and slot != p_slot ->
        {:error, [{:fill_slot_wrong_slot, slot}]}

      pick == nil and slot != p_slot and (n_slot == nil or slot != n_slot) ->
        {:error, [{:fill_slot_wrong_slot, slot}]}

      true ->
        :ok
    end
  end

  defp check_fill_slot_target(_pending, slot, _pick),
    do: {:error, [{:fill_slot_wrong_slot, slot}]}

  defp resolve_fill_slot_answer(_store, _frame, pending, _slot, pick, nil, _profile)
       when is_binary(pick) do
    options = extract_pending_options(pending)

    case Map.fetch(options, pick) do
      {:ok, val} -> {:ok, :pick, pick, val}
      :error -> {:error, [{:fill_slot_bad_pick, pick}]}
    end
  end

  defp resolve_fill_slot_answer(store, frame, _pending, slot, nil, values, profile)
       when is_list(values) do
    case validate_bindings(store, frame.way, values, profile, target_slot: slot) do
      {:ok, bound} ->
        case Map.fetch(bound, slot) do
          {:ok, val} -> {:ok, :values, nil, val}
          :error -> {:error, [{:binding_incomplete_group, slot}]}
        end

      {:error, _} = err ->
        err
    end
  end

  defp extract_pending_options(pending) do
    raw = Map.get(pending, "listed") || Map.get(pending, "options") || %{}

    cond do
      is_map(raw) ->
        raw

      is_list(raw) ->
        Map.new(raw, fn
          %{"key" => k, "args" => v} -> {k, v}
          %{"key" => k, "value" => v} -> {k, v}
        end)

      true ->
        %{}
    end
  end

  # ---------------------------------------------------------------- 内部：add_command 校验

  defp validate_command_calls(calls, atoms_by_name, profile) do
    calls
    |> Enum.with_index()
    |> Enum.flat_map(fn {call, idx} ->
      atom_name = is_map(call) && Map.get(call, "atom")
      call_args = if is_map(call), do: Map.get(call, "args", %{}), else: nil

      cond do
        not is_binary(atom_name) ->
          [{:command_calls, idx}]

        not Map.has_key?(atoms_by_name, atom_name) ->
          [{:command_unknown_atom, atom_name}]

        not is_map(call_args) or has_refs?(call_args) ->
          [{:command_decode, {idx, atom_name}}]

        true ->
          atom_spec = Map.fetch!(atoms_by_name, atom_name)
          cmd = Abilities.command(atom_name, call_args, :validate, profile)

          cond do
            cmd.verb in [:invalid_tool_arguments, :unknown_tool] ->
              [{:command_decode, {idx, atom_name}}]

            atom_spec.group == :skill and
                Formats.validate_value(atom_spec.parameters, call_args) != [] ->
              [{:command_decode, {idx, atom_name}}]

            true ->
              []
          end
      end
    end)
  end

  defp has_refs?(v) do
    cond do
      Formats.param_ref?(v) or Formats.result_ref?(v) -> true
      is_map(v) -> Enum.any?(Map.values(v), &has_refs?/1)
      is_list(v) -> Enum.any?(v, &has_refs?/1)
      true -> false
    end
  end

  # ---------------------------------------------------------------- 内部：write_experience 校验

  defp check_experience_name(name, atoms_by_name) do
    cond do
      not is_binary(name) or not Regex.match?(@name_regex, name) ->
        {:error, [:invalid_experience_name]}

      name in @reserved_exp_names ->
        {:error, [:reserved_name]}

      Map.has_key?(atoms_by_name, name) ->
        {:error, [{:name_collides_with_atom, name}]}

      true ->
        :ok
    end
  end

  defp parse_experience_params(raw_params) when is_list(raw_params) do
    valid_sems = Abilities.sem_types()

    {store_params, schemas, sems, errs} =
      raw_params
      |> Enum.with_index()
      |> Enum.reduce({%{}, %{}, %{}, []}, fn {decl, idx}, {sp, sc, sm, errs} ->
        case parse_single_param(decl, idx, sp, valid_sems) do
          {:ok, name, store_spec, json_schema, sem_atom} ->
            {
              Map.put(sp, name, store_spec),
              Map.put(sc, name, json_schema),
              Map.put(sm, name, sem_atom),
              errs
            }

          {:error, reason} ->
            {sp, sc, sm, [reason | errs]}
        end
      end)

    if errs == [] do
      {:ok, store_params, schemas, sems}
    else
      {:error, Enum.reverse(errs)}
    end
  end

  defp parse_experience_params(_), do: {:error, [:invalid_params]}

  defp parse_single_param(decl, idx, existing, valid_sems) when is_map(decl) do
    name = Map.get(decl, "name")
    type = Map.get(decl, "type")
    raw_sem = Map.get(decl, "sem")
    desc = Map.get(decl, "description")
    min_v = Map.get(decl, "minimum")
    max_v = Map.get(decl, "maximum")

    sem_atom = parse_sem(raw_sem, valid_sems)

    cond do
      not is_binary(name) or not Regex.match?(@name_regex, name) ->
        {:error, {:invalid_param_name, idx}}

      Map.has_key?(existing, name) ->
        {:error, {:duplicate_param, name}}

      sem_atom == nil ->
        {:error, {:invalid_param_sem, name}}

      not is_binary(desc) or String.trim(desc) == "" ->
        {:error, {:invalid_param_description, name}}

      type == "calls" and sem_atom != :route ->
        {:error, {:route_calls_mismatch, name}}

      sem_atom == :route and type != "calls" ->
        {:error, {:route_calls_mismatch, name}}

      (min_v != nil or max_v != nil) and type not in ["integer", "number"] ->
        {:error, {:invalid_param_bounds, name}}

      min_v != nil and max_v != nil and
          (not is_number(min_v) or not is_number(max_v) or min_v > max_v) ->
        {:error, {:invalid_param_bounds, name}}

      true ->
        case build_param_spec(type, sem_atom, desc, min_v, max_v) do
          {:ok, store_spec, json_schema} -> {:ok, name, store_spec, json_schema, sem_atom}
          :error -> {:error, {:invalid_param_type, name}}
        end
    end
  end

  defp parse_single_param(_, idx, _, _), do: {:error, {:invalid_param, idx}}

  defp parse_sem(sem, valid_sems) when is_atom(sem) do
    if sem in valid_sems, do: sem, else: nil
  end

  defp parse_sem(sem, valid_sems) when is_binary(sem) do
    Enum.find(valid_sems, &(Atom.to_string(&1) == sem))
  end

  defp parse_sem(_, _), do: nil

  defp build_param_spec(type, sem, desc, min_v, max_v) do
    base =
      case type do
        "integer" ->
          {:ok, %{type: "integer"}}

        "number" ->
          {:ok, %{type: "number"}}

        "string" ->
          {:ok, %{type: "string"}}

        "boolean" ->
          {:ok, %{type: "boolean"}}

        "point" ->
          {:ok, %{type: "array", items: %{type: "integer"}, minItems: 3, maxItems: 3}}

        "box" ->
          {:ok,
           %{
             type: "array",
             items: %{type: "array", items: %{type: "integer"}, minItems: 3, maxItems: 3},
             minItems: 2,
             maxItems: 2
           }}

        "calls" ->
          {:ok,
           %{
             type: "array",
             items: %{
               type: "object",
               properties: %{"atom" => %{type: "string"}, "args" => %{type: "object"}},
               required: ["atom"]
             }
           }}

        _ ->
          :error
      end

    case base do
      {:ok, spec} ->
        spec =
          spec
          |> Map.put(:sem, sem)
          |> Map.put(:description, desc)
          |> maybe_put(:minimum, min_v)
          |> maybe_put(:maximum, max_v)

        json_schema = spec |> Map.delete(:sem) |> to_string_keys()
        {:ok, spec, json_schema}

      :error ->
        :error
    end
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp to_string_keys(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), to_string_keys(v)} end)

  defp to_string_keys(list) when is_list(list), do: Enum.map(list, &to_string_keys/1)
  defp to_string_keys(val), do: val

  defp validate_experience_tree(steps, param_schemas, param_sems, atoms_by_name)
       when is_map(steps) do
    u13_sems = MapSet.new(Abilities.spatial_sems() ++ @u13_non_spatial_sems)

    ctx = %{
      param_schemas: param_schemas,
      param_sems: param_sems,
      atoms_by_name: atoms_by_name,
      u13_sems: u13_sems
    }

    init_acc = %{
      errs: [],
      used_params: MapSet.new(),
      max_depth: 0,
      atom_steps: 0,
      exec_steps: 0
    }

    {_defined, _given, acc} = flow_tree(steps, %{}, MapSet.new(), 1, "steps", init_acc, ctx)

    errs = Enum.reverse(acc.errs)

    errs =
      errs
      |> append_if(acc.max_depth > Formats.max_tree_depth(), :tree_too_deep)
      |> append_if(acc.atom_steps > Formats.max_tree_steps(), :tree_too_many_steps)
      |> append_if(acc.exec_steps == 0, :tree_empty)

    unused =
      param_schemas
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(acc.used_params, &1))
      |> Enum.map(&{:unused_param, &1})

    case errs ++ unused do
      [] -> :ok
      all_errs -> {:error, all_errs}
    end
  end

  defp validate_experience_tree(_, _, _, _), do: {:error, [:invalid_steps]}

  defp flow_tree(%{"do_in_order" => children}, defined, given, depth, path, acc, ctx)
       when is_list(children) do
    acc = %{acc | max_depth: max(acc.max_depth, depth)}

    children
    |> Enum.with_index()
    |> Enum.reduce({defined, given, acc}, fn {child, i}, {d, g, a} ->
      flow_tree(child, d, g, depth + 1, "#{path}.do_in_order[#{i}]", a, ctx)
    end)
  end

  defp flow_tree(%{"try_in_order" => children}, defined, given, depth, path, acc, ctx)
       when is_list(children) do
    acc = %{acc | max_depth: max(acc.max_depth, depth)}

    if children == [] do
      {defined, given, acc}
    else
      {branch_results, acc} =
        children
        |> Enum.with_index()
        |> Enum.map_reduce(acc, fn {child, i}, a ->
          {bd, bg, next_a} =
            flow_tree(child, defined, given, depth + 1, "#{path}.try_in_order[#{i}]", a, ctx)

          {{bd, bg}, next_a}
        end)

      # try_in_order 之后仅保留每条分支都定义且产出原子一致的名称；given 取并集防重名。
      common_defined =
        branch_results
        |> Enum.map(&elem(&1, 0))
        |> intersect_defined_maps()

      merged_given =
        branch_results
        |> Enum.map(&elem(&1, 1))
        |> Enum.reduce(given, &MapSet.union/2)

      {common_defined, merged_given, acc}
    end
  end

  defp flow_tree(
         %{"repeat" => %{"times" => times, "body" => body}},
         defined,
         given,
         depth,
         path,
         acc,
         ctx
       ) do
    acc = %{acc | max_depth: max(acc.max_depth, depth)}
    times_schema = %{"type" => "integer", "minimum" => 1, "maximum" => 20}
    acc = check_non_atom_value(times, times_schema, "#{path}.repeat.times", defined, acc, ctx)
    flow_tree(body, defined, given, depth + 1, "#{path}.repeat.body", acc, ctx)
  end

  defp flow_tree(%{"wait_seconds" => secs}, defined, given, depth, path, acc, ctx) do
    acc = %{acc | max_depth: max(acc.max_depth, depth), exec_steps: acc.exec_steps + 1}
    wait_schema = %{"type" => "integer", "minimum" => 1, "maximum" => 86_400}
    acc = check_non_atom_value(secs, wait_schema, "#{path}.wait_seconds", defined, acc, ctx)
    {defined, given, acc}
  end

  defp flow_tree(%{"do_listed" => listed}, defined, given, depth, path, acc, ctx) do
    acc = %{acc | max_depth: max(acc.max_depth, depth), exec_steps: acc.exec_steps + 1}

    acc =
      if Formats.param_ref?(listed) do
        p = listed["$param"]

        cond do
          not Map.has_key?(ctx.param_schemas, p) ->
            add_err(acc, {:unknown_param, p})

          Map.get(ctx.param_sems, p) != :route ->
            add_err(acc, {:do_listed_requires_route, p})

          true ->
            %{acc | used_params: MapSet.put(acc.used_params, p)}
        end
      else
        add_err(acc, {:do_listed_requires_param, path})
      end

    {defined, given, acc}
  end

  defp flow_tree(%{"atom" => atom_name} = step, defined, given, depth, path, acc, ctx)
       when is_binary(atom_name) do
    acc = %{
      acc
      | max_depth: max(acc.max_depth, depth),
        atom_steps: acc.atom_steps + 1,
        exec_steps: acc.exec_steps + 1
    }

    case Map.fetch(ctx.atoms_by_name, atom_name) do
      :error ->
        {defined, given, add_err(acc, {:unknown_atom, atom_name})}

      {:ok, atom_spec} ->
        args = Map.get(step, "args", %{})
        acc = validate_atom_step_args(atom_spec, args, path, defined, acc, ctx)

        case Map.fetch(step, "as") do
          :error ->
            {defined, given, acc}

          {:ok, as_name} ->
            cond do
              not is_binary(as_name) or not Regex.match?(@name_regex, as_name) ->
                {defined, given, add_err(acc, {:invalid_as_name, as_name})}

              map_size(atom_spec.result_schema) == 0 ->
                {defined, given, add_err(acc, {:as_without_result_schema, atom_name})}

              MapSet.member?(given, as_name) ->
                {defined, given, add_err(acc, {:duplicate_as, as_name})}

              true ->
                {Map.put(defined, as_name, atom_name), MapSet.put(given, as_name), acc}
            end
        end
    end
  end

  defp flow_tree(_bad, defined, given, depth, path, acc, _ctx) do
    acc = %{acc | max_depth: max(acc.max_depth, depth)}
    {defined, given, add_err(acc, {:invalid_tree_node, path})}
  end

  defp validate_atom_step_args(atom_spec, args, path, defined, acc, ctx) when is_map(args) do
    props = Map.get(atom_spec.parameters, "properties", %{})
    required = Map.get(atom_spec.parameters, "required", [])
    sem_by_str = Map.new(atom_spec.sem, fn {k, v} -> {Atom.to_string(k), v} end)

    missing = Enum.reject(required, &Map.has_key?(args, &1))
    extra = Enum.reject(Map.keys(args), &Map.has_key?(props, &1))

    acc =
      Enum.reduce(missing, acc, fn k, a ->
        add_err(a, {:missing_step_arg, "#{path}.args.#{k}"})
      end)

    acc =
      Enum.reduce(extra, acc, fn k, a ->
        add_err(a, {:unexpected_step_arg, "#{path}.args.#{k}"})
      end)

    Enum.reduce(args, acc, fn {k, val}, a ->
      case Map.fetch(props, k) do
        :error ->
          a

        {:ok, arg_schema} ->
          arg_sem = Map.get(sem_by_str, k)
          where = "#{path}.args.#{k}"
          check_atom_arg_value(val, arg_schema, arg_sem, where, defined, a, ctx)
      end
    end)
  end

  defp validate_atom_step_args(_atom_spec, _args, path, _defined, acc, _ctx) do
    add_err(acc, {:invalid_step_args, path})
  end

  defp check_atom_arg_value(val, arg_schema, arg_sem, where, defined, acc, ctx) do
    cond do
      Formats.param_ref?(val) ->
        check_param_ref(val["$param"], arg_schema, where, acc, ctx)

      Formats.result_ref?(val) ->
        check_result_ref(val["$result"], val["path"], arg_schema, where, defined, acc, ctx)

      MapSet.member?(ctx.u13_sems, arg_sem) ->
        # 可空参数显式传 null 表示本分支不使用（如 travel.entity_id = nil 或 read_catalog.definition = nil）。
        if val == nil and Formats.nullable_schema?(arg_schema) do
          acc
        else
          add_err(acc, {:literal_in_way, where})
        end

      true ->
        case Formats.validate_value(arg_schema, val, where) do
          [] -> acc
          _ -> add_err(acc, {:invalid_literal, where})
        end
    end
  end

  defp check_non_atom_value(val, schema, where, defined, acc, ctx) do
    cond do
      Formats.param_ref?(val) ->
        check_param_ref(val["$param"], schema, where, acc, ctx)

      Formats.result_ref?(val) ->
        check_result_ref(val["$result"], val["path"], schema, where, defined, acc, ctx)

      true ->
        case Formats.validate_value(schema, val, where) do
          [] -> acc
          _ -> add_err(acc, {:invalid_literal, where})
        end
    end
  end

  defp check_param_ref(p, arg_schema, where, acc, ctx) do
    case Map.fetch(ctx.param_schemas, p) do
      :error ->
        add_err(acc, {:unknown_param, p})

      {:ok, p_schema} ->
        acc = %{acc | used_params: MapSet.put(acc.used_params, p)}

        if Formats.fits?(p_schema, arg_schema) do
          acc
        else
          add_err(acc, {:param_type_mismatch, {p, where}})
        end
    end
  end

  defp check_result_ref(ref_name, rpath, arg_schema, where, defined, acc, ctx) do
    case Map.fetch(defined, ref_name) do
      :error ->
        add_err(acc, {:result_not_defined, ref_name})

      {:ok, producer_atom} ->
        producer_spec = Map.fetch!(ctx.atoms_by_name, producer_atom)

        case Formats.resolve_result_path(producer_spec.result_schema, rpath) do
          :error ->
            add_err(acc, {:result_path_unknown, {ref_name, rpath}})

          {:ok, res_schema} ->
            if Formats.result_fits?(res_schema, arg_schema) do
              acc
            else
              add_err(acc, {:result_type_mismatch, {ref_name, rpath, where}})
            end
        end
    end
  end

  defp intersect_defined_maps([first | rest]) do
    Enum.reduce(rest, first, fn map, acc ->
      Map.filter(acc, fn {k, atom} -> Map.get(map, k) == atom end)
    end)
  end

  defp add_err(acc, reason), do: %{acc | errs: [reason | acc.errs]}
  defp append_if(list, true, item), do: list ++ [item]
  defp append_if(list, false, _item), do: list

  # ---------------------------------------------------------------- 内部：通用解析辅助

  defp check_non_empty_string(v, _err) when is_binary(v) do
    if String.trim(v) != "", do: :ok, else: {:error, [:empty_string]}
  end

  defp check_non_empty_string(_v, err), do: {:error, [err]}

  defp check_unique_region_name(store, name) do
    if Map.has_key?(Store.named_regions(store), name),
      do: {:error, [{:region_name_taken, name}]},
      else: :ok
  end

  defp check_unique_source_name(store, name) do
    if Map.has_key?(Store.named_sources(store), name),
      do: {:error, [{:source_name_taken, name}]},
      else: :ok
  end

  defp parse_region_corners(%{"x0" => x0, "z0" => z0, "x1" => x1, "z1" => z1})
       when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) do
    if x0 <= x1 and z0 <= z1,
      do: {:ok, [x0, z0], [x1, z1]},
      else: {:error, [:invalid_region_bounds]}
  end

  defp parse_region_corners(%{"min" => [x0, z0], "max" => [x1, z1]})
       when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) do
    if x0 <= x1 and z0 <= z1,
      do: {:ok, [x0, z0], [x1, z1]},
      else: {:error, [:invalid_region_bounds]}
  end

  defp parse_region_corners(_), do: {:error, [:invalid_region_bounds]}

  defp check_valid_box([[x0, y0, z0], [x1, y1, z1]], err)
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
              is_integer(y1) and is_integer(z1) do
    if x0 <= x1 and y0 <= y1 and z0 <= z1, do: :ok, else: {:error, [err]}
  end

  defp check_valid_box(_, err), do: {:error, [err]}

  defp parse_outcome("done"), do: {:ok, :done}
  defp parse_outcome("given_up"), do: {:ok, :given_up}
  defp parse_outcome(other), do: {:error, [{:invalid_outcome, other}]}

  defp parse_window(%{"day" => day, "from" => from, "to" => to}, now) do
    with {:ok, d} <- parse_day(day, now),
         {:ok, f} <- parse_minute(from),
         {:ok, t} <- parse_minute(to) do
      if f < t and f >= 0 and t <= 1440 do
        {:ok, %{day: d, from: f, to: t}}
      else
        {:error, :invalid_window}
      end
    end
  end

  defp parse_window(_, _now), do: {:error, :invalid_window}

  defp parse_game_time(%{"day" => day, "time" => time}, now) do
    with {:ok, d} <- parse_day(day, now),
         {:ok, m} <- parse_minute(time) do
      {:ok, %{day: d, minute: m}}
    end
  end

  defp parse_game_time(%{"day" => day, "minute" => m}, now) when is_integer(m) and m in 0..1440 do
    with {:ok, d} <- parse_day(day, now), do: {:ok, %{day: d, minute: m}}
  end

  defp parse_game_time(_, _now), do: {:error, :invalid_time}

  defp parse_day("today", now), do: {:ok, now.day}
  defp parse_day("tomorrow", now), do: {:ok, now.day + 1}
  defp parse_day(d, _now) when is_integer(d), do: {:ok, d}
  defp parse_day(_, _now), do: {:error, :invalid_day}

  defp parse_minute("24:00"), do: {:ok, 1440}

  defp parse_minute(str) when is_binary(str) do
    case Regex.run(@hhmm_regex, str) do
      [_, hh, mm] -> {:ok, String.to_integer(hh) * 60 + String.to_integer(mm)}
      _ -> {:error, :invalid_time}
    end
  end

  defp parse_minute(m) when is_integer(m) and m in 0..1440, do: {:ok, m}
  defp parse_minute(_), do: {:error, :invalid_time}
end
