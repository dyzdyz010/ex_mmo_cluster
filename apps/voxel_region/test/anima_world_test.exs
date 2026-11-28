defmodule VoxelRegion.AnimaWorldTest do
  @moduledoc """
  只测试（Test-only）：灵炁场 S1b——真实 World 里的〈聚〉（`energy.gather`）结算、场账整数 mJ 闭合、
  回补与兑现、冷重启（日志回放 + 检查点）、页表示（段编码 11 与装页需求）、场空中断、
  U4 移动不打断前摇计划与出手时刻手边点，以及地块权限边界。

  - **目录夹具**：材料 `b1aca503…`，Test-only 含〈聚〉与 `anima` 段的魔法 v5 目录
    `test/fixtures/magic/583ae029….json`（φ₀ = 2000 J/m³、τ = 600 s、ε = 1 J、r = 4 m、
    P_gather = 20 000 W、η = 0.9、b₀ = 1000 W、release_lead_s = 0.3 s、pose == rest_pose）。
  - **时间线**：以 `:atomics` 注入可控 `server_clock`，精确推进 τ = 600 s 验证闭式回补与兑现，
    不依赖墙钟等待。
  - **期望来源**：全部手算（不调用 `Cost` / `AnimaField` 推导期望）。
    - 手边点 `(1.0, 2.5, 0.5)`，半径 4 m 球内恰有 256 格，静息总量 512 000 J（512 000 000 mJ）。
    - 50 kJ 报价 2 800 000 mJ、前摇 2.8 s；500 kJ 报价 25 300 000 mJ、前摇 25.3 s。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias VoxelRegion.World
  alias VoxelRegion.World.Pages
  alias VoxelRegion.TestSupport.{Actor, Log, PageInvariant, Source}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @gather_catalog "583ae0294b375bda33950f517be91b2f3a0f6509220bc5a7d1681aa88105f850"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Path.join([@fixtures, "magic", @gather_catalog <> ".json"])
  @external_resource @catalog

  @gather_50kj Base.decode16!("020001003d21f4", case: :lower)
  @gather_500kj Base.decode16!("020001003d31f4", case: :lower)

  @stone 11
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

    File.cp!(
      Path.join([@fixtures, "combustion", @properties <> ".json"]),
      Path.join(root, "properties.json")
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
  defp energy(w, cid \\ @cid), do: elem(World.caster_state(w, cid), 1).energy_j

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

    # 闭合式 1：偏离总量 = 背景兑现 + 待兑现回补 − 取走总量。
    assert_in_delta anima.deviation_j,
                    ledger.field_background_j + anima.pending_j - ledger.field_taken_mj / 1000,
                    1.0e-6

    # 闭合式 2：取走总量（整数 mJ）= 施法者净得（mJ）+ 取用损耗回到背景（整数 mJ）。
    assert ledger.field_taken_mj == round(caster_anima_j * 1000) + ledger.field_loss_radiated_mj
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

  test "8. 地块权限边界：球内边缘他人保护区照常成功，手边格在他人保护区拒绝 :protected_region 且场不变", c do
    # 球内另一格（手边 +3 m：(4, 2, 0) 落在 r = 4 m 球内）归他人保护区，但手边 (1, 2, 0) 与脚下 (0, 0, 0) 不在其中 → 成功。
    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, 2002}, min: {4, 0}, max: {4, 0}}])

    assert {:ok, %{outcome: nil}} = spell(c, c.a, @gather_50kj, at: 1_000_000)

    after_ok = snapshot(c.w).anima_accounting
    assert after_ok.record_count == 256
    assert after_ok.records[{4, 2, 0}].a0_j == 1804.6875

    # 手边格 (1, 2, 0) 所在列归他人保护区 → 拒绝 :protected_region，场与 seq 不变。
    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, 2002}, min: {1, 0}, max: {1, 0}}])

    seq_before = World.seq(c.w)
    assert {:error, :protected_region} = spell(c, c.a, @gather_50kj, at: 2_000_000)
    assert World.seq(c.w) == seq_before
    assert snapshot(c.w).anima_accounting == after_ok
  end
end
