defmodule VoxelRegion.World.Observation do
  alias VoxelRegion.RefinedSlots
  @moduledoc """
  全局系统功能：订阅者看到的世界：窗口快照的属性部分、属性事务投影、canonical 增量与下发。

  由 `VoxelRegion.World` 拆出的状态函数：输入与返回都是 World 状态，真值归属与调用时机仍由 World 决定。
  """
  alias VoxelRegion.Attachments
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.{CollisionSource, Prefab}
  alias VoxelRegion.AnimaField
  alias MmoContracts.Voxel.{CanonicalDelta, CanonicalSnapshot, Codec, SolidCollider, SolidOp}
  import VoxelRegion.World.Canonical
  alias VoxelRegion.World.{Payloads, Structures}

  # ---- 订阅

  @doc "同一实际操作同时构造既有反馈和内部经历；经历仅在日志提交成功后接纳。"
  def operation_metadata(state, actor, request, kind, target),
    do: %{operation: operation(actor, request, kind, target),
      interaction: VoxelRegion.World.Interactions.capture(state, actor, kind, target)}

  # Global system: the committing player path supplies the fact; no geometry inference.
  def operation(actor, request, kind, %{material: material} = target) do
    micro = if Map.get(target,:granularity) == 0,
      do: center_micro(Damage.macro(target)), else: target.micro
    %{character: actor.cid, client_seq: request.client_intent_seq,
      kind: kind, material: material, micro: micro}
  end
  def center_micro({x,y,z}) do
    n = VoxelRegion.Spatial.micro_resolution()
    {x*n+div(n,2), y*n+div(n,2), z*n+div(n,2)}
  end

  def fanout(state, entry) do
    Enum.each(state.subs, fn {pid, filter} -> send_filtered(pid, entry, filter) end)
  end

  # 采掘基准只属于服务端持久状态，对外属性观察不携带该内部字段。
  def public_property(row), do: Map.delete(row, :pick_baseline_hp)
  def public_properties(%{property_states: rows} = value),
    do: %{value | property_states: Enum.map(rows, &public_property/1)}
  def public_properties(value), do: value

  # 从同一 seq 的只读输入组装区域字节与属性；canonical 路径由 Feed 调用，Replica 旧入口仍在 World 调用。
  def capture_canonical_snapshot(state, {l0_min, l0_max} = box, geometry \\ nil, captured \\ %{}) do
    started = System.monotonic_time(:microsecond)

    with {:ok, regions, state} <- Payloads.canonical_regions(state, CollisionSource.regions(box), captured) do
      regions_done = System.monotonic_time(:microsecond)
      state = if geometry == nil, do: prepare_component_cache(state, box), else: state

      solids =
        state
        |> Structures.stationary_contact_solids()
        |> Enum.filter(&VoxelRegion.PropertyObservation.solid_in_window?(&1, box))

      snapshot =
        %CanonicalSnapshot{
          content_version: state.cv,
          transaction_seq: state.seq,
          l0_min: l0_min,
          l0_max_exclusive: l0_max,
          regions: regions,
          chunks: [],
          solids: solids
        }
        |> Map.merge(property_snapshot(state, box, geometry))
        |> Map.put(:food_receipts, state.food_receipts)

      Logger.info(
        "voxel_window_prepare seq=#{state.seq} box=#{inspect(box)} regions=#{length(regions)} " <>
          "payload_bytes=#{Enum.sum(Enum.map(regions, &byte_size(elem(&1, 1))))} regions_us=#{regions_done - started} " <>
          "properties_us=#{System.monotonic_time(:microsecond) - regions_done}"
      )

      {:ok, snapshot, state}
    end
  end

  def balance_projection(balances, characters) do
    for {{cid, material}, units} <- Enum.sort(balances), cid in characters,
      do: %{character: cid, material: material, units: units}
  end

  def thermal_accounting(nil, _in_box), do: nil
  # 佩尔捷两键缺失表示尚未引入（片 1 之前的世界）；核对“吸热 − 放热 = 热电做功”时取它们出现之后的增量。
  def thermal_accounting(thermal, in_box) do
    ledger = Map.take(thermal, [:active, :elapsed_s, :supplied_j, :environment_j,
      :removed_j, :discarded_source_j, :combustion_j, :combustion_removed_j,
      :fuel_initialized_j, :discarded_fuel_j, :circuit_supplied_j, :circuit_charged_j, :circuit_thermoelectric_j,
      :circuit_peltier_absorbed_j, :circuit_peltier_released_j, :circuit_light_j, :circuit_removed_j, :parameter_rebase_j, :fuel_rebase_j,
      :phase_paid_j, :phase_unused_j, :phase_supplied_j, :phase_authored_units, :phase_authored_energy_j,
      :transform_j, :transform_units, :transform_reductant_fuel_j,
      :caster_granted_j, :caster_drawn_j, :caster_anima_j, :draw_loss_j, :cast_waste_j, :spell_heat_j, :cast_interrupt_heat_j, :cast_interrupt_radiation_j,
      :semblance_created_j, :semblance_exchanged_j, :semblance_light_j, :semblance_released_j, :body_exchange_j,
      :projectile_body_j, :projectile_rejected_j])
    sources = for {cell, source} <- thermal.sources, in_box.(cell), into: %{},
      do: {cell, Map.take(source, [:remaining_j, :power_w])}
    ledger = Map.put(ledger, :sources, sources)

    # 结构账（魔法 v2 切片 4c，决策稿 §4.2 按去向记的整数 mJ 科目）与存量快照：闭合式
    # created + heat_in = light + anima_radiated + leak_heat + released + stored（+ 内核舍入残差另列 rounding_mj）。
    # 只在出现过结构的世界里有（科目与拍号同 thermal 里的键，`structures` 为个数，`structure_stored_mj` 为存量快照）。
    ledger = Map.merge(ledger, Map.take(thermal, VoxelRegion.World.Structures.accounts() ++ [:structure_rounding_mj, :commit_tick]))

    case thermal do
      %{structures: structures} ->
        Map.merge(ledger, %{structures: map_size(structures), structure_stored_mj: VoxelRegion.World.Structures.stored_mj(structures)})

      _ ->
        ledger
    end
  end

  @doc """
  灵炁场读数（灵炁场 S1 / U-1b）：求值时刻、场账、驻留记录数与两项求和、盒内逐条记录（含各自 `rest_j`）。灵炁场参数未接入目录时为 nil。
  场账 `state.anima_ledger` 键：`field_taken_mj`（整数 mJ，累计取走）、`field_loss_radiated_mj`（整数 mJ，取用损耗回到背景，
  与结构账 `anima_radiated_mj` 区分）、`field_background_j`（浮点 J，已兑现的背景流入）、`anima_rest_shift_j`（浮点 J，材料变化造成的静息量移位）。
  闭合式（测试侧核对）：`deviation_j = field_background_j + pending_j + anima_rest_shift_j − field_taken_mj / 1000`，
  `field_taken_mj = round(caster_anima_j * 1000) + field_loss_radiated_mj`。两项求和只覆盖驻留的记录。
  """
  def anima_accounting(%{magic: %{anima: params}} = state, in_box) when params != nil do
    now = MmoContracts.ServerTime.server_us(state.server_clock)
    {mu_map, _state} = anima_mu_map(state, Map.keys(state.anima))
    mu_fn = &Map.fetch!(mu_map, &1)

    records =
      for {cell, r} <- state.anima, in_box.(cell), into: %{} do
        mu = mu_fn.(cell)

        {cell,
         %{
           a_now_j: AnimaField.value(r, params, now, mu),
           a0_j: r.a_j,
           at_us: r.at_us,
           expires_at_us: AnimaField.expires_at_us(r, params, mu),
           rest_j: AnimaField.rest_j(params, mu)
         }}
      end

    %{
      evaluated_at_us: now,
      rest_j: AnimaField.rest_j(params),
      ledger: state.anima_ledger,
      record_count: map_size(state.anima),
      deviation_j: AnimaField.deviation_j(state.anima, params, now, mu_fn),
      pending_j: AnimaField.pending_j(state.anima, params, now, mu_fn),
      records: records
    }
  end

  def anima_accounting(_state, _in_box), do: nil

  # 全局系统功能：占用与属性在同一 GenServer 提交点采样。
  # 有气候区时附上同一份区表（Scene 的身体按所在格取空气温度，VoxelRegion.Climate.air_k/2）；没有时不加键。
  def property_context(state) do
    context = %{
      hp_enabled: state.properties != nil,
      digest: if(state.properties, do: state.properties.digest, else: <<0::256>>),
      thermal_enabled: state.thermal != nil,
      ambient_kelvin: if(state.thermal, do: state.thermal.config["ambient_kelvin"], else: 0.0)
    }

    if state.thermal && VoxelRegion.Climate.zoned?(state.thermal.config),
      do: Map.put(context, :climate_zones, state.thermal.config["climate_zones"]),
      else: context
  end

  # only：只汇总这些 owner 的叶子（nil = 全部）。每个叶子的观察只取决于它自己的格，跳过其他 owner 的格
  # 结果与全量汇总后再按 owner 过滤逐项相同；编辑提交只需变动的 owner，不再每次两遍扫完整世界的细化格。
  def component_observations(state, box, only \\ nil)
  def component_observations(%{properties: nil}, _box, _only), do: []

  def component_observations(state, box, only) do
    {geometry, _cache} = component_geometry(state, box, only)
    component_rows(state, box, geometry)
  end

  defp component_rows(state, box, geometry) do
    for {_, {hp, cells, representatives}} <- geometry,
        target = Enum.find_value(representatives, fn {cell, target} ->
          if box == nil or VoxelRegion.PropertyObservation.contains?(cell, box), do: target
        end), target != nil do
      property_state(state, target, hp)
      |> Map.put(:observation_cells, MapSet.to_list(cells))
    end
  end

  @doc "只准备窗口涉及的整件几何汇总；真值与目录未变时不再展开微格，当前 HP 仍由 property_state 读取。"
  def prepare_component_cache(%{properties: nil} = state, _box), do: state
  def prepare_component_cache(state, box) do
    {_, cache} = component_geometry(state, box, nil)
    Map.put(state, :component_cache, cache)
  end

  @doc "观察切点内仍有效的整件几何；仅返回汇总，不把缓存标签内的原始微格复制给工作进程。"
  def cached_component_geometry(%{properties: nil}, _owners), do: %{}
  def cached_component_geometry(state, owners) do
    cache = Map.get(state, :component_cache, %{})
    for owner <- owners, {:ok, {tag, geometry}} <- [Map.fetch(cache, owner)],
      tag == component_tag(state, Map.fetch!(state.refined_owners, owner)), into: %{}, do: {owner, geometry}
  end

  @doc "从冻结的完整整件输入计算尚未命中的几何，使用原有确定序与浮点累加规则。"
  def snapshot_component_geometry(%{properties: nil}, _box, _owners), do: %{}
  def snapshot_component_geometry(state, box, owners), do: elem(component_geometry(state, box, owners), 0)

  @doc "World 已核对观察切点与目录后回填派生几何；标签引用本进程的当前输入，不接纳工作进程的真值副本。"
  def remember_component_geometry(state, rows) do
    cache = Enum.reduce(rows, Map.get(state, :component_cache, %{}), fn {owner, geometry}, cache ->
      tag = component_tag(state, Map.fetch!(state.refined_owners, owner))
      Map.put(cache, owner, {tag, geometry})
    end)
    Map.put(state, :component_cache, cache)
  end

  defp component_tag(state, cells),
    do: {state.properties.digest, cells |> Enum.sort() |> Enum.map(&{&1, Map.fetch!(state.refined, &1)})}

  defp component_geometry(state, box, only) do
    # 按格坐标的确定序累加（父稿 Q5）：浮点求和与窗口代表点不随驻留的 refined 整表次序变化（M2b 按需装页）。
    cache = Map.take(Map.get(state, :component_cache, %{}), Map.keys(state.refined_owners))
    wanted = only && MapSet.new(only)
    Enum.reduce(state.refined_owners, {%{}, cache}, fn {owner, cells}, {rows, cache} ->
      selected = (wanted == nil or MapSet.member?(wanted, owner)) and
        (box == nil or Enum.any?(cells, &VoxelRegion.PropertyObservation.contains?(&1, box)))
      if selected do
        {_, inputs} = tag = component_tag(state, cells)
        geometry = case Map.get(cache, owner) do
          {^tag, geometry} -> geometry
          _ -> component_geometry(state.properties, owner, inputs, {0.0, MapSet.new(), []})
        end
        {Map.put(rows, owner, geometry), Map.put(cache, owner, {tag, geometry})}
      else
        {rows, cache}
      end
    end)
  end

  defp component_geometry(catalog, {birth, _} = owner, inputs, initial) do
    Enum.reduce(inputs, initial, fn {cell, slots}, acc ->
      Enum.reduce(slots, acc, fn
        {slot, {material, ^owner}}, {hp, cells, representatives} ->
          target = %{micro: Prefab.micro_coord(cell, slot), granularity: 2,
            incarnation: birth, owner: owner, material: material}
          representatives = case representatives do
            [{^cell, _} | tail] -> [{cell, target} | tail]
            _ -> [{cell, target} | representatives]
          end
          {hp + Damage.max_hp(Map.fetch!(catalog.materials, material), 1), MapSet.put(cells, cell), representatives}
        _, acc -> acc
      end)
    end)
  end

  def property_snapshot(state, box, geometry \\ nil) do
    macros =
      for {_, t} <- state.damage,
          t.granularity in [0, 1, 4],
          VoxelRegion.PropertyObservation.relevant?(t, box),
          do: attach_anima(state, t, %{t | seq: state.seq, request_id: 0})

    macros =
      (macros ++ owned_macro_observations(state, box) ++ anima_macro_observations(state, box))
      |> Map.new(&{Damage.key(&1), &1})
      |> Map.values()

    components = if geometry == nil, do: component_observations(state, box), else: component_rows(state, box, geometry)
    %{
      property_states:
        macros ++ components ++ attachment_observations(state, box),
      property_context: property_context(state),
      epochs: VoxelRegion.EpochChunk.flat(state.epochs, box),
      protection: state.protection.regions,
      structures: VoxelRegion.World.Structures.records(state),
      casts: Map.new(state.pending_casts, fn {cid, pending} -> {cid, pending.record} end)
    }
    |> public_properties()
    |> VoxelRegion.PropertyObservation.project(box)
  end

  # cells：只取这些宏格（nil = 全部）；提交只需 owner 或纪元变化的宏格，不再逐个物化全世界的实例宏格。
  def owned_macro_observations(state, box, cells \\ nil)
  def owned_macro_observations(%{properties: nil}, _box, _cells), do: []
  def owned_macro_observations(state, box, cells) do
    owned = if cells == nil, do: Map.keys(state.macro_owners), else: Enum.filter(cells, &Map.has_key?(state.macro_owners, &1))
    for cell <- owned,
        micro = Prefab.micro_coord(cell,0),
        box == nil or VoxelRegion.PropertyObservation.relevant?(%{micro: micro,granularity: 0},box) do
      {target,_} = target_at(micro,state)
      property_state(state,target)
    end
  end

  # 安全定位整宏格目标：跳过细化格、空气与未驻留区域。
  defp macro_target_at(state, cell) do
    if Map.has_key?(state.refined, cell) do
      {nil, state}
    else
      case cell_value(state, 0, cell) do
        {:ok, {0, _}, s} ->
          {nil, s}

        {:ok, {_m, _}, s} ->
          target_at(Prefab.micro_coord(cell, 0), s)

        {:error, _reason, s} ->
          {nil, s}
      end
    end
  end

  # 快照中窗口内偏离静息的高聚灵整宏格（μ > 1，如聚灵石）。
  defp anima_macro_observations(%{properties: nil}, _box), do: []

  defp anima_macro_observations(%{magic: %{anima: params}} = state, box) when params != nil do
    {rows, _state} =
      Enum.reduce(state.anima, {[], state}, fn {cell, _record}, {acc, s} ->
        if box == nil or VoxelRegion.PropertyObservation.contains?(cell, box) do
          case macro_target_at(s, cell) do
            {%{granularity: 0, material: m} = target, s} when m != 0 ->
              if Damage.anima_capacity(s.properties, m) > 1.0,
                do: {[property_state(s, target) | acc], s},
                else: {acc, s}

            {_, s} ->
              {acc, s}
          end
        else
          {acc, s}
        end
      end)

    rows
  end

  defp anima_macro_observations(_state, _box), do: []

  # 事务提交后的灵炁变动投影：仅对非空气整宏格且小批量（≤ 4 格）、高聚灵（μ > 1）或已有 damage 记录的格发出属性行。
  defp anima_transaction_observations(%{properties: nil}, _txn), do: []

  defp anima_transaction_observations(%{magic: %{anima: params}} = state, %{anima: delta})
       when params != nil and is_map(delta) and map_size(delta) > 0 do
    small? = map_size(delta) <= 4

    {rows, _state} =
      Enum.reduce(delta, {[], state}, fn {cell, _record}, {acc, s} ->
        case macro_target_at(s, cell) do
          {%{granularity: 0, material: m} = target, s} when m != 0 ->
            if small? or Damage.anima_capacity(s.properties, m) > 1.0 or
                 Map.has_key?(s.damage, Damage.key(target)),
               do: {[property_state(s, target) | acc], s},
               else: {acc, s}

          {_, s} ->
            {acc, s}
        end
      end)

    rows
  end

  defp anima_transaction_observations(_state, _txn), do: []

  def property_transaction(before, state, txn) do
    # 几何变化发布统一叶子汇总；删除保留提交前实际占用范围。
    changed_owners =
      if Map.get(txn, :entries, []) == [],
        do: MapSet.new(),
        else:
          MapSet.new(
            for cell <- changed_refined_cells(before, state),
                {_, {_, owner}} <-
                  Enum.to_list(Map.get(before.refined, cell, RefinedSlots.empty())) ++
                    Enum.to_list(Map.get(state.refined, cell, RefinedSlots.empty())),
                do: owner
          )

    fresh =
      if MapSet.size(changed_owners) == 0,
        do: [],
        else:
          component_observations(state, nil, changed_owners)

    removed =
      if MapSet.size(changed_owners) == 0,
        do: [],
        else:
          component_observations(before, nil, changed_owners)
          |> Enum.filter(
            &(MapSet.member?(changed_owners, &1.owner) and
                not Map.has_key?(state.instances, &1.owner))
          )
          |> Enum.map(&%{&1 | seq: state.seq, hp: 0.0, flags: 1, request_id: 0})

    # 纯属性提交由唯一目标集合产生；只有几何变化合并三种来源时才需要按身份去重。
    rows =
      if MapSet.size(changed_owners) == 0,
        do: Map.get(txn, :property_states, []),
        else:
          (removed ++ Map.get(txn, :property_states, []) ++ fresh)
          |> Map.new(&{Damage.key(&1), &1})
          |> Map.values()

    rows =
      if before.attachments == state.attachments,
        do: rows,
        else:
          (rows ++ attachment_observations(state, nil))
          |> Map.new(&{Damage.key(&1), &1})
          |> Map.values()

    # 归属或世代变了的已归属宏格：两者的每处改动都以增量随本笔事务记录（日志回放与 Replica 只按这两份增量合并），
    # 所以只看 txn 里的格，不再整表比较全世界的 macro_owners。
    changed_macros = Enum.uniq(Map.keys(Map.get(txn, :macro_owners, %{})) ++ Map.keys(Map.get(txn, :epochs, %{})))
      |> Enum.filter(fn cell -> (Map.has_key?(before.macro_owners, cell) or Map.has_key?(state.macro_owners, cell)) and
        (Map.get(before.macro_owners,cell) != Map.get(state.macro_owners,cell) or VoxelRegion.EpochChunk.get(before.epochs,cell) != VoxelRegion.EpochChunk.get(state.epochs,cell)) end)
      |> MapSet.new()
    rows =
      if MapSet.size(changed_macros) == 0 do
        rows
      else
        removed =
          owned_macro_observations(before, nil, changed_macros)
          |> Enum.map(&%{&1 | seq: state.seq, hp: 0.0, flags: 1, request_id: 0})

        fresh = owned_macro_observations(state, nil, changed_macros)
        (removed ++ rows ++ fresh) |> Map.new(&{Damage.key(&1), &1}) |> Map.values()
      end

    # 灵炁场增量投影（Hello 47 A4）：只投影提交后仍为非空气整宏格且满足筛选条件的变动格，
    # 空气格一律不发，防止〈聚〉将球内大量空气格刷进 PropertyBatch。
    anima_rows = anima_transaction_observations(state, txn)

    rows =
      if anima_rows == [],
        do: rows,
        else: (rows ++ anima_rows) |> Map.new(&{Damage.key(&1), &1}) |> Map.values()

    # 存活整宏格的灵炁三元组始终按唯一真值 state.anima 刷新，防止经 damage 携带过期值。
    rows =
      if match?(%{magic: %{anima: params}} when params != nil, state) and state.properties != nil do
        Enum.map(rows, fn
          %{granularity: 0, flags: flags} = row ->
            if Bitwise.band(flags, 1) == 0, do: attach_anima(state, row, row), else: row

          row ->
            row
        end)
      else
        rows
      end

    # 观察格 = 提交前后该叶子／附件实际占的宏格：各建一次 owner/id → 格索引（只含本批行涉及的身份），
    # 不再每行各扫一遍全世界的细化格与附件槽（行数随实例子树线性增长时会变成平方级）。
    owners = for %{granularity: 2, owner: owner} <- rows, into: MapSet.new(), do: owner
    ids = for %{granularity: 3, incarnation: id} <- rows, into: MapSet.new(), do: id
    {micro_before, micro_after} = {owner_cells(before, owners), owner_cells(state, owners)}
    {slots_before, slots_after} = {id_slots(before, ids), id_slots(state, ids)}

    rows =
      Enum.map(rows, fn
        %{granularity: 3} = row ->
          cells =
            Attachments.macros(
              Map.get(slots_before, row.incarnation, []) ++ Map.get(slots_after, row.incarnation, [])
            )

          Map.put(row, :observation_cells, cells)

        %{granularity: 2} = row ->
          cells = Map.get(micro_before, row.owner, []) ++ Map.get(micro_after, row.owner, [])
          Map.put(row, :observation_cells, Enum.uniq(cells))

        row ->
          row
      end)

    Map.merge(txn, %{property_states: rows, property_context: property_context(state)})
    |> Map.drop([:interaction, :interaction_history, :interaction_floor])
    |> public_properties()
  end

  # owner → 含其微格的宏格（与 micro_owner_cells/2 逐 owner 的结果相同，按 refined 遍历顺序）。
  defp owner_cells(state, owners) do
    if MapSet.size(owners) == 0 do
      %{}
    else
      state
      |> owner_refined(owners)
      |> Enum.reduce(%{}, fn {cell, slots}, acc ->
        slots
        |> Enum.reduce(MapSet.new(), fn {_, {_, owner}}, found ->
          if MapSet.member?(owners, owner), do: MapSet.put(found, owner), else: found
        end)
        |> Enum.reduce(acc, fn owner, acc -> Map.update(acc, owner, [cell], &[cell | &1]) end)
      end)
      |> Map.new(fn {owner, cells} -> {owner, Enum.reverse(cells)} end)
    end
  end

  # 附件 id → 槽（与 attachment_slots/2 逐 id 的结果相同）。
  defp id_slots(state, ids) do
    if MapSet.size(ids) == 0 do
      %{}
    else
      state.attachments
      |> Enum.reduce(%{}, fn {slot, {id, _}}, acc ->
        if MapSet.member?(ids, id), do: Map.update(acc, id, [slot], &[slot | &1]), else: acc
      end)
      |> Map.new(fn {id, slots} -> {id, Enum.reverse(slots)} end)
    end
  end

  # 提交前后状态同在时按完整变化宏格比较占用；广播后不再重新取样。
  def canonical_changes(%{canonical_subs: subs, replica_subs: replicas}, _after, _changed)
       when map_size(subs) == 0 and map_size(replicas) == 0, do: {:ok, []}

  def canonical_changes(before, after_state, changed) do
    started = System.monotonic_time(:microsecond)
    boxes = (Map.values(before.canonical_subs) ++ Map.values(before.replica_subs)) |> Enum.uniq()

    changes =
      changed
      |> Enum.map(fn {0, cell} -> cell end)
      |> Enum.uniq()
      |> Enum.group_by(&CollisionSource.chunk_coord/1)
      |> Enum.filter(fn {coord, _cells} -> Enum.any?(boxes, &CollisionSource.in_box?(coord, &1)) end)

    with {:ok, chunks} <- Payloads.canonical_changed_chunks(before, after_state, changes) do
      Logger.info(
        "voxel_region canonical_delta seq=#{after_state.seq} chunks=#{length(chunks)} occupancy_bytes=#{Enum.sum(Enum.map(chunks, &byte_size(&1.cells)))} capture_us=#{System.monotonic_time(:microsecond) - started}"
      )

      {:ok, chunks}
    end
  end

  @doc "比较前后接触碰撞体表（含静态与运动学），产出按 `{seq, n}` 严格升序排列的最小 `SolidOp` 增量列表。"
  def diff_contact_solids(prev, curr) when prev == curr, do: []

  def diff_contact_solids(prev, curr) do
    keys = (Map.keys(prev) ++ Map.keys(curr)) |> Enum.uniq() |> Enum.sort()

    Enum.flat_map(keys, fn {seq, n} = key ->
      case {Map.get(prev, key), Map.get(curr, key)} do
        {same, same} ->
          []

        {_, %SolidCollider{} = s} ->
          [
            %SolidOp{
              op: :set,
              seq: seq,
              n: n,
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

  @doc "按订阅窗口 `box` 投影接触碰撞体增量（扫掠 AABB 判交），保持 `{seq, n}` 严格升序且不向无关窗口广播移除。"
  def project_solid_ops([], _prev_solids, _box), do: []

  def project_solid_ops(ops, prev_solids, box) do
    Enum.flat_map(ops, fn
      %SolidOp{op: :set, seq: seq, n: n} = op ->
        cond do
          VoxelRegion.PropertyObservation.solid_in_window?(op, box) ->
            [op]

          match?(%SolidCollider{}, Map.get(prev_solids, {seq, n})) and
              VoxelRegion.PropertyObservation.solid_in_window?(Map.fetch!(prev_solids, {seq, n}), box) ->
            [%SolidOp{op: :remove, seq: seq, n: n}]

          true ->
            []
        end

      %SolidOp{op: :remove, seq: seq, n: n} = op ->
        if match?(%SolidCollider{}, Map.get(prev_solids, {seq, n})) and
             VoxelRegion.PropertyObservation.solid_in_window?(Map.fetch!(prev_solids, {seq, n}), box) do
          [op]
        else
          []
        end
    end)
  end

  def fanout_canonical(
         %{canonical_subs: subs, replica_subs: replicas} = state,
         _txn,
         _chunks,
         _keys,
         _before
       )
       when map_size(subs) == 0 and map_size(replicas) == 0 do
    %{state | published_contact_solids: Structures.stationary_contact_solids_map(state)}
  end

  def fanout_canonical(state, %{coord: _} = entry, chunks, keys, before) do
    fanout_canonical(
      state,
      Map.merge(
        %{seq: entry.seq, entries: [%{entry | coarse: []}], coarse: entry.coarse},
        Map.take(entry, [:property_states, :epochs, :anima])
      ),
      chunks,
      keys,
      before
    )
  end

  def fanout_canonical(state, transaction, chunks, keys, before) do
    transaction = property_transaction(before, state, transaction)
    prev_solids = Map.get(state, :published_contact_solids, %{})
    curr_solids = Structures.stationary_contact_solids_map(state)
    all_solid_ops = diff_contact_solids(prev_solids, curr_solids)

    Enum.each(state.canonical_subs, fn {pid, box} ->
      # 只读验收证据：真实 canonical 订阅的投影前流动帧，保留排他上界。
      if falls = Map.get(transaction, :liquid_falls) do
        {lo, hi} = box
        Logger.info(Jason.encode!(%{event: "liquid_projection", path: "canonical", stream_pid: inspect(pid),
          seq: transaction.seq, material: falls.material, box_min: Tuple.to_list(lo),
          box_max: Tuple.to_list(hi),
          source: Enum.map(falls.transfers, fn {{x,y,z},units} -> [x,y,z,units] end)}))
      end
      delta = %CanonicalDelta{
        transaction_seq: state.seq,
        transaction: VoxelRegion.PropertyObservation.project(transaction, box),
        chunks: Enum.filter(chunks, &CollisionSource.in_box?(&1.coord, box)),
        solid_ops: project_solid_ops(all_solid_ops, prev_solids, box)
      }

      send(Map.fetch!(state.canonical_feeds, pid), {:canonical_delta, delta})
    end)

    # 两种提交入口都按实际变动格提供区域集合；条目的压缩形式不决定更新范围。
    wanted =
      state.replica_subs
      |> Map.values()
      |> Enum.flat_map(&CollisionSource.regions/1)
      |> MapSet.new()

    afterimages =
      Enum.reduce(transaction.entries, %{}, fn
        %{payload: bytes}, ready ->
          {:ok, h} = Codec.decode_payload_header(bytes)
          if h.level == 0, do: Map.put(ready, h.region, bytes), else: ready

        %{coord: _}, ready ->
          ready

        %{structure: _}, ready ->
          ready
      end)

    coords = for {0, region} <- keys, MapSet.member?(wanted, region), do: region
    coords = coords |> Enum.uniq() |> Enum.sort()
    # Replica 只消费字节；需要占用投影的快照/碰撞调用方才解码。
    {regions, _} =
      Enum.map_reduce(coords, state, fn coord, s ->
        case Map.fetch(afterimages, coord) do
          {:ok, bytes} ->
            {{coord, bytes}, s}

          :error ->
            {:ok, bytes, s} = Payloads.canonical_region_bytes(s, coord)
            {{coord, bytes}, s}
        end
      end)

    Enum.each(state.replica_subs, fn {pid, box} ->
      wanted = MapSet.new(CollisionSource.regions(box))

      delta = %CanonicalDelta{
        transaction_seq: state.seq,
        transaction: VoxelRegion.PropertyObservation.project(transaction, box),
        chunks: Enum.filter(chunks, &CollisionSource.in_box?(&1.coord, box)),
        solid_ops: project_solid_ops(all_solid_ops, prev_solids, box)
      }

      send(
        pid,
        {:canonical_replica_delta, delta,
         Enum.filter(regions, &MapSet.member?(wanted, elem(&1, 0)))}
      )
    end)

    %{state | published_contact_solids: curr_solids}
  end

  def send_filtered(pid, entry, filter) do
    if message = VoxelRegion.LogProjection.message(entry, filter), do: send(pid, message)
  end

  def attachment_identity(slot, value), do: Attachments.identity(slot, value)
  def attachment_observations(%{properties: nil}, _box), do: []

  def attachment_observations(state, box) do
    state.attachments
    |> Enum.group_by(fn {_, {id, _}} -> id end)
    |> Enum.flat_map(fn {_, entries} ->
      cells = Attachments.macros(Enum.map(entries, &elem(&1, 0)))

      if box == nil or Enum.any?(cells, &VoxelRegion.PropertyObservation.contains?(&1, box)) do
        {slot, value} = Enum.min(entries)
        identity = attachment_identity(slot, value)

        [
          # 本组即该实例的全部槽：整件 HP 直接按组折算，不再逐件回扫整张附件表。
          property_state(state, identity, attachment_max_hp(state, identity, Enum.map(entries, &elem(&1, 0))))
          |> Map.put(:observation_cells, cells)
        ]
      else
        []
      end
    end)
  end
end
