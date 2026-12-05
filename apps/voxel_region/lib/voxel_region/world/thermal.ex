defmodule VoxelRegion.World.Thermal do
  @moduledoc """
  全局系统功能：World 的热模拟编排——定时热提交、内核步、电路段、结构与身体节点、辐射视线与受保护区域边界。

  魔法 v2 切片 4c：带〈热〉且已落地的结构是内核的受限外部节点（`{Φ_cap, t_lo, t_hi}`，设计 §5.3.1），每次内核调用按
  T_port = T_ref + (E_th + 本拍已累计净热)/C_th 取节点温度，调用后的净热累加到 `thermal_run.structure_heat`，连上过导热边
  （接触边，对端是世界节点或身体组织块）的结构累计到 `thermal_run.structure_edges`（〈遇〉的首次导热边，决策稿 §11.3 #16）；
  一次提交的全部内核调用走完后（`settle_run/2`），`World.Structures.tick/4` 按 id 升序步进全部结构，热提交拍号
  `thermal.commit_tick` 加 1（Q4-9）。限流计数按调用汇总成 `voxel_thermal_throttle`（子步数相加、节点数取最大、最小缩放比取最小）。

  温度、HP、燃料等真值仍是 World 的稀疏属性记录；本模块在 World 状态上推进模拟，只经
  `VoxelRegion.World.Canonical` 读取 canonical 占用，派生工作集在 `VoxelRegion.ThermalWork`。
  一次提交完成时把待提交的记录交回 World，由 World 写日志、下发与处理几何后果。
  """
  alias VoxelRegion.{Combustion, Damage, Phase, Prefab, Protection, ThermalDomain, ThermalRecord,
    ThermalWork}
  import VoxelRegion.World.Canonical
  alias VoxelRegion.World.Clock
  alias VoxelRegion.World.{CircuitGraph, Pages, Structures}
  alias VoxelRegion.Magic.Semblance
  require Logger

  @micro VoxelRegion.Spatial.micro_resolution()
  # 热提交拍长：唯一定义在 `Magic.Structure.tick_ms/0`（设计 v2.7 R9、决策稿 Q4-9）；定时间隔与每次提交的模拟时长都取它。
  @tick_ms VoxelRegion.Magic.Structure.tick_ms()
  @tick_s @tick_ms / 1000
  # 施法留热、走火与取能损耗以有限热源落地，在一个 500 ms 热提交内放完（热源机制要求有限功率）。
  @deposit_seconds 0.5

  @doc """
  投递下一尚未完成的500ms自然步；due只在该自然步完成时推进。过期时投递一次续行，不堆积tick或扩大dt。
  装页失败由PageLoad明确保持failed，只有显式恢复后才重新投递。
  """
  def schedule(state) do
    if state.thermal_timer, do: Clock.cancel_timer(state, state.thermal_timer)
    now = Clock.monotonic(state)
    due = state.thermal_due || now + @tick_ms
    %{state | thermal_due: due, thermal_timer: Clock.send_after(state, self(), {:thermal_tick, due}, max(due - now, 0))}
  end

  @doc """
  事件唤醒（R8-05）：没有待到期节拍、也没有进行中的提交时排一拍；无热环境时不变。身体接触报告与
  `touch/2`（每笔事务，含热提交自己的事务）调用它；是否真的推进由下一拍的 `begin/1` 判定。
  """
  def wake(%{thermal: nil} = state), do: state
  def wake(%{thermal_timer: nil, thermal_run: nil} = state),
    do: if(VoxelRegion.World.PageLoad.failure(state), do: state, else: schedule(state))
  def wake(state), do: state

  @doc """
  一笔事务改写了这些属性记录（`VoxelRegion.World.Log.remember_entry/2`）：记下行键供提交末增量重判热行，并唤醒。
  """
  def touch(%{thermal: nil} = state, _rows), do: state

  def touch(state, rows), do: wake(%{state | thermal_work: ThermalWork.touched(state.thermal_work, rows, state.properties)})

  @doc """
  页装入（`page_stage`/`page_adopt`）恢复出的历史属性行：只有真正处于热/燃烧/电路候选或到期结算/转化状态的行才入
  `pending` 与唤醒调度，避免在安静世界重载仅受普通冷 HP 损伤的历史页后把该页永久钉在 `pending` 里无法退休。
  """
  def touch_loaded(%{thermal: nil} = state, _rows), do: state
  def touch_loaded(state, []), do: state

  def touch_loaded(state, rows) do
    work = state.thermal_work
    config = state.thermal.config
    catalog = state.properties

    {hot_rows, loaded_hot, burning, electric, pending, due, wake?, activate?} =
      Enum.reduce(
        rows,
        {work.hot_rows, MapSet.new(), work.burning, work.electric, work.pending, work.due, false, false},
        fn row, {hr, lh, br, el, pn, du, wk, act} ->
          key = Damage.key(row)
          hot? = hot_row?(row, config)
          burning? = Map.get(row, :burning, false)
          electric? = VoxelRegion.Circuit.candidate?(row, catalog)
          transform_due? = VoxelRegion.Transform.due?(row, catalog.materials[row.material])
          exhausted? = Combustion.exhausted?(row)
          pending? = transform_due? or exhausted? or phase_change_due?(state, row)

          hr = if hot?, do: Map.put(hr, key, ThermalWork.cells(row)), else: Map.delete(hr, key)
          lh = if hot?, do: Enum.into(ThermalWork.cells(row), lh), else: lh
          br = if br, do: (if burning?, do: Map.put(br, key, ThermalWork.cells(row)), else: Map.delete(br, key)), else: br
          el = if el && electric?, do: MapSet.put(el, key), else: el
          pn = if pn && pending?, do: MapSet.put(pn, key), else: pn
          du = if transform_due?, do: MapSet.put(du, key), else: du
          wk = wk or hot? or burning? or electric? or pending?
          act = act or hot? or burning? or exhausted?
          {hr, lh, br, el, pn, du, wk, act}
        end
      )

    # 仅并入新装入的热格足迹，绝不覆盖当前原生求解器在步中已加热但尚未 flush 的 work.hot！
    next_work = %{
      work
      | hot_rows: hot_rows,
        hot: MapSet.union(work.hot, loaded_hot),
        burning: burning,
        electric: electric,
        pending: pending,
        due: due
    }

    next_thermal =
      if activate?, do: %{state.thermal | active: true}, else: state.thermal

    next = %{state | thermal: next_thermal, thermal_work: next_work}
    if wake?, do: wake(next), else: next
  end

  defp hot_row?(row, config) do
    Map.get(row, :burning, false) or
      (Map.has_key?(row, :temperature_kelvin) and
         abs(row.temperature_kelvin - VoxelRegion.Climate.air_k(config, Damage.macro(row))) >
           config["tolerance_kelvin"])
  end

  @doc "节拍已到（World 处理 `:thermal_tick` 时调用）：不再有待到期节拍。"
  def fired(state), do: %{state | thermal_timer: nil}

  @doc """
  下一次热提交会读到的种子区域（L0 区域键；M2b 按需装页的步前检查）：热格、有限热源、当前未完成数值域与身体接触格。
  装页把每个键扩到 26 邻页，覆盖一步内的六邻扩域与视线伙伴。
  """
  def seed_keys(%{thermal: nil}), do: []

  def seed_keys(state) do
    work = state.thermal_work
    contacts = for {_, b} <- state.bodies, {_, _, cell, _} <- b.contacts, do: cell

    [MapSet.to_list(work.hot), Map.keys(state.thermal.sources), current_cells(state), contacts]
    |> Enum.concat()
    |> Enum.map(&{0, region_of(&1)})
    |> Enum.uniq()
    |> with_sight_halo(state)
    # 热提交会做几何提交（相变、热毁、转化），逐级归约读写各级粗层页：连同粗层祖页一起装（评审 A2 / F1）。
    |> VoxelRegion.World.Pages.with_ancestors()
  end

  @doc """
  当前热步、下一步与已承诺未来结算的页种子。活动继续时仅保有当前计算域与活节点足迹，不遍历只增不删的历史编号表；
  经用户批准方案 A，当前 `GeneratedStore` 不再因数据源类型全局阻退，完全由真实活动集决定驻留。
  返回值沿用 Closure 的 `{扩邻页键, 精确页键, locator身份}`，会提交几何的 L0 种子附带既有粗层祖页。
  """
  def residency_dependencies(%{thermal: nil}), do: {:ok, {[], [], []}}
  def residency_dependencies(state) do
    work = state.thermal_work
    visited = if state.thermal_run, do: state.thermal_run.visited, else: MapSet.new()
    electric_candidates = if work.electric, do: Enum.into(visited, work.electric), else: Map.keys(state.damage)

    # 电路驻留仅保有真实电动势种子或待清理电观察行，静息空蓄能石不永久钉页。
    electric_active =
      for key <- electric_candidates,
          {:ok, row} <- [Map.fetch(state.damage, key)],
          VoxelRegion.Circuit.active_row?(row, state.properties),
          do: key

    # nil 是 owner 尚未派生的待判集合，下一次真实结算仍要读取当前全部属性行。
    pending = ThermalWork.transform_keys(visited, work.pending, work.due, state.damage)
    rows = Enum.uniq(Enum.concat([pending, work.touched, electric_active]))
      |> Enum.flat_map(fn key -> case Map.fetch(state.damage, key) do {:ok, row} -> [row]; :error -> [] end end)
    burning = work.burning || for({key, row} <- state.damage, Map.get(row, :burning, false), into: %{}, do: {key, ThermalWork.cells(row)})
    bodies = for {_, body} <- state.bodies, {kind, _, cell, _} <- body.contacts, kind in [:node, :wet], do: cell
    # 结构：落点包围盒覆盖的宏格（飞行中的结构也保有未来落点）与接触格；接触格按身份保有。
    fixed = for {_, %{body: body}} <- Structures.all(state), cell <- Semblance.span(body), do: cell
    contacts = for {_, %{body: %{contact: %{target: target}}}} <- Structures.all(state), do: target
    cells = Enum.concat([work.hot, Map.keys(state.thermal.sources), bodies, fixed, held_cells(state),
      Enum.flat_map(burning, &elem(&1, 1)), Enum.flat_map(rows ++ contacts, &ThermalWork.cells/1)])
    keys = cells |> Enum.map(&{0, region_of(&1)}) |> Enum.uniq() |> with_sight_halo(state) |> Pages.with_ancestors()
    ids = Enum.flat_map(rows ++ contacts, &residency_id(state, &1)) |> Enum.uniq()
    graph = Map.get(work, :circuit)
    circuit = VoxelRegion.Circuit.seeds(state.damage, state.properties, electric_candidates) |> Enum.reject(&loose_cell?(state, &1))
    graph = if match?(%{status: :complete}, graph) and circuit == [],
      do: nil, else: graph
    {:ok, {Enum.uniq(keys ++ CircuitGraph.dependencies(graph)), [], ids}}
  end

  # 当辐射视距的两跳半径（2 * view_range_cells：主种子视线 + 视线新发现伙伴的二次视线）超过单个 L0 页宽（64 格）时，
  # 按三维切比雪夫半径把种子页向外扩展，使 Closure 的 +1 页邻域完整覆盖所有一跳与二跳视线，
  # 防止长视线穿入已退休页把持久遮挡墙误读回 baseline 空气；常规视距（<= 32 格，2*range <= 64）零额外开销。
  defp with_sight_halo(keys, %{thermal: %{config: config}}) do
    range = Map.get(config, "view_range_cells", 0)
    region_size = VoxelRegion.Spatial.region_size()

    if VoxelRegion.ThermalRadiation.enabled?(config) and is_number(range) and range * 2 > region_size do
      extra_radius = ceil(range * 2 / region_size) - 1

      expanded =
        for {0, {rx, ry, rz}} <- keys,
            dx <- -extra_radius..extra_radius,
            dy <- -extra_radius..extra_radius,
            dz <- -extra_radius..extra_radius,
            {dx, dy, dz} != {0, 0, 0},
            do: {0, {rx + dx, ry + dy, rz + dz}}

      Enum.uniq(keys ++ expanded)
    else
      keys
    end
  end

  defp with_sight_halo(keys, _state), do: keys

  # 步前准备只读进行中 run 或原生未写回值的当前计算域；已结束提交的历史几何不在下一步开始前装入。
  defp current_cells(state) do
    work = state.thermal_work
    if state.thermal_run != nil or work.domain.pending, do: active_domain_cells(work), else: []
  end

  # 驻留需求只保有当前计算域（`work.cells` ∪ 当前活表 `domain.table` 节点足迹），不遍历历史递增字典 `domain.cells`，
  # 避免远端存在热源时将已冷却离域的历史格永久钉在内存中。
  defp held_cells(state), do: if(continues?(state), do: active_domain_cells(state.thermal_work), else: current_cells(state))

  defp active_domain_cells(work) do
    table = Map.get(work.domain, :table, %{})

    live_cells =
      if map_size(table) > 0 do
        for {_, node} <- table, cell <- Map.get(node, :cells, [node.cell]), do: cell
      else
        if Map.get(work.domain, :pending, false),
          do: Map.keys(Map.get(work.domain, :cells, %{})),
          else: []
      end

    Enum.concat(work.cells, live_cells)
  end

  # 下一次定时提交是否会真正开始（`begin/1` 的唯一判定）：热活动、运行中的结构、身体接触，或自上次零功率提交后有新事务的
  # 电路种子。结构存在即推进：它们按热提交拍号出账（设计 §5.8）。
  defp continues?(state) do
    state.thermal.active or Structures.all(state) != %{} or state.bodies != %{} or
      (state.thermal_quiet_seq != state.seq and circuit_seeds(state, []) != [])
  end

  defp residency_id(_state, %{granularity: 2, owner: owner}) when owner != {0, 0}, do: [owner]
  defp residency_id(state, %{granularity: g, incarnation: aid}) when g in [3, 4],
    do: if(Map.has_key?(Map.get(state, :attachment_owners, %{}), aid), do: [{:aid, aid}], else: [])
  defp residency_id(_state, %{owner: owner}) when owner != {0, 0}, do: [owner]
  defp residency_id(_state, _target), do: []

  @doc """
  Residency 已证明页无活动／读取需求并退休 canonical 后，释放这些页的最后派生热引用。
  未写回原生值或进行中的步由依赖投影保留；仍存活域的 seen 只裁剪到它实际读取的记录，不清空变更比较基线。
  """
  def release_residency(%{thermal: nil} = state, _keys), do: state
  def release_residency(state, keys) do
    regions = for {0, region} <- keys, into: MapSet.new(), do: region
    if MapSet.size(regions) == 0 do
      state
    else
      work = state.thermal_work
      retired? = &MapSet.member?(regions, region_of(&1))
      affected = Enum.any?(work.cells, retired?) or Enum.any?(Map.keys(Map.get(work.domain, :cells, %{})), retired?)
      if affected and state.thermal_run == nil and not work.domain.pending do
        # 整域已无数值欠账，可丢派生域；活动前沿与增量待判集合保持原 owner 的值。
        fresh = ThermalWork.new()
        work = Map.merge(fresh, Map.take(work, [:hot, :hot_rows, :touched, :burning, :pending, :due, :electric, :circuit]))
        %{state | thermal_work: work}
      else
        cells = for {cell, _} <- work.geometry, retired?.(cell), do: cell
        work = ThermalWork.drop(work, cells, state.thermal.config["view_range_cells"])
        domain = work.domain
        seen = case domain.seen do
          nil -> nil
          {damage, liquid} ->
            row_keys = for {_, node} <- domain.table, do: node.damage_key
            finite_cells = for {key, node} <- domain.table, MapSet.member?(domain.finite, key), do: node.cell
            {Map.take(damage, row_keys), Map.take(liquid, finite_cells)}
        end
        %{state | thermal_work: %{work | domain: %{domain | seen: seen}}}
      end
    end
  end

  @doc "休眠：这一拍没有需要推进的状态，不再排下一拍，直到 `wake/1`。"
  def rest(state), do: %{state | thermal_due: nil}

  @doc "占用编辑只让受影响宏格的派生热几何与视线失效；无热环境时工作集恒为空。"
  def drop_geometry(%{thermal: nil} = state, _cells), do: state

  def drop_geometry(state, cells),
    do: %{state | thermal_work:
      ThermalWork.drop(state.thermal_work, cells, state.thermal.config["view_range_cells"])}

  @doc """
  按当前属性记录重建派生热工作集，并据此置热活动标志。工作集不写日志；缓存只含身份、材质与暴露面，
  数值批次读取当前权威记录。也是气候变化的通知点（`VoxelRegion.Climate` 契约 2）：偏离新环境的记录格即热种子，
  冷启动时资产气候区与存档时不同也走这里。
  """
  def rebuild_work(%{thermal: nil} = state),
    do: %{state | thermal_work: ThermalWork.new()}

  def rebuild_work(state) do
    rows = ThermalWork.hot_rows(state.damage, state.thermal.config)
    hot = ThermalWork.footprints(rows)
    materials = state.properties.materials

    # 直接按结算与转化同一套谓词派生真实待判集合，消除 `pending = nil` 在安静世界全量钉页的阻退。
    {pending, due} =
      Enum.reduce(state.damage, {MapSet.new(), MapSet.new()}, fn {key, row}, {pending, due} ->
        transform_due? = VoxelRegion.Transform.due?(row, materials[row.material])
        pending? = transform_due? or Combustion.exhausted?(row) or phase_change_due?(state, row)

        {
          if(pending?, do: MapSet.put(pending, key), else: pending),
          if(transform_due?, do: MapSet.put(due, key), else: due)
        }
      end)

    active =
      state.thermal.active or MapSet.size(hot) > 0 or
        Enum.any?(state.damage, fn {_, t} -> Combustion.exhausted?(t) end)

    electric = ThermalWork.electric(Map.keys(state.damage), state.damage, state.properties)

    %{
      state
      | thermal: %{state.thermal | active: active},
        thermal_work: %{
          ThermalWork.new()
          | hot: hot,
            hot_rows: rows,
            pending: pending,
            due: due,
            electric: electric
        }
    }
  end

  defp phase_change_due?(state, row) do
    if phase_target?(state, row) do
      cap = liquid_capacity(state)
      q = Map.get(state.liquid_units, Damage.macro(row), cap)
      materials = state.properties.materials
      e = Phase.energy(row, q / cap, materials[row.material], ambient_at(state, Damage.macro(row)))
      Phase.material(row.material, e, q / cap, materials) != row.material
    else
      false
    end
  end

  @doc """
  开始一次 0.5 模拟秒的定时提交：先移除 2.5 s 未更新的身体接触；无热活动、结构、身体接触，且电路要么没有种子、
  要么自上次零功率提交以来没有新事务（`thermal_quiet_seq`）时不开提交（`thermal_run` 仍为 nil）。
  电路种子（有储能的蓄能石、带温度记录的热电石）本身不推进：零功率网络的解只随事务（开关、编辑、温度写回）变化。
  scheduled_due只由到期事件传入；既有显式强制提交省略它，同一内核推进但不消费未来定时事件。
  """
  def begin(state, scheduled_due \\ nil) do
    now = scheduled_due || Clock.monotonic(state)
    bodies = Enum.reduce(state.bodies, state.bodies, fn {cid, body}, bodies ->
      if now - body.at > 2_500, do: detach_body(bodies, cid), else: bodies
    end)
    state = %{state | bodies: bodies}

    if continues?(state) do
      run = %{ref: make_ref(), scheduled_due: scheduled_due, damage: state.damage, visited: MapSet.new(),
        remaining: @tick_s, segment: nil, seq: state.seq, busy_us: 0, steps: 0, structure_heat: %{}, structure_edges: %{},
        kernel: nil, started: System.monotonic_time(:microsecond), powered: false, disturbed: false}
      # 燃烧行在提交之间可被工具、放置等事务改写（已由 touch 并入）或删除：首轮按当前记录过滤。
      work = state.thermal_work
      %{state | thermal_run: run, thermal_work: %{work | builds: 0, burning: ThermalWork.live_burning(work.burning, state.damage)}}
    else
      # 不推进时也把此后改写的行并入热行判定并按实际到期谓词收缩 pending，改写键与普通冷 HP 行不随休眠期滞留钉页。
      work = state.thermal_work
      materials = state.properties.materials

      pending =
        if work.pending do
          for key <- work.pending,
              {:ok, row} <- [Map.fetch(state.damage, key)],
              VoxelRegion.Transform.due?(row, materials[row.material]) or
                Combustion.exhausted?(row) or phase_change_due?(state, row),
              into: MapSet.new(),
              do: key
        else
          nil
        end

      %{
        state
        | thermal_work: %{
            work
            | hot_rows: ThermalWork.rehot(work.hot_rows, work.touched, state.damage, state.thermal.config),
              touched: MapSet.new(),
              pending: pending
          }
      }
    end
  end

  @doc """
  推进进行中的提交：纯热段一个内核步，电路段一整段。未完成时 `{:more, state}`；0.5 模拟秒走完时
  `{:done, state, commit}`，`commit` 是本次提交的属性记录、归零记录、相变数量与随同事务的附加字段（`extra`），由 World 写成一笔事务；
  `commit.quiet` 表示本次提交的电路全程零功率、步间没有其他事务且没有改写任何记录。
  """
  def tick(state) do
    started = System.monotonic_time(:microsecond)
    run = state.thermal_run
    # 步间已有其他事务提交：燃烧行可能被改写，本步重新扫描；本次提交不能据段首的电路解判定零功率。
    {state, run} = if state.seq != run.seq,
      do: {%{state | thermal_work: %{state.thermal_work |
        burning: ThermalWork.live_burning(state.thermal_work.burning, state.damage)}}, %{run | disturbed: true}},
      else: {state, run}
    case advance_run(state, run) do
      {:needs_pages, keys, state} ->
        run = %{run | busy_us: run.busy_us + System.monotonic_time(:microsecond) - started}
        {:needs_pages, keys, %{state | thermal_run: run}}

      {state, run} -> finish_tick(state, run, started)
    end
  end

  defp finish_tick(state, run, started) do
    # 电路段与点燃可直接产生属性行；返回消息循环前，让同一页索引反映这些 canonical 写入。
    state = Pages.index_live_damage(state, run.visited)
    # 结构净热、导热边与内核计数在 `thermal_step/3` 里随 state.thermal_run 累计（本函数的 run 是步前取出的副本）。
    run = %{run | seq: state.seq, steps: run.steps + 1, structure_heat: state.thermal_run.structure_heat,
      structure_edges: state.thermal_run.structure_edges, kernel: state.thermal_run.kernel,
      busy_us: run.busy_us + System.monotonic_time(:microsecond) - started}

    if run.remaining < 1.0e-12 do
      # 显式强制步与到期步共用内核；只有到期步完成才消费相应墙钟事件。
      state = if run.scheduled_due, do: %{state | thermal_due: run.scheduled_due + @tick_ms}, else: state
      {state, commit} = settle_run(%{state | thermal_run: nil}, run)
      {:done, state, commit}
    else
      {:more, %{state | thermal_run: run}}
    end
  end

  # 纯热段每条消息只推进一个内核步；电路段按段起点求解的功率整段连续执行。
  defp advance_run(state, %{segment: nil} = run) do
    case circuit_seeds(state, run.visited) do
      [] ->
        state = case Map.get(state.thermal_work, :circuit) do
          %{status: :complete} -> put_in(state.thermal_work.circuit, nil)
          %{status: :preparing, seq: seq} when seq != state.seq -> put_in(state.thermal_work.circuit, nil)
          _ -> state
        end
        advance_run(state, %{run | segment: run.remaining})

      _seeds ->
        # 图完整前不求解或消费时间；先flush使电导温度与唯一属性记录一致，缺页续行保留该后继。
        state = flush(state)
        case prepare_circuit(state, run.visited) do
          {:needs_pages, keys, state} -> {:needs_pages, keys, state}
          {:ready, graph, state} ->
            {state, visited, duration, powered} = circuit_segment(state, graph, run.remaining, run.visited)
            {seen(state), %{run | visited: visited, remaining: run.remaining - duration, powered: run.powered or powered}}
        end
    end
  end

  defp advance_run(state, %{segment: left} = run) do
    {state, changed, done} = thermal_step(state, left, %{})
    run = %{run | visited: MapSet.union(run.visited, changed), segment: left - done}

    if left - done < 1.0e-12 do
      # 无电路时本段用完整次提交的剩余时间。
      candidates = electric_candidates(state, run.visited)
      {damage, visited} = electric_rows(state.damage, run.visited, %{}, candidates)
      {damage, visited} = source_rows(state, damage, visited, %{}, candidates)
      {seen(%{state | damage: damage}), %{run | visited: visited, segment: nil, remaining: 0.0}}
    else
      {state, run}
    end
  end

  # 提交末尾：按当前真值收缩热域、燃尽行归零，挑出与提交开始时不同的记录。
  defp settle_run(state, run) do
    stepped = System.monotonic_time(:microsecond)
    state = flush(state)
    visited = run.visited
    # 同一提交内只扩张热域，避免容差边缘反复删添接触；批末按当前真值收缩。只重判上次的热行、本次提交改写的行
    # 与其他事务改写过的行（R8-05），其余记录自上次判定以来未变。
    hot_rows = ThermalWork.rehot(state.thermal_work.hot_rows, MapSet.union(state.thermal_work.touched, visited),
      state.damage, state.thermal.config)
    hot = ThermalWork.footprints(hot_rows)
    state = %{state | thermal_work: %{state.thermal_work | hot: hot, hot_rows: hot_rows, touched: MapSet.new()},
      thermal: %{state.thermal | active: map_size(state.thermal.sources) > 0 or MapSet.size(hot) > 0}}
    # 耗尽、相变与转化只重判上次结算后改写过的行（事务改写 + 本次提交改写，R8-05）：其余行与上次判定时相同，
    # 上次已耗尽的行已归零（重判不改变什么），上次的相变已由相变事务换掉材料；尚未派生（nil）时全量。
    # 同一键集交给耗尽、相变与提交后的转化：耗尽归零只新增部件池行（粒度 2/3，HP 0），既非相变目标也不会转化。
    damage = state.damage
    settled = ThermalWork.settle_keys(state.thermal_work.pending, visited, damage)
    # 同一部件的多条耗尽行折成一条池行时末行定代表微格：按行键序处理（只排耗尽行），不取 settled 集合的遍历次序。
    exhausted = for(key <- settled, {:ok, row} <- [Map.fetch(damage, key)], Combustion.exhausted?(row), do: row)
      |> Enum.sort_by(&Damage.key/1)
    # 燃料耗尽表示材料被消耗，不保留可重新采掘的整块木材。
    # 微格／附件沿已有最低层整件完整度语义归零，其余未燃料量记入移除账。
    {state, visited} = Enum.reduce(exhausted, {state, visited}, fn row, {s, keys} ->
      if Combustion.exhausted?(row) do
        granularity = case row.granularity do
          1 -> 2
          4 -> 3
          g -> g
        end
        target = property_state(s, %{row | granularity: granularity}
          |> Map.take([:micro, :granularity, :incarnation, :owner, :material]))
        key = Damage.key(target)
        {%{s | damage: Map.put(s.damage, key, %{target | hp: 0.0})}, MapSet.put(keys, key)}
      else
        {s, keys}
      end
    end)
    work = state.thermal_work
    scanned = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_thermal_sim steps_us=#{run.busy_us} scan_us=#{scanned - stepped} damage_rows=#{map_size(state.damage)} simulated_s=#{@tick_s} max_step_ms=50 elapsed_us=#{run.busy_us + System.monotonic_time(:microsecond) - stepped} wall_us=#{System.monotonic_time(:microsecond) - run.started} kernel_steps=#{run.steps} hot=#{MapSet.size(work.hot)} candidates=#{MapSet.size(work.cells)} geometry_builds=#{work.builds}"
    )

    # 步间编辑可能已删除记录；已被编辑改写的记录按当前值随本事务再发一次。
    rows =
      for key <- visited,
          {:ok, t} <- [Map.fetch(state.damage, key)],
          Map.get(run.damage, key) != t,
          do: %{t | seq: state.seq + 1, request_id: 0}

    phase_changes = for key <- settled, {:ok, t} <- [Map.fetch(state.damage, key)], phase_target?(state,t),
      q=Map.get(state.liquid_units,Damage.macro(t),liquid_capacity(state)),
      e=Phase.energy(t,q/liquid_capacity(state),state.properties.materials[t.material],ambient_at(state,Damage.macro(t))),
      Phase.material(t.material,e,q/liquid_capacity(state),state.properties.materials)!=t.material,
      into: %{}, do: {Damage.macro(t),q}

    # 电路候选按当前记录收缩（并入本次改写的行）；待判键从此重新累计。
    work = state.thermal_work
    work = %{work | pending: MapSet.new(),
      electric: ThermalWork.electric(Enum.into(visited, work.electric), state.damage, state.properties)}

    # 提交末 `flush/1` 已写回全部原生值（`domain.pending == false`）：若热域槽位或历史编号明显稀疏，
    # 立即重建紧致热域释放旧 Rust `ResourceArc` 与空洞 `Vec`；按键序不变量保证后续求解逐位一致。
    work =
      if ThermalDomain.sparse?(work.domain, MapSet.size(work.cells)) do
        fresh = ThermalWork.new()
        Map.merge(fresh, Map.take(work, [:hot, :hot_rows, :touched, :burning, :pending, :due, :electric, :circuit, :builds]))
      else
        work
      end

    state = %{state | thermal_work: work}

    # 零功率、步间无其他事务、本次没有改写任何记录：下一次求解的输入与本次相同，电路不再自行推进。
    # `settled`：交给提交后的转化重判的行键。
    quiet = not run.powered and not run.disturbed and rows == [] and phase_changes == %{}
    state = if quiet, do: put_in(state.thermal_work.circuit, nil), else: state
    # 结构步进（设计 §5.3 第 1–13 步）：本次提交即热提交拍 tick；沉积请求作为有限热源随同一笔事务提交。
    # 拍号只在有结构时推进（拍号的唯一读者是结构；没有结构的世界热状态与引入结构前逐位相同）。
    tick = Structures.commit_tick(state) + 1
    log_throttle(tick, run.kernel)
    {state, extra} = Structures.tick(state, tick, run.structure_heat, run.structure_edges)
    state = if Structures.all(state) != %{} or extra != %{},
      do: %{state | thermal: Map.put(state.thermal, :commit_tick, tick)}, else: state
    {state, %{rows: rows, phase_changes: phase_changes, settled: settled,
      quiet: quiet,
      dead: Enum.filter(rows, &(&1.hp == 0.0 and not phase_target?(state, &1))),
      extra: extra,
      busy_us: run.busy_us + System.monotonic_time(:microsecond) - stepped, started: run.started, steps: run.steps}}
  end

  # 限流计数（决策稿 4b 留给 4c）：一次提交的各次内核调用汇总，只在有受限节点参与时记一行。
  defp log_throttle(_tick, nil), do: :ok

  defp log_throttle(tick, kernel) do
    Logger.info(
      "voxel_thermal_throttle tick=#{tick} throttled_nodes=#{kernel.throttled_nodes} clamped_nodes=#{kernel.clamped_nodes} " <>
        "min_scale=#{kernel.min_scale} kernel_steps=#{kernel.steps} calls=#{kernel.calls}"
    )
  end

  # 一个电路段：按段起点求解功率，段内内核步连续执行，段末写入发光与电源观察行；另返回本段是否有非零功率。
  @doc "准备当前自然段的真实可达电路图；装页或并发提交不消费原remaining/due，旧seq图只作为可丢派生输入退休。"
  def prepare_circuit(state, visited \\ MapSet.new()) do
    previous = Map.get(state.thermal_work, :circuit)
    graph = case previous do
      %{status: :preparing, seq: seq} = graph when seq == state.seq -> graph
      _ ->
        CircuitGraph.new(state.seq, circuit_seeds(state, visited),
          CircuitGraph.protection_domain(state.protection), previous)
    end
    case CircuitGraph.advance(state, graph) do
      {:needs_pages, keys, graph, state} ->
        Logger.info("voxel_circuit_prepare status=page_io seq=#{graph.seq} read_pages=#{MapSet.size(graph.keys)} required_pages=#{length(keys)}")
        {:needs_pages, keys, put_in(state.thermal_work.circuit, graph)}
      {:ready, graph, state} -> {:ready, graph, put_in(state.thermal_work.circuit, graph)}
    end
  end

  defp circuit_segment(state, graph, remaining, visited) do
    input = VoxelRegion.Circuit.prepare(graph.slots, state.damage, state.properties, remaining,
      state.thermal.config, graph.domain)
    plan = VoxelRegion.Circuit.plan(input, graph.hosts, graph.contacts)
    state = put_in(state.thermal_work.circuit, CircuitGraph.completed(graph))
    {state, visited} = thermal_steps(state, plan.duration, visited, plan.powers)
    # 本段新热行先由原生工作副本交回属性真值，再给同一行投影本段电观察。
    state = flush(state, :circuit_segment)
    candidates = electric_candidates(state, visited)
    {damage, visited} = electric_rows(state.damage, visited, plan.electric, candidates)
    {damage, visited} = source_rows(state, damage, visited, plan.sources, candidates)

    # 佩尔捷两键在 R8-09 片 1 引入；之前已累计热电做功的世界升级后它们从 0 起算、不补造历史值，
    # 所以“吸热 − 放热 = 热电做功”只对键引入之后的增量成立（基线 = 引入时的热电做功）。
    thermal =
      state.thermal
      |> Map.update(:circuit_supplied_j, plan.supplied_j, &(&1 + plan.supplied_j))
      |> Map.update(:circuit_charged_j, plan.charged_j, &(&1 + plan.charged_j))
      |> Map.update(:circuit_thermoelectric_j, plan.thermoelectric_j, &(&1 + plan.thermoelectric_j))
      |> Map.update(:circuit_peltier_absorbed_j, plan.peltier_absorbed_j, &(&1 + plan.peltier_absorbed_j))
      |> Map.update(:circuit_peltier_released_j, plan.peltier_released_j, &(&1 + plan.peltier_released_j))
      |> Map.update(:circuit_light_j, plan.light_j, &(&1 + plan.light_j))

    Logger.info(
      "voxel_circuit simulated_s=#{plan.duration} nodes=#{plan.nodes} edges=#{plan.edges} solve_us=#{plan.elapsed_us} supplied_j=#{plan.supplied_j} charged_j=#{plan.charged_j} thermoelectric_j=#{plan.thermoelectric_j} peltier_absorbed_j=#{plan.peltier_absorbed_j} peltier_released_j=#{plan.peltier_released_j} light_j=#{plan.light_j} luminous=#{map_size(plan.electric)} sources=#{map_size(plan.sources)} idle_networks=#{plan.idle_networks} idle_w=#{plan.idle_w}"
    )

    {%{state | damage: damage, thermal: thermal}, visited, plan.duration, plan.powers != %{}}
  end

  # 全局系统功能（R8-04 增量 3）：蓄能石的储能 `stored_j` 是格属性行上的真值；本段求解的电动势与带号电流
  # （蓄能石、热电石）是派生观察，写在同一行上随属性下发。新放置的蓄能石没有行，按需建默认行；离开所有已求解
  # 网络的行去掉两个观察字段，储能保留。值不变的记录不进提交。
  defp source_rows(state, damage, visited, sources, candidates) do
    lit =
      for {_key, view} <- sources, into: %{} do
        target = view.target
        key = Damage.key(target)
        row = Map.get_lazy(damage, key, fn -> property_state(%{state | damage: damage}, target) end)
        battery = VoxelRegion.Circuit.battery?(state.properties.materials[target.material])
        fields = %{source_emf_v: view.emf_v, source_current_a: view.current_a}
        fields = if battery, do: Map.put(fields, :stored_j, view.stored_j), else: fields
        {key, Map.merge(row, fields)}
      end

    stale = for key <- candidates, %{source_emf_v: _} = row <- [Map.get(damage, key)], not Map.has_key?(lit, key), into: %{},
      do: {key, Map.drop(row, [:source_emf_v, :source_current_a])}

    Enum.reduce(Map.merge(stale, lit), {damage, visited}, fn {key, row}, {d, v} ->
      if Map.get(d, key) == row, do: {d, v}, else: {Map.put(d, key, row), MapSet.put(v, key)}
    end)
  end

  # 全局系统功能：发光导体（目录 λ > 0）本段求解的电功率与穿过电流是派生观察，写在已有温度记录上随属性下发；
  # 不再通电的记录去掉这两个字段。值不变的记录不进提交（提交只发与提交前不同的记录）。
  defp electric_rows(damage, visited, electric, candidates) do
    lit =
      for {_key, {target, w, a}} <- electric, key <- [Damage.key(target)],
          %{temperature_kelvin: _} <- [Map.get(damage, key)], into: %{},
          do: {key, %{electric_w: w, current_a: a}}

    stale = for key <- candidates, %{electric_w: _} <- [Map.get(damage, key)], not Map.has_key?(lit, key), into: %{},
      do: {key, nil}

    Enum.reduce(Map.merge(stale, lit), {damage, visited}, fn
      {key, nil}, {d, v} -> {Map.update!(d, key, &Map.drop(&1, [:electric_w, :current_a])), MapSet.put(v, key)}
      {key, fields}, {d, v} -> {Map.update!(d, key, &Map.merge(&1, fields)), MapSet.put(v, key)}
    end)
  end

  # D6：散体格（带数量记录）不导电——不是种子、不是线端宿主、不参与实体接触。
  # 只在电路候选与本次提交改写过的行（`visited`）里判定（R8-05）：候选之外的行不是种子。
  defp circuit_seeds(state, visited),
    do: Enum.reject(VoxelRegion.Circuit.seeds(state.damage, state.properties, electric_candidates(state, visited)),
      &loose_cell?(state, &1))

  # 可能带电观察字段或是种子的行键：上次结算后的候选、此后事务改写（touch 已并入）与本次提交改写过的行。
  defp electric_candidates(state, visited), do: Enum.into(visited, state.thermal_work.electric)

  defp thermal_steps(state, remaining, visited, _powers) when remaining < 1.0e-12,
    do: {state, visited}

  defp thermal_steps(state, remaining, visited, powers) do
    {state, changed, done} = thermal_step(state, remaining, powers)
    thermal_steps(state, remaining - done, MapSet.union(visited, changed), powers)
  end

  defp thermal_step(state, duration, powers) do
    started = System.monotonic_time(:microsecond)
    config = state.thermal.config
    state = refresh_native(state)

    # 已落地的热结构的接触候选宏格（包围盒覆盖或贴面）与热源同为热种子；身体接触的世界格同为热种子（plan 只读键）。
    structures = Structures.heat_nodes(state)
    contacts = for {_, %{body: body}} <- structures, cell <- Semblance.span(body), into: %{}, do: {cell, nil}
    contacts = for {_, b} <- state.bodies, {kind, _key, cell, _g} <- b.contacts, kind in [:node, :wet], into: contacts,
      do: {cell, nil}
    plan = ThermalWork.plan(state.thermal_work, Map.merge(contacts, state.thermal.sources), powers, state.damage)
    neighborhood_done = System.monotonic_time(:microsecond)

    {geometry, state} = Enum.reduce(plan.missing, {plan.geometry, state}, &thermal_cell/2)

    {plan, geometry, state} =
      if VoxelRegion.ThermalRadiation.enabled?(config),
        do: sight_domain(state, plan, geometry),
        else: {plan, geometry, state}

    geometry_done = System.monotonic_time(:microsecond)

    {work, rebuild?} = ThermalWork.refresh(state.thermal_work, plan, geometry, attachments_touching(state, plan.cells))
    refreshed = System.monotonic_time(:microsecond)

    {work, state} =
      if rebuild? do
        {samples, state} = thermal_samples(state,
          VoxelRegion.ThermalAttachments.points(work.thermal_slots, state.properties), %{})
        {nodes, attachment_graph} = VoxelRegion.ThermalAttachments.add(
          work.solid_nodes, work.thermal_slots, state.properties, samples, work.attachment_graph)

        # 增量扩域只新增本次扩张宏格的节点（附件派生节点另行比较）；整域重算时与上次节点表整表比较。
        hint = if plan.grown, do: {:grown, for(cell <- plan.grown, {key, _} <- Map.fetch!(geometry, cell), do: key)},
          else: :full
        derived = attachment_graph |> elem(1) |> Map.keys()
        # 默认记录只由目录、环境和实占用派生；已有属性在装入原生热域时读取。
        # 派生字段按目录与环境标签缓存；相态宏格的默认 HP 随有限数量变化，每次重算。
        defaults = %{state | damage: %{}}
        tag = {state.properties.digest, config["ambient_kelvin"], config["climate_zones"]}
        bound = if thermal_bounded?(state), do: &node_holder(state, &1)

        augment = fn n ->
          {Map.merge(n, %{damage_key: Damage.key(n.target), cell: Damage.macro(n.target),
                          cells: ThermalWork.cells(n.target), default: property_state(defaults, n.target),
                          ignition: if(Combustion.combustible?(n.material),
                            do: n.material["ignition_kelvin"] * 1.0, else: nil)}),
           finite_target?(state, n.target)}
        end

        domain = ThermalDomain.sync(work.domain, nodes, hint, derived, tag, bound, augment, &record(state, &1))
        {%{work | domain: domain, attachment_graph: attachment_graph}, state}
      else
        {work, state}
      end

    rebuilt = System.monotonic_time(:microsecond)
    # 视线只随扩域或编辑变化；节点表或视线变了才重建原生内核边与辐射项。
    domain = ThermalDomain.sync_sights(work.domain, work.sights)

    work =
      if rebuild? or domain.sights != work.domain.sights,
        do: %{work | domain: domain} |> reindex(config),
        else: work

    ordered = work.ordered
    nodes_done = System.monotonic_time(:microsecond)

    sources =
      Map.filter(state.thermal.sources, fn {cell, source} ->
        Enum.any?(Map.get(geometry, cell, []), fn {_, n} ->
          same_target?(source.target, n.target) and source.remaining_j > 0
        end)
      end)

    # 外部节点接在世界节点之后（结构在前、身体在后），接触边与辐射项按同一下标追加；结果按世界节点数切分。
    count = length(ordered)
    heat = state.thermal_run.structure_heat
    {extra, edges, radiation} = structure_terms(state, structures, heat, ordered, count, {[], []})
    bodies = Enum.sort(state.bodies)
    # 身体接触的世界节点下标按键向热域查询（通常为空）。
    positions = ThermalDomain.positions(work.domain,
      for({_, b} <- bodies, key <- [b.sole | for({kind, key, _, _} <- b.contacts, kind in [:node, :wet], do: key)],
        key != nil, do: key))
    structure_index = structures |> Enum.with_index(count) |> Map.new(fn {{id, _}, i} -> {id, i} end)
    {body_nodes, body_edges} = body_terms(bodies, positions, structure_index, count + length(structures))
    requested = Enum.uniq(for {j, _i, _g} <- body_edges, j < count, do: j)
    # 逐节点环境温度：结构按落点所在宏格，身体两节点（暴露面积 0、恒为种子）取全局值不影响数值。
    ambient =
      Enum.map(structures, fn {_, %{body: body}} -> ambient_at(state, Semblance.macro(body.rest)) * 1.0 end) ++
      Enum.flat_map(bodies, fn _ -> [config["ambient_kelvin"] * 1.0, config["ambient_kelvin"] * 1.0] end)

    prepared = System.monotonic_time(:microsecond)

    # 魔法 v3 速率耦合（combustion_chem）：步前按 k_eff 重载受调制燃烧格（或恢复已不再受调制格）的燃烧功率
    # （remaining_fuel_j 原封不动，总化学能严格守恒）；不在步后调用 reload，避免清除原生侧 dirty 标记导致 flush 漏写！
    rate_mods = Structures.rate_modifiers(state)
    prev_modulated = Map.get(work, :rate_modulated, MapSet.new())
    {domain, modulated_keys} = apply_combustion_rate(work.domain, state, rate_mods, prev_modulated)

    # 世界节点在原生热域里组装、演进并结算；结构与身体的接触追加其后，结构辐射项排在世界辐射项之前。
    {domain, step} =
      ThermalDomain.step(domain, duration, config["environment_w_per_m2_k"] * 1.0,
        config["tolerance_kelvin"] * 1.0,
        for({cell, source} <- sources, do: {cell, source.power_w * 1.0, source.remaining_j * 1.0}),
        powers, extra ++ body_nodes, edges ++ body_edges, ambient, radiation, requested)

    work = %{work | domain: domain} |> Map.put(:rate_modulated, modulated_keys)
    calculated = System.monotonic_time(:microsecond)
    done = step.elapsed
    {structure_result, body_result} = Enum.split(step.extra, length(structures))
    sources = for {cell, rest} <- step.sources, into: %{}, do: {cell, %{Map.fetch!(sources, cell) | remaining_j: rest}}

    # 共享完整度损失按内核次序累计到部件／附件池（同原结算的算式与次序），在部件记录上扣减。
    losses = Enum.reduce(step.losses, %{}, fn {key, before, hp}, losses ->
      micro = work.domain.table[key].target
      pool = if micro.granularity == 4, do: {3, micro.incarnation}, else: {2, micro.owner}
      Map.update(losses, pool, {micro, before - hp}, fn {row, loss} -> {row, loss + before - hp} end)
    end)

    changes =
      for {{granularity, _}, {micro, loss}} <- losses do
        target =
          property_state(state, %{
            Map.take(micro, [:micro, :granularity, :incarnation, :owner, :material])
            | granularity: granularity
          })

        target = %{target | hp: max(0.0, target.hp - loss)}
        {Damage.key(target), target}
      end

    damage = Map.merge(state.damage, Map.new(changes))
    settled = System.monotonic_time(:microsecond)
    {state, work, propagated, fresh} = ignite_heated_materials(%{state | damage: damage}, work, step.ignitions)
    damage = state.damage
    ignited = System.monotonic_time(:microsecond)
    changes = changes ++ propagated
    record_key = &Map.fetch!(work.domain.table, &1).damage_key
    changed = MapSet.new(Enum.map(step.changed, record_key) ++ Enum.map(changes, &elem(&1, 0)))
    hot = work.domain.hot

    # 记录里仍标着燃烧的行只可能是：计划时的燃烧行、本步点燃或改写的行，以及上次写回后在原生侧熄灭、尚未写回的行
    # （`extinguished`，写回时清空）；只查这些行，与逐行扫描全部记录得到同一结论。
    extinguished = Enum.into(Enum.map(step.extinguished, record_key), work.extinguished)
    active =
      map_size(sources) > 0 or MapSet.size(hot) > 0 or
        Enum.any?(Enum.concat([Map.keys(work.burning), extinguished, Enum.map(changes, &elem(&1, 0))]),
          &Map.get(Map.get(damage, &1, %{}), :burning, false))

    # 首次点燃的燃料账：只计点燃前记录没有燃料字段的节点（同原实现的求和次序）。
    initialized = Enum.reduce(propagated, 0.0, fn {key, row}, sum ->
      if MapSet.member?(fresh, key), do: sum + row.remaining_fuel_j, else: sum
    end)
    thermal_base = Map.merge(%{combustion_j: 0.0, combustion_removed_j: 0.0}, state.thermal)
      |> Map.update(:fuel_initialized_j, initialized, &(&1 + initialized))

    thermal = %{
      thermal_base
      | sources: sources,
        elapsed_s: thermal_base.elapsed_s + done,
        active: active,
        supplied_j: thermal_base.supplied_j + step.supplied,
        environment_j: thermal_base.environment_j + step.environment,
        combustion_j: thermal_base.combustion_j + step.combustion
    }

    # 燃烧行只随熄灭与点燃变化（其余变化行的燃烧标记不变）；部件记录照原规则一并登记。
    burned = Enum.map(step.extinguished, &{record_key.(&1), %{burning: false}}) ++ changes
    state = %{state | damage: damage, thermal: thermal, thermal_work: %{work | hot: hot}}

    state =
      if active,
        do: put_in(state.thermal_work, %{ThermalWork.burned(state.thermal_work, burned) | extinguished: extinguished}),
        else: %{flush(state) | thermal_work: %{ThermalWork.new() | builds: work.builds, hot_rows: work.hot_rows,
          touched: work.touched, burning: %{}, pending: work.pending, due: work.due, electric: work.electric,
          circuit: work.circuit}}

    state = accumulate_structures(state, structures, extra, structure_result, step.kernel)
    state = accumulate_edges(state, structures, count, edges, body_edges)
    temperatures = Map.new(Enum.zip(requested, step.temperatures) ++
      Enum.with_index(Enum.map(structure_result, &elem(&1, 0)), &{&2 + count, &1}))
    state = exchange_bodies(state, bodies, body_edges, body_result, count + length(structures), temperatures, positions, done)
    state = seen(state)

    Logger.info(
      "voxel_thermal_kernel simulated_s=#{done} nodes=#{count + length(extra) + length(body_nodes)} edges=#{work.domain.edges} radiation_pairs=#{work.domain.pairs + length(elem(radiation, 0))} sky_faces=#{work.domain.sky + length(elem(radiation, 1))} prepare_us=#{prepared - started} nif_us=#{calculated - prepared} accept_us=#{System.monotonic_time(:microsecond) - calculated} kernel_steps=#{step.kernel.steps}"
    )

    Logger.info(
      "voxel_thermal_prepare neighborhood_us=#{neighborhood_done - started} geometry_us=#{geometry_done - neighborhood_done} nodes_us=#{nodes_done - geometry_done} input_us=#{prepared - nodes_done} refresh_us=#{refreshed - geometry_done} rebuild_us=#{rebuilt - refreshed} terms_us=#{nodes_done - rebuilt} settle_us=#{settled - calculated} ignite_us=#{ignited - settled} changed=#{length(step.changed)} rebuild=#{rebuild?}"
    )

    {state, changed, done}
  end

  @doc """
  把原生热域里尚未写回的节点值写回属性记录（唯一真值）。World 在热提交进行中处理任何其他消息之前、
  以及提交结束时调用；此后外部事务对记录的改写在下一步开始时装回原生热域。
  """
  # `reason` 只进日志：触发写回的消息标签，或提交阶段。
  def flush(state, reason \\ :commit)

  def flush(%{thermal_work: %{domain: %{pending: false}}} = state, _reason), do: state

  def flush(state, reason) do
    started = System.monotonic_time(:microsecond)
    {domain, values} = ThermalDomain.flush(state.thermal_work.domain)

    rows =
      Map.new(values, fn {key, dynamic} ->
        node = Map.fetch!(domain.table, key)
        base = Map.get(state.damage, node.damage_key) || %{node.default | seq: state.seq}
        row = ThermalRecord.row(base, dynamic)

        # 写回真值记录时，若该格仍燃烧且受过速率耦合调制，把 power_w 归回材料基准功率（不把瞬时倍率持久化进真值）。
        row =
          if Map.get(row, :burning, false) and
               MapSet.member?(Map.get(state.thermal_work, :rate_modulated, MapSet.new()), key) do
            %{row | power_w: Combustion.power_w(node.material, combustion_volume(state, row)) * 1.0}
          else
            row
          end

        {node.damage_key, row}
      end)

    Logger.info("voxel_thermal_flush reason=#{inspect(reason)} rows=#{map_size(rows)} us=#{System.monotonic_time(:microsecond) - started}")
    %{state | damage: Map.merge(state.damage, rows),
      thermal_work: %{state.thermal_work | domain: domain, extinguished: MapSet.new()}}
    |> Pages.index_live_damage(Map.keys(rows))
    |> seen()
  end

  # 记下已与原生热域一致的记录与有限数量；此后的改写都来自其他事务。
  defp seen(state),
    do: put_in(state.thermal_work.domain.seen, {state.damage, state.liquid_units})

  # 上次一致之后其他事务改写过的节点记录（或有限数量）按当前记录装回原生热域；热格集合按需推送。
  defp refresh_native(state) do
    domain = state.thermal_work.domain

    keys =
      case domain.seen do
        nil -> []
        {damage, liquid} when damage == state.damage and liquid == state.liquid_units -> []
        {damage, liquid} ->
          liquid? = liquid != state.liquid_units
          for {key, node} <- domain.table,
              (liquid? and MapSet.member?(domain.finite, key)) or
                not ThermalRecord.same?(Map.get(state.damage, node.damage_key), Map.get(damage, node.damage_key)),
              do: key
      end

    domain = ThermalDomain.reload(domain, for(key <- keys, do: {key, elem(record(state, domain.table[key]), 1)}))
    seen(put_in(state.thermal_work.domain, ThermalDomain.put_hot(domain, state.thermal_work.hot)))
  end

  # 节点的原生静态量与当前记录的动态量（无记录时为带当前 seq 的默认记录）。
  defp record(state, node) do
    row = Map.get(state.damage, node.damage_key) || %{node.default | seq: state.seq}
    ambient = VoxelRegion.Climate.air_k(state.thermal.config, node.cell)
    phase? = phase_target?(state, node.target)
    volume = if phase?, do: finite_volume(state, node.target)
    {ThermalRecord.static(node, ambient, phase?), ThermalRecord.dynamic(row, ambient, node.material, volume)}
  end

  # ---- 魔法 v2 切片 4c：带〈热〉且已落地的结构作为热内核的受限外部节点（几何规则在 Magic.Semblance）
  # 节点 {T_port,1,1,C_th,k_s,1e6,暴露面积,0,0,true} + 限流 {Φ_cap, t_lo, t_hi}；按当前世界与本次域内每个贴面 / 重叠的实占用
  # 节点各连一条接触边（面积与法向按真实几何，串联导热同 ThermalGeometry），与接触节点按角系数互换辐射、按接触面积比例分摊，
  # 其余对天空；受保护区域 / 气候区边界同 protected_contacts：结构所在格与接触格持有者不同则不连。

  # 世界节点的内核下标即其在内核次序节点列表中的序号；相态宏格按有限体积定盒。
  defp structure_terms(_state, [], _heat, _ordered, _count, radiation), do: {[], [], radiation}

  defp structure_terms(state, structures, heat, ordered, count, {pairs, sky}) do
    config = state.thermal.config
    conductivity = state.magic.semblance.thermal_conductivity_w_per_m_k
    emissivity = if VoxelRegion.ThermalRadiation.enabled?(config), do: config["emissivity"] * 1.0, else: 0.0
    bounded = thermal_bounded?(state)
    # 候选宏格里的实占用节点（附件槽不与结构接触）；有限液柱按实际液位定盒。
    wanted = for {_, %{body: body}} <- structures, cell <- Semblance.span(body), into: MapSet.new(), do: cell
    by_cell = for {{_key, n}, j} <- Enum.with_index(ordered), n.target.granularity != 4,
                  MapSet.member?(wanted, n.cell),
                  volume <- [if(phase_target?(state, n.target), do: finite_volume(state, n.target))],
                  reduce: %{} do
      acc -> Map.update(acc, n.cell, [{j, n, volume}], &[{j, n, volume} | &1])
    end

    {extra, edges, pairs, sky} =
      structures
      |> Enum.with_index(count)
      |> Enum.reduce({[], [], pairs, sky}, fn {{id, %{structure: s, body: body}}, i}, {extra, edges, pairs, sky} ->
        holder = bounded and thermal_holder(state, Semblance.macro(body.rest))

        touching =
          for cell <- Semblance.span(body), not bounded or thermal_holder(state, cell) == holder,
              {j, n, volume} <- Map.get(by_cell, cell, []),
              {lo, hi} = box <- [VoxelRegion.ThermalGeometry.bounds(n.target, volume || 1.0)],
              {area, axis} <- List.wrap(Semblance.contact(body, box)),
              do: {j, area, Semblance.conductance(body, axis, conductivity, n.material["thermal_conductivity"],
                (elem(hi, axis) - elem(lo, axis)) / 2, area)}

        total = Enum.sum(Enum.map(touching, &elem(&1, 1))) * 1.0
        {mutual, open} = Semblance.radiation(body, emissivity, total)
        edges = Enum.reduce(touching, edges, fn {j, _area, g}, edges -> [{j, i, g} | edges] end)
        pairs = if mutual > 0, do: Enum.reduce(touching, pairs, fn {j, area, _g}, pairs -> [{i, j, mutual * area / total} | pairs] end), else: pairs
        sky = if open > 0, do: [{i, open} | sky], else: sky
        {temperature, limits} = Structures.port(s, Map.get(heat, id, 0.0), state.magic)
        node = Semblance.node(body, temperature, s.c_th_j_per_k * 1.0, conductivity * 1.0, total)
        {[{node, {nil, nil, false}, limits} | extra], edges, pairs, sky}
      end)

    {Enum.reverse(extra), Enum.reverse(edges), {pairs, sky}}
  end

  # 一次内核调用之后：各结构节点本次的净热 C_th·(T_后 − T_前) 累加到本拍（J，f64；换算 mJ 在 `Structure.step/4`），
  # 内核限流计数按调用汇总（子步数相加、节点数取最大、最小缩放比取最小）。
  defp accumulate_structures(state, [], _nodes, _result, _kernel), do: state

  defp accumulate_structures(state, structures, nodes, result, kernel) do
    heat =
      Enum.zip([structures, nodes, result])
      |> Enum.reduce(state.thermal_run.structure_heat, fn {{id, %{structure: s}}, {{before, _, _, _, _, _, _, _, _, _}, _, _}, {after_k, _, _}}, heat ->
        Map.update(heat, id, s.c_th_j_per_k * (after_k - before), &(&1 + s.c_th_j_per_k * (after_k - before)))
      end)

    total =
      case state.thermal_run.kernel do
        nil -> Map.put(kernel, :calls, 1)
        t -> %{steps: t.steps + kernel.steps, throttled_nodes: max(t.throttled_nodes, kernel.throttled_nodes),
                clamped_nodes: max(t.clamped_nodes, kernel.clamped_nodes), min_scale: min(t.min_scale, kernel.min_scale),
                calls: t.calls + 1}
      end

    %{state | thermal_run: %{state.thermal_run | structure_heat: heat, kernel: total}}
  end

  # 〈遇〉的“热拍中本节点首次出现导热边”（设计 §5.4，决策稿 §11.3 #16）：本次内核调用里连上接触边的结构及对端种类，
  # 按提交累计到 `thermal_run.structure_edges`（id => [:cell | :body]），提交末交给 `Structures.tick/4` 判“首次”。
  # 导热边即内核的接触边（§5.3.1 第一类热流）：结构与世界节点的边（`structure_terms/6`，下标 i 是结构），以及身体组织块
  # 触碰结构的边（`body_terms/4`，结构下标在 [count, count + 结构数)）；互见辐射、对天空与对流不是导热边。
  defp accumulate_edges(state, [], _count, _edges, _body_edges), do: state

  defp accumulate_edges(state, structures, count, edges, body_edges) do
    ids = structures |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
    last = count + tuple_size(ids)

    peers =
      for({_j, i, _g} <- edges, do: {i, :cell}) ++
        for({j, _node, _g} <- body_edges, j >= count and j < last, do: {j, :body})

    acc =
      Enum.reduce(peers, state.thermal_run.structure_edges, fn {i, kind}, acc ->
        Map.update(acc, elem(ids, i - count), [kind], &Enum.uniq([kind | &1]))
      end)

    put_in(state.thermal_run.structure_edges, acc)
  end

  # ---- 魔法增量 4：身体皮肤与局部接触组织块作为热内核外部节点（接触规则在 BodyContact；身体真值在 Scene）
  # 每个身体两节点接在结构之后：皮肤 {T_skin, 1, 1, C_skin, 0, 1e6, 暴露 0, 0, 0, true} 与组织块 {T_tissue, …, C_tissue, …}，
  # 两者之间一条内部边（Scene 报的 G = 组织块面积 × 核心-皮肤导热）。鞋底与触碰结构接组织块，浸没（大面积分布接触）接皮肤；
  # 接触边只连本次域内的世界节点与作为热节点的结构。

  # 本次报告的接触：脚下偏离环境的实体格、脚所在列与身体竖向重叠的液体格（浸没比例一并回传）、碰到的已落地热结构。
  @doc "身体本次报告的热接触：脚下偏离环境的实体格、浸没液体格、碰到的已落地热结构。"
  def body_contacts(state, %{feet: {fx, fy, fz} = feet, height: height, radius: radius, area: area}) do
    config = state.thermal.config

    {sole, state} =
      case foot_target(state, %{feet: feet}) do
        {:ok, foot, state} ->
          m = state.properties.materials[foot.material]
          ambient = ambient_at(state, Damage.macro(foot))
          t = temperature(state, foot, ambient)

          if Phase.liquid?(foot.material) or abs(t - ambient) <= config["tolerance_kelvin"],
            do: {[], state},
            else: {[{:node, VoxelRegion.ThermalGeometry.key(foot), Damage.macro(foot),
                     VoxelRegion.BodyContact.sole(m["thermal_conductivity"], 0.5)}], state}

        {:error, _, state} ->
          {[], state}
      end

    {x, z} = {floor(fx), floor(fz)}

    {wet, state} =
      Enum.flat_map_reduce(floor(fy)..floor(fy + height - 1.0e-9)//1, state, fn y, state ->
        case target_at({x * @micro + 4, y * @micro, z * @micro + 4}, state) do
          {%{granularity: 0} = t, state} ->
            overlap = VoxelRegion.BodyContact.overlap(fy, height, y, finite_volume(state, t))

            if Phase.liquid?(t.material) and overlap > 0,
              do: {[{overlap, {:wet, VoxelRegion.ThermalGeometry.key(t), Damage.macro(t),
                     VoxelRegion.BodyContact.immersion(area, overlap, height)}}], state},
              else: {[], state}

          {_, state} ->
            {[], state}
        end
      end)

    # 结构按包围盒的最大半尺寸当作球处理（`BodyContact` 的接触判据与导热都按半径）。可触碰的除热内核节点外，还有仍在等
    # 首次导热边的休眠〈遇〉结构：碰到即接触开始，下一次组装内核节点时被唤醒（`Structures.touchable/1`，决策稿 §11.3 #16）。
    touched =
      for {id, %{body: body}} <- Structures.touchable(state), r = body.half |> Tuple.to_list() |> Enum.max(),
          VoxelRegion.BodyContact.touching?(body.rest, r, feet, height, radius),
          do: {:structure, id, VoxelRegion.BodyContact.touch(r, state.magic.semblance.thermal_conductivity_w_per_m_k)}

    immersed = min(1.0, Enum.sum(Enum.map(wet, &elem(&1, 0))) / height)
    sole_key = Enum.find_value(sole, fn {:node, key, _cell, _g} -> key end)
    {sole ++ Enum.map(wet, &elem(&1, 1)) ++ touched, immersed, sole_key, state}
  end

  # 格的当前温度：热提交进行中尚未写回的节点读原生侧工作副本（只读这一格，不为它写回整个工作集），其余读记录。
  defp temperature(state, target, ambient) do
    domain = state.thermal_work.domain
    key = VoxelRegion.ThermalGeometry.key(target)

    if domain.pending and Map.has_key?(domain.table, key),
      do: elem(Map.fetch!(ThermalDomain.values(domain, [key]), key), 0),
      else: Map.get(property_state(state, target), :temperature_kelvin, ambient)
  end

  @doc "身体接触及其进程 monitor 同寿命；离开、移交、断线与续报超时都走同一注销。"
  def detach_body(bodies, cid) do
    case Map.pop(bodies, cid) do
      {nil, bodies} -> bodies
      {%{monitor: monitor}, bodies} ->
        Process.demonitor(monitor, [:flush])
        bodies
    end
  end

  defp body_terms([], _indices, _structures, _first), do: {[], []}

  defp body_terms(bodies, indices, structures, first) do
    edges =
      for {{_cid, b}, k} <- Enum.with_index(bodies), skin <- [first + 2 * k],
          edge <- [{skin, skin + 1, b.tissue_g} |
            for(contact <- b.contacts, j = body_peer(contact, indices, structures), j != nil,
              do: {j, if(elem(contact, 0) == :wet, do: skin, else: skin + 1), elem(contact, tuple_size(contact) - 1)})],
          do: edge

    nodes = for {_cid, b} <- bodies, node <- [{b.skin_k, 1.0, 1.0, b.capacity, 0.0, 1.0e6, 0.0, 0.0, 0.0, true},
      {b.tissue_k, 1.0, 1.0, b.tissue_capacity, 0.0, 1.0e6, 0.0, 0.0, 0.0, true}], do: node
    {nodes, edges}
  end

  defp body_peer({kind, key, _cell, _g}, indices, _structures) when kind in [:node, :wet], do: Map.get(indices, key)

  defp body_peer({:structure, id, _g}, _indices, structures), do: Map.get(structures, id)

  # 一段演进后：身体吸热 q = C_skin·ΔT_skin + C_tissue·ΔT_tissue（内部边两端抵消，q 即经接触边进身体的热），记
  # body_exchange_j 并回传 Scene（同一值两端各记一笔）；其中存进组织块的 tissue_j = C_tissue·ΔT_tissue 一并回传，
  # 组织块段末温度留作下一段起点（Scene 下次报告覆盖）。接触温度诊断分两路：鞋底格温度 sole_k 与其余裸接触（浸没液体、
  # 触碰结构）最高温度 max_contact_k，某路没有接触时为 nil（只进日志，剂量读组织块温度）。
  defp exchange_bodies(state, [], _edges, _result, _others, _temperatures, _indices, _done), do: state

  # `others` 为身体之前的外部节点与世界节点数目，`temperatures` 为身体接触所需下标的步末温度。
  defp exchange_bodies(state, bodies, edges, result, others, temperatures, indices, done) do
    bodies
    |> Enum.zip(Enum.chunk_every(result, 2))
    |> Enum.with_index()
    |> Enum.reduce(state, fn {{{cid, b}, [{skin, _, _}, {tissue, _, _}]}, k}, state ->
      node = others + 2 * k
      sole = b.sole && Map.get(indices, b.sole)
      touched = for {j, i, _g} <- edges, i in [node, node + 1], j < others, do: {j == sole, Map.fetch!(temperatures, j)}
      tissue_j = b.tissue_capacity * (tissue - b.tissue_k)
      q = b.capacity * (skin - b.skin_k) + tissue_j
      bare = for {false, t} <- touched, do: t
      send(b.pid, {:body_heat, %{q_j: q, tissue_j: tissue_j, tissue_k: tissue, max_contact_k: if(bare != [], do: Enum.max(bare)),
        sole_k: Enum.find_value(touched, fn {on_sole, t} -> on_sole && t end), immersed: b.immersed, dt_s: done,
        seq: state.seq}})
      %{state | bodies: Map.put(state.bodies, cid, %{b | tissue_k: tissue}),
        thermal: ledger(state.thermal, :body_exchange_j, q)}
    end)
  end

  # 一个宏格的热节点几何：canonical 读取留在 owner 内，摘要由 ThermalGeometry 纯函数生成。
  defp thermal_cell(cell, {geometry, s}) do
    faces = VoxelRegion.ThermalGeometry.faces(cell, s.refined)
    {samples, s} = thermal_samples(s, Enum.map(faces, &elem(&1, 0)), %{})
    thermal_faces = Enum.filter(faces, fn {point, _} ->
      case Map.fetch!(samples, point) do
        nil -> false
        {target, volume} -> thermal_node?(s, target, volume)
      end
    end)
    {samples, s} = thermal_samples(s, VoxelRegion.ThermalGeometry.points(thermal_faces), samples)
    nodes = VoxelRegion.ThermalGeometry.cell(thermal_faces, s.properties.materials, samples)

    {Map.put(geometry, cell, nodes), s}
  end

  # 辐射候选域：补齐候选宏格的视线（按宏格缓存），热种子视线命中的伙伴宏格一并读取几何并入域。
  # 伙伴不是种子；只有真实升温越过容差才由既有前沿规则扩张它自己的邻域和视线。
  # 计划只列出尚缺视线的格与需要核对伙伴的种子（精确域内旧种子的伙伴已在域内）。
  defp sight_domain(state, plan, geometry) do
    {state, sights} = Enum.reduce(plan.sightless, {state, state.thermal_work.sights}, &cell_sights(&1, &2, geometry))
    extra = MapSet.difference(VoxelRegion.ThermalRadiation.partners(sights, plan.fresh), plan.cells)
    missing = MapSet.reject(extra, &Map.has_key?(geometry, &1))
    {geometry, state} = Enum.reduce(missing, {geometry, state}, &thermal_cell/2)
    {state, sights} = Enum.reduce(extra, {state, sights}, &cell_sights(&1, &2, geometry))

    {%{plan | cells: MapSet.union(plan.cells, extra), missing: MapSet.union(plan.missing, missing),
       grown: plan.grown && MapSet.union(plan.grown, extra)},
     geometry, put_in(state.thermal_work.sights, sights)}
  end

  defp cell_sights(cell, {state, sights}, geometry) do
    if Map.has_key?(sights, cell) do
      {state, sights}
    else
      range = state.thermal.config["view_range_cells"] * @micro
      # 视线只在起点宏格的热分区（持有者 × 气候区）内行进；无区域且无气候区时不检查。
      holder = if thermal_bounded?(state), do: {:holder, thermal_holder(state, cell)}
      {rows, state} = Enum.flat_map_reduce(Map.fetch!(geometry, cell), state, fn {key, node}, s ->
        {hits, s} = Enum.map_reduce(node.rays, s, fn {start, axis, sign, area}, s ->
          {hit, s} = sight(s, start, axis, sign, range, holder)
          {{hit, area}, s}
        end)
        {VoxelRegion.ThermalRadiation.sights(key, hits), s}
      end)
      {state, Map.put(sights, cell, rows)}
    end
  end

  # 沿法线读取 canonical 实占用至多 range 个微格长度：refined 或有限液柱宏格内逐微格，
  # 其余空宏格整格跳过。命中热节点返回其节点键与宏格；无热容量占用或视距内全空为天空。
  defp sight(state, _point, _axis, _sign, left, _holder) when left <= 0, do: {:sky, state}

  defp sight(state, point, axis, sign, left, holder) do
    if holder != nil and
         {:holder, thermal_holder(state, elem(Prefab.macro_slot(point), 0))} != holder,
       do: {:blocked, state},
       else: sight_step(state, point, axis, sign, left, holder)
  end

  defp sight_step(state, point, axis, sign, left, holder) do
    case target_at(point, state) do
      {nil, state} ->
        {cell, _} = Prefab.macro_slot(point)
        offset = Integer.mod(elem(point, axis), @micro)

        step =
          cond do
            Map.has_key?(state.refined, cell) or Map.has_key?(state.liquid_units, cell) -> 1
            sign > 0 -> @micro - offset
            true -> offset + 1
          end

        sight(state, put_elem(point, axis, elem(point, axis) + sign * step), axis, sign, left - step, holder)

      {target, state} ->
        target = if target.granularity == 2, do: %{target | granularity: 1}, else: target

        if thermal_node?(state, target, finite_volume(state, target)),
          do: {{VoxelRegion.ThermalGeometry.key(target), Damage.macro(target)}, state},
          else: {:sky, state}
    end
  end

  # A cell without a sparse thermal record is at rest by contract. Untouched
  # phase cells whose default enthalpy maps off ambient by more than the
  # equilibrium tolerance (generated snow/ice below its transition under a
  # warmer ambient) are not at rest in the kernel: joining as a neighbour would
  # pin them at the transition and make an unbounded sink. They stay static
  # canonical truth (an adiabatic boundary, like any cell outside the domain)
  # until an authoring, tool or transfer transaction records their enthalpy.
  defp thermal_node?(state, target, volume) do
    materials = state.properties.materials
    material = materials[target.material]
    config = state.thermal.config
    # 天然温度与静止判据都按格所在气候区：寒区里的天然冰/雪默认就在区温，静止并可作邻居入域。
    ambient = VoxelRegion.Climate.air_k(config, Damage.macro(target))

    Map.has_key?(material, "heat_capacity_per_macro") and
      (not phase_target?(state, target) or
         ThermalDomain.phase_recorded?(state.thermal_work.domain, Map.get(state.damage, Damage.key(target), %{}),
           Damage.key(target)) or
         abs(
           Phase.temperature(
             target.material,
             Phase.energy(target, volume, material, ambient),
             volume,
             materials
           ) - ambient
         ) <= config["tolerance_kelvin"])
  end

  # canonical 读取留在 owner 内；计算模块仅接收当次不可变采样，不捕获 World state。
  defp thermal_samples(state, points, samples) do
    Enum.reduce(points, {samples, state}, fn point, {samples, s} ->
      if Map.has_key?(samples, point) do
        {samples, s}
      else
        {target, s} = target_at(point, s)
        target = if target && target.granularity == 2, do: %{target | granularity: 1}, else: target
        sample = if target, do: {target, finite_volume(s, target)}
        {Map.put(samples, point, sample), s}
      end
    end)
  end

  # 点燃只消费实际温度；热源、电热和燃烧热共用接触导热，不另设火种邻接真值。
  # 原生结算按内核次序给出达到点燃温度的可燃节点；按当前值组出记录，走既有 Combustion.ignite/3，
  # 写回记录并装回原生热域。返回的点燃记录与原实现同序（前插）。
  defp ignite_heated_materials(state, work, []), do: {state, work, [], MapSet.new()}

  defp ignite_heated_materials(state, work, keys) do
    values = ThermalDomain.values(work.domain, keys)

    {damage, propagated, fresh} =
      Enum.reduce(keys, {state.damage, [], MapSet.new()}, fn key, {damage, changed, fresh} ->
        node = Map.fetch!(work.domain.table, key)
        base = Map.get(damage, node.damage_key) || %{node.default | seq: state.seq}
        target = ThermalRecord.row(base, Map.fetch!(values, key))
        row = Combustion.ignite(target, node.material, combustion_volume(state, target))
        fresh = if Map.has_key?(target, :remaining_fuel_j), do: fresh, else: MapSet.put(fresh, Damage.key(row))
        {Map.put(damage, Damage.key(row), row), [{Damage.key(row), row} | changed], fresh}
      end)

    state = %{state | damage: damage}
    reloaded = for key <- keys, do: {key, elem(record(state, Map.fetch!(work.domain.table, key)), 1)}
    {state, %{work | domain: ThermalDomain.reload(work.domain, reloaded)}, propagated, fresh}
  end

  @doc "热账累加一项。"
  def ledger(thermal, key, value), do: Map.update(thermal, key, value, &(&1 + value))

  # 同格已有热源（同一施法的脚下与目标、连续施法）时并入：余量与功率相加，仍在一个热提交内放完。
  @doc "把能量作为 0.5 s 放完的有限热源落到目标宏格。"
  def deposit_heat(thermal, _target, energy) when energy <= 0, do: thermal

  def deposit_heat(thermal, target, energy) do
    cell = Damage.macro(target)
    source = Map.get(thermal.sources, cell, %{target: target, power_w: 0.0, remaining_j: 0.0})
    source = %{source | power_w: source.power_w + energy / @deposit_seconds, remaining_j: source.remaining_j + energy}
    %{thermal | sources: Map.put(thermal.sources, cell, source)}
  end

  # ---- 受保护区域：物理边界（理想绝热镜面）；无区域时全部原样返回。

  # 热分区 = 受保护区域持有者 × 气候区：分区不同即理想绝热镜面（导热、辐射视线、拟态接触都不跨）。
  # 气候区是大气边界，两侧未记录格各在自己的环境温度静止；若允许跨区导热，边界两侧会在两个无限热库之间
  # 持续传热、不断偏离各自环境而被拉入活动集合（与“埋雪吞并”同类）。无区域且无气候区时原样返回。
  defp thermal_bounded?(state),
    do: not Protection.empty?(state.protection) or VoxelRegion.Climate.zoned?(state.thermal.config)

  defp thermal_holder(state, cell),
    do: {Protection.holder(state.protection, cell), VoxelRegion.Climate.region(state.thermal.config, cell)}

  defp node_holder(state, key) do
    case key |> ThermalWork.key_cells() |> Enum.map(&thermal_holder(state, &1)) |> Enum.uniq() do
      [holder] -> {:holder, holder}
      _ -> {:mixed, key}
    end
  end

    # 按节点表次序重建原生内核边与辐射项（辐射关闭时没有视线，ε 取 0）。
  defp reindex(work, config) do
    emissivity = if VoxelRegion.ThermalRadiation.enabled?(config), do: config["emissivity"], else: 0.0
    {domain, ordered} = ThermalDomain.index(work.domain, emissivity)
    %{work | domain: domain, ordered: ordered}
  end

  # 速率耦合（combustion_chem）：仅调整共处燃烧格的瞬时功率，绝不改动 remaining_fuel_j（总化学能严格守恒）。
  # 当结构终止或移离导致某格不再受调制时，在下一热步开始前恢复基准功率。
  defp apply_combustion_rate(domain, _state, rate_mods, prev_modulated)
       when rate_mods == %{} and prev_modulated == %MapSet{},
       do: {domain, prev_modulated}

  defp apply_combustion_rate(domain, state, rate_mods, prev_modulated) do
    if rate_mods == %{} and MapSet.size(prev_modulated) == 0 do
      {domain, prev_modulated}
    else
      active_candidates =
        for {key, node} <- domain.table,
            k_comb = get_in(rate_mods, [node.cell, :combustion_chem]),
            k_comb != nil and abs(k_comb - 1.0) >= 1.0e-9,
            into: %{},
            do: {key, {node, k_comb}}

      restore_keys =
        for key <- prev_modulated,
            not Map.has_key?(active_candidates, key),
            Map.has_key?(domain.table, key),
            do: key

      all_keys = Map.keys(active_candidates) ++ restore_keys

      if all_keys == [] do
        {domain, MapSet.new()}
      else
        values = ThermalDomain.values(domain, all_keys)

        {reloads, modulated_info, new_modulated} =
          Enum.reduce(active_candidates, {[], [], MapSet.new()}, fn {key, {node, k_comb}},
                                                                     {reloads, info, set} ->
            dynamic = Map.fetch!(values, key)

            if elem(dynamic, 5) == true and elem(dynamic, 4) > 0.0 do
              base_row = Map.get(state.damage, node.damage_key) || node.default
              base_power_w = Combustion.power_w(node.material, combustion_volume(state, base_row)) * 1.0
              target_w = base_power_w * k_comb

              reloads =
                if abs(elem(dynamic, 4) - target_w) > 1.0e-6,
                  do: [{key, put_elem(dynamic, 4, target_w)} | reloads],
                  else: reloads

              {reloads, [{node.cell, k_comb} | info], MapSet.put(set, key)}
            else
              {reloads, info, set}
            end
          end)

        reloads =
          Enum.reduce(restore_keys, reloads, fn key, acc ->
            node = Map.fetch!(domain.table, key)
            dynamic = Map.fetch!(values, key)

            if elem(dynamic, 5) == true do
              base_row = Map.get(state.damage, node.damage_key) || node.default
              base_power_w = Combustion.power_w(node.material, combustion_volume(state, base_row)) * 1.0

              if abs(elem(dynamic, 4) - base_power_w) > 1.0e-6,
                do: [{key, put_elem(dynamic, 4, base_power_w)} | acc],
                else: acc
            else
              acc
            end
          end)

        if modulated_info != [] do
          Logger.info(
            "voxel_rate_coupling block=combustion_chem cells=#{length(modulated_info)} " <>
              "factors=#{inspect(Enum.sort(modulated_info))}"
          )
        end

        {ThermalDomain.reload(domain, reloads), new_modulated}
      end
    end
  end

  @doc "只读本地调度进度：lag从due和run剩余量派生，不是历史世界状态成立的承诺；单调毫秒不能跨重启比较。"
  def progress(state) do
    now = Clock.monotonic(state)
    due = state.thermal_due
    run = state.thermal_run
    remaining = if run && run.scheduled_due != nil, do: run.segment || run.remaining, else: @tick_s
    through = if due, do: due - round(remaining * 1000)
    reason = cond do
      VoxelRegion.World.PageLoad.failure(state) != nil -> :page_io_failed
      due == nil -> :rest
      state.page_store.level in [:mid, :hard] and run == nil -> :writeback
      state.page_load.sim != nil -> :page_io
      run != nil -> :cpu
      true -> :timer
    end
    %{next_due_ms: due, simulated_through_ms: through, target_through_ms: if(due, do: now),
      lag_ms: if(through, do: max(now - through, 0), else: 0),
      pending_steps: if(due && now >= due, do: div(now - due, @tick_ms) + 1, else: 0),
      remaining_s: if(run, do: run.segment || run.remaining, else: 0.0), wait_reason: reason,
      model_elapsed_s: if(state.thermal, do: state.thermal.elapsed_s, else: 0.0),
      circuit: CircuitGraph.observe(Map.get(state.thermal_work, :circuit))}
  end
end
