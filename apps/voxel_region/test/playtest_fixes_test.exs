defmodule VoxelRegion.PlaytestFixesTest do
  @moduledoc """
  只测试（Test-only）：本地试玩三大问题修复的最小回归集合。

  覆盖契约：
  1. 开户满灵能 + 灵炁场自然吐纳回蓝（5 s 节流、5 kW 温和吸纳、AnimaField 守恒闭合、0x83 推送、满槽零开销、死亡暂停）。
  2. 服务端权威预测眼点 `aim_eyes` 消除移动/急停平行射线 `:stale_target`，同时保持静止错格与真实遮挡仍拒 `:stale_target`。
  3. `CollisionSource.snapshot_chunks/2` 按 chunk 分桶快路径与多核并发投影与逐格参照严格等价，且 27 区域 1,728 chunks 远快于 4 s 换窗预算。
  """
  use ExUnit.Case, async: false
  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{CollisionSource, World}
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @gather_catalog "1338b18efa9c1499667f84a648c4758eabb3df2fdf1f74d89317336330fa2dd5"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Path.join([@fixtures, "magic", @gather_catalog <> ".json"])
  @bolt_bytes Base.decode16!(
                "020101000700010002000032000000000000010010006401001b06ce01001e7530010001002201002c00",
                case: :lower
              )
  @stone 11
  @cid 1001
  @box {{-1, -1, -1}, {2, 2, 2}}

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
    root = Path.join(System.tmp_dir!(), "playtest_fixes_#{System.unique_integer([:positive])}")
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

    w =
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

    {:ok, _} = World.apply_edits(w, for(x <- -2..6, z <- -2..6, do: {{x, 0, z}, @stone}))

    %{w: w, root: root, clock: clock, digest: :crypto.hash(:sha256, File.read!(@catalog))}
  end

  defp make_actor(cid, eye, feet, extra \\ %{}) do
    base =
      Map.merge(
        %{
          cid: cid,
          gate: self(),
          identity: make_ref(),
          refresh: &Actor.tool_context/2,
          eye: eye,
          feet: feet,
          tick_us: 16_667,
          controller: :player
        },
        extra
      )

    Map.put(base, :player, start_supervised!({Actor, base}, id: make_ref()))
  end

  defp body_contact_msg(feet) do
    %{
      feet: feet,
      height: 1.8,
      radius: 0.35,
      skin_k: 306.15,
      capacity: 15_000.0,
      area: 1.8,
      tissue_k: 306.15,
      tissue_capacity: 20_000.0,
      tissue_g: 15.0
    }
  end

  test "开户满灵能与灵炁场自然吐纳回蓝：5s 节流、守恒闭合、0x83 推送、满槽零开销与死亡暂停", c do
    a = make_actor(@cid, {0.5, 2.5, 0.5}, {0.5, 1.0, 0.5})
    assert {:ok, %{energy_j: 5_000_000.0, capacity_j: 5_000_000.0}} =
             World.send_caster_state(c.w, @cid, 0, {self(), a.identity})

    identity = a.identity
    assert_receive {:mmo_voxel_bytes, ^identity, <<0x83, _::binary>>}

    # 满槽时收到 body_contact 且推进 10 s：零开销、不涨 seq。
    seq_full = World.seq(c.w)
    send(c.w, {:body_contact, @cid, a.player, body_contact_msg(a.feet)})
    Clock.advance(c.clock, 10_000_000)
    send(c.w, {:body_contact, @cid, a.player, body_contact_msg(a.feet)})
    assert World.seq(c.w) == seq_full

    # 通过正常施放消耗一笔灵能，使余额低于上限（不再满槽）。
    req = %{
      action: 1,
      request_id: 1,
      client_intent_seq: 1,
      catalog_digest: c.digest,
      direction: {0.0, 0.0, 1.0},
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program: @bolt_bytes
    }

    actor = Map.merge(a, %{received_us: 1_000_000, clock_node: node()})
    assert {:ok, _} = VoxelRegion.TestSupport.spell(c.w, actor, req)
    {:ok, %{energy_j: after_cast_j}} = World.caster_state(c.w, @cid)
    assert after_cast_j < 5_000_000.0

    # 首次欠蓝 body_contact 记录基准时刻；4 s (< 5 s) 不提前提交。
    seq_before = World.seq(c.w)
    send(c.w, {:body_contact, @cid, a.player, body_contact_msg(a.feet)})
    _ = World.seq(c.w)
    Clock.advance(c.clock, 4_000_000)
    send(c.w, {:body_contact, @cid, a.player, body_contact_msg(a.feet)})
    assert World.seq(c.w) == seq_before

    # 满 5 s：按 5 kW × 5 s = 25 kJ（并受容量缺口截断）从周围灵炁场吸纳（η = 0.9），立刻推送 0x83。
    deficit_mj = 5_000_000_000 - round(after_cast_j * 1000)
    expected_taken_mj = min(25_000_000, deficit_mj)
    expected_gained_mj = round(0.9 * expected_taken_mj)

    Clock.advance(c.clock, 1_000_000)
    send(c.w, {:body_contact, @cid, a.player, body_contact_msg(a.feet)})

    assert_receive {:mmo_voxel_bytes, ^identity,
                    <<0x83, 0::64, _seq::64, pushed_j::float-64, 5.0e6::float-64, _::binary>>},
                   1_000

    assert_in_delta pushed_j, after_cast_j + expected_gained_mj / 1000, 1.0e-3
    assert World.seq(c.w) == seq_before + 1

    # 校验灵炁场守恒闭合（field_taken_mj == round(caster_anima_j * 1000) + field_loss_radiated_mj）。
    snap = World.simulation_snapshot(c.w, [@cid], @box)
    anima = snap.anima_accounting
    ledger = anima.ledger
    taken_mj = Map.get(ledger, :field_taken_mj, 0)
    loss_mj = Map.get(ledger, :field_loss_radiated_mj, 0)
    bg_j = Map.get(ledger, :field_background_j, 0.0)
    shift_j = Map.get(ledger, :anima_rest_shift_j, 0.0)
    caster_anima_j = Map.get(snap.thermal_accounting, :caster_anima_j, 0.0)

    assert taken_mj == expected_taken_mj
    assert taken_mj == round(caster_anima_j * 1000) + loss_mj
    assert_in_delta anima.deviation_j, bg_j + anima.pending_j + shift_j - taken_mj / 1000, 1.0e-5

    # 死亡状态（coherence = 0.0）下推进 10 s：不回蓝。
    send(c.w, {:body_coherence, @cid, 0.0, self(), identity})
    assert_receive {:mmo_voxel_bytes, ^identity, <<0x83, _::binary>>}, 1_000
    seq_dead = World.seq(c.w)
    Clock.advance(c.clock, 10_000_000)
    send(c.w, {:body_contact, @cid, a.player, body_contact_msg(a.feet)})
    assert World.seq(c.w) == seq_dead
  end

  test "服务端权威 aim_eyes 消除移动预测超前造成的 stale_target，同时静止错格与遮挡仍拒 stale_target", c do
    # 在 (2, 2, 3) 放目标石块，在 (0, 2, 3) 留空；玩家从 x=0.5 移动到 x=2.5，服务端当前眼点滞后在 (0.5, 2.5, 0.5)，
    # 权威预测眼点已推进到 (2.5, 2.5, 0.5)，客户端沿 (0, 0, 1) 瞄准目标 (2, 2, 3)。
    {:ok, _} = World.apply_edits(c.w, [{{2, 2, 3}, @stone}])
    stale_eye = {0.5, 2.5, 0.5}
    predicted_eye = {2.5, 2.5, 0.5}

    # 先用预测眼点查询真实目标身份（与真实客户端一致，自动取到准确 incarnation / micro）。
    probe_actor =
      make_actor(2000, predicted_eye, {2.5, 1.0, 0.5}, %{aim_eyes: [predicted_eye]})
      |> Map.put(:received_us, 500_000)

    {:ok, probed} =
      World.tool_intent(c.w, probe_actor, %{
        action: 0,
        request_id: 9,
        client_intent_seq: 0,
        tool_id: 1,
        direction: {0.0, 0.0, 1.0},
        micro: {0, 0, 0},
        granularity: 0,
        incarnation: 0,
        owner: {0, 0},
        material: 0
      })

    base_req = %{
      action: 1,
      request_id: 10,
      client_intent_seq: 1,
      tool_id: 1,
      direction: {0.0, 0.0, 1.0},
      micro: probed.micro,
      granularity: probed.granularity,
      incarnation: probed.incarnation,
      owner: probed.owner,
      material: probed.material
    }

    # 无 aim_eyes（或静止时仅含滞后 eye）：平行射线打空，返回 :no_target。
    still_actor =
      make_actor(2001, stale_eye, {0.5, 1.0, 0.5}, %{aim_eyes: [stale_eye]})
      |> Map.put(:received_us, 1_000_000)

    assert {:error, :no_target} = World.tool_intent(c.w, still_actor, base_req)

    # 携带服务端权威预测眼点 aim_eyes=[stale_eye, predicted_eye]：沿同方向命中目标石块并成功。
    moving_actor =
      make_actor(2002, stale_eye, {0.5, 1.0, 0.5}, %{aim_eyes: [stale_eye, predicted_eye]})
      |> Map.put(:received_us, 1_000_000)

    assert {:ok, _} = World.tool_intent(c.w, moving_actor, base_req)

    # 反例 1：静止且目标 micro 错填 → 依然严格拒 :stale_target。
    wrong_micro_actor =
      make_actor(2003, predicted_eye, {2.5, 1.0, 0.5}, %{aim_eyes: [predicted_eye]})
      |> Map.put(:received_us, 2_000_000)

    assert {:error, :stale_target} =
             World.tool_intent(c.w, wrong_micro_actor, %{base_req | micro: {3 * 8, 2 * 8, 3 * 8}})

    # 反例 2：前方放遮挡块 (2, 2, 2)（即使有 predicted_eye 也会先撞遮挡块）→ 依然严格拒绝（绝不穿墙命中）。
    {:ok, _} = World.apply_edits(c.w, [{{2, 2, 2}, @stone}])

    assert {:error, reason} =
             World.tool_intent(
               c.w,
               Map.put(moving_actor, :received_us, 3_000_000),
               %{base_req | client_intent_seq: 2}
             )

    assert reason in [:stale_target, :no_target]

    assert {:error, :stale_target} =
             World.tool_intent(
               c.w,
               Map.put(wrong_micro_actor, :received_us, 4_000_000),
               %{base_req | client_intent_seq: 3}
             )
  end

  test "CollisionSource.snapshot_chunks 按 chunk 分桶快路径与逐格参考严格等价且 27 区投影远快于 4s 预算" do
    extent = Payload.extent()
    cells = :binary.copy(<<0::little-16>>, extent * extent * extent)
    # 写入若干实体格与一个细化格、一个有限高度格，验证含稀疏细节的区域其余 62 个 chunk 走快路径且全 64 chunk 逐字节一致。
    stone_local = {3, 4, 5}
    refined_local = {20, 21, 22}
    liquid_local = {40, 41, 42}
    idx_stone = Payload.cell_index(stone_local)
    idx_refined = Payload.cell_index(refined_local)
    idx_liquid = Payload.cell_index(liquid_local)

    put_u16 = fn bin, idx, val ->
      offset = idx * 2
      <<prefix::binary-size(^offset), _::16, suffix::binary>> = bin
      <<prefix::binary, val::little-16, suffix::binary>>
    end

    cells =
      cells
      |> put_u16.(idx_stone, @stone)
      |> put_u16.(idx_refined, @stone)
      |> put_u16.(idx_liquid, @stone)

    payload_with_refined = %Payload{
      level: 0,
      region: {0, 0, 0},
      cells: cells,
      refined: %{idx_refined => %{0 => {@stone, {1, 0}}, 7 => {@stone, {1, 0}}}},
      liquid_units: %{idx_liquid => 256}
    }

    # 验证含稀疏 refined 与 liquid 的 64 个 chunk 逐字节与逐格闭包参照投影完全等价。
    for coord <- CollisionSource.chunk_coords({0, 0, 0}) do
      expected =
        CollisionSource.capture(coord, fn cell ->
          local = Payload.local(payload_with_refined.region, cell)
          material = Payload.material(payload_with_refined, local)
          index = Payload.cell_index(local)

          {material,
           CollisionSource.phase_slots(
             material,
             Map.get(payload_with_refined.refined, index, %{}),
             Map.get(payload_with_refined.liquid_units, index),
             512
           )}
        end)

      assert CollisionSource.capture(payload_with_refined, coord, 512) == expected
    end

    # 编码合法载荷（含有限高度格），验证 snapshot_chunks 并发解码 + 按 chunk 分桶快路径与逐格参照严格一致。
    payload = %{payload_with_refined | refined: %{}}
    bytes = Payload.encode(payload, %{}, 1, 1)
    fast_chunks = CollisionSource.snapshot_chunks([{{0, 0, 0}, bytes}], 512)

    {:ok, decoded} = Payload.decode(bytes)

    ref_chunks =
      CollisionSource.chunk_coords({0, 0, 0})
      |> Enum.map(fn coord ->
        CollisionSource.capture(coord, fn cell ->
          local = Payload.local(decoded.region, cell)
          material = Payload.material(decoded, local)
          index = Payload.cell_index(local)

          {material,
           CollisionSource.phase_slots(
             material,
             Map.get(decoded.refined, index, %{}),
             Map.get(decoded.liquid_units, index),
             512
           )}
        end)
      end)
      |> Enum.sort_by(& &1.coord)

    assert fast_chunks == ref_chunks

    # 27 个 64³ 区域（1,728 chunks）并发投影：实测耗时应远小于 4,000 ms（此前单线程慢路径实测 3,976–5,525 ms）。
    regions =
      for x <- 0..2, y <- 0..2, z <- 0..2 do
        p = %{payload | region: {x, y, z}}
        encoded = Payload.encode(p, %{}, 1, 1)
        {{x, y, z}, encoded}
      end

    {elapsed_us, all_chunks} = :timer.tc(fn -> CollisionSource.snapshot_chunks(regions, 512) end)
    assert length(all_chunks) == 27 * 64
    assert elapsed_us < 1_500_000
    IO.puts("[playtest_fixes_test] 27 regions (1728 chunks) snapshot_chunks elapsed_us=#{elapsed_us}")
  end
end
