defmodule NpcServer.MindCoreCostEfficiencyTest do
  @moduledoc """
  验证 MindCore 额度降本修复的最小证伪测试：
  - `CACHE-1`：`Render.mind/4` 与 `Render.inner_view/4` 静态/低频段在前、动态段（`# Right now` 等）在后，
    跨游戏分钟与移动位移保持稳定前缀字节以命中上下文前缀缓存；
  - `JEV-CACHE-1`：`Render.jev_view/4` 精简 Jev 无需的大段并把动态事件/待评项放在尾部而非第 0 字节；
  - `NEARBY-1`：`person_entered` 对 NPC（`kind: :npc | 1`）与全部 `person_left` 记为 `judged: true` 不触发 Jev，
    真人玩家（`kind: :player | 0`）进入仍触发 Jev 以便即时迎新；
  - `RETAIN-1`：提高 `NPC_RETAIN_BATCH_MIN` 时字符阈值等比放宽且支持 `NPC_RETAIN_BATCH_CHARS` 覆盖，
    `:daydream` 不强刷 retain 且缺省用 `reasoning_effort: "low"`（`:sleep` 保持强刷与 `"high"`）。
  """
  use ExUnit.Case, async: false

  alias NpcServer.Brain.MindCore
  alias NpcServer.MindCore.{Accept, Render, Store}
  alias NpcServer.Secret

  @day1_0800 %{day: 1, minute: 8 * 60}
  @day1_0815 %{day: 1, minute: 8 * 60 + 15}

  defp base_profile(extra \\ %{}) do
    Map.merge(
      %{
        who: "石砚，青岚拓荒队营造总工",
        persona: "勤恳务实的石匠，专注西门台地营造。",
        known: "West terrace outside spawn square west gate (-1.5, 31.5), workshop (-8.5, 45.5).",
        designs: [%{id: "abc123", name: "stone steps"}],
        tools: %{1 => "Pickaxe"},
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
        memory_store: nil
      },
      extra
    )
  end

  defp rich_store(profile) do
    store =
      Store.new(
        boot: %{
          scene_id: 1,
          known: profile.known,
          designs: profile.designs,
          roles: [%{id: "builder", title: "Chief builder", description: "Build stone steps."}]
        }
      )
      |> Store.commit!(:accept, :set_understanding, %{
        text: "Stone steps belong on the west road shoulder."
      })

    store =
      Enum.reduce(1..12, store, fn i, acc ->
        Store.commit!(acc, :accept, :append_diary, %{
          at: %{day: 1, minute: 400 + i},
          about: "work",
          text: "Journal line #{i} about stone masonry progress."
        })
      end)

    Enum.reduce(1..15, store, fn i, acc ->
      Store.commit!(acc, :slot, :append_fact, %{
        kind: :outcome,
        at: %{day: 1, minute: 420 + i},
        judged: true,
        text: "Frame f#{i} completed cleanly."
      })
    end)
  end

  describe "CACHE-1: Render.mind/4 与 Render.inner_view/4 前缀缓存友好顺序" do
    test "静态/低频段排在 # Right now 之前，且跨分钟与坐标变化保持大段静态字节前缀一致" do
      profile = base_profile()
      store = rich_store(profile)

      obs1 = %{
        cid: 101,
        position: {-2.5, 518.0, 26.5},
        balances: [%{material: 11, balance: 100, cost: 16}]
      }

      obs2 = %{
        cid: 101,
        position: {-9.25, 518.0, 44.0},
        balances: [%{material: 11, balance: 84, cost: 16}]
      }

      m1 =
        Render.mind(store, obs1, @day1_0800,
          persona: profile.persona,
          profile: profile,
          with_atoms: true,
          recalled: ["Recalled memory A"]
        )

      m2 =
        Render.mind(store, obs2, @day1_0815,
          persona: profile.persona,
          profile: profile,
          with_atoms: true,
          recalled: ["Recalled memory B"]
        )

      idx = fn text, heading ->
        case :binary.match(text, heading) do
          {pos, _} -> pos
          :nomatch -> flunk("missing heading #{inspect(heading)}")
        end
      end

      # 所有静态/准静态大段都必须在 # Right now 与 # What I remember (recalled) 之前
      right_now_pos = idx.(m1, "# Right now")
      recalled_pos = idx.(m1, "# What I remember (recalled)")

      for static_heading <- [
            "# Who I am",
            "# What I know about this place",
            "# Designs I know",
            "# Basic actions the world provides",
            "# Ways of doing things",
            "# What I have come to understand"
          ] do
        assert idx.(m1, static_heading) < right_now_pos,
               "expected #{static_heading} to precede # Right now for prefix cache reuse"

        assert idx.(m1, static_heading) < recalled_pos,
               "expected #{static_heading} to precede # What I remember (recalled)"
      end

      # 两次不同时刻、不同位置、不同召回的渲染，在 # What I remember (recalled) 之前的前缀应逐字节一致
      prefix1 = binary_part(m1, 0, recalled_pos)
      prefix2 = binary_part(m2, 0, idx.(m2, "# What I remember (recalled)"))
      assert prefix1 == prefix2
      assert byte_size(prefix1) > 1_000

      # inner_view 同样应把静态/低频段排在 # Right now 之前
      inner1 = Render.inner_view(store, obs1, @day1_0800, recalled: ["Mem 1"])
      assert idx.(inner1, "# My duties & ongoing concerns") < idx.(inner1, "# Right now")
      assert idx.(inner1, "# Ways of doing things") < idx.(inner1, "# Right now")
      assert idx.(inner1, "# What I have come to understand") < idx.(inner1, "# Right now")
    end
  end

  describe "JEV-CACHE-1: Jev 精简视图且动态事件置于尾部" do
    test "Render.jev_view/4 省略大段冗余节、截短近期事实并把静态前缀放在 # Right now 之前" do
      profile = base_profile()
      store = rich_store(profile)
      obs = %{cid: 101, position: {-2.5, 518.0, 26.5}, balances: []}

      full = Render.mind(store, obs, @day1_0800, persona: profile.persona, profile: profile)

      compact =
        Render.jev_view(store, obs, @day1_0800, persona: profile.persona, profile: profile)

      assert byte_size(compact) < byte_size(full)
      assert compact =~ "# Who I am"
      assert compact =~ "# What I know about this place"
      assert compact =~ "# My duties & ongoing concerns"
      assert compact =~ "# Right now"
      refute compact =~ "# My journal"
      refute compact =~ "# Ways of doing things"
      refute compact =~ "# Designs I know"
      refute compact =~ "# Basic actions the world provides"

      # 近期事实限制在最近 8 条（f15..f8 在，f1 不在）
      assert compact =~ "Frame f15"
      assert compact =~ "Frame f8"
      refute compact =~ "Frame f1 "

      {who_pos, _} = :binary.match(compact, "# Who I am")
      {known_pos, _} = :binary.match(compact, "# What I know about this place")
      {now_pos, _} = :binary.match(compact, "# Right now")
      assert who_pos < known_pos
      assert known_pos < now_pos
    end

    test "真实 Jev fact_stop / tier / idle_gap 请求把动态事件拼在尾部且两次请求共享静态前缀" do
      owner = self()
      cid = 980_000 + System.unique_integer([:positive])

      request_stub = fn _ep, payload ->
        user_msg =
          payload.messages
          |> Enum.find(&(&1.role == "user"))
          |> Map.fetch!(:content)

        sys_msg = payload.messages |> hd() |> Map.fetch!(:content)
        send(owner, {:jev_user_prompt, sys_msg, user_msg})

        [_view, question] = String.split(user_msg, "# Question", parts: 2)

        choice =
          cond do
            String.contains?(question, "- carry_on:") -> "carry_on"
            String.contains?(question, "- 2:") -> "2"
            String.contains?(question, "- wait:") -> "wait"
            true -> "none_fits"
          end

        {:ok,
         %{
           "choices" => [
             %{
               "finish_reason" => "stop",
               "message" => %{
                 "content" =>
                   Jason.encode!(%{"choice" => choice, "confidence" => 0.9, "reason" => "ok"})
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
            thinking: "disabled",
            lane: :interactive
          },
          request: request_stub,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state = MindCore.init(profile)
      store = rich_store(profile)

      # 预置一条已回顾、已有非睡眠完工记录且未评档的未来日程，覆盖 tier、idle_gap 与 fact_stop 三条 Jev 路径
      store =
        store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "reviewed",
          at: @day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "t0",
          kind: :todo,
          what: "Morning check",
          why: "duty",
          how: %{way: "travel"},
          created_at: @day1_0800
        })
        |> Store.commit!(:slot, :set_last_run, %{
          node_id: "t0",
          frame_id: "f0",
          status: :completed,
          reason: nil,
          at: @day1_0800
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Evening watch",
          why: "duty",
          how: %{way: "travel"},
          window: %{day: 1, from: 18 * 60, to: 19 * 60},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t0", tier: 2})

      state = %{state | store: store, now: @day1_0800}

      obs = %{
        self: %{entity_id: cid, position: {-2.5, 518.0, 26.5}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 8 * 60}
      }

      # 1) 触发 tier Jev
      {_cmds, state} = MindCore.handle_event({:observation, obs}, state)
      assert_receive {:jev_user_prompt, tier_sys, tier_user}, 2_000
      assert String.starts_with?(tier_user, "# Who I am")
      assert tier_user =~ "Plan item s1: Evening watch"
      {now_pos, _} = :binary.match(tier_user, "# Right now")
      {item_pos, _} = :binary.match(tier_user, "Plan item s1:")
      assert now_pos < item_pos
      refute tier_user =~ "# My journal"
      refute tier_user =~ "# Ways of doing things"

      assert_receive {:mind_core, _, {:tier, "s1", 2}} = tier_msg, 2_000
      {_cmds, state} = MindCore.handle_event(tier_msg, state)

      # 消费可能触发的 idle_gap Jev（与 tier 共享完全相同的固定 system prompt）
      assert_receive {:jev_user_prompt, gap_sys, gap_user}, 2_000
      assert gap_sys == tier_sys
      assert String.starts_with?(gap_user, "# Who I am")
      {gap_now_pos, _} = :binary.match(gap_user, "# Right now")
      {gap_tail_pos, _} = :binary.match(gap_user, "Current situation:")
      assert gap_now_pos < gap_tail_pos
      assert_receive {:mind_core, _, {:jev, :idle_gap, _, :wait}} = gap_msg, 2_000
      {_cmds, state} = MindCore.handle_event(gap_msg, state)

      # 2) 连续两次 fact_stop（不同说话内容与时间），共享固定 system prompt 与静态 user 前缀
      heard1 = %{
        speaker_id: 501,
        speaker_name: "旅人甲",
        speaker_kind: 0,
        conversation_id: 1,
        target_id: cid,
        turn: 1,
        text: "你好，请问石阶在哪？"
      }

      {_cmds, state} = MindCore.handle_event({:heard, heard1}, state)
      assert_receive {:jev_user_prompt, fact_sys1, fact_user1}, 2_000
      assert fact_sys1 == tier_sys
      assert String.starts_with?(fact_user1, "# Who I am")
      {fn1, _} = :binary.match(fact_user1, "# Right now")
      {ft1, _} = :binary.match(fact_user1, "New fact [#")
      assert fn1 < ft1
      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :carry_on}} = fs1, 2_000
      {_cmds, state} = MindCore.handle_event(fs1, state)

      state = %{state | now: @day1_0815}

      heard2 = %{heard1 | conversation_id: 2, text: "工坊还在建吗？"}
      {_cmds, _state} = MindCore.handle_event({:heard, heard2}, state)
      assert_receive {:jev_user_prompt, _sys, fact_user2}, 2_000

      {u1, _} = :binary.match(fact_user1, "# My schedule for today")
      {u2, _} = :binary.match(fact_user2, "# My schedule for today")
      assert binary_part(fact_user1, 0, u1) == binary_part(fact_user2, 0, u2)
    end
  end

  describe "NEARBY-1: 附近人物进出视野 Jev 去噪" do
    test "NPC 进出视野及任何人离开视野均记为 judged: true 不唤 Jev；真人玩家进入仍唤 Jev" do
      owner = self()
      cid = 981_000 + System.unique_integer([:positive])

      profile =
        base_profile(%{
          cid: cid,
          jev_fn: fn kind, payload ->
            send(owner, {:jev_called, kind, payload[:fact] && payload[:fact].data})
            :carry_on
          end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state = MindCore.init(profile)

      store =
        state.store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "reviewed",
          at: @day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:accept, :add_node, %{
          id: "s1",
          kind: :schedule,
          what: "Evening watch",
          why: "duty",
          how: %{way: "travel"},
          window: %{day: 1, from: 18 * 60, to: 19 * 60},
          created_at: @day1_0800
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "s1", tier: 2})

      state = %{state | store: store, now: @day1_0800}

      obs0 = %{
        self: %{entity_id: cid, position: {0.0, 518.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 8 * 60}
      }

      {_cmds, state} = MindCore.handle_event({:observation, obs0}, state)
      refute_receive {:jev_called, _, _}, 80

      # 1) 两名 NPC（kind: :npc 与 kind: 1）进入视野 -> 写入事实但 judged: true，0 次 Jev
      obs1 = %{
        obs0
        | entities: [
            %{entity_id: 201, kind: :npc, name: "柳莺", position: {2.0, 518.0, 2.0}},
            %{entity_id: 202, kind: 1, name: "岳衡", position: {3.0, 518.0, 2.0}}
          ]
      }

      {_cmds, state} = MindCore.handle_event({:observation, obs1}, state)
      refute_receive {:jev_called, :fact_stop, _}, 120

      npc_facts =
        Enum.filter(state.store.facts, fn f ->
          f.kind == :world_event and f.data["entity_id"] in [201, 202]
        end)

      assert length(npc_facts) == 2
      assert Enum.all?(npc_facts, &(&1.judged == true))

      # 2) NPC 离开视野 -> person_left 也为 judged: true，0 次 Jev
      {_cmds, state} = MindCore.handle_event({:observation, obs0}, state)
      refute_receive {:jev_called, :fact_stop, _}, 120

      left_facts =
        Enum.filter(state.store.facts, fn f ->
          f.kind == :world_event and f.data["event"] == "person_left"
        end)

      assert length(left_facts) == 2
      assert Enum.all?(left_facts, &(&1.judged == true))

      # 3) 真人玩家（kind: 0）进入视野 -> judged: false，立刻触发 Jev fact_stop
      obs_player = %{
        obs0
        | entities: [
            %{entity_id: 9001, kind: 0, name: "旅人", position: {2.0, 518.0, 2.0}}
          ]
      }

      {_cmds, state} = MindCore.handle_event({:observation, obs_player}, state)

      assert_receive {:jev_called, :fact_stop,
                      %{"event" => "person_entered", "entity_id" => 9001}},
                     1_000

      assert_receive {:mind_core, _, {:jev, :fact_stop, _, :carry_on}} = fs_msg, 1_000
      {_cmds, state} = MindCore.handle_event(fs_msg, state)

      # 4) 真人玩家离开视野 -> person_left 同样为 judged: true，不浪费 Jev
      {_cmds, _state} = MindCore.handle_event({:observation, obs0}, state)
      refute_receive {:jev_called, :fact_stop, _}, 120
    end
  end

  describe "RETAIN-1: 合批字符阈值随批大小放宽，且 :daydream 不强刷 retain 并默认 low 思考档" do
    defmodule RetainRecorder do
      def ensure(_cfg, _who), do: {:ok, %{ensured: true}}

      def retain(_cfg, episodes) do
        if pid =
             Process.get(:retain_recorder_pid) || :persistent_term.get({__MODULE__, :pid}, nil) do
          send(pid, {:retained_batch, length(episodes)})
        end

        {:ok, %{retained: length(episodes), facts: length(episodes)}}
      end

      def recall(_cfg, _desc, _now_ms), do: {:ok, %{results: []}}
    end

    test "调大 NPC_RETAIN_BATCH_MIN 时不被写死的 1800 字节提早打断，且 :daydream 不强刷 retain" do
      :persistent_term.put({RetainRecorder, :pid}, self())
      prev_min = System.get_env("NPC_RETAIN_BATCH_MIN")
      prev_debounce = System.get_env("NPC_RETAIN_DEBOUNCE_MS")
      prev_chars = System.get_env("NPC_RETAIN_BATCH_CHARS")

      on_exit(fn ->
        :persistent_term.erase({RetainRecorder, :pid})
        restore_env("NPC_RETAIN_BATCH_MIN", prev_min)
        restore_env("NPC_RETAIN_DEBOUNCE_MS", prev_debounce)
        restore_env("NPC_RETAIN_BATCH_CHARS", prev_chars)
      end)

      System.put_env("NPC_RETAIN_BATCH_MIN", "30")
      System.put_env("NPC_RETAIN_DEBOUNCE_MS", "300000")
      System.delete_env("NPC_RETAIN_BATCH_CHARS")

      owner = self()
      cid = 982_000 + System.unique_integer([:positive])

      request_stub = fn _ep, payload ->
        send(owner, {:inner_req_effort, Map.get(payload, :reasoning_effort)})

        {:ok,
         %{
           "choices" => [
             %{
               "finish_reason" => "stop",
               "message" => %{"content" => "Reflected quietly.", "tool_calls" => []}
             }
           ]
         }}
      end

      profile =
        base_profile(%{
          cid: cid,
          hindsight: %{adapter: RetainRecorder},
          inner_endpoint: %{
            url: "http://127.0.0.1:9999/chat/completions",
            key: Secret.wrap("k"),
            model: "deepseek-flash",
            lane: :background
          },
          request: request_stub,
          spend_fn: fn -> :open end,
          jev_fn: fn _, _ -> :carry_on end,
          tier_fn: fn _, _ -> 2 end,
          outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
        })

      state = MindCore.init(profile)

      # 写入 14 条较长事实（总字节 > 2,200，超过旧 1,800 阈值，但低于 batch_min=30 及等比字符阈值）
      store =
        Enum.reduce(1..14, state.store, fn i, acc ->
          Store.commit!(acc, :slot, :append_fact, %{
            kind: :outcome,
            at: %{day: 1, minute: 480 + i},
            judged: true,
            text:
              "Completed stonework batch #{i} along the west terrace road shoulder with neat granite blocks and mortar."
          })
        end)

      # 加一条已预绑好的 daydream_or_rest 就绪待办
      {:ok, store, _} =
        Accept.accept(
          store,
          :outer,
          "add_plan_item",
          %{
            "what" => "Short plaza breather",
            "why" => "unwind",
            "for" => nil,
            "how" => %{"way" => "daydream_or_rest"},
            "bindings" => [
              %{"param" => "x", "value" => 10.0},
              %{"param" => "z", "value" => 10.0},
              %{"param" => "seconds", "value" => 180}
            ],
            "window" => nil,
            "not_before" => nil,
            "parent" => nil,
            "after" => []
          },
          @day1_0815,
          profile
        )

      store =
        store
        |> Store.commit!(:decide, :append_fact, %{
          kind: :review,
          text: "reviewed",
          at: @day1_0800,
          data: %{"cause" => "cold_start", "day" => 1}
        })
        |> Store.commit!(:importance, :set_tier, %{node_id: "t1", tier: 2})

      state = %{state | store: store, now: @day1_0815}

      obs = %{
        self: %{entity_id: cid, position: {0.0, 518.0, 0.0}},
        entities: [],
        balances: [],
        world_time: %{day: 1, minute_of_day: 8 * 60 + 15}
      }

      {_cmds, state} = MindCore.handle_event({:observation, obs}, state)

      # 1) :daydream 里思考应使用 "low" 思考档，不浪费 "high"
      assert_receive {:inner_req_effort, "low"}, 2_000
      assert_receive {:mind_core, _, {:inner_done, _}} = inner_done, 2_000
      {_cmds, state} = MindCore.handle_event(inner_done, state)

      # 2) 14 条事实（> 2200 字节）与 :daydream 均不得立刻强刷 retain，应留在防抖队列中
      assert state.workers.memory == nil
      assert state.memory_debounce_ref != nil
      refute_receive {:retained_batch, _}, 120
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, val), do: System.put_env(name, val)
end
