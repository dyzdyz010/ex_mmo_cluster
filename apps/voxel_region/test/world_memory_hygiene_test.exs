defmodule VoxelRegion.WorldMemoryHygieneTest do
  @moduledoc """
  只测试 Slice 3 的长稳内存卫生不变量：
  1. 灵炁过期记录在 `compact` / 切点边界账目安全归一化（`field_background_j` 吸收 `rest - A₀`，闭合式零误差且冷重启一致）；
  2. 角色离线 / 崩溃清理 `caster_coherence` 与 `caster_recipients`，且不误伤新会话；`quote_admissions` 清掉过窗角色同时保留 1 s 内跨重连窗口；
  3. 进食收据 `food_receipts` 在收到持久化游标回执后以 `nil` 墓碑事务退休并同步到副本与冷重启；
  4. `PropertyObservation.project/2` 剥离全局 `:thermal`，不向本地订阅者与 Replica 传播全图热状态。
  """
  use ExUnit.Case, async: true
  @moduletag :t1

  alias VoxelRegion.{AnimaField, PropertyObservation, World}
  alias VoxelRegion.TestSupport.{Actor, Log, Source}
  alias VoxelRegion.World.{Casting, MagicAdmission, Production}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @gather_catalog "1338b18efa9c1499667f84a648c4758eabb3df2fdf1f74d89317336330fa2dd5"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Path.join([@fixtures, "magic", @gather_catalog <> ".json"])
  @gather_50kj Base.decode16!("020001003d21f4", case: :lower)
  @stone 11
  @box {{-1, -1, -1}, {2, 2, 2}}

  defmodule TestClock do
    def new(us \\ 0) do
      ref = :atomics.new(1, signed: true)
      :atomics.put(ref, 1, us)
      ref
    end

    def now(ref), do: :atomics.get(ref, 1)
    def set(ref, us), do: :atomics.put(ref, 1, us)
  end

  defmodule MonotonicClock do
    def now(now_ms), do: now_ms
  end

  test "1. 灵炁过期记录归一化：保持账目闭合式不变、清理记录并跨重启保留" do
    params = %{background_j_per_m3: 2000.0, recovery_s: 600.0, snap_j: 0.01}
    records = %{{0, 0, 0} => %{a_j: 500.0, at_us: 1_000_000}, {1, 0, 0} => %{a_j: 100.0, at_us: 1_000_000}}
    expired_us = 1_000_000 + 10_000 * 1_000_000

    # 纯函数 AnimaField.expire/5：delta 全为 nil，background_j = Σ (rest - a0)
    change = AnimaField.expire(records, params, expired_us)
    assert change.delta == %{{0, 0, 0} => nil, {1, 0, 0} => nil}
    assert_in_delta change.background_j, (2000.0 - 500.0) + (2000.0 - 100.0), 1.0e-9

    # 限制单批上限时只取前 1 条；limit <= 0 返回空 delta
    partial = AnimaField.expire(records, params, expired_us, fn _ -> 1.0 end, 1)
    assert map_size(partial.delta) == 1
    empty = AnimaField.expire(records, params, expired_us, fn _ -> 1.0 end, 0)
    assert empty == %{delta: %{}, background_j: 0.0}

    # 未标驻留的分批暂存页上的灵炁记录不得在 prune_expired_anima 时被提前读取（避免 :base 未到错算 μ_eff）
    staged_state = %{
      magic: %{anima: params},
      anima: %{{0, 0, 0} => %{a_j: 500.0, at_us: 1_000_000}},
      anima_ledger: %{field_background_j: 0.0},
      resident: MapSet.new(),
      page_store: %{level: :ok},
      server_clock: {TestClock, TestClock.new(expired_us)}
    }

    assert Casting.prune_expired_anima(staged_state) == staged_state

    # 端到端 World：聚灵 -> 时钟推进过吸附期 -> compact 归一化 -> 账目闭合且记录归零
    root = Path.join(System.tmp_dir!(), "anima_hygiene_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    clock = TestClock.new(0)
    props_path = Path.join([@fixtures, "combustion", @properties <> ".json"])
    env_path = Path.join([@fixtures, "combustion", "environment-radiation.json"])
    digest = :crypto.hash(:sha256, File.read!(@catalog))

    opts = [
      source: Source,
      log: Log,
      root: root,
      observer: self(),
      name: nil,
      server_clock: {TestClock, clock},
      property_catalog_path: props_path,
      thermal_environment_path: env_path,
      magic_catalog_path: @catalog
    ]

    w = start_supervised!({World, opts}, id: :anima_world)
    {:ok, _} = World.apply_edits(w, for(x <- -2..2, z <- -2..2, do: {{x, 0, z}, @stone}))

    actor_base = %{
      cid: 1001,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: {0.5, 2.5, 0.5},
      feet: {0.5, 1.0, 0.5},
      tick_us: 16_667,
      controller: :player
    }

    actor = Map.put(actor_base, :player, start_supervised!({Actor, actor_base}, id: make_ref()))

    req = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: digest,
      direction: {1.0, 0.0, 0.0},
      program: @gather_50kj,
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    ingress = Map.merge(actor, %{received_us: 1_000_000, clock_node: node()})
    assert {:ok, %{outcome: nil}} = VoxelRegion.TestSupport.spell(w, ingress, req)

    before = World.simulation_snapshot(w, [1001], @box).anima_accounting
    assert before.record_count > 0
    assert_anima_closed(before)

    # 推进时间超过全部记录的到期时刻，再 compact 触发账目安全归一化
    max_exp = before.records |> Map.values() |> Enum.map(& &1.expires_at_us) |> Enum.max()
    TestClock.set(clock, max_exp + 1_000_000)
    assert :ok = World.compact(w)

    after_prune = World.simulation_snapshot(w, [1001], @box).anima_accounting
    assert after_prune.record_count == 0
    assert after_prune.ledger.field_background_j > before.ledger.field_background_j
    assert_anima_closed(after_prune)

    # 冷重启验证日志 + PageStore 恢复一致
    :ok = stop_supervised(:anima_world)
    w2 = start_supervised!({World, opts}, id: :anima_world_2)

    reloaded = World.simulation_snapshot(w2, [1001], @box).anima_accounting
    assert reloaded.record_count == 0
    assert_in_delta reloaded.ledger.field_background_j, after_prune.ledger.field_background_j, 1.0e-5
    assert_anima_closed(reloaded)
  end

  test "2. 角色离线/崩溃清理每角色缓存且不误伤新会话；quote_admissions 清理过窗并保留 1s 窗口" do
    old_pid = spawn(fn -> Process.sleep(:infinity) end)
    new_pid = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      Process.exit(old_pid, :kill)
      Process.exit(new_pid, :kill)
    end)

    state = %{
      magic_presence: %{},
      passive_anima_at: %{1 => 100, 2 => 200},
      caster_coherence: %{1 => {{1, 1}, 0.9}, 2 => {{2, 1}, 0.8}},
      caster_recipients: %{1 => {self(), {1, 1}}, 2 => {self(), {2, 1}}}
    }

    # old_pid 被 new_pid 接管后，迟到的 old_pid :absent 不得误删新会话的缓存
    state = MagicAdmission.presence(state, 1, old_pid, :present)
    state = MagicAdmission.presence(state, 1, new_pid, :present)
    state = MagicAdmission.presence(state, 1, old_pid, :absent)
    assert Map.has_key?(state.caster_coherence, 1)
    assert Map.has_key?(state.caster_recipients, 1)

    # new_pid 正常 :absent 时彻底清理
    state = MagicAdmission.presence(state, 1, new_pid, :absent)
    refute Map.has_key?(state.caster_coherence, 1)
    refute Map.has_key?(state.caster_recipients, 1)

    # 进程崩溃 :DOWN 时彻底清理（含 passive_anima_at）
    state = MagicAdmission.presence(state, 2, new_pid, :present)
    state = MagicAdmission.down(state, new_pid)
    refute Map.has_key?(state.passive_anima_at, 2)
    refute Map.has_key?(state.caster_coherence, 2)
    refute Map.has_key?(state.caster_recipients, 2)

    # 若新 pid 已通过 caster_monitors 接管，旧 pid 的 :absent 不得误删新会话缓存
    state_with_monitor = %{
      magic_presence: %{},
      passive_anima_at: %{3 => 300},
      caster_coherence: %{3 => {{3, 2}, 0.95}},
      caster_recipients: %{3 => {self(), {3, 2}}},
      caster_monitors: %{3 => {new_pid, make_ref()}},
      bodies: %{}
    }

    state_with_monitor = MagicAdmission.presence(state_with_monitor, 3, old_pid, :present)
    state_with_monitor = MagicAdmission.presence(state_with_monitor, 3, old_pid, :absent)
    assert Map.has_key?(state_with_monitor.caster_coherence, 3)
    assert Map.has_key?(state_with_monitor.caster_recipients, 3)

    # 端到端 World 重叠会话双双退出（新 pid 先退、旧 pid 后退）：不得残留死 caster_monitors、coherence 或 recipients
    overlap_root = Path.join(System.tmp_dir!(), "caster_overlap_#{System.unique_integer([:positive])}")
    File.mkdir_p!(overlap_root)
    on_exit(fn -> File.rm_rf!(overlap_root) end)

    w_overlap =
      start_supervised!(
        {World, [source: Source, log: Log, root: overlap_root, observer: self(), name: nil]},
        id: :caster_overlap_world
      )

    p_old = spawn(fn -> Process.sleep(:infinity) end)
    p_new = spawn(fn -> Process.sleep(:infinity) end)
    id_old = %{session_epoch: 1}
    id_new = %{session_epoch: 2}

    send(w_overlap, {:caster_presence, 7001, p_old, :present})
    send(w_overlap, {:body_coherence, 7001, p_old, 0.9, self(), id_old})
    send(w_overlap, {:body_coherence, 7001, p_new, 0.8, self(), id_new})
    _ = :sys.get_state(w_overlap)

    # 新 pid 先崩溃退出，此时旧 pid 仍在 magic_presence 中；随后旧 pid 也退出，三张表必须全部清空
    Process.exit(p_new, :kill)
    Process.sleep(30)
    Process.exit(p_old, :kill)
    Process.sleep(30)

    final_state = :sys.get_state(w_overlap)
    refute Map.has_key?(final_state.caster_monitors, 7001)
    refute Map.has_key?(final_state.caster_coherence, 7001)
    refute Map.has_key?(final_state.caster_recipients, 7001)
    refute Map.has_key?(final_state.magic_presence, 7001)

    # quote_admissions：只清已过 1 s 窗口的离线角色，保留仍在 1 s 内的跨重连窗口
    now_ms = 10_000

    q_state = %{
      clock: {MonotonicClock, now_ms},
      quote_admissions: %{
        10 => [now_ms - 5_000],
        11 => [now_ms - 200, now_ms - 1_500]
      }
    }

    pruned = Casting.prune_quote_admissions(q_state)
    refute Map.has_key?(pruned.quote_admissions, 10)
    assert pruned.quote_admissions[11] == [now_ms - 200]
  end

  test "3. food_receipts 墓碑合并与回执退休，并可冷重启恢复" do
    # 纯函数合并：nil 墓碑删除对应 seq，角色表变空后删除角色键
    merged =
      Production.merge_food_receipts(
        %{1001 => %{3 => %{protein_g: 1.0, energy_j: 100.0}, 5 => %{protein_g: 2.0, energy_j: 200.0}}},
        %{1001 => %{3 => nil}}
      )

    assert merged == %{1001 => %{5 => %{protein_g: 2.0, energy_j: 200.0}}}
    assert Production.merge_food_receipts(merged, %{1001 => %{5 => nil}}) == %{}

    # World 端到端：ack_food_receipts 写墓碑事务，快照与冷重启后均清空
    root = Path.join(System.tmp_dir!(), "food_ack_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    catalog = Path.join(root, "properties.json")

    materials =
      for id <- 0..36 do
        base = %{
          material_id: id,
          max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
          defense: 2.0,
          tags: [],
          responses: [%{action: "damage", multiplier: 1.0}]
        }

        if id == 36,
          do: Map.merge(base, %{max_hp_per_macro: 10.0, place_units: 64, food: %{protein_g: 1.08, energy_j: 75_362.4}}),
          else: base
      end

    File.write!(
      catalog,
      Jason.encode!(%{
        schema_version: 1,
        tags: [%{id: "damage"}],
        materials: materials,
        tools: [%{id: "pickaxe", tool_id: 1, action: "damage", power: 30.0, range_macro: 6.0, interval_seconds: 0.5}],
        definitions: []
      })
    )

    opts = [
      source: Source,
      log: Log,
      root: root,
      observer: self(),
      name: nil,
      property_catalog_path: catalog,
      production_materials: [36]
    ]

    w = start_supervised!({World, opts}, id: :food_world)

    me = self()
    actor = %{
      cid: 1001,
      gate: me,
      player: me,
      identity: :test_session,
      refresh: fn _, _ -> {:ok, %{cid: 1001, gate: me, player: me, identity: :test_session}} end
    }

    assert {:ok, _} = World.material_supply(w, 1001, "food-ack-test", %{36 => 128})

    eat = %{
      request_id: 10,
      client_intent_seq: 10,
      logical_scene_id: 1,
      action: 5,
      coord: {0, 0, 0},
      tool_id: 1,
      material: 36
    }

    assert {:ok, eat_seq} = World.production_intent(w, actor, eat)
    assert Map.has_key?(food_snapshot(w).food_receipts[1001], eat_seq)

    # 模拟 Player 持久化游标后回执 World
    World.ack_food_receipts(w, 1001, eat_seq)
    assert :ok = World.compact(w)
    assert food_snapshot(w).food_receipts == %{}

    # 冷重启后仍保持已退休状态
    :ok = stop_supervised(:food_world)
    w2 = start_supervised!({World, opts}, id: :food_world_2)
    assert food_snapshot(w2).food_receipts == %{}
  end

  test "4. PropertyObservation.project/2 剥离全局 :thermal，保留窗口内属性与结构" do
    box = {{0, 0, 0}, {1, 1, 1}}
    txn = %{seq: 9, entries: [], coarse: [], thermal: %{cells: %{{0, 0, 0} => %{temp_k: 400.0}}}, epochs: %{{1, 1, 1} => 2}}
    projected = PropertyObservation.project(txn, box)
    refute Map.has_key?(projected, :thermal)
    assert projected.seq == 9
    assert projected.epochs == %{{1, 1, 1} => 2}
  end

  defp food_snapshot(w) do
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(w, {{0, 0, 0}, {1, 1, 1}}, self(), ref, false)
    assert_receive {:canonical_snapshot, ^ref, snapshot}
    snapshot
  end

  defp assert_anima_closed(anima) do
    taken_j = Map.get(anima.ledger, :field_taken_mj, 0) / 1000.0
    bg_j = Map.get(anima.ledger, :field_background_j, 0.0)
    shift_j = Map.get(anima.ledger, :anima_rest_shift_j, 0.0)
    expected = bg_j + anima.pending_j + shift_j - taken_j
    assert_in_delta anima.deviation_j, expected, 1.0e-5
  end
end
