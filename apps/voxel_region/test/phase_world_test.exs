defmodule VoxelRegion.PhaseWorldTest do
  @moduledoc "Test-only: phase uses real tool, thermal, quantity, collision and journal seams."
  use ExUnit.Case, async: false
  @moduletag :b7
  alias VoxelRegion.{World,Phase,Damage,CollisionSource}
  alias VoxelRegion.TestSupport.{Source,Actor,Log}
  @capacity 2_097_152
  @quarter div(@capacity,4)
  # 格值完整度是整数（单位 = 数量单位/1024，Kernel.round 四舍五入，见 Phase）：满格 q = 2^21 的 78 % HP
  # 为 round(0.78 × 2^31) = round(1 675 037 245.44) = 1 675 037 245，写回 HP = 100 × 1 675 037 245 / 2^31。
  @integrity78 1_675_037_245
  @hp78 100 * @integrity78 / 2_147_483_648
  # 512 个微格各 4096 单位、78 % HP：round(0.78 × 4096 × 1024) = round(3 271 557.12) = 3 271 557，合入宏格共 512 × 3 271 557。
  @micro_hp78 100 * 512 * 3_271_557 / 2_147_483_648

  defmodule DatabaseMetadataLog do
    @moduledoc "只测试：经过正式数据库行编码，再以独立文件模拟持久存储和冷恢复。"
    defdelegate open(path,version),to: Log
    defdelegate replay(path),to: Log
    defdelegate prefix(path),to: Log
    defdelegate clear_unpublished(path,prefix),to: Log
    defdelegate write_pages(path,cut,rows),to: Log
    # 只测试：登记了停点时，发布切点前把写回进程停在发布点（报 `{:holding_publish, 写回进程, 切点}`，收到 `:continue` 再发布）。
    def publish(path,cut,rows,globals) do
      case :persistent_term.get({__MODULE__,:hold},nil) do
        owner when is_pid(owner) ->
          :persistent_term.erase({__MODULE__,:hold})
          send(owner,{:holding_publish,self(),cut})
          receive do :continue -> :ok end
        _ -> :ok
      end
      Log.publish(path,cut,rows,globals)
    end
    defdelegate load(path),to: Log
    defdelegate load_head(path, code), to: Log
    defdelegate read_pages(path, keys, fragments), to: Log
    defdelegate locate(path, ids), to: Log
    defdelegate page_keys(path), to: Log
    defdelegate collect(path,prefix,limit),to: Log
    def append(path,txn),do: Log.append(path,roundtrip(txn))
    def checkpoint(path,txn),do: Log.checkpoint(path,roundtrip(txn))
    defp roundtrip(txn) do
      [restored]=txn |> VoxelRegion.OverlayLog.rows() |> VoxelRegion.OverlayLog.transactions()
      restored
    end
  end

  defmodule HoldCheckpointThermal do
    @moduledoc "只测试：在现有日志处定序热内核与检查点计算，不改变真值或替换计算。"
    def log(%{msg: {:string, text}, meta: %{pid: emitter}}, %{config: %{owner: owner, gate: gate}}) do
      text = IO.chardata_to_string(text)
      cond do
        String.starts_with?(text, "voxel_thermal_kernel ") and
            :atomics.compare_exchange(gate, 1, 1, 0) == :ok ->
          send(owner, {:thermal_kernel, self(), emitter})
          receive do :continue_thermal -> :ok end

        # 切点发布 = World 收到“已发布”、退休前缀之后打的那一行（只观察，不阻塞 World）。
        String.starts_with?(text, "voxel_page_cut seq=") ->
          send(owner, {:checkpoint_finished, emitter})

        true -> :ok
      end
      :ok
    end
    def log(_, _), do: :ok
  end

  # 直接边界：若compact冻结半步热状态，或finish把前缀属性/余额写回当前状态，本例必须失败。
  # 使用正常作者入口、真实NIF热分步和工具裁决；基底、角色与文件存储沿本文件显式替身。
  for trigger <- [:manual, :timer] do
    @tag :empty_inventory
    @tag :database_metadata
    @tag :checkpoint_thermal
    test "#{trigger} checkpoint waits for natural thermal commit and preserves property suffix", c do
      assert {:ok, _} = World.apply_edit(c.w, {63,1,2}, 16)
      assert {:ok, _} = operate(c, 19, 1)
      initial = row(c.w, {63,1,2})
      heat = Path.join(c.root, "checkpoint-heat.json")
      File.write!(heat, Jason.encode!(%{classification: "Test-only", source_macro: [63,1,2],
        ambient_kelvin: 293.15, environment_w_per_m2_k: 0.01, tolerance_kelvin: 1.0,
        emissivity: 0.0, view_range_cells: 8, power_w: 1.0, energy_j: 0.25}))
      assert :ok = World.thermal_experiment(c.w, heat)
      before = observe(c.w)
      # 只读取得真实切点计时器身份，提前投递同一到期事件；不改写World state。
      timer = :sys.get_state(c.w).page_store.timer
      assert is_reference(timer)
      gate = :atomics.new(2, signed: false)
      :atomics.put(gate, 1, 1)
      :atomics.put(gate, 2, 1)
      logger_level = Logger.level()
      Logger.configure(level: :info)
      :ok = :logger.add_handler(:checkpoint_thermal, HoldCheckpointThermal,
        %{level: :info, config: %{owner: self(), gate: gate}})
      on_exit(fn ->
        :logger.remove_handler(:checkpoint_thermal)
        Logger.configure(level: logger_level)
      end)
      send(c.w, :thermal_tick)
      world = c.w
      assert_receive {:thermal_kernel, ^world, ^world}, 5_000
      task = if unquote(trigger) == :manual do
        task = Task.async(fn -> receive do :start -> World.compact(world) end end)
        caller = task.pid
        :erlang.trace(caller, true, [:send])
        send(caller, :start)
        assert_receive {:trace, ^caller, :send, {:"$gen_call", _, {:page_request, _, :compact}}, ^world}, 1_000
        :erlang.trace(caller, false, [:send])
        task
      else
        send(world, {:timeout, timer, :page_cut})
        nil
      end
      :persistent_term.put({DatabaseMetadataLog,:hold},self())
      send(world, :continue_thermal)
      # 切点只在热提交的自然边界开；写回停在发布点期间 World 照常提交后缀。
      assert_receive {:holding_publish, worker, prefix}, 5_000
      try do
        refute worker == world
        committed = observe(world)
        assert prefix == committed.seq
        assert prefix > before.seq
        assert_in_delta committed.thermal.elapsed_s - before.thermal.elapsed_s, 0.5, 1.0e-12
        assert_in_delta committed.thermal.supplied_j - before.thermal.supplied_j, 0.25, 1.0e-12
        refute committed.thermal.active
        heated = row(world, {63,1,2})
        assert heated.temperature_kelvin > initial.temperature_kelvin
        assert {:ok, _} = operate(c, 19, 2)
        attacked = row(world, {63,1,2})
        assert attacked.hp < heated.hp
        assert {:ok, supply_seq} = World.material_supply(world, 1001, "checkpoint-suffix", %{15 => 7})
        suffix = World.entries_after(world, prefix)
        assert length(suffix) == 2
        assert Enum.all?(suffix, &(&1.entries == [] and &1.coarse == []))
        saved = observe(world)
        assert saved.material_balances[{1001,15}] == 7
        send(worker, :continue)
        if task, do: assert(Task.await(task, 5_000) == :ok)
        assert_receive {:checkpoint_finished, ^world}, 5_000
        after_checkpoint = observe(world)
        assert Map.take(after_checkpoint, [:seq, :damage, :thermal, :phase_inventory, :material_balances]) ==
          Map.take(saved, [:seq, :damage, :thermal, :phase_inventory, :material_balances])
        # 页表里切点 prefix 的版本就是提交边界上的值：全局热账没有半步，热过的属性行在页里；后缀留在保留历史。
        {backend, handle} = :sys.get_state(world).log
        loaded = backend.load(handle)
        assert loaded.prefix == prefix
        globals = VoxelRegion.OverlayLog.term(loaded.globals).value
        ledger = [:elapsed_s, :supplied_j, :environment_j, :active]
        assert Map.take(globals.thermal, ledger) == Map.take(committed.thermal, ledger)
        paged = for row <- loaded.segments, {{:chunk, :damage, _}, rows} <- [VoxelRegion.World.Pages.unit_value(row)], {_, t} <- rows, do: t
        assert Enum.any?(paged, &(&1 == heated))
        assert World.entries_after(world, prefix) == suffix
        stop_supervised!(World)
        recovered = start_supervised!({World, c.opts})
        assert Map.take(observe(recovered), [:seq, :damage, :thermal, :phase_inventory, :material_balances]) ==
          Map.take(saved, [:seq, :damage, :thermal, :phase_inventory, :material_balances])
        assert {:ok, ^supply_seq} = World.material_supply(recovered, 1001, "checkpoint-suffix", %{15 => 7})
      after
        send(worker, :continue)
        :persistent_term.erase({DatabaseMetadataLog,:hold})
        :logger.remove_handler(:checkpoint_thermal)
      end
    end
  end

  # 只测试：每例独占 World；窗口覆盖作者样本与热/液体传播区，角色仅 1001。
  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [1001], {{-1,-1,-1},{5,2,2}})

  setup context do
    root=Path.join(System.tmp_dir!(),"b7_phase_#{System.pid()}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    catalog=Path.join(root,"catalog.json")
    data=Jason.decode!(File.read!(VoxelRegion.TestSupport.catalog()))
    materials=Enum.map(data["materials"],fn m->
      if m["material_id"] in [20,21],do: Map.merge(m,%{
        "phase_peer_material_id"=>if(m["material_id"]==20,do: 21,else: 20),
        "phase_transition_kelvin"=>273.15,"latent_heat_per_macro_j"=>334_000_000.0,
        "heat_capacity_per_macro"=>if(m["material_id"]==20,do: 1_930_000.0,else: 4_180_000.0),
        "thermal_conductivity"=>if(m["material_id"]==20,do: 22.0,else: 6.0),"heat_resistance_kelvin"=>1_000_000.0}),else: m
    end)
    materials = if context[:database_metadata], do: Enum.map(materials, fn m ->
      if m["material_id"] in [13,22], do: Map.merge(m,%{
        "phase_peer_material_id" => if(m["material_id"]==13,do: 22,else: 13),
        "phase_transition_kelvin" => 1273.15,"latent_heat_per_macro_j" => 400_000_000.0,
        "heat_capacity_per_macro" => 3_000_000.0,
        "thermal_conductivity" => 0.0,"heat_resistance_kelvin" => 1_000_000.0}), else: m
    end), else: materials
    tools=for {id,action} <- [{11,"liquid.scoop"},{12,"liquid.pour"},{13,"phase.cool"},{14,"phase.heat"}],do:
      %{"tool_id"=>id,"id"=>action,"action"=>action,"power"=>1,"range_macro"=>8,"interval_seconds"=>0.1,
        "liquid_transfer_units"=>if(id==12,do: Map.get(context,:water_units,@quarter),else: @quarter),"fuel_material_id"=>15,"fuel_units"=>1,
        "cooling_energy_j"=>60_000_000.0,"heat_energy_j"=>if(context[:native_phase],do: 83_499_999.0,else: 1_000_000_000.0)}
    supply_tool = %{hd(tools) | "tool_id" => 18, "id" => "fixture.scoop",
      "liquid_transfer_units" => Map.get(context, :water_units, @capacity)}
    impact_tool = data["tools"] |> Enum.find(&(&1["tool_id"] == 1))
      |> Map.merge(%{"tool_id" => 19, "id" => "fixture.impact", "action" => "damage.impact"})
    data=data |> Map.put("materials",materials) |> Map.update!("tools",&(&1++tools++[supply_tool,impact_tool]))
      |> Map.update!("tags",&(&1++Enum.map(tools,fn t->%{"id"=>t["action"]} end)))
      |> Map.put("liquid",%{"step_seconds"=>3600,"gravity_units_per_step"=>@quarter,"side_units_per_step"=>div(@capacity,16)})
    File.write!(catalog,Jason.encode!(data))
    environment=Path.join(root,"environment.json")
    File.write!(environment,Jason.encode!(%{ambient_kelvin: 293.15,
      environment_w_per_m2_k: if(context[:native_phase],do: 10.0,else: 0.0),
      tolerance_kelvin: if(context[:checkpoint_thermal],do: 1.0,else: 0.00001),
      emissivity: 0.0,view_range_cells: 8,circuit_min_power_w: 1.0}))
    prefab=Path.join(root,"prefabs"); File.mkdir_p!(prefab)
    opts=[source: Source,log: if(context[:database_metadata], do: DatabaseMetadataLog, else: Log),root: root,observer: self(),property_catalog_path: catalog,
      thermal_environment_path: environment,prefab_catalog_path: prefab,name: nil,gm_tools: context[:gm] == true,
      production_materials: [4,13,15,16,20,21,22],liquid_bounds: {{62,0,1},{66,4,4}}]
    w=start_supervised!({World,opts})
    :ok = VoxelRegion.TestSupport.activate_simulation(w, opts[:liquid_bounds])
    actor=%{cid: 1001,gate: self(),identity: :b7phase,refresh: &Actor.tool_context/2,eye: {63.5,1.0625,0.5},tick_us: 16_667}
    actor=Map.put(actor,:player,start_supervised!({Actor,actor}))
    # 只测试：一格作者水样，经正常舀取入账；余量由另一个角色收走。
    unless context[:empty_inventory] do
    supply=Path.join(root,"inventory-source.json")
    File.write!(supply,Jason.encode!(%{classification: "Test-only",deposits: [%{macro: [65,1,3],material: 21}]}))
    {:ok,_}=World.liquid_experiment(w,supply)
    gate=spawn_link(fn -> receive do :stop -> :ok end end)
    supplier=%{actor | gate: gate,identity: :supply,eye: {65.5,1.0625,1.5}}
    {:ok,player}=Actor.start_link(supplier)
    supplier=%{supplier | player: player}
    {:ok,_}=VoxelRegion.TestSupport.confirmed_production_intent(w,Map.merge(supplier,%{received_us: 1_000_000,clock_node: node()}),
      %{request_id: 1,client_intent_seq: 1,logical_scene_id: 1,action: 2,material: 21,tool_id: 18,coord: {65,1,3}})
    GenServer.stop(player)
    if context[:water_units] do
      remainder=%{supplier | cid: 1002,identity: :remainder}
      {:ok,player}=Actor.start_link(remainder)
      remainder=%{remainder | player: player}
      for seq<-2..5 do
        {:ok,_}=VoxelRegion.TestSupport.confirmed_production_intent(w,Map.merge(remainder,%{received_us: seq*1_000_000,clock_node: node()}),
          %{request_id: seq,client_intent_seq: seq,logical_scene_id: 1,action: 2,material: 21,tool_id: 11,coord: {65,1,3}})
      end
      GenServer.stop(player)
    end
    send(gate,:stop)
    {:ok,_}=World.apply_edit(w,{-6,1,-4},15)
    :ok=VoxelRegion.TestSupport.mine_authored(w,1001)
    end
    on_exit(fn->File.rm_rf!(root) end)
    %{w: w,opts: opts,actor: actor,root: root,catalog: catalog}
  end

  # 只测试契约：真实 World 供给、消费、日志与重启接缝；隔离空世界，
  # 文件存储使用生产数据库元数据编码，仅基底/玩家使用替身。
  # 不证明 Gate、UE 或数据库可用性。
  # 只测试：实际 60 秒维护计时器、公开供给/舀倒/观察；不注入 owner 状态。
  @tag :empty_inventory
  @tag :database_metadata
  @tag :realtime
  @tag :checkpoint_lifecycle
  @tag timeout: 75_000
  test "scheduled checkpoint retains phase truth and session receipt, sleeps, and cold recovers", c do
    refute World.stats(c.w).checkpoint_scheduled
    assert {:ok, supply_seq} = World.material_supply(c.w, 1001, "checkpoint-supply", %{21 => @capacity})
    assert {:ok, pour_seq} = transfer(c, 3, 1, {63,1,2})
    send(c.w, :thermal_commit)
    World.seq(c.w)
    before = observe(c.w)
    assert World.stats(c.w).checkpoint_scheduled
    assert World.stats(c.w).retained_transactions > 1
    :erlang.trace(c.w, true, [:receive])
    pid = c.w
    assert_receive {:trace, ^pid, :receive, {:timeout, _, :checkpoint}}, 65_000
    :erlang.trace(c.w, false, [:receive])
    stats = await_checkpoint(c.w, 1, System.monotonic_time(:millisecond) + 5_000)
    assert stats.checkpoints == 1
    assert stats.retained_transactions == 1
    refute stats.checkpoint_scheduled
    assert World.seq(c.w) == before.seq
    after_checkpoint = observe(c.w)
    assert after_checkpoint.liquid_units == before.liquid_units
    assert after_checkpoint.phase_inventory == before.phase_inventory
    assert after_checkpoint.material_balances == before.material_balances
    assert after_checkpoint.thermal == before.thermal
    assert {:ok, ^pour_seq} = transfer(c, 3, 1, {63,1,2})
    assert {:ok, ^supply_seq} = World.material_supply(c.w, 1001, "checkpoint-supply", %{21 => @capacity})
    refute World.stats(c.w).checkpoint_scheduled
    assert {:ok, _} = transfer(c, 2, 2, {63,1,2})
    assert World.stats(c.w).checkpoint_scheduled
    saved = observe(c.w)
    assert :ok = World.compact(c.w)
    assert World.stats(c.w).checkpoints == 2
    refute World.stats(c.w).checkpoint_scheduled
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    recovered = observe(w)
    assert recovered.liquid_units == saved.liquid_units
    assert recovered.phase_inventory == saved.phase_inventory
    assert recovered.material_balances == saved.material_balances
    assert recovered.thermal == saved.thermal
    refute World.stats(w).checkpoint_scheduled
    assert {:ok, ^supply_seq} = World.material_supply(w, 1001, "checkpoint-supply", %{21 => @capacity})
  end

  # 定时器到达只表示请求开始；等待已持久化的完成条件，不把异步开始误判为完成。
  defp await_checkpoint(w, count, deadline) do
    stats = World.stats(w)
    if stats.checkpoints == count do
      stats
    else
      assert System.monotonic_time(:millisecond) < deadline, "checkpoint did not complete"
      receive do after 10 -> await_checkpoint(w, count, deadline) end
    end
  end

  @tag :empty_inventory
  @tag :database_metadata
  test "author supply is additive, phase-complete, and never refills after consumption or recovery", c do
    q = %{15 => @capacity, 20 => @quarter, 21 => @capacity, 22 => @quarter}
    before = observe(c.w)
    assert {:ok, seq} = World.material_supply(c.w, 1001, "starter-v1", q)
    supplied = observe(c.w)
    for {m, units} <- q do
      assert supplied.material_balances[{1001,m}] == Map.get(before.material_balances, {1001,m}, 0) + units
    end
    catalog = Damage.load(c.catalog)
    for m <- [20,21,22] do
      {energy, integrity} = supplied.phase_inventory[{1001,m}]
      assert integrity == q[m]
      transition = catalog.materials[m]["phase_transition_kelvin"]
      temperature = if m in [21,22], do: max(293.15,transition), else: min(293.15,transition)
      latent = if m in [21,22], do: catalog.materials[m]["latent_heat_per_macro_j"], else: 0
      expected = q[m] / @capacity * (latent + catalog.materials[m]["heat_capacity_per_macro"] * (temperature-transition))
      assert_in_delta energy, expected, 1.0e-6
    end
    authored_energy = supplied.phase_inventory |> Map.values() |> Enum.map(&elem(&1,0)) |> Enum.sum()
    assert_in_delta supplied.thermal.phase_authored_energy_j, authored_energy, 1.0e-6
    assert supplied.thermal.phase_authored_units == @capacity + 2*@quarter
    [txn] = World.entries_after(c.w,before.seq)
    assert txn.material_supplies[{1001,"starter-v1"}].quantities == q
    assert {:ok,^seq} = World.material_supply(c.w,1001,"starter-v1",q)
    assert World.seq(c.w) == supplied.seq
    assert {:ok,_} = transfer(c,3,1,{63,1,2})
    consumed = observe(c.w)
    assert consumed.material_balances[{1001,21}] == @capacity - @quarter
    assert {:ok,^seq} = World.material_supply(c.w,1001,"starter-v1",q)
    assert observe(c.w).material_balances == consumed.material_balances
    stop_supervised!(World)
    w = start_supervised!({World,c.opts})
    assert {:ok,^seq} = World.material_supply(w,1001,"starter-v1",q)
    assert observe(w).material_balances == consumed.material_balances
    assert observe(w).phase_inventory == consumed.phase_inventory
    assert :ok = World.compact(w)
    stop_supervised!(World)
    w = start_supervised!({World,c.opts})
    assert {:ok,^seq} = World.material_supply(w,1001,"starter-v1",q)
    assert observe(w).material_balances == consumed.material_balances
    assert observe(w).phase_inventory == consumed.phase_inventory
    assert {:ok,_} = World.material_supply(w,1001,"extra-v1",%{15 => 17})
    assert observe(w).material_balances[{1001,15}] == @capacity + 17
    assert {:ok,_} = World.material_supply(w,1002,"starter-v1",%{15 => 23})
    assert Enum.find(World.material_balances(w,1002), &(&1.material==15)).balance == 23
  end

  @tag :empty_inventory
  test "invalid author quantities and rejected persistence do not grant or consume a supply ID", c do
    before = observe(c.w)
    for q <- [%{15 => -1}, %{15 => 1.5}, %{999 => 1}, %{}] do
      assert {:error,:invalid_material_supply} = World.material_supply(c.w,1001,"starter",q)
    end
    handle = Log.open(c.root,World.content_version(c.w))
    File.write!(handle<>".reject","reject")
    assert {:error,:test_disk_failure} = World.material_supply(c.w,1001,"starter",%{21 => @quarter})
    assert observe(c.w).material_balances == before.material_balances
    assert World.seq(c.w) == before.seq
    File.rm!(handle<>".reject")
    assert {:ok,_} = World.material_supply(c.w,1001,"starter",%{21 => @quarter})
    assert observe(c.w).material_balances[{1001,21}] == @quarter
  end

  defp transfer(c,action,seq,cell) do
    VoxelRegion.TestSupport.confirmed_production_intent(c.w,Map.merge(c.actor,%{received_us: seq*1_000_000,clock_node: node()}),
      %{request_id: seq,client_intent_seq: seq,logical_scene_id: 1,action: action,material: 21,
        tool_id: if(action==2,do: 11,else: 12),coord: cell})
  end

  for material <- [4,20] do
    @tag :operation
    @tag :empty_inventory
    test "author sample #{material} emits actual hit and dig only on player commits", c do
      path = Path.join(c.root,"audio-source.json")
      File.write!(path,Jason.encode!(%{classification: "Test-only",deposits: [%{macro: [63,1,2],material: unquote(material)}]}))
      assert :ok = World.canonical_snapshot_and_subscribe(c.w,{{0,0,0},{2,1,1}},self(),:audio,false)
      assert_receive {:canonical_snapshot,:audio,_}
      assert {:ok,_} = World.liquid_experiment(c.w,path)
      assert_receive {:canonical_delta,authored}
      refute Map.has_key?(authored.transaction,:operation)
      # Each pick targets current authority; the loop ends only at a committed removal.
      ended = Enum.reduce_while(1..30,nil,fn n,_ ->
        assert {:ok,seq} = operate(c,1,n)
        assert_receive {:canonical_delta,%{transaction_seq: ^seq}=delta}
        event = delta.transaction.operation
        assert Map.drop(event,[:kind]) == %{character: 1001,client_seq: n,material: unquote(material),micro: {508,12,20}}
        removed = Enum.any?(delta.transaction.property_states,&(&1.material == unquote(material) and &1.hp == 0.0))
        assert event.kind == if(removed,do: 1,else: 0)
        if removed, do: {:halt,true}, else: {:cont,false}
      end)
      assert ended
      assert Enum.all?(World.entries_after(c.w,0), &(not Map.has_key?(&1,:operation)))
      send(c.w,:liquid_commit)
      World.seq(c.w)
      receive do {:canonical_delta,delta} -> refute Map.has_key?(delta.transaction,:operation) after 0 -> :ok end
    end
  end

  @tag :operation
  @tag :database_metadata
  test "normal building displaces water atomically with energy, integrity, cost and replay", c do
    assert {:ok, _} = transfer(c, 3, 1, {63,1,2})
    before = observe(c.w)
    initial = row(c.w, {63,1,2})
    build = fn seq, cell -> VoxelRegion.TestSupport.confirmed_production_intent(c.w, c.actor,
      %{request_id: seq, client_intent_seq: seq, logical_scene_id: 1,
        action: 1, material: 15, tool_id: 1, coord: cell}) end
    assert :ok = World.canonical_snapshot_and_subscribe(c.w,{{0,0,0},{2,1,1}},self(),:audio,false)
    assert_receive {:canonical_snapshot,:audio,_}
    assert {:ok, seq} = build.(2, {63,1,2})
    assert_receive {:canonical_delta,%{transaction_seq: ^seq}=delta}
    assert delta.transaction.operation == %{character: 1001,client_seq: 2,kind: 2,material: 15,micro: {508,12,20}}
    assert seq == before.seq + 1
    after_build = observe(c.w)
    assert after_build.material_balances[{1001,15}] == before.material_balances[{1001,15}] - @capacity
    assert after_build.liquid_units == %{{63,0,2} => @quarter}
    moved = row(c.w, {63,0,2})
    assert_in_delta moved.phase_energy_j, initial.phase_energy_j, 0.001
    assert_in_delta moved.hp / moved.max_hp, initial.hp / initial.max_hp, 1.0e-9
    assert {:ok, ^seq} = build.(2, {63,1,2})
    assert :ok = World.compact(c.w)
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    assert observe(w).liquid_units == after_build.liquid_units
    assert observe(w).material_balances == after_build.material_balances
    assert_in_delta row(w, {63,0,2}).phase_energy_j, moved.phase_energy_j, 0.001
    :ok = VoxelRegion.TestSupport.activate_simulation(w, c.opts[:liquid_bounds])
    send(w, :liquid_commit)
    World.seq(w)
    flowing = observe(w).liquid_units
    assert Enum.sum(Map.values(flowing)) == @quarter
    refute Map.has_key?(flowing, {63,1,2})
    assert map_size(flowing) > 1
  end

  # 只测试作者注水的相态账：库存焓随量平均分给每格（每格 = E₀ × 容量 / B₀，手算），库存归零，冷恢复逐行相等。
  test "liquid_fill carries inventory enthalpy with the water and replays it", c do
    assert {:ok, _} = World.material_supply(c.w, 1001, "fill-phase", %{21 => 11 * @capacity})
    before = observe(c.w)
    {e0, _} = before.phase_inventory[{1001,21}]
    b0 = before.material_balances[{1001,21}]
    assert b0 == 12 * @capacity
    cells = for x <- 62..65, z <- 1..3, do: {x,0,z}
    assert {:ok, %{units: units, cells: 12}} = World.liquid_fill(c.w, 1001, "phase", 21, {63,0,2}, 0)
    assert units == 12 * @capacity
    filled = observe(c.w)
    assert filled.material_balances[{1001,21}] == 0
    assert filled.liquid_units == Map.new(cells, &{&1, @capacity})
    for cell <- cells, do: assert_in_delta(row(c.w, cell).phase_energy_j, e0 * @capacity / b0, 1.0e-3)
    {e1, i1} = filled.phase_inventory[{1001,21}]
    assert_in_delta e1, 0.0, 1.0e-3
    assert_in_delta i1, 0.0, 1.0e-6
    rows = Map.new(cells, &{&1, row(c.w, &1)})
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    assert observe(w).liquid_units == filled.liquid_units
    assert Map.new(cells, &{&1, row(w, &1)}) == rows
  end

  test "blocked displacement and journal rejection leave quantity, properties and inventory unchanged", c do
    assert {:ok, _} = transfer(c, 3, 1, {63,1,2})
    cell = {63,1,2}
    walls = for p <- VoxelRegion.Liquid.neighborhood([cell]), p != cell, do: {p,15}
    assert {:ok, _} = World.apply_edits(c.w, walls)
    build = fn seq, at -> VoxelRegion.TestSupport.confirmed_production_intent(c.w, c.actor,
      %{request_id: seq, client_intent_seq: seq, logical_scene_id: 1,
        action: 1, material: 15, tool_id: 1, coord: at}) end
    before = observe(c.w)
    assert {:error, :occupied} = build.(2, cell)
    assert observe(c.w) == before
    assert {:error, :occupied} = build.(3, {63,0,2})
    assert observe(c.w) == before
    assert {:ok, _} = World.apply_edit(c.w, {64,1,2}, 0)
    before = observe(c.w)
    handle = Log.open(c.root, World.content_version(c.w))
    File.write!(handle <> ".reject", "")
    assert {:error, :test_disk_failure} = build.(4, cell)
    assert observe(c.w) == before
    File.rm!(handle <> ".reject")
    assert {:ok, _} = build.(5, {64,1,2})
    assert observe(c.w).liquid_units == before.liquid_units
    assert observe(c.w).material_balances[{1001,15}] == before.material_balances[{1001,15}] - @capacity
  end

  @tag :database_metadata
  test "different liquid cannot receive displaced water even with spare capacity", c do
    assert {:ok, _} = transfer(c, 3, 1, {63,1,2})
    cell = {63,1,2}
    receiver = {64,1,2}
    walls = for p <- VoxelRegion.Liquid.neighborhood([cell]), p not in [cell,receiver], do: {p,15}
    assert {:ok, _} = World.apply_edits(c.w, walls)
    supply = Path.join(c.root, "lava-neighbor.json")
    File.write!(supply, Jason.encode!(%{classification: "Test-only",
      deposits: [%{macro: [64,1,2], material: 22}]}))
    assert {:ok, _} = World.liquid_experiment(c.w, supply)
    :ok = GenServer.call(c.actor.player, {:eye, {64.5,1.5,2.5}})
    scoop = %{request_id: 2, client_intent_seq: 2, logical_scene_id: 1,
      action: 2, material: 22, tool_id: 11, coord: receiver}
    assert {:ok, _} = VoxelRegion.TestSupport.confirmed_production_intent(c.w,
      Map.merge(c.actor, %{received_us: 2_000_000, clock_node: node()}), scoop)
    before = observe(c.w)
    assert before.liquid_units[receiver] == @capacity - @quarter
    assert {:error, :occupied} = VoxelRegion.TestSupport.confirmed_production_intent(c.w, c.actor,
      %{request_id: 3, client_intent_seq: 3, logical_scene_id: 1,
        action: 1, material: 15, tool_id: 1, coord: cell})
    assert observe(c.w) == before
  end
  defp row(w,cell),do: Enum.find(Map.values(observe(w).damage),&(&1.granularity==0 and Damage.macro(&1)==cell))
  defp operate(c,tool,seq,cell \\ {63,1,2},action \\ 1) do
    {:ok,context}=Actor.tool_context(c.actor.player,c.actor.identity)
    eye=context.eye
    delta=Enum.zip_with(Tuple.to_list(cell),Tuple.to_list(eye),&(&1+0.0625-&2))
    length=:math.sqrt(Enum.sum(Enum.map(delta,&(&1*&1))))
    direction=delta |> Enum.map(&(&1/length)) |> List.to_tuple()
    query=%{request_id: seq,client_intent_seq: seq,logical_scene_id: 1,action: 0,
      tool_id: tool,direction: direction,micro: {0,0,0},granularity: 0,incarnation: 0,owner: {0,0},material: 0}
    {:ok,t}=World.tool_intent(c.w,c.actor,query)
    refute Map.has_key?(t,:pick_baseline_hp)
    request=Map.take(t,[:micro,:granularity,:incarnation,:owner,:material])
      |> Map.merge(%{request_id: seq,client_intent_seq: seq,logical_scene_id: 1,action: action,tool_id: tool,direction: direction})
    World.tool_intent(c.w,Map.merge(c.actor,%{received_us: seq*1_000_000,clock_node: node()}),request)
  end
  defp total(w),do: (s=observe(w); Enum.sum(Map.values(s.liquid_units))+
    Map.get(s.material_balances,{1001,21},0)+Map.get(s.material_balances,{1001,20},0))
  defp freeze(c,seq,cell \\ {63,1,2}) do
    assert {:ok,_}=operate(c,13,seq,cell)
    assert {:ok,_}=operate(c,13,seq+1,cell)
    assert row(c.w,cell).material==20
  end

  # Test-only: one published v3 macro, using the same author catalogue as the existing phase fixture.
  defp macro_prefab(c, material, precision \\ :macro) do
    micro = if precision == :micro,do: (for x<-0..7,y<-0..7,z<-0..7,into: <<>>,
      do: <<x::signed-little-32,y::signed-little-32,z::signed-little-32,material::16-little>>),else: <<>>
    macro = if precision == :macro,do: <<0::signed-little-32,0::signed-little-32,0::signed-little-32,material::16-little>>,else: <<>>
    bytes = <<"VXPD",3::32-little,div(byte_size(micro),14)::32-little,micro::binary,
      0::32-little,0::32-little,div(byte_size(macro),14)::32-little,macro::binary>>
    id = :crypto.hash(:sha256,bytes)
    path = Path.join(c.root,"prefabs")
    File.write!(Path.join(path,Base.encode16(id)<>".vxpd"),bytes)
    assert :ok = World.publish_prefabs(c.w,path)
    id
  end

  defp place_macro_prefab(c,id,seq) do
    World.prefab_intent(c.w,c.actor,:voxel_prefab_place_v1,
      %{definition_id: id,anchor: {63*8,8,16},orientation: 0,client_intent_seq: seq})
  end

  @tag :prefab_phase
  @tag :empty_inventory
  @tag :database_metadata
  test "prefab water scoop and whole removal conserve quantity and enthalpy with decodable payload", c do
    id = macro_prefab(c,21)
    assert {:ok,_} = World.material_supply(c.w,1001,"prefab-water",%{21=>@capacity})
    # 1 m3 water at 293.15 K: latent 334 MJ plus 4.18 MJ/K * 20 K.
    energy = 417_600_000.0
    assert {:ok,birth} = place_macro_prefab(c,id,1)
    assert observe(c.w).liquid_units == %{{63,1,2}=>@capacity}
    assert {:ok,_} = transfer(c,2,2,{63,1,2})
    scooped = observe(c.w)
    assert scooped.liquid_units == %{{63,1,2}=>3*@quarter}
    assert scooped.material_balances[{1001,21}] == @quarter
    assert_in_delta elem(scooped.phase_inventory[{1001,21}],0), energy/4, 0.001
    assert_in_delta row(c.w,{63,1,2}).phase_energy_j, 3*energy/4, 0.001
    assert {:ok,_} = World.prefab_intent(c.w,c.actor,:voxel_prefab_remove_v1,
      %{instance_id: {birth,0},client_intent_seq: 3})
    removed = observe(c.w)
    assert removed.liquid_units == %{}
    assert removed.material_balances[{1001,21}] == @capacity
    assert_in_delta elem(removed.phase_inventory[{1001,21}],0), energy, 0.001
    assert elem(removed.phase_inventory[{1001,21}],1) == @capacity
    payload = VoxelRegion.TestSupport.payload(c.w,0,{0,0,0})
    assert payload.liquid_units == %{}
    assert MmoContracts.Voxel.Payload.material(payload,MmoContracts.Voxel.Payload.local(payload.region,{63,1,2})) == 0
  end

  @tag :prefab_phase
  @tag :empty_inventory
  test "damaged phase inventory keeps enthalpy and integrity through prefab placement and replacement", c do
    id = macro_prefab(c,20)
    deposits = Path.join(c.root,"prefab-ice-source.json")
    File.write!(deposits,Jason.encode!(%{classification: "Test-only",deposits: [%{macro: [63,1,2],material: 20}]}))
    assert {:ok,_} = World.liquid_experiment(c.w,deposits)
    assert {:ok,_} = operate(c,19,1)
    assert row(c.w,{63,1,2}).hp == @hp78
    assert {:ok,_} = operate(c,1,2,{63,1,2},2)
    # Author ice starts with 1.93 MJ/K * 20 K; one impact removes 30-8 HP.
    energy = 38_600_000.0
    integrity = @integrity78/1024
    carried = observe(c.w)
    assert carried.material_balances[{1001,20}] == @capacity
    assert_in_delta elem(carried.phase_inventory[{1001,20}],0), energy, 0.001
    assert_in_delta elem(carried.phase_inventory[{1001,20}],1), integrity, 1.0e-6
    assert {:ok,birth} = place_macro_prefab(c,id,10)
    placed = row(c.w,{63,1,2})
    assert placed.hp == @hp78 and placed.max_hp == 100.0
    assert_in_delta placed.phase_energy_j, energy, 0.001
    assert observe(c.w).liquid_units == %{{63,1,2}=>@capacity}
    assert observe(c.w).material_balances[{1001,20}] == 0
    assert {:ok,replaced_birth} = World.prefab_intent(c.w,c.actor,:voxel_prefab_replace_v1,
      %{instance_id: {birth,0},definition_id: id,client_intent_seq: 11})
    replaced = row(c.w,{63,1,2})
    assert replaced.owner == {replaced_birth,0}
    assert replaced.hp == @hp78 and replaced.max_hp == 100.0
    assert_in_delta replaced.phase_energy_j, energy, 0.001
    settled = observe(c.w)
    assert settled.liquid_units == %{{63,1,2}=>@capacity}
    assert settled.material_balances[{1001,20}] == 0
    assert_in_delta elem(settled.phase_inventory[{1001,20}],0), 0.0, 0.001
    assert_in_delta elem(settled.phase_inventory[{1001,20}],1), 0.0, 1.0e-6
  end

  @tag :prefab_phase
  @tag :empty_inventory
  test "zero-integrity phase fragments cannot acquire full HP through prefab placement", c do
    id = macro_prefab(c,20)
    deposits = Path.join(c.root,"prefab-broken-ice-source.json")
    File.write!(deposits,Jason.encode!(%{classification: "Test-only",deposits: [%{macro: [63,1,2],material: 20}]}))
    assert {:ok,_} = World.liquid_experiment(c.w,deposits)
    for seq <- 1..5, do: assert({:ok,_} = operate(c,19,seq))
    broken = observe(c.w)
    assert broken.material_balances[{1001,20}] == @capacity
    assert elem(broken.phase_inventory[{1001,20}],1) == 0.0
    assert {:error,:broken_material} = place_macro_prefab(c,id,10)
    rejected = observe(c.w)
    assert rejected.seq == broken.seq
    assert rejected.material_balances == broken.material_balances
    assert rejected.phase_inventory == broken.phase_inventory
    assert rejected.liquid_units == %{}
    assert World.stats(c.w).instances == 0
  end

  @tag :prefab_phase
  @tag :empty_inventory
  @tag :database_metadata
  test "owned phase action2 clears ownership and last instance across replay and compaction", c do
    id = macro_prefab(c,20)
    assert {:ok,_} = World.material_supply(c.w,1001,"prefab-recover-ice",%{20=>@capacity})
    assert {:ok,birth} = place_macro_prefab(c,id,1)
    assert row(c.w,{63,1,2}).owner == {birth,0}
    assert [%{placed_by: 1001}] = World.material_snapshot(c.w,[1001],[{63,1,2}]).probe_occupancy
    assert {:ok,_} = operate(c,1,2,{63,1,2},2)
    Enum.reduce([:live,:replay,:checkpoint],c.w,fn mode,w ->
      w = if mode == :live do
        w
      else
        if mode == :checkpoint, do: assert(:ok == World.compact(w))
        stop_supervised!(World)
        start_supervised!({World,c.opts})
      end
      assert [%{material: 0,placed_by: nil,slots: []}] = World.material_snapshot(w,[1001],[{63,1,2}]).probe_occupancy
      assert {:error,:instance_not_found} = World.instance_cells(w,{birth,0})
      assert World.stats(w).instances == 0
      recovered = observe(w)
      assert recovered.liquid_units == %{}
      refute Enum.any?(recovered.damage,fn {_,t} -> t.owner == {birth,0} end)
      assert recovered.material_balances[{1001,20}] == @capacity
      assert_in_delta elem(recovered.phase_inventory[{1001,20}],0), 0.0, 0.001
      assert elem(recovered.phase_inventory[{1001,20}],1) == @capacity
      assert VoxelRegion.TestSupport.payload(w,0,{0,0,0}).liquid_units == %{}
      w
    end)
  end

  @tag :prefab_phase
  @tag :prefab_phase_precision
  @tag :empty_inventory
  test "512 phase micro cells replace into a macro and back without minting heat or repairing damage", c do
    micro_id = macro_prefab(c,20,:micro)
    macro_id = macro_prefab(c,20)
    assert {:ok,birth} = World.place_prefab(c.w,micro_id,{63*8,8,16},0)
    assert {:ok,_} = operate(c,19,1)
    component = Enum.find(Map.values(observe(c.w).damage),&(&1.granularity==2 and &1.owner=={birth,0}))
    assert component.hp == 78.0 and component.max_hp == 100.0
    # Existing micro cells start at the fixture's 293.15 K; 512 * (1/512 m3) * C * dT.
    expected_energy = 38_600_000.0
    assert {:ok,macro_birth} = World.prefab_intent(c.w,c.actor,:voxel_prefab_replace_v1,
      %{instance_id: {birth,0},definition_id: macro_id,client_intent_seq: 10})
    macro = row(c.w,{63,1,2})
    assert macro.owner == {macro_birth,0}
    assert_in_delta macro.hp, @micro_hp78, 1.0e-9
    assert_in_delta macro.phase_energy_j, expected_energy, 0.001
    assert Map.get(observe(c.w).material_balances,{1001,20},0) == 0
    assert {:ok,micro_birth} = World.prefab_intent(c.w,c.actor,:voxel_prefab_replace_v1,
      %{instance_id: {macro_birth,0},definition_id: micro_id,client_intent_seq: 11})
    restored = observe(c.w)
    component_after = Enum.find(Map.values(restored.damage),&(&1.granularity==2 and &1.owner=={micro_birth,0}))
    assert_in_delta component_after.hp, @micro_hp78, 1.0e-9
    assert component_after.max_hp == component.max_hp
    fine = Enum.filter(Map.values(restored.damage),&(&1.granularity==1 and &1.owner=={micro_birth,0}))
    assert length(fine) == 512
    energy = Enum.reduce(fine,0.0,fn t,e -> e + 1_930_000.0/512*(t.temperature_kelvin-273.15) end)
    assert_in_delta energy, expected_energy, 0.001
    assert restored.liquid_units == %{}
    assert Map.get(restored.material_balances,{1001,20},0) == 0
    assert_in_delta elem(restored.phase_inventory[{1001,20}],0), 0.0, 0.001
    assert_in_delta elem(restored.phase_inventory[{1001,20}],1), 0.0, 1.0e-6
  end

  @tag :empty_inventory
  test "空相变域不依赖热环境初始化，也不生成材料真值",c do
    stop_supervised!(World)
    w=start_supervised!({World,Keyword.delete(c.opts,:thermal_environment_path)})
    snapshot=World.material_snapshot(w,[1001],[{63,1,2}])
    assert snapshot.material_balances==[]
    assert [%{material: 0}]=snapshot.probe_occupancy
  end

  test "paid partial latent interval, exact quantity, Ice collision and cold phase recovery",c do
    assert {:ok,_}=transfer(c,3,1,{63,1,2})
    initial=row(c.w,{63,1,2}).phase_energy_j
    assert_in_delta initial,104_400_000.0,0.001
    assert :ok=World.canonical_snapshot_and_subscribe(c.w,{{0,0,0},{2,1,1}},self(),:phase,false)
    assert_receive {:canonical_snapshot,:phase,_}
    assert {:ok,_}=operate(c,13,2)
    water=row(c.w,{63,1,2})
    assert water.material==21
    assert_in_delta water.temperature_kelvin,273.15,0.00001
    assert_in_delta water.phase_energy_j,44_400_000.0,0.001
    assert {:ok,_}=operate(c,13,3)
    frozen=observe(c.w)
    ice=row(c.w,{63,1,2})
    assert ice.material==20 and ice.max_hp==25.0
    assert ice.phase_energy_j==0.0
    assert frozen.liquid_units==%{{63,1,2}=>@quarter}
    assert total(c.w)==@capacity
    assert_in_delta frozen.thermal.phase_paid_j,120_000_000.0,0.001
    assert_in_delta frozen.thermal.phase_unused_j,15_600_000.0,0.001
    assert_in_delta initial+frozen.thermal.phase_supplied_j,ice.phase_energy_j,0.001
    assert_receive {:canonical_delta,%{transaction_seq: seq,chunks: []}}
    assert seq==frozen.seq-1
    assert_receive {:canonical_delta,%{transaction_seq: seq,chunks: [chunk]}}
    assert seq==frozen.seq and chunk.n==128
    # x=63 => chunk-local15, y=1; exact .25m => two occupied Ice (surface_class = 2) micro layers.
    assert :binary.at(chunk.cells,120+128*(9+128*16))==2
    assert :binary.at(chunk.cells,120+128*(10+128*16))==0
    assert :ok=World.compact(c.w)
    stop_supervised!(World)
    w=start_supervised!({World,c.opts})
    assert observe(w).liquid_units==frozen.liquid_units
    assert row(w,{63,1,2}).phase_energy_j==0.0
    assert row(w,{63,1,2}).hp==ice.hp
    assert total(w)==@capacity
    assert :ok=World.canonical_snapshot_and_subscribe(w,{{0,0,0},{1,1,1}},self(),:cold_phase,true)
    assert_receive {:canonical_snapshot,:cold_phase,cold}
    assert Enum.find(cold.chunks,&(&1.coord==chunk.coord)).cells==chunk.cells
  end

  test "damage survives melt, scoop, cold carried recovery, cross-region pour and refreeze",c do
    assert {:ok,_}=transfer(c,3,1,{63,1,2})
    freeze(c,2)
    assert {:ok,_}=operate(c,1,4)
    damaged=row(c.w,{63,1,2})
    ratio=damaged.hp/damaged.max_hp
    assert ratio>0 and ratio<1
    assert {:ok,_}=operate(c,14,5)
    assert_in_delta row(c.w,{63,1,2}).hp/25,ratio,1.0e-9
    assert {:ok,_}=transfer(c,2,6,{63,1,2})
    saved=observe(c.w)
    assert saved.liquid_units==%{}
    assert total(c.w)==@capacity
    publication=File.read!(c.catalog)
    changed=Jason.decode!(publication) |> Map.update!("materials",fn ms->
      Enum.map(ms,fn m->if m["material_id"] in [20,21],do: Map.put(m,"latent_heat_per_macro_j",1.0),else: m end)
    end)
    File.write!(c.catalog,Jason.encode!(changed))
    assert {:error,:property_version_in_use}=World.publish_properties(c.w,c.catalog)
    File.write!(c.catalog,publication)
    assert :ok=World.compact(c.w)
    stop_supervised!(World)
    w=start_supervised!({World,c.opts})
    c=%{c | w: w}
    assert observe(w).phase_inventory==saved.phase_inventory
    # Carried original pristine water mixes by amount, with damage debt conserved.
    expected=(0.75+ratio*0.25)
    assert {:ok,_}=transfer(c,3,7,{64,1,2})
    freeze(c,8,{64,1,2})
    assert_in_delta row(w,{64,1,2}).hp/25,expected,1.0e-9
    assert total(w)==@capacity
    assert {:error,:use_liquid_tool}=World.apply_edit(w,{64,1,2},0)
  end

  test "flow transports energy and integrity even when a cell has equal inflow/outflow",c do
    assert {:ok,_}=transfer(c,3,1,{63,2,2})
    assert {:ok,_}=transfer(c,3,2,{64,2,2})
    before=observe(c.w)
    energy=Enum.sum(for {_,r}<-before.damage,do: r.phase_energy_j)
    send(c.w,:liquid_commit)
    after_step=observe(c.w)
    assert after_step.liquid_units[{63,1,2}]>0 and after_step.liquid_units[{64,1,2}]>0
    assert_in_delta Enum.sum(for {_,r}<-after_step.damage,do: r.phase_energy_j),energy,0.001
    assert total(c.w)==@capacity
    # Actual synchronous flux API used by World, with a balanced intermediate cell.
    # 整数格值（µJ、完整度 ×1024）：a→b 5/10 = 50 J、5120；b 冻结 {0, 5120}，b→c 5/10 = 0、2560；
    # b = {0 + 50 J, 5120 + 5120 − 2560 = 7680}（= 7.5 单位），总量精确为 150 J 与 25 × 1024 = 25 600。
    q=%{a: 10,b: 10,c: 10}; values=%{a: {100_000_000,10_240},b: {0,5120},c: {50_000_000,10_240}}
    next=Phase.transport(values,q,[{:a,:b,5},{:b,:c,5}])
    assert next.b==={50_000_000,7680}
    assert Enum.sum(for {_,{e,_}}<-next,do: e)===150_000_000
    assert Enum.sum(for {_,{_,i}}<-next,do: i)===25_600
  end

  test "conservative collision rounds only the top micro layer and leaves quantity exact" do
    q=div(@capacity,3)
    slots=CollisionSource.phase_slots(20,%{},q,@capacity)
    layers=Enum.count(slots,fn {_,{m,_}}->m==20 end)/64
    assert layers==3
    assert layers/8>=q/@capacity and layers/8-q/@capacity<1/8
  end

  test "balanced flow commits changed thermal carrier without quantity/identity change",c do
    for y<-1..3,do: assert({:ok,_}=transfer(c,3,y,{63,y,2}))
    walls=for x<-62..64,y<-0..3,z<-1..3, y==0 or x != 63 or z != 2,do: {{x,y,z},11}
    assert {:ok,_}=World.apply_edits(c.w,walls)
    :ok=GenServer.call(c.actor.player,{:eye,{63.5,2.0625,2.5}})
    assert {:ok,_}=operate(c,13,4,{63,2,2})
    mid=row(c.w,{63,2,2}); source=row(c.w,{63,3,2})
    send(c.w,:liquid_commit)
    next=observe(c.w)
    assert next.liquid_units[{63,2,2}]==@quarter
    current=row(c.w,{63,2,2})
    assert current.incarnation==mid.incarnation
    assert_in_delta current.phase_energy_j,source.phase_energy_j,0.001
    assert current.hp==source.hp
    assert current.seq>mid.seq
    assert total(c.w)==@capacity
  end

  @tag :empty_inventory
  test "occupied catalog upgrade preserves legacy Ice damage; mining and rebuilding carries exact mass/HP/energy",c do
    phase_bytes=File.read!(c.catalog)
    legacy=Jason.decode!(phase_bytes) |> Map.update!("materials",fn materials->
      Enum.map(materials,&Map.drop(&1,~w(phase_peer_material_id phase_transition_kelvin latent_heat_per_macro_j)))
    end)
    File.write!(c.catalog,Jason.encode!(legacy))
    assert :ok=World.publish_properties(c.w,c.catalog)
    assert {:ok,_}=World.apply_edit(c.w,{63,1,2},20)
    assert {:ok,_}=operate(c,1,1)
    old=row(c.w,{63,1,2})
    assert old.hp<old.max_hp
    assert observe(c.w).liquid_units==%{}
    File.write!(c.catalog,phase_bytes)
    assert :ok=World.publish_properties(c.w,c.catalog)
    published=row(c.w,{63,1,2})
    assert published.hp==old.hp and published.temperature_kelvin==old.temperature_kelvin
    assert published.digest != old.digest
    assert {:ok,_}=operate(c,1,2,{63,1,2},2)
    mined=observe(c.w)
    assert mined.material_balances[{1001,20}]==@capacity
    assert mined.liquid_units==%{}
    {energy,integrity}=mined.phase_inventory[{1001,20}]
    assert integrity<@capacity
    build=%{request_id: 3,client_intent_seq: 3,logical_scene_id: 1,action: 1,
      material: 20,tool_id: 1,coord: {64,1,2}}
    assert {:ok,_}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,c.actor,build)
    rebuilt=row(c.w,{64,1,2})
    assert rebuilt.material==20 and rebuilt.max_hp==100.0
    assert_in_delta rebuilt.hp/100.0,integrity/@capacity,1.0e-9
    assert rebuilt.phase_energy_j==energy
    assert observe(c.w).material_balances[{1001,20}]==0
    assert observe(c.w).liquid_units==%{{64,1,2}=>@capacity}
    # Once used, published latent heat cannot silently reinterpret stored energy.
    changed=Jason.decode!(phase_bytes) |> Map.update!("materials",fn ms->
      Enum.map(ms,fn m->if m["material_id"] in [20,21],do: Map.put(m,"latent_heat_per_macro_j",1.0),else: m end)
    end)
    File.write!(c.catalog,Jason.encode!(changed))
    assert {:error,:property_version_in_use}=World.publish_properties(c.w,c.catalog)
  end

  test "failed paid phase append rolls back energy, fuel, quantity, identity and HP",c do
    assert {:ok,_}=transfer(c,3,1,{63,1,2})
    before=observe(c.w)
    path=Log.open(c.root,World.content_version(c.w))
    File.write!(path<>".reject","")
    assert {:error,:test_disk_failure}=operate(c,13,2)
    after_failure=observe(c.w)
    for key<-[:seq,:liquid_units,:damage,:thermal,:material_balances,:phase_inventory,:epochs],
      do: assert(Map.fetch!(before,key)==Map.fetch!(after_failure,key))
  end

  defp expanded_phase_catalog(c) do
    data=Jason.decode!(File.read!(c.catalog))
    data=Map.update!(data,"materials",fn materials->Enum.map(materials,fn m->
      case m["material_id"] do
        4 -> Map.merge(m,Map.take(Enum.find(materials,&(&1["material_id"]==20)),
          ~w(phase_peer_material_id phase_transition_kelvin latent_heat_per_macro_j heat_capacity_per_macro thermal_conductivity heat_resistance_kelvin)))
        id when id in [13,22] -> Map.merge(m,%{"phase_peer_material_id"=>if(id==13,do: 22,else: 13),
          "phase_transition_kelvin"=>1268.15,"latent_heat_per_macro_j"=>10_150_000.0,
          "heat_capacity_per_macro"=>31_900.0,"thermal_conductivity"=>23.88,"heat_resistance_kelvin"=>1_000_000.0})
        _ -> m
      end
    end) end)
    File.write!(c.catalog,Jason.encode!(data))
    assert :ok=World.publish_parameters(c.w,c.catalog,observe(c.w).property_digest)
  end

  for material <- [13,4,20], {action,attacks} <- [{1,0},{1,2},{2,0},{2,2},{2,5}] do
    @tag :phase_coverage
    test "相族固体 #{material} 经 #{attacks} 次真实攻击后动作 #{action} 保留完整度和焓",c do
      expanded_phase_catalog(c)
      material=unquote(material); action=unquote(action); attacks=unquote(attacks)
      cell={63,1,2}
      deposits=Path.join(c.root,"harvest-deposit.json")
      File.write!(deposits,Jason.encode!(%{deposits: [%{macro: Tuple.to_list(cell),material: material}]}))
      assert {:ok,_}=World.liquid_experiment(c.w,deposits)
      authored=row(c.w,cell)
      if attacks>0,do: Enum.each(1..attacks,fn seq -> assert {:ok,_}=operate(c,19,seq,cell) end)
      initial=row(c.w,cell)
      hp=if initial,do: initial.hp,else: 0.0
      hits=if hp==0,do: 0,else: if(action==2,do: 1,else: ceil(hp/22))
      if hits>0,do: Enum.each(1..hits,fn seq -> assert {:ok,_}=operate(c,1,attacks+seq,cell,action) end)
      mined=observe(c.w)
      assert mined.material_balances[{1001,material}]==@capacity
      {energy,integrity}=Map.fetch!(mined.phase_inventory,{1001,material})
      assert energy==authored.phase_energy_j
      assert integrity==@capacity*hp/authored.max_hp
      refute Map.has_key?(mined.liquid_units,cell)
      refute Enum.any?(mined.damage,fn {_,r}->Map.has_key?(r,:pick_baseline_hp) end)
      build=%{request_id: attacks+hits+1,client_intent_seq: attacks+hits+1,logical_scene_id: 1,
        action: 1,material: material,tool_id: 1,coord: cell}
      if hp==0.0 do
        assert {:error,:broken_material}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,c.actor,build)
      else
        assert {:ok,_}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,c.actor,build)
        rebuilt=row(c.w,cell)
        assert rebuilt.hp==hp
        assert rebuilt.phase_energy_j==energy
        refute Map.has_key?(rebuilt,:pick_baseline_hp)
      end
    end
  end

  @tag :phase_coverage
  test "采掘基准只在服务端日志持久化，重启继续采回且不进入属性观察和wire",c do
    expanded_phase_catalog(c)
    cell={63,1,2}
    deposits=Path.join(c.root,"harvest-deposit.json")
    File.write!(deposits,Jason.encode!(%{deposits: [%{macro: [63,1,2],material: 13}]}))
    assert {:ok,_}=World.liquid_experiment(c.w,deposits)
    assert :ok=World.canonical_snapshot_and_subscribe(c.w,{{0,0,0},{2,1,1}},self(),:pick,false)
    assert_receive {:canonical_snapshot,:pick,_}
    before=observe(c.w)
    reject=Log.open(c.root,World.content_version(c.w))<>".reject"
    File.write!(reject,"")
    assert {:error,:test_disk_failure}=operate(c,1,1)
    assert observe(c.w).damage==before.damage
    File.rm!(reject)
    assert {:ok,_}=operate(c,1,1)
    assert_receive {:canonical_delta,%{transaction: %{property_states: rows}}}
    refute Enum.any?(rows,&Map.has_key?(&1,:pick_baseline_hp))
    picked=row(c.w,cell)
    [pick_txn]=World.entries_after(c.w,picked.seq-1)
    [picked]=Enum.filter(pick_txn.property_states,&(&1.micro=={504,8,16} and &1.granularity==0))
    assert picked.pick_baseline_hp==100.0
    assert picked.hp==@hp78
    assert MmoContracts.Voxel.Codec.encode({:voxel_property_state,picked})==
      MmoContracts.Voxel.Codec.encode({:voxel_property_state,Map.delete(picked,:pick_baseline_hp)})
    # 正式DB元数据与测试文件日志均承载原始内部属性，不依赖客户端或额外存储。
    txn=%{seq: picked.seq,entries: [],coarse: [],property_states: [picked]}
    assert [%{property_states: [^picked]}]=txn |> VoxelRegion.OverlayLog.rows() |> VoxelRegion.OverlayLog.transactions()
    assert :ok=World.compact(c.w)
    stop_supervised!(World)
    w=start_supervised!({World,c.opts})
    c=%{c | w: w}
    # 采掘基准随页表持久（服务端内部字段），重启后仍在。
    assert Enum.find(Map.values(:sys.get_state(w).damage),&(&1.micro=={504,8,16})).pick_baseline_hp==100.0
    assert :ok=World.canonical_snapshot_and_subscribe(w,{{0,0,0},{2,1,1}},self(),:restored_pick,false)
    assert_receive {:canonical_snapshot,:restored_pick,%{property_states: rows}}
    refute Enum.any?(rows,&Map.has_key?(&1,:pick_baseline_hp))
    for seq<-2..5,do: assert({:ok,_}=operate(c,1,seq))
    assert elem(observe(w).phase_inventory[{1001,13}],1)==@capacity
  end

  for checkpoint <- [false,true] do
    @tag :basalt_persistence
    @tag :empty_inventory
    test "相族库存经数据库元数据#{if checkpoint,do: "压实",else: "追加"}冷恢复逐字段相等",c do
      expanded_phase_catalog(c)
      inventory=Map.new([{4,17.25,0.5},{13,-31_102_505.653152462,0.25},
        {20,-123.5,0.75},{21,104_400_000.0,0.625},{22,10_150_001.125,0.0}],
        fn {m,e,ratio}->{{1001,m},{e,@capacity*ratio}} end)
      balances=Map.new(inventory,fn {key,_}->{key,@capacity} end)
      # 只测试历史存档编码：停止 owner 后写夹具，重启后使用真实 compact 路径。
      s=observe(c.w)
      stop_supervised!(World)
      txn=%{seq: s.seq+1,entries: [],coarse: [],phase_inventory: inventory,material_balances: balances,
        material_units_per_micro: Damage.material_units(Damage.load(c.catalog))}
      assert :ok=DatabaseMetadataLog.append(Log.open(c.root,Source.content_version(nil)),txn)
      w=start_supervised!({World,Keyword.put(c.opts,:log,DatabaseMetadataLog)})
      w=if unquote(checkpoint) do
        assert :ok=World.compact(w)
        stop_supervised!(World)
        start_supervised!({World,Keyword.put(c.opts,:log,DatabaseMetadataLog)})
      else
        w
      end
      restored=observe(w)
      assert restored.material_balances==balances
      assert restored.phase_inventory==inventory
    end
  end

  @tag :phase_coverage
  test "采掘途中真实热损伤和非Pick攻击扣减基准，零HP不能借基准修复",c do
    expanded_phase_catalog(c)
    deposits=Path.join(c.root,"harvest-deposit.json")
    File.write!(deposits,Jason.encode!(%{deposits: [%{macro: [63,1,2],material: 13}]}))
    assert {:ok,_}=World.liquid_experiment(c.w,deposits)
    assert {:ok,_}=operate(c,1,1)
    # 只测试：降低夹具耐热阈值，保留相族焓/温度一致并沿真实NIF路径产生HP损失。
    data=Jason.decode!(File.read!(c.catalog)) |> Map.update!("materials",fn materials ->
      Enum.map(materials,fn m -> if m["material_id"]==13,do: Map.put(m,"heat_resistance_kelvin",293.0),else: m end)
    end)
    File.write!(c.catalog,Jason.encode!(data))
    assert :ok=World.publish_parameters(c.w,c.catalog,observe(c.w).property_digest)
    heat=Path.join(c.root,"pick-heat.json")
    File.write!(heat,Jason.encode!(%{classification: "Test-only",source_macro: [63,1,2],
      ambient_kelvin: 293.15,environment_w_per_m2_k: 0.01,tolerance_kelvin: 0.00001,emissivity: 0.0,view_range_cells: 8,power_w: 1.0,energy_j: 1.0}))
    assert :ok=World.thermal_experiment(c.w,heat)
    send(c.w,:thermal_commit)
    [heat_txn]=World.entries_after(c.w,World.seq(c.w)-1)
    heated=Enum.find(heat_txn.property_states,&(&1.micro=={504,8,16} and &1.granularity==0))
    assert heated.hp<@hp78
    assert heated.pick_baseline_hp==100.0-(@hp78-heated.hp)
    assert {:ok,_}=operate(c,19,2)
    [attack_txn]=World.entries_after(c.w,World.seq(c.w)-1)
    attacked=Enum.find(attack_txn.property_states,&(&1.micro=={504,8,16} and &1.granularity==0))
    # 伤害 = (工具 1 power 30 − 材料 13 defense 8) × multiplier 1 × 满格体积 1 = 22 HP（发布目录 ade8e630…）。
    # 新 HP 先落到整数完整度格点（Phase）：满格 q = 2^21，i = round(2^21·(heated.hp − 22)/100·1024)，
    # HP = 100·i/2^31（除以 2 的幂是精确的，只有乘 100 一次舍入）。基准扣减用同一个格点 HP，“基准差 = HP 差”精确成立。
    i=round(2_097_152*(heated.hp-22.0)/100.0*1024)
    assert attacked.hp==100*i/2_147_483_648
    assert attacked.pick_baseline_hp==heated.pick_baseline_hp-(heated.hp-attacked.hp)
    for seq<-3..5,do: assert({:ok,_}=operate(c,19,seq))
    assert elem(observe(c.w).phase_inventory[{1001,13}],1)==0.0
    build=%{request_id: 6,client_intent_seq: 6,logical_scene_id: 1,action: 1,material: 13,tool_id: 1,coord: {63,1,2}}
    assert {:error,:broken_material}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,c.actor,build)
  end

  @tag :phase_coverage
  test "新增雪和玄武岩由同一作者事务初始化，付费熔岩搬运与冷恢复不补焓",c do
    expanded_phase_catalog(c)
    deposits=Path.join(c.root,"phase-deposits.json")
    File.write!(deposits,Jason.encode!(%{deposits: [%{macro: [63,1,2],material: 13},%{macro: [65,1,2],material: 4}]}))
    assert {:ok,_}=World.liquid_experiment(c.w,deposits)
    initial=row(c.w,{63,1,2})
    assert initial.material==13 and initial.hp==100.0
    assert_in_delta initial.phase_energy_j,-31_102_500.0,1.0e-6
    assert observe(c.w).liquid_units[{65,1,2}]==@capacity
    assert {:ok,_}=operate(c,14,1,{63,1,2})
    lava=row(c.w,{63,1,2})
    assert lava.material==22
    actor=Map.merge(c.actor,%{received_us: 2_000_000,clock_node: node()})
    assert {:ok,_}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,actor,%{request_id: 2,client_intent_seq: 2,
      logical_scene_id: 1,action: 2,material: 22,tool_id: 11,coord: {63,1,2}})
    saved=observe(c.w)
    assert saved.material_balances[{1001,22}]==@quarter
    assert_in_delta elem(saved.phase_inventory[{1001,22}],0),lava.phase_energy_j/4,1.0e-6
    assert {:ok,_}=operate(c,14,3,{65,1,2})
    assert row(c.w,{65,1,2}).material==21
    for seq<-4..9,do: assert({:ok,_}=operate(c,13,seq,{65,1,2}))
    assert row(c.w,{65,1,2}).material==20
    assert observe(c.w).liquid_units[{65,1,2}]==@capacity
    # 普通倒入另一格并凝固，量与携带焓沿同一库存SSOT结算。
    actor=Map.merge(c.actor,%{received_us: 10_000_000,clock_node: node()})
    assert {:ok,_}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,actor,%{request_id: 10,client_intent_seq: 10,
      logical_scene_id: 1,action: 3,material: 22,tool_id: 12,coord: {64,1,2}})
    assert row(c.w,{64,1,2}).material==22
    assert_in_delta row(c.w,{64,1,2}).phase_energy_j,lava.phase_energy_j/4,1.0e-6
    assert {:ok,_}=operate(c,13,11,{64,1,2})
    assert row(c.w,{64,1,2}).material==13
    assert observe(c.w).liquid_units[{64,1,2}]==@quarter
    saved=observe(c.w)
    assert :ok=World.compact(c.w)
    stop_supervised!(World)
    w=start_supervised!({World,Keyword.put(c.opts,:production_materials,[4,13,15,20,21,22])})
    recovered=observe(w)
    assert recovered.phase_inventory==saved.phase_inventory
    assert recovered.liquid_units==saved.liquid_units
    assert recovered.thermal.phase_authored_units==3*@capacity
  end

  test "fully broken Ice stays finite carried fragments and cannot build a zero-HP collider",c do
    for batch<-0..3 do
      seq=batch*10+1
      assert {:ok,_}=transfer(c,3,seq,{63,1,2})
      freeze(c,seq+1)
      Enum.reduce_while((seq+3)..(seq+8),nil,fn attack,_ ->
        if row(c.w,{63,1,2})==nil,do: {:halt,nil},else: (assert {:ok,_}=operate(c,19,attack); {:cont,nil})
      end)
    end
    s=observe(c.w)
    assert s.liquid_units==%{}
    assert s.material_balances[{1001,20}]==@capacity
    assert elem(s.phase_inventory[{1001,20}],1)==0.0
    before=observe(c.w)
    build=%{request_id: 40,client_intent_seq: 40,logical_scene_id: 1,action: 1,material: 20,tool_id: 1,coord: {64,1,2}}
    assert {:error,:broken_material}=VoxelRegion.TestSupport.confirmed_production_intent(c.w,c.actor,build)
    after_reject=observe(c.w)
    assert after_reject.material_balances==before.material_balances
    assert after_reject.phase_inventory==before.phase_inventory
    assert after_reject.liquid_units==%{}
  end

  @tag water_units: 28
  test "real thin-water mining seam skips water for stone and phase ray uses exact height",c do
    assert {:ok,_}=World.apply_edit(c.w,{63,1,2},11)
    assert {:ok,_}=transfer(c,3,1,{63,2,2})
    :ok=GenServer.call(c.actor.player,{:eye,{63.5,3.5,2.5}})
    query=%{request_id: 2,client_intent_seq: 2,logical_scene_id: 1,action: 0,tool_id: 1,
      direction: {0.0,-1.0,0.0},micro: {504,8,16},granularity: 0,incarnation: 0,owner: {0,0},material: 11}
    assert {:ok,stone}=World.tool_intent(c.w,c.actor,query)
    assert stone.material==11
    attack=Map.merge(query,Map.take(stone,[:micro,:granularity,:incarnation,:owner,:material])) |> Map.put(:action,1)
    assert {:ok,_}=World.tool_intent(c.w,Map.merge(c.actor,%{received_us: 2_000_000,clock_node: node()}),attack)
    assert row(c.w,{63,1,2}).hp<stone.hp
    :ok=GenServer.call(c.actor.player,{:eye,{62.5,2.0625,2.5}})
    phase=%{query | tool_id: 13,material: 21,direction: {1.0,0.0,0.0}}
    assert {:error,:no_target}=World.tool_intent(c.w,c.actor,phase)
    :ok=GenServer.call(c.actor.player,{:eye,{62.5,2.0+14/@capacity,2.5}})
    assert {:ok,water}=World.tool_intent(c.w,c.actor,phase)
    freeze=Map.merge(phase,Map.take(water,[:micro,:granularity,:incarnation,:owner,:material]))
      |> Map.merge(%{action: 1,request_id: 3,client_intent_seq: 3})
    assert {:ok,_}=World.tool_intent(c.w,Map.merge(c.actor,%{received_us: 3_000_000,clock_node: node()}),freeze)
    assert row(c.w,{63,2,2}).material==20
    :ok=GenServer.call(c.actor.player,{:eye,{62.5,2.0625,2.5}})
    assert {:error,:no_target}=World.tool_intent(c.w,c.actor,%{phase | tool_id: 1,material: 20})
  end

  @tag :gm
  test "GM drain removes partial liquid phase state without changing outside water or inventory", c do
    assert {:ok, _} = transfer(c, 3, 1, {63, 1, 2})
    assert {:ok, _} = transfer(c, 3, 2, {64, 1, 2})
    assert {:ok, _} = World.gm(c.w, "ice", :fill, %{box: {{63, 2, 2}, {63, 2, 2}}, material: 20})
    before = observe(c.w)
    assert before.liquid_units == %{{63, 1, 2} => 524_288, {64, 1, 2} => 524_288, {63, 2, 2} => @capacity}
    # 1/4 m³ 水：潜热 334 MJ/m³ + 高于熔点 20 K 的显热，手算 104.4 MJ。
    assert_in_delta row(c.w, {63, 1, 2}).phase_energy_j, 104_400_000.0, 0.001
    outside = row(c.w, {64, 1, 2})
    args = %{box: {{63, 1, 2}, {63, 2, 2}}}
    assert {:ok, %{cells: 1, units: 524_288} = receipt} = World.gm(c.w, "partial-drain", :drain, args)
    after_drain = observe(c.w)
    assert after_drain.seq == before.seq + 1
    assert after_drain.liquid_units == %{{64, 1, 2} => 524_288, {63, 2, 2} => @capacity}
    assert row(c.w, {63, 1, 2}) == nil
    assert row(c.w, {63, 2, 2}).material == 20
    # Observation 的快照投影统一更新 seq；其余身份、数量相关属性和焓须逐字段不变。
    assert row(c.w, {64, 1, 2}) == %{outside | seq: after_drain.seq}
    assert after_drain.phase_inventory == before.phase_inventory
    assert after_drain.material_balances == before.material_balances
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    assert row(w, {63, 1, 2}) == nil
    assert observe(w).liquid_units == after_drain.liquid_units
    assert {:ok, ^receipt} = World.gm(w, "partial-drain", :drain, args)
  end

  @tag :gm
  @tag :recolor
  test "GM recolor resets material phase state without touching adjacent partial water", c do
    assert {:ok, _} = transfer(c, 3, 1, {63, 1, 2})
    assert {:ok, _} = World.gm(c.w, "ice", :fill, %{box: {{63, 2, 2}, {63, 2, 2}}, material: 20})
    before = observe(c.w)
    water = row(c.w, {63, 1, 2})
    assert row(c.w, {63, 2, 2}).material == 20
    assert {:ok, %{changed: 1, skipped: 1}} = World.gm(c.w, "ice-to-stone", :recolor,
      %{from: 20, to: 11, cells: [{63, 2, 2}, {63, 1, 2}]})
    stone = observe(c.w)
    assert stone.liquid_units == %{{63, 1, 2} => 524_288}
    assert row(c.w, {63, 2, 2}) == nil
    assert row(c.w, {63, 1, 2}) == %{water | seq: stone.seq}
    assert {:ok, %{changed: 1, skipped: 0} = receipt} = World.gm(c.w, "stone-to-ice", :recolor,
      %{from: 11, to: 20, cells: [{63, 2, 2}]})
    ice = row(c.w, {63, 2, 2})
    after_recolor = observe(c.w)
    assert ice.material == 20
    assert ice.hp == ice.max_hp
    # 该夹具冰比热 1.93 MJ/K、环境比相变温度高 20 K：初态显热 38.6 MJ。
    assert_in_delta ice.phase_energy_j, 38_600_000.0, 0.001
    assert after_recolor.liquid_units == %{{63, 1, 2} => 524_288, {63, 2, 2} => @capacity}
    assert row(c.w, {63, 1, 2}) == %{water | seq: after_recolor.seq}
    assert after_recolor.phase_inventory == before.phase_inventory
    assert after_recolor.material_balances == before.material_balances
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    assert row(w, {63, 2, 2}) == ice
    assert observe(w).liquid_units == after_recolor.liquid_units
    assert {:ok, ^receipt} = World.gm(w, "stone-to-ice", :recolor,
      %{from: 11, to: 20, cells: [{63, 2, 2}]})
  end

  @tag :native_phase
  test "existing native thermal ambient exchange fills latent interval then melts in one quantity transaction",c do
    assert {:ok,_}=transfer(c,3,1,{63,1,2})
    freeze(c,2)
    assert {:ok,_}=operate(c,14,4)
    before=observe(c.w)
    energy=row(c.w,{63,1,2}).phase_energy_j
    assert row(c.w,{63,1,2}).material==20
    send(c.w,:thermal_commit)
    next=observe(c.w)
    water=row(c.w,{63,1,2})
    assert water.material==21 and water.phase_energy_j>=83_500_000.0
    assert next.liquid_units==%{{63,1,2}=>@quarter}
    assert_in_delta water.phase_energy_j,energy+next.thermal.environment_j-before.thermal.environment_j,0.01
    assert total(c.w)==@capacity
  end
end
