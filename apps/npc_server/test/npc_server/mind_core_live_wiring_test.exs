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
  alias NpcServer.MindCore.{Accept, Candidates, DeepSeek, Formats, G0, Store, WorldQuery}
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

      # 1) 写入一条未判 :heard 事实，应触发真实 Jev fact_stop 并以 confidence=0.60 判 :stop_and_think
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:outer_triggered, :plan_empty}, 2_000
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

      request_stub = fn _ep, payload ->
        sys = payload.messages |> hd() |> Map.fetch!(:content)

        choice =
          cond do
            String.contains?(sys, "- stop_and_think:") -> "stop_and_think"
            String.contains?(sys, "- 4:") -> "4"
            String.contains?(sys, "- v1:") -> "v1"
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

      # 1. 首次 plan_empty 触发 outer #1 并返回错误
      {_cmds, state} = Brain.MindCore.handle_event({:observation, obs}, state)
      assert_receive {:outer_attempt, 1, :plan_empty}, 1_000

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
end
