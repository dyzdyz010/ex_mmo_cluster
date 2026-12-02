defmodule NpcServer.Skills.HouseDesign do
  @moduledoc """
  全局系统功能：有界住宅设计会话（技能名 `design_house`）。发布条件是住宅验收，只适用于住宅；
  其他建筑类型应是各自的设计技能，不复用这里的验收。调用方在技能 worker 中同步调用，不占用 Body 节拍。
  草稿复用 Prefab.Draft；完整 Responses 消息与工具结果只属于本次会话，世界仍由 World 裁决。
  住宅验收是本技能的发布条件，不增加 D1 或 World 的发布、放置权限。
  token 预算按响应 usage 累计，超限响应不执行工具；这不是单次请求前的费用硬封顶。
  缺失 usage 时停止，metrics.usage_complete 为 false，已知累计值不会伪装成完整用量。
  """
  require Logger
  alias VoxelRegion.{Prefab, World, Spatial}
  alias VoxelRegion.Prefab.Draft
  alias SceneServer.{PrefabDesigner, Movement.Scene}
  alias SceneServer.PrefabDesigner.Check
  alias NpcServer.{Abilities, Context, Memory, Perception}

  @metrics %{
    request_count: 0,
    rounds: 0,
    input_tokens: 0,
    output_tokens: 0,
    total_tokens: 0,
    failed_checks: 0,
    usage_complete: true
  }

  @behaviour NpcServer.Skill
  @impl true
  def definition(_profile) do
    reach = Perception.reach()

    %{
      description:
        "多轮设计一栋住宅：在无界面工作台组合目录部件、修改宏格、查看并检查，成功返回已发布定义 id。不会放到地图上。" <>
          "anchor_micro 所在宏格各轴离自己不超过 #{reach} 米，否则以 too_far 结束。",
      en_description:
        "Design a house over multiple workbench rounds by combining catalog parts, editing macro cells, and running checks; returns the published definition id without placing it on the map. " <>
          "The anchor_micro macro cell must be within #{reach} m of me on each axis, otherwise it ends with too_far. " <>
          "Done: one final result when it ends (verb is the skill name, data the skill result).",
      parameters: %{
        type: "object",
        properties: Map.put(NpcServer.Skill.placement_properties(), :goal, %{type: "string"}),
        required: ["goal", "anchor_micro", "orientation"],
        additionalProperties: false
      },
      sem: %{goal: :open, anchor_micro: :site, orientation: :site},
      result_schema: %{}
    }
  end

  # 复杂多层建筑的单轮几何 edit 可能生成大量输出 token，耗时超过 Http 缺省 60s；
  # 设计工作台运行在后台技能进程里，使用 :background 车道与 300s 单轮超时（可用 NPC_HOUSE_DESIGN_TIMEOUT_MS 覆写），
  # 并支持可选 NPC_HOUSE_DESIGN_THINKING=disabled 关闭思考模式以加快多层建筑的 edit → check → repair 迭代。
  @design_timeout_ms 300_000

  @impl true
  def run(context, %{"goal" => goal, "anchor_micro" => anchor, "orientation" => o}, config)
      when is_binary(goal) and byte_size(goal) > 0 do
    raw_endpoint =
      Map.get(context.profile, :endpoint) || Map.get(context.profile, :outer_endpoint)

    endpoint =
      if is_map(raw_endpoint) do
        raw_endpoint
        |> Map.put_new(:timeout_ms, design_timeout_ms())
        |> Map.put(:lane, :background)
        |> maybe_put_design_thinking()
      else
        nil
      end

    with %{} <- endpoint || {:error, :missing_endpoint},
         {:ok, anchor} <- NpcServer.Skill.anchor(anchor, o) do
      Logger.info(
        "npc_house_design_start cid=#{inspect(context.actor.cid)} anchor=#{inspect(anchor)} ori=#{o} chat_api=#{chat_completions_endpoint?(endpoint)}"
      )

      run(
        Map.merge(context, %{
          endpoint: endpoint,
          labels: Map.get(config, :labels, %{}),
          budget: Map.fetch!(config, :budget)
        }),
        %{goal: goal, anchor: anchor, orientation: o}
      )
    else
      {:error, reason} ->
        Logger.warning(
          "npc_house_design_rejected cid=#{inspect(context.actor.cid)} reason=#{inspect(reason)}"
        )

        {:error, reason, @metrics}
    end
  end

  def run(_, _, _), do: {:error, :invalid_skill_arguments, @metrics}

  @doc """
  返回发布结果或明确失败及实际模型计量；模型请求由 context.request 注入。
  锚点宏格任一轴离自身超过 `Perception.reach/0` 时以 `:too_far` 结束：不读 site、不做检查、不发模型请求
  （远处读世界会触发冷区域生成）。
  """
  def run(context, args) do
    if within_reach?(context.actor.position, args.anchor) do
      design(context, args)
    else
      Logger.warning(
        "npc_house_design_too_far cid=#{inspect(context.actor.cid)} pos=#{inspect(context.actor.position)} anchor_cell=#{inspect(anchor_cell(args.anchor))}"
      )

      {:error, :too_far, @metrics}
    end
  end

  # 守卫与 site 读取共用同一个锚点宏格。
  defp within_reach?(position, anchor) do
    Enum.zip(anchor_cell(anchor), Tuple.to_list(position))
    |> Enum.all?(fn {c, p} -> abs(c - p) <= Perception.reach() end)
  end

  # 锚点所在的宏格 [x, y, z]（micro → macro 换算只用 `VoxelRegion.Damage.macro/1` 这一处，Trees 的锚点格同用它）。
  defp anchor_cell(anchor), do: Tuple.to_list(VoxelRegion.Damage.macro(%{micro: anchor}))

  defp design(context, args) do
    context =
      Map.put(
        context,
        :memory,
        Map.get(Map.get(context, :profile, %{}), :memory, DataService.NpcMemory)
      )

    catalog = World.prefab_catalog(context.world)
    properties = World.material_catalog(context.world)
    scene = Scene.design_context(context.scene)

    initial = %{
      goal: args.goal,
      anchor_micro: args.anchor,
      orientation: args.orientation,
      session_budget: context.budget,
      draft: %{macro_cells: 0, micro_cells: 0, child_slots: []},
      orientations: %{
        columns: [:id, :local_x_direction, :local_y_direction, :local_z_direction],
        rows:
          for(
            o <- 0..23,
            do: [o | Enum.map([{1, 0, 0}, {0, 1, 0}, {0, 0, 1}], &Prefab.point(&1, {0, 0, 0}, o))]
          )
      },
      self: %{
        entity_id: context.actor.cid,
        position: context.actor.position,
        eye_m: context.actor.eye,
        body: Context.body(scene.profile)
      },
      coordinates: Context.coordinates(),
      site: site(context, args.anchor),
      spawn_probes_m: scene.probes,
      materials:
        for(
          {id, row} <- Enum.sort(properties.materials),
          do: %{
            id: id,
            name: row["display_name"],
            blocks_movement: MmoContracts.VoxelMaterialCatalog.blocks_movement?(id)
          }
        ),
      limits: Prefab.limits(),
      catalog: catalog_rows(catalog, properties, context.labels)
    }

    state = %{
      draft: Draft.new(),
      history: [%{"role" => "user", "content" => encode(initial)}],
      metrics: @metrics,
      last_check: nil,
      profile: scene.profile
    }

    loop(context, args, state)
  end

  # 只报告锚点下层与起层的有限观测；未采样附件、上层或窗口外不推断为空。
  defp site(context, anchor) do
    [x, y, z] = anchor_cell(anchor)
    cells = for yy <- (y - 1)..y, xx <- x..(x + 15), zz <- z..(z + 15), do: {xx, yy, zz}
    snapshot = World.material_snapshot(context.world, [context.actor.cid], cells, :micro)

    layers =
      for yy <- (y - 1)..y do
        rows = Enum.filter(snapshot.probe_occupancy, &(Enum.at(&1.cell, 1) == yy))
        values = Enum.map(rows, &Map.take(&1, [:material, :refined, :placed_by])) |> Enum.uniq()

        case values do
          [%{refined: false} = uniform] ->
            %{macro_y: yy, uniform: uniform}

          _ ->
            normal =
              for row <- rows,
                  not row.refined,
                  row.material != 0 or row.placed_by != nil,
                  do: [Enum.at(row.cell, 0), Enum.at(row.cell, 2), row.material, row.placed_by]

            %{
              macro_y: yy,
              normal_columns: [:x, :z, :material, :placed_by],
              normal: normal,
              refined: for(row <- rows, row.refined, do: Perception.compact_refined(row)),
              unlisted: :air_unowned_unrefined
            }
        end
      end

    %{
      bounds_macro: {{x, y - 1, z}, {x + 16, y + 1, z + 16}},
      sampled_cells: length(cells),
      world_seq: snapshot.seq,
      material_balances: snapshot.material_balances,
      layers: layers,
      attachments: :not_sampled,
      outside: :unknown
    }
  end

  # 目录行的尺寸与材料单只在 Perception.prefab_row/3 计算；这里只加上设计会话用的十六进制 id 与调用方标签。
  # 大世界目录（数百个未加标签预制件）时保留全部已标注条目并截断未标注条目至 30 条，避免首轮提示词膨胀。
  @unlabeled_catalog_cap 30

  defp catalog_rows(catalog, properties, labels) do
    {labeled, unlabeled} =
      catalog
      |> Enum.sort()
      |> Enum.split_with(fn {id, _desc} ->
        Map.has_key?(labels, Base.encode16(id, case: :lower))
      end)

    selected = labeled ++ Enum.take(unlabeled, @unlabeled_catalog_cap)

    for {id, descriptor} <- selected do
      hex = Base.encode16(id, case: :lower)
      row = Perception.prefab_row(id, descriptor, properties)

      %{
        id: hex,
        label: Map.get(labels, hex),
        summary: row.summary,
        size_m: row.size_m,
        materials: row.materials
      }
    end
  end

  defp loop(context, args, state) do
    cond do
      state.metrics.rounds >= context.budget.rounds -> failed(:round_budget, state)
      state.metrics.total_tokens >= context.budget.tokens -> failed(:token_budget, state)
      true -> request(context, args, state)
    end
  end

  defp request(context, args, state) do
    with {:ok, actor} <- context.actor.refresh.(context.actor.player, context.actor.identity) do
      request_current(%{context | actor: actor}, args, state)
    else
      {:error, reason} -> failed(reason, state)
    end
  end

  defp request_current(context, args, state) do
    chat_api? = chat_completions_endpoint?(context.endpoint)

    {state, body} =
      if chat_api? do
        {state, chat_body(context, args, state)}
      else
        turn_user = %{"role" => "user", "content" => encode(turn_context(context, args, state))}

        {state,
         %{
           model: context.endpoint.model,
           instructions: instructions(),
           input: state.history ++ [turn_user],
           tools: tools(),
           tool_choice: "required",
           parallel_tool_calls: false,
           store: false,
           reasoning: %{effort: Map.get(context.endpoint, :effort, "low")},
           max_output_tokens:
             min(
               context.budget.max_output_tokens,
               context.budget.tokens - state.metrics.total_tokens
             )
         }}
      end

    state = update_in(state.metrics.request_count, &(&1 + 1))

    case context.request.(context.endpoint, body) do
      {:ok, response} ->
        state = update_in(state.metrics.rounds, &(&1 + 1))

        case usage(response, state.metrics) do
          {:ok, metrics} when metrics.total_tokens <= context.budget.tokens ->
            state = %{state | metrics: metrics}

            case call(response, chat_api?) do
              {:ok, id, name, params, assistant_items} ->
                state = %{state | history: state.history ++ assistant_items}

                case execute(name, params, context, args, state) do
                  {:continue, result, next} ->
                    extra =
                      case result do
                        %{check: %{reasons: reasons}} -> " reasons=#{inspect(reasons)}"
                        %{ok: false, error: err} -> " error=#{inspect(err)}"
                        _ -> ""
                      end

                    Logger.info(
                      "npc_house_design_step cid=#{inspect(context.actor.cid)} round=#{next.metrics.rounds} tool=#{name} ok=#{inspect(Map.get(result, :ok))} failed_checks=#{next.metrics.failed_checks} tokens=#{next.metrics.total_tokens}#{extra}"
                    )

                    result =
                      Map.put(result, :remaining_budget, %{
                        rounds: context.budget.rounds - next.metrics.rounds,
                        tokens: context.budget.tokens - next.metrics.total_tokens
                      })

                    output =
                      if chat_api? do
                        # 只把纯工具结果存入历史；每轮最新记忆与自身状态由 chat_body/3 仅附加在当前末条消息上，避免历史按轮次二次膨胀。
                        %{
                          "role" => "tool",
                          "tool_call_id" => id,
                          "content" => encode(result)
                        }
                      else
                        %{
                          "type" => "function_call_output",
                          "call_id" => id,
                          "output" => encode(result)
                        }
                      end

                    loop(context, args, %{next | history: next.history ++ [output]})

                  {:done, result} ->
                    def_hex =
                      case result[:definition_id] do
                        <<_::256>> = bin -> Base.encode16(bin, case: :lower)
                        other -> inspect(other)
                      end

                    Logger.info(
                      "npc_house_design_published cid=#{inspect(context.actor.cid)} definition_id=#{def_hex} rounds=#{state.metrics.rounds} tokens=#{state.metrics.total_tokens}"
                    )

                    {:ok, Map.put(result, :metrics, state.metrics)}
                end

              {:error, reason} ->
                failed(reason, state)
            end

          {:ok, metrics} ->
            failed(:token_budget, %{state | metrics: metrics})

          {:error, reason} ->
            failed(reason, put_in(state.metrics.usage_complete, false))
        end

      {:error, reason} ->
        failed({:request_failed, reason}, put_in(state.metrics.usage_complete, false))
    end
  end

  defp turn_context(context, args, state) do
    query =
      args.goal <>
        " " <> inspect(check_summary(state.last_check), limit: 20, printable_limit: 300)

    %{
      current_memory: Memory.context(context.memory, context.actor.cid, query),
      current_self: %{
        entity_id: context.actor.cid,
        position: context.actor.position,
        eye_m: context.actor.eye
      }
    }
  end

  defp chat_completions_endpoint?(%{api: :openai}), do: true

  defp chat_completions_endpoint?(%{url: url}) when is_binary(url),
    do: String.contains?(url, "/chat/completions")

  defp chat_completions_endpoint?(_), do: false

  defp chat_body(context, args, state) do
    chat_tools =
      Enum.map(tools(), fn t ->
        %{
          "type" => "function",
          "function" => %{
            "name" => t.name,
            "description" => t.description,
            "parameters" => t.parameters
          }
        }
      end)

    turn_ctx = turn_context(context, args, state)
    history = attach_chat_turn_context(state.history, turn_ctx)

    base = %{
      model: context.endpoint.model,
      messages: [%{"role" => "system", "content" => instructions()} | history],
      tools: chat_tools,
      tool_choice: "auto",
      max_tokens:
        min(context.budget.max_output_tokens, context.budget.tokens - state.metrics.total_tokens)
    }

    # 关思考（`endpoint.thinking == "disabled"`）时发 DeepSeek 的 `thinking` 开关、不发 `reasoning_effort`（与 NpcServer.Jev 同契约）。
    case Map.get(context.endpoint, :thinking) do
      "disabled" ->
        Map.put(base, :thinking, %{type: "disabled"})

      _ ->
        effort =
          Map.get(context.endpoint, :reasoning_effort) || Map.get(context.endpoint, :effort) ||
            "low"

        Map.put(base, :reasoning_effort, to_string(effort))
    end
  end

  # 仅将本轮记忆与自身状态临时附着在最后一条消息上（首轮拼入初始 user，后续合并进最新 tool JSON），
  # 保持 OpenAI Chat Completions 角色序列不变且杜绝历史 token 二次增长。
  defp attach_chat_turn_context([%{"role" => "user", "content" => initial_json}], turn_ctx) do
    [%{"role" => "user", "content" => initial_json <> "\n" <> encode(turn_ctx)}]
  end

  defp attach_chat_turn_context(history, turn_ctx) when history != [] do
    {prefix, [last]} = Enum.split(history, -1)

    updated =
      case last do
        %{"role" => "tool", "content" => raw} when is_binary(raw) ->
          case Jason.decode(raw) do
            {:ok, %{} = map} -> %{last | "content" => encode(Map.merge(map, turn_ctx))}
            _ -> %{last | "content" => raw <> "\n" <> encode(turn_ctx)}
          end

        _ ->
          last
      end

    prefix ++ [updated]
  end

  defp attach_chat_turn_context(history, _turn_ctx), do: history

  defp design_timeout_ms do
    case System.get_env("NPC_HOUSE_DESIGN_TIMEOUT_MS") do
      val when is_binary(val) and val != "" ->
        case Integer.parse(val) do
          {n, ""} when n > 0 -> n
          _ -> @design_timeout_ms
        end

      _ ->
        @design_timeout_ms
    end
  end

  defp maybe_put_design_thinking(endpoint) do
    case System.get_env("NPC_HOUSE_DESIGN_THINKING") do
      "disabled" -> Map.put(endpoint, :thinking, "disabled")
      "enabled" -> Map.delete(endpoint, :thinking)
      _ -> endpoint
    end
  end

  defp usage(
         %{
           "usage" => %{
             "input_tokens" => input,
             "output_tokens" => output,
             "total_tokens" => total
           }
         },
         metrics
       )
       when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 and
              total == input + output do
    {:ok,
     %{
       metrics
       | input_tokens: metrics.input_tokens + input,
         output_tokens: metrics.output_tokens + output,
         total_tokens: metrics.total_tokens + total
     }}
  end

  defp usage(
         %{
           "usage" => %{
             "prompt_tokens" => input,
             "completion_tokens" => output
           }
         },
         metrics
       )
       when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
    {:ok,
     %{
       metrics
       | input_tokens: metrics.input_tokens + input,
         output_tokens: metrics.output_tokens + output,
         total_tokens: metrics.total_tokens + input + output
     }}
  end

  defp usage(_, _), do: {:error, :usage_unavailable}

  # 与父脑共用的工具：定义（strict）与译码都取自 Abilities；它们只读世界或读写本角色的记忆。
  # 本会话自有的 edit / view / slice / check / publish 不改 strict（ops 的可选字段若改 nullable 是独立的契约变化）。
  @shared ~w(look inspect remember recall search_memory)
  @shared_profile %{groups: [:sense, :memory]}
  @tools ~w(edit view slice check publish) ++ @shared

  defp call(%{"choices" => [%{"finish_reason" => "length"} | _]}, true),
    do: {:error, :truncated}

  defp call(%{"choices" => [%{"message" => %{"tool_calls" => [tc | _]} = msg} | _]}, true) do
    id = tc["id"]
    name = get_in(tc, ["function", "name"])
    raw_args = get_in(tc, ["function", "arguments"])

    assistant_msg =
      %{
        "role" => "assistant",
        "content" => msg["content"],
        "tool_calls" => [tc]
      }
      |> then(fn m ->
        if is_binary(msg["reasoning_content"]),
          do: Map.put(m, "reasoning_content", msg["reasoning_content"]),
          else: m
      end)

    cond do
      not is_binary(id) ->
        {:error, :expected_one_tool}

      name not in @tools ->
        {:error, {:unknown_tool, name}}

      true ->
        case Jason.decode(raw_args || "{}") do
          {:ok, %{} = params} -> {:ok, id, name, params, [assistant_msg]}
          _ -> {:error, :invalid_tool_arguments}
        end
    end
  end

  defp call(%{"choices" => _}, true), do: {:error, :expected_one_tool}

  defp call(%{"output" => output} = response, false) when is_list(output) do
    case NpcServer.Responses.function_calls(response) do
      [%{call_id: id, name: name, arguments: arguments}] when is_binary(id) ->
        cond do
          name not in @tools -> {:error, {:unknown_tool, name}}
          match?({:ok, _}, arguments) -> {:ok, id, name, elem(arguments, 1), output}
          true -> arguments
        end

      _ ->
        {:error, :expected_one_tool}
    end
  end

  defp call(_, _), do: {:error, :invalid_model_response}

  defp failed(reason, state) do
    Logger.warning(
      "npc_house_design_failed reason=#{inspect(reason)} rounds=#{state.metrics.rounds} tokens=#{state.metrics.total_tokens} failed_checks=#{state.metrics.failed_checks}"
    )

    {:error, reason, Map.put(state.metrics, :last_check, check_summary(state.last_check))}
  end

  defp check_summary(nil), do: nil

  defp check_summary(checked),
    do: %{
      passed: checked.passed,
      reasons: checked.reasons,
      world_seq: checked.world_seq,
      route: route_summary(checked.report.route),
      endpoints: Map.get(checked.report, :endpoints),
      headroom: checked.report.headroom.inside
    }

  defp route_summary({:ok, path}), do: %{status: :reachable, steps: length(path)}
  defp route_summary(other), do: other

  defp execute(name, params, context, _, state) when name in @shared do
    case Abilities.command(name, params, state.metrics.rounds, @shared_profile) do
      %{verb: :invalid_tool_arguments} -> rejected(:invalid_tool_arguments, state)
      command -> shared(command, context, state)
    end
  end

  defp execute("edit", %{"ops" => ops}, _, _, state) do
    case Draft.edit(state.draft, ops) do
      {:ok, draft} ->
        {:continue,
         %{
           ok: true,
           macro_cells: length(draft.macro_cells),
           micro_cells: length(draft.cells),
           child_slots: Enum.map(draft.children, & &1.slot)
         }, %{state | draft: draft, last_check: nil}}

      {:error, reason} ->
        extra =
          case failed_edit_op_index(state.draft, ops) do
            {idx, op} -> %{failed_op_index: idx, failed_op: op}
            nil -> %{}
          end

        {:continue, Map.merge(%{ok: false, error: reason}, extra), state}
    end
  end

  defp execute("view", params, context, _, state) when map_size(params) == 0 do
    with {:ok, bytes} <- draft_bytes(state.draft),
         {:ok, id, geometry, diagnostics} <-
           World.preview_prefab(context.world, bytes),
         {:ok, views} <- Check.view(geometry) do
      {:continue,
       %{
         ok: true,
         definition_id: id,
         scope: :draft_local,
         views: views,
         diagnostics: preview_output(diagnostics),
         components: state.draft.children
       }, state}
    else
      {:error, reason} -> rejected(reason, state)
    end
  end

  defp execute("slice", %{"target" => target, "axis" => axis, "at" => at}, context, _, state) do
    with {:ok, id, geometry, scope} <- slice_target(target, context, state.draft),
         {:ok, section} <- Check.slice(geometry, axis, at) do
      {:continue, %{ok: true, definition_id: id, scope: scope, section: section}, state}
    else
      {:error, reason} -> rejected(reason, state)
    end
  end

  defp execute("check", params, context, args, state) do
    with {:ok, opts} <- check_options(params),
         {:ok, report} <-
           PrefabDesigner.check(
             context.world,
             context.scene,
             context.actor,
             state.draft,
             Keyword.merge(opts, anchor: args.anchor, orientation: args.orientation)
           ) do
      checked = acceptance(report, state.profile, opts)

      metrics =
        if checked.passed,
          do: state.metrics,
          else: %{state.metrics | failed_checks: state.metrics.failed_checks + 1}

      {:continue, %{ok: true, check: check_output(checked)},
       %{state | last_check: checked, metrics: metrics}}
    else
      {:error, reason} ->
        state = %{
          state
          | last_check: nil,
            metrics: %{state.metrics | failed_checks: state.metrics.failed_checks + 1}
        }

        if reason == :overlapping_definition do
          overlaps =
            with {:ok, bytes} <- draft_bytes(state.draft),
                 {:ok, _, _, diagnostics} <- World.preview_prefab(context.world, bytes) do
              preview_output(diagnostics).overlaps
            else
              _ -> nil
            end

          {:continue, %{ok: false, error: reason, overlaps: overlaps}, state}
        else
          rejected(reason, state)
        end
    end
  end

  defp execute("publish", params, context, _, %{last_check: %{passed: true} = checked} = state)
       when map_size(params) == 0 do
    with {:ok, id, compiled} <- compile(context, state.draft),
         true <- id == checked.definition_id,
         {:ok, ^id} <- PrefabDesigner.publish(context.world, context.actor, state.draft) do
      {:done, %{definition_id: id, summary: compiled.summary, check: checked}}
    else
      false -> rejected(:check_required, state)
      {:error, reason} -> rejected(reason, state)
    end
  end

  defp execute("publish", params, _, _, state) when map_size(params) == 0,
    do: rejected(if(state.last_check == nil, do: :check_required, else: :check_failed), state)

  defp execute(_, _, _, _, state), do: rejected(:invalid_tool_arguments, state)

  defp shared(%{verb: verb} = command, context, state) when verb in [:look, :inspect] do
    with {:ok, actor} <- context.actor.refresh.(context.actor.player, context.actor.identity),
         {_, _} = call <- Perception.prepare(actor.position, command),
         {:ok, data} <- Perception.read(context.world, actor.cid, call) do
      [result] = Perception.project(%{verb: verb, status: :done, data: data}, [], actor.position)
      {:continue, %{ok: true, observation: result.data, self_position_m: actor.position}, state}
    else
      nil -> rejected(:invalid_perception_bounds, state)
      {:error, reason} -> rejected(reason, state)
    end
  end

  defp shared(command, context, state) do
    with {:ok, actor} <- context.actor.refresh.(context.actor.player, context.actor.identity) do
      outcome = Memory.execute(context.memory, actor.cid, actor.position, command)
      {:continue, %{ok: outcome.status == :done, memory: outcome}, state}
    else
      {:error, reason} -> rejected(reason, state)
    end
  end

  defp rejected(reason, state), do: {:continue, %{ok: false, error: reason}, state}

  # 仅在原子编辑失败路径上定位首个非法 op，避免模型面对整批 ops 盲猜。
  defp failed_edit_op_index(draft, ops) when is_list(ops) do
    ops
    |> Enum.with_index()
    |> Enum.reduce_while(draft, fn {op, idx}, acc ->
      case Draft.edit(acc, [op]) do
        {:ok, next} -> {:cont, next}
        {:error, _} -> {:halt, {idx, op}}
      end
    end)
    |> case do
      {idx, op} -> {idx, op}
      _ -> nil
    end
  end

  defp failed_edit_op_index(_, _), do: nil

  defp compile(context, draft) do
    with {:ok, bytes} <- draft_bytes(draft),
         do: World.compile_prefab(context.world, bytes)
  end

  defp draft_bytes(draft) do
    if draft.cells == [] and draft.macro_cells == [] and draft.children == [] and
         draft.attachments == [],
       do: {:error, :empty_draft},
       else: {:ok, Prefab.encode(draft)}
  end

  defp slice_target("draft", context, draft) do
    with {:ok, bytes} <- draft_bytes(draft),
         {:ok, id, geometry, _} <- World.preview_prefab(context.world, bytes),
         do: {:ok, id, geometry, :draft_local}
  end

  defp slice_target(target, context, _) when is_binary(target) do
    case Base.decode16(target, case: :mixed) do
      {:ok, <<id::binary-size(32)>>} ->
        with {:ok, compiled} <- World.prefab_geometry(context.world, id),
             do: {:ok, id, compiled, :catalog_local}

      _ ->
        {:error, :definition_not_found}
    end
  end

  defp slice_target(_, _, _), do: {:error, :invalid_view}

  defp preview_output(diagnostics),
    do:
      Map.update!(diagnostics, :overlaps, fn overlaps ->
        Map.new(overlaps, fn {kind, points} -> {kind, floating_cells(points)} end)
      end)

  defp check_options(%{"entry" => entry, "inside" => inside, "interiors" => rooms})
       when is_list(rooms) do
    with {:ok, entry} <- point(entry),
         {:ok, {x, y, z} = inside} <- point(inside),
         {:ok, rooms} <- rooms(rooms),
         true <-
           Enum.any?(
             rooms,
             &(y == &1.floor_y and x >= elem(&1.min, 0) and x < elem(&1.max, 0) and
                 z >= elem(&1.min, 1) and z < elem(&1.max, 1))
           ) do
      {:ok, [entry: entry, inside: inside, interiors: rooms]}
    else
      false -> {:error, :inside_outside_interiors}
      error -> error
    end
  end

  defp check_options(_), do: {:error, :invalid_check_arguments}

  defp point([x, y, z]) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {:ok, {x, y, z}}

  defp point(_), do: {:error, :invalid_check_arguments}

  defp rooms(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn
      %{"name" => name, "floor_y" => y, "min" => [x, z], "max" => [xx, zz]}, {:ok, acc}
      when is_binary(name) and is_integer(y) and is_integer(x) and is_integer(z) and
             is_integer(xx) and is_integer(zz) and xx > x and zz > z ->
        {:cont, {:ok, acc ++ [%{name: name, floor_y: y, min: {x, z}, max: {xx, zz}}]}}

      _, _ ->
        {:halt, {:error, :invalid_check_arguments}}
    end)
  end

  defp acceptance(report, profile, opts) do
    height = ceil(2 * profile.half_height * Spatial.micro_resolution())
    rooms = report.headroom.interiors

    headroom =
      is_integer(report.headroom.inside.clear_micro) and
        report.headroom.inside.clear_micro >= height and
        rooms != [] and
        Enum.all?(
          rooms,
          &(is_integer(&1.min_clear_micro) and &1.min_clear_micro >= height and
              &1.unknown_columns == 0)
        )

    floating = report.floating
    {lo, hi} = report.geometry_bounds
    {x, _, z} = opts[:entry]
    outside = x < elem(lo, 0) or x >= elem(hi, 0) or z < elem(lo, 2) or z >= elem(hi, 2)

    criteria = %{
      entry:
        criterion(outside, :outside_complete_geometry_xz, %{
          point: opts[:entry],
          bounds: report.geometry_bounds
        }),
      route: criterion(match?({:ok, [_ | _]}, report.route), :reachable_inside, report.route),
      headroom: criterion(headroom, %{min_clear_micro: height}, report.headroom),
      roof:
        criterion(
          report.roof != [] and Enum.all?(report.roof, & &1.complete),
          :all_declared_rooms_covered,
          report.roof
        ),
      floating:
        criterion(
          floating.status == :checked and floating.macro_cells == [] and
            floating.micro_cells == [],
          :connected_to_world_terrain,
          floating
        ),
      materials: criterion(report.materials.affordable, :enough_inventory, report.materials),
      placement:
        criterion(
          report.placement.conflicts == [],
          :no_occupancy_conflict,
          report.placement.conflicts
        ),
      spawn:
        criterion(
          Enum.all?(report.placement.spawn_probes, &(&1.status == :clear)),
          :clear_probe_columns,
          report.placement.spawn_probes
        )
    }

    reasons = for {name, %{passed: false}} <- Enum.sort(criteria), do: name

    %{
      passed: reasons == [],
      reasons: reasons,
      criteria: criteria,
      report: report,
      definition_id: report.definition_id,
      world_seq: report.world_seq
    }
  end

  defp criterion(passed, required, observed),
    do: %{passed: passed, required: required, observed: observed}

  # 模型只收一次诊断投影；完整逐格报告仍由 last_check 持有并用于验收和最终结果。
  defp check_output(checked) do
    criteria = Map.new(checked.criteria, fn {name, row} -> {name, Map.delete(row, :observed)} end)
    report = Map.update!(checked.report, :floating, &floating_output/1)
    %{checked | criteria: criteria, report: report}
  end

  defp floating_output(%{status: :checked, macro_cells: macros, micro_cells: micros}) do
    %{
      status: :checked,
      total_cells: length(macros) + length(micros),
      bounds_convention: :half_open_in_each_cell_resolution,
      sample_scope: :partial_coordinates_not_full_geometry,
      macro_cells: floating_cells(macros),
      micro_cells: floating_cells(micros)
    }
  end

  defp floating_output(report), do: report
  defp floating_cells([]), do: %{count: 0, bounds: nil, sample: []}

  defp floating_cells(cells) do
    lo = for axis <- 0..2, do: cells |> Enum.map(&elem(&1, axis)) |> Enum.min()
    hi = for axis <- 0..2, do: 1 + (cells |> Enum.map(&elem(&1, axis)) |> Enum.max())

    %{
      count: length(cells),
      bounds: {List.to_tuple(lo), List.to_tuple(hi)},
      sample: Enum.take(cells, 4)
    }
  end

  defp instructions do
    "Design a habitable voxel house by editing, viewing, checking, repairing, and publishing. Start with the new empty draft shown in the input. Call exactly one tool per turn. " <>
      "Draft macro boxes use inclusive integer bounds; 1 macro = 1 metre, 8 micro = 1 metre, Y is up. " <>
      "walls fills only the XZ perimeter over its Y range, never the floor or roof; add those explicitly with fill. " <>
      "clear deletes only macro cells; micro / micro_fill / micro_walls edit local micro cells (8 micro = 1 m; material 0 deletes micro cells; up to 32768 micro cells). Use micro_fill and micro_walls in open macro cells (never overlapping an occupied macro cell) to sculpt fine architecture and interiors: walkable 4-micro (0.5 m) stair steps, upturned overhanging eaves, balcony balustrades, arched doorways, carved window mullions, thin room partitions, chandeliers, tables, chairs, beds, and bookshelves. " <>
      "prefab replaces the child at the same slot; remove_prefab deletes that slot. " <>
      "Draft cells and prefab child anchors are local; check entry/inside feet and room rectangles are WORLD micro coordinates. " <>
      "orientations lists the transformed local axis directions; the anchor is the local origin, so cells along a negative axis extend below the anchor. " <>
      "Use supplied content IDs and labels for details. A view shows local geometry (+ means micro detail, not a filled macro). " <>
      "view works even when geometry cannot be published and reports overlapping local coordinates; macro_micro coordinates are MACRO cells to resolve, micro_cells coordinates are MICRO. " <>
      "slice inspects an exact micro plane of draft or any catalog id. Use it to see component openings and stair direction instead of treating a bounding box as filled or guessing details. " <>
      "Explicitly declare nonempty room interiors. Route, clearance and support checks combine the draft with actual World terrain, never an assumed ground plane. " <>
      "site reports only its half-open WORLD macro bounds at world_seq; a uniform layer applies to that bounded XZ rectangle. " <>
      "Nonuniform layers use normal rows [WORLD x,WORLD z,material,placed_by] (null ownership is preserved); refined rows keep cell/material/slots/placed_by and give micro_boxes: per material, inclusive WORLD micro boxes [x0,y0,z0,x1,y1,z1] whose union is exactly the occupied micro cells. " <>
      "Within that layer's bounded XZ rectangle only, cells absent from both lists are material 0, unowned and unrefined with no slots. " <>
      "Attachments were not sampled; upper layers and outside the bounds are unknown. Use the actual sampled materials and blocks_movement to select ground, never liquid as support. " <>
      "You can call look for any nearby WORLD macro box (including outside the initial site and upper layers); its refined rows carry the same micro_boxes. " <>
      "Call inspect for nearby attachments/components. Before selecting entry feet, query its support and full body envelope using self.body dimensions; do not guess unknown terrain. " <>
      "current_memory is refreshed each turn: recent experiences and relevant/ recent notes, with dates. Memory is historical, never current World truth. " <>
      "Use search_memory to discover older experience without knowing a key, recall to read a key, remember to save or update useful findings/plans. " <>
      "The supplied tools are the callable capabilities in this design session. Edit changes the draft, publish saves a definition; movement and World construction belong to the parent brain after this skill returns. " <>
      "Entry must be outside the complete prefab geometry XZ bounding box, including all children; inside must belong to a declared room. " <>
      "Endpoint diagnostics use the real profile radius, height and standing rules; body/support hits explain invalid feet. " <>
      "A current check must pass outside entry, route, headroom, complete roof, no floating solids, material affordability, occupancy and spawn columns. " <>
      "Read every criterion and repair failures. Edits invalidate the previous check. Publishing saves a definition only; it does not place it. " <>
      "The session_budget and each remaining_budget limit this session, including check and publish calls. Tokens count all repeated history and reasoning input plus output. " <>
      "Reserve calls for repairs, a passing check and publication; use view or slice when needed to resolve geometry rather than repeating observations."
  end

  defp tools do
    point = %{type: "array", items: %{type: "integer"}, minItems: 3, maxItems: 3}
    pair = %{type: "array", items: %{type: "integer"}, minItems: 2, maxItems: 2}

    operation = %{
      type: "object",
      properties: %{
        op: %{
          type: "string",
          enum: [
            "fill",
            "walls",
            "clear",
            "micro",
            "micro_fill",
            "micro_walls",
            "prefab",
            "remove_prefab"
          ]
        },
        min: point,
        max: point,
        cell: point,
        material: %{type: "integer"},
        slot: %{type: "integer"},
        id: %{type: "string"},
        anchor_micro: point,
        orientation: %{type: "integer", minimum: 0, maximum: 23}
      },
      required: ["op"],
      additionalProperties: false
    }

    room = %{
      type: "object",
      properties: %{name: %{type: "string"}, floor_y: %{type: "integer"}, min: pair, max: pair},
      required: ["name", "floor_y", "min", "max"],
      additionalProperties: false
    }

    [
      tool(
        "edit",
        "Atomic ordered edits: fill/walls/clear use inclusive macro boxes; walls is only the XZ perimeter, no floor/roof; clear removes macros only. micro uses cell and material (0 deletes). micro_fill/micro_walls use inclusive local micro boxes [min, max] and material (0 deletes) for fine architectural details (eaves, railings, 4-micro walkable stairs, thin partitions, furniture) — keep micro cells outside occupied macro cells. prefab uses slot/id/anchor_micro/orientation; remove_prefab uses slot.",
        %{ops: %{type: "array", items: operation}},
        ["ops"]
      ),
      tool(
        "view",
        "Show local draft layers/elevations, component slots and overlap diagnostics even for an invalid draft. Viewing never approves publication.",
        %{},
        []
      ),
      tool(
        "slice",
        "Inspect one exact local micro plane of target 'draft' or a catalog definition id. axis 0/1/2 fixes X/Y/Z at the integer at; other axes span the geometry bounds. Each character is one micro cell, not a projection.",
        %{
          target: %{type: "string"},
          axis: %{type: "integer", enum: [0, 1, 2]},
          at: %{type: "integer"}
        },
        ["target", "axis", "at"]
      ),
      tool(
        "check",
        "Check this house combined with actual World terrain at its anchor. Explicit WORLD micro feet and half-open XZ rooms; terrain and support come from the World.",
        %{entry: point, inside: point, interiors: %{type: "array", items: room}},
        ["entry", "inside", "interiors"]
      ),
      tool(
        "publish",
        "Publish only after the unchanged draft passes every house criterion.",
        %{},
        []
      )
    ] ++ Enum.filter(Abilities.tools(@shared_profile), &(&1.name in @shared))
  end

  defp tool(name, description, properties, required),
    do: %{
      type: "function",
      name: name,
      description: description,
      parameters: %{
        type: "object",
        properties: properties,
        required: required,
        additionalProperties: false
      }
    }

  defp encode(value), do: value |> plain() |> Jason.encode!()

  defp plain(%{} = value),
    do:
      Map.new(value, fn
        {:definition_id, <<_::256>> = id} -> {:definition_id, Base.encode16(id, case: :lower)}
        {key, item} -> {key, plain(item)}
      end)

  defp plain(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&plain/1)
  defp plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  defp plain(value), do: value
end
