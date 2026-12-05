# 青岚 MindCore 创世拓荒队登记脚本：运维经 release rpc 执行（核对、命令与停用见 deploy/README.md“青岚 NPC 登记包”）。
#
#   bin/voxim_server rpc 'Code.eval_string(File.read!("<dir>/register_mind_core.exs"), residents_file: "<dir>/residents_mind_core.json")'
#
# `residents_file` 是同目录 `residents_mind_core.json` 在 release 节点上的路径。
# 登记参数的权威定义在 `NpcServer.Registry`（`brain("mind_core", _)`）；本脚本不复制业务校验，
# 仅按幂等顺序完成以下 5 步：
#   0. 登记任何人之前，先读 `VoxelRegion.World.published_prefab_metadata/1` 核对 `designs` 中每项定义；
#   1. 登记首位居民（`brain: "mind_core"`），打印审计行 `npc_qinglan_mind_core_register`；
#   2. 若存在待发布预制体，等待首位居民取得 Scene 会话后发布并读回核对，打印 `npc_qinglan_mind_core_publish`；
#   3. 登记其余居民（支持个人覆盖 `genesis` / `tools` / `groups` / `skills`）；
#   4. 若配置了 `genesis_supply`，通过 `VoxelRegion.World.material_supply/4` 为全员幂等补足丰裕生产材料，
#      打印 `npc_qinglan_mind_core_supply`；
#   5. 若配置了 `party`，通过 `WorldServer.Party.ensure_party/5` 幂等建队并把全员编入同一队伍，
#      打印 `npc_qinglan_mind_core_party`。
#
# 重跑：整份可幂等重跑。同名再登记保持同一 cid；`material_supply` 按 `{cid, supply_id}` 幂等防重；
# `ensure_party` 按 `slug` 复用同一队伍；已同名发布的定义自动跳过。
# 脚本返回 `[{注册名, cid 或 nil, Registry.put/2 的结果}]`。

alias NpcServer.{Body, Registry}
alias VoxelRegion.{Phase, World}

spec = residents_file |> File.read!() |> Jason.decode!()

%{
  "scene_id" => scene_id,
  "tools" => tools,
  "groups" => groups,
  "skills" => skills,
  "designs" => designs,
  "known" => shared_known,
  "residents" => [first | rest]
} = spec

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
    "genesis" => Map.get(resident, "genesis", false),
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
    "npc_qinglan_mind_core_register name=#{name} cid=#{inspect(cid)} " <>
      "genesis=#{inspect(Map.get(resident, "genesis", false))} result=#{inspect(result)}"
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

# 第 4 步：创世丰裕材料补给（幂等按 {cid, supply_id}）。
case Map.get(spec, "genesis_supply") do
  %{
    "supply_id" => supply_id,
    "units_per_material" => units
  } = supply_cfg
  when is_binary(supply_id) and is_integer(units) and units > 0 ->
    include_phase? = Map.get(supply_cfg, "include_phase", false) == true
    props = World.material_catalog(World)
    materials_meta = if is_map(props), do: Map.get(props, :materials, %{}), else: %{}
    {_, first_cid, _} = hd(results)

    production_ids =
      for row <- World.material_balances(World, first_cid),
          is_integer(row.material),
          do: row.material

    target_ids =
      if include_phase? do
        production_ids
      else
        Enum.reject(production_ids, fn id ->
          case Map.get(materials_meta, id) do
            %{} = meta -> Phase.enabled?(meta)
            _ -> false
          end
        end)
      end

    quantities = Map.new(target_ids, &{&1, units})

    for {name, cid, reg_res} <- results do
      case World.material_supply(World, cid, supply_id, quantities) do
        {:ok, seq} ->
          with {:ok, %{pid: pid}} <- reg_res, do: Body.refresh_balances(pid)

          IO.puts(
            "npc_qinglan_mind_core_supply name=#{name} cid=#{cid} supply_id=#{supply_id} " <>
              "materials=#{map_size(quantities)} units=#{units} seq=#{seq}"
          )

        {:error, reason} ->
          raise "为 #{name} (cid=#{cid}) 发放创世材料 #{supply_id} 失败：#{inspect(reason)}"
      end
    end

  nil ->
    :ok
end

# 第 5 步：将拓荒居民编入持久化队伍（WorldServer.Party，跨距离队内聊天）。
case Map.get(spec, "party") do
  %{"slug" => slug, "name" => party_name, "leader" => leader_name}
  when is_binary(slug) and is_binary(party_name) and is_binary(leader_name) ->
    cid_by_name = Map.new(results, fn {name, cid, _} -> {name, cid} end)
    leader_cid = Map.fetch!(cid_by_name, leader_name)
    member_cids = Enum.map(results, fn {_name, cid, _} -> cid end)

    case WorldServer.Party.ensure_party(
           WorldServer.Party,
           slug,
           party_name,
           leader_cid,
           member_cids
         ) do
      {:ok, party} ->
        IO.puts(
          "npc_qinglan_mind_core_party slug=#{slug} party_id=#{party.id} name=#{party.name} " <>
            "leader=#{leader_cid} members=#{inspect(Enum.map(party.members, & &1.cid))}"
        )

      {:error, reason} ->
        raise "编入队伍 #{slug} 失败：#{inspect(reason)}"
    end

  nil ->
    :ok
end

results
