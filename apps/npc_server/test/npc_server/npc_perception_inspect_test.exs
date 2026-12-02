unless Code.ensure_loaded?(VoxelRegion.TestSupport) do
  Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)
end

defmodule NpcServer.NpcPerceptionInspectTest do
  @moduledoc """
  只测试：P1-B（决策稿 §三 P-2）的纯算法与契约：
  1. `NpcServer.Perception.project/3` 对 `:inspect` 的完整场投影（g0/g1 热/火/燃料/开关/电路活跃格、
     g2 构件与 g3 附件的可选热电开关字段、保护区、拟态、环境温度、液体数量，以及 `Context.plain` 的 JSON 可编码性）；
  2. `NpcServer.WorldRequest.build/2` 与 `NpcServer.Abilities.command/4` 对 `cast_spell` 的可选 `semblance` 传递与非法值拒收；
  3. `NpcServer.Perception.read/3` 对 `:inspect`、`:catalog :materials` 与 `:catalog :tools` 的真实 World 只读补齐。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.Codec
  alias NpcServer.{Abilities, Context, Perception, WorldRequest}

  @context %{seq: 5, scene_id: 1, eye: nil}
  @ignite ~s({"v":1,"target":{"kind":"aim"},"emit":"at_target","steps":[{"sym":"act.heat","args":{"energy_j":400000,"power_w":200000}}]})
  @dispel ~s({"v":1,"target":{"kind":"aim"},"emit":"at_target","steps":[{"sym":"act.dispel","args":{}}]})
  @digest :binary.copy(<<0xEE>>, 32)

  describe "Perception.project(:inspect) 世界场投影" do
    test "投影 g0/g1 活跃格、g2/g3 热电开关字段、protection、semblances、ambient_kelvin 与 liquid_quantities，且可 JSON 编码" do
      g0_fire = %{
        granularity: 0,
        micro: {16, 512, 80},
        incarnation: 3,
        owner: {0, 0},
        material: 19,
        hp: 85.0,
        max_hp: 100.0,
        temperature_kelvin: 680.5,
        burning: true,
        remaining_fuel_j: 40_000_000.0,
        closed: nil
      }

      g1_switch = %{
        granularity: 1,
        micro: {24, 512, 80},
        incarnation: 10,
        owner: {10, 0},
        material: 41,
        temperature_kelvin: 310.0,
        closed: false,
        electric_w: 12.5,
        current_a: 0.5
      }

      g2_component = %{
        granularity: 2,
        micro: {8, 512, 80},
        incarnation: 10,
        owner: {10, 0},
        material: 19,
        hp: 45.0,
        max_hp: 50.0,
        temperature_kelvin: 420.0,
        burning: true,
        closed: nil,
        observation_cells: [{1, 64, 10}]
      }

      g3_attachment = %{
        granularity: 3,
        micro: {32, 512, 80},
        incarnation: 41,
        owner: {41, 1},
        material: 41,
        hp: 0.19,
        max_hp: 0.19,
        temperature_kelvin: 305.2,
        burning: false,
        closed: true,
        electric_w: 24.0,
        current_a: 1.0,
        stored_j: 5_000.0,
        source_emf_v: 24.0,
        source_current_a: 1.0
      }

      outcome = %{
        id: 1,
        verb: :inspect,
        status: :done,
        reason: nil,
        data: %{
          seq: 99,
          bounds_region_half_open: {{-1, 0, -1}, {2, 2, 2}},
          property_states: [g0_fire, g1_switch, g2_component, g3_attachment],
          property_context: %{
            hp_enabled: true,
            digest: @digest,
            thermal_enabled: true,
            ambient_kelvin: 293.15
          },
          protection: %{
            {12, 1} => %{
              holder: {:character, 1001},
              min: {0, 0},
              max: {15, 15},
              created_seq: 12,
              created_by: 1001
            },
            {5, 1} => %{
              holder: :reserved,
              min: {-10, -10},
              max: {-1, -1},
              created_seq: 5,
              created_by: nil
            }
          },
          semblances: %{
            {18, 2} => %{
              caster: 9201,
              shape: 0,
              radius_m: 0.3,
              temperature_k: 800.0,
              glow_w: 10.0,
              lifetime_s: 30.0,
              age_s: 2.5,
              origin: {2.0, 65.0, 10.0},
              rest: {4.0, 64.3, 10.0}
            }
          },
          liquid_quantities: %{
            {3, 64, 10} => 2_097_152,
            {20, 64, 10} => 524_288
          }
        }
      }

      assert [%{data: data}] = Perception.project(outcome, [], {2.0, 64.9, 10.0})

      assert data.seq == 99
      assert data.ambient_kelvin == 293.15
      assert data.total == %{attachments: 1, components: 1, cells: 2}

      # g0 / g1 活跃格按距离排序，保留非 nil 字段并附 target 句柄。
      assert [cell_fire, cell_switch] = data.cells

      assert %{
               granularity: 0,
               micro: {16, 512, 80},
               material: 19,
               hp: 85.0,
               max_hp: 100.0,
               temperature_kelvin: 680.5,
               burning: true,
               remaining_fuel_j: 40_000_000.0,
               target: %{
                 granularity: 0,
                 micro: {16, 512, 80},
                 incarnation: 3,
                 owner: {0, 0},
                 material: 19,
                 direction: nil
               }
             } = cell_fire

      refute Map.has_key?(cell_fire, :closed)

      assert %{
               granularity: 1,
               micro: {24, 512, 80},
               material: 41,
               temperature_kelvin: 310.0,
               closed: false,
               electric_w: 12.5,
               current_a: 0.5,
               target: %{granularity: 1, micro: {24, 512, 80}, owner: {10, 0}, material: 41}
             } = cell_switch

      # g2 构件保留原结构并补齐非 nil 状态字段，不掺入 nil 键。
      assert [component] = data.components

      assert %{
               instance: [10, 0],
               material: 19,
               cells: [{1, 64, 10}],
               hp: 45.0,
               max_hp: 50.0,
               temperature_kelvin: 420.0,
               burning: true
             } = component

      refute Map.has_key?(component, :closed)

      # g3 附件补齐热电开关字段，保留 false 值。
      assert [attachment] = data.attachments

      assert %{
               attachment_id: 41,
               kind: "face",
               axis: "y",
               temperature_kelvin: 305.2,
               burning: false,
               closed: true,
               electric_w: 24.0,
               current_a: 1.0,
               stored_j: 5_000.0,
               source_emf_v: 24.0,
               source_current_a: 1.0
             } = attachment

      # 保护区与拟态按 id 确定序投影，液体按距离排序。
      assert [
               %{id: {5, 1}, holder: :reserved, min: {-10, -10}, max: {-1, -1}},
               %{id: {12, 1}, holder: {:character, 1001}, min: {0, 0}, max: {15, 15}}
             ] = data.protection

      assert [
               %{
                 id: {18, 2},
                 caster: 9201,
                 shape: 0,
                 radius_m: 0.3,
                 temperature_k: 800.0,
                 glow_w: 10.0,
                 lifetime_s: 30.0,
                 age_s: 2.5,
                 origin: {2.0, 65.0, 10.0},
                 rest: {4.0, 64.3, 10.0}
               }
             ] = data.semblances

      assert [
               %{cell: {3, 64, 10}, units: 2_097_152},
               %{cell: {20, 64, 10}, units: 524_288}
             ] = data.liquid_quantities

      # 经 Context.plain/1 必须可直接 Jason.encode!（无元组键崩溃）。
      encoded = data |> Context.plain() |> Jason.encode!()
      decoded = Jason.decode!(encoded)
      assert decoded["ambient_kelvin"] == 293.15
      assert hd(decoded["semblances"])["id"] == [18, 2]
      assert hd(decoded["protection"])["id"] == [5, 1]
      assert hd(decoded["liquid_quantities"])["cell"] == [3, 64, 10]
    end

    test "g0/g1 cells 与 liquid_quantities 截断到最近 24 条；thermal_enabled 为 false 时不暴露 0.0 ambient_kelvin" do
      cells =
        for i <- 1..30 do
          %{
            granularity: 0,
            micro: {i * 80, 512, 80},
            incarnation: i,
            owner: {0, 0},
            material: 19,
            temperature_kelvin: 500.0 + i
          }
        end

      liquids = Map.new(1..30, fn i -> {{i * 10, 64, 10}, 1000 + i} end)

      outcome = %{
        id: 2,
        verb: :inspect,
        status: :done,
        reason: nil,
        data: %{
          seq: 10,
          property_states: Enum.reverse(cells),
          property_context: %{thermal_enabled: false, ambient_kelvin: 0.0},
          liquid_quantities: liquids
        }
      }

      assert [%{data: data}] = Perception.project(outcome, [], {12.0, 64.9, 10.0})
      assert length(data.cells) == 24
      assert data.total.cells == 30
      assert hd(data.cells).micro == {80, 512, 80}
      assert length(data.liquid_quantities) == 24
      assert hd(data.liquid_quantities).cell == {10, 64, 10}
      refute Map.has_key?(data, :ambient_kelvin)
    end
  end

  describe "cast_spell semblance（解除 act.dispel 死锁）" do
    test "WorldRequest.build 支持非零 semblance 并与 0x82 线帧逐字段一致，缺省仍为 {0, 0}" do
      handle = %{
        granularity: 2,
        micro: {-17, 513, 83},
        incarnation: 12,
        owner: {12, 1},
        material: 11
      }

      # 手写 0x82 线帧，拟态 id = {42, 3}（0x2A, 0x03）。
      head = "0000000000000005" <> "00000005" <> "0000000000000001"

      body =
        String.duplicate("EE", 32) <>
          "3FE3333333333333" <>
          "0000000000000000" <>
          "BFE999999999999A" <>
          "FFFFFFFFFFFFFFEF" <>
          "0000000000000201" <>
          "0000000000000053" <>
          "000000000000000C" <>
          "000000000000000C" <>
          "00000001" <>
          "000B" <>
          "02" <>
          "000000000000002A" <> "00000003"

      raw =
        Base.decode16!("82" <> head <> "01" <> body) <>
          <<byte_size(@dispel)::16, @dispel::binary>>

      assert {:ok, {:voxel_spell_intent, decoded}} = Codec.decode(raw)

      command = %{
        verb: :cast_spell,
        program: @dispel,
        direction: {0.6, 0.0, -0.8},
        target: handle,
        semblance: {42, 3}
      }

      assert {:voxel_spell_intent, built} = WorldRequest.build(command, @context)
      assert %{built | catalog_digest: @digest} == decoded

      # 缺省仍为 {0, 0}。
      assert {:voxel_spell_intent, %{semblance: {0, 0}}} =
               WorldRequest.build(Map.delete(command, :semblance), @context)

      # 非法 semblance 全部拒收（返回 nil）。
      for bad <- [
            nil,
            [42, 3],
            "42:3",
            {42.0, 3},
            {42, 3.0},
            {-1, 0},
            {1, -1},
            {1, 0x1_0000_0000},
            {42}
          ] do
        assert WorldRequest.build(%{command | semblance: bad}, @context) == nil, inspect(bad)
      end
    end

    test "Abilities.command 对 cast_spell 支持可选 semblance 数组，缺省与 null 保持向后兼容" do
      profile = %{spells: %{"ignite" => @ignite, "dispel" => @dispel}}

      pillar = %{
        "granularity" => 0,
        "micro" => [128, 520, 80],
        "incarnation" => 3,
        "owner" => [0, 0],
        "material" => 11,
        "direction" => [1, 0, 0]
      }

      assert %{
               id: 1,
               verb: :cast_spell,
               program: @dispel,
               direction: {1.0, +0.0, +0.0},
               semblance: {42, 3}
             } =
               Abilities.command(
                 "cast_spell",
                 %{"spell" => "dispel", "target" => pillar, "semblance" => [42, 3]},
                 1,
                 profile
               )

      # null 与缺省都不附带 :semblance，保持与既有命令形状全等。
      for args <- [
            %{"spell" => "ignite", "target" => pillar},
            %{"spell" => "ignite", "target" => pillar, "semblance" => nil}
          ] do
        cmd = Abilities.command("cast_spell", args, 2, profile)
        assert cmd.verb == :cast_spell
        refute Map.has_key?(cmd, :semblance)
      end

      assert %{verb: :invalid_tool_arguments} =
               Abilities.command(
                 "cast_spell",
                 %{"spell" => "dispel", "target" => pillar, "semblance" => [42]},
                 3,
                 profile
               )
    end
  end

  describe "Perception.read/3 真实 World 场快照与目录能力标识" do
    test "read(:inspect) 带回 protection/property_context/liquid_quantities/semblances；read(:catalog) 带回材料能力标识与工具 target_mode" do
      fixtures = Path.expand("../../../voxel_region/test/fixtures/combustion", __DIR__)

      root =
        Path.join(System.tmp_dir!(), "npc_inspect_read_#{System.unique_integer([:positive])}")

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      catalog_path = Path.join(root, "catalog.json")

      catalog =
        Path.join(
          fixtures,
          "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
        )
        |> File.read!()
        |> Jason.decode!()
        |> Map.update!("materials", fn materials ->
          Enum.map(materials, fn
            %{"material_id" => 5} = sand -> Map.put(sand, "loose_threshold_units", 524_288)
            other -> other
          end)
        end)
        |> Map.update!("tools", fn tools ->
          tools ++
            [
              %{
                "tool_id" => 30,
                "id" => "tool.sword",
                "display_name" => "Sword",
                "action" => "damage.impact",
                "target_mode" => "object",
                "power" => 25.0,
                "range_macro" => 4.0,
                "interval_seconds" => 0.5,
                "area_radius_m" => 1.0,
                "area_offset_m" => 1.5,
                "aim_max_deg" => 60.0,
                "body_impact" => %{"depth" => 0.2, "protein_g" => 2.0, "heal_s" => 100.0}
              }
            ]
        end)

      File.write!(catalog_path, Jason.encode!(catalog))

      world =
        start_supervised!(
          {VoxelRegion.World,
           source: VoxelRegion.TestSupport.Source,
           root: root,
           observer: self(),
           name: nil,
           property_catalog_path: catalog_path,
           thermal_environment_path: Path.join(fixtures, "environment-radiation.json"),
           prefab_catalog_path: nil,
           production_materials: [11, 19, 21, 41],
           liquid_bounds: {{0, 0, 0}, {8, 8, 8}}}
        )

      {:ok, _} =
        VoxelRegion.World.author_regions(world, [
          %{holder: :reserved, min: {0, 0}, max: {7, 7}}
        ])

      assert {:ok, inspected} = Perception.read(world, 1001, {:inspect, {{0, 0, 0}, {1, 1, 1}}})
      assert Map.has_key?(inspected, :protection)
      assert map_size(inspected.protection) == 1
      assert %{thermal_enabled: true, ambient_kelvin: k} = inspected.property_context
      assert is_number(k) and k > 0
      assert Map.has_key?(inspected, :liquid_quantities)
      assert Map.has_key?(inspected, :semblances)

      assert {:ok, %{materials: materials}} =
               Perception.read(world, 1001, {:catalog, :materials, nil})

      by_id = Map.new(materials, &{&1.material, &1})
      assert by_id[21][:liquid] == true
      assert by_id[5][:loose] == true
      assert by_id[19][:flammable] == true
      assert by_id[41][:circuit_switch] == true
      refute Map.has_key?(by_id[11], :liquid)
      refute Map.has_key?(by_id[11], :flammable)

      assert {:ok, %{tools: tools}} = Perception.read(world, 1001, {:catalog, :tools, nil})
      tool_by_id = Map.new(tools, &{&1.tool_id, &1})
      assert tool_by_id[1][:target_mode] == "precise"
      assert tool_by_id[30][:target_mode] == "object"
    end
  end
end
