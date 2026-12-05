defmodule SceneServer.Movement.CollisionUpdates do
  @moduledoc "World 的唯一 FIFO：自然事务一次安装，marker 截断本 tick 的前缀。"
  alias MmoContracts.Voxel.{CanonicalDelta, CanonicalSnapshot, SolidCollider, SolidOp}

  defstruct [
    :world,
    :native,
    :baseline_world,
    :baseline_transaction_seq,
    baseline_solids: %{},
    seed_chunks: nil,
    artifacts: %{},
    solid_artifacts: %{},
    revisions: [],
    queue: :queue.new(),
    revision: 0,
    transaction_seq: 0,
    build_us: 0,
    queue_wait_us: 0
  ]

  @doc "Scene 发布只读派生 world；覆盖 artifact 只引用收到的不可变 chunk 与静止结构碰撞体。"
  def new(native), do: %__MODULE__{native: native, world: native.new_world()}

  @doc "当前已安装碰撞版本对应的静止结构碰撞体表（%{{seq, n} => %SolidCollider{}}）。"
  def solids(updates), do: Map.get(updates.solid_artifacts, updates.revision, %{})

  @doc "仅在无角色的首次快照安装完整世界。"
  def initialize(updates, %CanonicalSnapshot{} = snapshot) do
    solids = Map.get(snapshot, :solids, [])

    {us, world} =
      :timer.tc(fn ->
        apply_native(updates.native, updates.world, snapshot.chunks, solids)
      end)

    solids_map = solids_map(solids)

    %{
      updates
      | world: world,
        revision: 1,
        transaction_seq: snapshot.transaction_seq,
        build_us: us,
        baseline_world: world,
        baseline_transaction_seq: snapshot.transaction_seq,
        baseline_solids: solids_map,
        revisions: [{0, 1, world}],
        artifacts: %{1 => %{}},
        solid_artifacts: %{1 => solids_map}
    }
  end

  @doc "流送 Scene 引导时保留与 world 同步的初始 chunk 索引，供新玩家接入与跨区移交增量复用 SharedShape/BVH。"
  def initialize_stream_seed(updates, %CanonicalSnapshot{} = snapshot) do
    updates = initialize(updates, snapshot)
    %{updates | seed_chunks: Map.new(snapshot.chunks, &{&1.coord, &1})}
  end

  @doc "流送使用完整驻留 artifact 作为版本；退休后不会保留已离开的窗口。若 Scene 提供了 seed_chunks，则增量复用未变化边界 chunk。"
  def initialize_stream(updates, %CanonicalSnapshot{} = snapshot) do
    new_chunks = Map.new(snapshot.chunks, &{&1.coord, &1})
    new_solids = solids_map(Map.get(snapshot, :solids, []))

    {us, world} =
      if updates.seed_chunks != nil do
        apply_window_diff(
          updates.native,
          updates.world,
          updates.seed_chunks,
          solids(updates),
          new_chunks,
          new_solids
        )
      else
        :timer.tc(fn ->
          apply_native(
            updates.native,
            updates.native.new_world(),
            snapshot.chunks,
            Map.get(snapshot, :solids, [])
          )
        end)
      end

    %{
      updates
      | world: world,
        revision: 1,
        transaction_seq: snapshot.transaction_seq,
        build_us: us,
        baseline_world: nil,
        baseline_transaction_seq: nil,
        baseline_solids: %{},
        seed_chunks: nil,
        revisions: [{0, 1, world}],
        artifacts: %{1 => new_chunks},
        solid_artifacts: %{1 => new_solids}
    }
  end

  @doc "在 FIFO 快照切点替换完整占用与静止结构碰撞体，旧版本保留到历史锚点退休；未变化的 chunk 与静止结构增量复用原 SharedShape 与 BVH。"
  def replace_window(updates, snapshot, tick) do
    true = snapshot.transaction_seq == updates.transaction_seq
    new_chunks = Map.new(snapshot.chunks, &{&1.coord, &1})
    old_chunks = Map.get(updates.artifacts, updates.revision, %{})
    new_solids = solids_map(Map.get(snapshot, :solids, []))
    old_solids = Map.get(updates.solid_artifacts, updates.revision, %{})

    {us, world} =
      apply_window_diff(
        updates.native,
        updates.world,
        old_chunks,
        old_solids,
        new_chunks,
        new_solids
      )

    revision = updates.revision + 1

    %{
      updates
      | world: world,
        revision: revision,
        build_us: updates.build_us + us,
        revisions: [{tick, revision, world} | updates.revisions],
        artifacts: Map.put(updates.artifacts, revision, new_chunks),
        solid_artifacts: Map.put(updates.solid_artifacts, revision, new_solids)
    }
  end

  defp apply_window_diff(native, prev_world, prev_chunks, prev_solids, next_chunks, next_solids) do
    chunk_ops = window_diff_operations(prev_chunks, next_chunks)
    solid_ops = diff_solids(prev_solids, next_solids)

    cond do
      chunk_ops == [] and solid_ops == [] ->
        {0, prev_world}

      solid_ops == [] ->
        :timer.tc(fn -> native.set_chunks(prev_world, chunk_ops) end)

      true ->
        :timer.tc(fn ->
          native.apply_updates(prev_world, chunk_ops, solid_operations(solid_ops))
        end)
    end
  end

  # 相邻换窗通常有 18/27 个 tile（1,152 个 chunk）完全不变：只对退场 chunk 发 remove、只对新增或内容变化的 chunk 发 set，
  # 并按坐标严格升序排列以满足原生 NIF 契约。
  defp window_diff_operations(old_chunks, new_chunks) do
    removes =
      for {coord, _} <- old_chunks,
          not Map.has_key?(new_chunks, coord),
          do: {:remove, coord}

    sets =
      for {coord, chunk} <- new_chunks,
          Map.get(old_chunks, coord) != chunk,
          do: {:set, chunk.coord, chunk.n, chunk.scale_m, chunk.origin_m, chunk.cells}

    Enum.sort_by(removes ++ sets, &elem(&1, 1))
  end

  @doc "跨区导出仍需回放的窗口占用、静止结构碰撞体和尚未消费的 canonical 队列。"
  def export_stream_checkpoint(updates, tick) do
    revisions =
      retained_revisions(updates.revisions, tick)
      |> Enum.map(fn {t, r, _} -> {t, r, Map.fetch!(updates.artifacts, r)} end)

    revision_ids = Enum.map(revisions, &elem(&1, 1))

    %{
      transaction_seq: updates.transaction_seq,
      revision: updates.revision,
      revisions: revisions,
      solid_artifacts: Map.take(updates.solid_artifacts, revision_ids),
      queue: updates.queue
    }
  end

  @doc "从交接的权威占用与静止结构碰撞体增量重建历史碰撞：优先复用目标 Scene 已建边界 seed，多版本之间仅应用增量差。"
  def import_stream_checkpoint(updates, checkpoint) do
    solid_arts = Map.get(checkpoint, :solid_artifacts, %{})

    {seed_world, seed_chunks, seed_solids} =
      if updates.seed_chunks != nil do
        {updates.world, updates.seed_chunks, solids(updates)}
      else
        {updates.native.new_world(), %{}, %{}}
      end

    {revisions, total_us, _, _, _} =
      checkpoint.revisions
      |> Enum.reverse()
      |> Enum.reduce({[], 0, seed_world, seed_chunks, seed_solids}, fn {tick, revision, chunks},
                                                                       {acc, us_acc, prev_world,
                                                                        prev_chunks, prev_solids} ->
        next_solids = Map.get(solid_arts, revision, %{})

        {us, world} =
          apply_window_diff(
            updates.native,
            prev_world,
            prev_chunks,
            prev_solids,
            chunks,
            next_solids
          )

        {[{tick, revision, world} | acc], us_acc + us, world, chunks, next_solids}
      end)

    %{
      updates
      | baseline_world: nil,
        baseline_transaction_seq: nil,
        baseline_solids: %{},
        seed_chunks: nil,
        world: elem(hd(revisions), 2),
        revisions: revisions,
        artifacts: Map.new(checkpoint.revisions, fn {_, r, chunks} -> {r, chunks} end),
        solid_artifacts:
          Map.new(checkpoint.revisions, fn {_, r, _} -> {r, Map.get(solid_arts, r, %{})} end),
        transaction_seq: checkpoint.transaction_seq,
        revision: checkpoint.revision,
        build_us: updates.build_us + total_us,
        queue: checkpoint.queue
    }
  end

  @doc "以 World 的消息顺序接纳 immutable delta/marker。"
  def enqueue(updates, item, now), do: %{updates | queue: :queue.in({item, now}, updates.queue)}

  @doc "每步至多安装一个非空事务；空事务可跟随，marker 后留到下步。"
  def consume(updates, now), do: consume(updates, now, false, [])

  @doc "提交本世界 tick 的派生碰撞版本；不可变 binary 与旧版本共享。"
  def record_tick(updates, tick, events) do
    Enum.reduce(events, updates, fn
      {:delta, %{chunks: chunks} = delta, revision, _}, u ->
        solid_ops = Map.get(delta, :solid_ops, [])

        if chunks != [] or solid_ops != [] do
          u = u |> record_artifact(revision, chunks) |> record_solid_artifact(revision, solid_ops)

          seed_chunks =
            if u.seed_chunks != nil and chunks != [] do
              Enum.reduce(chunks, u.seed_chunks, fn chunk, acc ->
                Map.put(acc, chunk.coord, chunk)
              end)
            else
              u.seed_chunks
            end

          %{u | revisions: [{tick, revision, u.world} | u.revisions], seed_chunks: seed_chunks}
        else
          u
        end

      _, u ->
        u
    end)
  end

  @doc "接收 Scene 同源发布的版本与 artifact；共享 Native 句柄，不重复构建。只用于已由 anchor 装好的 Scene 派生碰撞。"
  def ingest_publication(updates, _tick, seq, revision, versions, events) do
    updates =
      Enum.reduce(events, updates, fn
        {_, _, r, chunks, delta}, u ->
          solid_ops = if is_map(delta), do: Map.get(delta, :solid_ops, []), else: []

          if chunks != [] or solid_ops != [] do
            u |> record_artifact(r, chunks) |> record_solid_artifact(r, solid_ops)
          else
            u
          end

        _, u ->
          u
      end)

    world =
      case versions do
        [] -> updates.world
        [{_, _, world} | _] -> world
      end

    %{
      updates
      | world: world,
        transaction_seq: seq,
        revision: revision,
        revisions: versions ++ updates.revisions
    }
  end

  @doc "导出切点锚点及其后已发布历史；仅含 BEAM 数据，不携带 Native 或完整 L0。"
  def export_checkpoint(updates, cut_tick) do
    revisions =
      retained_revisions(updates.revisions, cut_tick)
      |> Enum.map(fn {tick, revision, _} ->
        {tick, revision, Map.fetch!(updates.artifacts, revision)}
      end)

    revision_ids = Enum.map(revisions, &elem(&1, 1))

    %{
      baseline_transaction_seq: updates.baseline_transaction_seq,
      transaction_seq: updates.transaction_seq,
      revision: updates.revision,
      revisions: revisions,
      solid_artifacts: Map.take(updates.solid_artifacts, revision_ids)
    }
  end

  @doc "从共同初始基线恢复源历史；目标当前进度不改变源已发布的 tick/N/R。"
  def import_checkpoint(updates, %{baseline_transaction_seq: baseline} = checkpoint)
      when baseline == updates.baseline_transaction_seq do
    solid_arts = Map.get(checkpoint, :solid_artifacts, %{})

    {us, {revisions, _, _, _}} =
      :timer.tc(fn ->
        checkpoint.revisions
        |> Enum.reverse()
        |> Enum.reduce(
          {[], updates.baseline_world, %{}, updates.baseline_solids},
          fn {tick, revision, overrides},
             {revisions, previous_world, previous_overrides, previous_solids} ->
            chunks =
              overrides
              |> Enum.reject(fn {coord, chunk} -> Map.get(previous_overrides, coord) == chunk end)
              |> Enum.sort_by(&elem(&1, 0))
              |> Enum.map(&elem(&1, 1))

            next_solids = Map.get(solid_arts, revision, previous_solids)
            solid_ops = diff_solids(previous_solids, next_solids)

            world =
              if chunks == [] and solid_ops == [],
                do: previous_world,
                else: apply_native(updates.native, previous_world, chunks, solid_ops)

            {[{tick, revision, world} | revisions], world, overrides, next_solids}
          end
        )
      end)

    artifacts =
      Map.new(checkpoint.revisions, fn {_, revision, overrides} -> {revision, overrides} end)

    solid_artifacts =
      Map.new(checkpoint.revisions, fn {_, revision, _} ->
        {revision, Map.get(solid_arts, revision, updates.baseline_solids)}
      end)

    {:ok,
     %{
       updates
       | world: elem(hd(revisions), 2),
         revisions: revisions,
         artifacts: artifacts,
         solid_artifacts: solid_artifacts,
         transaction_seq: checkpoint.transaction_seq,
         revision: checkpoint.revision,
         queue: :queue.new(),
         build_us: updates.build_us + us,
         queue_wait_us: 0
     }}
  end

  def import_checkpoint(_updates, _checkpoint), do: {:error, :incompatible_collision_baseline}

  @doc "按角色模拟 tick 选择精确的历史碰撞，不回滚 canonical 世界。"
  def at_tick(updates, tick) do
    {_, revision, world} = Enum.find(updates.revisions, fn {t, _, _} -> t <= tick end)
    {world, revision}
  end

  @doc "所有角色已执行的最早模拟 tick 之前只保留一份锚点版本。"
  def retire_before(updates, tick) do
    revisions = retained_revisions(updates.revisions, tick)
    keep = Enum.map(revisions, &elem(&1, 1))
    artifacts = Map.take(updates.artifacts, keep)
    solid_artifacts = Map.take(updates.solid_artifacts, keep)
    %{updates | revisions: revisions, artifacts: artifacts, solid_artifacts: solid_artifacts}
  end

  defp retained_revisions(revisions, tick) do
    {newer, older} = Enum.split_while(revisions, fn {t, _, _} -> t > tick end)
    newer ++ Enum.take(older, 1)
  end

  defp record_artifact(updates, revision, chunks) do
    overrides =
      Enum.reduce(chunks, Map.fetch!(updates.artifacts, revision - 1), fn chunk, acc ->
        Map.put(acc, chunk.coord, chunk)
      end)

    %{updates | artifacts: Map.put(updates.artifacts, revision, overrides)}
  end

  defp record_solid_artifact(updates, revision, solid_ops) do
    prev = Map.get(updates.solid_artifacts, revision - 1, %{})
    next = apply_solid_ops(prev, solid_ops)
    %{updates | solid_artifacts: Map.put(updates.solid_artifacts, revision, next)}
  end

  defp consume(updates, now, changed, events) do
    case :queue.peek(updates.queue) do
      :empty ->
        {updates, Enum.reverse(events)}

      {:value, {{:marker, ref, snapshot}, _}} ->
        {{:value, _}, queue} = :queue.out(updates.queue)
        {%{updates | queue: queue}, Enum.reverse([{:marker, ref, snapshot} | events])}

      {:value, {%CanonicalDelta{chunks: chunks, solid_ops: solid_ops}, _}}
      when changed and (chunks != [] or solid_ops != []) ->
        {updates, Enum.reverse(events)}

      {:value, {%CanonicalDelta{} = delta, received}} ->
        {{:value, _}, queue} = :queue.out(updates.queue)
        true = delta.transaction_seq == updates.transaction_seq + 1
        solid_ops = Map.get(delta, :solid_ops, [])
        has_collision = delta.chunks != [] or solid_ops != []

        {us, revision, world} =
          if not has_collision do
            {0, updates.revision, updates.world}
          else
            {us, world} =
              :timer.tc(fn ->
                apply_native(updates.native, updates.world, delta.chunks, solid_ops)
              end)

            {us, updates.revision + 1, world}
          end

        updates = %{
          updates
          | world: world,
            queue: queue,
            revision: revision,
            transaction_seq: delta.transaction_seq,
            build_us: updates.build_us + us,
            queue_wait_us: max(updates.queue_wait_us, now - received)
        }

        consume(updates, now, changed or has_collision, [
          {:delta, delta, revision, us} | events
        ])
    end
  end

  # 无静止结构变更时走原有 set_chunks 入口，兼容仅代理 set_chunks 的测试观测探针。
  defp apply_native(native, world, chunks, []),
    do: native.set_chunks(world, operations(chunks))

  defp apply_native(native, world, chunks, solid_ops),
    do: native.apply_updates(world, operations(chunks), solid_operations(solid_ops))

  defp solids_map(solids),
    do: Map.new(solids, fn %SolidCollider{seq: seq, n: n} = s -> {{seq, n}, s} end)

  defp apply_solid_ops(solids, ops) do
    Enum.reduce(ops, solids, fn
      %SolidOp{op: :remove, seq: seq, n: n}, acc ->
        Map.delete(acc, {seq, n})

      %SolidOp{op: :set} = op, acc ->
        Map.put(acc, {op.seq, op.n}, %SolidCollider{
          seq: op.seq,
          n: op.n,
          center_m: op.center_m,
          half_m: op.half_m,
          motion_kind: op.motion_kind,
          vel_mps: op.vel_mps,
          arm_m: op.arm_m,
          axis: op.axis,
          angle0_rad: op.angle0_rad,
          omega_rad_s: op.omega_rad_s,
          t0_us: op.t0_us,
          t1_us: op.t1_us
        })
    end)
  end

  defp diff_solids(prev, curr) when prev == curr, do: []

  defp diff_solids(prev, curr) do
    keys = (Map.keys(prev) ++ Map.keys(curr)) |> Enum.uniq() |> Enum.sort()

    Enum.flat_map(keys, fn {seq, n} = key ->
      case {Map.get(prev, key), Map.get(curr, key)} do
        {same, same} ->
          []

        {_, %SolidCollider{} = s} ->
          [
            %SolidOp{
              op: :set,
              seq: s.seq,
              n: s.n,
              center_m: s.center_m,
              half_m: s.half_m,
              motion_kind: s.motion_kind,
              vel_mps: s.vel_mps,
              arm_m: s.arm_m,
              axis: s.axis,
              angle0_rad: s.angle0_rad,
              omega_rad_s: s.omega_rad_s,
              t0_us: s.t0_us,
              t1_us: s.t1_us
            }
          ]

        {%SolidCollider{}, nil} ->
          [%SolidOp{op: :remove, seq: seq, n: n}]
      end
    end)
  end

  @doc "按 W1 已保证的坐标序交 P1，仅转换 POD，不重新查询 World。"
  def operations(chunks) do
    Enum.map(chunks, fn c -> {:set, c.coord, c.n, c.scale_m, c.origin_m, c.cells} end)
  end

  @doc "把有序 `SolidCollider` / `SolidOp` 列表转换为共享运动核 NIF 接受的 POD tuple。"
  def solid_operations(ops) do
    Enum.map(ops, fn
      %SolidOp{op: :remove, seq: seq, n: n} ->
        {:remove, seq, n}

      %SolidOp{op: :set, motion_kind: :static, seq: seq, n: n, center_m: c, half_m: h} ->
        {:set, seq, n, c, h}

      %SolidCollider{motion_kind: :static, seq: seq, n: n, center_m: c, half_m: h} ->
        {:set, seq, n, c, h}

      %SolidOp{op: :set} = s ->
        kinematic_solid_op(s)

      %SolidCollider{} = s ->
        kinematic_solid_op(s)
    end)
  end

  defp kinematic_solid_op(s) do
    vel_or_arm = if s.motion_kind == :linear, do: s.vel_mps, else: s.arm_m

    {:set, s.seq, s.n, s.motion_kind, s.center_m, s.half_m, vel_or_arm, s.axis, s.angle0_rad / 1,
     s.omega_rad_s / 1, s.t0_us, s.t1_us}
  end
end
