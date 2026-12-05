defmodule VoxelRegion.MomentumSlice4bTest do
  @moduledoc """
  只测试：动量切片 4b（C5 运动学结构、〈铰〉`geo.hinge`、`hinge.angle` / `hinge.target_angle`、
  `mgh` 机械做功整数守恒账本、运动学 `SolidCollider` 发布与扫掠 AABB 订阅窗口投影）。

  - 契约：`docs/10-active/movement-sync/2026-12-03-momentum-slice4b-implementation.md`。
  - 层次：目录真值 / `Program` / `Cost` / `Structure` / `Structures` / `Observation` /
    `PropertyObservation` / `Replica` / `MmoContracts.Voxel.Codec` 端到端状态流转验证。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.{
    CanonicalDelta,
    Codec,
    CollisionApplied,
    SolidOp
  }

  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}
  alias VoxelRegion.PropertyObservation
  alias VoxelRegion.World.{Observation, Structures}

  @prev_digest "8d44dedb28a496e7800d24b5b8562f5a2a4554150aea17fe68c83a2659b00732"
  @expected_digest "d59b76c4d00bf7ea3932e8a0045894e29d9091e04d1662475f00ef6a55f271a9"
  @published_slice_path Path.expand("../priv/magic/#{@expected_digest}.json", __DIR__)

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 0.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  defmodule FakeClock do
    def new(initial_us),
      do: :atomics.new(1, signed: true) |> tap(&:atomics.put(&1, 1, initial_us))

    def set(ref, us), do: :atomics.put(ref, 1, us)
    def advance(ref, delta_us), do: :atomics.add(ref, 1, delta_us)
    def now(ref), do: :atomics.get(ref, 1)
  end

  setup_all do
    catalog = Catalog.load(@published_slice_path)

    prev_path =
      Path.expand("../priv/magic/#{@prev_digest}.json", __DIR__)

    prev_catalog = Catalog.load(prev_path)
    %{catalog: catalog, prev_catalog: prev_catalog}
  end

  defp preset!(catalog, id) do
    preset = Enum.find(catalog.presets, &(&1.id == id)) || raise("missing preset #{id}")
    {:ok, prog} = Program.diagnose_ir(preset.program, catalog)
    quote = Cost.quote_structure(prog, catalog, @site)
    {prog, hd(prog.groups), quote}
  end

  defp make_hinge_entry(catalog, preset_id, id, rest, direction, t0_us, caster \\ 10) do
    {_prog, group, q} = preset!(catalog, preset_id)

    launch = %{
      origin: rest,
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: rest,
      contact: nil,
      direction: direction
    }

    body =
      Structures.body(group, catalog, %{cid: caster, controller: :player}, launch, t0_us, :open)

    s =
      Structure.new(id, group, q, 0)
      |> Structures.bind_hinge(body, launch)

    Structures.entry(s, body, q)
  end

  defp minimal_world(catalog, structures, opts) do
    created_mj = Structures.stored_mj(structures)

    default_air =
      for x <- 7..12,
          y <- 4..13,
          z <- 7..22,
          into: %{},
          do: {{x, y, z}, VoxelRegion.RefinedSlots.empty()}

    %{
      seq: Keyword.get(opts, :seq, 500),
      cv: Keyword.get(opts, :cv, 1),
      magic: catalog,
      server_clock: Keyword.get(opts, :server_clock, {MmoContracts.ServerTime, nil}),
      protection: VoxelRegion.Protection.new(),
      properties: nil,
      damage: %{},
      refined: Keyword.get(opts, :refined, default_air),
      refined_owners: %{},
      macro_owners: %{},
      attachments: %{},
      attachment_regions: %{},
      aid_regions: %{},
      instances: %{},
      prefabs: %{},
      liquid_units: %{},
      overlay: %{},
      overlay_regions: %{},
      region_bases: %{},
      decoded: %{},
      snapshots: MapSet.new(),
      payloads: %{},
      cache: VoxelRegion.World.Cache.new(1024 * 1024),
      pages: %{unit_damage: %{}},
      epochs: %{},
      food_receipts: %{},
      anima: %{},
      pending_casts: %{},
      climate_zones: [],
      canonical_subs: Keyword.get(opts, :canonical_subs, %{}),
      canonical_feeds: Keyword.get(opts, :canonical_feeds, %{}),
      replica_subs: Keyword.get(opts, :replica_subs, %{}),
      published_contact_solids: Keyword.get(opts, :published_contact_solids, %{}),
      source: VoxelRegion.FileStore,
      source_state: %{},
      material_units_per_micro: 4096,
      thermal: %{
        config: %{"ambient_kelvin" => 293.15},
        climate_zones: [],
        sources: %{},
        commit_tick: 0,
        structures: structures,
        structure_created_mj: created_mj,
        structure_releases: [],
        active: false,
        elapsed_s: 0.0,
        supplied_j: 0.0,
        environment_j: 0.0
      }
    }
    |> VoxelRegion.World.Canonical.index_refined()
    |> VoxelRegion.World.Canonical.index_macro_owners()
    |> VoxelRegion.World.Canonical.index_liquid()
    |> VoxelRegion.World.Canonical.index_attachments()
  end

  defp assert_ledger_closed(%{ledger: l}) do
    values = Map.values(l.in) ++ Map.values(l.out) ++ [l.stored_before_mj, l.stored_after_mj]
    assert Enum.all?(values, &is_integer/1), inspect(l)

    assert Enum.sum(Map.values(l.in)) ==
             Enum.sum(Map.values(l.out)) + (l.stored_after_mj - l.stored_before_mj),
           inspect(l)
  end

  defp assert_world_accounts_closed(thermal) do
    stored = Structures.stored_mj(Map.get(thermal, :structures, %{}))
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    radiated = Map.get(thermal, :anima_radiated_mj, 0)
    leak_heat = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    mech_work = Map.get(thermal, :structure_mech_work_mj, 0)

    gap =
      created + heat_in -
        (light + radiated + leak_heat + released + body + mech_work + stored)

    assert gap == 0,
           "结构整数账不闭合 gap=#{gap}: stored=#{stored} accounts=#{inspect(Map.take(thermal, Structures.accounts()))}"
  end

  test "目录 v6 增量：SHA-256 摘要、geo.hinge (index 5)、hinge.angle (sig 7)、hinge.target_angle (knob 4)、旧 16 预设不变、新 3 预设合法报价",
       %{catalog: catalog, prev_catalog: prev_catalog} do
    file_digest =
      @published_slice_path
      |> File.read!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    assert file_digest == @expected_digest
    assert Base.encode16(catalog.digest, case: :lower) == @expected_digest

    # 0..64 连续无空洞，geo.hinge 从 reserved 移入 symbols
    assert catalog.limits.counts.n_shape == 2
    refute Map.has_key?(catalog.reserved, 5)
    hinge = catalog.symbols[5]
    assert hinge != nil
    assert hinge.id == "geo.hinge"
    assert hinge.section == :shape
    assert hinge.phase == 4
    assert hinge.max_per_group == 1
    assert hinge.provides == ["capability:hinge"]
    assert hinge.requires_all == ["coupling:contact"]
    assert hinge.units == 1
    assert hinge.precision == 0.1

    assert Enum.map(hinge.params, & &1.name) == [
             "motion_kind",
             "axis",
             "travel_cdeg",
             "speed_cdeg_s"
           ]

    all_indices =
      (Map.keys(catalog.symbols) ++ Map.keys(catalog.reserved) ++ Map.keys(catalog.retired))
      |> Enum.sort()

    assert all_indices == Enum.to_list(0..64)

    # Signal 7: hinge.angle
    sig = catalog.signals["hinge.angle"]
    assert sig != nil
    assert catalog.signals[7] == sig
    assert sig.code == 7
    assert sig.reading_source == :self
    assert sig.class == :lin16
    assert sig.unit == "cdeg"
    assert sig.min == 0
    assert sig.max == 35_999
    assert sig.provider_tags == ["capability:hinge"]
    assert Enum.all?(["gt", "lt", "eq", "rise", "fall"], &(&1 in sig.ops))

    # Knob 4: hinge.target_angle
    knob = catalog.knobs["hinge.target_angle"]
    assert knob != nil
    assert catalog.knobs[4] == knob
    assert knob.code == 4
    assert knob.value_type == :numeric
    assert knob.class == :dec
    assert knob.unit == "cdeg"
    assert knob.min == 0
    assert knob.max == 18_000
    assert knob.provider_tags == ["capability:hinge"]
    assert knob.callable_by == ["rule", "caster_adjust"]
    assert knob.cooldown_cs == 200
    assert knob.adjust_dissipation_j == 500

    # 16 个旧预设逐字节不变
    assert length(catalog.presets) == 19
    curr_map = Map.new(catalog.presets, &{&1.id, &1.program})

    for old <- prev_catalog.presets do
      assert curr_map[old.id] == old.program, "旧预设 #{old.id} 字节发生变化"
    end

    # 3 个新预设全部合法报价且 S*P <= 16、life_s >= 15.0
    for id <- ~w(hinge_pusher sky_lift_plate dash_glider_plate) do
      {_prog, _group, q} = preset!(catalog, id)
      assert q.rejects == [], "#{id} rejects=#{inspect(q.rejects)}"
      assert q.units * q.precision <= 16.0, "#{id} sp=#{q.units * q.precision}"
      assert q.life_s >= 15.0, "#{id} life_s=#{q.life_s}"
      assert Cost.staged_failure(q, 5_000_000_000, catalog.caster.resolution_omega) == nil
    end
  end

  test "sky_lift_plate：初始静止 → 踩上 contact.pressure > 500 触发上升 SolidOp(:set)（vel={0,3,0}, Δt=2s）→ 离板降回并经 Replica 完整镜像",
       %{catalog: catalog} do
    clock_ref = FakeClock.new(10_000_000)
    clock = {FakeClock, clock_ref}
    t_spawn = MmoContracts.ServerTime.server_us(clock)
    box = {{0, 0, 0}, {1, 1, 1}}
    lift_id = {600, 0}

    lift =
      make_hinge_entry(
        catalog,
        "sky_lift_plate",
        lift_id,
        {10.0, 5.05, 10.0},
        {1.0, 0.0, 0.0},
        t_spawn
      )

    world0 =
      minimal_world(catalog, %{lift_id => lift},
        seq: 600,
        server_clock: clock,
        canonical_subs: %{self() => box},
        canonical_feeds: %{self() => self()},
        replica_subs: %{self() => box},
        published_contact_solids: %{}
      )

    # 出生时发布一次初始静止态（motion_kind: :linear, vel = {0, 0, 0}, t0 == t1）
    world0 =
      Observation.fanout_canonical(world0, %{seq: 600, entries: [], coarse: []}, [], [], world0)

    assert_receive {:canonical_delta, %CanonicalDelta{solid_ops: [init_op]}}

    assert_receive {:canonical_replica_delta, %CanonicalDelta{solid_ops: [^init_op]} = rep_init,
                    []}

    assert init_op.op == :set
    assert init_op.motion_kind == :linear
    assert init_op.vel_mps == {0.0, 0.0, 0.0}
    assert init_op.t0_us == init_op.t1_us

    # Tick 1：空板（pressure = 0）不应误触发下降或占用冷却
    FakeClock.advance(clock_ref, 500_000)
    {world1, _} = Structures.tick(world0, 1, %{}, %{})
    assert world1.thermal.structures[lift_id].structure.hinge.target_cdeg == 0.0
    assert world1.thermal.structures[lift_id].structure.knob_cooldowns == %{}

    # Tick 2：角色踩上（30 拍支撑，体重 730 N）→ contact.pressure = 730 > 500 触发 Rule 0 -> target 6000
    FakeClock.advance(clock_ref, 500_000)
    t_rise = MmoContracts.ServerTime.server_us(clock)

    standing = %{
      lift_id => %{
        impulse_ns: 0.0,
        support_ticks: 30,
        max_approach_mps: 0.0,
        hit_count: 0,
        weight_n: 730.0
      }
    }

    {world2_in, true} = Structures.record_contact_load(world1, 1001, standing)
    {world2, _} = Structures.tick(world2_in, 2, %{}, %{})
    s2 = world2.thermal.structures[lift_id].structure
    assert s2.hinge.target_cdeg == 6000.0
    assert s2.hinge.t0_us == t_rise
    assert s2.hinge.t1_us - s2.hinge.t0_us == 2_000_000

    world2 = %{world2 | seq: 601}

    world2 =
      Observation.fanout_canonical(world2, %{seq: 601, entries: [], coarse: []}, [], [], world2)

    assert_receive {:canonical_delta, %CanonicalDelta{solid_ops: [rise_op]}}

    assert_receive {:canonical_replica_delta, %CanonicalDelta{solid_ops: [^rise_op]} = rep_rise,
                    []}

    assert rise_op.op == :set
    assert rise_op.seq == 600
    assert rise_op.n == 0
    assert rise_op.motion_kind == :linear
    assert rise_op.center_m == {10.0, 5.05, 10.0}
    {vx, vy, vz} = rise_op.vel_mps
    assert_in_delta vx, 0.0, 1.0e-9
    assert_in_delta vy, 3.0, 1.0e-9
    assert_in_delta vz, 0.0, 1.0e-9
    assert rise_op.t0_us == t_rise
    assert rise_op.t1_us - rise_op.t0_us == 2_000_000

    # Hello 55 线协议双向编解码通过
    applied = %CollisionApplied{
      identity: %{session_epoch: 1, scene_id: 1, scene_epoch: 1},
      collision_revision: 2,
      transaction_seq: 601,
      apply_tick: 120,
      changed_chunks: [],
      solid_ops: [rise_op]
    }

    assert {:ok, wire_bin} = Codec.encode_m1(applied)
    assert {:ok, %CollisionApplied{solid_ops: [decoded_op]}} = Codec.decode_m1(wire_bin)
    assert decoded_op == rise_op

    # Replica 镜像完整保留运动学字段
    replica_state = %{
      authority: self(),
      monitor: make_ref(),
      box: box,
      cv: 1,
      seq: 599,
      baseline_seq: 599,
      regions: %{{0, 0, 0} => <<>>},
      chunks: %{},
      solids: %{},
      damage: %{},
      property_context: nil,
      epochs: %{},
      food_receipts: %{},
      protection: %{},
      structures: %{},
      casts: %{},
      subscribers: %{self() => box},
      deltas: [],
      checkpoint_seq: 599,
      update_payload_bytes: 0
    }

    {:noreply, rep1} =
      VoxelRegion.Replica.handle_info({:canonical_replica_delta, rep_init, []}, replica_state)

    {:noreply, rep2} =
      VoxelRegion.Replica.handle_info({:canonical_replica_delta, rep_rise, []}, rep1)

    assert rep2.solids[lift_id].motion_kind == :linear
    assert rep2.solids[lift_id].vel_mps == rise_op.vel_mps
    assert rep2.solids[lift_id].t1_us - rep2.solids[lift_id].t0_us == 2_000_000

    # Tick 3..5 停留 1.5 s 跨越冷却；Tick 6 离板（pressure 跌落至 0 < 100）→ 触发降回 target 0（vel={0, -3, 0}）
    world5 =
      Enum.reduce(3..5, world2, fn t, w ->
        FakeClock.advance(clock_ref, 500_000)
        {w_in, true} = Structures.record_contact_load(w, 1001, standing)
        {nw, _} = Structures.tick(w_in, t, %{}, %{})
        nw
      end)

    FakeClock.advance(clock_ref, 500_000)
    t_fall = MmoContracts.ServerTime.server_us(clock)
    {world6, _} = Structures.tick(world5, 6, %{}, %{})
    s6 = world6.thermal.structures[lift_id].structure
    assert s6.hinge.angle0_cdeg == 6000.0
    assert s6.hinge.target_cdeg == 0.0
    assert s6.hinge.t0_us == t_fall
    assert s6.hinge.t1_us - s6.hinge.t0_us == 2_000_000

    [solid_down] = Structures.contact_solids(world6)
    assert solid_down.center_m == {10.0, 11.05, 10.0}
    assert solid_down.vel_mps == {0.0, -3.0, 0.0}
    assert_world_accounts_closed(world6.thermal)
  end

  test "mgh 机械做功扣减 e_op_mj：纯函数与 World.Structures 全账严格整数闭合，超额做功自然 :exhausted 退场",
       %{catalog: catalog} do
    clock_ref = FakeClock.new(20_000_000)
    clock = {FakeClock, clock_ref}
    t_spawn = MmoContracts.ServerTime.server_us(clock)
    lift_id = {610, 0}

    lift =
      make_hinge_entry(
        catalog,
        "sky_lift_plate",
        lift_id,
        {8.0, 5.05, 8.0},
        {1.0, 0.0, 0.0},
        t_spawn
      )

    # 1. 纯值 Structure.apply_mech_work/2 与 /3 守恒检查
    {s_after, out_part} = Structure.apply_mech_work(lift.structure, 4_415_000)
    assert_ledger_closed(out_part)
    assert out_part.ledger.out.structure_mech_work_mj == 4_415_000
    assert lift.structure.e_op_mj - s_after.e_op_mj == 4_415_000
    assert s_after.status == :running

    # 超额做功（令余额 < e_min_mj）触发 :exhausted 且全账闭合
    huge_work = lift.structure.e_op_mj - lift.structure.e_min_mj + 1
    {s_dead_2, out_dead_2} = Structure.apply_mech_work(lift.structure, huge_work)
    assert_ledger_closed(out_dead_2)
    assert s_dead_2.status == {:terminated, :exhausted}

    {s_dead_3, out_dead_3} = Structure.apply_mech_work(lift.structure, huge_work, catalog)
    assert_ledger_closed(out_dead_3)
    assert s_dead_3.status == {:terminated, :exhausted}
    assert s_dead_3.e_op_mj == 0

    # 2. World.Structures.record_contact_load + tick 全账闭合（先正常做功，再超额耗尽）
    world0 = minimal_world(catalog, %{lift_id => lift}, seq: 610, server_clock: clock)
    assert_world_accounts_closed(world0.thermal)

    FakeClock.advance(clock_ref, 500_000)

    {world1_in, true} =
      Structures.record_contact_load(world0, 1001, %{
        lift_id => %{
          impulse_ns: 0.0,
          support_ticks: 30,
          max_approach_mps: 0.0,
          hit_count: 0,
          weight_n: 730.0,
          work_mj: 4_415_000
        }
      })

    {world1, _} = Structures.tick(world1_in, 1, %{}, %{})
    assert world1.thermal.structure_mech_work_mj == 4_415_000
    assert world1.thermal.structures[lift_id].structure.status == :running
    assert_world_accounts_closed(world1.thermal)

    # Tick 2：再施加超出剩余 e_op_mj 的机械功，结构以 :exhausted (live 3) 退场且全账 gap == 0
    FakeClock.advance(clock_ref, 500_000)
    rem_e_op = world1.thermal.structures[lift_id].structure.e_op_mj

    {world2_in, true} =
      Structures.record_contact_load(world1, 1001, %{
        lift_id => %{
          impulse_ns: 0.0,
          support_ticks: 30,
          max_approach_mps: 0.0,
          hit_count: 0,
          weight_n: 730.0,
          work_mj: rem_e_op + 10_000_000
        }
      })

    {world2, extra2} = Structures.tick(world2_in, 2, %{}, %{})
    refute Map.has_key?(world2.thermal.structures, lift_id)
    assert extra2.structures[lift_id].live == Codec.structure_end_live(:exhausted)
    assert world2.thermal.structure_mech_work_mj == 4_415_000 + rem_e_op
    assert_world_accounts_closed(world2.thermal)
  end

  test "hinge_pusher：首次施放自动触发旋转推门 SolidCollider(:revolute)、hinge.angle 确定推进、contact_targets 随位姿更新且持久化往返一致",
       %{catalog: catalog} do
    clock_ref = FakeClock.new(30_000_000)
    clock = {FakeClock, clock_ref}
    t_spawn = MmoContracts.ServerTime.server_us(clock)
    door_id = {620, 0}

    door =
      make_hinge_entry(
        catalog,
        "hinge_pusher",
        door_id,
        {10.0, 6.0, 10.0},
        {1.0, 0.0, 0.0},
        t_spawn
      )

    # 门宽沿 Z (half_z = 0.8), 枢轴在左侧 (10.0, 6.0, 9.2), arm = (0, 0, 0.8)
    assert door.structure.hinge.motion_kind == :revolute
    assert door.structure.hinge.axis_vec == {0.0, 1.0, 0.0}
    assert door.structure.hinge.pivot_m == {10.0, 6.0, 9.2}
    assert door.structure.hinge.arm_m == {0.0, 0.0, 0.8}

    world0 = minimal_world(catalog, %{door_id => door}, seq: 620, server_clock: clock)

    # Tick 1：无需手动调旋钮，Rule 0 (hinge.angle < 500 -> target 9000) 自动触发！
    FakeClock.advance(clock_ref, 500_000)
    t_swing = MmoContracts.ServerTime.server_us(clock)
    {world1, _} = Structures.tick(world0, 1, %{}, %{})
    s1 = world1.thermal.structures[door_id].structure
    assert s1.hinge.target_cdeg == 9000.0
    assert s1.hinge.t0_us == t_swing
    assert s1.hinge.t1_us - s1.hinge.t0_us == 375_000

    # 确定性角度演进：0 -> 4500 (中点) -> 9000 (终点及以后)
    assert_in_delta Structure.hinge_angle_cdeg(s1, t_swing), 0.0, 1.0e-6
    assert_in_delta Structure.hinge_angle_cdeg(s1, t_swing + 187_500), 4500.0, 1.0e-6
    assert_in_delta Structure.hinge_angle_cdeg(s1, t_swing + 375_000), 9000.0, 1.0e-6
    assert_in_delta Structure.hinge_angle_cdeg(s1, t_swing + 2_000_000), 9000.0, 1.0e-6

    # 产出的 :revolute SolidCollider 满足全部 Hello 55 线协议不变量
    [solid] = Structures.contact_solids(world1)
    assert solid.motion_kind == :revolute
    assert solid.center_m == {10.0, 6.0, 9.2}
    assert solid.arm_m == {0.0, 0.0, 0.8}
    assert solid.axis == {0.0, 1.0, 0.0}
    assert_in_delta solid.angle0_rad, 0.0, 1.0e-9
    expected_omega = 9000.0 * (:math.pi() / 18_000.0) / 0.375
    assert_in_delta solid.omega_rad_s, expected_omega, 1.0e-6
    assert solid.t0_us == t_swing
    assert solid.t1_us == t_swing + 375_000

    [solid_op] = Observation.diff_contact_solids(%{}, %{door_id => solid})

    applied = %CollisionApplied{
      identity: %{session_epoch: 1, scene_id: 1, scene_epoch: 1},
      collision_revision: 1,
      transaction_seq: 620,
      apply_tick: 60,
      changed_chunks: [],
      solid_ops: [solid_op]
    }

    assert {:ok, applied_bin} = Codec.encode_m1(applied)
    assert {:ok, %CollisionApplied{solid_ops: [decoded_op]}} = Codec.decode_m1(applied_bin)
    assert decoded_op == solid_op

    # 转到 90° 后，门沿 +X 向前扫出：中心由 (10.0, 6.0, 10.0) 变为 (10.8, 6.0, 9.2)，半尺寸 X/Z 互换为 {0.8, 1.0, 0.06}
    FakeClock.set(clock_ref, t_swing + 375_000 - (t_spawn - 30_000_000))
    # 直接用精确 server_us 检查 position/2 与 contact_targets/2
    {px, py, pz} = Structures.position(world1.thermal.structures[door_id], t_swing + 375_000)
    assert_in_delta px, 10.8, 1.0e-6
    assert_in_delta py, 6.0, 1.0e-6
    assert_in_delta pz, 9.2, 1.0e-6

    FakeClock.advance(clock_ref, 1_000_000)
    [{^door_id, target_body}] = Structures.contact_targets(world1, {999, 0})
    {tx, ty, tz} = target_body.rest
    {hx, hy, hz} = target_body.half
    assert_in_delta tx, 10.8, 1.0e-6
    assert_in_delta ty, 6.0, 1.0e-6
    assert_in_delta tz, 9.2, 1.0e-6
    assert_in_delta hx, 0.8, 1.0e-6
    assert_in_delta hy, 1.0, 1.0e-6
    assert_in_delta hz, 0.06, 1.0e-6

    # 持久化往返完整保留 hinge
    rec = Structure.to_record(s1)
    assert {:ok, ^s1} = Structure.from_record(rec, catalog)
  end

  test "dash_glider_plate 水平前冲速度与 Observation.project_solid_ops 扫掠 AABB 订阅窗口投影",
       %{catalog: catalog} do
    clock_ref = FakeClock.new(40_000_000)
    clock = {FakeClock, clock_ref}
    t_spawn = MmoContracts.ServerTime.server_us(clock)
    glider_id = {630, 0}

    # 面朝 +Z 施放 dash_glider_plate
    glider =
      make_hinge_entry(
        catalog,
        "dash_glider_plate",
        glider_id,
        {10.0, 5.05, 10.0},
        {0.0, 0.0, 1.0},
        t_spawn
      )

    assert glider.structure.hinge.axis_vec == {0.0, 0.0, 1.0}
    world0 = minimal_world(catalog, %{glider_id => glider}, seq: 630, server_clock: clock)

    FakeClock.advance(clock_ref, 500_000)

    {world1_in, true} =
      Structures.record_contact_load(world0, 1001, %{
        glider_id => %{
          impulse_ns: 0.0,
          support_ticks: 30,
          max_approach_mps: 0.0,
          hit_count: 0,
          weight_n: 730.0
        }
      })

    {world1, _} = Structures.tick(world1_in, 1, %{}, %{})
    [glider_solid] = Structures.contact_solids(world1)
    assert glider_solid.motion_kind == :linear
    {vx, vy, vz} = glider_solid.vel_mps
    assert_in_delta vx, 0.0, 1.0e-9
    assert_in_delta vy, 0.0, 1.0e-9
    # 10 m / 7 m/s = 1_428_571 µs 整数取整后速度精确收敛至 10.0 m 终点
    assert_in_delta vz, 7.0, 1.0e-5
    assert_in_delta vz * (glider_solid.t1_us - glider_solid.t0_us) / 1_000_000.0, 10.0, 1.0e-9

    # 订阅窗口 box = {{0, 0, 0}, {1, 1, 1}} 覆盖米制 [0, 64)^3
    box = {{0, 0, 0}, {1, 1, 1}}

    # 1. linear 碰撞体：起点 center_m 在窗外 x = -5.0，沿 +X 滑行 14 m 到 x = +9.0（扫掠 AABB 落入窗内）→ 必保留
    linear_entering = %SolidOp{
      op: :set,
      seq: 700,
      n: 0,
      center_m: {-5.0, 5.0, 10.0},
      half_m: {1.0, 0.05, 1.0},
      motion_kind: :linear,
      vel_mps: {7.0, 0.0, 0.0},
      t0_us: 1_000_000,
      t1_us: 3_000_000
    }

    refute PropertyObservation.solid_point_in_window?(linear_entering.center_m, box)
    assert PropertyObservation.solid_in_window?(linear_entering, box)

    # 2. revolute 碰撞体：枢轴 pivot_m 在窗外 x = -0.5，但 |arm| + |half| > 2.0 m 扫进 x >= 0 → 必保留
    revolute_entering = %SolidOp{
      op: :set,
      seq: 701,
      n: 0,
      center_m: {-0.5, 5.0, 10.0},
      half_m: {0.06, 1.0, 0.8},
      motion_kind: :revolute,
      arm_m: {0.0, 0.0, 0.8},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 0.0,
      omega_rad_s: 4.0,
      t0_us: 1_000_000,
      t1_us: 1_400_000
    }

    refute PropertyObservation.solid_point_in_window?(revolute_entering.center_m, box)
    assert PropertyObservation.solid_in_window?(revolute_entering, box)

    # 3. 扫掠 AABB 完全在窗外的碰撞体 → 必滤除
    linear_far = %SolidOp{
      op: :set,
      seq: 702,
      n: 0,
      center_m: {-25.0, 5.0, 10.0},
      half_m: {1.0, 0.05, 1.0},
      motion_kind: :linear,
      vel_mps: {5.0, 0.0, 0.0},
      t0_us: 1_000_000,
      t1_us: 3_000_000
    }

    refute PropertyObservation.solid_in_window?(linear_far, box)

    projected =
      Observation.project_solid_ops([linear_entering, revolute_entering, linear_far], %{}, box)

    assert projected == [linear_entering, revolute_entering]
  end
end
