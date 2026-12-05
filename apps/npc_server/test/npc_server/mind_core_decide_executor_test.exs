defmodule NpcServer.MindCoreDecideExecutorTest do
  @moduledoc """
  MindCore 候选列举器（`Candidates`）、世界感知渲染器（`Render`）、纯决策机（`Decide`）与可恢复树执行器（`Executor`）
  纯算法证伪测试（@moduletag :t0）。

  覆盖：
  1. P0-1 回归：`fill_slot` 回答合成区域槽 → `Decide` 原子消费并记录 `answered_slots` → 下槽答 `"none_fits"`
     不触发 B-7 回退也不崩溃，直接进入 `slot_open`；以及 B-7 正常回退与直填旁路；
  2. P2-3 回归：`eat` / `eat_servings` 的 `:held_material` 严格过滤不可食材料（不提供石头，只列可食蕨类）；
  3. P2-5 回归：`:site` 过滤他人保护区 `protection`（保留自有保护区）与 `edit_bounds` 外选址；
  4. 动态能力解放：`:target_handle` / `:instance` 来自 `inspect`、`:prefab` 合并启动设计与运行时目录、`:tool` 动态读 `profile.tools`；
  5. P0-2 回归：`Render.mind` 完整呈现生存态（`status`/`core_k`/`skin_k`/`protein_g`/`nutrition.hunger`）、`caster`、
     `recent_hits`、含 `conversation_id` 的来话、`recalled`、`with_atoms: true` 与 `Render.inner_view`/`Render.slot_facts`；
  6. P1-6 / 漏洞 1 回归：在途 `awaiting_thought` 期间紧急 `:heard`/`:hit` 判 `:stop_and_think` 先发 `{:cancel_outer, kind}`
     再 `{:go_idle, active_fid}` 与新 `:request_outer`；`apply_outer_finished` 出错必清 `awaiting_thought` 防死锁；
  7. P2-1 & P2-2 回归：`Decide.still_empty?/2` 对未来 `:waits_for_time` 返回 `false`；`:said` 事实永不交 Jev 判停；
  8. P1-7 & P2-4 回归：`Executor.sleep_tick/2` 每步置 `step_done: true` 允许高档抢占；错帧 `go_idle` 不误杀新帧；
  9. `$result` 数据流管道：`Executor` 运行 `probe_toward (as: "p") -> scoop (target: {$result: "p", path: ["target"]})`
     产出经 `Abilities.command/4` 译码的精确规范 Body 命令，以及 `try_in_order`/`repeat`/`wait_seconds`/`do_listed`/`suspend`。
  """
  use ExUnit.Case, async: true

  @moduletag :t0

  alias NpcServer.MindCore.{
    Accept,
    Candidates,
    Decide,
    Executor,
    Formats,
    G0,
    Render,
    Store
  }

  @day1_0800 %{day: 1, minute: 8 * 60}
  @day1_0810 %{day: 1, minute: 8 * 60 + 10}
  @day1_0900 %{day: 1, minute: 9 * 60}
  @day1_1000 %{day: 1, minute: 10 * 60}
  @hex_boot String.duplicate("11", 32)
  @hex_runtime String.duplicate("22", 32)

  @profile %{
    groups: [:move, :sense, :act, :build, :liquid, :inventory, :magic, :dialogue, :skill],
    tools: %{1 => "Pickaxe", 4 => "Torch", 7 => "Bucket"},
    skills: %{build: %{}, dig_cell: %{}, gather: %{}, travel: %{}},
    spells: %{"ignite" => ~s({"v":1}), "dispel" => ~s({"v":1})}
  }

  defp base_store do
    Store.new(experiences: G0.experiences())
    |> Store.commit!(:boot, :set_boot, %{
      known: "Old mill stands north of the brook.",
      designs: [%{definition_id: @hex_boot, name: "hut_v1"}],
      needs: %{},
      scene_id: "scene_main",
      regions: [
        %{name: "north_quarry", min: [0, 0], max: [16, 16], note: "stone hill", at: @day1_0800},
        %{name: "east_field", min: [20, 0], max: [36, 16], note: "open grass", at: @day1_0800}
      ]
    })
  end

  defp add_rated_todo(store, attrs, tier) do
    node_id = Store.next_id(store, :todo)

    base = %{
      id: node_id,
      kind: :todo,
      what: "gather stone",
      why: "need stone",
      how: %{way: "gather_and_return"},
      created_at: @day1_0800
    }

    store
    |> Store.commit!(:accept, :add_node, Map.merge(base, attrs))
    |> Store.commit!(:importance, :set_tier, %{node_id: node_id, tier: tier})
    |> then(&{&1, node_id})
  end

  defp sample_materials do
    [
      %{material: 11, name: "Stone", edible: nil, recipe: nil},
      %{material: 14, name: "Water", edible: nil, recipe: nil, liquid: true},
      %{
        material: 34,
        name: "Edible Fern",
        edible: %{protein_g: 8.0, energy_j: 420_000.0},
        recipe: nil
      },
      %{
        material: 40,
        name: "Charcoal",
        edible: nil,
        recipe: %{inputs: %{19 => 8}, units: 4}
      }
    ]
  end

  defp sample_inspect do
    %{
      seq: 77,
      cells: [
        %{
          granularity: 0,
          micro: {16, 512, 24},
          material: 19,
          burning: true,
          temperature_kelvin: 650.0,
          target: %{
            granularity: 0,
            micro: {16, 512, 24},
            incarnation: 3,
            owner: {0, 0},
            material: 19,
            direction: nil
          }
        }
      ],
      attachments: [
        %{
          attachment_id: 41,
          kind: "face",
          axis: "y",
          micro: {24, 512, 24},
          material: 41,
          closed: false,
          target: %{
            granularity: 3,
            micro: {24, 512, 24},
            incarnation: 41,
            owner: {41, 1},
            material: 41,
            direction: nil
          }
        }
      ],
      components: [
        %{
          instance: [10, 2],
          material: 11,
          cells: [{1, 64, 3}],
          target: %{
            granularity: 2,
            micro: {8, 512, 24},
            incarnation: 10,
            owner: {10, 2},
            material: 11,
            direction: nil
          }
        }
      ],
      protection: [
        %{id: {1, 1}, holder: {:character, 2002}, min: {0, 0}, max: {10, 10}},
        %{id: {2, 1}, holder: {:character, 1001}, min: {12, 0}, max: {18, 10}}
      ],
      semblances: [
        %{id: [18, 2], caster: 9201, shape: 0, radius_m: 0.3}
      ]
    }
  end

  describe "1. P0-1 回归：fill_slot 回答合成区域槽后 source 答 none_fits 不触发 B-7 也不崩溃" do
    test "fill_slot 填写 region for source -> Decide 消费并记录 answered_slots -> source 答 none_fits 直接转 slot_open" do
      {store, tid} =
        add_rated_todo(
          base_store(),
          %{bindings: %{"place_back" => %{"back_x" => 2.0, "back_z" => 2.0}}},
          2
        )

      slots = Formats.way_slots(store, "gather_and_return", @profile)
      region_spec = Enum.find(slots, &(&1.slot == "region for source"))
      source_spec = Enum.find(slots, &(&1.slot == "source"))

      # Step 1: Decide 开帧并在合成区域槽问 Jev
      ctx = %{
        profile: @profile,
        observe: %{position: {2.0, 64.0, 2.0}},
        materials: sample_materials()
      }

      {store, [{:ask_jev, :slot, fid, ^region_spec, reg_listing}]} =
        Decide.step(store, @day1_0800, ctx)

      assert length(reg_listing.listed) == 2

      # Step 2: Jev 对合成区域槽答 none_fits -> 挂起帧等表思考补槽
      {store, [{:request_outer, :slot_open, %{frame_id: ^fid, slot: "region for source"}}]} =
        Decide.apply_slot_choice(store, fid, region_spec, "none_fits", reg_listing, @day1_0800)

      assert Store.frame_state(store, fid) == :suspended_for_thinking

      # Step 3: 表思考经 Accept.accept("fill_slot") 选择 north_quarry
      nq_key = Enum.find(reg_listing.listed, &(&1.args["region"]["name"] == "north_quarry")).key

      {:ok, store, _receipt} =
        Accept.accept(
          store,
          :outer,
          "fill_slot",
          %{
            "item" => tid,
            "slot" => "region for source",
            "pick" => nq_key,
            "values" => nil
          },
          @day1_0800,
          @profile
        )

      assert Map.has_key?(store.slot_answers, {fid, "region for source"})

      # Step 4: 表思考结束，恢复帧绑定
      {store, []} = Decide.apply_outer_finished(store, :ok, @day1_0800)
      assert store.awaiting_thought == nil
      assert Store.frame_state(store, fid) == :binding

      # Step 5: Decide.step 原子消费 slot_answers（弹出并记入 answered_slots），跳过 Jev，直接推进到 source 槽
      {:ok, store} =
        Store.commit(store, :accept, :note_source, %{
          name: "quarry_stone",
          box: [[1, 63, 1], [3, 64, 3]],
          material: 11,
          note: "surface stone",
          at: @day1_0800
        })

      {store, [{:ask_jev, :slot, ^fid, ^source_spec, src_listing}]} =
        Decide.step(store, @day1_0800, ctx)

      refute Map.has_key?(store.slot_answers, {fid, "region for source"})
      assert "region for source" in store.frame_binding[fid].answered_slots
      assert length(src_listing.listed) == 1

      # Step 6: Jev 对 source 槽答 none_fits —— 绝不能调用 B-7 retry_region，绝不崩溃，直接进入 source 的 slot_open
      {store, [{:request_outer, :slot_open, %{frame_id: ^fid, slot: "source"}}]} =
        Decide.apply_slot_choice(store, fid, source_spec, "none_fits", src_listing, @day1_0800)

      assert Store.frame_state(store, fid) == :suspended_for_thinking
      assert store.frame_binding[fid].pending_slot["slot"] == "source"
      assert Map.has_key?(store.frame_binding[fid].bound, "region for source")
      assert store.frame_binding[fid].tried_regions == %{}
    end

    test "普通 Jev 选出的区域在 source 答 none_fits 时正常触发 B-7 retry_region" do
      {store, _tid} =
        add_rated_todo(
          base_store(),
          %{bindings: %{"place_back" => %{"back_x" => 2.0, "back_z" => 2.0}}},
          2
        )

      {:ok, store} =
        Store.commit(store, :accept, :note_source, %{
          name: "quarry_stone",
          box: [[1, 63, 1], [3, 64, 3]],
          material: 11,
          note: "stone",
          at: @day1_0800
        })

      slots = Formats.way_slots(store, "gather_and_return", @profile)
      region_spec = Enum.find(slots, &(&1.slot == "region for source"))
      source_spec = Enum.find(slots, &(&1.slot == "source"))

      ctx = %{
        profile: @profile,
        observe: %{position: {2.0, 64.0, 2.0}},
        materials: sample_materials()
      }

      {store, [{:ask_jev, :slot, fid, ^region_spec, reg_listing}]} =
        Decide.step(store, @day1_0800, ctx)

      # Jev 选了 v2 ("north_quarry" 或按排序找到 north_quarry)
      nq_key = Enum.find(reg_listing.listed, &(&1.args["region"]["name"] == "north_quarry")).key

      {store, []} =
        Decide.apply_slot_choice(store, fid, region_spec, nq_key, reg_listing, @day1_0800)

      {store, [{:ask_jev, :slot, ^fid, ^source_spec, src_listing}]} =
        Decide.step(store, @day1_0800, ctx)

      {store, []} =
        Decide.apply_slot_choice(store, fid, source_spec, "none_fits", src_listing, @day1_0800)

      # 区域槽被解绑并记入 tried_regions，下一拍重新列举剩余区域
      refute Map.has_key?(store.frame_binding[fid].bound, "region for source")
      assert length(store.frame_binding[fid].tried_regions["source"]) == 1

      {_store, [{:ask_jev, :slot, ^fid, ^region_spec, retry_listing}]} =
        Decide.step(store, @day1_0800, ctx)

      refute Enum.any?(retry_listing.listed, &(&1.args["region"]["name"] == "north_quarry"))
      assert Enum.any?(retry_listing.listed, &(&1.args["region"]["name"] == "east_field"))
    end
  end

  describe "2. P2-3 回归：Candidates 对 eat 的 :held_material 严格过滤非食物" do
    test "余额含石头(11)与可食蕨(34)时，eat 与 eat_servings 均只列蕨(34)" do
      store = base_store()

      observe = %{
        balances: [
          %{material: 11, balance: 64, cost: 1},
          %{material: 34, balance: 12, cost: 1},
          %{material: 14, balance: 0, cost: 1}
        ]
      }

      # 直接原子 eat
      [eat_slot] = Formats.way_slots(store, "eat", @profile)

      eat_res =
        Candidates.list(eat_slot, %{
          store: store,
          observe: observe,
          profile: @profile,
          way: "eat",
          materials: sample_materials()
        })

      assert eat_res.total == 1
      assert [%{key: "v1", args: %{"material" => 34}}] = eat_res.listed
      assert eat_res.none_because == nil

      # 经验 eat_servings（steps 引用 eat.material = $param("material")）
      exp_slot =
        store
        |> Formats.way_slots("eat_servings", @profile)
        |> Enum.find(&(&1.slot == "material"))

      exp_res =
        Candidates.list(exp_slot, %{
          store: store,
          observe: observe,
          profile: @profile,
          way: "eat_servings",
          materials: sample_materials()
        })

      assert exp_res.total == 1
      assert [%{key: "v1", args: %{"material" => 34}}] = exp_res.listed

      # 对照：非进食方式（place）仍列出石头与蕨（全部非零余额）
      place_slot =
        store
        |> Formats.way_slots("place", @profile)
        |> Enum.find(&(&1.slot == "material"))

      place_res =
        Candidates.list(place_slot, %{
          store: store,
          observe: observe,
          profile: @profile,
          way: "place",
          materials: sample_materials()
        })

      assert place_res.total == 2
      assert Enum.map(place_res.listed, & &1.args["material"]) == [11, 34]
    end
  end

  describe "3. P2-5 回归：Candidates 对 :site 过滤他人保护区与 edit_bounds 外选址" do
    test "排除他人保护区和 edit_bounds 外的选址，保留自有保护区且在 edit_bounds 内的合法选址" do
      store = base_store()

      site_spec =
        store |> Formats.way_slots("restock_and_build", @profile) |> Enum.find(&(&1.sem == :site))

      sites = [
        # 在他人保护区 (holder 2002: x 0..10, z 0..10) 内 -> 必须排除
        %{anchor_micro: [40, 512, 40], orientation: 0, stand_x: 5.5, stand_z: 5.5},
        # 在自有保护区 (holder 1001: x 12..18, z 0..10) 且在 edit_bounds 内 -> 保留
        %{anchor_micro: [112, 512, 40], orientation: 1, stand_x: 14.5, stand_z: 5.5},
        # 超出 edit_bounds (x max 20) -> 必须排除
        %{anchor_micro: [200, 512, 40], orientation: 0, stand_x: 25.5, stand_z: 5.5}
      ]

      res =
        Candidates.list(site_spec, %{
          store: store,
          observe: %{cid: 1001, position: {14.0, 64.0, 5.0}},
          profile: @profile,
          way: "restock_and_build",
          bound: %{"region for site" => %{"region" => nil}},
          inspect: sample_inspect(),
          sites: sites,
          edit_bounds: %{min: {0, 0, 0}, max: {20, 128, 20}}
        })

      assert res.total == 1

      assert [
               %{
                 key: "v1",
                 args: %{
                   "anchor_micro" => [112, 512, 40],
                   "orientation" => 1,
                   "stand_x" => 14.5,
                   "stand_z" => 5.5
                 }
               }
             ] = res.listed
    end
  end

  describe "4. 动态能力解放：target_handle / instance / prefab / tool 列举" do
    test "从 inspect 枚举 target_handle 与 instance，合并运行时 prefab，动态读 profile.tools" do
      store = base_store()
      inspect_data = sample_inspect()

      # :target_handle（use_tool 允许 g0..g3）
      target_spec =
        store |> Formats.way_slots("use_tool", @profile) |> Enum.find(&(&1.sem == :target_handle))

      target_res =
        Candidates.list(target_spec, %{
          store: store,
          observe: %{position: {2.0, 64.0, 3.0}},
          profile: @profile,
          way: "use_tool",
          inspect: inspect_data
        })

      assert target_res.total == 3
      assert Enum.all?(target_res.listed, fn item -> is_map(item.args["target"]) end)

      grans = Enum.map(target_res.listed, & &1.args["target"]["granularity"]) |> Enum.sort()
      assert grans == [0, 2, 3]

      # :instance
      inst_spec =
        store |> Formats.way_slots("prefab", @profile) |> Enum.find(&(&1.sem == :instance))

      inst_res =
        Candidates.list(inst_spec, %{
          store: store,
          observe: %{position: {2.0, 64.0, 3.0}},
          profile: @profile,
          way: "prefab",
          inspect: inspect_data
        })

      assert inst_res.total == 1
      assert [%{key: "v1", args: %{"instance" => [10, 2]}}] = inst_res.listed

      # :prefab（合并 boot.designs 与运行时 prefabs 目录）
      prefab_spec =
        store
        |> Formats.way_slots("restock_and_build", @profile)
        |> Enum.find(&(&1.sem == :prefab))

      prefab_res =
        Candidates.list(prefab_spec, %{
          store: store,
          observe: %{},
          profile: @profile,
          way: "restock_and_build",
          prefabs: [%{definition_id: @hex_runtime, name: "bridge_v2"}]
        })

      assert prefab_res.total == 2
      defs = Enum.map(prefab_res.listed, & &1.args["definition"])
      assert @hex_boot in defs
      assert @hex_runtime in defs

      # :tool（动态读 profile.tools 的 1, 4, 7，绝非写死 [1]）
      tool_spec =
        store |> Formats.way_slots("use_tool", @profile) |> Enum.find(&(&1.sem == :tool))

      tool_res =
        Candidates.list(tool_spec, %{
          store: store,
          observe: %{},
          profile: @profile,
          way: "use_tool"
        })

      assert tool_res.total == 3
      assert Enum.map(tool_res.listed, & &1.args["tool_id"]) == [1, 4, 7]

      # :open 永远返回 listed: [], total: 0, none_because: nil
      open_spec =
        store |> Formats.way_slots("go_and_say", @profile) |> Enum.find(&(&1.sem == :open))

      assert %{listed: [], total: 0, none_because: nil} =
               Candidates.list(open_spec, %{store: store, observe: %{}, profile: @profile})
    end
  end

  describe "5. P0-2 回归：Render.mind 完整生存/施法/受击/对话渲染与 inner_view / slot_facts" do
    test "Render.mind 输出 status、体温、protein_g、nutrition.hunger、caster、recent_hits 与带 conversation_id 的来话" do
      {store, tid} = add_rated_todo(base_store(), %{what: "check the mill"}, 2)

      observe = %{
        position: {12.5, 64.0, -3.5},
        body_state: %{
          status: :alive,
          life: 68.5,
          recoverable: 82.0,
          core_k: 310.15,
          skin_k: 306.15,
          protein_g: 41.2,
          injuries: [
            %{kind: "nutrition.hunger", severity: 0.65, part: :body},
            %{kind: "thermal.burn", severity: 0.25, part: :arm}
          ]
        },
        caster: %{energy_j: 450_000.0, capacity_j: 1_000_000.0, coherence: 0.92},
        recent_hits: [
          %{source_id: 9001, part: :torso, damage: 12.0}
        ],
        dialogue: [
          %{
            speaker_name: "Alice",
            speaker_id: 5001,
            conversation_id: 42,
            text: "Are you hurt?"
          }
        ],
        people: [
          %{
            entity_id: 5001,
            entity_epoch: 3,
            name: "Alice",
            kind: :player,
            relation: :friendly,
            position: {14.5, 64.0, -3.5}
          }
        ],
        balances: [
          %{material: 34, balance: 5, cost: 1},
          %{material: 11, balance: 0, cost: 1}
        ]
      }

      text =
        Render.mind(store, observe, @day1_0800,
          profile: @profile,
          with_atoms: true,
          recalled: ["Alice traded fern yesterday."]
        )

      assert text =~ "# Who I am"
      assert text =~ "# Right now"
      assert text =~ "alive"
      assert text =~ "37.0"
      assert text =~ "33.0"
      assert text =~ "41.2"
      assert text =~ "nutrition.hunger"
      assert text =~ "thermal.burn"
      assert text =~ "450000"
      assert text =~ "0.92"
      assert text =~ "9001"
      assert text =~ "torso"
      assert text =~ "Alice"
      assert text =~ "conversation_id=42"
      assert text =~ "Are you hurt?"
      assert text =~ "# What I remember (recalled)"
      assert text =~ "Alice traded fern yesterday."
      assert text =~ "# Things I mean to do"
      assert text =~ tid
      assert text =~ "# Ways of doing things"
      assert text =~ "picked at run time"
      assert text =~ "[area slot: \"region for source\"]"
      assert text =~ "# Basic actions the world provides"
      assert text =~ "probe_toward"

      inner = Render.inner_view(store, observe, @day1_0800)
      assert inner =~ "# Right now"
      assert inner =~ "# Ways of doing things"
      assert inner =~ "# What I have come to understand"

      # 缓存前缀：稳定段在前、此刻在最后；只换时刻与召回的两次渲染，到“召回”段之前逐字相同。
      pos = fn heading -> :binary.match(text, heading) |> elem(0) end
      assert pos.("# Who I am") < pos.("# Ways of doing things")
      assert pos.("# Ways of doing things") < pos.("# Basic actions the world provides")
      assert pos.("# Basic actions the world provides") < pos.("# Things I mean to do")
      assert pos.("# Things I mean to do") < pos.("# What I remember (recalled)")
      assert pos.("# What I remember (recalled)") < pos.("# Right now")

      later =
        Render.mind(store, observe, %{@day1_0800 | minute: @day1_0800.minute + 37},
          profile: @profile,
          with_atoms: true,
          recalled: ["Something else surfaced."]
        )

      [stable | _] = String.split(text, "# What I remember (recalled)")
      assert String.starts_with?(later, stable)
    end

    test "Render.slot_facts 区分黑名单槽（仅 pick）与普通槽（pick 或 values）并透明呈现 B-7 区域" do
      {store, _tid} = add_rated_todo(base_store(), %{how: %{way: "restock_and_build"}}, 2)

      {:ok, store} =
        Store.commit(store, :decide, :open_frame, %{
          node: "t1",
          way: "restock_and_build",
          way_version: 1,
          params: ["definition", "region for site", "site"],
          bound: %{"definition" => %{"definition" => @hex_boot}},
          started_at: @day1_0800
        })

      {:ok, store} =
        Store.commit(store, :decide, :await_thought_on_frame, %{
          frame_id: "f1",
          slot: "site",
          pending_slot: %{
            "slot" => "site",
            "sem" => "site",
            "listed" => [%{"key" => "v1", "text" => "anchor [112,512,40]", "args" => %{}}],
            "total" => 1
          }
        })

      site_facts = Render.slot_facts(store, "f1")
      assert site_facts =~ "[v1]"
      assert site_facts =~ "pick"
      assert site_facts =~ "only" or site_facts =~ "cannot"

      # 普通合成区域槽应说明可 pick 或 values，并点出 narrowed_slot
      {store2, _tid2} = add_rated_todo(base_store(), %{how: %{way: "gather_and_return"}}, 2)

      {:ok, store2} =
        Store.commit(store2, :decide, :open_frame, %{
          node: "t1",
          way: "gather_and_return",
          way_version: 1,
          params: ["region for source", "source"],
          bound: %{},
          started_at: @day1_0800
        })

      {:ok, store2} =
        Store.commit(store2, :decide, :await_thought_on_frame, %{
          frame_id: "f1",
          slot: "region for source",
          pending_slot: %{
            "slot" => "region for source",
            "sem" => "region",
            "narrowed_slot" => "source",
            "listed" => [%{"key" => "v1", "text" => "north_quarry", "args" => %{}}],
            "total" => 1
          }
        })

      reg_facts = Render.slot_facts(store2, "f1")
      assert reg_facts =~ "region for source"
      assert reg_facts =~ "source"
      assert reg_facts =~ "values"
    end
  end

  describe "6. P1-6 / 漏洞 1 回归：紧急事件作废在途外思考与出错清状态防死锁" do
    test "awaiting_thought 活跃时收到紧急 :heard 判 stop_and_think -> 先发 cancel_outer 再 go_idle 再 request_outer" do
      {store, tid} = add_rated_todo(base_store(), %{}, 2)

      {:ok, store} =
        Store.commit(store, :decide, :open_frame, %{
          node: tid,
          way: "gather_and_return",
          way_version: 1,
          params: [],
          bound: %{},
          started_at: @day1_0800
        })

      {:ok, store} =
        Store.commit(store, :slot, :run_frame, %{
          frame_id: "f1",
          step: 1,
          atom: "gather",
          updated_at: @day1_0800
        })

      {:ok, store} =
        Store.commit(store, :decide, :set_awaiting_thought, %{
          reason: :stop_and_think,
          root: nil,
          frame_id: nil,
          requested_at: @day1_0800
        })

      {:ok, store} =
        Store.commit(store, :body, :append_fact, %{
          kind: :heard,
          text: "Alice: Watch out!",
          at: @day1_0810,
          data: %{"speaker_id" => 5001, "conversation_id" => 7}
        })

      fact_id = store.seq.fact

      # Priority 1 优先拿到未判事实
      {store, [{:ask_jev, :fact_stop, %{id: ^fact_id, kind: :heard}}]} =
        Decide.step(store, @day1_0810, %{profile: @profile})

      # 判 stop_and_think：漏洞 1 发出 cancel_outer 在 request_outer 之前，同时 go_idle 在跑帧
      {store, actions} = Decide.apply_fact_judgment(store, fact_id, :stop_and_think, @day1_0810)

      assert actions == [
               {:cancel_outer, :heard},
               {:go_idle, "f1"},
               {:request_outer, :stop_and_think, %{fact_id: fact_id, urgent: true}}
             ]

      assert store.decide_cursor == fact_id
      assert store.awaiting_thought.reason == :stop_and_think

      # F-2 #4：表思考超时出错，apply_outer_finished 必清 awaiting_thought，不死锁
      {store, []} = Decide.apply_outer_finished(store, {:error, :timeout}, @day1_0810)
      assert store.awaiting_thought == nil
    end
  end

  describe "7. P2-1 & P2-2 回归：still_empty? 与 :said 不交 Jev" do
    test "存在未来 :waits_for_time 节点时 still_empty? 返回 false，且 :said 事实从不触发 ask_jev" do
      store =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Cold start review done.",
          at: @day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{
            "what" => "afternoon stroll",
            "why" => "routine",
            "how" => %{"way" => "stay_a_while"},
            "bindings" => [],
            "window" => %{"day" => "today", "from" => "10:00", "to" => "11:00"},
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          @day1_0800,
          @profile
        )

      store = Store.commit!(store, :importance, :set_tier, %{node_id: "s1", tier: 2})

      # 写入本人说话事实 :said
      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "say",
          %{"text" => "Good morning!", "target_id" => nil, "conversation_id" => nil},
          @day1_0800,
          @profile
        )

      # P2-1: 08:00 时 s1 处于 :waits_for_time，计划表非空
      refute Decide.still_empty?(store, @day1_0800)

      # P2-2: step 绝不对 :said 发 {:ask_jev, :fact_stop, _}，也不会错发 :plan_empty
      {_store, actions} = Decide.step(store, @day1_0800, %{profile: @profile})
      assert actions == []
    end
  end

  describe "8. P1-7 & P2-4 回归：sleep_tick 可抢占与错帧 go_idle 防误杀" do
    test "sleep_tick 每拍置 step_done: true，且错帧 go_idle 保持新帧运行不中断" do
      frame = %{id: "f2", node: "t2", way: "sleep_until", bound: %{}}
      exec = Executor.start(frame, {:sleep_until, @day1_1000}, profile: @profile)

      {:sleep_tick, exec} = Executor.sleep_tick(exec, @day1_0800)
      assert exec.step_done == true
      assert exec.status == :running

      # P2-4: 迟到的旧帧 GoIdle("wrong_fid") 不得打断 f2
      assert {:noop, same_exec} = Executor.go_idle(exec, "wrong_fid")
      assert same_exec.status == :running
      assert same_exec.frame_id == "f2"

      # 正确帧 id 才打断
      assert {:done, :interrupted, :interrupted, stopped} = Executor.go_idle(same_exec, "f2")
      assert stopped.status == :interrupted

      # 到点自然完成
      exec2 = Executor.start(frame, {:sleep_until, @day1_1000}, profile: @profile)
      assert {:done, :completed, nil, done_exec} = Executor.sleep_tick(exec2, @day1_1000)
      assert done_exec.step_done == true
      assert done_exec.status == :completed
    end
  end

  describe "9. Executor 数据流管道（$result -> Abilities.command/4）与控制流" do
    test "probe_toward (as: p) -> scoop (target: {$result: p, path: [target]}) 产出规范 Body 命令" do
      steps = %{
        "do_in_order" => [
          %{
            "atom" => "probe_toward",
            "args" => %{
              "direction" => %{"$param" => "dir"},
              "tool_id" => %{"$param" => "tool_id"}
            },
            "as" => "p"
          },
          %{
            "atom" => "scoop",
            "args" => %{
              "tool_id" => %{"$param" => "tool_id"},
              "target" => %{"$result" => "p", "path" => ["target"]}
            }
          }
        ]
      }

      frame = %{
        id: "f1",
        node: "t1",
        way: "scoop_water",
        bound: %{
          "dir" => %{"dir" => [0, -1, 0]},
          "tool_id" => %{"tool_id" => 7}
        }
      }

      exec = Executor.start(frame, {:experience, steps}, profile: @profile)

      # 第 1 步：probe_toward
      {:command, cmd1, exec} = Executor.next_command(exec, @day1_0800)
      assert cmd1.verb == :probe_toward
      assert cmd1.tool_id == 7
      assert cmd1.direction == {0.0, -1.0, 0.0}

      probe_outcome = %{
        id: cmd1.id,
        verb: :probe_toward,
        status: :done,
        data: %{
          granularity: 0,
          micro: {16, 512, 24},
          incarnation: 5,
          owner: {0, 0},
          material: 14,
          direction: {0.0, -1.0, 0.0},
          target: %{
            granularity: 0,
            micro: {16, 512, 24},
            incarnation: 5,
            owner: {0, 0},
            material: 14,
            direction: {0.0, -1.0, 0.0}
          }
        }
      }

      {:continue, exec} = Executor.apply_outcome(exec, probe_outcome, @day1_0800)
      assert exec.step_done == true

      # 第 2 步：scoop 消费 $result "p" 的 ["target"] 并经 Abilities.command/4 译码
      {:command, cmd2, exec} = Executor.next_command(exec, @day1_0800)
      assert cmd2.verb == :scoop
      assert cmd2.tool_id == 7
      assert cmd2.material == 14
      assert cmd2.coord == {2, 64, 3}

      assert cmd2.target == %{
               granularity: 0,
               micro: {16, 512, 24},
               incarnation: 5,
               owner: {0, 0},
               material: 14
             }

      {:done, :completed, nil, done_exec} =
        Executor.apply_outcome(exec, %{id: cmd2.id, status: :done, data: %{seq: 9}}, @day1_0800)

      assert done_exec.status == :completed
    end

    test "try_in_order 失败切换备选分支、repeat、wait_seconds 与 suspend/resume 恢复执行" do
      steps = %{
        "do_in_order" => [
          %{
            "try_in_order" => [
              %{"atom" => "eat", "args" => %{"material" => 34}},
              %{"atom" => "query_balances"}
            ]
          },
          %{"wait_seconds" => 15},
          %{
            "repeat" => %{
              "times" => 2,
              "body" => %{"atom" => "stop"}
            }
          }
        ]
      }

      frame = %{id: "f9", node: "t9", way: "fallback_test", bound: %{}}
      exec = Executor.start(frame, {:experience, steps}, profile: @profile)

      # try_in_order 分支 1：eat 失败 -> 自动切换分支 2：query_balances
      {:command, cmd1, exec} = Executor.next_command(exec)
      assert cmd1.verb == :eat
      {:continue, exec} = Executor.apply_outcome(exec, %{status: :rejected, reason: :no_food})

      {:command, cmd2, exec} = Executor.next_command(exec)
      assert cmd2.verb == :query_balances
      {:continue, exec} = Executor.apply_outcome(exec, %{status: :done, data: %{balances: []}})

      # 挂起并恢复，不丢进度
      {:suspended, exec} = Executor.suspend(exec)
      {:ok, exec} = Executor.resume(exec)

      # wait_seconds
      {:wait, 15, exec} = Executor.next_command(exec)
      {:continue, exec} = Executor.apply_outcome(exec, :wait_done)

      # repeat 2 次 stop
      {:command, cmd3, exec} = Executor.next_command(exec)
      assert cmd3.verb == :stop
      {:continue, exec} = Executor.apply_outcome(exec, %{status: :done, data: %{}})

      {:command, cmd4, exec} = Executor.next_command(exec)
      assert cmd4.verb == :stop
      {:done, :completed, nil, _} = Executor.apply_outcome(exec, %{status: :done, data: %{}})
    end
  end

  describe "10. Decide 抢占、command 零 Jev 启动、sleep_until 触发里思考与卡住根不阻塞他根" do
    test "高档位就绪项在步界抢占低档位运行帧，command 零 Jev 启动，sleep_until 触发 inner" do
      {store, low_id} = add_rated_todo(base_store(), %{what: "low work"}, 1)

      {:ok, store} =
        Store.commit(store, :decide, :open_frame, %{
          node: low_id,
          way: "gather_and_return",
          way_version: 1,
          params: [],
          bound: %{},
          started_at: @day1_0800
        })

      {:ok, store} =
        Store.commit(store, :slot, :run_frame, %{
          frame_id: "f1",
          step: 0,
          atom: "gather",
          updated_at: @day1_0800
        })

      # 新增高档位一次性 command
      {:ok, store, %{id: cmd_id}} =
        Accept.accept(
          store,
          :outer,
          "add_command",
          %{
            "what" => "urgent stop",
            "why" => "safety",
            "calls" => [%{"atom" => "stop", "args" => %{}}],
            "after" => []
          },
          @day1_0800,
          @profile
        )

      store = Store.commit!(store, :importance, :set_tier, %{node_id: cmd_id, tier: 4})

      # 非步界不抢占
      {store, []} =
        Decide.step(store, @day1_0800, %{profile: @profile, at_step_boundary?: false})

      # 步界抢占：挂起 f1，0 次 Jev 调用直接开新帧 f2 并启动
      {store, [{:suspend_frame, "f1"}, {:start_frame, "f2"}]} =
        Decide.step(store, @day1_0800, %{profile: @profile, at_step_boundary?: true})

      assert store.frame_binding["f2"].node == cmd_id

      # sleep_until 节点开帧同时发出 start_frame 与 request_inner: :sleep
      {store2, sleep_id} =
        add_rated_todo(
          base_store(),
          %{what: "sleep", how: %{sleep_until: @day1_0900}},
          2
        )

      {store2, [{:start_frame, sfid}, {:request_inner, :sleep}]} =
        Decide.step(store2, @day1_0800, %{profile: @profile})

      assert store2.frame_binding[sfid].node == sleep_id
    end

    test "B-7 直填旁路跳过区域槽并隐藏 region: nil 哨兵；F-8 卡住根不阻塞他根" do
      # B-7 直填旁路：挂起在 "region for source" 时表思考直接填 "source"
      {store, tid} =
        add_rated_todo(
          base_store(),
          %{
            how: %{way: "forage_and_eat"},
            bindings: %{}
          },
          2
        )

      {:ok, store} =
        Store.commit(store, :accept, :note_source, %{
          name: "fern_patch",
          box: [[2, 64, 2], [4, 64, 4]],
          material: 34,
          note: "fern",
          at: @day1_0800
        })

      slots = Formats.way_slots(store, "forage_and_eat", @profile)
      region_spec = Enum.find(slots, &(&1.slot == "region for source"))

      ctx = %{
        profile: @profile,
        observe: %{position: {2.0, 64.0, 2.0}},
        materials: sample_materials()
      }

      {store, [{:ask_jev, :slot, fid, ^region_spec, reg_listing}]} =
        Decide.step(store, @day1_0800, ctx)

      {store, [{:request_outer, :slot_open, %{frame_id: ^fid, slot: "region for source"}}]} =
        Decide.apply_slot_choice(store, fid, region_spec, "none_fits", reg_listing, @day1_0800)

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "fill_slot",
          %{
            "item" => tid,
            "slot" => "source",
            "pick" => nil,
            "values" => [%{"param" => "source", "value" => "fern_patch"}]
          },
          @day1_0800,
          @profile
        )

      {store, []} = Decide.apply_outer_finished(store, :ok, @day1_0800)

      # 推进时消费了 "source" 旁路答案，自动给 "region for source" 写哨兵 %{"region" => nil}，跳过 source 直到下一槽 tool_id
      {store, [{:ask_jev, :slot, ^fid, next_spec, _listing}]} =
        Decide.step(store, @day1_0800, ctx)

      assert next_spec.slot == "tool_id"
      assert store.frame_binding[fid].bound["region for source"] == %{"region" => nil}
      assert store.frame_binding[fid].bound["source"]["material"] == 34

      # Render.mind 不暴露 %{"region" => nil} 哨兵
      rendered = Render.mind(store, %{}, @day1_0800, profile: @profile)
      refute rendered =~ "\"region\" => nil"

      # F-8 卡住根不阻塞 F-4 其他就绪根
      {store3, stuck_id} = add_rated_todo(base_store(), %{what: "broken work"}, 3)

      store3 =
        Store.commit!(store3, :slot, :set_last_run, %{
          node_id: stuck_id,
          frame_id: "f_old",
          status: :failed,
          reason: "blocked",
          at: @day1_0800
        })

      {:ok, store3, %{id: cmd_id}} =
        Accept.accept(
          store3,
          :outer,
          "add_command",
          %{
            "what" => "other work",
            "why" => "independent",
            "calls" => [%{"atom" => "stop", "args" => %{}}],
            "after" => []
          },
          @day1_0800,
          @profile
        )

      store3 = Store.commit!(store3, :importance, :set_tier, %{node_id: cmd_id, tier: 2})

      # 第一次 step 触发卡住根 :stuck 事实（judged: true）并请求表思考
      {store3, [{:request_outer, :stuck, %{root: ^stuck_id, triggers: [_]}}]} =
        Decide.step(store3, @day1_0800, %{profile: @profile})

      assert store3.awaiting_thought.reason == :stuck
      assert store3.awaiting_thought.root == stuck_id

      # 第二次 step：卡住根已去重且 root != nil，不阻塞另一根 cmd_id 立即启动
      {_store3, [{:start_frame, _other_fid}]} =
        Decide.step(store3, @day1_0800, %{profile: @profile})
    end

    test "Executor 支持 do_listed 路线执行；Candidates 支持 person/spell/conversation/recipe_product/duration" do
      # do_listed (make_my_way)
      make_exp = Map.fetch!(base_store().experiences, "make_my_way")

      frame = %{
        id: "f_route",
        node: "t_route",
        way: "make_my_way",
        bound: %{
          "route" => %{
            "route" => [
              %{"atom" => "move_to", "args" => %{"x" => 3.5, "z" => 4.5, "y" => 64}},
              %{"atom" => "stop", "args" => %{}}
            ]
          }
        }
      }

      exec = Executor.start(frame, {:experience, make_exp.steps}, profile: @profile)
      {:command, cmd1, exec} = Executor.next_command(exec)
      assert cmd1.verb == :move_to
      assert cmd1.position == {3.5, 4.5}
      {:continue, exec} = Executor.apply_outcome(exec, %{status: :done, data: %{}})

      {:command, cmd2, exec} = Executor.next_command(exec)
      assert cmd2.verb == :stop
      {:done, :completed, nil, _} = Executor.apply_outcome(exec, %{status: :done, data: %{}})

      # Candidates: person 按距离排序、spell、conversation、recipe_product、duration 受 window 上限约束
      store = base_store()

      person_spec =
        store |> Formats.way_slots("go_and_say", @profile) |> Enum.find(&(&1.sem == :person))

      obs = %{
        cid: 1001,
        position: {0.0, 64.0, 0.0},
        people: [
          %{
            entity_id: 20,
            entity_epoch: 1,
            name: "Far",
            relation: :neutral,
            position: {10.0, 64.0, 0.0}
          },
          %{
            entity_id: 10,
            entity_epoch: 2,
            name: "Near",
            relation: :friendly,
            position: {2.0, 64.0, 0.0}
          }
        ],
        dialogue: [
          %{conversation_id: 55, speaker_id: 10, speaker_name: "Near", text: "Hi"}
        ]
      }

      p_res = Candidates.list(person_spec, %{store: store, observe: obs, profile: @profile})
      assert Enum.map(p_res.listed, & &1.args["entity_id"]) == [10, 20]

      spell_spec =
        store |> Formats.way_slots("cast_spell", @profile) |> Enum.find(&(&1.sem == :spell))

      s_res = Candidates.list(spell_spec, %{store: store, observe: obs, profile: @profile})
      assert Enum.map(s_res.listed, & &1.args["spell"]) == ["dispel", "ignite"]

      conv_spec =
        store |> Formats.way_slots("say", @profile) |> Enum.find(&(&1.sem == :conversation))

      c_res = Candidates.list(conv_spec, %{store: store, observe: obs, profile: @profile})
      assert [%{args: %{"conversation_id" => 55}}] = c_res.listed

      rec_spec =
        store |> Formats.way_slots("craft", @profile) |> Enum.find(&(&1.sem == :recipe_product))

      r_res =
        Candidates.list(rec_spec, %{
          store: store,
          observe: obs,
          profile: @profile,
          materials: sample_materials()
        })

      assert [%{args: %{"material" => 40}}] = r_res.listed

      dur_spec =
        store |> Formats.way_slots("stay_a_while", @profile) |> Enum.find(&(&1.sem == :duration))

      d_res =
        Candidates.list(dur_spec, %{
          store: store,
          observe: obs,
          profile: @profile,
          now: @day1_0800,
          window: %{day: 1, from: 8 * 60, to: 8 * 60 + 2}
        })

      assert Enum.all?(d_res.listed, &(&1.args["seconds"] <= 120))
    end
  end

  describe "10. P0-2 自然回顾请求（:review）与 P0-3 合并渲染/派生履职事实" do
    test "R-2a: 冷启动首次触发 1 次 :review（即使仅有未来日程），完成后同日不重复触发" do
      store =
        base_store()
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Evening plaza",
          why: "relax",
          how: %{way: "stay_a_while"},
          window: %{day: 1, from: 18 * 60, to: 20 * 60},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s1", tier: 2})

      # 存在未来日程，plan_empty? == false，但冷启动首次必须触发 1 次 :review（不经 Jev）
      {store1, [{:request_outer, :review, %{cause: :cold_start, day: 1}}]} =
        Decide.step(store, @day1_0800, %{profile: @profile})

      assert store1.awaiting_thought.reason == :review
      assert Enum.any?(store1.facts, &(&1.kind == :review and &1.judged == true))
      assert Store.unjudged_facts(store1) == []

      # 完成后当日不再重复触发 cold_start（也不触发 plan_empty，因为有未来日程）
      {store2, []} = Decide.apply_outer_finished(store1, :ok, @day1_0810)
      assert {^store2, []} = Decide.step(store2, @day1_0900, %{profile: @profile})
    end

    test "R-2b: 醒来 woke_up 直达 :review（不经 Jev），每睡眠周期最多 1 次" do
      store =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Cold start review.",
          at: @day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Evening plaza",
          why: "relax",
          how: %{way: "stay_a_while"},
          window: %{day: 2, from: 18 * 60, to: 20 * 60},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s1", tier: 2})
        |> Store.commit!(:slot, :append_fact, %{
          kind: :fell_asleep,
          text: "Fell asleep.",
          at: %{day: 1, minute: 22 * 60},
          data: %{"frame_id" => "f1"}
        })
        |> Store.commit!(:slot, :append_fact, %{
          kind: :woke_up,
          text: "Woke up.",
          at: %{day: 2, minute: 6 * 60},
          data: %{"frame_id" => "f1", "status" => "completed"}
        })

      day2_0600 = %{day: 2, minute: 6 * 60}
      woke_id = Enum.find(store.facts, &(&1.kind == :woke_up)).id

      # 不经 Jev，直接触发 :review(woke_up)
      {store1, [{:request_outer, :review, %{cause: :woke_up, woke_up_fact_id: ^woke_id, day: 2}}]} =
        Decide.step(store, day2_0600, %{profile: @profile})

      {store2, []} = Decide.apply_outer_finished(store1, :ok, day2_0600)

      # 同一睡眠周期内再次步进不再触发第二次 :review
      assert {^store2, []} = Decide.step(store2, %{day: 2, minute: 7 * 60}, %{profile: @profile})

      # 第二个睡眠周期产生新的 woke_up 后，再触发 1 次（先关闭已过期的 Day 2 日程以免触发 stuck 抢占）
      store3 =
        store2
        |> Store.commit!(:accept, :close_node, %{
          node_id: "s1",
          outcome: :done,
          at: %{day: 2, minute: 20 * 60}
        })
        |> Store.commit!(:slot, :append_fact, %{
          kind: :woke_up,
          text: "Woke up again.",
          at: %{day: 3, minute: 6 * 60},
          data: %{"frame_id" => "f2", "status" => "completed"}
        })

      woke2_id =
        store3.facts |> Enum.reverse() |> Enum.find(&(&1.kind == :woke_up)) |> Map.fetch!(:id)

      assert {_store4,
              [{:request_outer, :review, %{cause: :woke_up, woke_up_fact_id: ^woke2_id, day: 3}}]} =
               Decide.step(store3, %{day: 3, minute: 6 * 60}, %{profile: @profile})
    end

    test "R-2c: 不眠日界兜底在现有节拍现算 now.day，前日无睡眠且未睡时触发 <= 1 次；前日睡过则不触发" do
      # 1. 第 1 天无 fell_asleep/woke_up，跨入第 2 天 -> 触发 1 次 :day_rollover
      store_awake =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Cold start review.",
          at: @day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Evening plaza",
          why: "relax",
          how: %{way: "stay_a_while"},
          window: %{day: 2, from: 18 * 60, to: 20 * 60},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s1", tier: 2})

      day2_0005 = %{day: 2, minute: 5}

      {store1, [{:request_outer, :review, %{cause: :day_rollover, day: 2, prev_day: 1}}]} =
        Decide.step(store_awake, day2_0005, %{profile: @profile})

      {store2, []} = Decide.apply_outer_finished(store1, :ok, day2_0005)
      # 同日后续节拍不再重复触发
      assert {^store2, []} = Decide.step(store2, %{day: 2, minute: 120}, %{profile: @profile})

      # 2. 第 1 天有 fell_asleep 事实 -> 跨入第 2 天不触发 day_rollover
      store_slept =
        store_awake
        |> Store.commit!(:slot, :append_fact, %{
          kind: :fell_asleep,
          text: "Fell asleep.",
          at: %{day: 1, minute: 23 * 60},
          data: %{"frame_id" => "f1"}
        })

      assert {^store_slept, []} = Decide.step(store_slept, day2_0005, %{profile: @profile})
    end

    test "DR-1: 前日清晨 :woke_up 结束的是更早一夜的睡眠，不抑制次日 :day_rollover" do
      # Day 1 23:00 入睡 -> Day 2 06:00 醒来（:woke_up 记在 Day 2）-> Day 2 整夜未睡 -> Day 3 00:05 必须触发 day_rollover
      store =
        base_store()
        |> Store.commit!(:slot, :append_fact, %{
          kind: :fell_asleep,
          text: "Fell asleep on Day 1.",
          at: %{day: 1, minute: 23 * 60},
          data: %{"frame_id" => "f1"}
        })
        |> Store.commit!(:slot, :append_fact, %{
          kind: :woke_up,
          text: "Woke up on Day 2 morning.",
          at: %{day: 2, minute: 6 * 60},
          data: %{"frame_id" => "f1", "status" => "completed"}
        })
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Woke up review on Day 2.",
          at: %{day: 2, minute: 6 * 60},
          data: %{"cause" => "woke_up", "day" => 2, "woke_up_fact_id" => 2}
        })

      day3_0005 = %{day: 3, minute: 5}

      assert {_store1, [{:request_outer, :review, %{cause: :day_rollover, day: 3, prev_day: 2}}]} =
               Decide.step(store, day3_0005, %{profile: @profile})
    end

    test "CIRC-1: Render.mind 在 # Right now 渲染自然时段与连续清醒时长，并在夜间提示睡眠节律" do
      store =
        base_store()
        |> Store.commit!(:slot, :append_fact, %{
          kind: :woke_up,
          text: "Woke up.",
          at: %{day: 1, minute: 360},
          data: %{"frame_id" => "f0", "status" => "completed"}
        })

      rendered =
        Render.mind(
          store,
          %{self: %{entity_id: 1, position: {14.0, 512.0, 17.0}}, entities: [], balances: []},
          %{day: 1, minute: 22 * 60 + 30},
          profile: @profile
        )

      assert rendered =~ "Day 1 22:30 (night)"
      assert rendered =~ "awake ~16h 30m"
    end

    test "C-3: Render.mind 与 Render.inner_view 合并渲染 # My duties & ongoing concerns 并纯派生 last acted on" do
      store =
        Store.new(experiences: G0.experiences())
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace village.",
          designs: [],
          needs: %{},
          scene_id: "s1",
          regions: [],
          roles: [
            %{
              id: "east_watch",
              title: "Terrace watchman",
              description: "Patrol the east path and central plaza."
            }
          ]
        })
        |> Store.commit!(:accept, :add_concern, %{
          title: "Improve west workshop",
          note: "Gathering stone blocks.",
          at: @day1_0800
        })

      obs = %{cid: 1001, position: {0.0, 64.0, 0.0}}
      before_mind = Render.mind(store, obs, @day1_0800, profile: @profile)

      assert before_mind =~ "# My duties & ongoing concerns"
      assert before_mind =~ "[duty: east_watch] Terrace watchman"
      assert before_mind =~ "[concern: k1, active] Improve west workshop"
      assert before_mind =~ "last acted on: never"

      # 添加关联父节点（for: "east_watch"）及其子目标，并让子目标完成运行 -> 无需新栏即派生 last acted on
      store2 =
        store
        |> Store.commit!(:accept, :add_node, %{
          id: "t1",
          kind: :todo,
          what: "Morning watch",
          why: "duty",
          for: "east_watch",
          created_at: @day1_0800
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "g1",
          kind: :subgoal,
          parent: "t1",
          what: "Walk east path",
          why: "patrol",
          how: %{way: "stay_a_while"},
          created_at: @day1_0800
        })
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "g1",
          frame_id: "f1",
          status: :completed,
          reason: nil,
          at: @day1_0900
        })

      after_mind = Render.mind(store2, obs, @day1_1000, profile: @profile)
      assert after_mind =~ "last acted on: Day 1 09:00 (completed: \"Walk east path\")"
      assert after_mind =~ "for=east_watch"

      # 里思考同样只读可见 duties & ongoing concerns
      inner = Render.inner_view(store2, obs, @day1_1000)
      assert inner =~ "# My duties & ongoing concerns"
      assert inner =~ "[duty: east_watch] Terrace watchman"
      assert inner =~ "[concern: k1, active] Improve west workshop"
    end
  end

  describe "13. P1 #1 白天空档 Decide 纯状态机跃迁" do
    test "G-2: 无就绪项且仅剩未来 waits_for_time 时发 {:ask_jev, :idle_gap, gap}；受抑制/退避时不发；apply_idle_gap_judgment 分支正确" do
      store =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "cold start reviewed",
          at: %{day: 1, minute: 369},
          judged: true,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s2",
          kind: :schedule,
          what: "Morning patrol",
          why: "duty",
          window: %{day: 1, from: 375, to: 420},
          how: %{way: "stay_a_while"},
          created_at: %{day: 1, minute: 369}
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s2", tier: 3})
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "s2",
          frame_id: "f_s2",
          status: :completed,
          at: %{day: 1, minute: 432}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s3",
          kind: :schedule,
          what: "Midday plaza inspection",
          why: "duty",
          window: %{day: 1, from: 720, to: 750},
          how: %{way: "stay_a_while"},
          created_at: %{day: 1, minute: 369}
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s3", tier: 3})

      now_0712 = %{day: 1, minute: 432}

      {store_same, actions} = Decide.step(store, now_0712, %{profile: @profile})
      assert store_same == store

      assert [
               {:ask_jev, :idle_gap,
                %{
                  node_id: "s3",
                  what: "Midday plaza inspection",
                  until: %{day: 1, minute: 720},
                  gap_minutes: 288
                } = gap}
             ] = actions

      # 受抑制或退避期间不得再发 ask_jev(:idle_gap)
      assert {^store, []} =
               Decide.step(store, now_0712, %{profile: @profile, idle_gap_suppressed?: true})

      assert {^store, []} =
               Decide.step(store, now_0712, %{profile: @profile, outer_blocked?: true})

      # 判 :wait 不改 store、不请表思考
      assert {^store, []} = Decide.apply_idle_gap_judgment(store, :wait, gap, now_0712)

      # 判 :use_the_time 置 awaiting_thought(:idle_gap) 并发 {:request_outer, :idle_gap, gap}
      {store_thinking, outer_actions} =
        Decide.apply_idle_gap_judgment(store, :use_the_time, gap, now_0712)

      assert store_thinking.awaiting_thought.reason == :idle_gap
      assert store_thinking.awaiting_thought.root == nil
      assert [{:request_outer, :idle_gap, ^gap}] = outer_actions
    end
  end

  describe "14. 显式短发呆（daydream_or_rest）时长上限校验与受控里思考触发" do
    test "D-1 & D-2: Accept 拒超上限短发呆、Candidates 尊重 schema 边界；仅在有未反思事实时发 {:request_inner, :daydream}" do
      store0 =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "cold start reviewed",
          at: @day1_0800,
          judged: true,
          data: %{"cause" => "cold_start", "day" => 1}
        })

      # 超出短发呆上限 1800s 或低于 60s 必须被 Accept 显式拒绝
      assert {:error, _} =
               Accept.accept(
                 store0,
                 :outer,
                 "add_plan_item",
                 %{
                   "what" => "Long daydream",
                   "why" => "idle",
                   "how" => %{"way" => "daydream_or_rest"},
                   "bindings" => [
                     %{"param" => "x", "value" => 19.0},
                     %{"param" => "z", "value" => 21.0},
                     %{"param" => "seconds", "value" => 3600}
                   ],
                   "window" => nil,
                   "not_before" => nil,
                   "parent" => nil,
                   "after" => []
                 },
                 @day1_0800,
                 @profile
               )

      assert {:error, _} =
               Accept.accept(
                 store0,
                 :outer,
                 "add_plan_item",
                 %{
                   "what" => "Too short daydream",
                   "why" => "idle",
                   "how" => %{"way" => "daydream_or_rest"},
                   "bindings" => [
                     %{"param" => "x", "value" => 19.0},
                     %{"param" => "z", "value" => 21.0},
                     %{"param" => "seconds", "value" => 30}
                   ],
                   "window" => nil,
                   "not_before" => nil,
                   "parent" => nil,
                   "after" => []
                 },
                 @day1_0800,
                 @profile
               )

      # Candidates 列举 duration 必须遵守 schema minimum=60 / maximum=1800（过滤 30）
      dur_spec =
        Formats.way_slots(store0, "daydream_or_rest", @profile)
        |> Enum.find(&(&1.slot == "seconds"))

      listing =
        Candidates.list(dur_spec, %{
          store: store0,
          way: "daydream_or_rest",
          profile: @profile,
          now: @day1_0800
        })

      secs = Enum.map(listing.listed, & &1.args["seconds"])
      assert secs != []
      assert Enum.all?(secs, &(&1 >= 60 and &1 <= 1_800))
      refute 30 in secs

      # 合法短发呆（600s = 10 游戏分）：有未反思事实时开帧同步发 {:request_inner, :daydream}
      {:ok, store1, %{id: tid}} =
        Accept.accept(
          store0,
          :outer,
          "add_plan_item",
          %{
            "what" => "Sit by plaza and daydream",
            "why" => "cozy break",
            "how" => %{"way" => "daydream_or_rest"},
            "bindings" => [
              %{"param" => "x", "value" => 19.0},
              %{"param" => "z", "value" => 21.0},
              %{"param" => "seconds", "value" => 600}
            ],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          @day1_0800,
          @profile
        )

      store1 = Store.commit!(store1, :importance, :set_tier, %{node_id: tid, tier: 1})

      {_s_running, actions_with_inner} = Decide.step(store1, @day1_0800, %{profile: @profile})
      assert [{:start_frame, _fid}, {:request_inner, :daydream}] = actions_with_inner

      # inner_cursor 已追平全部事实时再开短发呆，不得重复触发里思考
      tip = store1.seq.fact
      store_caught_up = Store.commit!(store1, :inner, :advance_inner_cursor, %{to: tip})

      {_s_running2, actions_no_inner} =
        Decide.step(store_caught_up, @day1_0800, %{profile: @profile})

      assert [{:start_frame, _fid2}] = actions_no_inner
    end
  end

  describe "15. no_way 占位进入窗口或作为唯一活跃项时的 Decide 跃迁" do
    test "NW-2: no_way 日程进入窗口立即发 :stuck（不干等至过期），且不阻塞其他就绪根（守 F-4）" do
      day1_0700 = %{day: 1, minute: 7 * 60}
      day1_0730 = %{day: 1, minute: 7 * 60 + 30}

      # 复现林眺清晨场景：已完成早巡与 cold_start review，树上有 s1(07:30-09:00, no_way) 与 s3(19:30, waits_for_time)
      store =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "cold start reviewed",
          at: %{day: 1, minute: 6 * 60 + 10},
          judged: true,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Look in on neighbors",
          why: "watch",
          how: nil,
          window: %{day: 1, from: 7 * 60 + 30, to: 9 * 60},
          created_at: %{day: 1, minute: 6 * 60 + 10}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s3",
          kind: :schedule,
          what: "Evening rounds",
          why: "watch",
          how: %{way: "stay_a_while"},
          window: %{day: 1, from: 19 * 60 + 30, to: 20 * 60 + 30},
          created_at: %{day: 1, minute: 6 * 60 + 10}
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s3", tier: 3})

      # 07:00 未进 s1 窗口，不提前触发 stuck
      assert {^store, []} = Decide.step(store, day1_0700, %{profile: @profile})

      # 07:30 s1 进入窗口 -> 立即触发 :stuck（不再干等到 09:00 过期），且 awaiting_thought.root == "s1"
      {store1, [{:request_outer, :stuck, %{root: "s1", triggers: [%{id: "s1", state: :no_way}]}}]} =
        Decide.step(store, day1_0730, %{profile: @profile})

      assert store1.awaiting_thought.reason == :stuck
      assert store1.awaiting_thought.root == "s1"

      # 表思考若未改树而结束，08:00 不再对同一 s1 重复触发 :stuck
      {store2, []} = Decide.apply_outer_finished(store1, :ok, day1_0730)
      assert {^store2, []} = Decide.step(store2, @day1_0800, %{profile: @profile})

      # 若在 s1 卡住等待期间另有其他就绪根 c1，root != nil 绝不阻塞 c1 启动
      {:ok, store_with_cmd, %{id: cid}} =
        Accept.accept(
          store1,
          :outer,
          "add_command",
          %{
            "what" => "Independent stop",
            "why" => "other root",
            "calls" => [%{"atom" => "stop", "args" => %{}}],
            "after" => []
          },
          day1_0730,
          @profile
        )

      store_with_cmd =
        Store.commit!(store_with_cmd, :importance, :set_tier, %{node_id: cid, tier: 2})

      {_store_next, [{:start_frame, _fid}]} =
        Decide.step(store_with_cmd, day1_0730, %{profile: @profile})
    end

    test "SB-1: 另一根运行帧占槽时，恢复为 :binding 的帧绝不裸发 :start_frame（防 :slot_busy），仅高档步界可先挂起再抢占" do
      store =
        base_store()
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "cold start reviewed",
          at: @day1_0800,
          judged: true,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_run",
          kind: :todo,
          what: "Run current patrol",
          why: "duty",
          how: %{way: "stay_a_while"},
          created_at: @day1_0800
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_bind",
          kind: :todo,
          what: "Resume bound goal after slot_open",
          why: "hobby",
          how: %{way: "stay_a_while"},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_run", tier: 2})
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_bind", tier: 2})
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_run",
          node: "t_run",
          way: "stay_a_while",
          way_version: 1,
          params: ["place", "seconds"],
          bound: %{
            "place" => %{"x" => 19.0, "z" => 21.0},
            "seconds" => %{"seconds" => 120}
          },
          started_at: @day1_0800
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_run",
          step: 0,
          updated_at: @day1_0800
        })
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_bind",
          node: "t_bind",
          way: "stay_a_while",
          way_version: 1,
          params: ["place", "seconds"],
          bound: %{
            "place" => %{"x" => 19.0, "z" => 21.0},
            "seconds" => %{"seconds" => 180}
          },
          started_at: @day1_0800
        })

      # 1) 同档（tier 2 vs tier 2）：f_run 正在运行，Decide.step 绝不得裸发 {:start_frame, "f_bind"}
      {store_same, actions_same} =
        Decide.step(store, @day1_0800, %{profile: @profile, running_frame_id: "f_run"})

      assert actions_same == []

      # f_run 结束后单执行槽释放，下一次 step 立即正常启动 f_bind
      store_after_run =
        Store.commit!(store_same, :slot, :end_frame, %{
          frame_id: "f_run",
          status: :completed,
          updated_at: @day1_0800
        })

      {_store_started, [{:start_frame, "f_bind"}]} =
        Decide.step(store_after_run, @day1_0800, %{profile: @profile})

      # 2) 严格高档（tier 3 > tier 2）：步界处必须先发 {:suspend_frame, "f_run"} 再发 {:start_frame, "f_bind"}
      store_higher = %{store | tier: Map.put(store.tier, "t_bind", 3)}

      {_store_preempt, [{:suspend_frame, "f_run"}, {:start_frame, "f_bind"}]} =
        Decide.step(store_higher, @day1_0800, %{
          profile: @profile,
          running_frame_id: "f_run",
          at_step_boundary?: true
        })

      # 非步界不得抢占
      {_store_mid, actions_mid} =
        Decide.step(store_higher, @day1_0800, %{
          profile: @profile,
          running_frame_id: "f_run",
          at_step_boundary?: false
        })

      assert actions_mid == []

      # 3) apply_slot_choice 补齐最后一槽时若仍有 active_frame，只提交 :bind_slot、绝不裸发 :start_frame
      store_one_left =
        base_store()
        |> Store.commit!(:accept, :add_node, %{
          id: "t_run2",
          kind: :todo,
          what: "Active work",
          why: "duty",
          how: %{way: "stay_a_while"},
          created_at: @day1_0800
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_bind2",
          kind: :todo,
          what: "Binding work",
          why: "hobby",
          how: %{way: "stay_a_while"},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_run2", tier: 2})
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_bind2", tier: 2})
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_run2",
          node: "t_run2",
          way: "stay_a_while",
          way_version: 1,
          params: ["place", "seconds"],
          bound: %{"place" => %{"x" => 19.0, "z" => 21.0}, "seconds" => %{"seconds" => 120}},
          started_at: @day1_0800
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_run2",
          step: 0,
          updated_at: @day1_0800
        })
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_bind2",
          node: "t_bind2",
          way: "stay_a_while",
          way_version: 1,
          params: ["place", "seconds"],
          bound: %{"place" => %{"x" => 19.0, "z" => 21.0}},
          started_at: @day1_0800
        })

      dur_spec =
        store_one_left
        |> Formats.way_slots("stay_a_while", @profile)
        |> Enum.find(&(&1.slot == "seconds"))

      listing = %{
        listed: [%{key: "v1", text: "120s", args: %{"seconds" => 120}}],
        total: 1,
        note: nil,
        none_because: nil
      }

      {store_bound, slot_actions} =
        Decide.apply_slot_choice(store_one_left, "f_bind2", dur_spec, "v1", listing, @day1_0800)

      assert store_bound.frame_binding["f_bind2"].bound["seconds"] == %{"seconds" => 120}
      assert slot_actions == []
    end

    test "FH3-1: Render.mind 终态节点在 12 游戏小时内显示终态与时刻，超过 12 游戏小时后不再渲染进推送心智" do
      day1_0800 = %{day: 1, minute: 8 * 60}
      day1_0900 = %{day: 1, minute: 9 * 60}
      day1_1500 = %{day: 1, minute: 15 * 60}
      day1_2101 = %{day: 1, minute: 21 * 60 + 1}

      store =
        base_store()
        |> Store.commit!(:accept, :add_node, %{
          id: "t_old_done",
          kind: :todo,
          what: "Old completed masonry",
          why: "build",
          how: %{way: "stay_a_while"},
          created_at: day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_old_done", tier: 2})
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_old_done",
          frame_id: "f_old",
          status: :completed,
          reason: nil,
          at: day1_0900
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_recent_fail",
          kind: :todo,
          what: "Recent failed walk",
          why: "patrol",
          how: %{way: "stay_a_while"},
          created_at: day1_1500
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_recent_fail", tier: 2})
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_recent_fail",
          frame_id: "f_fail",
          status: :failed,
          reason: "no_path",
          at: day1_1500
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_open",
          kind: :todo,
          what: "Still pending task",
          why: "duty",
          how: %{way: "stay_a_while"},
          created_at: day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_open", tier: 2})

      obs = %{self: %{entity_id: 1, position: {14.0, 512.0, 17.0}}, entities: [], balances: []}

      # 1) 刚满 12 小时前（20:59，距 09:00 为 11h59m）：t_old_done 与 t_recent_fail 均应显示并附带终态时刻
      within = Render.mind(store, obs, %{day: 1, minute: 20 * 60 + 59}, profile: @profile)
      assert within =~ "t_old_done"
      assert within =~ "done at Day 1 09:00"
      assert within =~ "t_recent_fail"
      assert within =~ "failed at Day 1 15:00"
      assert within =~ "t_open"

      # 2) 超过 12 游戏小时（21:01，距 09:00 为 12h01m）：t_old_done 隐藏，t_recent_fail（6h01m）与 t_open 照常显示
      after_window = Render.mind(store, obs, day1_2101, profile: @profile)
      refute after_window =~ "t_old_done"
      assert after_window =~ "t_recent_fail"
      assert after_window =~ "t_open"
      # 底层 Store 数据照留，不因渲染过滤而丢失
      assert Map.has_key?(store.tree, "t_old_done")
    end
  end
end
