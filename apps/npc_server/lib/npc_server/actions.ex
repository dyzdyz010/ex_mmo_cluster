defmodule NpcServer.Actions do
  @moduledoc """
  全局系统功能：Body 原子动作的能力条目（移动、工具、建造、液体、背包；施法见 `spells/1`）。条目形状与参数规格见
  `NpcServer.Abilities`；命令形状见 `NpcServer.Brain`，合法性仍由 Body 与权威裁决。

  目标句柄（`use_tool` / `dismantle` / `detach` 的 `target`）沿用 0x7D 的身份形状
  `%{granularity, micro, incarnation, owner, material, direction}`，原样取自 `probe_toward` 的结果或 inspect 行里的
  `target`（`Perception.project/3` 附上）；`direction` 为 nil 时 Body 从眼点瞄准（`WorldRequest.aim/2`）。
  经 Abilities 构造的句柄（LLM，以及 I3 起的行为树）只允许 granularity 0..3；人物 g5 只由直接产出规范命令的代码
  Brain 发出（D-13）；施法的目标只有 0x82 能表达的 g0..g2。附件的 kind / axis 在 `attach` 参数与 inspect 投影里是同一组名字
  （`attachment_names/1`）。
  """
  alias NpcServer.{Abilities, Perception}
  alias VoxelRegion.{Attachments, Spatial}

  # move_to 的到达容差（米）：LLM 与行为树经 Abilities 构造的移动命令都用它。
  @tolerance 0.5
  # 附件 kind / axis 的名字 → 码（Codec 0x81 的整数形）：attach 的参数枚举与 inspect 投影共用这一张表。
  @kinds %{"face" => 0, "edge" => 1}
  @axes %{"x" => 0, "y" => 1, "z" => 2}

  @doc "`move_to` 的到达容差（米）。"
  def tolerance, do: @tolerance

  @doc """
  附件身份（inspect 行或 g3 句柄，owner `{id, kind * 3 + axis}`）的 kind / axis 名字，与 `attach` 参数同一组字符串
  （kind `face` / `edge`，axis `x` / `y` / `z`）；槽地址取自 `VoxelRegion.Attachments.slot/1`。
  """
  def attachment_names(handle) do
    {kind, axis, _anchor} = Attachments.slot(handle)
    %{kind: name(@kinds, kind), axis: name(@axes, axis)}
  end

  defp name(table, code),
    do: Enum.find_value(table, fn {name, value} -> value == code && name end)

  @doc "原子动作条目（顺序固定）。"
  def entries do
    reach = Perception.reach()
    margin = NpcServer.Body.path_margin()
    micro = Spatial.micro_resolution()
    cell = [x: :integer, y: :integer, z: :integer]
    vector = {:tuple, [:number, :number, :number]}
    teleport = SceneServer.Movement.Player.teleport_terms()
    teleport_cooldown_h = div(teleport.cooldown_game_s, 3600)

    [
      %{
        name: "move_to",
        group: :move,
        description:
          "走到水平坐标 (x, z)，自动寻路：会绕开障碍、按 self.body.move_to.max_step_macro 上台阶、从高处落下，但不会跳，也不进液体；" <>
            "单程水平不超过 #{reach} 米。同一处上下有几层能站时用 y 指定站立格（脚所在的那个空气格，整数），" <>
            "y 与脚所在格相差不超过 #{reach} 格，不指定写 null；不指定时只在脚下上下 #{margin} 格内找路，" <>
            "目标比这更高或更低就给 y（直接用 survey 的 move_to_y，勿用 ground_y）。" <>
            "超出这些距离回 too_far；走不通会被拒绝：no_path = 现在没有路，" <>
            "stuck = 路上被堵住了，再调用一次会按现在的世界重新找路。",
        en_description:
          "Walk to the horizontal point (x, z) with automatic path-finding: goes around obstacles, steps up ledges up to self.body.move_to.max_step_macro, can drop down, but does not jump and does not enter liquid; " <>
            "at most #{reach} m horizontally per call. Where there are several floors to stand on at that spot, give y as the standing cell (the air cell the feet are in, an integer), " <>
            "within #{reach} cells of my feet; otherwise null. Without y it only looks for a path within #{margin} cells above or below my feet; " <>
            "for a target higher or lower than that, give y (use survey's move_to_y, not ground_y). " <>
            "Beyond these distances: too_far. Refusals: no_path = there is no path right now; stuck = blocked on the way; calling again plans against the world as it is then. " <>
            "Done: within #{@tolerance} m, the zero-input frame processed by the authority and the body settled, including landing (data.position, within_tolerance, settled).",
        done:
          "走到 #{@tolerance} 米内、零输入帧已被权威处理且身体停稳（含落地；data.position、within_tolerance、settled）；到达或被拒后才会再次询问。",
        params: [x: :number, z: :number, y: {:nullable, :integer}],
        sem: %{x: :place, z: :place, y: :cell},
        result_schema: %{},
        build: fn %{x: x, z: z, y: y}, _ ->
          %{verb: :move_to, position: {x, z}, tolerance: @tolerance, y: y}
        end
      },
      %{
        name: "stop",
        group: :move,
        description: "停下，顶替正在进行的移动。目标已完成或暂时无事可做时用 wait，不要反复调用 stop。",
        en_description:
          "Stop, replacing any movement in progress. Done: the zero-input frame processed by the authority and the body settled (data.position, settled).",
        done: "零输入帧已被权威处理且身体停稳（data.position、settled）。",
        params: [],
        sem: %{},
        result_schema: %{},
        build: fn _, _ -> %{verb: :stop} end
      },
      %{
        name: "teleport_to_spawn",
        group: :move,
        description:
          "传送回自己的出生点（第一次来到这个世界时的落脚处，死亡复活也回到这里），不花材料。正在进行的移动先停下；" <>
            "然后要站着不动读条 #{teleport.windup_s} 秒，期间离开起点超过 #{teleport.interrupt_m} 米即取消；" <>
            "成功之后 #{teleport_cooldown_h} 小时（游戏钟）内不能再用。",
        en_description:
          "Teleport back to my spawn point (where I first arrived in this world; reviving after death also brings me back there); it costs no materials. " <>
            "Any movement in progress stops first; then I must stand still while it charges for #{teleport.windup_s} s, and moving more than #{teleport.interrupt_m} m from where I started cancels it; " <>
            "after it succeeds it cannot be used again for #{teleport_cooldown_h} hour (game time). " <>
            "Done: I am at my spawn point and my position has been updated (data.from, data.to). " <>
            "When refused, reason comes from the authority as is: teleport_cooldown (data.ready_at is the game-clock time when it can be used again, data.wait_game_minutes is how many game minutes are left), " <>
            "teleport_moved (I moved while it was charging), cast_too_soon (a spell or another charging action is under way), dead.",
        done:
          "已落在出生点、身体位置已更新（data.from、data.to）。被拒时 reason 原样来自权威：teleport_cooldown（data.ready_at 是" <>
            "可再用的游戏钟时刻，data.wait_game_minutes 是还要等的游戏分钟）、teleport_moved（读条中移动了）、" <>
            "cast_too_soon（施法或另一个读条正在进行）、dead。",
        params: [],
        sem: %{},
        result_schema: %{},
        build: fn _, _ -> %{verb: :teleport_to_spawn} end
      },
      %{
        name: "probe_toward",
        group: :act,
        description:
          "从眼睛沿 direction [dx, dy, dz] 探测这把工具射程内实际命中的方块、构件或附件（+X 是 [1,0,0]，+Z 是 [0,0,1]，Y 向上，" <>
            "自动归一化）；没有目标会被拒绝。射程与间隔见 read_catalog tools。",
        en_description:
          "From my eyes, probe along direction [dx, dy, dz] for the block, component or attachment actually hit within this tool's range (+X is [1,0,0], +Z is [0,0,1], Y is up; normalized automatically); " <>
            "refused if nothing is hit. Range and interval: see read_catalog tools. " <>
            "Done: data is the identity of what was hit; pass data.target unchanged to use_tool / dismantle as target.",
        done: "data 是命中目标的身份，其中 data.target 原样交给 use_tool / dismantle 的 target。",
        params: [direction: vector, tool_id: :belt],
        sem: %{direction: :direction, tool_id: :tool},
        result_schema: %{
          ["target"] => Abilities.spec_schema(handle([0, 1, 2, 3])),
          ["material"] => %{type: "integer"},
          ["micro"] => %{type: "array", items: %{type: "integer"}, minItems: 3, maxItems: 3},
          ["granularity"] => %{type: "integer"}
        },
        build: fn %{direction: direction, tool_id: tool}, _ ->
          %{verb: :probe_toward, tool_id: tool, direction: unit(direction)}
        end
      },
      %{
        name: "probe_cell",
        group: :act,
        description:
          "按世界宏格坐标 (x, y, z) 直瞄该格中心：Body 自动从当前眼位算精确方向并发起与 probe_toward 相同的工具探测，" <>
            "适合对已知坐标的开关（tool_id=7）、煤炉（tool_id=9）、方块或液体精确命中；没有目标会被拒绝。",
        en_description:
          "Aim straight from my eyes at the centre of world macro cell (x, y, z) and probe with tool_id (same authoritative probe as probe_toward, without manually estimating a 3D direction vector). " <>
            "Ideal for known cells such as a Switch (tool_id=7), CoalOre hearth (tool_id=9), block, or liquid. " <>
            "Done: data is the identity of what was hit; pass data.target unchanged to use_tool / dismantle / scoop / cast_spell as target.",
        done:
          "data 是命中目标的身份，其中 data.target 原样交给 use_tool / dismantle / scoop / cast_spell 的 target。",
        params: cell ++ [tool_id: :belt],
        sem: %{x: :cell, y: :cell, z: :cell, tool_id: :tool},
        result_schema: %{
          ["target"] => Abilities.spec_schema(handle([0, 1, 2, 3])),
          ["material"] => %{type: "integer"},
          ["micro"] => %{type: "array", items: %{type: "integer"}, minItems: 3, maxItems: 3},
          ["granularity"] => %{type: "integer"}
        },
        build: fn %{x: x, y: y, z: z, tool_id: tool}, _ ->
          %{verb: :probe_toward, tool_id: tool, aim_cell: {x, y, z}}
        end
      },
      %{
        name: "use_tool",
        group: :act,
        description:
          "用工具作用于 target：挖掘、点火 / 灭火、加热 / 冷却、电路开关都是 use_tool 换一个 tool_id，效果由这把工具的 action 决定" <>
            "（见 read_catalog tools）。target 原样抄 probe_toward 结果或 inspect 行里的 target，不要自己编；" <>
            "target.direction 为 null 时从眼睛瞄准目标中心。挖下的材料进自己的 balances，一个目标通常要用多次。",
        en_description:
          "Use a tool on target: digging, lighting or putting out fire, heating or cooling, and switching circuits are all use_tool with a different tool_id; the effect is the tool's action (see read_catalog tools). " <>
            "Copy target unchanged from a probe_toward result or an inspect row; never make one up. If target.direction is null, aim from my eyes at the target's centre. " <>
            "Dug material goes into my balances; one target usually takes several uses. Done: committed by the World (data.seq); a refusal's reason comes unchanged from the authority.",
        done: "World 已提交（data.seq）；被拒时 reason 原样来自权威。",
        params: [tool_id: :belt, target: handle([0, 1, 2, 3])],
        sem: %{tool_id: :tool, target: :target_handle},
        result_schema: %{},
        build: &target_command(:use_tool, &1, &2)
      },
      %{
        name: "strike",
        group: :act,
        description:
          "用近战或范围战斗工具 tool_id（如 22 近战击打、23 前方重击，target_mode 为 object 或 direction）沿水平朝向发动一次 g=6 球形判定出招；" <>
            "可传附近人物 target_id 由 Body 自动转身瞄准对方，或直接给水平方向 direction [dx, dy, dz]（两者至少给一个）。" <>
            "只作用于人物，不破坏方块；成功返回 data.seq 与受击回执列表 data.receipts（打空时 receipts 为空）。",
        en_description:
          "Perform a melee or area combat strike (granularity 6) with combat tool_id (target_mode 'object' or 'direction', e.g., 22 melee or 23 area heavy strike). " <>
            "Pass a nearby character's target_id to automatically face and aim at them, or a horizontal direction [dx, dy, dz] (at least one required). " <>
            "Body aligns yaw toward the strike direction before executing. Only affects characters, never blocks. " <>
            "Done: committed by the World (data.seq, data.receipts; empty receipts means a clean miss). Refusals come unchanged from authority (invalid_tool, facing, tool_cooldown, combat_not_permitted, target_not_visible).",
        done: "World 已结算（data.seq，data.receipts 为受击人物回执列表，打空为空列表）；被拒时 reason 原样来自权威。",
        params: [
          tool_id: :belt,
          target_id: {:nullable, :integer},
          direction: {:nullable, vector}
        ],
        sem: %{tool_id: :tool, target_id: :person, direction: :direction},
        result_schema: %{},
        build: fn %{tool_id: tool, target_id: target_id, direction: direction}, _ ->
          base = %{verb: :strike, tool_id: tool}
          base = if is_integer(target_id), do: Map.put(base, :target_id, target_id), else: base
          if direction != nil, do: Map.put(base, :direction, unit(direction)), else: base
        end
      },
      %{
        name: "dismantle",
        group: :act,
        description:
          "拆解一件 prefab 构件，按剩余燃料把材料退回自己的 balances。target 原样抄 probe_toward 结果或 inspect 的 components 行里的 target；" <>
            "target.direction 为 null 时从眼睛瞄准。",
        en_description:
          "Take apart one prefab component; its material comes back to my balances according to the remaining fuel. " <>
            "Copy target unchanged from a probe_toward result or an inspect components row; if target.direction is null, aim from my eyes. " <>
            "Done: committed by the World (data.seq) and the material returned.",
        done: "World 已提交（data.seq），材料已退回。",
        params: [tool_id: :belt, target: handle([0, 1, 2, 3])],
        sem: %{tool_id: :tool, target: :target_handle},
        result_schema: %{},
        build: &target_command(:dismantle, &1, &2)
      },
      %{
        name: "place",
        group: :build,
        description:
          "花自己 balances 里的 material，在空气格 (x, y, z) 放一个实心格（1 格 = 1 米，整数格坐标）。" <>
            "格心要在这把工具的射程内（见 read_catalog tools）。",
        en_description:
          "Spend material from my balances to place one solid cell at the air cell (x, y, z) (1 cell = 1 m, integer cell coordinates). " <>
            "The cell centre must be within this tool's range (see read_catalog tools). Done: committed by the World (data.seq); balances refreshed.",
        done: "World 已提交（data.seq），balances 随之刷新。",
        params: cell ++ [material: :integer, tool_id: :belt],
        sem: %{x: :cell, y: :cell, z: :cell, material: :held_material, tool_id: :tool},
        result_schema: %{},
        build: &production(:place, &1, &2)
      },
      %{
        name: "scoop",
        group: :liquid,
        description:
          "用液体盛取工具盛起 target 对应数量格的材料。target 原样使用 inspect / probe_toward 返回的宏格身份，不用旧坐标替代对象。",
        en_description:
          "Scoop up the cells of material that target refers to, with a liquid-scooping tool. " <>
            "Use target exactly as returned by inspect / probe_toward; do not substitute old coordinates for it. Done: committed by the World (data.seq); balances refreshed.",
        done: "World 已提交（data.seq），balances 随之刷新。",
        params: [tool_id: :belt, target: handle([0])],
        sem: %{tool_id: :tool, target: :target_handle},
        result_schema: %{},
        build: &production(:scoop, &1, &2)
      },
      %{
        name: "pour",
        group: :liquid,
        description: "用液体倾倒工具把自己 balances 里的 material 液体倒进格 (x, y, z)。工具须是液体倾倒工具。",
        en_description:
          "Pour liquid material from my balances into cell (x, y, z) with a liquid-pouring tool. The tool must be a liquid-pouring tool. " <>
            "Done: committed by the World (data.seq); balances refreshed.",
        done: "World 已提交（data.seq），balances 随之刷新。",
        params: cell ++ [material: :integer, tool_id: :belt],
        sem: %{x: :cell, y: :cell, z: :cell, material: :held_material, tool_id: :tool},
        result_schema: %{},
        build: &production(:pour, &1, &2)
      },
      %{
        name: "craft",
        group: :inventory,
        description:
          "按目录配方合成 material 一次：扣配方输入、得到产物单位，都在自己的 balances 里。" <>
            "哪些材料能合成、配方是什么见 read_catalog materials 的 recipe。",
        en_description:
          "Craft material once from a catalog recipe: the recipe inputs are taken from and the product units added to my balances. " <>
            "Which materials can be crafted and their recipes: read_catalog materials (recipe). Done: committed by the World (data.seq); balances refreshed.",
        done: "World 已提交（data.seq），balances 随之刷新。",
        params: [material: :integer],
        sem: %{material: :recipe_product},
        result_schema: %{},
        build: fn %{material: material}, _ -> %{verb: :craft, material: material} end
      },
      %{
        name: "eat",
        group: :inventory,
        description:
          "吃一株自己 balances 里的可食材料 material（一株 = 目录 place_units 单位）。哪些能吃、营养多少见 read_catalog materials 的 edible。",
        en_description:
          "Eat one serving of an edible material from my balances (one serving = the catalog's place_units units). " <>
            "What is edible and how nourishing it is: read_catalog materials (edible). Done: committed by the World (data.seq); the body absorbs the nourishment afterwards (see self.body_state).",
        done: "World 已提交（data.seq）；营养由身体随后吸收，见 self.body_state。",
        params: [material: :integer],
        sem: %{material: :held_material},
        result_schema: %{},
        build: fn %{material: material}, _ -> %{verb: :eat, material: material} end
      },
      %{
        name: "attach",
        group: :build,
        description:
          "花 material 在实心格表面贴一件附件。kind = face（面片，axis 是法线轴）或 edge（棱条，axis 是走向）；" <>
            "size 1 或 8；(x, y, z) 是 micro 坐标（1 格 = #{micro} micro），size 8 时须是 8 的倍数。",
        en_description:
          "Spend material to fix an attachment to the surface of a solid cell: kind = face (a panel; axis is its normal) or edge (a strip; axis is its direction); " <>
            "size 1 or 8; (x, y, z) are micro coordinates (1 cell = #{micro} micro), multiples of 8 when size is 8. Done: committed by the World (data.seq); look the attachment up with inspect.",
        done: "World 已提交（data.seq）；这件附件的身份用 inspect 查。",
        params:
          [kind: {:enum, @kinds}, axis: {:enum, @axes}, size: {:enum, [1, 8]}] ++
            cell ++ [material: :integer, tool_id: :belt],
        sem: %{
          kind: :attachment_slot,
          axis: :attachment_slot,
          size: :attachment_slot,
          x: :attachment_slot,
          y: :attachment_slot,
          z: :attachment_slot,
          material: :held_material,
          tool_id: :tool
        },
        result_schema: %{},
        build: fn args, _ ->
          %{
            verb: :attach,
            kind: args.kind,
            axis: args.axis,
            size: args.size,
            anchor: {args.x, args.y, args.z},
            material: args.material,
            tool_id: args.tool_id
          }
        end
      },
      %{
        name: "detach",
        group: :build,
        description: "拆下一件附件，材料退回自己的 balances。target 原样抄 inspect 的 attachments 行里的 target。",
        en_description:
          "Remove one attachment; its material comes back to my balances. Copy target unchanged from an inspect attachments row. Done: committed by the World (data.seq) and the material returned.",
        done: "World 已提交（data.seq），材料已退回。",
        params: [tool_id: :belt, target: handle([3])],
        sem: %{tool_id: :tool, target: :target_handle},
        result_schema: %{},
        # 附件槽地址由句柄恢复（VoxelRegion.Attachments.slot/1）；拆除按槽寻址，size 不参与。
        build: fn %{tool_id: tool, target: target}, _ ->
          {kind, axis, anchor} = Attachments.slot(target)

          %{
            verb: :detach,
            kind: kind,
            axis: axis,
            size: 1,
            anchor: anchor,
            material: target.material,
            attachment_id: target.incarnation,
            tool_id: tool
          }
        end
      },
      %{
        name: "prefab",
        group: :build,
        description:
          "预制件。op = place：以 micro 坐标 (x, y, z)（1 格 = #{micro} micro）为锚点、orientation 0–23 放置 definition；" <>
            "remove：拆掉 instance；replace：把 instance 换成 definition。definition 是 64 位十六进制 id（材料单见 read_catalog prefab），" <>
            "instance 是 inspect 的 components 行里的 [birth, occurrence]；本次 op 用不到的参数写 null。" <>
            "涉及的格须在部署的编辑盒内，否则 out_of_bounds。",
        en_description:
          "Prefab. op = place: place definition with its anchor at micro (x, y, z) (1 cell = #{micro} micro), orientation 0–23; " <>
            "remove: remove instance; replace: replace instance with definition. definition is a 64-hex-digit id (its bill of materials: read_catalog prefab); " <>
            "instance is [birth, occurrence] from an inspect components row; parameters this op does not use are null. " <>
            "Every cell involved must be inside the deployment's edit box, otherwise out_of_bounds. Done: committed by the World (data.seq).",
        done: "World 已提交（data.seq）。",
        params: [
          op: {:enum, %{"place" => :place, "remove" => :remove, "replace" => :replace}},
          definition: {:nullable, :hex32},
          x: {:nullable, :integer},
          y: {:nullable, :integer},
          z: {:nullable, :integer},
          orientation: {:nullable, :integer},
          instance: {:nullable, {:tuple, [:integer, :integer]}}
        ],
        sem: %{
          op: :op,
          definition: :prefab,
          x: :site,
          y: :site,
          z: :site,
          orientation: :site,
          instance: :instance
        },
        result_schema: %{},
        build: &prefab/2
      }
    ]
  end

  @doc """
  施法条目（组 `:magic`：`cast_spell`、`cancel_cast`），授予条件 = `profile.spells` 非空。`profile.spells` 是作者给的
  法术带 `%{名字 => IR v2 字节}`（0x82 v2 的程序字段；注册表里以小写十六进制登记，`NpcServer.Spells.decode!/1` 解码；
  D-10：LLM 只选名字）：schema 只列名字，译码时由名字取出程序字节。目标句柄只取 0x82 能表达的 granularity 0..2
  （附件 g3 与人物 g5 都不行）。结算语义（设计 v2.11 §5.5、§11.4.6）：能量或施法分辨率不足时建构在第 k 步中断，
  扣第 1..k 步的累计支出；World 的回复带中断原因（`interrupted_energy` / `interrupted_omega`）与 `fail_step`（= k，魔法 v2
  切片 6）。前摇中取消或被打断（移动、伤口、干预剂量）：第一笔注能前免费（原施法以打断原因被拒），之后同样按进行中的第 k 步
  结账（outcome 为 `interrupted_cancelled` / `interrupted_moved` / `interrupted_wounded` / `interrupted_disrupted`）。
  """
  def spells(profile) do
    case Map.get(profile, :spells, %{}) do
      spells when map_size(spells) == 0 ->
        []

      spells ->
        [
          %{
            name: "cast_spell",
            group: :magic,
            description:
              "对 target 施放作者配置的法术 spell（只选名字，程序已定）。target 原样抄 probe_toward 结果或 inspect 行里的 target，" <>
                "target.direction 为 null 时从眼睛瞄准目标中心。施放先有前摇（逐步构造），前摇期间工具、建造等世界动作回 casting，" <>
                "可用 cancel_cast 取消；能量或施法分辨率不足时，建构在第 k 步中断，已做的第 1..k 步的能量照扣，" <>
                "落在形成处（同样是已提交事务）。进入场景时报价就被拒的法术回 spell_rejected。",
            en_description:
              "Cast an authored spell by name on target (the IR v2 spell program is fixed by the author). Copy target unchanged from a probe_toward result or an inspect row; " <>
                "if target.direction is null, aim from my eyes at the target's centre. Casting has a windup during which tool and build actions are refused with casting and cancel_cast can abort it; " <>
                "insufficient energy or casting resolution interrupts construction at step k (charging energy for steps 1..k). " <>
                "Done: windup finished and World settled (data.seq): data.outcome is null on normal cast, or interrupted_energy / interrupted_omega / interrupted_cancelled / interrupted_moved / interrupted_wounded / interrupted_disrupted with data.fail_step = k; data.caster is the updated caster state (energy_j, capacity_j, resolution_eff, spent_j).",
            done:
              "前摇结束且 World 已结算（data.seq）：data.outcome 为 null 是正常施放，interrupted_energy（能量不足）/ " <>
                "interrupted_omega（施法分辨率不足）是建构在第 k 步中断，interrupted_cancelled / interrupted_moved / " <>
                "interrupted_wounded / interrupted_disrupted 是前摇进行到第 k 步时被取消或打断（移动、受伤、驱散），" <>
                "同样扣第 1..k 步；data.fail_step 是 k（正常施放为 0）；data.caster 是结算后的施法者状态" <>
                "（energy_j 能量、capacity_j 容量、resolution_eff 施法分辨率、spent_j 本次支出），同 self.caster。",
            params: [spell: {:enum, spells}, target: handle([0, 1, 2])],
            sem: %{spell: :spell, target: :target_handle},
            result_schema: %{},
            build: fn %{spell: program, target: target}, _ ->
              Map.merge(aimed(target), %{verb: :cast_spell, program: program})
            end
          },
          %{
            name: "cancel_cast",
            group: :magic,
            description:
              "取消自己正在前摇的施法：第一笔注能前取消不扣能量，之后按进行中的第 k 步结账（扣第 1..k 步）。" <>
                "没有在前摇的施法时回 no_active_cast。",
            en_description:
              "Cancel my spell currently in windup: free before the first energy charge, otherwise settles steps 1..k. Refused with no_active_cast if no cast is in progress. " <>
                "Done: the authority cancelled the windup (data is empty); the original cast_spell then ends with interrupted_cancelled.",
            done:
              "角色 owner 已撤销前摇（data 为空）；原 cast_spell 随后以 interrupted_cancelled 结束" <>
                "（第一笔注能前为拒绝、不扣能量；之后为结算，data.fail_step = k）。",
            params: [],
            sem: %{},
            result_schema: %{},
            build: fn _, _ -> %{verb: :cancel_cast} end
          }
        ]
    end
  end

  # 句柄规格：granularity 只取给定集合（LLM 投影不含 g5）；direction 可空。
  defp handle(granularities),
    do:
      {:map,
       [
         granularity: {:enum, granularities},
         micro: {:tuple, [:integer, :integer, :integer]},
         incarnation: :integer,
         owner: {:tuple, [:integer, :integer]},
         material: :integer,
         direction: {:nullable, {:tuple, [:number, :number, :number]}}
       ]}

  defp target_command(verb, %{tool_id: tool, target: target}, _),
    do: Map.merge(aimed(target), %{verb: verb, tool_id: tool})

  # 句柄拆成命令的 direction（可空；给了就归一化）与 target（身份字段）：use_tool / dismantle / cast_spell 共用。
  defp aimed(target),
    do: %{
      direction: target.direction && unit(target.direction),
      target: Map.delete(target, :direction)
    }

  defp production(:scoop, %{tool_id: tool, target: target}, _) do
    {coord, _slot} = VoxelRegion.Prefab.macro_slot(target.micro)

    %{
      verb: :scoop,
      coord: coord,
      material: target.material,
      tool_id: tool,
      target: Map.delete(target, :direction)
    }
  end

  defp production(verb, args, _),
    do: %{
      verb: verb,
      coord: {args.x, args.y, args.z},
      material: args.material,
      tool_id: args.tool_id
    }

  defp prefab(%{op: :place} = args, _),
    do: %{
      verb: :prefab_place,
      definition_id: args.definition,
      anchor: {args.x, args.y, args.z},
      orientation: args.orientation
    }

  defp prefab(%{op: :remove} = args, _), do: %{verb: :prefab_remove, instance_id: args.instance}

  defp prefab(%{op: :replace} = args, _),
    do: %{verb: :prefab_replace, instance_id: args.instance, definition_id: args.definition}

  # 零向量原样留给 Body 判为不合法。
  defp unit({dx, dy, dz}) do
    length = :math.sqrt(dx * dx + dy * dy + dz * dz)
    if length > 0, do: {dx / length, dy / length, dz / length}, else: {dx, dy, dz}
  end
end
