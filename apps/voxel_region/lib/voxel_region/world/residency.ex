defmodule VoxelRegion.World.Residency do
  @moduledoc """
  单 World 的页驻留生命周期。需求只由观察、准备和真实活动 owner 的现有闭包派生；
  已发布页在最后需求释放、且连续无需求满工作集窗口 τ（`residency_idle_s`）后退休内存表示，持久真值与定位行不删除。
  未发布切点和当前脏单元共同阻止退休；未知活动依赖显式保留，不按窗口猜测活动资格。

  工作集窗口依据 Denning 工作集模型（CACM 1968，W(t, τ)：保留最近 τ 内被引用的页以防抖动）。
  同一玩家操作会分几段先后读同一批页（信标：准备 → 读条 τ_windup → 提交 → 目的地窗口），
  段间需求短暂为空；无窗口时每段都把整棵实例树退休后冷装重来（如园约 13 s/次）。
  τ 只推迟退休，不新增需求来源，也不改变哪些页必须驻留；显式维护入口（`maintain_immediate/1`）不等窗口。
  """
  require Logger
  alias VoxelRegion.CollisionSource
  alias VoxelRegion.World.{Beacons, Casting, Clock, Liquids, PageLoad, Pages, Projectiles, SimulationWindows, Thermal}

  # 需长于单个操作内两段读之间的最长空档（信标读条 6.86 s 加提交到目的地窗口登记）。
  @idle_retain_s 30

  @doc """
  World 构造时的派生维护状态；不保存第二份页内容或活动真值。`idle` 只记“首次观察到无需求”的时刻，
  每次维护按当前候选整表重建，规模不超过驻留页数。τ 可由 World 启动选项 `residency_idle_s` 覆盖，缺省读应用环境。
  """
  def new(opts \\ []) do
    idle_s = Keyword.get(opts, :residency_idle_s, Application.get_env(:voxel_region, :residency_idle_s, @idle_retain_s))
    %{wanted: false, retired_pages: 0, last: %{status: :idle}, idle_ms: round(idle_s * 1000), idle: %{}, timer: nil}
  end

  @doc "合法生命周期边界请求一次维护，同回合多次请求合并。"
  def request(state), do: put_in(state.residency.wanted, true)

  @doc "工作集窗口到期：清掉已触发的定时器并请求一次维护；过期定时器忽略。"
  def wake(%{residency: %{timer: ref}} = state, ref), do: request(put_in(state.residency.timer, nil))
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
    idle_pages: map_size(state.residency.idle)})

  @doc "有维护请求时在当前World合法回合中固定退休和generation，再开放后续输入；装页任务在途时保留请求，待整批装页收口后再执行。"
  def maintain(%{residency: %{wanted: false}} = state), do: state

  def maintain(%{page_load: %{tasks: tasks}} = state) when map_size(tasks) > 0, do: state

  def maintain(state), do: maintain_now(put_in(state.residency.wanted, false), state.residency.idle_ms)

  @doc "显式维护入口（`World.maintain_residency/1`）：立即执行一次驻留闭包评估与退页，不因在途装页推迟、不等工作集窗口。"
  def maintain_immediate(state), do: maintain_now(put_in(state.residency.wanted, false), 0)

  defp maintain_now(state, idle_ms) do
    with {:ok, required, reasons} when required != :all <- required(state),
         {:ok, blocked} <- Pages.residency_closure(state, persistence_pages(state), []) do
      # 全量迁移只在首个已发布边界转为有限页集；其后一直由装页owner登记。
      resident = if state.resident == :all, do: MapSet.union(Pages.loaded_keys(state), required), else: state.resident
      unneeded = resident |> MapSet.union(state.page_load.staged) |> MapSet.difference(required) |> MapSet.difference(blocked)
      {candidates, idle} = settle_idle(state, unneeded, idle_ms)
      state = %{state | resident: resident}
      count = MapSet.size(candidates)
      state = if count == 0, do: state, else: state |> Pages.retire(candidates) |> Thermal.release_residency(candidates)
      if count > 0, do: Logger.info("voxel_page_retire pages=#{count} resident=#{MapSet.size(state.resident)} idle=#{map_size(idle)} published=#{state.page_store.published}")
      state = %{state | residency: %{state.residency | retired_pages: state.residency.retired_pages + count, idle: idle,
        last: %{status: :ready, required_pages: MapSet.size(required), reasons: reasons,
          persistent_blocked_pages: MapSet.size(blocked), retired_last: count, resident_pages: MapSet.size(state.resident)}}}
      arm(state, idle_ms)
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
  defp settle_idle(state, unneeded, idle_ms) do
    if MapSet.size(unneeded) == 0, do: {unneeded, %{}}, else: settle_idle(state, unneeded, idle_ms, Clock.monotonic(state))
  end

  defp settle_idle(state, unneeded, idle_ms, now) do
    since = Map.new(unneeded, &{&1, Map.get(state.residency.idle, &1, now)})
    {due, waiting} = Enum.split_with(since, fn {_page, at} -> now - at >= idle_ms end)
    {MapSet.new(due, &elem(&1, 0)), Map.new(waiting)}
  end

  # 仍有等待中的无需求页且没有在途定时器时，按最早到期时刻排一次唤醒，安静世界也会按时收回内存。
  defp arm(%{residency: %{timer: nil, idle: idle}} = state, idle_ms) when map_size(idle) > 0 do
    earliest = idle |> Map.values() |> Enum.min()
    ref = make_ref()
    Clock.send_after(state, self(), {:timeout, ref, :residency_idle}, max(earliest + idle_ms - Clock.monotonic(state), 0))
    put_in(state.residency.timer, ref)
  end

  defp arm(state, _idle_ms), do: state

  # 当前dirty和未发布cut各自拥有同一页内容的未持久版本；cut清空前不能将dirty=[]当持久确认。
  defp persistence_pages(state) do
    frozen = case state.page_store.cut do nil -> []; cut -> Pages.units_pages(cut.frozen, cut.units) end
    Enum.uniq(Pages.units_pages(state, Pages.dirty(state)) ++ frozen)
  end

end
