defmodule NpcServer.QinglanMindCorePackageTest do
  @moduledoc """
  青岚 MindCore 首批 3 人登记包（`deploy/npc/qinglan/residents_mind_core.json` +
  `register_mind_core.exs`）边界契约验证：
  - 直接读取仓库内唯一事实源 JSON，校验全部居民都能通过 `Registry.brain("mind_core", _)`
    （含 Persona 词表、DeepSeek strict 工具表零违例、`roles`/`concerns`/`designs` 校验与 SpendBudget 接线）；
  - 校验 `Brain.MindCore.init/1` 正常构造初始 `%Store{}`、`Render.mind/4` 渲染出青岚地标与石阶设计、
    且 `Store.to_map/1 |> Store.from_map/1` 冷重启无损往返；
  - 校验 `register_mind_core.exs` 语法合法（`Code.string_to_quoted!/2`）。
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

  test "Qinglan MindCore 3-resident JSON passes Registry.brain/2, MindCore.init/1, Render.mind/4 and Store roundtrip" do
    raw = @residents_json |> File.read!() |> Jason.decode!()

    assert raw["scene_id"] == 1
    assert length(raw["residents"]) == 3
    assert Enum.map(raw["residents"], & &1["name"]) == ["石砚", "柳莺", "林眺"]

    assert [
             %{
               "id" => "324e53ee00459b0c78a9383f9161e0574512244c5c5506a4391972668adbf6dc",
               "name" => "stone steps"
             }
           ] = raw["designs"]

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
          "tools" => Map.get(resident, "tools", raw["tools"]),
          "groups" => Map.get(resident, "groups", raw["groups"]),
          "skills" => Map.get(resident, "skills", raw["skills"])
        }

        assert {MindCore, profile} = NpcRegistry.brain("mind_core", params)
        assert profile.check_spend == true
        assert profile.hindsight == %{url: "http://127.0.0.1:9"}
        assert length(profile.designs) == 1

        state = MindCore.init(Map.put(profile, :memory_store, nil))
        assert state.store.boot.known =~ "(-5, 516, 24)"
        assert state.store.boot.known =~ "(-8, 516, 52)-(-3, 517, 54)"

        # 持久化冷重启无损往返
        assert {:ok, restored} = state.store |> Store.to_map() |> Store.from_map()
        assert restored == state.store

        # 渲染包含青岚石阶预制体与角色牵挂/职责
        rendered =
          Render.mind(
            state.store,
            %{position: {x, y, z}, balances: [], entities: []},
            %{day: 1, minute: 360},
            persona: resident["who"],
            profile: profile
          )

        assert rendered =~
                 "stone steps: 324e53ee00459b0c78a9383f9161e0574512244c5c5506a4391972668adbf6dc"

        assert rendered =~ "# My duties & ongoing concerns"
        refute rendered =~ "# My duties & ongoing concerns\n(none)"
      end
    end)
  end

  test "register_mind_core.exs parses cleanly without syntax errors" do
    source = File.read!(@register_exs)
    assert {:ok, _ast} = Code.string_to_quoted(source, file: @register_exs)
    assert source =~ ~s(brain: "mind_core")
    assert source =~ "World.publish_prefab"
    assert source =~ "npc_qinglan_mind_core_register"
    assert source =~ "npc_qinglan_mind_core_publish"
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
