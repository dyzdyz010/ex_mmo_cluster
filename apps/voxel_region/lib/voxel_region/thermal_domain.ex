defmodule VoxelRegion.ThermalDomain do
  @moduledoc """
  全局系统功能：热内核的节点表与常驻原生热域（可丢弃的派生缓存）。

  `table` 是本轮内核节点：节点键 => 已按受保护区域／气候分区过滤接触、并附默认记录等派生字段的节点（只作按键查找）。
  `order` 是同一组节点键的有序集合（`:gb_sets`，按键的 Erlang 项序），节点进出 `table` 时同步增删；它就是内核次序，
  决定内核下标与发边次序，从而决定内核里浮点求和的次序。次序按键定义而非按加入历史：本结构是可丢弃缓存，
  同一节点集无论整表重建、同一提交内增量扩域还是闲置后重建，都必须得到逐位相同的内核输入；map 的遍历次序
  不是 Erlang 承诺的契约（OTP 29 起超过 32 键的 map 遍历方向即已改变），不得用作内核次序。
  节点按整数槽位（只是身份，不表示次序）、宏格按整数编号交给 `VoxelRegion.ThermalNative` 的热域资源：接触、辐射视线
  和节点工作副本只推送变化的部分，每轮把 `order` 交给原生侧生成内核边与辐射项（次序与数值同按键遍历的
  `ThermalGeometry.contacts/1`、`ThermalRadiation.terms/4`），每步在原生侧演进与结算。

  不读取 World：分区、派生字段与记录换算由调用方以函数给出；取回的节点值由调用方写回属性记录（唯一真值）。
  """
  alias VoxelRegion.{Combustion, ThermalNative}

  defstruct native: nil, slots: %{}, keys: %{}, cells: %{}, cell_at: %{}, table: %{}, order: :gb_sets.empty(),
            inputs: %{}, derived: [],
            finite: MapSet.new(), phases: MapSet.new(), recorded: MapSet.new(), sights: %{}, tag: nil, hot: nil,
            seen: nil, pending: false, edges: 0, pairs: 0, sky: 0

  @compact_min_slots 64

  @doc "空节点表与新的原生热域资源。"
  def new, do: %__MODULE__{native: ThermalNative.domain_new()}

  @doc """
  判断热域编号表与原生槽位是否已明显稀疏（仅在 `pending == false` 的干净边界调用）。
  `domain.slots` 正常同时为域内 `table` 节点以及 1-ring 接触/视线伙伴分配槽位，因此必须按“当前仍被引用的全部槽位”
  而非仅 `map_size(table)` 判死槽，避免健康静止火源每 0.5 s 误触发整域重建。
  由于内核次序完全由 `:gb_sets` 键序决定、槽位只是瞬时身份，重建 `new/0` 可立即释放旧 `ResourceArc`
  及空洞 `Vec` 并保持后续求解逐位一致。
  """
  def sparse?(%{pending: true}, _live_cells), do: false

  def sparse?(domain, live_cells) do
    allocated_slots = map_size(domain.slots)
    allocated_cells = map_size(domain.cells)

    cells_sparse? =
      allocated_cells >= @compact_min_slots and allocated_cells > max(live_cells * 2, @compact_min_slots)

    slots_sparse? =
      if allocated_slots >= @compact_min_slots do
        referenced = referenced_slot_count(domain)
        allocated_slots > max(referenced * 2, @compact_min_slots)
      else
        false
      end

    slots_sparse? or cells_sparse?
  end

  defp referenced_slot_count(domain) do
    from_table =
      Enum.reduce(domain.table, MapSet.new(), fn {key, node}, acc ->
        acc = MapSet.put(acc, key)

        Enum.reduce(Map.get(node, :contacts, []), acc, fn {other, _g}, acc ->
          MapSet.put(acc, other)
        end)
      end)

    from_sights =
      Enum.reduce(domain.sights, from_table, fn {_cell, rows}, acc ->
        Enum.reduce(rows, acc, fn
          {key, {other, _other_cell}, _area}, acc -> acc |> MapSet.put(key) |> MapSet.put(other)
          {key, _hit, _area}, acc -> MapSet.put(acc, key)
        end)
      end)

    MapSet.size(from_sights)
  end

  @doc "热域槽位与历史宏格编号的 O(1) 可观测统计。"
  def stats(domain) do
    %{
      live_slots: map_size(domain.table),
      allocated_slots: map_size(domain.slots),
      allocated_cells: map_size(domain.cells),
      pending: domain.pending
    }
  end

  @doc """
  按本轮节点（附件并入后、边界过滤前）更新节点表、原生拓扑与节点工作副本。

  - `hint`：`{:grown, added_keys}` 表示除附件派生节点（`derived_keys`，本轮与上轮）外只有这些键可能变化
    （同一提交内增量扩域），`:full` 表示与上次整表比较；`tag` 变化（目录、环境、气候）时整表重算派生字段。
  - `bound`：`nil` 或 `fn key -> 热分区 end`，接触只保留伙伴与本节点同分区的一侧。
  - `augment`：`fn bounded_node -> {kernel_node, finite?} end`；`finite?` 的节点每轮重算派生字段。
  - `load`：`fn kernel_node -> {ThermalRecord.static/3, ThermalRecord.dynamic/4} end`，按当前记录装入。
  """
  def sync(domain, nodes, hint, derived, tag, bound, augment, load) do
    # 派生字段的标签变了：节点表整表重算；槽位与原生资源沿用，不在次序里的旧槽位不产生任何项。
    domain = if tag == domain.tag, do: domain,
      else: %{domain | table: %{}, order: :gb_sets.empty(), inputs: %{}, derived: [], finite: MapSet.new(),
                       phases: MapSet.new(), tag: tag}

    {changed, removed} =
      case hint do
        {:grown, added} when domain.table != %{} ->
          keys = Enum.uniq(added ++ derived ++ domain.derived)
          {for(key <- keys, Map.has_key?(nodes, key), Map.get(domain.inputs, key) != nodes[key], do: key),
           for(key <- domain.derived, not Map.has_key?(nodes, key), do: key)}

        _ ->
          {for({key, node} <- nodes, Map.get(domain.inputs, key) != node, do: key),
           for({key, _} <- domain.inputs, not Map.has_key?(nodes, key), do: key)}
      end

    domain = %{domain | derived: derived}

    {domain, upserts, loads} =
      Enum.reduce(changed, {domain, [], []}, fn key, {d, upserts, loads} ->
        node = Map.fetch!(nodes, key)
        bounded = bounded(key, node, bound)
        {d, slot} = slot(d, key)
        {d, contacts} = Enum.reduce(bounded.contacts, {d, []}, fn {other, g}, {d, acc} ->
          {d, other_slot} = slot(d, other)
          {d, [{other_slot, g, key < other} | acc]}
        end)
        {kernel, finite?} = augment.(bounded)
        kernel = Map.put(kernel, :slot, slot)
        {static, dynamic} = load.(kernel)
        {d, static} = native_static(d, kernel, static)
        d = %{d | table: Map.put(d.table, key, kernel), order: :gb_sets.add_element(key, d.order),
                  inputs: Map.put(d.inputs, key, node),
                  finite: if(finite?, do: MapSet.put(d.finite, key), else: MapSet.delete(d.finite, key)),
                  phases: if(elem(static, 9), do: MapSet.put(d.phases, kernel.damage_key),
                    else: MapSet.delete(d.phases, kernel.damage_key))}
        {d, [{slot, Enum.reverse(contacts)} | upserts], [{slot, static, dynamic} | loads]}
      end)

    domain = %{domain | table: Map.drop(domain.table, removed),
      order: Enum.reduce(removed, domain.order, &:gb_sets.delete_any/2), inputs: Map.drop(domain.inputs, removed),
      finite: Enum.reduce(removed, domain.finite, &MapSet.delete(&2, &1)),
      phases: Enum.reduce(removed, domain.phases, &MapSet.delete(&2, domain.table[&1].damage_key))}

    # 有限宏格的默认 HP 随数量变化：每轮按当前数量重算派生字段（接触与槽位不变；本轮刚写入的已是新值），
    # 没有待写回变化的节点按当前记录重新装入。
    refreshed = MapSet.difference(domain.finite, MapSet.new(changed))
    table = Enum.reduce(refreshed, domain.table, fn key, table ->
      {kernel, _} = augment.(bounded(key, Map.fetch!(domain.inputs, key), bound))
      Map.put(table, key, Map.put(kernel, :slot, Map.fetch!(table, key).slot))
    end)

    :ok = ThermalNative.domain_put(domain.native, upserts, Enum.map(removed, &Map.fetch!(domain.slots, &1)), [], false)
    :ok = ThermalNative.domain_load(domain.native, loads)
    :ok = ThermalNative.domain_reload(domain.native,
      for(key <- refreshed, kernel = table[key], do: {kernel.slot, elem(load.(kernel), 1)}), true)
    %{domain | table: table}
  end

  @doc "按当前记录重新装入这些节点的动态量（`[{键, ThermalRecord.dynamic/4}]`；外部事务改写或点燃之后）。"
  def reload(domain, []), do: domain

  def reload(domain, values) do
    :ok = ThermalNative.domain_reload(domain.native, for({key, dynamic} <- values, do: {domain.slots[key], dynamic}), false)
    domain
  end

  @doc "热格集合（`ThermalWork.footprints/1`）；与上次交给原生侧的集合相同时不推送。"
  def put_hot(%{hot: hot} = domain, hot), do: domain

  def put_hot(domain, hot) do
    {domain, ids} = Enum.reduce(hot, {domain, []}, fn cell, {d, ids} -> {d, id} = cell_id(d, cell); {d, [id | ids]} end)
    :ok = ThermalNative.domain_hot(domain.native, ids)
    %{domain | hot: hot}
  end

  @doc """
  一个内核步。`sources` 为 `[{宏格, 功率, 余能}]`，`powers` 为 `%{节点键 => 电功率}`，`extra` 为外部节点（接在世界节点之后），
  每个是 `{输入, 事件}`，或受限节点 `{输入, 事件, {吞吐上限 W, 温度下限 K, 温度上限 K}}`（设计 §5.3.1，不附即不限，
  全部不附时数值与引入限流前逐位相同）；`requested` 为需要步末温度的世界节点下标。返回节点表（热格集合已并入新热格）和结算：
  新热格、点燃候选、共享损失、熄灭与变化的节点都按内核次序给出节点键；`kernel` 为本次调用的内核计数
  `%{steps: 子步数, throttled_nodes: 吞吐受限节点数, clamped_nodes: 温度钳制节点数, min_scale: 最小吞吐缩放比（无缩放为 1.0）}`。
  """
  def step(domain, duration, exchange, tolerance, sources, powers, extra, extra_contacts, extra_ambient, prefix, requested) do
    {domain, sources} = Enum.map_reduce(sources, domain, fn {cell, power, remaining}, d ->
      {d, id} = cell_id(d, cell)
      {{id, power, remaining}, d}
    end) |> then(fn {sources, d} -> {d, sources} end)
    powers = for {key, power} <- powers, slot = domain.slots[key], slot != nil, do: {slot, power}

    {elapsed, supplied, environment, combustion, extra_out, hot, ignitions, losses, extinguished, changed, left, temps,
     {steps, throttled, clamped, min_scale}} =
      ThermalNative.domain_step(domain.native, duration, exchange, tolerance, Combustion.fuel_epsilon_j(), sources,
        powers, extra, extra_contacts,
        extra_ambient, prefix, requested)

    new_hot = Enum.map(hot, &domain.cell_at[&1])
    key = &Map.fetch!(domain.keys, &1)

    # 相态节点走过一步后，原实现的记录就带上了焓字段；写回之前由 recorded 代为回答（见 phase_recorded?/2）。
    {%{domain | hot: MapSet.union(domain.hot, MapSet.new(new_hot)), pending: domain.pending or changed != [],
                recorded: MapSet.union(domain.recorded, domain.phases)},
     %{elapsed: elapsed, supplied: supplied, environment: environment, combustion: combustion, extra: extra_out,
       hot: new_hot, ignitions: Enum.map(ignitions, key), losses: for({slot, before, hp} <- losses, do: {key.(slot), before, hp}),
       extinguished: Enum.map(extinguished, key), changed: Enum.map(changed, key),
       sources: for({id, rest} <- left, do: {domain.cell_at[id], rest}), temperatures: temps,
       kernel: %{steps: steps, throttled_nodes: throttled, clamped_nodes: clamped, min_scale: min_scale}}}
  end

  @doc "取回自上次取回以来变化的节点当前值 `[{键, ThermalRecord.dynamic/4 形状}]`，交调用方写回属性记录；`pending` 即是否可能有待取回的节点。"
  def flush(domain),
    do: {%{domain | pending: false, recorded: MapSet.new()},
         for({slot, dynamic} <- ThermalNative.domain_flush(domain.native), do: {domain.keys[slot], dynamic})}

  @doc "相态节点的焓是否已进入记录：记录已有焓字段，或该节点已在原生侧演进、尚待写回。"
  def phase_recorded?(domain, row, damage_key),
    do: Map.has_key?(row, :phase_energy_j) or MapSet.member?(domain.recorded, damage_key)

  @doc "节点当前值 `%{键 => 动态量}`（不改变待写回标记）。"
  def values(_domain, []), do: %{}

  def values(domain, keys) do
    keys
    |> Enum.zip(ThermalNative.domain_values(domain.native, Enum.map(keys, &domain.slots[&1])))
    |> Map.new()
  end

  @doc """
  同步辐射视线（宏格 => `[{节点键, :sky | :blocked | {伙伴键, 伙伴宏格}, 面积}]`）。只新增宏格时推送新增部分，
  宏格被丢弃（编辑、域收缩）时整体重推。
  """
  def sync_sights(domain, sights) when sights == domain.sights, do: domain

  def sync_sights(domain, sights) do
    reset? = Enum.any?(domain.sights, fn {cell, rows} -> Map.get(sights, cell) != rows end)
    cells = if reset?, do: Map.keys(sights), else: for({cell, _} <- sights, not Map.has_key?(domain.sights, cell), do: cell)

    {domain, pushed} =
      Enum.reduce(cells, {domain, []}, fn cell, {d, pushed} ->
        sights
        |> Map.fetch!(cell)
        |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})
        |> Enum.reduce({d, pushed}, fn {key, rows}, {d, pushed} ->
          {d, slot} = slot(d, key)
          # 与 ThermalRadiation.terms/4 相同：同一节点的视线按 {命中, 面积} 的项序排列，遮挡的面不换热。
          {d, rows} = rows |> Enum.sort() |> Enum.flat_map_reduce(d, fn
            {:blocked, _}, d -> {[], d}
            {:sky, area}, d -> {[{nil, area}], d}
            {{other, _cell}, area}, d -> {d, other_slot} = slot(d, other); {[{other_slot, area}], d}
          end) |> then(fn {rows, d} -> {d, rows} end)
          {d, [{slot, rows} | pushed]}
        end)
      end)

    :ok = ThermalNative.domain_put(domain.native, [], [], pushed, reset?)
    %{domain | sights: sights}
  end

  @doc "按 `order`（节点键序）重建原生内核边与辐射项；返回带边数／辐射项数的节点表和内核次序的节点列表 `[{键, 节点}]`。"
  def index(domain, emissivity) do
    ordered = for key <- :gb_sets.to_list(domain.order), do: {key, Map.fetch!(domain.table, key)}
    {edges, pairs, sky} =
      ThermalNative.domain_index(domain.native, Enum.map(ordered, fn {_, node} -> node.slot end), emissivity * 1.0)
    {%{domain | edges: edges, pairs: pairs, sky: sky}, ordered}
  end

  @doc "节点键 => 本轮内核下标（不在节点表内的键不出现）。"
  def positions(_domain, []), do: %{}

  def positions(domain, keys) do
    known = for key <- keys, slot = Map.get(domain.slots, key), slot != nil, do: {key, slot}
    found = ThermalNative.domain_positions(domain.native, Enum.map(known, &elem(&1, 1)))
    for {{key, _}, position} <- Enum.zip(known, found), position != nil, into: %{}, do: {key, position}
  end

  defp native_static(domain, kernel, {capacity, conductivity, resistance, faces, ambient, ignition, shared, macro?, phase}) do
    {cells, domain} = Enum.map_reduce(kernel.cells, domain, fn cell, d -> {d, id} = cell_id(d, cell); {id, d} end)
    {domain, macro} = if macro?, do: cell_id(domain, kernel.cell), else: {domain, nil}
    {domain, {capacity, conductivity, resistance, faces, ambient, ignition, shared, macro, cells, phase}}
  end

  defp bounded(_key, node, nil), do: node

  defp bounded(key, node, bound) do
    partition = bound.(key)
    %{node | contacts: Enum.filter(node.contacts, fn {other, _} -> bound.(other) == partition end)}
  end

  defp slot(domain, key) do
    case domain.slots do
      %{^key => slot} -> {domain, slot}
      slots -> slot = map_size(slots)
        {%{domain | slots: Map.put(slots, key, slot), keys: Map.put(domain.keys, slot, key)}, slot}
    end
  end

  defp cell_id(domain, cell) do
    case domain.cells do
      %{^cell => id} -> {domain, id}
      cells -> id = map_size(cells)
        {%{domain | cells: Map.put(cells, cell, id), cell_at: Map.put(domain.cell_at, id, cell)}, id}
    end
  end
end
