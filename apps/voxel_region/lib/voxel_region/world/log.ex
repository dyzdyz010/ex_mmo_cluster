defmodule VoxelRegion.World.Log do
  @moduledoc """
  全局系统功能：overlay 日志：追加、回放、区域换基底与压实检查点。

  由 `VoxelRegion.World` 拆出的状态函数：输入与返回都是 World 状态，真值归属与调用时机仍由 World 决定。
  """
  alias VoxelRegion.{Attachments, LogProjection}
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.{Liquid, Protection}
  alias MmoContracts.Voxel.{Codec, Payload}
  import VoxelRegion.World.Canonical
  alias VoxelRegion.World.{Pages, Payloads, Edits, Production}

  # ---- 日志

  @doc """
  追加一笔事务。实例表与附件归属只写本笔的按键增量（`instances_delta` / `attachment_owners_delta`：id => 新记录或 nil = 删除；M2b）：
  按需装页后内存里只有驻留的身份，整表不再是完整真值，回放只能按键合并。未改动时不写；每笔日志不随世界的实例／附件总数增长。
  `before` 是本笔提交前的 World 状态；`principal` 是这笔提交的主体（见 `append_journal/3`）。
  """
  def append_log(before, state, txn, principal) do
    metadata = journal(state, txn)
    metadata = if state.instances == before.instances, do: metadata, else: Map.put(metadata, :instances_delta, delta(before.instances, state.instances))
    metadata = if state.attachment_owners == before.attachment_owners, do: metadata,
      else: Map.put(metadata, :attachment_owners_delta, delta(before.attachment_owners, state.attachment_owners))
    append_journal(state, metadata, principal)
  end

  defp delta(old, now), do: for({id, _} <- Map.merge(old, now), Map.get(old, id) != Map.get(now, id), into: %{}, do: {id, Map.get(now, id)})

  # 只随本次广播、从不落盘也不进回放尾的事务字段（唯一定义）：实时落体帧、待施放记录、操作反馈与能量爆发（Hello 49）。
  @broadcast_only [:liquid_falls, :casts, :operation, :bursts]

  @doc "只随本次广播的事务字段：日志、检查点、回放尾与副本的增量历史都不保留它们。"
  def broadcast_only, do: @broadcast_only

  @doc """
  按已备好的日志表示追加；实时落体帧、待施放与操作反馈只随本次广播。

  这是唯一的提交入口，也是授权的第二个执行点：先对本笔写集做 `VoxelRegion.Access.authorize_writes/3`，
  被拒时不落库、返回 `{:error, :protected_region}`，调用方照常回复 `before`。写集 = 写入口登记的宏格（`Pages.wrote/2`）
  加上本笔属性行作用的宏格。新的写操作只要经写入口改格、经这里提交，就自动受检查。
  """
  def append_journal(%{log: {backend, handle}} = state, journal, principal) do
    with :ok <- VoxelRegion.Access.authorize_writes(principal, state.protection, fn -> write_set(state, journal) end),
      do: backend.append(handle, Map.drop(journal, @broadcast_only))
  end


  defp write_set(state, journal) do
    rows = Map.get(journal, :property_states, [])
    cells = Enum.flat_map(rows, &VoxelRegion.World.Claims.target_cells(state, &1))
    Enum.into(cells, Map.get(state, :written, MapSet.new()))
  end

  @doc "纯液体数量提交的日志元数据：实例表与附件归属未变，不写增量。"
  def liquid_journal(state, txn), do: journal(state, txn)

  @doc "旧格式整世界检查点的整表元数据（只供 `build_checkpoint/1`：检查点正文是整份世界，整表即完整真值）。"
  def attachment_metadata(state, txn),
    do: Map.merge(journal(state, txn), %{attachment_owners: state.attachment_owners, prefab_instances: state.instances})

  # 附件 ID 分配水位与活动液体集随同一日志持久化；网络槽副本仍只需要全局ID。
  # 运行中结构以显式字段 map 落盘（魔法 v2 切片 4c，决策稿 Q4-7；恢复时 `World.Structures.restore/1` 一次校验）。
  defp journal(state, txn),
    do:
      Map.merge(txn, %{
        attachment_serial: state.attachment_serial,
        material_units_per_micro: state.material_units_per_micro,
        liquid_active: Enum.to_list(state.liquid_active)
      })
      |> persist_thermal()

  defp persist_thermal(%{thermal: thermal} = journal) when thermal != nil,
    do: %{journal | thermal: VoxelRegion.World.Structures.persisted_thermal(thermal)}

  defp persist_thermal(journal), do: journal

  # 事务正文唯一持有；区域索引只由成功提交、重放或压实的同一条目派生。
  def remember_entry(state, full) do
    # 写集只属于刚提交的这一笔。
    state = Map.put(state, :written, MapSet.new())
    state = VoxelRegion.World.Pages.remember(state, full)
    state = VoxelRegion.World.Interactions.apply(state, full)
    state = retain_entry(state, full)
    # 每笔事务都是热提交的唤醒事件（R8-05）：记下改写的属性行供热行增量重判，休眠中的热模拟排一拍。
    state = VoxelRegion.World.Thermal.touch(state, Map.get(full, :property_states, []))
    VoxelRegion.World.PageCut.schedule(state)
  end

  # 内存里保留事务的读者（订阅补发、分区增量投影）只读这些字段：线格式只编码 seq / entries / coarse，分区增量另看 liquid_units。
  @projection [:seq, :entries, :coarse, :liquid_units]

  def projection(txn), do: Map.take(txn, @projection)

  @doc "只剩投影的保留事务（纯属性事务、检查点）：正文要从持久日志读（`entries_after`）。"
  def projection?(txn), do: Map.keys(txn) -- @projection == []

  defp retain_entry(state, full) do
    # 实时落体帧与待施放记录只随本次广播，不进日志、检查点与回放尾。
    # 没有格条目的事务（热提交、镐击等纯属性变化）与检查点（唯一带交互历史的事务，`Interactions.apply/2` 同一判据）只留投影；
    # 正文在持久日志里。检查点正文是整份世界（全部世代、属性行与账本），线上检查点经任务消息复制回来、不与 World 状态共享。
    txn = if match?(%{entries: [], coarse: []}, full) or Map.has_key?(full, :interaction_history),
      do: projection(full),
      else: Map.drop(full, @broadcast_only ++ [:interaction, :interaction_floor])
    %{state | entries: Map.put(state.entries, txn.seq, txn),
      entry_regions: LogProjection.index(state.entry_regions, txn)}
  end

  def replay_log(%{log: {backend, handle}} = state), do: replay_txns(state, backend.replay(handle))

  @doc "按 seq 重放事务（全量日志或页表前缀之后的后缀）；经 `remember_entry` 重建保留历史与脏单元。"
  def replay_txns(state, txns) do
    Enum.reduce(txns, state, fn txn, s ->
      s = replay_entry(s, txn) |> replay_liquid(txn) |> replay_damage(txn)
      remember_entry(%{s | seq: max(s.seq, txn.seq)}, txn)
    end)
  end

  def replay_entry(state, %{entries: entries, coarse: coarse}) do
    state = Enum.reduce(entries, state, &replay_entry(&2, &1))

    Enum.reduce(coarse, state, fn e, s ->
      Edits.put_overlay(s, e.level, e.cell, {e.material, e.skins})
    end)
  end

  def replay_entry(state, %{payload: bytes}) do
    {:ok, p} = Payload.decode(bytes)

    state =
      if p.level == 0 do
        {ox, oy, oz} = Payload.origin(p.region)

        core =
          for {index, slots} <- p.refined,
              x = rem(index, 66),
              y = rem(div(index, 66), 66),
              z = div(index, 66 * 66),
              x in 1..64 and y in 1..64 and z in 1..64,
              into: %{},
              do: {{ox + x, oy + y, oz + z}, slots}

        state =
          Enum.reduce(refined_in_regions(state, [p.region]), state, &put_refined(&2, &1, %{}))
          |> then(&Enum.reduce(core, &1, fn {cell, slots}, s -> put_refined(s, cell, slots) end))

        # 区域后像里的实例是网络投影（不带 placed_by 等），只补内存里没有的；完整记录的唯一来源是页 / 日志增量（评审 A4）。
        instances = Map.merge(p.instances, state.instances)

        state =
          state
          |> drop_attachments(attachments_in_regions(state, [p.region]))
          |> put_attachments(Map.filter(p.attachments, fn {slot, _} -> Attachments.region(slot) == p.region end))

        liquid_core = for {index, units} <- p.liquid_units,
          x = rem(index,66), y = rem(div(index,66),66), z = div(index,66*66),
          x in 1..64 and y in 1..64 and z in 1..64, into: %{},
          do: {{ox+x,oy+y,oz+z}, units}
        state = state
          |> put_liquid(for({cell, _} <- liquid_in_regions(state, [p.region]), do: {cell, 0}))
          |> put_liquid(liquid_core)
        state = %{state | instances: instances}
        %{state | instances: Payloads.prune_instances(state)}
      else
        state
      end

    rebase_region(state, p)
  end

  def replay_entry(state, %{structure: grid, level: level, cell: cell}) do
    key = {level, cell}

    Enum.reduce(Payloads.region_keys([key]), put_structure(state, key, if(grid == <<>>, do: nil, else: grid)), fn region, s ->
      %{Payloads.cache_delete(s, region) | snapshots: MapSet.put(s.snapshots, region)}
    end)
  end

  def replay_entry(state, entry) do
    state =
      Edits.put_overlay(
        state,
        0,
        entry.coord,
        {entry.material, MmoContracts.Voxel.Skins.uniform(entry.material)}
      )

    Enum.reduce(entry.coarse, state, fn e, s ->
      Edits.put_overlay(s, e.level, e.cell, {e.material, e.skins})
    end)
  end

  @doc "液体数量增量（`Edits` 的日志表示）：写入数量，并像在线后像一样把覆盖区域记为完整快照、丢弃缓存。"
  def replay_liquid(state, %{liquid_units: units}) do
    keys = Enum.uniq(Payloads.region_keys(Enum.map(Map.keys(units), &{0, &1})))
    Enum.reduce(keys, put_liquid(state, units), fn key, s ->
      %{Payloads.cache_delete(s, key) | snapshots: MapSet.put(s.snapshots, key)}
    end)
  end

  def replay_liquid(state, _txn), do: state

  # 区域自身 core 里的稀疏编辑格（索引同时含邻区 ring 格）。
  def core_cells(state, {_, region} = key) do
    state.overlay_regions
    |> Map.get(key, MapSet.new())
    |> Enum.filter(&(region_of(&1) == region))
  end

  @doc """
  按区压实（M2a 取代检查点换基底，m2a §5.2）：core 稀疏格不少于 `min_cells` 的区域，由唯一 owner 物化当前载荷并换基底——
  稀疏编辑并入基底，只改真值的表示，不改任何区域物化出的字节。基底页与清空的稀疏格单元经写入口标脏，随下个切点写出。
  `compact/1` 用 1（全部压实），发布后按阈值只压实稀疏格多的区域，基底页重写摊到多次编辑上。
  """
  def rebase_overlay(state, min_cells) do
    keys =
      for {{level, region} = key, cells} <- state.overlay_regions,
          Enum.count(cells, &(region_of(&1) == region)) >= min_cells, do: {level, key}

    Enum.reduce(Enum.sort(keys), state, fn {level, {_, region}}, s ->
      {:ok, bytes, _, s} = Payloads.payload_bytes(s, level, region)
      {:ok, p} = Payload.decode(bytes)
      rebase_region(s, p)
    end)
  end

  def rebase_region(state, p) do
    key = {p.level, p.region}

    # 检查点已包含这个 core 的全部真值；移除已吸收的稀疏编辑及其邻区索引。
    core_cells = core_cells(state, key)

    overlay = Map.drop(state.overlay, Enum.map(core_cells, &{p.level, &1}))
    {rx, ry, rz} = p.region

    neighbors =
      for x <- (rx - 1)..(rx + 1),
          y <- (ry - 1)..(ry + 1),
          z <- (rz - 1)..(rz + 1),
          do: {p.level, {x, y, z}}

    regions =
      Enum.reduce(Map.take(state.overlay_regions, neighbors), state.overlay_regions, fn {k, cells},
                                                                                        index ->
        Map.put(index, k, MapSet.filter(cells, &(region_of(&1) != p.region)))
      end)

    # 当前后缀由世界的 refined/instances/structure 唯一持有，基底只保留地形。
    p = %{p | refined: %{}, instances: %{}, structure: %{}, attachments: %{}, liquid_units: %{},
      canopy: %{}, canopy_instances: %{}, canopy_residual: %{}, canopy_residual_structure: %{},
      base_instances: nil, base_format_version: nil}

    # 换基底只改变真值的表示（稀疏编辑并入基底），不改变任何区域物化出的字节：只丢弃本区域的缓存与源解码，
    # 其余区域（含以本区域为 ring 的邻区）缓存照旧有效。
    state = Enum.reduce(core_cells, Pages.mark(state, {:page, :base, key}), &Pages.mark(&2, Pages.overlay_unit(p.level, &1)))

    state =
      state
      |> Payloads.cache_delete(key)
      |> VoxelRegion.World.DecodedCache.delete(key)

    %{
      state
      | region_bases: Map.put(state.region_bases, key, p),
        snapshots: MapSet.put(state.snapshots, key),
        overlay: overlay,
        overlay_regions: regions
    }
  end

  def select_transaction(state, changed) do
    entry_overhead = 4 + IO.iodata_length(Codec.encode_entry(%{seq: state.seq, payload: <<>>}))
    minimum_region_bytes = entry_overhead + Codec.payload_min_bytes()
    groups = Enum.group_by(changed, fn {level, cell} -> {level, region_of(cell)} end)

    Enum.reduce(
      Enum.sort(groups),
      {%{seq: state.seq, entries: [], coarse: []}, state},
      fn {{level, region}, keys}, {txn, s} ->
        started = System.monotonic_time(:microsecond)

        sparse =
          Enum.map(Enum.sort(keys), fn {level, cell} ->
            {m, skins} = Map.fetch!(s.overlay, {level, cell})

            if level == 0,
              do: %{seq: s.seq, coord: cell, material: m, coarse: []},
              else: %{level: level, cell: cell, material: m, skins: skins}
          end)

        cell_bytes =
          Enum.reduce(sparse, 0, fn e, n ->
            n +
              if(level == 0,
                do: 4 + IO.iodata_length(Codec.encode_entry(e)),
                else: IO.iodata_length(Codec.encode_coarse(e))
              )
          end)

        {bytes, s} =
          if cell_bytes > minimum_region_bytes do
            case Payloads.payload_bytes(s, level, region, cell_bytes - entry_overhead) do
              {:ok, bytes, _header, next} -> {bytes, next}
              {:not_smaller, next} -> {nil, next}
            end
          else
            {nil, s}
          end

        Logger.info(
          "voxel_select_region seq=#{s.seq} level=#{level} region=#{inspect(region)} sparse_bytes=#{cell_bytes} region_bytes=#{if bytes, do: byte_size(bytes), else: 0} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
        )

        if bytes != nil and cell_bytes > entry_overhead + byte_size(bytes) do
          {%{txn | entries: txn.entries ++ [region_entry(s.seq, bytes)]}, s}
        else
          if level == 0,
            do: {%{txn | entries: txn.entries ++ sparse}, s},
            else: {%{txn | coarse: txn.coarse ++ sparse}, s}
        end
      end
    )
  end

  # ---- 旧格式整世界检查点（M2a 之前的存档格式）：只供测试夹具 `TestSupport.LegacySave` 制造旧存档、验证迁移路径。
  #      在线持久化走页表切点（`PageCut`），不调用下面这些函数。

  @doc """
  检查点落盘：在检查点任务里执行（不占 World 回合）。两个后端都只原子替换 ≤ P 的前缀、保留并发追加的 seq > P 行，
  所以 World 可同时继续提交；World 收到结果后只换基底、退休已落盘前缀。
  """
  # 落盘后只把投影带回 World：检查点正文是整份世界的冻结副本（全部世代、属性行与账本），经任务消息复制回来、不与 World 状态共享，
  # 留在保留历史里就是常驻的第二份世界（4 份如园 ≈1.3 GB），每次主回收都要整份复制。换基底与补发只读投影字段。
  def persist_checkpoint(%{log: {backend, handle}}, %{transaction: txn} = checkpoint) do
    started = System.monotonic_time(:microsecond)
    :ok = backend.checkpoint(handle, txn)
    %{checkpoint | transaction: projection(txn)} |> Map.put(:persist_us, System.monotonic_time(:microsecond) - started)
  end

  @doc "冻结检查点所需的不可变值；不携带订阅、热域资源、在线任务或历史正文。"
  def checkpoint_input(state) do
    state
    |> Map.take([:log, :seq, :cv, :source, :source_state, :region_bases, :overlay, :overlay_regions,
      :snapshots, :refined, :refined_owners, :refined_regions, :instances, :structure, :macro_owners, :macro_owner_regions, :macro_region_owners, :macro_owner_cells, :attachments, :attachment_regions, :attachment_region_aids, :liquid_units, :liquid_regions, :structure_pages, :canopy,
      :properties, :damage, :epochs, :material_balances, :caster_energy, :anima, :anima_ledger, :material_supplies, :trade_receipts, :craft_ledger,
      :food_ledger, :food_receipts, :placed_by, :protection, :beacons, :beacon_attunements, :phase_inventory, :thermal,
      :attachment_serial, :attachment_owners, :material_units_per_micro, :liquid_active,
      :cache, :decoded])
    |> Map.merge(Map.take(state, [:interaction_history, :interaction_floor]))
    |> Map.put(:prefabs, Map.new(state.prefabs, fn {id,compiled} ->
      {id,Map.take(compiled,[:presentation_bindings])} end))
    |> Map.put(:retained_before, map_size(state.entries))
  end

  @doc "只计算冻结前缀的完整事务；派生缓存不返回给在线World，不写日志或发送退休通知。"
  def build_checkpoint(state) do
    started = System.monotonic_time(:microsecond)
    # 检查点覆盖完整前缀；当前 seq 对任意更旧游标都是完整补丁。
    # 已有完整区域会在下方写入当前 after-image，不再先编码同一 core 的逐格条目。
    sparse =
      for {{level, cell} = key, _} <- state.overlay,
          not MapSet.member?(state.snapshots, {level, region_of(cell)}),
          do: key

    {txn, state} = select_transaction(state, sparse)
    selected = System.monotonic_time(:microsecond)

    {extra, state} =
      Enum.map_reduce(state.snapshots, state, fn {level, region}, s ->
        {:ok, bytes, _, s} = Payloads.payload_bytes(s, level, region)
        {region_entry(s.seq, bytes), s}
      end)

    imaged = System.monotonic_time(:microsecond)

    txn =
      Map.merge(%{txn | entries: txn.entries ++ extra}, %{
        property_states: Map.values(state.damage),
        epochs: VoxelRegion.EpochChunk.flat(state.epochs),
        material_balances: state.material_balances,
        caster_energy: state.caster_energy,
        anima: state.anima,
        anima_ledger: state.anima_ledger,
        material_supplies: state.material_supplies,
        trade_receipts: state.trade_receipts,
        craft_ledger: state.craft_ledger,
        food_ledger: state.food_ledger,
        food_receipts: state.food_receipts,
        placed_by: chunk_flat(state.placed_by),
        macro_owners: state.macro_owners,
        protection: state.protection.regions,
        beacons: state.beacons,
        beacon_attunements: state.beacon_attunements,
        phase_inventory: state.phase_inventory,
        thermal: state.thermal
      })
      |> Map.merge(Map.take(state, [:interaction_history, :interaction_floor]))

    %{transaction: attachment_metadata(state, txn), retained_before: state.retained_before, regions: length(extra),
      select_us: selected - started, image_us: imaged - selected}
  end

  @doc "World唯一持久出口：替换已算好的前缀，保留期间提交的后缀与当前真值。"
  def finish_checkpoint(state, %{transaction: txn} = checkpoint) do
    persisted = System.monotonic_time(:microsecond)

    # 有并行后缀时保留当前canonical表示，绝不把冻结前缀覆盖到新overlay或缓存。
    entries_to_rebase = if state.seq == txn.seq, do: txn.entries, else: []
    # 上次检查点后 core 没有编辑的完整区域，基底就是它自己：跳过换基底，保留载荷缓存与解码。
    {state, rebased} =
      Enum.reduce(entries_to_rebase, {state, 0}, fn
        %{payload: bytes}, {s, n} ->
          {:ok, h} = Codec.decode_payload_header(bytes)

          if MapSet.member?(s.snapshots, {h.level, h.region}) and core_cells(s, {h.level, h.region}) == [] do
            {s, n}
          else
            {:ok, p} = Payload.decode(bytes)
            {rebase_region(s, p), n + 1}
          end

        _, acc ->
          acc
      end)

    if state.checkpoint_timer, do: Process.cancel_timer(state.checkpoint_timer)
    suffix = for {seq, entry} <- state.entries, seq > txn.seq, do: entry
    state = Enum.reduce([txn | suffix], %{state | entries: %{}, entry_regions: %{},
      checkpoint_timer: nil, checkpoints: state.checkpoints + 1}, &retain_entry(&2, &1))
    # 只退休已落盘前缀；当前World还可能已经向Replica发出更晚的后缀。
    Enum.each(Map.keys(state.replica_subs), &send(&1, {:canonical_replica_checkpoint, txn.seq}))
    now = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_checkpoint seq=#{txn.seq} current_seq=#{state.seq} retained_before=#{checkpoint.retained_before} regions=#{checkpoint.regions} rebased=#{rebased} " <>
        "select_us=#{checkpoint.select_us} image_us=#{checkpoint.image_us} persist_us=#{checkpoint.persist_us} rebase_us=#{now - persisted}"
    )

    state
  end

  # no-op 不追加日志；只向发起连接确认当前游标，排在此连接已有的 World 消息之后。
  def acknowledge_noop(state, {pid, _tag}) do
    if Map.has_key?(state.subs, pid) do
      bytes =
        Codec.encode_transaction(%{seq: state.seq, entries: [], coarse: []})
        |> IO.iodata_to_binary()

      send(pid, {:voxel_log_transaction_payload, bytes})
    end
  end

  def region_entry(seq, bytes), do: %{seq: seq, payload: Codec.stamp_payload_seq(bytes, seq)}

  # 增量（M2b）按键合并；整表（M2a 之前的日志）只在全量回放（迁移，内存即全部真值）里出现，分页重放由 `Pages.txn_needs/1` 显式拒绝。
  defp instances_after(state, %{instances_delta: delta}), do: merge_delta(state.instances, delta)
  defp instances_after(state, txn), do: Map.get(txn, :prefab_instances, state.instances)
  defp owners_after(state, %{attachment_owners_delta: delta}), do: merge_delta(state.attachment_owners, delta)
  defp owners_after(state, txn), do: Map.get(txn, :attachment_owners, state.attachment_owners)

  defp merge_delta(map, delta),
    do: Enum.reduce(delta, map, fn {id, nil}, acc -> Map.delete(acc, id); {id, value}, acc -> Map.put(acc, id, value) end)

  def replay_damage(state, txn) do
    damage =
      Enum.reduce(Map.get(txn, :property_states, []), state.damage, fn t, acc ->
        if t.flags == 1, do: Map.delete(acc, Damage.key(t)), else: Map.put(acc, Damage.key(t), t)
      end)

    %{
      state
      | damage: damage,
        epochs: VoxelRegion.EpochChunk.merge(state.epochs, Map.get(txn, :epochs, %{})),
        attachment_serial:
          Map.get(txn, :attachment_serial, max(state.attachment_serial, txn.seq)),
        attachment_owners: owners_after(state, txn),
        material_units_per_micro:
          Map.get(txn, :material_units_per_micro, state.material_units_per_micro),
        liquid_active: MapSet.new(Map.get(txn, :liquid_active, Liquid.neighborhood(Map.keys(state.liquid_units)))),
        thermal: Map.get(txn, :thermal, state.thermal),
        phase_inventory: Map.merge(state.phase_inventory, Map.get(txn, :phase_inventory, %{})),
        material_supplies: Map.merge(state.material_supplies, Map.get(txn, :material_supplies, %{})),
        trade_receipts: VoxelRegion.World.Economy.merge_trade_receipts(state.trade_receipts, Map.get(txn, :trade_receipts, %{})),
        craft_ledger: Map.get(txn, :craft_ledger, state.craft_ledger),
        food_ledger: Map.get(txn, :food_ledger, state.food_ledger),
        food_receipts: Production.merge_food_receipts(state.food_receipts, Map.get(txn, :food_receipts, %{})),
        placed_by: Production.merge_placed(state.placed_by, Map.get(txn, :placed_by, %{})),
        protection: Protection.apply(state.protection, Map.get(txn, :protection, %{})),
        beacons: Map.merge(state.beacons, Map.get(txn, :beacons, %{})),
        beacon_attunements: Map.merge(state.beacon_attunements, Map.get(txn, :beacon_attunements, %{})),
        instances: instances_after(state, txn),
        material_balances:
          Map.merge(state.material_balances, Map.get(txn, :material_balances, %{})),
        caster_energy: Map.merge(state.caster_energy, Map.get(txn, :caster_energy, %{})),
        # 灵炁场：按格增量（nil = 删除，与在线提交同一 `AnimaField.apply_delta/2`）；场账整值替换。
        anima: VoxelRegion.AnimaField.apply_delta(state.anima, Map.get(txn, :anima, %{})),
        anima_ledger: Map.get(txn, :anima_ledger, state.anima_ledger)
    }
    # 归属增量（nil = 删除，与 Production.merge_placed 同义）经 put_macro_owner 同步维护派生索引。
    |> then(&Enum.reduce(Map.get(txn, :macro_owners, %{}), &1, fn {cell, owner}, s -> put_macro_owner(s, cell, owner) end))
  end
end
