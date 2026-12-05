defmodule NpcServer.NpcStatusProjectionTest do
  @moduledoc """
  只测试：NpcServer.Runtime.project_npc_status/1（Brain.Tree / Brain.MindCore / Brain.Patrol）
  中文活动短语映射、thinking 标志变化驱动上报，以及 Body 对 SessionStart / status 变化与 say channel 透传。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session
  alias NpcServer.{Body, Runtime}
  alias NpcServer.Brain.{MindCore, Patrol, Tree}
  alias NpcServer.MindCore.{G0, Store}

  test "Brain.Tree 状态投影：活动中文映射、thinking（dialogue_turn / selecting.released）且绝不写边XX边回复" do
    base = %{
      backend: Tree,
      select: %{activities: [], failure: nil, retry: nil, asked: nil},
      selecting: nil,
      dialogue_turn: nil,
      skill: nil
    }

    assert Runtime.project_npc_status(base) == %{thinking: false, activity: ""}

    cases = [
      {"quarry_stone", "采石中"},
      {"chop_wood", "伐木中"},
      {"build_house", "建造中"},
      {"tend_furnace", "照看火炉"},
      {"cook_stew", "烹饪中"},
      {"travel_plaza", "移动中"},
      {"patrol_gate", "巡逻中"},
      {"rest_at_home", "休息中"},
      {"speak_to:42", "交谈中"},
      {"eat:1", "进食中"},
      {"craft:5", "制作中"}
    ]

    for {activity, expected} <- cases do
      state = %{
        base
        | select: %{base.select | activities: [%{activity: activity, result: nil}]}
      }

      projected = Runtime.project_npc_status(state)
      assert projected == %{thinking: false, activity: expected}
      refute String.contains?(projected.activity, "边")
      refute String.contains?(projected.activity, "回复")
    end

    # dialogue_turn != nil 时 thinking=true，activity 仍直接展示正在做的事（绝不写“边采石边回复”）
    talking_while_quarrying = %{
      base
      | select: %{base.select | activities: [%{activity: "quarry_stone", result: nil}]},
        dialogue_turn: %{phase: :deciding}
    }

    assert Runtime.project_npc_status(talking_while_quarrying) == %{
             thinking: true,
             activity: "采石中"
           }

    # selecting 未放行不算 thinking，放行（released: true）后算 thinking
    assert Runtime.project_npc_status(%{base | selecting: %{released: false}}) == %{
             thinking: false,
             activity: ""
           }

    assert Runtime.project_npc_status(%{base | selecting: %{released: true}}) == %{
             thinking: true,
             activity: ""
           }
  end

  test "Brain.MindCore 状态投影：workers.dialogue / outer / jev 驱动 thinking，活跃帧映射中文活动" do
    store = Store.new(experiences: G0.experiences())
    now = %{day: 1, minute: 60}

    store =
      Store.commit!(store, :accept, :add_node, %{
        id: "t1",
        kind: :todo,
        what: "照看炭炉",
        why: "保持炉温",
        how: :experience,
        created_at: now
      })

    store =
      Store.commit!(store, :decide, :open_frame, %{
        id: "f1",
        node: "t1",
        way: "stay_a_while",
        way_version: 1,
        params: [],
        bound: %{},
        started_at: now
      })

    store = Store.commit!(store, :slot, :run_frame, %{frame_id: "f1", updated_at: now})

    mind = %MindCore{
      profile: %{},
      store: store,
      workers: %{jev: nil, outer: nil, inner: nil, tier: nil, dialogue: nil, memory: nil}
    }

    base = %{backend: MindCore, mind: mind, skill: nil}
    assert Runtime.project_npc_status(base) == %{thinking: false, activity: "照看火炉"}

    for worker_key <- [:dialogue, :outer, :jev] do
      busy = put_in(base.mind.workers[worker_key], %{pid: self()})
      assert Runtime.project_npc_status(busy) == %{thinking: true, activity: "照看火炉"}
    end

    # 空闲无活跃帧且无 worker
    idle_mind = %MindCore{
      profile: %{},
      store: Store.new(experiences: G0.experiences()),
      workers: %{jev: nil, outer: nil, inner: nil, tier: nil, dialogue: nil, memory: nil}
    }

    assert Runtime.project_npc_status(%{backend: MindCore, mind: idle_mind, skill: nil}) == %{
             thinking: false,
             activity: ""
           }
  end

  test "Brain.MindCore 状态投影：sleep_until 帧显示休息中，不被 what 里醒后要干的活盖过" do
    now = %{day: 1, minute: 22 * 60}

    store =
      Store.new(experiences: G0.experiences())
      |> Store.commit!(:accept, :add_node, %{
        id: "t3",
        kind: :todo,
        what: "Rest overnight, then resume the stone steps at dawn",
        why: "明早接着砌石",
        how: :experience,
        created_at: now
      })
      |> Store.commit!(:decide, :open_frame, %{
        id: "f3",
        node: "t3",
        way: "sleep_until",
        way_version: 1,
        params: [],
        bound: %{},
        started_at: now
      })
      |> Store.commit!(:slot, :run_frame, %{frame_id: "f3", updated_at: now})

    mind = %MindCore{
      profile: %{},
      store: store,
      workers: %{jev: nil, outer: nil, inner: nil, tier: nil, dialogue: nil, memory: nil}
    }

    assert Runtime.project_npc_status(%{backend: MindCore, mind: mind, skill: nil}) == %{
             thinking: false,
             activity: "休息中"
           }
  end

  test "Runtime loop 仅在 {thinking, activity} 变化时向 body 发送 {:npc_status_changed, status}" do
    runtime = Runtime.init({Patrol, %{route: [{1.0, 2.0}, {3.0, 4.0}]}})

    on_exit(fn ->
      Process.unlink(runtime)
      Process.exit(runtime, :shutdown)
    end)

    obs = %{self: %{entity_id: 7, tick: 1, position: {0.0, 0.0, 0.0}}, entities: [], pending: []}
    Runtime.handle_event({:observation, obs}, runtime)

    assert_receive {:npc_status_changed, %{thinking: false, activity: "巡逻中"}}, 1000

    # 同一状态再次收到观察，不得重复发送
    Runtime.handle_event({:observation, %{obs | self: %{obs.self | tick: 2}}}, runtime)
    refute_receive {:npc_status_changed, _}, 50
  end

  defmodule FakeScene do
    def update_npc_status(owner, identity, status) do
      send(owner, {:scene_npc_status, identity, status})
      :ok
    end

    def say(owner, identity, request) do
      send(owner, {:scene_say, identity, request})
      {:ok, %{conversation_id: 1, turn: 1}}
    end
  end

  defmodule FakeRouter do
    def route(1), do: {:ok, %{scene_ref: Process.get(:fake_scene_owner), world_ref: nil}}
  end

  test "Body 缓存并在状态变更时异步通知 Scene.update_npc_status，且 say 透传 channel" do
    owner = self()
    identity = %Session.Identity{session_epoch: 10, scene_id: 1, scene_epoch: 2}

    # 直接调用 Body 回调，验证最小状态机与契约（不启动真实 Scene/World）
    state = %{
      identity: identity,
      scene: FakeScene,
      scene_ref: owner,
      npc_status: %{thinking: false, activity: ""}
    }

    {:noreply, next} =
      Body.handle_info({:npc_status_changed, %{thinking: true, activity: "采石中"}}, state)

    assert next.npc_status == %{thinking: true, activity: "采石中"}
    assert_receive {:scene_npc_status, ^identity, %{thinking: true, activity: "采石中"}}

    # Body say 默认 channel=0，显式指定 channel=1 时原样透传给执行进程
    say_state = %{
      cid: 20,
      identity: identity,
      player: self(),
      world_ref: nil,
      bounds: nil,
      scene: FakeScene,
      scene_id: 1,
      router: FakeRouter,
      worker: self(),
      speech_seq: 0,
      world: %{}
    }

    {:noreply, s1} =
      Body.handle_cast({:command, %{id: :c1, verb: :say, text: "公开", target_id: 0}}, say_state)

    assert_receive {:call, _, :c1, _, {:say, %{request_id: 1, channel: 0, text: "公开"}}, _}

    {:noreply, _s2} =
      Body.handle_cast(
        {:command, %{id: :c2, verb: :say, text: "密语", target_id: 99, channel: 1}},
        s1
      )

    assert_receive {:call, _, :c2, _,
                    {:say, %{request_id: 2, channel: 1, target_id: 99, text: "密语"}}, _}
  end
end
