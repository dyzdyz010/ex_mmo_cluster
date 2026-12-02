defmodule VoxelRegion.World.WindowSnapshot do
  alias VoxelRegion.RefinedSlots
  @moduledoc """
  全局系统功能：窗口观察切点的只读输入。World 冻结引用，发送进程按信用 1 拉取条目，
  在自己的堆里重建派生索引并调用既有观察算法。运输批次不改变输入或快照语义。
  不捕获日志、模拟工作态或其他窗口的几何；跨窗整件保留完整微格／附件槽。
  """
  alias VoxelRegion.CollisionSource
  alias VoxelRegion.World.{Canonical, Observation, Payloads}

  # r125 运输回合非 GC 最长 21 ms；64 条减少同步往返，回合耗时与峰值仍由同一基准验证。
  @batch 64

  @doc "在 World 堆上冻结窗口输入引用；不编码，不跨进程复制。"
  def freeze(state, box) do
    coords = CollisionSource.regions(box)

    near =
      for {x, y, z} <- coords,
          dx <- -1..1,
          dy <- -1..1,
          dz <- -1..1,
          into: MapSet.new(),
          do: {x + dx, y + dy, z + dz}

    keys = Enum.map(near, &{0, &1})
    whole = Canonical.refined_owners_in_regions(state, coords)
    geometry = Observation.cached_component_geometry(state, whole)
    missing = MapSet.difference(whole, MapSet.new(Map.keys(geometry)))
    missing = if state.properties == nil, do: MapSet.new(), else: missing

    # 完整载荷命中后不再携带它的原始几何；属性汇总只取缓存未命中的完整整件。
    payload_near =
      for {x, y, z} <- coords,
          not Payloads.cached?(state, {0, {x, y, z}}),
          dx <- -1..1,
          dy <- -1..1,
          dz <- -1..1,
          into: MapSet.new(),
          do: {x + dx, y + dy, z + dz}

    local_cells = Canonical.refined_in_regions(state, payload_near)

    cells =
      Enum.reduce(missing, local_cells, &MapSet.union(&2, Map.fetch!(state.refined_owners, &1)))

    owners = Canonical.refined_owners_in_regions(state, near)

    macros = Map.new(Canonical.macro_owners_in_regions(state, near))

    # 宏格观察沿原 target_at 语义读取槽 0；若宏／微记录同格，保留相同的实际目标与整件汇总输入。
    cells =
      Enum.reduce(macros, cells, fn {cell, _}, cells ->
        case Map.fetch(state.refined, cell) do
          {:ok, slots} ->
            case RefinedSlots.fetch(slots, 0) do
              {:ok, {_, owner}} -> MapSet.union(MapSet.put(cells, cell), Map.fetch!(state.refined_owners, owner))
              :error -> MapSet.put(cells, cell)
            end

          :error ->
            cells
        end
      end)

    ids =
      MmoContracts.Voxel.Refined.ancestors(
        state.instances,
        Enum.uniq(MapSet.to_list(owners) ++ Map.values(macros))
      )

    slots = Canonical.attachments_in_regions(state, near)
    aids = MapSet.new(slots, fn slot -> elem(Map.fetch!(state.attachments, slot), 0) end)

    attachment_regions =
      Enum.reduce(aids, MapSet.new(), fn aid, regions ->
        Enum.into(Map.keys(Map.fetch!(state.aid_regions, aid)), regions)
      end)

    attachments =
      for region <- attachment_regions,
          {slot, {aid, _} = value} <- Map.fetch!(state.attachment_regions, region),
          MapSet.member?(aids, aid),
          into: %{},
          do: {slot, value}

    chunks = Enum.flat_map(coords, &CollisionSource.chunk_coords/1)

    # 页索引定位逐格键；整件与附件按相交几何的身份取完整属性，不受属性行最后命中坐标影响。
    damage_keys =
      for chunk <- chunks,
          key <- Map.get(state.pages.unit_damage, {:chunk, :damage, chunk}, MapSet.new()),
          do: key
    damage_keys = damage_keys ++ Enum.map(owners, &{2, &1}) ++ Enum.map(aids, &{3, &1})

    overlay_keys =
      for key <- keys, cell <- Map.get(state.overlay_regions, key, MapSet.new()), do: {0, cell}

    view =
      state
      |> Map.take([
        :cv,
        :seq,
        :source,
        :material_units_per_micro,
        :properties,
        :food_receipts
      ])
      |> Map.merge(%{
        source_state: source_view(state.source_state, keys),
        refined: Map.take(state.refined, MapSet.to_list(cells)),
        snapshot_geometry: geometry,
        snapshot_owners: missing,
        macro_owners: macros,
        attachments: attachments,
        instances: Map.take(state.instances, ids),
        prefabs:
          Map.new(
            Map.take(
              state.prefabs,
              Enum.uniq(for id <- ids, do: state.instances[id].definition_id)
            ),
            fn {id, prefab} ->
              {id, Map.take(prefab, [:presentation_bindings])}
            end
          ),
        liquid_units: Map.new(Canonical.liquid_in_regions(state, near)),
        overlay: Map.take(state.overlay, overlay_keys),
        overlay_regions: Map.take(state.overlay_regions, keys),
        region_bases: Map.take(state.region_bases, keys),
        decoded: Map.take(state.decoded, keys),
        snapshots: MapSet.new(Enum.filter(keys, &MapSet.member?(state.snapshots, &1))),
        payloads: Payloads.export_cached(state, Enum.map(coords, &{0, &1})),
        cache_limit: VoxelRegion.World.Cache.stats(state.cache).limit_bytes,
        damage: Map.take(state.damage, damage_keys),
        # 自然chunk只运输不可变紧凑正文；发送端观察仍枚举原globalXYZ世代。
        epochs: Map.take(state.epochs, chunks),
        protection: %{regions: state.protection.regions},
        # 动量切片 3c（C4）：保留热环境中的运行结构表，供发送进程同时投影线上结构记录与静止运动学碰撞体。
        thermal: state.thermal && Map.take(state.thermal, [:config, :structures]),
        magic: state.magic && Map.take(state.magic, [:anima]),
        anima:
          if(state.magic && state.magic.anima,
            do:
              Map.filter(state.anima, fn {cell, _} ->
                VoxelRegion.PropertyObservation.contains?(cell, box)
              end),
            else: %{}
          ),
        pending_casts:
          Map.new(state.pending_casts, fn {cid, pending} -> {cid, %{record: pending.record}} end)
      })

    %{
      fields: transport_fields(view),
      entries: nil
    }
  end

  # 窗口只读 L0 区域及其 ring；GeneratedStore 的列索引是不可变来源元数据，
  # 只携带本次读取可能使用的列。按键投影，不扫描全世界，也不改变未命中的原有读取语义。
  defp source_view(%{index: %{bounds: bounds} = index} = source, keys) do
    columns = Enum.map(keys, fn {level, {x, _y, z}} -> {level, x, z} end)
    %{source | index: %{index | bounds: Map.take(bounds, columns)}}
  end

  defp source_view(source, _keys), do: source

  # 这些容器中的自然记录表单独运输；保留原始输入形状，不引入通用递归序列化器。
  defp transport_fields(view) do
    {view, tables} =
      Enum.reduce(
        [[:source_state, :index, :bounds], [:protection, :regions]],
        {view, []},
        fn path, {view, tables} ->
          case get_in(view, path) do
            table when is_map(table) ->
              {_, view} = pop_in(view, path)
              {view, [{{:table, path}, table} | tables]}

            _ ->
              {view, tables}
          end
        end
      )

    Map.to_list(view) ++ Enum.reverse(tables)
  end

  @doc "抽取至多一批冻结条目；游标仅承担运输，不读取当前世界。"
  def next(cursor), do: take(cursor, @batch, [])

  defp take(cursor, 0, items), do: {Enum.reverse(items), cursor}
  defp take(%{fields: [], entries: nil}, _, []), do: :done
  defp take(%{fields: [], entries: nil} = cursor, _, items), do: {Enum.reverse(items), cursor}

  defp take(%{entries: {field, iterator}} = cursor, left, items) do
    case :maps.next(iterator) do
      :none ->
        take(%{cursor | entries: nil}, left, items)

      {key, value, rest} ->
        items = [{:entry, field, key, value} | items]

        take(%{cursor | entries: {field, rest}}, left - 1, items)
    end
  end

  defp take(%{fields: [{field, value} | rest], entries: nil} = cursor, left, items) do
    if is_map(value) and not is_struct(value) do
      take(%{cursor | fields: rest, entries: {field, :maps.iterator(value)}}, left - 1, [
        {:value, field, %{}} | items
      ])
    else
      take(%{cursor | fields: rest}, left - 1, [{:value, field, value} | items])
    end
  end

  @doc "发送进程接纳冻结条目；不验证或推断上游已冻结的事实。"
  def accept(view, items) do
    Enum.reduce(items, view, fn
      {:value, {:table, path}, value}, acc ->
        put_in(acc, path, value)

      {:entry, {:table, path}, key, value}, acc ->
        update_in(acc, path, &Map.put(&1, key, value))

      {:value, field, value}, acc ->
        Map.put(acc, field, value)

      {:entry, field, key, value}, acc ->
        Map.update!(acc, field, &Map.put(&1, key, value))
    end)
  end

  @doc "在发送进程重建可丢弃索引，沿唯一观察算法组装快照。"
  def build(view, box) do
    cached = view.payloads
    view = Map.drop(view, [:payloads])

    view =
      Map.merge(view, %{
        cache: VoxelRegion.World.Cache.new(view.cache_limit)
      })

    view =
      view
      |> Canonical.index_refined()
      |> Canonical.index_macro_owners()
      |> Canonical.index_liquid()
      |> Canonical.index_attachments()

    view =
      Enum.reduce(cached, view, fn {key, {bytes, header}}, acc ->
        Payloads.cache_put(acc, key, bytes, header)
      end)

    geometry =
      Map.merge(
        view.snapshot_geometry,
        Observation.snapshot_component_geometry(view, box, view.snapshot_owners)
      )

    Observation.capture_canonical_snapshot(
      %{view | snapshot_geometry: geometry},
      box,
      geometry,
      cached
    )
  end
end
