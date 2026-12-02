defmodule MmoContracts.Movement.Codec do
  import Bitwise
  alias MmoContracts.Movement

  @action_jump 1
  @action_brace 2
  @valid_action_mask 3

  @frame [input_seq: :seq, axis_x: :axis, axis_z: :axis, yaw: :u16, action_flags: :u8]
  @record [
    entity_id: :u64,
    entity_epoch: :u64,
    interest_generation: :u64,
    collision_revision: :u64,
    state: :state,
    life_generation: :u64,
    body_status: :u8
  ]
  @m1_messages %{
    1 =>
      {Movement.InputBatch,
       [identity: :identity, frames: {:array, :u8, {:struct, Movement.InputFrame, @frame}}]},
    2 =>
      {Movement.OwnerAck,
       [
         identity: :identity,
         server_tick: :u64,
         processed_input_seq: :u32,
         collision_revision: :u64,
         state: :state,
         substituted_through_seq: :u32,
         simulation_tick: :u64
       ]},
    4 =>
      {Movement.SpeedScale,
       [identity: :identity, apply_tick: :u64, factor: :f64, input_limit: :f64]},
    5 =>
      {Movement.Impulse,
       [
         identity: :identity,
         apply_tick: :u64,
         impulse_seq: :u64,
         impulse_ns: :vec3,
         source_kind: :u8
       ]},
    3 =>
      {Movement.Snapshot,
       [
         identity: :identity,
         server_tick: :u64,
         records: {:array, :u16, {:struct, Movement.SnapshotRecord, @record}}
       ]}
  }

  @moduledoc "M1 输入、本人 ACK 和实体快照的纯合同；不拥有输入槽或时间推进器。"
  alias MmoContracts.Session.Wire

  @doc "M1 Movement 消息编码。"
  def encode(message), do: Wire.encode(2, @m1_messages, message)

  @doc "在网络边界一次解码/拒绝不合法帧。"
  def decode(bytes), do: Wire.decode(2, bytes, @m1_messages, &accept_m1/1)

  @doc "由同一量化整数还原单位圆输入；预测及服务端消费该结果。"
  def axes(%MmoContracts.Movement.InputFrame{axis_x: x, axis_z: z}) do
    x = x / 32767
    z = z / 32767
    length = max(1.0, :math.sqrt(x * x + z * z))
    {x / length, z / length}
  end

  @doc "action_flags 位常量：跳跃（bit 0）。"
  def action_jump, do: @action_jump

  @doc "action_flags 位常量：蓄势缓冲（bit 1）。"
  def action_brace, do: @action_brace

  @doc "限制输入幅度，不二次乘速度；前摇不能起跳，保留 brace 位。"
  def constrain({x, z, flags}, limit) do
    scale = max(1.0, :math.sqrt(x * x + z * z) / limit)
    {x / scale, z / scale, if(limit < 1.0, do: band(flags, bnot(@action_jump)), else: flags)}
  end

  defp accept_m1(%Movement.InputBatch{frames: frames}) do
    true = length(frames) in 1..6
    true = Enum.all?(frames, &(band(&1.action_flags, bnot(@valid_action_mask)) == 0))
    MmoContracts.Session.Wire.ordered!(Enum.map(frames, & &1.input_seq))
  end

  defp accept_m1(%Movement.Snapshot{records: records}) do
    MmoContracts.Session.Wire.ordered!(Enum.map(records, & &1.entity_id))
    true = Enum.all?(records, &(&1.life_generation > 0 and &1.body_status in 0..2))
    :ok
  end

  defp accept_m1(%Movement.SpeedScale{apply_tick: tick, factor: factor, input_limit: limit}) do
    true = tick > 0 and factor > 0.0 and factor <= 1.0 and limit > 0.0 and limit <= 1.0
    :ok
  end

  defp accept_m1(%Movement.Impulse{
         apply_tick: tick,
         impulse_seq: seq,
         impulse_ns: {jx, jy, jz},
         source_kind: kind
       }) do
    mag2 = jx * jx + jy * jy + jz * jz
    true = tick > 0 and seq > 0 and kind in 0..3 and mag2 > 0.0
    :ok
  end

  defp accept_m1(_), do: :ok
end
