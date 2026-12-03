Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule NpcServer.RouteEmbeddedTest do
  @moduledoc """
  只测试（2a/2b 路线与起点嵌入诊断）：验证 `NpcServer.Route.find/3` 在起点被实心宏格夹嵌时，
  不再靠 `trusted_start: true` 伪造可行步行路线并把 `dig` 省略为 `:same_as_walk`，而是显式回报
  `embedded_cells`、`diggable_embedded`（遵守他人放置与保护区权属）与 `omitted: :start_embedded`；
  同时验证 `run06` 细化格起点（`walk_kind == nil`）仍正常规划步行路线。
  """
  use ExUnit.Case, async: false
  alias NpcServer.Route
  alias VoxelRegion.{Prefab, World}

  @cid 9201
  @other 9202
  @profile %{radius: 0.35, half_height: 0.9, step_height: 1.0, speed: 8.0, skin: 0.01}

  setup do
    root = Path.join(System.tmp_dir!(), "route_embedded_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    catalog = Path.join(root, "properties.json")

    materials =
      for id <- 0..23 do
        %{
          material_id: id,
          max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
          defense: 2.0,
          tags: [],
          responses: [%{action: "damage", multiplier: 1.0}]
        }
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
         production_materials: [11]}
      )

    # 铺一层地面 y=10（x=8..16, z=8..16）
    floor_edits = for x <- 8..16, z <- 8..16, do: {{x, 10, z}, 11}
    {:ok, _} = World.apply_edits(world, floor_edits)

    %{world: world}
  end

  test "起点夹在两块实心宏格中：显式返回 embedded_cells 与可挖清单，不再把 dig 掩盖为 :same_as_walk", %{
    world: world
  } do
    # 天然/运维实心格 (11,11,12) 与另一块实心格 (12,11,12) 夹住起点 (12.0485, 11.9101, 12.36)
    {:ok, _} = World.apply_edits(world, [{{11, 11, 12}, 11}, {{12, 11, 12}, 11}])

    # 把 (11,11,12) 划入他人保护区，验证 diggable_embedded 只列出真正有权挖的格
    {:ok, _} =
      World.author_regions(world, [
        %{holder: {:character, @other}, min: {11, 12}, max: {11, 12}}
      ])

    {:route, plan} =
      Route.prepare({12.048487, 11.9101, 12.36}, @profile, %{
        verb: :find_route,
        min: {13, 11},
        max: {14, 12},
        tool_id: 1
      })

    assert {:ok, answer} = Route.find(world, @cid, plan)
    assert answer.routes == []
    assert answer.embedded_cells == [[11, 11, 12], [12, 11, 12]]
    assert Enum.map(answer.diggable_embedded, & &1.cell) == [[12, 11, 12]]
    assert Enum.all?(answer.omitted, &(&1.reason == :start_embedded))
  end

  test "run06 回归：起点在细化面板格（walk_kind == nil）中仍照常规划步行路线，不误判嵌入", %{
    world: world
  } do
    # 在 (12, 11, 12) 放一个 1/8m 薄微格面板，使其成为 refined 格
    vxpd =
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        macro_cells: [],
        children: [],
        attachments: []
      })

    actor_id = make_ref()

    {:ok, actor_pid} =
      start_supervised(
        {VoxelRegion.TestSupport.Actor,
         %{cid: @cid, gate: self(), identity: actor_id, eye: {12.5, 12.5, 12.5}, tick_us: 16_667}},
        id: make_ref()
      )

    actor = %{
      player: actor_pid,
      gate: self(),
      cid: @cid,
      identity: actor_id,
      eye: {12.5, 12.5, 12.5},
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2
    }

    {:ok, def_id} = World.publish_prefab(world, actor, vxpd, "panel")
    {:ok, _} = World.place_prefab(world, def_id, {12 * 8, 11 * 8, 12 * 8}, 0)

    {:route, plan} =
      Route.prepare({12.5, 11.9101, 12.5}, @profile, %{
        verb: :find_route,
        min: {14, 12},
        max: {14, 12},
        tool_id: 1
      })

    assert {:ok, answer} = Route.find(world, @cid, plan)
    assert answer.embedded_cells == []
    assert answer.authority_embedded == false
    assert Enum.any?(answer.routes, &(&1.kind == :walk))
  end

  test "1b 权威嵌入优先：即使宏格起点无实心（如被细化/结构碰撞体夹嵌），embedded: true 仍显式回报 :start_embedded", %{
    world: world
  } do
    {:route, plan} =
      Route.prepare(
        {12.5, 11.9101, 12.5},
        @profile,
        %{verb: :find_route, min: {14, 12}, max: {14, 12}, tool_id: 1},
        embedded: true
      )

    assert {:ok, answer} = Route.find(world, @cid, plan)
    assert answer.authority_embedded == true
    assert answer.embedded_cells == []
    assert answer.routes == []
    assert Enum.all?(answer.omitted, &(&1.reason == :start_embedded))
  end
end
