# 青岚 MindCore 首批 3 位 NPC 登记脚本：运维经 release rpc 执行（核对、命令与停用见 deploy/README.md“青岚 NPC 登记包”）。
#
#   bin/voxim_server rpc 'Code.eval_string(File.read!("<dir>/register_mind_core.exs"), residents_file: "<dir>/residents_mind_core.json")'
#
# `residents_file` 是同目录 `residents_mind_core.json` 在 release 节点上的路径。
# 登记参数的权威定义在 `NpcServer.Registry`（`brain("mind_core", _)`）；本脚本不复制业务校验，
# 仅把 JSON 数据拼装成 `Registry.put/2` 入参并按与 `register.exs` 一致的幂等顺序发布 `designs` 中的预制体定义：
#   0. 登记任何人之前，先读 `VoxelRegion.World.published_prefab_metadata/1` 核对 `designs` 中每项定义：
#      - 尚未发布 → 待第 2 步以首位居民会话发布；
#      - 已以同名发布 → 跳过发布；
#      - 已以空名或不同名字发布 → 立即 raise，一人不登记（World 保留首个发布名，重发无法改名）。
#   1. 登记首位居民（`brain: "mind_core"`），打印审计行 `npc_qinglan_mind_core_register`。
#   2. 若存在待发布的预制体定义，最多等待 30 秒取得首位居民的正式 Scene 会话（`NpcServer.Body.skill_context/1`），
#      逐项调用 `World.prefab_definition/2` 与 `World.publish_prefab/4` 发布并读回校验，打印 `npc_qinglan_mind_core_publish`。
#   3. 登记其余居民；任一人返回 `{:error, _}` 时先打印各人结果行再统一 raise（rpc 非零退出）。
#
# 重跑：整份可幂等重跑。同名再登记保持同一 cid，重启 Body（MindCore 从 PG 恢复已持久化的 Store），
# 第 0 步已同名发布的定义自动跳过。
# 脚本返回 `[{注册名, cid 或 nil, Registry.put/2 的结果}]`。

alias NpcServer.{Body, Registry}
alias VoxelRegion.World

%{
  "scene_id" => scene_id,
  "tools" => tools,
  "groups" => groups,
  "skills" => skills,
  "designs" => designs,
  "known" => shared_known,
  "residents" => [first | rest]
} = residents_file |> File.read!() |> Jason.decode!()

published_names = fn world, id_bin ->
  for row <- World.published_prefab_metadata(world),
      row.id == id_bin,
      do: {row.name, row.publisher}
end

# 第 0 步：在登记任何人之前核对所有预制体定义的发布状态与命名冲突。
design_plan =
  for %{"id" => hex, "name" => name} <- designs do
    if not is_binary(name) or String.trim(name) == "" do
      raise "designs 中的定义 #{inspect(hex)} 缺少非空 name，一人未登记"
    end

    id_bin = Base.decode16!(hex, case: :lower)

    publish? =
      case published_names.(World, id_bin) do
        [] ->
          true

        [{^name, _}] ->
          false

        [{"", _}] ->
          raise "定义 #{hex} 已以空名发布，MindCore 无法按名引用；只能更换定义。一人未登记"

        [{other, _}] ->
          raise "定义 #{hex} 已以 #{inspect(other)} 发布，World 保留首个发布名；" <>
                  "请将 residents_mind_core.json 中 designs 的 name 改为 #{inspect(other)} 后重跑。一人未登记"
      end

    %{hex: hex, id_bin: id_bin, name: name, publish?: publish?}
  end

register = fn %{
                "name" => name,
                "spawn" => [x, y, z],
                "who" => who,
                "persona" => persona
              } = resident ->
  known =
    case Map.get(resident, "known_extra") do
      extra when is_binary(extra) and extra != "" -> shared_known <> " " <> extra
      _ -> shared_known
    end

  params = %{
    "who" => who,
    "persona" => persona,
    "known" => known,
    "designs" => designs,
    "roles" => Map.get(resident, "roles", []),
    "concerns" => Map.get(resident, "concerns", []),
    "tools" => Map.get(resident, "tools", tools),
    "groups" => Map.get(resident, "groups", groups),
    "skills" => Map.get(resident, "skills", skills)
  }

  result =
    Registry.put(name, %{
      scene_id: scene_id,
      spawn: {x, y, z},
      brain: "mind_core",
      params: params
    })

  cid = with {:ok, %{cid: cid}} <- result, do: cid, else: (_ -> nil)

  IO.puts(
    "npc_qinglan_mind_core_register name=#{name} cid=#{inspect(cid)} result=#{inspect(result)}"
  )

  {name, cid, result}
end

await_session = fn await, name, pid, tries ->
  case Body.skill_context(pid) do
    {:ok, context} ->
      context

    {:error, reason} when tries == 0 ->
      raise "#{name} 的 Body 30 秒内未取得 Scene 会话（#{inspect(reason)}）；#{name} 已登记，未发布、未登记其余居民"

    {:error, _} ->
      Process.sleep(250)
      await.(await, name, pid, tries - 1)
  end
end

# 第 1 步：登记首位居民。
{first_name, _, first_result} = registered_first = register.(first)

pid =
  case first_result do
    {:ok, %{pid: pid}} -> pid
    error -> raise "#{first_name} 登记失败（#{inspect(error)}），未发布、未登记其余居民"
  end

# 第 2 步：若存在待发布定义，等待首位居民取得 Scene 会话后发布并读回核对。
if Enum.any?(design_plan, & &1.publish?) do
  context = await_session.(await_session, first_name, pid, 120)

  for %{hex: hex, id_bin: id_bin, name: name, publish?: publish?} <- design_plan do
    if publish? do
      with {:ok, bytes} <- World.prefab_definition(context.world, id_bin),
           {:ok, ^id_bin} <- World.publish_prefab(context.world, context.actor, bytes, name) do
        :ok
      else
        error ->
          raise "以 #{first_name} 的会话发布 #{hex} 为 #{inspect(name)} 失败：#{inspect(error)}。" <>
                  "#{first_name} 已登记并在跑，未登记其余居民"
      end
    end

    [{^name, publisher}] = published_names.(context.world, id_bin)

    IO.puts(
      "npc_qinglan_mind_core_publish definition=#{hex} name=#{inspect(name)} " <>
        "action=#{if publish?, do: "published", else: "already_published"} publisher=#{publisher}"
    )
  end
else
  for %{hex: hex, id_bin: id_bin, name: name} <- design_plan do
    [{^name, publisher}] = published_names.(World, id_bin)

    IO.puts(
      "npc_qinglan_mind_core_publish definition=#{hex} name=#{inspect(name)} " <>
        "action=already_published publisher=#{publisher}"
    )
  end
end

# 第 3 步：登记其余居民。
results = [registered_first | Enum.map(rest, register)]
failed = for {name, nil, result} <- results, do: {name, result}

if failed != [] do
  raise "登记失败 #{length(failed)} 人：#{inspect(failed)}（其余已登记，见上面每人一行）"
end

results
