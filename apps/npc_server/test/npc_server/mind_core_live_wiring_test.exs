Code.require_file("../support/npc_world.exs", __DIR__)

defmodule NpcServer.MindCoreLiveWiringTest do
  @moduledoc """
  MindCore P3-A 实跑接线测试（红先于绿）：
  1. `DeepSeek.chat_once/4` 对 DeepSeek 官方入口自动归一化 `/beta` 路径，且不改写本地/自定义地址；
     `DeepSeek.run_session/7` 为 `:outer` / `:inner` 缺省设置 `reasoning_effort`（`"low"` / `"high"`）；
  2. `Brain.MindCore` 真实 Jev 路径（无 `jev_fn`/`tier_fn` 替身）改走 `Jev.request_selection/4` + `Jev.top1/1`，
     兼容 TypeSafe `:answers`（含置信度 0.60 < 0.85）与 `:openai` 两种应答形状；
  3. `MindCore.WorldQuery.run/6` 对真实 `NpcWorld`（`VoxelRegion.World` + `Scene`）执行只读查询
     （`query_balances` / `read_catalog` / `inspect` / `look` / `survey` / `find_route`），返回值可安全 `Jason.encode!`；
  4. `MindCore.WorldQuery.enrich_candidates_ctx/6` + `Candidates.list/2` 对真实 `NpcWorld` 自动拉取材料目录，
     为 `eat` 的 `:held_material` 槽仅列出可食蕨类（34），排除石料（11）；
  5. `Brain.MindCore` 真实表思考路径（无 `outer_fn`/`query_fn` 替身）开启 `with_atoms: true`、发送升级后的英文提示词，
     并在多轮会话里通过缺省 `WorldQuery` 成功调用 `query_balances` 与 `read_catalog`。
  """
  use ExUnit.Case, async: false

  alias NpcServer.{Brain, NpcWorld, Secret}
  alias NpcServer.MindCore.{Accept, Candidates, DeepSeek, Formats, G0, Render, Store, WorldQuery}
  alias VoxelRegion.World

  @moduletag :t0
  @moduletag :capture_log

  @serving 262_144
  @fern %{
    display_name: "Fern",
    food: %{protein_g: 1.38, energy_j: 42_705.36},
    place_units: @serving
  }

  defp base_profile(extra) do
    Map.merge(
      %{
        cid: 950_000 + System.unique_integer([:positive]),
        who: "Lin, a calm resident",
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        tools: %{1 => "Pickaxe"},
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}}
      },
      extra
    )
  end

  defp ok_chat_response(content \\ "ok") do
    {:ok,
     %{
       "model" => "deepseek-chat",
       "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 20},
       "choices" => [
         %{
           "finish_reason" => "stop",
           "message" => %{"role" => "assistant", "content" => content}
         }
       ]
     }}
  end

  # ---------------------------------------------------------------- 1. DeepSeek /beta URL 归一化与缺省 reasoning_effort

  describe "1. DeepSeek /beta URL 归一化与缺省 reasoning_effort" do
    test "api.deepseek.com /v1/chat 与 /chat 自动归一化到 /beta/chat，自定义/回环地址保持不变" do
      owner = self()

      request_stub = fn ep, body ->
        send(owner, {:captured_req, ep.url, body})
        ok_chat_response()
      end

      cases = [
        {"https://api.deepseek.com/v1/chat/completions",
         "https://api.deepseek.com/beta/chat/completions"},
        {"https://api.deepseek.com/chat/completions",
         "https://api.deepseek.com/beta/chat/completions"},
        {"https://api.deepseek.com/beta/chat/completions",
         "https://api.deepseek.com/beta/chat/completions"},
        {"http://127.0.0.1:9999/chat", "http://127.0.0.1:9999/chat"}
      ]

      for {input_url, expected_url} <- cases do
        ep = %{url: input_url, key: Secret.wrap("sk-test"), model: "deepseek-chat"}

        assert {:ok, _} =
                 DeepSeek.chat_once(ep, [%{"role" => "user", "content" => "hi"}], [],
                   request: request_stub
                 )

        assert_receive {:captured_req, ^expected_url, _body}, 1_000
      end
    end

    test "run_session 未显式配置 reasoning_effort 时 :outer 缺省 low、:inner 缺省 high，显式配置优先" do
      owner = self()

      request_stub = fn _ep, body ->
        send(owner, {:captured_effort, Map.get(body, :reasoning_effort)})
        ok_chat_response()
      end

      store = Store.new(experiences: G0.experiences())

      ep = %{
        url: "http://127.0.0.1:9999/beta/chat/completions",
        key: Secret.wrap("k"),
        model: "deepseek-chat"
      }

      assert {:ok, ^store, _} =
               DeepSeek.run_session(store, :outer, ep, "sys", "user", [], request: request_stub)

      assert_receive {:captured_effort, "low"}, 1_000

      assert {:ok, ^store, _} =
               DeepSeek.run_session(store, :inner, ep, "sys", "user", [], request: request_stub)

      assert_receive {:captured_effort, "high"}, 1_000

      # 显式指定优先
      ep_medium = Map.put(ep, :reasoning_effort, "medium")

      assert {:ok, ^store, _} =
               DeepSeek.run_session(store, :outer, ep_medium, "sys", "user", [],
                 request: request_stub
               )

      assert_receive {:captured_effort, "medium"}, 1_000
    end
  end

  # ---------------------------------------------------------------- 2. Brain.MindCore 真实 Jev 路径

  describe "2. Brain.MindCore 真实 Jev 路径（无 jev_fn/tier_fn 替身）" do
    test "TypeSafe :answers 在 confidence=0.60 (< 0.85) 时对 fact_stop / tier / slot 均正确生效" do
      owner = self()
      cid = 950_000 + System.unique_integer([:positive])

      request_stub = fn ep, payload ->
        send(owner, {:jev_answers_req, ep.url, payload})
        criteria = get_in(payload, [:questions, :activity, :criteria]) || %{}

        choice =
          cond do
            Map.has_key?(criteria, "stop_and_think") -> "stop_and_think"
            Map.has_key?(criteria, "3") -> "3"
            Map.has_key?(criteria, "v1") -> "v1"
            true -> "none_fits"
          end

        {:ok,
         %{
           "answers" => %{
             "activity" => %{
               "type" => "choice",
               "choice" => choice,
               "confidence" => 0.60
             }
           }
         }}
      end

      profile =
        base_profile(%{
          cid: cid,
          jev: %{
            url: "http://127.0.0.1:9999/answers",
            key: Secret.wrap("jev-key"),
            model: "jev-test",
            lane: :interactive
          },
          request: request_stub,
          # 仅替身 outer_fn，验证 fact_stop -> tier -> slot 全部走真实 Jev 路径
          outer_fn: fn store, reason, _meta, ctx ->
            send(owner, {:outer_triggered, reason})

            if map_size(store.tree) == 0 do
              {:ok, next_store, _} =
                Accept.accept(
                  store,
                  :outer,
                  "add_plan_item",
                  %{
                    "what" => "eat fern",
                    "why" => "hungry",
                    "how" => %{"way" => "eat"},
                    "bindings" => [],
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
          end,
          candidates_fn: fn spec, _ctx ->
            %{
              listed: [%{key: "v1", text: "Fern (id=34)", args: %{hd(spec.params) => 34}}],
              total: 1,
              note: nil,
              none_because: nil
            }
          end
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: cid, position: {0.0, 65.0, 0.0}},
        entities: [],
        balances: [%{material: 34, balance: @serving, cost: @serving}],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 1) 首次冷启动触发 :review(cold_start)
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:outer_triggered, :review}, 2_000
      assert_receive {:mind_core, _, {:outer_done, _}} = outer_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(outer_msg, state)

      # 2) 新计划项触发真实 Jev tier（confidence=0.60），评档结果应为 3（而非旧逻辑退回的 2）
      assert_receive {:jev_answers_req, _, _}, 2_000
      assert_receive {:mind_core, _, {:tier, root_id, 3}} = tier_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(tier_msg, state)
      assert state.store.tier[root_id] == 3

      # 3) 未绑槽触发真实 Jev slot（confidence=0.60），应选中 "v1" 并发出 eat(34) 命令
      assert_receive {:jev_answers_req, _, _}, 2_000
      assert_receive {:mind_core, _, {:jev, :slot, _fid, _spec, _listing, "v1"}} = slot_msg, 2_000
      {cmds, state} = Brain.MindCore.handle_event(slot_msg, state)
      assert Enum.any?(cmds, &(&1.verb == :eat and &1.material == 34))

      # 4) 投递来话验证 fact_stop 在 confidence=0.60 时返回 :stop_and_think
      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 12,
             target_id: cid,
             turn: 1,
             text: "Wait a second!"
           }},
          state
        )

      assert_receive {:jev_answers_req, _, _}, 2_000

      assert_receive {:mind_core, _, {:jev, :fact_stop, _fact_id, :stop_and_think}} = fs_msg,
                     2_000

      {_cmds, _state} = Brain.MindCore.handle_event(fs_msg, state)
      assert_receive {:outer_triggered, :stop_and_think}, 2_000
    end

    test "OpenAI 兼容 :openai 形状对 fact_stop / tier / slot 同样正确生效" do
      cid = 950_000 + System.unique_integer([:positive])

      # `:openai` 形状：问法与选项在 user 消息末尾的 `# Question` 段（system 只有固定输出契约）。
      request_stub = fn _ep, payload ->
        user = payload.messages |> List.last() |> Map.fetch!(:content)
        [_view, question] = String.split(user, "# Question", parts: 2)

        choice =
          cond do
            String.contains?(question, "- stop_and_think:") -> "stop_and_think"
            String.contains?(question, "- 4:") -> "4"
            String.contains?(question, "- v1:") -> "v1"
            true -> "none_fits"
          end

        {:ok,
         %{
           "choices" => [
             %{
               "finish_reason" => "stop",
               "message" => %{
                 "content" =>
                   Jason.encode!(%{
                     "choice" => choice,
                     "confidence" => 0.62,
                     "reason" => "best fit"
                   })
               }
             }
           ]
         }}
      end

      profile =
        base_profile(%{
          cid: cid,
          jev: %{
            api: :openai,
            url: "http://127.0.0.1:9999/chat/completions",
            key: Secret.wrap("jev-key"),
            model: "deepseek-flash",
            lane: :interactive
          },
          request: request_stub,
          outer_fn: fn store, _reason, _meta, ctx ->
            if map_size(store.tree) == 0 do
              {:ok, next_store, _} =
                Accept.accept(
                  store,
                  :outer,
                  "add_plan_item",
                  %{
                    "what" => "eat fern",
                    "why" => "urgent",
                    "how" => %{"way" => "eat"},
                    "bindings" => [],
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
          end,
          candidates_fn: fn spec, _ctx ->
            %{
              listed: [%{key: "v1", text: "Fern (id=34)", args: %{hd(spec.params) => 34}}],
              total: 1,
              note: nil,
              none_because: nil
            }
          end
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: cid, position: {0.0, 65.0, 0.0}},
        entities: [],
        balances: [%{material: 34, balance: @serving, cost: @serving}],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:mind_core, _, {:outer_done, _}} = outer_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(outer_msg, state)

      assert_receive {:mind_core, _, {:tier, root_id, 4}} = tier_msg, 2_000
      {_cmds, state} = Brain.MindCore.handle_event(tier_msg, state)
      assert state.store.tier[root_id] == 4

      assert_receive {:mind_core, _, {:jev, :slot, _fid, _spec, _listing, "v1"}} = slot_msg, 2_000
      {cmds, state} = Brain.MindCore.handle_event(slot_msg, state)
      assert Enum.any?(cmds, &(&1.verb == :eat and &1.material == 34))

      {_cmds, _state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 13,
             target_id: cid,
             turn: 1,
             text: "Hello!"
           }},
          state
        )

      assert_receive {:mind_core, _, {:jev, :fact_stop, _fact_id, :stop_and_think}}, 2_000
    end
  end

  # ---------------------------------------------------------------- 3. WorldQuery.run 真实 World 只读查询

  describe "3. WorldQuery.run 真实 World 只读查询与 JSON 编码安全" do
    test "对真实 NpcWorld 执行 query_balances / read_catalog / inspect / look / survey / find_route 全部返回可 Jason.encode! 的 map" do
      fixture = NpcWorld.start(material_rows: %{34 => @fern}, production_materials: [11, 34])
      cid = 9502
      pos = {4.0, 65.0, 10.0}
      profile = base_profile(%{cid: cid, world_ref: fixture.world})

      {:ok, _} =
        World.material_supply(fixture.world, cid, "wq-supply", %{11 => 512, 34 => @serving})

      # query_balances
      assert {:ok, bal_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "query_balances", %{
                 "atom" => "query_balances"
               })

      assert is_binary(Jason.encode!(bal_data))
      assert Enum.any?(bal_data.balances, &(&1.material == 34 and &1.balance == @serving))
      assert Enum.all?(bal_data.balances, &(&1.balance > 0))

      # read_catalog: materials / tools / prefabs
      assert {:ok, mats_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "read_catalog", %{
                 "what" => "materials",
                 "definition" => nil
               })

      assert is_binary(Jason.encode!(mats_data))
      fern_row = Enum.find(mats_data.materials, &(&1.material == 34))
      assert fern_row != nil and fern_row.edible != nil

      assert {:ok, tools_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "read_catalog", %{
                 "what" => "tools",
                 "definition" => nil
               })

      assert is_binary(Jason.encode!(tools_data))
      assert Enum.any?(tools_data.tools, &(&1.tool_id == 1))

      assert {:ok, prefabs_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "read_catalog", %{
                 "what" => "prefabs",
                 "definition" => nil
               })

      assert is_binary(Jason.encode!(prefabs_data))
      assert is_list(prefabs_data.prefabs)

      # inspect
      assert {:ok, inspect_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "inspect", %{"atom" => "inspect"})

      assert is_binary(Jason.encode!(inspect_data))
      assert is_integer(inspect_data.seq)
      assert is_list(inspect_data.attachments)
      assert is_list(inspect_data.components)
      assert is_list(inspect_data.cells)

      # look
      assert {:ok, look_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "look", %{
                 "x0" => 3,
                 "y0" => 63,
                 "z0" => 9,
                 "x1" => 5,
                 "y1" => 65,
                 "z1" => 11
               })

      assert is_binary(Jason.encode!(look_data))
      assert is_integer(look_data.seq)
      assert is_map(look_data.solid)

      # survey
      assert {:ok, survey_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "survey", %{
                 "x0" => 2,
                 "z0" => 8,
                 "x1" => 6,
                 "z1" => 12
               })

      assert is_binary(Jason.encode!(survey_data))
      assert is_list(survey_data.rows)

      # find_route
      assert {:ok, route_data} =
               WorldQuery.run(fixture.world, cid, pos, profile, "find_route", %{
                 "x0" => 6,
                 "z0" => 10,
                 "x1" => 8,
                 "z1" => 12,
                 "tool_id" => 1
               })

      assert is_binary(Jason.encode!(route_data))
      assert is_list(route_data.routes)
    end
  end

  # ---------------------------------------------------------------- 4. WorldQuery.enrich_candidates_ctx 真实 World 进食过滤

  describe "4. WorldQuery.enrich_candidates_ctx 自动补齐材料目录并过滤进食候选" do
    test "持石料(11)与可食蕨类(34)时，eat 的 :held_material 槽仅列出蕨类(34)" do
      fixture = NpcWorld.start(material_rows: %{34 => @fern}, production_materials: [11, 34])
      cid = 9503
      pos = {4.0, 65.0, 10.0}
      profile = base_profile(%{cid: cid, world_ref: fixture.world})

      {:ok, _} =
        World.material_supply(fixture.world, cid, "eat-enrich", %{11 => 1024, 34 => @serving})

      store = Store.new(experiences: G0.experiences())
      [spec] = Formats.way_slots(store, "eat", profile)
      assert spec.sem == :held_material

      raw_ctx = %{
        store: store,
        way: "eat",
        profile: profile,
        observe: %{
          cid: cid,
          self: %{entity_id: cid, position: pos},
          balances: [
            %{material: 11, balance: 1024, cost: 512},
            %{material: 34, balance: @serving, cost: @serving}
          ]
        }
      }

      enriched = WorldQuery.enrich_candidates_ctx(spec, raw_ctx, fixture.world, cid, pos, profile)
      assert is_list(enriched[:materials])

      listing = Candidates.list(spec, enriched)
      assert length(listing.listed) == 1
      assert hd(listing.listed).args == %{"material" => 34}
    end
  end

  # ---------------------------------------------------------------- 5. Brain.MindCore 真实 run_real_outer 多轮查询闭环

  describe "5. Brain.MindCore 真实 run_real_outer（无 outer_fn/query_fn 替身）" do
    test "发送 with_atoms: true 与升级提示词，并在多轮 DeepSeek 会话里通过缺省 WorldQuery 调用 query_balances 与 read_catalog" do
      fixture = NpcWorld.start(material_rows: %{34 => @fern}, production_materials: [11, 34])
      cid = 9504
      pos = {4.0, 65.0, 10.0}
      owner = self()
      round = start_supervised!({Agent, fn -> 0 end})

      {:ok, _} =
        World.material_supply(fixture.world, cid, "outer-live", %{11 => 512, 34 => @serving})

      request_stub = fn ep, payload ->
        n = Agent.get_and_update(round, fn c -> {c + 1, c + 1} end)
        send(owner, {:real_outer_round, n, ep.url, payload})

        case n do
          1 ->
            {:ok,
             %{
               "model" => "deepseek-chat",
               "usage" => %{"prompt_tokens" => 500, "completion_tokens" => 60},
               "choices" => [
                 %{
                   "finish_reason" => "tool_calls",
                   "message" => %{
                     "role" => "assistant",
                     "content" => nil,
                     "tool_calls" => [
                       %{
                         "id" => "q_bal",
                         "type" => "function",
                         "function" => %{
                           "name" => "query_balances",
                           "arguments" => Jason.encode!(%{"atom" => "query_balances"})
                         }
                       },
                       %{
                         "id" => "q_cat",
                         "type" => "function",
                         "function" => %{
                           "name" => "read_catalog",
                           "arguments" =>
                             Jason.encode!(%{"what" => "materials", "definition" => nil})
                         }
                       }
                     ]
                   }
                 }
               ]
             }}

          2 ->
            {:ok,
             %{
               "model" => "deepseek-chat",
               "usage" => %{"prompt_tokens" => 620, "completion_tokens" => 70},
               "choices" => [
                 %{
                   "finish_reason" => "tool_calls",
                   "message" => %{
                     "role" => "assistant",
                     "content" => nil,
                     "tool_calls" => [
                       %{
                         "id" => "plan_eat",
                         "type" => "function",
                         "function" => %{
                           "name" => "add_plan_item",
                           "arguments" =>
                             Jason.encode!(%{
                               "what" => "eat fern",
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
                             })
                         }
                       }
                     ]
                   }
                 }
               ]
             }}

          3 ->
            ok_chat_response("Checked balances and material catalog, planned eating fern.")
        end
      end

      profile =
        base_profile(%{
          cid: cid,
          world_ref: fixture.world,
          outer_endpoint: %{
            url: "https://api.deepseek.com/v1/chat/completions",
            key: Secret.wrap("sk-test"),
            model: "deepseek-chat"
          },
          request: request_stub
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: cid, scene_id: 1, position: pos},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)

      assert_receive {:real_outer_round, 1, url1, req1}, 3_000
      assert url1 == "https://api.deepseek.com/beta/chat/completions"
      assert req1.reasoning_effort == "low"

      [sys_msg, user_msg] = req1.messages
      assert sys_msg["role"] == "system"
      assert String.contains?(sys_msg["content"], "add_plan_item")
      assert String.contains?(sys_msg["content"], "fill_slot")
      assert String.contains?(sys_msg["content"], "conversation_id")

      assert user_msg["role"] == "user"
      assert String.contains?(user_msg["content"], "# Basic actions the world provides")

      assert_receive {:real_outer_round, 2, _url2, req2}, 3_000
      tool_msgs = Enum.filter(req2.messages, &(&1["role"] == "tool"))
      assert length(tool_msgs) == 2

      bal_reply =
        tool_msgs
        |> Enum.find(&(&1["tool_call_id"] == "q_bal"))
        |> Map.fetch!("content")
        |> Jason.decode!()

      assert bal_reply["ok"] == true
      assert Enum.any?(bal_reply["data"]["balances"], &(&1["material"] == 34))

      cat_reply =
        tool_msgs
        |> Enum.find(&(&1["tool_call_id"] == "q_cat"))
        |> Map.fetch!("content")
        |> Jason.decode!()

      assert cat_reply["ok"] == true

      assert Enum.any?(
               cat_reply["data"]["materials"],
               &(&1["material"] == 34 and &1["edible"] != nil)
             )

      assert_receive {:real_outer_round, 3, _url3, _req3}, 3_000

      assert_receive {:mind_core, _, {:outer_done, {:ok, _store, stats}}} = done_msg, 3_000
      assert stats.queries == 2
      assert stats.accepted == 1
      assert stats.rejected == 0

      {_cmds, state} = Brain.MindCore.handle_event(done_msg, state)
      assert map_size(state.store.tree) == 1
      assert state.store.awaiting_thought == nil
    end
  end

  # ---------------------------------------------------------------- 6. 表思考失败/无进展指数退避（防重试风暴）

  describe "6. 表思考失败或无进展时的退避保护" do
    test "outer 返回错误后进入退避期，期间持续观测不重发请求；定时器到期后才重试；新来话仍可即时中断" do
      test_pid = self()
      calls = :counters.new(1, [:atomics])

      profile =
        base_profile(%{
          cid: 9599,
          outer_retry_base_ms: 120,
          outer_fn: fn store, reason, _meta, _ctx ->
            :counters.add(calls, 1, 1)
            n = :counters.get(calls, 1)
            send(test_pid, {:outer_attempt, n, reason})
            {:error, :malformed_response, store, %{}}
          end,
          jev_fn: fn :fact_stop, _ctx -> :stop_and_think end
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: 9599, scene_id: 1, position: {0.0, 65.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 1. 首次冷启动触发 outer #1 (:review) 并返回错误
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:outer_attempt, 1, :review}, 1_000

      assert_receive {:mind_core, _, {:outer_done, {:error, :malformed_response, _, _}}} = err1,
                     1_000

      {_cmds, state} = Brain.MindCore.handle_event(err1, state)
      assert state.store.awaiting_thought == nil
      assert Brain.MindCore.observe(state).outer_failures == 1
      assert is_integer(Brain.MindCore.observe(state).outer_backoff_ms)

      # 2. 退避期内连续收到 5 次 60Hz observation，不得立即触发 outer #2
      state =
        Enum.reduce(1..5, state, fn _, acc ->
          {_c, next} = Brain.MindCore.handle_event({:observation, obs}, acc)
          next
        end)

      refute_receive {:outer_attempt, 2, _}, 40
      assert :counters.get(calls, 1) == 1

      # 3. 退避定时器到期后才发起第 2 次重试
      assert_receive {:mind_core_timer, {:outer_retry, _}} = retry_msg, 500
      {_cmds, state} = Brain.MindCore.handle_event(retry_msg, state)
      assert_receive {:outer_attempt, 2, :plan_empty}, 1_000

      assert_receive {:mind_core, _, {:outer_done, {:error, :malformed_response, _, _}}} = err2,
                     1_000

      {_cmds, state} = Brain.MindCore.handle_event(err2, state)
      assert Brain.MindCore.observe(state).outer_failures == 2

      # 4. 即使在退避期内，新玩家来话经 Jev 判停仍立即触发 :stop_and_think（不耽误紧急社交）
      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 99,
             target_id: 9599,
             turn: 1,
             text: "Are you okay?"
           }},
          state
        )

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :stop_and_think}} = jev_msg, 1_000
      {_cmds, _state} = Brain.MindCore.handle_event(jev_msg, state)
      assert_receive {:outer_attempt, 3, :stop_and_think}, 1_000
    end
  end

  # ---------------------------------------------------------------- 7. 边干边聊与 say 权威回执

  describe "7. 边干边聊（answer_while_working）与 say 权威回执" do
    test "正在执行一次性指令时被搭话且 Jev 选 answer_while_working：不断帧、不断技能、边干边发 say、按 Scene 回执落 :said 或拒绝记录" do
      test_pid = self()

      # 用真实 Jev 请求体探针验证 :heard 提供 3 选项而 :hit 仅 2 选项
      jev_request_stub = fn _ep, payload ->
        criteria = get_in(payload, [:questions, :activity, :criteria]) || %{}
        send(test_pid, {:jev_criteria_keys, Map.keys(criteria) |> Enum.sort()})

        choice =
          if Map.has_key?(criteria, "answer_while_working"),
            do: "answer_while_working",
            else: "carry_on"

        {:ok, %{"answers" => %{"activity" => %{"choice" => choice, "confidence" => 0.78}}}}
      end

      profile =
        base_profile(%{
          cid: 9601,
          jev: %{
            api: :answers,
            url: "https://api.typesafe.ai/v1/systemone",
            key: Secret.wrap("ts-test"),
            model: "jev-latest"
          },
          request: jev_request_stub,
          tier_fn: fn _root, _ctx -> 3 end,
          outer_fn: fn store, _reason, _meta, ctx ->
            {:ok, s1, _} =
              NpcServer.MindCore.Accept.accept(
                store,
                :outer,
                "add_command",
                %{
                  "what" => "Walk to stone quarry",
                  "why" => "Need stone",
                  "calls" => [%{"atom" => "move_to", "args" => %{"x" => 5.0, "z" => 5.0}}]
                },
                ctx.now,
                ctx.profile
              )

            {:ok, s1}
          end,
          dialogue_fn: fn fact, _ctx ->
            {:ok,
             %{
               text: "Hey Alice, heading to the quarry right now!",
               target_id: fact.data["speaker_id"],
               conversation_id: fact.data["conversation_id"]
             }}
          end
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: 9601, scene_id: 1, position: {0.0, 65.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 1. 启动并运行一次性指令 move_to（active_frame 正在执行中）
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:mind_core, _, {:outer_done, _}} = outer_msg, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(outer_msg, state)
      assert_receive {:mind_core, _, {:tier, _, _}} = tier_msg, 1_000
      {move_cmds, state} = Brain.MindCore.handle_event(tier_msg, state)
      assert [%{verb: :move_to, id: move_cmd_id}] = move_cmds
      active_fid = Brain.MindCore.observe(state).active_frame.id
      assert is_binary(active_fid)

      # 2. 玩家搭话 -> Jev 收到 3 个选项并选 answer_while_working
      {cmds_after_heard, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 88,
             target_id: 9601,
             turn: 1,
             text: "Hey! Where are you headed?"
           }},
          state
        )

      assert cmds_after_heard == []

      assert_receive {:jev_criteria_keys, ["answer_while_working", "carry_on", "stop_and_think"]},
                     1_000

      assert_receive {:mind_core, _, {:jev, :fact_stop, _fid, :answer_while_working}} = jev_msg,
                     1_000

      {cmds_after_jev, state} = Brain.MindCore.handle_event(jev_msg, state)

      # 核心不变量：不得发 stop / cancel_skill，不得清空 active_frame，不得占 awaiting_thought
      assert cmds_after_jev == []
      assert Brain.MindCore.observe(state).active_frame.id == active_fid
      assert state.store.awaiting_thought == nil
      assert Map.has_key?(Brain.MindCore.observe(state).active_workers, :dialogue)

      # 3. 边干边答 worker 完成 -> 发出 :say 命令，仍不打断 move_to
      assert_receive {:mind_core, _, {:dialogue_done, _}} = dlg_msg, 1_000
      {say_cmds, state} = Brain.MindCore.handle_event(dlg_msg, state)

      assert [
               %{
                 id: say_cmd_id,
                 verb: :say,
                 conversation_id: 88,
                 target_id: 500,
                 text: "Hey Alice, heading to the quarry right now!"
               }
             ] = say_cmds

      assert Brain.MindCore.observe(state).active_frame.id == active_fid

      # 4. Scene 接纳 :say 回执 -> 落 :said (judged: true)，不自打断；原 move_to 仍可正常完工
      {_, state} =
        Brain.MindCore.handle_event(
          {:outcome,
           %{
             id: say_cmd_id,
             verb: :say,
             status: :done,
             reason: nil,
             data: %{conversation_id: 88, turn: 2}
           }},
          state
        )

      assert Enum.any?(state.store.facts, fn f ->
               f.kind == :said and f.judged == true and f.data["conversation_id"] == 88
             end)

      assert Brain.MindCore.observe(state).active_frame.id == active_fid

      # 5. 原一次性指令正常完工，没有被对话打废
      {_, state} =
        Brain.MindCore.handle_event(
          {:outcome, %{id: move_cmd_id, verb: :move_to, status: :done, reason: nil, data: %{}}},
          state
        )

      assert Enum.any?(state.store.facts, fn f ->
               f.kind == :outcome and f.data["status"] == "completed"
             end)

      # 6. 非 :heard 事件（如 :hit）仅给 Jev 2 个选项，且 say 被 Scene 拒收时不伪造 :said
      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:hit, %{source_id: 600, part: 1, life: 80.0}},
          state
        )

      assert_receive {:jev_criteria_keys, ["carry_on", "stop_and_think"]}, 1_000
      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :carry_on}} = hit_jev, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(hit_jev, state)

      # 验证 say 拒收分支：再发一次 dialogue_done，模拟 Scene 返回 :target_unavailable
      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 501,
             speaker_name: "Bob",
             conversation_id: 89,
             target_id: 9601,
             turn: 1,
             text: "Hi!"
           }},
          state
        )

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :answer_while_working}} = bob_jev,
                     1_000

      {_, state} = Brain.MindCore.handle_event(bob_jev, state)
      assert_receive {:mind_core, _, {:dialogue_done, _}} = bob_dlg, 1_000
      {[%{id: bob_say_id, verb: :say}], state} = Brain.MindCore.handle_event(bob_dlg, state)

      {_, state} =
        Brain.MindCore.handle_event(
          {:outcome,
           %{
             id: bob_say_id,
             verb: :say,
             status: :rejected,
             reason: :target_unavailable,
             data: nil
           }},
          state
        )

      refute Enum.any?(
               state.store.facts,
               &(&1.kind == :said and &1.data["conversation_id"] == 89)
             )

      assert Enum.any?(state.store.facts, fn f ->
               f.kind == :world_event and f.judged == true and
                 String.contains?(f.text, "target_unavailable")
             end)
    end

    test "真实默认 run_real_dialogue_reply 经 Formats.outer_tools 过滤出 say 工具并解析工具调用（非 dialogue_fn 替身）" do
      test_pid = self()

      request_stub = fn endpoint, payload ->
        if Map.has_key?(payload, :tools) do
          send(test_pid, {:real_dialogue_req, endpoint.url, payload.tools})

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
                       "id" => "call_quick_say",
                       "type" => "function",
                       "function" => %{
                         "name" => "say",
                         "arguments" =>
                           Jason.encode!(%{
                             "text" => "Sure thing, chatting while I work!",
                             "target_id" => 500,
                             "conversation_id" => 91
                           })
                       }
                     }
                   ]
                 }
               }
             ],
             "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 20}
           }}
        else
          {:ok,
           %{
             "answers" => %{
               "activity" => %{"choice" => "answer_while_working", "confidence" => 0.88}
             }
           }}
        end
      end

      profile =
        base_profile(%{
          cid: 9602,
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

      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Alice",
             conversation_id: 91,
             target_id: 9602,
             turn: 1,
             text: "Working hard?"
           }},
          state
        )

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :answer_while_working}} = jev_msg,
                     1_000

      {_, state} = Brain.MindCore.handle_event(jev_msg, state)

      assert_receive {:real_dialogue_req, "https://api.deepseek.com/beta/chat/completions",
                      tools},
                     1_000

      assert Enum.map(tools, &get_in(&1, ["function", "name"])) == ["say"]

      assert_receive {:mind_core, _, {:dialogue_done, {:ok, args}}} = dlg_msg, 1_000
      assert args["text"] == "Sure thing, chatting while I work!"

      {[%{verb: :say, conversation_id: 91, target_id: 500, text: text}], _state} =
        Brain.MindCore.handle_event(dlg_msg, state)

      assert text == "Sure thing, chatting while I work!"
    end

    test "heard 事实明确区分对本角色/对他人/广播，避免旁听 NPC 误抢答他人一对一对话" do
      parent = self()

      request_stub = fn _endpoint, body ->
        send(parent, {:jev_body, body})

        {:ok,
         %{
           "answers" => %{
             "activity" => %{"choice" => "carry_on", "confidence" => 0.9}
           }
         }}
      end

      profile =
        base_profile(%{
          cid: 9603,
          jev: %{
            api: :answers,
            url: "https://api.typesafe.ai/v1/systemone",
            key: Secret.wrap("ts-test"),
            model: "jev-latest"
          },
          request: request_stub
        })

      state = Brain.MindCore.init(profile)

      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Player",
             conversation_id: 42,
             target_id: 777,
             turn: 1,
             text: "Hey 777, what are you building?"
           }},
          state
        )

      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Player",
             conversation_id: 43,
             target_id: 9603,
             turn: 1,
             text: "Hi 9603!"
           }},
          state
        )

      {_, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 500,
             speaker_name: "Player",
             conversation_id: 44,
             target_id: 0,
             turn: 1,
             text: "Hello everyone!"
           }},
          state
        )

      texts = Enum.map(state.store.facts, & &1.text)
      assert Enum.any?(texts, &String.contains?(&1, "addressed to actor 777, NOT to you"))
      assert Enum.any?(texts, &String.contains?(&1, "addressed to you"))
      assert Enum.any?(texts, &String.contains?(&1, "broadcast nearby"))

      assert_receive {:jev_body, body}, 1_000
      assert String.contains?(body.state, "addressed to actor 777, NOT to you")
      assert String.contains?(body.questions.activity.instructions, "NOT to you")
    end

    test "design_house 无预制件时经 WorldQuery 产出平坦地面选址，且完成后 definition_id 写入 outcome 事实" do
      def_id = :crypto.hash(:sha256, "villa-v1")
      expected_hex = Base.encode16(def_id, case: :lower)
      fixture = NpcWorld.start(production_materials: [11])
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9609,
          world_ref: fixture.world,
          skills: %{
            design_house: %{budget: %{rounds: 8, tokens: 40_000, max_output_tokens: 4096}},
            build: %{}
          },
          tier_fn: fn _root, _ctx -> 3 end,
          jev_fn: fn
            :slot, %{listing: %{listed: [first | _]}} -> first.key
            _, _ -> :carry_on
          end,
          outer_fn: fn store, reason, meta, ctx ->
            case reason do
              :slot_open ->
                frame = Map.fetch!(store.frame_binding, meta.frame_id)

                {:ok, next_store, _} =
                  Accept.accept(
                    store,
                    :outer,
                    "fill_slot",
                    %{
                      "item" => frame.node,
                      "slot" => frame.pending_slot["slot"],
                      "pick" => nil,
                      "values" => [%{"param" => "goal", "value" => "4-story villa"}]
                    },
                    ctx.now,
                    ctx.profile
                  )

                {:ok, next_store}

              _ ->
                {:ok, store}
            end
          end
        })

      state = Brain.MindCore.init(profile)

      # 1. 验证 WorldQuery 为无预制件的 design_house :site 槽位自动勘察平坦地面锚点
      site_spec =
        Formats.way_slots(state.store, "design_house", profile)
        |> Enum.find(&(&1.sem == :site))

      assert site_spec != nil
      region_slot = site_spec.region_from

      enriched =
        WorldQuery.enrich_candidates_ctx(
          site_spec,
          %{
            store: state.store,
            observe: %{self: %{entity_id: 9609, position: {4.0, 65.0, 10.0}}},
            bound: %{
              region_slot => %{
                "region" => %{"name" => "villa_plot", "min" => [2, 6], "max" => [14, 18]}
              }
            }
          },
          fixture.world,
          9609,
          {4.0, 65.0, 10.0},
          profile
        )

      listing = Candidates.list(site_spec, enriched)
      assert listing.listed != []

      # 2. 验证完整心智链：note_region -> add_plan_item(design_house) -> Jev 选 region/site -> outer fill_slot(goal) -> 派发技能 -> outcome 带 definition_id
      {:ok, store, _} =
        Accept.accept(
          state.store,
          :outer,
          "note_region",
          %{"name" => "villa_plot", "min" => [2, 6], "max" => [14, 18], "note" => "flat"},
          now,
          profile
        )

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{
            "what" => "Design 4-story villa",
            "why" => "build manor house",
            "how" => %{"way" => "design_house"},
            "bindings" => [],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          now,
          profile
        )

      state = %{state | store: store}

      obs = %{
        self: %{entity_id: 9609, position: {4.0, 65.0, 10.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)

      # 驱动异步 tier / slot / outer 消息直到派发 :design_house 技能命令
      drain = fn drain, acc_cmds, st ->
        receive do
          {:mind_core, _, _} = msg ->
            {more, st2} = Brain.MindCore.handle_event(msg, st)
            drain.(drain, acc_cmds ++ more, st2)
        after
          500 -> {acc_cmds, st}
        end
      end

      {all_cmds, state} = drain.(drain, cmds, state)
      design_cmd = Enum.find(all_cmds, &(&1.verb == :skill and &1.skill == :design_house))
      assert design_cmd != nil
      assert design_cmd.args["goal"] == "4-story villa"

      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:outcome,
           %{
             id: design_cmd.id,
             status: :done,
             verb: :design_house,
             data: %{definition_id: def_id}
           }},
          state
        )

      outcome_fact =
        Enum.find(state.store.facts, fn f ->
          f.kind == :outcome and String.contains?(f.text || "", expected_hex)
        end)

      assert outcome_fact != nil
      assert String.contains?(outcome_fact.text, "[definition_id=#{expected_hex}]")
    end

    test "probe_toward 原始 Body 回执经 Perception.project 补齐 data.target，经验中 $result.target 直接驱动 use_tool" do
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9610,
          tools: %{1 => "Pickaxe", 7 => "Circuit Toggle Switch"},
          tier_fn: fn _root, _ctx -> 3 end,
          jev_fn: fn _, _ -> :carry_on end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state = Brain.MindCore.init(profile)

      {:ok, store, _} =
        Accept.accept(
          state.store,
          :outer,
          "write_experience",
          %{
            "name" => "probe_and_toggle",
            "intent" => "Probe a target block and toggle it with a tool.",
            "params" => [
              %{
                "name" => "dir",
                "type" => "point",
                "sem" => "direction",
                "description" => "Ray direction."
              },
              %{
                "name" => "tool_id",
                "type" => "integer",
                "sem" => "tool",
                "description" => "Tool id."
              }
            ],
            "steps" => %{
              "do_in_order" => [
                %{
                  "atom" => "probe_toward",
                  "args" => %{
                    "direction" => %{"$param" => "dir"},
                    "tool_id" => %{"$param" => "tool_id"}
                  },
                  "as" => "hit"
                },
                %{
                  "atom" => "use_tool",
                  "args" => %{
                    "tool_id" => %{"$param" => "tool_id"},
                    "target" => %{"$result" => "hit", "path" => ["target"]}
                  }
                }
              ]
            },
            "based_on" => nil,
            "note" => ""
          },
          now,
          profile
        )

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{
            "what" => "Toggle switch",
            "why" => "light courtyard",
            "how" => %{"way" => "probe_and_toggle"},
            "bindings" => [
              %{"param" => "dir", "value" => [0, -1, -1]},
              %{"param" => "tool_id", "value" => 7}
            ],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          now,
          profile
        )

      state = %{state | store: store}

      obs = %{
        self: %{entity_id: 9610, position: {23.5, 509.0, 15.5}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)

      drain = fn drain, acc_cmds, st ->
        receive do
          {:mind_core, _, _} = msg ->
            {more, st2} = Brain.MindCore.handle_event(msg, st)
            drain.(drain, acc_cmds ++ more, st2)
        after
          300 -> {acc_cmds, st}
        end
      end

      {all_cmds, state} = drain.(drain, cmds, state)
      probe_cmd = Enum.find(all_cmds, &(&1.verb == :probe_toward))
      assert probe_cmd != nil

      # 模拟 Body 原始 probe_toward 回执（不含 :target 字段）
      raw_probe_data = %{
        granularity: 0,
        micro: {184, 4072, 112},
        incarnation: 0,
        owner: {0, 0},
        material: 41,
        direction: {0.0, -0.707, -0.707}
      }

      {next_cmds, _state} =
        Brain.MindCore.handle_event(
          {:outcome,
           %{id: probe_cmd.id, status: :done, verb: :probe_toward, data: raw_probe_data}},
          state
        )

      use_cmd = Enum.find(next_cmds, &(&1.verb == :use_tool))
      assert use_cmd != nil
      assert use_cmd.tool_id == 7
      assert use_cmd.target.material == 41
      assert use_cmd.target.micro == {184, 4072, 112}
    end

    test "probe_cell 按宏格坐标直瞄生成 aim_cell，经 Perception.project 后通过 $result.target 驱动 use_tool" do
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9611,
          tools: %{1 => "Pickaxe", 7 => "Circuit Toggle Switch"},
          tier_fn: fn _root, _ctx -> 3 end,
          jev_fn: fn _, _ -> :carry_on end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state = Brain.MindCore.init(profile)

      {:ok, store, _} =
        Accept.accept(
          state.store,
          :outer,
          "write_experience",
          %{
            "name" => "toggle_cell",
            "intent" => "Aim directly at cell (x,y,z) and toggle it with a tool.",
            "params" => [
              %{"name" => "x", "type" => "integer", "sem" => "cell", "description" => "Cell X."},
              %{"name" => "y", "type" => "integer", "sem" => "cell", "description" => "Cell Y."},
              %{"name" => "z", "type" => "integer", "sem" => "cell", "description" => "Cell Z."},
              %{
                "name" => "tool_id",
                "type" => "integer",
                "sem" => "tool",
                "description" => "Tool id."
              }
            ],
            "steps" => %{
              "do_in_order" => [
                %{
                  "atom" => "probe_cell",
                  "args" => %{
                    "x" => %{"$param" => "x"},
                    "y" => %{"$param" => "y"},
                    "z" => %{"$param" => "z"},
                    "tool_id" => %{"$param" => "tool_id"}
                  },
                  "as" => "hit"
                },
                %{
                  "atom" => "use_tool",
                  "args" => %{
                    "tool_id" => %{"$param" => "tool_id"},
                    "target" => %{"$result" => "hit", "path" => ["target"]}
                  }
                }
              ]
            },
            "based_on" => nil,
            "note" => ""
          },
          now,
          profile
        )

      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{
            "what" => "Toggle switch at (23, 518, 23)",
            "why" => "light courtyard",
            "how" => %{"way" => "toggle_cell"},
            "bindings" => [
              %{"param" => "x", "value" => 23},
              %{"param" => "y", "value" => 518},
              %{"param" => "z", "value" => 23},
              %{"param" => "tool_id", "value" => 7}
            ],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          now,
          profile
        )

      state = %{state | store: store}

      obs = %{
        self: %{entity_id: 9611, position: {23.5, 518.9, 24.5}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)

      drain = fn drain, acc_cmds, st ->
        receive do
          {:mind_core, _, _} = msg ->
            {more, st2} = Brain.MindCore.handle_event(msg, st)
            drain.(drain, acc_cmds ++ more, st2)
        after
          300 -> {acc_cmds, st}
        end
      end

      {all_cmds, state} = drain.(drain, cmds, state)
      probe_cmd = Enum.find(all_cmds, &(&1.verb == :probe_toward))
      assert probe_cmd != nil
      assert probe_cmd.aim_cell == {23, 518, 23}
      assert probe_cmd.tool_id == 7

      raw_probe_data = %{
        granularity: 0,
        micro: {184, 4144, 184},
        incarnation: 0,
        owner: {0, 0},
        material: 41,
        direction: {0.0, -0.5, -0.866}
      }

      {next_cmds, _state} =
        Brain.MindCore.handle_event(
          {:outcome,
           %{id: probe_cmd.id, status: :done, verb: :probe_toward, data: raw_probe_data}},
          state
        )

      use_cmd = Enum.find(next_cmds, &(&1.verb == :use_tool))
      assert use_cmd != nil
      assert use_cmd.tool_id == 7
      assert use_cmd.target.material == 41
      assert use_cmd.target.micro == {184, 4144, 184}
    end
  end

  # ---------------------------------------------------------------- 9. P0-1 安全护栏（SpendBudget 自发车道闸门 + 树进展判据 + 结构再请）

  describe "9. P0-1 安全护栏：自发表思考花费闸门、写日记不清退避与结构再请" do
    test "T-2: DeepSeek.run_session(:outer) 仅闸控自发触发（plan_empty/stuck/review），绝不挡 stop_and_think 与 slot_open" do
      owner = self()
      calls = :counters.new(1, [:atomics])

      request_stub = fn _ep, _body ->
        :counters.add(calls, 1, 1)
        send(owner, :http_called)
        ok_chat_response("done")
      end

      paused_spend = fn -> {:paused, %{day: ~D[2026-12-02], reason: :limit}} end
      store = Store.new(experiences: G0.experiences())

      ep = %{
        url: "http://127.0.0.1:9999/beta/chat/completions",
        key: Secret.wrap("k"),
        model: "deepseek-chat"
      }

      for trig <- [:plan_empty, :stuck, :review, :idle_gap] do
        assert {:error, {:spend_paused, %{reason: :limit}}, ^store, _stats} =
                 DeepSeek.run_session(store, :outer, ep, "sys", "user", [],
                   trigger: trig,
                   check_spend: true,
                   spend_fn: paused_spend,
                   request: request_stub
                 )
      end

      assert :counters.get(calls, 1) == 0

      for trig <- [:stop_and_think, :slot_open] do
        assert {:ok, ^store, _stats} =
                 DeepSeek.run_session(store, :outer, ep, "sys", "user", [],
                   trigger: trig,
                   check_spend: true,
                   spend_fn: paused_spend,
                   request: request_stub
                 )
      end

      assert :counters.get(calls, 1) == 2
    end

    test "T-3a: plan_empty 会话只写日记主动停笔时进入 plan_empty_suppressed，不再每 30s 空转；新来话仍立即触发且不被 paused 闸门阻断" do
      test_pid = self()
      calls = :counters.new(1, [:atomics])

      request_stub = fn _ep, payload ->
        :counters.add(calls, 1, 1)
        n = :counters.get(calls, 1)
        send(test_pid, {:outer_http_call, n})

        # 第 1 轮写一条日记，第 2 轮主动停笔（不写计划项）
        tool_replies = Enum.count(payload.messages, &(&1["role"] == "tool"))

        if tool_replies == 0 do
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
                       "id" => "j1",
                       "type" => "function",
                       "function" => %{
                         "name" => "write_journal",
                         "arguments" => Jason.encode!(%{"text" => "Quiet morning."})
                       }
                     }
                   ]
                 }
               }
             ]
           }}
        else
          ok_chat_response("Nothing to schedule right now.")
        end
      end

      profile =
        base_profile(%{
          cid: 9621,
          outer_retry_base_ms: 40,
          outer_endpoint: %{
            url: "http://127.0.0.1:9999/beta/chat/completions",
            key: Secret.wrap("k"),
            model: "deepseek-chat"
          },
          request: request_stub,
          jev_fn: fn :fact_stop, _ctx -> :stop_and_think end
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: 9621, scene_id: 1, position: {0.0, 65.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 1. 首次 plan_empty：写日记后主动停笔（max_rounds_reached: false，无计划树进展）
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:outer_http_call, 1}, 1_000
      assert_receive {:outer_http_call, 2}, 1_000
      assert_receive {:mind_core, _, {:outer_done, {:ok, _, _}}} = done1, 1_000

      {_cmds, state} = Brain.MindCore.handle_event(done1, state)
      assert length(state.store.diary) == 1
      assert Brain.MindCore.observe(state).plan_empty_suppressed? == true

      # 2. 持续喂入观测且等待退避窗过去，不得再次发起 plan_empty 空转
      state =
        Enum.reduce(1..5, state, fn _, acc ->
          {_c, next} = Brain.MindCore.handle_event({:observation, obs}, acc)
          next
        end)

      refute_receive {:outer_http_call, 3}, 120
      assert :counters.get(calls, 1) == 2

      # 3. 此时即使 SpendBudget 已 paused，新玩家来话仍立即打破沉默触发 :stop_and_think
      paused_profile =
        Map.merge(state.profile, %{
          check_spend: true,
          spend_fn: fn -> {:paused, %{day: ~D[2026-12-02], reason: :limit}} end
        })

      state = %{state | profile: paused_profile}

      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:heard,
           %{
             speaker_id: 700,
             speaker_name: "Alice",
             conversation_id: 101,
             target_id: 9621,
             turn: 1,
             text: "Hello there!"
           }},
          state
        )

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :stop_and_think}} = jev_msg, 1_000
      {_cmds, _state} = Brain.MindCore.handle_event(jev_msg, state)
      assert_receive {:outer_http_call, 3}, 1_000
    end

    test "T-3b: plan_empty 因 max_rounds_reached 截断且无计划进展时，不永久抑制而是退避后允许续写" do
      test_pid = self()
      attempts = :counters.new(1, [:atomics])

      profile =
        base_profile(%{
          cid: 9622,
          outer_retry_base_ms: 40,
          outer_fn: fn store, reason, _meta, _ctx ->
            :counters.add(attempts, 1, 1)
            n = :counters.get(attempts, 1)
            send(test_pid, {:plan_empty_attempt, n, reason})
            {:ok, store, %{max_rounds_reached: true}}
          end
        })

      state = Brain.MindCore.init(profile)

      obs = %{
        self: %{entity_id: 9622, scene_id: 1, position: {0.0, 65.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:plan_empty_attempt, 1, :review}, 1_000
      assert_receive {:mind_core, _, {:outer_done, {:ok, _, _}}} = done1, 1_000

      {_cmds, state} = Brain.MindCore.handle_event(done1, state)
      assert Brain.MindCore.observe(state).plan_empty_suppressed? == false
      assert is_integer(Brain.MindCore.observe(state).outer_backoff_ms)

      assert_receive {:mind_core_timer, {:outer_retry, _}} = retry_msg, 500
      {_cmds, _state} = Brain.MindCore.handle_event(retry_msg, state)
      assert_receive {:plan_empty_attempt, 2, :plan_empty}, 1_000
    end

    test "T-4: Registry.brain(\"mind_core\", _) 生产边界默认注入 SpendBudget.background/0" do
      env = %{
        "TYPESAFE_API_URL" => "https://jev.example/v1/systemone",
        "TYPESAFE_API_KEY" => "jev-key",
        "TYPESAFE_MODEL" => "jev-test",
        "NPC_LLM_URL" => "https://api.deepseek.com/beta/chat/completions",
        "NPC_LLM_KEY" => "ds-key",
        "NPC_LLM_MODEL" => "deepseek-chat"
      }

      previous = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)
      for {k, v} <- env, do: System.put_env(k, v)

      try do
        {Brain.MindCore, profile} =
          NpcServer.Registry.brain("mind_core", %{
            "who" => "Lin, a calm mason",
            "persona" => %{"traits" => %{"hardworking" => 7}, "personal" => "Values craft."},
            "tools" => %{"1" => "Pickaxe"}
          })

        assert profile.spend_fn == (&NpcServer.SpendBudget.background/0)
        assert profile.check_spend == true
      after
        for {k, old} <- previous do
          if old, do: System.put_env(k, old), else: System.delete_env(k)
        end
      end
    end
  end

  # ---------------------------------------------------------------- 10. P0-2 自然回顾 + P0-3 boot.roles & concerns 端到端接线

  describe "10. P0-2 自然回顾（sleep -> woke_up -> review）与 P0-3 Registry boot.roles / merge concerns" do
    test "R-3: 睡眠帧启动写 fell_asleep、到点写 woke_up（全 judged: true 不问 Jev）并直达 :review；冷启动停笔不紧接着再发 plan_empty" do
      test_pid = self()
      jev_calls = :counters.new(1, [:atomics])

      profile =
        base_profile(%{
          cid: 9631,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn kind, _ctx ->
            :counters.add(jev_calls, 1, 1)
            send(test_pid, {:unexpected_jev, kind})
            :carry_on
          end,
          outer_fn: fn store, reason, meta, ctx ->
            send(test_pid, {:outer_called, reason, meta})

            case {reason, Map.get(meta, :cause)} do
              {:review, :cold_start} ->
                # 冷启动安排今晚睡觉（10:00 -> 11:00）与明晚日程（18:00-19:00），令醒来时 plan_empty? == false
                {:ok, s1, _} =
                  Accept.accept(
                    store,
                    :outer,
                    "add_plan_item",
                    %{
                      "what" => "Take a nap",
                      "why" => "rest",
                      "how" => %{"sleep_until" => %{"day" => "today", "time" => "11:00"}},
                      "bindings" => [],
                      "window" => nil,
                      "not_before" => nil,
                      "parent" => nil,
                      "after" => []
                    },
                    ctx.now,
                    ctx.profile
                  )

                {:ok, s2, _} =
                  Accept.accept(
                    s1,
                    :outer,
                    "add_plan_item",
                    %{
                      "what" => "Evening walk",
                      "why" => "evening",
                      "how" => %{"way" => "stay_a_while"},
                      "bindings" => [],
                      "window" => %{"day" => "today", "from" => "18:00", "to" => "19:00"},
                      "not_before" => nil,
                      "parent" => nil,
                      "after" => []
                    },
                    ctx.now,
                    ctx.profile
                  )

                {:ok, s2}

              _ ->
                {:ok, store}
            end
          end,
          inner_fn: fn store, _reason, _ctx -> {:ok, store} end
        })

      state = Brain.MindCore.init(profile)

      obs_at = fn minute ->
        %{
          self: %{entity_id: 9631, scene_id: 1, position: {0.0, 65.0, 0.0}},
          entities: [],
          balances: [],
          world_time: %{day: 1, minute_of_day: minute}
        }
      end

      # 1. 冷启动触发 :review(cold_start)
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs_at.(600)}, state)
      assert_receive {:outer_called, :review, %{cause: :cold_start}}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = done_cold, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(done_cold, state)

      # 评档两条计划项，随后开启睡眠帧并写入 fell_asleep
      assert_receive {:mind_core, _, {:tier, _, _}} = t1, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(t1, state)
      assert_receive {:mind_core, _, {:tier, _, _}} = t2, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(t2, state)

      assert Enum.any?(state.store.facts, &(&1.kind == :fell_asleep and &1.judged == true))
      assert Brain.MindCore.observe(state).active_frame.way == "sleep_until"

      # 消费掉入睡触发的 inner_done
      assert_receive {:mind_core, _, {:inner_done, _}} = inner_done, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(inner_done, state)

      # 2. 游戏钟推进到 11:00 睡醒 -> 自动写 woke_up 并直达 :review(woke_up)，全程 0 次 Jev 调用
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs_at.(660)}, state)
      assert Enum.any?(state.store.facts, &(&1.kind == :woke_up and &1.judged == true))
      assert_receive {:outer_called, :review, %{cause: :woke_up}}, 1_000
      assert :counters.get(jev_calls, 1) == 0

      assert_receive {:mind_core, _, {:outer_done, _}} = done_woke, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(done_woke, state)

      # 3. 同睡眠周期内再喂观测不再触发第二次 :review
      {_cmds, _state} = Brain.MindCore.handle_event({:observation, obs_at.(670)}, state)
      refute_receive {:outer_called, _, _}, 100
    end

    test "C-4: Registry.brain(\"mind_core\", _) 校验并注入 roles，Brain.MindCore 合并 outer 新增的 concerns" do
      env = %{
        "TYPESAFE_API_URL" => "https://jev.example/v1/systemone",
        "TYPESAFE_API_KEY" => "jev-key",
        "TYPESAFE_MODEL" => "jev-test",
        "NPC_LLM_URL" => "https://api.deepseek.com/beta/chat/completions",
        "NPC_LLM_KEY" => "ds-key",
        "NPC_LLM_MODEL" => "deepseek-chat"
      }

      previous = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)
      for {k, v} <- env, do: System.put_env(k, v)

      try do
        base = %{
          "who" => "Lin Tiao, terrace watchman",
          "persona" => %{"traits" => %{"responsible" => 9}, "personal" => "Steady watchman."},
          "tools" => %{"1" => "Pickaxe"}
        }

        # 非法角色字段（带 how/window）与重复 id 在登记边界被拒绝
        assert_raise ArgumentError, fn ->
          NpcServer.Registry.brain(
            "mind_core",
            Map.put(base, "roles", [
              %{"id" => "watch", "title" => "Watch", "how" => "patrol"}
            ])
          )
        end

        assert_raise ArgumentError, fn ->
          NpcServer.Registry.brain(
            "mind_core",
            Map.put(base, "roles", [
              %{"id" => "watch", "title" => "A"},
              %{"id" => "watch", "title" => "B"}
            ])
          )
        end

        {Brain.MindCore, profile} =
          NpcServer.Registry.brain(
            "mind_core",
            Map.put(base, "roles", [
              %{
                "id" => "east_watch",
                "title" => "Terrace watchman",
                "description" => "Keep east path and central plaza safe."
              }
            ])
          )

        assert [%{id: "east_watch", title: "Terrace watchman"}] =
                 Enum.map(profile.roles, &Map.take(&1, [:id, :title]))

        # Brain.MindCore.init 写入 boot.roles，且 outer_done 正确合并新写入的 concerns
        state =
          profile
          |> Map.merge(%{
            cid: 9632,
            outer_fn: fn store, _reason, _meta, ctx ->
              {:ok, next, _} =
                Accept.accept(
                  store,
                  :outer,
                  "add_concern",
                  %{"title" => "Check north timber", "note" => "saw low stock"},
                  ctx.now,
                  ctx.profile
                )

              {:ok, next}
            end
          })
          |> Brain.MindCore.init()

        assert [%{id: "east_watch"}] = Store.boot_roles(state.store)

        obs = %{
          self: %{entity_id: 9632, scene_id: 1, position: {0.0, 65.0, 0.0}},
          entities: [],
          balances: [],
          world_time: %{day: 1, minute_of_day: 480}
        }

        {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
        assert_receive {:mind_core, _, {:outer_done, _}} = outer_msg, 1_000
        {_cmds, state} = Brain.MindCore.handle_event(outer_msg, state)

        assert Map.has_key?(state.store.concerns, "k1")
        assert state.store.concerns["k1"].title == "Check north timber"
        assert Brain.MindCore.observe(state).store.roles == 1
        assert Brain.MindCore.observe(state).store.concerns == 1
      after
        for {k, old} <- previous do
          if old, do: System.put_env(k, old), else: System.delete_env(k)
        end
      end
    end
  end

  describe "2c 外部事实进展不变量（同一阻碍键无新外部事实不重唤付费 outer）" do
    defp seed_failed_move_command(store, id, target, reason, now) do
      {:ok, s1, %{id: nid}} =
        Accept.accept(
          store,
          :outer,
          "add_command",
          %{
            "what" => "Walk #{id}",
            "why" => "test",
            "calls" => [
              %{
                "atom" => "move_to",
                "args" => %{"x" => elem(target, 0), "z" => elem(target, 1), "tolerance" => 0.5}
              }
            ]
          },
          now,
          %{}
        )

      s2 = Store.commit!(s1, :importance, :set_tier, %{node_id: nid, tier: 2})

      s3 =
        Store.commit!(s2, :slot, :set_last_run, %{
          node_id: nid,
          frame_id: "f_#{id}",
          status: :failed,
          reason: reason,
          at: now
        })

      {s3, nid}
    end

    test "S-1 & S-2: 改树新建同类失败节点且无新外部事实 -> outer 只唤醒 1 次；注入外部事实（位姿/seq/heard）后才再唤醒 1 次" do
      test_pid = self()
      attempts = :counters.new(1, [:atomics])
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9640,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn :fact_stop, _ctx -> :carry_on end,
          outer_fn: fn store, reason, meta, ctx ->
            :counters.add(attempts, 1, 1)
            n = :counters.get(attempts, 1)
            send(test_pid, {:stuck_outer, n, reason, meta})

            # 模拟石砚风暴：关闭旧的卡住节点，换目标新建另一条同动词命令节点
            store1 =
              case meta do
                %{root: root_id} when is_binary(root_id) ->
                  {:ok, s, _} =
                    Accept.accept(
                      store,
                      :outer,
                      "close_plan_item",
                      %{"item" => root_id, "outcome" => "given_up", "note" => "retry elsewhere"},
                      ctx.now,
                      ctx.profile
                    )

                  s

                _ ->
                  store
              end

            {:ok, store2, _} =
              Accept.accept(
                store1,
                :outer,
                "add_command",
                %{
                  "what" => "Try another walk #{n}",
                  "why" => "replan",
                  "calls" => [
                    %{
                      "atom" => "move_to",
                      "args" => %{"x" => 13.0 + n * 0.5, "z" => 21.5, "tolerance" => 0.5}
                    }
                  ]
                },
                ctx.now,
                ctx.profile
              )

            {:ok, store2}
          end
        })

      state = Brain.MindCore.init(profile)
      # 先记一个 review 事实避免 cold_start 抢跑，直接种入已失败的命令节点
      store0 =
        Store.commit!(state.store, :decide, :append_fact, %{
          kind: :review,
          text: "initial review",
          at: now,
          data: %{"cause" => "cold_start"}
        })

      {store1, _nid1} = seed_failed_move_command(store0, "1", {12.5, 21.5}, "stuck", now)
      state = %{state | store: store1, now: now}

      obs = %{
        self: %{entity_id: 9640, scene_id: 1, position: {12.0485, 512.9101, 22.36}},
        world_seq: 152,
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 1. 首次卡住 -> 允许唤醒 outer #1
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:stuck_outer, 1, :stuck, _}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = done1, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(done1, state)

      # 同步评档并派出新节点命令 move_to
      assert_receive {:mind_core, _, {:tier, _, _}} = tier1, 1_000
      {cmds, state} = Brain.MindCore.handle_event(tier1, state)
      assert [%{id: cmd_id, verb: :move_to}] = cmds

      # 2. 新节点在相同坐标与相同 world_seq 上再次以 :stuck 失败 -> 不得再触发付费 outer（也不得滑落成 :plan_empty）
      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:outcome, %{id: cmd_id, verb: :move_to, status: :rejected, reason: :stuck, data: nil}},
          state
        )

      # Jev 判完 :outcome 事实后，连续收到观测也不得再次触发 outer
      if_jev =
        receive do
          {:mind_core, _, {:jev, _, _, _}} = msg -> msg
        after
          200 -> nil
        end

      state =
        if if_jev != nil do
          {_c, s} = Brain.MindCore.handle_event(if_jev, state)
          s
        else
          state
        end

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      refute_receive {:stuck_outer, 2, _, _}, 80
      assert :counters.get(attempts, 1) == 1

      # 3. 注入外部事实（world_seq 推进，代表世界几何发生变化）-> 恰好再唤醒 1 次
      obs_changed = %{obs | world_seq: 153}
      {_cmds, _state} = Brain.MindCore.handle_event({:observation, obs_changed}, state)
      assert_receive {:stuck_outer, 2, :stuck, _}, 1_000
      assert :counters.get(attempts, 1) == 2
    end

    test "S-3: 阻碍键被抑制期间，其他非受阻可执行动作（如 say）仍不经 outer 直接执行" do
      test_pid = self()
      attempts = :counters.new(1, [:atomics])
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9641,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn :fact_stop, _ctx -> :carry_on end,
          outer_fn: fn store, reason, _meta, ctx ->
            :counters.add(attempts, 1, 1)
            n = :counters.get(attempts, 1)
            send(test_pid, {:s3_outer, n, reason})

            # 不关闭旧卡住节点，额外新增一条 say 命令，验证即便旧卡住根被抑制，say 仍直接执行
            {:ok, store2, _} =
              Accept.accept(
                store,
                :outer,
                "add_command",
                %{
                  "what" => "Call for help",
                  "why" => "tell neighbor",
                  "calls" => [%{"atom" => "say", "args" => %{"text" => "I am stuck here!"}}]
                },
                ctx.now,
                ctx.profile
              )

            {:ok, store2}
          end
        })

      state = Brain.MindCore.init(profile)

      store0 =
        Store.commit!(state.store, :decide, :append_fact, %{
          kind: :review,
          text: "initial review",
          at: now,
          data: %{"cause" => "cold_start"}
        })

      {store1, _} = seed_failed_move_command(store0, "1", {12.5, 21.5}, "stuck", now)
      state = %{state | store: store1, now: now}

      obs = %{
        self: %{entity_id: 9641, scene_id: 1, position: {12.0485, 512.9101, 22.36}},
        world_seq: 152,
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:s3_outer, 1, :stuck}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = done1, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(done1, state)
      assert_receive {:mind_core, _, {:tier, _, _}} = tier1, 1_000
      {cmds, _state} = Brain.MindCore.handle_event(tier1, state)

      assert [%{verb: :say, text: "I am stuck here!"}] = cmds
      refute_receive {:s3_outer, 2, _}, 80
      assert :counters.get(attempts, 1) == 1
    end

    test "S-4: 新节点以不同的阻碍键（例如 place :occupied_by_body）失败 -> 允许再次唤醒 outer" do
      test_pid = self()
      attempts = :counters.new(1, [:atomics])
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9642,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn :fact_stop, _ctx -> :carry_on end,
          outer_fn: fn store, reason, meta, ctx ->
            :counters.add(attempts, 1, 1)
            n = :counters.get(attempts, 1)
            send(test_pid, {:s4_outer, n, reason})

            store1 =
              case meta do
                %{root: root_id} when is_binary(root_id) ->
                  {:ok, s, _} =
                    Accept.accept(
                      store,
                      :outer,
                      "close_plan_item",
                      %{"item" => root_id, "outcome" => "given_up", "note" => "try placing"},
                      ctx.now,
                      ctx.profile
                    )

                  s

                _ ->
                  store
              end

            {:ok, store2, _} =
              Accept.accept(
                store1,
                :outer,
                "add_command",
                %{
                  "what" => "Place block #{n}",
                  "why" => "different action",
                  "calls" => [
                    %{
                      "atom" => "place",
                      "args" => %{
                        "x" => 12,
                        "y" => 512,
                        "z" => 21,
                        "material" => 11,
                        "tool_id" => 1
                      }
                    }
                  ]
                },
                ctx.now,
                ctx.profile
              )

            {:ok, store2}
          end
        })

      state = Brain.MindCore.init(profile)

      store0 =
        Store.commit!(state.store, :decide, :append_fact, %{
          kind: :review,
          text: "initial review",
          at: now,
          data: %{"cause" => "cold_start"}
        })

      {store1, _} = seed_failed_move_command(store0, "1", {12.5, 21.5}, "stuck", now)
      state = %{state | store: store1, now: now}

      obs = %{
        self: %{entity_id: 9642, scene_id: 1, position: {12.0485, 512.9101, 22.36}},
        world_seq: 152,
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:s4_outer, 1, :stuck}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = done1, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(done1, state)
      assert_receive {:mind_core, _, {:tier, _, _}} = tier1, 1_000
      {cmds, state} = Brain.MindCore.handle_event(tier1, state)
      assert [%{id: cmd_id, verb: :place}] = cmds

      # 以不同阻碍键 (place + occupied_by_body) 失败 -> 必须允许唤醒 outer #2
      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:outcome,
           %{id: cmd_id, verb: :place, status: :rejected, reason: :occupied_by_body, data: nil}},
          state
        )

      if_jev =
        receive do
          {:mind_core, _, {:jev, _, _, _}} = msg -> msg
        after
          200 -> nil
        end

      state =
        if if_jev != nil do
          {_c, s} = Brain.MindCore.handle_event(if_jev, state)
          s
        else
          state
        end

      {_cmds, _state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:s4_outer, 2, :stuck}, 1_000
      assert :counters.get(attempts, 1) == 2
    end
  end

  # ---------------------------------------------------------------- 12. P1 #1 白天空档（转空边界 Jev + :idle_gap 表思考 + SpendBudget 闸门）

  describe "12. P1 #1 白天空档转空边界、每段最多问 1 次 Jev、主动停笔抑制与 SpendBudget 闸门" do
    defp seed_reviewed_future_schedule(store, now, sched_from_min) do
      morning_at = %{day: now.day, minute: max(now.minute - 60, 0)}

      store
      |> Store.commit!(:boot, :set_boot, %{
        scene_id: 1,
        known: "Terrace plaza at (19, 21).",
        roles: [
          %{
            id: "terrace_watch",
            title: "Terrace watchman",
            description: "Keep the village terrace perimeter and plaza safe."
          }
        ]
      })
      |> Store.commit!(:decide, :append_fact, %{
        kind: :review,
        text: "reviewed",
        at: morning_at,
        judged: true,
        data: %{"cause" => "cold_start", "day" => now.day}
      })
      |> Store.commit!(:accept, :add_node, %{
        id: "s2",
        kind: :schedule,
        what: "Morning patrol",
        why: "duty",
        for: "terrace_watch",
        window: %{day: now.day, from: morning_at.minute, to: now.minute},
        how: %{way: "stay_a_while"},
        created_at: morning_at
      })
      |> Store.commit!(:importance, :set_tier, %{node_id: "s2", tier: 3})
      |> Store.commit!(:slot, :set_last_run, %{
        node_id: "s2",
        frame_id: "f_s2",
        status: :completed,
        at: now
      })
      |> Store.commit!(:accept, :add_node, %{
        id: "s3",
        kind: :schedule,
        what: "Midday plaza inspection",
        why: "duty",
        for: "terrace_watch",
        window: %{day: now.day, from: sched_from_min, to: sched_from_min + 30},
        how: %{way: "stay_a_while"},
        created_at: morning_at
      })
      |> Store.commit!(:importance, :set_tier, %{node_id: "s3", tier: 3})
    end

    test "G-3: Jev 判 wait 抑制同一转空段（忽略的 world_event 不重问）；判 use_the_time 发 :idle_gap，主动停笔后抑制、新帧完成后再开新边界" do
      test_pid = self()
      now = %{day: 1, minute: 432}

      # 1) Jev 判 :wait -> 仅问 1 次，后续观测及被判 :carry_on 的附近人物事件不重问
      wait_asks = :counters.new(1, [:atomics])

      wait_profile =
        base_profile(%{
          cid: 9651,
          jev_fn: fn
            :idle_gap, ctx ->
              :counters.add(wait_asks, 1, 1)
              send(test_pid, {:wait_jev_idle_gap, ctx.gap.node_id, ctx.gap.gap_minutes})
              :wait

            :fact_stop, _ctx ->
              :carry_on
          end,
          outer_fn: fn store, reason, _meta, _ctx ->
            send(test_pid, {:unexpected_outer, reason})
            {:ok, store}
          end
        })

      state = Brain.MindCore.init(wait_profile)
      state = %{state | store: seed_reviewed_future_schedule(state.store, now, 720), now: now}

      obs0 = %{
        self: %{entity_id: 9651, scene_id: 1, position: {13.0, 513.0, 17.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 432}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs0}, state)
      assert_receive {:wait_jev_idle_gap, "s3", 288}, 1_000
      assert_receive {:mind_core, _, {:jev, :idle_gap, _, _}} = j_wait, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(j_wait, state)
      assert Brain.MindCore.observe(state).idle_gap_suppressed? == true
      refute_receive {:unexpected_outer, _}, 100

      # 再喂观测与路人玩家进入（:world_event -> :carry_on），同一转空段不得重问 idle_gap
      obs1 = %{
        obs0
        | entities: [
            %{
              entity_id: 9999,
              entity_epoch: 1,
              kind: :player,
              name: "路人",
              position: {15.0, 513.0, 17.0}
            }
          ],
          world_time: %{day: 1, minute_of_day: 440}
      }

      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs1}, state)
      assert_receive {:mind_core, _, {:jev, :fact_stop, _, _}} = j_fact, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(j_fact, state)

      {_cmds, _state} =
        Brain.MindCore.handle_event(
          {:observation, %{obs1 | world_time: %{day: 1, minute_of_day: 450}}},
          state
        )

      assert :counters.get(wait_asks, 1) == 1

      # 2) Jev 判 :use_the_time -> 发 :idle_gap 表思考；首次加一条 command 执行完毕后开启新边界，第二次主动停笔则抑制
      idle_asks = :counters.new(1, [:atomics])
      outer_calls = :counters.new(1, [:atomics])

      use_profile =
        base_profile(%{
          cid: 9652,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn
            :idle_gap, ctx ->
              :counters.add(idle_asks, 1, 1)

              send(
                test_pid,
                {:use_jev_idle_gap, :counters.get(idle_asks, 1), ctx.gap.gap_minutes}
              )

              :use_the_time

            :fact_stop, _ctx ->
              :carry_on
          end,
          outer_fn: fn store, reason, meta, ctx ->
            :counters.add(outer_calls, 1, 1)
            n = :counters.get(outer_calls, 1)
            send(test_pid, {:use_outer, n, reason, meta})

            if n == 1 do
              {:ok, s1, _} =
                Accept.accept(
                  store,
                  :outer,
                  "add_command",
                  %{
                    "what" => "Quick balance check during morning gap",
                    "why" => "use open morning time",
                    "for" => "terrace_watch",
                    "calls" => [%{"atom" => "query_balances", "args" => %{}}]
                  },
                  ctx.now,
                  ctx.profile
                )

              {:ok, s1}
            else
              # 第二次主动停笔不新增任务 -> 抑制
              {:ok, store}
            end
          end
        })

      state2 = Brain.MindCore.init(use_profile)
      state2 = %{state2 | store: seed_reviewed_future_schedule(state2.store, now, 720), now: now}
      obs2 = %{obs0 | self: %{entity_id: 9652, scene_id: 1, position: {13.0, 513.0, 17.0}}}

      {_cmds, state2} = Brain.MindCore.handle_event({:observation, obs2}, state2)
      assert_receive {:use_jev_idle_gap, 1, 288}, 1_000
      assert_receive {:mind_core, _, {:jev, :idle_gap, _, _}} = j_use1, 1_000
      {_cmds, state2} = Brain.MindCore.handle_event(j_use1, state2)

      assert_receive {:use_outer, 1, :idle_gap, %{node_id: "s3"}}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = od1, 1_000
      {_cmds, state2} = Brain.MindCore.handle_event(od1, state2)

      assert_receive {:mind_core, _, {:tier, _, _}} = t1, 1_000
      {cmds, state2} = Brain.MindCore.handle_event(t1, state2)
      assert [%{id: cmd_id, verb: :query_balances}] = cmds

      # 命令执行完毕 -> last_run 变更开启第二个转空边界 -> 再次问 Jev 1 次
      {_cmds, state2} =
        Brain.MindCore.handle_event(
          {:outcome, %{id: cmd_id, verb: :query_balances, status: :done, data: %{balances: []}}},
          state2
        )

      assert_receive {:use_jev_idle_gap, 2, 288}, 1_000
      assert_receive {:mind_core, _, {:jev, :idle_gap, _, _}} = j_use2, 1_000
      {_cmds, state2} = Brain.MindCore.handle_event(j_use2, state2)
      assert_receive {:use_outer, 2, :idle_gap, _}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = od2, 1_000
      {_cmds, state2} = Brain.MindCore.handle_event(od2, state2)

      assert Brain.MindCore.observe(state2).idle_gap_suppressed? == true

      {_cmds, _state2} =
        Brain.MindCore.handle_event(
          {:observation, %{obs2 | world_time: %{day: 1, minute_of_day: 460}}},
          state2
        )

      refute_receive {:use_jev_idle_gap, 3, _}, 100
      refute_receive {:use_outer, 3, _, _}, 100
    end

    test "G-4: SpendBudget 暂停时拦截 :idle_gap（0 次 Jev、0 次 outer）；真实 TypeSafe :answers 路径发出对称选项并触发 :idle_gap" do
      test_pid = self()
      now = %{day: 1, minute: 432}

      obs = %{
        self: %{entity_id: 9653, scene_id: 1, position: {13.0, 513.0, 17.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 432}
      }

      # 1) SpendBudget 暂停 -> 零 Jev、零 outer 并进入账单退避
      paused_profile =
        base_profile(%{
          cid: 9653,
          check_spend: true,
          spend_fn: fn -> {:paused, :daily_limit} end,
          jev_fn: fn kind, _ctx ->
            send(test_pid, {:paused_unexpected_jev, kind})
            :use_the_time
          end,
          outer_fn: fn store, reason, _meta, _ctx ->
            send(test_pid, {:paused_unexpected_outer, reason})
            {:ok, store}
          end
        })

      p_state = Brain.MindCore.init(paused_profile)

      p_state = %{
        p_state
        | store: seed_reviewed_future_schedule(p_state.store, now, 720),
          now: now
      }

      {_cmds, p_state} = Brain.MindCore.handle_event({:observation, obs}, p_state)
      refute_receive {:paused_unexpected_jev, _}, 100
      refute_receive {:paused_unexpected_outer, _}, 100
      assert Brain.MindCore.observe(p_state).outer_backoff_ms > 0

      # 2) 真实 Jev TypeSafe :answers 路径（无 jev_fn 替身）
      real_profile =
        base_profile(%{
          cid: 9654,
          jev: %{
            url: "https://jev.test/answers",
            key: NpcServer.Secret.wrap("k"),
            model: "jev-test"
          },
          request: fn _endpoint, payload ->
            send(test_pid, {:real_jev_payload, payload})

            {:ok,
             %{
               "answers" => %{
                 "activity" => %{"choice" => "use_the_time", "confidence" => 0.94}
               }
             }}
          end,
          outer_fn: fn store, reason, meta, _ctx ->
            send(test_pid, {:real_outer_triggered, reason, meta})
            {:ok, store}
          end
        })

      r_state = Brain.MindCore.init(real_profile)

      r_state = %{
        r_state
        | store: seed_reviewed_future_schedule(r_state.store, now, 720),
          now: now
      }

      {_cmds, r_state} =
        Brain.MindCore.handle_event(
          {:observation,
           %{obs | self: %{entity_id: 9654, scene_id: 1, position: {13.0, 513.0, 17.0}}}},
          r_state
        )

      assert_receive {:real_jev_payload, payload}, 1_000
      criteria = payload.questions.activity.criteria
      assert Map.has_key?(criteria, "wait")
      assert Map.has_key?(criteria, "use_the_time")
      assert payload.state =~ "# My duties & ongoing concerns"
      assert payload.state =~ "[s3]"
      assert payload.state =~ "288 minutes from now"

      assert_receive {:mind_core, _, {:jev, :idle_gap, _, _}} = j_real, 1_000
      {_cmds, _r_state} = Brain.MindCore.handle_event(j_real, r_state)
      assert_receive {:real_outer_triggered, :idle_gap, %{node_id: "s3", gap_minutes: 288}}, 1_000
    end

    test "D-3: Brain.MindCore 运行 daydream_or_rest 唤醒 :daydream 里思考并沉淀 understanding，无新事实时二次发呆不重跑里思考" do
      test_pid = self()
      inner_calls = :counters.new(1, [:atomics])
      now = %{day: 1, minute: 432}

      profile =
        base_profile(%{
          cid: 9655,
          tier_fn: fn _root, _ctx -> 1 end,
          jev_fn: fn
            :idle_gap, _ctx -> :wait
            :fact_stop, _ctx -> :carry_on
          end,
          inner_fn: fn store, reason, ctx ->
            :counters.add(inner_calls, 1, 1)
            send(test_pid, {:daydream_inner_called, reason})

            {:ok, s1, _} =
              Accept.accept(
                store,
                :inner,
                "write_understanding",
                %{"text" => "Quiet morning break made me want to inspect the north slope."},
                ctx.now,
                ctx.profile
              )

            {:ok, s1}
          end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state = Brain.MindCore.init(profile)
      store0 = seed_reviewed_future_schedule(state.store, now, 720)

      {:ok, store1, %{id: t1}} =
        Accept.accept(
          store0,
          :outer,
          "add_plan_item",
          %{
            "what" => "Short cozy break by the plaza",
            "why" => "daydream",
            "for" => "terrace_watch",
            "how" => %{"way" => "daydream_or_rest"},
            "bindings" => [
              %{"param" => "x", "value" => 19.0},
              %{"param" => "z", "value" => 21.0},
              %{"param" => "seconds", "value" => 300}
            ],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          now,
          profile
        )

      store1 = Store.commit!(store1, :importance, :set_tier, %{node_id: t1, tier: 1})
      state = %{state | store: store1, now: now}

      obs = %{
        self: %{entity_id: 9655, scene_id: 1, position: {19.0, 513.0, 21.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 432}
      }

      # 1. 启动短发呆 -> 发出 travel 技能并顺带触发 :daydream 里思考
      {cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)

      assert [%{id: travel_id, verb: :skill, skill: :travel, args: %{"x" => 19.0, "z" => 21.0}}] =
               cmds

      assert_receive {:daydream_inner_called, :daydream}, 1_000
      assert_receive {:mind_core, _, {:inner_done, _}} = inner_done, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(inner_done, state)

      assert state.store.understanding =~ "inspect the north slope"
      assert state.store.inner_cursor == state.store.seq.fact
      assert :counters.get(inner_calls, 1) == 1

      # 2. 完整走完第 1 个发呆帧（travel 完成 -> wait_seconds 定时器到期结束，仅产出 daydream 自身完成事实），
      #    再启动第 2 个发呆帧（期间无任何新外部事实）-> 正常启动第 2 帧但不重复触发里思考
      {[], state} =
        Brain.MindCore.handle_event(
          {:outcome, %{id: travel_id, verb: :skill, skill: :travel, status: :done, data: %{}}},
          state
        )

      assert state.wait_timer_token != nil
      fid1 = state.executor.frame_id

      {[], state} =
        Brain.MindCore.handle_event(
          {:mind_core_timer, {:wait, fid1, state.wait_timer_token}},
          state
        )

      assert state.executor == nil

      {:ok, store2, %{id: t2}} =
        Accept.accept(
          state.store,
          :outer,
          "add_plan_item",
          %{
            "what" => "Second short break",
            "why" => "still resting",
            "for" => "terrace_watch",
            "how" => %{"way" => "daydream_or_rest"},
            "bindings" => [
              %{"param" => "x", "value" => 19.0},
              %{"param" => "z", "value" => 21.0},
              %{"param" => "seconds", "value" => 180}
            ],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          now,
          profile
        )

      store2 = Store.commit!(store2, :importance, :set_tier, %{node_id: t2, tier: 1})

      state = %{state | store: store2}
      {cmds2, state2} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert [%{verb: :skill, skill: :travel}] = cmds2
      assert state2.executor.node_id == t2
      refute_receive {:daydream_inner_called, _}, 150
      assert :counters.get(inner_calls, 1) == 1
    end
  end

  describe "13. no_way 占位阻塞端到端收口与开局初始 concerns 注册闭环" do
    test "NW-3: 孤立 no_way 叶子仅唤醒 1 次 :stuck（主动停笔/关旧建新同类均不死循环），补可执行子目标后立刻执行" do
      test_pid = self()
      now = %{day: 1, minute: 450}

      obs = %{
        self: %{entity_id: 9661, scene_id: 1, position: {25.5, 513.0, 21.5}},
        world_seq: 10,
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 450}
      }

      # 1) 孤立 no_way 叶子：表思考主动停笔不改树 -> 只唤醒 1 次 :stuck，且退避到期后既不重问 :stuck 也不滑落 :plan_empty
      silent_calls = :counters.new(1, [:atomics])

      silent_profile =
        base_profile(%{
          cid: 9661,
          outer_retry_base_ms: 5,
          outer_fn: fn store, reason, meta, _ctx ->
            :counters.add(silent_calls, 1, 1)
            send(test_pid, {:silent_outer, :counters.get(silent_calls, 1), reason, meta})
            {:ok, store}
          end
        })

      s1 = Brain.MindCore.init(silent_profile)

      store1 =
        s1.store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "reviewed",
          at: %{day: 1, minute: 369},
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t1",
          kind: :todo,
          what: "Placeholder without way",
          why: "test",
          how: nil,
          created_at: now
        })

      s1 = %{s1 | store: store1, now: now}
      {_cmds, s1} = Brain.MindCore.handle_event({:observation, obs}, s1)

      assert_receive {:silent_outer, 1, :stuck, %{root: "t1", triggers: [%{state: :no_way}]}},
                     1_000

      assert_receive {:mind_core, _, {:outer_done, _}} = done1, 1_000
      {_cmds, s1} = Brain.MindCore.handle_event(done1, s1)
      assert Brain.MindCore.observe(s1).plan_empty_suppressed? == true

      # 退避定时器到期后再喂观测，不得发起第二次 outer（0 次重复 :stuck，0 次冗余 :plan_empty）
      assert_receive {:mind_core_timer, {:outer_retry, _}} = retry_msg, 500
      {_cmds, s1} = Brain.MindCore.handle_event(retry_msg, s1)
      {_cmds, _s1} = Brain.MindCore.handle_event({:observation, obs}, s1)
      refute_receive {:silent_outer, 2, _, _}, 100
      assert :counters.get(silent_calls, 1) == 1

      # 2) 关旧建新另一条同样无 how 的 no_way todo（无外部进展）-> 2c 阻碍键直接拦截，绝不死循环
      churn_calls = :counters.new(1, [:atomics])

      churn_profile =
        base_profile(%{
          cid: 9662,
          outer_fn: fn store, reason, meta, ctx ->
            :counters.add(churn_calls, 1, 1)
            send(test_pid, {:churn_outer, :counters.get(churn_calls, 1), reason})

            {:ok, closed_s, _} =
              Accept.accept(
                store,
                :outer,
                "close_plan_item",
                %{"item" => meta.root, "outcome" => "given_up", "note" => "replace"},
                ctx.now,
                ctx.profile
              )

            {:ok, next_s, _} =
              Accept.accept(
                closed_s,
                :outer,
                "add_plan_item",
                %{
                  "what" => "Another no_way placeholder",
                  "why" => "still forgot how",
                  "how" => nil,
                  "bindings" => [],
                  "window" => nil,
                  "not_before" => nil,
                  "parent" => nil,
                  "after" => []
                },
                ctx.now,
                ctx.profile
              )

            {:ok, next_s}
          end
        })

      s2 = Brain.MindCore.init(churn_profile)
      s2 = %{s2 | store: store1, now: now}
      obs2 = %{obs | self: %{entity_id: 9662, scene_id: 1, position: {25.5, 513.0, 21.5}}}
      {_cmds, s2} = Brain.MindCore.handle_event({:observation, obs2}, s2)
      assert_receive {:churn_outer, 1, :stuck}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = done2, 1_000
      {_cmds, s2} = Brain.MindCore.handle_event(done2, s2)
      {_cmds, _s2} = Brain.MindCore.handle_event({:observation, obs2}, s2)
      refute_receive {:churn_outer, 2, _}, 100
      assert :counters.get(churn_calls, 1) == 1

      # 3) 正向闭环：表思考为进入窗口的 s1(no_way) 补上可执行子目标后，立刻评档并派出 Body 命令
      fix_profile =
        base_profile(%{
          cid: 9663,
          tier_fn: fn _root, _ctx -> 3 end,
          outer_fn: fn store, :stuck, %{root: "s1"}, ctx ->
            {:ok, next_s, _} =
              Accept.accept(
                store,
                :outer,
                "add_plan_item",
                %{
                  "what" => "Walk to plaza to greet neighbors",
                  "why" => "make s1 executable",
                  "how" => %{"way" => "move_to"},
                  "bindings" => [
                    %{"param" => "x", "value" => 19.0},
                    %{"param" => "z", "value" => 21.0},
                    %{"param" => "y", "value" => nil}
                  ],
                  "window" => nil,
                  "not_before" => nil,
                  "parent" => "s1",
                  "after" => []
                },
                ctx.now,
                ctx.profile
              )

            {:ok, next_s}
          end
        })

      s3 = Brain.MindCore.init(fix_profile)

      store3 =
        s3.store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "reviewed",
          at: %{day: 1, minute: 369},
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Look in on neighbors",
          why: "watch",
          how: nil,
          window: %{day: 1, from: 450, to: 540},
          created_at: %{day: 1, minute: 369}
        })

      s3 = %{s3 | store: store3, now: now}
      obs3 = %{obs | self: %{entity_id: 9663, scene_id: 1, position: {25.5, 513.0, 21.5}}}
      {_cmds, s3} = Brain.MindCore.handle_event({:observation, obs3}, s3)
      assert_receive {:mind_core, _, {:outer_done, _}} = done3, 1_000
      {_cmds, s3} = Brain.MindCore.handle_event(done3, s3)
      assert_receive {:mind_core, _, {:tier, "s1", 3}} = tier3, 1_000
      {cmds, _s3} = Brain.MindCore.handle_event(tier3, s3)
      assert [%{verb: :move_to, position: {19.0, 21.0}}] = cmds
    end

    test "IC-2: Registry 校验并注入初始 concerns -> fresh_store 写入 Store.concerns -> 渲染/派生 last_acted/自由更新与冷重启保持" do
      env = %{
        "TYPESAFE_API_URL" => "http://127.0.0.1:9/jev",
        "TYPESAFE_API_KEY" => "test-key",
        "TYPESAFE_MODEL" => "jev-test",
        "NPC_MIND_CORE_URL" => "http://127.0.0.1:9/chat/completions",
        "NPC_MIND_CORE_KEY" => "test-key",
        "NPC_MIND_CORE_MODEL" => "deepseek-flash"
      }

      previous = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)
      for {k, v} <- env, do: System.put_env(k, v)

      try do
        lintiao_params = %{
          "who" => "林眺 (Lin Tiao), terrace watchman",
          "persona" => %{
            "traits" => %{"responsible" => 9, "orderly" => 8},
            "personal" => "Terrace watchman who keeps a steady rhythm."
          },
          "tools" => %{"1" => "Pickaxe"},
          "roles" => [
            %{
              "id" => "terrace_watch",
              "title" => "Terrace watchman",
              "description" => "Keep the terrace perimeter and east path safe."
            }
          ],
          "concerns" => [
            %{
              "id" => "east_path_markers",
              "title" => "Stack small stone trail markers along the east path",
              "phase" => "Off-duty pastime: gather stone and place cairns at bends.",
              "status" => "active"
            },
            %{
              "title" => "Explore north slope and unwind at the plaza",
              "note" => "Off-duty strolls and short plaza breaks."
            }
          ]
        }

        # 边界拒绝：含执行字段、与 roles 重 id、同列表重 id、超上限
        assert_raise ArgumentError, fn ->
          NpcServer.Registry.brain(
            "mind_core",
            Map.put(lintiao_params, "concerns", [
              %{"title" => "Illegal", "how" => %{"way" => "travel"}}
            ])
          )
        end

        assert_raise ArgumentError, fn ->
          NpcServer.Registry.brain(
            "mind_core",
            Map.put(lintiao_params, "concerns", [
              %{"id" => "terrace_watch", "title" => "Conflict with boot role"}
            ])
          )
        end

        assert_raise ArgumentError, fn ->
          NpcServer.Registry.brain(
            "mind_core",
            Map.put(lintiao_params, "concerns", [
              %{"id" => "dup_c", "title" => "A"},
              %{"id" => "dup_c", "title" => "B"}
            ])
          )
        end

        assert_raise ArgumentError, fn ->
          too_many = for i <- 1..9, do: %{"title" => "Concern #{i}"}
          NpcServer.Registry.brain("mind_core", Map.put(lintiao_params, "concerns", too_many))
        end

        # 合法解析并经 Brain.MindCore.init/1 写入 Store.concerns
        {Brain.MindCore, parsed_profile} = NpcServer.Registry.brain("mind_core", lintiao_params)
        assert length(parsed_profile.concerns) == 2

        mem_agent = start_supervised!({Agent, fn -> %{} end})
        now = %{day: 1, minute: 480}

        state =
          parsed_profile
          |> Map.merge(%{
            cid: 9668,
            memory_store: mem_agent,
            outer_fn: fn store, _reason, _meta, ctx ->
              # 1) NPC 可把计划项挂在初始 concern 上
              {:ok, s1, %{id: _cmd_id}} =
                Accept.accept(
                  store,
                  :outer,
                  "add_command",
                  %{
                    "what" => "Check east path bend",
                    "why" => "plan marker",
                    "for" => "east_path_markers",
                    "calls" => [%{"atom" => "stop", "args" => %{}}]
                  },
                  ctx.now,
                  ctx.profile
                )

              # 2) NPC 可自由 update_concern（含 resolved）并新增新 concern
              {:ok, s2, _} =
                Accept.accept(
                  s1,
                  :outer,
                  "update_concern",
                  %{
                    "id" => "east_path_markers",
                    "status" => "resolved",
                    "note" => "Placed all three cairns."
                  },
                  ctx.now,
                  ctx.profile
                )

              {:ok, s3, %{id: _new_id}} =
                Accept.accept(
                  s2,
                  :outer,
                  "add_concern",
                  %{"title" => "Help Shi Yan inspect bench", "note" => "Promised today"},
                  ctx.now,
                  ctx.profile
                )

              {:ok, s3}
            end
          })
          |> Brain.MindCore.init()

        assert Map.has_key?(state.store.concerns, "east_path_markers")
        assert Map.has_key?(state.store.concerns, "k1")
        assert Brain.MindCore.observe(state).store.roles == 1
        assert Brain.MindCore.observe(state).store.concerns == 2

        # 渲染视图含初始 concerns，且支持纯派生 last acted on
        rendered_before = Render.mind(state.store, %{cid: 9668}, now, profile: parsed_profile)
        assert rendered_before =~ "[duty: terrace_watch]"
        assert rendered_before =~ "[concern: east_path_markers, active]"
        assert rendered_before =~ "last acted on: never"

        # 绑定节点运行完成后无需新栏即派生 last acted on
        {:ok, s_for, %{id: tid}} =
          Accept.accept(
            state.store,
            :outer,
            "add_command",
            %{
              "what" => "Place east stone marker",
              "why" => "hobby",
              "for" => "east_path_markers",
              "calls" => [%{"atom" => "stop", "args" => %{}}]
            },
            now,
            parsed_profile
          )

        s_ran =
          Store.commit!(s_for, :slot, :set_last_run, %{
            node_id: tid,
            frame_id: "f_m1",
            status: :completed,
            reason: nil,
            at: now
          })

        rendered_after = Render.mind(s_ran, %{cid: 9668}, now, profile: parsed_profile)

        assert rendered_after =~
                 "last acted on: Day 1 08:00 (completed: \"Place east stone marker\")"

        # 触发运行期表思考：NPC 把初始 east_path_markers 标为 resolved 并新增 k2
        obs = %{
          self: %{entity_id: 9668, scene_id: 1, position: {25.5, 513.0, 21.5}},
          entities: [],
          balances: [],
          world_time: %{day: 1, minute_of_day: 480}
        }

        {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
        assert_receive {:mind_core, _, {:outer_done, _}} = done_msg, 1_000
        {_cmds, state} = Brain.MindCore.handle_event(done_msg, state)

        assert state.store.concerns["east_path_markers"].status == :resolved
        assert Map.has_key?(state.store.concerns, "k2")
        assert Brain.MindCore.observe(state).store.concerns == 2

        # 冷重启从持久化恢复：保留 NPC 运行期修改，绝不把已 resolved 的初始 concern 复活成 active
        restarted =
          Brain.MindCore.init(Map.merge(parsed_profile, %{cid: 9668, memory_store: mem_agent}))

        assert restarted.store.concerns["east_path_markers"].status == :resolved
        assert Map.has_key?(restarted.store.concerns, "k2")
      after
        for {k, old} <- previous do
          if old, do: System.put_env(k, old), else: System.delete_env(k)
        end
      end
    end

    test "SB-2: 多根 slot_open 并发运行帧回归不触发 :slot_busy，且冷重启还原遗留 :running 帧与 awaiting_thought 自愈不循环崩溃" do
      now = %{day: 1, minute: 480}
      {:ok, mem_agent} = Agent.start_link(fn -> %{} end)

      obs = %{
        self: %{entity_id: 9701, scene_id: 1, position: {25.5, 513.0, 21.5}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 480}
      }

      # 场景 A：精确复现林眺崩溃链——f1 等待 slot_open 期间，同档根 f2 启动并处于 :running；
      # slot_open 填完 f1 槽位结束时，绝不抛出 Store commit failed: {:slot_busy, "f2"}。
      store_a =
        Brain.MindCore.init(%{cid: 9701, who: "林眺", skills: ["travel"]}).store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "cold start reviewed",
          at: now,
          judged: true,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_slot",
          kind: :todo,
          what: "Wait at plaza after slot_open",
          why: "hobby",
          how: %{way: "stay_a_while"},
          created_at: now
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t_patrol",
          kind: :command,
          what: "Active patrol step",
          why: "duty",
          how: nil,
          calls: [%{"atom" => "move_to", "args" => %{"x" => 19.0, "z" => 21.0}}],
          created_at: now
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_slot", tier: 2})
        |> Store.commit!(:importance, :set_tier, %{node_id: "t_patrol", tier: 2})
        |> Store.commit!(:decide, :open_frame, %{
          id: "f1",
          node: "t_slot",
          way: "stay_a_while",
          way_version: 1,
          params: ["place", "seconds"],
          bound: %{"place" => %{"x" => 19.0, "z" => 21.0}},
          started_at: now
        })
        |> Store.commit!(:decide, :await_thought_on_frame, %{
          frame_id: "f1",
          slot: "seconds",
          pending_slot: %{
            "slot" => "seconds",
            "sem" => "duration",
            "listed" => [%{"key" => "v1", "text" => "120s", "args" => %{"seconds" => 120}}],
            "total" => 1
          }
        })
        |> Store.commit!(:decide, :set_awaiting_thought, %{
          reason: :slot_open,
          root: "t_slot",
          frame_id: "f1",
          requested_at: now
        })

      profile_a =
        base_profile(%{
          cid: 9701,
          who: "林眺",
          memory_store: mem_agent,
          jev_fn: fn :fact_stop, _ -> :carry_on end,
          outer_fn: fn s, :slot_open, _meta, _ctx ->
            {:ok, s_filled, _} =
              Accept.accept(
                s,
                :outer,
                "fill_slot",
                %{
                  "item" => "t_slot",
                  "slot" => "seconds",
                  "pick" => "v1"
                },
                now,
                %{}
              )

            {:ok, s_filled, %{rounds: 1, accepted: 1, rejected: 0, max_rounds_reached: false}}
          end
        })

      # 模拟 f1 挂起等待 slot_open 时先泵动 t_patrol 运行（f2 进入 :running），同时触发 outer 补槽回包
      state_a = Brain.MindCore.init(profile_a)
      state_a = %{state_a | store: store_a, persisted_version: -1}
      {cmds_patrol, state_a} = Brain.MindCore.handle_event({:observation, obs}, state_a)
      assert [%{verb: :move_to, position: {19.0, 21.0}}] = cmds_patrol
      running_fid = Brain.MindCore.observe(state_a).active_frame.id
      assert running_fid == "f2"

      # 模拟 slot_open 表思考返回：已补全 f1 最后一槽并将 f1 从 :suspended_for_thinking 恢复为 :binding
      {:ok, updated_f1, _} =
        Accept.accept(
          store_a,
          :outer,
          "fill_slot",
          %{
            "item" => "t_slot",
            "slot" => "seconds",
            "pick" => "v1"
          },
          now,
          profile_a
        )

      tag = make_ref()

      state_a = %{
        state_a
        | workers: %{
            state_a.workers
            | outer: %{
                pid: self(),
                ref: make_ref(),
                tag: tag,
                reason: :slot_open,
                snapshot: store_a,
                blocking_key: nil
              }
          }
      }

      outer_done =
        {:mind_core, tag,
         {:outer_done,
          {:ok, updated_f1, %{rounds: 1, accepted: 1, rejected: 0, max_rounds_reached: false}}}}

      # 关键断言：不得抛出 {:slot_busy, "f2"}；f2 继续安稳执行
      {cmds_after_outer, state_a} = Brain.MindCore.handle_event(outer_done, state_a)
      assert cmds_after_outer == []
      assert Brain.MindCore.observe(state_a).active_frame.id == "f2"
      assert Store.frame_state(state_a.store, "f1") == :binding

      # f2 完成后，经过 :outcome 事实判停，f1 立即自然接管执行槽（发 travel 技能）
      cmd_id = state_a.active_cmd.id

      {cmds_f1, state_a} =
        Brain.MindCore.handle_event({:outcome, %{id: cmd_id, status: :done, data: %{}}}, state_a)

      {cmds_f1, state_a} =
        if cmds_f1 == [] do
          assert_receive {:mind_core, _, {:jev, :fact_stop, _, :carry_on}} = jev_msg, 1_000
          Brain.MindCore.handle_event(jev_msg, state_a)
        else
          {cmds_f1, state_a}
        end

      assert [%{verb: :skill, skill: :travel}] = cmds_f1
      assert Brain.MindCore.observe(state_a).active_frame.id == "f1"

      # 场景 B：精确复现持久化“砖化态”——PG 中存有遗留 :running 帧 f2、已绑满的 :binding 帧 f1、
      # 以及遗留的 awaiting_thought；冷重启 init/1 + observation 必须在加载边界自愈，绝不循环崩溃。
      bricked_store =
        store_a
        |> Store.commit!(:accept, :put_slot_answer, %{
          frame_id: "f1",
          slot: "seconds",
          mode: :values,
          pick: nil,
          value: %{"seconds" => 120},
          at: now
        })
        |> Store.commit!(:decide, :resume_frame_binding, %{frame_id: "f1"})
        |> Store.commit!(:decide, :bind_slot, %{
          frame_id: "f1",
          slot: "seconds",
          value: %{"seconds" => 120}
        })
        |> Store.commit!(:decide, :open_frame, %{
          id: "f2",
          node: "t_patrol",
          way: "one_time_command",
          way_version: 0,
          params: [],
          bound: %{},
          started_at: now
        })
        |> Store.commit!(:slot, :run_frame, %{frame_id: "f2", step: 0, updated_at: now})

      Agent.update(mem_agent, &Map.put(&1, 9701, Store.to_map(bricked_store)))

      restarted = Brain.MindCore.init(profile_a)
      assert Store.active_frame(restarted.store) == nil
      assert Store.frame_state(restarted.store, "f2") == :suspended
      assert restarted.store.awaiting_thought == nil

      # 收到首帧 observation 正常启动执行，绝不抛出 {:slot_busy, "f2"}
      {cmds_reboot, restarted_after} = Brain.MindCore.handle_event({:observation, obs}, restarted)
      assert [%{verb: verb}] = cmds_reboot
      assert verb in [:move_to, :skill]
      assert Brain.MindCore.observe(restarted_after).active_frame != nil
    end

    test "SG-1: 2c 阻碍键按 collision_revision 立即解封，无外部事件时也在游戏时间 TTL 到期后自动解封且 observe 诚实报告 stuck_suppressed?" do
      test_pid = self()
      outer_calls = :counters.new(1, [:atomics])
      now = %{day: 2, minute: 420}

      profile =
        base_profile(%{
          cid: 9702,
          stuck_gate_ttl_minutes: 90,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn _kind, _ctx -> :carry_on end,
          outer_fn: fn store, reason, _meta, _ctx ->
            :counters.add(outer_calls, 1, 1)
            send(test_pid, {:sg1_outer, :counters.get(outer_calls, 1), reason})
            {:ok, store}
          end
        })

      # 构造已回顾完毕且存在 1 条失败根（no_path）的 Store
      store0 =
        Store.new(experiences: G0.experiences())
        |> Store.commit!(:boot, :set_boot, %{
          known: "Village terrace.",
          designs: [],
          needs: %{},
          scene_id: "1",
          regions: [],
          roles: []
        })
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Morning review.",
          at: %{day: 2, minute: 360},
          data: %{"cause" => "woke_up", "day" => 2}
        })

      {store1, _nid1} = seed_failed_move_command(store0, "1", {19.0, 21.0}, "no_path", now)
      state = %{Brain.MindCore.init(profile) | store: store1, now: now, loaded?: true}

      obs_rev10 = %{
        world_time: %{day: 2, minute_of_day: 420},
        collision_revision: 10,
        world_seq: 100,
        self: %{entity_id: 9702, scene_id: 1, position: {27.1, 514.9, 20.8}},
        entities: [],
        balances: []
      }

      # 第 1 次 :stuck 唤醒 outer（主动停笔无进展）-> 记录 stuck_blocked_keys（含 collision_revision=10）
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs_rev10}, state)
      assert_receive {:sg1_outer, 1, :stuck}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = od1, 1_000
      {_cmds, state} = Brain.MindCore.handle_event(od1, state)

      # 同位置、同 collision_revision 下新失败根命中同一阻碍键 -> 抑制空转且 observe 诚实报告 stuck_suppressed?: true
      {store2, _nid2} =
        seed_failed_move_command(state.store, "2", {19.0, 21.0}, "no_path", %{day: 2, minute: 425})

      state = %{state | store: store2, outer_backoff_until_ms: nil, plan_empty_settled_sig: nil}

      {_cmds, state} =
        Brain.MindCore.handle_event(
          {:observation, %{obs_rev10 | world_time: %{day: 2, minute_of_day: 430}}},
          state
        )

      refute_receive {:sg1_outer, 2, _}, 100
      obs_info = Brain.MindCore.observe(state)
      assert obs_info.stuck_blocked_keys == 1
      assert obs_info.stuck_suppressed? == true

      # 场景 A：游戏时间推进达到 TTL（+90m -> minute 510），即使零外部事件也必须自动解封并重新唤醒
      {_cmds, state_ttl} =
        Brain.MindCore.handle_event(
          {:observation, %{obs_rev10 | world_time: %{day: 2, minute_of_day: 510}}},
          state
        )

      assert Brain.MindCore.observe(state_ttl).stuck_blocked_keys == 0
      assert_receive {:sg1_outer, 2, :stuck}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = od2, 1_000
      {_cmds, _} = Brain.MindCore.handle_event(od2, state_ttl)

      # 场景 B：在 TTL 之前若局部碰撞几何 revision 变化（10 -> 11），立即解封（无需等 TTL）
      {_cmds, state_rev} =
        Brain.MindCore.handle_event(
          {:observation,
           %{obs_rev10 | world_time: %{day: 2, minute_of_day: 435}, collision_revision: 11}},
          state
        )

      assert Brain.MindCore.observe(state_rev).stuck_blocked_keys == 0
      assert_receive {:sg1_outer, 3, :stuck}, 1_000
    end

    test "MC-RACE-1: 并发 :inner 写入 understanding 与 way_judgments 后，在途旧快照的 :outer 结束不得覆盖归零" do
      now = %{day: 1, minute: 720}

      profile =
        base_profile(%{
          cid: 9703,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn _kind, _ctx -> :carry_on end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state0 = Brain.MindCore.init(profile)

      snapshot_before =
        state0.store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Initial review.",
          at: now,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:decide, :set_awaiting_thought, %{
          reason: :stop_and_think,
          root: nil,
          frame_id: nil,
          requested_at: now
        })

      # 模拟 :inner 并发先行完成，写入 understanding 与 way_judgments
      inner_updated =
        snapshot_before
        |> Store.commit!(:accept, :set_understanding, %{
          text: "I finished the workshop roof and noticed Lin Tiao's trail markers."
        })
        |> Store.commit!(:accept, :append_way_judgment, %{
          name: "daydream_or_rest",
          version: 1,
          verdict: :judged,
          note: "good breather",
          at: now
        })

      inner_tag = make_ref()
      outer_tag = make_ref()
      dummy_inner_pid = spawn(fn -> receive do: (:stop -> :ok) end)
      dummy_outer_pid = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(dummy_inner_pid, :stop)
        send(dummy_outer_pid, :stop)
      end)

      # 挂接两个并发在途 worker（:outer 持有空 understanding 的旧快照 snapshot_before）
      state1 = %{
        state0
        | store: snapshot_before,
          now: now,
          loaded?: true,
          workers: %{
            state0.workers
            | inner: %{
                pid: dummy_inner_pid,
                ref: make_ref(),
                tag: inner_tag,
                reason: :daydream,
                snapshot: snapshot_before
              },
              outer: %{
                pid: dummy_outer_pid,
                ref: make_ref(),
                tag: outer_tag,
                reason: :plan_empty,
                snapshot: snapshot_before,
                blocking_key: nil
              }
          }
      }

      # 1) :inner 先完成 -> live.understanding 与 way_judgments 已更新
      {_cmds, state2} =
        Brain.MindCore.handle_event(
          {:mind_core, inner_tag,
           {:inner_done, {:ok, inner_updated, %{rounds: 1, accepted: 2, rejected: 0}}}},
          state1
        )

      assert state2.store.understanding ==
               "I finished the workshop roof and noticed Lin Tiao's trail markers."

      assert Enum.any?(state2.store.way_judgments, &(&1.name == "daydream_or_rest"))

      # 2) 旧快照的 :outer 后完成（其 updated.understanding 仍为 ""），绝不能抹掉 live.understanding！
      outer_updated =
        Store.commit!(snapshot_before, :accept, :append_diary, %{
          at: now,
          text: "Checked plaza stones."
        })

      {_cmds, state3} =
        Brain.MindCore.handle_event(
          {:mind_core, outer_tag,
           {:outer_done,
            {:ok, outer_updated,
             %{rounds: 1, accepted: 1, rejected: 0, max_rounds_reached: false}}}},
          state2
        )

      assert state3.store.understanding ==
               "I finished the workshop roof and noticed Lin Tiao's trail markers."

      assert Enum.any?(state3.store.way_judgments, &(&1.name == "daydream_or_rest"))
      assert length(state3.store.diary) == 1
    end

    test "DLG-1: 边干边聊模型选择不调 say 工具仅输出纯文本时保持沉默，不把纯文本当发言说出口" do
      now = %{day: 1, minute: 480}

      request_stub = fn _endpoint, _body ->
        {:ok,
         %{
           "choices" => [
             %{
               "message" => %{
                 "role" => "assistant",
                 "content" => "No need to reply again, the greeting already wrapped up."
               },
               "finish_reason" => "stop"
             }
           ],
           "usage" => %{"prompt_tokens" => 50, "completion_tokens" => 12}
         }}
      end

      profile =
        base_profile(%{
          cid: 9704,
          outer_endpoint: %{url: "http://stub.local", key: "k", model: "deepseek-chat"},
          request: request_stub,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn :fact_stop, _ctx -> :answer_while_working end
        })

      store0 =
        Store.new(experiences: G0.experiences())
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace.",
          designs: [],
          needs: %{},
          scene_id: "1",
          regions: [],
          roles: []
        })
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Reviewed.",
          at: now,
          data: %{"cause" => "cold_start", "day" => 1}
        })

      state = %{Brain.MindCore.init(profile) | store: store0, now: now, loaded?: true}

      heard_event =
        {:heard,
         %{
           speaker_id: 9999,
           speaker_name: "林眺",
           conversation_id: 12345,
           turn: 4,
           text: "好嘞，那我这就去巡逻啦！"
         }}

      {_cmds, state} = Brain.MindCore.handle_event(heard_event, state)

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :answer_while_working}} = jev_msg,
                     1_000

      {_cmds, state} = Brain.MindCore.handle_event(jev_msg, state)

      assert_receive {:mind_core, _, {:dialogue_done, res}} = dlg_msg, 1_000
      assert res == :silent
      {cmds, _state} = Brain.MindCore.handle_event(dlg_msg, state)
      refute Enum.any?(cmds, &(&1.verb == :say))
    end

    test "P2-SUSP-1: 挂起帧在 Store 中被作废或结束后，finish_pump 自动回收 suspended_executors 防泄漏" do
      now = %{day: 1, minute: 480}

      profile =
        base_profile(%{
          cid: 9705,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn _kind, _ctx -> :carry_on end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      store0 =
        Store.new(experiences: G0.experiences())
        |> Store.commit!(:boot, :set_boot, %{
          known: "Terrace.",
          designs: [],
          needs: %{},
          scene_id: "1",
          regions: [],
          roles: []
        })
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Reviewed.",
          at: now,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t1",
          kind: :todo,
          what: "Pause",
          why: "test",
          how: %{way: "daydream_or_rest"},
          created_at: now
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t1", tier: 2})
        |> Store.commit!(:decide, :open_frame, %{
          id: "f1",
          node: "t1",
          way: "daydream_or_rest",
          way_version: 0,
          params: [],
          bound: %{},
          started_at: now
        })
        |> Store.commit!(:decide, :void_frame, %{frame_id: "f1", updated_at: now})

      state = %{
        Brain.MindCore.init(profile)
        | store: store0,
          now: now,
          loaded?: true,
          suspended_executors: %{"f1" => %{stale: true}}
      }

      obs = %{
        world_time: %{day: 1, minute_of_day: 481},
        self: %{entity_id: 9705, scene_id: 1, position: {14.0, 512.0, 17.0}},
        entities: [],
        balances: []
      }

      {_cmds, next_state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert next_state.suspended_executors == %{}
    end

    test "COMP-3: Brain.MindCore 在异步 worker 全部空闲且超阈值时自动压缩 Store 并持久化，有在途 outer 时不触发防快照竞态" do
      day1 = %{day: 1, minute: 480}
      day5 = %{day: 5, minute: 600}
      {:ok, mem_agent} = Agent.start_link(fn -> %{} end)

      profile =
        base_profile(%{
          cid: 9706,
          memory_store: mem_agent,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn _kind, _ctx -> :carry_on end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      store0 =
        Brain.MindCore.init(profile).store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "Day 5 reviewed.",
          at: day5,
          data: %{"cause" => "woke_up", "day" => 5}
        })

      # 构造 70 个 4 天前已完成的终态根（超过 64 节点触发阈值）
      store_big =
        Enum.reduce(1..70, store0, fn i, acc ->
          nid = "t_old_#{i}"

          acc
          |> Store.commit!(:accept, :add_node, %{
            id: nid,
            kind: :todo,
            what: "Old work #{i}",
            why: "test",
            how: %{way: "stay_a_while"},
            created_at: day1
          })
          |> Store.commit!(:importance, :set_tier, %{node_id: nid, tier: 2})
          |> Store.commit!(:slot, :set_last_run, %{
            node_id: nid,
            frame_id: "f_old_#{i}",
            status: :completed,
            reason: nil,
            at: day1
          })
        end)

      obs_day5 = %{
        world_time: %{day: 5, minute_of_day: 600},
        self: %{entity_id: 9706, scene_id: 1, position: {14.0, 512.0, 17.0}},
        entities: [],
        balances: []
      }

      dummy_pid = spawn(fn -> receive do: (:stop -> :ok) end)
      on_exit(fn -> send(dummy_pid, :stop) end)

      # 1) 有在途 :outer worker 时不得压缩，避免与旧快照竞态
      state_busy = %{
        Brain.MindCore.init(profile)
        | store: store_big,
          now: day5,
          loaded?: true,
          plan_empty_settled_sig: {0, 70, 0},
          workers: %{
            Brain.MindCore.init(profile).workers
            | outer: %{
                pid: dummy_pid,
                ref: make_ref(),
                tag: make_ref(),
                reason: :plan_empty,
                snapshot: store_big,
                blocking_key: nil
              }
          }
      }

      {_cmds, after_busy} = Brain.MindCore.handle_event({:observation, obs_day5}, state_busy)
      assert map_size(after_busy.store.tree) == 70

      # 2) 所有异步 worker 空闲时，finish_pump 自动压缩并写入持久化存储
      state_idle = %{after_busy | workers: %{after_busy.workers | outer: nil}}
      {_cmds, after_idle} = Brain.MindCore.handle_event({:observation, obs_day5}, state_idle)
      assert map_size(after_idle.store.tree) == 0

      persisted = Agent.get(mem_agent, &Map.get(&1, 9706))
      assert is_map(persisted)
      assert persisted["tree"] == %{}
    end

    test "LANE-1: 自发表思考触发（:review/:plan_empty/:stuck/:idle_gap）走 :background 车道，玩家/补槽触发（:stop_and_think/:slot_open）走 :interactive 车道" do
      test_pid = self()

      request_stub = fn endpoint, _body ->
        send(test_pid, {:captured_outer_lane, endpoint.lane})

        {:ok,
         %{
           "choices" => [
             %{
               "message" => %{"role" => "assistant", "content" => "ok"},
               "finish_reason" => "stop"
             }
           ],
           "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5}
         }}
      end

      profile =
        base_profile(%{
          cid: 9711,
          outer_endpoint: %{url: "http://stub.local", key: "k", model: "deepseek-chat"},
          request: request_stub,
          tier_fn: fn _root, _ctx -> 2 end,
          jev_fn: fn :fact_stop, _ctx -> :stop_and_think end
        })

      obs = %{
        world_time: %{day: 1, minute_of_day: 480},
        self: %{entity_id: 9711, scene_id: 1, position: {14.0, 512.0, 17.0}},
        entities: [],
        balances: []
      }

      # 1) 冷启动 :review 属自发思考 -> 必须走 :background 车道，不与玩家对话抢 :interactive 池
      state0 = Brain.MindCore.init(profile)
      {_cmds, state1} = Brain.MindCore.handle_event({:observation, obs}, state0)
      assert_receive {:captured_outer_lane, :background}, 1_000
      assert_receive {:mind_core, _, {:outer_done, _}} = od1, 1_000
      {_cmds, state2} = Brain.MindCore.handle_event(od1, state1)

      # 2) 外来对话触发 :stop_and_think -> 必须走 :interactive 车道保障低延迟
      heard =
        {:heard,
         %{
           speaker_id: 8888,
           speaker_name: "玩家",
           conversation_id: 42,
           turn: 1,
           text: "石砚，在忙什么？"
         }}

      {_cmds, state3} = Brain.MindCore.handle_event(heard, state2)
      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :stop_and_think}} = jev_msg, 1_000
      {_cmds, _state4} = Brain.MindCore.handle_event(jev_msg, state3)
      assert_receive {:captured_outer_lane, :interactive}, 1_000
    end
  end
end
