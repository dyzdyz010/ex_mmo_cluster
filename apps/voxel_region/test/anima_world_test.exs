defmodule VoxelRegion.AnimaWorldTest do
  @moduledoc """
  只测试（Test-only）：灵炁场 S1b / U-1a——真实 World 里的〈聚〉（`energy.gather`）与〈取〉（`energy.draw`）
  双目标并存结算、独立效率（蓄能石 0.95 / 灵炁 0.9）、场账整数 mJ 闭合、回补与兑现、冷重启（日志回放 + 检查点）、
  页表示（段编码 11 与装页需求）、场空中断、U4 移动不打断前摇计划与出手时刻手边点，以及 A3 保护区跳过与地块权限边界。

  - **目录夹具**：材料 `b1aca503…`，Test-only 含〈聚〉与 `anima` 段的魔法 v5 目录
    `test/fixtures/magic/1338b18e….json`（φ₀ = 2000 J/m³、τ = 600 s、ε = 1 J、r = 4 m、
    P_gather = 20 000 W、蓄能石 `caster.draw_efficiency = 0.95`、灵炁 `anima.draw_efficiency = 0.9`、
    b₀ = 1000 W、release_lead_s = 0.3 s、pose == rest_pose）。
  - **时间线**：以 `:atomics` 注入可控 `server_clock`，精确推进 τ = 600 s 验证闭式回补与兑现，
    不依赖墙钟等待。
  - **期望来源**：全部手算（不调用 `Cost` / `AnimaField` 推导期望）。
    - 手边点 `(1.0, 2.5, 0.5)`，半径 4 m 球内恰有 256 格，静息总量 512 000 J（512 000 000 mJ）。
    - 50 kJ 报价 2 800 000 mJ、前摇 2.8 s；500 kJ 报价 25 300 000 mJ、前摇 25.3 s。
    - 〈取〉报价 560 750 mJ（560.75 J，附录 A.12 / `quote-v2-samples.json`）。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.World.Pages
  alias VoxelRegion.TestSupport.{Actor, Log, PageInvariant, Source}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @gather_catalog "1338b18efa9c1499667f84a648c4758eabb3df2fdf1f74d89317336330fa2dd5"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Path.join([@fixtures, "magic", @gather_catalog <> ".json"])
  @external_resource @catalog

  @gather_50kj Base.decode16!("020001003d21f4", case: :lower)
  @gather_500kj Base.decode16!("020001003d31f4", case: :lower)

  @stone 11
  @battery 42
  @anima_stone 91
  @cid 1001
  @box {{-1, -1, -1}, {2, 2, 2}}
  @tau_us 600_000_000

  # 只测试可控服务器时间线：注入 World 的 `:server_clock`（`MmoContracts.ServerTime.server_us/1` 同接口）。
  defmodule Clock do
    def new(us \\ 0) do
      ref = :atomics.new(1, signed: true)
      :atomics.put(ref, 1, us)
      ref
    end

    def now(ref), do: :atomics.get(ref, 1)
    def advance(ref, delta_us), do: :atomics.add(ref, 1, delta_us)
  end

  setup do
    root = Path.join(System.tmp_dir!(), "anima_world_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    # 只测试夹具：在既有属性目录副本上追加材料 91 聚灵石（复制石 11 基础字段 + anima_capacity: 500）。
    props =
      Path.join([@fixtures, "combustion", @properties <> ".json"])
      |> File.read!()
      |> Jason.decode!()

    stone = Enum.find(props["materials"], &(&1["material_id"] == @stone))

    anima_stone =
      stone
      |> Map.put("material_id", @anima_stone)
      |> Map.put("display_name", "Anima Stone")
      |> Map.put("anima_capacity", 500)

    File.write!(
      Path.join(root, "properties.json"),
      Jason.encode!(Map.update!(props, "materials", &(&1 ++ [anima_stone])))
    )

    File.cp!(
      Path.join([@fixtures, "combustion", "environment-radiation.json"]),
      Path.join(root, "environment.json")
    )

    File.cp!(@catalog, Path.join(root, "magic.json"))
    clock = Clock.new(0)
    w = start(root, clock)

    ground = for x <- -4..20, z <- -4..4, do: {{x, 0, z}, @stone}
    {:ok, _} = World.apply_edits(w, ground)

    a = actor(@cid, {0.5, 2.5, 0.5}, {0.5, 1.0, 0.5})

    %{
      w: w,
      root: root,
      clock: clock,
      a: a,
      digest: :crypto.hash(:sha256, File.read!(@catalog))
    }
  end

  defp start(root, clock) do
    start_supervised!(
      {World,
       [
         source: Source,
         log: Log,
         root: root,
         observer: self(),
         name: nil,
         server_clock: {Clock, clock},
         property_catalog_path: Path.join(root, "properties.json"),
         thermal_environment_path: Path.join(root, "environment.json"),
         magic_catalog_path: Path.join(root, "magic.json")
       ]},
      id: :world
    )
  end

  defp restart(c) do
    :ok = stop_supervised(:world)
    start(c.root, c.clock)
  end

  defp actor(cid, eye, feet) do
    a = %{
      cid: cid,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: eye,
      feet: feet,
      tick_us: 16_667,
      controller: :player
    }

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp next, do: System.unique_integer([:positive, :monotonic])

  defp snapshot(w, cids \\ [@cid]), do: World.simulation_snapshot(w, cids, @box)
  defp observe(w, cids \\ [@cid]), do: VoxelRegion.TestSupport.observe(w, cids, @box)
  defp energy(w, cid \\ @cid), do: elem(World.caster_state(w, cid), 1).energy_j

  defp damage_cell(obs, {x, y, z}),
    do:
      Enum.find(
        Map.values(obs.damage),
        &(&1.granularity == 0 and &1.micro == {x * 8, y * 8, z * 8})
      )

  # 〈取〉程序（设计 §11.4.1）：version 2、kind 0、n_act 1、下标 0、`energy_j` 槽规范 dec。
  defp draw_bytes(energy_j) do
    e = Enum.find(0..15, &(rem(energy_j, 10 ** &1) == 0 and div(energy_j, 10 ** &1) <= 4095))
    <<2, 0, 1, 0::16, e::4, div(energy_j, 10 ** e)::12>>
  end

  defp aim(caster, {x, y, z}) do
    {ex, ey, ez} = caster.eye
    {dx, dy, dz} = {(x + 0.5) / 8 - ex, (y + 0.5) / 8 - ey, (z + 0.5) / 8 - ez}
    n = :math.sqrt(dx * dx + dy * dy + dz * dz)
    {dx / n, dy / n, dz / n}
  end

  defp query(caster, micro) do
    seq = next()

    %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      tool_id: 1,
      direction: aim(caster, micro),
      micro: micro,
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }
  end

  defp spell_target(c, caster, micro, bytes, opts) do
    {:ok, target} = World.tool_intent(c.w, caster, query(caster, micro))
    seq = Keyword.get(opts, :seq, next())
    at = Keyword.get(opts, :at, seq * 1_000_000)

    req =
      %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: Keyword.get(opts, :action, 1),
        catalog_digest: Keyword.get(opts, :digest, c.digest),
        direction: Keyword.get(opts, :direction, aim(caster, micro)),
        program: bytes
      }
      |> Map.merge(Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    ingress = Map.merge(caster, %{received_us: at, clock_node: node()})
    VoxelRegion.TestSupport.spell(c.w, ingress, req)
  end

  defp request(c, bytes, opts) do
    seq = Keyword.get(opts, :seq, next())

    %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: Keyword.get(opts, :action, 1),
      catalog_digest: Keyword.get(opts, :digest, c.digest),
      direction: Keyword.get(opts, :direction, {1.0, 0.0, 0.0}),
      program: bytes,
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }
  end

  defp spell(c, caster, bytes, opts \\ []) do
    req = request(c, bytes, opts)
    at = Keyword.get(opts, :at, req.client_intent_seq * 1_000_000)
    ingress = Map.merge(caster, %{received_us: at, clock_node: node()})
    VoxelRegion.TestSupport.spell(c.w, ingress, req)
  end

  defp actor_snapshot(caster, at) do
    {:ok, current} = Actor.tool_context(caster.player, caster.identity)
    Map.merge(current, %{received_us: at, clock_node: node(), player: self()})
  end

  defp info_log(fun) do
    previous = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log([level: :info], fun)
    after
      Logger.configure(level: previous)
    end
  end

  defp assert_closed(snap) do
    anima = snap.anima_accounting
    ledger = anima.ledger
    caster_anima_j = Map.get(snap.thermal_accounting, :caster_anima_j, 0.0)
    bg = Map.get(ledger, :field_background_j, 0.0)
    shift = Map.get(ledger, :anima_rest_shift_j, 0.0)
    taken_mj = Map.get(ledger, :field_taken_mj, 0)
    loss_mj = Map.get(ledger, :field_loss_radiated_mj, 0)

    # 闭合式 1：偏离总量 = 背景兑现 + 待兑现回补 + 静息移位 − 取走总量。
    assert_in_delta anima.deviation_j,
                    bg + anima.pending_j + shift - taken_mj / 1000,
                    1.0e-5

    # 闭合式 2：取走总量（整数 mJ）= 施法者净得（mJ）+ 取用损耗回到背景（整数 mJ）。
    assert taken_mj == round(caster_anima_j * 1000) + loss_mj
  end

  test "1. 〈聚〉50 kJ 正常结算 + 判脏 + 日志 + 闭合", c do
    pages_before = PageInvariant.snapshot(c.w)

    {reply, log} =
      info_log(fn ->
        result = spell(c, c.a, @gather_50kj, at: 1_000_000)
        send(self(), {:result, result})
      end)
      |> then(fn log ->
        assert_receive {:result, result}
        {result, log}
      end)

    assert {:ok, %{outcome: nil, fail_step: 0, caster: caster}} = reply
    # 零余额取 50 kJ → 得 45 kJ、扣报价 2.8 kJ → 余 42 200.0 J。
    assert_in_delta caster.energy_j, 42_200.0, 1.0e-6
    assert_in_delta caster.spent_j, 2_800.0, 1.0e-9
    assert_in_delta caster.quote_j, 2_800.0, 1.0e-9

    snap = snapshot(c.w)
    anima = snap.anima_accounting
    assert anima != nil
    assert anima.record_count == 256
    assert map_size(anima.records) == 256

    # 256 格各余 2000 × (1 − 50 000 / 512 000) = 1804.6875 J。
    for {_cell, rec} <- anima.records do
      assert rec.a0_j == 1804.6875
      assert rec.a_now_j == 1804.6875
    end

    # 判脏：所有改动的灵炁单元（含其他受影响单元）均已进入脏集。
    assert [] == PageInvariant.missed(c.w, pages_before)

    # 场账（整数 mJ）与热账（施法者来源项 + 构型损耗）。
    assert anima.ledger.field_taken_mj == 50_000_000
    assert anima.ledger.field_loss_radiated_mj == 5_000_000
    assert anima.ledger.field_background_j == 0.0
    assert_in_delta snap.thermal_accounting.caster_anima_j, 45_000.0, 1.0e-6
    assert_in_delta snap.thermal_accounting.cast_waste_j, 2_800.0, 1.0e-9

    # 结构化日志检查。
    assert log =~ "voxel_anima_take"
    assert log =~ "kind=gather"
    assert log =~ "cells=256"
    assert log =~ "available_mj=512000000"
    assert log =~ "requested_mj=50000000"
    assert log =~ "taken_mj=50000000"
    assert log =~ "gained_mj=45000000"
    assert log =~ "radiated_mj=5000000"
    assert log =~ "records_written=256"
    assert log =~ "voxel_spell"
    assert log =~ "anima_taken_mj=50000000"

    assert_closed(snap)
  end

  test "2. 原地抽空 + 远处独立", c do
    # A 第一次聚 500 kJ：得 450 kJ、扣 25.3 kJ → 余 424 700.0 J；每格余 46.875 J。
    assert {:ok, %{outcome: nil, caster: c1}} = spell(c, c.a, @gather_500kj, at: 1_000_000)
    assert_in_delta c1.energy_j, 424_700.0, 1.0e-6

    snap1 = snapshot(c.w)
    assert snap1.anima_accounting.record_count == 256
    assert Enum.all?(snap1.anima_accounting.records, fn {_, r} -> r.a0_j == 46.875 end)

    # 同一服务器时刻再聚 500 kJ：球内只剩 12 kJ → 得 10.8 kJ、扣 25.3 kJ → 余 410 200.0 J；每格 0.0 J。
    assert {:ok, %{outcome: nil, caster: c2}} = spell(c, c.a, @gather_500kj, at: 2_000_000)
    assert_in_delta c2.energy_j, 410_200.0, 1.0e-6

    snap2 = snapshot(c.w)
    assert snap2.anima_accounting.record_count == 256
    assert Enum.all?(snap2.anima_accounting.records, fn {_, r} -> r.a0_j == 0.0 end)

    # 15 m 外施法者 B（手边点 (16.0, 2.5, 0.5)）：球互不相交，照样取满 500 kJ 余 424 700.0 J。
    b = actor(2002, {15.5, 2.5, 0.5}, {15.5, 1.0, 0.5})
    assert {:ok, %{outcome: nil, caster: cb}} = spell(c, b, @gather_500kj, at: 3_000_000)
    assert_in_delta cb.energy_j, 424_700.0, 1.0e-6

    snap3 = snapshot(c.w, [@cid, 2002])
    anima = snap3.anima_accounting
    assert anima.record_count == 512
    assert anima.ledger.field_taken_mj == 1_012_000_000
    assert anima.ledger.field_loss_radiated_mj == 101_200_000
    assert anima.ledger.field_background_j == 0.0
    assert_in_delta snap3.thermal_accounting.caster_anima_j, 910_800.0, 1.0e-6
    assert_closed(snap3)
  end

  test "3. 回补与兑现：推进 τ = 600 s 闭式回补，再聚 50 kJ 兑现背景流入", c do
    assert {:ok, %{outcome: nil}} = spell(c, c.a, @gather_500kj, at: 1_000_000)

    # 推进 τ = 600 s：每格 A(τ) = 2000 + (46.875 − 2000)·e⁻¹ = 1281.4854664620266 J。
    Clock.advance(c.clock, @tau_us)

    snap1 = snapshot(c.w)
    a1 = snap1.anima_accounting

    for {_cell, rec} <- a1.records do
      assert_in_delta rec.a_now_j, 1281.4854664620266, 1.0e-9
    end

    # 偏离总量 = −500 000 · e⁻¹ ≈ −183 939.7205857212；待兑现 = 500 000 · (1 − e⁻¹) ≈ 316 060.2794142788。
    assert_in_delta a1.deviation_j, -183_939.7205857212, 1.0e-6
    assert_in_delta a1.pending_j, 316_060.2794142788, 1.0e-6
    assert a1.ledger.field_background_j == 0.0
    assert_closed(snap1)

    # 再聚 50 kJ：256 格的待兑现回补一次性兑现进 field_background_j，pending_j 归零。
    assert {:ok, %{outcome: nil}} = spell(c, c.a, @gather_50kj, at: 2_000_000)

    snap2 = snapshot(c.w)
    a2 = snap2.anima_accounting
    assert_in_delta a2.ledger.field_background_j, 316_060.2794142788, 1.0e-6
    assert_in_delta a2.pending_j, 0.0, 1.0e-9
    assert a2.ledger.field_taken_mj == 550_000_000
    assert a2.ledger.field_loss_radiated_mj == 55_000_000
    assert_closed(snap2)
  end

  test "4. 冷重启（日志回放 + World.compact 检查点）：场读数与余额完全保留且照常回补", c do
    assert {:ok, %{outcome: nil}} = spell(c, c.a, @gather_500kj, at: 1_000_000)
    before = snapshot(c.w).anima_accounting
    balance = energy(c.w)

    # 冷重启 1：走日志回放。
    w = restart(c)
    assert snapshot(w).anima_accounting == before
    assert energy(w) == balance

    # 压实检查点后冷重启 2：走检查点 + 页表。
    assert :ok = World.compact(w)
    w = restart(c)
    assert snapshot(w).anima_accounting == before
    assert energy(w) == balance

    # 重启后推进时钟 τ = 600 s，仍按闭式解照常回补。
    Clock.advance(c.clock, @tau_us)
    snap = snapshot(w)

    for {_cell, rec} <- snap.anima_accounting.records do
      assert_in_delta rec.a_now_j, 1281.4854664620266, 1.0e-9
    end

    assert_closed(snap)
  end

  test "5. 页表示与事务装页需求：段编码 11 往返不变，Pages.txn_needs 覆盖灵炁增量所在 L0 页", _c do
    chunk = {0, 0, 0}

    cells = %{
      {1, 2, 0} => %{a_j: 1804.6875, at_us: 1_000_000},
      {2, 2, 0} => %{a_j: 46.875, at_us: 1_000_000}
    }

    row = Pages.row({:chunk, :anima, chunk}, cells)
    assert row.segment == 11
    assert row.level == 0
    assert row.chunk == chunk
    assert Pages.unit_value(row) == {{:chunk, :anima, chunk}, cells}

    # 跨多个 L0 页的灵炁增量事务：txn_needs 覆盖每格所在 L0 页。
    txn = %{
      seq: 7,
      entries: [],
      coarse: [],
      anima: %{
        {1, 2, 0} => %{a_j: 100.0, at_us: 0},
        {-1, 2, 0} => %{a_j: 200.0, at_us: 0},
        {64, 0, 0} => nil
      }
    }

    {keys, ids} = Pages.txn_needs(txn)
    assert ids == []
    assert MapSet.new(keys) == MapSet.new([{0, {0, 0, 0}}, {0, {-1, 0, 0}}, {0, {1, 0, 0}}])
  end

  test "6. 场空中断（v2 分阶段失败）与报价不改场", c do
    # A 原地抽空 256 格（500 kJ + 12 kJ → 0 J）。
    assert {:ok, %{outcome: nil}} = spell(c, c.a, @gather_500kj, at: 1_000_000)
    assert {:ok, %{outcome: nil}} = spell(c, c.a, @gather_500kj, at: 2_000_000)

    before_anima = snapshot(c.w).anima_accounting
    seq_before = World.seq(c.w)

    # 零余额新施法者 C 在同一位置：先报价（action 0），不改场、不增 seq。
    caster_c = actor(3003, {0.5, 2.5, 0.5}, {0.5, 1.0, 0.5})

    assert {:ok, %{outcome: nil, caster: q}} =
             spell(c, caster_c, @gather_500kj, action: 0, at: 3_000_000)

    assert_in_delta q.quote_j, 25_300.0, 1.0e-9
    assert q.fail_step == 1
    assert q.rejects == []
    assert World.seq(c.w) == seq_before
    assert snapshot(c.w, [@cid, 3003]).anima_accounting == before_anima

    # 再施放（action 1）：v2 分阶段失败，outcome :interrupted_energy, fail_step 1, 零扣费，场与场账不变。
    {reply, log} =
      info_log(fn ->
        result = spell(c, caster_c, @gather_500kj, at: 4_000_000)
        send(self(), {:result, result})
      end)
      |> then(fn log ->
        assert_receive {:result, result}
        {result, log}
      end)

    assert {:ok, %{outcome: :interrupted_energy, fail_step: 1, caster: settled}} = reply
    assert settled.spent_j == 0.0
    assert settled.energy_j == 0.0
    assert energy(c.w, 3003) == 0.0
    assert snapshot(c.w, [@cid, 3003]).anima_accounting == before_anima
    assert log =~ "voxel_spell"
    assert log =~ "anima_taken_mj=0"
    refute log =~ "voxel_anima_take"
  end

  test "7. U4 前摇计划 allow_move: true 与出手时刻手边点", c do
    req = request(c, @gather_50kj, [])
    snap0 = actor_snapshot(c.a, 1_000_000)
    key = {snap0.identity, req.client_intent_seq}
    ref = make_ref()

    send(c.w, {:prepare_cast, key, snap0, req, {self(), ref}})
    assert_receive {:cast_prepared, ^key, %{basic_attack: false, allow_move: true}}, 5_000

    # 前摇中把角色移到 15 m 外，再发 authorize_cast：球心应取移动后的出手手边点 (16.0, 2.5, 0.5)。
    :ok = GenServer.call(c.a.player, {:pose, {15.5, 2.5, 0.5}, {15.5, 1.0, 0.5}})
    moved_snap = actor_snapshot(c.a, 1_000_000)
    send(c.w, {:authorize_cast, key, moved_snap, req})

    assert_receive {^ref, {:ok, %{outcome: nil, fail_step: 0}}}, 5_000

    anima = snapshot(c.w).anima_accounting
    assert anima.record_count == 256
    # 新球心格被写且全部 256 格都在新球内；原手边格 (1, 2, 0) 未动。
    assert anima.records[{16, 2, 0}].a0_j == 1804.6875
    refute Map.has_key?(anima.records, {1, 2, 0})

    for {{x, y, z}, rec} <- anima.records do
      assert (x + 0.5 - 16.0) ** 2 + (y + 0.5 - 2.5) ** 2 + (z + 0.5 - 0.5) ** 2 <= 16.0
      assert rec.a0_j == 1804.6875
    end
  end

  test "8. A3 地块权限边界：〈聚〉4 m 球自动跳过他人保护区的格，手边格在他人保护区仍拒绝 :protected_region", c do
    # 在手边 +3 m 处建他人保护区（x ∈ 3..6，z ∈ -4..4）：覆含球内 x = 3（29 格）与 x = 4（9 格）共 38 格；
    # 手边 (1, 2, 0) 与脚下 (0, 0, 0) 不在其中 → 〈聚〉成功且跳过全部 38 个受保护格，其余 218 格按比例承担 50 kJ。
    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, 2002}, min: {3, -4}, max: {6, 4}}])

    {reply, log} =
      info_log(fn ->
        result = spell(c, c.a, @gather_50kj, at: 1_000_000)
        send(self(), {:result, result})
      end)
      |> then(fn log ->
        assert_receive {:result, result}
        {result, log}
      end)

    assert {:ok, %{outcome: nil, fail_step: 0, caster: caster}} = reply

    # 零余额聚 50 kJ → 按 anima.draw_efficiency = 0.9 得 45 kJ、扣报价 2.8 kJ → 余 42 200.0 J。
    assert_in_delta caster.energy_j, 42_200.0, 1.0e-6

    snap = snapshot(c.w)
    after_ok = snap.anima_accounting
    assert after_ok.record_count == 218
    assert map_size(after_ok.records) == 218

    # 他人保护区内的格（x ∈ 3..6）全部未被扣除、无记录写入。
    refute Enum.any?(Map.keys(after_ok.records), fn {x, _y, _z} -> x in 3..6 end)
    refute Map.has_key?(after_ok.records, {3, 2, 0})
    refute Map.has_key?(after_ok.records, {4, 2, 0})

    # 其余 218 个可写格静息总量 436 000 J，按比例承担 50 000 J：每格余 2000 × (1 − 50 000 / 436 000)。
    expected_per_cell = 2000.0 * (1.0 - 50_000.0 / 436_000.0)

    for {_cell, rec} <- after_ok.records do
      assert_in_delta rec.a0_j, expected_per_cell, 1.0e-9
      assert_in_delta rec.a_now_j, expected_per_cell, 1.0e-9
    end

    assert after_ok.ledger.field_taken_mj == 50_000_000
    assert after_ok.ledger.field_loss_radiated_mj == 5_000_000
    assert_in_delta snap.thermal_accounting.caster_anima_j, 45_000.0, 1.0e-6
    assert log =~ "voxel_anima_take"
    assert log =~ "cells=218"
    assert log =~ "available_mj=436000000"
    assert log =~ "records_written=218"
    assert_closed(snap)

    # 手边格 (1, 2, 0) 所在列归他人保护区 → 拒绝 :protected_region，场与 seq 不变。
    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, 2002}, min: {1, 0}, max: {1, 0}}])

    seq_before = World.seq(c.w)
    assert {:error, :protected_region} = spell(c, c.a, @gather_50kj, at: 2_000_000)
    assert World.seq(c.w) == seq_before
    assert snapshot(c.w).anima_accounting == after_ok
  end

  test "9. A1 双目标并存：蓄能石 42 按 0.95 取能，普通石格 11 按 0.9 取单格灵炁，他人保护区石格拒 :protected_region", c do
    # 同一世界在三个正交方向各 2 m 放：蓄能石 42 于 (2, 1, 0)、普通石格 11 于 (0, 1, 2) 与他人保护区石格 11 于 (-2, 1, 0)。
    battery_cell = {2, 1, 0}
    battery_micro = {20, 12, 4}
    stone_cell = {0, 1, 2}
    stone_micro = {4, 12, 20}
    protected_cell = {-2, 1, 0}
    protected_micro = {-12, 12, 4}

    {:ok, _} =
      World.apply_edits(c.w, [
        {battery_cell, @battery},
        {stone_cell, @stone},
        {protected_cell, @stone}
      ])

    # 作者初态：经持久化边界给蓄能石 42 装入 10 MJ 储能后冷重启。
    {:ok, row} = World.tool_intent(c.w, c.a, query(c.a, battery_micro))
    seq = World.seq(c.w)
    :ok = stop_supervised(:world)

    OverlayLog.File.append(Path.join(c.root, "overlay.log"), %{
      seq: seq + 1,
      entries: [],
      coarse: [],
      property_states: [Map.merge(row, %{stored_j: 1.0e7, seq: seq + 1, request_id: 0})]
    })

    w = start(c.root, c.clock)
    c = %{c | w: w}
    assert damage_cell(observe(c.w), battery_cell).stored_j == 1.0e7

    # 1) 对蓄能石 42 施〈取〉100 kJ → 按 caster.draw_efficiency = 0.95 得 95 kJ、损耗 5 kJ 进石格热，
    # 构型损耗 560.75 J（560 750 mJ）留脚下，灵炁场账不变。
    draw_loss_j = 560.75

    assert {:ok, %{outcome: nil, fail_step: 0, caster: c_bat}} =
             spell_target(c, c.a, battery_micro, draw_bytes(100_000), at: 1_000_000)

    assert_in_delta c_bat.energy_j, 95_000.0 - draw_loss_j, 1.0e-6
    assert_in_delta c_bat.spent_j, draw_loss_j, 1.0e-9

    obs1 = observe(c.w)
    snap1 = snapshot(c.w)
    assert damage_cell(obs1, battery_cell).stored_j == 9_900_000.0
    assert_in_delta obs1.thermal.sources[battery_cell].remaining_j, 5_000.0, 1.0e-6
    assert_in_delta snap1.thermal_accounting.caster_drawn_j, 95_000.0, 1.0e-6
    assert_in_delta snap1.thermal_accounting.draw_loss_j, 5_000.0, 1.0e-6
    assert snap1.anima_accounting.record_count == 0
    assert snap1.anima_accounting.ledger == %{}
    assert Map.get(snap1.thermal_accounting, :caster_anima_j, 0.0) == 0.0

    # 2) 对普通石格 11 (0, 1, 2)（静息 2 kJ 灵炁）施〈取〉2 kJ → 按 anima.draw_efficiency = 0.9 得 1.8 kJ、
    # 损耗 0.2 kJ 进 field_loss_radiated_mj，石格抽干至 0.0 J，日志含 voxel_anima_take ... kind=draw。
    {reply_stone, log_stone} =
      info_log(fn ->
        result = spell_target(c, c.a, stone_micro, draw_bytes(2_000), at: 2_000_000)
        send(self(), {:result, result})
      end)
      |> then(fn log ->
        assert_receive {:result, result}
        {result, log}
      end)

    assert {:ok, %{outcome: nil, fail_step: 0, caster: c_stone}} = reply_stone
    assert_in_delta c_stone.energy_j, c_bat.energy_j + 1_800.0 - draw_loss_j, 1.0e-6

    snap2 = snapshot(c.w)
    anima2 = snap2.anima_accounting
    assert anima2.record_count == 1
    assert anima2.records[stone_cell].a0_j == 0.0
    assert anima2.records[stone_cell].a_now_j == 0.0
    assert anima2.ledger.field_taken_mj == 2_000_000
    assert anima2.ledger.field_loss_radiated_mj == 200_000
    assert anima2.ledger.field_background_j == 0.0
    assert_in_delta snap2.thermal_accounting.caster_anima_j, 1_800.0, 1.0e-6
    # 蓄能石热账保持不变。
    assert_in_delta snap2.thermal_accounting.caster_drawn_j, 95_000.0, 1.0e-6
    assert_in_delta snap2.thermal_accounting.draw_loss_j, 5_000.0, 1.0e-6

    assert log_stone =~ "voxel_anima_take"
    assert log_stone =~ "kind=draw"
    assert log_stone =~ "center={0, 1, 2}"
    assert log_stone =~ "cells=1"
    assert log_stone =~ "available_mj=2000000"
    assert log_stone =~ "taken_mj=2000000"
    assert log_stone =~ "gained_mj=1800000"
    assert log_stone =~ "radiated_mj=200000"
    assert log_stone =~ "voxel_spell"
    assert log_stone =~ "anima_taken_mj=2000000"
    assert_closed(snap2)

    # 3) 对他人保护区里的普通石格 (-2, 1, 0) 施〈取〉→ 拒绝 :protected_region，场与 seq 不变。
    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, 2002}, min: {-2, 0}, max: {-2, 0}}])

    seq_before = World.seq(c.w)

    assert {:error, :protected_region} =
             spell_target(c, c.a, protected_micro, draw_bytes(2_000), at: 3_000_000)

    assert World.seq(c.w) == seq_before
    assert snapshot(c.w).anima_accounting == anima2

    # 4) 零余额新施法者对已抽空的普通石格 (0, 1, 2) 施〈取〉→ 中断并记 anima_taken_mj=0，场与场账不变。
    caster_b = actor(2003, {0.5, 2.5, 0.5}, {0.5, 1.0, 0.5})

    {reply_empty, log_empty} =
      info_log(fn ->
        result = spell_target(c, caster_b, stone_micro, draw_bytes(2_000), at: 4_000_000)
        send(self(), {:result, result})
      end)
      |> then(fn log ->
        assert_receive {:result, result}
        {result, log}
      end)

    assert {:ok, %{outcome: :interrupted_energy, fail_step: 1, caster: settled}} = reply_empty
    assert settled.spent_j == 0.0
    assert snapshot(c.w, [@cid, 2003]).anima_accounting == anima2
    assert log_empty =~ "voxel_spell"
    assert log_empty =~ "anima_taken_mj=0"
    refute log_empty =~ "voxel_anima_take"
  end

  test "10. Damage 属性目录 anima_capacity 轴：正数通过、0 或负数拒绝，缺省与 nil 目录为 1.0", c do
    catalog = VoxelRegion.Damage.load(Path.join(c.root, "properties.json"))
    assert VoxelRegion.Damage.anima_capacity(catalog, @anima_stone) === 500.0
    assert VoxelRegion.Damage.anima_capacity(catalog, @stone) === 1.0
    assert VoxelRegion.Damage.anima_capacity(nil, @anima_stone) === 1.0

    props = File.read!(Path.join(c.root, "properties.json")) |> Jason.decode!()

    for bad <- [0, -1, -0.5, "500"] do
      bad_path = Path.join(c.root, "bad_anima_#{System.unique_integer([:positive])}.json")

      bad_materials =
        Enum.map(props["materials"], fn m ->
          if m["material_id"] == @anima_stone, do: Map.put(m, "anima_capacity", bad), else: m
        end)

      File.write!(bad_path, Jason.encode!(Map.put(props, "materials", bad_materials)))
      assert_raise MatchError, fn -> VoxelRegion.Damage.load(bad_path) end
    end
  end

  test "11. 聚灵石放置不白嫖 + τ 回补 + 〈取〉500 kJ + 判脏 + 冷重启闭合", c do
    cell = {0, 1, 2}
    micro = {4, 12, 20}
    pages_before = PageInvariant.snapshot(c.w)

    # 经 legacy 单格入口放置聚灵石 91：继承空气 2 kJ，不白嫖，静息移位 −998 kJ。
    assert {:ok, _} = World.apply_edit(c.w, cell, @anima_stone)
    assert [] == PageInvariant.missed(c.w, pages_before)

    snap0 = snapshot(c.w)
    a0 = snap0.anima_accounting
    assert a0.record_count == 1
    assert a0.records[cell].a0_j == 2000.0
    assert a0.records[cell].a_now_j == 2000.0
    assert a0.records[cell].rest_j == 1_000_000.0
    assert a0.ledger.anima_rest_shift_j == -998_000.0
    assert a0.ledger.field_background_j == 0.0
    assert_closed(snap0)

    # 推进时钟 τ = 600 s：充至 1_000_000 + (2000 − 1_000_000)·e⁻¹ = 632_856.3177109006 J。
    Clock.advance(c.clock, @tau_us)
    snap1 = snapshot(c.w)
    assert_in_delta snap1.anima_accounting.records[cell].a_now_j, 632_856.3177109006, 1.0e-5
    assert_closed(snap1)

    # 对聚灵石施〈取〉500 kJ：按 0.9 得 450 kJ、损耗 50 kJ 进 field_loss_radiated_mj，构型损耗 560.75 J。
    draw_loss_j = 560.75

    assert {:ok, %{outcome: nil, fail_step: 0, caster: caster}} =
             spell_target(c, c.a, micro, draw_bytes(500_000), at: 1_000_000)

    assert_in_delta caster.energy_j, 450_000.0 - draw_loss_j, 1.0e-5

    snap2 = snapshot(c.w)
    a2 = snap2.anima_accounting
    assert a2.record_count == 1
    assert a2.records[cell].rest_j == 1_000_000.0
    assert_in_delta a2.records[cell].a0_j, 132_856.3177109006, 1.0e-5
    assert_in_delta a2.records[cell].a_now_j, 132_856.3177109006, 1.0e-5
    assert a2.ledger.field_taken_mj == 500_000_000
    assert a2.ledger.field_loss_radiated_mj == 50_000_000
    assert_in_delta a2.ledger.field_background_j, 630_856.3177109006, 1.0e-5
    assert a2.ledger.anima_rest_shift_j == -998_000.0
    assert_in_delta snap2.thermal_accounting.caster_anima_j, 450_000.0, 1.0e-5
    assert_closed(snap2)

    # 冷重启（日志回放 + 检查点）保留聚灵石记录与移位账。
    w = restart(c)
    assert snapshot(w).anima_accounting == a2
    assert :ok = World.compact(w)
    w = restart(c)
    assert snapshot(w).anima_accounting == a2
  end

  test "12. 挖掉已充能聚灵石→灵炁留原格并按 τ 回落；普通石块放/挖零开销", c do
    # 普通石块（μ = 1）放置与挖掉：零灵炁记录、零移位账。
    assert {:ok, _} = World.apply_edit(c.w, {0, 1, -2}, @stone)
    assert {:ok, _} = World.apply_edit(c.w, {0, 1, -2}, 0)
    empty_anima = snapshot(c.w).anima_accounting
    assert empty_anima.record_count == 0
    assert empty_anima.ledger == %{}

    # 放置聚灵石并充能 τ，然后挖成空气：A 留在原格，rest_shift 加回 +998 kJ 归零。
    cell = {0, 1, 2}
    assert {:ok, _} = World.apply_edit(c.w, cell, @anima_stone)
    Clock.advance(c.clock, @tau_us)

    pages_before = PageInvariant.snapshot(c.w)
    assert {:ok, _} = World.apply_edit(c.w, cell, 0)
    assert [] == PageInvariant.missed(c.w, pages_before)

    snap1 = snapshot(c.w)
    a1 = snap1.anima_accounting
    assert a1.record_count == 1
    assert a1.records[cell].rest_j == 2000.0
    assert_in_delta a1.records[cell].a0_j, 632_856.3177109006, 1.0e-5
    assert_in_delta a1.records[cell].a_now_j, 632_856.3177109006, 1.0e-5
    assert_in_delta a1.ledger.field_background_j, 630_856.3177109006, 1.0e-5
    assert a1.ledger.anima_rest_shift_j == 0.0
    assert_closed(snap1)

    # 再推进 τ：按空气静息 2 kJ 回落至 2000 + (632_856.3177109006 − 2000)·e⁻¹ = 234_079.06961896 J。
    Clock.advance(c.clock, @tau_us)
    snap2 = snapshot(c.w)
    assert_in_delta snap2.anima_accounting.records[cell].a_now_j, 234_079.06961896, 1.0e-5
    assert_closed(snap2)
  end

  test "13. 球内含聚灵石的〈聚〉按比例主要从聚灵石取；他人保护区聚灵石自动跳过不动", c do
    own_stone = {2, 2, 0}
    protected_stone = {3, 2, 0}
    t0 = MmoContracts.ServerTime.server_us({Clock, c.clock})

    assert {:ok, _} =
             World.apply_edits(c.w, [{own_stone, @anima_stone}, {protected_stone, @anima_stone}])

    assert {:ok, _} =
             World.author_regions(c.w, [%{holder: {:character, 2002}, min: {3, -4}, max: {6, 4}}])

    # 推进 τ：两块聚灵石各充至 632_856.3177109006 J。
    Clock.advance(c.clock, @tau_us)

    # 球内可写格 218 个：217 个普通格（各 2000 J = 434_000 J）+ 1 块己方聚灵石（632_856.3177109006 J）。
    charged = 632_856.3177109006
    total_writable = 217 * 2000.0 + charged
    keep = 1.0 - 500_000.0 / total_writable

    assert {:ok, %{outcome: nil, fail_step: 0, caster: caster}} =
             spell(c, c.a, @gather_500kj, at: 1_000_000)

    # 500 kJ → 得 450 kJ、扣报价 25.3 kJ → 余 424 700.0 J。
    assert_in_delta caster.energy_j, 424_700.0, 1.0e-5

    snap = snapshot(c.w)
    a = snap.anima_accounting
    # 218 个可写格被取用 + 1 个他人保护区聚灵石保留原记录 = 219 条记录。
    assert a.record_count == 219

    # 己方聚灵石按比例承担超过一半（约 296.6 kJ），余约 336.3 kJ；普通格仅被取走约 937.3 J。
    assert_in_delta a.records[own_stone].a0_j, charged * keep, 1.0e-4
    assert a.records[own_stone].at_us == t0 + @tau_us
    assert a.records[own_stone].rest_j == 1_000_000.0
    assert_in_delta a.records[{1, 2, 0}].a0_j, 2000.0 * keep, 1.0e-5

    # 他人保护区聚灵石未被触动：地标仍为放置时刻 t0、a0_j 仍为 2000.0、此刻仍满充 632_856.3177109006 J。
    assert a.records[protected_stone].a0_j == 2000.0
    assert a.records[protected_stone].at_us == t0
    assert a.records[protected_stone].rest_j == 1_000_000.0
    assert_in_delta a.records[protected_stone].a_now_j, charged, 1.0e-5

    assert a.ledger.anima_rest_shift_j == -1_996_000.0
    assert_closed(snap)
  end

  # 收集直到本笔施放结算（或匹配 seq）的 canonical_delta。
  defp await_delta_seq(seq) do
    receive do
      {:canonical_delta, %{transaction_seq: ^seq} = delta} -> delta
      {:canonical_delta, _older} -> await_delta_seq(seq)
    after
      5_000 -> flunk("等待 transaction_seq=#{seq} 的 canonical_delta 超时")
    end
  end

  defp find_macro_row(rows, {x, y, z}),
    do: Enum.find(rows, &(&1.granularity == 0 and &1.micro == {x * 8, y * 8, z * 8}))

  test "14. A4 0x7D 查询返回聚灵石（刚放置/回补再抽/抽空）与普通石格的灵炁三元组，且 0x7E 编码带 flags 位 4 与 24 B 后缀", c do
    alias MmoContracts.Voxel.Codec

    # 1) 普通石格（静息满格）：anima_j == rest_j == 2000.0，at_us == 0。
    {:ok, stone_row} = World.tool_intent(c.w, c.a, query(c.a, {4, 4, 4}))
    assert stone_row.material == @stone
    assert stone_row.anima_j == 2000.0
    assert stone_row.anima_at_us == 0
    assert stone_row.anima_rest_j == 2000.0

    {:ok, stone_packet} = Codec.encode({:voxel_property_state, stone_row})
    stone_bytes = IO.iodata_to_binary(stone_packet)
    assert Bitwise.band(:binary.at(stone_bytes, 120), 16) == 16
    assert byte_size(stone_bytes) == 153
    assert binary_part(stone_bytes, 129, 24) == <<2000.0::float-64, 0::64, 2000.0::float-64>>

    # 2) 推进时钟后放置聚灵石 (0, 1, 2)：刚放置未充满，地标 (2000.0, t0, 1_000_000.0)。
    Clock.advance(c.clock, 10_000_000)
    t0 = MmoContracts.ServerTime.server_us({Clock, c.clock})
    cell = {0, 1, 2}
    micro = {4, 12, 20}
    assert {:ok, _} = World.apply_edit(c.w, cell, @anima_stone)

    {:ok, fresh_row} = World.tool_intent(c.w, c.a, query(c.a, micro))
    assert fresh_row.material == @anima_stone
    assert fresh_row.anima_j == 2000.0
    assert fresh_row.anima_at_us == t0
    assert fresh_row.anima_rest_j == 1_000_000.0

    {:ok, fresh_packet} = Codec.encode({:voxel_property_state, fresh_row})
    fresh_bytes = IO.iodata_to_binary(fresh_packet)
    assert Bitwise.band(:binary.at(fresh_bytes, 120), 16) == 16
    assert byte_size(fresh_bytes) == 153

    assert binary_part(fresh_bytes, 129, 24) ==
             <<2000.0::float-64, t0::64, 1_000_000.0::float-64>>

    # 3) 推进 τ = 600 s 回补至 632_856.3177109006 J，再〈取〉500 kJ → 地标刷新为 t1，余 132_856.3177109006 J。
    Clock.advance(c.clock, @tau_us)
    t1 = t0 + @tau_us

    assert {:ok, %{outcome: nil}} =
             spell_target(c, c.a, micro, draw_bytes(500_000), at: 1_000_000)

    {:ok, drawn_row} = World.tool_intent(c.w, c.a, query(c.a, micro))
    assert_in_delta drawn_row.anima_j, 132_856.3177109006, 1.0e-5
    assert drawn_row.anima_at_us == t1
    assert drawn_row.anima_rest_j == 1_000_000.0

    # 4) 再〈取〉200 kJ 抽空：按整数 mJ 截断取走 132_856.317 J，余不足 1 mJ 的浮点残差。
    assert {:ok, %{outcome: nil}} =
             spell_target(c, c.a, micro, draw_bytes(200_000), at: 2_000_000)

    {:ok, empty_row} = World.tool_intent(c.w, c.a, query(c.a, micro))
    assert empty_row.anima_j >= 0.0 and empty_row.anima_j < 1.0e-3
    assert empty_row.anima_at_us == t1
    assert empty_row.anima_rest_j == 1_000_000.0

    {:ok, empty_packet} = Codec.encode({:voxel_property_state, empty_row})
    empty_bytes = IO.iodata_to_binary(empty_packet)
    assert Bitwise.band(:binary.at(empty_bytes, 120), 16) == 16

    assert binary_part(empty_bytes, 129, 24) ==
             <<empty_row.anima_j::float-64, t1::64, 1_000_000.0::float-64>>
  end

  test "15. A4 property_transaction：放置聚灵石、〈取〉、含聚灵石的〈聚〉实时下发聚灵石灵炁三元组，且不刷空气格", c do
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, @box, self(), ref, false)
    assert_receive {:canonical_snapshot, ^ref, _snap}, 5_000

    # 1) 放置聚灵石 {2, 2, 0}：单格编辑事务实时带出聚灵石灵炁三元组。
    Clock.advance(c.clock, 5_000_000)
    t0 = MmoContracts.ServerTime.server_us({Clock, c.clock})
    cell = {2, 2, 0}
    micro = {20, 20, 4}
    assert {:ok, place_seq} = World.apply_edit(c.w, cell, @anima_stone)

    place_delta = await_delta_seq(place_seq)
    placed_row = find_macro_row(place_delta.transaction.property_states, cell)
    assert placed_row != nil
    assert placed_row.request_id == 0
    assert placed_row.material == @anima_stone
    assert placed_row.anima_j == 2000.0
    assert placed_row.anima_at_us == t0
    assert placed_row.anima_rest_j == 1_000_000.0

    # 2) 推进 τ 并对聚灵石施〈取〉100 kJ：结算事务实时带出更新后灵炁三元组。
    Clock.advance(c.clock, @tau_us)
    t1 = t0 + @tau_us
    charged = 632_856.3177109006

    assert {:ok, %{seq: draw_seq, outcome: nil}} =
             spell_target(c, c.a, micro, draw_bytes(100_000), at: 1_000_000)

    draw_delta = await_delta_seq(draw_seq)
    draw_rows = draw_delta.transaction.property_states
    drawn_row = find_macro_row(draw_rows, cell)
    assert drawn_row != nil
    assert drawn_row.request_id == 0
    assert_in_delta drawn_row.anima_j, charged - 100_000.0, 1.0e-5
    assert drawn_row.anima_at_us == t1
    assert drawn_row.anima_rest_j == 1_000_000.0
    assert Enum.all?(draw_rows, &(&1.material != 0))

    # 3) 施〈聚〉50 kJ（4 m 球内 256 格，含聚灵石 {2, 2, 0} 与大量空气格）：
    # 结算事务必须包含聚灵石的新灵炁三元组，且不包含任何空气格（总行数远小于 256）。
    before_gather = charged - 100_000.0
    # 球内 255 个普通格（2000 J）+ 1 块聚灵石（before_gather）。
    total_available = 255 * 2000.0 + before_gather
    expected_after = before_gather * (1.0 - 50_000.0 / total_available)

    assert {:ok, %{seq: gather_seq, outcome: nil}} =
             spell(c, c.a, @gather_50kj, at: 2_000_000)

    gather_delta = await_delta_seq(gather_seq)
    gather_rows = gather_delta.transaction.property_states
    gathered_row = find_macro_row(gather_rows, cell)
    assert gathered_row != nil
    assert gathered_row.request_id == 0
    assert_in_delta gathered_row.anima_j, expected_after, 1.0e-4
    assert gathered_row.anima_at_us == t1
    assert gathered_row.anima_rest_j == 1_000_000.0
    assert Enum.all?(gather_rows, &(&1.material != 0))
    assert length(gather_rows) < 16
  end

  test "16. A4 property_snapshot：窗口内包含偏离静息的聚灵石灵炁三元组，不含窗口外格或无记录的普通格", c do
    alias MmoContracts.Voxel.Codec

    Clock.advance(c.clock, 7_000_000)
    t0 = MmoContracts.ServerTime.server_us({Clock, c.clock})
    stone_cell = {2, 2, 0}
    plain_cell = {0, 1, 2}
    plain_micro = {4, 12, 20}

    assert {:ok, _} = World.apply_edits(c.w, [{stone_cell, @anima_stone}, {plain_cell, @stone}])

    # 抽干普通石格（μ = 1.0，无 damage 记录）。
    assert {:ok, %{outcome: nil}} =
             spell_target(c, c.a, plain_micro, draw_bytes(2_000), at: 1_000_000)

    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, @box, self(), ref, false)
    assert_receive {:canonical_snapshot, ^ref, snap}, 5_000

    anima_row = find_macro_row(snap.property_states, stone_cell)
    assert anima_row != nil
    assert anima_row.request_id == 0
    assert anima_row.material == @anima_stone
    assert anima_row.anima_j == 2000.0
    assert anima_row.anima_at_us == t0
    assert anima_row.anima_rest_j == 1_000_000.0

    {:ok, packet} = Codec.encode({:voxel_property_state, anima_row})
    bytes = IO.iodata_to_binary(packet)
    assert Bitwise.band(:binary.at(bytes, 120), 16) == 16

    # 普通石格（μ = 1.0 且无 damage 记录）不因偏离静息而进快照。
    assert find_macro_row(snap.property_states, plain_cell) == nil

    # 窗口外的聚灵石不出现在该窗口快照里。
    ref_out = make_ref()

    :ok =
      World.canonical_snapshot_and_subscribe(
        c.w,
        {{-1, -1, -1}, {0, 0, 0}},
        self(),
        ref_out,
        false
      )

    assert_receive {:canonical_snapshot, ^ref_out, out_snap}, 5_000
    assert find_macro_row(out_snap.property_states, stone_cell) == nil
  end
end
