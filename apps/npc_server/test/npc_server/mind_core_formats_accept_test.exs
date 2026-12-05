defmodule NpcServer.MindCoreFormatsAcceptTest do
  @moduledoc """
  MindCore SSOT 格式派生（`Formats`）与原子接纳边界（`Accept`）纯算法测试（@moduletag :t0）。

  覆盖：
  1. DeepSeek `/beta` 严格模式零违例（基础/全量 profile 的 outer_tools 与 inner_tools）及 strict_problems 证伪；
  2. `profile.groups` 动态白名单派生（零代码改动解锁 `:liquid` / `:magic`）；
  3. 解放旧 `DISALLOWED_IN_WAYS`（`place`/`scoop`/`attach`/`prefab`）与规则派生 U-13（`$param`/`$result` 放行、字面量拒 `:literal_in_way`）；
  4. `BINDING_VALUE`（1D `POINT` / `null` / 标量 / 2×3 盒）、`way_slots` 分组与合成前置区域槽、动态句柄黑名单拒绝；
  5. `add_plan_item`（时段互斥、过窗、父有方式、前驱终态与间接环、多角色不完整、冗余区域+料源、TREE+NOT_BEFORE 原子提交）；
  6. `fill_slot`（`pick` 含 `:site`/`:target_handle`、`values` 含 `:open` 与 B-7 `:source` 直填、模式冲突/错槽/无挂起帧）；
  7. `add_command` 经 `Abilities.command/4` 形状译码校验，及日记/认识/评价/退役/记区域/记料源/说话工具。
  """
  use ExUnit.Case, async: true

  @moduletag :t0

  alias NpcServer.Abilities
  alias NpcServer.MindCore.{Accept, Formats, G0, Store}

  @day1_0800 %{day: 1, minute: 8 * 60}
  @day1_1000 %{day: 1, minute: 10 * 60}
  @hex64 String.duplicate("ab", 32)

  @basic_profile %{
    groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
    tools: %{1 => "镐", 2 => "火把"},
    skills: %{build: %{}, dig_cell: %{}, gather: %{}, travel: %{}}
  }

  @full_profile %{
    groups: [
      :move,
      :sense,
      :attend,
      :act,
      :build,
      :liquid,
      :inventory,
      :magic,
      :genesis,
      :dialogue,
      :skill
    ],
    tools: %{1 => "镐", 2 => "火把", 3 => "水桶"},
    skills: %{
      build: %{},
      design_house: %{},
      dig_cell: %{},
      expand: %{},
      gather: %{},
      travel: %{},
      wilderness: %{}
    },
    spells: %{"ignite" => ~s({"v":1}), "dispel" => ~s({"v":1})},
    genesis: true
  }

  defp base_store do
    Store.new(experiences: G0.experiences())
    |> Store.commit!(:boot, :set_boot, %{
      known: "Village square is at origin.",
      designs: [],
      needs: %{},
      scene_id: "scene_main",
      regions: [
        %{name: "my plot", min: [0, 0], max: [16, 16], note: "home", at: @day1_0800}
      ]
    })
  end

  defp tool_names(tools), do: Enum.map(tools, & &1["function"]["name"])

  defp write_experience_step_atoms(tools) do
    tool = Enum.find(tools, &(&1["function"]["name"] == "write_experience"))
    branches = tool["function"]["parameters"]["$def"]["node"]["anyOf"]

    branches
    |> Enum.flat_map(fn
      %{"properties" => %{"atom" => %{"enum" => [name]}}} -> [name]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp has_code?(errors, code) do
    Enum.any?(errors, fn
      ^code -> true
      {^code, _} -> true
      _ -> false
    end)
  end

  describe "1. DeepSeek /beta 严格模式自检与工具表派生" do
    test "基础与全量 profile 的 outer_tools 与 inner_tools 均满足 strict_problems == []" do
      for profile <- [@basic_profile, @full_profile] do
        outer = profile |> Formats.outer_tools() |> Formats.for_api()
        assert Formats.strict_problems(outer) == []

        names = tool_names(outer)

        for required_op <- [
              "write_journal",
              "add_plan_item",
              "close_plan_item",
              "write_experience",
              "retire_experience",
              "say",
              "note_region",
              "note_source",
              "add_command",
              "fill_slot",
              "look",
              "survey",
              "inspect",
              "read_catalog",
              "query_balances",
              "find_route",
              "find_places",
              "recall_memory"
            ] do
          assert required_op in names
        end
      end

      inner = Formats.inner_tools() |> Formats.for_api()
      assert Formats.strict_problems(inner) == []

      assert tool_names(inner) == [
               "evaluate_experience",
               "retire_experience",
               "write_understanding",
               "recall_memory"
             ]
    end

    test "strict_problems 能捕获全部 4 类 DeepSeek /beta 严格模式违例" do
      bad_non_scalar_array = %{
        "type" => ["object", "null"],
        "properties" => %{"a" => %{"type" => "string"}},
        "required" => ["a"],
        "additionalProperties" => false
      }

      assert Formats.strict_problems(bad_non_scalar_array) != []
      assert Formats.strict_problems(Formats.for_api(bad_non_scalar_array)) == []

      bad_anyof_ref = %{"anyOf" => [%{"$ref" => "#/$def/node"}]}
      assert Formats.strict_problems(bad_anyof_ref) != []

      bad_anyof_array_type = %{
        "anyOf" => [%{"type" => ["string", "null"]}, %{"type" => "integer"}]
      }

      assert Formats.strict_problems(bad_anyof_array_type) != []
      assert Formats.strict_problems(Formats.for_api(bad_anyof_array_type)) == []

      bad_empty_obj = %{
        "type" => "object",
        "properties" => %{},
        "required" => [],
        "additionalProperties" => false
      }

      assert Formats.strict_problems(bad_empty_obj) != []

      bad_missing_req = %{
        "type" => "object",
        "properties" => %{"a" => %{"type" => "string"}},
        "required" => [],
        "additionalProperties" => true
      }

      assert length(Formats.strict_problems(bad_missing_req)) >= 2
    end
  end

  describe "2. 动态白名单 SSOT（零静态表、改 profile.groups 即刻生效）" do
    test "向 profile.groups 增加 :liquid 或 :magic 自动暴露对应原子且始终排除元/列举条目" do
      basic_atoms = Formats.profile_atoms(@basic_profile) |> Enum.map(& &1.name)
      basic_we_atoms = @basic_profile |> Formats.outer_tools() |> write_experience_step_atoms()

      refute "scoop" in basic_atoms
      refute "pour" in basic_atoms
      refute "cast_spell" in basic_atoms
      refute "cancel_cast" in basic_atoms
      refute "scoop" in basic_we_atoms
      refute "cast_spell" in basic_we_atoms
      refute "find_route" in basic_atoms
      refute "speak" in basic_atoms

      liquid_profile = %{@basic_profile | groups: @basic_profile.groups ++ [:liquid]}
      liquid_we_atoms = liquid_profile |> Formats.outer_tools() |> write_experience_step_atoms()
      assert "scoop" in liquid_we_atoms
      assert "pour" in liquid_we_atoms

      magic_profile =
        @basic_profile
        |> Map.put(:groups, @basic_profile.groups ++ [:magic])
        |> Map.put(:spells, %{"ignite" => ~s({"v":1})})

      magic_we_atoms = magic_profile |> Formats.outer_tools() |> write_experience_step_atoms()
      assert "cast_spell" in magic_we_atoms
      assert "cancel_cast" in magic_we_atoms

      # 即使传入 :memory / :select / :speak，profile_atoms 也必须排除非心智与列举器条目
      meta_profile =
        @full_profile
        |> Map.put(:groups, nil)
        |> Map.put(:skills, Map.put(@full_profile.skills, :speak, %{}))
        |> Map.put(:activities, [%{id: "a1", label: "x"}])

      meta_atoms = Formats.profile_atoms(meta_profile)
      refute Enum.any?(meta_atoms, &(&1.group in [:memory, :select]))
      refute Enum.any?(meta_atoms, &(&1.name in ["speak", "find_route"]))
    end
  end

  describe "3. 解放旧 DISALLOWED_IN_WAYS 与规则派生 U-13" do
    test "用 $param 与 $result（probe_toward / inspect）编写含 place/scoop/attach/prefab 的经验被接纳并可持久化往返" do
      store = base_store()

      # 1) place（全 $param）
      place_args = %{
        "name" => "place_block",
        "intent" => "Place one solid cell from balances.",
        "params" => [
          %{"name" => "x", "type" => "integer", "sem" => "cell", "description" => "cell x"},
          %{"name" => "y", "type" => "integer", "sem" => "cell", "description" => "cell y"},
          %{"name" => "z", "type" => "integer", "sem" => "cell", "description" => "cell z"},
          %{
            "name" => "material",
            "type" => "integer",
            "sem" => "held_material",
            "description" => "material id"
          },
          %{"name" => "tool_id", "type" => "integer", "sem" => "tool", "description" => "tool id"}
        ],
        "steps" => %{
          "atom" => "place",
          "args" => %{
            "x" => %{"$param" => "x"},
            "y" => %{"$param" => "y"},
            "z" => %{"$param" => "z"},
            "material" => %{"$param" => "material"},
            "tool_id" => %{"$param" => "tool_id"}
          }
        },
        "based_on" => nil,
        "note" => "liberated place"
      }

      assert {:ok, store, %{version: 1}} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 place_args,
                 @day1_1000,
                 @full_profile
               )

      # 2) scoop（probe_toward as hit -> scoop.target 取 $result）
      scoop_args = %{
        "name" => "probe_and_scoop",
        "intent" => "Probe liquid and scoop it up.",
        "params" => [
          %{
            "name" => "dir",
            "type" => "point",
            "sem" => "direction",
            "description" => "aim direction"
          },
          %{
            "name" => "tool_id",
            "type" => "integer",
            "sem" => "tool",
            "description" => "bucket tool"
          }
        ],
        "steps" => %{
          "do_in_order" => [
            %{
              "atom" => "probe_toward",
              "args" => %{
                "direction" => %{"$param" => "dir"},
                "tool_id" => %{"$param" => "tool_id"}
              },
              "as" => "hit"
            },
            %{
              "atom" => "scoop",
              "args" => %{
                "tool_id" => %{"$param" => "tool_id"},
                "target" => %{"$result" => "hit", "path" => ["target"]}
              }
            }
          ]
        },
        "based_on" => nil,
        "note" => "liberated scoop"
      }

      assert {:ok, store, %{version: 1}} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 scoop_args,
                 @day1_1000,
                 @full_profile
               )

      # 3) attach（全 $param）
      attach_args = %{
        "name" => "mount_panel",
        "intent" => "Attach a surface panel.",
        "params" => [
          %{
            "name" => "kind",
            "type" => "string",
            "sem" => "attachment_slot",
            "description" => "kind"
          },
          %{
            "name" => "axis",
            "type" => "string",
            "sem" => "attachment_slot",
            "description" => "axis"
          },
          %{
            "name" => "size",
            "type" => "integer",
            "sem" => "attachment_slot",
            "description" => "size"
          },
          %{
            "name" => "x",
            "type" => "integer",
            "sem" => "attachment_slot",
            "description" => "mx"
          },
          %{
            "name" => "y",
            "type" => "integer",
            "sem" => "attachment_slot",
            "description" => "my"
          },
          %{
            "name" => "z",
            "type" => "integer",
            "sem" => "attachment_slot",
            "description" => "mz"
          },
          %{
            "name" => "material",
            "type" => "integer",
            "sem" => "held_material",
            "description" => "mat"
          },
          %{"name" => "tool_id", "type" => "integer", "sem" => "tool", "description" => "tool"}
        ],
        "steps" => %{
          "atom" => "attach",
          "args" => %{
            "kind" => %{"$param" => "kind"},
            "axis" => %{"$param" => "axis"},
            "size" => %{"$param" => "size"},
            "x" => %{"$param" => "x"},
            "y" => %{"$param" => "y"},
            "z" => %{"$param" => "z"},
            "material" => %{"$param" => "material"},
            "tool_id" => %{"$param" => "tool_id"}
          }
        },
        "based_on" => nil,
        "note" => "liberated attach"
      }

      assert {:ok, store, %{version: 1}} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 attach_args,
                 @day1_1000,
                 @full_profile
               )

      # 4) prefab（inspect as seen -> prefab remove 取 $result）
      prefab_args = %{
        "name" => "remove_first_component",
        "intent" => "Inspect nearby components and remove the first one.",
        "params" => [],
        "steps" => %{
          "do_in_order" => [
            %{"atom" => "inspect", "as" => "seen"},
            %{
              "atom" => "prefab",
              "args" => %{
                "op" => "remove",
                "definition" => nil,
                "x" => nil,
                "y" => nil,
                "z" => nil,
                "orientation" => nil,
                "instance" => %{"$result" => "seen", "path" => ["components", "0", "instance"]}
              }
            }
          ]
        },
        "based_on" => nil,
        "note" => "liberated prefab with inspect result"
      }

      assert {:ok, store, %{version: 1}} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 prefab_args,
                 @day1_1000,
                 @full_profile
               )

      # 写进 Store 的经验必须能无损 JSON 持久化往返
      assert {:ok, restored} =
               store |> Store.to_map() |> Jason.encode!() |> Jason.decode!() |> Store.from_map()

      assert restored == store
    end

    test "经验模板硬编码空间坐标、材料或工具字面量被拒绝 (:literal_in_way)" do
      store = base_store()

      hardcoded_place = %{
        "name" => "bad_hardcoded_place",
        "intent" => "Hardcoded coordinates and material.",
        "params" => [],
        "steps" => %{
          "atom" => "place",
          "args" => %{"x" => 10, "y" => 512, "z" => 20, "material" => 11, "tool_id" => 1}
        },
        "based_on" => nil,
        "note" => ""
      }

      assert {:error, errs} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 hardcoded_place,
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs, :literal_in_way)
    end

    test "引用未定义/仅部分分支定义的 $result 或不存在的 result_schema 路径均被拒绝" do
      store = base_store()

      # try_in_order 只有第一支定义 hit，之后使用 hit 必须拒绝
      partial_def = %{
        "name" => "bad_partial_result",
        "intent" => "Uses result defined only in one branch.",
        "params" => [
          %{"name" => "dir", "type" => "point", "sem" => "direction", "description" => "dir"},
          %{"name" => "tool_id", "type" => "integer", "sem" => "tool", "description" => "tool"}
        ],
        "steps" => %{
          "do_in_order" => [
            %{
              "try_in_order" => [
                %{
                  "atom" => "probe_toward",
                  "args" => %{
                    "direction" => %{"$param" => "dir"},
                    "tool_id" => %{"$param" => "tool_id"}
                  },
                  "as" => "hit"
                },
                %{"wait_seconds" => 5}
              ]
            },
            %{
              "atom" => "use_tool",
              "args" => %{
                "tool_id" => %{"$param" => "tool_id"},
                "target" => %{"$result" => "hit", "path" => ["target"]}
              }
            }
          ]
        },
        "based_on" => nil,
        "note" => ""
      }

      assert {:error, errs} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 partial_def,
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs, :result_not_defined)

      # probe_toward 不存在 ["bogus_field"] 路径
      bad_path = %{
        "name" => "bad_result_path",
        "intent" => "Unknown result path.",
        "params" => [
          %{"name" => "dir", "type" => "point", "sem" => "direction", "description" => "dir"},
          %{"name" => "tool_id", "type" => "integer", "sem" => "tool", "description" => "tool"}
        ],
        "steps" => %{
          "do_in_order" => [
            %{
              "atom" => "probe_toward",
              "args" => %{
                "direction" => %{"$param" => "dir"},
                "tool_id" => %{"$param" => "tool_id"}
              },
              "as" => "hit"
            },
            %{
              "atom" => "use_tool",
              "args" => %{
                "tool_id" => %{"$param" => "tool_id"},
                "target" => %{"$result" => "hit", "path" => ["bogus_field"]}
              }
            }
          ]
        },
        "based_on" => nil,
        "note" => ""
      }

      assert {:error, errs2} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 bad_path,
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs2, :result_path_unknown)

      # 经验名与原子名冲突被拒
      collide = %{
        "name" => "place",
        "intent" => "Collides with atom.",
        "params" => [],
        "steps" => %{"wait_seconds" => 10},
        "based_on" => nil,
        "note" => ""
      }

      assert {:error, errs3} =
               Accept.accept(
                 store,
                 :outer,
                 "write_experience",
                 collide,
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs3, :name_collides_with_atom)
    end
  end

  describe "4. BINDING_VALUE、way_slots 分组与动态句柄黑名单" do
    test "BINDING_VALUE schema 合法接纳 1D POINT、null、标量与 2×3 BOX" do
      bv = Formats.binding_value_schema()
      assert Formats.strict_problems(Formats.for_api(bv)) == []

      for sample <- [
            "my plot",
            42,
            3.14,
            true,
            nil,
            [200, 4088, 288],
            [[1, 512, 2], [4, 514, 5]]
          ] do
        assert Formats.validate_value(bv, sample) == [],
               "expected BINDING_VALUE to accept #{inspect(sample)}"
      end
    end

    test "way_slots 正确分组多角色参数并自动在 :source/:site/:route 前插入合成区域槽" do
      store = base_store()

      # restock_two_and_build：含 site + 两组 source_a / source_b
      slots = Formats.way_slots(store, "restock_two_and_build", @basic_profile)
      slot_names = Enum.map(slots, & &1.slot)

      assert "region for site" in slot_names
      assert "site" in slot_names
      assert "region for source_a" in slot_names
      assert "source_a" in slot_names
      assert "region for source_b" in slot_names
      assert "source_b" in slot_names

      assert Enum.find_index(slot_names, &(&1 == "region for site")) <
               Enum.find_index(slot_names, &(&1 == "site"))

      assert Enum.find_index(slot_names, &(&1 == "region for source_a")) <
               Enum.find_index(slot_names, &(&1 == "source_a"))

      site_slot = Enum.find(slots, &(&1.slot == "site"))
      assert site_slot.sem == :site

      assert MapSet.new(site_slot.params) ==
               MapSet.new(["anchor_micro", "orientation", "stand_x", "stand_z"])

      # make_my_way：自动插入 region for route
      route_slots = Formats.way_slots(store, "make_my_way", @basic_profile)
      assert Enum.map(route_slots, & &1.slot) == ["region for route", "route"]
      assert hd(route_slots).sem == :region
      assert hd(route_slots).narrows == "route"

      # 直接原子 place（cell x+y+z）与 go_and_say（person entity_id+entity_epoch）
      place_slots = Formats.way_slots(store, "place", @basic_profile)
      cell_slot = Enum.find(place_slots, &(&1.sem == :cell))
      assert MapSet.new(cell_slot.params) == MapSet.new(["x", "y", "z"])

      say_slots = Formats.way_slots(store, "go_and_say", @basic_profile)
      person_slot = Enum.find(say_slots, &(&1.sem == :person))
      assert MapSet.new(person_slot.params) == MapSet.new(["entity_id", "entity_epoch"])
    end

    test "Accept 拒绝全部 5 类 forbidden_binding_sems 并允许 move_to 绑 null（P1-1 修复）" do
      base = base_store()

      store = %{
        base
        | experiences:
            Map.put(base.experiences, "remove_prefab_instance", %{
              name: "remove_prefab_instance",
              version: 1,
              retired: false,
              source: :outer,
              intent: "Remove a placed prefab instance.",
              params: %{
                "instance" => %{
                  sem: :instance,
                  type: "array",
                  items: %{type: "integer"},
                  minItems: 2,
                  maxItems: 2
                }
              },
              steps: %{
                "atom" => "prefab",
                "args" => %{
                  "op" => "remove",
                  "definition" => nil,
                  "x" => nil,
                  "y" => nil,
                  "z" => nil,
                  "orientation" => nil,
                  "instance" => %{"$param" => "instance"}
                }
              }
            })
      }

      forbidden_cases = [
        {"restock_and_build", [%{"param" => "anchor_micro", "value" => [200, 4088, 288]}]},
        {"make_my_way", [%{"param" => "route", "value" => "walk"}]},
        {"go_and_say", [%{"param" => "entity_id", "value" => 42}]},
        {"use_tool", [%{"param" => "target", "value" => "anything"}]},
        {"remove_prefab_instance", [%{"param" => "instance", "value" => [1, 2]}]}
      ]

      for {way, bindings} <- forbidden_cases do
        args = %{
          "what" => "try forbidden #{way}",
          "why" => "test",
          "how" => %{"way" => way},
          "bindings" => bindings,
          "window" => nil,
          "not_before" => nil,
          "parent" => nil,
          "after" => []
        }

        assert {:error, errs} =
                 Accept.accept(store, :outer, "add_plan_item", args, @day1_1000, @full_profile),
               "expected forbidden sem rejection for #{way}"

        assert has_code?(errs, :binding_forbidden_sem),
               "expected :binding_forbidden_sem for #{way}, got #{inspect(errs)}"
      end

      # 确认覆覆盖了 Abilities.forbidden_binding_sems/0 全部 5 项
      assert MapSet.new(Abilities.forbidden_binding_sems()) ==
               MapSet.new([:site, :route, :person, :target_handle, :instance])

      # 直接原子 move_to 绑定 y: nil 合法通过（修复 P1-1 可空绑定死锁）
      move_args = %{
        "what" => "walk to square",
        "why" => "check",
        "how" => %{"way" => "move_to"},
        "bindings" => [
          %{"param" => "x", "value" => 10},
          %{"param" => "z", "value" => 12},
          %{"param" => "y", "value" => nil}
        ],
        "window" => nil,
        "not_before" => nil,
        "parent" => nil,
        "after" => []
      }

      assert {:ok, store2, %{id: id}} =
               Accept.accept(store, :outer, "add_plan_item", move_args, @day1_1000, @full_profile)

      assert store2.tree[id].bindings == %{
               "place" => %{"x" => 10, "z" => 12},
               "y" => %{"y" => nil}
             }

      # 不可绑也不可列举的直接原子（prefab / set_cells）被拒绝
      for unbindable <- ["prefab", "set_cells"] do
        bad = %{
          "what" => "direct #{unbindable}",
          "why" => "test",
          "how" => %{"way" => unbindable},
          "bindings" => [],
          "window" => nil,
          "not_before" => nil,
          "parent" => nil,
          "after" => []
        }

        assert {:error, errs} =
                 Accept.accept(store, :outer, "add_plan_item", bad, @day1_1000, @full_profile)

        assert has_code?(errs, :atom_not_bindable)
      end
    end
  end

  describe "5. add_plan_item 与 close_plan_item 语义校验及原子提交" do
    test "window/not_before 互斥、过窗、parent 有方式、前驱终态与间接环、不完整组与冗余区域均被拒" do
      store =
        base_store()
        |> Store.commit!(:accept, :note_source, %{
          name: "stone_pile",
          box: [[2, 512, 2], [4, 512, 4]],
          material: 11,
          note: "",
          at: @day1_0800
        })

      base = %{
        "what" => "task",
        "why" => "reason",
        "how" => %{"way" => "stay_a_while"},
        "bindings" => [],
        "window" => nil,
        "not_before" => nil,
        "parent" => nil,
        "after" => []
      }

      # window 与 not_before 同时非空
      assert {:error, e1} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   base
                   | "window" => %{"day" => "today", "from" => "11:00", "to" => "12:00"},
                     "not_before" => %{"day" => "today", "time" => "11:00"}
                 },
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e1, :window_and_not_before)

      # 已结束时段（now 10:00, window 08:00-09:00）
      assert {:error, e2} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{base | "window" => %{"day" => "today", "from" => "08:00", "to" => "09:00"}},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e2, :window_ended)

      # 非 way 节点带 bindings
      assert {:error, e3} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   base
                   | "how" => nil,
                     "bindings" => [%{"param" => "seconds", "value" => 60}]
                 },
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e3, :binding_on_non_way)

      # 多角色不完整组（只给 x 不给 z）
      assert {:error, e4} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{base | "bindings" => [%{"param" => "x", "value" => 5}]},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e4, :binding_incomplete_group)

      # 冗余 region + source
      assert {:error, e5} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   base
                   | "how" => %{"way" => "gather_and_return"},
                     "bindings" => [
                       %{"param" => "region for source", "value" => "my plot"},
                       %{"param" => "source", "value" => "stone_pile"}
                     ]
                 },
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e5, :binding_redundant_region)

      # parent 已有 how -> :parent_has_way
      {:ok, store, %{id: t_with_way}} =
        Accept.accept(store, :outer, "add_plan_item", base, @day1_1000, @basic_profile)

      assert {:error, e6} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{base | "parent" => t_with_way},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e6, :parent_has_way)

      # after 指向非 done 终态（given_up）-> :after_terminal
      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "close_plan_item",
          %{"item" => t_with_way, "outcome" => "given_up", "note" => "skip"},
          @day1_1000,
          @basic_profile
        )

      assert {:error, e7} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{base | "after" => [t_with_way]},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e7, :after_terminal)

      # 间接环：X.g1 after Q 后再加 Q.g2 after X -> :after_ancestor
      {:ok, store, %{id: x_id}} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{base | "how" => nil},
          @day1_1000,
          @basic_profile
        )

      {:ok, store, %{id: q_id}} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{base | "how" => nil},
          @day1_1000,
          @basic_profile
        )

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{base | "parent" => x_id, "after" => [q_id]},
          @day1_1000,
          @basic_profile
        )

      assert {:error, e8} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{base | "parent" => q_id, "after" => [x_id]},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e8, :after_ancestor)

      # 自然终态父节点（全部子目标已 completed，虽未调用 close_plan_item）不得再挂子目标（守 F-2 #3）
      {:ok, store, %{id: proj_id}} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{base | "what" => "phase1 project", "how" => nil},
          @day1_1000,
          @basic_profile
        )

      {:ok, store, %{id: step1_id}} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{base | "what" => "step 1", "parent" => proj_id},
          @day1_1000,
          @basic_profile
        )

      store =
        Store.commit!(store, :slot, :set_last_run, %{
          node_id: step1_id,
          frame_id: "f_step1",
          status: :completed,
          reason: nil,
          at: @day1_1000
        })

      assert {:error, e9} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{base | "what" => "step 2 after done", "parent" => proj_id},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e9, :parent_terminal)
    end

    test "带 not_before 的 add_plan_item 原子写入 TREE 与 NOT_BEFORE_PLANNED" do
      store = base_store()

      args = %{
        "what" => "rest later",
        "why" => "afternoon break",
        "how" => %{"way" => "stay_a_while"},
        "bindings" => [%{"param" => "seconds", "value" => 600}],
        "window" => nil,
        "not_before" => %{"day" => "today", "time" => "14:30"},
        "parent" => nil,
        "after" => []
      }

      assert {:ok, store2, %{id: id}} =
               Accept.accept(store, :outer, "add_plan_item", args, @day1_1000, @basic_profile)

      assert store2.tree[id].kind == :todo
      assert store2.tree[id].bindings == %{"seconds" => %{"seconds" => 600}}
      assert store2.not_before_planned[id] == %{day: 1, minute: 14 * 60 + 30}
    end
  end

  describe "6. fill_slot（pick 全类型、values 与 B-7 直填、错误守卫）" do
    defp open_pending_frame(store, way, params, pending_slot) do
      {:ok, store, %{id: node_id}} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{
            "what" => "run #{way}",
            "why" => "test",
            "how" => %{"way" => way},
            "bindings" => [],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          @day1_1000,
          @full_profile
        )

      way_ver =
        if Map.has_key?(store.experiences, way), do: store.experiences[way].version, else: 0

      store =
        store
        |> Store.commit!(:importance, :set_tier, %{node_id: node_id, tier: 2})
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_#{node_id}",
          node: node_id,
          way: way,
          way_version: way_ver,
          params: params,
          started_at: @day1_1000
        })
        |> Store.commit!(:decide, :await_thought_on_frame, %{
          frame_id: "f_#{node_id}",
          slot: pending_slot["slot"],
          pending_slot: pending_slot
        })

      {store, node_id, "f_#{node_id}"}
    end

    test "pick 在 :site 与 :target_handle 上合法通过，values 在 :site 上被拒" do
      site_val = %{
        "anchor_micro" => [200, 4088, 288],
        "orientation" => 0,
        "stand_x" => 24.5,
        "stand_z" => 35.5
      }

      {store, node_id, fid} =
        open_pending_frame(
          base_store(),
          "restock_and_build",
          ["definition", "region for site", "site"],
          %{"slot" => "site", "listed" => %{"v1" => site_val}}
        )

      # values 试图直填 :site 被拒
      assert {:error, errs_val} =
               Accept.accept(
                 store,
                 :outer,
                 "fill_slot",
                 %{
                   "item" => node_id,
                   "slot" => "site",
                   "pick" => nil,
                   "values" => [
                     %{"param" => "anchor_micro", "value" => [200, 4088, 288]},
                     %{"param" => "orientation", "value" => 0},
                     %{"param" => "stand_x", "value" => 24.5},
                     %{"param" => "stand_z", "value" => 35.5}
                   ]
                 },
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs_val, :binding_forbidden_sem)

      # pick 选中系统候选 v1 合法通过
      assert {:ok, store2, %{mode: :pick, frame: ^fid, slot: "site"}} =
               Accept.accept(
                 store,
                 :outer,
                 "fill_slot",
                 %{"item" => node_id, "slot" => "site", "pick" => "v1", "values" => nil},
                 @day1_1000,
                 @full_profile
               )

      assert store2.slot_answers[{fid, "site"}].value == site_val

      # target_handle 上 pick 同样合法通过
      handle_val = %{
        "target" => %{
          "granularity" => 0,
          "micro" => [80, 4096, 80],
          "incarnation" => 1,
          "owner" => [0, 0],
          "material" => 11,
          "direction" => nil
        }
      }

      {store_th, nid_th, fid_th} =
        open_pending_frame(
          base_store(),
          "use_tool",
          ["tool_id", "target"],
          %{"slot" => "target", "listed" => %{"v1" => handle_val}}
        )

      assert {:ok, store_th2, %{mode: :pick}} =
               Accept.accept(
                 store_th,
                 :outer,
                 "fill_slot",
                 %{"item" => nid_th, "slot" => "target", "pick" => "v1", "values" => nil},
                 @day1_1000,
                 @full_profile
               )

      assert store_th2.slot_answers[{fid_th, "target"}].value == handle_val
    end

    test "values 在 :open 槽与 B-7 :source 直填上成功，模式冲突/错槽/坏 pick/无挂起帧均被拒" do
      # 1) open 槽直填
      {store_open, nid_open, fid_open} =
        open_pending_frame(
          base_store(),
          "go_and_say",
          ["person", "text"],
          %{"slot" => "text", "listed" => %{}}
        )

      assert {:ok, store_open2, %{mode: :values}} =
               Accept.accept(
                 store_open,
                 :outer,
                 "fill_slot",
                 %{
                   "item" => nid_open,
                   "slot" => "text",
                   "pick" => nil,
                   "values" => [%{"param" => "text", "value" => "Good morning, Mira!"}]
                 },
                 @day1_1000,
                 @full_profile
               )

      assert store_open2.slot_answers[{fid_open, "text"}].value == %{
               "text" => "Good morning, Mira!"
             }

      # 2) B-7 区域收窄：挂起在 "region for source" 时允许直接填 narrowed_slot "source"
      store_src =
        base_store()
        |> Store.commit!(:accept, :note_source, %{
          name: "limestone_pile",
          box: [[21, 512, 32], [23, 512, 34]],
          material: 10,
          note: "",
          at: @day1_0800
        })

      {store_b7, nid_b7, fid_b7} =
        open_pending_frame(
          store_src,
          "gather_and_return",
          ["region for source", "source", "units", "tool_id", "place_back"],
          %{
            "slot" => "region for source",
            "narrowed_slot" => "source",
            "listed" => %{"v1" => %{"region" => %{"name" => "my plot"}}}
          }
        )

      assert {:ok, store_b7_2, %{mode: :values, slot: "source"}} =
               Accept.accept(
                 store_b7,
                 :outer,
                 "fill_slot",
                 %{
                   "item" => nid_b7,
                   "slot" => "source",
                   "pick" => nil,
                   "values" => [%{"param" => "source", "value" => "limestone_pile"}]
                 },
                 @day1_1000,
                 @full_profile
               )

      assert store_b7_2.slot_answers[{fid_b7, "source"}].value == %{
               "box" => [[21, 512, 32], [23, 512, 34]],
               "material" => 10
             }

      # 3) 模式冲突（全空与全非空）
      for {p, v} <- [
            {nil, nil},
            {"v1", [%{"param" => "source", "value" => "limestone_pile"}]},
            {nil, []}
          ] do
        assert {:error, errs} =
                 Accept.accept(
                   store_b7,
                   :outer,
                   "fill_slot",
                   %{"item" => nid_b7, "slot" => "region for source", "pick" => p, "values" => v},
                   @day1_1000,
                   @full_profile
                 )

        assert has_code?(errs, :fill_slot_mode_conflict)
      end

      # 4) 错槽、坏 pick、无挂起帧
      assert {:error, errs_slot} =
               Accept.accept(
                 store_b7,
                 :outer,
                 "fill_slot",
                 %{
                   "item" => nid_b7,
                   "slot" => "units",
                   "pick" => nil,
                   "values" => [%{"param" => "units", "value" => 10}]
                 },
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs_slot, :fill_slot_wrong_slot)

      assert {:error, errs_pick} =
               Accept.accept(
                 store_b7,
                 :outer,
                 "fill_slot",
                 %{
                   "item" => nid_b7,
                   "slot" => "region for source",
                   "pick" => "v99",
                   "values" => nil
                 },
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs_pick, :fill_slot_bad_pick)

      assert {:error, errs_none} =
               Accept.accept(
                 base_store(),
                 :outer,
                 "fill_slot",
                 %{
                   "item" => "t999",
                   "slot" => "text",
                   "pick" => nil,
                   "values" => [%{"param" => "text", "value" => "hi"}]
                 },
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs_none, :fill_slot_no_pending)
    end
  end

  describe "7. add_command 与其余 outer / inner 工具" do
    test "add_command 经 Abilities.command/4 校验原子参数，拒绝非法参数并提交合法指令" do
      store = base_store()

      good_cmd = %{
        "what" => "walk and place",
        "why" => "quick patch",
        "calls" => [
          %{"atom" => "move_to", "args" => %{"x" => 10.5, "z" => 12.5, "y" => nil}},
          %{
            "atom" => "place",
            "args" => %{"x" => 11, "y" => 512, "z" => 12, "material" => 11, "tool_id" => 1}
          }
        ],
        "after" => []
      }

      assert {:ok, store2, %{id: cid}} =
               Accept.accept(store, :outer, "add_command", good_cmd, @day1_1000, @basic_profile)

      assert store2.tree[cid].kind == :command
      assert length(store2.tree[cid].calls) == 2

      # 非法参数（x 应为数值却给了字符串）-> 被 Abilities.command/4 拒
      bad_cmd = %{
        "what" => "bad move",
        "why" => "test",
        "calls" => [%{"atom" => "move_to", "args" => %{"x" => "oops", "z" => 12, "y" => nil}}],
        "after" => []
      }

      assert {:error, errs} =
               Accept.accept(store, :outer, "add_command", bad_cmd, @day1_1000, @basic_profile)

      assert has_code?(errs, :command_decode)

      # 空 calls 被拒
      assert {:error, errs_empty} =
               Accept.accept(
                 store,
                 :outer,
                 "add_command",
                 %{good_cmd | "calls" => []},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(errs_empty, :command_calls)
    end

    test "say / write_journal / note_region / note_source / write_understanding / evaluate_experience / retire_experience" do
      store = base_store()

      # say：返回 {:say_action, ...} 且写入 judged: true 的 :said 事实
      assert {:ok, store,
              %{action: {:say_action, %{text: "Hello!", target_id: 7, conversation_id: nil}}}} =
               Accept.accept(
                 store,
                 :outer,
                 "say",
                 %{"text" => "Hello!", "target_id" => 7, "conversation_id" => nil},
                 @day1_1000,
                 @basic_profile
               )

      said = Enum.find(store.facts, &(&1.kind == :said))
      assert said.text == "Hello!"
      assert said.judged == true

      # write_journal
      assert {:ok, store, _} =
               Accept.accept(
                 store,
                 :outer,
                 "write_journal",
                 %{"about" => "Mira", "text" => "She brought limestone."},
                 @day1_1000,
                 @basic_profile
               )

      assert length(store.diary) == 1

      # note_region（重名与倒序均拒）
      assert {:error, e_dup_r} =
               Accept.accept(
                 store,
                 :outer,
                 "note_region",
                 %{"name" => "my plot", "x0" => 0, "z0" => 0, "x1" => 5, "z1" => 5},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e_dup_r, :region_name_taken)

      assert {:ok, store, _} =
               Accept.accept(
                 store,
                 :outer,
                 "note_region",
                 %{"name" => "riverbank", "x0" => 20, "z0" => 10, "x1" => 30, "z1" => 20},
                 @day1_1000,
                 @basic_profile
               )

      assert store.regions_noted["riverbank"].min == [20, 10]

      # note_source（合法 + 倒置盒拒绝）
      assert {:ok, store, _} =
               Accept.accept(
                 store,
                 :outer,
                 "note_source",
                 %{
                   "name" => "quarry_east",
                   "box" => [[20, 510, 10], [24, 512, 14]],
                   "material" => 11
                 },
                 @day1_1000,
                 @basic_profile
               )

      assert {:error, _} =
               Accept.accept(
                 store,
                 :outer,
                 "note_source",
                 %{
                   "name" => "bad_box",
                   "box" => [[25, 510, 10], [20, 512, 14]],
                   "material" => 11
                 },
                 @day1_1000,
                 @basic_profile
               )

      # write_understanding（仅 :inner，且 <= 2000 字符）
      assert {:error, e_auth} =
               Accept.accept(
                 store,
                 :outer,
                 "write_understanding",
                 %{"text" => "not allowed from outer"},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e_auth, :unauthorized_origin)

      assert {:error, _} =
               Accept.accept(
                 store,
                 :inner,
                 "write_understanding",
                 %{"text" => String.duplicate("a", 2001)},
                 @day1_1000,
                 @basic_profile
               )

      assert {:ok, store, _} =
               Accept.accept(
                 store,
                 :inner,
                 "write_understanding",
                 %{"text" => "The quarry lies east of my plot."},
                 @day1_1000,
                 @basic_profile
               )

      assert store.understanding == "The quarry lies east of my plot."

      # evaluate_experience：拒绝 G0 (:given_at_start)，接纳表思考自写经验
      assert {:error, e_g0} =
               Accept.accept(
                 store,
                 :inner,
                 "evaluate_experience",
                 %{"name" => "stay_a_while", "version" => 1, "confidence" => 8, "reason" => "ok"},
                 @day1_1000,
                 @basic_profile
               )

      assert has_code?(e_g0, :given_at_start)

      {:ok, store, %{version: 1}} =
        Accept.accept(
          store,
          :outer,
          "write_experience",
          %{
            "name" => "quick_pause",
            "intent" => "Wait briefly.",
            "params" => [],
            "steps" => %{"wait_seconds" => 10},
            "based_on" => nil,
            "note" => ""
          },
          @day1_1000,
          @basic_profile
        )

      assert {:ok, store, _} =
               Accept.accept(
                 store,
                 :inner,
                 "evaluate_experience",
                 %{
                   "name" => "quick_pause",
                   "version" => 1,
                   "confidence" => 9,
                   "reason" => "Reliable."
                 },
                 @day1_1000,
                 @basic_profile
               )

      assert Enum.any?(store.way_judgments, &(&1.name == "quick_pause" and &1.verdict == :judged))

      # retire_experience（:inner 退役）
      assert {:ok, store, _} =
               Accept.accept(
                 store,
                 :inner,
                 "retire_experience",
                 %{"name" => "quick_pause", "based_on" => 1, "reason" => "No longer needed."},
                 @day1_1000,
                 @basic_profile
               )

      assert store.experiences["quick_pause"].retired == true

      assert Enum.any?(
               store.way_judgments,
               &(&1.name == "quick_pause" and &1.verdict == :dropped)
             )

      assert byte_size(@hex64) == 64
    end
  end

  describe "9. P0-3: concerns 工具 strict 模式与 Accept 单写者/不可关岗位/for: 归属校验" do
    test "C-2: outer_tools 含 add_concern/update_concern 且 for_api strict 0 违例；Accept 守单写者、拒绝关闭 boot.roles 与非法 for:" do
      tools = Formats.outer_tools(@full_profile)
      names = Enum.map(tools, &get_in(&1, ["function", "name"]))
      assert "add_concern" in names
      assert "update_concern" in names
      assert Formats.strict_problems(Formats.for_api(tools)) == []

      store =
        Store.new(experiences: G0.experiences())
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace",
          designs: [],
          needs: %{},
          scene_id: "s1",
          regions: [],
          roles: [
            %{id: "east_watch", title: "East watchman", description: "Watch the east path."}
          ]
        })

      # 1. 里思考严禁调用 add_concern / update_concern（守 U-17）
      assert {:error, [:unauthorized_origin]} =
               Accept.accept(
                 store,
                 :inner,
                 "add_concern",
                 %{"title" => "Build shrine", "note" => "someday"},
                 @day1_1000,
                 @full_profile
               )

      assert {:error, [:unauthorized_origin]} =
               Accept.accept(
                 store,
                 :inner,
                 "update_concern",
                 %{"id" => "k1", "status" => "resolved", "note" => "done"},
                 @day1_1000,
                 @full_profile
               )

      # 2. 表思考添加 concern 拒绝夹带 steps / window / how 等执行字段
      assert {:error, errs_bad_keys} =
               Accept.accept(
                 store,
                 :outer,
                 "add_concern",
                 %{
                   "title" => "Bad concern",
                   "note" => "with steps",
                   "steps" => ["walk"],
                   "how" => %{"way" => "stay_a_while"}
                 },
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(errs_bad_keys, :concern_forbids_execution_fields)

      # 3. 表思考合法添加 concern -> 返回 k1
      assert {:ok, store, %{id: "k1"}} =
               Accept.accept(
                 store,
                 :outer,
                 "add_concern",
                 %{"title" => "Upgrade west workshop", "note" => "Gathering stone first."},
                 @day1_1000,
                 @full_profile
               )

      # 4. 表思考尝试关闭 boot.roles 里的固定岗位 -> 显式拒绝
      assert {:error, role_errs} =
               Accept.accept(
                 store,
                 :outer,
                 "update_concern",
                 %{"id" => "east_watch", "status" => "dropped", "note" => "stop patrolling"},
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(role_errs, :cannot_modify_boot_role)

      # 5. add_plan_item 的 for: 接受 boot role 和活跃 concern，拒绝未知 id 与已关闭 concern
      base_item = %{
        "what" => "Patrol east path",
        "why" => "Keep perimeter safe",
        "how" => %{"way" => "stay_a_while"},
        "bindings" => [],
        "window" => nil,
        "not_before" => nil,
        "parent" => nil,
        "after" => []
      }

      assert {:ok, store, %{id: id1}} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 Map.put(base_item, "for", "east_watch"),
                 @day1_1000,
                 @full_profile
               )

      assert store.tree[id1].for == "east_watch"

      assert {:ok, store, %{id: id2}} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 Map.put(base_item, "for", "k1"),
                 @day1_1000,
                 @full_profile
               )

      assert store.tree[id2].for == "k1"

      assert {:error, unknown_for} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 Map.put(base_item, "for", "nonexistent_role"),
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(unknown_for, :for_target_not_found)

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "update_concern",
          %{"id" => "k1", "status" => "resolved", "note" => "done"},
          @day1_1000,
          @full_profile
        )

      assert {:error, closed_for} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 Map.put(base_item, "for", "k1"),
                 @day1_1000,
                 @full_profile
               )

      assert has_code?(closed_for, :for_concern_closed)
    end

    test "SLEEP-WIN-1: 白天无窗/无 not_before 的跨夜 sleep_until（>12h）被 Accept 信任边界显式拒绝；带晚间窗口、夜间入睡与短午休均放行" do
      store = Store.new(experiences: G0.experiences())

      sleep_tomorrow_0600 = %{
        "what" => "Sleep until tomorrow morning",
        "why" => "night rest",
        "how" => %{"sleep_until" => %{"day" => "tomorrow", "time" => "06:00"}},
        "bindings" => [],
        "window" => nil,
        "not_before" => nil,
        "parent" => nil,
        "after" => []
      }

      morning_0644 = %{day: 963, minute: 6 * 60 + 44}
      afternoon_1406 = %{day: 963, minute: 14 * 60 + 6}
      evening_2030 = %{day: 963, minute: 20 * 60 + 30}

      # 1) 清晨 06:44（23h16m）与午后 14:06（15h54m）无 window / not_before 排次日 06:00 睡眠 → 拒绝
      assert {:error, e_morn} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 sleep_tomorrow_0600,
                 morning_0644,
                 @full_profile
               )

      assert has_code?(e_morn, :sleep_duration_too_long)

      assert {:error, e_aft} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 sleep_tomorrow_0600,
                 afternoon_1406,
                 @full_profile
               )

      assert has_code?(e_aft, :sleep_duration_too_long)

      # 2) 醒来时刻早于或等于最早起睡时刻 → 拒绝
      assert {:error, e_past} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   sleep_tomorrow_0600
                   | "how" => %{"sleep_until" => %{"day" => "today", "time" => "06:00"}}
                 },
                 morning_0644,
                 @full_profile
               )

      assert has_code?(e_past, :sleep_until_before_start)

      # 3) 清晨提前规划今晚睡眠且带晚间 window（20:00..23:59 → 10h <= 12h）→ 放行
      assert {:ok, _s1, _} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   sleep_tomorrow_0600
                   | "window" => %{"day" => "today", "from" => "20:00", "to" => "23:59"}
                 },
                 morning_0644,
                 @full_profile
               )

      # 4) 清晨提前规划今晚睡眠且带 not_before（20:30 → 9.5h <= 12h）→ 放行
      assert {:ok, _s2, _} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   sleep_tomorrow_0600
                   | "not_before" => %{"day" => "today", "time" => "20:30"}
                 },
                 morning_0644,
                 @full_profile
               )

      # 5) 夜间 20:30 立即排无窗睡眠（9.5h <= 12h）→ 放行
      assert {:ok, _s3, _} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 sleep_tomorrow_0600,
                 evening_2030,
                 @full_profile
               )

      # 6) 白天短午休（14:06 → 15:30，84m <= 12h）→ 放行
      assert {:ok, _s4, _} =
               Accept.accept(
                 store,
                 :outer,
                 "add_plan_item",
                 %{
                   sleep_tomorrow_0600
                   | "how" => %{"sleep_until" => %{"day" => "today", "time" => "15:30"}}
                 },
                 afternoon_1406,
                 @full_profile
               )
    end
  end
end
