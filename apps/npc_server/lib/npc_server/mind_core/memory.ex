defmodule NpcServer.MindCore.Memory do
  @moduledoc """
  四层心智（MindCore）长期情景记忆桥接（复用 `NpcServer.Life.Hindsight` 与 `NpcServer.Mind` 合并/渲染原语）。

  职责严格正交，只负责两件事：
  1. **后台写入（Retain）**：按 `Store.retain_cursor` / `Store.retain_diary_cursor` 提取尚未写入 Hindsight
     的高价值经历（对话、执行结果、受击、体征变化、重要世界事件、日记），格式化为第一人称且带规范人物标识
     `名字 (actor <cid>)` 与 `actor:` / `place:` / `kind:` 标签的幂等文档（`document_id` 稳定），
     经 `NpcServer.Life.Hindsight.retain/2` 走 `:background` 车道写入每名角色独立的 `npc-life-<cid>` 库
     （与 `NpcServer.SpendBudget` 自动计量口径一致）。
  2. **按处境多路召回（Recall）**：表思考、边干边聊、里思考触发时，按此刻处境构造至多 4 路查询
     （R1 当前说话者/最近附近人物，最多 2 路；R2 当前所在/最近已知区域，最多 1 路；R3 当前主题或未了关切，1 路），
     并行经 `NpcServer.Life.Hindsight.recall/3` 召回，复用 `NpcServer.Mind.merge_recalled/1` 保持相关性排序去重合并，
     再经 `NpcServer.Mind.recalled/2` 去抽取器后缀并附游戏时钟相对时间，直接送入 `MindCore.Render.mind/4` 的 `recalled:`。

  原则：
  - 未配置 `hindsight`（`url` 为空）时显式返回 `{:disabled, []}`，不伪装成功也不静默写错；
  - 已配置但 Hindsight 瞬时不可达或部分路由失败时，显式打结构化告警日志并保留成功路由，不阻塞表思考与对话；
  - Jev 毫秒级快判（`fact_stop` / `slot` / `tier`）不调用本模块，保持低延迟。
  """

  require Logger

  alias NpcServer.Life.Hindsight
  alias NpcServer.Mind
  alias NpcServer.MindCore.{MemoryLimiter, Store}

  @default_recall_timeout_ms 12_000
  @default_retain_timeout_ms 120_000
  @max_per_recall_concurrency 2
  @default_recall_people 2
  @default_place_radius_m 16.0
  @max_focus_text_chars 180
  @recall_common %{prefer_observations: true}
  # R3 为无标签全库主题检索：随着多日记忆库增长到 500+ 节点，使用 budget="low" 可显著压低全库检索尾延迟，
  # 避免频繁触发超时（R1/R2 带严格 actor/place 标签保持默认 "mid"）。
  @topic_recall_common Map.put(@recall_common, :budget, "low")

  @open_concerns Map.merge(@topic_recall_common, %{
                   query: "What am I looking forward to, worried about, or have promised to do?",
                   max_tokens: 600
                 })

  @doc """
  从 `profile` 与角色 `cid` 构造 Hindsight 记忆配置；未配置 `hindsight` 时返回 `nil`。

  默认 bank 为 `"npc-life-\#{cid}"`，直接纳入 `NpcServer.SpendBudget` 的自动读回与巩固控制。
  """
  @spec config(map(), integer() | nil) :: map() | nil
  def config(profile, cid) when is_map(profile) and is_integer(cid) do
    case Map.get(profile, :hindsight) do
      %{url: url} = raw when is_binary(url) and url != "" ->
        %{
          url: url,
          bank: Map.get(raw, :bank) || "npc-life-#{cid}",
          adapter: Map.get(raw, :adapter, Hindsight),
          timeout_ms: Map.get(raw, :retain_timeout_ms, @default_retain_timeout_ms),
          recall_timeout_ms: Map.get(raw, :recall_timeout_ms, @default_recall_timeout_ms),
          who: Map.get(profile, :who, "resident #{cid}")
        }

      %{adapter: adapter} = raw when is_atom(adapter) and not is_nil(adapter) ->
        %{
          url: Map.get(raw, :url, "http://stub.local"),
          bank: Map.get(raw, :bank) || "npc-life-#{cid}",
          adapter: adapter,
          timeout_ms: Map.get(raw, :retain_timeout_ms, @default_retain_timeout_ms),
          recall_timeout_ms: Map.get(raw, :recall_timeout_ms, @default_recall_timeout_ms),
          who: Map.get(profile, :who, "resident #{cid}")
        }

      _ ->
        nil
    end
  end

  def config(_profile, _cid), do: nil

  @doc """
  从 `Store` 提取尚未写入 Hindsight 的高价值事实与日记条目。

  返回 `{episodes, next_fact_cursor, next_diary_cursor}`：
  - 若没有高价值待写条目，`episodes` 为 `[]`，游标保持原值（不因纯路人进出事件无谓推进版本号）；
  - 否则游标推进至当前 `store.seq.fact` 与 `length(store.diary)`，由调用方在 `retain` 成功后原子提交。
  """
  @spec pending_episodes(Store.t(), integer(), keyword()) ::
          {[map()], non_neg_integer(), non_neg_integer()}
  def pending_episodes(%Store{} = store, cid, opts \\ []) when is_integer(cid) do
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    position = Keyword.get(opts, :position)
    names = Keyword.get(opts, :names, %{})

    place_tag = current_place_tag(store, position)

    fact_episodes =
      store.facts
      |> Enum.filter(&(&1.id > store.retain_cursor))
      |> Enum.flat_map(fn fact ->
        case fact_to_episode(fact, cid, now_ms, names, place_tag) do
          nil -> []
          ep -> [ep]
        end
      end)

    diary_drop = max(0, store.retain_diary_cursor - store.diary_dropped)

    diary_episodes =
      store.diary
      |> Enum.with_index(store.diary_dropped)
      |> Enum.drop(diary_drop)
      |> Enum.flat_map(fn {entry, idx} ->
        case diary_to_episode(entry, idx, cid, now_ms, place_tag) do
          nil -> []
          ep -> [ep]
        end
      end)

    episodes = fact_episodes ++ diary_episodes

    if episodes == [] do
      {[], store.retain_cursor, store.retain_diary_cursor}
    else
      {episodes, store.seq.fact, Store.diary_total(store)}
    end
  end

  @doc """
  按当前处境构造至多 5 路 Hindsight 召回描述（供 `Hindsight.recall/3` 并行调用）。

  优先级（模拟人类情景记忆的线索联想：眼前之人/思考之人 + 身处之地/计划之地 + 当下话题/任务）：
  - R1（至多 2 路）：优先 `focus_actor`（刚搭话者或当前待办绑定的人物），其次观察中最近的附近人物；按 `tags: ["actor:<cid>"]` 严格过滤；
  - R2（至多 2 路）：角色当前所在或 16m 内最近的已知区域，加上当前思考/待办指向的不同已知区域（`focus_place` 或文本提及的已标注区域）；按 `tags: ["place:<name>"]` 严格过滤；
  - R3（1 路，不限 tags 语义召回）：有 `focus_text`（来话内容或当前活跃/卡住待办的 `what + why`）时查相关记忆，否则查未了约定/关切。
  """
  @spec build_recall_queries(Store.t(), map(), keyword()) :: [map()]
  def build_recall_queries(%Store{} = store, observe, opts \\ []) when is_map(observe) do
    self_cid = get_field(observe, :cid) || get_in(observe, [:self, :entity_id])
    self_pos = extract_position(observe)
    focus_actor = Keyword.get(opts, :focus_actor)
    focus_actor_name = Keyword.get(opts, :focus_actor_name)
    focus_place = Keyword.get(opts, :focus_place)
    focus_text = Keyword.get(opts, :focus_text)

    people_routes =
      build_people_routes(observe, self_cid, self_pos, focus_actor, focus_actor_name)

    place_routes = build_place_routes(store, self_pos, focus_place, focus_text)
    topic_route = build_topic_route(focus_text)

    people_routes ++ place_routes ++ [topic_route]
  end

  @doc """
  执行模型主动发起的只读情景记忆检索（供 `recall_memory` 工具调用）。

  参数 `args` 支持：
  - `"query"`（必填非空字符串）：想回忆的自然语言问题；
  - `"actor_id"`（可选正整数或 `nil`）：限定 `actor:<id>` 标签；
  - `"place"`（可选非空字符串或 `nil`）：限定 `place:<name>` 标签。

  未配置 Hindsight 时显式返回空结果与说明；上游失败时显式记录告警并返回 `{:error, reason}`。
  """
  @spec query_memory(map() | nil, map(), keyword()) :: {:ok, map()} | {:error, term()}
  def query_memory(cfg, args, opts \\ [])

  def query_memory(nil, _args, _opts) do
    {:ok, %{recalled: [], count: 0, note: "Long-term memory (Hindsight) is not configured."}}
  end

  def query_memory(%{adapter: adapter} = cfg, args, opts) when is_map(args) do
    query = args["query"] || args[:query]
    actor_id = args["actor_id"] || args[:actor_id]
    place = args["place"] || args[:place]
    cid = Keyword.get(opts, :cid)
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    lane = Keyword.get(opts, :lane, :interactive)

    if not is_binary(query) or String.trim(query) == "" do
      {:error, :empty_recall_query}
    else
      tags =
        []
        |> then(fn acc ->
          if is_integer(actor_id) and actor_id > 0, do: acc ++ ["actor:#{actor_id}"], else: acc
        end)
        |> then(fn acc ->
          trimmed = if is_binary(place), do: String.trim(place), else: ""

          if trimmed != "" and String.downcase(trimmed) not in ["null", "none"],
            do: acc ++ ["place:#{trimmed}"],
            else: acc
        end)

      desc =
        @recall_common
        |> Map.put(:query, String.slice(String.trim(query), 0, 240))
        |> Map.put(:max_tokens, 800)
        |> then(fn d ->
          case tags do
            [] -> d
            [single] -> Map.merge(d, %{tags: [single], tags_match: "any_strict"})
            many -> Map.merge(d, %{tags: many, tags_match: "all_strict"})
          end
        end)

      base_cfg =
        cfg
        |> Map.take([:url, :bank])
        |> Map.put(:timeout_ms, cfg.recall_timeout_ms)
        |> then(fn c ->
          if lane == :background, do: Hindsight.for_background_recall(c), else: c
        end)

      started = System.monotonic_time(:millisecond)

      result =
        MemoryLimiter.with_permit(cfg.recall_timeout_ms, fn ->
          adapter.recall(base_cfg, desc, now_ms)
        end)

      case result do
        {:ok, %{results: results}} when is_list(results) ->
          merged = Mind.merge_recalled([results])
          items = Enum.map(merged, &Mind.recalled(&1, now_ms))
          latency_ms = System.monotonic_time(:millisecond) - started

          Logger.info(
            "npc_mind_core_memory_tool_recalled cid=#{inspect(cid)} bank=#{cfg.bank} tags=#{inspect(tags)} items=#{length(items)} latency_ms=#{latency_ms}"
          )

          {:ok, %{recalled: items, count: length(items), bank: cfg.bank}}

        {:error, reason} ->
          Logger.warning(
            "npc_mind_core_memory_tool_recall_failed cid=#{inspect(cid)} bank=#{cfg.bank} reason=#{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  def query_memory(_cfg, _args, _opts), do: {:error, :invalid_recall_args}

  @doc """
  执行按处境多路并行召回，合并去重后返回可直接喂给 `MindCore.Render` 的记忆文本列表。

  `cfg` 为 `nil` 时显式返回 `{:disabled, []}`；任意路由失败时显式打告警日志，保留其余成功路由。
  """
  @spec recall(map() | nil, Store.t(), map(), keyword()) ::
          {:disabled, []}
          | {:ok,
             %{
               items: [String.t()],
               raw: [map()],
               failed_routes: non_neg_integer(),
               latency_ms: non_neg_integer()
             }}
  def recall(cfg, store, observe, opts \\ [])
  def recall(nil, _store, _observe, _opts), do: {:disabled, []}

  def recall(%{adapter: adapter} = cfg, %Store{} = store, observe, opts) when is_map(observe) do
    started = System.monotonic_time(:millisecond)
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    lane = Keyword.get(opts, :lane, :interactive)
    cid = get_field(observe, :cid) || get_in(observe, [:self, :entity_id])
    queries = build_recall_queries(store, observe, opts)

    base_cfg =
      cfg
      |> Map.take([:url, :bank])
      |> Map.put(:timeout_ms, cfg.recall_timeout_ms)
      |> then(fn c -> if lane == :background, do: Hindsight.for_background_recall(c), else: c end)

    stream_timeout = cfg.recall_timeout_ms + 4_000

    outcomes =
      queries
      |> Enum.with_index(1)
      |> Task.async_stream(
        fn {desc, idx} ->
          res =
            MemoryLimiter.with_permit(cfg.recall_timeout_ms, fn ->
              adapter.recall(base_cfg, desc, now_ms)
            end)

          {idx, desc, res}
        end,
        max_concurrency: min(@max_per_recall_concurrency, max(1, length(queries))),
        timeout: stream_timeout,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.to_list()

    {routes, failed} =
      Enum.reduce(outcomes, {[], 0}, fn
        {:ok, {_idx, _desc, {:ok, %{results: results}}}}, {acc, fail} when is_list(results) ->
          {acc ++ [results], fail}

        {:ok, {idx, _desc, {:error, reason}}}, {acc, fail} ->
          Logger.warning(
            "npc_mind_core_memory_recall_failed cid=#{inspect(cid)} bank=#{cfg.bank} route=#{idx} reason=#{inspect(reason)}"
          )

          {acc, fail + 1}

        {:exit, reason}, {acc, fail} ->
          Logger.warning(
            "npc_mind_core_memory_recall_failed cid=#{inspect(cid)} bank=#{cfg.bank} route=timeout reason=#{inspect(reason)}"
          )

          {acc, fail + 1}
      end)

    merged = Mind.merge_recalled(routes)
    items = Enum.map(merged, &Mind.recalled(&1, now_ms))
    latency_ms = System.monotonic_time(:millisecond) - started

    Logger.info(
      "npc_mind_core_memory_recalled cid=#{inspect(cid)} bank=#{cfg.bank} routes=#{length(queries)} ok=#{length(routes)} failed=#{failed} items=#{length(items)} latency_ms=#{latency_ms}"
    )

    {:ok, %{items: items, raw: merged, failed_routes: failed, latency_ms: latency_ms}}
  end

  @doc """
  执行一次后台批量写入（必要时先幂等建库并写入 S1-L 第一人称抽取/巩固 mission）。
  """
  @spec retain_batch(map(), boolean(), [map()]) ::
          {:ok, %{ensured: true, retained: non_neg_integer(), facts: non_neg_integer()}}
          | {:error, term(), boolean()}
  def retain_batch(%{adapter: adapter} = cfg, ensured?, episodes)
      when is_boolean(ensured?) and is_list(episodes) and episodes != [] do
    # MindCore 的认知真值由 Store.understanding（里思考单写者）维护，不消费 Hindsight 的 4 份 legacy mental_models，
    # 因此 ensure 时透传 mental_models: false，避免冷启动建出 4 份永久为空的闲置文档。
    hcfg = cfg |> Map.take([:url, :bank, :timeout_ms]) |> Map.put(:mental_models, false)

    with {:ok, ensured_now?} <- ensure_if_needed(adapter, hcfg, cfg.who, ensured?) do
      retain_res =
        MemoryLimiter.with_permit(min(cfg.timeout_ms, 30_000), fn ->
          adapter.retain(hcfg, episodes)
        end)

      case retain_res do
        {:ok, %{retained: retained, facts: facts}} ->
          {:ok, %{ensured: true, retained: retained, facts: facts}}

        {:error, reason} ->
          {:error, reason, ensured_now?}
      end
    else
      {:error, reason} -> {:error, reason, ensured?}
    end
  end

  # ---------------------------------------------------------------- 内部：经历条目构造

  defp ensure_if_needed(_adapter, _hcfg, _who, true), do: {:ok, true}

  defp ensure_if_needed(adapter, hcfg, who, false) do
    case adapter.ensure(hcfg, who) do
      {:ok, _} -> {:ok, true}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fact_to_episode(
         %{kind: :world_event, data: %{"event" => ev}},
         _cid,
         _now_ms,
         _names,
         _place
       )
       when ev in ["person_entered", "person_left"],
       do: nil

  defp fact_to_episode(%{kind: kind} = fact, cid, now_ms, names, place_tag)
       when kind in [:heard, :said, :hit, :projectile_hit, :body_changed, :outcome, :world_event] do
    at_ms = Map.get(fact, :at_ms) || now_ms
    body = format_fact_body(fact, cid, names)

    if is_binary(body) and String.trim(body) != "" do
      tags = build_fact_tags(fact, cid, place_tag)

      %{
        "id" => "mc-#{cid}-f#{fact.id}",
        "at_ms" => at_ms,
        "text" => dated(at_ms, body),
        "tags" => tags
      }
    else
      nil
    end
  end

  defp fact_to_episode(_fact, _cid, _now_ms, _names, _place_tag), do: nil

  defp diary_to_episode(%{text: text} = entry, idx, cid, now_ms, place_tag)
       when is_binary(text) and text != "" do
    at_ms = Map.get(entry, :at_ms) || now_ms
    tags = ["kind:diary"] ++ List.wrap(place_tag)

    %{
      "id" => "mc-#{cid}-d#{idx}",
      "at_ms" => at_ms,
      "text" => dated(at_ms, "I noted in my journal: #{text}"),
      "tags" => tags
    }
  end

  defp diary_to_episode(_entry, _idx, _cid, _now_ms, _place_tag), do: nil

  defp format_fact_body(%{kind: :heard, data: data, text: fallback}, cid, names) do
    speaker_id = data["speaker_id"]
    speaker_name = data["speaker_name"]
    target_id = data["target_id"]
    speech = data["text"]

    if is_integer(speaker_id) and is_binary(speech) do
      who = person_label(speaker_id, speaker_name || Map.get(names, speaker_id))

      to_whom =
        cond do
          target_id == cid ->
            " to me"

          is_integer(target_id) and target_id > 0 ->
            " to #{person_label(target_id, Map.get(names, target_id))}"

          true ->
            " nearby"
        end

      "#{who} said#{to_whom}: \"#{speech}\""
    else
      fallback
    end
  end

  defp format_fact_body(%{kind: :said, data: data, text: fallback}, _cid, names) do
    target_id = data["target_id"]
    speech = data["text"]

    if is_binary(speech) do
      to_whom =
        if is_integer(target_id) and target_id > 0 do
          " to #{person_label(target_id, Map.get(names, target_id))}"
        else
          ""
        end

      "I said#{to_whom}: \"#{speech}\""
    else
      "I #{fallback}"
    end
  end

  defp format_fact_body(%{kind: :hit, data: data, text: fallback}, _cid, names) do
    case data["source_id"] do
      src when is_integer(src) ->
        part = data["part"] || "my body"
        "#{person_label(src, Map.get(names, src))} hit me on #{part}."

      _ ->
        "I was hit: #{fallback}"
    end
  end

  defp format_fact_body(%{kind: :projectile_hit, data: data, text: fallback}, _cid, names) do
    case data["source_id"] do
      src when is_integer(src) ->
        "#{person_label(src, Map.get(names, src))} hit me with a projectile."

      _ ->
        "I was hit by a projectile: #{fallback}"
    end
  end

  defp format_fact_body(%{kind: :outcome, text: text}, _cid, _names),
    do: "Task outcome: #{text}"

  defp format_fact_body(%{kind: :body_changed, text: text}, _cid, _names),
    do: "My condition changed: #{text}"

  defp format_fact_body(%{text: text}, _cid, _names), do: text

  defp build_fact_tags(%{kind: kind, data: data}, self_cid, place_tag) do
    kind_tag =
      case kind do
        k when k in [:heard, :said] -> "kind:conversation"
        k when k in [:hit, :projectile_hit] -> "kind:combat"
        :body_changed -> "kind:body"
        :outcome -> "kind:activity"
        _ -> "kind:event"
      end

    actor_tags =
      [data["speaker_id"], data["target_id"], data["source_id"], data["entity_id"]]
      |> Enum.filter(&(is_integer(&1) and &1 > 0 and &1 != self_cid))
      |> Enum.uniq()
      |> Enum.map(&"actor:#{&1}")

    ([kind_tag] ++ actor_tags ++ List.wrap(place_tag)) |> Enum.uniq()
  end

  defp dated(at_ms, body) do
    iso =
      at_ms
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    "At #{iso} (UTC), #{body}"
  end

  # ---------------------------------------------------------------- 内部：按处境构造召回路由

  defp build_people_routes(observe, self_cid, self_pos, focus_actor, focus_actor_name) do
    entities = get_field(observe, :entities, []) || []

    nearby =
      entities
      |> Enum.filter(fn e ->
        eid = get_field(e, :entity_id)
        is_integer(eid) and eid > 0 and eid != self_cid
      end)
      |> Enum.sort_by(fn e ->
        {distance_sq(self_pos, get_field(e, :position)), get_field(e, :entity_id)}
      end)
      |> Enum.map(fn e -> {get_field(e, :entity_id), get_field(e, :name)} end)

    prioritized =
      if is_integer(focus_actor) and focus_actor > 0 and focus_actor != self_cid do
        known_name =
          focus_actor_name ||
            Enum.find_value(nearby, fn {id, n} -> if id == focus_actor, do: n end)

        [{focus_actor, known_name} | Enum.reject(nearby, fn {id, _} -> id == focus_actor end)]
      else
        nearby
      end

    prioritized
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@default_recall_people)
    |> Enum.map(fn {actor_id, name} ->
      Map.merge(@recall_common, %{
        query:
          "What has happened between me and #{person_label(actor_id, name)}? " <>
            "Did they help, harm, ask, or promise me anything?",
        tags: ["actor:#{actor_id}"],
        tags_match: "any_strict",
        max_tokens: 700
      })
    end)
  end

  defp build_place_routes(store, self_pos, focus_place, focus_text) do
    current_name =
      case nearest_noted_region(store, self_pos) do
        %{name: name} -> name
        nil -> nil
      end

    focus_name = resolve_focus_place(store, focus_place, focus_text)

    [focus_name, current_name]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.take(2)
    |> Enum.map(fn name ->
      Map.merge(@recall_common, %{
        query: ~s|What has happened at "#{name}"?|,
        tags: ["place:#{name}"],
        tags_match: "any_strict",
        max_tokens: 600
      })
    end)
  end

  defp resolve_focus_place(%Store{regions_noted: regions}, focus_place, _focus_text)
       when is_binary(focus_place) and focus_place != "" do
    if Map.has_key?(regions, focus_place), do: focus_place, else: nil
  end

  defp resolve_focus_place(%Store{regions_noted: regions}, _focus_place, focus_text)
       when is_binary(focus_text) and focus_text != "" and map_size(regions) > 0 do
    low = String.downcase(focus_text)

    regions
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.find(fn name -> String.contains?(low, String.downcase(name)) end)
  end

  defp resolve_focus_place(_, _, _), do: nil

  defp build_topic_route(focus_text) when is_binary(focus_text) do
    trimmed = focus_text |> String.trim() |> String.slice(0, @max_focus_text_chars)

    if trimmed == "" do
      @open_concerns
    else
      Map.merge(@topic_recall_common, %{
        query: "What do I remember that relates to: #{trimmed}?",
        max_tokens: 600
      })
    end
  end

  defp build_topic_route(_), do: @open_concerns

  # ---------------------------------------------------------------- 内部：几何与人物名辅助

  defp current_place_tag(store, pos) do
    case nearest_noted_region(store, pos) do
      %{name: name} when is_binary(name) and name != "" -> "place:#{name}"
      _ -> nil
    end
  end

  defp nearest_noted_region(%Store{regions_noted: regions}, {x, _y, z})
       when map_size(regions) > 0 and is_number(x) and is_number(z) do
    regions
    |> Map.values()
    |> Enum.map(fn r -> {region_distance_m(r, x, z), r} end)
    |> Enum.filter(fn {dist, _} -> dist <= @default_place_radius_m end)
    |> Enum.sort_by(fn {dist, r} -> {dist, r.name} end)
    |> case do
      [{_dist, r} | _] -> r
      [] -> nil
    end
  end

  defp nearest_noted_region(_, _), do: nil

  defp region_distance_m(%{min: [x0, _y0, z0], max: [x1, _y1, z1]}, x, z) do
    dx =
      cond do
        x < x0 -> x0 - x
        x > x1 -> x - x1
        true -> 0.0
      end

    dz =
      cond do
        z < z0 -> z0 - z
        z > z1 -> z - z1
        true -> 0.0
      end

    :math.sqrt(dx * dx + dz * dz)
  end

  defp region_distance_m(_, _, _), do: 1.0e9

  defp person_label(cid, name) when is_binary(name) and name != "", do: "#{name} (actor #{cid})"
  defp person_label(cid, _), do: "actor #{cid}"

  defp extract_position(obs) when is_map(obs) do
    get_field(obs, :position) || get_in(obs, [:self, :position]) ||
      get_in(obs, ["self", "position"])
  end

  defp distance_sq({x1, y1, z1}, {x2, y2, z2}) do
    dx = x1 - x2
    dy = y1 - y2
    dz = z1 - z2
    dx * dx + dy * dy + dz * dz
  end

  defp distance_sq(_, _), do: 1.0e12

  defp get_field(map, key, default \\ nil) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end
end
