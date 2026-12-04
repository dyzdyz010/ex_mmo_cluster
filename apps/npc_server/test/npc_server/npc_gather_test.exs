Code.require_file("../support/npc_world.exs", __DIR__)

defmodule NpcServer.NpcGatherTest do
  @moduledoc """
  只测试：采石技能 `NpcServer.Skills.Gather`（角色能力函数库设计稿 T3.3、T3.4，§10 S6）。
  T3.3 是候选纯函数（手算小世界）；T3.4 在真实 World / Scene / Player / Body 上（`NpcServer.NpcWorld` 夹具），
  采石堆、邻居放的格与作者 prefab 宏格都经作者 / 正常玩法入口一次写入，余额与世界格只经 World 的公共只读入口观察。
  期望值按夹具目录手算：一格石料 cost 512 单位、4 击挖掉。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias NpcServer.{Abilities, Body}
  alias NpcServer.Skills.Gather
  alias NpcServer.NpcWorld
  alias VoxelRegion.{Prefab, World}

  @stone 11
  # VoxelRegion.Phase.liquid?/1：21 = 水。
  @water 21
  @npc 9101
  @neighbour 4242

  defp row(cell, material, opts \\ []),
    do: %{
      cell: cell,
      material: material,
      refined: Keyword.get(opts, :refined, false),
      slots: [],
      placed_by: Keyword.get(opts, :placed_by)
    }

  test "candidates keep only unplaced natural cells of the material inside the box, top layer first, nearest first" do
    rows = [
      row([2, 64, 0], @stone),
      row([0, 64, 0], @stone),
      row([1, 65, 3], @stone),
      row([3, 65, 0], @stone),
      # 排除：别人放的格、自己放的格、液体、细化格、空气、材质不符、盒外。
      row([1, 64, 0], @stone, placed_by: @neighbour),
      row([1, 64, 1], @stone, placed_by: @npc),
      row([2, 64, 1], @water),
      row([3, 64, 1], @stone, refined: true),
      row([0, 65, 0], 0),
      row([0, 64, 1], 19),
      row([5, 64, 0], @stone)
    ]

    box = %{box: {{0, 64, 0}, {3, 65, 3}}, material: @stone}

    # 站位 (1.5, -2.5)：上层 (1,65,3) 水平距离² = 0+36 = 36、(3,65,0) = 4+9 = 13；下层 (0,64,0) = 1+9 = 10、(2,64,0) = 1+9 = 10（同距按 x）。
    assert [{3, 65, 0}, {1, 65, 3}, {0, 64, 0}, {2, 64, 0}] ==
             Gather.candidates(rows, box, {1.5, -2.5})

    # 液体材料、空气不是采石对象。
    assert [] == Gather.candidates(rows, %{box | material: @water}, {0.0, 0.0})
    assert [] == Gather.candidates(rows, %{box | material: 0}, {0.0, 0.0})
  end

  # 声明范围的替身：测试进程扮演 Body（按步回 Outcome）与 World（只回工具定义），被测的是 gather 自己的判定。
  # 一击之后再探测命中变了，但这一格仍是石头（眼点挪开或别的东西挡进射线）：不能算挖掉。改前 gather 把“命中变了”
  # 当作挖掉、立即去核对余额（2026-10-08 Demo 实跑首轮：hp 56 的半截格被算作已挖，最终 exhausted）。
  test "a changed probe hit is not a mined cell: gather looks at the cell and keeps it for another stand" do
    world =
      spawn_link(fn ->
        receive do
          # `World.tool_definition/2` 经 `World.PageLoad.call/3` 包成 `{:page_request, ref, message}`。
          {:"$gen_call", from, {:page_request, _ref, {:tool_definition, 1}}} ->
            GenServer.reply(from, {:ok, %{"interval_seconds" => 0.0}})
        end
      end)

    me = self()

    context = %{
      body: me,
      call_id: 7,
      world: world,
      observation: %{self: %{entity_id: @npc, position: {0.5, 65.0, -2.5}}}
    }

    args = %{
      "box" => [[0, 64, 0], [0, 64, 0]],
      "material" => @stone,
      "units" => 512,
      "tool_id" => 1
    }

    task = Task.async(fn -> Gather.run(context, args, %{}) end)

    step = fn verb, data ->
      assert_receive {:"$gen_cast", {:command, %{id: {:skill, 7, id}, verb: ^verb} = command}},
                     2_000

      send(task.pid, {:outcome, %{id: id, verb: verb, status: :done, reason: nil, data: data}})
      command
    end

    stone = %{granularity: 0, micro: {0, 512, 0}, incarnation: 0, owner: {0, 0}, material: @stone}
    step.(:query_balances, %{balances: [%{material: @stone, balance: 0, cost: 512, seq: 0}]})
    step.(:move_to, %{position: {0.5, 64.9, -1.5}, within_tolerance: true, settled: true})
    step.(:look, %{probe_occupancy: [row([0, 64, 0], @stone)]})
    step.(:probe_toward, stone)
    step.(:use_tool, %{seq: 1})
    # 再探测命中了相邻格：身份变了。
    step.(:probe_toward, %{stone | micro: {8, 512, 0}})
    # 这一格的权威内容仍是石头 → 不算挖掉。
    assert %{min: {0, 64, 0}, max: {0, 64, 0}} =
             step.(:look, %{probe_occupancy: [row([0, 64, 0], @stone)]})

    # 留给下一个站位：去下一个站位，而不是核对余额。
    assert %{verb: :move_to} =
             step.(:move_to, %{position: {2.5, 64.9, 0.5}, within_tolerance: true, settled: true})

    Task.shutdown(task, :brutal_kill)
  end

  test "the gather tool schema is strict and lists the belt; every argument is required" do
    [tool] =
      Abilities.tools(%{groups: [:skill], tools: %{3 => "镐", 1 => "铲"}, skills: %{gather: %{}}})

    assert %{
             name: "gather",
             strict: true,
             parameters: %{
               additionalProperties: false,
               required: ["box", "material", "units", "tool_id"],
               properties: %{tool_id: %{type: "integer", enum: [1, 3]}, box: box}
             }
           } = tool

    assert %{
             type: "array",
             minItems: 2,
             maxItems: 2,
             items: %{type: "array", minItems: 3, maxItems: 3}
           } = box

    # 给模型的说明写明三种结局：盒里不够 exhausted、站到了仍够不着 out_of_reach、四周都走不到 unreachable。
    for code <- ["exhausted", "out_of_reach", "unreachable"], do: assert(tool.description =~ code)
  end

  defp gather(body, id, args) do
    Body.command(body, %{id: id, verb: :skill, skill: :gather, args: args})

    NpcWorld.await(
      fn -> Enum.find(Body.observe(body).outcomes, &(&1.id == id)) end,
      120_000
    )
  end

  # 采石盒 x 20..23、y 64..65、z 6：作者写入四格石料 (21|22, 64|65, 6)；(20,64,6) 是邻居（另一角色）花材料放下的格；
  # (23,64,6) 是作者 prefab 的宏格（只记 macro_owners，没有放置溯源）；(24,64,6) 在盒外。
  @tag timeout: 300_000
  test "gather mines only the author's natural cells: done reports the exact gain, then exhausted leaves the guarded cells" do
    macro =
      Prefab.encode(%{
        cells: [],
        macro_cells: [{{0, 0, 0}, @stone}],
        children: [],
        attachments: []
      })

    fixture = NpcWorld.start(prefab_access: true, prefabs: [macro])
    world = fixture.world
    pile = for x <- 21..22, y <- 64..65, do: {x, y, 6}
    {:ok, _} = World.apply_edits(world, Enum.map(pile ++ [{24, 64, 6}], &{&1, @stone}))
    {:ok, _} = World.place_prefab(world, :crypto.hash(:sha256, macro), {184, 512, 48}, 0)

    # 邻居经正常放置入口花自己的材料（一次性供给记账）；角色替身不是被测主体。
    {:ok, _} = World.material_supply(world, @neighbour, "gather-neighbour", %{@stone => 512})
    neighbour = NpcWorld.actor(@neighbour, {18.5, 65.5, 6.5})

    assert {:ok, _} =
             World.production_intent(world, neighbour, %{
               request_id: 1,
               client_intent_seq: 1,
               logical_scene_id: 1,
               action: 1,
               coord: {20, 64, 6},
               tool_id: 1,
               material: @stone
             })

    guarded = [{20, 64, 6}, {23, 64, 6}, {24, 64, 6}]

    assert %{
             {20, 64, 6} => %{material: @stone, placed_by: @neighbour},
             {23, 64, 6} => %{material: @stone, placed_by: nil}
           } =
             NpcWorld.cells(world, guarded)

    profile = %{steps: [], tools: %{1 => "镐"}, skills: %{gather: %{}}, memory: NpcWorld.Memory}
    %{body: body} = NpcWorld.body(fixture, {NpcServer.Brain.Routine, profile})
    NpcWorld.await(fn -> Body.observe(body).position end)
    box = [[20, 64, 6], [23, 65, 6]]

    # 两格的量：从最近的西侧站位先挖上层两格（层自上而下），核对余额后结束。
    assert %{verb: :gather, status: :done, data: %{mined: 2, gained: 1024, skipped: 0}} =
             gather(body, :two, %{
               "box" => box,
               "material" => @stone,
               "units" => 1024,
               "tool_id" => 1
             })

    assert 1024 == NpcWorld.balance(world, @npc)

    assert %{
             {21, 65, 6} => %{material: 0},
             {22, 65, 6} => %{material: 0},
             {21, 64, 6} => %{material: @stone},
             {22, 64, 6} => %{material: @stone}
           } =
             NpcWorld.cells(world, pile)

    # 要四格，盒里只剩两格天然石料：西侧被邻居的格挡住，换到南侧站位挖完；prefab 宏格探测出 owner 不是 {0,0}，不挖。
    # 步级日志要 info 级；控制台仍只打 warning 以上。
    NpcWorld.LogTap.attach()

    log =
      capture_log(fn ->
        assert %{verb: :gather, status: :rejected, reason: :exhausted} =
                 gather(body, :more, %{
                   "box" => box,
                   "material" => @stone,
                   "units" => 2048,
                   "tool_id" => 1
                 })
      end)

    # prefab 宏格记作 foreign（命中这一格但不是天然宏格，不再换面心去试），不算够不着的格。
    assert log =~ ~r/npc_gather_end entity=#{@npc} call=:more result=exhausted .* foreign=1 /

    assert 2048 == NpcWorld.balance(world, @npc)
    assert Enum.all?(Map.values(NpcWorld.cells(world, pile)), &(&1.material == 0))

    assert %{
             {20, 64, 6} => %{material: @stone, placed_by: @neighbour},
             {23, 64, 6} => %{material: @stone},
             {24, 64, 6} => %{material: @stone}
           } = NpcWorld.cells(world, guarded)

    # 参数不成立：目录里没有的工具、不是生产材料的材料、非正 units，不动手。
    for {id, args} <- [
          {:no_tool, %{"box" => box, "material" => @stone, "units" => 512, "tool_id" => 9}},
          {:not_production, %{"box" => box, "material" => 19, "units" => 512, "tool_id" => 1}},
          {:zero, %{"box" => box, "material" => @stone, "units" => 0, "tool_id" => 1}}
        ],
        do:
          assert(
            %{status: :rejected, reason: :invalid_skill_arguments} = gather(body, id, args),
            inspect(id)
          )

    assert 2048 == NpcWorld.balance(world, @npc)
  end

  # 坑底的盒（决策稿 docs/10-active/cross-cutting/2026-11-30-npc-gather-out-of-reach-decision.md V-1、V-6）：平地（y ≤ 63 实心）上
  # 作者挖出一个 5 层深的坑（x 20..23、z 6..9、y 59..63 全是空气，玩家逐格挖也能挖出同样的坑），坑底一层 y 58 的 16 格天然石料作盒。
  # 站位（Blueprint.stands/2）：mx = (20 + 23 + 1) / 2 = 22、mz = (6 + 9 + 1) / 2 = 8 →
  # (22, 4.5)、(22, 11.5)、(18.5, 8)、(25.5, 8)，各离坑边 1.5 米，都在坑沿的地面上（脚 64、眼高 65.5）。
  # 出生在 (18.5, 4.5)：按离 (18.5, 4.5) 由近到远是 (22, 4.5)、(18.5, 8)（同为 12.25，按原序）、(22, 11.5)、(25.5, 8)。
  # 射线：从南侧站位眼点 (22, 65.5, 4.5) 到最近的格心 (22.5, 58.5, 6.5)，下降 7、水平只走 2.06 米，水平走 0.43 米时
  # 就已低于地面 64（z ≈ 4.93），先命中坑沿顶层的 (22, 63, 4)。盒里任一格从任一站位都要先穿过坑沿：
  # 到坑边至少水平 1.5 米，而要下降 ≥ 6 米、水平最多约 6.4 米，经过坑边时已低于 64。命中点离眼点不到 2 米，在射程 6 米内。
  @tag timeout: 300_000
  test "a box at the bottom of a pit deeper than one layer ends out_of_reach: every stand is reached, every cell is blocked by the rim" do
    fixture = NpcWorld.start()
    world = fixture.world
    pit = for x <- 20..23, y <- 59..63, z <- 6..9, do: {x, y, z}
    box = for x <- 20..23, z <- 6..9, do: {x, 58, z}
    {:ok, _} = World.apply_edits(world, Enum.map(pit, &{&1, 0}))

    profile = %{steps: [], tools: %{1 => "镐"}, skills: %{gather: %{}}, memory: NpcWorld.Memory}

    %{body: body} =
      NpcWorld.body(fixture, {NpcServer.Brain.Routine, profile}, spawn: {18.5, 66.0, 4.5})

    assert {18.5, _, 4.5} =
             NpcWorld.await(fn ->
               with {_, y, _} = position <- Body.observe(body).position,
                    true <- abs(y - 64.9) < 0.05,
                    do: position
             end)

    # 步级日志要 info 级；控制台仍只打 warning 以上。
    NpcWorld.LogTap.attach()

    log =
      capture_log(fn ->
        # 要 4 格（4 × 512），盒里 16 格都在：料在，从站到的地方都够不着 → out_of_reach（改前收成 exhausted）。
        assert %{verb: :gather, status: :rejected, reason: :out_of_reach} =
                 gather(body, :pit, %{
                   "box" => [[20, 58, 6], [23, 58, 9]],
                   "material" => @stone,
                   "units" => 2048,
                   "tool_id" => 1
                 })
      end)

    # 余额不变、盒里的格都在。
    assert 0 == NpcWorld.balance(world, @npc)
    assert Enum.all?(Map.values(NpcWorld.cells(world, box)), &(&1.material == @stone))

    # 四个站位都到了，都站在坑沿的地面上（胶囊中心 64.9），每个站位 look 出 16 个候选。
    stands =
      Regex.scan(
        ~r/npc_gather_stand entity=#{@npc} call=:pit stand=([\d.,]+) result=reached position=[\d.]+,([\d.]+),[\d.]+ candidates=16/,
        log
      )

    assert ["22.0,4.5", "18.5,8.0", "22.0,11.5", "25.5,8.0"] == Enum.map(stands, &Enum.at(&1, 1))
    assert Enum.all?(stands, fn [_, _, y] -> abs(String.to_float(y) - 64.9) < 0.05 end)

    # 每个站位逐格试了 16 格，都是 blocked，命中的都是坑沿顶层（y 63、在坑外）的天然格。
    # 面心也被坑沿或坑里的实心邻格挡住（瞄准面心决策稿 A-5），所以判定仍取格心那一枪（face=center）。
    mines =
      Regex.scan(
        ~r/npc_mine call=:pit cell=\S+ eye=\S+ face=center aim=\S+ distance=\S+ tried=(\S+) result=([^\n]*)/,
        log
      )

    assert 64 == length(mines)

    for [line, tried, result] <- mines do
      # 眼点在坑沿上方，坑底格的 −y 面背向眼点，不在候选面里（只试朝向眼点的面）。
      refute "-y" in String.split(tried, ","), line

      assert [_, mx, my, mz] =
               Regex.run(
                 ~r/^blocked cause=hit=g0,micro=(\d+),(\d+),(\d+),owner=0,0,material=11\s*$/,
                 result
               ),
             line

      # micro / 8 = 被命中的那一格。
      [x, y, z] = Enum.map([mx, my, mz], &div(String.to_integer(&1), 8))
      assert y == 63 and not (x in 20..23 and z in 6..9), line
    end

    assert log =~
             ~r/npc_gather_end entity=#{@npc} call=:pit result=out_of_reach reached=4 mined=0 gained=0 blocked=16 foreign=0 need=4/

    # 门槛（决策稿 §七 第 2 条）：够不着的格数能补上差额才报 out_of_reach。要 16 格 = 够不着的 16 格 → out_of_reach；
    # 要 17 格时就算都够得着也不够 → exhausted。两次都没挖到，余额仍是 0。
    log =
      capture_log(fn ->
        for {id, units, reason} <- [
              {:all, 16 * 512, :out_of_reach},
              {:more, 17 * 512, :exhausted}
            ],
            do:
              assert(
                %{status: :rejected, reason: ^reason} =
                  gather(body, id, %{
                    "box" => [[20, 58, 6], [23, 58, 9]],
                    "material" => @stone,
                    "units" => units,
                    "tool_id" => 1
                  }),
                inspect(id)
              )
      end)

    assert log =~
             ~r/npc_gather_end entity=#{@npc} call=:all result=out_of_reach .* blocked=16 foreign=0 need=16/

    assert log =~
             ~r/npc_gather_end entity=#{@npc} call=:more result=exhausted .* blocked=16 foreign=0 need=17/

    assert 0 == NpcWorld.balance(world, @npc)
  end

  # 权威接受“眼点 → 可见面中心”的方向（决策稿 docs/10-active/cross-cutting/2026-11-30-npc-gather-aim-face-centers-decision.md
  # A-4、W-1；只证实前提，不经 gather）。平地（y ≤ 63 实心），出生在 (7.0, 66.0, 0.5)（出生只沿 y 找落脚点，x / z 不变），
  # 站稳后胶囊中心 64.9、眼点 (7.0, 65.5, 0.5)。目标地面格 (9, 63, 0)，格心 (9.5, 63.5, 0.5)：水平 2.5 米 > 眼高差 2.0，
  # 格心射线 (2.5, −2, 0) 走到 s = 0.75 时（x = 8.875）就降到地面 64，先命中相邻的 (8, 63, 0)。
  # 顶面心 (9.5, 64, 0.5)：射线 (2.5, −1.5, 0) 在 x < 9.5 时都高于 64，到面心才进入地面，命中 (9, 63, 0)。
  # 脚本只发原子：先站定，格心方向探测一次作对照，再沿顶面心方向探测并 use_tool 4 击（一格石料 4 击挖掉）；
  # use_tool 显式带面心方向（不带时 Body 按 aim/2 补格心方向，第一命中是 (8, 63, 0)，会回 stale_target）。
  @tag timeout: 120_000
  test "the authority accepts a direction toward a visible face centre: the top face of a ground cell is hit and mined when its centre is blocked" do
    fixture = NpcWorld.start()
    world = fixture.world
    eye = {7.0, 65.5, 0.5}

    unit = fn {x, y, z} ->
      {dx, dy, dz} = {x - elem(eye, 0), y - elem(eye, 1), z - elem(eye, 2)}
      length = :math.sqrt(dx * dx + dy * dy + dz * dz)
      {dx / length, dy / length, dz / length}
    end

    centre = unit.({9.5, 63.5, 0.5})
    top = unit.({9.5, 64.0, 0.5})
    strike = %{verb: :use_tool, tool_id: 1, direction: top, target: :probe}
    before = NpcWorld.balance(world, @npc)

    steps = [
      %{verb: :move_to, position: {7.0, 0.5}, tolerance: 0.05},
      %{verb: :probe_toward, tool_id: 1, direction: centre},
      %{verb: :probe_toward, tool_id: 1, direction: top},
      strike,
      strike,
      strike,
      strike
    ]

    %{body: body} =
      NpcWorld.body(fixture, {NpcServer.Brain.Routine, %{steps: steps}}, spawn: {7.0, 66.0, 0.5})

    outcomes =
      NpcWorld.await(
        fn ->
          outcomes = Body.observe(body).outcomes
          if Enum.any?(outcomes, &(&1.id == length(steps))), do: outcomes
        end,
        60_000
      )

    [moved, control, probe | strikes] = Enum.sort_by(outcomes, & &1.id)

    # 前提：站在出生点上、落地站稳（眼点 = 胶囊中心 + 0.6 = 65.5）。
    assert %{verb: :move_to, status: :done, data: %{position: {px, py, pz}}} = moved
    assert abs(px - 7.0) < 0.01 and abs(py - 64.9) < 0.05 and abs(pz - 0.5) < 0.01, inspect(moved)

    # 对照：格心方向先命中相邻的 (8, 63, 0)（micro = 格 × 8），这个夹具确实落在“格心被挡”的几何里。
    assert %{verb: :probe_toward, status: :done, data: %{granularity: 0, micro: {64, 504, 0}}} =
             control,
           inspect(control)

    # ① 顶面心方向命中目标格 (9, 63, 0) 的天然宏格。
    assert %{
             verb: :probe_toward,
             status: :done,
             data: %{granularity: 0, micro: {72, 504, 0}, owner: {0, 0}}
           } = probe,
           inspect(probe)

    # ② 4 击都被受理（没有 stale_target）。
    assert 4 == length(strikes)
    for strike <- strikes, do: assert(%{verb: :use_tool, status: :done} = strike, inspect(strike))

    # ③ 这一格成了空气、余额增加一格（512）。
    assert %{{9, 63, 0} => %{material: 0}} = NpcWorld.cells(world, [{9, 63, 0}])
    assert 512 == NpcWorld.balance(world, @npc) - before
  end

  # `Gather.mine/3` 格心被挡时改瞄朝向眼点的面心（决策稿 2026-11-30-npc-gather-aim-face-centers-decision.md A-2、W-2、W-3），
  # 经 `dig_cell` 技能壳调用。夹具与几何同上一条：眼点 (7.0, 65.5, 0.5)，目标 (9, 63, 0)。
  # 朝向眼点的面（眼点在该轴偏离格心 > 0.5）：y 轴 65.5 − 63.5 = 2 → +y；x 轴 7.0 − 9.5 = −2.5 → −x；z 轴 0.5 − 0.5 = 0 → 无。
  # 次序 格心 → +y → −x：格心先命中 (8, 63, 0)；+y 面心 (9.5, 64, 0.5) 命中目标，停在这里，不再试 −x
  # （−x 面心 (9, 63.5, 0.5) 的邻格 (8, 63, 0) 是实心，试了也会被挡）。
  @tag timeout: 120_000
  test "mine aims at the facing face centres after a blocked centre: dig_cell mines a ground cell through its top face" do
    fixture = NpcWorld.start()
    world = fixture.world
    profile = %{steps: [], tools: %{1 => "镐"}, skills: %{dig_cell: %{}}, memory: NpcWorld.Memory}

    %{body: body} =
      NpcWorld.body(fixture, {NpcServer.Brain.Routine, profile}, spawn: {7.0, 66.0, 0.5})

    assert {7.0, _, 0.5} =
             NpcWorld.await(fn ->
               with {_, y, _} = position <- Body.observe(body).position,
                    true <- abs(y - 64.9) < 0.05,
                    do: position
             end)

    before = NpcWorld.balance(world, @npc)
    NpcWorld.LogTap.attach()

    log =
      capture_log(fn ->
        args = %{"x" => 9, "y" => 63, "z" => 0, "tool_id" => 1}
        Body.command(body, Abilities.command("dig_cell", args, :face, profile))

        assert %{verb: :dig_cell, status: :done, data: %{cell: [9, 63, 0]}} =
                 NpcWorld.await(
                   fn -> Enum.find(Body.observe(body).outcomes, &(&1.id == :face)) end,
                   60_000
                 )
      end)

    assert %{{9, 63, 0} => %{material: 0}} = NpcWorld.cells(world, [{9, 63, 0}])
    assert 512 == NpcWorld.balance(world, @npc) - before

    # W-2：这一格经 +y 面心打到，aim / distance 是那一点。
    assert [_, aim, tried] =
             Regex.run(
               ~r/npc_mine call=\S+ cell=9,63,0 eye=\S+ face=\+y aim=(\S+) distance=\S+ tried=(\S+) result=mined/,
               log
             ),
           log

    assert aim == "9.5,64.0,0.5"

    # W-3：先格心再 +y，逐字相等（没有先试 −x，也没有试背面或不朝眼点的 z 两面）。
    assert tried == "center,+y"
  end

  # 够不够得着只由权威射线裁决：Damage.trace 量的是射线首次进入实占微格的距离（入射面），不是到格心的距离。
  # 盒 x 20..32、z 6..18（13 × 13，四个站位都离角上那格较远），盒里只有作者写入的一格 (20,64,6)。出生在南侧站位
  # (26.5, 4.5) 上（出生只沿 y 找落脚点，x / z 不变），站立时眼高 65.5：到格心 (20.5, 64.5, 6.5) 是 √(6² + 1² + 2²) ≈ 6.40 米，
  # 超过镐的射程 6 米；射线在 x = 21 的面进入这一格（t = 5.5 / 6，该点 y ≈ 64.58、z ≈ 6.33 都在格内），入射距离
  # ≈ 0.917 × 6.40 ≈ 5.87 米，在射程内。另三个站位到格心也都 ≥ 6.40 米。
  @tag timeout: 300_000
  test "a cell whose entry face is in range is mined even though its centre is beyond the tool range" do
    fixture = NpcWorld.start()
    world = fixture.world
    {:ok, _} = World.apply_edits(world, [{{20, 64, 6}, @stone}])

    profile = %{steps: [], tools: %{1 => "镐"}, skills: %{gather: %{}}, memory: NpcWorld.Memory}

    %{body: body} =
      NpcWorld.body(fixture, {NpcServer.Brain.Routine, profile}, spawn: {26.5, 66.0, 4.5})

    # 前提：落地站稳（胶囊中心 = 地面 64 + 半高 0.9，眼高 = 中心 + 0.6 = 65.5），x / z 就是出生点。
    assert {26.5, _, 4.5} =
             NpcWorld.await(fn ->
               with {_, y, _} = position <- Body.observe(body).position,
                    true <- abs(y - 64.9) < 0.05,
                    do: position
             end)

    assert %{verb: :gather, status: :done, data: %{mined: 1, gained: 512, skipped: 0}} =
             gather(body, :edge, %{
               "box" => [[20, 64, 6], [32, 64, 18]],
               "material" => @stone,
               "units" => 512,
               "tool_id" => 1
             })

    assert 512 == NpcWorld.balance(world, @npc)
    assert %{{20, 64, 6} => %{material: 0}} = NpcWorld.cells(world, [{20, 64, 6}])
  end
end
