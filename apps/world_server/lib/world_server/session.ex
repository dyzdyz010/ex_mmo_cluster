defmodule WorldServer.Session do
  @moduledoc """
  全局系统功能：角色会话占用的唯一登记处，不依赖传输。

  职责边界：
  - 按 `cid` 串行化 `claim` / 断线持久化驱逐（`active_claims` + `claim_queues`），慢 Scene 不阻塞其他角色；
  - 跨 Scene `commit_transfer` 在独立监视进程中执行（`pending_commits`），提交前保持旧 owner；
  - 驱逐失败或网络分区（`:nodedown` / `:noconnection`）时保留未确认归属（`characters` / `draining`）并拒绝脑裂覆盖，
    由 `Process.monitor(player_pid)` 与 `:nodeup` 自动回收已退出进程。
  """
  use GenServer
  alias MmoContracts.Session.Identity

  @online_table :world_session_online

  defstruct opts: [],
            next_epoch: 0,
            characters: %{},
            online_table: nil,
            draining: %{},
            active_claims: %{},
            claim_queues: %{},
            pending_commits: %{},
            prepared_players: %{},
            player_monitors: %{},
            disconnected: %{}

  @type owner_tag :: {:owner | :draining, integer(), Identity.t()}
  @type t :: %__MODULE__{
          opts: keyword(),
          next_epoch: integer(),
          characters: %{optional(integer()) => map()},
          online_table: atom() | :ets.tid() | nil,
          draining: %{optional(integer()) => [map()]},
          active_claims: %{optional(integer()) => map()},
          claim_queues: %{optional(integer()) => :queue.queue()},
          pending_commits: %{optional(reference()) => map()},
          prepared_players: %{optional(Identity.t()) => map()},
          player_monitors: %{optional(reference()) => owner_tag()},
          disconnected: %{optional(node()) => [{owner_tag(), pid()}]}
        }

  @doc "无锁只读查询在线角色会话（直读 ETS，绝不 GenServer.call）；表不存在或角色离线返回 nil。"
  @spec lookup_online(integer(), atom() | :ets.tid()) :: map() | nil
  def lookup_online(cid, table \\ @online_table) when is_integer(cid) do
    case :ets.lookup(table, cid) do
      [{^cid, entry}] -> entry
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "无锁只读查询当前在线真人玩家数量（直读 ETS，排除 NPC）；表不存在返回 0。"
  @spec online_human_count(atom() | :ets.tid()) :: non_neg_integer()
  def online_human_count(table \\ @online_table) do
    :ets.select_count(table, [{{:_, %{kind: :player}}, [], [true]}])
  rescue
    ArgumentError -> 0
  end

  @doc "启动唯一会话登记处；生产由 WorldServer 监督，测试可使用独立名字。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(
      __MODULE__,
      opts,
      Keyword.put(Keyword.take(opts, [:name]), :hibernate_after, 1000)
    )
  end

  @doc "以调用进程占用角色并加入权威 Scene，替换同 cid 的旧会话。"
  @spec claim(GenServer.server(), module(), map(), map(), pos_integer()) ::
          {Identity.t() | nil, term()}
  def claim(server, scene, route, character, timeout \\ 15_000) do
    # 在调用方冻结截止时间，防止队列排队导致调用方已超时后仍驱逐在线 owner。
    req_ref = make_ref()

    deadline_ms =
      System.monotonic_time(:millisecond) + max(timeout - min(250, div(timeout, 5)), 1)

    try do
      GenServer.call(
        server,
        {:claim_deadline, req_ref, deadline_ms, scene, route, character},
        timeout
      )
    catch
      :exit, {:timeout, _} = reason ->
        GenServer.cast(server, {:cancel_claim, character.id, req_ref})
        {nil, {:error, {:claim_timeout, reason}}}
    end
  end

  @doc "准备跨 Scene 移交；调用者必须仍是该身份的 owner。"
  @spec prepare_transfer(GenServer.server(), Identity.t(), pos_integer(), map()) ::
          {:ok, Identity.t(), map(), pid()} | {:error, term()}
  def prepare_transfer(server, identity, target_scene_id, artifact),
    do: GenServer.call(server, {:prepare_transfer, identity, target_scene_id, artifact})

  @doc "提交已经准备好的移交；提交前旧 Scene 保持 owner。"
  @spec commit_transfer(GenServer.server(), Identity.t(), Identity.t(), integer()) ::
          :ok | {:error, term()}
  def commit_transfer(server, old, fresh, cid) do
    GenServer.call(server, {:commit_transfer, old, fresh, cid}, 15_000)
  catch
    :exit, {:timeout, _} = reason -> {:error, {:commit_timeout, reason}}
  end

  @doc """
  按角色 ID 批量查询当前在线归属进程（供 `WorldServer.Party` 等跨 Scene 路由消费，唯一事实源）。
  返回 `%{cid => %{pid: pid, identity: Identity.t(), scene_id: integer()}}`；服务未启动或离线角色不在表中。
  """
  @spec lookup_owners(GenServer.server(), [integer()]) :: %{optional(integer()) => map()}
  def lookup_owners(server \\ __MODULE__, cids) when is_list(cids) do
    if cids == [] do
      %{}
    else
      GenServer.call(server, {:lookup_owners, cids}, 5_000)
    end
  catch
    :exit, {:noproc, _} -> %{}
    :exit, {:timeout, _} -> %{}
  end

  @impl true
  def init(opts) do
    if Node.alive?(), do: :ok = :net_kernel.monitor_nodes(true)

    table =
      case Keyword.fetch(opts, :online_table) do
        {:ok, name} when is_atom(name) and name != nil ->
          :ets.new(name, [:set, :protected, :named_table, read_concurrency: true])

        :error ->
          if Keyword.get(opts, :name) == __MODULE__ do
            :ets.new(@online_table, [:set, :protected, :named_table, read_concurrency: true])
          else
            :ets.new(@online_table, [:set, :protected, read_concurrency: true])
          end
      end

    {:ok,
     %__MODULE__{opts: opts, next_epoch: System.system_time(:microsecond), online_table: table}}
  end

  # ---- 异步工作进程完成回执 ----

  @impl true
  def handle_info({:evict_done, cid, evict_ref, result}, state) do
    case Map.get(state.active_claims, cid) do
      %{kind: :evict, ref: ^evict_ref} = job ->
        Process.demonitor(job.monitor, [:flush])
        state = %{state | active_claims: Map.delete(state.active_claims, cid)}

        state =
          case result do
            :ok ->
              clear_draining(state, cid, job.evict_list)

            {:error, {:eviction_failed, failed_target, _reason}} ->
              record_failed_eviction(state, cid, job.previous, failed_target)

            {:error, _} ->
              restore_previous(state, cid, job.previous)
          end

        {:noreply, maybe_drain_next(state, cid)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:claim_done, cid, claim_ref, result}, state) do
    case Map.get(state.active_claims, cid) do
      %{kind: :claim, ref: ^claim_ref} = claim ->
        Process.demonitor(claim.monitor, [:flush])
        state = %{state | active_claims: Map.delete(state.active_claims, cid)}
        expired? = claim.cancelled or System.monotonic_time(:millisecond) >= claim.deadline_ms
        queued_next? = has_live_queued?(state.claim_queues, cid)

        state =
          case result do
            {:ok, player} ->
              state = clear_draining(state, cid, claim.evict_list)
              owner = build_owner(claim, player)

              if Process.alive?(claim.pid) and not expired? and not queued_next? do
                GenServer.reply(claim.from, {claim.identity, result})
                put_character(state, cid, owner)
              else
                if not claim.cancelled and Process.alive?(claim.pid) do
                  GenServer.reply(claim.from, {claim.identity, {:error, :stale_owner}})
                end

                if queued_next? do
                  put_character(state, cid, owner)
                else
                  Process.demonitor(owner.monitor, [:flush])
                  start_down_eviction(state, cid, owner)
                end
              end

            {:error, {:eviction_failed, failed_target, reason}} ->
              state = record_failed_eviction(state, cid, claim.previous, failed_target)
              reply_if_live(claim, {claim.identity, {:error, {:eviction_failed, reason}}})
              state

            {:error, :claim_expired} ->
              state = restore_previous(state, cid, claim.previous)
              reply_if_live(claim, {claim.identity, result})
              state

            _other ->
              reply_if_live(claim, {claim.identity, result})
              state
          end

        {:noreply, maybe_drain_next(state, cid)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:commit_transfer_done, commit_ref, result}, state) do
    case Map.pop(state.pending_commits, commit_ref) do
      {nil, _} ->
        {:noreply, state}

      {commit, pending_commits} ->
        Process.demonitor(commit.monitor, [:flush])
        state = %{state | pending_commits: pending_commits}

        case {result, Map.get(state.characters, commit.cid)} do
          {:ok, %{pid: pid, identity: old} = owner}
          when pid == commit.pid and old == commit.old ->
            owner = %{
              owner
              | identity: commit.fresh,
                scene_ref: commit.route.scene_ref,
                player: commit.player
            }

            GenServer.reply(commit.from, :ok)
            {:noreply, put_character(state, commit.cid, owner)}

          {:ok, _} ->
            # 提交期间原 owner 已变更：目标已激活 Player，纳入 draining 等待确认退场。
            state = add_draining(state, commit.cid, commit_target(commit))
            safe_leave_scene(commit.route.scene_ref, commit.fresh, 2)
            GenServer.reply(commit.from, {:error, :stale_owner})
            {:noreply, state}

          {other, _} ->
            state = add_draining(state, commit.cid, commit_target(commit))
            GenServer.reply(commit.from, other)
            {:noreply, state}
        end
    end
  end

  # ---- 节点重连与进程退出监视 ----

  def handle_info({:nodedown, _node}, state), do: {:noreply, state}

  def handle_info({:nodeup, up_node}, state) do
    {pending, disconnected} = Map.pop(state.disconnected, up_node, [])
    state = %{state | disconnected: disconnected}

    state =
      Enum.reduce(pending, state, fn {tag, player_pid}, acc ->
        if tag_active?(acc, tag), do: watch_player(acc, player_pid, tag), else: acc
      end)

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      Map.has_key?(state.player_monitors, ref) ->
        handle_player_down(state, ref, pid, reason)

      job_entry = Enum.find(state.active_claims, fn {_, j} -> j.monitor == ref end) ->
        handle_claim_worker_down(state, job_entry, reason)

      commit_entry = Enum.find(state.pending_commits, fn {_, c} -> c.monitor == ref end) ->
        handle_commit_worker_down(state, commit_entry, reason)

      true ->
        handle_controller_down(state, ref, pid)
    end
  end

  # ---- 公共请求 ----

  @impl true
  def handle_cast({:cancel_claim, cid, req_ref}, state) do
    {removed?, queues} = drop_queued_claim(state.claim_queues, cid, req_ref)

    active_claims =
      if removed? do
        state.active_claims
      else
        case Map.get(state.active_claims, cid) do
          %{kind: :claim, req_ref: ^req_ref} = job ->
            Map.put(state.active_claims, cid, %{job | cancelled: true})

          _ ->
            state.active_claims
        end
      end

    {:noreply, %{state | claim_queues: queues, active_claims: active_claims}}
  end

  @impl true
  def handle_call({:lookup_owners, cids}, _from, state) do
    owners =
      for cid <- cids,
          %{pid: pid, identity: identity} <- [Map.get(state.characters, cid)],
          Process.alive?(pid),
          into: %{} do
        {cid, %{pid: pid, identity: identity, scene_id: identity.scene_id}}
      end

    {:reply, owners, state}
  end

  def handle_call({:claim, scene, route, character}, from, state),
    do: handle_call({:claim, scene, route, character, 15_000}, from, state)

  def handle_call({:claim, scene, route, character, timeout}, from, state) do
    deadline_ms =
      System.monotonic_time(:millisecond) + max(timeout - min(250, div(timeout, 5)), 1)

    handle_call({:claim_deadline, make_ref(), deadline_ms, scene, route, character}, from, state)
  end

  def handle_call(
        {:claim_deadline, req_ref, deadline_ms, scene, route, character},
        {pid, _} = from,
        state
      ) do
    cid = character.id

    if not Process.alive?(pid) or System.monotonic_time(:millisecond) >= deadline_ms do
      {:reply, {nil, {:error, :claim_expired}}, state}
    else
      req = %{
        req_ref: req_ref,
        scene: scene,
        route: route,
        character: character,
        pid: pid,
        from: from,
        deadline_ms: deadline_ms
      }

      if Map.has_key?(state.active_claims, cid) do
        queues =
          Map.update(state.claim_queues, cid, :queue.in(req, :queue.new()), &:queue.in(req, &1))

        {:noreply, %{state | claim_queues: queues}}
      else
        {:noreply, start_claim(state, cid, req)}
      end
    end
  end

  def handle_call({:prepare_transfer, old, target_scene_id, artifact}, {pid, _}, state) do
    case state.characters[artifact.id] do
      %{pid: ^pid, identity: ^old} ->
        router = Keyword.get(state.opts, :route_module, WorldServer.Movement)

        with {:ok, route} <- router.route(target_scene_id) do
          fresh = %Identity{
            session_epoch: state.next_epoch,
            scene_id: target_scene_id,
            scene_epoch: route.scene_epoch
          }

          state = %{state | next_epoch: state.next_epoch + 1}

          case router.prepare_transfer(old, fresh, artifact, pid) do
            {:ok, player} ->
              prepared =
                Map.put(state.prepared_players, fresh, %{
                  cid: artifact.id,
                  pid: pid,
                  player: player
                })

              {:reply, {:ok, fresh, route, player}, %{state | prepared_players: prepared}}

            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      _ ->
        {:reply, {:error, :stale_owner}, state}
    end
  end

  def handle_call({:commit_transfer, old, fresh, cid}, {pid, _} = from, state) do
    case state.characters[cid] do
      %{pid: ^pid, identity: ^old} = owner ->
        if Enum.any?(state.pending_commits, fn {_, c} -> c.cid == cid and c.old == old end) do
          {:reply, {:error, :transfer_in_progress}, state}
        else
          router = Keyword.get(state.opts, :route_module, WorldServer.Movement)

          case router.route(fresh.scene_id) do
            {:ok, route} ->
              {prepared, prepared_players} = Map.pop(state.prepared_players, fresh)
              session_pid = self()
              commit_ref = make_ref()

              {_worker, mon_ref} =
                spawn_monitor(fn ->
                  result =
                    try do
                      router.commit_transfer(old, fresh)
                    catch
                      kind, reason -> {:error, {:commit_exit, {kind, reason}}}
                    end

                  send(session_pid, {:commit_transfer_done, commit_ref, result})
                end)

              commit = %{
                cid: cid,
                pid: pid,
                old: old,
                fresh: fresh,
                scene: owner.scene,
                character_kind: Map.get(owner, :character_kind, :player),
                player: if(prepared, do: prepared.player, else: nil),
                route: route,
                from: from,
                monitor: mon_ref
              }

              {:noreply,
               %{
                 state
                 | prepared_players: prepared_players,
                   pending_commits: Map.put(state.pending_commits, commit_ref, commit)
               }}

            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end
        end

      _ ->
        {:reply, {:error, :stale_owner}, state}
    end
  end

  # ---- 进程 :DOWN 细分处理 ----

  defp handle_player_down(state, ref, pid, reason) do
    {tag, player_monitors} = Map.pop(state.player_monitors, ref)
    state = %{state | player_monitors: player_monitors}

    if reason == :noconnection do
      # 分区断链不代表远端 Player 已落盘退出：保留归属拒绝脑裂，等 :nodeup 重挂监视。
      remote = node(pid)
      entry = {tag, pid}

      disconnected =
        Map.update(state.disconnected, remote, [entry], fn list ->
          if Enum.any?(list, fn {t, _} -> t == tag end), do: list, else: [entry | list]
        end)

      {:noreply, %{state | disconnected: disconnected}}
    else
      {cid, state} =
        case tag do
          {:owner, cid, identity} ->
            case Map.get(state.characters, cid) do
              %{identity: ^identity, pid: gate_pid} ->
                if Process.alive?(gate_pid),
                  do: {cid, state},
                  else: {cid, delete_character(state, cid)}

              _ ->
                {cid, state}
            end

          {:draining, cid, identity} ->
            {cid, remove_draining(state, cid, identity)}
        end

      {:noreply, maybe_drain_next(state, cid)}
    end
  end

  defp handle_claim_worker_down(state, {cid, job}, reason) do
    state =
      %{state | active_claims: Map.delete(state.active_claims, cid)}
      |> restore_previous(cid, job.previous)

    if job.kind == :claim,
      do: reply_if_live(job, {job.identity, {:error, {:claim_crashed, reason}}})

    {:noreply, maybe_drain_next(state, cid)}
  end

  defp handle_commit_worker_down(state, {commit_ref, commit}, reason) do
    state =
      %{state | pending_commits: Map.delete(state.pending_commits, commit_ref)}
      |> add_draining(commit.cid, commit_target(commit))

    GenServer.reply(commit.from, {:error, {:commit_crashed, reason}})
    {:noreply, state}
  end

  defp handle_controller_down(state, ref, pid) do
    prepared_players = Map.reject(state.prepared_players, fn {_k, e} -> e.pid == pid end)
    state = %{state | prepared_players: prepared_players}

    down_owners =
      for {cid, owner} <- state.characters,
          owner.pid == pid and owner.monitor == ref,
          do: {cid, owner}

    state =
      Enum.reduce(down_owners, state, fn {cid, owner}, acc ->
        acc = delete_character(acc, cid)
        start_down_eviction(acc, cid, owner)
      end)

    {:noreply, state}
  end

  # ---- 串行 claim / evict 启动与队列推进 ----

  defp start_down_eviction(state, cid, owner) do
    if Map.has_key?(state.active_claims, cid) do
      put_character(state, cid, owner)
    else
      evict_list = collect_evict_targets(state, cid, owner)
      deadline_ms = System.monotonic_time(:millisecond) + 5_000 * max(length(evict_list), 1)
      session_pid = self()
      evict_ref = make_ref()

      {_worker, mon_ref} =
        spawn_monitor(fn ->
          send(
            session_pid,
            {:evict_done, cid, evict_ref, evict_all_durable(evict_list, deadline_ms)}
          )
        end)

      job = %{
        kind: :evict,
        ref: evict_ref,
        cid: cid,
        previous: owner,
        evict_list: evict_list,
        monitor: mon_ref
      }

      %{state | active_claims: Map.put(state.active_claims, cid, job)}
    end
  end

  defp start_claim(state, cid, req) do
    if not Process.alive?(req.pid) or System.monotonic_time(:millisecond) >= req.deadline_ms do
      if Process.alive?(req.pid), do: GenServer.reply(req.from, {nil, {:error, :claim_expired}})
      drain_next_claim(state, cid)
    else
      previous = Map.get(state.characters, cid)
      state = delete_character(state, cid)
      if previous != nil, do: send(previous.pid, {:mmo_close, previous.identity, 2})

      evict_list = collect_evict_targets(state, cid, previous)

      identity = %Identity{
        session_epoch: state.next_epoch,
        scene_id: req.route.scene_id,
        scene_epoch: req.route.scene_epoch
      }

      session_pid = self()
      claim_ref = make_ref()

      {_worker, mon_ref} =
        spawn_monitor(fn ->
          result = run_claim_worker(req, identity, evict_list)
          send(session_pid, {:claim_done, cid, claim_ref, result})
        end)

      claim = %{
        kind: :claim,
        ref: claim_ref,
        req_ref: req.req_ref,
        cancelled: false,
        cid: cid,
        pid: req.pid,
        identity: identity,
        scene: req.scene,
        character_kind: normalize_character_kind(req.character),
        route: req.route,
        previous: previous,
        evict_list: evict_list,
        deadline_ms: req.deadline_ms,
        from: req.from,
        monitor: mon_ref
      }

      %{
        state
        | next_epoch: state.next_epoch + 1,
          active_claims: Map.put(state.active_claims, cid, claim)
      }
    end
  end

  defp run_claim_worker(req, identity, evict_list) do
    cond do
      not Process.alive?(req.pid) or System.monotonic_time(:millisecond) >= req.deadline_ms ->
        {:error, :claim_expired}

      true ->
        case evict_all_durable(evict_list, req.deadline_ms) do
          :ok ->
            if not Process.alive?(req.pid) or
                 System.monotonic_time(:millisecond) >= req.deadline_ms do
              {:error, :claim_expired}
            else
              try do
                req.scene.join(req.route.scene_ref, identity, req.character, req.pid)
              catch
                :exit, reason ->
                  safe_leave_scene(req.route.scene_ref, identity, 2)
                  {:error, {:join_failed, reason}}
              end
            end

          {:error, _} = error ->
            error
        end
    end
  end

  # ---- 统一归属与监视辅助 ----

  defp build_owner(claim, player) do
    %{
      pid: claim.pid,
      player: player,
      identity: claim.identity,
      monitor: Process.monitor(claim.pid),
      scene: claim.scene,
      character_kind: Map.get(claim, :character_kind, :player),
      scene_ref: claim.route.scene_ref
    }
  end

  defp commit_target(commit) do
    %{
      pid: commit.pid,
      player: commit.player,
      identity: commit.fresh,
      scene: commit.scene,
      character_kind: Map.get(commit, :character_kind, :player),
      scene_ref: commit.route.scene_ref
    }
  end

  defp normalize_character_kind(%{kind: kind}) when kind in ["npc", :npc], do: :npc
  defp normalize_character_kind(_), do: :player

  defp collect_evict_targets(state, cid, previous) do
    pending = for {_, c} <- state.pending_commits, c.cid == cid, do: commit_target(c)
    draining = Map.get(state.draining, cid, [])
    prev_list = if previous != nil, do: [previous], else: []
    Enum.uniq_by(pending ++ draining ++ prev_list, &{&1.scene_ref, &1.identity})
  end

  defp record_failed_eviction(state, cid, previous, failed_target) do
    state =
      if previous == nil or failed_target.identity != previous.identity do
        add_draining(state, cid, failed_target)
      else
        state
      end

    restore_previous(state, cid, previous)
  end

  defp restore_previous(state, _cid, nil), do: state

  defp restore_previous(state, cid, previous) do
    if Map.has_key?(state.characters, cid) do
      state
    else
      next = put_character(state, cid, previous)

      if Process.alive?(previous.pid),
        do: next,
        else: watch_player(next, Map.get(previous, :player), {:owner, cid, previous.identity})
    end
  end

  defp add_draining(state, cid, target) do
    existing = Map.get(state.draining, cid, [])

    if Enum.any?(existing, &(&1.identity == target.identity and &1.scene_ref == target.scene_ref)) do
      state
    else
      next = %{state | draining: Map.put(state.draining, cid, [target | existing])}
      watch_player(next, Map.get(target, :player), {:draining, cid, target.identity})
    end
  end

  defp remove_draining(state, cid, identity) do
    case Map.get(state.draining, cid) do
      nil ->
        state

      list ->
        kept = Enum.reject(list, &(&1.identity == identity))

        draining =
          if kept == [],
            do: Map.delete(state.draining, cid),
            else: Map.put(state.draining, cid, kept)

        %{state | draining: draining}
    end
  end

  defp clear_draining(state, _cid, []), do: state

  defp clear_draining(state, cid, evicted) do
    ids = MapSet.new(evicted, & &1.identity)

    case Map.get(state.draining, cid) do
      nil ->
        state

      list ->
        kept = Enum.reject(list, &MapSet.member?(ids, &1.identity))

        draining =
          if kept == [],
            do: Map.delete(state.draining, cid),
            else: Map.put(state.draining, cid, kept)

        %{state | draining: draining}
    end
  end

  defp watch_player(state, player_pid, tag) when is_pid(player_pid) do
    cond do
      node(player_pid) == node() and not Process.alive?(player_pid) ->
        case tag do
          {:owner, cid, _} -> delete_character(state, cid)
          {:draining, cid, identity} -> remove_draining(state, cid, identity)
        end

      Enum.any?(state.player_monitors, fn {_ref, existing} -> existing == tag end) ->
        state

      true ->
        mon = Process.monitor(player_pid)
        %{state | player_monitors: Map.put(state.player_monitors, mon, tag)}
    end
  end

  defp watch_player(state, _non_pid, _tag), do: state

  defp tag_active?(state, {:owner, cid, identity}),
    do: match?(%{identity: ^identity}, Map.get(state.characters, cid))

  defp tag_active?(state, {:draining, cid, identity}),
    do: state.draining |> Map.get(cid, []) |> Enum.any?(&(&1.identity == identity))

  defp maybe_drain_next(state, cid) do
    if Map.has_key?(state.active_claims, cid), do: state, else: drain_next_claim(state, cid)
  end

  defp drain_next_claim(state, cid) do
    case Map.get(state.claim_queues, cid) do
      nil ->
        state

      q ->
        case :queue.out(q) do
          {{:value, next_req}, rest} ->
            queues =
              if :queue.is_empty(rest),
                do: Map.delete(state.claim_queues, cid),
                else: Map.put(state.claim_queues, cid, rest)

            start_claim(%{state | claim_queues: queues}, cid, next_req)

          {:empty, _} ->
            %{state | claim_queues: Map.delete(state.claim_queues, cid)}
        end
    end
  end

  defp drop_queued_claim(queues, cid, req_ref) do
    case Map.get(queues, cid) do
      nil ->
        {false, queues}

      q ->
        list = :queue.to_list(q)
        kept = Enum.reject(list, &(&1.req_ref == req_ref))

        if length(kept) == length(list) do
          {false, queues}
        else
          next =
            if kept == [],
              do: Map.delete(queues, cid),
              else: Map.put(queues, cid, :queue.from_list(kept))

          {true, next}
        end
    end
  end

  defp has_live_queued?(queues, cid) do
    now = System.monotonic_time(:millisecond)

    case Map.get(queues, cid) do
      nil -> false
      q -> q |> :queue.to_list() |> Enum.any?(&(Process.alive?(&1.pid) and now < &1.deadline_ms))
    end
  end

  defp reply_if_live(claim, reply) do
    if not claim.cancelled and Process.alive?(claim.pid), do: GenServer.reply(claim.from, reply)
  end

  # ---- 持久化驱逐 RPC ----

  defp evict_all_durable([], _deadline_ms), do: :ok

  defp evict_all_durable([target | rest], deadline_ms) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :claim_expired}
    else
      case evict_one_durable(target, min(5_000, remaining)) do
        :ok -> evict_all_durable(rest, deadline_ms)
        {:error, {:eviction_failed, reason}} -> {:error, {:eviction_failed, target, reason}}
      end
    end
  end

  defp evict_one_durable(target, timeout_ms) do
    result =
      if target.scene == SceneServer.Movement.Scene do
        GenServer.call(target.scene_ref, {:leave, target.identity, 2}, max(timeout_ms, 1))
      else
        target.scene.leave(target.scene_ref, target.identity, 2)
      end

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        safe_leave_scene(target.scene_ref, target.identity, 2)
        {:error, {:eviction_failed, reason}}
    end
  catch
    :exit, {:noproc, _} ->
      :ok

    :exit, {:normal, _} ->
      :ok

    :exit, {{:nodedown, _}, _} = reason ->
      # 分区断链不代表远端 Player 已落盘退出，显式拒绝新入场防止脑裂覆盖身体。
      {:error, {:eviction_failed, reason}}

    :exit, reason ->
      safe_leave_scene(target.scene_ref, target.identity, 2)
      {:error, {:eviction_failed, reason}}
  end

  defp safe_leave_scene(scene_ref, identity, reason) do
    if is_pid(scene_ref) or is_tuple(scene_ref) or is_atom(scene_ref) do
      GenServer.cast(scene_ref, {:leave, identity, reason})
    end
  catch
    :exit, _ -> :ok
  end

  defp put_character(state, cid, owner) do
    if state.online_table != nil do
      :ets.insert(
        state.online_table,
        {cid,
         %{
           pid: owner.pid,
           identity: owner.identity,
           scene: owner.scene,
           kind: Map.get(owner, :character_kind, :player)
         }}
      )
    end

    %{state | characters: Map.put(state.characters, cid, owner)}
  end

  defp delete_character(state, cid) do
    if state.online_table != nil do
      :ets.delete(state.online_table, cid)
    end

    %{state | characters: Map.delete(state.characters, cid)}
  end
end
