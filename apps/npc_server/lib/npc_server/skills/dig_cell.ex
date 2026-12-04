defmodule NpcServer.Skills.DigCell do
  @moduledoc """
  全局系统功能：从此刻站的位置挖掉一格天然宏格（NPC 原子 `dig_cell`，决策稿
  docs/10-active/cross-cutting/2026-11-24-npc-route-and-teleport-decision.md §5.4 与
  docs/10-active/cross-cutting/2026-12-01-npc-dig-cell-air-decision.md）。

  这是 `NpcServer.Skills.Gather.mine/3`（挖一格的完整流程：沿眼点 → 格心探测，格心被挡时再试朝向眼点的面心；命中恰是这一格的
  天然宏格才沿那个方向逐击 `use_tool`、两击至少隔工具间隔、`look` 确认成了空气）的技能壳，不复制流程；扩张平整地块、采石与它用的是同一个函数。
  调用 `Gather.mine/3` 之前，先经 Body `look` 查这一格（判空口径与 `Gather.settled/2` 一致：`material: 0` 且 `refined: false`）：
  已是未细化空气时不动手、不发 `probe_toward` / `use_tool`、不打 `npc_mine`，记一行 `npc_dig_cell call= cell= result=already_air`
  并直接返回 done `%{cell: [x, y, z], already_air: true}`（感知范围内超工具射程或保护区内的空气格亦零写入直接完成）；
  `look` 失败原样显式返回失败；非空气（含细化格）把步号递增后的 `state` 交给 `Gather.mine/3`。
  不移动：眼点取技能开始时的观察位置（`Player.eye_position/1`）。路线查询（`NpcServer.Route`）列出的路线在每个
  `dig_cell` 前面都有一步 `move_to` 到规划的站位，“从这里挖得到”由路线保证，权威仍是最终裁决。

  结局：已是空气 → done `%{cell: [x, y, z], already_air: true}`；挖掉 → done `%{cell: [x, y, z]}`（材料按 World 的结算进余额）；
  `look` 失败原样返回原因（如超感知范围 `invalid_command`、`invalid_session`、`session_lost`、`world_timeout`、`body_timeout`）；
  `mine/3` 的两种“没挖成”原样作为原因——`blocked`（命中别的东西、射程外、`out_of_reach` / `occluded`）与
  `foreign`（命中这一格但不是天然宏格，如作者 prefab 宏格）；其余拒绝原样来自权威（`protected_region`、`ineffective_tool`、
  `dead`、`session_lost` 等）。工具不在目录里 → `invalid_skill_arguments`，不发 `look`、不动手。
  """
  @behaviour NpcServer.Skill
  require Logger
  alias NpcServer.{Abilities, Skill}
  alias NpcServer.Skills.Gather
  alias SceneServer.Movement.Player
  alias VoxelRegion.World

  @metrics %{request_count: 0, jev_request_count: 0}

  @impl true
  def definition(profile) do
    %{
      description:
        "从此刻站的位置挖掉一格天然宏格 (x, y, z)（1 格 = 1 米，整数格坐标），不移动：沿眼睛到格心探测，格心被挡时再试朝向自己的面心，" <>
          "哪一枪命中恰是这一格的天然宏格，就沿那个方向用 tool_id 逐击挖，直到这一格成了空气；挖下的材料进自己的 balances。" <>
          "这一格已是空气时不用工具，直接完成（data 带 already_air: true）。" <>
          "没挖成时以原因结束：blocked = 格心与朝向自己的面心都被别的东西挡住或在射程外；foreign = 这一格不是天然宏格（如预制件）；protected_region = 在别人的保护区；ineffective_tool = 这把工具敲不动它。",
      en_description:
        "Dig out one natural macro cell (x, y, z) (1 cell = 1 m, integer cell coordinates) from where I stand now, without moving: " <>
          "it probes from my eyes to the cell's centre, and when the centre is blocked it tries the face centres facing me; " <>
          "aiming along the first probe that hits exactly that natural macro cell, it strikes it with tool_id again and again until the cell is air; the dug material goes into my balances. " <>
          "If the cell is already air, it does not use the tool and ends as done (data includes already_air: true). " <>
          "When the cell is not dug, it ends with a reason: blocked = the cell's centre and the face centres facing me are all blocked by something else or out of range; " <>
          "foreign = the cell is not a natural macro cell (such as part of a prefab); protected_region = it is in someone else's protected region; ineffective_tool = this tool cannot break it. " <>
          "Done: one final result when it ends (verb is the skill name, data the skill result).",
      parameters: %{
        type: "object",
        properties: %{
          x: %{type: "integer"},
          y: %{type: "integer"},
          z: %{type: "integer"},
          tool_id: Abilities.belt_schema(profile)
        },
        required: ["x", "y", "z", "tool_id"],
        additionalProperties: false
      },
      sem: %{x: :cell, y: :cell, z: :cell, tool_id: :tool},
      result_schema: %{}
    }
  end

  @impl true
  def run(context, %{"x" => x, "y" => y, "z" => z, "tool_id" => tool}, _config)
      when is_integer(x) and is_integer(y) and is_integer(z) and is_integer(tool) do
    case World.tool_definition(context.world, tool) do
      {:ok, definition} ->
        cell = {x, y, z}

        state = %{
          body: context.body,
          call: context.call_id,
          step: 0,
          # 被别的技能组合时的步号命名空间（`Skill.call/2`）；单独调用时为 nil。
          space: Map.get(context, :step_space),
          tool: tool,
          interval_ms: round(definition["interval_seconds"] * 1_000),
          last_hit: nil
        }

        # 先单格 look 确认是否已是空气：判空口径与 `Gather.settled/2` 一致（须同时满足 material == 0 且 refined == false，
        # 避免把含微格构件的细化格误判为空气）。非空气时把步号已递增的新 state 交给 `Gather.mine/3`。
        case Skill.call(state, %{verb: :look, min: cell, max: cell}) do
          {:ok, %{probe_occupancy: [%{material: 0, refined: false}]}, _state} ->
            Logger.info(
              "npc_dig_cell call=#{term(state.call)} cell=#{x},#{y},#{z} result=already_air"
            )

            {:ok, %{cell: [x, y, z], already_air: true, metrics: @metrics}}

          {:ok, _data, state} ->
            eye = Player.eye_position(context.observation.self.position)

            case Gather.mine(cell, eye, state) do
              {:mined, _state} -> {:ok, %{cell: [x, y, z], metrics: @metrics}}
              {missed, _state} when missed in [:blocked, :foreign] -> {:error, missed, @metrics}
              {:error, reason, _state} -> {:error, reason, @metrics}
            end

          {:error, reason, _state} ->
            {:error, reason, @metrics}
        end

      :error ->
        {:error, :invalid_skill_arguments, @metrics}
    end
  end

  def run(_, _, _), do: {:error, :invalid_skill_arguments, @metrics}

  # 调用号写成不带空格的 inspect 文本（与 `Gather` 的 `term/1` 同形），便于按空白切分 key=value。
  defp term(value), do: value |> inspect() |> String.replace(" ", "")
end
