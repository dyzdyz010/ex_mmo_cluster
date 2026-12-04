defmodule NpcServer.MindCore.G0 do
  @moduledoc """
  四层心智（MindCore）G0 基线经验包（17 条已验证通用方式）。

  所有经验均遵循 U-13（模板 0 硬编码实参）并标注来自 `NpcServer.Abilities.sem_types/0` 的语义类型 `sem`：
  - 彻底移除旧原型中硬编码的 `tool_id: enum [1]`，全部工具槽仅声明 `sem: :tool`，由运行时角色 `profile` 工具带动态约束；
  - 常规等待时长上限统一为 `86_400` 游戏秒（1 游戏日，对应 M-3f D-7）；
  - 第 16 条为 M-3c / U-31 的路线执行经验 `make_my_way`（`do_listed`）；
  - 第 17 条为显式短发呆/惬意小憩 `daydream_or_rest`，通过参数 schema 将单次发呆时长限定在 `60..1_800` 游戏秒（1–30 游戏分钟），结束后由决策层自然重新规划，并在存在未反思事实时伴随触发受控 `:daydream` 里思考。
  """

  @default_updated_at %{day: 1, minute: 0}
  @max_wait_seconds 86_400
  @daydream_way_name "daydream_or_rest"
  @daydream_min_seconds 60
  @daydream_max_seconds 1_800
  @max_repeat_times 20

  @doc "返回显式短发呆基线方式名称（`\"daydream_or_rest\"`）。"
  @spec daydream_way_name() :: String.t()
  def daydream_way_name, do: @daydream_way_name

  @doc "返回全部 17 条 G0 基线经验（可直接传入 `NpcServer.MindCore.Store.new(experiences: G0.experiences())`）。"
  @spec experiences() :: [map()]
  def experiences do
    [
      get_bearings(),
      look_closely(),
      go_and_look(),
      stay_a_while(),
      daydream_or_rest(),
      patrol_two_points(),
      go_and_say(),
      keep_company(),
      greet_and_stay(),
      gather_and_return(),
      restock_and_build(),
      restock_two_and_build(),
      eat_servings(),
      forage_and_eat(),
      craft_batch(),
      gather_and_craft(),
      make_my_way()
    ]
  end

  # ---------------------------------------------------------------- 17 条基线经验定义

  defp get_bearings do
    exp(
      "get_bearings",
      "Get my bearings in a place: check what I carry, read the material and tool catalogs, and survey the ground around me.",
      %{
        "x0" => region_col_param("x0", "corner (x0,z0)"),
        "z0" => region_col_param("z0", "corner (x0,z0)"),
        "x1" => region_col_param("x1", "corner (x1,z1)"),
        "z1" => region_col_param("z1", "corner (x1,z1)")
      },
      %{
        "do_in_order" => [
          %{"atom" => "query_balances"},
          %{"atom" => "read_catalog", "args" => %{"what" => "materials", "definition" => nil}},
          %{"atom" => "read_catalog", "args" => %{"what" => "tools", "definition" => nil}},
          %{
            "atom" => "survey",
            "args" => %{
              "x0" => param("x0"),
              "z0" => param("z0"),
              "x1" => param("x1"),
              "z1" => param("z1")
            }
          }
        ]
      }
    )
  end

  defp look_closely do
    exp(
      "look_closely",
      "Look closely at a spot near me: which cells are there and who placed them, and which built components and attachments are around.",
      look_cell_params(),
      %{
        "do_in_order" => [
          look_step(),
          %{"atom" => "inspect"}
        ]
      }
    )
  end

  defp go_and_look do
    exp(
      "go_and_look",
      "Walk to a place and look closely at a spot there.",
      Map.merge(
        %{
          "x" => place_coord_param("x", "the point (x, z) walked to before look"),
          "z" => place_coord_param("z", "the point (x, z) walked to before look")
        },
        look_cell_params()
      ),
      %{
        "do_in_order" => [
          travel_point_step("x", "z"),
          look_step(),
          %{"atom" => "inspect"}
        ]
      }
    )
  end

  defp stay_a_while do
    exp(
      "stay_a_while",
      "Walk to a place and stay there for a while.",
      %{
        "x" => place_coord_param("x", "the point (x, z) walked to"),
        "z" => place_coord_param("z", "the point (x, z) walked to"),
        "seconds" => duration_param("Integer game seconds waited after reaching the place.")
      },
      %{
        "do_in_order" => [
          travel_point_step("x", "z"),
          %{"wait_seconds" => param("seconds")}
        ]
      }
    )
  end

  # 显式短发呆/惬意小憩：走去某个喜欢或安静的位置放空 1–30 游戏分钟（参数本身受 schema 上下界约束，非调度器硬编码阈值）。
  defp daydream_or_rest do
    exp(
      @daydream_way_name,
      "Walk to a comfortable spot and daydream, unwind, or quietly take in the surroundings for a short spell (1 to 30 game minutes) before deciding what to do next.",
      %{
        "x" => place_coord_param("x", "the spot (x, z) walked to before daydreaming"),
        "z" => place_coord_param("z", "the spot (x, z) walked to before daydreaming"),
        "seconds" => %{
          type: "integer",
          sem: :duration,
          minimum: @daydream_min_seconds,
          maximum: @daydream_max_seconds,
          description:
            "Short spell in integer game seconds (60..1800, i.e. 1 to 30 game minutes) spent daydreaming or relaxing."
        }
      },
      %{
        "do_in_order" => [
          travel_point_step("x", "z"),
          %{"wait_seconds" => param("seconds")}
        ]
      }
    )
  end

  defp patrol_two_points do
    exp(
      "patrol_two_points",
      "Walk back and forth between two places, pausing at each, for a number of rounds.",
      %{
        "ax" => place_coord_param("x", "point A (ax, az)"),
        "az" => place_coord_param("z", "point A (ax, az)"),
        "bx" => place_coord_param("x", "point B (bx, bz)"),
        "bz" => place_coord_param("z", "point B (bx, bz)"),
        "rounds" => count_param("Integer number of patrol rounds between A and B."),
        "seconds" => duration_param("Integer game seconds paused at each point per round.")
      },
      %{
        "repeat" => %{
          "times" => param("rounds"),
          "body" => %{
            "do_in_order" => [
              travel_point_step("ax", "az"),
              %{"wait_seconds" => param("seconds")},
              travel_point_step("bx", "bz"),
              %{"wait_seconds" => param("seconds")}
            ]
          }
        }
      }
    )
  end

  defp go_and_say do
    exp(
      "go_and_say",
      "Walk up to someone and say something to them.",
      %{
        "entity_id" => person_id_param(),
        "entity_epoch" => person_epoch_param(),
        "text" => open_text_param()
      },
      %{
        "do_in_order" => [
          travel_person_step(),
          say_to_person_step()
        ]
      }
    )
  end

  defp keep_company do
    exp(
      "keep_company",
      "Go to someone and stay near them for a while.",
      %{
        "entity_id" => person_id_param(),
        "entity_epoch" => person_epoch_param(),
        "seconds" => duration_param("Integer game seconds waited after reaching the character.")
      },
      %{
        "do_in_order" => [
          travel_person_step(),
          %{"wait_seconds" => param("seconds")}
        ]
      }
    )
  end

  defp greet_and_stay do
    exp(
      "greet_and_stay",
      "Go to someone, say something to them, and stay near them for a while.",
      %{
        "entity_id" => person_id_param(),
        "entity_epoch" => person_epoch_param(),
        "text" => open_text_param(),
        "seconds" => duration_param("Integer game seconds waited after speaking.")
      },
      %{
        "do_in_order" => [
          travel_person_step(),
          say_to_person_step(),
          %{"wait_seconds" => param("seconds")}
        ]
      }
    )
  end

  defp gather_and_return do
    exp(
      "gather_and_return",
      "Gather an amount of one material from a pile, then walk back to a place.",
      %{
        "box" => source_box_param("Quarry box [[x0,y0,z0],[x1,y1,z1]] dug by gather."),
        "material" => source_material_param("Natural material id dug by gather."),
        "units" => quantity_param("Balance units of material to gain via gather."),
        "tool_id" => tool_param(),
        "back_x" => place_coord_param("x", "the point (back_x, back_z) walked to after gather"),
        "back_z" => place_coord_param("z", "the point (back_x, back_z) walked to after gather")
      },
      %{
        "do_in_order" => [
          gather_step("box", "material", "units", "tool_id"),
          travel_point_step("back_x", "back_z")
        ]
      }
    )
  end

  defp restock_and_build do
    exp(
      "restock_and_build",
      "Build a published design at its anchor. If that fails, check what I carry, gather one material from a pile, walk back to the stand and build once more.",
      %{
        "definition" => prefab_param(),
        "anchor_micro" => site_anchor_param(),
        "orientation" => site_orientation_param(),
        "stand_x" => site_stand_param("x"),
        "stand_z" => site_stand_param("z"),
        "box" => source_box_param("Quarry box for restock gather after first build fails."),
        "material" => source_material_param("Material id dug in the fallback gather."),
        "units" => quantity_param("Balance units to gather in the fallback branch."),
        "tool_id" => tool_param()
      },
      %{
        "do_in_order" => [
          %{
            "atom" => "read_catalog",
            "args" => %{"what" => "prefab", "definition" => param("definition")}
          },
          travel_point_step("stand_x", "stand_z"),
          %{
            "try_in_order" => [
              build_step(),
              %{
                "do_in_order" => [
                  %{"atom" => "query_balances"},
                  gather_step("box", "material", "units", "tool_id"),
                  travel_point_step("stand_x", "stand_z"),
                  build_step()
                ]
              }
            ]
          }
        ]
      }
    )
  end

  defp restock_two_and_build do
    exp(
      "restock_two_and_build",
      "Build a published design that needs two materials. If it fails, gather the first material and try again; if it still fails, gather the second and try once more.",
      %{
        "definition" => prefab_param(),
        "anchor_micro" => site_anchor_param(),
        "orientation" => site_orientation_param(),
        "stand_x" => site_stand_param("x"),
        "stand_z" => site_stand_param("z"),
        "box_a" => source_box_param("Quarry box for first fallback material."),
        "material_a" => source_material_param("First material id dug in fallback 1."),
        "units_a" => quantity_param("Balance units of material_a to gather."),
        "box_b" => source_box_param("Quarry box for second fallback material."),
        "material_b" => source_material_param("Second material id dug in fallback 2."),
        "units_b" => quantity_param("Balance units of material_b to gather."),
        "tool_id" => tool_param()
      },
      %{
        "do_in_order" => [
          %{
            "atom" => "read_catalog",
            "args" => %{"what" => "prefab", "definition" => param("definition")}
          },
          travel_point_step("stand_x", "stand_z"),
          %{
            "try_in_order" => [
              build_step(),
              %{
                "do_in_order" => [
                  gather_step("box_a", "material_a", "units_a", "tool_id"),
                  travel_point_step("stand_x", "stand_z"),
                  build_step()
                ]
              },
              %{
                "do_in_order" => [
                  gather_step("box_b", "material_b", "units_b", "tool_id"),
                  travel_point_step("stand_x", "stand_z"),
                  build_step()
                ]
              }
            ]
          }
        ]
      }
    )
  end

  defp eat_servings do
    exp(
      "eat_servings",
      "Eat a number of servings of one food I carry.",
      %{
        "material" => %{
          type: "integer",
          sem: :held_material,
          description:
            "Integer material id of an edible material in my balances; goes to eat.material."
        },
        "servings" => count_param("Integer number of servings eaten in repeat.times.")
      },
      %{
        "repeat" => %{
          "times" => param("servings"),
          "body" => %{"atom" => "eat", "args" => %{"material" => param("material")}}
        }
      }
    )
  end

  defp forage_and_eat do
    exp(
      "forage_and_eat",
      "Gather some of a food from where it grows, then eat one serving.",
      %{
        "box" => source_box_param("Quarry box where the edible material grows."),
        "material" => source_material_param("Edible natural material id dug and then eaten."),
        "units" => quantity_param("Balance units of food material to gather."),
        "tool_id" => tool_param()
      },
      %{
        "do_in_order" => [
          gather_step("box", "material", "units", "tool_id"),
          %{"atom" => "eat", "args" => %{"material" => param("material")}}
        ]
      }
    )
  end

  defp craft_batch do
    exp(
      "craft_batch",
      "Craft a material a number of times from what I carry.",
      %{
        "material" => recipe_product_param(),
        "times" => count_param("Integer number of craft repetitions.")
      },
      %{
        "repeat" => %{
          "times" => param("times"),
          "body" => %{"atom" => "craft", "args" => %{"material" => param("material")}}
        }
      }
    )
  end

  defp gather_and_craft do
    exp(
      "gather_and_craft",
      "Gather an input material from a pile, then craft a product from it a number of times.",
      %{
        "box" => source_box_param("Quarry box for the craft input material."),
        "material" => source_material_param("Input natural material id dug by gather."),
        "units" => quantity_param("Balance units of input material to gather."),
        "tool_id" => tool_param(),
        "product" => recipe_product_param(),
        "times" => count_param("Integer number of craft repetitions after gather.")
      },
      %{
        "do_in_order" => [
          gather_step("box", "material", "units", "tool_id"),
          %{
            "repeat" => %{
              "times" => param("times"),
              "body" => %{"atom" => "craft", "args" => %{"material" => param("product")}}
            }
          }
        ]
      }
    )
  end

  defp make_my_way do
    exp(
      "make_my_way",
      "Get to an area along a route from where I am: the walking, the cells to dig out of the way and the cells to place to stand on, done one basic action after another.",
      %{
        "route" => %{
          type: "array",
          sem: :route,
          items: %{
            type: "object",
            properties: %{
              "atom" => %{type: "string"},
              "args" => %{type: "object"}
            },
            required: ["atom"]
          },
          description:
            "Ordered basic actions of a route (move_to, dig_cell, place) listed by find_route; goes to do_listed."
        }
      },
      %{"do_listed" => param("route")}
    )
  end

  # ---------------------------------------------------------------- 参数与步骤构造辅助

  defp exp(name, intent, params, steps) do
    %{
      name: name,
      version: 1,
      intent: intent,
      params: params,
      steps: steps,
      source: :g0,
      retired: false,
      updated_at: @default_updated_at
    }
  end

  defp param(name), do: %{"$param" => name}

  defp region_col_param(axis, corner) do
    %{
      type: "integer",
      sem: :region_columns,
      description: "Integer world #{axis} in metres of #{corner} of the surveyed column range."
    }
  end

  defp look_cell_params do
    %{
      "x0" => cell_corner_param("x", "corner (x0,y0,z0)"),
      "y0" => cell_corner_param("y", "corner (x0,y0,z0)"),
      "z0" => cell_corner_param("z", "corner (x0,y0,z0)"),
      "x1" => cell_corner_param("x", "corner (x1,y1,z1)"),
      "y1" => cell_corner_param("y", "corner (x1,y1,z1)"),
      "z1" => cell_corner_param("z", "corner (x1,y1,z1)")
    }
  end

  defp cell_corner_param(axis, corner) do
    %{
      type: "integer",
      sem: :region_cells,
      description: "Integer world cell #{axis} of #{corner} of the inclusive cell range for look."
    }
  end

  defp place_coord_param(axis, desc) do
    %{
      type: "number",
      sem: :place,
      description: "World #{axis} in metres of #{desc}; goes to travel.#{axis}."
    }
  end

  defp duration_param(desc) do
    %{
      type: "integer",
      sem: :duration,
      minimum: 1,
      maximum: @max_wait_seconds,
      description: desc
    }
  end

  defp count_param(desc) do
    %{
      type: "integer",
      sem: :count,
      minimum: 1,
      maximum: @max_repeat_times,
      description: desc
    }
  end

  defp person_id_param do
    %{
      type: "integer",
      sem: :person,
      description: "Integer entity id of a character; goes to travel.entity_id."
    }
  end

  defp person_epoch_param do
    %{
      type: "integer",
      sem: :person,
      description: "Integer entity epoch of the same character; goes to travel.entity_epoch."
    }
  end

  defp open_text_param do
    %{
      type: "string",
      sem: :open,
      description: "The line spoken; goes to say.text."
    }
  end

  defp source_box_param(desc) do
    %{
      type: "array",
      sem: :source,
      minItems: 2,
      maxItems: 2,
      items: %{
        type: "array",
        minItems: 3,
        maxItems: 3,
        items: %{type: "integer"}
      },
      description: desc
    }
  end

  defp source_material_param(desc) do
    %{
      type: "integer",
      sem: :source,
      description: desc
    }
  end

  defp quantity_param(desc) do
    %{
      type: "integer",
      sem: :quantity,
      description: desc
    }
  end

  # 工具槽仅声明 sem: :tool，不硬编码 enum [1]，由角色运行态 profile 工具带动态提供合法工具列表。
  defp tool_param do
    %{
      type: "integer",
      sem: :tool,
      description:
        "Integer tool id of a digging tool from my belt (read_catalog tools lists each tool_id's action, range and interval); goes to gather.tool_id."
    }
  end

  defp prefab_param do
    %{
      type: "string",
      sem: :prefab,
      description: "64-hex-digit id of a published prefab definition."
    }
  end

  defp site_anchor_param do
    %{
      type: "array",
      sem: :site,
      minItems: 3,
      maxItems: 3,
      items: %{type: "integer"},
      description:
        "Integer world micro coordinates [x, y, z] of the prefab anchor (1 m = 8 micro)."
    }
  end

  defp site_orientation_param do
    %{
      type: "integer",
      sem: :site,
      minimum: 0,
      maximum: 23,
      description: "Integer orientation (0..23) of the prefab definition."
    }
  end

  defp site_stand_param(axis) do
    %{
      type: "number",
      sem: :site,
      description: "World #{axis} in metres of the standing point while building."
    }
  end

  defp recipe_product_param do
    %{
      type: "integer",
      sem: :recipe_product,
      description: "Integer material id of the crafted product; goes to craft.material."
    }
  end

  defp travel_point_step(x_param, z_param) do
    %{
      "atom" => "travel",
      "args" => %{
        "x" => param(x_param),
        "z" => param(z_param),
        "entity_id" => nil,
        "entity_epoch" => nil
      }
    }
  end

  defp travel_person_step do
    %{
      "atom" => "travel",
      "args" => %{
        "x" => nil,
        "z" => nil,
        "entity_id" => param("entity_id"),
        "entity_epoch" => param("entity_epoch")
      }
    }
  end

  defp say_to_person_step do
    %{
      "atom" => "say",
      "args" => %{
        "target_id" => param("entity_id"),
        "conversation_id" => nil,
        "text" => param("text")
      }
    }
  end

  defp look_step do
    %{
      "atom" => "look",
      "args" => %{
        "x0" => param("x0"),
        "y0" => param("y0"),
        "z0" => param("z0"),
        "x1" => param("x1"),
        "y1" => param("y1"),
        "z1" => param("z1")
      }
    }
  end

  defp gather_step(box_p, mat_p, units_p, tool_p) do
    %{
      "atom" => "gather",
      "args" => %{
        "box" => param(box_p),
        "material" => param(mat_p),
        "units" => param(units_p),
        "tool_id" => param(tool_p)
      }
    }
  end

  defp build_step do
    %{
      "atom" => "build",
      "args" => %{
        "definition" => param("definition"),
        "anchor_micro" => param("anchor_micro"),
        "orientation" => param("orientation")
      }
    }
  end
end
