defmodule NpcServer.MindCoreMemoryTest do
  @moduledoc """
  测试 `NpcServer.MindCore.Memory` 与 `Brain.MindCore` 的 Hindsight 长期情景记忆闭环：
  1. `Store` 的 `retain_cursor` / `retain_diary_cursor` 单写者权限与新旧 JSON 无损兼容；
  2. 高价值经历提取、人物/地点标签、幂等 `document_id` 与路人噪音过滤；
  3. 按处境多路并行召回（说话者优先 R1、已知区域 R2、主题/未了关切 R3）、合并去重与部分失败显式降级；
  4. 超过 `@max_facts 20` 滑窗滚出近期事实后，熟人再次搭话时 `outer` 与 `answer_while_working` 仍能从 Hindsight 召回旧事注入提示词；
  5. retain 失败不推进游标且退避重试，成功后幂等推进游标；里思考走 `:background` 车道召回。
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias NpcServer.Brain
  alias NpcServer.MindCore.{Memory, Store}
  alias NpcServer.Secret

  # 内存态 Hindsight 适配替身：实现与 `NpcServer.Life.Hindsight` 完全一致的函数签名，供离线精确断言。
  defmodule StubHindsight do
    def start_link(opts \\ []) do
      Agent.start_link(fn ->
        %{
          ensured: [],
          retained: [],
          recalled: [],
          fail_retain: Keyword.get(opts, :fail_retain, false),
          fail_recall_routes: Keyword.get(opts, :fail_recall_routes, []),
          bank_items: Keyword.get(opts, :bank_items, [])
        }
      end)
    end

    def set_agent(pid), do: Application.put_env(:npc_server, :test_stub_hindsight, pid)

    def state(pid), do: Agent.get(pid, & &1)
    def set_fail_retain(pid, val), do: Agent.update(pid, &%{&1 | fail_retain: val})

    def ensure(cfg, name) do
      pid = Application.fetch_env!(:npc_server, :test_stub_hindsight)
      Agent.update(pid, &%{&1 | ensured: &1.ensured ++ [{cfg.bank, name}]})
      {:ok, %{bank: cfg.bank}}
    end

    def retain(cfg, episodes) do
      pid = Application.fetch_env!(:npc_server, :test_stub_hindsight)

      Agent.get_and_update(pid, fn st ->
        if st.fail_retain do
          {{:error, :timeout}, st}
        else
          # 按 document_id 幂等写入内存库，模拟 Hindsight 0.10.3
          existing_ids = MapSet.new(st.bank_items, & &1["id"])

          added =
            episodes
            |> Enum.reject(&MapSet.member?(existing_ids, &1["id"]))
            |> Enum.map(fn ep ->
              %{
                "id" => ep["id"],
                "text" => ep["text"] <> " | When: today | Involving: test",
                "type" => "experience",
                "at_ms" => ep["at_ms"],
                "tags" => ep["tags"] || []
              }
            end)

          next = %{
            st
            | retained: st.retained ++ [{cfg.bank, episodes}],
              bank_items: st.bank_items ++ added
          }

          {{:ok, %{status: :retained, retained: length(episodes), facts: length(episodes)}}, next}
        end
      end)
    end

    def recall(cfg, desc, _now_ms) do
      pid = Application.fetch_env!(:npc_server, :test_stub_hindsight)

      Agent.get_and_update(pid, fn st ->
        call_idx = length(st.recalled) + 1
        st = %{st | recalled: st.recalled ++ [{cfg, desc}]}

        if call_idx in st.fail_recall_routes do
          {{:error, :upstream_502}, st}
        else
          matched =
            case {desc[:tags], desc[:tags_match]} do
              {tags, "any_strict"} when is_list(tags) and tags != [] ->
                Enum.filter(st.bank_items, fn item ->
                  Enum.any?(tags, &(&1 in (item["tags"] || [])))
                end)

              {tags, "all_strict"} when is_list(tags) and tags != [] ->
                Enum.filter(st.bank_items, fn item ->
                  Enum.all?(tags, &(&1 in (item["tags"] || [])))
                end)

              _ ->
                st.bank_items
            end

          {{:ok, %{results: matched, latency_ms: 5, truth: "stub"}}, st}
        end
      end)
    end
  end

  defp base_profile(overrides) do
    Map.merge(
      %{
        who: "Shi Yan, a calm stonemason",
        persona: "Practical and observant stonemason.",
        tools: %{1 => "Pickaxe"},
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        memory_store: nil,
        retain_batch_min: 1,
        retain_debounce_ms: 0,
        memory_retry_base_ms: 50
      },
      overrides
    )
  end

  describe "1. Store 记忆游标与持久化兼容" do
    test "retain_cursor / retain_diary_cursor 仅允许 :memory 写者单调推进，且新旧 JSON 均无损解码" do
      now = %{day: 1, minute: 480}
      s0 = Store.new()

      s1 =
        Store.commit!(s0, :body, :append_fact, %{
          kind: :heard,
          text: "hi",
          at: now,
          at_ms: 1_700_000_000_000
        })

      s2 =
        Store.commit!(s1, :accept, :append_diary, %{
          text: "good morning",
          at: now,
          at_ms: 1_700_000_005_000
        })

      assert {:error, {:unauthorized_writer, :outer, :retain_cursor}} =
               Store.commit(s2, :outer, :advance_retain_cursor, %{to: 1})

      assert {:error, {:unauthorized_writer, :inner, :retain_diary_cursor}} =
               Store.commit(s2, :inner, :advance_retain_diary_cursor, %{to: 1})

      s3 = Store.commit!(s2, :memory, :advance_retain_cursor, %{to: 1})
      s4 = Store.commit!(s3, :memory, :advance_retain_diary_cursor, %{to: 1})
      assert s4.retain_cursor == 1
      assert s4.retain_diary_cursor == 1

      # 新版 JSON 往返完全一致
      encoded = s4 |> Store.to_map() |> Jason.encode!() |> Jason.decode!()
      assert {:ok, ^s4} = Store.from_map(encoded)

      # 旧版 PG 行（无 retain_cursor / retain_diary_cursor / at_ms）平滑兼容加载为 0
      legacy =
        encoded
        |> Map.drop(["retain_cursor", "retain_diary_cursor"])
        |> Map.update!("facts", fn list -> Enum.map(list, &Map.delete(&1, "at_ms")) end)
        |> Map.update!("diary", fn list -> Enum.map(list, &Map.delete(&1, "at_ms")) end)

      assert {:ok, restored_legacy} = Store.from_map(legacy)
      assert restored_legacy.retain_cursor == 0
      assert restored_legacy.retain_diary_cursor == 0
    end
  end

  describe "2. Memory 经历提取与按处境多路召回" do
    test "过滤路人进出噪音，保留对话/受击/结果/日记并打齐 actor/place/kind 标签与稳定 document_id" do
      now = %{day: 1, minute: 500}
      t0 = 1_700_000_000_000

      store =
        Store.new()
        |> Store.commit!(:accept, :note_region, %{
          name: "town_square",
          min: [15, 500, 25],
          max: [28, 520, 40],
          note: "central square",
          at: now
        })
        |> Store.commit!(:slot, :append_fact, %{
          kind: :world_event,
          text: "Actor 888 appeared nearby.",
          at: now,
          at_ms: t0,
          data: %{"event" => "person_entered", "entity_id" => 888}
        })
        |> Store.commit!(:body, :append_fact, %{
          kind: :heard,
          text: "Alice said: \"Keep the blue key safe!\"",
          at: now,
          at_ms: t0 + 1_000,
          data: %{
            "speaker_id" => 500,
            "speaker_name" => "Alice",
            "target_id" => 9701,
            "conversation_id" => 7,
            "text" => "Keep the blue key safe!"
          }
        })
        |> Store.commit!(:accept, :append_diary, %{
          text: "Alice trusted me with the blue key.",
          at: now,
          at_ms: t0 + 2_000
        })

      {episodes, next_fc, next_dc} =
        Memory.pending_episodes(store, 9701,
          position: {20.0, 513.0, 32.0},
          names: %{500 => "Alice"}
        )

      assert next_fc == 2
      assert next_dc == 1
      assert length(episodes) == 2

      [heard_ep, diary_ep] = episodes
      assert heard_ep["id"] == "mc-9701-f2"

      assert String.contains?(
               heard_ep["text"],
               "Alice (actor 500) said to me: \"Keep the blue key safe!\""
             )

      assert "kind:conversation" in heard_ep["tags"]
      assert "actor:500" in heard_ep["tags"]
      assert "place:town_square" in heard_ep["tags"]

      assert diary_ep["id"] == "mc-9701-d0"
      assert "kind:diary" in diary_ep["tags"]
      assert "place:town_square" in diary_ep["tags"]
    end

    test "build_recall_queries 按说话者 > 附近人 > 当前区域 > 主题排序，且单路失败时显式告警并保留其余路" do
      {:ok, stub_pid} =
        StubHindsight.start_link(
          fail_recall_routes: [2],
          bank_items: [
            %{
              "id" => "m1",
              "text" => "Alice (actor 500) gave me a blue key. | When: yesterday",
              "type" => "experience",
              "at_ms" => 1_700_000_000_000,
              "tags" => ["actor:500"]
            },
            %{
              "id" => "m2",
              "text" => "At town_square we built a stone bench. | When: yesterday",
              "type" => "experience",
              "at_ms" => 1_700_000_000_000,
              "tags" => ["place:town_square"]
            }
          ]
        )

      StubHindsight.set_agent(stub_pid)

      store =
        Store.new()
        |> Store.commit!(:accept, :note_region, %{
          name: "town_square",
          min: [15, 500, 25],
          max: [28, 520, 40],
          note: "square",
          at: %{day: 1, minute: 480}
        })

      obs = %{
        self: %{entity_id: 9701, position: {20.0, 513.0, 32.0}},
        entities: [
          %{entity_id: 600, name: "Bob", position: {21.0, 513.0, 32.0}},
          %{entity_id: 500, name: "Alice", position: {25.0, 513.0, 32.0}}
        ]
      }

      queries =
        Memory.build_recall_queries(store, obs,
          focus_actor: 500,
          focus_actor_name: "Alice",
          focus_text: "Where is the blue key?"
        )

      # R1: Alice (focus_actor 优先于更近的 Bob), Bob; R2: town_square; R3: focus_text
      assert length(queries) == 4
      assert Enum.at(queries, 0).tags == ["actor:500"]
      assert Enum.at(queries, 1).tags == ["actor:600"]
      assert Enum.at(queries, 2).tags == ["place:town_square"]
      assert String.contains?(Enum.at(queries, 3).query, "blue key")

      cfg = Memory.config(%{hindsight: %{adapter: StubHindsight}, who: "Shi Yan"}, 9701)
      assert cfg.bank == "npc-life-9701"

      log =
        capture_log(fn ->
          assert {:ok, res} =
                   Memory.recall(cfg, store, obs,
                     focus_actor: 500,
                     focus_actor_name: "Alice",
                     focus_text: "Where is the blue key?",
                     now_ms: 1_700_000_060_000
                   )

          assert res.failed_routes == 1
          assert Enum.any?(res.items, &String.contains?(&1, "blue key"))
          assert Enum.any?(res.items, &String.contains?(&1, "stone bench"))
          refute Enum.any?(res.items, &String.contains?(&1, "| When:"))
        end)

      assert String.contains?(log, "npc_mind_core_memory_recall_failed")
      assert {:disabled, []} = Memory.recall(nil, store, obs)
    end
  end

  describe "3. Brain.MindCore 完整长期记忆闭环（滚出 20 条滑窗后依然准确召回）" do
    test "旧事滚出 20 条近期事实后，熟人再次搭话时 outer 与 answer_while_working 均自动注入 Hindsight 召回记忆" do
      {:ok, stub_pid} = StubHindsight.start_link()
      StubHindsight.set_agent(stub_pid)
      parent = self()

      request_stub = fn endpoint, body ->
        url = Map.get(endpoint, :url, "")

        if String.contains?(url, "deepseek") do
          user_msg =
            (Map.get(body, :messages) || Map.get(body, "messages") || [])
            |> Enum.find(fn m -> (m["role"] || m[:role]) == "user" end)
            |> then(fn m -> (m && (m["content"] || m[:content])) || "" end)

          send(parent, {:deepseek_prompt, user_msg})

          {:ok,
           %{
             "choices" => [
               %{
                 "finish_reason" => "tool_calls",
                 "message" => %{
                   "role" => "assistant",
                   "content" => nil,
                   "tool_calls" => [
                     %{
                       "id" => "call_say_recall",
                       "type" => "function",
                       "function" => %{
                         "name" => "say",
                         "arguments" =>
                           Jason.encode!(%{
                             "text" => "Of course, Alice! I still remember the obsidian chisel.",
                             "target_id" => 500,
                             "conversation_id" => 88
                           })
                       }
                     }
                   ]
                 }
               }
             ],
             "usage" => %{"prompt_tokens" => 200, "completion_tokens" => 30}
           }}
        else
          {:ok,
           %{
             "answers" => %{
               "activity" => %{"choice" => "answer_while_working", "confidence" => 0.92}
             }
           }}
        end
      end

      profile =
        base_profile(%{
          cid: 9702,
          hindsight: %{adapter: StubHindsight},
          jev: %{
            api: :answers,
            url: "https://api.typesafe.ai/v1/systemone",
            key: Secret.wrap("ts-test"),
            model: "jev-latest"
          },
          outer_endpoint: %{
            url: "https://api.deepseek.com/chat/completions",
            key: Secret.wrap("sk-test"),
            model: "deepseek-flash"
          },
          request: request_stub
        })

      state = Brain.MindCore.init(profile)
      assert Brain.MindCore.observe(state).memory.enabled == true
      assert Brain.MindCore.observe(state).memory.bank == "npc-life-9702"

      # 1. 早期记忆：Alice 托付黑曜石凿子
      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 10,
             target_id: 9702,
             turn: 1,
             text: "Please guard my obsidian chisel until next week!"
           }},
          state
        )

      # 等待后台 retain worker 完成写入并推进 retain_cursor
      assert_receive {:mind_core, _, {:memory_retained, {:ok, _}}} = ret_msg, 2_000
      {_, state} = Brain.MindCore.handle_event(ret_msg, state)
      assert state.store.retain_cursor >= 1
      assert state.memory_bank_ensured? == true

      # 先消耗掉第一次的 jev / dialogue 消息以免干扰
      receive do
        {:mind_core, _, {:jev, :fact_stop, _, _}} -> :ok
      after
        200 -> :ok
      end

      # 2. 注入 25 条其它无关事实，彻底把“黑曜石凿子”挤出 @max_facts=20 近期滑窗！
      now = %{day: 2, minute: 600}

      store_overflow =
        Enum.reduce(1..25, state.store, fn i, acc ->
          Store.commit!(acc, :slot, :append_fact, %{
            kind: :outcome,
            text: "Routine stone stacking batch #{i} completed.",
            at: now,
            judged: true
          })
        end)

      state = %{state | store: store_overflow, now: now}
      state = put_in(state.workers.jev, nil)
      state = put_in(state.workers.dialogue, nil)

      # 验证最近 20 条事实里已经完全没有 obsidian chisel
      recent_20 = Enum.take(state.store.facts, -20)
      refute Enum.any?(recent_20, &String.contains?(&1.text, "obsidian chisel"))

      # 3. Alice 隔天回来搭话 -> Jev 判 answer_while_working -> 边干边聊自动按 actor:500 召回旧事！
      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 88,
             target_id: 9702,
             turn: 1,
             text: "Hey Shi Yan, do you still remember what I asked you to guard?"
           }},
          state
        )

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :answer_while_working}} = jev_msg,
                     2_000

      {_, _state} = Brain.MindCore.handle_event(jev_msg, state)

      assert_receive {:deepseek_prompt, prompt_text}, 2_000
      assert String.contains?(prompt_text, "# What I remember (recalled)")
      assert String.contains?(prompt_text, "obsidian chisel")
      # 确认确实是从 recalled 召回，而不是来自最近 20 条 facts
      [before_recent | _] = String.split(prompt_text, "# What happened recently", parts: 2)
      assert String.contains?(before_recent, "obsidian chisel")
    end

    test "retain 失败时不推进 retain_cursor 并进入退避，恢复后以相同 document_id 幂等补写成功" do
      {:ok, stub_pid} = StubHindsight.start_link(fail_retain: true)
      StubHindsight.set_agent(stub_pid)

      profile =
        base_profile(%{
          cid: 9703,
          hindsight: %{adapter: StubHindsight},
          fact_stop_fn: fn _, _ -> :carry_on end
        })

      state = Brain.MindCore.init(profile)

      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 12,
             target_id: 9703,
             turn: 1,
             text: "Remember this promise."
           }},
          state
        )

      assert_receive {:mind_core, _, {:memory_retained, {:error, :timeout, true}}} = fail_msg,
                     2_000

      log =
        capture_log(fn ->
          {_, state_failed} = Brain.MindCore.handle_event(fail_msg, state)
          assert state_failed.store.retain_cursor == 0
          assert state_failed.memory_failures == 1
          assert state_failed.last_retain_error == :timeout
          assert Brain.MindCore.observe(state_failed).memory.last_retain_error == :timeout

          # 恢复 Hindsight 并触发重试定时器
          StubHindsight.set_fail_retain(stub_pid, false)
          assert_receive {:mind_core_timer, {:memory_retry, _}} = retry_msg, 1_000
          {_, state_retry} = Brain.MindCore.handle_event(retry_msg, state_failed)
          assert_receive {:mind_core, _, {:memory_retained, {:ok, _}}} = ok_msg, 2_000
          {_, state_ok} = Brain.MindCore.handle_event(ok_msg, state_retry)

          assert state_ok.store.retain_cursor == 1
          assert state_ok.memory_failures == 0
          assert state_ok.last_retain_error == nil
        end)

      assert String.contains?(log, "npc_mind_core_memory_retain_failed")
      assert [{_bank, [ep]}] = StubHindsight.state(stub_pid).retained
      assert ep["id"] == "mc-9703-f1"
    end
  end

  describe "4. 人类式情景联想（当前地点 + 目标地点 + 任务线索 + 主动 recall_memory 工具）" do
    test "身处 A 区而思考 B 区任务时，R2 同时召回目标区与当前区，R3 按任务主题查询" do
      now = %{day: 1, minute: 540}

      store =
        Store.new()
        |> Store.commit!(:accept, :note_region, %{
          name: "town_square",
          min: [15, 500, 25],
          max: [28, 520, 40],
          note: "central square",
          at: now
        })
        |> Store.commit!(:accept, :note_region, %{
          name: "north_bridge",
          min: [80, 500, 80],
          max: [95, 520, 95],
          note: "stone bridge",
          at: now
        })

      obs = %{
        self: %{entity_id: 9704, position: {20.0, 513.0, 32.0}},
        entities: []
      }

      queries =
        Memory.build_recall_queries(store, obs,
          focus_text: "Repair the cracked pillar at north_bridge before dusk"
        )

      # R2 同时产出 north_bridge（思考提及的目标区）与 town_square（脚下所在区），外加 R3 任务主题
      place_tags = queries |> Enum.flat_map(&(&1[:tags] || []))
      assert "place:north_bridge" in place_tags
      assert "place:town_square" in place_tags

      assert String.contains?(
               List.last(queries).query,
               "Repair the cracked pillar at north_bridge"
             )
    end

    test "表思考可主动调用 recall_memory(query, actor_id, place) 追查不在视野内的旧人旧地记忆" do
      {:ok, stub_pid} =
        StubHindsight.start_link(
          bank_items: [
            %{
              "id" => "old-zhou-1",
              "text" =>
                "Old Zhou (actor 777) left a copper lantern under north_bridge for safekeeping. | When: 3 days ago",
              "type" => "experience",
              "at_ms" => 1_700_000_000_000,
              "tags" => ["actor:777", "place:north_bridge"]
            }
          ]
        )

      StubHindsight.set_agent(stub_pid)
      parent = self()
      round_agent = start_supervised!({Agent, fn -> 0 end})

      request_stub = fn endpoint, body ->
        url = Map.get(endpoint, :url, "")

        if String.contains?(url, "deepseek") do
          round = Agent.get_and_update(round_agent, fn n -> {n + 1, n + 1} end)
          msgs = Map.get(body, :messages) || Map.get(body, "messages") || []

          if round == 1 do
            {:ok,
             %{
               "choices" => [
                 %{
                   "finish_reason" => "tool_calls",
                   "message" => %{
                     "role" => "assistant",
                     "content" => nil,
                     "tool_calls" => [
                       %{
                         "id" => "call_mem_1",
                         "type" => "function",
                         "function" => %{
                           "name" => "recall_memory",
                           "arguments" =>
                             Jason.encode!(%{
                               "query" => "What did Old Zhou leave at north_bridge?",
                               "actor_id" => 777,
                               "place" => "north_bridge"
                             })
                         }
                       }
                     ]
                   }
                 }
               ],
               "usage" => %{"prompt_tokens" => 120, "completion_tokens" => 25}
             }}
          else
            tool_reply =
              msgs
              |> Enum.find(fn m -> (m["role"] || m[:role]) == "tool" end)
              |> then(fn m -> m && (m["content"] || m[:content]) end)

            send(parent, {:recall_tool_result, Jason.decode!(tool_reply)})

            {:ok,
             %{
               "choices" => [
                 %{
                   "finish_reason" => "stop",
                   "message" => %{
                     "role" => "assistant",
                     "content" => "Found it: Old Zhou left a copper lantern under north_bridge."
                   }
                 }
               ],
               "usage" => %{"prompt_tokens" => 150, "completion_tokens" => 20}
             }}
          end
        else
          {:ok, %{"answers" => %{"activity" => %{"choice" => "carry_on", "confidence" => 0.9}}}}
        end
      end

      profile =
        base_profile(%{
          cid: 9705,
          hindsight: %{adapter: StubHindsight},
          outer_endpoint: %{
            url: "https://api.deepseek.com/chat/completions",
            key: Secret.wrap("sk-test"),
            model: "deepseek-flash"
          },
          request: request_stub
        })

      state = Brain.MindCore.init(profile)
      # 推进 retain_cursor 让表思考启用记忆，然后触发 plan_empty 表思考
      store =
        state.store
        |> Store.commit!(:slot, :append_fact, %{
          kind: :outcome,
          text: "Woke up.",
          at: %{day: 1, minute: 480},
          judged: true
        })
        |> Store.commit!(:memory, :advance_retain_cursor, %{to: 1})

      state = %{state | store: store}

      obs = %{
        self: %{entity_id: 9705, position: {20.0, 513.0, 32.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {_cmds, _state} = Brain.MindCore.handle_event({:observation, obs}, state)

      assert_receive {:recall_tool_result, res}, 2_000
      assert res["ok"] == true
      assert res["data"]["count"] == 1
      assert Enum.any?(res["data"]["recalled"], &String.contains?(&1, "copper lantern"))
      refute Enum.any?(res["data"]["recalled"], &String.contains?(&1, "| When:"))

      # 确认发给 Hindsight 的查询同时带 actor:777 与 place:north_bridge 且 tags_match 为 all_strict
      recalled_calls = StubHindsight.state(stub_pid).recalled

      assert Enum.any?(recalled_calls, fn {_cfg, desc} ->
               desc[:tags] == ["actor:777", "place:north_bridge"] and
                 desc[:tags_match] == "all_strict"
             end)
    end

    test "默认合批参数下少量短经历先进 45s 防抖队列不立即碎写，达字符阈值或显式 flush_memory 时立刻合批写入" do
      {:ok, stub_pid} = StubHindsight.start_link()
      StubHindsight.set_agent(stub_pid)

      # 使用默认 retain_batch_min=10 / retain_batch_chars=1800 / retain_debounce_ms=45_000
      profile =
        %{
          who: "Shi Yan",
          persona: "Practical stonemason.",
          tools: %{1 => "Pickaxe"},
          groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
          memory_store: nil,
          hindsight: %{adapter: StubHindsight},
          fact_stop_fn: fn _, _ -> :carry_on end,
          cid: 9706
        }

      state = Brain.MindCore.init(profile)

      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 21,
             target_id: 9706,
             turn: 1,
             text: "Short hello."
           }},
          state
        )

      # 1 条短消息未达合批阈值：挂防抖定时器，尚未启动 memory worker
      assert state.workers.memory == nil
      assert state.memory_debounce_ref != nil
      assert StubHindsight.state(stub_pid).retained == []

      # 显式 flush_memory 立即合批写入
      {_, state} = Brain.MindCore.handle_event({:mind_core, :flush_memory}, state)
      assert state.workers.memory != nil
      assert_receive {:mind_core, _, {:memory_retained, {:ok, %{retained: 1}}}} = msg, 2_000
      {_, state} = Brain.MindCore.handle_event(msg, state)
      assert state.store.retain_cursor == 1
    end

    test "DeepSeek 返回 HTTP 402 余额不足时进入长退避并在重试探测期跳过 Hindsight 召回浪费" do
      {:ok, stub_pid} =
        StubHindsight.start_link(
          bank_items: [
            %{
              "id" => "m1",
              "text" => "Old note.",
              "type" => "experience",
              "at_ms" => 1_700_000_000_000,
              "tags" => []
            }
          ]
        )

      StubHindsight.set_agent(stub_pid)

      request_stub = fn _endpoint, _body ->
        {:error, {402, ~s({"error":{"code":"insufficient_balance_error"}})}}
      end

      profile =
        base_profile(%{
          cid: 9707,
          hindsight: %{adapter: StubHindsight},
          billing_retry_base_ms: 40,
          max_billing_retry_ms: 200,
          outer_endpoint: %{
            url: "https://api.deepseek.com/chat/completions",
            key: Secret.wrap("sk-test"),
            model: "deepseek-flash"
          },
          request: request_stub
        })

      state = Brain.MindCore.init(profile)

      store =
        state.store
        |> Store.commit!(:slot, :append_fact, %{
          kind: :outcome,
          text: "Ready.",
          at: %{day: 1, minute: 480},
          judged: true
        })
        |> Store.commit!(:memory, :advance_retain_cursor, %{to: 1})

      state = %{state | store: store}

      obs = %{
        self: %{entity_id: 9707, position: {20.0, 513.0, 32.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 第 1 次尝试：正常召回 1 次 -> 遇 DeepSeek 402 -> 标记 outer_billing_paused?: true
      {_, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:mind_core, _, {:outer_done, {:error, {402, _}, _, _}}} = err1, 2_000
      {_, state} = Brain.MindCore.handle_event(err1, state)

      assert state.outer_billing_paused? == true
      recalls_after_first = length(StubHindsight.state(stub_pid).recalled)
      assert recalls_after_first >= 1

      # 第 2 次退避重试探测：跳过 Hindsight 召回（recalled 计数不增长）
      assert_receive {:mind_core_timer, {:outer_retry, _}} = retry_msg, 1_000
      {_, state} = Brain.MindCore.handle_event(retry_msg, state)
      assert_receive {:mind_core, _, {:outer_done, {:error, {402, _}, _, _}}} = err2, 2_000
      {_, _state} = Brain.MindCore.handle_event(err2, state)

      assert length(StubHindsight.state(stub_pid).recalled) == recalls_after_first
    end

    test "HS-R3-1: R3 无标签全库主题召回使用 budget=low 且默认 recall 超时提升至 12s；MindCore retain_batch 传 mental_models=false 不建空模型" do
      {:ok, stub_pid} = StubHindsight.start_link()
      StubHindsight.set_agent(stub_pid)

      cfg =
        Memory.config(
          base_profile(%{
            cid: 9708,
            hindsight: %{url: "http://stub.local", adapter: StubHindsight}
          }),
          9708
        )

      assert cfg.recall_timeout_ms == 12_000

      store =
        Store.new()
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace.",
          designs: [],
          needs: %{},
          scene_id: "1",
          regions: [],
          roles: []
        })

      obs = %{self: %{entity_id: 9708, position: {14.0, 512.0, 17.0}}, entities: []}
      routes = Memory.build_recall_queries(store, obs, focus_text: "workshop stones")
      topic_route = List.last(routes)
      assert topic_route[:budget] == "low"
      refute Map.has_key?(topic_route, :tags)

      # retain_batch 透传 mental_models: false 给 Hindsight.ensure
      capture_cfg = self()

      defmodule CaptureEnsureAdapter do
        def ensure(hcfg, _who) do
          send(Process.get(:hs_r3_test_pid), {:captured_ensure_cfg, hcfg})
          {:ok, %{bank: hcfg.bank}}
        end

        def retain(_hcfg, eps), do: {:ok, %{retained: length(eps), facts: length(eps)}}
      end

      Process.put(:hs_r3_test_pid, capture_cfg)
      cfg2 = %{cfg | adapter: CaptureEnsureAdapter}
      ep = %{"id" => "ep-1", "text" => "Built stone bench.", "at_ms" => 1_700_000_000_000}
      assert {:ok, %{ensured: true}} = Memory.retain_batch(cfg2, false, [ep])
      assert_receive {:captured_ensure_cfg, %{mental_models: false}}, 1_000
    end

    test "COMP-2: Store.compact 截断已写入日记前缀后，Memory.pending_episodes 仍保持严格单调的日记文档 ID 与游标" do
      day1 = %{day: 1, minute: 480}
      day5 = %{day: 5, minute: 480}

      store =
        Enum.reduce(1..8, Store.new(), fn i, acc ->
          Store.commit!(acc, :accept, :append_diary, %{text: "Entry #{i}", at: day1})
        end)
        |> Store.commit!(:memory, :advance_retain_diary_cursor, %{to: 8})

      {compacted, stats} =
        Store.compact(store, day5, keep_recent_diary: 3, retain_enabled?: true)

      assert stats.pruned_diary == 5
      assert compacted.diary_dropped == 5

      # 压缩后尚未新增日记 -> pending_episodes 为空，不重复写入旧条目
      assert {[], 0, 8} = Memory.pending_episodes(compacted, 9709)

      # 再新增 1 条日记（全局第 9 条，0-based 序号 8）-> 文档 ID 必须为 mc-9709-d8 且 next_diary_cursor == 9
      store2 =
        Store.commit!(compacted, :accept, :append_diary, %{text: "Fresh Day 5 note", at: day5})

      {eps, _fc, next_dc} = Memory.pending_episodes(store2, 9709)
      assert length(eps) == 1
      assert hd(eps)["id"] == "mc-9709-d8"
      assert next_dc == 9

      store3 = Store.commit!(store2, :memory, :advance_retain_diary_cursor, %{to: next_dc})
      assert store3.retain_diary_cursor == 9
      assert {[], 0, 9} = Memory.pending_episodes(store3, 9709)
    end
  end
end
