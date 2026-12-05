defmodule WorldServer.Party.Chat do
  @moduledoc """
  全局系统功能：队内聊天的纯接纳规则（无视距离、跨 Scene；状态与时钟由 `WorldServer.Party` 唯一拥有）。

  与 `SceneServer.Dialogue` 保持同构的防滥用与防 NPC 聊天风暴护栏：
  - 文本合法性：UTF-8 合法、禁止控制字符、去首尾空白后非空、最多 512 字符 / 2048 字节；
  - 频率护栏：同角色发言间隔 ≥ 2 秒；NPC 队内自主开新话题冷却 ≥ 300 秒；
  - 轮次护栏：同一队内会话在无真人玩家插话时最多 8 句 NPC 发言（真人发言清零计数）；
  - 空闲过期：队内会话 180 秒无新消息后过期；
  - 幂等防重：同 `{speaker_cid, request_id}` 相同指纹直接重放原结果，指纹冲突拒收 `:request_conflict`。
  """

  @limits %{
    max_chars: 512,
    max_bytes: 2048,
    interval_ms: 2_000,
    npc_topic_interval_ms: 300_000,
    npc_turn_limit: 8,
    idle_ms: 180_000
  }
  @max_u64 0xFFFFFFFFFFFFFFFF

  @doc "队内聊天的唯一参数源（服务端裁决与 NPC 能力说明共用）。"
  @spec limits() :: map()
  def limits, do: @limits

  @doc "创建空的队聊裁决状态。"
  @spec new() :: map()
  def new do
    %{
      conversations: %{},
      requests: %{},
      last_said: %{},
      last_topic: %{},
      accepted: 0,
      rejected: 0,
      replayed: 0
    }
  end

  @doc "只读接纳统计。"
  @spec observe(map()) :: map()
  def observe(state) do
    Map.take(state, [:accepted, :rejected, :replayed])
    |> Map.put(:active_conversations, map_size(state.conversations))
  end

  @doc "推进空闲会话与 NPC 话题冷却退休。"
  @spec expire(map(), integer()) :: map()
  def expire(state, now_ms) do
    %{
      state
      | conversations:
          Map.reject(state.conversations, fn {_, c} -> now_ms - c.last_ms >= @limits.idle_ms end),
        last_topic:
          Map.reject(state.last_topic, fn {_, at} ->
            now_ms - at >= @limits.npc_topic_interval_ms
          end)
    }
  end

  @doc "队伍解散时清理其挂起会话。"
  @spec drop_party(map(), integer()) :: map()
  def drop_party(state, party_id) do
    %{
      state
      | conversations: Map.reject(state.conversations, fn {_, c} -> c.party_id == party_id end)
    }
  end

  @doc """
  按权威队伍成员表裁决一次队内发言请求。

  - `party`：`%{id, members: [%{cid, name, kind, role}]}`
  - `speaker_cid`：发言者 cid（须为 `party.members` 之一）
  - `request`：`%{request_id, target_id, conversation_id, text}`

  返回 `{next_state, {:ok, message} | {:error, reason}, recipient_cids}`。
  """
  @spec say(map(), map(), integer(), map(), integer(), integer(), integer()) ::
          {map(), {:ok, map()} | {:error, atom()}, [integer()]}
  def say(state, party, speaker_cid, request, now_ms, at_ms, new_conversation_id) do
    state = expire(state, now_ms)

    with {:ok, speaker} <- find_member(party, speaker_cid),
         :ok <- request_shape(request) do
      fingerprint = Map.take(request, [:target_id, :conversation_id, :text])

      case Map.get(state.requests, speaker_cid) do
        %{id: id, fingerprint: ^fingerprint, result: result} when id == request.request_id ->
          {%{state | replayed: state.replayed + 1}, result, []}

        %{id: id} when id == request.request_id ->
          reject(state, :request_conflict)

        %{id: id} when id > request.request_id ->
          reject(state, :stale_request)

        _ ->
          {next, result, recipients} =
            accept(state, party, speaker, request, now_ms, at_ms, new_conversation_id)

          cache = %{id: request.request_id, fingerprint: fingerprint, result: result}
          {%{next | requests: Map.put(next.requests, speaker_cid, cache)}, result, recipients}
      end
    else
      {:error, reason} -> reject(state, reason)
    end
  end

  defp find_member(%{members: members}, cid) do
    case Enum.find(members, &(&1.cid == cid)) do
      nil -> {:error, :not_in_party}
      member -> {:ok, member}
    end
  end

  defp request_shape(%{
         request_id: id,
         target_id: target,
         conversation_id: conv,
         text: text
       })
       when is_integer(id) and id >= 0 and id <= @max_u64 and
              is_integer(target) and target >= 0 and target <= @max_u64 and
              is_integer(conv) and conv >= 0 and conv <= @max_u64 and
              is_binary(text),
       do: :ok

  defp request_shape(_), do: {:error, :invalid_request}

  defp accept(state, party, speaker, request, now_ms, at_ms, new_id) do
    with {:ok, text} <- validate_text(request.text),
         :ok <- interval(state.last_said[speaker.cid], now_ms, @limits.interval_ms, :rate_limited),
         :ok <- validate_target(party, request.target_id),
         {:ok, conv_id, conv} <-
           validate_conversation(
             state,
             party.id,
             speaker,
             request.conversation_id,
             now_ms,
             new_id
           ) do
      message = %{
        channel: :party,
        party_id: party.id,
        party_name: party.name,
        conversation_id: conv_id,
        turn: conv.turn + 1,
        speaker_id: speaker.cid,
        speaker_epoch: 0,
        speaker_kind: speaker.kind,
        speaker_name: speaker.name,
        target_id: request.target_id,
        at_ms: at_ms,
        text: text
      }

      next_conv = %{
        party_id: party.id,
        turn: message.turn,
        npc_turns: if(speaker.kind == 1, do: conv.npc_turns + 1, else: 0),
        last_ms: now_ms
      }

      next_state = %{
        state
        | conversations: Map.put(state.conversations, conv_id, next_conv),
          last_said: Map.put(state.last_said, speaker.cid, now_ms),
          last_topic:
            if(speaker.kind == 1 and request.conversation_id == 0,
              do: Map.put(state.last_topic, speaker.cid, now_ms),
              else: state.last_topic
            ),
          accepted: state.accepted + 1
      }

      recipients = Enum.map(party.members, & &1.cid)
      {next_state, {:ok, message}, recipients}
    else
      {:error, reason} -> reject(state, reason)
    end
  end

  defp validate_text(raw) do
    if String.valid?(raw) do
      trimmed = String.trim(raw)

      cond do
        Regex.match?(~r/[\x00-\x09\x0B-\x1F\x7F-\x9F]/u, raw) ->
          {:error, :invalid_text}

        trimmed == "" ->
          {:error, :empty_text}

        byte_size(trimmed) > @limits.max_bytes or String.length(trimmed) > @limits.max_chars ->
          {:error, :text_too_long}

        true ->
          {:ok, trimmed}
      end
    else
      {:error, :invalid_text}
    end
  end

  defp validate_target(_party, 0), do: :ok

  defp validate_target(%{members: members}, target_cid) do
    if Enum.any?(members, &(&1.cid == target_cid)),
      do: :ok,
      else: {:error, :target_not_in_party}
  end

  defp validate_conversation(state, party_id, speaker, 0, now_ms, new_id) do
    with :ok <-
           if(speaker.kind == 1,
             do:
               interval(
                 state.last_topic[speaker.cid],
                 now_ms,
                 @limits.npc_topic_interval_ms,
                 :topic_rate_limited
               ),
             else: :ok
           ) do
      {:ok, new_id, %{party_id: party_id, turn: 0, npc_turns: 0}}
    end
  end

  defp validate_conversation(state, party_id, speaker, conv_id, _now_ms, _new_id) do
    case Map.get(state.conversations, conv_id) do
      nil ->
        {:error, :conversation_expired}

      %{party_id: ^party_id} = conv ->
        if speaker.kind == 1 and conv.npc_turns >= @limits.npc_turn_limit do
          {:error, :conversation_limit}
        else
          {:ok, conv_id, conv}
        end

      _other_party ->
        {:error, :conversation_forbidden}
    end
  end

  defp interval(nil, _, _, _), do: :ok

  defp interval(previous, now_ms, required, reason),
    do: if(now_ms - previous >= required, do: :ok, else: {:error, reason})

  defp reject(state, reason), do: {%{state | rejected: state.rejected + 1}, {:error, reason}, []}
end
