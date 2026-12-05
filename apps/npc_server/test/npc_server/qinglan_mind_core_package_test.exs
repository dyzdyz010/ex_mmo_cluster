defmodule NpcServer.QinglanMindCorePackageTest do
  @moduledoc """
  青岚 MindCore 4 人创世拓荒登记包（`deploy/npc/qinglan/residents_mind_core.json` +
  `register_mind_core.exs`）边界契约验证：
  - 直接读取仓库内唯一事实源 JSON，校验 `party`、`genesis_supply` 与全部 4 位拓荒居民均能通过
    `Registry.brain("mind_core", _)`（含 Persona 词表、DeepSeek strict 工具表 0 违例、`genesis: true`、
    `party_say`、`roles`/`concerns`/`designs` 与 SpendBudget 接线）；
  - 校验 `Brain.MindCore.init/1` 正常构造初始 `%Store{}`、`Render.mind/4` 渲染出青岚地标、石阶设计、
    `- Party:` 花名册与紧凑创世余额摘要，且 `Store.to_map/1 |> Store.from_map/1` 冷重启无损往返；
  - 校验 `register_mind_core.exs` 语法合法并包含发料与编队步骤。
  """

  use ExUnit.Case, async: false

  alias NpcServer.Brain.MindCore
  alias NpcServer.MindCore.{Render, Store}
  alias NpcServer.Registry, as: NpcRegistry

  @package_dir Path.expand("../../../../deploy/npc/qinglan", __DIR__)
  @residents_json Path.join(@package_dir, "residents_mind_core.json")
  @register_exs Path.join(@package_dir, "register_mind_core.exs")

  @mind_core_env %{
    "TYPESAFE_API_URL" => "http://127.0.0.1:9/jev",
    "TYPESAFE_API_KEY" => "test-key",
    "TYPESAFE_MODEL" => "jev-test",
    "NPC_JEV_API" => nil,
    "NPC_JEV_THINKING" => nil,
    "NPC_REFLECT_API" => "openai",
    "NPC_REFLECT_URL" => "http://127.0.0.1:9/beta/chat/completions",
    "NPC_REFLECT_KEY" => "test-key",
    "NPC_REFLECT_MODEL" => "deepseek-chat",
    "NPC_REFLECT_EFFORT" => nil,
    "NPC_LIFE_HINDSIGHT_URL" => "http://127.0.0.1:9"
  }

  test "Qinglan MindCore 4-pioneer JSON passes Registry.brain/2, MindCore.init/1, Render.mind/4 and Store roundtrip" do
    raw = @residents_json |> File.read!() |> Jason.decode!()

    assert raw["scene_id"] == 1
    assert length(raw["residents"]) == 4
    names = Enum.map(raw["residents"], & &1["name"])
    assert names == ["石砚", "岳衡", "柳莺", "林眺"]

    assert %{
             "slug" => "qinglan_pioneers",
             "name" => "青岚拓荒队",
             "leader" => leader_name
           } = raw["party"]

    assert leader_name in names

    assert %{
             "supply_id" => supply_id,
             "units_per_material" => units,
             "include_phase" => false
           } = raw["genesis_supply"]

    assert is_binary(supply_id) and supply_id != ""
    assert is_integer(units) and units >= 1_000_000_000_000

    assert [
             %{
               "id" => "324e53ee00459b0c78a9383f9161e0574512244c5c5506a4391972668adbf6dc",
               "name" => "stone steps"
             }
           ] = raw["designs"]

    party_obs = %{
      id: 1,
      name: raw["party"]["name"],
      leader_cid: 103,
      members:
        Enum.with_index(names, 101)
        |> Enum.map(fn {n, cid} ->
          %{cid: cid, name: n, kind: 1, role: if(n == leader_name, do: :leader, else: :member)}
        end)
    }

    abundant_balances =
      for mat <- 1..20, do: %{material: mat, balance: units, cost: 16_777_216}

    with_env(@mind_core_env, fn ->
      for resident <- raw["residents"] do
        assert [x, y, z] = resident["spawn"]
        assert is_number(x) and is_number(y) and is_number(z)

        params = %{
          "who" => resident["who"],
          "persona" => resident["persona"],
          "known" => raw["known"],
          "designs" => raw["designs"],
          "roles" => Map.get(resident, "roles", []),
          "concerns" => Map.get(resident, "concerns", []),
          "genesis" => Map.get(resident, "genesis", false),
          "tools" => Map.get(resident, "tools", raw["tools"]),
          "groups" => Map.get(resident, "groups", raw["groups"]),
          "skills" => Map.get(resident, "skills", raw["skills"])
        }

        assert {MindCore, profile} = NpcRegistry.brain("mind_core", params)
        assert profile.check_spend == true
        assert profile.hindsight == %{url: "http://127.0.0.1:9"}
        assert length(profile.designs) == 1
        assert profile.genesis == Map.get(resident, "genesis", false)

        state = MindCore.init(Map.put(profile, :memory_store, nil))
        assert state.store.boot.known =~ "(-5, 516, 24)"
        assert state.store.boot.known =~ "party_say"
        assert state.store.boot.roles != []

        # 持久化冷重启无损往返
        assert {:ok, restored} = state.store |> Store.to_map() |> Store.from_map()
        assert restored == state.store

        # 渲染包含青岚石阶预制体、角色职责、队伍花名册与紧凑创世余额摘要
        rendered =
          Render.mind(
            state.store,
            %{position: {x, y, z}, balances: abundant_balances, entities: [], party: party_obs},
            %{day: 1, minute: 360},
            persona: resident["who"],
            profile: profile
          )

        assert rendered =~
                 "stone steps: 324e53ee00459b0c78a9383f9161e0574512244c5c5506a4391972668adbf6dc"

        assert rendered =~ "# My duties & ongoing concerns"
        assert rendered =~ "[duty:"
        assert rendered =~ "- Party: 青岚拓荒队"
        assert rendered =~ "abundant genesis supply"
      end
    end)
  end

  test "register_mind_core.exs parses cleanly and wires supply and party" do
    source = File.read!(@register_exs)
    assert {:ok, _ast} = Code.string_to_quoted(source, file: @register_exs)
    assert source =~ ~s(brain: "mind_core")
    assert source =~ "World.publish_prefab"
    assert source =~ "World.material_supply"
    assert source =~ "WorldServer.Party.ensure_party"
    assert source =~ "npc_qinglan_mind_core_register"
    assert source =~ "npc_qinglan_mind_core_publish"
    assert source =~ "npc_qinglan_mind_core_supply"
    assert source =~ "npc_qinglan_mind_core_party"
  end

  defp with_env(env, fun) do
    previous = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)

    put = fn map ->
      for {k, v} <- map do
        if v == nil, do: System.delete_env(k), else: System.put_env(k, v)
      end
    end

    put.(env)

    try do
      fun.()
    after
      put.(previous)
    end
  end
end
