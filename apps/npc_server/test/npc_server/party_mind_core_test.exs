defmodule NpcServer.PartyMindCoreTest do
  @moduledoc """
  测试 `WorldServer.Party` 与 `NpcServer.Body` / `MindCore` 的正交集成：
  - `PARTY-MC-1`：`Formats.outer_tools/1` 包含 `party_say` 且满足 DeepSeek 严格模式 0 违例，`Accept` 产出 `channel: :party` 发言动作，`Render.mind/4` 渲染 `- Party:` 与创世丰裕余额紧凑摘要（且 `<=12` 种材料保持原样）；
  - `PARTY-MC-2`：防队内聊天风暴护栏——NPC 队内群发（`target_id: 0, speaker_kind: 1`）写 `:heard(judged: true)` 绝不唤醒 Jev/表思考，显式点名（`target_id == cid`）或真人玩家（`speaker_kind == 0`）触发唤醒并由 `answer_while_working` 沿 `verb: :party_say` 回复；
  - `PARTY-BODY-1`：`NpcServer.Body` 端到端通过 `WorldServer.Party` 发送 `:party_say` 并接收入站 `{:mmo_party, msg}` 与 `{:mmo_party_roster, party}`。
  """
  use ExUnit.Case, async: false

  alias NpcServer.Body
  alias NpcServer.Brain.MindCore
  alias NpcServer.MindCore.{Accept, Formats, Render, Store}
  alias WorldServer.Party

  @now %{day: 1, minute: 9 * 60}

  defp base_profile(extra \\ %{}) do
    Map.merge(
      %{
        who: "石砚，青岚拓荒队营造总工",
        tools: %{1 => :pickaxe},
        groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
        skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}}
      },
      extra
    )
  end

  describe "PARTY-MC-1: party_say 工具、严格模式、Party 视图与创世丰裕余额紧凑渲染" do
    test "Formats 包含 party_say 且 0 严格模式违例，Accept 产出 channel: :party" do
      profile = base_profile()
      tools = Formats.outer_tools(profile)

      assert Enum.any?(tools, &(get_in(&1, ["function", "name"]) == "party_say"))
      assert [] == tools |> Formats.for_api() |> Formats.strict_problems()

      store = Store.new()

      {:ok, store1, receipt} =
        Accept.accept(
          store,
          :outer,
          "party_say",
          %{"text" => "西门石阶刚落成", "target_id" => nil, "conversation_id" => nil},
          @now,
          profile
        )

      assert {:say_action, %{channel: :party, text: "西门石阶刚落成", target_id: nil}} =
               receipt.action

      last_fact = List.last(store1.facts)
      assert last_fact.kind == :said
      assert last_fact.data["channel"] == "party"
      assert last_fact.judged == true
    end

    test "Render.mind/4 渲染 Party 花名册、队聊标签与创世丰裕余额紧凑摘要" do
      store = Store.new()
      profile = base_profile()

      # 1. >12 种材料且全部为创世丰裕供给（1_000_000_000_000）→ 紧凑折叠成 1 行摘要
      abundant_balances =
        for mat <- 1..30 do
          %{material: mat, balance: 1_000_000_000_000, cost: 16_777_216}
        end ++ [%{material: 99, balance: 32_768, cost: 16_777_216}]

      obs = %{
        cid: 101,
        position: {-2.5, 518.0, 26.5},
        balances: abundant_balances,
        party: %{
          id: 7,
          name: "青岚拓荒队",
          leader_cid: 102,
          members: [
            %{cid: 102, name: "柳莺", kind: 1, role: :leader},
            %{cid: 101, name: "石砚", kind: 1, role: :member}
          ]
        },
        dialogue: [
          %{
            channel: :party,
            speaker_id: 102,
            speaker_name: "柳莺",
            conversation_id: 3,
            turn: 1,
            text: "欢迎来到青岚"
          }
        ]
      }

      rendered = Render.mind(store, obs, @now, profile: profile)
      assert rendered =~ "- Party: 青岚拓荒队 (id=7; members: 柳莺#102 [leader], 石砚#101;"
      assert rendered =~ "[party] 柳莺 (speaker_id=102, conversation_id=3, turn=1)"

      assert rendered =~
               "abundant genesis supply (>=1000 full blocks each, no gathering needed) for 30 materials"

      assert rendered =~ "other: mat#99=32768 (cost 16777216)"
      # 确认没有把 30 个大数字全部摊开
      refute rendered =~ "mat#25=1000000000000"

      # 2. <=12 种材料保持原有逐项展开格式，不破坏普通 NPC
      small_obs = %{
        cid: 101,
        balances: [
          %{material: 11, balance: 1_000_000_000_000, cost: 16_777_216},
          %{material: 12, balance: 500, cost: 16_777_216}
        ]
      }

      small_rendered = Render.mind(store, small_obs, @now, profile: profile)

      assert small_rendered =~
               "- Balances: mat#11=1000000000000 (cost 16777216), mat#12=500 (cost 16777216)"
    end
  end

  describe "PARTY-MC-2: 防队内聊天风暴护栏与 answer_while_working 队内回复" do
    test "NPC 队内群发不触发唤醒；点名队友或真人玩家队聊触发唤醒并沿 :party_say 回复" do
      test_pid = self()

      jev_fn = fn kind, payload ->
        send(test_pid, {:jev_called, kind, payload})
        "answer_while_working"
      end

      dialogue_fn = fn fact, _ctx ->
        send(test_pid, {:dialogue_called, fact})

        {:ok,
         %{
           "text" => "收到，我马上过去看",
           "target_id" => fact.data["speaker_id"],
           "conversation_id" => fact.data["conversation_id"]
         }}
      end

      outer_fn = fn store, _reason, _meta, _ctx -> {:ok, store} end

      profile =
        base_profile(%{
          cid: 101,
          jev_fn: jev_fn,
          dialogue_fn: dialogue_fn,
          outer_fn: outer_fn
        })

      mc = MindCore.init(profile)

      # 先给一个活跃观察进入运行态（设初始已有计划或等待，先推送一次 observation 以设定 cid）
      {_cmds, mc} =
        MindCore.handle_event(
          {:observation,
           %{self: %{entity_id: 101, position: {0.0, 516.0, 0.0}}, world_time: @now}},
          mc
        )

      # 清掉 plan_empty 启动触发的 outer 进程干扰：等待外层结束
      receive do
        {:mind_core, _, {:outer_done, _}} = ev ->
          {_c, _mc} = MindCore.handle_event(ev, mc)
      after
        200 -> :ok
      end

      # 1. NPC 队内群发（target_id: 0, speaker_kind: 1）→ 记入 :heard(judged: true)，绝不触发 Jev
      {cmds1, mc} =
        MindCore.handle_event(
          {:heard,
           %{
             channel: :party,
             party_name: "青岚拓荒队",
             speaker_id: 103,
             speaker_name: "岳衡",
             speaker_kind: 1,
             target_id: 0,
             conversation_id: 1,
             turn: 1,
             text: "西门南侧路基平整完毕"
           }},
          mc
        )

      assert cmds1 == []
      refute_receive {:jev_called, :fact_stop, _}, 150
      broadcast_fact = List.last(mc.store.facts)
      assert broadcast_fact.kind == :heard
      assert broadcast_fact.judged == true
      assert broadcast_fact.data["channel"] == "party"
      assert broadcast_fact.text =~ "[party: 青岚拓荒队]"

      # 2. NPC 点名本角色（target_id: 101）→ 触发 Jev fact_stop → answer_while_working → 发出 :party_say
      {_cmds2, mc} =
        MindCore.handle_event(
          {:heard,
           %{
             channel: :party,
             party_name: "青岚拓荒队",
             speaker_id: 102,
             speaker_name: "柳莺",
             speaker_kind: 1,
             target_id: 101,
             conversation_id: 2,
             turn: 1,
             text: "石砚，石阶那边还缺什么吗？"
           }},
          mc
        )

      assert_receive {:jev_called, :fact_stop, %{fact: %{id: fact_id}}}, 1_000

      assert_receive {:mind_core, _, {:jev, :fact_stop, ^fact_id, "answer_while_working"}} =
                       jev_ev,
                     1_000

      {_cmds3, mc} = MindCore.handle_event(jev_ev, mc)

      assert_receive {:dialogue_called, reply_fact}, 1_000
      assert reply_fact.data["channel"] == "party"
      assert_receive {:mind_core, _, {:dialogue_done, _}} = dlg_ev, 1_000
      {reply_cmds, _mc} = MindCore.handle_event(dlg_ev, mc)

      assert [%{verb: :party_say, target_id: 102, conversation_id: 2, text: "收到，我马上过去看"}] =
               reply_cmds
    end
  end

  describe "PARTY-BODY-1: Body 执行 :party_say 并收发 WorldServer.Party 消息" do
    defmodule Route do
      def route(_scene_id), do: {:ok, %{scene_ref: nil, world_ref: nil, scene_epoch: 1}}
    end

    defmodule Relay do
      @behaviour NpcServer.Brain
      def init(%{owner: owner}), do: owner

      def handle_event(event, owner) do
        send(owner, {:brain_event, event})
        {[], owner}
      end
    end

    test "Body 启动同步花名册、发送 :party_say 并把入站队聊转交 Brain" do
      test_pid = self()
      identity = %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}
      owners_agent = start_supervised!({Agent, fn -> %{} end})

      profiles = %{
        9801 => %{name: "石砚", kind: 1},
        9802 => %{name: "柳莺", kind: 1}
      }

      party_srv =
        start_supervised!(
          {Party,
           persist: false,
           lookup_owners_fn: fn cids -> Agent.get(owners_agent, &Map.take(&1, cids)) end,
           character_lookup_fn: fn cids -> Map.take(profiles, cids) end}
        )

      {:ok, party} =
        Party.ensure_party(party_srv, "test_pioneers", "测试拓荒队", 9802, [9801, 9802])

      body =
        start_supervised!(
          {Body,
           claims: self(),
           route_module: Route,
           party_server: party_srv,
           scene_id: 1,
           cid: 9801,
           spawn: {0.5, 2.0, 0.5},
           brain: {Relay, %{owner: test_pid}}},
          restart: :temporary
        )

      Agent.update(owners_agent, &Map.put(&1, 9801, %{pid: body}))

      player =
        spawn_link(fn ->
          loop = fn loop ->
            receive do
              _ -> loop.(loop)
            end
          end

          loop.(loop)
        end)

      assert_receive {:"$gen_call", from,
                      {:claim_deadline, _, _, _, _, %{id: 9801, kind: "npc"}}},
                     2_000

      GenServer.reply(from, {identity, {:ok, player}})
      # 确认 Body.observe/1 已带入队伍花名册
      obs = Body.observe(body)
      assert obs.party.id == party.id
      assert obs.party.name == "测试拓荒队"

      # Body 执行 :party_say
      Body.command(body, %{id: :p1, verb: :party_say, target_id: 9802, text: "西门开工"})

      assert_receive {:brain_event, {:outcome, %{id: :p1, verb: :party_say, status: :done}}},
                     2_000

      # 队友 9802 跨距离点名 9801 → Body 收到 {:mmo_party, msg} 并交给 Brain
      {:ok, incoming} =
        Party.say(party_srv, 9802, %{
          request_id: 1,
          target_id: 9801,
          conversation_id: 0,
          text: "辛苦啦，我在西门迎新"
        })

      assert_receive {:brain_event, {:heard, %{channel: :party, text: "辛苦啦，我在西门迎新"}}},
                     2_000

      assert incoming.speaker_id == 9802
    end
  end
end
