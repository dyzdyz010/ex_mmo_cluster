defmodule VoxelRegion.World.Production do
  @moduledoc """
  全局系统功能：生产：余额、掉落、建造取材与放置、合成、死亡掉落。

  由 `VoxelRegion.World` 拆出的状态函数：输入与返回都是 World 状态，真值归属与调用时机仍由 World 决定。
  """
  require Logger
  alias VoxelRegion.{Liquid, Phase, Protection}
  import VoxelRegion.World.Canonical
  alias VoxelRegion.World.{Observation, Log, Edits, Phases, Liquids}

  @micro VoxelRegion.Spatial.micro_resolution()

  # nil = 这一格的放置记录被清掉；`placed_by` 是按子块嵌套的表（`Canonical.chunk_put/3`）。
  def merge_placed(placed_by, delta),
    do:
      Enum.reduce(delta, placed_by, fn
        {cell, nil}, acc -> chunk_delete(acc, cell)
        {cell, cid}, acc -> chunk_put(acc, cell, cid)
      end)

  # 收据按角色与 World 事务号唯一；nil 表示该条收据已由角色持久化吸收并退休，空角色表一并删除。
  # 创建、退休、日志重放与只读 Replica 共用这一合并语义。
  def merge_food_receipts(receipts, delta) do
    Enum.reduce(delta, receipts, fn {cid, entries}, acc ->
      merged =
        Enum.reduce(entries, Map.get(acc, cid, %{}), fn
          {seq, nil}, map -> Map.delete(map, seq)
          {seq, food}, map -> Map.put(map, seq, food)
        end)

      if map_size(merged) == 0, do: Map.delete(acc, cid), else: Map.put(acc, cid, merged)
    end)
  end

  @doc """
  角色把 `food_cursors` 持久化到 `cursor_seq` 后回执 World 退休 `seq <= cursor_seq` 的进食收据：
  以 `nil` 墓碑写入一笔可回放的 `:system` 事务并广播，使 World、PageStore 与 Replica 同步释出历史收据。
  无待退休条目或写回硬积压时直接返回原状态（幂等）。
  """
  def ack_food_receipts(%{page_store: %{level: :hard}} = state, _cid, _cursor_seq), do: state

  def ack_food_receipts(before, cid, cursor_seq) when is_integer(cursor_seq) and cursor_seq > 0 do
    retired =
      before.food_receipts
      |> Map.get(cid, %{})
      |> Enum.reduce(%{}, fn {seq, _food}, acc ->
        if seq <= cursor_seq, do: Map.put(acc, seq, nil), else: acc
      end)

    if map_size(retired) == 0 do
      before
    else
      delta = %{cid => retired}
      seq = before.seq + 1

      next = %{
        before
        | seq: seq,
          food_receipts: merge_food_receipts(before.food_receipts, delta)
      }

      txn = %{seq: seq, entries: [], coarse: [], food_receipts: delta}

      case Log.append_log(before, next, txn, :system) do
        :ok ->
          next = Log.remember_entry(next, txn)
          Observation.fanout(next, txn)
          next = Observation.fanout_canonical(next, txn, [], [], before)

          Logger.info(
            "voxel_food_receipts_retired seq=#{seq} cid=#{cid} cursor=#{cursor_seq} count=#{map_size(retired)}"
          )

          next

        {:error, reason} ->
          Logger.warning(
            "voxel_food_receipts_retire_failed cid=#{cid} cursor=#{cursor_seq} reason=#{inspect(reason)}"
          )

          before
      end
    end
  end

  def ack_food_receipts(state, _cid, _cursor_seq), do: state

  # Canonical ownership deltas share the transaction with the actual geometry edit.
  # No-op edits retain identity; nil removes a row on both replay backends.
  def ownership_metadata(txn, before, state, cells) do
    Enum.reduce([:placed_by, :macro_owners], txn, fn key, txn ->
      old = Map.fetch!(before, key)
      new = Map.fetch!(state, key)
      get = if key == :placed_by, do: &chunk_get/2, else: &Map.get/2

      delta =
        for cell <- cells,
            get.(old, cell) != get.(new, cell),
            into: %{},
            do: {cell, get.(new, cell)}

      if map_size(delta) == 0, do: txn, else: Map.put(txn, key, delta)
    end)
  end

  def balance_state(state, cid, material) do
    %{
      seq: state.seq,
      material: material,
      balance: Map.get(state.material_balances, {cid, material}, 0),
      cost: build_cost(state, material)
    }
  end

  def drop_table(state, material),
    do: get_in(state, [Access.key(:properties), Access.key(:materials, %{}), material, "drops"])

  # [0, 1) 的确定性骰子；seq + 1 是这一笔事务将要取得的序号。
  def drop_roll(state, {x, y, z}, index) do
    <<n::32, _::binary>> =
      :crypto.hash(
        :sha256,
        <<state.cv::64, state.seq + 1::64, x::64-signed, y::64-signed, z::64-signed, index::16>>
      )

    n / 4_294_967_296
  end

  def build_cost(state, material),
    do:
      get_in(state, [
        Access.key(:properties),
        Access.key(:materials, %{}),
        material,
        "place_units"
      ]) ||
        @micro * @micro * @micro * state.material_units_per_micro

  def settle_material(state, cid, material, delta) do
    key = {cid, material}
    balance = Map.get(state.material_balances, key, 0) + delta

    {%{state | material_balances: Map.put(state.material_balances, key, balance)},
     %{material_balances: %{key => balance}}}
  end

  def supply_materials(before, {cid, _} = key, quantities) do
    {next, balances, inventory, energy, phase_units} =
      Enum.reduce(quantities, {before, %{}, %{}, 0.0, 0}, fn {material, units},
                                                             {s, balances, inventory, energy,
                                                              phase_units} ->
        balance = Map.get(s.material_balances, {cid, material}, 0)
        {s, paid} = settle_material(s, cid, material, units)

        if phase_material?(s, material) do
          m = s.properties.materials[material]
          # 供给指定相态与完整度：环境温度限定在该相态的转变点一侧，
          # 例如液态岩浆和固态冰，新增焓随供给事务记账。
          temperature =
            if Phase.liquid?(material),
              do: max(Phases.phase_ambient(s), m["phase_transition_kelvin"]),
              else: min(Phases.phase_ambient(s), m["phase_transition_kelvin"])

          added = Phase.energy(%{material: material}, units / liquid_capacity(s), m, temperature)
          {e, i} = Phases.inventory_phase(before, cid, material, balance)

          {s, Map.merge(balances, paid.material_balances),
           Map.put(inventory, {cid, material}, {e + added, i + units}), energy + added,
           phase_units + units}
        else
          {s, Map.merge(balances, paid.material_balances), inventory, energy, phase_units}
        end
      end)

    thermal =
      if next.thermal,
        do:
          next.thermal
          |> Map.update(:phase_authored_energy_j, energy, &(&1 + energy))
          |> Map.update(:phase_authored_units, phase_units, &(&1 + phase_units)),
        else: nil

    receipt = %{seq: before.seq + 1, quantities: quantities, phase_energy_j: energy}

    next = %{
      next
      | seq: receipt.seq,
        thermal: thermal,
        material_supplies: Map.put(next.material_supplies, key, receipt),
        phase_inventory: Map.merge(next.phase_inventory, inventory)
    }

    txn = %{
      seq: next.seq,
      entries: [],
      coarse: [],
      material_balances: balances,
      material_supplies: %{key => receipt},
      phase_inventory: inventory,
      thermal: thermal
    }

    case Log.append_log(before, next, txn, :operator) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        Observation.fanout_canonical(next, txn, [], [], before)
        {:reply, {:ok, next.seq}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end

  def build_target(before, actor, request) do
    # Scene 移交会换 Player 与 epoch，同一已鉴权连接的请求序号仍继续递增。
    previous = Map.get(before.build_sessions, actor.gate)

    cond do
      previous != nil and previous.request == request ->
        {:reply, previous.result, before}

      previous != nil and request.client_intent_seq <= previous.request.client_intent_seq ->
        {:reply, {:error, :replayed_build}, before}

      true ->
        result =
          cond do
            request.action == 4 ->
              craft(before, actor, request)

            request.action == 5 ->
              consume(before, actor, request)

            VoxelRegion.Access.authorize_cells(
              {:character, actor.cid},
              before.protection,
              [request.coord],
              :character_intent
            ) != :ok ->
              {:error, :protected_region}

            request.action in [2, 3] ->
              Liquids.transfer_liquid(before, actor, request)

            true ->
              build_material(before, actor, request)
          end

        if match?({:error, {:pages_missing, _}}, result) do
          {:reply, result, before}
        else
          {reply, state} =
            case result do
              {:ok, state} -> {{:ok, state.seq}, state}
              {:error, _} = error -> {error, before}
            end

          unless previous != nil, do: Process.monitor(actor.gate)

          state = %{
            state
            | build_sessions:
                Map.put(state.build_sessions, actor.gate, %{request: request, result: reply})
          }

          {:reply, reply, state}
        end
    end
  end

  @doc """
  进食门（生产意图 action 5 能不能吃这一份）：目录有可食轴 `food` 且是本世界的生产材料，否则 `:not_edible`；
  角色余额至少一份（一份 = `build_cost/2`，即目录 `place_units`），否则 `:insufficient_material`。可行时 `{:ok, %{food:, units:}}`。
  提交（`consume/3`）与只读查询（`feasible/2`）共用这一处判定，条件只写在这里。
  """
  def consumable(state, cid, material) do
    food = get_in(state, [Access.key(:properties), Access.key(:materials, %{}), material, "food"])
    units = build_cost(state, material)

    cond do
      food == nil or material not in state.production_materials -> {:error, :not_edible}
      balance_state(state, cid, material).balance < units -> {:error, :insufficient_material}
      true -> {:ok, %{food: food, units: units}}
    end
  end

  @doc """
  合成门（生产意图 action 4 能不能合成这一份）：产物行有配方 `recipe_inputs` 且产物是本世界的生产材料，否则 `:unknown_recipe`；
  配方的**每一条**输入都按角色的真实余额比较（输入本身是不是生产材料不论，没有余额即 0），任一条不够即
  `:insufficient_material`。可行时 `{:ok, 产物目录行}`。提交（`craft/3`）与只读查询（`feasible/2`）共用这一处判定。
  """
  def craftable(state, cid, material) do
    product = Map.get(state.properties.materials, material, %{})

    cond do
      not Map.has_key?(product, "recipe_inputs") or material not in state.production_materials ->
        {:error, :unknown_recipe}

      Enum.any?(
        product["recipe_inputs"],
        &(balance_state(state, cid, &1["material_id"]).balance < &1["units"])
      ) ->
        {:error, :insufficient_material}

      true ->
        {:ok, product}
    end
  end

  @doc """
  只读（`VoxelRegion.World.production_options/2`）：某角色此刻能吃一份、能合成一次的材料。逐个生产材料（材料号升序）过
  `consumable/3` 与 `craftable/3`——与提交同一判定，不另写条件；两道门都要求生产材料，所以只看生产材料不漏项。
  返回 `%{seq:, eat: [%{material:, name:, units:}], craft: [%{material:, name:, inputs: [%{material:, units:}], units:}]}`：
  `seq` 是读到的事务位置；`name` 是目录 `display_name`（没有为 nil）；进食的 `units` 是一份，合成的 `inputs` 按配方原序、
  `units` 是一次合成的产物单位。不改世界。执行时 World 仍按提交那一刻的状态重新裁决。
  """
  def feasible(state, cid) do
    materials = Enum.sort(state.production_materials)

    eat =
      for material <- materials,
          {:ok, %{units: units}} <- [consumable(state, cid, material)],
          do: %{material: material, name: display_name(state, material), units: units}

    craft =
      for material <- materials,
          {:ok, product} <- [craftable(state, cid, material)],
          do: %{
            material: material,
            name: product["display_name"],
            inputs:
              Enum.map(
                product["recipe_inputs"],
                &%{material: &1["material_id"], units: &1["units"]}
              ),
            units: product["recipe_units"]
          }

    %{seq: state.seq, eat: eat, craft: craft}
  end

  defp display_name(state, material),
    do:
      get_in(state, [
        Access.key(:properties),
        Access.key(:materials, %{}),
        material,
        "display_name"
      ])

  # 全局系统功能（身体闭环 H1）：进食 = 生产意图 action 5，material = 可食材料（目录“可食”轴 food），一次吃一株 = place_units。
  # 余额足额才扣一株（`consumable/3`）；food_ledger 记累计吃掉的单位，营养收据与扣料同笔持久化。
  # Scene 从 canonical snapshot/delta 按本角色的 World 游标吸收收据，身体真值仍在 Scene。
  def consume(before, actor, request) do
    case consumable(before, actor.cid, request.material) do
      {:error, _} = refused ->
        refused

      {:ok, %{food: food, units: units}} ->
        {state, paid} = settle_material(before, actor.cid, request.material, -units)
        ledger = Map.update(state.food_ledger, request.material, units, &(&1 + units))
        seq = before.seq + 1

        receipts = %{
          actor.cid => %{seq => %{protein_g: food["protein_g"], energy_j: food["energy_j"]}}
        }

        next = %{
          state
          | seq: seq,
            food_ledger: ledger,
            food_receipts: merge_food_receipts(state.food_receipts, receipts)
        }

        txn = %{
          seq: next.seq,
          entries: [],
          coarse: [],
          material_balances: paid.material_balances,
          food_ledger: ledger,
          food_receipts: receipts
        }

        case Log.append_log(before, next, txn, {:character, actor.cid}) do
          :ok ->
            next = Log.remember_entry(next, txn)
            Observation.fanout(next, txn)
            Observation.fanout_canonical(next, txn, [], [], before)

            Logger.info(
              "voxel_consume seq=#{next.seq} cid=#{actor.cid} material=#{request.material} units=#{units} protein_g=#{food["protein_g"]} energy_j=#{food["energy_j"]}"
            )

            {:ok, next}

          error ->
            error
        end
    end
  end

  # 全局系统功能（R8-04 增量 2）：黑盒构件只能按目录配方从库存合成（生产意图 action 4，material = 产物，一次一份）。
  # 输入全部足额（`craftable/3`）才整笔扣减、产物入库；合成账 craft_ledger 记各材料累计净变化。拆掉产物只返还产物本身（不可拆回原料）。
  def craft(before, actor, request) do
    with {:ok, product} <- craftable(before, actor.cid, request.material) do
      delta =
        Map.put(
          Map.new(product["recipe_inputs"], &{&1["material_id"], -&1["units"]}),
          request.material,
          product["recipe_units"]
        )

      convert(before, actor, delta, "voxel_craft", "product=#{request.material}")
    end
  end

  # 全局系统功能（Items 增量 1，Voxim Docs/Items.md §3.2）：徒手分选 = 生产意图 action 6，material = 混合矿（目录 composition），
  # 一次一份 = 一微格（每微格单位），不足一份的零头保留。Player 是读条 owner（同信标）：开始时 `sort_windup/3` 只校验并给读条秒数，
  # 读条结束时 `sort/3` 重新校验，整笔扣一份矿、按成分入库，与合成同记 craft_ledger。
  def sort_windup(state, actor, request) do
    with {:ok, tool, _ore} <- sortable(state, actor, request), do: {:ok, tool["windup_base_s"]}
  end

  def sort(before, actor, request) do
    with {:ok, _tool, ore} <- sortable(before, actor, request) do
      delta =
        Map.put(
          Map.new(ore["composition"], &{&1["material_id"], &1["units"]}),
          request.material,
          -before.material_units_per_micro
        )

      convert(before, actor, delta, "voxel_sort", "ore=#{request.material}")
    end
  end

  defp sortable(state, actor, request) do
    tool = state.properties.tools[request.tool_id]
    ore = Map.get(state.properties.materials, request.material, %{})

    cond do
      not match?(%{"action" => "ore.sort"}, tool) ->
        {:error, :invalid_tool}

      not Map.has_key?(ore, "composition") or request.material not in state.production_materials ->
        {:error, :not_sortable}

      balance_state(state, actor.cid, request.material).balance < state.material_units_per_micro ->
        {:error, :insufficient_material}

      true ->
        {:ok, tool, ore}
    end
  end

  # 库存内多材料转换（合成、分选）：各材料余额按 delta 结算，craft_ledger 记各材料累计净变化，一笔日志提交。
  defp convert(before, actor, delta, event, detail) do
    {state, balances} =
      Enum.reduce(delta, {before, %{}}, fn {material, units}, {s, balances} ->
        {s, paid} = settle_material(s, actor.cid, material, units)
        {s, Map.merge(balances, paid.material_balances)}
      end)

    ledger =
      Enum.reduce(delta, state.craft_ledger, fn {material, units}, l ->
        Map.update(l, material, units, &(&1 + units))
      end)

    next = %{state | seq: before.seq + 1, craft_ledger: ledger}

    txn = %{
      seq: next.seq,
      entries: [],
      coarse: [],
      material_balances: balances,
      craft_ledger: ledger
    }

    case Log.append_log(before, next, txn, {:character, actor.cid}) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        Observation.fanout_canonical(next, txn, [], [], before)
        Logger.info("#{event} seq=#{next.seq} cid=#{actor.cid} #{detail} delta=#{inspect(delta)}")
        {:ok, next}

      error ->
        error
    end
  end

  # 身体闭环 H2（Voxim Docs/Magic.md §6.10，用户 2026-09-26 定）：死亡掉落。
  # 死亡点 = 脚所在宏格；死者在该格不被地块保护许可（他人地块 / 保留区）则不掉。确定性掷骰 `drop_roll(死亡格, 0)` <
  # 概率 `death_drop_probability`（启动参数，默认 0 = 不掉，用户 2026-09-27 定先留接口）才掉。候选 = 死者余额 ≥ 1/8 m³、且 1/8 m³ 在世界里有现成形态的可放置材料：散体（有休止阈值）
  # 倾倒成一格 1/8 m³ 的量（与玩家倾倒同一提交 `move_flowing/6`）；单次放置量恰为 1/8 m³ 的材料（花草）放置成一格
  # （与放置同一提交）。整格材料（石、土、木等，一次放置 = 1 m³）没有 1/8 m³ 的世界形态，不参选。候选按材料 id 排序，
  # `drop_roll(死亡格, 1)` 选一种；落点 = 死亡格周围 3×3×3 按（距离²、y、x、z）排序的第一个许可、非细分的空气格
  # （散体还须在流动域内，花草还须有草 / 苔 / 土托底）。余额同量扣除。返回 `{日志字段, state}`。
  def death_drop(state, cid, {fx, fy, fz}) do
    cell = {floor(fx), floor(fy), floor(fz)}
    eighth = div(liquid_capacity(state), 8)
    roll = drop_roll(state, cell, 0)

    candidates =
      state.material_balances
      |> Enum.flat_map(fn
        {{^cid, material}, balance} when balance >= eighth ->
          case drop_form(state, material, eighth) do
            nil -> []
            form -> [{material, form}]
          end

        _ ->
          []
      end)
      |> Enum.sort()

    cond do
      not VoxelRegion.Access.writable?({:character, cid}, state.protection, [cell]) ->
        {%{outcome: :protected, cell: cell}, state}

      roll >= state.death_drop_probability ->
        {%{outcome: :no_drop, cell: cell, roll: roll}, state}

      candidates == [] ->
        {%{outcome: :no_material, cell: cell, roll: roll}, state}

      true ->
        {material, form} =
          Enum.at(candidates, floor(drop_roll(state, cell, 1) * length(candidates)))

        facts = %{cell: cell, roll: roll, material: material, units: eighth}

        case drop_cell(state, cid, cell, material, form) do
          {nil, state} ->
            {Map.put(facts, :outcome, :no_space), state}

          {target, state} ->
            committed =
              if form == :pour,
                do: Liquids.move_flowing(state, cid, target, material, 3, eighth),
                else: death_place(state, cid, target, material)

            case committed do
              {:ok, next} ->
                {Map.merge(facts, %{outcome: :dropped, target: target, seq: next.seq}), next}

              {:error, reason} ->
                {Map.merge(facts, %{outcome: :rejected, target: target, reason: reason}), state}
            end
        end
    end
  end

  def drop_form(state, material, eighth) do
    cond do
      material not in state.production_materials or Phase.liquid?(material) -> nil
      loose_material?(state, material) and Liquids.liquid_enabled?(state) -> :pour
      not loose_material?(state, material) and build_cost(state, material) == eighth -> :place
      true -> nil
    end
  end

  def drop_cell(state, cid, {x, y, z}, material, form) do
    offsets =
      Enum.sort_by(
        for(dx <- -1..1, dy <- -1..1, dz <- -1..1, do: {dx, dy, dz}),
        fn {dx, dy, dz} -> {dx * dx + dy * dy + dz * dz, dy, dx, dz} end
      )

    Enum.reduce_while(offsets, {nil, state}, fn {dx, dy, dz}, {nil, s} ->
      c = {x + dx, y + dy, z + dz}

      if VoxelRegion.Access.writable?({:character, cid}, s.protection, [c]) and
           not Map.has_key?(s.refined, c) and
           (form == :place or Liquids.liquid_inside?(c, s.liquid_bounds)) do
        case cell_value(s, 0, c) do
          {:ok, {0, _}, s} ->
            if form == :pour or
                 match?({:ok, _}, plant_support(s, %{material: material, coord: c})),
               do: {:halt, {c, s}},
               else: {:cont, {nil, s}}

          {_, _, s} ->
            {:cont, {nil, s}}
        end
      else
        {:cont, {nil, s}}
      end
    end)
  end

  def death_place(state, cid, cell, material) do
    {state, settlement} = settle_material(state, cid, material, -build_cost(state, material))

    Edits.apply_batch(
      state,
      {:character, cid},
      [{cell, material}],
      false,
      Map.put(settlement, :placed, %{cell => cid})
    )
  end

  def build_material(before, actor, request) do
    with :ok <-
           if(
             request.action == 1 and not Phase.liquid?(request.material) and
               request.material in before.production_materials,
             do: :ok,
             else: {:error, :unknown_resource}
           ),
         # 只有带射程的工具能放置（徒手分选 ore.sort 没有射程，回 invalid_tool）。
         range when is_number(range) <-
           VoxelRegion.World.Tools.tool_range(before, request.tool_id),
         :ok <- build_reach(actor.eye, request.coord, range),
         :ok <-
           if(
             balance_state(before, actor.cid, request.material).balance >=
               build_cost(before, request.material),
             do: :ok,
             else: {:error, :insufficient_material}
           ),
         :ok <-
           if(
             phase_material?(before, request.material) and
               elem(
                 Phases.inventory_phase(
                   before,
                   actor.cid,
                   request.material,
                   balance_state(before, actor.cid, request.material).balance
                 ),
                 1
               ) <= 0, do: {:error, :broken_material}, else: :ok),
         false <- Map.has_key?(before.refined, request.coord),
         {:ok, {old, _}, state} <- cell_value(before, 0, request.coord),
         :ok <-
           VoxelRegion.World.BodyAdmission.check_macro(actor, request.coord, request.material),
         {:ok, state} <- plant_support(state, request),
         {:ok, state, displaced, displacement} <- displace_for_build(state, request.coord, old),
         :ok <-
           VoxelRegion.World.CircuitAdmission.macro(
             before,
             state,
             request.coord,
             request.material,
             actor.cid,
             state.circuit_component_limit
           ) do
      {state, settlement} =
        settle_material(
          state,
          actor.cid,
          request.material,
          -build_cost(state, request.material)
        )

      # 溯源：这一格是 actor 花自己的材料放下的。
      settlement =
        settlement
        |> Map.put(:placed, %{request.coord => actor.cid})
        |> Map.merge(
          Observation.operation_metadata(before, actor, request, 2, %{
            material: request.material,
            micro: Observation.center_micro(request.coord)
          })
        )

      if phase_material?(state, request.material) do
        cost = liquid_capacity(state)
        balance = balance_state(before, actor.cid, request.material).balance
        carried = Phases.inventory_phase(before, actor.cid, request.material, balance)
        {portion, remaining} = Phase.transfer({0, 0}, carried, balance, cost, :pour)
        inventory = %{{actor.cid, request.material} => remaining}
        state = %{state | phase_inventory: Map.merge(state.phase_inventory, inventory)}
        # Inventory Ice stays solid; any later thermal phase completion is ordinary simulation.
        Edits.apply_batch(
          state,
          {:character, actor.cid},
          displaced ++ [{request.coord, request.material}],
          false,
          Map.merge(settlement, %{
            liquid_changes: Map.put(displacement.liquid_changes, request.coord, cost),
            phase_values: Map.put(displacement.phase_values, request.coord, portion),
            phase_inventory: inventory
          })
        )
      else
        Edits.apply_batch(
          state,
          {:character, actor.cid},
          displaced ++ [{request.coord, request.material}],
          false,
          Map.merge(settlement, displacement)
        )
      end
    else
      true -> {:error, :occupied}
      {:ok, _, _} -> {:error, :occupied}
      {:error, reason} -> {:error, reason}
    end
  end

  # 地面花草只能种在草、苔或土上；其余材料不看下方。
  def plant_support(state, %{material: material, coord: {x, y, z}}) when material in 32..39 do
    case cell_value(state, 0, {x, y - 1, z}) do
      {:ok, {below, _}, state} when below in [1, 3, 7] ->
        if(is_map_key(state.refined, {x, y - 1, z}),
          do: {:error, :unsupported},
          else: {:ok, state}
        )

      {:ok, _, _} ->
        {:error, :unsupported}

      {:error, reason, _} ->
        {:error, reason}
    end
  end

  def plant_support(state, _request), do: {:ok, state}

  # 先形成完整不可变计划，再与扣料及实体放置共同提交；拒绝时不留下部分排液。
  def displace_for_build(state, _cell, 0),
    do: {:ok, state, [], %{liquid_changes: %{}, phase_values: %{}}}

  # 地面花草可被替换：建造直接覆盖，不产生排液。
  def displace_for_build(state, _cell, material) when material in 32..39,
    do: {:ok, state, [], %{liquid_changes: %{}, phase_values: %{}}}

  def displace_for_build(state, cell, material) do
    if Phase.liquid?(material) and Liquids.liquid_enabled?(state) and
         Liquids.liquid_inside?(cell, state.liquid_bounds) do
      cells =
        cell
        |> then(&Liquid.neighborhood([&1]))
        |> Enum.filter(&Liquids.liquid_inside?(&1, state.liquid_bounds))

      {open, water, state} = Liquids.liquid_cells(state, cells, material)
      # 建造排液不排进持有者不同的格。
      with {:ok, changes, flows} <-
             Liquid.displace(
               water,
               cell,
               liquid_capacity(state),
               state.liquid_bounds,
               &(Map.fetch!(open, &1) and Protection.same_holder?(state.protection, cell, &1))
             ) do
        {values, state} = Phases.phase_values(state, Map.keys(changes))

        values =
          if Phases.finite_enabled?(state), do: Phase.transport(values, water, flows), else: %{}

        edits = for {to, _} <- changes, to != cell, do: {to, material}
        {:ok, state, edits, %{liquid_changes: changes, phase_values: values}}
      end
    else
      {:error, :occupied}
    end
  end

  def build_reach(eye, coord, range) do
    squared =
      Enum.zip(Tuple.to_list(eye), Tuple.to_list(coord))
      |> Enum.reduce(0.0, fn {a, b}, sum -> sum + (a - b - 0.5) * (a - b - 0.5) end)

    if squared <= range * range, do: :ok, else: {:error, :out_of_reach}
  end
end
