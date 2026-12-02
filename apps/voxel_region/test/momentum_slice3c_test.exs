defmodule VoxelRegion.MomentumSlice3cTest do
  @moduledoc """
  只测试：动量切片 3c（C4 静止结构运动学碰撞体管道、`contact.pressure` 单向载荷回报与
  魔法目录 v6 增量 `semblance_bridge`）。

  - 契约：`docs/10-active/movement-sync/2026-12-01-momentum-slice3c-implementation.md`。
  - 层次：目录真值 / `Structures` / `Structure` / `Observation` / `WindowSnapshot` /
    `Replica` 端到端状态流转验证（无数据库、无网络）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.{CanonicalDelta, SolidCollider, SolidOp}
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}
  alias VoxelRegion.World.{Observation, Structures, WindowSnapshot}

  @expected_digest "ba26001367704cf949e906e2e91a153875aac1e7a28cbb22c29a57e194c9ed05"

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

  defp make_entry(catalog, preset_id, id, origin, velocity \\ {0.0, 0.0, 0.0}, caster \\ 10) do
    {_prog, group, q} = preset!(catalog, preset_id)
    s = Structure.new(id, group, q, 0)

    body =
      Structures.body(
        group,
        catalog,
        %{cid: caster, controller: nil},
        %{
          origin: origin,
          velocity: velocity,
          flight_s: if(velocity == {0.0, 0.0, 0.0}, do: 0.0, else: 1.0),
          rest: origin,
          contact: nil
        },
        1_000_000,
        :open
      )

    Structures.entry(s, body, q)
  end

  defp minimal_world(catalog, structures, opts) do
    %{
      seq: Keyword.get(opts, :seq, 100),
      cv: Keyword.get(opts, :cv, 1),
      magic: catalog,
      server_clock: {MmoContracts.ServerTime, nil},
      protection: VoxelRegion.Protection.new(),
      properties: nil,
      damage: %{},
      refined: Keyword.get(opts, :refined, %{}),
      refined_owners: %{},
      macro_owners: %{},
      attachments: %{},
      attachment_regions: %{},
      aid_regions: %{},
      instances: %{},
      prefabs: %{},
      liquid_units: %{},
      overlay: Keyword.get(opts, :overlay, %{}),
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

  test "目录 v6 增量：新 digest 校验通过、信号 6 (contact.pressure) 合法、semblance_bridge 报价达标且保留全部 15 个旧预设",
       %{catalog: catalog} do
    assert Catalog.published_digest() == @expected_digest

    file_digest =
      Catalog.published_path()
      |> File.read!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    assert file_digest == @expected_digest
    assert Base.encode16(catalog.digest, case: :lower) == @expected_digest

    # 信号 6: contact.pressure
    sig = catalog.signals["contact.pressure"]
    assert sig != nil
    assert catalog.signals[6] == sig
    assert sig.code == 6
    assert sig.reading_source == :external
    assert sig.class == :lin16
    assert sig.unit == "N"
    assert sig.min == 0
    assert sig.max == 65_535
    assert sig.provider_tags == ["coupling:contact"]
    assert Enum.all?(["gt", "lt", "eq", "rise", "fall"], &(&1 in sig.ops))

    # 保留旧 15 预设 + 新增第 16 个 semblance_bridge
    assert length(catalog.presets) == 16
    preset_ids = Enum.map(catalog.presets, & &1.id)
    assert "contact_shield" in preset_ids
    assert "viscous_field" in preset_ids
    assert "semblance_bridge" in preset_ids

    # semblance_bridge 完整报价（含 10 MJ 魔石预算与复杂度 ω=16 分阶段校验）
    {_prog, group, q} = preset!(catalog, "semblance_bridge")
    total_j = q.total_mj / 1000.0
    assert q.life_s >= 15.0
    assert total_j > 0.0 and total_j <= 2_000_000.0
    assert q.rejects == []
    assert q.units * q.precision <= catalog.caster.resolution_omega
    assert Cost.staged_failure(q, 10_000_000_000, catalog.caster.resolution_omega) == nil
    [shape] = group.shape
    assert shape.id == "form.semblance"
    assert shape.params["shape"] == "block"
    assert shape.params["size1_mm"] == 2000
    assert shape.params["size2_mm"] == 150
    assert shape.params["size3_mm"] == 800
  end

  test "Structures.stationary_contact_solids 过滤静止有效接触结构并按 {seq, n} 严格升序输出", %{
    catalog: catalog
  } do
    bridge = make_entry(catalog, "semblance_bridge", {20, 0}, {12.0, 5.0, 4.0})
    shield = make_entry(catalog, "contact_shield", {10, 1}, {6.0, 5.0, 4.0})
    flying = make_entry(catalog, "kinetic_boulder", {15, 0}, {8.0, 5.0, 4.0}, {18.0, 0.0, 0.0})
    viscous = make_entry(catalog, "viscous_field", {12, 0}, {4.0, 5.0, 4.0})

    # contact.enabled = false 必须被排除
    disabled_shield = make_entry(catalog, "contact_shield", {11, 0}, {3.0, 5.0, 4.0})

    toggle_off = %Program.Glyph{
      index: 64,
      id: "resp.adjust",
      params: %{"knob_id" => "contact.enabled", "value_raw" => 0}
    }

    {s_off, _} = Structure.respond(disabled_shield.structure, toggle_off, catalog)
    disabled_shield = %{disabled_shield | structure: s_off}

    # 已崩解结构必须被排除
    collapsed_shield = make_entry(catalog, "contact_shield", {13, 0}, {2.0, 5.0, 4.0})

    {s_dead, _} =
      Structure.apply_contact_load(collapsed_shield.structure, 60_000_000, catalog)

    assert s_dead.status == {:terminated, :collapsed}
    collapsed_shield = %{collapsed_shield | structure: s_dead}

    structures = %{
      {20, 0} => bridge,
      {10, 1} => shield,
      {15, 0} => flying,
      {12, 0} => viscous,
      {11, 0} => disabled_shield,
      {13, 0} => collapsed_shield
    }

    solids = Structures.stationary_contact_solids(structures)

    assert solids == [
             %SolidCollider{
               seq: 10,
               n: 1,
               center_m: {6.0, 5.0, 4.0},
               half_m: {0.12, 1.1, 0.8}
             },
             %SolidCollider{
               seq: 20,
               n: 0,
               center_m: {12.0, 5.0, 4.0},
               half_m: {2.0, 0.15, 0.8}
             }
           ]
  end

  test "生成 contact_shield、关闭 contact.enabled、崩解全链路：CanonicalDelta.solid_ops、WindowSnapshot 与 Replica 精确镜像",
       %{catalog: catalog} do
    box = {{0, 0, 0}, {1, 1, 1}}
    far_box = {{5, 0, 5}, {6, 1, 6}}
    shield_id = {300, 0}
    shield = make_entry(catalog, "contact_shield", shield_id, {10.0, 5.0, 10.0})
    far_shield = make_entry(catalog, "contact_shield", {301, 0}, {340.0, 5.0, 340.0})

    # 1. Spawn：从空世界引入窗口内护盾 + 窗外护盾
    world0 =
      minimal_world(catalog, %{shield_id => shield, {301, 0} => far_shield},
        seq: 301,
        canonical_subs: %{self() => box},
        canonical_feeds: %{self() => self()},
        replica_subs: %{self() => box},
        published_contact_solids: %{}
      )

    txn_spawn = %{seq: 301, entries: [], coarse: []}
    world1 = Observation.fanout_canonical(world0, txn_spawn, [], [], world0)

    # 窗口内订阅者只看到窗口内 {300, 0} 的 :set；窗外 {301, 0} 被按窗口过滤
    assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: 301, solid_ops: ops_sub}}

    assert ops_sub == [
             %SolidOp{
               op: :set,
               seq: 300,
               n: 0,
               center_m: {10.0, 5.0, 10.0},
               half_m: {0.12, 1.1, 0.8}
             }
           ]

    assert_receive {:canonical_replica_delta,
                    %CanonicalDelta{transaction_seq: 301, solid_ops: ops_rep} = rep_delta_set, []}

    assert ops_rep == ops_sub
    assert Map.has_key?(world1.published_contact_solids, shield_id)
    assert Map.has_key?(world1.published_contact_solids, {301, 0})

    # 2. WindowSnapshot.freeze 必须保留 thermal.structures，供快照按窗口过滤静止碰撞体
    cursor = WindowSnapshot.freeze(world1, box)
    view = drain_cursor(cursor, %{})
    assert Map.has_key?(view.thermal.structures, shield_id)

    in_solids =
      world1
      |> Structures.stationary_contact_solids()
      |> Enum.filter(&VoxelRegion.PropertyObservation.solid_in_window?(&1, box))

    assert in_solids == [
             %SolidCollider{seq: 300, n: 0, center_m: {10.0, 5.0, 10.0}, half_m: {0.12, 1.1, 0.8}}
           ]

    far_solids =
      world1
      |> Structures.stationary_contact_solids()
      |> Enum.filter(&VoxelRegion.PropertyObservation.solid_in_window?(&1, far_box))

    assert far_solids == [
             %SolidCollider{seq: 301, n: 0, center_m: {340.0, 5.0, 340.0}, half_m: {0.12, 1.1, 0.8}}
           ]

    # 3. Replica 镜像 :set → 镜像 :remove
    replica_state = %{
      authority: self(),
      monitor: make_ref(),
      box: box,
      cv: 1,
      seq: 300,
      baseline_seq: 300,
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
      checkpoint_seq: 300,
      update_payload_bytes: 0
    }

    {:noreply, replica_after_set} =
      VoxelRegion.Replica.handle_info({:canonical_replica_delta, rep_delta_set, []}, replica_state)

    assert Map.has_key?(replica_after_set.solids, shield_id)
    assert_receive {:canonical_delta, %CanonicalDelta{solid_ops: ^ops_sub}}

    # 4. 通过 resp.adjust 关闭 contact.enabled → 下一次 fanout_canonical 产出 :remove
    toggle_off = %Program.Glyph{
      index: 64,
      id: "resp.adjust",
      params: %{"knob_id" => "contact.enabled", "value_raw" => 0}
    }

    {s_off, _} = Structure.respond(shield.structure, toggle_off, catalog)
    world2_pre = put_in(world1, [:thermal, :structures, shield_id, :structure], s_off)
    world2_pre = %{world2_pre | seq: 302}

    world2 =
      Observation.fanout_canonical(
        world2_pre,
        %{seq: 302, entries: [], coarse: []},
        [],
        [],
        world2_pre
      )

    assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: 302, solid_ops: ops_off}}
    assert ops_off == [%SolidOp{op: :remove, seq: 300, n: 0}]

    assert_receive {:canonical_replica_delta,
                    %CanonicalDelta{transaction_seq: 302, solid_ops: ^ops_off} = rep_delta_off, []}

    refute Map.has_key?(world2.published_contact_solids, shield_id)

    {:noreply, replica_after_off} =
      VoxelRegion.Replica.handle_info(
        {:canonical_replica_delta, rep_delta_off, []},
        replica_after_set
      )

    refute Map.has_key?(replica_after_off.solids, shield_id)
    assert_receive {:canonical_delta, %CanonicalDelta{solid_ops: ^ops_off}}

    # 5. 重新启用后再崩解删除，同样产出 :remove
    world3_pre = %{
      world1
      | seq: 303,
        thermal: %{world1.thermal | structures: Map.delete(world1.thermal.structures, shield_id)}
    }

    world3 =
      Observation.fanout_canonical(
        world3_pre,
        %{seq: 303, entries: [], coarse: []},
        [],
        [],
        world3_pre
      )

    assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: 303, solid_ops: ops_collapse}}
    assert ops_collapse == [%SolidOp{op: :remove, seq: 300, n: 0}]

    assert_receive {:canonical_replica_delta,
                    %CanonicalDelta{transaction_seq: 303, solid_ops: ^ops_collapse}, []}

    refute Map.has_key?(world3.published_contact_solids, shield_id)
  end

  test "semblance_bridge 消费 contact.pressure：站立点亮、离开回暗、静立不损段；高速撞击触发 contact_hit 与机械扣段",
       %{catalog: catalog} do
    bridge_id = {400, 0}
    bridge = make_entry(catalog, "semblance_bridge", bridge_id, {8.0, 5.0, 8.0})
    assert bridge.structure.glow_w == 50.0
    assert bridge.structure.failed_segments == 0

    air_cells = %{
      {8, 5, 8} => VoxelRegion.RefinedSlots.empty(),
      {16, 5, 8} => VoxelRegion.RefinedSlots.empty()
    }

    world0 = minimal_world(catalog, %{bridge_id => bridge}, seq: 400, refined: air_cells)

    # Tick 1：空桥刚生成（pressure = 0）不应误触发规则 1（fall 100），glow 保持 50 W 且不占用旋钮冷却
    {world1, _extra1} = Structures.tick(world0, 1, %{}, %{})
    assert world1.thermal.structures[bridge_id].structure.glow_w == 50.0
    assert world1.thermal.structures[bridge_id].structure.knob_cooldowns == %{}

    # Tick 2：玩家走上桥（30 拍支撑，体重 729.12 N，零高速撞击）→ pressure = 729 N > 500 → 立即触发规则 0 增亮至 1000 W
    standing_load = %{
      bridge_id => %{
        impulse_ns: 0.0,
        support_ticks: 30,
        max_approach_mps: 0.0,
        hit_count: 0,
        weight_n: 729.12
      }
    }

    {world2_in, true} = Structures.record_contact_load(world1, 1001, standing_load)
    {world2, extra2} = Structures.tick(world2_in, 2, %{}, %{})
    s2 = world2.thermal.structures[bridge_id].structure
    assert s2.glow_w == 1000.0
    assert s2.failed_segments == 0
    assert s2.status == :running
    assert extra2.structure_states[bridge_id].glow_w == 1000.0
    # 载荷表在拍首已清空
    refute Map.has_key?(world2.thermal, :pending_contact_loads)

    # Tick 3..5：玩家继续在桥上停留 1.5 s（跨过 glow.power 2 s 旋钮冷却），亮度维持 1000 W 且零损段
    world5 =
      Enum.reduce(3..5, world2, fn t, w ->
        {w_in, true} = Structures.record_contact_load(w, 1001, standing_load)
        {nw, _} = Structures.tick(w_in, t, %{}, %{})
        assert nw.thermal.structures[bridge_id].structure.glow_w == 1000.0
        assert nw.thermal.structures[bridge_id].structure.failed_segments == 0
        nw
      end)

    # Tick 6：玩家离开桥面（pressure 跌落至 0 < 100，冷却已过）→ 触发规则 1（fall 100）回暗至 50 W
    {world6, extra6} = Structures.tick(world5, 6, %{}, %{})
    s6 = world6.thermal.structures[bridge_id].structure
    assert s6.glow_w == 50.0
    assert s6.failed_segments == 0
    assert extra6.structure_states[bridge_id].glow_w == 50.0

    # 高速撞击（approach = 20 m/s, impulse = 800 N·s → 冲击能 8 kJ）在护盾承载 20 kJ 下应触发机械扣段（1/4 段）
    shield_id = {401, 0}
    shield = make_entry(catalog, "contact_shield", shield_id, {16.0, 5.0, 8.0})
    shield = put_in(shield.structure.contact_layer.load_cap_mj, 20_000_000)

    {w_hit, true} =
      minimal_world(catalog, %{shield_id => shield}, seq: 410, refined: air_cells)
      |> Structures.record_contact_load(1002, %{
        shield_id => %{
          impulse_ns: 800.0,
          support_ticks: 0,
          max_approach_mps: 20.0,
          hit_count: 1,
          weight_n: 729.12
        }
      })

    {w_after_hit, _extra_hit} = Structures.tick(w_hit, 1, %{}, %{})
    s_hit = w_after_hit.thermal.structures[shield_id].structure
    assert s_hit.status == :running
    assert s_hit.failed_segments == 1
  end

  test "Semblance.segment 地面微格棱边平票时优先取 +Y 顶面，绝不把护盾下半截沉入地底" do
    a = {20.5, 525.5, 9.5}
    b = {20.5 + 8.0, 525.5 - 6.0, 9.5}
    cast = fn _a, _d, _l, s -> {{%{micro: {180, 4191, 76}}, {180, 4191, 76}}, s} end

    assert {{_frac, {cx, cy, cz}, _hit}, :s} =
             VoxelRegion.Magic.Semblance.segment(a, b, {0.12, 1.10, 0.80}, :s, cast)

    assert_in_delta cx, 22.5, 1.0e-6
    assert_in_delta cy, 525.10, 1.0e-6
    assert_in_delta cz, 9.5, 1.0e-6
  end

  test "默认 contact_shield（anchor.hand）在人正前方贴地展开，并按 ±X / ±Z 主轴自动对齐薄厚与宽面",
       %{catalog: catalog} do
    {_prog, group, quote} = preset!(catalog, "contact_shield")
    assert group.form_anchor.id == "anchor.hand"
    assert quote.life_s >= 20.0

    # 校验 ±X 与 ±Z 两个主朝向下的物理体尺寸与落地中心
    launch_x = %{
      origin: {20.35, 525.10, 9.5},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {20.35, 525.10, 9.5},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    actor = %{cid: 1, controller: :player}
    body_x = Structures.body(group, catalog, actor, launch_x, 0, :all)
    assert body_x.half == {0.12, 1.10, 0.80}
    assert body_x.size1_m == 0.12
    assert body_x.size2_mm == 1100
    assert body_x.size3_mm == 800

    launch_z = %{launch_x | direction: {0.0, 0.0, 1.0}}
    body_z = Structures.body(group, catalog, actor, launch_z, 0, :all)
    assert body_z.half == {0.80, 1.10, 0.12}
    assert body_z.size1_m == 0.80
    assert body_z.size2_mm == 1100
    assert body_z.size3_mm == 120
  end

  defp drain_cursor(cursor, acc) do
    case WindowSnapshot.next(cursor) do
      :done -> acc
      {items, next} -> drain_cursor(next, WindowSnapshot.accept(acc, items))
    end
  end
end
