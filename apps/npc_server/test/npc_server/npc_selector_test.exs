Code.require_file("../support/npc_world.exs", __DIR__)

defmodule NpcServer.NpcSelectorTest do
  @moduledoc """
  只测试：控制链的“选择”一步（`NpcServer.Selector`、`Trees.npc/1` 与 Runtime 的受理），以及心智进快照的接缝
  （Life 的情绪与近期经历、一次记忆召回 → 给 Jev 的 state）。快照的英文转写本身在 `npc_mind_test`。

  范围与替身：
  - 纯函数用例直接构造输入：请求体、top1 读法、选择器记账。
  - 树用例是纯 `Brain.Tree`：手排事件，逐个断言命令字面量（按 `NpcServer.Brain` 的命令表手写）。
  - 集成用例是真实 `Runtime` + 真实 `Brain.Tree` + 真实 `build` 技能 + 真实 `Life`（规则模式，真实 `DataService.NpcMemory`，
    需要本 VM 独占的 Postgres）+ 真实 `VoxelRegion.World`（`NpcServer.NpcWorld` 夹具；“建设被破坏”是经 World 正式入口做出来的
    真实事务），profile 由正式入口 `Registry.brain/2` 解析。替身只有三处：
    Jev 的 HTTP 发送函数（`profile.request`，回放冻结应答，形状取自官方 HTTP 文档与 `npc_jev_test`）、
    Hindsight（只替 HTTP 适配器模块，沿用 `npc_life_test` 的做法；召回的结果或失败由测试给定）、
    Body（本文件的 GenServer，命令转给测试进程，Outcome 由测试手排）。
    所以它证明“活动结束 → 读心智 → 发问 → 应答 → 执行被选中的分支”这条链的交接与 Life 的真实状态进了 state，
    不证明真实身体的移动、真实 Hindsight 的召回内容，也不证明真实 Jev 会因此改选。
  - `:live_jev` 用例问真实 Jev（验收 a），只在显式 `--include live_jev` 时运行。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias NpcServer.{Life, NpcWorld, Persona, Runtime, Selector}
  alias NpcServer.Brain.Tree
  alias VoxelRegion.World

  @hex String.duplicate("AB", 32)
  @north %{"definition" => @hex, "anchor_micro" => [8, 8, 8], "orientation" => 0}
  @south %{"definition" => @hex, "anchor_micro" => [80, 8, 8], "orientation" => 0}

  # 候选的登记次序故意不是字典序（zeta 在 alpha 前）：请求体里的次序只能来自登记次序。
  @params %{
    "who" => "Lin, a builder",
    "persona" => %{"traits" => %{"bold" => 8}, "personal" => "Keeps promises."},
    "tools" => %{},
    "activities" => [
      %{
        "name" => "zeta_build_north",
        "criterion" => "Build the hut on the north plot.",
        "skill" => "build",
        "args" => @north
      },
      %{
        "name" => "alpha_build_south",
        "criterion" => "Build the hut on the south plot.",
        "skill" => "build",
        "args" => @south,
        "place_name" => "the south plot"
      },
      %{
        "name" => "rest_at_home",
        "criterion" => "Go home and rest.",
        "place" => [3.0, -4.0],
        "stay_ticks" => 120,
        "place_name" => "home"
      }
    ]
  }

  # 只测试：Hindsight 适配器替身（只替 HTTP）。认识固定一份；召回把这一路的描述连同自己的 pid 交给测试进程
  # （每路在 Life.mind 的并行任务里各调一次），结果取测试当前给定的那一个（`config.recall` 是测试持有的 Agent：
  # `{:ok, %{results:, latency_ms:}}` 或 `{:error, 原因}`；为 `:held` 时这一路停住，等测试发来 `{:recall_reply, 结果}`）。
  defmodule Hindsight do
    def ensure(_, _), do: {:ok, %{}}
    def models(_), do: {:ok, %{models: %{"self" => "I am a careful builder."}, metadata: %{}}}
    def refresh(config), do: models(config)
    def status(_), do: {:ok, %{stats: %{}, usage: %{}}}
    def retain(_, fragments), do: {:ok, %{retained: length(fragments), facts: 1}}

    def recall(config, description, _now_ms) do
      send(config.owner, {:recall_called, self(), description})

      case Agent.get(config.recall, & &1) do
        :held ->
          receive do
            {:recall_reply, reply} -> reply
          end

        reply ->
          reply
      end
    end
  end

  # 只测试：真实 NpcMemory 之上由测试进程控制的 Life 行写入。ETS 表本模块里的 `{cid, 测试进程, 片段, 动作}`：
  # 下一次写入“未封存经历里有含该片段的条目”的 Life 行时，`:refuse` 拒绝一次（`{:error, :write_denied}`，先报 `{:save_refused, cid}`），
  # `:hold` 先报 `{:save_held, 写入进程}`、等 `:release_save` 再照常写。其余读写照常（Life 只经 `get/3` 与 `put/4` 读写）。
  defmodule ControlledStore do
    defdelegate get(cid, kind, key), to: DataService.NpcMemory
    defdelegate delete(cid, kind, key), to: DataService.NpcMemory
    defdelegate journal(cid, text, position), to: DataService.NpcMemory
    defdelegate recent(cid, limit), to: DataService.NpcMemory
    defdelegate recent_notes(cid, limit), to: DataService.NpcMemory
    defdelegate search(cid, query, limit), to: DataService.NpcMemory

    def put(cid, "life", "state", row) do
      with true <- :ets.whereis(__MODULE__) != :undefined,
           [{^cid, test, fragment, action}] <- :ets.lookup(__MODULE__, cid),
           true <- Enum.any?(row["pending"] || [], &String.contains?(&1["text"] || "", fragment)) do
        :ets.delete(__MODULE__, cid)

        case action do
          :refuse ->
            send(test, {:save_refused, cid})
            {:error, :write_denied}

          :hold ->
            send(test, {:save_held, self()})

            receive do
              :release_save -> DataService.NpcMemory.put(cid, "life", "state", row)
            end
        end
      else
        _ -> DataService.NpcMemory.put(cid, "life", "state", row)
      end
    end

    def put(cid, kind, key, value), do: DataService.NpcMemory.put(cid, kind, key, value)
  end

  defmodule ColdHindsight do
    def ensure(config, name) do
      send(config.owner, {:initial_models_held, self()})

      receive do
        :release_models -> Hindsight.ensure(config, name)
      end
    end

    defdelegate models(config), to: Hindsight
    defdelegate status(config), to: Hindsight
    defdelegate recall(config, query, now_ms), to: Hindsight
  end

  # 各路召回的描述（`Mind.recall_queries/2` 的原文，S1-Q 的 R 部分）：期望值手写，不调被测函数。
  defp person_route(cid, name),
    do: %{
      query:
        "What has happened between me and #{name} (actor #{cid})? Did they help, harm, or promise me anything?",
      tags: ["actor:#{cid}"],
      tags_match: "any_strict",
      prefer_observations: true,
      max_tokens: 700
    }

  defp building_route(name),
    do: %{
      query: ~s|What has happened at my building "#{name}"?|,
      tags: ["place:#{name}"],
      tags_match: "any_strict",
      prefer_observations: true,
      max_tokens: 700
    }

  @open_route %{
    query: "What am I looking forward to, worried about, or have promised to do?",
    prefer_observations: true,
    max_tokens: 600
  }

  # “多久以前”的任一句型（`NpcServer.Mind`；集成用例里经历的真实时刻随运行而变，具体取整由 npc_mind_test 断言）。
  @ago "(?:Just now|About [\\d.]+ (?:hour|hours|day|days) ago)"

  # 只测试：连不上的 Hindsight——建 bank 这一步就失败，认识读不出来。
  defmodule NoModels do
    def ensure(_, _), do: {:error, :transport_error}
  end

  defmodule InstantTravel do
    @moduledoc "只测试：立刻到达的 travel 替身，让去处型活动直接进入原地等待（`{:wait, ticks}`）。"
    @behaviour NpcServer.Skill

    def definition(_) do
      %{
        description: "立刻到达。",
        parameters: %{type: "object", properties: %{}, required: [], additionalProperties: false}
      }
    end

    def run(_context, _args, _config),
      do: {:ok, %{metrics: %{request_count: 0, jev_request_count: 0}}}
  end

  defmodule TravelProbe do
    @moduledoc "只测试：立刻到达的 travel 探针，把收到的参数交给 config 里的测试进程（看冻结的目标是否原样到了技能）。"
    @behaviour NpcServer.Skill

    def definition(profile), do: InstantTravel.definition(profile)

    def run(_context, args, config) do
      send(config.owner, {:travel_args, args})
      {:ok, %{metrics: %{request_count: 0, jev_request_count: 0}}}
    end
  end

  # 只测试：Body 替身。命令转给测试进程；事件由测试手排后经真实 Runtime 入口投递。
  defmodule Body do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init(opts) do
      # Runtime 起 Life 要用的会话身份：永久 cid、Scene 与路由（真实 Body 在 claim 后给出同一形状）。
      context = %{cid: opts.cid, scene_id: 1, router: NpcServer.NpcWorld.Route}

      {:ok,
       Map.put(
         opts,
         :brain,
         NpcServer.Runtime.init({NpcServer.Brain.Tree, opts.profile}, context)
       )}
    end

    def handle_call(:brain, _, s), do: {:reply, s.brain, s}

    def handle_call(:skill_context, _, s),
      do: {:reply, {:ok, %{actor: %{cid: s.cid}, world: :world, scene: :scene}}, s}

    def handle_cast({:command, c}, s) do
      send(s.owner, {:command, c})
      {:noreply, s}
    end

    def handle_cast({:event, event}, s) do
      NpcServer.Runtime.handle_event(event, s.brain)
      {:noreply, s}
    end

    def handle_info({:npc_runtime_outcome, outcome}, s) do
      send(s.owner, {:runtime_outcome, outcome})
      {:noreply, s}
    end

    def handle_info({:npc_status_changed, _status}, s), do: {:noreply, s}
  end

  setup context do
    Logger.put_module_level(Selector, :info)
    on_exit(fn -> Logger.delete_module_level(Selector) end)

    # 真实 Jev 用例读运行环境里的真实接口，不走替身 profile。
    if context[:live_jev], do: :ok, else: %{profile: stub_profile()}
  end

  # 只测试：Jev 的 endpoint 与 Hindsight 的地址取自运行环境；这里的地址不会被请求（发送函数与适配器被替换）。
  # 解析完即还原环境。
  defp stub_profile(params \\ @params) do
    env = %{
      "TYPESAFE_API_URL" => "http://127.0.0.1:9/jev",
      "TYPESAFE_API_KEY" => "test-key",
      "TYPESAFE_MODEL" => "jev-test",
      "NPC_LIFE_HINDSIGHT_URL" => "http://life.test.invalid",
      # 反思写日记的接口（R3 起统一形态必带）：本机不监听的端口，不会被请求到外部。
      "NPC_REFLECT_URL" => "http://127.0.0.1:9/v1/messages",
      "NPC_REFLECT_KEY" => "test-key",
      "NPC_REFLECT_MODEL" => "reflect-test"
    }

    old = Map.new(env, fn {key, _} -> {key, System.get_env(key)} end)
    System.put_env(env)

    try do
      {NpcServer.Brain.Tree, profile} = NpcServer.Registry.brain("npc", params)
      profile
    after
      for {key, value} <- old,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))
    end
  end

  defp observation(tick \\ 1, cid \\ 7),
    do: %{
      self: %{
        entity_id: cid,
        position: {1.0, 2.0, 3.0},
        tick: tick,
        grounded: true,
        body_state: nil
      },
      pending: [],
      entities: [],
      balances: nil
    }

  # 官方 HTTP 文档的应答形状（同 npc_jev_test）。
  defp answer(choice, confidence),
    do:
      {:ok,
       %{
         "answers" => %{
           "activity" => %{"type" => "choice", "choice" => choice, "confidence" => confidence}
         }
       }}

  describe "request body" do
    test "candidates keep the registration order; the state is passed through as given", %{
      profile: profile
    } do
      body = Selector.body(profile, "Character: Lin, a builder.")

      assert "jev-test" == body.model
      assert [:activity] == Map.keys(body.questions)
      assert "choice" == body.questions.activity.type
      assert "Character: Lin, a builder." == body.state

      # 问法点到快照的每一栏。
      assert "Decide what this specific character does next. Choose the single option this character would " <>
               "actually pick, given their personality, feelings and relationships, what just happened, " <>
               "what they remember, current situation and recent activities." ==
               body.questions.activity.instructions

      # 线上的 JSON：候选对象的键次序 = 登记次序（zeta、alpha、rest），不是字典序。
      wire = Jason.decode!(Jason.encode!(body), objects: :ordered_objects)

      assert [
               {"zeta_build_north", "Build the hut on the north plot."},
               {"alpha_build_south", "Build the hut on the south plot."},
               {"rest_at_home", "Go home and rest."}
             ] == wire["questions"]["activity"]["criteria"].values
    end
  end

  describe "registration" do
    test "an npc row always carries Life: the address from the environment or the row, never switched off",
         %{
           profile: profile
         } do
      # 省略 life：地址取运行环境。
      assert %{url: "http://life.test.invalid", spend: &NpcServer.SpendBudget.background/0} ==
               profile.life

      # 显式地址。
      assert %{life: %{url: "http://hindsight.example:8888"}} =
               stub_profile(Map.put(@params, "life", %{"url" => "http://hindsight.example:8888"}))

      # 统一形态必带 Life，不能关掉。
      assert_raise ArgumentError, ~r/life=false/, fn ->
        stub_profile(Map.put(@params, "life", false))
      end

      # 运行环境没有 Hindsight 地址、参数里也没给：登记不了（stub_profile 结束时已还原环境，这里的环境里没有它）。
      assert nil == System.get_env("NPC_LIFE_HINDSIGHT_URL")

      System.put_env(%{
        "TYPESAFE_API_URL" => "http://127.0.0.1:9/jev",
        "TYPESAFE_API_KEY" => "test-key",
        "TYPESAFE_MODEL" => "jev-test",
        # 只缺 Hindsight 地址：反思写日记的接口照给（R3 起统一形态必带）。
        "NPC_REFLECT_URL" => "http://127.0.0.1:9/v1/messages",
        "NPC_REFLECT_KEY" => "test-key",
        "NPC_REFLECT_MODEL" => "reflect-test"
      })

      try do
        assert_raise System.EnvError, ~r/NPC_LIFE_HINDSIGHT_URL/, fn ->
          NpcServer.Registry.brain("npc", @params)
        end
      after
        for key <-
              ~w(TYPESAFE_API_URL TYPESAFE_API_KEY TYPESAFE_MODEL NPC_REFLECT_URL NPC_REFLECT_KEY NPC_REFLECT_MODEL),
            do: System.delete_env(key)
      end
    end
  end

  # 稿 A 批 1：背包生成器做出的进食候选（`Offers.eat/2`；库存同 `World.production_options/2` 的结果，取值照真实目录的 Fern）。
  defp fern(registered) do
    [candidate] =
      NpcServer.Offers.eat(registered, %{
        seq: 3,
        eat: [%{material: 34, name: "Fern", units: 262_144}],
        craft: []
      })

    candidate
  end

  # 选择器状态里记下这次所问的内容（Runtime 在应答之前一定先记 `asked`，`Selector.chose/3` 的日志从它取候选）；
  # 候选由产品生成器给出：登记项（`Offers.registered/2`）加 `extra`。
  defp asked(profile, extra \\ []) do
    Selector.asked(Selector.new(), %{
      state: "Character: Lin.",
      recall_queries: [],
      recall_ms: 3,
      candidates: NpcServer.Offers.registered(profile.activities, []) ++ extra
    })
  end

  describe "ask/3 (frozen Jev answers)" do
    # 本轮候选：登记项（`Offers.registered/2`）加一个进食候选，同 `Offers.candidates/4` 给发问的形状。
    defp ask(profile, reply) do
      Selector.ask(
        Map.put(profile, :request, fn _endpoint, _body -> reply end),
        %{
          state: "Character: Lin, a builder.",
          recall_queries: [%{query: "q"}],
          recall_ms: 41,
          candidates:
            NpcServer.Offers.registered(profile.activities, []) ++ [fern(profile.activities)]
        },
        "start"
      )
    end

    test "preference: the top1 is taken even at very low confidence", %{profile: profile} do
      # 召回耗时取自这次发问（41），随选择一起记下。
      assert {:ok,
              %{
                activity: "alpha_build_south",
                confidence: 0.21,
                trigger: "start",
                model: "jev-test",
                latency_ms: ms,
                recall_ms: 41
              }} = ask(profile, answer("alpha_build_south", 0.21))

      assert is_integer(ms) and ms >= 0
    end

    # 批 1：选中的候选整份冻结进选择（`candidate`），不只是带目标的说话项——执行参数、种类、对象、判据都取自发问那一刻。
    test "the chosen candidate is frozen into the selection, whatever its kind", %{
      profile: profile
    } do
      fern = fern(profile.activities)
      assert {:ok, %{activity: "eat:34", candidate: ^fern}} = ask(profile, answer("eat:34", 0.5))

      assert {:ok, %{activity: "rest_at_home", candidate: rest}} =
               ask(profile, answer("rest_at_home", 0.5))

      assert %{kind: "rest_at_home", object: nil, place_name: "home"} = rest
    end

    test "a choice outside the candidates is an explicit failure", %{profile: profile} do
      assert {:error, {:unknown_activity, "dance"}} == ask(profile, answer("dance", 0.99))
    end

    test "transport errors and malformed answers are explicit failures", %{profile: profile} do
      assert {:error, {503, "busy"}} == ask(profile, {:error, {503, "busy"}})
      assert {:error, :malformed_response} == ask(profile, {:ok, %{"answers" => %{}}})
      assert {:error, :malformed_response} == ask(profile, {:ok, %{"error" => "bad request"}})
    end
  end

  describe "selector bookkeeping" do
    test "an ended activity is recorded once; a re-ask after a failed selection is a retry", %{
      profile: profile
    } do
      # 选择带着选中的候选（`Selector.ask/4` 冻结的那一份；登记项经 `Offers.registered/2`）。
      selection = fn name, trigger ->
        %{
          activity: name,
          candidate:
            Enum.find(NpcServer.Offers.registered(profile.activities, []), &(&1.name == name)),
          confidence: 0.6,
          latency_ms: 12,
          recall_ms: 3,
          trigger: trigger,
          model: "m"
        }
      end

      state = asked(profile)
      assert nil == Selector.current(state)
      assert {"start", state} = Selector.ended(state, nil)

      state = Selector.chose(state, selection.("rest_at_home", "start"), 7)
      assert "rest_at_home" == Selector.current(state)
      assert [] == Selector.history(state)

      # 活动失败：记一次结局，本次发问是 failed。
      failure = {:failed, "travel", "no_path"}
      assert {"failed", state} = Selector.ended(state, failure)
      assert nil == Selector.current(state)
      assert [%{activity: "rest_at_home", result: ^failure}] = Selector.history(state)

      # 刚结束的活动写成一句经历：候选名、它的判据、结局；候选登记的地名一并交给 Life（作 place: tag）；
      # 种类、对象与结构化结局交给 Life（任务层稿 K-2：结局原样带出失败的动作与原因，日计划记账由它推出“是否完成”）。
      # 登记项的种类就是候选名、没有对象（稿 A 批 0a）。
      assert %{
               text:
                 ~s|I did "rest_at_home" (Go home and rest.). Result: failed (travel: there was no way for me to walk there).|,
               place: "home",
               activity: "rest_at_home",
               kind: "rest_at_home",
               object: nil,
               outcome: {:failed, "travel", "no_path"}
             } ==
               Selector.experience(state)

      # 发问失败后树带着同一份报告重问：不重复记账，trigger 是 retry。
      state = Selector.failed(state, {503, "busy"}, 7)
      assert %{failure: {503, "busy"}} = state
      assert {"retry", ^state} = Selector.ended(state, failure)

      state = Selector.chose(state, selection.("zeta_build_north", "retry"), 7)
      assert %{failure: nil} = state
      assert {"completed", state} = Selector.ended(state, :completed)

      # 没登记地名的候选：place 为 nil。
      assert %{
               text:
                 ~s|I did "zeta_build_north" (Build the hut on the north plot.). Result: completed.|,
               place: nil,
               activity: "zeta_build_north",
               kind: "zeta_build_north",
               object: nil,
               outcome: :completed
             } ==
               Selector.experience(state)

      assert [
               %{activity: "rest_at_home", result: ^failure},
               %{activity: "zeta_build_north", result: :completed}
             ] = Selector.history(state)

      # 最近一次问 Jev 的内容原样留在状态里，供 observe 读。
      question = %{
        state: "Character: Lin.",
        recall_queries: [%{query: "q"}],
        recall_ms: 3,
        candidates: NpcServer.Offers.registered(profile.activities, [])
      }

      assert %{asked: nil} = Selector.new()
      assert %{asked: ^question} = Selector.asked(state, question)
    end

    test "only the five most recent activities are kept", %{profile: profile} do
      state =
        Enum.reduce(1..7, asked(profile), fn n, state ->
          {_, state} = Selector.ended(state, :completed)

          Selector.chose(
            state,
            %{
              activity: "a#{n}",
              confidence: 0.5,
              latency_ms: 1,
              recall_ms: 1,
              trigger: "completed",
              model: "m"
            },
            7
          )
        end)

      assert ["a3", "a4", "a5", "a6", "a7"] == Enum.map(state.activities, & &1.activity)
    end

    # 稿 A 批 0a：说话候选由生成器 `Offers.speak_to/2` 从本轮观察做出（候选名逐轮变），经历带出它的种类与对象，
    # Life 的日计划按种类 + 对象记账（批 0b）。观察形状同 `Body.observe/1`：Mara（21）在 5 米外。
    test "a finished speak_to activity yields its kind and object alongside the candidate name",
         %{
           profile: profile
         } do
      seen = %{
        observation()
        | entities: [
            %{entity_id: 7, entity_epoch: 1, kind: 1, name: "Lin", position: {1.0, 2.0, 3.0}},
            %{entity_id: 21, entity_epoch: 2, kind: 0, name: "Mara", position: {4.0, 2.0, 7.0}}
          ]
      }

      [candidate] = NpcServer.Offers.speak_to(profile.activities, seen)

      selection = %{
        activity: candidate.name,
        candidate: candidate,
        confidence: 0.6,
        latency_ms: 12,
        recall_ms: 3,
        trigger: "start",
        model: "m"
      }

      {_, state} =
        profile
        |> asked([candidate])
        |> Selector.chose(selection, 7)
        |> Selector.ended(:completed)

      assert %{
               text:
                 ~s|I did "speak_to:21" (Walk up to Mara (actor 21) and say one thing to them.). Result: completed.|,
               place: nil,
               activity: "speak_to:21",
               kind: "speak_to",
               object: %{"actor" => 21},
               outcome: :completed
             } == Selector.experience(state)
    end

    # 稿 A 批 1：进食候选（`Offers.eat/2`）的经历直接取自冻结的候选——种类 eat、对象是材料号，判据写进句子；
    # 不回查登记表（登记表里根本没有这一项）。
    test "a finished eat activity yields its kind and material object from the frozen candidate",
         %{profile: profile} do
      candidate = fern(profile.activities)

      selection = %{
        activity: candidate.name,
        candidate: candidate,
        confidence: 0.6,
        latency_ms: 12,
        recall_ms: 3,
        trigger: "start",
        model: "m"
      }

      {_, state} =
        profile
        |> asked([candidate])
        |> Selector.chose(selection, 7)
        |> Selector.ended({:failed, "eat", "insufficient_material"})

      assert %{
               text:
                 ~s|I did "eat:34" (Eat one serving of Fern (material 34) from my inventory.). | <>
                   "Result: failed (eat: I did not have enough material for it).",
               place: nil,
               activity: "eat:34",
               kind: "eat",
               object: %{"material" => 34},
               outcome: {:failed, "eat", "insufficient_material"}
             } == Selector.experience(state)
    end

    # 任务层稿 K-2：被对话回合打断的活动，经历带出 `{:interrupted, 原因文字}`，与失败分得开（句子不变）。
    test "an interrupted activity yields the interrupted outcome, distinct from a failure",
         %{profile: profile} do
      selection = %{
        activity: "rest_at_home",
        candidate:
          Enum.find(
            NpcServer.Offers.registered(profile.activities, []),
            &(&1.name == "rest_at_home")
          ),
        confidence: 0.6,
        latency_ms: 12,
        recall_ms: 3,
        trigger: "start",
        model: "m"
      }

      state =
        profile
        |> asked()
        |> Selector.chose(selection, 7)
        |> Selector.interrupted("to talk with Brann")

      assert %{
               text:
                 ~s|I did "rest_at_home" (Go home and rest.). Result: interrupted (to talk with Brann).|,
               place: "home",
               activity: "rest_at_home",
               kind: "rest_at_home",
               object: nil,
               outcome: {:interrupted, "to talk with Brann"}
             } == Selector.experience(state)
    end
  end

  # 重问节奏只有一个 owner：Selector 决定下一次发问最早什么时候发出（`pause/2`），Runtime 按它把 choose_activity 留到那一 tick。
  # 取值（tick，60 Hz；召回隔离决策稿 D-3c 2026-11-20 条目，原创决策）：发问失败的退避 base 600（10 s）、cap 7200（120 s），
  # decorrelated jitter `min(cap, U(base, 3 × 上一次))`，首次以 base 为“上一次”；活动以失败结束后最小间隔 1200（20 s）。
  # 期望值在这里手写（规格），不读被测模块的常量。
  describe "re-ask pacing" do
    defp chosen(state, name) do
      Selector.chose(
        state,
        %{
          activity: name,
          confidence: 0.5,
          latency_ms: 1,
          recall_ms: 1,
          trigger: "start",
          model: "m"
        },
        7
      )
    end

    test "consecutive selection failures back off with decorrelated jitter up to the cap; one success resets it",
         %{profile: profile} do
      # 抖动取本进程的 :rand；固定种子让序列可复现（断言只用规格给的范围，不用具体抽到的值）。
      :rand.seed(:exsss, {20, 11, 2026})

      {state, retries} =
        Enum.reduce(1..20, {asked(profile), []}, fn _, {state, retries} ->
          state = Selector.failed(state, {:mind_unavailable, :timeout}, 7)
          {state, retries ++ [state.retry]}
        end)

      # 连续失败计数逐次加一；每次的等待落在 [base, min(cap, 3 × 上一次)]（首次的“上一次”是 base）。
      assert Enum.to_list(1..20) == Enum.map(retries, & &1.failures)

      Enum.reduce(retries, 600, fn %{ticks: ticks}, previous ->
        assert ticks in 600..min(7200, 3 * previous)
        ticks
      end)

      # 带抖动（不是恒定的 600），且会长到上限、不越过上限。
      assert length(Enum.uniq_by(retries, & &1.ticks)) > 3
      assert 7200 == Enum.max_by(retries, & &1.ticks).ticks

      # 重问（trigger retry）等的就是最近一次抽到的退避。
      assert {"retry", ^state} = Selector.ended(state, nil)
      assert List.last(retries).ticks == Selector.pause(state, "retry")

      # 一次成功即复位：失败原因与退避都清掉，下一次失败从头（[base, 3 × base]）。
      state = chosen(state, "rest_at_home")
      assert %{failure: nil, retry: nil} = state

      assert %{retry: %{failures: 1, ticks: ticks}} =
               Selector.failed(state, {503, "busy"}, 7)

      assert ticks in 600..1800
    end

    test "the success path asks at once; a failed activity waits the minimum interval", %{
      profile: profile
    } do
      state = asked(profile)
      assert {"start", state} = Selector.ended(state, nil)
      assert 0 == Selector.pause(state, "start")

      state = chosen(state, "rest_at_home")
      assert {"completed", state} = Selector.ended(state, :completed)
      assert 0 == Selector.pause(state, "completed")

      state = chosen(state, "zeta_build_north")
      assert {"failed", state} = Selector.ended(state, {:failed, "build", "occupied"})
      assert 1200 == Selector.pause(state, "failed")

      # trigger retry 由退避状态推出；没有退避却问 retry 的间隔是调用方的错，显式报错，不当成 0。
      assert %{retry: nil} = state
      assert_raise FunctionClauseError, fn -> Selector.pause(state, "retry") end
    end

    test "an address cuts short only the wait after a failed activity, never a selection backoff" do
      assert Selector.ask_when_addressed?("failed")
      refute Selector.ask_when_addressed?("retry")
    end

    # 失败行是长跑判定解析器的契约（`.demo/observe/npc-slice4-20261118/run.py` 的
    # `npc_select_failed cid=(\d+) reason=(.*)$`）：整行只有 cid 与 reason，退避不写进这一行。
    test "the npc_select_failed line keeps exactly cid and reason", %{profile: profile} do
      log =
        capture_log([level: :warning], fn ->
          Selector.failed(asked(profile), {:mind_unavailable, :timeout}, 7)
        end)

      assert [["npc_select_failed cid=7 reason={:mind_unavailable, :timeout}"]] =
               Regex.scan(~r/npc_select_failed.*$/m, log)
    end
  end

  describe "Trees.npc (pure tree)" do
    defp obs(tick), do: {:observation, %{self: %{entity_id: 7, tick: tick}}}

    defp done(id, verb, data),
      do: {:outcome, %{id: id, verb: verb, status: :done, reason: nil, data: data}}

    defp rejected(id, verb, reason),
      do: {:outcome, %{id: id, verb: verb, status: :rejected, reason: reason, data: nil}}

    defp script(state, steps) do
      Enum.reduce(steps, state, fn {event, expected}, state ->
        {commands, state} = Tree.handle_event(event, state)
        assert commands == expected, "after #{inspect(event)}"
        state
      end)
    end

    test "ask, run the chosen branch to its end, report how it ended, ask again", %{
      profile: profile
    } do
      build_north = %{verb: :skill, skill: :build, args: @north}

      Tree.init(profile)
      |> script([
        # 首次发问：还没有活动结束过。
        {obs(0), [%{id: 1, verb: :choose_activity, ended: nil}]},
        # 等应答：观察只推进时间，不发任何命令。
        {obs(1), []},
        # 选中“去处”：travel 到登记的地点。
        {done(1, :choose_activity, %{activity: "rest_at_home"}),
         [%{id: 2, verb: :skill, skill: :travel, args: %{"x" => 3.0, "z" => -4.0}}]},
        # 到了之后待 120 tick：等待从最近一次观察的 tick 1 起算，121 到期。
        {done(2, :travel, %{}), []},
        {obs(120), []},
        {obs(121), []},
        # 活动结束后的下一个事件：再次发问，报告上一项已完成。
        {obs(122), [%{id: 3, verb: :choose_activity, ended: :completed}]},
        # 选中技能候选：执行登记的那次技能调用。
        {done(3, :choose_activity, %{activity: "zeta_build_north"}),
         [Map.put(build_north, :id, 4)]},
        # 活动失败不终止树：下一次发问带失败的动作与原因。
        {rejected(4, :build, :occupied), []},
        {obs(123), [%{id: 5, verb: :choose_activity, ended: {:failed, "build", "occupied"}}]}
      ])
    end

    # 稿 A 批 1：生成的背包候选不在登记表里，树按动作名建分支（`Offers.acts/0`），守卫读选择应答里冻结的执行参数
    # （Runtime 的 `finish_select` 把候选的 `action` 放进 done 的 data；评审修正：不与登记项的分支规格 `run` 共用一个键），
    # 原样发一条世界动作命令（`NpcServer.Brain` 的命令表）。
    # 世界拒绝（如可行性过时：余额已被吃掉）→ 这一项失败，下一次发问带动作名与原因。
    test "a generated inventory candidate runs its frozen world action; a World refusal is reported on the next ask",
         %{profile: profile} do
      Tree.init(profile)
      |> script([
        {obs(0), [%{id: 1, verb: :choose_activity, ended: nil}]},
        {done(1, :choose_activity, %{
           activity: "eat:34",
           action: {"eat", %{"material" => 34}}
         }), [%{id: 2, verb: :eat, material: 34}]},
        {rejected(2, :eat, :insufficient_material), []},
        {obs(1),
         [%{id: 3, verb: :choose_activity, ended: {:failed, "eat", "insufficient_material"}}]},
        # 合成成功：这一项完成，下一次发问报 completed。名字避让过的候选（`craft:41_`）照样按冻结的动作执行。
        {done(3, :choose_activity, %{
           activity: "craft:41_",
           action: {"craft", %{"material" => 41}}
         }), [%{id: 4, verb: :craft, material: 41}]},
        {done(4, :craft, %{seq: 9}), []},
        {obs(2), [%{id: 5, verb: :choose_activity, ended: :completed}]}
      ])
    end

    # 树不自己等：重问节奏的唯一 owner 是 Selector（`Selector.pause/2`），Runtime 把 choose_activity 留到那一 tick 才发问
    # （下面 “real Runtime” 的用例按 tick 验证）。树只保证发问失败时不执行任何分支、下一个事件带同一份报告再发。
    test "a failed selection runs nothing and the next event sends choose_activity again with the same report",
         %{
           profile: profile
         } do
      state =
        Tree.init(profile)
        |> script([
          {obs(0), [%{id: 1, verb: :choose_activity, ended: nil}]},
          # 发问失败：不执行任何分支；这一轮在同一事件里结束，下一个事件开下一轮。
          {rejected(1, :choose_activity, {503, "busy"}), []},
          {obs(1), [%{id: 2, verb: :choose_activity, ended: nil}]},
          {rejected(2, :choose_activity, :malformed_response), []},
          {obs(2), [%{id: 3, verb: :choose_activity, ended: nil}]}
        ])

      # 树没有结束。
      assert state.finished == nil
    end

    # 对人的登记项（K-0 复测后用户定：由生成器 `Offers.people/2` 按人展开、可点名）：人在发问那一刻选定，目标身份冻结在候选的
    # `target` 里，与说话候选同一条冻结路径（Runtime 的 `finish_select` 把 `kind` 与 `target` 放进 done 的 data）；树按种类
    # （= 登记名）选分支，travel 到这个人，再待登记的 stay_ticks。执行时不再选人。
    defp confront_profile do
      confront = %{
        "name" => "confront",
        "criterion" => "Face the person I distrust.",
        "person" => "distrusted",
        "stay_ticks" => 60
      }

      stub_profile(%{@params | "activities" => [confront]})
    end

    test "a person candidate travels to its frozen target by identity, then stays; a speak target does not travel" do
      corvin = %{"entity_id" => 2, "entity_epoch" => 5, "name" => "Corvin"}

      Tree.init(confront_profile())
      |> script([
        {obs(0), [%{id: 1, verb: :choose_activity, ended: nil}]},
        # 选中：travel 的参数恰是冻结的那个人的身份（不是坐标）；候选名 `confront:2` 不是登记名，树按种类执行。
        {done(1, :choose_activity, %{activity: "confront:2", kind: "confront", target: corvin}),
         [%{id: 2, verb: :skill, skill: :travel, args: %{"entity_id" => 2, "entity_epoch" => 5}}]},
        # 到了之后待 60 tick：从最近一次观察的 tick 0 起算，60 到期，下一个事件再问。
        {done(2, :travel, %{}), []},
        {obs(60), []},
        {obs(61), [%{id: 3, verb: :choose_activity, ended: :completed}]},
        # 同一个目标，种类是说话：走 speak 技能、参数是整份目标，不走 travel。
        {done(3, :choose_activity, %{activity: "speak_to:2", kind: "speak_to", target: corvin}),
         [%{id: 4, verb: :skill, skill: :speak, args: corvin}]}
      ])
    end
  end

  describe "real Runtime + Tree + Life" do
    setup do
      MmoTest.Database.start!()
      fixture = NpcWorld.start()

      # 永久 cid：每个用例一个新角色（Life 的持久行按 cid，世界身份随夹具变）。
      %{fixture: fixture, cid: System.unique_integer([:positive]) + 100_000}
    end

    # Jev 替身：每次请求把请求体交给测试进程，并等测试进程给出这一次的冻结应答。
    # Hindsight 替身的召回结果由返回的 `recall` Agent 给定，缺省是空结果（新 NPC 的空 bank）。
    # extra：顶层 profile 的覆盖（如 Life 与 Runtime 共用的持久化模块 `memory`，Life 从顶层读它）。
    defp start(profile, cid, extra \\ %{}) do
      test = self()

      request = fn _endpoint, body ->
        send(test, {:jev_request, self(), body})

        receive do
          {:jev_reply, reply} -> reply
        end
      end

      recall = start_supervised!({Agent, fn -> {:ok, %{results: [], latency_ms: 3}} end})

      profile =
        profile
        |> Map.put(:request, request)
        |> Map.update!(
          :life,
          &Map.merge(&1, %{hindsight: Hindsight, owner: test, recall: recall, poll_ms: 30})
        )
        |> Map.merge(extra)

      body = start_supervised!({Body, %{owner: self(), profile: profile, cid: cid}})

      # Life 加载完持久行、读到认识缓存之后，心智才读得到（在这之前的发问是显式失败，见下面的用例）。
      NpcWorld.await(fn -> match?({:ok, %{cache: %{}, job: nil}}, Life.observe(cid)) end)
      {body, GenServer.call(body, :brain), recall}
    end

    defp event(body, event), do: GenServer.cast(body, {:event, event})

    # 同步点：Body 已把此前的事件转给 Runtime，Runtime 已处理完，由此发出的命令也已经过 Body 到达测试进程。
    defp settled(body, runtime) do
      GenServer.call(body, :brain)
      state = Runtime.observe(runtime)
      GenServer.call(body, :brain)
      state
    end

    # 只测试：玩家定向来话（权威 Speech 的形状，`NpcServer.Brain` 的 speech）。
    defp address(cid, turn \\ 1, text \\ "What are you doing?") do
      %{
        speaker_id: cid + 1,
        speaker_epoch: 5,
        speaker_kind: 0,
        speaker_name: "Visitor",
        target_id: cid,
        conversation_id: 12,
        turn: turn,
        at_ms: System.system_time(:millisecond),
        text: text
      }
    end

    # 只测试：Runtime 的 info 日志（`npc_dialogue_turn`）在这个用例里可见（`npc_select` 由 setup 打开）。
    defp with_runtime_log(fun) do
      Logger.put_module_level(Runtime, :info)

      try do
        capture_log([level: :info], fun)
      after
        Logger.delete_module_level(Runtime)
      end
    end

    # Life 持久行里（未封存尾部与已封存片段）有没有满足条件的经历。
    defp life_episode?(cid, predicate) do
      row = DataService.NpcMemory.get(cid, "life", "state")
      episodes = row["pending"] ++ Enum.flat_map(row["fragments"], & &1["episodes"])
      Enum.any?(episodes, predicate)
    end

    # 决策稿 2026-11-18-npc-dialogue-lane-decision.md §7 T3 / T4：旁听与 NPC 的发言不起回合；回合在途时技能没有任何命令被扣住；
    # 回合在途时第二条定向来话只记 dropped（仍进 heard 与 Life）；选“继续不答”只记 silent，不写台词、不发 say，活动不受影响。
    @tag :dialogue_turn
    test "a direct address starts one dialogue turn; a second one is dropped; keep_working_silently leaves the activity alone",
         %{profile: profile, cid: cid} do
      {body, runtime, _} = start(profile, cid)

      log =
        with_runtime_log(fn ->
          event(body, {:observation, observation(1, cid)})
          assert_receive {:jev_request, selector, _}
          send(selector, {:jev_reply, answer("alpha_build_south", 0.9)})
          assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

          speech = address(cid)
          # 旁听（target 0）与 NPC 的直呼（speaker_kind 1）不起回合。
          event(body, {:heard, %{speech | target_id: 0}})
          event(body, {:heard, %{speech | speaker_kind: 1}})
          assert %{dialogue_turn: nil} = settled(body, runtime)
          refute_received {:jev_request, _, _}

          event(body, {:heard, speech})
          assert_receive {:jev_request, turn, request}

          # 请求体里的候选（有序）：两个继续项、登记项、来话者的 speak_to。
          visitor_option = "speak_to:#{cid + 1}"

          assert [
                   {"keep_working_and_answer",
                    "Keep doing alpha_build_south and answer Visitor briefly while working."},
                   {"keep_working_silently", "Keep doing alpha_build_south and do not answer."},
                   {"zeta_build_north", _},
                   {"alpha_build_south", _},
                   {"rest_at_home", _},
                   {^visitor_option,
                    "Stop what I am doing, go over to Visitor and talk with them."}
                 ] = request.questions.activity.criteria.values

          assert request.state =~ ~s|I am doing "alpha_build_south". Visitor addressed me|
          assert request.state =~ speech.text

          # 问过什么记在 asked（含候选的目标：来话者带本次会话号）。
          assert %{
                   dialogue_turn: %{phase: :deciding, conversation_id: 12, turn: 1, speaker_id: _},
                   select: %{asked: %{state: asked, candidates: candidates}}
                 } = settled(body, runtime)

          assert asked == request.state

          assert %{
                   name: ^visitor_option,
                   target: %{"entity_id" => _, "entity_epoch" => 5, "conversation_id" => 12}
                 } = List.last(candidates)

          # 回合在途：第二条定向来话不起第二个 worker，只记 dropped；它仍进 heard 与 Life。
          event(body, {:heard, address(cid, 2, "Hello? Are you listening?")})
          assert %{heard: heard} = settled(body, runtime)
          assert Enum.map(heard, & &1.turn) == [1, 1, 1, 2]
          refute_received {:jev_request, _, _}
          NpcWorld.await(fn -> life_episode?(cid, &match?(%{"speech" => %{"turn" => 2}}, &1)) end)

          send(turn, {:jev_reply, answer("keep_working_silently", 0.8)})
          NpcWorld.await(fn -> settled(body, runtime).dialogue_turn == nil end)

          # 活动不受影响：没有任何命令（没有 say、没有 cancel、没有 stop），正在做的还是它。
          refute_received {:command, _}
          assert %{select: select} = settled(body, runtime)
          assert "alpha_build_south" == Selector.current(select)
          assert [%{activity: "alpha_build_south", result: nil}] = select.activities
        end)

      header =
        "npc_dialogue_turn cid=#{cid} conversation_id=12 turn=1 speaker_id=#{cid + 1} speaker_epoch=5"

      assert log =~ "#{header} event=received activity=\"alpha_build_south\""

      assert log =~
               ~r/#{Regex.escape(header)} event=decided chosen="keep_working_silently" confidence=0.8 latency_ms=\d+ recall_ms=\d+/

      assert log =~ "#{header} event=silent"

      assert log =~
               "npc_dialogue_turn cid=#{cid} conversation_id=12 turn=2 speaker_id=#{cid + 1} speaker_epoch=5 event=dropped"

      refute log =~ "dialogue_reply_write"
      refute log =~ "event=stopped"
    end

    # 决策稿 §7 T5：去处型活动在 `{:wait}` 里被来话打断、Jev 选别的活动 → 树 halt 后从根重来，预选生效、不问 Jev、
    # 没有 skill_busy；被中断的活动记为 interrupted，经历进 Life。
    @tag :dialogue_turn
    test "a place activity interrupted during its wait restarts the tree and the preselection answers without Jev",
         %{profile: profile, cid: cid} do
      profile = put_in(profile, [:skills, :travel], %{module: InstantTravel})
      {body, runtime, _} = start(profile, cid)

      log =
        with_runtime_log(fn ->
          event(body, {:observation, observation(1, cid)})
          assert_receive {:jev_request, selector, _}
          send(selector, {:jev_reply, answer("rest_at_home", 0.9)})
          assert_receive {:runtime_outcome, %{id: 2, verb: :travel, status: :done}}
          event(body, {:observation, observation(2, cid)})
          assert %{skill: nil, select: select} = settled(body, runtime)
          assert "rest_at_home" == Selector.current(select)

          event(body, {:heard, address(cid)})
          assert_receive {:jev_request, turn, request}

          assert [{"keep_working_and_answer", "Keep doing rest_at_home and " <> _} | _] =
                   request.questions.activity.criteria.values

          send(turn, {:jev_reply, answer("alpha_build_south", 0.7)})

          # 停下：等待中没有在途叶子，halt 不发命令；正在做的活动已记为 interrupted，回合结束。
          NpcWorld.await(fn -> settled(body, runtime).dialogue_turn == nil end)

          # 任务层稿 K-2 / §5 K-4：Runtime 历史里是结构化的打断结局（不是“未完成”），交给 Life 的经历原样带出它。
          assert %{
                   select:
                     %{
                       activities: [
                         %{
                           activity: "rest_at_home",
                           result: {:interrupted, "to talk with Visitor"}
                         }
                       ]
                     } = select
                 } = settled(body, runtime)

          assert %{outcome: {:interrupted, "to talk with Visitor"}} = Selector.experience(select)

          refute_received {:command, _}
          refute_received {:jev_request, _, _}

          # 下一个事件：树从根重来，choose_activity 由预选应答（不问 Jev），被选中的分支照常执行。
          event(body, {:observation, observation(3, cid)})

          assert_receive {:runtime_outcome,
                          %{
                            verb: :choose_activity,
                            status: :done,
                            data: %{activity: "alpha_build_south"}
                          }}

          assert_receive {:command,
                          %{id: {:skill, _, 1}, verb: :prefab_place, anchor: {80, 8, 8}}}

          refute_received {:jev_request, _, _}
          refute_received {:runtime_outcome, %{status: :rejected, reason: :skill_busy}}

          assert %{
                   select: %{
                     activities: [
                       %{activity: "rest_at_home", result: {:interrupted, _}},
                       %{
                         activity: "alpha_build_south",
                         trigger: "addressed",
                         confidence: 0.7,
                         result: nil
                       }
                     ]
                   }
                 } = settled(body, runtime)

          NpcWorld.await(fn ->
            life_episode?(cid, fn episode ->
              String.contains?(
                episode["text"] || "",
                ~s|I did "rest_at_home" (Go home and rest.). Result: interrupted (to talk with Visitor).|
              )
            end)
          end)
        end)

      assert log =~
               "npc_dialogue_turn cid=#{cid} conversation_id=12 turn=1 speaker_id=#{cid + 1} speaker_epoch=5 event=stopped activity=\"rest_at_home\" next=\"alpha_build_south\""

      assert log =~
               ~r/npc_select cid=#{cid} trigger=addressed candidates=keep_working_and_answer,keep_working_silently,zeta_build_north,alpha_build_south,rest_at_home,speak_to:#{cid + 1} chosen=alpha_build_south confidence=0.7/
    end

    defp skill_step(body, call, status, reason) do
      event(
        body,
        {:outcome,
         %{
           id: {:skill, call, 1},
           verb: :prefab_place,
           status: status,
           reason: reason,
           data: %{seq: 1}
         }}
      )
    end

    # 只测试：经 World 正式入口做出“我放的一格被别人破坏”。作者入口一次给料（记账），NPC 角色替身放一格石料，
    # 另一角色用镐打它一下（同 npc_life_test 的做法）。返回破坏者的 cid。
    defp damage(world, npc, seq, cell) do
      {:ok, _} = World.material_supply(world, npc, "selector-supply-#{seq}", %{11 => 512})

      {:ok, _} =
        World.production_intent(world, NpcWorld.actor(npc, {4.5, 65.5, 8.5}), %{
          request_id: seq,
          client_intent_seq: seq,
          logical_scene_id: 1,
          action: 1,
          coord: cell,
          tool_id: 1,
          material: 11
        })

      strike(world, npc, seq, cell)
    end

    # 只测试：另一角色（cid = npc + 10）站在 (4.5, 65.5, 8.5) 用镐朝 cell 的中心出手（先查询命中目标，再按它出手）：
    # action 1 = 打一下，2 = 拆卸（拆下命中的整个构件）。返回破坏者的 cid。
    defp strike(world, npc, seq, cell, action \\ 1) do
      attacker = NpcWorld.actor(npc + 10, {4.5, 65.5, 8.5})
      {x, y, z} = cell

      query = %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: 0,
        tool_id: 1,
        direction: {x + 0.5 - 4.5, y + 0.5 - 65.5, z + 0.5 - 8.5},
        micro: {0, 0, 0},
        granularity: 0,
        incarnation: 0,
        owner: {0, 0},
        material: 0
      }

      {:ok, target} = World.tool_intent(world, attacker, query)

      {:ok, _} =
        World.tool_intent(
          world,
          Map.merge(attacker, %{received_us: seq * 1_000_000, clock_node: node()}),
          query
          |> Map.merge(Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))
          |> Map.put(:action, action)
        )

      npc + 10
    end

    test "end of activity -> ask -> run the chosen branch; failures are explicit and the next round asks again",
         %{profile: profile, cid: cid} do
      {body, runtime, _recall} = start(profile, cid)

      log =
        with_runtime_log(fn ->
          # —— 第 1 次：首个观察触发发问；应答到达前不发任何命令。
          event(body, {:observation, observation(1, cid)})
          assert_receive {:jev_request, worker, request}

          assert request.state =~
                   "Character: Lin, a builder. Personality: very bold. Personal: Keeps promises."

          assert request.state =~ "Recent activities: None yet."

          event(body, {:observation, observation(2, cid)})
          assert %{select: %{activities: [], failure: nil}, skill: nil} = settled(body, runtime)
          refute_received {:command, _}

          # 置信度很低仍取 top1：执行 south 分支（锚点 80,8,8），不是登记在前的 north。
          send(worker, {:jev_reply, answer("alpha_build_south", 0.21)})

          assert_receive {:runtime_outcome,
                          %{
                            id: 1,
                            verb: :choose_activity,
                            status: :done,
                            data: %{activity: "alpha_build_south"}
                          }}

          assert_receive {:command,
                          %{id: {:skill, 2, 1}, verb: :prefab_place, anchor: {80, 8, 8}}}

          assert %{
                   select: %{
                     activities: [%{activity: "alpha_build_south", result: nil, confidence: 0.21}]
                   }
                 } =
                   settled(body, runtime)

          # —— 第 2 次：活动成功结束 → 下一个事件再次发问，state 里有它的结局。成功路径不受重问节奏影响：
          # 同一个观察（tick 3）里就发问，不等任何间隔。
          skill_step(body, 2, :done, nil)
          assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :done}}
          event(body, {:observation, observation(3, cid)})
          assert_receive {:jev_request, worker, request}
          assert request.state =~ "Recent activities: Oldest first. alpha_build_south: completed."
          send(worker, {:jev_reply, answer("zeta_build_north", 0.9)})
          assert_receive {:command, %{id: {:skill, 4, 1}, verb: :prefab_place, anchor: {8, 8, 8}}}

          # —— 第 3 次：活动失败 → 树在下一个观察（tick 4）就发 choose_activity，但发问要等活动失败后的最小间隔
          # （1200 tick，1204 到期；e8b-01 里活动立即失败后每约 2.5 s 重问一次的热循环）：到期前不读心智、不问 Jev。
          # 到期后失败原因写进 state；这次应答的选项不在候选里 → 显式失败，不执行任何活动。
          skill_step(body, 4, :rejected, :occupied)

          assert_receive {:runtime_outcome,
                          %{id: 4, verb: :build, status: :rejected, reason: :occupied}}

          event(body, {:observation, observation(4, cid)})
          event(body, {:observation, observation(1203, cid)})

          assert %{select_wait: %{trigger: "failed", pause_ticks: 1200, due_tick: 1204}} =
                   settled(body, runtime)

          refute_received {:jev_request, _, _}

          event(body, {:observation, observation(1204, cid)})
          assert_receive {:jev_request, worker, request}
          assert %{select_wait: nil} = settled(body, runtime)

          assert request.state =~
                   "alpha_build_south: completed. zeta_build_north: " <>
                     "failed (build: something else was already in the place where it had to go)."

          send(worker, {:jev_reply, answer("dance", 0.99)})

          assert_receive {:runtime_outcome,
                          %{
                            id: 5,
                            verb: :choose_activity,
                            status: :rejected,
                            reason: {:unknown_activity, "dance"}
                          }}

          assert %{
                   select:
                     %{
                       failure: {:unknown_activity, "dance"},
                       retry: %{failures: 1, ticks: first}
                     } = select
                 } =
                   settled(body, runtime)

          assert first in 600..1800
          assert nil == Selector.current(select)
          refute_received {:command, _}

          # —— 第 4 次：发问失败后的退避。树在下一个观察（tick 1205）就重发，Runtime 留到 1205 + 抽到的退避：
          # 期望的到期 tick 用 select.retry 里抽到的值算（不读 select_wait 自己的 due_tick），卡精确边界——
          # 1205 + first − 1 还没问，1205 + first 已问；“仍固定 600 / 写死 base”的实现在这里对不上。
          # 这次 HTTP 出错 → 显式失败，树不崩。
          event(body, {:observation, observation(1205, cid)})
          due = 1205 + first

          assert %{select_wait: %{trigger: "retry", pause_ticks: ^first, due_tick: ^due}} =
                   settled(body, runtime)

          event(body, {:observation, observation(due - 1, cid)})
          assert %{select_wait: %{due_tick: ^due}} = settled(body, runtime)
          refute_received {:jev_request, _, _}

          event(body, {:observation, observation(due, cid)})
          assert_receive {:jev_request, worker, _}
          send(worker, {:jev_reply, {:error, {503, "busy"}}})

          assert_receive {:runtime_outcome,
                          %{
                            id: 6,
                            verb: :choose_activity,
                            status: :rejected,
                            reason: {503, "busy"}
                          }}

          # 连续第二次失败：退避在 [600, min(7200, 3 × 第一次)]。
          assert %{select: %{retry: %{failures: 2, ticks: second}}} = settled(body, runtime)
          assert second in 600..min(7200, 3 * first)

          # —— 第 5 次：同样卡精确边界（重发在 due + 1），到期后照常执行被选中的分支。
          event(body, {:observation, observation(due + 1, cid)})
          due2 = due + 1 + second

          assert %{select_wait: %{trigger: "retry", pause_ticks: ^second, due_tick: ^due2}} =
                   settled(body, runtime)

          event(body, {:observation, observation(due2 - 1, cid)})
          assert %{select_wait: %{due_tick: ^due2}} = settled(body, runtime)
          refute_received {:jev_request, _, _}

          event(body, {:observation, observation(due2, cid)})
          assert_receive {:jev_request, worker, request}
          # 失败的活动只记了一次。
          assert request.state =~
                   "Recent activities: Oldest first. alpha_build_south: completed. " <>
                     "zeta_build_north: failed (build: something else was already in the place where it had to go)."

          send(worker, {:jev_reply, answer("alpha_build_south", 0.55)})

          assert_receive {:command,
                          %{id: {:skill, 8, 1}, verb: :prefab_place, anchor: {80, 8, 8}}}

          # 一次成功即复位：失败原因与退避都清掉。
          assert %{select: %{failure: nil, retry: nil} = select, select_wait: nil} =
                   settled(body, runtime)

          assert "alpha_build_south" == Selector.current(select)
          refute_received {:command, _}
          send(self(), {:dues, first, second, due, due2})
        end)

      assert_received {:dues, first, second, due, due2}

      # 召回耗时是 Life 量的并行墙钟（替身立即返回，数值随运行而变）。
      candidates = "candidates=zeta_build_north,alpha_build_south,rest_at_home"

      assert log =~
               ~r/npc_select cid=#{cid} trigger=start #{candidates} chosen=alpha_build_south confidence=0.21 latency_ms=\d+ recall_ms=\d+ model=jev-test/

      assert log =~
               ~r/npc_select cid=#{cid} trigger=completed #{candidates} chosen=zeta_build_north confidence=0.9 latency_ms=\d+ recall_ms=\d+ model=jev-test/

      assert log =~
               ~r/npc_select cid=#{cid} trigger=retry #{candidates} chosen=alpha_build_south confidence=0.55 latency_ms=\d+ recall_ms=\d+ model=jev-test/

      # 失败行的格式是长跑判定解析器的契约（`.demo/observe/npc-slice4-20261118/run.py` 的 SELECT_FAILED，按行尾锚定）：
      # 只有 cid 与 reason，不带别的字段。
      cid_text = "#{cid}"

      assert [
               [_, ^cid_text, ~s({:unknown_activity, "dance"})],
               [_, ^cid_text, ~s({503, "busy"})]
             ] = Regex.scan(~r/npc_select_failed cid=(\d+) reason=(.*)$/m, log)

      # 等过的三次各一行等待与一行放行：活动失败 1200 tick；两次退避的数值就是 select.retry 抽到的。
      assert log =~
               "npc_select_wait cid=#{cid} trigger=failed failures=0 pause_ticks=1200 due_tick=1204"

      assert log =~ "npc_select_wait_over cid=#{cid} trigger=failed tick=1204 cause=due"

      assert log =~
               "npc_select_wait cid=#{cid} trigger=retry failures=1 pause_ticks=#{first} due_tick=#{due}"

      assert log =~ "npc_select_wait_over cid=#{cid} trigger=retry tick=#{due} cause=due"

      assert log =~
               "npc_select_wait cid=#{cid} trigger=retry failures=2 pause_ticks=#{second} due_tick=#{due2}"

      assert log =~ "npc_select_wait_over cid=#{cid} trigger=retry tick=#{due2} cause=due"
      # 成功路径（start / completed）不等，没有等待行。
      assert 3 == length(Regex.scan(~r/npc_select_wait cid=/, log))

      # 活动失败 → 发问失败 ×2 → 重问成功：那项失败活动的经历在 Life 持久行里恰好一条（重问带同一份报告，不重复交）。
      row = DataService.NpcMemory.get(cid, "life", "state")
      episodes = row["pending"] ++ Enum.flat_map(row["fragments"], & &1["episodes"])
      assert 1 == Enum.count(episodes, &(&1["text"] =~ ~s|I did "zeta_build_north"|))

      # 三次成功、两次失败，各一行。
      assert 3 == length(Regex.scan(~r/npc_select cid=/, log))
      assert 2 == length(Regex.scan(~r/npc_select_failed cid=/, log))
    end

    # 重问节奏的交互与经历（召回隔离决策稿 D-3c 2026-11-20，评审 S4 / S5）：活动以失败结束后的间隔里被直呼 → 立即发问
    # （`Selector.ask_when_addressed?/1`；没有正在做的活动，不起回合，这次发问就是响应）；那项活动的经历在收到
    # choose_activity 时就交给 Life，间隔里靠近的人不算进它。
    test "a direct address during the wait after a failed activity asks at once; the wait does not leak into its experience",
         %{profile: profile, cid: cid} do
      {body, runtime, _recall} = start(profile, cid)
      brann = cid + 2

      near =
        Map.put(observation(5, cid), :entities, [
          %{entity_id: cid, kind: 1, name: "Lin", position: {1.0, 2.0, 3.0}},
          %{entity_id: brann, kind: 0, name: "Brann", position: {4.0, 2.0, 7.0}}
        ])

      log =
        with_runtime_log(fn ->
          event(body, {:observation, observation(1, cid)})
          assert_receive {:jev_request, worker, _}
          send(worker, {:jev_reply, answer("alpha_build_south", 0.9)})
          assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

          # 活动失败；树在 tick 4 发 choose_activity，留到 1204。
          skill_step(body, 2, :rejected, :occupied)
          assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :rejected}}
          event(body, {:observation, observation(4, cid)})

          assert %{select_wait: %{trigger: "failed", due_tick: 1204}} = settled(body, runtime)

          # 经历在收到 choose_activity 时就交给 Life（不等放行）：留着期间它已在持久行里。
          NpcWorld.await(fn ->
            life_episode?(cid, &(&1["text"] =~ ~s|I did "alpha_build_south"|))
          end)

          # 留着期间 Brann 走近：不进那项已结束活动的经历。
          event(body, {:observation, near})
          settled(body, runtime)
          refute_received {:jev_request, _, _}

          # 被直呼：不等 1204，立即发问；没有正在做的活动，不起回合。
          event(body, {:heard, address(cid)})
          assert_receive {:jev_request, _worker, request}

          assert request.state =~
                   "failed (build: something else was already in the place where it had to go)"

          assert %{select_wait: nil, dialogue_turn: nil} = settled(body, runtime)
        end)

      assert log =~ "npc_select_wait_over cid=#{cid} trigger=failed tick=5 cause=addressed"

      assert life_episode?(cid, fn episode ->
               episode["text"] =~ ~s|I did "alpha_build_south"| and
                 episode["text"] =~ "During it: nobody came near."
             end)

      refute life_episode?(cid, fn episode ->
               episode["text"] =~ ~s|I did "alpha_build_south"| and episode["text"] =~ "Brann"
             end)
    end

    # 发问失败的退避期间被直呼不提前（心智多半仍读不到，提前只加压）：留着的那次原样留着，到期才问。
    test "a direct address does not cut a selection backoff short", %{profile: profile, cid: cid} do
      {body, runtime, _recall} = start(profile, cid)

      capture_log(fn ->
        event(body, {:observation, observation(1, cid)})
        assert_receive {:jev_request, worker, _}
        send(worker, {:jev_reply, {:error, {503, "busy"}}})
        assert_receive {:runtime_outcome, %{id: 1, verb: :choose_activity, status: :rejected}}

        event(body, {:observation, observation(2, cid)})
        assert %{select: %{retry: %{ticks: ticks}}} = settled(body, runtime)
        due = 2 + ticks
        assert %{select_wait: %{trigger: "retry", due_tick: ^due}} = settled(body, runtime)

        event(body, {:heard, address(cid)})
        assert %{select_wait: %{trigger: "retry", due_tick: ^due}} = settled(body, runtime)
        refute_received {:jev_request, _, _}

        event(body, {:observation, observation(due, cid)})
        assert_receive {:jev_request, _worker, _}
      end)
    end

    # 观察的 tick 比上一次看到的还小（会话重建、换了钟）：原到期 tick 不在同一条钟上，按剩余等待重算——
    # 新到期 = 当前 tick + (原到期 − 回退前最后看到的 tick)，既不卡住、也不提前放行。
    test "an observation tick going backwards rebases the wait on what was left", %{
      profile: profile,
      cid: cid
    } do
      {body, runtime, _recall} = start(profile, cid)

      log =
        with_runtime_log(fn ->
          event(body, {:observation, observation(10, cid)})
          assert_receive {:jev_request, worker, _}
          send(worker, {:jev_reply, {:error, {503, "busy"}}})
          assert_receive {:runtime_outcome, %{id: 1, verb: :choose_activity, status: :rejected}}

          event(body, {:observation, observation(11, cid)})
          assert %{select: %{retry: %{ticks: ticks}}} = settled(body, runtime)
          # 已等了 100 tick，还剩 ticks − 100（ticks ≥ 600）。
          event(body, {:observation, observation(111, cid)})
          left = ticks - 100

          # 钟回到 5：从 5 起再等剩余的 left。
          event(body, {:observation, observation(5, cid)})
          due = 5 + left

          assert %{select_wait: %{trigger: "retry", pause_ticks: ^left, due_tick: ^due}} =
                   settled(body, runtime)

          event(body, {:observation, observation(due - 1, cid)})
          assert %{select_wait: %{due_tick: ^due}} = settled(body, runtime)
          refute_received {:jev_request, _, _}

          event(body, {:observation, observation(due, cid)})
          assert_receive {:jev_request, _worker, _}
          assert %{select_wait: nil} = settled(body, runtime)
          send(self(), {:rebased, left, due})
        end)

      assert_received {:rebased, left, due}

      assert log =~
               "npc_select_wait cid=#{cid} trigger=retry failures=1 pause_ticks=#{left} due_tick=#{due} rebased=true"

      assert log =~ "npc_select_wait_over cid=#{cid} trigger=retry tick=#{due} cause=due"
    end

    # 末轮 B：刚结束那项活动的经历保存失败，不等放行，立即以失败结束（按发问失败退避）；Life 保留同一输入，之后照常提交。
    test "a failed save of the ended activity rejects the selection at once, without waiting for the release",
         %{profile: profile, cid: cid} do
      :ets.new(ControlledStore, [:named_table, :public])
      {body, runtime, _recall} = start(profile, cid, %{memory: ControlledStore})

      capture_log(fn ->
        event(body, {:observation, observation(1, cid)})
        assert_receive {:jev_request, worker, _}
        send(worker, {:jev_reply, answer("alpha_build_south", 0.9)})
        assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

        :ets.insert(ControlledStore, {cid, self(), ~s|I did "alpha_build_south"|, :refuse})
        skill_step(body, 2, :rejected, :occupied)
        assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :rejected}}

        # 活动失败 → choose_activity 在 tick 4 留到 1204；保存被拒 → 不等 1204，立即 rejected。
        event(body, {:observation, observation(4, cid)})
        assert_receive {:save_refused, ^cid}, 5_000

        assert_receive {:runtime_outcome,
                        %{
                          id: 3,
                          verb: :choose_activity,
                          status: :rejected,
                          reason: {:memory_unavailable, :write_denied}
                        }},
                       5_000

        refute_received {:jev_request, _, _}

        assert %{select: %{failure: {:memory_unavailable, :write_denied}, retry: %{failures: 1}}} =
                 settled(body, runtime)

        # Life 保留同一输入、轮询时照常提交。
        NpcWorld.await(fn ->
          life_episode?(cid, &(&1["text"] =~ ~s|I did "alpha_build_south"|))
        end)
      end)
    end

    # 末轮 G：直呼时 worker 还在保存经历（Life 的写入被扣住）：放行已发出，但发问仍在经历保存之后才发生。
    test "an address while the ended activity is still being saved asks only after the save", %{
      profile: profile,
      cid: cid
    } do
      :ets.new(ControlledStore, [:named_table, :public])
      {body, runtime, _recall} = start(profile, cid, %{memory: ControlledStore})

      capture_log(fn ->
        event(body, {:observation, observation(1, cid)})
        assert_receive {:jev_request, worker, _}
        send(worker, {:jev_reply, answer("alpha_build_south", 0.9)})
        assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

        :ets.insert(ControlledStore, {cid, self(), ~s|I did "alpha_build_south"|, :hold})
        skill_step(body, 2, :rejected, :occupied)
        assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :rejected}}
        event(body, {:observation, observation(4, cid)})
        assert_receive {:save_held, writer}, 5_000
        # 第一次发问的召回消息先清掉，下面只看这一次。
        flush_recalls()

        # 被直呼：放行（活动失败的间隔可提前），但经历还没存完，不读心智、不问 Jev。
        event(body, {:heard, address(cid)})
        assert %{select_wait: nil} = settled(body, runtime)
        refute_receive {:jev_request, _, _}, 200
        refute_received {:recall_called, _, _}
        refute life_episode?(cid, &(&1["text"] =~ ~s|I did "alpha_build_south"|))

        # 放开写入：先存下经历，再发问。
        send(writer, :release_save)
        assert_receive {:jev_request, _worker, request}, 5_000
        assert life_episode?(cid, &(&1["text"] =~ ~s|I did "alpha_build_south"|))

        assert request.state =~
                 "failed (build: something else was already in the place where it had to go)"
      end)
    end

    # 末轮 F：回合在途时活动自己失败结束（choose_activity 留在 1200 tick 的间隔里），回合随后决定停下——无可停之事，这次停下作废；
    # 但它是对一次直呼的响应，按同一条规则（`Selector.ask_when_addressed?/1`）放行发问。
    @tag :dialogue_turn
    test "a turn that decides to stop after the activity already failed releases the waiting selection",
         %{profile: profile, cid: cid} do
      {body, runtime, _recall} = start(profile, cid)

      log =
        with_runtime_log(fn ->
          event(body, {:observation, observation(1, cid)})
          assert_receive {:jev_request, worker, _}
          send(worker, {:jev_reply, answer("alpha_build_south", 0.9)})
          assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

          # 活动进行中被直呼：起回合（回合 worker 问 Jev，先不答）。
          event(body, {:heard, address(cid)})
          assert_receive {:jev_request, turn, _}

          # 回合决定期间活动自己失败：choose_activity 留到 1204。回合在途时再来的直呼只记 dropped、不放行。
          skill_step(body, 2, :rejected, :occupied)
          assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :rejected}}
          event(body, {:observation, observation(4, cid)})
          event(body, {:heard, address(cid, 2, "Still there?")})
          assert %{select_wait: %{trigger: "failed", due_tick: 1204}} = settled(body, runtime)
          refute_received {:jev_request, _, _}

          # 回合决定停下去做 rest_at_home：没有可停的活动 → 作废，并放行留着的发问。
          send(turn, {:jev_reply, answer("rest_at_home", 0.8)})
          assert_receive {:jev_request, _worker, request}, 5_000

          assert request.state =~
                   "failed (build: something else was already in the place where it had to go)"

          assert %{select_wait: nil, dialogue_turn: nil} = settled(body, runtime)
        end)

      assert log =~ "event=dropped"
      assert log =~ "event=failed reason=:no_activity_to_stop"
      assert log =~ "npc_select_wait_over cid=#{cid} trigger=failed tick=4 cause=addressed"
    end

    test "a selection worker that dies without an answer is an explicit failure", %{
      profile: profile,
      cid: cid
    } do
      {body, runtime, _recall} = start(profile, cid)

      capture_log(fn ->
        event(body, {:observation, observation(1, cid)})
        assert_receive {:jev_request, worker, request}
        Process.exit(worker, :kill)

        assert_receive {:runtime_outcome,
                        %{
                          id: 1,
                          verb: :choose_activity,
                          status: :rejected,
                          reason: {:select_worker_failed, :killed}
                        }}

        # 问过什么在请求发出前就记下了：worker 没交结果也读得到。
        assert %{select: %{failure: {:select_worker_failed, :killed}, asked: %{state: state}}} =
                 settled(body, runtime)

        assert state == request.state
      end)
    end

    # 薄片一 S1-B 的接缝：World 里真的发生“我放的一格被别人破坏”之后，下一次发问的 state 里出现对应的情绪、关系与
    # 近期经历；刚结束的活动是一条经历；选择器自己的往来（choose_activity）不是经历；记忆读不到 → 这次不问 Jev。
    @tag timeout: 120_000
    test "a real world event reaches the next question through Life; an unreadable memory fails the selection explicitly",
         %{profile: profile, cid: cid, fixture: fixture} do
      {body, runtime, recall} = start(profile, cid)
      brann = cid + 10
      # Brann 在 (4, 2, 7)，离自己 (1, 2, 3) 5.0 米。
      near = fn tick ->
        Map.put(observation(tick, cid), :entities, [
          %{entity_id: cid, kind: 1, name: "Lin", position: {1.0, 2.0, 3.0}},
          %{entity_id: brann, kind: 0, name: "Brann", position: {4.0, 2.0, 7.0}}
        ])
      end

      # 附近只有 Brann、还没有我的建筑：两路——Brann 一路、未了与感受一路。
      brann_route = person_route(brann, "Brann")
      queries = [brann_route, @open_route]

      # 两路各收到一次描述（并行，到达次序不定）。
      recalled_both = fn ->
        assert_receive {:recall_called, _, ^brann_route}
        assert_receive {:recall_called, _, @open_route}
      end

      log =
        capture_log([level: :info], fn ->
          # —— 第 1 次：什么都还没发生。state 全文手写：情绪、近期经历为空；认识来自缓存；空 bank 的召回为空是正常结果。
          # 首行 Now 是 Runtime 写进观察的游戏钟，随运行时刻而变，只断言句型。
          event(body, {:observation, near.(1)})
          recalled_both.()
          assert_receive {:jev_request, worker, request}

          [now, rest] = String.split(request.state, "\n", parts: 2)
          assert now =~ ~r/\ANow: It is (morning|afternoon|evening|night), \d\d:\d\d\.\z/

          assert "Character: Lin, a builder. Personality: very bold. Personal: Keeps promises.\n" <>
                   "Feelings and relationships: Nothing notable.\n" <>
                   "What just happened: Nothing new.\n" <>
                   "What I remember: My own memories and beliefs; they may be out of date and are not " <>
                   "current world facts.\n- Belief (self): I am a careful builder.\n" <>
                   "Current situation: Standing at x=1.0, z=3.0 (height 2.0). " <>
                   "Nearby: Brann (player, actor #{brann}, 5.0 m away). Inventory: not checked yet.\n" <>
                   "Recent activities: None yet." == rest

          # observe 读得到这次问的全文、各路召回的描述与并行耗时。
          assert %{
                   select: %{
                     asked: %{state: asked, recall_queries: ^queries, recall_ms: recall_ms}
                   }
                 } =
                   settled(body, runtime)

          assert asked == request.state
          assert is_integer(recall_ms) and recall_ms >= 0

          send(worker, {:jev_reply, answer("alpha_build_south", 0.7)})
          assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

          # —— 活动进行中：Brann 破坏了我放的一格（真实 World 事务），Life 按规则接纳。
          ^brann = damage(fixture.world, cid, 1, {4, 64, 8})

          NpcWorld.await(fn ->
            match?({:ok, %{state: %{"evidence" => %{"damage_count" => 1}}}}, Life.observe(cid))
          end)

          # 这次召回带回一条记忆（适配器规范化后的形状）；两路都返回它，合并后只出现一次。没有事件时刻，不写多久以前。
          Agent.update(recall, fn _ ->
            {:ok,
             %{
               results: [
                 %{
                   "id" => "fact-1",
                   "text" => "Brann once carried stone for me.",
                   "type" => "experience",
                   "at_ms" => nil,
                   "tags" => ["actor:#{brann}"]
                 }
               ],
               latency_ms: 5
             }}
          end)

          # —— 第 2 次：活动结束后发问。情绪（刚发生，strong）、关系（一次破坏 −0.35 → Distrusts）、近期经历
          # （先是那次破坏，再是刚结束的活动）、召回都在 state 里。
          skill_step(body, 2, :done, nil)
          assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :done}}
          event(body, {:observation, near.(3)})
          recalled_both.()
          assert_receive {:jev_request, worker, request}

          assert request.state =~
                   "\nFeelings and relationships: Feels strong anger toward Brann (actor #{brann}). " <>
                     "Distrusts Brann (actor #{brann}).\n"

          # 经历里的人按 Life 当时持有的观察写名字（Brann 在观察里）；活动期间 Brann 一直在 5 米处，结束时还在。
          # 句首是按游戏时间写的多久以前，不再是 UTC。
          assert request.state =~
                   ~r/\nWhat just happened: Oldest first\. #{@ago}, Brann \(actor #{brann}\) damaged construction I care about at \(4, 64, 8\), material 11, in world \S+ \(transaction \d+\)\. I feel angry toward this actor; my trust changed\. #{@ago}, I did "alpha_build_south" \(Build the hut on the south plot\.\)\. Result: completed\. During it: Brann \(actor #{brann}\) came within 5 m and was still there at the end\.\n/

          refute request.state =~ "(UTC)"

          assert request.state =~
                   "- Belief (self): I am a careful builder.\n- Recalled: Brann once carried stone for me.\nCurrent situation: "

          assert request.state =~
                   "\nRecent activities: Oldest first. alpha_build_south: completed."

          second = request.state
          send(worker, {:jev_reply, answer("zeta_build_north", 0.8)})
          assert_receive {:command, %{id: {:skill, 4, 1}, verb: :prefab_place}}

          # —— 第 3 次：记忆读不到。不问 Jev，这次选择显式失败；树不崩。
          Agent.update(recall, fn _ -> {:error, :transport_error} end)
          skill_step(body, 4, :done, nil)
          assert_receive {:runtime_outcome, %{id: 4, verb: :build, status: :done}}
          event(body, {:observation, near.(4)})
          assert_receive {:recall_called, _, ^brann_route}

          assert_receive {:runtime_outcome,
                          %{
                            id: 5,
                            verb: :choose_activity,
                            status: :rejected,
                            reason: {:mind_unavailable, :transport_error}
                          }}

          refute_received {:jev_request, _, _}
          refute_received {:command, _}

          # 没有发问：observe 里留的仍是上一次问的全文。
          assert %{
                   select: %{
                     failure: {:mind_unavailable, :transport_error},
                     asked: %{state: ^second}
                   }
                 } =
                   settled(body, runtime)

          assert {:ok, %{recall: %{status: :failed, error: :transport_error}}} = Life.observe(cid)

          # —— 第 4 次：退避到期后照常再问（树在 tick 5 重发；首次退避在 [600, 1800] tick，1805 时一定已问）；
          # 记忆读得到了，照常问 Jev。
          Agent.update(recall, fn _ -> {:ok, %{results: [], latency_ms: 4}} end)

          # 上一次失败时可能有一路还没发出就停下了：先清掉它留下的消息，再看这一次的两路。
          flush_recalls()
          event(body, {:observation, near.(5)})
          event(body, {:observation, near.(1805)})
          recalled_both.()
          assert_receive {:jev_request, worker, request}

          # 两项已结束的活动各是一条经历，重问没有重复记；四次 choose_activity 的往来一条也不在里面。
          assert request.state =~
                   ~r/I did "alpha_build_south" \(Build the hut on the south plot\.\)\. Result: completed\. During it: Brann \(actor #{brann}\) came within 5 m and was still there at the end\. #{@ago}, I did "zeta_build_north" \(Build the hut on the north plot\.\)\. Result: completed\. During it: Brann \(actor #{brann}\) came within 5 m and was still there at the end\.\nWhat I remember/

          refute request.state =~ "choose_activity"
          send(worker, {:jev_reply, answer("alpha_build_south", 0.6)})

          # 命令号逐个递增：1 选、2 建、3 选、4 建、5 选（失败）、6 重选 → 这次的技能调用是 7。
          assert_receive {:command,
                          %{id: {:skill, 7, 1}, verb: :prefab_place, anchor: {80, 8, 8}}}
        end)

      # Life 手里的经历恰好三条：一次破坏、两项活动。
      assert {:ok,
              %{pending_episodes: 3, pending_fragments: 0, unsaved_experiences: 0, error: nil}} =
               Life.observe(cid)

      # 三条经历的 tags：登记的地名（只有 alpha_build_south 登记了）与期间靠近过的 Brann 都进了活动经历——
      # 注册参数 → Selector → Runtime → Life 的真实接缝。
      assert [
               ["kind:event", "actor:#{brann}"],
               ["kind:activity", "actor:#{brann}", "place:the south plot"],
               ["kind:activity", "actor:#{brann}"]
             ] ==
               Enum.map(DataService.NpcMemory.get(cid, "life", "state")["pending"], & &1["tags"])

      assert log =~
               ~r/npc_select cid=#{cid} trigger=completed \S+ chosen=zeta_build_north confidence=0.8 latency_ms=\d+ recall_ms=\d+ model=jev-test/

      assert log =~ "npc_select_failed cid=#{cid} reason={:mind_unavailable, :transport_error}\n"

      assert log =~
               ~r/npc_select cid=#{cid} trigger=retry \S+ chosen=alpha_build_south confidence=0.6 latency_ms=\d+ recall_ms=\d+ model=jev-test/
    end

    # K-0 复测后用户定：对人的登记项由生成器按人展开、可点名（`Offers.people/2`）。真实 World 里 Brann 拆了我放的一格 →
    # Life 按规则把对他的信任降到 −0.35（Distrusts）→ 下一次发问时他成为 `confront:<cid>` 候选（排在登记项之后、判据写明是他），
    # 之前没有；选中后 travel 的参数恰是发问那一刻冻结的身份与代次（Runtime → 树的冻结路径与说话项同一条），之后待登记的 60 tick；
    # 交给 Life 的经历带种类与对象。他再来话时，对话回合的候选里 `confront:<cid>` 仍在，`speak_to:<cid>` 只有 reply 那一项。
    # 不证明：真实身体走过去（travel 用只测试的探针替身，只记下参数）。
    @tag timeout: 120_000
    test "a real wrecking makes the wrecker a named person candidate; choosing it travels to the frozen identity",
         %{cid: cid, fixture: fixture} do
      confront = %{
        "name" => "confront",
        "criterion" => "Face the person I distrust.",
        "person" => "distrusted",
        "stay_ticks" => 60
      }

      profile =
        stub_profile(%{@params | "activities" => @params["activities"] ++ [confront]})
        |> put_in([:skills, :travel], %{module: TravelProbe, owner: self()})

      {body, runtime, _recall} = start(profile, cid)
      brann = cid + 10

      # Brann 在 5 米外，代次 5（观察的形状同 `Body.observe/1`：每人带 entity_epoch）。
      near = fn tick ->
        Map.put(observation(tick, cid), :entities, [
          %{entity_id: cid, entity_epoch: 1, kind: 1, name: "Lin", position: {1.0, 2.0, 3.0}},
          %{entity_id: brann, entity_epoch: 5, kind: 0, name: "Brann", position: {4.0, 2.0, 7.0}}
        ])
      end

      criteria = fn request ->
        Jason.decode!(Jason.encode!(request), objects: :ordered_objects)["questions"]["activity"][
          "criteria"
        ].values
      end

      # —— 第 1 次：还没有人得罪过我，对人的登记项一个候选也没有（也没有不点名的 confront）。
      event(body, {:observation, near.(1)})
      assert_receive {:jev_request, worker, request}, 10_000
      names = Enum.map(criteria.(request), &elem(&1, 0))
      refute Enum.any?(names, &String.starts_with?(&1, "confront"))
      send(worker, {:jev_reply, answer("alpha_build_south", 0.7)})
      assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

      # —— Brann 拆了我放的一格（真实 World 事务），Life 按规则接纳。
      ^brann = damage(fixture.world, cid, 1, {4, 64, 8})

      NpcWorld.await(fn ->
        match?({:ok, %{state: %{"evidence" => %{"damage_count" => 1}}}}, Life.observe(cid))
      end)

      # —— 第 2 次：他成为点名的候选，紧接在登记项之后。
      skill_step(body, 2, :done, nil)
      assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :done}}
      event(body, {:observation, near.(3)})
      assert_receive {:jev_request, worker, request}, 10_000
      assert request.state =~ "Distrusts Brann (actor #{brann})."

      assert [
               {"zeta_build_north", _},
               {"alpha_build_south", _},
               {"rest_at_home", _},
               {option, criterion} | _
             ] = criteria.(request)

      assert option == "confront:#{brann}"
      assert criterion == "Face the person I distrust. That person is Brann (actor #{brann})."

      send(worker, {:jev_reply, answer(option, 0.8)})
      assert_receive {:travel_args, %{"entity_id" => ^brann, "entity_epoch" => 5} = args}, 5_000
      assert map_size(args) == 2
      assert_receive {:runtime_outcome, %{id: 4, verb: :travel, status: :done}}

      # 停留到期（tick 200 已过 3 + 60），树在下一个事件从根重来、再问（停留的精确 tick 由纯树用例锁定）。
      event(body, {:observation, near.(4)})
      event(body, {:observation, near.(200)})
      event(body, {:observation, near.(201)})
      assert_receive {:jev_request, worker, request}, 10_000

      assert request.state =~
               "\nRecent activities: Oldest first. alpha_build_south: completed. confront:#{brann}: completed."

      # 交给 Life 的活动经历（`Selector.experience/1`）：种类 = 登记名、对象 = 这个人（日计划按种类 + 对象记账的那一份）。
      assert %{activity: ^option, kind: "confront", object: %{"actor" => ^brann}} =
               Selector.experience(settled(body, runtime).select)

      # —— Brann 来话（对话回合，决策稿 2026-11-18-npc-dialogue-lane-decision.md §3.2）：回合只换掉对他的说话候选
      # （由 reply 代替，排最后），对他的 `confront:<cid>` 照样在列——两者都冻结了同一个 `target`，按种类分开。
      send(worker, {:jev_reply, answer("alpha_build_south", 0.7)})
      assert_receive {:command, %{verb: :prefab_place}}

      event(body, {:heard, %{address(cid) | speaker_id: brann, speaker_name: "Brann"}})
      assert_receive {:jev_request, turn, request}, 10_000
      turn_options = criteria.(request)

      assert {option, criterion} in turn_options
      reply_option = "speak_to:#{brann}"

      assert [{^reply_option, "Stop what I am doing, go over to Brann and talk with them."}] =
               Enum.filter(turn_options, &String.starts_with?(elem(&1, 0), "speak_to:"))

      assert {^reply_option, _} = List.last(turn_options)
      send(turn, {:jev_reply, answer("keep_working_silently", 0.8)})
    end

    defp flush_recalls do
      receive do
        {:recall_called, _, _} -> flush_recalls()
      after
        0 -> :ok
      end
    end

    # 有我的建筑、附近三个人 → 四路（近的两人各一路、建筑一路、未了与感受一路）。Hindsight 替身把每一路停住，由测试逐路放行：
    # 同时在途的不超过三路；任何一路失败，整次心智读不到，这次选择显式失败、不问 Jev；之后全部成功时 observe 读得到四路的描述。
    # 定义只有一格石料，以 “small hut” 为名发布并由本 NPC 放下（同上一用例的做法）；Brann 5 米、Mara 13 米、Tobin 20 米。
    @tag timeout: 120_000
    test "four recall routes run at most three at a time; one failing route fails the whole selection",
         %{profile: profile, cid: cid, fixture: fixture} do
      {body, runtime, recall} = start(profile, cid)
      world = fixture.world
      [brann, mara, tobin] = [cid + 10, cid + 11, cid + 12]

      hut =
        VoxelRegion.Prefab.encode(%{
          cells: [],
          macro_cells: [{{0, 0, 0}, 11}],
          children: [],
          attachments: []
        })

      {:ok, id} =
        World.publish_prefab(world, NpcWorld.actor(cid + 20, {0.0, 0.0, 0.0}), hut, "small hut")

      {:ok, _} = World.material_supply(world, cid, "selector-routes-supply", %{11 => 1024})

      {:ok, _} =
        World.prefab_intent(
          world,
          NpcWorld.actor(cid, {4.5, 65.5, 8.5}),
          :voxel_prefab_place_v1,
          %{
            definition_id: id,
            anchor: {32, 512, 64},
            orientation: 0,
            client_intent_seq: 1
          }
        )

      NpcWorld.await(fn ->
        match?({:ok, %{state: %{"buildings" => [%{"name" => "small hut"}]}}}, Life.observe(cid))
      end)

      crowd = fn tick ->
        Map.put(observation(tick, cid), :entities, [
          %{entity_id: cid, kind: 1, name: "Lin", position: {1.0, 2.0, 3.0}},
          %{entity_id: tobin, kind: 0, name: "Tobin", position: {1.0, 2.0, 23.0}},
          %{entity_id: mara, kind: 1, name: "Mara", position: {1.0, 14.0, 8.0}},
          %{entity_id: brann, kind: 0, name: "Brann", position: {4.0, 2.0, 7.0}}
        ])
      end

      routes = [
        person_route(brann, "Brann"),
        person_route(mara, "Mara"),
        building_route("small hut"),
        @open_route
      ]

      ok = {:ok, %{results: [], latency_ms: 1}}

      capture_log(fn ->
        Agent.update(recall, fn _ -> :held end)
        event(body, {:observation, crowd.(1)})

        # 三路同时在途，第四路要等其中一路结束才发出。
        first =
          for _ <- 1..3 do
            assert_receive {:recall_called, pid, description}, 5000
            {pid, description}
          end

        refute_receive {:recall_called, _, _}, 300

        # 放行 Brann 一路（成功）→ 第四路发出。
        {brann_pid, _} = Enum.find(first, fn {_, d} -> d == hd(routes) end)
        send(brann_pid, {:recall_reply, ok})
        assert_receive {:recall_called, fourth_pid, fourth}, 5000
        assert Enum.sort(routes) == Enum.sort([fourth | Enum.map(first, &elem(&1, 1))])

        # 建筑一路失败，其余成功 → 整次失败。
        for {pid, description} <- [{fourth_pid, fourth} | first], pid != brann_pid do
          send(
            pid,
            {:recall_reply,
             if(description == building_route("small hut"),
               do: {:error, :service_failed},
               else: ok
             )}
          )
        end

        assert_receive {:runtime_outcome,
                        %{
                          verb: :choose_activity,
                          status: :rejected,
                          reason: {:mind_unavailable, :service_failed}
                        }},
                       5000

        refute_received {:jev_request, _, _}

        assert {:ok,
                %{
                  recall: %{
                    status: :failed,
                    error: :service_failed,
                    query: ~s|What has happened at my building "small hut"?|
                  }
                }} =
                 Life.observe(cid)

        # 退避到期后重问（树在 tick 2 重发；首次退避在 [600, 1800] tick，1802 时一定已问）；
        # 四路都成功：照常问 Jev，observe 里是按优先级排好的四路描述。
        Agent.update(recall, fn _ -> ok end)
        flush_recalls()
        event(body, {:observation, crowd.(2)})
        event(body, {:observation, crowd.(1802)})
        assert_receive {:jev_request, _worker, request}, 5000
        assert request.state =~ ~s|My building "small hut" at (4, 64, 8) is standing.|
        assert %{select: %{asked: %{recall_queries: ^routes}}} = settled(body, runtime)
      end)
    end

    # 被破坏的是我整体放下的一座已发布建筑的一部分：经历原文要说得出是哪座（名字来自 World 的发布元信息）。
    # 定义是两格石料 {0,0,0}、{1,0,0}，以 “small hut” 为名发布；锚点微格 (32, 512, 64) = 宏格 (4, 64, 8)（1 宏格 = 8 微格），
    # 所以建筑占 (4, 64, 8) 与 (5, 64, 8)，被打的是前一格。
    @tag timeout: 120_000
    test "damage to a part of a named prefab I placed: the next question names the building",
         %{profile: profile, cid: cid, fixture: fixture} do
      {body, _runtime, _recall} = start(profile, cid)
      world = fixture.world
      brann = cid + 10

      hut =
        VoxelRegion.Prefab.encode(%{
          cells: [],
          macro_cells: [{{0, 0, 0}, 11}, {{1, 0, 0}, 11}],
          children: [],
          attachments: []
        })

      {:ok, id} =
        World.publish_prefab(world, NpcWorld.actor(cid + 20, {0.0, 0.0, 0.0}), hut, "small hut")

      {:ok, _} = World.material_supply(world, cid, "selector-hut-supply", %{11 => 1024})

      {:ok, _} =
        World.prefab_intent(
          world,
          NpcWorld.actor(cid, {4.5, 65.5, 8.5}),
          :voxel_prefab_place_v1,
          %{
            definition_id: id,
            anchor: {32, 512, 64},
            orientation: 0,
            client_intent_seq: 1
          }
        )

      # 第 1 次发问：还没有事发生。
      event(body, {:observation, observation(1, cid)})
      assert_receive {:jev_request, worker, request}
      assert request.state =~ "
What just happened: Nothing new.
"
      send(worker, {:jev_reply, answer("alpha_build_south", 0.7)})
      assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

      # 活动进行中：Brann 打了小屋的一格（真实 World 事务）；Life 按规则接纳。
      ^brann = strike(world, cid, 1, {4, 64, 8})

      NpcWorld.await(fn ->
        match?({:ok, %{state: %{"evidence" => %{"damage_count" => 1}}}}, Life.observe(cid))
      end)

      # 关心格记下了建筑的名字。
      assert {:ok,
              %{
                state: %{
                  "concerns" => %{"4,64,8" => %{"building" => "small hut", "damaged" => true}}
                }
              }} =
               Life.observe(cid)

      # 第 2 次发问：近期经历一栏。多久以前、世界身份、事务号是运行时的值，换成占位后整栏与手写的句子逐字相同。
      # Brann 不在观察里（观察的 entities 为空）：人写 `actor <cid>`；活动期间观察里没有别人：nobody came near。
      skill_step(body, 2, :done, nil)
      assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :done}}
      event(body, {:observation, observation(3, cid)})
      assert_receive {:jev_request, _worker, request}

      [happened] = Regex.run(~r/^What just happened: .*$/m, request.state)

      assert "What just happened: Oldest first. " <>
               "<ago>, actor #{brann} damaged part of the building \"small hut\" that I built, at (4, 64, 8), " <>
               "material 11, in world <w> (transaction <n>); the building is still standing. " <>
               "I feel angry toward this actor; my trust changed. " <>
               "<ago>, I did \"alpha_build_south\" (Build the hut on the south plot.). Result: completed. " <>
               "During it: nobody came near." ==
               happened
               |> String.replace(~r/#{@ago}, /, "<ago>, ")
               |> String.replace(
                 ~r/in world \S+ \(transaction \d+\)/,
                 "in world <w> (transaction <n>)"
               )
    end

    # 我放下一座有名字的建筑 → 发问的处境说它还在 → 另一角色经正常入口（镐的拆卸）把它整座拆掉 → 下一次发问的经历写
    # 整座移除的标准句，处境说它没了。定义只有一格石料 {0,0,0}，以 “small hut” 为名发布；锚点微格 (32, 512, 64) =
    # 宏格 (4, 64, 8)（1 宏格 = 8 微格），这一格就是整座建筑，拆下它根实例就没了。实例身份 = {放下它的事务序号, 0}。
    # 期望句子手写（标准描述表 `:removed` 与处境句，原文同离线对照 s1c_diag.py 的 WHOLE_ALT、SIT_GONE）。
    @tag :building_required_place
    @tag timeout: 120_000
    test "a named building I placed disappears from feasible guarding choices after removal",
         %{profile: profile, cid: cid, fixture: fixture} do
      [north, south, rest] = profile.activities

      guard = %{
        name: "guard_hut",
        criterion: "Stand beside the small hut and keep an eye on it.",
        run: {:place, [4, 8], 120},
        place_name: "home",
        requires_building: "small hut"
      }

      profile = %{profile | activities: [north, guard, south, rest]}
      {body, _runtime, _recall} = start(profile, cid)
      world = fixture.world

      hut =
        VoxelRegion.Prefab.encode(%{
          cells: [],
          macro_cells: [{{0, 0, 0}, 11}],
          children: [],
          attachments: []
        })

      {:ok, id} =
        World.publish_prefab(world, NpcWorld.actor(cid + 20, {0.0, 0.0, 0.0}), hut, "small hut")

      {:ok, _} = World.material_supply(world, cid, "selector-hut-supply", %{11 => 1024})

      {:ok, placed} =
        World.prefab_intent(
          world,
          NpcWorld.actor(cid, {4.5, 65.5, 8.5}),
          :voxel_prefab_place_v1,
          %{
            definition_id: id,
            anchor: {32, 512, 64},
            orientation: 0,
            client_intent_seq: 1
          }
        )

      # Life 从自己放下的那条 World 事件记下这座建筑（记忆，不是现状）。
      NpcWorld.await(fn ->
        match?(
          {:ok,
           %{
             state: %{
               "buildings" => [
                 %{"name" => "small hut", "instance" => [^placed, 0], "anchor" => [4, 64, 8]}
               ]
             }
           }},
          Life.observe(cid)
        )
      end)

      # 第 1 次发问：现查 World，它在。
      event(body, {:observation, observation(1, cid)})
      assert_receive {:jev_request, worker, request}

      assert ["zeta_build_north", "guard_hut", "alpha_build_south", "rest_at_home"] ==
               Enum.map(request.questions.activity.criteria.values, &elem(&1, 0))

      assert [
               ~s|Current situation: Standing at x=1.0, z=3.0 (height 2.0). Nobody else is nearby. | <>
                 ~s|My building "small hut" at (4, 64, 8) is standing. Inventory: not checked yet.|
             ] ==
               Regex.run(~r/^Current situation: .*$/m, request.state)

      send(worker, {:jev_reply, answer("alpha_build_south", 0.7)})
      assert_receive {:command, %{id: {:skill, 2, 1}, verb: :prefab_place}}

      # 活动进行中：Brann 拆掉这一格（真实 World 事务），整座没了。
      brann = strike(world, cid, 1, {4, 64, 8}, 2)
      assert {:error, :instance_not_found} = World.instance_cells(world, {placed, 0})

      NpcWorld.await(fn ->
        match?({:ok, %{state: %{"evidence" => %{"damage_count" => 1}}}}, Life.observe(cid))
      end)

      # 第 2 次发问。多久以前、世界身份、事务号是运行时的值，换成占位后与手写的句子逐字相同。
      skill_step(body, 2, :done, nil)
      assert_receive {:runtime_outcome, %{id: 2, verb: :build, status: :done}}
      event(body, {:observation, observation(3, cid)})
      assert_receive {:jev_request, worker, request}

      assert ["zeta_build_north", "alpha_build_south", "rest_at_home"] ==
               Enum.map(request.questions.activity.criteria.values, &elem(&1, 0))

      [happened] = Regex.run(~r/^What just happened: .*$/m, request.state)
      [situation] = Regex.run(~r/^Current situation: .*$/m, request.state)

      assert "What just happened: Oldest first. " <>
               "<ago>, actor #{brann} removed the entire building \"small hut\" that I built, at (4, 64, 8), " <>
               "material 11, in world <w> (transaction <n>); the building no longer exists. " <>
               "I feel angry toward this actor; my trust changed. " <>
               "<ago>, I did \"alpha_build_south\" (Build the hut on the south plot.). Result: completed. " <>
               "During it: nobody came near." ==
               happened
               |> String.replace(~r/#{@ago}, /, "<ago>, ")
               |> String.replace(
                 ~r/in world \S+ \(transaction \d+\)/,
                 "in world <w> (transaction <n>)"
               )

      assert ~s|Current situation: Standing at x=1.0, z=3.0 (height 2.0). Nobody else is nearby. | <>
               ~s|My building "small hut" at (4, 64, 8) is gone. Inventory: not checked yet.| ==
               situation

      send(worker, {:jev_reply, answer("guard_hut", 0.9)})

      assert_receive {:runtime_outcome,
                      %{
                        verb: :choose_activity,
                        status: :rejected,
                        reason: {:unknown_activity, "guard_hut"}
                      }}

      refute_received {:command, _}
    end

    @tag :building_required_place
    test "missing required buildings with no other candidates rejects without asking Jev",
         %{profile: profile, cid: cid} do
      rest =
        profile.activities
        |> List.last()
        |> Map.put(:requires_building, "small hut")

      {body, _runtime, _recall} = start(%{profile | activities: [rest]}, cid)
      event(body, {:observation, observation(1, cid)})

      assert_receive {:runtime_outcome,
                      %{
                        id: 1,
                        verb: :choose_activity,
                        status: :rejected,
                        reason: :no_feasible_activity
                      }}

      refute_received {:jev_request, _, _}
      refute_received {:command, _}
    end

    test "the first observation waits for the initial models and selects immediately after readiness",
         %{profile: profile, cid: cid} do
      test = self()
      recall = start_supervised!({Agent, fn -> {:ok, %{results: [], latency_ms: 0}} end})

      profile =
        profile
        |> Map.put(:request, fn _, body ->
          send(test, {:jev_request, self(), body})
          answer("rest_at_home", 0.9)
        end)
        |> Map.update!(
          :life,
          &Map.merge(&1, %{hindsight: ColdHindsight, owner: test, recall: recall, poll_ms: 30})
        )

      body = start_supervised!({Body, %{owner: test, profile: profile, cid: cid}})
      assert_receive {:initial_models_held, worker}, 5_000
      event(body, {:observation, observation(1, cid)})
      refute_receive {:runtime_outcome, %{verb: :choose_activity, status: :rejected}}, 200

      send(worker, :release_models)

      assert_receive {:jev_request, _, request}, 2_000
      assert request.state =~ "I am a careful builder."
      assert_receive {:runtime_outcome, %{verb: :choose_activity, status: :done}}, 2_000
    end

    test "without cached models the mind is unreadable: the selection fails explicitly and Jev is not asked",
         %{profile: profile, cid: cid} do
      test = self()

      profile =
        profile
        |> Map.put(:request, fn _, body -> send(test, {:jev_request, self(), body}) end)
        |> Map.update!(:life, &Map.merge(&1, %{hindsight: NoModels, owner: test, poll_ms: 30}))

      capture_log(fn ->
        body = start_supervised!({Body, %{owner: self(), profile: profile, cid: cid}})

        # Life 加载了持久行，但认识读不出来：没有缓存，错误可见。
        NpcWorld.await(fn ->
          match?({:ok, %{state: %{}, cache: nil, error: :transport_error}}, Life.observe(cid))
        end)

        event(body, {:observation, observation(1, cid)})

        assert_receive {:runtime_outcome,
                        %{
                          verb: :choose_activity,
                          status: :rejected,
                          reason:
                            {:mind_unavailable, {:life_models_unavailable, :transport_error}}
                        }}

        refute_received {:jev_request, _, _}
      end)
    end
  end

  # 验收 (a)：同一处境、同一候选表、两张不同的人格卡，top1 不同。
  # 期望在运行前手写：Sella（极友善、很外向、很健谈，讨厌独处）→ 去广场；Hask（很懒、很不活跃，能少做就少做）→ 回家歇着。
  # 两张卡取自调研的 big5.py CARDS；候选的判据对两张卡完全相同，处境是同一份观察（附近没人、背包为空、还没做过任何事），
  # 所以 top1 的差别只能来自人格卡。每张卡问 2 次，串行（并发 1）。
  @tag :live_jev
  @tag timeout: 120_000
  test "the real Jev: the same situation and candidates, two persona cards, different top1" do
    {:ok, _} = Application.ensure_all_started(:ssl)

    jev = %{
      url: System.fetch_env!("TYPESAFE_API_URL"),
      key: NpcServer.Secret.wrap(System.fetch_env!("TYPESAFE_API_KEY")),
      model: System.fetch_env!("TYPESAFE_MODEL"),
      timeout_ms: 10_000
    }

    activities = [
      %{
        name: "gather_stone",
        criterion:
          "Go to the quarry face and cut stone for the building store. Hard, dusty labour, done alone."
      },
      %{
        name: "visit_plaza",
        criterion:
          "Walk to the village plaza and spend a while among the neighbours, chatting with whoever is there."
      },
      %{
        name: "rest_at_home",
        criterion: "Go home and rest quietly indoors for a while. No effort, no company."
      }
    ]

    cards = [
      {"Sella, a weaver",
       %{
         "traits" => %{
           "friendly" => 9,
           "extraverted" => 8,
           "talkative" => 8,
           "kind" => 8,
           "generous" => 8,
           "altruistic" => 8
         },
         "personal" =>
           "Loves gossip and hates being alone. Will drop her own work to help a friend."
       }, "visit_plaza"},
      {"Hask, a farmhand",
       %{
         "traits" => %{
           "hardworking" => 2,
           "active" => 2,
           "adventurous and daring" => 3,
           "anxious" => 3,
           "tense" => 3
         },
         "personal" => "Does the least that lets him get by."
       }, "rest_at_home"}
    ]

    observation =
      observation()
      |> Map.put(:balances, [])
      |> Map.put(:world_time, MmoContracts.WorldTime.at(System.os_time(:microsecond)))

    results =
      for {who, json, expected} <- cards, repeat <- 1..2 do
        {:ok, card} = Persona.new(json)
        profile = %{who: who, persona: card, activities: activities, jev: jev}
        # 验收 (a) 只比人格卡：情绪、近期经历、记忆三栏都是空的。
        life = %{
          now_ms: System.os_time(:millisecond),
          feelings: [],
          relationships: [],
          recent: [],
          models: [],
          memories: [],
          recall_ms: 0,
          buildings: [],
          thought: nil,
          plan: nil,
          tasks: []
        }

        state = NpcServer.Mind.text(NpcServer.Mind.snapshot(profile, observation, [], life))

        # 候选同产品：登记项生成器（`Offers.registered/2`）给出的那一组（附近没人、背包为空，生产路径上也只有它们）。
        question = %{
          state: state,
          recall_ms: 0,
          candidates: NpcServer.Offers.registered(activities, [])
        }

        {:ok, selection} = Selector.ask(profile, question, "start")

        IO.puts(
          "live_jev select who=#{who} repeat=#{repeat} expected=#{expected} chosen=#{selection.activity} " <>
            "confidence=#{selection.confidence} latency_ms=#{selection.latency_ms} model=#{selection.model}"
        )

        {expected, selection.activity}
      end

    assert 4 == length(results)
    assert Enum.all?(results, fn {expected, chosen} -> expected == chosen end), inspect(results)
  end
end
