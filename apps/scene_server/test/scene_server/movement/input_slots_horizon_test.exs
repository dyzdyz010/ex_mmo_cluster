defmodule SceneServer.Movement.InputSlotsHorizonTest do
  @moduledoc """
  只测试 Slice 4 的输入槽未来序号上限不变量：
  - 合法未来窗口内（`<= processed_input_seq + max_future_horizon()`）的帧正常接纳；
  - 超过未来窗口的批次显式返回 `:future_horizon`，不得把任意大序号写入 `pending`；
  - 随着 `processed_input_seq` 推进，原先超界的序号落回窗口内后可正常接纳。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias MmoContracts.Movement.{InputBatch, InputFrame}
  alias MmoContracts.Session.Identity
  alias SceneServer.Movement.InputSlots

  defp identity, do: %Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp frame(seq),
    do: %InputFrame{input_seq: seq, axis_x: 1, axis_z: 0, yaw: 0, action_flags: 0}

  test "拒绝超出未来窗口的输入序号，不膨胀 pending，推进后恢复可接纳" do
    horizon = InputSlots.max_future_horizon()
    slots = InputSlots.new(identity(), 10)

    # 窗口边界内接纳
    ok_batch = %InputBatch{identity: identity(), frames: [frame(1), frame(horizon)]}
    assert {slots, :accepted} = InputSlots.receive_batch(slots, ok_batch)
    assert map_size(slots.pending) == 2

    # 超出窗口 1 格即整批显式拒绝，且不改动 pending
    too_far = %InputBatch{identity: identity(), frames: [frame(2), frame(horizon + 1)]}

    assert {same_slots, :future_horizon, decisions} =
             InputSlots.receive_batch_observed(slots, too_far)

    assert same_slots == slots
    assert Enum.all?(decisions, fn {_f, disposition} -> disposition == :future_horizon end)
    refute Map.has_key?(same_slots.pending, horizon + 1)

    # 消费第 1 帧后 processed_input_seq 升至 1，horizon + 1 落入合法窗口
    {advanced, _taken} = InputSlots.take(slots, 10)
    assert advanced.processed_input_seq == 1
    next_batch = %InputBatch{identity: identity(), frames: [frame(horizon + 1)]}
    assert {accepted, :accepted} = InputSlots.receive_batch(advanced, next_batch)
    assert Map.has_key?(accepted.pending, horizon + 1)
  end

  test "移交 :prepared 等待 20s 期间 processed_input_seq 暂停时，以 closed_tick 锚定正常接纳实时输入且仍拒绝极端远期序号" do
    slots = InputSlots.new(identity(), 100)

    # 模拟移交等待 20 s（1200 ticks）后，当前服务端闭拍 tick = 1300，对应实时序号 1201
    closed_tick = 1_300
    realtime_batch = %InputBatch{identity: identity(), frames: [frame(1_202), frame(1_203)]}
    assert {slots, :accepted} = InputSlots.receive_batch(slots, realtime_batch, closed_tick)
    assert Map.has_key?(slots.pending, 1_202)
    assert Map.has_key?(slots.pending, 1_203)

    # 超过 40 s 绝对缓冲上限（2400）的恶意远期序号仍显式拒绝
    absurd = %InputBatch{identity: identity(), frames: [frame(2_401)]}
    assert {^slots, :future_horizon} = InputSlots.receive_batch(slots, absurd, closed_tick)

    # 若运维将 transfer_ready_timeout_ms 配置为 60 s，45 s（2700 ticks）时的实时输入也必须接纳
    prev = Application.get_env(:gate_server, :transfer_ready_timeout_ms)
    Application.put_env(:gate_server, :transfer_ready_timeout_ms, 60_000)

    on_exit(fn ->
      if prev == nil,
        do: Application.delete_env(:gate_server, :transfer_ready_timeout_ms),
        else: Application.put_env(:gate_server, :transfer_ready_timeout_ms, prev)
    end)

    assert InputSlots.max_buffered_horizon() == 4_200
    at_45s = %InputBatch{identity: identity(), frames: [frame(2_702)]}
    assert {accepted_45s, :accepted} = InputSlots.receive_batch(slots, at_45s, 100 + 2_700)
    assert Map.has_key?(accepted_45s.pending, 2_702)

    # 即使节点应用环境仍为默认 30 s，经 with_ready_timeout 注入的 60 s listener 覆盖仍可接纳 45 s 实时输入
    Application.delete_env(:gate_server, :transfer_ready_timeout_ms)
    Application.delete_env(:scene_server, :transfer_ready_timeout_ms)
    per_transfer_slots = InputSlots.with_ready_timeout(InputSlots.new(identity(), 100), 60_000)

    assert {accepted_override, :accepted} =
             InputSlots.receive_batch(per_transfer_slots, at_45s, 100 + 2_700)

    assert Map.has_key?(accepted_override.pending, 2_702)
  end
end
