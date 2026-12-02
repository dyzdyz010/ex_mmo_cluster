# 只测试：另一角色运行时发布 prefab 用 World 单元测试的角色替身（VoxelRegion.TestSupport.Actor）。
Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule NpcServer.NpcBodyWorldTest do
  @moduledoc """
  只测试：NPC Body 第二片。真实 VoxelRegion.World（文件世界 + 属性目录）、真实 Scene / Player / P1 NIF、真实 Session.Claims。
  世界是作者写入的平地（y ≤ 63 实心）加一根两格高的石柱；NPC 的余额与世界格只经 World 的公共只读入口观察。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias NpcServer.{Abilities, Body, Life, Runtime}
  alias MmoContracts.Voxel.Codec
  alias SceneServer.Movement.{Player, Scene}
  alias VoxelRegion.{FileStore, Prefab, World}
  alias VoxelRegion.TestSupport.Actor

  @cv 0x1122_3344_5566_7788
  @npc 9101
  @stone 11
  @pillar {16, 65, 10}

  # 长期记忆的替身：同一张接口（get/3、put/4、delete/3、journal/3），存在一个具名 Agent 里，活过 Body 的重启。
  defmodule Memory do
    def start, do: Agent.start_link(fn -> %{plans: %{}, journal: []} end, name: __MODULE__)
    def get(cid, kind, key), do: Agent.get(__MODULE__, & &1.plans[{cid, kind, key}])

    def put(cid, kind, key, body),
      do: Agent.update(__MODULE__, &put_in(&1.plans[{cid, kind, key}], body))

    def delete(cid, kind, key),
      do: Agent.update(__MODULE__, &%{&1 | plans: Map.delete(&1.plans, {cid, kind, key})})

    def journal(cid, text, place),
      do: Agent.update(__MODULE__, &%{&1 | journal: [{cid, text, place} | &1.journal]})

    def recent_notes(_, _), do: []
    def search(_, _, _), do: []
    def entries, do: Agent.get(__MODULE__, &Enum.map(&1.journal, fn {_, text, _} -> text end))

    def recent(cid, limit),
      do:
        Agent.get(__MODULE__, fn state ->
          for {^cid, text, place} <- Enum.take(state.journal, limit),
              do: %{text: text, place: place, at: DateTime.from_unix!(0)}
        end)
  end

  defmodule Route do
    def route(1),
      do:
        {:ok,
         %{
           scene_ref: Process.whereis(:npc_world_scene),
           world_ref: Process.whereis(:npc_world),
           scene_epoch: 7
         }}
  end

  defmodule HeldTransfer do
    @moduledoc "只测试：源 Player 封口后暂停准备，放行后仍走正式跨 Scene 移交。"
    defdelegate route(scene_id), to: WorldServer.Movement
    defdelegate commit_transfer(old, fresh), to: WorldServer.Movement

    def prepare_transfer(old, fresh, artifact, gate) do
      send(Process.whereis(__MODULE__), {:transfer_sealed, self(), old, fresh})

      receive do
        :prepare_transfer -> WorldServer.Movement.prepare_transfer(old, fresh, artifact, gate)
      after
        4_000 -> {:error, :test_transfer_wait_timeout}
      end
    end
  end

  defmodule SightHindsight do
    @moduledoc "只测试：所见回归只读 Life 的未封存尾部，模型缓存使用本地固定响应。"
    def ensure(_, _), do: {:ok, %{}}
    def models(_), do: {:ok, %{models: %{}, metadata: %{}}}
    def status(_), do: {:ok, %{stats: %{}, usage: %{}}}
  end

  # 只测试：把每份 Observation 原样转给测试进程，验证 Body 交给 Brain 的观察本身；不发命令。
  defmodule Spy do
    @behaviour NpcServer.Brain

    def init(%{owner: owner, life: _}) do
      send(owner, {:spy_runtime, self()})
      owner
    end

    def init(%{owner: owner}), do: owner

    def handle_event({:observation, observation}, owner) do
      send(owner, {:spy_observation, observation})
      {[], owner}
    end

    def handle_event(_event, owner), do: {[], owner}
  end

  # 只测试：把 Runtime 交给 Brain 的每个 Outcome 原样转给测试进程（接缝用例按 id 收结果）；自己不发命令。
  defmodule Outcomes do
    @behaviour NpcServer.Brain
    def init(%{owner: owner}), do: owner

    def handle_event({:outcome, outcome}, owner) do
      send(owner, {:seam_outcome, outcome})
      {[], owner}
    end

    def handle_event(_event, owner), do: {[], owner}
  end

  # 只测试：正式 build 已完成后暂停技能终态，控制取消与世界提交的顺序。
  defmodule HoldBuild do
    @behaviour NpcServer.Skill
    def definition(profile), do: NpcServer.Skills.Build.definition(profile)

    def run(context, args, config) do
      result = NpcServer.Skills.Build.run(context, args, config)
      send(config.owner, {:build_committed, self(), result})

      receive do
        :finish -> result
      end
    end
  end

  defp write_world(root) do
    File.mkdir_p!(Path.join([root, FileStore.hex(@cv), "L0"]))
    cells = 66 * 66 * 66

    skins =
      <<66::32-little, 66::32-little, 66::32-little, 1::32-little, 0::32-little, 0::32-little,
        0::32-little, 0::32-little, 0::32-little>>

    # 本地索引含一圈 ring：索引 0 是世界 y−1。下层 region 世界 y 0..63 实心；上层只有 ring（世界 y 63）实心。
    lower =
      for _ <- 0..65,
          y <- 0..65,
          _ <- 0..65,
          into: <<>>,
          do: <<if(y < 65, do: @stone, else: 0)::16-little>>

    upper =
      for _ <- 0..65,
          y <- 0..65,
          _ <- 0..65,
          into: <<>>,
          do: <<if(y == 0, do: @stone, else: 0)::16-little>>

    for x <- -1..1, z <- -1..1, {y, body} <- [{0, lower}, {1, upper}] do
      File.write!(
        FileStore.path(root, @cv, 0, {x, y, z}),
        Codec.encode_payload(
          0,
          {x, y, z},
          0,
          @cv,
          <<cells::32-little, body::binary, skins::binary>>
        )
      )
    end
  end

  setup context do
    root = Path.join(System.tmp_dir!(), "npc_world_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)
    write_world(root)

    # Prefab 的结构 LOD 读取 L1–L5；同一 y<64 平地按各层尺度提供完整作者基线。
    if context[:prefab_access] do
      for level <- 1..5, y <- -1..1 do
        scale = Integer.pow(2, level)

        cells =
          for _ <- 0..65,
              ly <- 0..65,
              _ <- 0..65,
              into: <<>>,
              do: <<if((y * 64 + ly - 1) * scale < 64, do: @stone, else: 0)::16-little>>

        for x <- -1..1, z <- -1..1 do
          path = FileStore.path(root, @cv, level, {x, y, z})
          File.mkdir_p!(Path.dirname(path))
          payload = %MmoContracts.Voxel.Payload{level: level, region: {x, y, z}, cells: cells}
          File.write!(path, MmoContracts.Voxel.Payload.encode(payload, %{}, 0, @cv))
        end
      end
    end

    # 只测试：material_rows 给个别材料行补目录字段（名称、可食、配方），其余行同一份基础属性；
    # 0..23 之外的 id（如花草 32）列在 material_rows 里才进目录。
    materials =
      for id <- Enum.uniq(Enum.to_list(0..23) ++ Map.keys(context[:material_rows] || %{})),
          do:
            Map.merge(
              %{
                material_id: id,
                max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
                defense: 2.0,
                tags: [],
                responses: [%{action: "damage", multiplier: 1.0}]
              },
              Map.get(context[:material_rows] || %{}, id, %{})
            )

    catalog = Path.join(root, "properties.json")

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
          # 只测试：combat 用例给镐加人物作用（同 tool_action_test 的伤身参数）。
          |> Map.merge(
            if(context[:combat],
              do: %{body_impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: "blunt"}},
              else: %{}
            )
          )
        ],
        definitions: []
      })
    )

    world =
      start_supervised!(
        {World,
         root: root,
         name: :npc_world,
         property_catalog_path: catalog,
         prefab_catalog_path: Path.join(root, "prefabs"),
         production_materials: context[:materials] || [@stone]}
      )

    # 作者入口一次写入：地面上两格高的石柱，上面那格在 NPC 视线高度。
    {:ok, _} = World.apply_edits(world, [{{16, 64, 10}, @stone}, {@pillar, @stone}])

    # 有限样本：经服务端授权供给入口一次记账，之后只经正常玩法消费 / 退回。
    if edits = context[:edits], do: {:ok, _} = World.apply_edits(world, edits)

    if supply = context[:supply],
      do: {:ok, _} = World.material_supply(world, @npc, "npc-test-supply", supply)

    if context[:runtime_build] do
      bytes = runtime_definition()
      id = :crypto.hash(:sha256, bytes)
      File.write!(Path.join([root, "prefabs", Base.encode16(id) <> ".vxpd"]), bytes)
      :ok = World.publish_prefabs(world, Path.join(root, "prefabs"))
    end

    profile =
      Path.expand("../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    config = fn travel_min_x, travel_max_x ->
      %{
        "schema" => "voxim-m1-demo-v1",
        "l0_min" => [-1, 0, -1],
        "l0_max_exclusive" => [2, 2, 2],
        "travel_min_m" => [travel_min_x, 40.0, -60.0],
        "travel_max_exclusive_m" => [travel_max_x, 120.0, 60.0],
        "spawn_probes_m" => [[(travel_min_x + travel_max_x) / 2, 66.0, 0.0]],
        "spawn_min_y_m" => 60.0,
        "profile" => profile
      }
      # 只测试：人物战斗只在 Test-only 战斗范围内开放（同 world_server p0_body_world_test）。
      |> Map.merge(
        if(context[:combat],
          do: %{"test_combat_bounds_m" => [[-60, 40, -60], [60, 120, 60]]},
          else: %{}
        )
      )
    end

    body_store = start_supervised!({MmoTest.BodyStore, []})

    {router, scene} =
      if context[:two_scenes] do
        # 两个 authority 以 x=20 为界，同一个 World、同一条时间线；路由走正式的 WorldServer.Movement。
        anchor = System.system_time(:microsecond)

        scenes =
          for {id, {min_x, max_x}} <- [{1, {-60.0, 20.0}}, {2, {20.0, 60.0}}] do
            replica =
              start_supervised!(
                Supervisor.child_spec(
                  {VoxelRegion.Replica,
                   [authority_ref: world, l0_box: {{-1, 0, -1}, {2, 2, 2}}, name: nil]},
                  id: {:replica, id}
                )
              )

            start_supervised!(
              Supervisor.child_spec(
                {Scene,
                 [
                   scene_id: id,
                   scene_epoch: 7,
                   world_ref: replica,
                   world_api: VoxelRegion.Replica,
                   body_store: {MmoTest.BodyStore, store: body_store},
                   config: config.(min_x, max_x),
                   timeline_origin_us: anchor
                 ]},
                id: {:scene, id}
              )
            )
          end

        for scene <- scenes,
            do:
              await(
                fn -> Scene.observe(scene).initialized || nil end,
                System.monotonic_time(:millisecond) + 30_000
              )

        previous = Application.get_env(:world_server, :movement_routes)

        Application.put_env(
          :world_server,
          :movement_routes,
          Map.new(Enum.with_index(scenes, 1), fn {scene, id} ->
            {id, %{scene_ref: scene, world_ref: world, scene_epoch: 7}}
          end)
        )

        on_exit(fn ->
          if previous,
            do: Application.put_env(:world_server, :movement_routes, previous),
            else: Application.delete_env(:world_server, :movement_routes)
        end)

        :ok = WorldServer.Movement.connect_neighbours(1, 2)
        {WorldServer.Movement, scenes}
      else
        {Route,
         start_supervised!(
           {Scene,
            [
              name: :npc_world_scene,
              scene_id: 1,
              scene_epoch: 7,
              world_ref: world,
              body_store: {MmoTest.BodyStore, store: body_store},
              config: config.(-60.0, 60.0)
            ]}
         )}
      end

    {claims_router, sight_clock} =
      if context[:sight_handoff] do
        Process.register(self(), HeldTransfer)
        {HeldTransfer, start_supervised!({Agent, fn -> 0 end})}
      else
        {router, nil}
      end

    claims = start_supervised!({WorldServer.Session, route_module: claims_router})

    if context[:builder_live] || context[:wilderness_skill] ||
         context[:runtime_build] || context[:seam] || context[:frozen_llm] || context[:builder] ||
         context[:sight_handoff] || context[:sight_queued_frame],
       do: start_supervised!(%{id: Memory, start: {Memory, :start, []}})

    brain = brain(Map.put(context, :sight_clock, sight_clock))

    body =
      start_supervised!(
        {Body,
         claims: claims,
         route_module: router,
         scene_id: 1,
         cid: @npc,
         bounds: {{-60, 40, -60}, {60, 120, 60}},
         spawn: {4.0, 66.0, 10.0},
         faction: context[:faction],
         genesis: context[:genesis] == true,
         brain: brain},
        restart: :temporary
      )

    %{
      world: world,
      scene: scene,
      body: body,
      claims: claims,
      brain: brain,
      root: root,
      sight_clock: sight_clock
    }
  end

  # 真实模型接口：取自环境（仓库根目录 .env，见 .env.example）；思考强度可选。
  defp endpoint do
    %{
      url: System.fetch_env!("NPC_LLM_URL"),
      key: NpcServer.Secret.wrap(System.fetch_env!("NPC_LLM_KEY")),
      model: System.fetch_env!("NPC_LLM_MODEL")
    }
    |> Map.merge(if effort = System.get_env("NPC_LLM_EFFORT"), do: %{effort: effort}, else: %{})
  end

  # 石墙（x 8..11、z 14..17、三格高）、木屋顶、朝 −Z 的门洞、东墙一扇两格宽的窗：32 石 + 16 木 = 48 格。
  @hut_ops [
    %{"op" => "fill", "min" => [8, 64, 14], "max" => [11, 66, 17], "material" => 11},
    %{"op" => "clear", "min" => [9, 64, 15], "max" => [10, 66, 16]},
    %{"op" => "fill", "min" => [8, 67, 14], "max" => [11, 67, 17], "material" => 19},
    %{"op" => "clear", "min" => [9, 64, 14], "max" => [9, 65, 14]},
    %{"op" => "clear", "min" => [11, 65, 15], "max" => [11, 65, 16]}
  ]

  # 只测试：一个石 micro，造价由正式库存精度手算为 1。
  defp runtime_definition,
    do:
      <<"VXPD", 1::32-little, 1::32-little, 0::signed-little-32, 0::signed-little-32,
        0::signed-little-32, @stone::16-little, 0::32-little>>

  defp brain(%{runtime_build: true} = context) do
    args = %{
      "definition" => Base.encode16(:crypto.hash(:sha256, runtime_definition())),
      "anchor_micro" => [48, 512, 80],
      "orientation" => 0
    }

    steps =
      if context[:cancel_committed],
        do: [%{verb: :skill, skill: :build, args: args}],
        else: [
          %{verb: :skill, skill: :build, args: %{args | "anchor_micro" => [480, 512, 80]}},
          %{verb: :skill, skill: :build, args: args},
          %{verb: :query_balances}
        ]

    {NpcServer.Brain.Routine,
     %{
       skills: %{
         build: if(context[:cancel_committed], do: %{module: HoldBuild, owner: self()}, else: %{})
       },
       memory: Memory,
       steps: steps
     }}
  end

  defp brain(%{prefab_access: true}),
    do: {NpcServer.Brain.Routine, %{steps: [%{verb: :query_balances}]}}

  defp brain(%{builder: true}) do
    test = self()

    # 只测试：发送函数外包一层计数，每次请求报给测试进程 tools 的 JSON 字节数；请求本身照常发给真实接口。
    request = fn endpoint, body ->
      send(test, {:llm_request, byte_size(Jason.encode!(body.tools)), length(body.tools)})
      NpcServer.Http.request(endpoint, body)
    end

    {NpcServer.Brain.Llm,
     %{
       goal:
         "你在 x=4, z=10 附近的平地上。x=16, z=10 处立着一根石柱。去把它整根挖下来，" <>
           "再用挖到的材料在 z=13 这一排、x=10 到 x=11 砌一段一格高的墙。砌完以后每次都调用 wait 等 300 秒。",
       tools: %{1 => "镐：挖掘固体，射程 6 米"},
       # 与 Demo LLM NPC 同一分组（设计稿 D-3）；每轮空记忆（Agent 替身）。
       groups: [:move, :sense, :act, :build, :memory, :skill],
       memory: Memory,
       request: request,
       endpoint: endpoint()
     }}
  end

  # 能力库 T2.4：冻结应答脚本（按询问次数），use_tool 的 target 取自 input 里最近一次成功探测的 data.target。
  defp brain(%{frozen_llm: true}) do
    count = :counters.new(1, [])

    request = fn _endpoint, body ->
      :counters.add(count, 1, 1)
      outcomes = Jason.decode!(body.input)["outcomes"]

      probe =
        Enum.find(
          Enum.reverse(outcomes),
          &(&1["verb"] == "probe_toward" and &1["status"] == "done")
        )

      {name, args} =
        case :counters.get(count, 1) do
          n when n in [1, 3] -> {"probe_toward", %{direction: [1, 0, 0], tool_id: 1}}
          2 -> {"move_to", %{x: 14.0, z: 10.0, y: nil}}
          n when n in 4..7 -> {"use_tool", %{tool_id: 1, target: probe["data"]["target"]}}
          8 -> {"place", %{x: 14, y: 64, z: 12, material: @stone, tool_id: 1}}
          _ -> {"wait", %{seconds: 300}}
        end

      {:ok,
       %{
         "output" => [
           %{
             "type" => "function_call",
             "name" => name,
             "arguments" => Jason.encode!(args),
             "call_id" => "c"
           }
         ]
       }}
    end

    {NpcServer.Brain.Llm,
     %{
       goal: "冻结应答",
       tools: %{1 => "镐"},
       groups: [:move, :sense, :act, :build, :memory, :skill],
       memory: Memory,
       request: request,
       endpoint: %{model: "frozen"}
     }}
  end

  defp brain(%{seam: true}),
    do: {Outcomes, %{owner: self(), memory: Memory, skills: %{build: %{}}}}

  # 同一通用大脑只调用一次荒野技能；技能内部仍用原规划者与施工状态机。
  defp brain(%{wilderness_skill: true}) do
    test = self()

    request = fn _endpoint, body ->
      cond do
        is_map_key(body, :questions) ->
          choice =
            if Map.has_key?(body.questions.activity.criteria, "continue_task"),
              do: "continue_task",
              else: "continue_building"

          {:ok, %{"answers" => %{"activity" => %{"choice" => choice, "confidence" => 0.99}}}}

        Enum.any?(body.tools, &(&1.name == "submit_blueprint")) ->
          send(test, {:asked, :planner, Jason.decode!(body.input)})
          send(test, {:wilderness_worker, self()})

          {:ok,
           %{
             "output" => [
               %{
                 "type" => "function_call",
                 "name" => "submit_blueprint",
                 "arguments" => Jason.encode!(%{ops: @hut_ops})
               }
             ]
           }}

        true ->
          send(test, {:parent_context, Jason.decode!(body.input)})
          outcomes = Jason.decode!(body.input)["outcomes"]

          {name, args} =
            case Enum.find(outcomes, &(&1["verb"] == "wilderness")) do
              nil ->
                send(test, :wilderness_invocation)
                {"wilderness", %{goal: "Build the specified hut.", tool_id: 1}}

              outcome ->
                send(test, {:wilderness_outcome, outcome})
                {"stop", %{}}
            end

          {:ok,
           %{
             "output" => [
               %{"type" => "function_call", "name" => name, "arguments" => Jason.encode!(args)}
             ]
           }}
      end
    end

    {NpcServer.Brain.Llm,
     %{
       cid: @npc,
       goal: "Build the specified hut.",
       tools: %{1 => "pickaxe"},
       endpoint: %{model: "m"},
       # 荒野施工内部分诊用的调度 endpoint；父脑的中断检查另由 interrupt_policy 显式开启。
       scheduler: %{model: "j"},
       request: request,
       memory: Memory,
       interrupt_policy:
         {NpcServer.Jev,
          %{
            scheduler: %{model: "j"},
            request: request,
            continue_activity: "continue_task",
            activities: %{
              instructions: "Continue the task unless immediate danger requires stopping.",
              activities: %{
                "continue_task" => "The current task can continue.",
                "stop_task" => "Immediate danger requires stopping."
              }
            }
          }},
       skills: %{wilderness: %{activities: NpcServer.Builder.activity_profile()}}
     }}
  end

  # 荒野施工技能，真实模型：规划者 = .env 里的 LLM，分诊 = 真实 Jev；脚本后端调用一次技能，发送函数只在外面包一层计数。
  defp brain(%{builder_live: true}) do
    test = self()

    request = fn endpoint, body ->
      send(test, {:asked, if(is_map_key(body, :questions), do: :scheduler, else: :planner)})
      NpcServer.Http.request(endpoint, body)
    end

    goal =
      "Build a small cottage. Footprint: cells x=8..13, z=14..18 (6 by 5). The ground surface is y=63, so the lowest wall cells are y=64. " <>
        "Walls of stone (material 11), three cells high (y=64..66); a flat roof of wood (material 19) at y=67 covering the whole footprint; " <>
        "a door opening in the wall that faces -Z; at least two window openings at y=65. The inside must stay empty."

    {NpcServer.Brain.Routine,
     %{
       memory: Memory,
       request: request,
       endpoint: endpoint(),
       scheduler: %{
         url: System.fetch_env!("TYPESAFE_API_URL"),
         key: NpcServer.Secret.wrap(System.fetch_env!("TYPESAFE_API_KEY")),
         model: System.fetch_env!("TYPESAFE_MODEL")
       },
       skills: %{wilderness: %{activities: NpcServer.Builder.activity_profile()}},
       steps: [%{verb: :skill, skill: :wilderness, args: %{"goal" => goal, "tool_id" => 1}}]
     }}
  end

  # 空脑：测试进程用 Body.command/2 充当进程外 Brain。
  defp brain(%{attention_backend: true}),
    do:
      {NpcServer.Brain.Routine,
       %{
         steps: [
           %{verb: :look_at, position: {16.5, 65.5, 10.0}},
           %{verb: :get_aim},
           %{verb: :get_targets}
         ]
       }}

  defp brain(%{sight_handoff: true, sight_clock: clock}) do
    {Spy,
     %{
       owner: self(),
       memory: Memory,
       life: %{
         hindsight: SightHindsight,
         url: "http://life.test.invalid",
         poll_ms: 30,
         clock: fn -> System.system_time(:millisecond) + Agent.get(clock, & &1) end
       }
     }}
  end

  defp brain(%{idle: true}), do: {NpcServer.Brain.Routine, %{steps: []}}

  defp brain(%{hut: true}) do
    {NpcServer.Brain.Llm,
     %{
       goal:
         "你站在 x=4, z=10 附近的平地上，地面最上一层实心格是 y=63（你站在 y=64 这一层），背包里有石料（material 11）。" <>
           "盖一间小屋的墙：占地是格 x=8..11、z=14..17 这个 4×4 的方形，只砌最外一圈，墙高两格（y=64 和 y=65）；" <>
           "格 (9, 64, 14) 和 (9, 65, 14) 是门洞，不要放。屋里（x=9..10、z=15..16）保持空着。" <>
           "全部砌完并用 look 核对无误后，每次都调用 wait 等 300 秒。",
       tools: %{1 => "镐：挖掘固体、放置方块，射程 6 米"},
       endpoint: endpoint()
     }}
  end

  defp brain(%{climber: true}) do
    {NpcServer.Brain.Llm,
     %{
       goal:
         "你站在 x=4, z=10 附近的平地上，地面最上一层实心格是 y=63（所以你站在 y=64 这一层）。" <>
           "格 (20, 64, 10)、(20, 65, 10)、(20, 66, 10) 是一根三格高的石柱，背包里有石料（material 11）。" <>
           "目标：站到石柱顶上，也就是 x=20.5, z=10.5、站立格 y=67。到了以后每次都调用 wait 等 300 秒。",
       tools: %{1 => "镐：挖掘固体、放置方块，射程 6 米"},
       endpoint: endpoint()
     }}
  end

  defp brain(%{inspector: true}) do
    {NpcServer.Brain.Llm,
     %{
       goal:
         "你站在 x=4, z=10 附近的平地上，地面最上一层实心格是 y=63，背包里有一点石料（material 11）。" <>
           "在格 (6, 63, 10) 的顶面贴一件最小的面片附件；然后用 inspect 找到它，用镐对这件附件敲一下，" <>
           "再用 inspect 行里它的 target 把它拆下来。拆完以后每次都调用 wait 等 300 秒。",
       tools: %{1 => "镐：挖掘固体、贴 / 拆附件，射程 6 米"},
       endpoint: endpoint()
     }}
  end

  defp brain(%{live_llm: true}) do
    {NpcServer.Brain.Llm,
     %{
       goal:
         "你在 (4, 10) 附近。先走到 x=14, z=10。到了以后朝 +X 方向探测；如果探测到目标，就反复使用工具，" <>
           "每次使用后重新探测，直到探测不到原来那个目标为止。然后走回 x=4, z=10 并停下，之后一直停着。",
       tools: %{1 => "镐：挖掘固体，射程 6 米"},
       endpoint: endpoint()
     }}
  end

  # 决策树侧的动词调用方：作者写死的一串命令，覆盖余额、放置、探测 / 使用工具、看地形、附件、prefab、液体动词。
  defp brain(%{routine: true}) do
    hit = %{verb: :use_tool, direction: {1.0, 0.0, 0.0}, tool_id: 1, target: :probe}

    # 眼睛在上格高度：压低一点的射线穿过挖空的上格，从顶面进入石柱下格。
    down = {1 / :math.sqrt(1.09), -0.3 / :math.sqrt(1.09), 0.0}
    low = %{hit | direction: down}
    face = face()

    {NpcServer.Brain.Routine,
     %{
       steps: [
         %{verb: :query_balances},
         %{verb: :place, coord: {6, 64, 10}, material: @stone, tool_id: 1},
         %{verb: :move_to, position: {14.0, 10.0}, tolerance: 0.5},
         %{verb: :probe_toward, direction: {1.0, 0.0, 0.0}, tool_id: 1},
         hit,
         hit,
         hit,
         hit,
         %{verb: :probe_toward, direction: down, tool_id: 1},
         low,
         low,
         low,
         low,
         %{verb: :look, min: {15, 63, 9}, max: {17, 66, 11}},
         Map.put(face, :verb, :attach),
         %{verb: :inspect},
         Map.merge(face, %{verb: :detach, attachment_id: 0}),
         %{verb: :say, text: "墙砌好了"},
         %{
           verb: :prefab_place,
           definition_id: :binary.copy(<<42>>, 32),
           anchor: {15, 64, 12},
           orientation: 0
         },
         %{verb: :place, coord: @pillar, material: @stone, tool_id: 1},
         %{
           verb: :scoop,
           coord: @pillar,
           material: @stone,
           tool_id: 1,
           target: %{
             micro: {128, 520, 80},
             granularity: 0,
             incarnation: 1,
             owner: {0, 0},
             material: @stone
           }
         },
         %{verb: :look, min: {0, 0, 0}, max: {100, 100, 100}}
       ]
     }}
  end

  defp brain(_),
    do:
      {NpcServer.Brain.Patrol,
       %{route: [{4.0, 10.0}, {14.0, 10.0}], dig: %{direction: {1.0, 0.0, 0.0}, tool_id: 1}}}

  # 地面（y ≤ 63 实心）顶面上的一个 micro 面片：法线轴 Y，micro 坐标 = macro × 8。
  defp face,
    do: %{kind: 0, axis: 1, size: 1, anchor: {120, 512, 80}, material: @stone, tool_id: 1}

  defp await(fun, deadline) do
    case fun.() do
      nil ->
        assert System.monotonic_time(:millisecond) < deadline, "condition not reached"
        Process.sleep(100)
        await(fun, deadline)

      value ->
        value
    end
  end

  defp cell(world),
    do: hd(World.material_snapshot(world, [@npc], [@pillar]).probe_occupancy).material

  defp balance(world),
    do: Enum.find(World.material_balances(world, @npc), &(&1.material == @stone)).balance

  @tag :prefab_access
  @tag :runtime_build
  @tag :cancel_committed
  @tag supply: %{11 => 1}
  test "cancelling a skill preserves an already committed World transaction", %{
    world: world,
    body: body
  } do
    assert_receive {:build_committed, worker, {:ok, %{seq: birth}}}, 10_000
    monitor = Process.monitor(worker)
    Body.command(body, %{id: :cancel, verb: :cancel_skill, call: 1})

    # 技能 worker 在这一步之后可能已经自己退出（它只是把提交结果发出来）；那也要算"取消前就已经停了"，
    # 所以 `:noproc` 与 `:shutdown` 都接受。CI 负载下这条会翻成 `:noproc`（本机跑绿、CI 偶尔红），
    # 要钉的是"报终态时它已经不在跑"，下面那条 `:cancelled` 才是这次取消的语义。
    assert_receive {:DOWN, ^monitor, :process, ^worker, reason}
    assert reason in [:shutdown, :noproc]
    assert %{status: :done, data: %{call: 1}} = outcome(body, :cancel, 5_000)

    outcome =
      await(
        fn -> Enum.find(Body.observe(body).outcomes, &(&1.id == 1)) end,
        System.monotonic_time(:millisecond) + 10_000
      )

    assert %{verb: :build, status: :rejected, reason: :cancelled} = outcome
    assert 0 == balance(world)

    assert [%{refined: true, slots: [%{material: @stone, instance: [^birth, 0], count: 1}]}] =
             World.material_snapshot(world, [], [{6, 64, 10}]).probe_occupancy
  end

  @tag :prefab_access
  @tag :runtime_build
  @tag supply: %{11 => 1}
  test "Routine calls the shared build skill with real rejection, placement and exact settlement",
       %{world: world, body: body} do
    await(
      fn -> Enum.find(Body.observe(body).outcomes, &(&1.id == 3)) end,
      System.monotonic_time(:millisecond) + 10_000
    )

    outcomes = Body.observe(body).outcomes

    assert [%{verb: :build, status: :rejected, reason: :out_of_bounds}] =
             Enum.filter(outcomes, &(&1.id == 1))

    assert [%{verb: :build, status: :done, data: %{seq: birth}}] =
             Enum.filter(outcomes, &(&1.id == 2))

    assert [%{status: :done, data: %{balances: [%{material: @stone, balance: 0}]}}] =
             Enum.filter(outcomes, &(&1.id == 3))

    assert 0 == balance(world)

    assert [%{refined: true, slots: [%{material: @stone, instance: [^birth, 0], count: 1}]}] =
             World.material_snapshot(world, [], [{6, 64, 10}]).probe_occupancy
  end

  @tag :prefab_access
  @tag supply: %{11 => 1}
  test "ordinary NPC places, replaces and removes a prefab with settlement; deployment bounds still reject",
       %{world: world, body: body, root: root} do
    # 一个石 micro 格，手算造价 1；第二份定义只改变节点局部位置。
    ids =
      for x <- [0, 1] do
        bytes =
          <<"VXPD", 1::32-little, 1::32-little, x::signed-little-32, 0::signed-little-32,
            0::signed-little-32, @stone::16-little, 0::32-little>>

        id = :crypto.hash(:sha256, bytes)
        File.write!(Path.join([root, "prefabs", Base.encode16(id) <> ".vxpd"]), bytes)
        id
      end

    :ok = World.publish_prefabs(world, Path.join(root, "prefabs"))
    [first, second] = ids

    await(
      fn -> if Body.observe(body).balances != nil, do: true end,
      System.monotonic_time(:millisecond) + 10_000
    )

    command = fn id, args ->
      Body.command(body, Map.put(args, :id, id))

      await(
        fn -> Enum.find(Body.observe(body).outcomes, &(&1.id == id)) end,
        System.monotonic_time(:millisecond) + 10_000
      )
    end

    place = %{verb: :prefab_place, definition_id: first, anchor: {48, 512, 80}, orientation: 0}

    # 编辑盒越界在进 Intent 之前被拒，没有 character_intent 行，由 Body 记一行 npc_intent_rejected。
    log =
      capture_log(fn ->
        assert %{status: :rejected, reason: :out_of_bounds} =
                 command.(100, %{place | anchor: {480, 512, 80}})
      end)

    assert log =~
             ~r/npc_intent_rejected cid=#{@npc} id=\d+ kind=voxel_prefab_place_v1 reason=:out_of_bounds/

    assert 1 == balance(world)
    assert %{status: :done, data: %{seq: birth}} = command.(101, place)
    assert 0 == balance(world)

    assert [%{refined: true, slots: [%{material: @stone, instance: [^birth, 0], count: 1}]}] =
             World.material_snapshot(world, [], [{6, 64, 10}]).probe_occupancy

    assert %{status: :done, data: %{seq: replacement}} =
             command.(102, %{
               verb: :prefab_replace,
               instance_id: {birth, 0},
               definition_id: second
             })

    assert 0 == balance(world)

    assert %{status: :done} =
             command.(103, %{verb: :prefab_remove, instance_id: {replacement, 0}})

    assert 1 == balance(world)

    assert [%{material: 0, refined: false, slots: []}] =
             World.material_snapshot(world, [], [{6, 64, 10}]).probe_occupancy
  end

  test "NPC probes and mines through the player adjudication: out of range is rejected, in range harvests into its own balance",
       %{world: world, body: body} do
    assert @stone == cell(world)
    assert 0 == balance(world)

    # 出生点 x=4：石柱在 12 m 外，镐射程 6 m → 权威拒绝，原因原样回到 Body。
    first =
      await(
        fn ->
          Enum.find(Enum.reverse(Body.observe(body).outcomes), &(&1.verb == :probe_toward))
        end,
        System.monotonic_time(:millisecond) + 10_000
      )

    assert %{status: :rejected, reason: :no_target} = first

    # 走到 x≈14：同一方向探测命中石柱上格，攻击到它被挖掉。HP 100、每击 30−2=28 → 4 击。
    await(fn -> if cell(world) == 0, do: true end, System.monotonic_time(:millisecond) + 20_000)
    assert 512 == balance(world)

    hits = Enum.filter(Body.observe(body).outcomes, &(&1.verb == :use_tool))
    assert 4 == length(hits)
    assert Enum.all?(hits, &match?(%{status: :done, data: %{seq: seq}} when is_integer(seq), &1))

    # 挖完回到巡逻：位置离开 x≈14。
    await(
      fn -> if elem(Body.observe(body).position, 0) < 10.0, do: true end,
      System.monotonic_time(:millisecond) + 10_000
    )
  end

  @tag :routine
  test "NPC builds with what it mined: balance, place, look and liquid verbs all go through the player World APIs",
       %{world: world, body: body} do
    outcomes =
      await(
        fn ->
          outcomes = Body.observe(body).outcomes
          if length(outcomes) == 22, do: Enum.reverse(outcomes)
        end,
        System.monotonic_time(:millisecond) + 60_000
      )

    assert [
             balances,
             broke,
             _move,
             _probe,
             _,
             _,
             _,
             _,
             lower,
             _,
             _,
             _,
             last_hit,
             look,
             attach,
             inspect,
             detach,
             say,
             prefab,
             placed,
             scoop,
             far
           ] =
             outcomes

    # 起步背包为空：余额读得到，放置被权威以余额不足拒绝，世界没变。
    assert %{
             verb: :query_balances,
             status: :done,
             data: %{balances: [%{material: @stone, balance: 0, cost: 512}]}
           } =
             balances

    assert %{verb: :place, status: :rejected, reason: :insufficient_material} = broke

    # 各 4 击挖掉石柱上、下两格 → 1024 单位；look 看到的是挖掉之后的世界：石柱没了，地面还在。
    assert %{verb: :probe_toward, status: :done, data: %{micro: {128, _, 80}, material: @stone}} =
             lower

    assert %{verb: :use_tool, status: :done} = last_hit
    assert %{verb: :look, status: :done, data: %{probe_occupancy: cells}} = look
    assert 36 == length(cells)
    at = fn coord -> Enum.find(cells, &(&1.cell == Tuple.to_list(coord))).material end

    assert {0, 0, @stone, @stone} ==
             {at.(@pillar), at.({16, 64, 10}), at.({16, 63, 10}), at.({15, 63, 10})}

    # 附件：一个 micro 面片花 1 单位；拆除要带对那件附件的 id，错的被权威拒绝。
    assert %{verb: :attach, status: :done} = attach
    assert %{verb: :detach, status: :rejected, reason: :stale_target} = detach
    # 正式 Scene 对话已经接入：按本角色与原文核对权威接纳结果。
    assert %{
             verb: :say,
             status: :done,
             data: %{speaker_id: @npc, text: "墙砌好了", target_id: 0, turn: 1}
           } = say

    # inspect 给出那件附件的权威身份；拿它就能对附件用工具、再把它拆下来（材料退回）。
    assert %{verb: :inspect, status: :done, data: %{property_states: [thing]}} = inspect

    assert %{
             granularity: 3,
             micro: {120, 512, 80},
             material: @stone,
             incarnation: id,
             owner: {id, 1}
           } = thing

    # 所有角色都能进入 prefab 裁决；未发布的定义由 World 拒绝。
    assert %{verb: :prefab_place, status: :rejected, reason: :definition_not_found} = prefab

    # 用挖到的材料把上格放回去：世界格恢复，余额 1024 − 1 − 512，Observation 里的余额随事务刷新。
    assert %{verb: :place, status: :done, data: %{seq: seq}} = placed
    assert is_integer(seq)
    assert @stone == cell(world)
    assert 511 == balance(world)
    assert [%{material: @stone, balance: 511}] = Body.observe(body).balances

    # 测试进程充当进程外 Brain：用 inspect 到的身份打附件一下，再带对的 id 拆掉。
    Body.command(body, %{
      id: 101,
      verb: :use_tool,
      direction: {1.0, 0.0, 0.0},
      tool_id: 1,
      target: thing
    })

    Body.command(body, Map.merge(face(), %{id: 102, verb: :detach, attachment_id: id}))

    [hit, detached] =
      await(
        fn ->
          found = Enum.filter(Body.observe(body).outcomes, &(&1.id in [101, 102]))
          if length(found) == 2, do: Enum.sort_by(found, & &1.id)
        end,
        System.monotonic_time(:millisecond) + 10_000
      )

    assert %{verb: :use_tool, status: :done} = hit
    assert %{verb: :detach, status: :done} = detached
    assert 512 == balance(world)

    # 液体动词走同一个 production 入口；这个世界没有液体，权威原样拒绝。
    assert %{verb: :scoop, status: :rejected, reason: :invalid_liquid_operation} = scoop
    # 超出 512 格 / 32 m 的 look 不到 World。
    assert %{verb: :look, status: :rejected, reason: :invalid_command} = far
  end

  defp outcome(body, id, timeout) do
    await(
      fn -> Enum.find(Body.observe(body).outcomes, &(&1.id == id)) end,
      System.monotonic_time(:millisecond) + timeout
    )
  end

  defp ready(body),
    do: await(fn -> Body.observe(body).position end, System.monotonic_time(:millisecond) + 10_000)

  defp sight_builder(world) do
    builder = %{
      cid: @npc + 1,
      gate: self(),
      identity: :sight_builder,
      refresh: &Actor.tool_context/2,
      eye: {22.5, 65.5, 12.5},
      tick_us: 16_667
    }

    builder = Map.put(builder, :player, start_supervised!({Actor, builder}))
    assert {:ok, _} = World.material_supply(world, builder.cid, "sight", %{@stone => 1024})
    builder
  end

  defp place_for_sight(world, builder, observer, number, {scene, cell}) do
    assert {:ok, seq} =
             World.production_intent(world, builder, %{
               request_id: number,
               client_intent_seq: number,
               logical_scene_id: scene,
               action: 1,
               coord: cell,
               material: @stone,
               tool_id: 1
             })

    await(
      fn ->
        {:ok, %{state: %{"cursor" => cursor}}} = Life.observe(observer)
        if cursor >= seq, do: true
      end,
      System.monotonic_time(:millisecond) + 2_000
    )

    seq
  end

  @tag :idle
  @tag :attention
  test "关注接口走真实 Session 与 World：瞄准、可见性、独立焦点和离场清理", %{body: body, claims: claims, world: world} do
    ready(body)

    call = fn id, verb, args ->
      Body.command(body, Map.merge(%{id: id, verb: verb}, args))
      outcome(body, id, 10_000)
    end

    before = World.material_snapshot(world, [], []).seq
    assert %{status: :done} = call.(101, :look_at, %{position: {16.5, 65.5, 10.0}})

    assert %{
             status: :done,
             data: %{
               hit: %{kind: :world, target: target, point: {hx, hy, hz}, distance_m: distance},
               world_seq: ^before
             }
           } = call.(102, :get_aim, %{})

    assert target.material == @stone
    assert target.micro == {128, 520, 80}
    assert_in_delta hx, 16.0, 1.0e-8
    assert hy >= 65 and hy < 66
    assert_in_delta hz, 10.0, 1.0e-8
    assert distance >= 12 and distance < 13

    peers =
      for {id, x} <- [{9102, 10.0}, {9103, 20.0}] do
        b =
          start_supervised!(
            {Body,
             claims: claims,
             route_module: Route,
             scene_id: 1,
             cid: id,
             spawn: {x, 66.0, 10.0},
             brain: {NpcServer.Brain.Routine, %{steps: []}}},
            id: {:attention_peer, id},
            restart: :temporary
          )

        ready(b)
        b
      end

    entities =
      await(
        fn ->
          e = Body.observe(body).entities
          if map_size(e) == 2, do: e
        end,
        System.monotonic_time(:millisecond) + 10_000
      )

    front = %{entity_id: 9102, entity_epoch: entities[9102].entity_epoch}
    hidden = %{entity_id: 9103, entity_epoch: entities[9103].entity_epoch}
    assert %{status: :done, data: initial} = call.(103, :get_view, %{})
    assert %{status: :done} = call.(104, :select_target, %{target: hidden, group: :enemy})
    assert %{status: :done} = call.(105, :select_target, %{target: front, group: :friendly})
    assert %{data: %{direction: direction}} = call.(106, :get_view, %{})
    assert direction == initial.direction
    assert %{status: :done} = call.(107, :look_at, %{target: front})

    assert %{status: :done, data: %{hit: %{kind: :entity, target: ^front}}} =
             call.(108, :get_aim, %{})

    assert %{status: :done, data: %{entities: visible, world_seq: ^before}} =
             call.(109, :get_visible_entities, %{})

    assert Enum.map(visible, & &1.entity_id) == [9102]

    assert %{data: %{valid: true, in_view: true, visible: false}} =
             call.(110, :get_target_status, %{target: hidden})

    assert %{data: %{valid: true, in_view: true, visible: true}} =
             call.(111, :get_target_status, %{target: front})

    assert %{status: :rejected, reason: :stale_target} =
             call.(112, :select_target, %{
               target: %{front | entity_epoch: front.entity_epoch - 1},
               group: :enemy
             })

    assert %{status: :done} = call.(113, :look_at, %{position: {-10.0, 65.5, 10.0}})
    assert %{data: %{entities: []}} = call.(114, :get_visible_entities, %{})

    assert %{data: %{enemy: %{focus: ^hidden}, friendly: %{focus: ^front}}} =
             call.(115, :get_targets, %{})

    GenServer.stop(hd(peers))

    await(
      fn -> if not Map.has_key?(Body.observe(body).entities, 9102), do: true end,
      System.monotonic_time(:millisecond) + 10_000
    )

    assert %{data: %{friendly: %{members: [], focus: nil}}} = call.(116, :get_targets, %{})

    assert %{data: %{valid: false, reason: :stale_target}} =
             call.(117, :get_target_status, %{target: front})

    assert World.material_snapshot(world, [], []).seq == before
  end

  @tag :attention
  @tag :attention_backend
  test "脚本后端通过 Runtime 使用同一观察接口", %{body: body} do
    assert %{
             status: :done,
             verb: :get_aim,
             data: %{
               hit: %{kind: :world, target: %{material: @stone}},
               scene_id: 1,
               session_epoch: epoch
             }
           } = outcome(body, 2, 10_000)

    assert is_integer(epoch) and epoch > 0

    assert %{status: :done, verb: :get_targets, data: %{enemy: %{members: [], focus: nil}}} =
             outcome(body, 3, 10_000)
  end

  # 调用层（Body + 真实 World / Scene / 碰撞）：寻路经 World 的只读快照取地形，Body 沿路点送输入，权威照常裁决位置。
  # 出生在 (4, 10)；x=8 处一堵两格高、z 7..13 的墙挡在去 (12.5, 10.5) 的直线上。
  @tag :idle
  @tag edits: for(z <- 7..13, y <- 64..65, do: {{8, y, z}, 11})
  test "move_to walks around a wall the straight line runs into", %{body: body} do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {12.5, 10.5}, tolerance: 0.5})

    assert %{status: :done, data: %{within_tolerance: true, position: {x, y, z}}} =
             outcome(body, 1, 30_000)

    assert abs(x - 12.5) <= 0.5 and abs(z - 10.5) <= 0.5
    # 仍站在地面上（顶面 y=64，胶囊半高 0.9）：没有翻墙。
    assert_in_delta 64.9, y, 0.05
  end

  # move_to 的 done 要等身体停稳：之后的 ACK 不再挪动它。台阶上到三格高的平台，再走下平台东沿（x = 13 处落差 3 m）：
  # 水平进入容差时身体可能还在下落。改前 done 在首个零输入帧被处理时就发，此后眼点仍在下降，按 done 位置瞄准的
  # 探测 / 工具会从挪开的眼点出发打到别的格（2026-10-08 Demo 实跑：建设者从工地站位下到采石盒边，gather 首轮 stale_target）。
  @tag :idle
  @tag edits:
         for(
           z <- 9..11,
           {x, top} <- [{8, 64}, {9, 65}, {10, 66}, {11, 66}, {12, 66}],
           y <- 64..top,
           do: {{x, y, z}, 11}
         )
  test "move_to is done only once the body has stopped: after a drop, later ACKs no longer move it",
       %{body: body} do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {11.5, 10.5}, tolerance: 0.5})
    assert %{status: :done, data: %{within_tolerance: true}} = outcome(body, 1, 30_000)
    Body.command(body, %{id: 2, verb: :move_to, position: {14.0, 10.5}, tolerance: 0.5})

    assert %{status: :done, data: %{settled: true, position: {x, y, z}}} =
             outcome(body, 2, 30_000)

    # 落回地面（顶面 y = 64，胶囊半高 0.9）。
    assert_in_delta 64.9, y, 0.05
    tick = Body.observe(body).tick

    await(
      fn -> Body.observe(body).tick >= tick + 30 || nil end,
      System.monotonic_time(:millisecond) + 5_000
    )

    {x2, y2, z2} = Body.observe(body).position
    assert_in_delta x, x2, 0.01
    assert_in_delta y, y2, 0.01
    assert_in_delta z, z2, 0.01
  end

  # 站在花草格里（材料 32 矮草：不阻挡移动，碰撞里不存在）也能寻路，路上的花草格可以穿过。改前寻路网格只有空气算
  # 可穿过，起点格就是实心，任何目标都 no_path（2026-10-08 长跑 run03：住民出生落在矮草格、后来又走进蕨格后卡死）。
  @tag :idle
  @tag material_rows: %{32 => %{}}
  @tag edits: for(x <- 3..7, do: {{x, 64, 10}, 32})
  test "move_to starts from and walks through flora cells (they do not block movement)", %{
    body: body
  } do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {9.5, 10.5}, tolerance: 0.5})

    assert %{status: :done, data: %{within_tolerance: true, position: {x, y, _}}} =
             outcome(body, 1, 30_000)

    assert abs(x - 9.5) <= 0.5
    # 仍站在地面上（顶面 y = 64），没有被当成踩在草上。
    assert_in_delta 64.9, y, 0.05
  end

  # 一格一级的台阶上到三格高的平台；平台另一侧同一列没有别的站立层。
  @tag :idle
  @tag edits:
         for(
           z <- 9..11,
           {x, top} <- [{8, 64}, {9, 65}, {10, 66}, {11, 66}, {12, 66}],
           y <- 64..top,
           do: {{x, y, z}, 11}
         )
  test "move_to climbs one-cell stairs onto a platform and reports the authoritative height", %{
    body: body
  } do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {11.5, 10.5}, tolerance: 0.5})

    assert %{status: :done, data: %{within_tolerance: true, position: {_, y, _}}} =
             outcome(body, 1, 30_000)

    assert_in_delta 67.9, y, 0.05
  end

  # 三格高的孤柱顶上不去（step_height 1 m、不起跳）；超出取盒范围的目标不去问 World。
  @tag :idle
  @tag edits: for(y <- 64..66, do: {{20, y, 10}, 11})
  test "move_to is rejected with :no_path / :too_far instead of walking into the obstacle", %{
    body: body
  } do
    {x0, _, z0} = ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {20.5, 10.5}, tolerance: 0.5})
    assert %{status: :rejected, reason: :no_path} = outcome(body, 1, 10_000)
    Body.command(body, %{id: 2, verb: :move_to, position: {104.5, 10.5}, tolerance: 0.5})
    assert %{status: :rejected, reason: :too_far} = outcome(body, 2, 10_000)
    {x, _, z} = Body.observe(body).position
    assert abs(x - x0) < 0.5 and abs(z - z0) < 0.5
  end

  # 路是起步时那一刻的世界算的：走到一半前面被砌死，Body 不重试，回报 :stuck；Brain 再发一次 move_to 就按新世界重算。
  @tag :idle
  test "a wall raised across the planned path ends the move as :stuck; asking again plans around it",
       %{world: world, body: body} do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {30.5, 10.5}, tolerance: 0.5})

    await(
      fn -> if elem(Body.observe(body).position, 0) > 6.0, do: true end,
      System.monotonic_time(:millisecond) + 10_000
    )

    {:ok, _} = World.apply_edits(world, for(z <- 7..13, y <- 64..65, do: {{22, y, z}, 11}))

    assert %{status: :rejected, reason: :stuck} = outcome(body, 1, 20_000)
    {x, _, _} = Body.observe(body).position
    assert x < 22.0

    Body.command(body, %{id: 2, verb: :move_to, position: {30.5, 10.5}, tolerance: 0.5})
    assert %{status: :done, data: %{within_tolerance: true}} = outcome(body, 2, 30_000)
  end

  # 跨 Scene：authority 以 x=20 为界。NPC 从 Scene 1 一路走进 Scene 2，移交走玩家连接同一条 seal → prepare → commit；
  # 移动命令不中断，到了以后在新 authority 里照常做世界事务。
  @tag :idle
  @tag :two_scenes
  @tag supply: %{11 => 512}
  @tag timeout: 120_000
  test "move_to carries the NPC across the Scene boundary; it keeps walking and can build on the other side",
       %{world: world, body: body, scene: [a, b]} do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {30.5, 10.5}, tolerance: 0.5})

    assert %{status: :done, data: %{within_tolerance: true, position: {x, _, _}}} =
             outcome(body, 1, 40_000)

    assert x > 29.9

    # 单一写入者：角色只在目标 Scene 里。
    ids = fn scene -> Enum.map(Scene.observe(scene).characters, & &1.entity_id) end
    assert @npc in ids.(b) and @npc not in ids.(a)

    Body.command(body, %{id: 2, verb: :place, coord: {33, 64, 10}, material: @stone, tool_id: 1})
    assert %{status: :done} = outcome(body, 2, 10_000)
    # 溯源：NPC 放下的格记着它的 cid；旁边的天然地面无主。
    assert [%{material: @stone, placed_by: @npc}, %{material: @stone, placed_by: nil}] =
             World.material_snapshot(world, [@npc], [{33, 64, 10}, {33, 63, 10}]).probe_occupancy

    assert 0 == balance(world)

    # 再走回去：反方向同样移交。
    Body.command(body, %{id: 3, verb: :move_to, position: {10.5, 10.5}, tolerance: 0.5})
    assert %{status: :done, data: %{within_tolerance: true}} = outcome(body, 3, 40_000)
    assert @npc in ids.(a) and @npc not in ids.(b)
  end

  @tag :two_scenes
  @tag :sight_handoff
  @tag timeout: 120_000
  test "a successful Scene transfer excludes construction until the new observation segment starts",
       %{world: world, body: body, sight_clock: clock} do
    assert_receive {:spy_runtime, runtime}, 10_000
    assert_receive {:spy_observation, %{self: %{entity_id: @npc, scene_id: 1}}}, 10_000

    await(
      fn ->
        if match?({:ok, %{state: %{"cursor" => _}, cache: %{}}}, Life.observe(@npc)), do: true
      end,
      System.monotonic_time(:millisecond) + 5_000
    )

    builder = sight_builder(world)
    Body.command(body, %{id: 1, verb: :move_to, position: {30.5, 10.5}, tolerance: 0.5})
    assert_receive {:transfer_sealed, claims, %{scene_id: 1}, %{scene_id: 2}}, 30_000

    try do
      # 先让 Runtime 处理来自 Body 的移交通知，再提交这一格。放行前源已封口，目标还不能发观察。
      assert %{} = Runtime.observe(runtime)
      place_for_sight(world, builder, @npc, 1, {1, {22, 64, 12}})
    after
      send(claims, :prepare_transfer)
    end

    assert_receive {:spy_observation, %{self: %{entity_id: @npc, scene_id: 2}}}, 10_000
    observed = place_for_sight(world, builder, @npc, 2, {2, {23, 64, 12}})
    Agent.update(clock, &(&1 + 31_000))

    sight =
      await(
        fn ->
          entries = Memory.get(@npc, "life", "state")["pending"]

          case Enum.filter(
                 entries,
                 &("kind:sight" in &1["tags"] and "actor:#{builder.cid}" in &1["tags"])
               ) do
            [] -> nil
            found -> found
          end
        end,
        System.monotonic_time(:millisecond) + 2_000
      )

    assert [%{"id" => id, "text" => text}] = sight
    assert id == "sight:place:#{builder.cid}:#{observed}"
    assert text =~ "placed 1 block about"
  end

  @tag :idle
  @tag :sight_queued_frame
  test "a queued observation cannot make a position current again", %{world: world} do
    # 真实 World 与 Life，内存存储。观察输入由测试发送，挂起只控制帧排队与消费的顺序。
    offset = start_supervised!({Agent, fn -> -6_500 end})
    clock = fn -> System.system_time(:millisecond) + Agent.get(offset, & &1) end
    cid = @npc + 2
    context = %{cid: cid, scene_id: 1, router: Route}

    profile = %{
      memory: Memory,
      life: %{
        hindsight: SightHindsight,
        url: "http://life.test.invalid",
        poll_ms: 30,
        clock: clock
      }
    }

    life = start_supervised!(%{id: Life, start: {Life, :start_link, [self(), context, profile]}})

    await(
      fn ->
        if match?({:ok, %{state: %{"cursor" => _}}}, Life.observe(cid)), do: true
      end,
      System.monotonic_time(:millisecond) + 5_000
    )

    builder = sight_builder(world)

    observation = %{
      self: %{entity_id: cid, scene_id: 1, position: {20.5, 64.0, 12.5}},
      entities: []
    }

    :ok = :sys.suspend(life)

    try do
      :ok = Life.observation(life, Map.put(observation, :observed_at_ms, clock.()))
      Agent.update(offset, fn _ -> 0 end)
    after
      :ok = :sys.resume(life)
    end

    # 核对失效帧已处理后再提交施工，让事件本身保持新鲜；最后推进分组结算时间。
    assert {:ok, _} = Life.observe(cid)
    place_for_sight(world, builder, cid, 1, {1, {22, 64, 12}})
    Agent.update(offset, &(&1 + 31_000))
    :ok = Life.observation(life, observation)

    assert {:ok, %{pending_episodes: 0}} = Life.observe(cid)
  end

  # 多 NPC 成本测量（不是门槛测试）：同一个真实 Scene / World 里 1 → 8 → 24 个 NPC 同时沿各自的路线来回走（每次 move_to 都取盒寻路），
  # 记录 Scene 的 tick 耗时 / 超期 tick、World 邮箱、Body 与 Player 进程内存。断言只保证测量本身有效：所有 NPC 都在走、没有进程退出。
  @tag :npc_scale
  @tag :idle
  @tag timeout: 300_000
  test "cost of 1, 8 and 24 NPCs walking at once", %{
    world: world,
    scene: scene,
    body: first,
    claims: claims
  } do
    ready(first)

    spawn_npc = fn i ->
      z = -40.0 + i * 3.0

      {:ok, pid} =
        Body.start_link(
          claims: claims,
          route_module: Route,
          scene_id: 1,
          cid: 9200 + i,
          spawn: {-30.0, 66.0, z},
          brain: {NpcServer.Brain.Patrol, %{route: [{-30.5, z + 0.5}, {-10.5, z + 0.5}]}}
        )

      pid
    end

    measure = fn bodies, label ->
      Process.sleep(5_000)
      before = Scene.observe(scene)
      :erlang.system_flag(:scheduler_wall_time, true)
      busy0 = :erlang.statistics(:scheduler_wall_time) |> Enum.sort()
      t0 = for b <- bodies, do: Body.observe(b).position
      Process.sleep(15_000)
      after_ = Scene.observe(scene)

      moved =
        Enum.zip(t0, for(b <- bodies, do: Body.observe(b).position))
        |> Enum.count(fn {a, b} -> a != b end)

      assert Enum.all?(bodies, &Process.alive?/1)
      assert moved == length(bodies)
      busy1 = :erlang.statistics(:scheduler_wall_time) |> Enum.sort()

      {active, total} =
        Enum.zip(busy0, busy1)
        |> Enum.take(System.schedulers_online())
        |> Enum.reduce({0, 0}, fn {{_, a0, t0}, {_, a1, t1}}, {a, t} ->
          {a + a1 - a0, t + t1 - t0}
        end)

      busy = active / total

      memory = fn pids ->
        div(
          Enum.sum(for p <- pids, {:memory, m} = Process.info(p, :memory), do: m),
          max(1, length(pids)) * 1024
        )
      end

      players = for c <- after_.characters, do: c.player_pid

      IO.inspect(
        %{
          npcs: length(bodies) + 1,
          # 15 秒 = 900 个 tick；Scene 自己每 tick 的平均耗时，以及整台 VM 的调度器忙碌比例（含 Player 物理、Body、World）。
          scene_us_per_tick: div(after_.tick_us - before.tick_us, 900),
          vm_busy_percent: Float.round(100 * busy, 1),
          schedulers: System.schedulers_online(),
          scene_max_tick_us: after_.max_tick_us,
          overdue_ticks_in_15s: after_.overdue_ticks - before.overdue_ticks,
          scene_mailbox_peak: after_.mailbox_peak,
          world_mailbox: Process.info(world, :message_queue_len) |> elem(1),
          body_kb_each: memory.(bodies),
          player_kb_each: memory.(players)
        },
        label: label
      )
    end

    Body.command(first, %{id: 1, verb: :move_to, position: {30.5, 10.5}, tolerance: 0.5})
    measure.([], "npc_scale")
    more = for i <- 1..7, do: spawn_npc.(i)
    measure.(more, "npc_scale")
    more = more ++ for(i <- 8..23, do: spawn_npc.(i))
    measure.(more, "npc_scale")
  end

  @tag :wilderness_skill
  @tag materials: [11, 19]
  @tag supply: %{11 => 40 * 512, 19 => 20 * 512}
  @tag timeout: 300_000
  test "the general brain calls wilderness once and the real World contains the paid-for hut", %{
    world: world
  } do
    assert_receive {:parent_context, input}, 5_000

    assert %{"height_m" => 1.8, "radius_m" => 0.35, "walk_speed_m_s" => 8.0} =
             input["self"]["body"]

    assert input["coordinates"]["position_origin"] == "body_center"
    assert_receive :wilderness_invocation, 20_000
    assert_receive {:asked, :planner, _}, 20_000

    await(
      fn -> if Enum.any?(Memory.entries(), &(&1 =~ "Finished building: 48 blocks")), do: true end,
      System.monotonic_time(:millisecond) + 240_000
    )

    assert_receive {:wilderness_outcome, %{"status" => "done"}}, 20_000
    {:ok, expected} = NpcServer.Blueprint.cells(@hut_ops)

    found =
      for %{cell: [x, y, z], material: m} <-
            World.material_snapshot(world, [@npc], Map.keys(expected)).probe_occupancy,
          m != 0,
          into: %{},
          do: {{x, y, z}, m}

    assert found == expected
    balances = Map.new(World.material_balances(world, @npc), &{&1.material, &1.balance})
    assert {8 * 512, 4 * 512} == {balances[11], balances[19]}
    assert nil == Memory.get(@npc, "plan", "current")
    refute_received :wilderness_invocation
    refute_received {:asked, :planner, _}
  end

  @tag :wilderness_skill
  @tag materials: [11, 19]
  @tag supply: %{11 => 40 * 512, 19 => 20 * 512}
  @tag timeout: 300_000
  test "the general brain resumes its wilderness skill after Body restart by rereading the World",
       %{world: world, claims: claims, brain: brain} do
    {:ok, expected} = NpcServer.Blueprint.cells(@hut_ops)

    placed = fn ->
      Enum.count(
        World.material_snapshot(world, [@npc], Map.keys(expected)).probe_occupancy,
        &(&1.material != 0)
      )
    end

    assert_receive :wilderness_invocation, 20_000
    assert_receive {:asked, :planner, _}, 20_000
    await(fn -> if placed.() >= 10, do: true end, System.monotonic_time(:millisecond) + 120_000)
    assert_receive {:wilderness_worker, old_worker}
    old_monitor = Process.monitor(old_worker)
    stop_supervised!(Body)
    assert_receive {:DOWN, ^old_monitor, :process, ^old_worker, :shutdown}, 2_000
    assert placed.() < 48

    assert %{"ops" => @hut_ops, "goal" => "Build the specified hut."} =
             Memory.get(@npc, "plan", "current")

    {:ok, _} =
      start_supervised(
        {Body,
         claims: claims,
         route_module: Route,
         scene_id: 1,
         cid: @npc,
         spawn: {4.0, 66.0, 10.0},
         brain: brain},
        restart: :temporary
      )

    assert_receive :wilderness_invocation, 20_000

    await(
      fn -> if Enum.any?(Memory.entries(), &(&1 =~ "Finished building: 48 blocks")), do: true end,
      System.monotonic_time(:millisecond) + 240_000
    )

    assert_receive {:wilderness_outcome, %{"status" => "done"}}, 20_000
    assert placed.() == 48

    found =
      for %{cell: [x, y, z], material: material} <-
            World.material_snapshot(world, [@npc], Map.keys(expected)).probe_occupancy,
          into: %{},
          do: {{x, y, z}, material}

    assert found == expected
    balances = Map.new(World.material_balances(world, @npc), &{&1.material, &1.balance})
    assert {8 * 512, 4 * 512} == {balances[11], balances[19]}
    refute_received {:asked, :planner, _}
  end

  # —— 2026-10-06 评审修复的回归：取消结算、会话中断与 Brain 输入的接缝（真实 Session / Scene / Player / World）——

  # 冻住 World 让技能的 place 排在队里：带 settle 的 stop 必须等它落定；对照组（不带 settle 的 stop）照常完成，
  # 证明 Scene 在冻住期间仍在推进，等待来自 settle 而不是停摆。
  @tag :idle
  @tag supply: %{11 => 512}
  test "a settle stop is not done until the cancelled skill's queued World call has its result",
       %{
         world: world,
         body: body
       } do
    ready(body)
    :sys.suspend(world)

    try do
      Body.command(body, %{id: :control, verb: :stop})
      assert %{status: :done} = outcome(body, :control, 5_000)

      Body.command(body, %{
        id: {:skill, 9, 1},
        verb: :place,
        coord: {6, 64, 10},
        material: @stone,
        tool_id: 1
      })

      Body.command(body, %{id: {:skill, 9, :stop}, verb: :stop, settle: 9})

      # 权威再推进 60 tick（1 秒，远超 8 帧提前量）：零输入帧早已被处理，stop 仍须等 place。
      tick = Body.observe(body).tick

      await(
        fn -> Body.observe(body).tick >= tick + 60 || nil end,
        System.monotonic_time(:millisecond) + 5_000
      )

      refute Enum.any?(Body.observe(body).outcomes, &(&1.id == {:skill, 9, :stop}))
    after
      :sys.resume(world)
    end

    assert %{status: :done} = outcome(body, {:skill, 9, :stop}, 5_000)

    order =
      Body.observe(body).outcomes
      |> Enum.reverse()
      |> Enum.map(& &1.id)
      |> Enum.filter(&match?({:skill, 9, _}, &1))

    assert [{:skill, 9, 1}, {:skill, 9, :stop}] == order
    assert %{status: :done, data: %{seq: _}} = outcome(body, {:skill, 9, 1}, 1_000)

    assert [%{material: @stone}] =
             World.material_snapshot(world, [], [{6, 64, 10}]).probe_occupancy
  end

  # 排队中的调用遇到 Player 已结束：调用尚未进 World，如实拒绝为 session_lost；Body 不崩溃，并以新会话重新入场。
  @tag :idle
  @tag supply: %{11 => 1024}
  test "a World call queued when the session's Player ends is rejected and the Body claims again",
       %{
         world: world,
         scene: scene,
         body: body
       } do
    ready(body)
    %{player: player, identity: identity} = :sys.get_state(body)
    monitor = Process.monitor(body)
    :sys.suspend(world)

    try do
      cell = %{verb: :place, material: @stone, tool_id: 1}
      Body.command(body, Map.merge(cell, %{id: :first, coord: {6, 64, 10}}))
      Body.command(body, Map.merge(cell, %{id: :second, coord: {6, 64, 11}}))

      # 第一条已取得会话上下文、卡在冻住的 World 前；第二条排在 Body 的世界调用进程里。
      worker = :sys.get_state(body).worker

      await(
        fn ->
          {:messages, messages} = Process.info(world, :messages)
          Enum.any?(messages, &match?({:"$gen_call", {^worker, _}, _}, &1)) || nil
        end,
        System.monotonic_time(:millisecond) + 5_000
      )

      Process.exit(player, :kill)
    after
      :sys.resume(world)
    end

    assert %{status: :rejected, reason: :session_lost} = outcome(body, :second, 5_000)
    refute_received {:DOWN, ^monitor, _, _, _}

    await(
      fn ->
        Enum.find(
          Scene.observe(scene).characters,
          &(&1.entity_id == @npc and &1.identity.session_epoch > identity.session_epoch)
        )
      end,
      System.monotonic_time(:millisecond) + 10_000
    )
  end

  @tag :idle
  test "a use_tool target that is not an identity map is rejected without taking the Body down",
       %{
         body: body
       } do
    ready(body)

    Body.command(body, %{
      id: :bad,
      verb: :use_tool,
      direction: {1.0, 0.0, 0.0},
      tool_id: 1,
      target: :unknown_attachment
    })

    assert %{status: :rejected, reason: :invalid_command} = outcome(body, :bad, 5_000)
    assert Process.alive?(body)
  end

  # I1（能力库设计稿 T1.2 的 Body 侧）：线布局表达不了的取值（实例 birth −1，0x7B 是 u64）拼不出意图，
  # Body 回 invalid_command 且不崩溃。改前 Body 只查整数类型，birth −1 照样交给 World（得到 instance_not_found）。
  @tag :idle
  test "a prefab instance id the wire cannot express is an invalid command, not a World rejection",
       %{body: body} do
    ready(body)

    log =
      capture_log(fn ->
        Body.command(body, %{id: :bad_birth, verb: :prefab_remove, instance_id: {-1, 0}})
        assert %{status: :rejected, reason: :invalid_command} = outcome(body, :bad_birth, 5_000)
      end)

    assert log =~
             "npc_intent_rejected cid=#{@npc} id=:bad_birth verb=prefab_remove reason=:invalid_command"

    assert Process.alive?(body)
  end

  # I1（2026-10-07 能力库设计稿 T1.4）：NPC 的工具与玩家同经 ToolAction / authorize_tool，人物目标 g5 由此接通。
  # 改前 Body 直接调 World.tool_intent，World 没有 g5 分支，探测被拒。独立读口：目标 owner 的 hit_context / body_snapshot。
  @tag :idle
  @tag :combat
  test "an NPC probes another character (g5), the handle carries its life generation, and use_tool wounds it",
       %{body: a, claims: claims} do
    b =
      start_supervised!(
        {Body,
         claims: claims,
         route_module: Route,
         scene_id: 1,
         cid: @npc + 1,
         bounds: {{-60, 40, -60}, {60, 120, 60}},
         spawn: {6.0, 66.0, 10.0},
         brain: {NpcServer.Brain.Routine, %{steps: []}}},
        id: :npc_b,
        restart: :temporary
      )

    # 两者落地站稳（权威速度 y 为 0）后再按权威位置瞄准 B 的胶囊中心。
    landed = fn body ->
      await(
        fn ->
          with %{player: player} when player != nil <- :sys.get_state(body),
               {:ok, %{velocity: {_, vy, _}, position: {_, y, _}} = hit}
               when vy == 0.0 and y < 65.5 <-
                 SceneServer.Movement.Player.hit_context(player) do
            {player, hit}
          else
            _ -> nil
          end
        end,
        System.monotonic_time(:millisecond) + 10_000
      )
    end

    {_, %{position: pa}} = landed.(a)
    {b_player, %{position: pb, life_generation: life}} = landed.(b)
    {ex, ey, ez} = SceneServer.Movement.Player.eye_position(pa)
    {bx, by, bz} = pb
    length = :math.sqrt((bx - ex) ** 2 + (by - ey) ** 2 + (bz - ez) ** 2)
    direction = {(bx - ex) / length, (by - ey) / length, (bz - ez) / length}

    Body.command(a, %{
      id: :probe,
      verb: :probe_toward,
      direction: direction,
      tool_id: 1,
      target: %{granularity: 5, owner: {@npc + 1, 0}}
    })

    assert %{status: :done, data: handle} = outcome(a, :probe, 5_000)

    assert %{granularity: 5, owner: {target, 0}, incarnation: ^life, direction: ^direction} =
             handle

    assert target == @npc + 1
    assert %{} == SceneServer.Movement.Player.body_snapshot(b_player).body.traumas

    # 句柄原样作目标、不给方向：g5 句柄自带探测方向。
    Body.command(a, %{id: :hit, verb: :use_tool, tool_id: 1, target: handle})
    assert %{status: :done, data: receipt} = outcome(a, :hit, 5_000)

    # 动量切片 1c：1614.43 J 钝击在躯干处标定为 depth ≈ 0.2（生命 = 80）；
    # s = 0.2 / 0.98 ≈ 0.2041 → 蛋白 1 + 24s ≈ 5.90 g，愈合 30 + 1170s ≈ 268.8 s。
    assert %{source_id: @npc, target_id: ^target, target_life: ^life, life: 80, part: part} =
             receipt

    traumas = SceneServer.Movement.Player.body_snapshot(b_player).body.traumas
    assert [String.to_existing_atom(part)] == Map.keys(traumas)
    wound = traumas[String.to_existing_atom(part)]
    assert_in_delta wound.depth, 0.2, 1.0e-3
    assert_in_delta wound.protein_g, 5.9, 0.05
    assert_in_delta wound.heal_s, 268.8, 1.0
  end

  # 同一列两层：y 选层。地面层（64）直接可达；柱顶（67）不可达。
  @tag :idle
  @tag edits: for(y <- 64..66, do: {{20, y, 10}, 11})
  test "move_to with y only accepts that standing level", %{body: body} do
    ready(body)
    Body.command(body, %{id: 1, verb: :move_to, position: {19.5, 10.5}, y: 67, tolerance: 0.5})
    assert %{status: :rejected, reason: :no_path} = outcome(body, 1, 10_000)
    Body.command(body, %{id: 2, verb: :move_to, position: {19.5, 10.5}, y: 64, tolerance: 0.5})
    assert %{status: :done, data: %{within_tolerance: true}} = outcome(body, 2, 30_000)
  end

  # —— 细化格与寻路（放置阶段决策稿 §7；2026-10-08 长跑 run06 建设者两次永久卡死）——
  # 一块 micro 薄面板：8 × 8 个石 micro 立在一个宏格的一个 z 面上（1/8 米厚），这一格其余 7/8 是空气。碰撞按 micro 几何；
  # 宏格寻路网格只能把整格当作挡住，也不能站在它上面（1/8 米的面板顶站不住人）。作者入口放置（夹具，不是被测主体）。
  defp panel(world, root, anchor) do
    bytes =
      Prefab.encode(%{
        cells: for(x <- 0..7, y <- 0..7, do: {{x, y, 0}, @stone}),
        macro_cells: [],
        children: [],
        attachments: []
      })

    id = :crypto.hash(:sha256, bytes)
    File.write!(Path.join([root, "prefabs", Base.encode16(id) <> ".vxpd"]), bytes)
    :ok = World.publish_prefabs(world, Path.join(root, "prefabs"))
    {:ok, _} = World.place_prefab(world, id, anchor, 0)
  end

  # 落地站稳（地面顶 y = 64，胶囊半高 0.9）。
  defp grounded(body),
    do:
      await(
        fn ->
          case Body.observe(body).position do
            {_, y, _} = position when abs(y - 64.9) < 0.05 -> position
            _ -> nil
          end
        end,
        System.monotonic_time(:millisecond) + 10_000
      )

  # 面板立在格 (6, 64, 10) 的低 z 面，挡在出生点与目标之间。改前网格把细化格当作占满、可踩：规划上到面板格顶 (6, 65, 10)
  # 再下来，平滑后要先走到这一格的格心 (6.5, 10.5)——身体实际走进面板格里（run06 建设者的第一步，之后起点不可站）。
  # 改后细化格既不能穿过也不能站：规划的路点没有一个落在这一列，身体照常走到目标、仍在地面上。
  @tag :idle
  @tag :prefab_access
  test "the planned path goes around a refined cell (a thin panel), never onto it", %{
    world: world,
    body: body,
    root: root
  } do
    grounded(body)
    panel(world, root, {48, 512, 80})
    assert [%{refined: true}] = World.material_snapshot(world, [], [{6, 64, 10}]).probe_occupancy

    # 只测试观察：跟踪 Body 收到的寻路结果（执行进程回给它的 {:npc_path, id, 结果}），不改变 Body 的行为。
    :erlang.trace(body, true, [:receive])
    Body.command(body, %{id: :around, verb: :move_to, position: {8.5, 10.5}, tolerance: 0.5})
    assert_receive {:trace, ^body, :receive, {:npc_path, :around, {:ok, points}}}, 10_000
    :erlang.trace(body, false, [:receive])

    refute Enum.any?(points, fn {x, z} -> floor(x) == 6 and floor(z) == 10 end), inspect(points)

    assert %{status: :done, data: %{within_tolerance: true, position: {_, y, _}}} =
             outcome(body, :around, 30_000)

    assert_in_delta 64.9, y, 0.05
  end

  # 身体站在面板格空着的 7/8 里（run06 建设者卡死的状态）：面板放在脚所在这一格离身体较远的那个 z 面（身体半径 0.35、
  # 离那个面 ≥ 0.5 米，面板 0.125 米厚，不相交）。改前起点格是“占满的细化格”、落不到站立格，对任何目标 no_path；
  # 改后起点是身体的权威位置，照常出发、走到目标。
  @tag :idle
  @tag :prefab_access
  test "move_to starts from inside the refined cell the body stands in", %{
    world: world,
    body: body,
    root: root
  } do
    {x, _, z} = grounded(body)
    {cx, cz} = {floor(x), floor(z)}
    face = if z - cz < 0.5, do: cz * 8 + 7, else: cz * 8
    panel(world, root, {cx * 8, 512, face})
    assert [%{refined: true}] = World.material_snapshot(world, [], [{cx, 64, cz}]).probe_occupancy

    Body.command(body, %{id: :inside, verb: :move_to, position: {8.5, 10.5}, tolerance: 0.5})

    assert %{status: :done, data: %{within_tolerance: true, position: {_, y, _}}} =
             outcome(body, :inside, 30_000)

    assert_in_delta 64.9, y, 0.05
  end

  # —— 能力库 I2a（docs/10-active/cross-cutting/2026-10-07-character-capability-library.md T2.5–T2.10、§9.2）——
  # 期望值按本文件的夹具目录手算；有限样本只经 setup 的 material_supply 作者入口一次供给并记账。

  # 只测试：可食材料 20（一株 = place_units 64 单位）与配方产物 21（1024 石 → 8 单位）。
  @inventory_rows %{
    20 => %{display_name: "浆果", food: %{protein_g: 0.5, energy_j: 2000.0}, place_units: 64},
    21 => %{
      display_name: "石砖",
      recipe_inputs: [%{material_id: 11, units: 1024}],
      recipe_units: 8
    }
  }

  @builder %{name: "建设者", guild: %{id: 77, name: "石匠会"}, nation: nil, standings: []}

  defp request(body, id, command) do
    Body.command(body, Map.put(command, :id, id))
    outcome(body, id, 10_000)
  end

  defp units(world, material),
    do: Enum.find(World.material_balances(world, @npc), &(&1.material == material)).balance

  # 收 Spy 转来的 Observation，直到 fun 返回真值（返回该值）；超时即失败。
  defp spied(fun, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
    receive do
      {:spy_observation, observation} -> fun.(observation) || spied(fun, deadline)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> flunk("observation not reached")
    end
  end

  # T2.5：合成走与玩家背包合成同一条生产意图（0x7F action 4）。改前（I1 之前）Body 没有 craft 动词，回 invalid_command。
  @tag :idle
  @tag materials: [11, 20, 21]
  @tag material_rows: @inventory_rows
  @tag supply: %{11 => 1500, 20 => 128}
  test "craft spends the recipe inputs, credits the product and is recorded in the World craft ledger",
       %{world: world, body: body} do
    ready(body)
    assert %{} == World.material_snapshot(world, [@npc], []).craft_ledger

    assert %{verb: :craft, status: :done, data: %{seq: seq}} =
             request(body, :craft, %{verb: :craft, material: 21})

    assert is_integer(seq)
    # 石 1500 − 1024 = 476；砖 0 + 8 = 8。合成账记各材料累计净变化。
    assert {476, 8} == {units(world, 11), units(world, 21)}
    assert %{11 => -1024, 21 => 8} == World.material_snapshot(world, [@npc], []).craft_ledger

    # 余下 476 < 1024：权威按余额拒绝，原因原样回到 Body，余额与账都不变。
    assert %{status: :rejected, reason: :insufficient_material} =
             request(body, :again, %{verb: :craft, material: 21})

    assert {476, 8} == {units(world, 11), units(world, 21)}
    assert %{11 => -1024, 21 => 8} == World.material_snapshot(world, [@npc], []).craft_ledger
  end

  # T2.6：进食走生产意图 action 5，一次吃一株（夹具 place_units = 64）。本夹具世界没有 climate：只证明事务
  # （余额与进食账）；营养经本角色 Player 消费收据进身体的那一段不在覆盖范围。改前 Body 没有 eat 动词。
  @tag :idle
  @tag materials: [11, 20, 21]
  @tag material_rows: @inventory_rows
  @tag supply: %{11 => 1500, 20 => 128}
  test "eat consumes one serving into the World food ledger; a material without food is refused",
       %{world: world, body: body} do
    ready(body)

    assert %{verb: :eat, status: :done, data: %{seq: _}} =
             request(body, :eat, %{verb: :eat, material: 20})

    # 128 − 64 = 64。
    assert 64 == units(world, 20)
    assert %{20 => 64} == World.material_snapshot(world, [@npc], []).food_ledger

    assert %{status: :rejected, reason: :not_edible} =
             request(body, :stone, %{verb: :eat, material: 11})

    assert 1500 == units(world, 11)
    assert %{20 => 64} == World.material_snapshot(world, [@npc], []).food_ledger
  end

  # T2.7：拆解（0x7D action 2）按目标句柄瞄准（WorldRequest.aim/2）。NPC 站在出生点 (4, 64, 10)，眼点 (4, 65.5, 10)。
  # 作者目录两份定义：石 macro（512 单位）、石 micro（1 单位）。放三件：macro 在格 (6,64,10)；micro 在 (7,64,10)
  # （从眼点看被那个 macro 挡住）与 (6,64,8)（视线畅通）。供给 514 = 512 + 1 + 1，放完余额为 0。
  @tag :prefab_access
  @tag supply: %{11 => 514}
  test "dismantle aims at inspect handles: leaf and owned macro refund in full, an occluded leaf is stale, terrain is not a component",
       %{world: world, body: body, root: root, claims: claims} do
    [block_id, micro_id] =
      for draft <- [
            %{cells: [], macro_cells: [{{0, 0, 0}, @stone}]},
            %{cells: [{{0, 0, 0}, @stone}], macro_cells: []}
          ] do
        bytes = Prefab.encode(Map.merge(draft, %{children: [], attachments: []}))
        id = :crypto.hash(:sha256, bytes)
        File.write!(Path.join([root, "prefabs", Base.encode16(id) <> ".vxpd"]), bytes)
        id
      end

    :ok = World.publish_prefabs(world, Path.join(root, "prefabs"))
    ready(body)

    place = fn id, definition, anchor ->
      request(body, id, %{
        verb: :prefab_place,
        definition_id: definition,
        anchor: anchor,
        orientation: 0
      })
    end

    assert %{status: :done, data: %{seq: block}} = place.(:block, block_id, {48, 512, 80})
    assert %{status: :done, data: %{seq: hidden}} = place.(:hidden, micro_id, {56, 512, 80})
    assert %{status: :done, data: %{seq: open}} = place.(:open, micro_id, {48, 512, 64})
    assert 0 == balance(world)

    # inspect 的身份行：构件 g2（owner = {birth, 0}）；prefab 宏格 g0，micro = 宏格角点 = 格 × 8（设计稿 F22）。
    assert %{status: :done, data: %{property_states: rows}} =
             request(body, :inspect, %{verb: :inspect})

    row = fn g, owner -> Enum.find(rows, &(&1.granularity == g and &1.owner == owner)) end
    assert %{micro: {48, 512, 80}} = block_row = row.(0, {block, 0})
    assert %{micro: {56, 512, 80}} = hidden_row = row.(2, {hidden, 0})
    assert %{micro: {48, 512, 64}} = open_row = row.(2, {open, 0})

    dismantle = fn id, target ->
      request(body, id, %{verb: :dismantle, tool_id: 1, target: target})
    end

    # 天然地形：句柄取自权威探测（朝下打到 (5,63,10) 顶面）；不是构件，拒绝且不进 GCRA。
    assert %{status: :done, data: ground} =
             request(body, :ground, %{
               verb: :probe_toward,
               direction: {0.6, -0.8, 0.0},
               tool_id: 1
             })

    assert %{granularity: 0, owner: {0, 0}, micro: {40, 504, 80}} = ground
    assert %{status: :rejected, reason: :not_a_component} = dismantle.(:terrain, ground)

    # 叶子构件、不给方向：Body 瞄它的 micro 中心；石料没有燃料，按满燃料全额退 1 单位。
    assert %{status: :done, data: %{seq: _}} = dismantle.(:leaf, open_row)
    assert 1 == balance(world)

    # 被挡住的叶子：权威射线先命中那个 macro，身份不符，原样 stale_target（在 GCRA 之前）。
    assert %{status: :rejected, reason: :stale_target} = dismantle.(:occluded, hidden_row)

    # 镐的间隔 0.5 s（夹具 interval_seconds）：等权威推进 36 tick（0.6 s）再拆下一件。
    tick = Body.observe(body).tick

    await(
      fn -> Body.observe(body).tick >= tick + 36 || nil end,
      System.monotonic_time(:millisecond) + 5_000
    )

    # prefab 宏格（g0、owner 不是 {0,0}）：瞄宏格中心，全额退 8³ = 512 单位。
    assert %{status: :done, data: %{seq: _}} = dismantle.(:macro, block_row)
    assert 513 == balance(world)

    assert [
             %{material: 0, refined: false},
             %{material: 0, refined: false, slots: []},
             %{refined: true, slots: [%{material: @stone, instance: [^hidden, 0], count: 1}]}
           ] =
             World.material_snapshot(world, [], [{6, 64, 10}, {6, 64, 8}, {7, 64, 10}]).probe_occupancy

    # 位置未知（claim 之后、首个 ACK 之前；Body 先完成 claim 才处理邮箱）：要按眼点补方向的命令回 invalid_session，不进 Intent。
    log =
      capture_log(fn ->
        early =
          start_supervised!(
            {Body,
             claims: claims,
             route_module: Route,
             scene_id: 1,
             cid: @npc + 2,
             bounds: {{-60, 40, -60}, {60, 120, 60}},
             spawn: {8.0, 66.0, 12.0},
             brain: {NpcServer.Brain.Routine, %{steps: []}}},
            id: :early,
            restart: :temporary
          )

        Body.command(early, %{id: :early, verb: :dismantle, tool_id: 1, target: hidden_row})
        assert %{status: :rejected, reason: :invalid_session} = outcome(early, :early, 5_000)
      end)

    assert log =~
             "npc_intent_rejected cid=#{@npc + 2} id=:early verb=dismantle reason=:invalid_session"
  end

  # T2.8：目录读取。作者目录一份定义（石、木各一个 micro），另一角色运行时发布一份（一个石 macro，名称“石凳”）；
  # 单位按正式库存精度手算：micro 1、macro 8³ = 512；尺寸 = 包围盒 micro / 8。改前 Body 没有 read_catalog 动词。
  # 生产材料 = [11, 20, 21]；22（有 food）与 23（有配方）不在其中：World 进食 / 合成门回 not_edible / unknown_recipe
  # （w/production.ex:151、187），目录据此对它们给 edible / recipe = nil。
  @tag :idle
  @tag materials: [11, 20, 21]
  @tag material_rows:
         Map.merge(@inventory_rows, %{
           22 => %{
             display_name: "野果",
             food: %{protein_g: 0.25, energy_j: 1000.0},
             place_units: 64
           },
           23 => %{
             display_name: "陶片",
             recipe_inputs: [%{material_id: 11, units: 512}],
             recipe_units: 4
           }
         })
  test "read_catalog answers bills for author and runtime definitions, recent publications, materials and tools",
       %{world: world, body: body, root: root} do
    author_bytes =
      Prefab.encode(%{
        cells: [{{0, 0, 0}, @stone}, {{1, 0, 0}, 19}],
        macro_cells: [],
        children: [],
        attachments: []
      })

    author = :crypto.hash(:sha256, author_bytes)
    File.write!(Path.join([root, "prefabs", Base.encode16(author) <> ".vxpd"]), author_bytes)
    :ok = World.publish_prefabs(world, Path.join(root, "prefabs"))

    # 发布者 cid 4242 用 World 单元测试的角色替身（发布者不是被测主体）。
    publisher = %{
      cid: 4242,
      gate: self(),
      identity: :publisher,
      refresh: &Actor.tool_context/2,
      eye: {0.0, 0.0, 0.0},
      tick_us: 16_667
    }

    publisher = Map.put(publisher, :player, start_supervised!({Actor, publisher}))

    bench_bytes =
      Prefab.encode(%{
        cells: [],
        macro_cells: [{{0, 0, 0}, @stone}],
        children: [],
        attachments: []
      })

    assert {:ok, bench} = World.publish_prefab(world, publisher, bench_bytes, "石凳")
    ready(body)

    read = fn id, what, definition ->
      request(body, id, %{verb: :read_catalog, what: what, definition: definition})
    end

    assert %{
             verb: :read_catalog,
             status: :done,
             data: %{
               definition_id: ^author,
               materials: %{11 => 1, 19 => 1},
               size_m: [0.25, 0.125, 0.125]
             }
           } = read.(:author, :prefab, author)

    assert %{
             status: :done,
             data: %{definition_id: ^bench, materials: %{11 => 512}, size_m: [1.0, 1.0, 1.0]}
           } = read.(:bench, :prefab, bench)

    assert %{status: :rejected, reason: :definition_not_found} =
             read.(:unknown, :prefab, :binary.copy(<<7>>, 32))

    # 只列运行时发布（作者目录不在其中，设计稿 F21）。
    assert %{
             status: :done,
             data: %{
               prefabs: [
                 %{definition_id: ^bench, name: "石凳", publisher: 4242, materials: %{11 => 512}}
               ],
               total: 1
             }
           } = read.(:recent, :prefabs, nil)

    assert %{status: :done, data: %{materials: rows}} = read.(:materials, :materials, nil)
    assert 24 == length(rows)
    material = fn id -> Enum.find(rows, &(&1.material == id)) end

    assert %{material: 20, name: "浆果", edible: %{protein_g: 0.5, energy_j: 2000.0}, recipe: nil} ==
             material.(20)

    assert %{material: 21, name: "石砖", edible: nil, recipe: %{inputs: %{11 => 1024}, units: 8}} ==
             material.(21)

    assert %{material: 11, name: nil, edible: nil, recipe: nil} == material.(11)

    # 不在生产材料里：行照列（名字供 look 结果对照），但不宣称能吃 / 能合成；权威对它们的拒绝与此一致。
    assert %{material: 22, name: "野果", edible: nil, recipe: nil} == material.(22)
    assert %{material: 23, name: "陶片", edible: nil, recipe: nil} == material.(23)

    assert %{status: :rejected, reason: :not_edible} =
             request(body, :wild_fruit, %{verb: :eat, material: 22})

    assert %{status: :rejected, reason: :unknown_recipe} =
             request(body, :shard, %{verb: :craft, material: 23})

    assert %{
             status: :done,
             data: %{tools: [%{tool_id: 1, action: "damage", range_m: 6.0, interval_s: 0.5}]}
           } = read.(:tools, :tools, nil)

    # Body 的类型守卫：prefab 必须给 32 字节 id，其余种类不带 definition，未知种类不认。
    for {id, what, definition} <- [
          {:no_id, :prefab, nil},
          {:short, :prefab, <<1, 2>>},
          {:extra, :tools, author},
          {:bogus, :recipes, nil}
        ],
        do: assert(%{status: :rejected, reason: :invalid_command} = read.(id, what, definition))
  end

  # T2.9：名字与关系取自 EntityEnter（Scene 按观察者算：同公会 → own，code 2，来源“同属石匠会”，Voxim Docs/Factions.md §3），
  # 身体视图取自 Session.BodyState（与玩家 HUD 同一条下行）。A 是 setup 的 NPC（档案“建设者”），B 是“采石者”。
  @tag :idle
  @tag :combat
  @tag faction: @builder
  test "an NPC observes names, relations and its own body_state from the downlinks a player gets",
       %{body: a, claims: claims} do
    b =
      start_supervised!(
        {Body,
         claims: claims,
         route_module: Route,
         scene_id: 1,
         cid: @npc + 1,
         bounds: {{-60, 40, -60}, {60, 120, 60}},
         spawn: {6.0, 66.0, 10.0},
         faction: %{@builder | name: "采石者"},
         brain: {Spy, %{owner: self()}}},
        id: :npc_b,
        restart: :temporary
      )

    # 入场时权威发一份身体视图：满生命、存活（status 0）。
    assert %{life: 100, status: 0} = spied(fn o -> o.self.body_state end)

    assert %{name: "建设者", kind: 1, relation: 2, relation_source: "同属石匠会"} =
             spied(fn o -> Enum.find(o.entities, &(&1.entity_id == @npc)) end)

    assert %{name: "采石者", relation: 2, relation_source: "同属石匠会"} =
             await(
               fn -> Body.observe(a).entities[@npc + 1] end,
               System.monotonic_time(:millisecond) + 10_000
             )

    # A 打 B 一下（同 T1.4）：两者落地站稳后按权威位置瞄准 B 的胶囊中心。
    landed = fn body ->
      await(
        fn ->
          with %{player: player} when player != nil <- :sys.get_state(body),
               {:ok, %{velocity: {_, vy, _}, position: {_, y, _}} = hit}
               when vy == 0.0 and y < 65.5 <- Player.hit_context(player) do
            {player, hit}
          else
            _ -> nil
          end
        end,
        System.monotonic_time(:millisecond) + 10_000
      )
    end

    {_, %{position: pa}} = landed.(a)
    {b_player, %{position: {bx, by, bz}}} = landed.(b)
    {ex, ey, ez} = Player.eye_position(pa)
    length = :math.sqrt((bx - ex) ** 2 + (by - ey) ** 2 + (bz - ez) ** 2)
    direction = {(bx - ex) / length, (by - ey) / length, (bz - ez) / length}

    assert %{status: :done, data: handle} =
             request(a, :probe, %{
               verb: :probe_toward,
               direction: direction,
               tool_id: 1,
               target: %{granularity: 5, owner: {@npc + 1, 0}}
             })

    assert %{status: :done, data: %{life: 80, part: part}} =
             request(a, :hit, %{verb: :use_tool, tool_id: 1, target: handle})

    # 新伤口按目录 depth 0.2 取满：生命 100 × (1 − 0.2) = 80；B 的 Observation 随下行更新，名字仍在（Snapshot 只改位置）。
    wounded = spied(fn o -> match?(%{life: 80}, o.self.body_state) && o end)
    snapshot = Player.body_snapshot(b_player).body
    assert wounded.self.body_state.life == SceneServer.Body.life(snapshot)
    assert {0, :alive} == {wounded.self.body_state.status, snapshot.status}
    assert ["trauma.mechanical.#{part}"] == Enum.map(wounded.self.body_state.injuries, & &1.tag)
    assert %{name: "建设者"} = Enum.find(wounded.entities, &(&1.entity_id == @npc))
  end

  # T2.10（S1）：move_to 的 y 与脚所在格（站在 y=63 顶面上 = 64）相差超过 Perception.reach()（32）立即 too_far，
  # 执行进程不取盒、不访问 World。冻住 World 来证明：改前取盒会卡在 World 前，Outcome 到不了。恰好 32 格仍交给寻路。
  @tag :idle
  test "move_to with a y beyond reach of the feet is too_far without asking the World; exactly reach still plans",
       %{world: world, body: body} do
    ready(body)
    worker = :sys.get_state(body).worker
    :sys.suspend(world)

    try do
      for {id, y} <- [{:up, 64 + 1000}, {:down, 64 - 1000}, {:edge, 64 + 33}] do
        Body.command(body, %{id: id, verb: :move_to, position: {5.5, 10.5}, y: y, tolerance: 0.5})
        assert %{status: :rejected, reason: :too_far} = outcome(body, id, 5_000)
      end

      {:messages, messages} = Process.info(world, :messages)
      refute Enum.any?(messages, &match?({:"$gen_call", {^worker, _}, _}, &1))
    after
      :sys.resume(world)
    end

    # 边界内：照常取盒寻路，那一层是半空、没有可站的格 → no_path（来自寻路，不是 too_far）。
    Body.command(body, %{
      id: :reach,
      verb: :move_to,
      position: {5.5, 10.5},
      y: 64 + 32,
      tolerance: 0.5
    })

    assert %{status: :rejected, reason: :no_path} = outcome(body, :reach, 10_000)
  end

  # 放置阶段 M2（决策稿 2026-10-08-npc-placement-phase.md §3、§5）：创世编辑与 0x78 后门同一个 World 入口、同一语义——
  # 逐格写成给定材料（0 = 空气），不扣料、不记 placed_by。期望格逐个手写；余额读 World 公共读口，前后相等。
  @tag :idle
  @tag genesis: true
  @tag supply: %{11 => 512}
  test "genesis fill_box / set_cells write exactly the asked cells, with no placed_by and no cost",
       %{world: world, body: body} do
    ready(body)
    profile = %{genesis: true}
    owned = fn -> for b <- World.material_balances(world, @npc), do: {b.material, b.balance} end
    before = owned.()
    assert {@stone, 512} in before

    box = %{"min" => [6, 64, 12], "max" => [7, 65, 13], "material" => @stone}
    Body.command(body, Abilities.command("fill_box", box, :fill, profile))
    assert %{verb: :genesis_edit, status: :done, data: %{seq: _}} = outcome(body, :fill, 10_000)

    cells = %{"cells" => [[5, 63, 12, 0], [5, 64, 12, @stone]]}
    Body.command(body, Abilities.command("set_cells", cells, :dig, profile))
    assert %{status: :done} = outcome(body, :dig, 10_000)

    expected = %{
      {6, 64, 12} => @stone,
      {6, 64, 13} => @stone,
      {6, 65, 12} => @stone,
      {6, 65, 13} => @stone,
      {7, 64, 12} => @stone,
      {7, 64, 13} => @stone,
      {7, 65, 12} => @stone,
      {7, 65, 13} => @stone,
      # 地面格挖成空气，它上面一格写成石料。
      {5, 63, 12} => 0,
      {5, 64, 12} => @stone,
      # 盒外一圈不变：盒旁与盒顶上是空气，盒下是原地面。
      {8, 64, 12} => 0,
      {6, 66, 12} => 0,
      {6, 63, 12} => @stone
    }

    rows =
      Map.new(
        World.material_snapshot(world, [@npc], Map.keys(expected)).probe_occupancy,
        &{List.to_tuple(&1.cell), &1}
      )

    for {cell, material} <- expected,
        do:
          assert(
            %{material: ^material, refined: false, placed_by: nil} = rows[cell],
            inspect(cell)
          )

    assert before == owned.()
  end

  # 本层原因（决策稿 §3）：未授予 → not_permitted；超过 4096 格或形状不对 → invalid_command；任一格某轴离自己超过
  # Perception.reach() → too_far；编辑盒外 → out_of_bounds。都不到 World：事务序号不变。
  @tag :idle
  test "a Body started without genesis refuses genesis_edit as not_permitted", %{
    world: world,
    body: body
  } do
    ready(body)
    seq = World.material_snapshot(world, [], []).seq
    Body.command(body, %{id: :g, verb: :genesis_edit, edits: [{{6, 64, 12}, @stone}]})
    assert %{status: :rejected, reason: :not_permitted} = outcome(body, :g, 5_000)
    assert seq == World.material_snapshot(world, [], []).seq
  end

  @tag :idle
  @tag genesis: true
  test "genesis_edit is refused at the Body: too many cells, too far, outside the edit box, malformed",
       %{world: world, body: body} do
    ready(body)
    seq = World.material_snapshot(world, [], []).seq
    profile = %{genesis: true}

    # 17 × 16 × 16 = 4352 > 4096 格；各轴都在 32 m 与编辑盒 {-60,40,-60}–{60,120,60} 内。
    big = %{"min" => [0, 64, 0], "max" => [16, 79, 15], "material" => @stone}

    # 出生点 x = 4：x = 40 离自己 36 m；y = 39 离自己（胶囊中心 y ≈ 65–66）不到 27 m，但在编辑盒下沿（y ≥ 40）之外。
    cases = [
      {:big, Abilities.command("fill_box", big, :big, profile), :invalid_command},
      {:far, Abilities.command("set_cells", %{"cells" => [[40, 64, 10, @stone]]}, :far, profile),
       :too_far},
      {:out, Abilities.command("set_cells", %{"cells" => [[4, 39, 10, @stone]]}, :out, profile),
       :out_of_bounds},
      {:empty, Abilities.command("set_cells", %{"cells" => []}, :empty, profile),
       :invalid_command},
      # 目录外的材料 id（同 0x78 解码的取值约束）、非整数格（代码 Brain 直接发的命令）。
      {:material,
       Abilities.command("set_cells", %{"cells" => [[4, 64, 12, 9999]]}, :material, profile),
       :invalid_command},
      {:raw, %{id: :raw, verb: :genesis_edit, edits: [{{4.0, 64, 12}, @stone}]}, :invalid_command}
    ]

    for {id, command, reason} <- cases do
      Body.command(body, command)
      assert %{status: :rejected, reason: ^reason} = outcome(body, id, 5_000), inspect(id)
    end

    assert seq == World.material_snapshot(world, [], []).seq
  end

  # 正式生成入口（§9.2）：名字 → characters 表的 NPC 行（永久 cid）→ Orgs 档案 → claim 的 profile → 别人看到的名牌。
  # 同名再起一个：同一 cid，先起的 Body 被顶替后正常结束。数据库是 data_service 的测试库（本 VM 独占）。
  @tag :idle
  test "Body.start/2 makes the name the permanent identity and the nameplate others see",
       %{body: observer, claims: claims, scene: scene} do
    MmoTest.Database.start!()
    start_supervised!({Registry, keys: :duplicate, name: NpcServer.Names})
    start_supervised!({DynamicSupervisor, name: NpcServer.BodySupervisor, strategy: :one_for_one})
    name = "建设者#{System.unique_integer([:positive])}"

    opts = [
      claims: claims,
      route_module: Route,
      scene_id: 1,
      spawn: {6.0, 66.0, 10.0},
      brain: {NpcServer.Brain.Routine, %{steps: []}}
    ]

    assert {:ok, first} = Body.start(name, opts)
    # 独立读口：characters 表里这个名字的行。
    assert %{id: cid, kind: "npc"} =
             DataService.Repo.get_by!(DataService.Schema.Character, name: name)

    assert %{name: ^name, kind: 1} =
             await(
               fn -> Body.observe(observer).entities[cid] end,
               System.monotonic_time(:millisecond) + 10_000
             )

    monitor = Process.monitor(first)
    assert {:ok, second} = Body.start(name, opts)
    assert second != first
    assert_receive {:DOWN, ^monitor, :process, ^first, {:shutdown, :replaced}}, 5_000

    await(
      fn ->
        match?([_], for(c <- Scene.observe(scene).characters, c.entity_id == cid, do: c)) || nil
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  end

  # 能力库 T2.2 接缝：投影给 LLM 的每个条目（工具带 + build 技能的 profile），其 build 输出交给真实 Body
  # （真实 World / Scene / Player / Runtime；记忆用本文件的 Agent 替身，替身范围只到长期记忆存储），
  # Body 的类型守卫不得回 invalid_command。各条目的权威结果不在这里断言（原样来自 World，见各自的用例）。
  @tag :seam
  @tag genesis: true
  @tag supply: %{11 => 2048}
  test "every entry projected to the LLM builds a command the real Body accepts (never invalid_command)",
       %{body: body} do
    ready(body)
    profile = %{tools: %{1 => "镐"}, skills: %{build: %{}}, genesis: true}
    hex = String.duplicate("2a", 32)
    entity = %{"entity_id" => 424_242, "entity_epoch" => 1}
    blank = %{"x" => nil, "y" => nil, "z" => nil, "orientation" => nil}

    handle = fn g, micro, owner ->
      %{
        "granularity" => g,
        "micro" => micro,
        "incarnation" => 1,
        "owner" => owner,
        "material" => @stone,
        "direction" => nil
      }
    end

    pillar = handle.(0, [128, 520, 80], [0, 0])
    cell = %{"x" => 6, "y" => 64, "z" => 12, "material" => @stone, "tool_id" => 1}

    args = %{
      "move_to" => %{"x" => 6.5, "z" => 10.5, "y" => nil},
      "stop" => %{},
      # 传送回出生点：本例出生后没走开，读条 10 s 后原地落回出生柱。
      "teleport_to_spawn" => %{},
      "probe_toward" => %{"direction" => [1, 0, 0], "tool_id" => 1},
      "probe_cell" => %{"x" => 6, "y" => 64, "z" => 12, "tool_id" => 1},
      "use_tool" => %{"tool_id" => 1, "target" => pillar},
      "strike" => %{"tool_id" => 1, "target_id" => nil, "direction" => [1, 0, 0]},
      "dismantle" => %{"tool_id" => 1, "target" => pillar},
      "place" => cell,
      "scoop" => %{"tool_id" => 1, "target" => pillar},
      "pour" => cell,
      "craft" => %{"material" => @stone},
      "eat" => %{"material" => @stone},
      "attach" =>
        Map.merge(cell, %{
          "kind" => "face",
          "axis" => "y",
          "size" => 1,
          "x" => 40,
          "y" => 512,
          "z" => 80
        }),
      "detach" => %{"tool_id" => 1, "target" => handle.(3, [40, 512, 80], [1, 1])},
      "prefab" =>
        Map.merge(blank, %{
          "op" => "place",
          "definition" => hex,
          "x" => 40,
          "y" => 512,
          "z" => 120,
          "orientation" => 0,
          "instance" => nil
        }),
      # 创世（放置阶段 M2）：出生点旁、不碰其余条目用到的格。
      "fill_box" => %{"min" => [1, 64, 6], "max" => [1, 64, 6], "material" => @stone},
      "set_cells" => %{"cells" => [[2, 64, 6, @stone]]},
      "look" => %{"x0" => 3, "y0" => 63, "z0" => 9, "x1" => 5, "y1" => 65, "z1" => 11},
      "survey" => %{"x0" => 3, "z0" => 9, "x1" => 5, "z1" => 11},
      "inspect" => %{},
      "query_balances" => %{},
      "read_catalog" => %{"what" => "tools", "definition" => nil},
      "find_route" => %{"x0" => 3, "z0" => 9, "x1" => 5, "z1" => 11, "tool_id" => 1},
      "get_view" => %{},
      "look_at" => %{
        "entity_id" => nil,
        "entity_epoch" => nil,
        "x" => 10.0,
        "y" => 66.0,
        "z" => 10.0
      },
      "get_aim" => %{},
      "get_visible_entities" => %{},
      "get_target_status" => entity,
      "select_target" => Map.put(entity, "group", "enemy"),
      "remove_target" => entity,
      "get_targets" => %{},
      "set_focus" => Map.put(entity, "group", "enemy"),
      "cycle_focus" => %{"group" => "enemy", "direction" => 1},
      "remove_focus" => %{"group" => "enemy"},
      "clear_targets" => %{},
      "toggle_mark" => %{},
      "remember" => %{"key" => "seam", "text" => "接缝"},
      "recall" => %{"key" => "seam"},
      "search_memory" => %{"query" => "接缝"},
      "set_plan" => %{"text" => "接缝之后继续观察"},
      "say" => %{"text" => "我在检查周围。", "target_id" => nil, "conversation_id" => nil},
      "build" => %{"definition" => hex, "anchor_micro" => [40, 512, 120], "orientation" => 0}
    }

    names = Enum.map(Abilities.tools(profile), & &1.name)

    # 投影里的每个条目都要过一遍接缝；新增条目必须在这里补一组参数。
    assert Enum.sort(names) == Enum.sort(Map.keys(args))

    for {name, id} <- Enum.with_index(names, 1) do
      command = Abilities.command(name, Map.fetch!(args, name), id, profile)
      refute command.verb in [:invalid_tool_arguments, :unknown_tool], name
      Body.command(body, command)
      assert_receive {:seam_outcome, %{id: ^id} = outcome}, 15_000
      refute outcome.reason == :invalid_command, inspect({name, command, outcome})

      if name == "set_plan" do
        assert %{status: :done, data: %{current_plan: %{"text" => "接缝之后继续观察"}}} =
                 outcome

        assert %{"text" => "接缝之后继续观察"} = Memory.get(@npc, "intention", "current")
      end
    end
  end

  # 能力库 T2.4：真实 World + 冻结的 Responses 应答走完整条 LLM 链路。冻结脚本像模型一样只读请求 input：
  # 出生点探测（石柱 12 m 外、镐射程 6 m）→ 走到 x=14 → 探测命中石柱上格 → 把那次结果里的 target 原样抄进
  # use_tool（显式句柄，没有隐式“最近一次 probe”）× 4（HP 100、每击 30−2=28）→ 在 (14,64,12) 放回一格。
  # 余额：0 → 挖下一个宏格 +512 → 放一格 −512 = 0（夹具目录 cost 512，同上面挖掘用例的手算）。
  @tag :frozen_llm
  test "a frozen LLM answer mines with the probe's target handle and places what it mined", %{
    world: world,
    body: body
  } do
    placed = {14, 64, 12}

    material = fn coord ->
      hd(World.material_snapshot(world, [@npc], [coord]).probe_occupancy).material
    end

    await(
      fn -> if material.(placed) == @stone, do: true end,
      System.monotonic_time(:millisecond) + 40_000
    )

    assert {0, @stone, 0} == {cell(world), material.({16, 64, 10}), balance(world)}

    outcomes = Enum.reverse(Body.observe(body).outcomes)

    assert [
             %{verb: :probe_toward, status: :rejected, reason: :no_target},
             %{verb: :move_to, status: :done},
             %{verb: :probe_toward, status: :done, data: %{micro: {128, 520, 80}}}
             | rest
           ] = outcomes

    assert [:use_tool, :use_tool, :use_tool, :use_tool, :place] ==
             Enum.map(Enum.take(rest, 5), & &1.verb)

    assert Enum.all?(Enum.take(rest, 5), &match?(%{status: :done, data: %{seq: _}}, &1))
  end

  # 取走邮箱里某一类消息（不等待）。
  defp collect(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | collect(tag)]
    after
      0 -> []
    end
  end

  @tag :live_llm
  @tag :builder
  @tag timeout: 900_000
  test "a real LLM, given only a goal with coordinates, mines the pillar and builds a wall from what it mined",
       %{world: world, body: body} do
    wall = [{10, 64, 13}, {11, 64, 13}]

    materials = fn cells ->
      Enum.map(World.material_snapshot(world, [@npc], cells).probe_occupancy, & &1.material)
    end

    try do
      await(
        fn -> if materials.(wall) == [@stone, @stone], do: true end,
        System.monotonic_time(:millisecond) + 780_000
      )
    after
      IO.inspect(
        Enum.reverse(
          for o <- Body.observe(body).outcomes, do: {o.id, o.verb, o.status, o.reason}
        ),
        label: "llm_builder_outcomes",
        limit: :infinity
      )

      requests = for {:llm_request, bytes, count} <- collect(:llm_request), do: {bytes, count}

      IO.puts(
        "llm_builder_requests request_count=#{length(requests)} tools_bytes=#{inspect(Enum.map(requests, &elem(&1, 0)))} tools_count=#{inspect(Enum.uniq(Enum.map(requests, &elem(&1, 1))))}"
      )
    end

    # 墙的两格正好是石柱的两格：材料来自挖掘，背包清零，石柱不在了。
    assert [0, 0] == materials.([{16, 64, 10}, @pillar])
    assert 0 == balance(world)
  end

  # 长目标：22 格的小屋墙，远超 Outcome 历史（8 条）。通过标准只看世界：墙齐、门洞与屋内是空的、花掉的材料等于墙的格数。
  @tag :live_llm
  @tag :hut
  @tag supply: %{11 => 24 * 512}
  @tag timeout: 2_400_000
  test "a real LLM builds the walls of a small hut with a door from one goal sentence", %{
    world: world,
    body: body
  } do
    ring = for x <- 8..11, z <- 14..17, x in [8, 11] or z in [14, 17], do: {x, z}
    walls = for {x, z} <- ring, {x, z} != {9, 14}, y <- 64..65, do: {x, y, z}
    empty = [{9, 64, 14}, {9, 65, 14}] ++ for(x <- 9..10, z <- 15..16, y <- 64..65, do: {x, y, z})
    22 = length(walls)

    # 长跑要看得见：放开 info 级日志，模型的每次决策（npc_llm_decision）都进测试输出。
    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    materials = fn cells ->
      Enum.map(World.material_snapshot(world, [@npc], cells).probe_occupancy, & &1.material)
    end

    try do
      await(
        fn ->
          # 空转保险：每次询问都花额度，连续 8 条结果全是 look 就是卡住了，立即失败。
          recent = Body.observe(body).outcomes |> Enum.take(8) |> Enum.map(& &1.verb)
          refute recent == List.duplicate(:look, 8), "model is looping on look"
          if Enum.all?(materials.(walls), &(&1 == @stone)), do: true
        end,
        System.monotonic_time(:millisecond) + 2_100_000
      )
    after
      outcomes = Body.observe(body).outcomes

      IO.inspect(Enum.count(materials.(walls), &(&1 == @stone)),
        label: "llm_hut_wall_cells_of_22"
      )

      IO.inspect(Enum.reverse(for o <- outcomes, do: {o.id, o.verb, o.status, o.reason}),
        label: "llm_hut_last_outcomes",
        limit: :infinity
      )
    end

    assert Enum.all?(materials.(empty), &(&1 == 0))
    assert 24 * 512 - 22 * 512 == balance(world)
  end

  # 混合后端 + 真实模型。验收只看世界与记忆，不看模型怎么说：完工记了一笔；屋在占地内、两种材料都用上、门能走进去、
  # 至少两个窗洞、屋内是空的、屋顶盖满；花掉的材料 = 世界里多出来的格；规划者最多问 3 次。
  @tag :live_llm
  @tag :builder_live
  @tag materials: [11, 19]
  @tag supply: %{11 => 80 * 512, 19 => 40 * 512}
  @tag timeout: 1_500_000
  test "real planner and real scheduler: a cottage with roof, door and windows from one goal, in a handful of model requests",
       %{world: world} do
    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)
    box = for x <- 6..15, y <- 64..69, z <- 12..20, do: {x, y, z}

    snapshot = fn ->
      for %{cell: [x, y, z], material: m} <-
            World.material_snapshot(world, [@npc], box).probe_occupancy,
          m != 0,
          into: %{},
          do: {{x, y, z}, m}
    end

    try do
      await(
        fn ->
          if Enum.any?(Memory.entries(), &(&1 =~ "Finished building" or &1 =~ "Stopped")),
            do: true
        end,
        System.monotonic_time(:millisecond) + 1_200_000
      )
    after
      built = snapshot.()

      for y <- 67..64//-1 do
        IO.puts("y=#{y}")

        for z <- 13..19,
            do:
              IO.puts(
                "  " <>
                  Enum.map_join(7..14, "", fn x ->
                    %{11 => "#", 19 => "=", nil => "."}[built[{x, y, z}]] || "?"
                  end)
              )
      end

      IO.inspect(Memory.entries(), label: "builder_journal")
    end

    built = snapshot.()
    assert Enum.any?(Memory.entries(), &(&1 =~ "Finished building"))
    # 都在占地内；两种材料都用上。
    assert Enum.all?(Map.keys(built), fn {x, y, z} ->
             x in 8..13 and z in 14..18 and y in 64..67
           end)

    assert Enum.any?(built, &match?({_, 11}, &1)) and Enum.any?(built, &match?({_, 19}, &1))
    # 屋顶盖满；屋内（x 9..12、z 15..17、y 64..66）是空的。
    assert Enum.all?(for(x <- 8..13, z <- 14..18, do: built[{x, 67, z}]), &(&1 != nil))
    assert Enum.all?(for(x <- 9..12, y <- 64..66, z <- 15..17, do: built[{x, y, z}]), &is_nil/1)

    # 朝 −Z 的墙（z=14）上有一格宽两格高的门；y=65 的外墙上至少两个窗洞（门那一列不算）。
    doors = for x <- 9..12, built[{x, 64, 14}] == nil and built[{x, 65, 14}] == nil, do: x
    assert doors != []
    ring = for x <- 8..13, z <- 14..18, x in [8, 13] or z in [14, 18], do: {x, z}

    windows =
      for {x, z} <- ring, built[{x, 65, z}] == nil, not (z == 14 and x in doors), do: {x, z}

    assert length(windows) >= 2
    # 材料守恒。
    balances = Map.new(World.material_balances(world, @npc), &{&1.material, &1.balance})
    spent = fn material -> Enum.count(built, &match?({_, ^material}, &1)) * 512 end
    assert {80 * 512 - spent.(11), 40 * 512 - spent.(19)} == {balances[11], balances[19]}

    asked = fn who ->
      Stream.repeatedly(fn -> receive(do: ({:asked, ^who} -> true), after: (0 -> nil)) end)
      |> Enum.take_while(& &1)
      |> length()
    end

    IO.inspect(
      %{planner: asked.(:planner), scheduler: asked.(:scheduler), cells: map_size(built)},
      label: "builder_live_requests"
    )
  end

  # 建设者的核心情形：高差超过一格，寻路回报 no_path，模型得自己想到砌台阶再走上去。
  @tag :live_llm
  @tag :climber
  @tag edits: for(y <- 64..66, do: {{20, y, 10}, 11})
  @tag supply: %{11 => 8 * 512}
  @tag timeout: 900_000
  test "a real LLM told only where to stand builds its own stairs and walks up them", %{
    world: world,
    body: body
  } do
    try do
      # 权威位置：胶囊中心 = 站立格底 67 + 半高 0.9，水平在柱顶那一格内。
      await(
        fn ->
          case Body.observe(body).position do
            {x, y, z}
            when x >= 20.0 and x < 21.0 and z >= 10.0 and z < 11.0 and abs(y - 67.9) < 0.05 ->
              true

            _ ->
              nil
          end
        end,
        System.monotonic_time(:millisecond) + 780_000
      )
    after
      IO.inspect(
        Enum.reverse(
          for o <- Body.observe(body).outcomes, do: {o.id, o.verb, o.status, o.reason}
        ),
        label: "llm_climber_outcomes",
        limit: :infinity
      )
    end

    # 石柱还在（没有靠挖掉它来“到达”），花掉的石料就是世界里多出来的格数。
    assert [11, 11, 11] ==
             Enum.map(
               World.material_snapshot(world, [@npc], for(y <- 64..66, do: {20, y, 10})).probe_occupancy,
               & &1.material
             )

    spent = div(8 * 512 - balance(world), 512)
    assert spent >= 3
    IO.inspect(spent, label: "llm_climber_cells_placed")
  end

  @tag :live_llm
  @tag :inspector
  @tag supply: %{11 => 8}
  @tag timeout: 600_000
  test "a real LLM attaches a face, finds it with inspect and detaches it by the inspect row's target: world and balance checked through World",
       %{world: world, body: body} do
    attachments = fn ->
      Enum.filter(
        World.simulation_snapshot(world, [@npc], {{-1, 0, -1}, {2, 2, 2}}).property_states,
        &(&1.granularity == 3)
      )
    end

    assert [] == attachments.()
    assert 8 == balance(world)

    try do
      # 贴上：世界里恰好一件附件，在格 (6,63,10) 的顶面（micro = macro × 8，顶面 y = 64 × 8），花 1 单位。
      [thing] =
        await(
          fn -> if (rows = attachments.()) != [], do: rows end,
          System.monotonic_time(:millisecond) + 240_000
        )

      assert %{micro: {x, 512, z}, material: @stone, owner: {_, 1}} = thing
      assert x in 48..55 and z in 80..87
      assert 7 == balance(world)

      # 拆掉：附件不在了，材料全额退回。
      await(
        fn -> if attachments.() == [], do: true end,
        System.monotonic_time(:millisecond) + 300_000
      )

      assert 8 == balance(world)
    after
      IO.inspect(
        Enum.reverse(
          for o <- Body.observe(body).outcomes, do: {o.id, o.verb, o.status, o.reason}
        ),
        label: "llm_inspector_outcomes",
        limit: :infinity
      )
    end

    # 模型确实走了 inspect → 按 inspect 行的 target 对附件用工具 → 按同一句柄拆：权威确认的 Outcome 里都有。
    # （能力库 I2b 起 say 不投影给 LLM，原先“拆完说一句”的核对随之删去。）
    outcomes =
      await(
        fn ->
          o = Body.observe(body).outcomes
          if Enum.any?(o, &match?(%{verb: :detach, status: :done}, &1)), do: o
        end,
        System.monotonic_time(:millisecond) + 60_000
      )

    done = for %{status: :done, verb: verb} <- outcomes, do: verb
    assert :inspect in done and :use_tool in done and :detach in done

    IO.inspect(Enum.reverse(for o <- outcomes, do: {o.id, o.verb, o.status, o.reason}),
      label: "llm_inspector_final"
    )
  end

  @tag :live_llm
  @tag timeout: 600_000
  test "the same world driven by a real LLM from one sentence of goal: it mines the pillar and walks back",
       %{world: world, body: body} do
    try do
      await(
        fn -> if cell(world) == 0, do: true end,
        System.monotonic_time(:millisecond) + 300_000
      )

      assert 512 == balance(world)

      await(
        fn -> if elem(Body.observe(body).position, 0) < 5.0, do: true end,
        System.monotonic_time(:millisecond) + 120_000
      )
    after
      IO.inspect(
        Enum.reverse(
          for o <- Body.observe(body).outcomes, do: {o.id, o.verb, o.status, o.reason}
        ),
        label: "llm_outcomes",
        limit: :infinity
      )
    end
  end
end
