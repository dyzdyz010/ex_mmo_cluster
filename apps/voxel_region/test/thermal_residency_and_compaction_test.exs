defmodule VoxelRegion.ThermalResidencyAndCompactionTest do
  @moduledoc """
  只测试（2.1 + 2.2）：验证热域驻留去耦合、槽位/几何压紧、单调退休 epoch 与方案 A 退页。

  覆盖 5 条曾导致生产内存只增不减的契约：
  1. `held_cells` 只钉住当前活节点（`work.cells` ∪ `domain.table`），远端持续有火时历史冷却格 `domain.cells` 不再钉页；
  2. `rebuild_work` 直接派生真实 `pending` 集合，安静世界含普通冷却属性行不再全量阻退；
  3. 空蓄能石（`stored_j: 0.0`）不再由 `work.electric` 永久钉页，有储能种子仍正常保有；
  4. `ThermalWork.refresh/4` 在整域收缩时裁剪 `geometry`，`ThermalDomain.sparse?/2` 在稀疏时触发安全压紧；
  5. `retire_epoch` 保持 $O(1)$ 内存且拒收旧代次装页 token，无 ABA。
  """
  use ExUnit.Case, async: true

  @moduletag :t0

  alias VoxelRegion.{Damage, ThermalDomain, ThermalWork}
  alias VoxelRegion.World.{Pages, Thermal}

  defp base_state do
    %{
      source: VoxelRegion.GeneratedStore,
      thermal: %{
        active: false,
        sources: %{},
        config: %{
          "ambient_kelvin" => 293.15,
          "environment_w_per_m2_k" => 10.0,
          "tolerance_kelvin" => 0.1,
          "circuit_min_power_w" => 0.0,
          "emissivity" => 0.0,
          "view_range_cells" => 8
        }
      },
      thermal_work: %{
        ThermalWork.new()
        | pending: MapSet.new(),
          electric: MapSet.new(),
          burning: %{}
      },
      thermal_run: nil,
      bodies: %{},
      damage: %{},
      attachments: %{},
      properties: %{
        materials: %{
          11 => %{
            "heat_capacity_per_macro" => 1000.0,
            "thermal_conductivity" => 2.0,
            "max_hp_per_macro" => 100.0,
            "defense" => 1.0
          },
          42 => %{
            "battery_volts_per_m" => 24.0,
            "battery_energy_per_macro_j" => 1000.0,
            "max_hp_per_macro" => 100.0,
            "defense" => 1.0
          }
        }
      },
      liquid_units: %{},
      liquid_bounds: nil,
      seq: 0,
      thermal_quiet_seq: 0
    }
  end

  test "A 镇持续有火时，B 镇已冷却离域的历史 domain.cells 不再被 held_cells 钉住" do
    town_a = {0, 0, 0}
    town_b = {640, 0, 0}

    state =
      base_state()
      |> put_in([:thermal, :active], true)
      |> put_in([:thermal, :sources], %{town_a => %{remaining_j: 1000.0}})
      |> put_in([:thermal_work, :cells], MapSet.new([town_a]))
      |> put_in(
        [:thermal_work, :domain],
        %{
          pending: false,
          table: %{{0, {0, 0, 0}} => %{cell: town_a, cells: [town_a]}},
          # B 镇是只增不删的历史编号，不再位于 work.cells 或 domain.table。
          cells: %{town_a => 0, town_b => 1}
        }
      )

    assert {:ok, {keys, [], []}} = Thermal.residency_dependencies(state)
    assert {0, {0, 0, 0}} in keys
    refute {0, {10, 0, 0}} in keys
  end

  test "rebuild_work 直接派生真实 pending，安静世界含普通冷属性行不阻退" do
    cold_row = %{
      micro: {5120, 0, 0},
      granularity: 0,
      owner: {0, 0},
      incarnation: 0,
      material: 11,
      hp: 100.0,
      max_hp: 100.0,
      temperature_kelvin: 293.15
    }

    key = Damage.key(cold_row)
    state = %{base_state() | damage: %{key => cold_row}} |> Thermal.rebuild_work()

    assert state.thermal_work.pending == MapSet.new()
    assert {:ok, {[], [], []}} = Thermal.residency_dependencies(state)
  end

  test "空蓄能石不钉页，有储能或待清电观察的蓄能石仍保有页" do
    empty_battery = %{
      micro: {5120, 0, 0},
      granularity: 0,
      owner: {0, 0},
      incarnation: 0,
      material: 42,
      stored_j: 0.0
    }

    charged_battery = %{
      micro: {10240, 0, 0},
      granularity: 0,
      owner: {0, 0},
      incarnation: 0,
      material: 42,
      stored_j: 12.0
    }

    empty_key = Damage.key(empty_battery)
    charged_key = Damage.key(charged_battery)

    state =
      %{base_state() | damage: %{empty_key => empty_battery, charged_key => charged_battery}}
      |> Thermal.rebuild_work()

    assert {:ok, {keys, [], []}} = Thermal.residency_dependencies(state)
    # 5120 micro -> macro 640 -> region 10；10240 micro -> macro 1280 -> region 20。
    refute {0, {10, 0, 0}} in keys
    assert {0, {20, 0, 0}} in keys
  end

  test "ThermalWork.refresh 整域收缩时裁剪 geometry，ThermalDomain.sparse? 检测稀疏槽位" do
    work = %{ThermalWork.new() | cells: MapSet.new([{0, 0, 0}, {10, 0, 0}]), geometry: %{{0, 0, 0} => [], {10, 0, 0} => []}}
    plan = %{seeds: MapSet.new([{0, 0, 0}]), cells: MapSet.new([{0, 0, 0}]), missing: MapSet.new(), grown: nil, exact: true, burning: %{}}
    {next, _rebuild?} = ThermalWork.refresh(work, plan, work.geometry, %{})
    assert Map.keys(next.geometry) == [{0, 0, 0}]

    sparse_domain = %{
      pending: false,
      slots: Map.new(1..100, &{{0, {&1, 0, 0}}, &1}),
      table: %{{0, {1, 0, 0}} => %{contacts: []}},
      sights: %{},
      cells: Map.new(1..100, &{{&1, 0, 0}, &1})
    }

    assert ThermalDomain.sparse?(sparse_domain, 1)
    refute ThermalDomain.sparse?(%{sparse_domain | pending: true}, 1)
    assert ThermalDomain.stats(sparse_domain) == %{
             live_slots: 1,
             allocated_slots: 100,
             allocated_cells: 100,
             pending: false
           }

    # 健康静止小火：15 个活节点通过 1-ring 接触各引用 4 个域外伙伴（共 75 个有效槽位，均被当前 table 引用），
    # 不得误判为稀疏而反复触发整域重建！
    healthy_table =
      for i <- 1..15, into: %{} do
        contacts = for j <- 1..4, do: {{0, {100 + i * 10 + j, 0, 0}}, 1.0}
        {{0, {i, 0, 0}}, %{contacts: contacts}}
      end

    healthy_slots =
      healthy_table
      |> Enum.flat_map(fn {k, %{contacts: cs}} -> [k | Enum.map(cs, &elem(&1, 0))] end)
      |> Enum.with_index()
      |> Map.new()

    healthy_domain = %{
      pending: false,
      slots: healthy_slots,
      table: healthy_table,
      sights: %{},
      cells: Map.new(1..15, &{{&1, 0, 0}, &1})
    }

    assert map_size(healthy_domain.slots) == 75
    refute ThermalDomain.sparse?(healthy_domain, 15)
  end

  test "冷 HP 损伤页重载（touch_loaded）与安静世界 begin 休眠路径均不把普通冷行留在 pending 里钉页" do
    cold_hp_row = %{
      micro: {5120, 0, 0},
      granularity: 0,
      owner: {0, 0},
      incarnation: 0,
      material: 11,
      hp: 50.0,
      max_hp: 100.0
    }

    key = Damage.key(cold_hp_row)
    state = %{base_state() | damage: %{key => cold_hp_row}} |> Thermal.touch_loaded([cold_hp_row])
    assert state.thermal_work.pending == MapSet.new()
    assert state.thermal.active == false
    assert {:ok, {[], [], []}} = Thermal.residency_dependencies(state)

    # 即使在热步进行中（work.hot 含原生求解器刚加热、尚未 flush 到 damage 的新格），touch_loaded 冷页绝不得擦除 work.hot！
    newly_heated = {1, 0, 0}
    in_step = put_in(state.thermal_work.hot, MapSet.new([newly_heated]))
    after_cold_stage = Thermal.touch_loaded(in_step, [cold_hp_row])
    assert MapSet.member?(after_cold_stage.thermal_work.hot, newly_heated)

    # 即使运行时事务把普通冷 HP 行记入 pending，安静世界下一次 begin/2 休眠收缩后也不得继续钉页
    dirty_pending = put_in(state.thermal_work.pending, MapSet.new([key]))
    rested = Thermal.begin(dirty_pending, 1_000)
    assert rested.thermal_run == nil
    assert rested.thermal_work.pending == MapSet.new()
    assert {:ok, {[], [], []}} = Thermal.residency_dependencies(rested)
  end

  test "辐射视距超过单页 64 宏格时按轴向扩展种子页，常规 8 格视距零额外开销" do
    hot_cell = {10, 10, 10}

    short_state =
      base_state()
      |> put_in([:thermal, :active], true)
      |> put_in([:thermal, :config, "emissivity"], 0.9)
      |> put_in([:thermal, :config, "view_range_cells"], 8)
      |> put_in([:thermal_work, :hot], MapSet.new([hot_cell]))

    short_seeds = Thermal.seed_keys(short_state)
    assert {0, {0, 0, 0}} in short_seeds
    refute {0, {1, 0, 0}} in short_seeds

    long_state = put_in(short_state, [:thermal, :config, "view_range_cells"], 80)
    long_seeds = Thermal.seed_keys(long_state)
    assert {0, {0, 0, 0}} in long_seeds
    # 2 * 80 = 160 格 -> extra_radius = ceil(160/64) - 1 = 2，覆盖主视线 + 伙伴二次视线（含对角 L 折线）
    assert {0, {2, 0, 0}} in long_seeds
    assert {0, {1, 0, 1}} in long_seeds
    assert {0, {-2, 0, 0}} in long_seeds
  end

  test "Pages.adopt 用单调 retire_epoch 拒收旧 token，无页数增长也无 ABA" do
    state = %{resident: MapSet.new(), retire_epoch: 3, instances: %{}, attachment_owners: %{}, pages: Pages.new()}
    {next, _, _} = Pages.adopt(state, [{{0, {0, 0, 0}}, 2}], [], %{})
    refute Pages.resident?(next, {0, {0, 0, 0}})
  end
end
