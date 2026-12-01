defmodule WorldServer.Movement.Projectile do
  @moduledoc """
  全局系统功能：投射物查询/身体交付的组合边界，经显式 Scene 路由访问当前 Player；不持有结构或身体真值。

  设计 §12.1 的两个 Harm 判定点：World 异步采样任务调 `poll/2`（本模块按 `Harm.permitted?/3` 只取施法者可伤的人物），
  Player 接纳交付时 `receive_effect` 再复核一次；不另设第三处。
  """
  alias MmoContracts.Harm
  alias SceneServer.Movement.{Player, Scene, ToolHit}
  alias VoxelRegion.Magic.Semblance

  @doc """
  在 World 异步工作中逐个处理飞行体：冻结交付 → `{:delivered, deliver/1 的结果}`；飞行体 → 采当前人物，
  `{:sample, 墙钟时长, 施法者（位置取当前）, {弦段内比例, 命中人物上下文} | nil, 采样时刻}`。返回 `[{id, 发出时的 age_s, 结果}]`。
  位置只归属这一实际采样时刻（World 的服务器时间线时钟）。
  """
  def poll(shots, clock) do
    Enum.map(shots, fn {id, s} ->
      result =
        case s do
          %{impact_delivery: hit} -> {:delivered, deliver(hit)}
          _ -> sample(s, clock)
        end

      {id, s.age_s, result}
    end)
  end

  defp contexts(scene_id) do
    with {:ok, route} <- WorldServer.Movement.route(scene_id),
         {:ok, players} <- Scene.tool_candidates(route.scene_ref) do
      for player <- players, {:ok, context} <- [Player.hit_context(player)], do: context
    else
      {:error, _} -> []
    end
  end

  # 飞行体是 World 的结构形状（魔法 v2 切片 5，`VoxelRegion.World.Projectiles`）：施法者身份、弹道（origin、velocity、
  # massless）、t0、已推进时长与扫掠半径。没有寿命上限：飞行的终止（接触、衰竭、离开可读范围）都由 World 判定，
  # 这里只把墙钟时长推进到当前采样时刻。
  defp sample(s, clock) do
    source = s.projectile_source
    targets = contexts(source.identity.scene_id)
    now = MmoContracts.ServerTime.server_us(clock)
    age = max(s.age_s, (now - s.t0_us) / 1.0e6)

    actor =
      Enum.find(
        targets,
        &(&1.id == source.cid and &1.identity == source.identity and
            &1.life_generation == source.life_generation and &1.status != :dead)
      )

    hits =
      if actor do
        for {t0, t1, a, b} <- Semblance.flight_segments(s, age),
            target <- targets,
            target.id != source.cid,
            target.status != :dead,
            Harm.permitted?(target.scope, actor.position, target.position),
            {:ok, t} <- [ToolHit.sweep(a, b, s.radius_m, target.position, target.profile)],
            do: {(t0 + (t1 - t0) * t - s.age_s) / (age - s.age_s), target}
      else
        []
      end

    hit = Enum.min_by(hits, fn {t, target} -> {t, target.id} end, fn -> nil end)
    actor = if actor, do: Map.put(source, :position, actor.position), else: source
    {:sample, age, actor, hit, now}
  end

  @doc "动量切片 3（E3）：异步收集全集群当前存活角色的实时上下文（位置、速度、质量、胶囊），供 World 裁决爆发冲击波。"
  def burst_candidates do
    routes = Application.get_env(:world_server, :movement_routes, %{})

    for {_scene_id, route} <- Enum.sort(routes),
        {:ok, players} <- [Scene.burst_candidates(route.scene_ref)],
        player <- players,
        {:ok, context} <- [Player.hit_context(player)],
        context.status != :dead do
      context
    end
  end

  @doc "持久目标只按原角色重新找当前 owner；Player 复核会话/生命，已经接纳的重投返回原收据。"
  def deliver(hit) do
    case WorldServer.Movement.character_owner(hit.target.id) do
      nil ->
        {:retry, :target_unavailable}

      target ->
        case Player.receive_effect(target.player, hit) do
          {:error, :invalid_state} -> {:retry, :target_unavailable}
          result -> result
        end
    end
  end

  @doc "最终 World 事务之后向双方当前匹配生命/会话发送相同收据。"
  def notify(hit, seq) do
    for {id, identity, life} <- [
          {hit.actor.cid, hit.actor.identity, hit.actor.life_generation},
          {hit.target.id, hit.target.identity, hit.target.life_generation}
        ] do
      with {:ok, route} <- WorldServer.Movement.route(identity.scene_id) do
        send(route.scene_ref, {:projectile_receipt, id, identity, life, hit, seq})
      end
    end

    :ok
  end
end
