defmodule VoxelRegion.ResidencyRequiredTest do
  @moduledoc """
  只测试：已有 owner 错误时不构造无用的驻留闭包，且保留显式阻退。
  纯合法输入，不启动 World／数据库；单 MFA 只记录独立进程的调用次数。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.World.{PageLoad, Pages, Residency}

  test "owner 显式错误直接阻退，不先展开观察或准备的整树闭包；GeneratedStore 静息热环境正常放行" do
    state = %{
      source: VoxelRegion.GeneratedStore,
      thermal: %{active: false, sources: %{}, config: %{}},
      thermal_work: %{VoxelRegion.ThermalWork.new() | pending: MapSet.new(), electric: MapSet.new(), burning: %{}},
      thermal_run: nil,
      bodies: %{}, damage: %{}, properties: %{materials: %{}}, seq: 0, thermal_quiet_seq: 0,
      liquid_active: MapSet.new(), liquid_bounds: nil, pending_casts: %{1 => %{}}, magic: nil,
      canonical_subs: %{self() => {{-2, 1, -3}, {-1, 2, -2}}}, replica_subs: %{},
      simulation_windows: %{}, input_ready: :queue.new(), input_current: nil,
      page_load: PageLoad.new(), pages: Pages.new(), instances: %{},
      refined_region_owners: %{}, macro_owner_regions: %{},
      attachment_regions: %{}, attachment_owners: %{}
    }

    # 方案 A：GeneratedStore 静息时 Thermal 返回 {:ok, _}，不再全局一票否决；
    # 任一真实 owner 报错（如 pending_casts 缺 magic 目录）仍短路，不展开观察闭包。
    error = {:error, {:casting, :pending_cast_without_magic_catalog}}
    {result, calls} = count_closures(fn -> Residency.required(state) end)
    assert result == error
    assert calls == 0

    # 全量准备也不能隐藏 owner 的具体阻退原因；两者均禁止退休。
    all = put_in(state.page_load.sim, %{request: :all})
    assert Residency.required(all) == error
  end

  test "多条准备项合并只求一次闭包，且高密度 macro_region_owners 页不再线性扫描整页宏格" do
    # 构造 5 万个宏格同属少数实例（复现青岚如园单页十万格预制件场景）
    dense_page = {60, 4, 2}
    sibling_page = {61, 4, 2}
    root = {14614, 1}
    child = {14614, 2}
    aid = 9001

    dense_cells =
      for i <- 0..49_999, into: %{} do
        {{60 * 64 + rem(i, 64), 4 * 64 + rem(div(i, 64), 64), 2 * 64 + div(i, 4096)}, child}
      end

    pages =
      Pages.new()
      |> Map.put(:home_instances, %{dense_page => MapSet.new([root])})
      |> Map.put(:covers, %{root => MapSet.new([dense_page, sibling_page])})

    preps =
      for i <- 1..8, into: %{} do
        {make_ref(),
         %{
           needs: {[{0, dense_page}], [{0, {60 + rem(i, 2), 4, 2}}], [child]}
         }}
      end

    state = %{
      source: VoxelRegion.GeneratedStore,
      thermal: %{active: false, sources: %{}, config: %{}},
      thermal_work: %{VoxelRegion.ThermalWork.new() | pending: MapSet.new(), electric: MapSet.new(), burning: %{}},
      thermal_run: nil,
      bodies: %{}, damage: %{}, properties: %{materials: %{}}, seq: 0, thermal_quiet_seq: 0,
      liquid_active: MapSet.new(), liquid_bounds: nil, pending_casts: %{}, magic: nil,
      canonical_subs: %{}, replica_subs: %{},
      simulation_windows: %{}, input_ready: :queue.new(), input_current: nil,
      page_load: %{PageLoad.new() | preparations: preps},
      pages: pages,
      instances: %{
        root => %{parent_id: {0, 0}},
        child => %{parent_id: root}
      },
      refined_region_owners: %{},
      macro_owner_regions: %{dense_page => dense_cells},
      macro_region_owners: %{dense_page => %{child => 50_000}},
      attachment_regions: %{dense_page => %{{0, 0, {0, 0, 0}} => {aid, 11}}},
      attachment_region_aids: %{dense_page => %{aid => 1}},
      attachment_owners: %{aid => {child, 0}},
      beacons: %{}
    }

    {{elapsed_us, result}, calls} =
      count_closures(fn -> :timer.tc(fn -> Residency.required(state) end) end)

    assert {:ok, required, reasons} = result
    assert MapSet.member?(required, {0, dense_page})
    assert MapSet.member?(required, {0, sibling_page})
    assert reasons.preparing == MapSet.size(required)
    # 8 个并发准备项合并为单次闭包调用（不再重复求 8 次），且空 owner 不触发无用闭包
    assert calls == 1
    # 读索引 O(unique owners) 应在毫秒级完成，而不是枚举 50,000 个宏格
    assert elapsed_us < 100_000

    # 装页任务在途时，自动 Residency.maintain 保留 wanted 标志并跳过无效闭包，待任务清空后立刻执行
    # （τ = 0：每个边界立即求值，不受采样周期合并影响）
    with_task =
      state
      |> Map.merge(%{residency: Residency.new(residency_idle_s: 0), page_store: %{cut: nil, published: 0}, resident: MapSet.new(), retire_epoch: 0})
      |> put_in([:page_load, :tasks], %{make_ref() => %{entries: []}})
      |> Residency.request()

    {deferred, task_calls} = count_closures(fn -> Residency.maintain(with_task) end)
    assert task_calls == 0
    assert deferred.residency.wanted == true

    cleared = put_in(deferred, [:page_load, :tasks], %{})
    {maintained, after_calls} = count_closures(fn -> Residency.maintain(cleared) end)
    assert after_calls >= 1
    assert maintained.residency.wanted == false
    assert maintained.residency.last.status == :ready
  end

  defp count_closures(action) do
    mfa = {Pages, :residency_closure, 3}
    assert {:module, Pages} = Code.ensure_loaded(Pages)
    parent = self()
    {worker, monitor} = spawn_monitor(fn ->
      receive do
        :run ->
          send(parent, {:result, self(), action.()})
          receive do: (:stop -> :ok)
      end
    end)
    sessions = :trace.session_info(:all)
    session = :trace.session_create(:residency_required_calls, self(), [])

    try do
      assert :trace.function(session, mfa, true, [:local]) == 1
      assert :trace.process(session, worker, true, [:call, :arity]) == 1
      send(worker, :run)
      result = receive do
        {:result, ^worker, result} -> result
      after
        5_000 -> flunk("驻留需求纯计算没有完成")
      end
      marker = :trace.delivered(session, worker)
      {result, drain(worker, mfa, marker, 0)}
    after
      :trace.process(session, worker, false, [:call, :arity])
      assert :trace.function(session, mfa, false, [:local]) == 1
      assert :trace.info(session, worker, :flags) == {:flags, []}
      assert :trace.info(session, mfa, :traced) == {:traced, false}
      marker = :trace.delivered(session, worker)
      assert drain(worker, mfa, marker, 0) == 0
      assert :trace.session_destroy(session)
      assert :trace.session_info(worker) == []
      assert :trace.session_info(:all) == sessions
      send(worker, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
    end
  end

  defp drain(worker, mfa, marker, calls) do
    receive do
      {:trace, ^worker, :call, ^mfa} -> drain(worker, mfa, marker, calls + 1)
      {:trace_delivered, ^worker, ^marker} -> calls
    after
      1_000 -> flunk("驻留闭包 trace 投递屏障未完成")
    end
  end
end
