defmodule NpcServer.NpcWorldCoverageTest do
  @moduledoc """
  只测试：世界 → NPC 自动覆盖门禁与 `NpcServer.Abilities` 唯一能力表（SSOT）完整性（决策稿
  `docs/10-active/cross-cutting/2026-12-01-npc-productization-and-capability-ssot-decision.md` §三 P-3 / P-4）。

  三条门禁（全部纯算法 / 源码结构检查，不启动 World / Scene / PG）：
  1. **门禁 1（World → NPC 覆盖）**：读取 `VoxelRegion.Access.messages/0` 全部 `:character_intent` 标签，
     每一项必须要么映射到 `Abilities.entries(full_profile)` 中真实存在的条目，要么在显式、带非空理由的
     `@world_intent_exclusions` 中登记；世界侧新增角色意图而不登记即红（含常驻反例）。
  2. **门禁 2（Abilities SSOT 完整性）**：全授予 profile 下每个条目必须具备非空英文说明 `en_description`、
     覆盖全部声明参数且取值属于 `Abilities.sem_types/0` 的 `sem` 映射、结构合法的 `result_schema`
     （含 `probe_toward` / `inspect` / `query_balances` / `look` / `survey` / `read_catalog` / `find_route`），
     且 `Abilities.atom_specs/1` 投影的全部参数 schema 满足 strict 不变量。
  3. **门禁 3（Body 关键下行覆盖）**：验证 `NpcServer.Body` 对全部角色关键下行事件（P1-A 契约）具备显式
     `handle_info` 接管与 `observe/1` 可观测字段。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias NpcServer.{Abilities, Skills}
  alias VoxelRegion.Access

  # 作者法术带（与 npc_abilities_test / npc_offers_test 同源）。
  @ignite ~s({"v":1,"target":{"kind":"aim"},"emit":"at_target","steps":[{"sym":"act.heat","args":{"energy_j":400000,"power_w":200000}}]})

  # World `:character_intent` → 已接入的 `NpcServer.Abilities` 能力名列表。
  @world_intent_abilities %{
    tool_intent: ["probe_toward", "use_tool", "strike", "dismantle"],
    body_tool: ["use_tool", "strike"],
    prepare_cast: ["cast_spell"],
    authorize_cast: ["cast_spell"],
    cancel_cast: ["cancel_cast"],
    production_intent: ["place", "scoop", "pour", "craft", "eat"],
    attachment_intent: ["attach", "detach"],
    prefab_intent: ["prefab"],
    publish_prefab: ["design_house"]
  }

  # 显式排除清单：每条必须给出非空理由（内部同步消息、预览/旧入口、或按批暂缓开放的玩法）。
  @world_intent_exclusions %{
    body_contact: "Player ↔ World 内部身体环境接触/热伤同步，由权威自动触发，不作为角色主动能力",
    body_death: "Player ↔ World 内部角色死亡结算与掉落同步，由权威自动触发",
    body_detach: "Player ↔ World 内部角色离场/会话解绑同步，由权威自动触发",
    body_coherence: "Player ↔ World 内部身体状态到施法相干度同步，由权威自动触发",
    caster_presence: "Player ↔ World 内部施法者存在性同步，由权威自动触发",
    check_cast: "Player ↔ World 内部魔法 v2 分步检查点同步，由权威自动触发",
    send_caster_state: "Player ↔ World 内部施法者状态 0x83 推送同步，由权威自动触发",
    structure_contact_load: "Player ↔ World 内部静止魔法结构（护盾/形影桥）接触受力同步，由权威自动触发",
    retry_death_drop: "Player ↔ World 内部死亡掉落重试同步，由权威自动触发",
    food_receipt_ack:
      "Player ↔ World 内部进食收据退休回执（Player 持久化 food_cursors 后自动发出），由权威自动触发；NPC 进食走 eat",
    spell_intent: "旧式同步直写施法入口；正式 NPC 与玩家施法统一走 prepare_cast / authorize_cast / cancel_cast",
    quote_cast: "客户端 UI 施法前本地报价预览（0x82 action=0），NPC 施法直接经 cast_spell 走权威前摇结算",
    prepare_beacon: "第 3 批暂缓：信标传送准备阶段（当前仅玩家交互开放）",
    commit_beacon: "第 3 批暂缓：信标传送提交阶段（当前仅玩家交互开放）",
    prepare_sort: "第 3 批暂缓：工匠分拣准备阶段（Batch 3 按角色定制开放）",
    commit_sort: "第 3 批暂缓：工匠分拣提交阶段（Batch 3 按角色定制开放）"
  }

  # 关键角色下行事件（P1-A 契约）：每项必须在 `NpcServer.Body` 有显式接管分支。
  @critical_body_downlinks [
    "%Session.BodyState{}",
    "%Session.ToolState{}",
    "%Session.ProjectileHit{}",
    "%Session.Speech{}",
    "%Session.EntityEnter{}",
    "%Session.EntityLeave{}",
    "%Voxel.Relocate{}",
    "%Movement.SpeedScale{}",
    "<<0x83, _::binary>>"
  ]

  @critical_observe_fields [:body_state, :caster, :recent_hits, :speed_scale]

  defp full_profile do
    %{
      tools: %{1 => "镐", 9 => "点火器"},
      spells: %{"ignite" => @ignite},
      genesis: true,
      skills: Map.new(Skills.builtin_names(), &{&1, %{}}),
      activities: [
        %{
          name: "rest_at_home",
          criterion: "Go home and rest.",
          run: {:place, [2, -3.5], 600},
          place_name: nil
        }
      ]
    }
  end

  # 计算未登记的 `:character_intent` 列表（供正例与反例共用，不另写第二套逻辑）。
  defp uncovered_world_intents(access_messages, mapped, exclusions) do
    world_intents =
      for {tag, :character_intent} <- access_messages, into: MapSet.new(), do: tag

    accounted =
      MapSet.union(MapSet.new(Map.keys(mapped)), MapSet.new(Map.keys(exclusions)))

    world_intents |> MapSet.difference(accounted) |> Enum.sort()
  end

  defp declared_params(fields) when is_list(fields), do: Keyword.keys(fields)

  defp declared_params({:skill, %{properties: props}}) do
    Enum.map(Map.keys(props), fn
      key when is_atom(key) -> key
      key when is_binary(key) -> String.to_existing_atom(key)
    end)
  end

  describe "Gate 1: World -> NPC :character_intent 自动覆盖门禁" do
    test "VoxelRegion.Access 全部 :character_intent 均已映射到真实 Abilities 条目或在排除清单给出理由" do
      access_messages = Access.messages()
      world_intents = for {tag, :character_intent} <- access_messages, into: MapSet.new(), do: tag
      mapped_keys = MapSet.new(Map.keys(@world_intent_abilities))
      excluded_keys = MapSet.new(Map.keys(@world_intent_exclusions))

      # 映射表与排除表不能重叠。
      assert MapSet.intersection(mapped_keys, excluded_keys) |> Enum.sort() == []

      # 不能有未登记的 :character_intent。
      assert uncovered_world_intents(
               access_messages,
               @world_intent_abilities,
               @world_intent_exclusions
             ) ==
               []

      # 不能残留世界侧已删除的过期标签。
      stale = MapSet.difference(MapSet.union(mapped_keys, excluded_keys), world_intents)
      assert Enum.sort(stale) == []

      # 每个映射到 Abilities 的条目名必须真实存在于全授予 profile 中。
      live_names = full_profile() |> Abilities.entries() |> MapSet.new(& &1.name)

      for {intent, ability_names} <- @world_intent_abilities do
        assert is_list(ability_names) and ability_names != [],
               "#{inspect(intent)} 至少要映射到一个 Abilities 条目"

        for name <- ability_names do
          assert MapSet.member?(live_names, name),
                 "#{inspect(intent)} 映射的条目 #{inspect(name)} 不存在于 Abilities.entries(full_profile)"
        end
      end

      # 每条排除项必须具备非空中文/英文理由。
      for {intent, reason} <- @world_intent_exclusions do
        assert is_binary(reason) and String.trim(reason) != "",
               "排除项 #{inspect(intent)} 缺少非空理由"
      end
    end

    test "常驻反例：世界侧新增未登记的 :character_intent 时门禁立红" do
      augmented = Map.put(Access.messages(), :unregistered_world_intent, :character_intent)

      assert uncovered_world_intents(
               augmented,
               @world_intent_abilities,
               @world_intent_exclusions
             ) == [:unregistered_world_intent]
    end
  end

  describe "Gate 2: Abilities 唯一能力表（SSOT）元数据完整性" do
    test "标准语义词汇表与动态句柄黑名单已导出且一致" do
      sem_types = Abilities.sem_types()
      forbidden = Abilities.forbidden_binding_sems()

      assert sem_types == Enum.uniq(sem_types)
      assert forbidden == [:site, :route, :person, :target_handle, :instance]

      for sem <- forbidden do
        assert sem in sem_types, "黑名单语义类型 #{inspect(sem)} 不在 sem_types/0 中"
      end
    end

    test "全授予 profile 下每个条目都带非空 en_description、完备 sem 与合法 result_schema" do
      profile = full_profile()
      entries = Abilities.entries(profile)
      sem_set = MapSet.new(Abilities.sem_types())

      for entry <- entries do
        assert is_binary(entry[:en_description]) and String.trim(entry[:en_description]) != "",
               "#{entry.name} 缺少非空 en_description"

        assert is_map(entry[:sem]), "#{entry.name} 缺少 sem 映射"

        for {param, sem} <- entry.sem do
          assert is_atom(param), "#{entry.name} 的 sem 键 #{inspect(param)} 必须是原子"

          assert MapSet.member?(sem_set, sem),
                 "#{entry.name}.#{param} 的语义类型 #{inspect(sem)} 不在 Abilities.sem_types/0 中"
        end

        declared = entry.params |> declared_params() |> MapSet.new()
        annotated = entry.sem |> Map.keys() |> MapSet.new()

        assert MapSet.difference(declared, annotated) |> Enum.sort() == [],
               "#{entry.name} 缺少参数 sem 标注"

        assert MapSet.difference(annotated, declared) |> Enum.sort() == [],
               "#{entry.name} 存在未在 params 中声明的多余 sem 标注"

        assert is_map(entry[:result_schema]), "#{entry.name} 缺少 result_schema 映射"

        for {path, schema} <- entry.result_schema do
          assert is_list(path) and path != [] and Enum.all?(path, &is_binary/1),
                 "#{entry.name} 的 result_schema 路径非法：#{inspect(path)}"

          assert is_map(schema) and Map.has_key?(schema, :type),
                 "#{entry.name} 的 result_schema[#{inspect(path)}] 缺少 :type"
        end
      end

      by_name = Map.new(entries, &{&1.name, &1})

      # probe_toward 的输出契约直接覆盖原 RESULT_CONTRACTS，且 target schema 与 use_tool 同形。
      probe_schema = by_name["probe_toward"].result_schema

      for path <- [["target"], ["material"], ["micro"], ["granularity"]] do
        assert Map.has_key?(probe_schema, path),
               "probe_toward 缺少 result_schema 路径 #{inspect(path)}"
      end

      use_tool_spec = Enum.find(Abilities.atom_specs(profile), &(&1.name == "use_tool"))
      assert probe_schema[["target"]] == use_tool_spec.parameters.properties.target

      # inspect 覆盖场、附件、构件、保护区、拟态等路径。
      inspect_schema = by_name["inspect"].result_schema

      for path <- [["attachments"], ["components"], ["cells"], ["protection"], ["semblances"]] do
        assert Map.has_key?(inspect_schema, path), "inspect 缺少 result_schema 路径 #{inspect(path)}"
      end

      # 其余感知查询也提供结构化 result_schema。
      assert Map.has_key?(by_name["query_balances"].result_schema, ["balances"])

      for sense_name <- ~w(look survey read_catalog find_route) do
        assert map_size(by_name[sense_name].result_schema) > 0,
               "#{sense_name} 的 result_schema 不应为空"
      end
    end

    test "Abilities.atom_specs/1 为每个条目投影出 MindCore 可直接消费的 strict 规格" do
      profile = full_profile()
      entries = Abilities.entries(profile)
      specs = Abilities.atom_specs(profile)

      assert length(specs) == length(entries)
      assert Enum.map(specs, & &1.name) == Enum.map(entries, & &1.name)

      for spec <- specs do
        assert %{
                 name: name,
                 group: group,
                 en_description: en_desc,
                 parameters: %{type: "object"} = params,
                 sem: sem,
                 result_schema: result_schema,
                 read_only?: read_only?
               } = spec

        assert is_binary(en_desc) and String.trim(en_desc) != ""
        assert is_map(sem)
        assert is_map(result_schema)
        assert read_only? == (group == :sense)
        strict!(params, name)
      end
    end
  end

  describe "Gate 3: Body 关键下行事件与可观测面覆盖" do
    test "NpcServer.Body 显式接管全部角色关键下行事件并在 observe/1 暴露状态字段" do
      Code.ensure_loaded!(NpcServer.Body)
      assert function_exported?(NpcServer.Body, :observe, 1)
      assert function_exported?(NpcServer.Body, :command, 2)

      source =
        Path.expand("../../lib/npc_server/body.ex", __DIR__)
        |> File.read!()

      for pattern <- @critical_body_downlinks do
        assert String.contains?(source, pattern),
               "NpcServer.Body 缺少关键下行事件接管：#{pattern}"
      end

      for field <- @critical_observe_fields do
        assert Regex.match?(~r/\b#{field}:/, source),
               "NpcServer.Body 缺少关键可观测字段：#{field}"
      end
    end
  end

  # strict 不变量（递归）：与 npc_abilities_test 保持同一口径。
  defp strict!(%{type: type} = schema, path) do
    types = List.wrap(type)

    if "object" in types do
      assert schema.additionalProperties == false, path

      assert Enum.sort(schema.required) ==
               schema.properties |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort(),
             path

      for {key, property} <- schema.properties, do: strict!(property, "#{path}.#{key}")
    end

    if "array" in types do
      assert Map.has_key?(schema, :items), path
      strict!(schema.items, path <> "[]")
    end

    if Map.has_key?(schema, :enum) and "null" in types, do: assert(nil in schema.enum, path)
    :ok
  end
end
