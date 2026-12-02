Code.require_file("../support/npc_world.exs", __DIR__)
Code.require_file("../support/http_stub.exs", __DIR__)

defmodule NpcServer.NpcMindCoreIntegrationTest do
  @moduledoc """
  MindCore P2-D 端到端集成测试（红先于绿）：
  1. `NpcServer.Jev` 长上下文请求头（> 50 KB 附带 `TypeSafe-Danger-Zone-Long-Context: true`）；
  2. `NpcServer.MindCore.DeepSeek` 多轮工具调用、花费预算闸门与无异常错误处理；
  3. `NpcServer.Registry.brain("mind_core", params)` 注册边界校验与动态能力组白名单；
  4. 真实 `VoxelRegion.World` + `Scene` + `Body` + `Runtime` + `Brain.MindCore` 完整进食闭环；
  5. 真实 `Body` + `Runtime` + `Brain.MindCore` 紧急来话中断（杀旧表思考 PID）与对话延续；
  6. 表思考 worker 异常崩溃不死锁 + 冷重启持久化恢复。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.Session, as: WireSession
  alias NpcServer.{Body, Brain, HttpStub, Jev, NpcWorld, Secret}
  alias NpcServer.MindCore.{Accept, DeepSeek, Formats, G0, Store}
  alias NpcServer.Registry, as: NpcRegistry
  alias VoxelRegion.World

  @moduletag :capture_log

  @serving 262_144
  @fern %{
    display_name: "Fern",
    food: %{protein_g: 1.38, energy_j: 42_705.36},
    place_units: @serving
  }

  @mind_core_env %{
    "TYPESAFE_API_URL" => "http://127.0.0.1:9/jev",
    "TYPESAFE_API_KEY" => "test-jev-key",
    "TYPESAFE_MODEL" => "jev-test",
    "NPC_JEV_API" => nil,
    "NPC_JEV_THINKING" => nil,
    "NPC_MIND_CORE_URL" => "http://127.0.0.1:9/beta/chat/completions",
    "NPC_MIND_CORE_KEY" => "test-deepseek-key",
    "NPC_MIND_CORE_MODEL" => "deepseek-chat",
    "NPC_MIND_CORE_EFFORT" => "medium"
  }

  @base_params %{
    "who" => "Lin, a calm resident",
    "persona" => %{
      "traits" => %{"practical" => 7, "calm" => 4},
      "personal" => "Prefers steady routines and polite conversation."
    },
    "tools" => %{"1" => "镐", "7" => "水桶"}
  }

  # 注意：Persona 高标记是 "angry" 而非 "calm"，使用合法高标记 "orderly" 与 "practical"。
  defp valid_mind_core_params(extra \\ %{}) do
    @base_params
    |> Map.put("persona", %{
      "traits" => %{"practical" => 7, "orderly" => 6},
      "personal" => "Prefers steady routines and polite conversation."
    })
    |> Map.merge(extra)
  end

  defp with_env(vars, fun) do
    saved = Map.new(vars, fn {k, _} -> {k, System.get_env(k)} end)

    Enum.each(vars, fn
      {k, nil} -> System.delete_env(k)
      {k, v} -> System.put_env(k, v)
    end)

    try do
      fun.()
    after
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end
  end

  # ---------------------------------------------------------------- 1. Jev 长上下文请求头

  describe "1. NpcServer.Jev 长上下文请求头" do
    test "answers 请求体超过 50 KB 时附带 TypeSafe-Danger-Zone-Long-Context: true，小请求与 openai 形状不附带" do
      url =
        HttpStub.start(fn :post, "/answers", _body ->
          {200,
           %{
             "answers" => %{
               "activity" => %{"type" => "choice", "choice" => "carry_on", "confidence" => 0.99}
             }
           }}
        end)

      profile = %{
        instructions: "Decide whether to carry on or stop and think.",
        activities: %{
          "carry_on" => "Keep going.",
          "stop_and_think" => "Stop and reconsider."
        }
      }

      answers_ep = %{
        url: url <> "/answers",
        key: Secret.wrap("test-key"),
        model: "jev-test",
        lane: :interactive
      }

      # 小请求：不带长上下文头
      assert {:ok, {:act, "carry_on"}, _} = Jev.ask(answers_ep, profile, "short state")
      [small_req] = HttpStub.requests(1)
      refute Map.has_key?(small_req.headers, "typesafe-danger-zone-long-context")

      # 超过 50_000 字节的大请求：必须带上长上下文头
      big_state = String.duplicate("observation_line ", 3_500)
      assert byte_size(big_state) > 50_000
      assert {:ok, {:act, "carry_on"}, _} = Jev.ask(answers_ep, profile, big_state)
      [big_req] = HttpStub.requests(1)
      assert big_req.headers["typesafe-danger-zone-long-context"] == "true"

      # openai 形状即使超过 50 KB 也不带 TypeSafe 专属头
      openai_url =
        HttpStub.start(fn :post, "/chat", _body ->
          {200,
           %{
             "choices" => [
               %{
                 "finish_reason" => "stop",
                 "message" => %{"content" => ~s({"choice":"carry_on","confidence":0.9})}
               }
             ]
           }}
        end)

      openai_ep = %{
        api: :openai,
        url: openai_url <> "/chat",
        key: Secret.wrap("test-key"),
        model: "deepseek-chat",
        lane: :interactive
      }

      assert {:ok, _} =
               Jev.request_selection(
                 openai_ep,
                 Jev.body(openai_ep, profile, big_state),
                 %{cid: 1, operation: :test_selection},
                 &NpcServer.Http.request/2
               )

      [openai_req] = HttpStub.requests(1)
      refute Map.has_key?(openai_req.headers, "typesafe-danger-zone-long-context")
    end
  end

  # ---------------------------------------------------------------- 2. MindCore.DeepSeek

  describe "2. NpcServer.MindCore.DeepSeek 多轮工具调用、预算闸门与错误处理" do
    test "经真实 Http.request + HttpStub 完成多轮工具调用、提交 Accept、回调 say_fn 并汇总用量" do
      round_counter = start_supervised!({Agent, fn -> 0 end})
      owner = self()

      url =
        HttpStub.start(fn :post, "/beta/chat/completions", body ->
          round = Agent.get_and_update(round_counter, fn n -> {n + 1, n + 1} end)

          case round do
            1 ->
              send(owner, {:deepseek_round1, body})

              {200,
               %{
                 "model" => "deepseek-chat",
                 "usage" => %{
                   "prompt_tokens" => 320,
                   "completion_tokens" => 80,
                   "prompt_cache_hit_tokens" => 128
                 },
                 "choices" => [
                   %{
                     "finish_reason" => "tool_calls",
                     "message" => %{
                       "role" => "assistant",
                       "content" => nil,
                       "tool_calls" => [
                         %{
                           "id" => "call_1",
                           "type" => "function",
                           "function" => %{
                             "name" => "add_plan_item",
                             "arguments" =>
                               Jason.encode!(%{
                                 "what" => "eat fern",
                                 "why" => "hungry",
                                 "how" => %{"way" => "eat_servings"},
                                 "bindings" => [
                                   %{"param" => "material", "value" => 34},
                                   %{"param" => "servings", "value" => 1}
                                 ],
                                 "window" => nil,
                                 "not_before" => nil,
                                 "parent" => nil,
                                 "after" => []
                               })
                           }
                         },
                         %{
                           "id" => "call_2",
                           "type" => "function",
                           "function" => %{
                             "name" => "say",
                             "arguments" =>
                               Jason.encode!(%{
                                 "text" => "Time for a quick meal.",
                                 "target_id" => nil,
                                 "conversation_id" => nil
                               })
                           }
                         }
                       ]
                     }
                   }
                 ]
               }}

            2 ->
              send(owner, {:deepseek_round2, body})

              {200,
               %{
                 "model" => "deepseek-chat",
                 "usage" => %{"prompt_tokens" => 410, "completion_tokens" => 24},
                 "choices" => [
                   %{
                     "finish_reason" => "stop",
                     "message" => %{
                       "role" => "assistant",
                       "content" => "Plan updated."
                     }
                   }
                 ]
               }}
          end
        end)

      endpoint = %{
        url: url <> "/beta/chat/completions",
        key: Secret.wrap("sk-test"),
        model: "deepseek-chat",
        reasoning_effort: "low"
      }

      profile = %{
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "Pickaxe"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}}
      }

      store = Store.new(experiences: G0.experiences())
      tools = Formats.outer_tools(profile)

      assert {:ok, new_store, stats} =
               DeepSeek.run_session(
                 store,
                 :outer,
                 endpoint,
                 "You are Lin.",
                 "# Right now\nHungry.",
                 tools,
                 now: %{day: 1, minute: 480},
                 profile: profile,
                 say_fn: fn payload -> send(owner, {:say_emitted, payload}) end
               )

      assert_receive {:deepseek_round1, req1}, 2_000
      assert req1["model"] == "deepseek-chat"
      assert req1["reasoning_effort"] == "low"
      assert Formats.strict_problems(req1["tools"]) == []

      assert_receive {:say_emitted, %{text: "Time for a quick meal.", target_id: nil}}, 2_000
      assert_receive {:deepseek_round2, req2}, 2_000
      assert Enum.count(req2["messages"], &(&1["role"] == "tool")) == 2

      assert stats.rounds == 2
      assert stats.accepted == 2
      assert stats.rejected == 0
      assert stats.usage.input_tokens == 730
      assert stats.usage.output_tokens == 104
      assert map_size(new_store.tree) == 1

      assert Enum.any?(
               new_store.facts,
               &(&1.kind == :said and &1.text == "Time for a quick meal.")
             )
    end

    test "里思考在花费预算暂停时不发起 HTTP 请求；HTTP 500 与截断均返回错误且不抛异常" do
      store = Store.new(experiences: G0.experiences())
      called = start_supervised!({Agent, fn -> 0 end})

      request_stub = fn _ep, _body ->
        Agent.update(called, &(&1 + 1))
        {:error, {500, "internal server error"}}
      end

      endpoint = %{url: "http://127.0.0.1:9/v1", key: Secret.wrap("k"), model: "deepseek-chat"}

      # 预算暂停：拦截 :inner 且完全不调用 HTTP
      assert {:error, {:spend_paused, %{reason: :limit}}, ^store, _stats} =
               DeepSeek.run_session(
                 store,
                 :inner,
                 endpoint,
                 "sys",
                 "user",
                 Formats.inner_tools(),
                 check_spend: true,
                 spend_fn: fn -> {:paused, %{reason: :limit}} end,
                 request: request_stub
               )

      assert Agent.get(called, & &1) == 0

      # HTTP 500：显式返回 {:error, {500, ...}}，不抛异常
      assert {:error, {500, "internal server error"}, ^store, _stats} =
               DeepSeek.run_session(
                 store,
                 :outer,
                 endpoint,
                 "sys",
                 "user",
                 [],
                 request: request_stub
               )

      assert Agent.get(called, & &1) == 1

      # 截断 finish_reason == "length"：显式返回 {:error, {:truncated, "length"}}，不抛异常
      truncated_stub = fn _ep, _body ->
        {:ok,
         %{
           "choices" => [
             %{
               "finish_reason" => "length",
               "message" => %{"role" => "assistant", "content" => ""}
             }
           ]
         }}
      end

      assert {:error, {:truncated, "length"}} =
               DeepSeek.chat_once(endpoint, [%{"role" => "user", "content" => "hi"}], [],
                 request: truncated_stub
               )
    end

    test "只读查询工具走 query_fn，未提供 query_fn 时返回显式错误 JSON 而不崩溃" do
      round = start_supervised!({Agent, fn -> 0 end})
      owner = self()

      request_stub = fn _ep, body ->
        n = Agent.get_and_update(round, fn c -> {c + 1, c + 1} end)

        if n == 1 do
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
                       "id" => "q1",
                       "type" => "function",
                       "function" => %{
                         "name" => "query_balances",
                         "arguments" => Jason.encode!(%{"atom" => "query_balances"})
                       }
                     }
                   ]
                 }
               }
             ]
           }}
        else
          send(owner, {:query_round2_messages, body.messages})

          {:ok,
           %{
             "choices" => [
               %{
                 "finish_reason" => "stop",
                 "message" => %{"role" => "assistant", "content" => "ok"}
               }
             ]
           }}
        end
      end

      ep = %{url: "http://127.0.0.1:9/v1", key: Secret.wrap("k"), model: "deepseek-chat"}
      store = Store.new(experiences: G0.experiences())

      # 提供 query_fn 时正常返回查询数据
      assert {:ok, ^store, stats1} =
               DeepSeek.run_session(store, :outer, ep, "sys", "user", [],
                 request: request_stub,
                 query_fn: fn "query_balances", _args ->
                   {:ok, %{balances: [%{material: 34, balance: 100}]}}
                 end
               )

      assert stats1.queries == 1
      assert_receive {:query_round2_messages, msgs1}, 2_000
      tool_msg1 = Enum.find(msgs1, &(&1["role"] == "tool"))
      assert Jason.decode!(tool_msg1["content"])["ok"] == true

      # 未提供 query_fn 时显式返回 query_unavailable 错误 JSON
      Agent.update(round, fn _ -> 0 end)

      assert {:ok, ^store, stats2} =
               DeepSeek.run_session(store, :outer, ep, "sys", "user", [], request: request_stub)

      assert stats2.rejected == 1
      assert_receive {:query_round2_messages, msgs2}, 2_000
      tool_msg2 = Enum.find(msgs2, &(&1["role"] == "tool"))

      assert Jason.decode!(tool_msg2["content"]) == %{
               "ok" => false,
               "error" => "query_unavailable",
               "tool" => "query_balances"
             }
    end
  end

  # ---------------------------------------------------------------- 3. Registry "mind_core"

  describe "3. NpcServer.Registry \"mind_core\" 注册边界与动态能力组白名单" do
    test "默认批 1 能力组通过严格模式自检；加入 \"liquid\" 自动暴露 scoop / pour 且零违例" do
      with_env(@mind_core_env, fn ->
        assert {Brain.MindCore, default_profile} =
                 NpcRegistry.brain("mind_core", valid_mind_core_params())

        assert default_profile.who == "Lin, a calm resident"

        assert Map.keys(default_profile.skills) |> Enum.sort() == [
                 :build,
                 :dig_cell,
                 :gather,
                 :travel
               ]

        default_atom_names = default_profile |> Formats.profile_atoms() |> Enum.map(& &1.name)
        refute "scoop" in default_atom_names
        refute "pour" in default_atom_names

        assert Formats.outer_tools(default_profile)
               |> Formats.for_api()
               |> Formats.strict_problems() == []

        liquid_params =
          valid_mind_core_params(%{
            "groups" => [
              "move",
              "sense",
              "act",
              "build",
              "liquid",
              "inventory",
              "dialogue",
              "skill"
            ]
          })

        assert {Brain.MindCore, liquid_profile} = NpcRegistry.brain("mind_core", liquid_params)
        liquid_atom_names = liquid_profile |> Formats.profile_atoms() |> Enum.map(& &1.name)
        assert "scoop" in liquid_atom_names
        assert "pour" in liquid_atom_names

        liquid_tools = Formats.outer_tools(liquid_profile) |> Formats.for_api()
        assert Formats.strict_problems(liquid_tools) == []

        # 确认 scoop / pour 进入了表思考工具表（write_experience / add_command 原子分支）
        add_cmd = Enum.find(liquid_tools, &(&1["function"]["name"] == "add_command"))

        branch_names =
          add_cmd["function"]["parameters"]["properties"]["calls"]["items"]["anyOf"]
          |> Enum.map(&get_in(&1, ["properties", "atom", "enum", Access.at(0)]))

        assert "scoop" in branch_names
        assert "pour" in branch_names

        # 非法 persona 在注册边界显式失败
        assert_raise ArgumentError, fn ->
          NpcRegistry.brain("mind_core", Map.put(valid_mind_core_params(), "persona", %{}))
        end
      end)
    end
  end

  # ---------------------------------------------------------------- 4. 真实 World + Body 端到端进食闭环

  describe "4. 真实 World + Scene + Body + Runtime + MindCore 进食闭环" do
    test "plan_empty 触发 Outer 预绑定 eat_servings -> 0 次补槽 -> 真实 World 扣减可食蕨类余额并记 completed" do
      fixture = NpcWorld.start(material_rows: %{34 => @fern}, production_materials: [11, 34])
      cid = 9301

      {:ok, _} =
        World.material_supply(fixture.world, cid, "mind-core-supply", %{34 => @serving * 2})

      assert NpcWorld.balance(fixture.world, cid, 34) == @serving * 2

      owner = self()
      slot_asks = start_supervised!({Agent, fn -> 0 end})

      profile = %{
        cid: cid,
        who: "Lin, a forager",
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "镐"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
        tier_fn: fn _root_id, _ctx -> 3 end,
        jev_fn: fn
          :slot, _ctx ->
            Agent.update(slot_asks, &(&1 + 1))
            "none_fits"

          :fact_stop, _ctx ->
            :carry_on
        end,
        outer_fn: fn store, reason, _meta, ctx ->
          send(owner, {:outer_called, reason})

          if map_size(store.tree) == 0 do
            {:ok, next_store, _receipt} =
              Accept.accept(
                store,
                :outer,
                "add_plan_item",
                %{
                  "what" => "eat one serving of fern",
                  "why" => "stay fed",
                  "how" => %{"way" => "eat_servings"},
                  "bindings" => [
                    %{"param" => "material", "value" => 34},
                    %{"param" => "servings", "value" => 1}
                  ],
                  "window" => nil,
                  "not_before" => nil,
                  "parent" => nil,
                  "after" => []
                },
                ctx.now,
                ctx.profile
              )

            {:ok, next_store}
          else
            {:ok, store}
          end
        end
      }

      %{body: body} = NpcWorld.body(fixture, {Brain.MindCore, profile}, cid: cid)

      assert_receive {:outer_called, :plan_empty}, 10_000

      # 等待真实 World 提交 eat 并扣减一份蕨类余额
      NpcWorld.await(fn -> NpcWorld.balance(fixture.world, cid, 34) == @serving end, 15_000)

      # 等待 Store 记录帧完成与经验统计
      snapshot =
        NpcWorld.await(
          fn ->
            obs = Body.observe(body)
            mc = obs[:mind_core]

            if mc != nil and
                 match?(
                   %{completed: 1},
                   get_in(mc, [:store, :experience_stats, {"eat_servings", 1}])
                 ) do
              obs
            end
          end,
          10_000
        )

      assert Agent.get(slot_asks, & &1) == 0
      assert Enum.any?(snapshot.outcomes, &(&1.verb == :eat and &1.status == :done))

      assert Enum.any?(snapshot.mind_core.store.last_run, fn {_id, run} ->
               run.status == :completed
             end)
    end
  end

  # ---------------------------------------------------------------- 5. 紧急中断与对话延续

  describe "5. 实时紧急来话中断（杀旧表思考 PID）与对话延续" do
    test "慢表思考在途期间收到真实 Session.Speech -> 杀旧 PID -> 新表思考携 conversation_id=99 发言" do
      fixture = NpcWorld.start()
      cid = 9302
      owner = self()
      outer_calls = start_supervised!({Agent, fn -> 0 end})

      profile = %{
        cid: cid,
        who: "Lin, a resident",
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "镐"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
        tier_fn: fn _root_id, _ctx -> 2 end,
        jev_fn: fn
          :fact_stop, %{fact: %{kind: :heard}} -> :stop_and_think
          :fact_stop, _ctx -> :carry_on
          :slot, _ctx -> "none_fits"
        end,
        outer_fn: fn store, reason, meta, ctx ->
          n = Agent.get_and_update(outer_calls, fn c -> {c + 1, c + 1} end)

          if n == 1 do
            send(owner, {:slow_outer_started, self(), reason})

            receive do
              :never -> {:ok, store}
            after
              30_000 -> {:ok, store}
            end
          else
            send(owner, {:urgent_outer_started, reason, meta, store.facts})

            {:ok, next_store, %{action: {:say_action, payload}}} =
              Accept.accept(
                store,
                :outer,
                "say",
                %{
                  "text" => "Hello Alice!",
                  "target_id" => 500,
                  "conversation_id" => 99
                },
                ctx.now,
                ctx.profile
              )

            ctx.say_fn.(payload)
            {:ok, next_store}
          end
        end
      }

      %{body: body} = NpcWorld.body(fixture, {Brain.MindCore, profile}, cid: cid)

      assert_receive {:slow_outer_started, slow_pid, :plan_empty}, 10_000
      slow_mon = Process.monitor(slow_pid)

      # 取 Body 的当前会话身份并投递真实 %Session.Speech{} 下行帧
      identity =
        NpcWorld.await(fn ->
          :sys.get_state(body).identity
        end)

      send(
        body,
        {:mmo_reliable, identity, 1,
         %WireSession.Speech{
           identity: identity,
           conversation_id: 99,
           turn: 1,
           speaker_id: 500,
           speaker_epoch: 1,
           speaker_kind: 0,
           speaker_name: "Alice",
           target_id: cid,
           at_ms: System.system_time(:millisecond),
           text: "Hello!"
         }}
      )

      # 漏洞 1 核心断言：旧的慢表思考 worker PID 必须被立即 kill
      assert_receive {:DOWN, ^slow_mon, :process, ^slow_pid, :killed}, 5_000

      # 新的紧急表思考立即启动，且能看到 conversation_id=99 的 :heard 事实
      assert_receive {:urgent_outer_started, :stop_and_think, %{urgent: true}, facts}, 5_000

      assert Enum.any?(facts, fn f ->
               f.kind == :heard and f.data["conversation_id"] == 99 and
                 f.data["speaker_id"] == 500 and
                 f.data["text"] == "Hello!"
             end)

      # 等待 Body 收到 say 命令执行结果且 MindCore 记下 :said 事实
      obs =
        NpcWorld.await(
          fn ->
            o = Body.observe(body)
            has_say = Enum.any?(o.outcomes, &(&1.verb == :say))

            has_said_fact =
              o[:mind_core] != nil and
                Enum.any?(o.mind_core.recent_facts, fn f ->
                  f.kind == :said and f.data["conversation_id"] == 99
                end)

            if has_say and has_said_fact, do: o
          end,
          10_000
        )

      assert Enum.any?(obs.dialogue, &(&1.conversation_id == 99 and &1.text == "Hello!"))
    end
  end

  # ---------------------------------------------------------------- 6. 表思考崩溃不死锁 + 冷重启持久化

  describe "6. 表思考异常崩溃防死锁与冷重启持久化恢复" do
    test "Outer worker 异常退出后自动清 awaiting_thought，继续调度不死锁" do
      owner = self()
      attempts = start_supervised!({Agent, fn -> 0 end})

      profile = %{
        cid: 9401,
        outer_retry_base_ms: 50,
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "镐"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
        tier_fn: fn _root_id, _ctx -> 3 end,
        jev_fn: fn :fact_stop, _ -> :carry_on end,
        outer_fn: fn store, reason, _meta, ctx ->
          n = Agent.get_and_update(attempts, fn c -> {c + 1, c + 1} end)
          send(owner, {:crash_test_outer, n, reason})

          if n == 1 do
            exit(:simulated_outer_crash)
          else
            {:ok, next_store, _} =
              Accept.accept(
                store,
                :outer,
                "add_plan_item",
                %{
                  "what" => "eat fern after recovery",
                  "why" => "recover cleanly",
                  "how" => %{"way" => "eat_servings"},
                  "bindings" => [
                    %{"param" => "material", "value" => 34},
                    %{"param" => "servings", "value" => 1}
                  ],
                  "window" => nil,
                  "not_before" => nil,
                  "parent" => nil,
                  "after" => []
                },
                ctx.now,
                ctx.profile
              )

            {:ok, next_store}
          end
        end
      }

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: 9401, position: {0.0, 64.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {[], state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert state.store.awaiting_thought != nil
      assert_receive {:crash_test_outer, 1, :plan_empty}, 2_000

      # 收到 worker DOWN 后必须立刻清除 awaiting_thought 并进入有界退避，到期后再触发下一次表思考（无死锁、无风暴）
      assert_receive {:DOWN, _ref, :process, _pid, :simulated_outer_crash} = down_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(down_msg, state)
      assert state.store.awaiting_thought == nil
      assert Brain.MindCore.observe(state).outer_failures == 1

      assert_receive {:mind_core_timer, {:outer_retry, _}} = retry_msg, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(retry_msg, state)

      # 第 2 次表思考成功启动并回传结果，成功后清零退避计数
      assert_receive {:crash_test_outer, 2, :plan_empty}, 2_000
      assert_receive {:mind_core, _tag, _res} = outer_ok, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(outer_ok, state)

      assert state.store.awaiting_thought == nil
      assert Brain.MindCore.observe(state).outer_failures == 0
      assert map_size(state.store.tree) == 1

      # 评档完成后自动开帧并发出 eat 命令
      assert_receive {:mind_core, _tag, _tier_res} = tier_msg, 2_000
      {cmds, state} = Brain.MindCore.handle_event(tier_msg, state)
      assert Enum.any?(cmds, &(&1.verb == :eat and &1.material == 34))
      assert Brain.MindCore.observe(state).active_frame != nil
    end

    test "memory_store 持久化全部计划、日记、经验与游标，新 init/1 冷重启无损还原" do
      mem_agent = start_supervised!({Agent, fn -> %{} end})

      memory_store = %{
        load: fn cid -> Agent.get(mem_agent, &Map.get(&1, cid)) end,
        save: fn cid, map -> Agent.update(mem_agent, &Map.put(&1, cid, map)) end
      }

      cid = 9402

      profile = %{
        cid: cid,
        memory_store: memory_store,
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "镐"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
        tier_fn: fn _root_id, _ctx -> 2 end,
        jev_fn: fn :fact_stop, _ -> :carry_on end,
        outer_fn: fn store, _reason, _meta, ctx ->
          {:ok, s1, _} =
            Accept.accept(
              store,
              :outer,
              "write_journal",
              %{"about" => "plaza", "text" => "Met Alice near the plaza."},
              ctx.now,
              ctx.profile
            )

          {:ok, s2, _} =
            Accept.accept(
              s1,
              :outer,
              "add_plan_item",
              %{
                "what" => "future rest",
                "why" => "wait for afternoon",
                "how" => %{"way" => "stay_a_while"},
                "bindings" => [],
                "window" => %{"day" => 1, "from" => "15:00", "to" => "16:00"},
                "not_before" => nil,
                "parent" => nil,
                "after" => []
              },
              ctx.now,
              ctx.profile
            )

          {:ok, s2}
        end
      }

      state1 = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: cid, position: {0.0, 64.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {[], state1} = Brain.MindCore.handle_event({:observation, obs}, state1)
      assert_receive {:mind_core, _tag, _res} = outer_msg, 2_000
      {_cmds, state1} = Brain.MindCore.handle_event(outer_msg, state1)
      assert_receive {:mind_core, _tag, _tier_res} = tier_msg, 2_000
      {_cmds, state1} = Brain.MindCore.handle_event(tier_msg, state1)

      # 确认持久化快照已落盘
      saved = Agent.get(mem_agent, &Map.get(&1, cid))
      assert is_map(saved)

      # 模拟进程冷重启：全新 init/1 必须无损还原计划树、日记、经验包与游标
      state2 = Brain.MindCore.init(profile)
      assert state2.store.tree == state1.store.tree
      assert state2.store.diary == state1.store.diary
      assert state2.store.experiences == state1.store.experiences
      assert state2.store.tier == state1.store.tier
      assert state2.store.decide_cursor == state1.store.decide_cursor
      assert state2.store.inner_cursor == state1.store.inner_cursor
      assert length(state2.store.diary) == 1
      assert map_size(state2.store.tree) == 1
    end

    test "持续感知（人物进出/受击/身体跃迁）、observation_lost 暂停、go_idle 取消在途技能与真实定时器触发" do
      cid = 9403

      profile = %{
        cid: cid,
        timer_scale_ms: 5,
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "镐"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
        tier_fn: fn _root_id, _ctx -> 2 end,
        jev_fn: fn
          :fact_stop, %{fact: %{kind: :hit}} -> :stop_and_think
          :fact_stop, _ -> :carry_on
          :slot, _ -> "none_fits"
        end,
        outer_fn: fn store, _reason, _meta, ctx ->
          if map_size(store.tree) == 0 do
            {:ok, s1, _} =
              Accept.accept(
                store,
                :outer,
                "add_plan_item",
                %{
                  "what" => "travel to plaza",
                  "why" => "patrol",
                  "how" => %{"way" => "stay_a_while"},
                  "bindings" => [
                    %{"param" => "x", "value" => 10.0},
                    %{"param" => "z", "value" => 10.0},
                    %{"param" => "seconds", "value" => 30}
                  ],
                  "window" => nil,
                  "not_before" => %{"day" => 1, "time" => "08:01"},
                  "parent" => nil,
                  "after" => []
                },
                ctx.now,
                ctx.profile
              )

            {:ok, s1}
          else
            {:ok, store}
          end
        end
      }

      state = Brain.MindCore.init(profile)

      obs0 = %{
        self: %{entity_id: cid, position: {0.0, 64.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {[], state} = Brain.MindCore.handle_event({:observation, obs0}, state)
      assert_receive {:mind_core, _, _} = outer_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(outer_msg, state)
      assert_receive {:mind_core, _, _} = tier_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(tier_msg, state)

      # 确认 QueueView.next_timer 已排定真实 Process.send_after（not_before 08:01）
      assert Brain.MindCore.observe(state).next_timer.kind == :not_before
      assert_receive {:mind_core_timer, {:queue, _}} = timer_msg, 1_000

      # 推进观察到 08:01 触发技能 travel 启动
      obs1 = %{
        obs0
        | world_time: %{day: 1, minute_of_day: 481},
          entities: [%{entity_id: 777, entity_epoch: 1, name: "Bob", position: {2.0, 64.0, 2.0}}]
      }

      {_cmds, state} = Brain.MindCore.handle_event(timer_msg, state)
      {cmds, state} = Brain.MindCore.handle_event({:observation, obs1}, state)
      # Bob 出现记录为 :world_event，先过 Jev (:carry_on)，随后启动 travel 技能
      assert Enum.any?(
               state.store.facts,
               &(&1.kind == :world_event and &1.data["entity_id"] == 777)
             )

      assert_receive {:mind_core, _, _} = jev_enter, 2_000
      {cmds2, state} = Brain.MindCore.handle_event(jev_enter, state)
      all_cmds = cmds ++ cmds2
      assert Enum.any?(all_cmds, &(&1.verb == :skill and &1.skill == :travel))

      # 在途技能期间收到 :hit -> Jev 判 :stop_and_think -> :go_idle 必须发出 cancel_skill
      {[], state} =
        Brain.MindCore.handle_event({:hit, %{source_id: 777, part: "torso", life: 80.0}}, state)

      assert_receive {:mind_core, _, _} = jev_hit, 2_000
      {cancel_cmds, state} = Brain.MindCore.handle_event(jev_hit, state)
      assert Enum.any?(cancel_cmds, &(&1.verb == :cancel_skill))

      # :body_changed 与 :projectile_hit 记录事实；:observation_lost 安全暂停不崩溃
      {[], state} =
        Brain.MindCore.handle_event(
          {:projectile_hit, %{source_id: 777, q_j: 500.0, position: {0.0, 64.0, 0.0}}},
          state
        )

      {[], state} =
        Brain.MindCore.handle_event(
          {:body_changed,
           %{previous: %{status: 0, life: 80.0}, current: %{status: 0, life: 60.0}}},
          state
        )

      assert Enum.any?(state.store.facts, &(&1.kind == :projectile_hit))
      assert Enum.any?(state.store.facts, &(&1.kind == :body_changed))

      {[], state} = Brain.MindCore.handle_event(:observation_lost, state)
      assert Brain.MindCore.observe(state).paused_observation_lost == true
    end
  end
end
