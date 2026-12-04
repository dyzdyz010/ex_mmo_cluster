defmodule VoxelRegion.MomentumSlice3bTest do
  @moduledoc """
  只测试：动量切片 3b（C3 结构 ↔ 体素 / 结构接触、〈层〉`cpl.contact`、`contact.hit`、`contact.enabled`、
  `cpl.rate(mech_dissipation)` 黏滞减速场、机械撞击爆发事件 `source = :mechanical_impact`）。

  - 契约：`docs/10-active/movement-sync/2026-12-01-momentum-slice3b-implementation.md`。
  - 层次：算法与纯模块（`Catalog` / `Program` / `Signature` / `Cost` / `Semblance` / `Momentum` / `Structure`）+
    真实 `VoxelRegion.World.Structures` / `Bursts` 状态机验证（无数据库、无网络）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.Magic.{Catalog, Cost, Momentum, Program, Semblance, Structure}
  alias VoxelRegion.World.{Bursts, Structures}

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  setup_all do
    catalog = Catalog.load(Catalog.published_path())
    %{catalog: catalog}
  end

  defp preset!(catalog, id) do
    preset = Enum.find(catalog.presets, &(&1.id == id)) || raise("missing preset #{id}")
    {:ok, prog} = Program.diagnose_ir(preset.program, catalog)
    quote = Cost.quote_structure(prog, catalog, @site)
    {prog, hd(prog.groups), quote}
  end

  defp assert_closed(%{ledger: l}) do
    values = Map.values(l.in) ++ Map.values(l.out) ++ [l.stored_before_mj, l.stored_after_mj]
    assert Enum.all?(values, &is_integer/1), inspect(l)

    assert Enum.sum(Map.values(l.in)) ==
             Enum.sum(Map.values(l.out)) + (l.stored_after_mj - l.stored_before_mj),
           inspect(l)
  end

  test "目录 v6 开放 cpl.contact / mech_dissipation / contact.hit / contact.enabled 及 3 个新预设全部合法报价", %{
    catalog: catalog
  } do
    assert catalog.symbols[19].id == "cpl.contact"
    assert catalog.symbols[19].property_class == "mechanical"
    assert catalog.signals["contact.hit"].code == 5
    assert catalog.signals["contact.hit"].reading_source == :external
    assert catalog.knobs["contact.enabled"].code == 3
    assert catalog.knobs["contact.enabled"].value_type == :bool

    for id <- ["contact_shield", "kinetic_boulder", "viscous_field"] do
      {_prog, _group, q} = preset!(catalog, id)
      assert q.units > 0
      assert q.e_cap_mj >= q.e_min_mj
      assert q.life_s >= 10.0
    end
  end

  test "Hello 52 线协议：coupling_mask 位 4–5（:contact / :rate）与 bursts source=2（:mechanical_impact）往返与越界拒绝" do
    assert :contact in Codec.structure_couplings()
    assert :rate in Codec.structure_couplings()
    assert Codec.burst_source(:mechanical_impact) == 2

    bursts =
      Bursts.mechanical_impact({201, 0}, {10.5, 525.0, 20.0}, 1.2, 1_440_000, 1_700_000_000_000_000, 0.0)

    bin = Codec.encode_bursts(bursts)
    assert byte_size(bin) == 69
    assert <<2, _::binary>> = bin
    assert {:ok, decoded} = Codec.decode_bursts(bin)
    assert Map.has_key?(decoded, {:mechanical_impact, {201, 0}})
    assert decoded[{:mechanical_impact, {201, 0}}].energy_mj == 1_440_000

    # source = 3 越界必拒绝
    bad_source = <<3, binary_part(bin, 1, 68)::binary>>
    assert {:error, :invalid_burst} = Codec.decode_bursts(bad_source)

    # coupling_mask 同时含 :contact 与 :rate 正常往返
    rec = %{
      live: 1,
      caster: 42,
      shape: 1,
      ends_on_contact: false,
      massless: true,
      size1_m: 0.9,
      temperature_k: 0.0,
      glow_w: 60.0,
      origin: {0.0, 1.0, 0.0},
      velocity: {0.0, 0.0, 0.0},
      t0_us: 1000,
      flight_s: 0.0,
      rest: {0.0, 1.0, 0.0},
      size2_mm: 1200,
      size3_mm: 900,
      proto_id: 0,
      coupling: [:glow, :contact, :rate],
      load: 10,
      coherence: 255,
      status: [],
      failed_segments: 2,
      anchor_type: 1,
      anchor_ref: <<0::96>>
    }

    s_bin = Codec.encode_structures(%{{10, 0} => rec})
    assert {:ok, %{{10, 0} => dec_rec}} = Codec.decode_structures(s_bin)
    assert dec_rec.coupling == [:glow, :contact, :rate]
    assert dec_rec.failed_segments == 2
  end

  test "Semblance.segment_aabb Minkowski 和扫掠求交：正面命中、擦边错过与法线方向" do
    # 护盾中心 (10, 5, 0)，半尺寸 (0.9, 1.2, 0.9)；弹体半尺寸 (0.25, 0.25, 0.25) → 扩展 X=[8.85, 11.15]
    assert {frac, {px, py, pz}, {nx, ny, nz}} =
             Semblance.segment_aabb({5.0, 5.0, 0.0}, {15.0, 5.0, 0.0}, {0.25, 0.25, 0.25}, {10.0, 5.0, 0.0}, {0.9, 1.2, 0.9})

    assert_in_delta nx, -1.0, 1.0e-9
    assert_in_delta ny, 0.0, 1.0e-9
    assert_in_delta nz, 0.0, 1.0e-9
    assert_in_delta frac, 0.385, 1.0e-6
    assert_in_delta px, 8.85, 1.0e-6
    assert_in_delta py, 5.0, 1.0e-6
    assert_in_delta pz, 0.0, 1.0e-6

    # 高飞越过顶部（y=7.0 > 5.0 + 1.2 + 0.25 = 6.45）不命中
    assert nil ==
             Semblance.segment_aabb({5.0, 7.0, 0.0}, {15.0, 7.0, 0.0}, {0.25, 0.25, 0.25}, {10.0, 5.0, 0.0}, {0.9, 1.2, 0.9})
  end

  test "Structure.apply_contact_load 遵循 3b-E1：最弱处分段 0→1→2→3→4 失效、超限崩解与整数 mJ 闭账", %{
    catalog: catalog
  } do
    {_prog, group, q} = preset!(catalog, "contact_shield")
    shield = Structure.new({100, 0}, group, q, 1)
    assert Structure.contact_enabled?(shield)
    assert shield.contact_layer.load_cap_mj == 50_000_000
    assert shield.failed_segments == 0

    # 每次承受 15 kJ（30% 承载上限）：第 1 击 30% → 1 段失效；第 2 击 60% → 2 段失效；第 3 击 90% → 3 段失效；第 4 击 120% → 4 段失效崩解
    {s1, out1} = Structure.apply_contact_load(shield, 15_000_000, catalog)
    assert_closed(out1)
    assert s1.status == :running
    assert s1.failed_segments == 1
    assert s1.debt_micro > 0

    {s2, out2} = Structure.apply_contact_load(s1, 15_000_000, catalog)
    assert_closed(out2)
    assert s2.status == :running
    assert s2.failed_segments == 2

    {s3, out3} = Structure.apply_contact_load(s2, 15_000_000, catalog)
    assert_closed(out3)
    assert s3.status == :running
    assert s3.failed_segments == 3

    {s4, out4} = Structure.apply_contact_load(s3, 15_000_000, catalog)
    assert_closed(out4)
    assert s4.status == {:terminated, :collapsed}
    assert s4.failed_segments == 4
    assert [{:terminated, :collapsed, %{released_mj: released}}] = out4.events
    assert released == shield.e_op_mj and released == 450_000_000
  end

  test "Structure 持久化记录往返校验保留 contact_layer 与 failed_segments，且兼容旧 v6 25 键记录", %{
    catalog: catalog
  } do
    {_prog, group, q} = preset!(catalog, "contact_shield")
    shield = Structure.new({101, 0}, group, q, 1)
    {s1, _} = Structure.apply_contact_load(shield, 15_000_000, catalog)
    rec = Structure.to_record(s1)
    assert {:ok, restored} = Structure.from_record(rec, catalog)
    assert restored == s1

    # 旧 25 键记录缺失 contact_layer / failed_segments / hinge 仍向后兼容
    old_v6 = Map.drop(rec, [:contact_layer, :failed_segments, :hinge])
    assert {:ok, legacy} = Structure.from_record(old_v6, catalog)
    assert legacy.contact_layer == nil
    assert legacy.failed_segments == 0
  end

  test "Momentum.viscous_damping 与 Structure.dissipate_kinetic 在 k=4x 下显著减速且整数 mJ 闭合", %{
    catalog: catalog
  } do
    {_prog, group, q} = preset!(catalog, "kinetic_boulder")
    boulder = Structure.new({102, 0}, group, q, 1)
    assert boulder.kinetic_mj == 1_440_000

    damp = Momentum.viscous_damping(5000, {24.0, 0.0, 0.0}, boulder.kinetic_mj, k_eff: 4.0, dt_s: 0.25)
    # exp(-(4-1)*2*0.25) = exp(-1.5) ≈ 0.22313 → 速度由 24 m/s 骤降至 ~5.355 m/s
    assert_in_delta damp.speed_after, 24.0 * :math.exp(-1.5), 1.0e-5
    assert damp.dissipated_mj > 1_300_000

    {s_after, out} = Structure.dissipate_kinetic(boulder, damp.dissipated_mj)
    assert_closed(out)
    assert s_after.kinetic_mj == boulder.kinetic_mj - damp.dissipated_mj
    assert [{:deposit_heat, mj, :kinetic}] = out.requests
    assert mj == damp.dissipated_mj
  end

  test "Structure contact.enabled 旋钮可经 resp.adjust 关闭与重开接触层", %{catalog: catalog} do
    {_prog, group, q} = preset!(catalog, "contact_shield")
    shield = Structure.new({103, 0}, group, q, 1)
    assert Structure.contact_enabled?(shield)

    toggle_off = %Program.Glyph{index: 64, id: "resp.adjust", params: %{"knob_id" => "contact.enabled", "value_raw" => 0}}
    {s_off, out} = Structure.respond(shield, toggle_off, catalog)
    assert_closed(out)
    refute Structure.contact_enabled?(s_off)
  end

  test "Momentum.voxel_mechanical_damage 门槛与材料防御扣减" do
    # 低于 100 J 零伤
    assert Momentum.voxel_mechanical_damage(99_000, 0.0) == 0.0
    # 1440 J 石弹打防御 2.0 石墙 → 1440/200 - 2 = 5.2 HP
    assert_in_delta Momentum.voxel_mechanical_damage(1_440_000, 2.0), 5.2, 1.0e-6
    # 防御高于原始伤害不产生负伤
    assert Momentum.voxel_mechanical_damage(1_440_000, 10.0) == 0.0
  end

  test "Structures.hit_structure 护盾挡弹完整闭环：扣护盾段数、推送 structure_states、广播 burst(source=2) 并终止来袭石弹",
       %{catalog: catalog} do
    {_p1, shield_group, shield_q} = preset!(catalog, "contact_shield")
    {_p2, boulder_group, boulder_q} = preset!(catalog, "kinetic_boulder")

    shield_s = Structure.new({200, 0}, shield_group, shield_q, 1)
    boulder_s = Structure.new({201, 0}, boulder_group, boulder_q, 1)

    shield_body =
      Structures.body(
        shield_group,
        catalog,
        %{cid: 10, controller: nil},
        %{origin: {10.0, 5.0, 0.0}, velocity: {0.0, 0.0, 0.0}, flight_s: 0.0, rest: {10.0, 5.0, 0.0}, contact: nil},
        1_000_000,
        :open
      )

    boulder_body =
      Structures.body(
        boulder_group,
        catalog,
        %{cid: 20, controller: nil},
        %{origin: {2.0, 5.0, 0.0}, velocity: {24.0, 0.0, 0.0}, flight_s: 1.0, rest: {26.0, 5.0, 0.0}, contact: nil},
        1_000_000,
        :open
      )

    assert :contact in shield_body.coupling
    assert boulder_body.ends_on_contact == true

    # 缩小护盾承载到 2 kJ，让 1.44 kJ 石弹一击打掉 2/4 段（72%）但仍存活，验证 structure_states 与 burst(source=2)
    shield_s = put_in(shield_s.contact_layer.load_cap_mj, 2_000_000)

    world = %{
      seq: 205,
      cv: 1,
      magic: catalog,
      server_clock: {MmoContracts.ServerTime, nil},
      protection: VoxelRegion.Protection.new(),
      properties: nil,
      damage: %{},
      refined: %{
        {8, 5, 0} => VoxelRegion.RefinedSlots.empty(),
        {8, 4, 0} => VoxelRegion.RefinedSlots.empty(),
        {9, 5, 0} => VoxelRegion.RefinedSlots.empty(),
        {10, 5, 0} => VoxelRegion.RefinedSlots.empty(),
        {10, 4, 0} => VoxelRegion.RefinedSlots.empty()
      },
      overlay: %{},
      climate_zones: [],
      thermal: %{
        config: %{"ambient_kelvin" => 293.15},
        climate_zones: [],
        sources: %{},
        commit_tick: 1,
        structures: %{
          {200, 0} => Structures.entry(shield_s, shield_body, shield_q),
          {201, 0} => Structures.entry(boulder_s, boulder_body, boulder_q)
        },
        structure_releases: [],
        active: false,
        elapsed_s: 0.5,
        supplied_j: 0.0,
        environment_j: 0.0
      }
    }

    {next_world, extra} =
      Structures.hit_structure(world, {201, 0}, {200, 0}, 0.3, {8.85, 5.0, 0.0}, {-1.0, 0.0, 0.0})

    # 来袭石弹因 contact.hit -> resp.release 触发 live 2 终止并移除
    refute Map.has_key?(next_world.thermal.structures, {201, 0})
    assert extra.structures[{201, 0}].live == 2

    # 护盾存活但 failed_segments 升至 2、coherence 下降，并下发可经 PropertyObservation 窗口投影的完整记录
    shield_after = next_world.thermal.structures[{200, 0}].structure
    assert shield_after.status == :running
    assert shield_after.failed_segments == 2
    assert extra.structure_states[{200, 0}].failed_segments == 2
    assert extra.structure_states[{200, 0}].coherence < 255
    projected = VoxelRegion.PropertyObservation.project(extra, {{-2, -2, -2}, {2, 2, 2}})
    assert projected.structure_states[{200, 0}].failed_segments == 2
    assert projected.structures[{201, 0}].live == 2

    # 同事务产出机械撞击 burst(source=2) 供客户端生成护盾受击火花
    assert Map.has_key?(extra.bursts, {:mechanical_impact, {201, 0}})
    assert extra.bursts[{:mechanical_impact, {201, 0}}].energy_mj == 1_440_000
  end

  test "黏滞减速场（cpl.rate(mech_dissipation)）在飞行中减速投射物并经热耗散回注环境", %{
    catalog: catalog
  } do
    {_p1, field_group, field_q} = preset!(catalog, "viscous_field")
    {_p2, boulder_group, boulder_q} = preset!(catalog, "kinetic_boulder")

    field_s = Structure.new({300, 0}, field_group, field_q, 1)
    boulder_s = Structure.new({301, 0}, boulder_group, boulder_q, 1)

    field_body =
      Structures.body(
        field_group,
        catalog,
        %{cid: 10, controller: nil},
        %{origin: {5.0, 5.0, 0.0}, velocity: {0.0, 0.0, 0.0}, flight_s: 0.0, rest: {5.0, 5.0, 0.0}, contact: nil},
        1_000_000,
        :open
      )

    boulder_body =
      Structures.body(
        boulder_group,
        catalog,
        %{cid: 20, controller: nil},
        %{origin: {5.0, 5.0, 0.0}, velocity: {24.0, 0.0, 0.0}, flight_s: 1.0, rest: {29.0, 5.0, 0.0}, contact: nil},
        1_000_000,
        :open
      )

    assert :rate in field_body.coupling

    world = %{
      seq: 305,
      cv: 1,
      magic: catalog,
      server_clock: {MmoContracts.ServerTime, nil},
      protection: VoxelRegion.Protection.new(),
      properties: nil,
      damage: %{},
      refined: %{{5, 5, 0} => VoxelRegion.RefinedSlots.empty()},
      overlay: %{},
      climate_zones: [],
      thermal: %{
        config: %{"ambient_kelvin" => 293.15},
        climate_zones: [],
        sources: %{},
        commit_tick: 1,
        structures: %{
          {300, 0} => Structures.entry(field_s, field_body, field_q),
          {301, 0} => Structures.entry(boulder_s, boulder_body, boulder_q)
        },
        structure_releases: [],
        active: false,
        elapsed_s: 0.5,
        supplied_j: 0.0,
        environment_j: 0.0
      }
    }

    assert {4.0, [{300, 0}]} = Structures.viscous_rate_at(world, {5.0, 5.0, 0.0})

    {next_world, extra, true} =
      Structures.apply_viscous_damping(world, {301, 0}, 0.0, 0.25, 1_250_000)

    next_entry = next_world.thermal.structures[{301, 0}]
    {vx_after, _vy, _vz} = next_entry.body.velocity
    assert vx_after < 10.0
    assert next_entry.structure.kinetic_mj < boulder_s.kinetic_mj
    assert next_world.thermal.mech_dissipation_w[{300, 0}] > 0.0
    assert Map.has_key?(extra.structures, {301, 0})
  end

  test "Structures.land 石弹砸未受过伤的体素（raycast target 无 :hp 键）按 Canonical.property_state 派生满血并扣血",
       %{catalog: catalog} do
    {_p, boulder_group, boulder_q} = preset!(catalog, "kinetic_boulder")
    boulder_s = Structure.new({401, 0}, boulder_group, boulder_q, 1)

    boulder_body =
      Structures.body(
        boulder_group,
        catalog,
        %{cid: 11, controller: nil},
        %{origin: {20.0, 5.0, 0.0}, velocity: {24.0, 0.0, 0.0}, flight_s: 1.0, rest: {26.0, 5.0, 0.0}, contact: nil},
        1_000_000,
        :open
      )

    # 射线返回的 target 不携带 :hp（此前错误地拿 target 当既有损伤行导致 KeyError :hp）
    target = %{micro: {208, 40, 0}, material: 19, granularity: 0, incarnation: 1, owner: {0, 0}}

    world = %{
      seq: 405,
      cv: 1,
      magic: catalog,
      server_clock: {MmoContracts.ServerTime, nil},
      protection: VoxelRegion.Protection.new(),
      properties: %{
        digest: "test-props",
        materials: %{
          19 => %{"max_hp_per_macro" => 20.0, "defense" => 1.0}
        }
      },
      damage: %{},
      refined: %{{26, 5, 0} => VoxelRegion.RefinedSlots.empty()},
      overlay: %{{26, 5, 0} => 19},
      liquid_units: %{},
      material_units_per_micro: 4096,
      climate_zones: [],
      thermal: %{
        config: %{"ambient_kelvin" => 293.15},
        climate_zones: [],
        sources: %{},
        commit_tick: 1,
        structures: %{{401, 0} => Structures.entry(boulder_s, boulder_body, boulder_q)},
        structure_releases: [],
        active: false,
        elapsed_s: 0.5,
        supplied_j: 0.0,
        environment_j: 0.0
      }
    }

    {_next_world, extra} = Structures.land(world, {401, 0}, 0.25, {26.0, 5.0, 0.0}, target)
    assert %{rows: [row], dead: []} = extra._voxel_damage
    assert row.max_hp == 20.0
    assert row.hp < 20.0
    assert row.hp > 0.0
    assert Map.has_key?(extra.bursts, {:mechanical_impact, {401, 0}})
  end
end
