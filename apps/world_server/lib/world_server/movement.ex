defmodule WorldServer.Movement do
  @moduledoc "Low-frequency routing to the explicitly deployed Scene and canonical World."

  @doc "Resolve one configured scene_id; no process discovery or local singleton inference."
  def route(scene_id) do
    case Map.fetch(Application.fetch_env!(:world_server, :movement_routes), scene_id) do
      {:ok, route} -> {:ok, route}
      :error -> {:error, :scene_unavailable}
    end
  end

  @doc """
  从已部署 Scene 的当前成员查询角色 owner；移交重叠时取新会话，不保存第二份角色路由表。
  路由已部署但 Scene 进程尚未启动（World 恢复先于 Scene）时该 Scene 没有 owner，投射物交付按目标不可用重试。
  """
  def character_owner(cid) do
    Application.fetch_env!(:world_server, :movement_routes)
    |> Enum.map(fn {_, route} -> scene_owner(route.scene_ref, cid) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(& &1.identity.session_epoch, fn -> nil end)
  end

  defp scene_owner(scene, cid) do
    SceneServer.Movement.Scene.character_owner(scene, cid)
  catch
    :exit, {:noproc, _} -> nil
  end

  @doc "显式连接两个相邻 Scene 的只读复制并同步多区权威域；已在运行的流送集群按调用进程串行化预校验全分区与发布，非法扩区零副作用拒绝。"
  def connect_neighbours(a_id, b_id, opts \\ []) when a_id != b_id do
    if Keyword.get(opts, :publish, true) do
      :global.trans(
        {{__MODULE__, :topology}, self()},
        fn -> do_connect_neighbours(a_id, b_id, true) end,
        [node()]
      )
    else
      do_connect_neighbours(a_id, b_id, false)
    end
  end

  defp do_connect_neighbours(a_id, b_id, publish?) do
    alias SceneServer.Movement.Scene

    with {:ok, a_route} <- route(a_id),
         {:ok, b_route} <- route(b_id),
         {:ok, a} <- safe_neighbour_endpoint(a_id, a_route.scene_ref),
         {:ok, b} <- safe_neighbour_endpoint(b_id, b_route.scene_ref) do
      streaming? = Map.get(a, :streaming_radius, 0) > 0

      if a.scene_id == a_id and b.scene_id == b_id and
           a.scene_epoch == a_route.scene_epoch and b.scene_epoch == b_route.scene_epoch and
           a.content_version == b.content_version and a.profile == b.profile and
           streaming? == Map.get(b, :streaming_radius, 0) > 0 do
        a_had_b? = b_id in Map.get(a, :neighbours, [])
        b_had_a? = a_id in Map.get(b, :neighbours, [])

        with {:ok, cluster_published?, staged_snapshot} <-
               prevalidate_live_link(a_id, a, b_id, b, streaming?, publish?),
             :ok <-
               wire_bidirectional_link(a_id, a_route, a, a_had_b?, b_id, b_route, b, b_had_a?) do
          # 若预校验已冻结单代完整流送快照，则直接按同一代次同步邻区权威并发布全分区路由表；
          # 同步或发布任一环失败时回滚本次新增连边并恢复旧拓扑路由，绝不留下新旧割裂状态。
          result =
            if staged_snapshot != nil do
              with :ok <- sync_staged_neighbours(staged_snapshot, [a_id, b_id]),
                   :ok <- publish_validated_snapshot(staged_snapshot) do
                :ok
              end
            else
              with :ok <- sync_unstaged_neighbours([a_id, b_id]) do
                if publish? do
                  case publish_transfer_targets_locked(
                         Application.get_env(:world_server, :movement_routes, %{})
                       ) do
                    :ok -> :ok
                    {:error, reason} -> if cluster_published?, do: {:error, reason}, else: :ok
                  end
                else
                  :ok
                end
              end
            end

          case result do
            :ok ->
              :ok

            {:error, _reason} = error ->
              rollback_failed_link(a_id, a_route, a_had_b?, b_id, b_route, b_had_a?)
              error
          end
        end
      else
        {:error, :incompatible_neighbours}
      end
    end
  end

  defp wire_bidirectional_link(a_id, a_route, a, a_had_b?, b_id, b_route, b, b_had_a?) do
    alias SceneServer.Movement.Scene

    case safe_connect_neighbour(a_id, a_route.scene_ref, b.pid, b.origin_us - a.origin_us, b) do
      :ok ->
        case safe_connect_neighbour(b_id, b_route.scene_ref, a.pid, a.origin_us - b.origin_us, a) do
          :ok ->
            :ok

          {:error, _reason} = error ->
            if not a_had_b?, do: safe_disconnect_neighbour(a_route.scene_ref, b_id)
            if not b_had_a?, do: Scene.disconnect_neighbour_async(b_route.scene_ref, a_id)
            error
        end

      {:error, _reason} = error ->
        # 仅当本次连边是全新边时才在超时后异步回滚；重试既有邻边超时绝不抹掉原有连边。
        if not a_had_b?, do: Scene.disconnect_neighbour_async(a_route.scene_ref, b_id)
        error
    end
  end

  defp rollback_failed_link(a_id, a_route, a_had_b?, b_id, b_route, b_had_a?) do
    if not a_had_b?, do: safe_disconnect_neighbour(a_route.scene_ref, b_id)
    if not b_had_a?, do: safe_disconnect_neighbour(b_route.scene_ref, a_id)

    if not a_had_b? or not b_had_a? do
      _ = sync_unstaged_neighbours([a_id, b_id])
    end

    :ok
  end

  defp safe_disconnect_neighbour(scene_ref, peer_scene_id) do
    SceneServer.Movement.Scene.disconnect_neighbour(scene_ref, peer_scene_id)
  catch
    :exit, _ ->
      SceneServer.Movement.Scene.disconnect_neighbour_async(scene_ref, peer_scene_id)
      :ok
  end

  defp safe_connect_neighbour(id, scene_ref, peer_pid, offset, endpoint) do
    SceneServer.Movement.Scene.connect_neighbour(scene_ref, peer_pid, offset, endpoint)
  catch
    :exit, reason -> {:error, {:scene_not_ready, id, reason}}
  end

  defp safe_sync_neighbour_authority(peer_id, scene_ref, id, authority, version) do
    :ok = SceneServer.Movement.Scene.sync_neighbour_authority(scene_ref, id, authority, version)
  catch
    :exit, reason -> {:error, {:sync_failed, peer_id, reason}}
  end

  defp sync_unstaged_neighbours(changed_ids) do
    sync_pairs =
      for id <- changed_ids,
          {:ok, r} <- [route(id)],
          {:ok, ep} <- [safe_neighbour_endpoint(id, r.scene_ref)],
          peer_id <- Map.get(ep, :neighbours, []),
          {:ok, peer_route} <- [route(peer_id)] do
        {peer_id, peer_route.scene_ref, id, ep.authority, Map.get(ep, :authority_version, 0)}
      end

    Enum.reduce_while(sync_pairs, :ok, fn {peer_id, ref, id, auth, ver}, :ok ->
      case safe_sync_neighbour_authority(peer_id, ref, id, auth, ver) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp sync_staged_neighbours(staged_snapshot, changed_ids) do
    by_id = Map.new(staged_snapshot, fn {id, r, ep} -> {id, {r, ep}} end)

    sync_pairs =
      for id <- changed_ids,
          {_r, ep} <- [Map.get(by_id, id)],
          peer_id <- Map.get(ep, :neighbours, []),
          {peer_route, _peer_ep} <- [Map.get(by_id, peer_id)] do
        {peer_id, peer_route.scene_ref, id, ep.authority, Map.get(ep, :authority_version, 0)}
      end

    Enum.reduce_while(sync_pairs, :ok, fn {peer_id, ref, id, auth, ver}, :ok ->
      case safe_sync_neighbour_authority(peer_id, ref, id, auth, ver) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp prevalidate_live_link(_a_id, _a, _b_id, _b, false, _publish?), do: {:ok, false, nil}
  defp prevalidate_live_link(_a_id, _a, _b_id, _b, _streaming?, false), do: {:ok, false, nil}

  defp prevalidate_live_link(a_id, a, b_id, b, true, true) do
    alias SceneServer.Movement.Authority

    routes = Application.get_env(:world_server, :movement_routes, %{})

    with {:ok, streaming_with_routes} <- fetch_streaming_endpoints(routes) do
      cluster_published? =
        Enum.any?(streaming_with_routes, fn {_id, _r, ep} ->
          Map.get(ep, :transfer_targets_published, false)
        end)

      if cluster_published? do
        staged_with_routes =
          Enum.map(streaming_with_routes, fn
            {^a_id, r, ep} ->
              {boxes, auth} =
                Authority.with_neighbour(
                  ep.base_travel,
                  Map.get(ep, :neighbour_boxes, %{}),
                  b_id,
                  b.base_travel
                )

              {a_id, r,
               %{
                 ep
                 | authority: auth,
                   neighbour_boxes: boxes,
                   authority_version: Map.get(ep, :authority_version, 0) + 1,
                   neighbours: Enum.uniq([b_id | Map.get(ep, :neighbours, [])])
               }}

            {^b_id, r, ep} ->
              {boxes, auth} =
                Authority.with_neighbour(
                  ep.base_travel,
                  Map.get(ep, :neighbour_boxes, %{}),
                  a_id,
                  a.base_travel
                )

              {b_id, r,
               %{
                 ep
                 | authority: auth,
                   neighbour_boxes: boxes,
                   authority_version: Map.get(ep, :authority_version, 0) + 1,
                   neighbours: Enum.uniq([a_id | Map.get(ep, :neighbours, [])])
               }}

            other ->
              other
          end)

        staged = for {id, _r, ep} <- staged_with_routes, do: {id, ep}

        case normalize_partition_result(WorldServer.Topology.validate_streaming_partition(staged)) do
          :ok -> {:ok, true, staged_with_routes}
          {:error, _reason} = error -> error
        end
      else
        {:ok, false, nil}
      end
    end
  end

  def prepare_transfer(old, next, cut, gate) do
    alias SceneServer.Movement.Scene

    with {:ok, a} <- route(old.scene_id),
         {:ok, b} <- route(next.scene_id),
         {:ok, ae} <- Scene.neighbour_endpoint(a.scene_ref),
         {:ok, be} <- Scene.neighbour_endpoint(b.scene_ref) do
      # 流送碰撞模式（cut.stream != nil）下各 Scene 的驻留 l0 盒可独立配置，不再强制两区共享同一块大 l0 盒。
      if a.world_ref == b.world_ref and ae.origin_us == be.origin_us and
           (cut.stream != nil or ae.l0 == be.l0) and ae.profile == be.profile and
           ae.content_version == be.content_version and
           cut.identity == old and next.session_epoch > old.session_epoch do
        Scene.prepare_transfer(b.scene_ref, next, cut, gate)
      else
        {:error, :incompatible_transfer}
      end
    end
  end

  @doc """
  按当前已注册路由表复用 `WorldServer.Topology.validate_streaming_partition/1` 完整校验全部流送 Scene
  （两两互斥、完整覆盖 ℝ³ 无空洞、相接邻区均双向连邻），通过后携各区 `authority_version` 向量版本发布完整跨区移交路由表。
  若分区无效或因并发撕裂读产生重叠/空洞，显式返回 `{:error, reason}` 且不覆盖现有路由表。
  """
  def publish_transfer_targets(
        routes \\ Application.get_env(:world_server, :movement_routes, %{})
      ) do
    :global.trans(
      {{__MODULE__, :topology}, self()},
      fn -> publish_transfer_targets_locked(routes) end,
      [node()]
    )
  end

  defp publish_transfer_targets_locked(routes) do
    with {:ok, streaming} <- fetch_streaming_endpoints(routes),
         endpoints = for({id, _r, ep} <- streaming, do: {id, ep}),
         :ok <-
           normalize_partition_result(
             WorldServer.Topology.validate_streaming_partition(endpoints)
           ) do
      publish_validated_snapshot(streaming)
    end
  end

  defp publish_validated_snapshot(streaming) do
    alias SceneServer.Movement.Scene
    require Logger

    # 使用节点内严格单调递增的发布代数（publish_gen），而非按 scene_id 键集合单调扩张的版本表：
    # 无论拓扑扩容、缩容还是部分发布失败后回滚到旧快照，接收方都能明确接受更高代数的权威路由表。
    publish_gen = System.unique_integer([:monotonic, :positive])

    failures =
      Enum.reduce(streaming, [], fn {scene_id, r, _ep}, fail_acc ->
        targets =
          for {other_id, _or, other_ep} <- streaming,
              other_id != scene_id,
              do: %{scene_id: other_id, authority: other_ep.authority}

        try do
          :ok = Scene.set_transfer_targets(r.scene_ref, targets, publish_gen)
          fail_acc
        catch
          :exit, reason -> [{scene_id, reason} | fail_acc]
        end
      end)

    case failures do
      [] ->
        :ok

      [{scene_id, reason} | _] ->
        # 即使某个 Scene 本次同步调用超时（请求仍在邮箱中排队，随后仍会执行 publish_gen），
        # 也必须对全体 streaming Scene 以严格更高的 rollback_gen 恢复其发布前已确认的 transfer_targets；
        # 若同步恢复超时，紧随同发送者 FIFO 通道补发异步 cast，保证旧的 publish_gen 落地后立即被 rollback_gen 覆盖。
        rollback_gen = System.unique_integer([:monotonic, :positive])

        for {target_id, target_route, target_ep} <- streaming do
          prev_targets = Map.get(target_ep, :transfer_targets, [])

          try do
            :ok = Scene.set_transfer_targets(target_route.scene_ref, prev_targets, rollback_gen)
          catch
            :exit, rollback_reason ->
              GenServer.cast(
                target_route.scene_ref,
                {:set_transfer_targets, prev_targets, rollback_gen}
              )

              Logger.warning(
                "movement_topology_rollback_publish_async scene_id=#{target_id} " <>
                  "rollback_gen=#{rollback_gen} reason=#{inspect(rollback_reason)}"
              )
          end
        end

        {:error, {:scene_not_ready, scene_id, reason}}
    end
  end

  defp safe_neighbour_endpoint(id, scene_ref) do
    case SceneServer.Movement.Scene.neighbour_endpoint(scene_ref) do
      {:ok, ep} -> {:ok, ep}
      {:error, reason} -> {:error, {:scene_not_ready, id, reason}}
    end
  catch
    :exit, reason -> {:error, {:scene_not_ready, id, reason}}
  end

  defp fetch_streaming_endpoints(routes) do
    routes
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {id, r}, {:ok, acc} ->
      case safe_neighbour_endpoint(id, r.scene_ref) do
        {:ok, ep} ->
          if Map.get(ep, :streaming_radius, 0) > 0 do
            {:cont, {:ok, [{id, r, ep} | acc]}}
          else
            {:cont, {:ok, acc}}
          end

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp normalize_partition_result(:ok), do: :ok

  defp normalize_partition_result({:error, {:overlapping_authorities, _, _, _, _}}),
    do: {:error, :overlapping_authorities}

  defp normalize_partition_result({:error, {:overlapping_at_point, _, _}}),
    do: {:error, :overlapping_authorities}

  defp normalize_partition_result({:error, {:uncovered_hole, _}}), do: {:error, :uncovered_hole}

  defp normalize_partition_result({:error, {:missing_touching_neighbours, _, _}}),
    do: {:error, :missing_touching_neighbours}

  def commit_transfer(old, next) do
    alias SceneServer.Movement.Scene

    with {:ok, a} <- route(old.scene_id),
         {:ok, b} <- route(next.scene_id) do
      case detach_transfer_safe(a.scene_ref, old, next) do
        {:ok, observer} ->
          try do
            case Scene.activate_transfer(b.scene_ref, next, observer) do
              :ok ->
                # 直连邻区成功激活后，由目标区冲刷出的首帧 :neighbour_frame 自然退休源桥（保证观察者零闪烁）；
                # 非邻区在 handoff 时已不建桥，绝不在此处提前摘桥引发单帧消失/重现。
                :ok

              other ->
                safe_retire_bridge(a.scene_ref, next)
                other
            end
          catch
            :exit, reason ->
              safe_retire_bridge(a.scene_ref, next)
              safe_cancel_target(b.scene_ref, next)
              {:error, {:activate_failed, reason}}

            kind, reason ->
              safe_retire_bridge(a.scene_ref, next)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        {:error, {:detach_failed, _reason}} = error ->
          # 利用同发送者到 a 的 FIFO 序投递异步退桥：即使超时的 detach_transfer 随后在源区迟到执行并建桥，
          # 紧随其后的退桥指令仍会立刻拆桥并通知全部邻区，同时有序取消目标区预备成员，且绝不击穿 WorldServer.Session。
          Scene.retire_transfer_bridge_async(a.scene_ref, next)
          safe_cancel_target(b.scene_ref, next)
          error

        other ->
          other
      end
    end
  end

  defp detach_transfer_safe(scene_ref, old, next) do
    SceneServer.Movement.Scene.detach_transfer(scene_ref, old, next)
  catch
    :exit, reason -> {:error, {:detach_failed, reason}}
  end

  defp safe_retire_bridge(scene_ref, fresh) do
    SceneServer.Movement.Scene.retire_transfer_bridge(scene_ref, fresh)
  catch
    :exit, _ ->
      SceneServer.Movement.Scene.retire_transfer_bridge_async(scene_ref, fresh)
      :ok
  end

  defp safe_cancel_target(scene_ref, fresh) do
    GenServer.cast(scene_ref, {:leave, fresh, 5})
  catch
    :exit, _ -> :ok
  end
end
