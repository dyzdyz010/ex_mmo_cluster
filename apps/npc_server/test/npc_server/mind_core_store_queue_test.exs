defmodule NpcServer.MindCoreStoreQueueTest do
  @moduledoc """
  MindCore 底座（Store / QueueView / G0）纯算法测试（@moduletag :t0）。

  覆盖单写者强制、JSON 冷重启无损往返、P0-1 补槽消费防回退、F-7 全部 14 态与 F-O-7 打断语义、
  间接环检测、F-8 卡住判定与去重、M-3f D-4 plan_empty?、P1-7 window.to 定时修复与 G0 动态工具槽。
  """
  use ExUnit.Case, async: true

  @moduletag :t0

  alias NpcServer.Abilities
  alias NpcServer.MindCore.{G0, QueueView, Store}

  @day1_0800 %{day: 1, minute: 8 * 60}
  @day1_0900 %{day: 1, minute: 9 * 60}
  @day1_1000 %{day: 1, minute: 10 * 60}
  @day1_1610 %{day: 1, minute: 16 * 60 + 10}
  @day1_1630 %{day: 1, minute: 16 * 60 + 30}
  @day1_1705 %{day: 1, minute: 17 * 60 + 5}

  defp add_todo(store, attrs) do
    base = %{
      kind: :todo,
      what: "do work",
      why: "needed",
      how: %{way: "stay_a_while"},
      created_at: @day1_0800
    }

    Store.commit!(store, :accept, :add_node, Map.merge(base, attrs))
  end

  defp add_schedule(store, attrs) do
    base = %{
      kind: :schedule,
      what: "scheduled task",
      why: "routine",
      how: %{way: "stay_a_while"},
      window: %{day: 1, from: 9 * 60, to: 11 * 60},
      created_at: @day1_0800
    }

    Store.commit!(store, :accept, :add_node, Map.merge(base, attrs))
  end

  defp rate(store, node_id, tier) do
    Store.commit!(store, :importance, :set_tier, %{node_id: node_id, tier: tier})
  end

  describe "Store 单写者约束与事实语义" do
    test "每个受保护栏位拒绝越权写者并返回 {:error, {:unauthorized_writer, writer, column}}" do
      store = Store.new()

      cases = [
        {:decide, :add_node, %{kind: :todo, what: "x", created_at: @day1_0800}, :tree},
        {:slot, :set_not_before, %{node_id: "t1", at: @day1_0900}, :not_before_planned},
        {:accept, :set_tier, %{node_id: "t1", tier: 2}, :tier},
        {:decide, :set_last_run,
         %{node_id: "t1", frame_id: "f1", status: :completed, reason: nil, at: @day1_0900},
         :last_run},
        {:accept, :open_frame,
         %{node: "t1", way: "stay_a_while", params: [], started_at: @day1_0800}, :frame_binding},
        {:decide, :run_frame, %{frame_id: "f1", step: 0, atom: "travel", updated_at: @day1_0800},
         :frame_progress},
        {:slot, :write_experience,
         %{name: "w", intent: "i", params: %{}, steps: %{}, updated_at: @day1_0800},
         :experiences},
        {:accept, :record_experience_stat,
         %{name: "w", version: 1, status: :completed, reason: nil, at: @day1_0800},
         :experience_stats},
        {:slot, :append_way_judgment,
         %{name: "w", version: 1, verdict: :judged, note: "ok", at: @day1_0800}, :way_judgments},
        {:decide, :append_diary, %{text: "hi", at: @day1_0800}, :diary},
        {:outer, :set_understanding, %{text: "world"}, :understanding},
        {:slot, :note_region,
         %{name: "plaza", min: [0, 0], max: [10, 10], note: "", at: @day1_0800}, :regions_noted},
        {:accept, :record_queried_region, %{min: [0, 0], max: [10, 10], at: @day1_0800},
         :regions_queried},
        {:decide, :note_source,
         %{name: "quarry", box: [[0, 0, 0], [2, 2, 2]], material: 1, note: "", at: @day1_0800},
         :sources_noted},
        {:slot, :advance_decide_cursor, %{to: 1}, :decide_cursor},
        {:decide, :advance_inner_cursor, %{to: 1}, :inner_cursor},
        {:accept, :set_awaiting_thought,
         %{reason: :stop_and_think, root: nil, frame_id: nil, requested_at: @day1_0800},
         :awaiting_thought},
        {:decide, :put_slot_answer,
         %{frame_id: "f1", slot: "s", value: 1, mode: :values, pick: nil, at: @day1_0800},
         :slot_answers},
        {:accept, :set_boot, %{known: "", designs: [], needs: %{}, scene_id: "s0"}, :boot}
      ]

      for {writer, op, payload, expected_column} <- cases do
        assert {:error, {:unauthorized_writer, ^writer, ^expected_column}} =
                 Store.commit(store, writer, op, payload)
      end

      assert_raise ArgumentError, fn ->
        Store.commit!(store, :slot, :set_tier, %{node_id: "t1", tier: 3})
      end
    end

    test "事实日志按种类严格校验单写者，且 :said 与 :stuck 强制 judged: true（修 P2-2）" do
      store = Store.new()

      # 越权写事实一律被拒
      assert {:error, {:unauthorized_writer, :body, :facts}} =
               Store.commit(store, :body, :append_fact, %{
                 kind: :outcome,
                 text: "done",
                 at: @day1_0800
               })

      assert {:error, {:unauthorized_writer, :slot, :facts}} =
               Store.commit(store, :slot, :append_fact, %{
                 kind: :heard,
                 text: "hello",
                 at: @day1_0800
               })

      assert {:error, {:unauthorized_writer, :decide, :facts}} =
               Store.commit(store, :decide, :append_fact, %{
                 kind: :said,
                 text: "hi",
                 at: @day1_0800
               })

      assert {:error, {:unauthorized_writer, :outer, :facts}} =
               Store.commit(store, :outer, :append_fact, %{
                 kind: :stuck,
                 text: "stuck",
                 at: @day1_0800
               })

      # 各类合法写入
      store =
        store
        |> Store.commit!(:slot, :append_fact, %{kind: :outcome, text: "ok", at: @day1_0800})
        |> Store.commit!(:body, :append_fact, %{kind: :heard, text: "hey", at: @day1_0800})
        |> Store.commit!(:body, :append_fact, %{kind: :hit, text: "ouch", at: @day1_0800})
        |> Store.commit!(:body, :append_fact, %{
          kind: :projectile_hit,
          text: "arrow",
          at: @day1_0800
        })
        |> Store.commit!(:body, :append_fact, %{
          kind: :body_changed,
          text: "hungry",
          at: @day1_0800
        })
        |> Store.commit!(:outer, :append_fact, %{
          kind: :said,
          text: "hello back",
          at: @day1_0800,
          judged: false
        })
        |> Store.commit!(:decide, :append_fact, %{
          kind: :stuck,
          text: "root stuck",
          at: @day1_0800,
          judged: false,
          data: %{"root" => "t1", "ends" => []}
        })

      said_fact = Enum.find(store.facts, &(&1.kind == :said))
      stuck_fact = Enum.find(store.facts, &(&1.kind == :stuck))

      assert said_fact.judged == true
      assert stuck_fact.judged == true

      unjudged_kinds = store |> Store.unjudged_facts() |> Enum.map(& &1.kind)
      assert :said not in unjudged_kinds
      assert :stuck not in unjudged_kinds
      assert unjudged_kinds == [:outcome, :heard, :hit, :projectile_hit, :body_changed]
    end

    test "regions_queried 有界上限为 32 条" do
      store =
        Enum.reduce(1..40, Store.new(), fn i, acc ->
          Store.commit!(acc, :slot, :record_queried_region, %{
            min: [i, 0],
            max: [i + 5, 5],
            at: %{day: 1, minute: i}
          })
        end)

      assert length(store.regions_queried) == 32
      assert hd(store.regions_queried).min == [9, 0]
      assert List.last(store.regions_queried).min == [40, 0]
    end
  end

  describe "Store JSON 持久化无损冷重启往返" do
    test "to_map |> Jason.encode! |> Jason.decode! |> from_map 全栏位完全一致" do
      store =
        Store.new(experiences: G0.experiences())
        |> Store.commit!(:boot, :set_boot, %{
          known: "Village square is at origin.",
          designs: [%{"id" => "abc"}],
          needs: %{"wood" => 10},
          scene_id: "scene_main",
          regions: [
            %{name: "square", min: [-10, -10], max: [10, 10], note: "boot", at: @day1_0800}
          ]
        })
        |> add_schedule(%{id: "s1", how: nil, window: %{day: 1, from: 9 * 60, to: 12 * 60}})
        |> add_todo(%{
          id: "g1",
          kind: :subgoal,
          parent: "s1",
          how: %{way: "stay_a_while"},
          bindings: %{"seconds" => 300}
        })
        |> add_todo(%{
          id: "c1",
          kind: :command,
          how: nil,
          calls: [%{"atom" => "query_balances", "args" => %{}}]
        })
        |> Store.commit!(:accept, :set_not_before, %{node_id: "g1", at: @day1_0900})
        |> rate("s1", 3)
        |> rate("c1", 2)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f1",
          node: "g1",
          way: "stay_a_while",
          way_version: 1,
          params: ["place", "seconds"],
          started_at: @day1_0900
        })
        |> Store.commit!(:decide, :bind_slot, %{frame_id: "f1", slot: "seconds", value: 300})
        |> Store.commit!(:decide, :await_thought_on_frame, %{
          frame_id: "f1",
          slot: "place",
          pending_slot: %{"slot" => "place", "options" => %{}}
        })
        |> Store.commit!(:accept, :put_slot_answer, %{
          frame_id: "f1",
          slot: "place",
          value: %{"x" => 1, "z" => 2},
          mode: :values,
          pick: nil,
          at: @day1_0900
        })
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "c1",
          frame_id: "f0",
          status: :completed,
          reason: "done",
          at: @day1_0900
        })
        |> Store.commit!(:slot, :record_experience_stat, %{
          name: "stay_a_while",
          version: 1,
          status: :completed,
          reason: nil,
          at: @day1_0900
        })
        |> Store.commit!(:accept, :append_way_judgment, %{
          name: "stay_a_while",
          version: 1,
          verdict: :judged,
          note: "reliable",
          at: @day1_0900
        })
        |> Store.commit!(:accept, :append_diary, %{text: "Quiet morning", at: @day1_0900})
        |> Store.commit!(:accept, :set_understanding, %{text: "Stone lies north."})
        |> Store.commit!(:accept, :note_region, %{
          name: "north_hill",
          min: [0, 20],
          max: [20, 40],
          note: "stone",
          at: @day1_0900
        })
        |> Store.commit!(:slot, :record_queried_region, %{
          min: [0, 0],
          max: [8, 8],
          at: @day1_0900
        })
        |> Store.commit!(:accept, :note_source, %{
          name: "stone_pile",
          box: [[1, 0, 21], [3, 2, 23]],
          material: 2,
          note: "good stone",
          at: @day1_0900
        })
        |> Store.commit!(:body, :append_fact, %{
          kind: :heard,
          text: "Good morning!",
          at: @day1_0900,
          data: %{"speaker_id" => 42}
        })
        |> Store.commit!(:outer, :append_fact, %{kind: :said, text: "Morning!", at: @day1_0900})
        |> Store.commit!(:decide, :advance_decide_cursor, %{to: 1})
        |> Store.commit!(:inner, :advance_inner_cursor, %{to: 1})
        |> Store.commit!(:decide, :set_awaiting_thought, %{
          reason: :slot_open,
          root: "s1",
          frame_id: "f1",
          requested_at: @day1_0900
        })

      encoded = store |> Store.to_map() |> Jason.encode!()
      decoded_json = Jason.decode!(encoded)

      assert {:ok, restored} = Store.from_map(decoded_json)
      assert restored == store

      # 坏数据显式失败
      assert {:error, _} = Store.from_map(%{"broken" => true})
      assert {:error, _} = Store.from_map("not a map")
    end
  end

  describe "P0-1 根治：consume_slot_answer/3 消费清理与 answered_slots 锁定" do
    test "消费补槽答案同时移除 slot_answers、记入 answered_slots，且阻止 B-7 重试该区域槽" do
      store =
        Store.new()
        |> add_todo(%{id: "t1", how: %{way: "gather_and_return"}})
        |> rate("t1", 2)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f1",
          node: "t1",
          way: "gather_and_return",
          way_version: 1,
          params: ["region for source", "source"],
          started_at: @day1_0800
        })
        |> Store.commit!(:decide, :await_thought_on_frame, %{
          frame_id: "f1",
          slot: "region for source",
          pending_slot: %{"slot" => "region for source", "options" => %{}}
        })
        |> Store.commit!(:accept, :put_slot_answer, %{
          frame_id: "f1",
          slot: "region for source",
          value: %{"region" => %{"name" => "quarry", "min" => [0, 0], "max" => [10, 10]}},
          mode: :values,
          pick: nil,
          at: @day1_0800
        })
        |> Store.commit!(:decide, :resume_frame_binding, %{frame_id: "f1"})

      assert {:ok, answer, store2} = Store.consume_slot_answer(store, "f1", "region for source")
      assert answer.mode == :values

      assert answer.value == %{
               "region" => %{"name" => "quarry", "min" => [0, 0], "max" => [10, 10]}
             }

      assert Map.get(store2.slot_answers, {"f1", "region for source"}) == nil
      assert "region for source" in store2.frame_binding["f1"].answered_slots

      # 二次消费返回 :none，不会重复循环
      assert :none == Store.consume_slot_answer(store2, "f1", "region for source")

      # 绑定后 B-7 绝不可回退已由表思考显式回答的区域槽
      store3 =
        Store.commit!(store2, :decide, :bind_slot, %{
          frame_id: "f1",
          slot: "region for source",
          value: answer.value
        })

      assert {:error, {:region_slot_answered, "region for source"}} =
               Store.commit(store3, :decide, :retry_region, %{
                 frame_id: "f1",
                 slot: "source",
                 region_slot: "region for source",
                 shown: 0,
                 total: 0
               })
    end
  end

  describe "QueueView F-7 全部 14 态、关闭优先重开与 F-O-7 打断语义" do
    test "准确计算全部 14 种 F-7 节点状态" do
      store =
        Store.new()
        # 1. done (last_run completed)
        |> add_todo(%{id: "n_done"})
        |> rate("n_done", 2)
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "n_done",
          frame_id: "f_done",
          status: :completed,
          reason: nil,
          at: @day1_0900
        })
        # 2. closed (closed_outcome: :given_up)
        |> add_todo(%{id: "n_closed"})
        |> Store.commit!(:accept, :close_node, %{
          node_id: "n_closed",
          outcome: :given_up,
          at: @day1_0900
        })
        # 3. failed (cannot_start fact)
        |> add_todo(%{id: "n_failed"})
        |> rate("n_failed", 2)
        |> Store.commit!(:decide, :append_fact, %{
          kind: :cannot_start,
          text: "no candidates",
          at: @day1_0900,
          data: %{"node_id" => "n_failed", "reason_kind" => "no_candidates"}
        })
        # 4. upstream_failed (after n_failed)
        |> add_todo(%{id: "n_upstream_failed", after: ["n_failed"]})
        |> rate("n_upstream_failed", 2)
        # 5. expired (window 08:00..09:00, now 10:00)
        |> add_schedule(%{id: "n_expired", window: %{day: 1, from: 8 * 60, to: 9 * 60}})
        |> rate("n_expired", 2)
        # 6. no_way (how: nil, calls: nil, no children)
        |> add_todo(%{id: "n_no_way", how: nil})
        # 7. waits_for_steps (parent with non-done child)
        |> add_todo(%{id: "n_parent", how: nil})
        |> rate("n_parent", 2)
        |> add_todo(%{id: "n_child_ready", kind: :subgoal, parent: "n_parent"})
        # 8. not_rated (no tier)
        |> add_todo(%{id: "n_not_rated"})
        # 9. waits_for_thinking (root has a suspended_for_thinking frame)
        |> add_todo(%{id: "n_think_root", how: nil})
        |> rate("n_think_root", 2)
        |> add_todo(%{id: "n_think_child", kind: :subgoal, parent: "n_think_root"})
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_think",
          node: "n_think_child",
          way: "stay_a_while",
          way_version: 1,
          params: ["place"],
          started_at: @day1_0900
        })
        |> Store.commit!(:decide, :await_thought_on_frame, %{
          frame_id: "f_think",
          slot: "place",
          pending_slot: %{"slot" => "place", "options" => %{}}
        })
        # 10. suspended (先在槽里运行，再被高档抢占挂起，遵守 T-1 单槽不变量)
        |> add_todo(%{id: "n_suspended"})
        |> rate("n_suspended", 1)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_susp",
          node: "n_suspended",
          way: "stay_a_while",
          way_version: 1,
          params: [],
          started_at: @day1_0800
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_susp",
          step: 0,
          atom: "travel",
          updated_at: @day1_0800
        })
        |> Store.commit!(:slot, :suspend_frame, %{
          frame_id: "f_susp",
          step: 1,
          atom: "travel",
          updated_at: @day1_0900
        })
        # 11. running (live frame running in slot)
        |> add_todo(%{id: "n_running"})
        |> rate("n_running", 2)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_run",
          node: "n_running",
          way: "stay_a_while",
          way_version: 1,
          params: [],
          started_at: @day1_0900
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_run",
          step: 0,
          atom: "travel",
          updated_at: @day1_0900
        })
        # 12. blocked (after n_child_ready which is not done)
        |> add_todo(%{id: "n_blocked", after: ["n_child_ready"]})
        |> rate("n_blocked", 2)
        # 13. waits_for_time (future not_before 12:00 at now 10:00)
        |> add_todo(%{id: "n_waits_time"})
        |> rate("n_waits_time", 2)
        |> Store.commit!(:accept, :set_not_before, %{
          node_id: "n_waits_time",
          at: %{day: 1, minute: 12 * 60}
        })

      # 14. ready (n_child_ready is already ready!)

      expected = %{
        "n_done" => :done,
        "n_closed" => :closed,
        "n_failed" => :failed,
        "n_upstream_failed" => :upstream_failed,
        "n_expired" => :expired,
        "n_no_way" => :no_way,
        "n_parent" => :waits_for_steps,
        "n_not_rated" => :not_rated,
        "n_think_child" => :waits_for_thinking,
        "n_running" => :running,
        "n_suspended" => :suspended,
        "n_blocked" => :blocked,
        "n_waits_time" => :waits_for_time,
        "n_child_ready" => :ready
      }

      for {nid, expected_state} <- expected do
        assert QueueView.item_status(store, nid, @day1_1000).state == expected_state,
               "expected #{nid} to be #{expected_state}, got #{inspect(QueueView.item_status(store, nid, @day1_1000))}"
      end
    end

    test "closed_outcome: :done 覆盖先前 failed 并重新激活 upstream_failed 后继（M-3e Q4 / F-H-15）" do
      store =
        Store.new()
        |> add_todo(%{id: "t1"})
        |> rate("t1", 2)
        |> add_todo(%{id: "t2", after: ["t1"]})
        |> rate("t2", 2)
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t1",
          frame_id: "f1",
          status: :failed,
          reason: "no_path",
          at: @day1_0900
        })

      assert QueueView.item_status(store, "t1", @day1_1000).state == :failed
      assert QueueView.item_status(store, "t2", @day1_1000).state == :upstream_failed

      # 表思考以 :done 关闭 t1 → t1 变 :done，t2 重新变为 :ready
      store2 =
        Store.commit!(store, :accept, :close_node, %{
          node_id: "t1",
          outcome: :done,
          at: @day1_1000
        })

      assert QueueView.item_status(store2, "t1", @day1_1000).state == :done
      assert QueueView.item_status(store2, "t2", @day1_1000).state == :ready
    end

    test "F-O-7 打断语义：带 bindings 的方式节点与 sleep_until 回 :ready（过窗转 :expired），command 进 :failed" do
      store =
        Store.new()
        |> add_schedule(%{
          id: "s_way",
          how: %{way: "stay_a_while"},
          bindings: %{"seconds" => 600},
          window: %{day: 1, from: 16 * 60, to: 17 * 60}
        })
        |> rate("s_way", 2)
        |> add_todo(%{
          id: "t_sleep",
          how: %{sleep_until: %{day: 2, minute: 6 * 60}}
        })
        |> rate("t_sleep", 2)
        |> add_todo(%{
          id: "c_cmd",
          kind: :command,
          how: nil,
          calls: [%{"atom" => "query_balances", "args" => %{}}]
        })
        |> rate("c_cmd", 2)
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "s_way",
          frame_id: "f1",
          status: :interrupted,
          reason: "stop_and_think",
          at: @day1_1630
        })
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_sleep",
          frame_id: "f2",
          status: :interrupted,
          reason: "stop_and_think",
          at: @day1_1630
        })
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "c_cmd",
          frame_id: "f3",
          status: :interrupted,
          reason: "stop_and_think",
          at: @day1_1630
        })

      assert QueueView.item_status(store, "s_way", @day1_1630).state == :ready
      assert QueueView.item_status(store, "t_sleep", @day1_1630).state == :ready
      assert QueueView.item_status(store, "c_cmd", @day1_1630).state == :failed

      # s_way 过了 window.to 后转 :expired
      assert QueueView.item_status(store, "s_way", @day1_1705).state == :expired
    end
  end

  describe "间接环检测（after 边 + parent->child 边）" do
    test "X.g1 after Q 后再加 Q.g2 after X 被检测为间接环并拒绝" do
      store =
        Store.new()
        |> add_todo(%{id: "X", how: nil})
        |> add_todo(%{id: "Q", how: nil})
        |> add_todo(%{id: "g1", kind: :subgoal, parent: "X", after: ["Q"]})

      assert Store.indirect_ancestors_wait_on?(store, "Q", "X") == true
      assert Store.indirect_ancestors_wait_on?(store, "X", "X") == true
      assert Store.indirect_ancestors_wait_on?(store, "X", "Q") == false

      assert {:error, {:after_cycle, "X"}} =
               Store.commit(store, :accept, :add_node, %{
                 id: "g2",
                 kind: :subgoal,
                 parent: "Q",
                 what: "cycle step",
                 how: %{way: "stay_a_while"},
                 after: ["X"],
                 created_at: @day1_0800
               })
    end
  end

  describe "F-8 卡住判定、去重与已关闭节点不触发" do
    test "根卡住触发一次、写入 stuck 事实后去重、新增失败节点后再触发，已关闭节点不触发" do
      store =
        Store.new()
        |> add_todo(%{id: "r1", how: nil})
        |> rate("r1", 2)
        |> add_todo(%{id: "g1", kind: :subgoal, parent: "r1"})
        |> add_todo(%{id: "g2", kind: :subgoal, parent: "r1"})
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "g1",
          frame_id: "f1",
          status: :failed,
          reason: "no_path",
          at: @day1_0900
        })

      # g2 仍为 :ready，所以 r1 尚未卡住
      assert QueueView.stuck_roots(store, @day1_1000) == []

      # 让 g2 变成 :done → r1 全员安定且含失败触发节点 → 卡住
      store =
        Store.commit!(store, :slot, :set_last_run, %{
          node_id: "g2",
          frame_id: "f2",
          status: :completed,
          reason: nil,
          at: @day1_0900
        })

      assert [%{root: "r1", triggers: [%{id: "g1", state: :failed}]}] =
               QueueView.stuck_roots(store, @day1_1000)

      # 写入 stuck 事实后去重
      store =
        Store.commit!(store, :decide, :append_fact, %{
          kind: :stuck,
          text: "r1 stuck on g1",
          at: @day1_1000,
          data: %{
            "root" => "r1",
            "ends" => [
              %{"id" => "g1", "state" => "failed", "at" => %{"day" => 1, "minute" => 9 * 60}}
            ]
          }
        })

      assert QueueView.stuck_roots(store, @day1_1000) == []

      # 表思考新增 g3 并再次失败 → 出现新触发节点 → 再次触发
      store =
        store
        |> add_todo(%{id: "g3", kind: :subgoal, parent: "r1"})
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "g3",
          frame_id: "f3",
          status: :failed,
          reason: "blocked",
          at: @day1_1000
        })

      assert [%{root: "r1", triggers: triggers}] = QueueView.stuck_roots(store, @day1_1000)
      assert Enum.map(triggers, & &1.id) == ["g1", "g3"]

      # 若触发节点被表思考以 :given_up 关闭，且后继因它进 :upstream_failed，均不触发卡住
      store_closed =
        Store.new()
        |> add_todo(%{id: "a1"})
        |> rate("a1", 2)
        |> add_todo(%{id: "a2", after: ["a1"]})
        |> rate("a2", 2)
        |> Store.commit!(:accept, :close_node, %{
          node_id: "a1",
          outcome: :given_up,
          at: @day1_0900
        })

      assert QueueView.item_status(store_closed, "a2", @day1_1000).state == :upstream_failed
      assert QueueView.stuck_roots(store_closed, @day1_1000) == []
    end
  end

  describe "M-3f D-4 plan_empty? 与就绪队列排序" do
    test "存在未来 :waits_for_time 节点时 plan_empty? 返回 false，全备忘/空树时返回 true" do
      assert QueueView.compute(Store.new(), @day1_1000).plan_empty? == true

      store_wait =
        Store.new()
        |> add_todo(%{id: "t_future"})
        |> rate("t_future", 2)
        |> Store.commit!(:accept, :set_not_before, %{
          node_id: "t_future",
          at: %{day: 1, minute: 14 * 60}
        })

      view = QueueView.compute(store_wait, @day1_1000)
      assert view.ready_items == []
      assert view.plan_empty? == false

      store_memo = Store.new() |> add_todo(%{id: "memo", how: nil})
      assert QueueView.compute(store_memo, @day1_1000).plan_empty? == true
    end

    test "就绪队列按未判事实优先、根档位降序、窗终/创建序、子目标随父分组排序" do
      store =
        Store.new()
        |> add_todo(%{id: "p_low", how: nil, created_at: @day1_0800})
        |> rate("p_low", 2)
        |> add_todo(%{id: "g_low1", kind: :subgoal, parent: "p_low", created_at: @day1_0800})
        |> add_todo(%{id: "g_low2", kind: :subgoal, parent: "p_low", created_at: @day1_0900})
        |> add_todo(%{id: "t_high", created_at: @day1_0900})
        |> rate("t_high", 4)
        |> add_schedule(%{
          id: "s_mid_soon",
          window: %{day: 1, from: 8 * 60, to: 10 * 60 + 30},
          created_at: @day1_0900
        })
        |> rate("s_mid_soon", 2)

      view = QueueView.compute(store, @day1_1000)
      assert Enum.map(view.ready_items, & &1.id) == ["t_high", "s_mid_soon", "g_low1", "g_low2"]
      assert {:item, %{id: "t_high"}} = view.head

      # 未判事实优先于任何计划节点
      store_fact =
        Store.commit!(store, :body, :append_fact, %{
          kind: :heard,
          text: "listen",
          at: @day1_1000
        })

      view_fact = QueueView.compute(store_fact, @day1_1000)
      assert {:fact, %{kind: :heard}} = view_fact.head

      # 槽忙时仅严格更高档位可抢占，且直接兼容 WorldTime.at/1 的 %{day, minute_of_day}
      store_running =
        Store.new()
        |> add_todo(%{id: "t_mid"})
        |> rate("t_mid", 2)
        |> add_todo(%{id: "t_same"})
        |> rate("t_same", 2)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_mid",
          node: "t_mid",
          way: "stay_a_while",
          way_version: 1,
          params: [],
          started_at: @day1_0900
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_mid",
          step: 0,
          atom: "travel",
          updated_at: @day1_0900
        })

      assert %{id: "f_mid", node: "t_mid", state: :running} = Store.active_frame(store_running)
      assert QueueView.compute(store_running, %{day: 1, minute_of_day: 10 * 60}).head == nil

      store_preempt =
        store_running
        |> add_todo(%{id: "t_urgent"})
        |> rate("t_urgent", 4)

      assert {:item, %{id: "t_urgent"}} =
               QueueView.compute(store_preempt, %{day: 1, minute_of_day: 10 * 60}).head
    end

    test "Store 辅助查询 next_id/2、named_regions/1、named_sources/1 与父节点全部子目标完成转 :done" do
      store = Store.new()
      assert Store.next_id(store, :schedule) == "s1"
      assert Store.next_id(store, :todo) == "t1"
      assert Store.next_id(store, :subgoal) == "g1"
      assert Store.next_id(store, :command) == "c1"
      assert Store.next_id(store, :frame) == "f1"
      assert Store.next_id(store, :fact) == 1

      store =
        store
        |> Store.commit!(:boot, :set_boot, %{
          known: "base",
          designs: [],
          needs: %{},
          scene_id: "s0",
          regions: [%{name: "spawn", min: [0, 0], max: [5, 5], note: "", at: @day1_0800}]
        })
        |> Store.commit!(:accept, :note_region, %{
          name: "quarry",
          min: [10, 10],
          max: [20, 20],
          note: "stone",
          at: @day1_0800
        })
        |> Store.commit!(:accept, :note_source, %{
          name: "stone_vein",
          box: [[11, 0, 11], [12, 2, 12]],
          material: 2,
          note: "",
          at: @day1_0800
        })
        |> add_todo(%{how: nil})
        |> rate("t1", 2)
        |> add_todo(%{kind: :subgoal, parent: "t1"})
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "g1",
          frame_id: "f1",
          status: :completed,
          reason: nil,
          at: @day1_0900
        })

      assert Store.next_id(store, :todo) == "t2"
      assert Store.next_id(store, :subgoal) == "g2"
      assert Map.keys(Store.named_regions(store)) |> Enum.sort() == ["quarry", "spawn"]
      assert Map.keys(Store.named_sources(store)) == ["stone_vein"]
      assert QueueView.item_status(store, "t1", @day1_1000).state == :done
    end
  end

  describe "P1-7 回归测试：next_timer/2 必须发出 window.to 到期定时器" do
    test "日程 s1(16:00..17:00) 带次日 06:00 子目标 g1 时，next_timer 返回当日 17:00 :window_to 而非次日 06:00" do
      store =
        Store.new()
        |> add_schedule(%{
          id: "s1",
          how: nil,
          window: %{day: 1, from: 16 * 60, to: 17 * 60},
          created_at: @day1_0800
        })
        |> rate("s1", 2)
        |> add_todo(%{id: "g1", kind: :subgoal, parent: "s1", created_at: @day1_0800})
        |> Store.commit!(:accept, :set_not_before, %{
          node_id: "g1",
          at: %{day: 2, minute: 6 * 60}
        })

      assert QueueView.next_timer(store, @day1_1610) == %{
               day: 1,
               minute: 17 * 60,
               kind: :window_to,
               node_id: "s1"
             }
    end
  end

  describe "G0 基线经验包" do
    test "G0.experiences/0 返回 17 条合法经验（含短发呆 daydream_or_rest），全部 sem 合法且无硬编码 tool_id enum [1]" do
      exps = G0.experiences()
      valid_sems = Abilities.sem_types()

      assert length(exps) == 17
      assert exps |> Enum.map(& &1.name) |> Enum.uniq() |> length() == 17

      daydream = Enum.find(exps, &(&1.name == "daydream_or_rest"))
      assert daydream != nil
      assert daydream.params["seconds"].sem == :duration
      assert daydream.params["seconds"].minimum == 60
      assert daydream.params["seconds"].maximum == 1_800

      tool_params_checked =
        for exp <- exps do
          assert is_binary(exp.name) and exp.name != ""
          assert is_binary(exp.intent) and exp.intent != ""
          assert is_map(exp.steps) and map_size(exp.steps) > 0
          assert exp.source == :g0
          assert exp.retired == false

          for {pname, pspec} <- exp.params do
            assert pspec.sem in valid_sems,
                   "experience #{exp.name}.#{pname} has invalid sem #{inspect(pspec.sem)}"

            refute Map.get(pspec, :enum) == [1],
                   "experience #{exp.name}.#{pname} must not hardcode enum: [1]"

            if pname == "tool_id" do
              assert pspec.sem == :tool
              refute Map.has_key?(pspec, :enum)
              {exp.name, pname}
            end
          end
        end
        |> List.flatten()
        |> Enum.reject(&is_nil/1)

      assert length(tool_params_checked) == 5
    end
  end

  describe "P0-2 & P0-3: 自然回顾事实 + boot.roles / store.concerns 单写者、上限与 L2 隔离" do
    test "R-1: :review (:decide 写) 与 :fell_asleep/:woke_up (:slot 写) 严格单写者、恒 judged: true，且 awaiting :review 无损往返" do
      store = Store.new()

      assert {:error, {:unauthorized_writer, :outer, :facts}} =
               Store.commit(store, :outer, :append_fact, %{
                 kind: :review,
                 text: "review",
                 at: @day1_0800
               })

      assert {:error, {:unauthorized_writer, :decide, :facts}} =
               Store.commit(store, :decide, :append_fact, %{
                 kind: :woke_up,
                 text: "woke up",
                 at: @day1_0800
               })

      store =
        store
        |> Store.commit!(:slot, :append_fact, %{
          kind: :fell_asleep,
          text: "Fell asleep.",
          at: @day1_0800,
          judged: false,
          data: %{"frame_id" => "f1"}
        })
        |> Store.commit!(:slot, :append_fact, %{
          kind: :woke_up,
          text: "Woke up.",
          at: @day1_0900,
          judged: false,
          data: %{"frame_id" => "f1", "status" => "completed"}
        })
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Review requested.",
          at: @day1_0900,
          judged: false,
          data: %{"cause" => "woke_up", "woke_up_fact_id" => 2, "day" => 1}
        })
        |> Store.commit!(:decide, :set_awaiting_thought, %{
          reason: :review,
          root: nil,
          frame_id: nil,
          requested_at: @day1_0900
        })

      assert Enum.all?(store.facts, &(&1.judged == true))
      assert Store.unjudged_facts(store) == []

      decoded = store |> Store.to_map() |> Jason.encode!() |> Jason.decode!()
      assert {:ok, restored} = Store.from_map(decoded)
      assert restored == store
    end

    test "C-1: boot.roles 仅 :boot 写、concerns 仅 :accept 写且有上限、不进入 QueueView L2 计算并无损往返" do
      store =
        Store.new()
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace village.",
          designs: [],
          needs: %{},
          scene_id: "scene_1",
          regions: [],
          roles: [
            %{
              id: "east_watch",
              title: "Terrace watchman",
              description: "Keep east path and central plaza safe."
            }
          ]
        })

      # 越权写 concerns 必须被拒
      assert {:error, {:unauthorized_writer, :boot, :concerns}} =
               Store.commit(store, :boot, :add_concern, %{
                 title: "x",
                 note: "",
                 at: @day1_0800
               })

      assert {:error, {:unauthorized_writer, :inner, :concerns}} =
               Store.commit(store, :inner, :add_concern, %{
                 title: "x",
                 note: "",
                 at: @day1_0800
               })

      # 试图通过 update_concern 修改/关闭 boot.roles 必须显式失败
      assert {:error, {:cannot_modify_boot_role, "east_watch"}} =
               Store.commit(store, :accept, :update_concern, %{
                 id: "east_watch",
                 status: :dropped,
                 note: "quit",
                 at: @day1_0800
               })

      # 添加到活跃上限（8 条），第 9 条被拒；关闭一条后可再增
      limit = Store.max_active_concerns()
      assert limit == 8

      store_full =
        Enum.reduce(1..limit, store, fn i, acc ->
          Store.commit!(acc, :accept, :add_concern, %{
            title: "Concern #{i}",
            note: "phase #{i}",
            at: @day1_0800
          })
        end)

      assert {:error, {:concerns_limit_reached, ^limit}} =
               Store.commit(store_full, :accept, :add_concern, %{
                 title: "Overflow",
                 note: "",
                 at: @day1_0800
               })

      store_relieved =
        store_full
        |> Store.commit!(:accept, :update_concern, %{
          id: "k1",
          status: :resolved,
          note: "finished",
          at: @day1_0900
        })
        |> Store.commit!(:accept, :add_concern, %{
          title: "Concern 9",
          note: "new direction",
          at: @day1_0900
        })

      assert Store.active_concerns(store_relieved) |> length() == limit

      # L2 隔离：有 boot.roles 和 active concerns 时，QueueView 仍视为 plan_empty? == true 且不产生 L2 节点
      qv = QueueView.compute(store_relieved, @day1_0900)
      assert qv.plan_empty? == true
      assert qv.ready_items == []
      assert qv.statuses == %{}

      # 带 for: 的节点与 concerns + boot.roles JSON 无损往返，并兼容不含 concerns/roles/for 的旧快照
      store_with_for =
        store_relieved
        |> add_todo(%{id: "t1", for: "east_watch"})

      assert store_with_for.tree["t1"].for == "east_watch"

      encoded = store_with_for |> Store.to_map() |> Jason.encode!() |> Jason.decode!()
      assert {:ok, restored} = Store.from_map(encoded)
      assert restored == store_with_for

      legacy_json =
        encoded
        |> Map.delete("concerns")
        |> update_in(["boot"], &Map.delete(&1, "roles"))
        |> update_in(["seq"], &Map.delete(&1, "concern"))
        |> update_in(["tree", "t1"], &Map.delete(&1, "for"))

      assert {:ok, legacy_restored} = Store.from_map(legacy_json)
      assert legacy_restored.concerns == %{}
      assert legacy_restored.boot.roles == []
      assert legacy_restored.tree["t1"].for == nil
    end
  end

  describe "P1 #1 白天空档（Store :idle_gap + QueueView idle_gap_next 无阈值派生）" do
    test "G-1: awaiting_thought.reason == :idle_gap JSON 无损往返；QueueView 纯派生最早 waits_for_time 节点且无时长阈值" do
      store =
        Store.new()
        |> add_todo(%{
          id: "s_late",
          kind: :schedule,
          what: "Evening rounds",
          window: %{day: 1, from: 1080, to: 1125}
        })
        |> rate("s_late", 3)
        |> add_todo(%{
          id: "s_early",
          kind: :schedule,
          what: "Midday plaza inspection",
          window: %{day: 1, from: 720, to: 750}
        })
        |> rate("s_early", 3)

      # 长空档（08:00 -> 12:00, 240m）与短空档（11:45 -> 12:00, 15m）均返回最早 waits_for_time（零硬编码时长阈值）
      qv_long = QueueView.compute(store, @day1_0800)
      assert qv_long.plan_empty? == false
      assert qv_long.ready_items == []

      assert %{
               node_id: "s_early",
               what: "Midday plaza inspection",
               until: %{day: 1, minute: 720},
               gap_minutes: 240
             } = qv_long.idle_gap_next

      qv_short = QueueView.compute(store, %{day: 1, minute: 705})
      assert qv_short.idle_gap_next.node_id == "s_early"
      assert qv_short.idle_gap_next.gap_minutes == 15

      # 存在就绪项时 idle_gap_next 必须为 nil
      store_with_ready =
        store |> add_todo(%{id: "t_now", what: "Check stone pile"}) |> rate("t_now", 2)

      assert QueueView.compute(store_with_ready, @day1_0800).idle_gap_next == nil

      # awaiting_thought.reason == :idle_gap 允许提交并 JSON 无损往返，且思考期 idle_gap_next == nil
      store_awaiting =
        Store.commit!(store, :decide, :set_awaiting_thought, %{
          reason: :idle_gap,
          root: nil,
          frame_id: nil,
          requested_at: @day1_0800
        })

      assert QueueView.compute(store_awaiting, @day1_0800).idle_gap_next == nil
      encoded = store_awaiting |> Store.to_map() |> Jason.encode!() |> Jason.decode!()
      assert {:ok, restored} = Store.from_map(encoded)
      assert restored.awaiting_thought.reason == :idle_gap
    end
  end

  describe "no_way 占位阻塞收口与初始 concerns 契约" do
    test "NW-1: no_way 叶子在进入窗口或无约束时进入 stuck_roots 且确定性去重；未到点/未完前驱/父容器不触发" do
      day1_0700 = %{day: 1, minute: 7 * 60}
      day1_0730 = %{day: 1, minute: 7 * 60 + 30}
      day1_0830 = %{day: 1, minute: 8 * 60 + 30}

      # 1. 带 window (07:30-09:00) 的 no_way 叶子 s1：07:00 未进窗口不触发；07:30 进入窗口立刻触发且 at 为确定性 07:30
      store_sched =
        Store.new()
        |> add_schedule(%{
          id: "s1",
          what: "Look in on neighbors",
          how: nil,
          window: %{day: 1, from: 7 * 60 + 30, to: 9 * 60},
          created_at: %{day: 1, minute: 6 * 60 + 10}
        })

      assert QueueView.stuck_roots(store_sched, day1_0700) == []

      assert [
               %{
                 root: "s1",
                 triggers: [%{id: "s1", state: :no_way, at: ^day1_0730, reason: "no_way"}]
               }
             ] = QueueView.stuck_roots(store_sched, day1_0730)

      # 写入 :stuck 事实后，即便时间推进到 08:30（仍在窗内），因 due_at 确定为 07:30，跨分钟严格去重不重复触发
      store_reported =
        Store.commit!(store_sched, :decide, :append_fact, %{
          kind: :stuck,
          text: "Plan root s1 is stuck (1 trigger(s)).",
          at: day1_0730,
          data: %{
            "root" => "s1",
            "ends" => [
              %{
                "id" => "s1",
                "state" => "no_way",
                "at" => %{"day" => 1, "minute" => 7 * 60 + 30},
                "reason" => "no_way"
              }
            ]
          }
        })

      assert QueueView.stuck_roots(store_reported, day1_0830) == []

      # 2. 有未完成 after 前驱的 no_way 叶子不提前触发；前驱 :done 后立即触发且 at 为确定性前驱完成时刻
      store_after =
        Store.new()
        |> add_todo(%{id: "t1", created_at: day1_0700})
        |> rate("t1", 2)
        |> add_todo(%{id: "t2", how: nil, after: ["t1"], created_at: day1_0700})

      assert QueueView.stuck_roots(store_after, day1_0730) == []

      store_after_done =
        Store.commit!(store_after, :slot, :set_last_run, %{
          node_id: "t1",
          frame_id: "f1",
          status: :completed,
          reason: nil,
          at: day1_0730
        })

      assert [
               %{
                 root: "t2",
                 triggers: [%{id: "t2", state: :no_way, at: ^day1_0730, reason: "no_way"}]
               }
             ] = QueueView.stuck_roots(store_after_done, day1_0830)

      # 3. 保留有子目标的父容器节点（:waits_for_steps）正常语义，绝不误判为 no_way 卡住
      store_parent =
        Store.new()
        |> add_todo(%{id: "p1", how: nil, created_at: day1_0700})
        |> rate("p1", 2)
        |> add_todo(%{id: "g1", kind: :subgoal, parent: "p1", created_at: day1_0700})

      assert QueueView.item_status(store_parent, "p1", day1_0830).state == :waits_for_steps
      assert QueueView.stuck_roots(store_parent, day1_0830) == []
    end

    test "IC-1: Store.validate_initial_concern 与显式 id :add_concern 守住防冲突/拒执行字段/单写者与 JSON 往返" do
      # 合法初始 concern（支持 phase 归入 note，支持可选 id 与 status）
      assert {:ok,
              %{
                id: "east_path_markers",
                title: "Stack stone trail markers",
                note: "Place simple cairns along east bends",
                status: :active
              }} =
               Store.validate_initial_concern(%{
                 "id" => "east_path_markers",
                 "title" => "Stack stone trail markers",
                 "phase" => "Place simple cairns along east bends",
                 "status" => "active"
               })

      # 拒绝执行字段、同时给 note 与 phase、非法状态、非活跃态
      assert {:error, {:invalid_concern_keys, _}} =
               Store.validate_initial_concern(%{"title" => "Bad", "how" => %{"way" => "travel"}})

      assert {:error, :ambiguous_concern_note_phase} =
               Store.validate_initial_concern(%{
                 "title" => "Both",
                 "note" => "a",
                 "phase" => "b"
               })

      assert {:error, {:invalid_concern_status, "resolved"}} =
               Store.validate_initial_concern(%{"title" => "Done", "status" => "resolved"})

      store =
        Store.new()
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace",
          designs: [],
          needs: %{},
          scene_id: 1,
          regions: [],
          roles: [%{id: "terrace_watch", title: "Watchman", description: "Patrol"}]
        })

      # 与 boot.roles 重 id 必须拒绝
      assert {:error, {:concern_id_conflicts_with_role, "terrace_watch"}} =
               Store.commit(store, :accept, :add_concern, %{
                 id: "terrace_watch",
                 title: "Collision",
                 note: "",
                 at: @day1_0800
               })

      # 显式 id 合法提交、重名被拒、后续自动分配 k1 正常推进且 JSON 往返无损
      store1 =
        Store.commit!(store, :accept, :add_concern, %{
          id: "east_path_markers",
          title: "Stack stone trail markers",
          note: "Early scouting",
          status: :active,
          at: @day1_0800
        })

      assert {:error, {:duplicate_concern_id, "east_path_markers"}} =
               Store.commit(store1, :accept, :add_concern, %{
                 id: "east_path_markers",
                 title: "Dup",
                 note: "",
                 at: @day1_0800
               })

      store2 =
        Store.commit!(store1, :accept, :add_concern, %{
          title: "Self-added concern",
          note: "Later",
          at: @day1_0900
        })

      assert Map.has_key?(store2.concerns, "east_path_markers")
      assert Map.has_key?(store2.concerns, "k1")

      encoded = store2 |> Store.to_map() |> Jason.encode!() |> Jason.decode!()
      assert {:ok, ^store2} = Store.from_map(encoded)
    end

    test "QV-PERF-1: 跨日规模计划树（120 节点 / 400 事实 / 80 帧）下 QueueView.compute 保持线性耗时（<10ms）且语义等价" do
      now = %{day: 2, minute: 900}

      # 构造 40 个根（共 120 个节点）：含已过期窗口、完成节点、未到点日程、cannot_start 失败、活跃运行帧
      store =
        Enum.reduce(1..40, Store.new(), fn i, acc ->
          root_id = "r#{i}"
          c1_id = "r#{i}_c1"
          c2_id = "r#{i}_c2"

          acc
          |> add_schedule(%{
            id: root_id,
            what: "Root #{i}",
            how: nil,
            window: %{day: 1, from: 420 + rem(i, 6) * 30, to: 480 + rem(i, 6) * 30},
            created_at: %{day: 1, minute: 360}
          })
          |> rate(root_id, 2)
          |> Store.commit!(:accept, :add_node, %{
            id: c1_id,
            kind: :subgoal,
            parent: root_id,
            what: "Subgoal #{i}.1",
            why: "step",
            how: %{way: "stay_a_while"},
            created_at: %{day: 1, minute: 365}
          })
          |> Store.commit!(:accept, :add_node, %{
            id: c2_id,
            kind: :subgoal,
            parent: root_id,
            what: "Subgoal #{i}.2",
            why: "step",
            how: %{way: "stay_a_while"},
            after: [c1_id],
            created_at: %{day: 1, minute: 366}
          })
          |> Store.commit!(:slot, :set_last_run, %{
            node_id: c1_id,
            frame_id: "f_hist_#{i}",
            status: :completed,
            reason: nil,
            at: %{day: 1, minute: 430}
          })
        end)

      # 注入 400 条历史事实 + 1 条 cannot_start 事实 + 80 条历史帧
      store =
        Enum.reduce(1..400, store, fn i, acc ->
          Store.commit!(acc, :outer, :append_fact, %{
            kind: :said,
            text: "History dialogue #{i}",
            at: %{day: 1, minute: 400 + rem(i, 600)}
          })
        end)
        |> Store.commit!(:decide, :append_fact, %{
          kind: :cannot_start,
          text: "Cannot start r5_c2",
          at: %{day: 1, minute: 435},
          data: %{"node_id" => "r5_c2", "reason_kind" => "slot_unfilled"}
        })

      store =
        Enum.reduce(1..80, store, fn i, acc ->
          fid = "f_done_#{i}"
          nid = "r#{rem(i - 1, 40) + 1}_c1"

          acc
          |> Store.commit!(:decide, :open_frame, %{
            id: fid,
            node: nid,
            way: "stay_a_while",
            way_version: 1,
            params: [],
            bound: %{},
            started_at: %{day: 1, minute: 425}
          })
          |> Store.commit!(:slot, :run_frame, %{
            frame_id: fid,
            step: 0,
            updated_at: %{day: 1, minute: 426}
          })
          |> Store.commit!(:slot, :end_frame, %{
            frame_id: fid,
            status: :completed,
            updated_at: %{day: 1, minute: 428}
          })
        end)

      # 再加 1 个带活跃运行帧的窗口根（虽已过 window.to，因在跑绝不可判 expired）和 1 个未来日程
      store =
        store
        |> add_schedule(%{
          id: "r_active",
          what: "Running past window",
          how: %{way: "stay_a_while"},
          window: %{day: 2, from: 800, to: 860},
          created_at: %{day: 2, minute: 780}
        })
        |> rate("r_active", 3)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_active",
          node: "r_active",
          way: "stay_a_while",
          way_version: 1,
          params: [],
          bound: %{},
          started_at: %{day: 2, minute: 850}
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_active",
          step: 0,
          updated_at: %{day: 2, minute: 851}
        })
        |> add_schedule(%{
          id: "r_future",
          what: "Evening patrol",
          how: %{way: "stay_a_while"},
          window: %{day: 2, from: 1140, to: 1200},
          created_at: %{day: 2, minute: 780}
        })
        |> rate("r_future", 3)

      # 预热 1 次并取 3 次最小耗时，排除并行套件调度抖动（修复前二次扫描为 118,000+ us）
      qv = QueueView.compute(store, now)

      elapsed_us =
        1..3
        |> Enum.map(fn _ -> elem(:timer.tc(fn -> QueueView.compute(store, now) end), 0) end)
        |> Enum.min()

      # 语义校验：r_active 因正在运行不得 expired；r5_c2 判 failed；r_future 为 waits_for_time；next_timer 指向 r_future
      assert qv.statuses["r_active"].state == :running
      assert qv.statuses["r5_c2"].state == :failed
      assert qv.statuses["r5_c2"].detail.cause == :cannot_start
      assert qv.statuses["r_future"].state == :waits_for_time
      assert qv.next_timer.node_id == "r_future"
      assert length(qv.stuck_roots) == 40
      assert qv.statuses["r5_c2"] == QueueView.item_status(store, "r5_c2", now)

      # 性能护栏：60 Hz 下单次 compute 必须远低于 16.6ms（要求 < 10ms）
      assert elapsed_us < 10_000,
             "QueueView.compute/2 took #{elapsed_us}us on 122-node store (limit 10_000us)"
    end

    test "COMP-1: Store.compact/3 清理超龄终态树/旧帧/旧事实/旧日记，同时严格保护 last_acted_on、after 依赖、未消费游标与跨日回顾锚点" do
      day1_0800 = %{day: 1, minute: 8 * 60}
      day1_0900 = %{day: 1, minute: 9 * 60}
      day4_1000 = %{day: 4, minute: 10 * 60}
      day5_0800 = %{day: 5, minute: 8 * 60}
      day5_1000 = %{day: 5, minute: 10 * 60}

      store =
        Store.new()
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace",
          designs: [],
          needs: %{},
          scene_id: "1",
          regions: [],
          roles: [%{id: "watch", title: "Terrace Watch", description: "Patrol terrace"}]
        })
        |> Store.commit!(:accept, :add_concern, %{
          id: "k_keep",
          title: "East markers",
          note: "Keep trail clear",
          status: :active,
          at: day1_0800
        })

      # 1) 可被清理的 4 天前终态根（无 for、无 after 被依赖）+ 关联终态帧
      store =
        store
        |> add_todo(%{id: "t_old_drop", what: "Old disposable", created_at: day1_0800})
        |> rate("t_old_drop", 2)
        |> Store.commit!(:decide, :open_frame, %{
          id: "f_old_drop",
          node: "t_old_drop",
          way: "stay_a_while",
          way_version: 1,
          params: [],
          bound: %{},
          started_at: day1_0800
        })
        |> Store.commit!(:slot, :run_frame, %{
          frame_id: "f_old_drop",
          step: 0,
          updated_at: day1_0800
        })
        |> Store.commit!(:slot, :end_frame, %{
          frame_id: "f_old_drop",
          status: :completed,
          updated_at: day1_0900
        })
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_old_drop",
          frame_id: "f_old_drop",
          status: :completed,
          reason: nil,
          at: day1_0900
        })

      # 2) 4 天前终态根，但是 boot.role "watch" 的唯一最近履职记录 -> 必须保留以护住 last_acted_on
      store =
        store
        |> add_todo(%{id: "t_old_role", what: "Old patrol", for: "watch", created_at: day1_0800})
        |> rate("t_old_role", 3)
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_old_role",
          frame_id: "f_old_role",
          status: :completed,
          reason: nil,
          at: day1_0900
        })

      # 3) 4 天前终态根，但被活跃根 t_live 通过 after 依赖 -> 必须保留以护住 DAG 不悬空
      store =
        store
        |> add_todo(%{id: "t_old_dep", what: "Foundation done", created_at: day1_0800})
        |> rate("t_old_dep", 2)
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_old_dep",
          frame_id: "f_old_dep",
          status: :completed,
          reason: nil,
          at: day1_0900
        })
        |> add_todo(%{
          id: "t_live",
          what: "Build roof after foundation",
          after: ["t_old_dep"],
          created_at: day5_0800
        })
        |> rate("t_live", 2)

      # 4) 1 天前的终态根（在 48h 保留窗内）-> 必须保留
      store =
        store
        |> add_todo(%{id: "t_recent_done", what: "Yesterday work", created_at: day4_1000})
        |> rate("t_recent_done", 2)
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t_recent_done",
          frame_id: "f_recent",
          status: :completed,
          reason: nil,
          at: day4_1000
        })

      # 5) 写入 Day 1 回顾锚点 + 15 条旧事实 + Day 4 入睡事实 + 2 条未消费新事实
      store =
        store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Day 1 review anchor",
          at: day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })

      store =
        Enum.reduce(1..15, store, fn i, acc ->
          Store.commit!(acc, :slot, :append_fact, %{
            kind: :world_event,
            text: "Old event #{i}",
            at: day1_0900,
            data: %{"event" => "noop"}
          })
        end)
        |> Store.commit!(:slot, :append_fact, %{
          kind: :fell_asleep,
          text: "Slept Day 4",
          at: %{day: 4, minute: 22 * 60},
          data: %{"frame_id" => "f_sleep"}
        })
        |> Store.commit!(:slot, :append_fact, %{
          kind: :world_event,
          text: "Unretained event",
          at: day5_0800,
          data: %{"event" => "fresh"}
        })

      # 推进游标至倒数第 2 条（保留最后 1 条未 retain）
      tip = store.seq.fact

      store =
        store
        |> Store.commit!(:decide, :advance_decide_cursor, %{to: tip - 1})
        |> Store.commit!(:inner, :advance_inner_cursor, %{to: tip - 1})
        |> Store.commit!(:memory, :advance_retain_cursor, %{to: tip - 1})

      # 6) 写入 10 条日记并标记前 8 条已 retain
      store =
        Enum.reduce(1..10, store, fn i, acc ->
          Store.commit!(acc, :accept, :append_diary, %{text: "Diary #{i}", at: day1_0900})
        end)
        |> Store.commit!(:memory, :advance_retain_diary_cursor, %{to: 8})

      qv = QueueView.compute(store, day5_1000)

      {compacted, stats} =
        Store.compact(store, day5_1000,
          statuses: qv.statuses,
          tree_retention_minutes: 48 * 60,
          keep_recent_facts: 4,
          keep_recent_diary: 4,
          retain_enabled?: true
        )

      # 可清理项已被回收
      assert stats.pruned_nodes == 1
      assert stats.pruned_frames >= 1
      assert stats.pruned_facts > 0
      assert stats.pruned_diary == 6
      refute Map.has_key?(compacted.tree, "t_old_drop")
      refute Map.has_key?(compacted.tier, "t_old_drop")
      refute Map.has_key?(compacted.last_run, "t_old_drop")
      refute Map.has_key?(compacted.frame_binding, "f_old_drop")

      # 受保护项完整保留
      assert Map.has_key?(compacted.tree, "t_old_role")
      assert Store.last_acted_on(compacted, "watch").node_id == "t_old_role"
      assert Map.has_key?(compacted.tree, "t_old_dep")
      assert Map.has_key?(compacted.tree, "t_live")
      assert Map.has_key?(compacted.tree, "t_recent_done")
      assert Enum.any?(compacted.facts, &(&1.kind == :review))
      assert Enum.any?(compacted.facts, &(&1.kind == :fell_asleep and &1.at.day == 4))
      assert Enum.any?(compacted.facts, &(&1.id == tip))

      # 日记偏移量与总数保持严格单调，且未 retain 的第 9、10 条完好
      assert compacted.diary_dropped == 6
      assert length(compacted.diary) == 4
      assert Store.diary_total(compacted) == 10
      assert Enum.map(compacted.diary, & &1.text) == ["Diary 7", "Diary 8", "Diary 9", "Diary 10"]

      # 序列号绝不回退，且 JSON 往返无损（含旧快照缺 diary_dropped 兼容）
      assert compacted.seq == store.seq
      assert compacted.version == store.version + 1
      encoded = Store.to_map(compacted)
      assert {:ok, decoded} = Store.from_map(encoded)
      assert decoded == compacted
      assert {:ok, legacy} = Store.from_map(Map.delete(encoded, "diary_dropped"))
      assert legacy.diary_dropped == 0
    end
  end
end
