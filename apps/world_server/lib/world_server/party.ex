defmodule WorldServer.Party do
  @moduledoc """
  全局系统功能：跨 Scene 的服务端权威队伍与队内聊天服务（玩家与 NPC 共用）。

  职责与边界：
  - 唯一拥有队伍花名册、单角色单队不变量、队长移交与队内聊天裁决（`WorldServer.Party.Chat`）；
  - 启动时自动从 PG（`DataService.Parties`）加载现存队伍，变更同步写库，冷重启后无损恢复；
  - 队聊投递只查询 `WorldServer.Session.lookup_owners/1`（不自建第二份在线进程表，跨 Scene 移交零陈旧 PID），
    向全队在线成员发送 `{:mmo_party, message}`，成员变动时同步推送 `{:mmo_party_roster, party}`；
  - 队内聊天消息结构与近场 `Session.Speech` 对齐并附 `channel: :party`、`party_id`、`party_name`，
    本阶段直接服务 NPC 拓荒协作，待 UE 侧接入队伍线协议后直接复用，零重写。
  """
  use GenServer
  require Logger

  alias DataService.Parties
  alias WorldServer.Party.Chat

  @default_max_members 8
  @max_name_bytes 64

  defstruct parties: %{},
            by_slug: %{},
            member_party: %{},
            chat: Chat.new(),
            next_id: 1,
            next_conversation_id: 1,
            persist: true,
            max_members: @default_max_members,
            lookup_owners_fn: nil,
            character_lookup_fn: nil,
            now_ms_fn: nil,
            at_ms_fn: nil

  @doc "启动权威队伍服务。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "创建新队伍；`opts` 支持 `slug:`、`max_members:`。"
  @spec create(GenServer.server(), integer(), String.t(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def create(server \\ __MODULE__, leader_cid, name, opts \\ []) do
    GenServer.call(server, {:create, leader_cid, name, opts})
  end

  @doc """
  按稳定 `slug` 幂等确保一支命名队伍存在并包含给定成员（供运维/NPC 登记脚本安全重跑）。
  若已有该 `slug` 队伍，复用其 `id` 并把尚未入队的成员补齐进队；若成员已在其他队伍返回 `{:error, {:already_in_other_party, cid}}`。
  """
  @spec ensure_party(GenServer.server(), String.t(), String.t(), integer(), [integer()]) ::
          {:ok, map()} | {:error, term()}
  def ensure_party(server \\ __MODULE__, slug, name, leader_cid, member_cids) do
    GenServer.call(server, {:ensure_party, slug, name, leader_cid, member_cids})
  end

  @doc "让角色加入指定队伍。"
  @spec join(GenServer.server(), integer(), integer()) :: {:ok, map()} | {:error, atom()}
  def join(server \\ __MODULE__, party_id, cid) do
    GenServer.call(server, {:join, party_id, cid})
  end

  @doc "角色主动退队；若队长退队自动移交下一位成员，最后一人退队则自动解散队伍。"
  @spec leave(GenServer.server(), integer()) :: :ok | {:error, atom()}
  def leave(server \\ __MODULE__, cid) do
    GenServer.call(server, {:leave, cid})
  end

  @doc "队长踢出指定队员。"
  @spec kick(GenServer.server(), integer(), integer()) :: {:ok, map()} | {:error, atom()}
  def kick(server \\ __MODULE__, leader_cid, target_cid) do
    GenServer.call(server, {:kick, leader_cid, target_cid})
  end

  @doc "队长解散队伍。"
  @spec disband(GenServer.server(), integer()) :: :ok | {:error, atom()}
  def disband(server \\ __MODULE__, leader_cid) do
    GenServer.call(server, {:disband, leader_cid})
  end

  @doc "队长转让队长职务给队内另一成员。"
  @spec transfer_leader(GenServer.server(), integer(), integer()) ::
          {:ok, map()} | {:error, atom()}
  def transfer_leader(server \\ __MODULE__, leader_cid, new_leader_cid) do
    GenServer.call(server, {:transfer_leader, leader_cid, new_leader_cid})
  end

  @doc "查询某角色所属队伍快照；未入队或服务未启动返回 `:none`。"
  @spec party_of(GenServer.server(), integer()) :: {:ok, map()} | :none
  def party_of(server \\ __MODULE__, cid) do
    GenServer.call(server, {:party_of, cid})
  catch
    :exit, {:noproc, _} -> :none
  end

  @doc "按 `slug` 查询队伍快照。"
  @spec party_by_slug(GenServer.server(), String.t()) :: {:ok, map()} | :none
  def party_by_slug(server \\ __MODULE__, slug) do
    GenServer.call(server, {:party_by_slug, slug})
  catch
    :exit, {:noproc, _} -> :none
  end

  @doc "在所属队伍中发言（无视距离、跨 Scene）；接纳后自动向全队在线成员投递 `{:mmo_party, message}`。"
  @spec say(GenServer.server(), integer(), map()) :: {:ok, map()} | {:error, atom()}
  def say(server \\ __MODULE__, speaker_cid, request) do
    GenServer.call(server, {:say, speaker_cid, request})
  catch
    :exit, {:noproc, _} -> {:error, :party_unavailable}
  end

  @doc "只读观测快照（队伍数、成员数、队聊接纳/拒绝/重放计数）。"
  @spec observe(GenServer.server()) :: map()
  def observe(server \\ __MODULE__) do
    GenServer.call(server, :observe)
  end

  # ---- GenServer 回调 ----

  @impl true
  def init(opts) do
    persist = Keyword.get(opts, :persist, Parties.available?())

    state = %__MODULE__{
      persist: persist,
      max_members: Keyword.get(opts, :max_members, @default_max_members),
      lookup_owners_fn:
        Keyword.get(opts, :lookup_owners_fn, &WorldServer.Session.lookup_owners/1),
      character_lookup_fn: Keyword.get(opts, :character_lookup_fn, &Parties.character_profiles/1),
      now_ms_fn: Keyword.get(opts, :now_ms_fn, fn -> System.monotonic_time(:millisecond) end),
      at_ms_fn: Keyword.get(opts, :at_ms_fn, fn -> System.system_time(:millisecond) end)
    }

    state = if persist, do: load_persisted(state), else: state
    {:ok, state}
  end

  @impl true
  def handle_call({:create, leader_cid, name, opts}, _from, state) do
    slug = Keyword.get(opts, :slug)

    with :ok <- validate_cid(leader_cid),
         {:ok, clean_name} <- validate_name(name),
         :ok <- validate_slug(slug),
         :ok <- ensure_not_in_party(state, leader_cid),
         :ok <- ensure_slug_free(state, slug),
         {:ok, party, state} <- do_create_party(state, leader_cid, clean_name, slug) do
      broadcast_roster(state, party)
      {:reply, {:ok, party}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:ensure_party, slug, name, leader_cid, member_cids}, _from, state) do
    cids = Enum.uniq([leader_cid | List.wrap(member_cids)])

    with :ok <- validate_slug(slug),
         true <- is_binary(slug) or {:error, :invalid_slug},
         {:ok, clean_name} <- validate_name(name),
         :ok <- validate_cids(cids),
         true <- length(cids) <= state.max_members or {:error, :party_full} do
      case Map.get(state.by_slug, slug) do
        nil ->
          with :ok <- ensure_all_free(state, cids, nil),
               {:ok, party, state} <- do_create_party(state, leader_cid, clean_name, slug),
               {:ok, party, state} <- add_members(state, party.id, cids -- [leader_cid]) do
            broadcast_roster(state, party)
            {:reply, {:ok, party}, state}
          else
            {:error, reason} -> {:reply, {:error, reason}, state}
          end

        party_id ->
          party = Map.fetch!(state.parties, party_id)
          existing_cids = MapSet.new(Enum.map(party.members, & &1.cid))
          to_add = Enum.reject(cids, &MapSet.member?(existing_cids, &1))

          cond do
            length(party.members) + length(to_add) > state.max_members ->
              {:reply, {:error, :party_full}, state}

            true ->
              with :ok <- ensure_all_free(state, to_add, party_id),
                   {:ok, updated, state} <- add_members(state, party_id, to_add) do
                broadcast_roster(state, updated)
                {:reply, {:ok, updated}, state}
              else
                {:error, reason} -> {:reply, {:error, reason}, state}
              end
          end
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:join, party_id, cid}, _from, state) do
    with :ok <- validate_cid(cid),
         {:ok, party} <- fetch_party(state, party_id),
         :ok <- ensure_not_in_party(state, cid),
         true <- length(party.members) < state.max_members or {:error, :party_full},
         {:ok, updated, state} <- add_members(state, party_id, [cid]) do
      broadcast_roster(state, updated)
      {:reply, {:ok, updated}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:leave, cid}, _from, state) do
    with {:ok, party} <- fetch_member_party(state, cid) do
      state = do_remove_member(state, party, cid)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:kick, leader_cid, target_cid}, _from, state) do
    with {:ok, party} <- fetch_member_party(state, leader_cid),
         true <- party.leader_cid == leader_cid or {:error, :not_leader},
         true <- target_cid != leader_cid or {:error, :cannot_kick_self},
         true <-
           Enum.any?(party.members, &(&1.cid == target_cid)) or {:error, :target_not_in_party} do
      state = do_remove_member(state, party, target_cid)
      {:reply, {:ok, Map.get(state.parties, party.id)}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:disband, leader_cid}, _from, state) do
    with {:ok, party} <- fetch_member_party(state, leader_cid),
         true <- party.leader_cid == leader_cid or {:error, :not_leader} do
      state = do_disband(state, party)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:transfer_leader, leader_cid, new_leader_cid}, _from, state) do
    with {:ok, party} <- fetch_member_party(state, leader_cid),
         true <- party.leader_cid == leader_cid or {:error, :not_leader},
         true <-
           Enum.any?(party.members, &(&1.cid == new_leader_cid)) or {:error, :target_not_in_party} do
      if state.persist, do: :ok = Parties.update_leader(party.id, new_leader_cid)

      members =
        Enum.map(party.members, fn m ->
          %{m | role: if(m.cid == new_leader_cid, do: :leader, else: :member)}
        end)

      updated = %{party | leader_cid: new_leader_cid, members: members}
      state = %{state | parties: Map.put(state.parties, party.id, updated)}
      broadcast_roster(state, updated)
      {:reply, {:ok, updated}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:party_of, cid}, _from, state) do
    case Map.get(state.member_party, cid) do
      nil -> {:reply, :none, state}
      party_id -> {:reply, {:ok, Map.fetch!(state.parties, party_id)}, state}
    end
  end

  def handle_call({:party_by_slug, slug}, _from, state) do
    case Map.get(state.by_slug, slug) do
      nil -> {:reply, :none, state}
      party_id -> {:reply, {:ok, Map.fetch!(state.parties, party_id)}, state}
    end
  end

  def handle_call({:say, speaker_cid, request}, _from, state) do
    case Map.get(state.member_party, speaker_cid) do
      nil ->
        {:reply, {:error, :not_in_party}, state}

      party_id ->
        party = Map.fetch!(state.parties, party_id)
        now_ms = state.now_ms_fn.()
        at_ms = state.at_ms_fn.()
        new_conv_id = state.next_conversation_id

        {chat, result, recipients} =
          Chat.say(state.chat, party, speaker_cid, request, now_ms, at_ms, new_conv_id)

        next_conv =
          case result do
            {:ok, %{conversation_id: ^new_conv_id}} -> new_conv_id + 1
            _ -> new_conv_id
          end

        state = %{state | chat: chat, next_conversation_id: next_conv}

        with {:ok, message} <- result,
             true <- recipients != [] do
          deliver_message(state, recipients, {:mmo_party, message})

          Logger.info(
            "party.chat party_id=#{party.id} conversation_id=#{message.conversation_id} " <>
              "turn=#{message.turn} speaker=#{message.speaker_id} target=#{message.target_id} " <>
              "recipients=#{length(recipients)}"
          )
        end

        {:reply, result, state}
    end
  end

  def handle_call(:observe, _from, state) do
    snapshot =
      state.chat
      |> Chat.observe()
      |> Map.merge(%{
        parties: map_size(state.parties),
        members: map_size(state.member_party)
      })

    {:reply, snapshot, state}
  end

  # ---- 内部辅助 ----

  defp load_persisted(state) do
    loaded = Parties.list_all()

    Enum.reduce(loaded, state, fn party, acc ->
      member_map = Map.new(party.members, &{&1.cid, party.id})

      by_slug =
        if is_binary(party.slug),
          do: Map.put(acc.by_slug, party.slug, party.id),
          else: acc.by_slug

      %{
        acc
        | parties: Map.put(acc.parties, party.id, party),
          by_slug: by_slug,
          member_party: Map.merge(acc.member_party, member_map),
          next_id: max(acc.next_id, party.id + 1)
      }
    end)
  rescue
    e ->
      Logger.warning("world_party_load_failed reason=#{Exception.message(e)}")
      state
  end

  defp do_create_party(state, leader_cid, name, slug) do
    profiles = state.character_lookup_fn.([leader_cid])
    leader_member = build_member(leader_cid, :leader, profiles)

    result =
      if state.persist do
        Parties.create_party(leader_cid, name, slug)
      else
        {:ok, state.next_id}
      end

    case result do
      {:ok, party_id} ->
        party = %{
          id: party_id,
          slug: slug,
          name: name,
          leader_cid: leader_cid,
          members: [leader_member]
        }

        by_slug =
          if is_binary(slug), do: Map.put(state.by_slug, slug, party_id), else: state.by_slug

        next = %{
          state
          | parties: Map.put(state.parties, party_id, party),
            by_slug: by_slug,
            member_party: Map.put(state.member_party, leader_cid, party_id),
            next_id: max(state.next_id, party_id + 1)
        }

        {:ok, party, next}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp add_members(state, party_id, []), do: {:ok, Map.fetch!(state.parties, party_id), state}

  defp add_members(state, party_id, cids) do
    party = Map.fetch!(state.parties, party_id)
    profiles = state.character_lookup_fn.(cids)

    new_members =
      Enum.map(cids, fn cid ->
        if state.persist, do: :ok = Parties.add_member(party_id, cid, :member)
        build_member(cid, :member, profiles)
      end)

    updated = %{party | members: party.members ++ new_members}
    added_index = Map.new(cids, &{&1, party_id})

    next = %{
      state
      | parties: Map.put(state.parties, party_id, updated),
        member_party: Map.merge(state.member_party, added_index)
    }

    {:ok, updated, next}
  end

  defp do_remove_member(state, party, cid) do
    if state.persist, do: :ok = Parties.remove_member(cid)
    remaining = Enum.reject(party.members, &(&1.cid == cid))
    deliver_message(state, [cid], {:mmo_party_roster, nil})

    case remaining do
      [] ->
        do_disband(state, party)

      [first | _] ->
        {leader_cid, members} =
          if party.leader_cid == cid do
            if state.persist, do: :ok = Parties.update_leader(party.id, first.cid)

            {first.cid,
             Enum.map(remaining, fn m ->
               %{m | role: if(m.cid == first.cid, do: :leader, else: :member)}
             end)}
          else
            {party.leader_cid, remaining}
          end

        updated = %{party | leader_cid: leader_cid, members: members}

        next = %{
          state
          | parties: Map.put(state.parties, party.id, updated),
            member_party: Map.delete(state.member_party, cid)
        }

        broadcast_roster(next, updated)
        next
    end
  end

  defp do_disband(state, party) do
    if state.persist, do: :ok = Parties.delete_party(party.id)
    member_cids = Enum.map(party.members, & &1.cid)
    deliver_message(state, member_cids, {:mmo_party_roster, nil})

    by_slug =
      if is_binary(party.slug), do: Map.delete(state.by_slug, party.slug), else: state.by_slug

    %{
      state
      | parties: Map.delete(state.parties, party.id),
        by_slug: by_slug,
        member_party: Map.drop(state.member_party, member_cids),
        chat: Chat.drop_party(state.chat, party.id)
    }
  end

  defp broadcast_roster(state, party) do
    recipients = Enum.map(party.members, & &1.cid)
    deliver_message(state, recipients, {:mmo_party_roster, party})
  end

  defp deliver_message(state, cids, payload) do
    owners = state.lookup_owners_fn.(cids)

    for cid <- cids,
        %{pid: pid} <- [Map.get(owners, cid)],
        is_pid(pid) do
      send(pid, payload)
    end

    :ok
  end

  defp build_member(cid, role, profiles) do
    profile = Map.get(profiles, cid, %{})

    %{
      cid: cid,
      name: Map.get(profile, :name) || "actor #{cid}",
      kind: Map.get(profile, :kind, 0),
      role: role
    }
  end

  defp fetch_party(state, party_id) do
    case Map.get(state.parties, party_id) do
      nil -> {:error, :party_not_found}
      party -> {:ok, party}
    end
  end

  defp fetch_member_party(state, cid) do
    case Map.get(state.member_party, cid) do
      nil -> {:error, :not_in_party}
      party_id -> fetch_party(state, party_id)
    end
  end

  defp validate_cid(cid) when is_integer(cid) and cid > 0, do: :ok
  defp validate_cid(_), do: {:error, :invalid_cid}

  defp validate_cids(cids) do
    if Enum.all?(cids, &(is_integer(&1) and &1 > 0)), do: :ok, else: {:error, :invalid_cid}
  end

  defp validate_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed != "" and byte_size(trimmed) <= @max_name_bytes,
      do: {:ok, trimmed},
      else: {:error, :invalid_name}
  end

  defp validate_name(_), do: {:error, :invalid_name}

  defp validate_slug(nil), do: :ok

  defp validate_slug(slug) when is_binary(slug) do
    if Regex.match?(~r/^[a-z0-9][a-z0-9_-]{0,63}$/, slug),
      do: :ok,
      else: {:error, :invalid_slug}
  end

  defp validate_slug(_), do: {:error, :invalid_slug}

  defp ensure_not_in_party(state, cid) do
    if Map.has_key?(state.member_party, cid), do: {:error, :already_in_party}, else: :ok
  end

  defp ensure_slug_free(_state, nil), do: :ok

  defp ensure_slug_free(state, slug) do
    if Map.has_key?(state.by_slug, slug), do: {:error, :slug_taken}, else: :ok
  end

  defp ensure_all_free(state, cids, allowed_party_id) do
    case Enum.find(cids, fn cid ->
           case Map.get(state.member_party, cid) do
             nil -> false
             ^allowed_party_id -> false
             _other -> true
           end
         end) do
      nil -> :ok
      cid -> {:error, {:already_in_other_party, cid}}
    end
  end
end
