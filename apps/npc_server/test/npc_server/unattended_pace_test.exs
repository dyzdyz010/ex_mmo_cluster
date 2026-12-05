defmodule NpcServer.UnattendedPaceTest do
  @moduledoc """
  测试无人在线慢建设节拍（`NPC_UNATTENDED_OUTER_COOLDOWN_MS` / `unattended_outer_cooldown_ms`）：
  - `PACE-1`：无真人在线时，自发表思考结束后进入冷却，立即抑制下一轮自发触发（如次日 `:review` / `:plan_empty`）；
  - `PACE-2`：一旦真人玩家上线（`human_online_fn` 变为 > 0），下一帧观察立即解除冷却并恢复自发思考；
  - `PACE-3`：冷却到期定时器触发后，无真人在线时仍按慢节拍正常唤醒下一轮自发思考；
  - `PACE-4`：无人冷却期间，真人发话经 Jev 触发的 `:stop_and_think` 不受抑制。
  """
  use ExUnit.Case, async: true

  alias NpcServer.Brain.MindCore

  defp obs(cid, extra \\ %{}) do
    Map.merge(
      %{
        self: %{entity_id: cid, position: {0.0, 518.0, 0.0}},
        world_time: %{day: 1, minute: 9 * 60},
        entities: [],
        balances: []
      },
      extra
    )
  end

  defp drive_until_outer(state, timeout_ms \\ 1_000) do
    receive do
      {:mind_core, _tag, {:outer_done, _result}} = msg ->
        {_cmds, next} = MindCore.handle_event(msg, state)
        next
    after
      timeout_ms -> flunk("expected outer_done message within #{timeout_ms}ms")
    end
  end

  test "PACE-1 & PACE-2: 无人在线自发思考后进入冷却；真人一上线下一帧立刻解除并唤醒" do
    test_pid = self()
    humans = Agent.start_link(fn -> 0 end) |> elem(1)
    on_exit(fn -> if Process.alive?(humans), do: Agent.stop(humans) end)

    outer_fn = fn store, reason, _meta, _ctx ->
      send(test_pid, {:outer_called, reason})
      {:ok, store}
    end

    profile = %{
      cid: 501,
      who: "石砚",
      owner: self(),
      unattended_outer_cooldown_ms: 60_000,
      human_online_fn: fn -> Agent.get(humans, & &1) end,
      outer_fn: outer_fn
    }

    state0 = MindCore.init(profile)
    {_cmds, state1} = MindCore.handle_event({:observation, obs(501)}, state0)
    assert_receive {:outer_called, first_reason}, 1_000
    assert first_reason in [:plan_empty, :review]
    state2 = drive_until_outer(state1)

    # 1. 无人在线：进入 60s 冷却，observe 暴露剩余冷却，且推进到次日 09:00 仍被无人冷却挡住
    snap = MindCore.observe(state2)
    assert is_integer(snap.unattended_pace_ms) and snap.unattended_pace_ms > 1_000

    day2_obs = obs(501, %{world_time: %{day: 2, minute: 9 * 60}})
    {_cmds, state3} = MindCore.handle_event({:observation, day2_obs}, state2)
    refute_receive {:outer_called, _}, 120

    # 2. 真人玩家上线：下一帧观察立刻清零冷却并唤醒次日自发回顾
    Agent.update(humans, fn _ -> 1 end)
    {_cmds, state4} = MindCore.handle_event({:observation, day2_obs}, state3)
    assert MindCore.observe(state4).unattended_pace_ms == nil
    assert_receive {:outer_called, :review}, 1_000
    _state5 = drive_until_outer(state4)
  end

  test "PACE-3: 无人冷却定时器到期后自动唤醒下一轮慢建设思考" do
    test_pid = self()

    outer_fn = fn store, reason, _meta, _ctx ->
      send(test_pid, {:outer_called, reason})
      {:ok, store}
    end

    profile = %{
      cid: 502,
      who: "岳衡",
      owner: self(),
      unattended_outer_cooldown_ms: 40,
      human_online_fn: fn -> 0 end,
      outer_fn: outer_fn
    }

    state0 = MindCore.init(profile)
    {_cmds, state1} = MindCore.handle_event({:observation, obs(502)}, state0)
    assert_receive {:outer_called, _}, 1_000
    state2 = drive_until_outer(state1)

    # 推进到次日使 day_rollover 就绪，但先处于 40ms 冷却中
    day2_obs = obs(502, %{world_time: %{day: 2, minute: 9 * 60}})
    {_cmds, state3} = MindCore.handle_event({:observation, day2_obs}, state2)
    refute_receive {:outer_called, _}, 15

    # 等 40ms 无人冷却定时器到达后喂给 MindCore，立刻唤醒第二轮回顾
    assert_receive {:mind_core_timer, {:unattended_pace, _token}} = timer_msg, 500
    {_cmds, state4} = MindCore.handle_event(timer_msg, state3)
    assert_receive {:outer_called, :review}, 1_000
    _state5 = drive_until_outer(state4)
  end

  test "PACE-4: 无人冷却期间真人发话仍立即放行，不被慢节拍挡住" do
    test_pid = self()

    outer_fn = fn store, reason, _meta, _ctx ->
      send(test_pid, {:outer_called, reason})
      {:ok, store}
    end

    jev_fn = fn _kind, _payload -> "stop_and_think" end

    profile = %{
      cid: 503,
      who: "柳莺",
      owner: self(),
      unattended_outer_cooldown_ms: 60_000,
      human_online_fn: fn -> 0 end,
      outer_fn: outer_fn,
      jev_fn: jev_fn
    }

    state0 = MindCore.init(profile)
    {_cmds, state1} = MindCore.handle_event({:observation, obs(503)}, state0)
    assert_receive {:outer_called, _}, 1_000
    state2 = drive_until_outer(state1)
    assert MindCore.observe(state2).unattended_pace_ms > 1_000

    # 真人发话入站：即便处于 60s 无人冷却，也必须立即经 Jev → :stop_and_think 唤醒外层思考
    heard = %{
      speaker_id: 9001,
      speaker_kind: 0,
      speaker_name: "旅人",
      conversation_id: 1,
      target_id: 503,
      text: "你好，这里怎么建房？"
    }

    {_cmds, state3} = MindCore.handle_event({:heard, heard}, state2)

    assert_receive {:mind_core, _tag, {:jev, :fact_stop, _fid, "stop_and_think"}} = jev_msg,
                   1_000

    {_cmds, state4} = MindCore.handle_event(jev_msg, state3)
    assert_receive {:outer_called, :stop_and_think}, 1_000
    _state5 = drive_until_outer(state4)
  end
end
