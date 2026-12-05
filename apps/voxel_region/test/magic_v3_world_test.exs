defmodule VoxelRegion.MagicV3WorldTest do
  @moduledoc """
  只测试：魔法 v3 服务端 World 运行时——通用速率耦合（`combustion_chem`）、`resp.adjust` 亮度突增增量广播、
  以及高能/大尺度物理多格热释放与精确 mJ 守恒。

  - 夹具：正式发布目录 v6（`Catalog.published_path/0`）、材料目录 `b1aca503…`、热环境 `environment-radiation.json`。
  - 验证入口：真实 `World.spell_intent/3`、热提交 `:thermal_commit`、飞行驱动 `:projectile_tick`、公开订阅与结构化日志。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias VoxelRegion.{Damage, OverlayLog, World}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.World.Structures
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Catalog.published_path()
  @external_resource @catalog
  @stone 11
  @wood 19
  @battery 42
  @box {{-2, -2, -2}, {2, 2, 2}}
  @simulation_box {{-8, 0, -4}, {12, 6, 10}}
  @cid 1001
  @other_cid 2002
  @battery_micro {20, 12, 4}

  defmodule FlightClock do
    @moduledoc "只测试：可由测试推进的服务器单调时钟（µs）。"
    def now(agent), do: Agent.get(agent, & &1)
  end

  defmodule ManualClock do
    @moduledoc "只测试：手动推进热提交的时钟。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0
    @impl true
    def schedule(_, _, _, _), do: make_ref()
    @impl true
    def cancel(_, _), do: false
  end

  defp dec(val) do
    {e, m} =
      Enum.find_value(0..15, fn e ->
        p = 10 ** e

        if rem(val, p) == 0 do
          m = div(val, p)
          if m <= 4095 and (e == 0 or m >= 410), do: {e, m}
        end
      end)

    <<e::4, m::12>>
  end

  defp setup_world(edits, ignite_cells \\ []) do
    root = Path.join(System.tmp_dir!(), "magic_v3_world_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    File.cp!(
      Path.join([@fixtures, "combustion", @properties <> ".json"]),
      Path.join(root, "properties.json")
    )

    File.cp!(
      Path.join([@fixtures, "combustion", "environment-radiation.json"]),
      Path.join(root, "environment.json")
    )

    File.cp!(@catalog, Path.join(root, "magic.json"))

    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: make_ref())
    w = start_world(root, clock)
    {:ok, _} = World.apply_edits(w, edits ++ [{{2, 1, 0}, @battery}])
    a = actor()
    {:ok, bat_row} = World.tool_intent(w, a, query(a, @battery_micro))

    burning_rows =
      for {x, y, z} <- ignite_cells do
        {:ok, wood_row} = World.tool_intent(w, a, query(a, {x * 8 + 4, y * 8 + 4, z * 8 + 4}))

        Map.merge(wood_row, %{
          temperature_kelvin: 700.0,
          burning: true,
          remaining_fuel_j: 48_000_000.0,
          power_w: 400_000.0
        })
      end

    seq = World.seq(w)
    :ok = stop_supervised(w_id(root))

    OverlayLog.File.append(Path.join(root, "overlay.log"), %{
      seq: seq + 1,
      entries: [],
      coarse: [],
      property_states: [
        Map.merge(bat_row, %{stored_j: 2.0e7, seq: seq + 1, request_id: 0})
        | Enum.map(burning_rows, &Map.merge(&1, %{seq: seq + 1, request_id: 0}))
      ]
    })

    w = start_world(root, clock)
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @simulation_box)

    %{
      w: w,
      root: root,
      a: a,
      clock: clock,
      catalog: Catalog.load(@catalog),
      digest: :crypto.hash(:sha256, File.read!(@catalog))
    }
  end

  defp w_id(root), do: {:world, root}

  defp start_world(root, clock) do
    start_supervised!(
      {World,
       source: Source,
       log: Log,
       root: root,
       observer: self(),
       name: nil,
       clock: {ManualClock, nil},
       server_clock: {FlightClock, clock},
       property_catalog_path: Path.join(root, "properties.json"),
       thermal_environment_path: Path.join(root, "environment.json"),
       magic_catalog_path: Path.join(root, "magic.json")},
      id: w_id(root)
    )
  end

  defp actor(extra \\ %{}) do
    a =
      %{
        cid: @cid,
        gate: self(),
        identity: make_ref(),
        refresh: &Actor.tool_context/2,
        eye: {0.5, 2.5, 0.5},
        feet: {0.5, 1.0, 0.5},
        tick_us: 16_667,
        controller: :player
      }
      |> Map.merge(extra)

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp next, do: System.unique_integer([:positive, :monotonic])
  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [@cid], @box)
  defp tick(c), do: Map.get(observe(c.w).thermal, :commit_tick, 0)

  test "自身促愈先验伤再扣费并在热提交后只发给当前角色" do
    c = setup_world([{{0, 0, 0}, @stone}])
    fund(c, 1)
    bytes = preset_bytes(c.catalog, "self_wound_repair")
    a = actor(%{position: {0.5, 1.9, 0.5}, life_generation: 3, body_repair_ready: false})
    c = %{c | a: a}
    {:ok, balance} = World.caster_state(c.w, @cid)
    assert {:error, :no_repairable_wound} = spell(c, @battery_micro, bytes, at: 2_000_000)
    assert {:ok, ^balance} = World.caster_state(c.w, @cid)

    a = actor(%{position: {0.5, 1.9, 0.5}, life_generation: 3, body_repair_ready: true})
    c = %{c | a: a}
    w = c.w
    World.caster_presence(w, @cid, :present)
    World.caster_presence(w, @other_cid, :present)
    subscribe(c)
    {_id, record} = cast_structure(c, @battery_micro, bytes, 3_000_000)
    assert %{anchor_type: 2, anchor_ref: <<0::96>>, origin: {0.5, 1.9, 0.5}} = record
    {_second, _record} = cast_structure(c, @battery_micro, bytes, 4_000_000)
    refute_received {:body_repair, ^w, _, _, _}
    commit(c)
    assert_receive {:body_repair, ^w, 3, effective_k, 0.5}, 1_000
    assert effective_k > 1.0 and effective_k <= 2.5
    refute_received {:body_repair, ^w, _, _, _}

    {:ok, spent_balance} = World.caster_state(w, @cid)
    :ok = stop_supervised(w_id(c.root))
    restored = start_world(c.root, c.clock)
    :ok = VoxelRegion.TestSupport.activate_simulation(restored, @simulation_box)
    assert {:ok, ^spent_balance} = World.caster_state(restored, @cid)
    World.caster_presence(restored, @cid, :present)
    commit(%{c | w: restored})
    assert_receive {:body_repair, ^restored, 3, effective_k, 0.5}, 1_000
    assert effective_k > 1.0 and effective_k <= 2.5
    refute_received {:body_repair, ^restored, _, _, _}
  end

  defp aim(a, {x, y, z}) do
    {ex, ey, ez} = a.eye
    {dx, dy, dz} = {(x + 0.5) / 8 - ex, (y + 0.5) / 8 - ey, (z + 0.5) / 8 - ez}
    n = :math.sqrt(dx * dx + dy * dy + dz * dz)
    {dx / n, dy / n, dz / n}
  end

  defp query(a, micro) do
    seq = next()

    %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      tool_id: 1,
      direction: aim(a, micro),
      micro: micro,
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }
  end

  defp spell(c, micro, bytes, opts) do
    {:ok, target} = World.tool_intent(c.w, c.a, query(c.a, micro))
    seq = next()

    req =
      %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: Keyword.get(opts, :action, 1),
        catalog_digest: c.digest,
        direction: Keyword.get(opts, :direction, aim(c.a, micro)),
        program: bytes
      }
      |> Map.merge(Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    at = Keyword.get(opts, :at, seq * 1_000_000)

    VoxelRegion.TestSupport.spell(
      c.w,
      Map.merge(c.a, %{received_us: at, clock_node: node()}),
      req
    )
  end

  defp draw(energy_j), do: <<2, 0, 1, 0::16, dec(energy_j)::binary>>

  defp fund(c, times) do
    for i <- 1..times do
      assert {:ok, %{outcome: nil}} = spell(c, @battery_micro, draw(2_000_000), at: i * 1_000_000)
    end
  end

  defp subscribe(c) do
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, @box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, snapshot}, 5_000
    snapshot
  end

  defp cast_structure(c, micro, bytes, at) do
    assert {:ok, %{outcome: nil}} = spell(c, micro, bytes, at: at)

    assert_receive {:canonical_delta,
                    %{transaction: %{casts: %{@cid => %{live: 0, outcome: 0}}} = txn}},
                   5_000

    assert [{id, record}] = Map.to_list(Map.fetch!(txn, :structures))
    {id, record}
  end

  defp commit(c) do
    before = tick(c)
    send(c.w, :thermal_commit)

    Enum.reduce_while(1..500, nil, fn _, _ ->
      if tick(c) > before do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "热提交超时"))
  end

  defp commit_plain(c) do
    before = observe(c.w).thermal.elapsed_s
    send(c.w, :thermal_commit)

    Enum.reduce_while(1..500, nil, fn _, _ ->
      if observe(c.w).thermal.elapsed_s > before do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "纯热提交超时"))
  end

  defp assert_accounts_closed(thermal) do
    stored = Map.get(thermal, :structure_stored_mj, 0)
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    radiated = Map.get(thermal, :anima_radiated_mj, 0)
    leak_heat = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    gap = created + heat_in - (light + radiated + leak_heat + released + body + stored)
    assert gap == 0, "结构整数账不闭合 gap=#{gap}: #{inspect(Map.take(thermal, [:structure_stored_mj | Structures.accounts()]))}"
  end

  defp preset_bytes(catalog, id), do: Enum.find(catalog.presets, &(&1.id == id)).program

  # 附着在表面的速率耦合结构（block 1000x1000x1000mm = 2m 覆盖共处木格，可选定时终止）。
  defp rate_program(rate_k_bp, duration_cs \\ nil) do
    rules =
      if duration_cs do
        <<1, 0, 1, 35::16, duration_cs::16, 0xFF, 1, 44::16, 0>>
      else
        <<0>>
      end

    <<2, 1, 1, 8::16, 0xFF, 0,
      1, 2::16, 1, 800::16, 800::16, 800::16, 0::16,
      1, 62::16, 1, rate_k_bp::16,
      1, 27::16, dec(200_000)::binary,
      0>> <> rules
  end

  defp wood_key({x, y, z}), do: {0, {x * 8, y * 8, z * 8}, 1, {0, 0}, @wood}

  test "通用速率耦合（combustion_chem）：4x 加速与 0.25x 阻燃对比、燃料总能量严格守恒、结构终止即恢复 1x、保护区格自动跳过" do
    ground = for x <- -4..6, z <- -2..6, do: {{x, 0, z}, @stone}
    wood_cell = {0, 1, 3}
    wood_micro = {4, 12, 28}
    protected_wood = {1, 1, 3}
    key = wood_key(wood_cell)

    # 对照组 1：基准 1.0x 燃烧
    c_base = setup_world(ground ++ [{wood_cell, @wood}], [wood_cell])
    before_base = Map.fetch!(:sys.get_state(c_base.w).damage, key)
    comb_before_base = observe(c_base.w).thermal.combustion_j
    commit_plain(c_base)
    after_base = Map.fetch!(:sys.get_state(c_base.w).damage, key)
    burned_base = before_base.remaining_fuel_j - after_base.remaining_fuel_j
    comb_delta_base = observe(c_base.w).thermal.combustion_j - comb_before_base
    assert_in_delta burned_base, 200_000.0, 1_000.0
    assert_in_delta comb_delta_base, burned_base, 1.0

    # 实验组 2：4.0x 加速（40000 bp），含 1 个他人保护区木格（不得被调制），0.5 s 后定时终止恢复 1.0x
    c_fast = setup_world(ground ++ [{wood_cell, @wood}, {protected_wood, @wood}], [wood_cell])
    fund(c_fast, 2)
    {:ok, _} = World.author_regions(c_fast.w, [%{holder: {:character, @other_cid}, min: {1, 3}, max: {1, 3}}])
    subscribe(c_fast)

    before_fast = Map.fetch!(:sys.get_state(c_fast.w).damage, key)
    comb_before_fast = observe(c_fast.w).thermal.combustion_j
    {_sid, _rec} = cast_structure(c_fast, wood_micro, rate_program(40_000, 50), 10_000_000)

    # 校验 rate_modifiers 包含 wood_cell（k=4.0）且排除他人保护区 protected_wood
    mods = Structures.rate_modifiers(:sys.get_state(c_fast.w))
    assert_in_delta mods[wood_cell][:combustion_chem], 4.0, 1.0e-6
    refute Map.has_key?(mods, protected_wood)

    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log(fn ->
        commit(c_fast)
      end)

    assert log =~ "voxel_rate_coupling block=combustion_chem"

    after_fast = Map.fetch!(:sys.get_state(c_fast.w).damage, key)
    burned_fast = before_fast.remaining_fuel_j - after_fast.remaining_fuel_j
    comb_delta_fast = observe(c_fast.w).thermal.combustion_j - comb_before_fast

    # 4.0x 燃烧消耗约 4 倍燃料（800 kJ / 0.5 s），且消耗的化学燃料严格等于释出的燃烧热！
    assert_in_delta burned_fast, 4.0 * burned_base, 2_000.0
    assert_in_delta comb_delta_fast, burned_fast, 1.0
    # 写回真值的 power_w 恒为材料基准 400 kW（不把瞬时倍率持久化进真值）。
    assert_in_delta after_fast.power_w, 400_000.0, 1.0e-6

    # 若活跃燃烧引发的 rate_disturbance_env 使首拍越线失准（读数保持待决），继续推进直至定时释放终止；
    # 终止后结构清空，下一拍立即恢复 1.0x（200 kJ / 0.5 s）！
    Enum.reduce_while(1..10, nil, fn _, _ ->
      if observe(c_fast.w).structures == %{}, do: {:halt, :ok}, else: (commit(c_fast); {:cont, nil})
    end)

    assert observe(c_fast.w).structures == %{}
    assert_accounts_closed(observe(c_fast.w).thermal)

    before_restore = Map.fetch!(:sys.get_state(c_fast.w).damage, key)
    commit_plain(c_fast)
    after_restore = Map.fetch!(:sys.get_state(c_fast.w).damage, key)
    assert_in_delta before_restore.remaining_fuel_j - after_restore.remaining_fuel_j, 200_000.0, 1_000.0

    # 实验组 3：0.25x 阻燃（2500 bp）
    c_slow = setup_world(ground ++ [{wood_cell, @wood}], [wood_cell])
    fund(c_slow, 2)
    subscribe(c_slow)
    before_slow = Map.fetch!(:sys.get_state(c_slow.w).damage, key)
    {_sid, _rec} = cast_structure(c_slow, wood_micro, rate_program(2_500), 10_000_000)
    commit(c_slow)
    after_slow = Map.fetch!(:sys.get_state(c_slow.w).damage, key)
    burned_slow = before_slow.remaining_fuel_j - after_slow.remaining_fuel_j
    assert_in_delta burned_slow, 0.25 * burned_base, 1_000.0
    assert_accounts_closed(observe(c_slow.w).thermal)
  end

  test "sky_pillar（天火柱）：1.5 s 触发 resp.adjust 立即广播亮度突增增量，随后自然燃尽以 exhausted 消散（无末尾引爆）且整数账严格闭合" do
    ground = for x <- -4..6, z <- -2..6, do: {{x, 0, z}, @stone}
    c = setup_world(ground)
    fund(c, 3)
    subscribe(c)

    target_micro = {4, 7, 24}
    {id, birth} = cast_structure(c, target_micro, preset_bytes(c.catalog, "sky_pillar"), 10_000_000)
    assert birth.glow_w == 40_000.0

    # 推进 3 拍（1.5 s）：Rule 0 触发 resp.adjust(glow.power, 400000 W)，立即发出 StructureState 增量！
    commit(c)
    commit(c)
    commit(c)

    # 收集收到的状态增量，确认出现亮度突增（u16 饱和至 65535）且结构仍运行中。
    deltas =
      Stream.repeatedly(fn ->
        receive do
          {:canonical_delta, %{transaction: %{structure_states: states}}} when is_map(states) ->
            Map.get(states, id)
        after
          50 -> nil
        end
      end)
      |> Enum.take_while(&(&1 != nil))

    assert Enum.any?(deltas, &(&1.glow_w == 400_000.0)), "未收到亮度突增状态增量：#{inspect(deltas)}"
    assert observe(c.w).structures[id].glow_w == 400_000.0

    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log(fn ->
        # 持续燃烧直至 1.2 MJ 自然耗尽熄灭（最多 10 拍 = 5.0 s）
        Enum.reduce_while(1..10, nil, fn _, _ ->
          if Map.has_key?(observe(c.w).structures, id) do
            commit(c)
            {:cont, nil}
          else
            {:halt, :ok}
          end
        end)
      end)

    assert observe(c.w).structures == %{}
    assert log =~ "voxel_structure_end"
    assert log =~ "live=3 type=exhausted", "期望自然燃尽熄灭 live=3 type=exhausted，而非引爆：#{log}"
    refute log =~ "type=released"
    assert_accounts_closed(observe(c.w).thermal)
  end

  test "explosion（爆裂）：直接在瞄准目标表面成形并当场触发多格高能热释放，多格升温、他人保护区零受热、整数 mJ 账严格闭合" do
    # 在 y = 0 铺石地面，z = 4 建木靶墙，其中 (3, 1, 4) 列归他人保护区。
    ground = for x <- -4..6, z <- -2..6, do: {{x, 0, z}, @stone}
    wall = for x <- 0..4, y <- 1..2, do: {{x, y, 4}, @wood}
    c = setup_world(ground ++ wall)
    fund(c, 3)

    protected_cell = {3, 1, 4}
    {:ok, _} = World.author_regions(c.w, [%{holder: {:character, @other_cid}, min: {3, 4}, max: {3, 4}}])
    subscribe(c)

    # 瞄准 (2, 1, 4) 木墙：explosion 通过 anchor.surface 直接在目标表面成形，不经手部投掷飞行
    target_micro = {20, 12, 36}
    {id, birth} = cast_structure(c, target_micro, preset_bytes(c.catalog, "explosion"), 10_000_000)
    refute :flying in birth.status
    assert birth.glow_w == 200_000.0

    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log(fn ->
        # 首拍热提交（0.5 s >= 10 cs）立即触发 cond.timer -> resp.release 当场引爆
        commit(c)
      end)

    refute Map.has_key?(observe(c.w).structures, id)
    assert log =~ "voxel_structure_end"
    assert Regex.match?(~r/cells=([2-9]|[1-9]\d+)/, log), "期望多格释放日志 cells=N (N>1)：#{log}"

    # 核对多个可写格收到有限热源，他人保护区格 (3, 1, 4) 零热源！
    sources = :sys.get_state(c.w).thermal.sources
    assert map_size(sources) > 1
    refute Map.has_key?(sources, protected_cell)

    # 整数 mJ 结构账严格闭合（gap == 0）
    assert_accounts_closed(observe(c.w).thermal)

    # 再推一拍纯热提交（结构已终止），确认多个可写木/石格真实升温（> 310 K），保护区木格保持常温！
    commit_plain(c)
    state = :sys.get_state(c.w)

    heated_woods =
      for {{0, _, _, _, @wood}, row} <- state.damage,
          Map.get(row, :temperature_kelvin, 293.15) > 310.0,
          do: Damage.macro(row)

    heated_all =
      for {{0, _, _, _, _}, row} <- state.damage,
          Map.get(row, :temperature_kelvin, 293.15) > 310.0,
          do: Damage.macro(row)

    assert length(heated_woods) >= 2
    assert length(heated_all) >= 4
    refute protected_cell in heated_all
    assert_accounts_closed(observe(c.w).thermal)
  end
end
