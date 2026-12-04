defmodule SceneServer.Movement.ToolActionImpulseReceiptTest do
  @moduledoc """
  只测试：Hello 54 动量冲量结算（`Player.settle_due_impulses/6`）向工具回执附加
  `apply_tick / impulse_seq / impulse_ns / delta_k_j` 后，`ToolAction.public_receipt/1` 与
  `ToolAction.message/3` 只投影公开的 `Session.ToolState` 字段，不再抛出 `KeyError` 导致受害者 Player 崩溃。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session
  alias SceneServer.Movement.ToolAction

  test "带 Hello 54 冲量元数据的受击回执可无损构造成 Session.ToolState 且不泄漏内部字段" do
    identity = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    receipt = %{
      source_id: 101,
      source_session: 11,
      source_life: 2,
      action_seq: 7,
      target_id: 202,
      target_life: 3,
      part: :torso,
      body: %{life: 80.0, recoverable: 20.0, status: :alive},
      apply_tick: 2608,
      impulse_seq: 1,
      impulse_ns: {0.0, 36.38, -145.52},
      delta_k_j: 151.3
    }

    pub = ToolAction.public_receipt(receipt)

    assert pub == %{
             source_id: 101,
             source_session: 11,
             source_life: 2,
             action_seq: 7,
             target_id: 202,
             target_life: 3,
             part: "torso",
             life: 80.0,
             recoverable: 20.0
           }

    msg = ToolAction.message(receipt, identity, 99)

    assert %Session.ToolState{
             identity: ^identity,
             request_id: 99,
             source_id: 101,
             target_id: 202,
             part: "torso",
             life: 80.0,
             recoverable: 20.0
           } = msg
  end
end
