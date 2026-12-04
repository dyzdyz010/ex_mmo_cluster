defmodule VoxelRegion.LiquidProbeWorldTest do
  @moduledoc "只测试：liquid.scoop 探测（action 0）命中液体表层并返回可供 scoop 使用的 g=0 身份，同时普通采掘工具仍穿透液体命中水底固体。"
  use ExUnit.Case, async: false
  @moduletag :b7
  alias VoxelRegion.World
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @capacity 2_097_152
  @transfer div(@capacity, 4)
  @stone 11
  @water 21

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "b7_probe_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    catalog = Path.join(root, "catalog.json")
    data = Jason.decode!(File.read!(VoxelRegion.TestSupport.catalog()))

    tools =
      for {id, action} <- [{11, "liquid.scoop"}, {12, "liquid.pour"}],
          do: %{
            "tool_id" => id,
            "id" => action,
            "action" => action,
            "power" => 1,
            "range_macro" => 8,
            "interval_seconds" => 0.1,
            "liquid_transfer_units" => @transfer
          }

    data =
      data
      |> Map.update!("tools", &(&1 ++ tools))
      |> Map.update!("tags", &(&1 ++ Enum.map(tools, fn t -> %{"id" => t["action"]} end)))
      |> Map.put("liquid", %{
        "step_seconds" => 3600,
        "gravity_units_per_step" => @transfer,
        "side_units_per_step" => div(@capacity, 16),
        "side_threshold_units" => 0
      })

    File.write!(catalog, Jason.encode!(data))
    prefab = Path.join(root, "prefabs")
    File.mkdir_p!(prefab)

    opts = [
      source: Source,
      log: Log,
      root: root,
      observer: self(),
      property_catalog_path: catalog,
      prefab_catalog_path: prefab,
      name: nil,
      production_materials: [@stone, @water],
      liquid_bounds: {{62, 0, 1}, {66, 4, 4}}
    ]

    world = start_supervised!({World, opts})

    # 射线沿 +Z：水格在 {63, 1, 2}，石格在其后的 {63, 1, 3}。
    {:ok, _} = World.apply_edits(world, [{{63, 1, 3}, @stone}])
    supply = Path.join(root, "water.json")

    File.write!(
      supply,
      Jason.encode!(%{
        classification: "Test-only",
        deposits: [%{macro: [63, 1, 2], material: @water}]
      })
    )

    {:ok, _} = World.liquid_experiment(world, supply)

    actor = %{
      cid: 1001,
      gate: self(),
      identity: :b7_probe,
      refresh: &Actor.tool_context/2,
      eye: {63.5, 1.5, 0.5},
      tick_us: 16_667
    }

    actor = Map.put(actor, :player, start_supervised!({Actor, actor}))
    on_exit(fn -> File.rm_rf!(root) end)
    %{world: world, actor: actor}
  end

  defp probe(world, actor, seq, tool_id) do
    World.tool_intent(world, actor, %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      tool_id: tool_id,
      direction: {0.0, 0.0, 1.0},
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    })
  end

  test "liquid.scoop 探测命中水格并可直接用于 scoop，而镐探测仍穿透水格命中水底石", %{
    world: world,
    actor: actor
  } do
    # 1. 用 liquid.scoop（tool 11）探测（material=0，与 NPC probe_toward 同形）：必须命中前方水格而非穿透到石头。
    assert {:ok, water_target} = probe(world, actor, 1, 11)
    assert water_target.granularity == 0
    assert water_target.material == @water
    assert water_target.micro == {63 * 8, 1 * 8, 2 * 8}

    # 2. 用探测返回的身份直接提交 scoop（production_intent action 2）必须成功并扣除水格数量、增加余额。
    scoop_target = Map.take(water_target, [:micro, :granularity, :incarnation, :owner, :material])

    assert {:ok, _seq} =
             World.production_intent(
               world,
               Map.merge(actor, %{received_us: 1_000_000, clock_node: node()}),
               %{
                 request_id: 2,
                 client_intent_seq: 2,
                 logical_scene_id: 1,
                 action: 2,
                 tool_id: 11,
                 material: @water,
                 coord: {63, 1, 2},
                 target: scoop_target
               }
             )

    snapshot = World.simulation_snapshot(world, [1001], {{0, 0, 0}, {2, 1, 1}})
    assert snapshot.liquid_quantities[{63, 1, 2}] == @capacity - @transfer

    assert Enum.find(World.material_balances(world, 1001), &(&1.material == @water)).balance ==
             @transfer

    # 3. 回归防线：普通镐（tool 1，action "damage"）沿同一射线探测，仍穿透水格命中水底石格 {63, 1, 3}。
    assert {:ok, stone_target} = probe(world, actor, 3, 1)
    assert stone_target.granularity == 0
    assert stone_target.material == @stone
    assert stone_target.micro == {63 * 8, 1 * 8, 3 * 8}

    # 4. 误用 tool_intent action 1 拿着 liquid.scoop 攻击水格，依然被拒为 :use_liquid_tool。
    assert {:error, :use_liquid_tool} =
             World.tool_intent(
               world,
               Map.merge(actor, %{received_us: 2_000_000, clock_node: node()}),
               Map.merge(scoop_target, %{
                 request_id: 4,
                 client_intent_seq: 4,
                 logical_scene_id: 1,
                 action: 1,
                 tool_id: 11,
                 direction: {0.0, 0.0, 1.0}
               })
             )
  end
end
