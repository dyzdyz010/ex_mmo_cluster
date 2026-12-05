defmodule NpcServer.MindCore.DeepSeek do
  @moduledoc """
  四层心智（MindCore）原生 Elixir DeepSeek `/beta` 严格工具调用客户端。

  直接复用到 `NpcServer.Http.request/2`（交互/后台双车道）、`NpcServer.ModelUsage`（用量记账与结构化日志）、
  `NpcServer.SpendBudget`（里思考花费预算闸门）与 `NpcServer.Secret`（密钥脱敏传递）：
  - `chat_once/4`：发送单轮严格模式 Chat Completions 请求，所有 HTTP 4xx/5xx、超时、非法 JSON 与
    `finish_reason: "length"` 截断均折成显式 `{:error, reason}`，永不抛异常；
  - `run_session/7`：驱动表思考（默认最多 6 轮、`:interactive` 车道）与里思考（默认最多 3 轮、`:background` 车道）
    多轮工具调用，心智写操作统一经 `Accept.accept/6` 原子校验提交，只读查询委托 `opts[:query_fn]`。
  """

  alias NpcServer.MindCore.{Accept, Formats, Store}
  alias NpcServer.{Http, ModelUsage, SpendBudget}

  @default_max_tokens 8192
  @default_max_rounds %{outer: 6, inner: 3}
  @default_lane %{outer: :interactive, inner: :background}
  @default_reasoning_effort %{outer: "low", inner: "high"}
  # 自发表思考触发集合：受 SpendBudget 闸门管控，而玩家来话引发的 :stop_and_think 与 :slot_open 永不因后台额度暂停而失声。
  @spontaneous_outer_triggers [:plan_empty, :stuck, :review, :idle_gap]

  @doc "判断给定的表思考触发原因是否属于受花费额度闸控的自发思考触发。"
  @spec spontaneous_outer_trigger?(term()) :: boolean()
  def spontaneous_outer_trigger?(trigger), do: trigger in @spontaneous_outer_triggers

  @mind_op_names MapSet.new([
                   "write_journal",
                   "add_plan_item",
                   "close_plan_item",
                   "write_experience",
                   "retire_experience",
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
                 ])

  @type tool_call :: %{
          id: String.t(),
          name: String.t(),
          arguments: {:ok, map()} | {:error, term()},
          raw_arguments: String.t()
        }

  @type chat_reply :: %{
          content: String.t() | nil,
          reasoning_content: String.t() | nil,
          tool_calls: [tool_call()],
          finish_reason: String.t() | nil,
          usage: map() | nil
        }

  @doc """
  向 DeepSeek `/beta` 兼容入口发起单轮严格工具调用请求。

  可选 `opts`：
  - `request`：可注入发送函数（缺省 `&NpcServer.Http.request/2`）；
  - `lane`：出站车道（`:interactive` / `:background`，覆盖 `endpoint.lane`）；
  - `max_tokens`：单轮最大输出 token（缺省 `8192`）；
  - `reasoning_effort`：覆盖 `endpoint.reasoning_effort`；
  - `cid` / `operation` / `trigger`：透传给 `NpcServer.ModelUsage.request/4` 的审计上下文。
  """
  @spec chat_once(map(), [map()], [map()], keyword()) :: {:ok, chat_reply()} | {:error, term()}
  def chat_once(endpoint, messages, tools, opts \\ [])
      when is_map(endpoint) and is_list(messages) and is_list(tools) and is_list(opts) do
    request_fn = Keyword.get(opts, :request, &Http.request/2)
    lane = Keyword.get(opts, :lane, Map.get(endpoint, :lane, :background))
    ep = endpoint |> Map.put(:lane, lane) |> normalize_endpoint_url()
    payload = build_payload(ep, messages, tools, opts)

    scope = %{
      cid: Keyword.get(opts, :cid),
      operation: Keyword.get(opts, :operation, :mind_core_chat),
      api: :openai,
      trigger: Keyword.get(opts, :trigger)
    }

    try do
      case ModelUsage.request(ep, payload, scope, request_fn) do
        {{:ok, response}, normalized_usage} when is_map(response) ->
          parse_chat_response(response, normalized_usage)

        {{:ok, _other}, _usage} ->
          {:error, :malformed_response}

        {{:error, reason}, _usage} ->
          {:error, reason}
      end
    rescue
      Jason.DecodeError -> {:error, :invalid_json}
    end
  end

  @doc """
  执行一次完整的多轮表思考（`:outer`）或里思考（`:inner`）工具调用会话。

  当 `origin == :inner` 且 `opts[:check_spend]` 为 `true` 时，请求前先检查 `SpendBudget.background/0`
  （可由 `opts[:spend_fn]` 注入替身），暂停时直接返回 `{:error, {:spend_paused, reason}, store, stats}`，
  不发起任何 HTTP 请求。

  返回 `{:ok, new_store, stats}` 或 `{:error, reason, last_store, stats}`。
  """
  @spec run_session(
          Store.t(),
          :outer | :inner,
          map(),
          String.t(),
          String.t(),
          [map()],
          keyword()
        ) :: {:ok, Store.t(), map()} | {:error, term(), Store.t(), map()}
  def run_session(
        %Store{} = store,
        origin,
        endpoint,
        system_prompt,
        user_prompt,
        tools,
        opts \\ []
      )
      when origin in [:outer, :inner] and is_map(endpoint) and is_binary(system_prompt) and
             is_binary(user_prompt) and is_list(tools) and is_list(opts) do
    stats = init_stats(origin)

    case check_spend_gate(origin, opts) do
      :ok ->
        max_rounds = Keyword.get(opts, :max_rounds, Map.fetch!(@default_max_rounds, origin))
        lane = Keyword.get(opts, :lane, Map.fetch!(@default_lane, origin))
        now = opts |> Keyword.get(:now, %{day: 1, minute: 0}) |> Store.normalize_time()
        profile = Keyword.get(opts, :profile, %{})
        say_fn = Keyword.get(opts, :say_fn)
        query_fn = Keyword.get(opts, :query_fn)

        chat_opts =
          opts
          |> Keyword.put(:lane, lane)
          |> Keyword.put_new(:operation, :"mind_core_#{origin}")
          |> maybe_put_default_effort(endpoint, origin)

        messages = [
          %{"role" => "system", "content" => system_prompt},
          %{"role" => "user", "content" => user_prompt}
        ]

        ctx = %{
          origin: origin,
          endpoint: endpoint,
          tools: tools,
          chat_opts: chat_opts,
          now: now,
          profile: profile,
          say_fn: say_fn,
          query_fn: query_fn,
          max_rounds: max_rounds
        }

        do_rounds(store, messages, 1, stats, ctx)

      {:paused, reason} ->
        {:error, {:spend_paused, reason}, store, stats}
    end
  end

  # ---------------------------------------------------------------- 内部：请求构造与响应解码

  # DeepSeek 严格工具模式须经 `/beta` 入口；仅对官方域名改写 `/chat` 与 `/v1/chat`，本地回环与自定义代理原样保留。
  defp normalize_endpoint_url(%{url: url} = endpoint) when is_binary(url),
    do: %{endpoint | url: normalize_beta_url(url)}

  defp normalize_endpoint_url(endpoint), do: endpoint

  defp normalize_beta_url(url) do
    uri = URI.parse(url)

    if uri.host == "api.deepseek.com" and is_binary(uri.path) do
      new_path =
        cond do
          uri.path == "/chat" or String.starts_with?(uri.path, "/chat/") ->
            "/beta" <> uri.path

          uri.path == "/v1/chat" or String.starts_with?(uri.path, "/v1/chat/") ->
            "/beta" <> String.replace_prefix(uri.path, "/v1", "")

          true ->
            uri.path
        end

      if new_path == uri.path, do: url, else: URI.to_string(%{uri | path: new_path})
    else
      url
    end
  end

  # 未在 endpoint 或 opts 显式指定思考档位时，表思考缺省 "low"、里思考缺省 "high"（M-3e D-10）。
  defp maybe_put_default_effort(opts, endpoint, origin) do
    if Keyword.has_key?(opts, :reasoning_effort) or Map.get(endpoint, :reasoning_effort) != nil do
      opts
    else
      Keyword.put(opts, :reasoning_effort, Map.fetch!(@default_reasoning_effort, origin))
    end
  end

  defp build_payload(endpoint, messages, tools, opts) do
    base = %{
      model: Map.fetch!(endpoint, :model),
      messages: messages,
      max_tokens:
        Keyword.get(opts, :max_tokens, Map.get(endpoint, :max_tokens, @default_max_tokens))
    }

    base =
      if tools != [] do
        Map.put(base, :tools, Formats.for_api(tools))
      else
        base
      end

    effort = Keyword.get(opts, :reasoning_effort, Map.get(endpoint, :reasoning_effort))

    cond do
      Map.get(endpoint, :thinking) == "disabled" ->
        Map.put(base, :thinking, %{type: "disabled"})

      effort != nil ->
        Map.put(base, :reasoning_effort, to_string(effort))

      true ->
        base
    end
  end

  defp parse_chat_response(%{"choices" => [%{"message" => %{} = msg} = choice | _]} = resp, usage) do
    finish_reason = Map.get(choice, "finish_reason")

    if finish_reason == "length" do
      {:error, {:truncated, "length"}}
    else
      tool_calls = parse_tool_calls(Map.get(msg, "tool_calls"))
      final_usage = usage || parse_fallback_usage(Map.get(resp, "usage"))

      {:ok,
       %{
         content: Map.get(msg, "content"),
         reasoning_content: Map.get(msg, "reasoning_content"),
         tool_calls: tool_calls,
         finish_reason: finish_reason,
         usage: final_usage
       }}
    end
  end

  defp parse_chat_response(_other, _usage), do: {:error, :malformed_response}

  defp parse_tool_calls(list) when is_list(list) do
    Enum.with_index(list, 1)
    |> Enum.map(fn {call, idx} ->
      id = Map.get(call, "id") || "call_#{idx}"
      func = Map.get(call, "function") || %{}
      name = to_string(Map.get(func, "name", ""))
      raw_args = Map.get(func, "arguments", "{}")

      decoded =
        case raw_args do
          %{} = map ->
            {:ok, map}

          bin when is_binary(bin) ->
            case Jason.decode(bin) do
              {:ok, %{} = map} -> {:ok, map}
              _ -> {:error, :invalid_arguments}
            end

          _ ->
            {:error, :invalid_arguments}
        end

      %{
        id: to_string(id),
        name: name,
        arguments: decoded,
        raw_arguments: if(is_binary(raw_args), do: raw_args, else: Jason.encode!(raw_args))
      }
    end)
  end

  defp parse_tool_calls(_), do: []

  defp parse_fallback_usage(%{"prompt_tokens" => input, "completion_tokens" => output} = raw)
       when is_integer(input) and is_integer(output) do
    base = %{input_tokens: input, output_tokens: output}

    case Map.get(raw, "prompt_cache_hit_tokens") ||
           get_in(raw, ["prompt_tokens_details", "cached_tokens"]) do
      cached when is_integer(cached) and cached >= 0 ->
        Map.put(base, :cache_read_input_tokens, cached)

      _ ->
        base
    end
  end

  defp parse_fallback_usage(_), do: nil

  # ---------------------------------------------------------------- 内部：多轮工具执行循环

  defp check_spend_gate(:inner, opts) do
    if Keyword.get(opts, :check_spend, false) do
      run_spend_fn(opts)
    else
      :ok
    end
  end

  defp check_spend_gate(:outer, opts) do
    if Keyword.get(opts, :check_spend, false) and
         spontaneous_outer_trigger?(Keyword.get(opts, :trigger)) do
      run_spend_fn(opts)
    else
      :ok
    end
  end

  defp run_spend_fn(opts) do
    spend_fn = Keyword.get(opts, :spend_fn, &SpendBudget.background/0)

    case spend_fn.() do
      :open -> :ok
      {:paused, reason} -> {:paused, reason}
      other -> {:paused, other}
    end
  end

  defp init_stats(origin) do
    %{
      origin: origin,
      rounds: 0,
      tool_calls: 0,
      accepted: 0,
      rejected: 0,
      queries: 0,
      say_actions: [],
      usage: %{input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0},
      last_content: nil,
      finish_reason: nil,
      max_rounds_reached: false
    }
  end

  defp do_rounds(store, _messages, round, stats, %{max_rounds: max_rounds})
       when round > max_rounds do
    {:ok, store, %{stats | max_rounds_reached: true}}
  end

  defp do_rounds(store, messages, round, stats, ctx) do
    case chat_once(ctx.endpoint, messages, ctx.tools, ctx.chat_opts) do
      {:error, reason} ->
        {:error, reason, store, stats}

      {:ok, reply} ->
        stats = merge_reply_stats(stats, reply)

        if reply.tool_calls == [] do
          {:ok, store, stats}
        else
          assistant_msg = build_assistant_message(reply)

          {next_store, tool_msgs, next_stats} =
            execute_tool_calls(store, reply.tool_calls, stats, ctx)

          next_messages = messages ++ [assistant_msg | tool_msgs]
          do_rounds(next_store, next_messages, round + 1, next_stats, ctx)
        end
    end
  end

  defp merge_reply_stats(stats, reply) do
    usage =
      case reply.usage do
        %{} = u ->
          %{
            input_tokens: stats.usage.input_tokens + Map.get(u, :input_tokens, 0),
            output_tokens: stats.usage.output_tokens + Map.get(u, :output_tokens, 0),
            cache_read_input_tokens:
              stats.usage.cache_read_input_tokens + Map.get(u, :cache_read_input_tokens, 0)
          }

        _ ->
          stats.usage
      end

    %{
      stats
      | rounds: stats.rounds + 1,
        usage: usage,
        last_content: reply.content,
        finish_reason: reply.finish_reason
    }
  end

  defp build_assistant_message(reply) do
    api_calls =
      Enum.map(reply.tool_calls, fn tc ->
        %{
          "id" => tc.id,
          "type" => "function",
          "function" => %{"name" => tc.name, "arguments" => tc.raw_arguments}
        }
      end)

    msg = %{
      "role" => "assistant",
      "content" => reply.content,
      "tool_calls" => api_calls
    }

    if is_binary(reply.reasoning_content),
      do: Map.put(msg, "reasoning_content", reply.reasoning_content),
      else: msg
  end

  defp execute_tool_calls(store, tool_calls, stats, ctx) do
    {final_store, rev_msgs, final_stats} =
      Enum.reduce(tool_calls, {store, [], stats}, fn tc, {acc_store, acc_msgs, acc_stats} ->
        acc_stats = %{acc_stats | tool_calls: acc_stats.tool_calls + 1}
        {next_store, result_json, next_stats} = execute_one_tool(acc_store, tc, acc_stats, ctx)

        tool_msg = %{
          "role" => "tool",
          "tool_call_id" => tc.id,
          "content" => result_json
        }

        {next_store, [tool_msg | acc_msgs], next_stats}
      end)

    {final_store, Enum.reverse(rev_msgs), final_stats}
  end

  defp execute_one_tool(store, %{arguments: {:error, _reason}, name: name}, stats, _ctx) do
    body = Jason.encode!(%{"ok" => false, "error" => "invalid_tool_arguments", "tool" => name})
    {store, body, %{stats | rejected: stats.rejected + 1}}
  end

  defp execute_one_tool(store, %{name: name, arguments: {:ok, args}}, stats, ctx) do
    if MapSet.member?(@mind_op_names, name) do
      case Accept.accept(store, ctx.origin, name, args, ctx.now, ctx.profile) do
        {:ok, next_store, receipt} ->
          next_stats = maybe_dispatch_say(receipt, stats, ctx.say_fn)
          body = Jason.encode!(json_safe(receipt))
          {next_store, body, %{next_stats | accepted: next_stats.accepted + 1}}

        {:error, reasons} ->
          body = Jason.encode!(%{"ok" => false, "errors" => Enum.map(reasons, &format_reason/1)})
          {store, body, %{stats | rejected: stats.rejected + 1}}
      end
    else
      execute_query_tool(store, name, args, stats, ctx.query_fn)
    end
  end

  defp maybe_dispatch_say(%{action: {:say_action, payload}}, stats, say_fn) do
    if is_function(say_fn, 1), do: say_fn.(payload)
    %{stats | say_actions: stats.say_actions ++ [payload]}
  end

  defp maybe_dispatch_say(_receipt, stats, _say_fn), do: stats

  defp execute_query_tool(store, name, args, stats, query_fn) when is_function(query_fn, 2) do
    stats = %{stats | queries: stats.queries + 1}

    payload =
      case query_fn.(name, args) do
        {:ok, data} -> %{"ok" => true, "data" => json_safe(data)}
        {:error, reason} -> %{"ok" => false, "error" => format_reason(reason)}
        %{} = map -> json_safe(map)
        other -> %{"ok" => true, "data" => json_safe(other)}
      end

    {store, Jason.encode!(payload), stats}
  end

  defp execute_query_tool(store, name, _args, stats, _query_fn) do
    body = Jason.encode!(%{"ok" => false, "error" => "query_unavailable", "tool" => name})
    {store, body, %{stats | rejected: stats.rejected + 1}}
  end

  # ---------------------------------------------------------------- 内部：JSON 安全转换

  defp json_safe(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp json_safe(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), json_safe(v)} end)
  end

  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)

  defp json_safe(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&json_safe/1)

  defp json_safe(val) when is_boolean(val) or is_nil(val), do: val
  defp json_safe(val) when is_atom(val), do: Atom.to_string(val)
  defp json_safe(val), do: val

  defp format_reason(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp format_reason({code, detail}), do: "#{code}: #{inspect(detail)}"
  defp format_reason(other), do: inspect(other)
end
