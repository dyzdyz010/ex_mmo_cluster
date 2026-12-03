Code.require_file("../support/world_fixtures.exs", __DIR__)

defmodule VoxelRegion.BodyAdmissionWorldTest do
  @moduledoc """
  只测试（1a 放置身体相交准入）：真实 `VoxelRegion.World` 提交边界验证“新增实心阻挡体不得与在场角色胶囊相交”。

  契约：
  - 实心宏格放置（`Production.build_material`）与 prefab 放置（`Prefabs.place_aligned_tree`）在提交边界检查新增阻挡体是否与
    `actor` 携带的胶囊（含自身与场景内其他存活角色，按 `r + skin` 外扩、轴段半长 `half_height - radius`）正体积相交；
  - 相交时原子拒绝 `{:error, :occupied_by_body}`，余额与 `World.seq` 不变；
  - 脚下支撑格、格心站立时四邻围墙（交集为 0）、非阻挡花草（`blocks_movement? == false`）与未重叠邻格仍正常放行。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.World

  @profile %{radius: 0.35, half_height: 0.9, skin: 0.01}
  # 石砚落地实测几何（P0-0 复现）：脚踩 y=511 顶面，中心 (12.4985, 512.9101, 21.8623)
  @shiyan_pos {12.498487397183007, 512.9100999999999, 21.862290818733904}
  @shiyan_eye {12.498487397183007, 513.5100999999999, 21.862290818733904}
  # 最小 VXPD v3 定义：锚点相对微格 (3, 3, 0) 处 1 个材料 11（stone，实心阻挡）
  @vxpd_stone "VXPD" <>
                <<3::32-little, 1::32-little, 3::signed-little-32, 3::signed-little-32,
                  0::signed-little-32, 11::16-little, 0::32, 0::32, 0::32>>

  setup do
    root = Path.join(System.tmp_dir!(), "body_admission_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    catalog = Path.join(root, "properties.json")

    materials =
      for id <- 0..39 do
        base = %{
          material_id: id,
          max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
          defense: 2.0,
          tags: [],
          responses: [%{action: "damage", multiplier: 1.0}]
        }

        if id == 32, do: Map.put(base, :place_units, 128), else: base
      end

    File.write!(
      catalog,
      Jason.encode!(%{
        schema_version: 1,
        tags: [%{id: "damage"}],
        materials: materials,
        tools: [
          %{
            id: "pickaxe",
            tool_id: 1,
            action: "damage",
            power: 30.0,
            range_macro: 6.0,
            interval_seconds: 0.5
          }
        ],
        definitions: []
      })
    )

    world =
      start_supervised!(
        {World,
         source: VoxelRegion.TestSupport.Source,
         root: root,
         observer: self(),
         name: nil,
         property_catalog_path: catalog,
         prefab_catalog_path: nil,
         production_materials: [1, 11, 32]}
      )

    {:ok, _} =
      World.material_supply(world, 1001, "seed", %{1 => 10_000, 11 => 10_000, 32 => 10_000})

    %{world: world}
  end

  defp make_actor(cid, pos, eye, extra \\ %{}) do
    identity = make_ref()

    {:ok, pid} =
      start_supervised(
        {VoxelRegion.TestSupport.Actor,
         Map.merge(
           %{
             cid: cid,
             gate: self(),
             identity: identity,
             eye: eye,
             position: pos,
             profile: @profile,
             sim_tick: 100,
             tick_us: 16_667
           },
           extra
         )},
        id: make_ref()
      )

    %{
      player: pid,
      gate: self(),
      cid: cid,
      identity: identity,
      eye: eye,
      position: pos,
      profile: @profile,
      sim_tick: 100,
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2
    }
    |> Map.merge(extra)
  end

  defp place_req(seq, coord, material \\ 11) do
    %{
      request_id: seq,
      client_intent_seq: seq,
      action: 1,
      tool_id: 1,
      material: material,
      coord: coord
    }
  end

  defp balance(world, cid, material),
    do: Enum.find(World.material_balances(world, cid), &(&1.material == material)).balance

  test "石砚同几何：自埋两格 (12,512,21)/(12,512,22) 原子拒绝，余额与 seq 不变；邻格 (12,512,23) 与脚下格允许", %{
    world: world
  } do
    actor = make_actor(1001, @shiyan_pos, @shiyan_eye)
    seq0 = World.seq(world)
    bal0 = balance(world, 1001, 11)

    # 1. 中心格 (12,512,21)：正体积相交 -> 拒绝，余额与 seq 不变
    assert {:error, :occupied_by_body} =
             World.production_intent(world, actor, place_req(1, {12, 512, 21}))

    assert World.seq(world) == seq0
    assert balance(world, 1001, 11) == bal0

    # 2. 跨格胶囊覆盖的相邻格 (12,512,22)：z 距 22.0 仅 0.1377 < 0.36 -> 拒绝，不能漏检
    assert {:error, :occupied_by_body} =
             World.production_intent(world, actor, place_req(2, {12, 512, 22}))

    assert World.seq(world) == seq0
    assert balance(world, 1001, 11) == bal0

    # 3. 不相交的邻格 (12,512,23)：允许提交
    assert {:ok, seq1} = World.production_intent(world, actor, place_req(3, {12, 512, 23}))
    assert seq1 == seq0 + 1

    # 4. 脚下支撑格 (12,511,21)：贴合 skin 间隙不穿透 -> 允许提交
    assert {:ok, seq2} = World.production_intent(world, actor, place_req(4, {12, 511, 21}))
    assert seq2 == seq1 + 1
  end

  test "格心站立时四邻合法砌墙允许；压入他人胶囊拒绝；非阻挡花草在脚下允许", %{world: world} do
    # 站在 (12,512,22) 格心，距四邻边各 0.50m > r+skin=0.36m
    center_pos = {12.5, 512.9100999999999, 22.5}
    center_eye = {12.5, 513.5100999999999, 22.5}

    bystander = %{
      cid: 2002,
      position: {14.5, 512.9100999999999, 22.5},
      profile: @profile,
      sim_tick: 100
    }

    actor = make_actor(1001, center_pos, center_eye, %{body_capsules: [bystander]})

    # 四邻砌墙：交集为 0，合法
    assert {:ok, _} = World.production_intent(world, actor, place_req(1, {11, 512, 22}))

    # 压入他人胶囊 (14,512,22)：拒绝且 seq 不变
    seq_before = World.seq(world)

    assert {:error, :occupied_by_body} =
             World.production_intent(world, actor, place_req(2, {14, 512, 22}))

    assert World.seq(world) == seq_before

    # 先放土 (material=1) 在脚下 (12,511,22)，再在自己站立格 (12,512,22) 种非阻挡花草 (material=32)：必须放行
    assert {:ok, _} = World.production_intent(world, actor, place_req(3, {12, 511, 22}, 1))
    assert {:ok, _} = World.production_intent(world, actor, place_req(4, {12, 512, 22}, 32))
  end

  test "prefab 放置新增实心微格与角色胶囊相交时原子拒绝，不相交时放行", %{world: world} do
    actor = make_actor(1001, @shiyan_pos, @shiyan_eye)
    {:ok, def_id} = World.publish_prefab(world, actor, @vxpd_stone, "single-micro-stone")

    # 锚点对齐至 (12, 512, 22) 宏格起点，定义内微格 (3,3,0) = [12.375,12.5]×[512.375,512.5]×[22.0,22.125]
    # 石砚胶囊中心 (12.4985, 512.9101, 21.8623) 到微格 (3,3,0) 距离 = 0.1377 < 0.36 -> 相交！
    seq0 = World.seq(world)

    overlap_req = %{
      request_id: 10,
      client_intent_seq: 10,
      definition_id: def_id,
      anchor: {12 * 8, 512 * 8, 22 * 8},
      orientation: 0
    }

    assert {:error, :occupied_by_body} =
             World.prefab_intent(world, actor, :voxel_prefab_place_v1, overlap_req)

    assert World.seq(world) == seq0

    # 不相交的锚点 (12, 512, 23) 微格 (0,0,0) -> 放行
    clear_req = %{
      request_id: 11,
      client_intent_seq: 11,
      definition_id: def_id,
      anchor: {12 * 8, 512 * 8, 23 * 8},
      orientation: 0
    }

    assert {:ok, seq1} = World.prefab_intent(world, actor, :voxel_prefab_place_v1, clear_req)
    assert seq1 == seq0 + 1
  end
end
