defmodule NpcServer.Skills.Gather do
  @moduledoc """
  全局系统功能：从作者给定的采石盒里取天然格，直到自己某种材料的余额增加 `units`（角色能力函数库设计稿
  docs/10-active/cross-cutting/2026-10-07-character-capability-library.md §11 I3、§10 S6）。技能壳 + 纯函数
  `candidates/3`：只经 Body 的原子动作 `move_to` / `look` / `query_balances` / `probe_toward` / `use_tool`
  （内部 id `{:skill, 调用号, 步}`，由 `Skill.call/2` 发出；被 `Skills.Expand` 在自己的调用里组合时，context 的 `step_space`
  给步号加命名空间），与玩家逐格挖同一条裁决；不逐帧读观察（不声明 `observations?/0`）。

  流程：

  1. `World.tool_definition/2` 取这把工具的间隔（唯一读路径；够不够得着只由权威射线裁决，本地不按射程预检）；
  2. `query_balances` 取起始余额与该材料每格单位 `cost`；
  3. 站位 = `NpcServer.Blueprint.stands/2`（盒子四条边中点外），按离自己由近到远逐个 `move_to`，位置取 done data；
  4. 每到一个站位 `look` 整盒（被拒原样作为终态，不另做盒大小预检），`candidates/3` 取候选并排序；
  5. 逐格（`mine/3`）：沿眼点 → 格心 `probe_toward`，格心那一枪没打到这一格时再依次瞄朝向眼点的面心（y → x → z，
     最多 3 面）；哪一枪命中恰是这一格的天然宏格
     （`granularity == 0`、`micro == 格 × 8`、`owner == {0, 0}`），就沿那个方向对这个句柄 `use_tool`，每击之后再探测，
     命中变了或 `no_target` 时 `look` 这一格：已是空气才算挖掉，否则留给下一个站位。命中别的东西、探测 `no_target`
     （射程外）、`out_of_reach` / `occluded` 也留给下一个站位；
     命中这一格但 owner 不是 `{0, 0}`（作者 prefab 宏格）永久跳过；`tool_cooldown` 等一个间隔再击，
     `stale_target` 重新探测；
  6. 按 `cost` 估算要挖的格数，估算挖够后 `query_balances` 核对，不足按差额继续。增量 ≥ units → done
     `%{mined, gained, skipped}`（挖掉的格数、余额实际增量、没挖成的候选数）；候选用尽时，到过站位、从到过的站位都够不着的
     格数能补上差额 → `:out_of_reach`（料还在），补不上 → `:exhausted`（盒里真的不够）；一个站位都到不了 → `:unreachable`。
     其余拒绝（会话丢失、死亡、保护区等）原样作为终态。

  护栏（S6）：真正的护栏是作者给定的采石盒。`placed_by` 只能跳过有放置记录的格；作者 prefab 宏格只记
  macro_owners，由探测命中的 owner 核对挡住；被别的编辑改过的格与放置溯源升级前的格仍会被挖。原子 `use_tool`
  本身不加这条门，仍由权威裁决。

  挖一格的完整流程 `mine/3` 与挖掘顺序 `order/2` 是公开的：扩张技能平整地块时从站位逐格挖，用的是同一套（不复制）。

  盒子低于四周站位时坑沿会挡射线、寻路也不跳坑，到过站位仍够不着就以 `:out_of_reach` 结束（盒子由调用方自己挑，
  不按盒深预先拒绝）。采石盒要求（作者保证）：盒内材料属于 production_materials 且没有 drop_table（否则挖掉不入账）；
  盒子在 look 的上限内。

  步级日志（决策稿 docs/10-active/cross-cutting/2026-11-30-npc-gather-out-of-reach-decision.md D-1）：每个站位一行
  `npc_gather_stand entity= call= stand= result=`（到达时带 `position=` `candidates=`）、每格一行 `npc_mine`（见 `mine/3`）、
  结束一行 `npc_gather_end entity= call= result= reached= mined= gained= blocked= foreign= need=`。
  """
  @behaviour NpcServer.Skill
  require Logger
  alias NpcServer.{Abilities, Actions, Blueprint, Skill, WorldRequest}
  alias SceneServer.Movement.Player
  alias VoxelRegion.{Phase, Spatial}

  @metrics %{request_count: 0, jev_request_count: 0}
  # move_to 被这些原因拒绝 = 这个站位去不了，换下一个；其余拒绝原样作为终态。
  @unreachable Skill.unreachable()
  # use_tool 被这些原因拒绝 = 从这个站位够不着这一格，留给下一个站位。
  @blocked [:out_of_reach, :occluded]

  @impl true
  def definition(profile) do
    %{
      description:
        "从采石盒里挖天然格，直到自己 balances 里 material 的余额增加 units（单位与 balances 相同）。" <>
          "box 是整数格闭区间 [[x0,y0,z0],[x1,y1,z1]]（1 格 = 1 米），受 look 的格数上限约束；技能自己走到盒子四周的站位、" <>
          "逐格探测后再挖，只挖材质为 material、没有放置记录的天然格，别人放下的格与预制件不挖。" <>
          "tool_id 用挖掘工具（见 read_catalog tools）。盒里不够时以 exhausted 结束；走到了盒子四周的站位，盒里的格也够数，" <>
          "却从站到的地方都够不着时（如盒子在坑底、被坑沿挡住）以 out_of_reach 结束；盒子四周都走不到时以 unreachable 结束。",
      en_description:
        "Dig natural cells from a quarry box until my balance of material has grown by units (same units as balances). " <>
          "box is an inclusive integer cell range [[x0,y0,z0],[x1,y1,z1]] (1 cell = 1 m), limited to look's cell count; " <>
          "the skill walks to stands around the box, probes each cell and digs only natural cells of that material with no placement record, never cells someone placed and never prefabs. " <>
          "tool_id is a digging tool (see read_catalog tools). Ends with exhausted when the box does not hold enough; " <>
          "out_of_reach when stands around the box were reached and the box holds enough cells, but none of them could be hit from where it stood (for example the box is at the bottom of a pit, behind its rim); " <>
          "unreachable when no stand around the box can be reached. Done: one final result when it ends (verb is the skill name, data the skill result).",
      parameters: %{
        type: "object",
        properties: %{
          box: %{
            type: "array",
            items: %{type: "array", items: %{type: "integer"}, minItems: 3, maxItems: 3},
            minItems: 2,
            maxItems: 2
          },
          material: %{type: "integer"},
          units: %{type: "integer"},
          tool_id: Abilities.belt_schema(profile)
        },
        required: ["box", "material", "units", "tool_id"],
        additionalProperties: false
      },
      sem: %{box: :source, material: :source, units: :quantity, tool_id: :tool},
      result_schema: %{}
    }
  end

  @impl true
  def run(
        context,
        %{
          "box" => [[x0, y0, z0], [x1, y1, z1]],
          "material" => material,
          "units" => units,
          "tool_id" => tool
        },
        _config
      )
      when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
             is_integer(y1) and is_integer(z1) and is_integer(material) and is_integer(units) and
             units > 0 and is_integer(tool) do
    state = %{
      body: context.body,
      # 只用于日志（npc_gather_stand / npc_gather_end），与 npc_expand 同一来源。
      entity: context.observation.self.entity_id,
      call: context.call_id,
      step: 0,
      # 被别的技能组合时（expand）的步号命名空间，见 `Skill.call/2`；单独调用时为 nil。
      space: Map.get(context, :step_space),
      box: {{min(x0, x1), min(y0, y1), min(z0, z1)}, {max(x0, x1), max(y0, y1), max(z0, z1)}},
      material: material,
      units: units,
      tool: tool
    }

    # 工具不在目录里、材料不是本世界的生产材料（余额表里没有它）：参数不成立，不动手。
    with {:ok, definition} <- VoxelRegion.World.tool_definition(context.world, tool),
         {:ok, %{balances: balances}, state} <- Skill.call(state, %{verb: :query_balances}),
         %{balance: start, cost: cost} <- Enum.find(balances, &(&1.material == material)) do
      state =
        Map.merge(state, %{
          interval_ms: round(definition["interval_seconds"] * 1_000),
          last_hit: nil,
          start: start,
          cost: cost,
          need: ceil(units / cost),
          mined: 0,
          gained: 0,
          # 没挖成的候选：:foreign = 命中这一格但不是天然宏格（永久跳过），:blocked = 从当时的站位够不着。
          skipped: %{},
          # 到过的站位数（move_to 到达即算）；0 = 一个都没到。
          reached: 0
        })

      {px, _, pz} = context.observation.self.position
      {lo, hi} = state.box
      visit(Blueprint.stands(%{lo => material, hi => material}, {floor(px), 0, floor(pz)}), state)
    else
      {:error, reason, _state} -> {:error, reason, @metrics}
      _ -> {:error, :invalid_skill_arguments, @metrics}
    end
  end

  def run(_, _, _), do: {:error, :invalid_skill_arguments, @metrics}

  @doc """
  采石候选（纯函数）：look 的逐格行里材质为 `material`、非空气、非液体、非细化、没有放置记录（`placed_by == nil`）
  且在 `box`（`{{x0,y0,z0},{x1,y1,z1}}`，闭区间）内的格，按层自上而下、同层离站位 `{x, z}` 水平距离由近到远排序
  （再按坐标定序）。返回 `[{x, y, z}]`。
  """
  def candidates(rows, %{box: {{x0, y0, z0}, {x1, y1, z1}}, material: material}, from) do
    for %{cell: [x, y, z], material: ^material, refined: false, placed_by: nil} <- rows,
        material != 0 and not Phase.liquid?(material),
        x in x0..x1 and y in y0..y1 and z in z0..z1 do
      {x, y, z}
    end
    |> order(from)
  end

  @doc """
  挖掘顺序（纯函数）：层自上而下、同层离 `{x, z}` 水平距离（到格心）由近到远，再按坐标定序。先挖上层与近处，后面的格才露出来。
  """
  def order(cells, {sx, sz}),
    do:
      Enum.sort_by(cells, fn {x, y, z} ->
        {-y, (x + 0.5 - sx) * (x + 0.5 - sx) + (z + 0.5 - sz) * (z + 0.5 - sz), x, z}
      end)

  # —— 站位循环 ——

  defp visit([], state), do: finish(state)

  defp visit([stand | rest], state) do
    case Skill.call(state, %{verb: :move_to, position: stand, tolerance: Actions.tolerance()}) do
      {:ok, %{position: {px, _, pz} = position}, state} ->
        {lo, hi} = state.box
        state = %{state | reached: state.reached + 1}

        with {:ok, %{probe_occupancy: rows}, state} <-
               Skill.call(state, %{verb: :look, min: lo, max: hi}) do
          cells =
            candidates(rows, state, {px, pz})
            |> Enum.reject(&(state.skipped[&1] == :foreign))

          log_stand(
            state,
            stand,
            "reached position=#{coords(position)} candidates=#{length(cells)}"
          )

          case dig(cells, Player.eye_position(position), state) do
            {:done, state} ->
              done(state)

            # 本站位的候选都试过了：有够不着的格才去下一个站位（look 覆盖整盒，其余格换站位也不会变）。
            {:next, state} ->
              if Enum.any?(cells, &(state.skipped[&1] == :blocked)),
                do: visit(rest, state),
                else: finish(state)

            {:error, reason, _state} ->
              {:error, reason, @metrics}
          end
        else
          {:error, reason, _state} ->
            log_stand(state, stand, "reached position=#{coords(position)} look=#{term(reason)}")
            {:error, reason, @metrics}
        end

      {:error, reason, state} when reason in @unreachable ->
        log_stand(state, stand, term(reason))
        visit(rest, state)

      {:error, reason, state} ->
        log_stand(state, stand, term(reason))
        {:error, reason, @metrics}
    end
  end

  defp finish(%{reached: 0} = state) do
    log_end(state, :unreachable)
    {:error, :unreachable, @metrics}
  end

  # 到过站位、增量仍不够：够不着的格数能补上差额（还差 need 格）→ :out_of_reach（料在，从站到的地方打不到）；
  # 补不上 → :exhausted（就算都够得着也不够，盒里真的不够是更根本的一条）。
  defp finish(state) do
    case check(state) do
      {:done, state} ->
        done(state)

      {:more, state} ->
        reason = if blocked(state) >= state.need, do: :out_of_reach, else: :exhausted
        log_end(state, reason)
        {:error, reason, @metrics}

      {:error, reason, _state} ->
        {:error, reason, @metrics}
    end
  end

  defp done(state) do
    log_end(state, :done)

    {:ok,
     %{
       mined: state.mined,
       gained: state.gained,
       skipped: map_size(state.skipped),
       metrics: @metrics
     }}
  end

  # —— 步级日志（决策稿 docs/10-active/cross-cutting/2026-11-30-npc-gather-out-of-reach-decision.md D-1）——

  # 每个站位 move_to 有结局后一行：到没到、因为什么没到、站在了哪一层、look 出几个候选。
  defp log_stand(state, stand, result),
    do:
      Logger.info(
        "npc_gather_stand entity=#{state.entity} call=#{term(state.call)} stand=#{coords(stand)} " <>
          "result=#{result}"
      )

  # 结束时一行：判码的输入（到过的站位数、挖掉的格数、余额增量、两类没挖成的格数、还差几格）与结论放在一起。
  defp log_end(state, result) do
    foreign = Enum.count(state.skipped, fn {_, kind} -> kind == :foreign end)

    Logger.info(
      "npc_gather_end entity=#{state.entity} call=#{term(state.call)} result=#{result} " <>
        "reached=#{state.reached} mined=#{state.mined} gained=#{state.gained} " <>
        "blocked=#{blocked(state)} foreign=#{foreign} need=#{state.need}"
    )
  end

  # 从到过的站位都够不着的候选格数。
  defp blocked(state), do: Enum.count(state.skipped, fn {_, kind} -> kind == :blocked end)

  # 调用号（整数，或 dig_cell 等的 {:step, n}）与拒绝原因写成不带空格的 inspect 文本，便于按键=值切分。
  defp term(value), do: value |> inspect() |> String.replace(" ", "")

  # 坐标写成 x,y,z（小数保留两位），日志里不带空格，便于按键=值切分。
  defp coords(point),
    do:
      point
      |> Tuple.to_list()
      |> Enum.map_join(",", fn
        value when is_float(value) -> Float.to_string(Float.round(value, 2))
        value -> Integer.to_string(value)
      end)

  # 余额核对：增量够了 → done；不够按差额重估还要挖的格数。
  defp check(state) do
    with {:ok, %{balances: balances}, state} <- Skill.call(state, %{verb: :query_balances}) do
      gained = Enum.find(balances, &(&1.material == state.material)).balance - state.start
      state = %{state | gained: gained}

      if gained >= state.units,
        do: {:done, state},
        else: {:more, %{state | need: ceil((state.units - gained) / state.cost)}}
    end
  end

  # —— 逐格 ——

  defp dig([], _eye, state), do: {:next, state}

  defp dig([cell | rest], eye, state) do
    case mine(cell, eye, state) do
      {:mined, state} ->
        state = %{
          state
          | mined: state.mined + 1,
            need: state.need - 1,
            skipped: Map.delete(state.skipped, cell)
        }

        if state.need > 0 do
          dig(rest, eye, state)
        else
          case check(state) do
            {:more, state} -> dig(rest, eye, state)
            other -> other
          end
        end

      {kind, state} when kind in [:blocked, :foreign] ->
        dig(rest, eye, %{state | skipped: Map.put(state.skipped, cell, kind)})

      {:error, _, _} = error ->
        error
    end
  end

  @doc """
  从眼点 `eye` 挖掉一格天然宏格 `cell`。瞄准点依次是格心、朝向眼点的面心（眼点在该轴偏离格心超过半格的那一侧，按 y、x、z
  轴的顺序，最多 3 面；决策稿 docs/10-active/cross-cutting/2026-11-30-npc-gather-aim-face-centers-decision.md A-2）：沿眼点 → 该点
  （`WorldRequest.toward/2`）`probe_toward`，第一枪命中恰是这一格的天然宏格（`granularity == 0`、`micro == 格 × 8`、`owner == {0, 0}`）
  就沿那个方向对这个句柄逐击 `use_tool`（两击至少隔工具间隔，中途不换面），每击之后再探测，命中变了或 `no_target` 时 `look` 这一格判定；
  命中别的东西或 `no_target` 才换下一点，命中这一格但不是天然宏格不换。
  返回 `{:mined, state}`（这一格已是空气）、`{:blocked, state}`（这次没打到：每一点都命中别的东西或射程外，或击打时
  `out_of_reach` / `occluded`）、`{:foreign, state}`（命中这一格但不是天然宏格，如作者 prefab 宏格）或
  `{:error, 原因, state}`（其余拒绝原样）。`state` 要有 `body`、`call`、`step`、`tool`、`interval_ms`、`last_hit`（可选 `space`，见
  `Skill.call/2`）。

  每格判完打一行 `npc_mine call= cell= eye= face= aim= distance= tried= result= cause=`（gather、expand 平整、dig_cell 共用这一行）：
  `face` 是决定这一格的那一枪（`center`，或 `+y` / `-y` / `+x` / `-x` / `+z` / `-z` 面心；每一点都没打到时是 `center`），`aim` 是那一点、
  `distance` 是眼点到它的米数，`tried` 按顺序列出探测过的点（如 `center,+y`）；`cause` 只在 blocked / foreign 时有，取 `face` 那一枪——
  `hit=g…,micro=…,owner=…,material=…`（命中了别的东西）、`no_target`（射程外）、`out_of_reach` / `occluded`（`use_tool` 被拒）、
  `not_air`（击打后这一格仍不是空气）。
  """
  def mine(cell, eye, state) do
    micro =
      cell |> Tuple.to_list() |> Enum.map(&(&1 * Spatial.micro_resolution())) |> List.to_tuple()

    case attempt(cell, micro, eye, aim_points(cell, eye), %{miss: nil, tried: []}, state) do
      {{:mined, state}, shot, tried} ->
        log_mine(state, cell, eye, shot, tried, "mined")
        {:mined, state}

      {{kind, cause, state}, shot, tried} when kind in [:blocked, :foreign] ->
        log_mine(state, cell, eye, shot, tried, "#{kind} cause=#{cause}")
        {kind, state}

      {{:error, _, _} = error, _shot, _tried} ->
        error
    end
  end

  # 瞄准点（决策稿 docs/10-active/cross-cutting/2026-11-30-npc-gather-aim-face-centers-decision.md A-2、A-3）：
  # 先格心，再按 y、x、z 轴的顺序取朝向眼点的面心——眼点在该轴上偏离格心超过半格（在该面所在平面的外侧）才算，
  # 每轴只取靠眼点那一面，所以最多 3 面。背向眼点的面不试：射向它的射线也得先从某个朝眼面进入这一格。
  # 面心取面的正中、不往格内收（面心离四条棱各 0.5 米）。每一点写成 `{名字, 点}`，名字进 npc_mine 日志的 face / tried。
  defp aim_points({x, y, z}, eye) do
    centre = {x + 0.5, y + 0.5, z + 0.5}

    faces =
      for {axis, name} <- [{1, "y"}, {0, "x"}, {2, "z"}],
          offset <- [elem(eye, axis) - elem(centre, axis)],
          abs(offset) > 0.5 do
        {sign, step} = if offset > 0, do: {"+", 0.5}, else: {"-", -0.5}
        {sign <> name, put_elem(centre, axis, elem(centre, axis) + step)}
      end

    [{"center", centre} | faces]
  end

  # 依次试瞄准点，第一枪命中这一格的天然宏格就沿那个方向击打（之后不再换面）；命中这一格但不是天然宏格 → foreign，
  # 不再试面心（目标格本身不能挖，换个面看到的还是它）；命中别的东西或 no_target（射程外）→ 试下一点。
  # 全部没打到时以格心那一枪的原因作 blocked（`progress.miss`），与改前的日志可比。
  # 返回 `{判定, 决定这一格的那一枪 {名字, 点}, 试过的点名（按顺序）}`；判定里没挖成时带原因（只用于 npc_mine 日志）。
  defp attempt(_cell, _micro, _eye, [], %{miss: {shot, cause}, tried: tried}, state),
    do: {{:blocked, cause, state}, shot, tried}

  defp attempt(cell, micro, eye, [{name, point} = shot | rest], progress, state) do
    direction = WorldRequest.toward(eye, point)
    progress = %{progress | tried: progress.tried ++ [name]}

    case probe(state, direction) do
      {:ok, %{granularity: 0, micro: ^micro, owner: {0, 0}} = hit, state} ->
        {strike(cell, hit, direction, state), shot, progress.tried}

      {:ok, %{granularity: 0, micro: ^micro} = hit, state} ->
        {{:foreign, hit_cause(hit), state}, shot, progress.tried}

      {:ok, other, state} ->
        attempt(cell, micro, eye, rest, missed(progress, shot, hit_cause(other)), state)

      {:error, :no_target, state} ->
        attempt(cell, micro, eye, rest, missed(progress, shot, :no_target), state)

      {:error, _, _} = error ->
        {error, shot, progress.tried}
    end
  end

  # 只记第一枪（格心）没打到的原因。
  defp missed(%{miss: nil} = progress, shot, cause), do: %{progress | miss: {shot, cause}}
  defp missed(progress, _shot, _cause), do: progress

  defp strike(cell, hit, direction, state) do
    state = pace(state)

    command = %{verb: :use_tool, tool_id: state.tool, direction: direction, target: hit}

    case Skill.call(state, command) do
      {:ok, _, state} -> again(cell, hit, direction, state)
      {:error, :tool_cooldown, state} -> strike(cell, hit, direction, state)
      {:error, :stale_target, state} -> again(cell, hit, direction, state)
      {:error, reason, state} when reason in @blocked -> {:blocked, reason, state}
      {:error, _, _} = error -> error
    end
  end

  # 每击之后再探测：仍是同一身份就再击；命中变了或 no_target 时，以这一格的权威内容判定是否挖掉
  # （命中变了不等于挖掉：眼点挪动、别的东西挡进射线也会让命中变化）。
  defp again(cell, hit, direction, state) do
    case probe(state, direction) do
      {:ok, next, state} ->
        if identity(next) == identity(hit),
          do: strike(cell, next, direction, state),
          else: settled(cell, state)

      {:error, :no_target, state} ->
        settled(cell, state)

      {:error, _, _} = error ->
        error
    end
  end

  # 这一格已是空气 = 挖掉；否则这次没打到它，留给下一个站位。
  defp settled(cell, state) do
    case Skill.call(state, %{verb: :look, min: cell, max: cell}) do
      {:ok, %{probe_occupancy: [%{material: 0, refined: false}]}, state} -> {:mined, state}
      {:ok, _, state} -> {:blocked, :not_air, state}
      {:error, _, _} = error -> error
    end
  end

  # 每格一行：从哪个眼点、经哪一点（格心或哪个面心）判定、多远、按顺序试过哪些点、结果与原因。
  # 被别的技能组合时 call 就是外层技能的调用号。
  defp log_mine(state, cell, {ex, ey, ez} = eye, {face, {ax, ay, az} = aim}, tried, result) do
    distance = :math.sqrt((ax - ex) ** 2 + (ay - ey) ** 2 + (az - ez) ** 2)

    Logger.info(
      "npc_mine call=#{term(state.call)} cell=#{coords(cell)} eye=#{coords(eye)} face=#{face} " <>
        "aim=#{coords(aim)} distance=#{Float.round(distance, 2)} tried=#{Enum.join(tried, ",")} " <>
        "result=#{result}"
    )
  end

  # 命中了别的东西：粒度、micro、owner、材质（micro / 8 就是被命中的那一格）。
  defp hit_cause(hit),
    do:
      "hit=g#{hit.granularity},micro=#{coords(hit.micro)},owner=#{coords(hit.owner)}," <>
        "material=#{hit.material}"

  defp probe(state, direction),
    do: Skill.call(state, %{verb: :probe_toward, tool_id: state.tool, direction: direction})

  defp identity(target),
    do: Map.take(target, [:granularity, :micro, :incarnation, :owner, :material])

  # 两击之间至少隔工具间隔：权威按同一间隔做 GCRA，这里只是不去撞它（撞上 tool_cooldown 也会再等一个间隔）。
  defp pace(%{last_hit: nil} = state), do: %{state | last_hit: now()}

  defp pace(state) do
    wait = state.last_hit + state.interval_ms - now()
    if wait > 0, do: Process.sleep(wait)
    %{state | last_hit: now()}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
