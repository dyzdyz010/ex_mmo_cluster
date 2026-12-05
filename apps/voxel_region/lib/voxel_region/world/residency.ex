defmodule VoxelRegion.World.Residency do
  @moduledoc """
  单 World 的页驻留生命周期。需求只由观察、准备和真实活动 owner 的现有闭包派生；
  已发布页在最后需求释放、且连续无需求满工作集窗口 τ（`residency_idle_s`）后退休内存表示，持久真值与定位行不删除。
  未发布切点和当前脏单元共同阻止退休；未知活动依赖显式保留，不按窗口猜测活动资格。

  工作集窗口依据 Denning 工作集模型（CACM 1968，W(t, τ)：保留最近 τ 内被引用的页以防抖动）。
  同一玩家操作会分几段先后读同一批页（信标：准备 → 读条 τ_windup → 提交 → 目的地窗口），
  段间需求短暂为空；无窗口时每段都把整棵实例树退休后冷装重来（如园约 13 s/次）。
  τ 只推迟退休，不新增需求来源，也不改变哪些页必须驻留；显式维护入口（`maintain_immediate/1`）不等窗口。

  需求集合按采样周期 Δ = min(τ, 1 s) 求值（采样工作集：Denning 1968 以采样间隔近似 W(t, τ)；
  WSClock，Carr & Hennessy, SOSP 1981 按周期扫描引用位）。一次求值要对全部需求 owner 做整树闭包（如园驻留时约 1700 页、
  40–60 ms）；生命周期边界（每个公共 serve 请求释放准备、热/液体 tick、DOWN）只登记请求，Δ 内合并为一次，
  到期由 World 时钟唤醒。Δ 内开始又结束的准备作用域按“引用位”记下读取需求与释放时刻，下次采样计入，
  使其页的空闲计时与逐次求值相同。τ = 0 时 Δ = 0，每个边界照旧立即求值。
  """
  require Logger
  alias VoxelRegion.CollisionSource
  alias VoxelRegion.World.{Beacons, Casting, Clock, Liquids, PageLoad, Pages, Projectiles, SimulationWindows, Thermal}

  # 需长于单个操作内两段读之间的最长空档（信标读条 6.86 s 加提交到目的地窗口登记）。
  @idle_retain_s 30
  # 采样周期上限：远小于 τ，退休时刻误差不超过一个周期；单次求值成本按此摊薄到 World 时间的几个百分点。
  @sample_ms 1_000

  @doc """
  World 构造时的派生维护状态；不保存第二份页内容或活动真值。`idle` 只记“最后一次被引用后首次无需求”的时刻，
  每次维护按当前候选整表重建，规模不超过驻留页数。τ 可由 World 启动选项 `residency_idle_s` 覆盖，缺省读应用环境。
  `referenced` 是上次采样后已结束的准备作用域 `{需求, 释放时刻}`，每次采样清空；`evaluations` 计需求集合求值次数。
  """
  def new(opts \\ []) do
    idle_s = Keyword.get(opts, :residency_idle_s, Application.get_env(:voxel_region, :residency_idle_s, @idle_retain_s))
    idle_ms = round(idle_s * 1000)
    %{wanted: false, retired_pages: 0, last: %{status: :idle}, idle_ms: idle_ms, sample_ms: min(idle_ms, @sample_ms),
      idle: %{}, timer: nil, timer_at: nil, sampled_at: nil, referenced: [], evaluations: 0}
  end

  @doc "合法生命周期边界请求一次维护，同回合多次请求合并。"
  def request(state), do: put_in(state.residency.wanted, true)

  @doc "准备作用域结束（释放或 caller DOWN）前登记其读取需求：Δ 内开始又结束的引用也在下次采样计入。"
  def referenced(state, []), do: state
  # τ = 0 时每个边界立即求值，没有采样间隙需要引用位补记。
  def referenced(%{residency: %{sample_ms: 0}} = state, _needs), do: state

  def referenced(state, needs),
    do: update_in(state.residency.referenced, &[{needs, Clock.monotonic(state)} | &1])

  @doc "采样或工作集窗口到期：清掉已触发的定时器并请求一次维护；过期定时器忽略。"
  def wake(%{residency: %{timer: ref}} = state, ref),
    do: request(%{state | residency: %{state.residency | timer: nil, timer_at: nil}})

  def wake(state, _stale), do: state

  @doc "当前需求闭包及各原因页数；身份闭包使用现有home、整树covers和附件归属。"
  def required(state) do
    # 显式阻退先于观察／准备的整树闭包，避免明知不能退休仍分配临时页集合。
    # 各 owner 只计算一次；天然活动资格仍由 Thermal 唯一维护。
    with {:thermal, {:ok, thermal}} <- {:thermal, Thermal.residency_dependencies(state)},
         {:preparing, {:ok, preparing}} <- {:preparing, PageLoad.residency_dependencies(state)},
         {:liquid, {:ok, liquid}} <- {:liquid, Liquids.residency_dependencies(state)},
         {:projectiles, {:ok, projectiles}} <- {:projectiles, Projectiles.residency_dependencies(state)},
         {:casting, {:ok, casting}} <- {:casting, Casting.residency_dependencies(state)} do
      boxes = Map.values(state.canonical_subs) ++ Map.values(state.replica_subs)
      observations = {Enum.flat_map(boxes, fn box -> Enum.map(CollisionSource.regions(box), &{0, &1}) end),
        Enum.map(SimulationWindows.pages(state.simulation_windows), &{0, &1}), []}
      inputs = :queue.to_list(state.input_ready) ++ if(state.input_current, do: [state.input_current], else: [])
      ready = Enum.map(inputs, &PageLoad.input_dependencies(state, &1))
      sources = [observation: observations, preparing: preparing, ready: ready,
        thermal: thermal, liquid: liquid, projectiles: projectiles, casting: casting,
        beacons: Beacons.residency_dependencies(state)]

      Enum.reduce_while(sources, {:ok, MapSet.new(), %{}}, fn
        {owner, needs}, {:ok, pages, reasons} ->
          case project(state, needs) do
            {:ok, :all} -> {:halt, {:ok, :all, Map.put(reasons, owner, :all)}}
            {:ok, keys} -> {:cont, {:ok, MapSet.union(pages, keys), Map.put(reasons, owner, MapSet.size(keys))}}
            {:error, reason} -> {:halt, {:error, {owner, reason}}}
          end
      end)
    else
      {owner, {:error, reason}} -> {:error, {owner, reason}}
    end
  end

  defp project(_state, :none), do: {:ok, MapSet.new()}
  defp project(_state, :all), do: {:ok, :all}
  defp project(_state, {[], [], []}), do: {:ok, MapSet.new()}

  # 同一个 owner 内的多项需求（如多条 ready 输入或准备项）先合并去重再统一求一次整树闭包，避免重复展开同一高密度实例树。
  defp project(state, needs) when is_list(needs) do
    case merge_needs(needs, [], [], []) do
      :all -> {:ok, :all}
      {[], [], []} -> {:ok, MapSet.new()}
      merged -> project(state, merged)
    end
  end

  defp project(state, {keys, exact, ids}),
    do: Pages.residency_closure(state, Pages.expand(keys) ++ exact, ids)

  defp merge_needs([], keys, exact, ids), do: {keys, exact, ids}
  defp merge_needs([:all | _], _keys, _exact, _ids), do: :all
  defp merge_needs([:none | rest], keys, exact, ids), do: merge_needs(rest, keys, exact, ids)

  defp merge_needs([{k, e, i} | rest], keys, exact, ids),
    do: merge_needs(rest, k ++ keys, e ++ exact, i ++ ids)

  defp merge_needs([nested | rest], keys, exact, ids) when is_list(nested) do
    case merge_needs(nested, keys, exact, ids) do
      :all -> :all
      {k, e, i} -> merge_needs(rest, k, e, i)
    end
  end

  @doc "只投影一次维护结果，不导出canonical页、逐槽或全state。"
  def observe(state), do: Map.merge(state.residency.last, %{retired_pages: state.residency.retired_pages,
    retire_epoch: Map.get(state, :retire_epoch, 0), preparations: map_size(state.page_load.preparations),
    idle_pages: map_size(state.residency.idle), evaluations: state.residency.evaluations})

  @doc """
  有维护请求时在当前World合法回合中固定退休和generation，再开放后续输入；装页任务在途时保留请求，待整批装页收口后再执行。
  距上次采样不足 Δ 时保留请求并排一次到期唤醒，Δ 内的请求合并为一次求值。
  """
  def maintain(%{residency: %{wanted: false}} = state), do: state

  def maintain(%{page_load: %{tasks: tasks}} = state) when map_size(tasks) > 0, do: state

  # τ = 0：每个边界立即求值，不读时钟（与无工作集窗口时相同）。
  def maintain(%{residency: %{sample_ms: 0}} = state),
    do: maintain_now(put_in(state.residency.wanted, false), state.residency.idle_ms, nil)

  def maintain(%{residency: residency} = state) do
    now = Clock.monotonic(state)
    due = if residency.sampled_at, do: residency.sampled_at + residency.sample_ms, else: now
    if now >= due, do: maintain_now(put_in(state.residency.wanted, false), residency.idle_ms, now), else: arm(state, due)
  end

  @doc "显式维护入口（`World.maintain_residency/1`）：立即执行一次驻留闭包评估与退页，不因在途装页推迟、不等工作集窗口或采样周期。"
  def maintain_immediate(state), do: maintain_now(put_in(state.residency.wanted, false), 0, nil)

  # `now` 为 nil 时不计采样时刻（下一次边界照常求值），只在确有无需求页时读时钟。
  defp maintain_now(state, idle_ms, now) do
    started = System.monotonic_time(:microsecond)
    referenced = state.residency.referenced
    # 引用位每次采样清空（含阻退结果），规模不超过一个采样周期内结束的准备作用域数。
    state = %{state | residency: %{state.residency | referenced: [], sampled_at: now,
      evaluations: state.residency.evaluations + 1}}

    with {:ok, required, reasons} when required != :all <- required(state),
         {:ok, blocked} <- Pages.residency_closure(state, persistence_pages(state), []),
         {:ok, recent} <- project(state, Enum.map(referenced, &elem(&1, 0))) do
      # 全量迁移只在首个已发布边界转为有限页集；其后一直由装页owner登记。
      resident = if state.resident == :all, do: MapSet.union(Pages.loaded_keys(state), required), else: state.resident
      unneeded = resident |> MapSet.union(state.page_load.staged) |> MapSet.difference(required) |> MapSet.difference(blocked)
      {candidates, idle} = settle_idle(state, unneeded, idle_ms, now, recent, referenced)
      state = %{state | resident: resident}
      count = MapSet.size(candidates)
      state = if count == 0, do: state, else: state |> Pages.retire(candidates) |> Thermal.release_residency(candidates)
      if count > 0, do: Logger.info("voxel_page_retire pages=#{count} resident=#{MapSet.size(state.resident)} idle=#{map_size(idle)} published=#{state.page_store.published}")
      state = %{state | residency: %{state.residency | retired_pages: state.residency.retired_pages + count, idle: idle,
        last: %{status: :ready, required_pages: MapSet.size(required), reasons: reasons,
          persistent_blocked_pages: MapSet.size(blocked), retired_last: count, resident_pages: MapSet.size(state.resident),
          evaluate_us: System.monotonic_time(:microsecond) - started}}}
      # 仍有等待中的无需求页时按最早到期时刻排一次唤醒，安静世界也会按时收回内存。
      if map_size(idle) > 0, do: arm(state, Enum.min(Map.values(idle)) + idle_ms), else: state
    else
      {:ok, :all, reasons} -> put_in(state.residency.last, %{status: :blocked, reason: :all_required, reasons: reasons})
      {:error, reason} ->
        reason = inspect(reason)
        # last只记录当前维护结果：连续同因不重复告警，恢复或原因变化后重新记录。
        unless match?(%{status: :blocked, reason: ^reason}, state.residency.last),
          do: Logger.warning("voxel_page_retire_blocked reason=#{reason}")
        put_in(state.residency.last, %{status: :blocked, reason: reason})
    end
  end

  # 无需求页沿用首次观察到无需求的时刻（重新被需要即从表中消失、下次重新计时）；连续无需求满 τ 的才退休。
  # 上次采样后被已结束准备作用域引用过的页，从最近一次释放时刻重新计时（合并引用取最晚时刻，只会保留更久）。
  defp settle_idle(state, unneeded, idle_ms, now, recent, referenced) do
    if MapSet.size(unneeded) == 0,
      do: {unneeded, %{}},
      else: settle_waiting(state, unneeded, idle_ms, now, recent, referenced)
  end

  defp settle_waiting(state, unneeded, idle_ms, now, recent, referenced) do
    now = now || Clock.monotonic(state)
    touched = referenced |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> nil end)

    since =
      Map.new(unneeded, fn page ->
        if recent == :all or MapSet.member?(recent, page),
          do: {page, touched},
          else: {page, Map.get(state.residency.idle, page, now)}
      end)

    {due, waiting} = Enum.split_with(since, fn {_page, at} -> now - at >= idle_ms end)
    {MapSet.new(due, &elem(&1, 0)), Map.new(waiting)}
  end

  # 单一唤醒定时器：已排的唤醒不晚于 `at` 时保留，否则改排到 `at`（旧定时器到达时按过期忽略）。
  defp arm(%{residency: %{timer: ref, timer_at: armed}} = state, at) when ref != nil and armed <= at, do: state

  defp arm(state, at) do
    ref = make_ref()
    Clock.send_after(state, self(), {:timeout, ref, :residency_idle}, max(at - Clock.monotonic(state), 0))
    %{state | residency: %{state.residency | timer: ref, timer_at: at}}
  end

  # 当前dirty和未发布cut各自拥有同一页内容的未持久版本；cut清空前不能将dirty=[]当持久确认。
  defp persistence_pages(state) do
    frozen = case state.page_store.cut do nil -> []; cut -> Pages.units_pages(cut.frozen, cut.units) end
    Enum.uniq(Pages.units_pages(state, Pages.dirty(state)) ++ frozen)
  end

end
