defmodule MmoContracts.Voxel.ChunkOccupancy do
  @moduledoc "M1 ChunkOccupancy 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:coord, :n, :scale_m, :origin_m, :cells]
  defstruct @enforce_keys
end

defmodule MmoContracts.Voxel.SolidCollider do
  @moduledoc "结构运动学碰撞体（Hello 55）：唯一权威结构 id (seq, n)、米制中心/半尺寸与运动学轨迹（:static / :linear / :revolute）。"
  @enforce_keys [:seq, :n, :center_m, :half_m]
  defstruct @enforce_keys ++
              [
                motion_kind: :static,
                vel_mps: {0.0, 0.0, 0.0},
                arm_m: {0.0, 0.0, 0.0},
                axis: {0.0, 1.0, 0.0},
                angle0_rad: 0.0,
                omega_rad_s: 0.0,
                t0_us: 0,
                t1_us: 0
              ]
end

defmodule MmoContracts.Voxel.SolidOp do
  @moduledoc "结构运动学碰撞体增量操作（Hello 55）：op 为 :remove (0) 或 :set (1)。"
  @enforce_keys [:op, :seq, :n]
  defstruct @enforce_keys ++
              [
                center_m: nil,
                half_m: nil,
                motion_kind: :static,
                vel_mps: {0.0, 0.0, 0.0},
                arm_m: {0.0, 0.0, 0.0},
                axis: {0.0, 1.0, 0.0},
                angle0_rad: 0.0,
                omega_rad_s: 0.0,
                t0_us: 0,
                t1_us: 0
              ]
end

defmodule MmoContracts.Voxel.CanonicalSnapshot do
  @moduledoc "M1 CanonicalSnapshot 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [
    :content_version,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :regions,
    :chunks
  ]
  defstruct @enforce_keys ++ [solids: []]
end

defmodule MmoContracts.Voxel.CanonicalDelta do
  @moduledoc "M1 CanonicalDelta 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:transaction_seq, :transaction, :chunks]
  defstruct @enforce_keys ++ [solid_ops: []]
end

defmodule MmoContracts.Voxel.CollisionApplied do
  @moduledoc "M1 CollisionApplied 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :collision_revision, :transaction_seq, :apply_tick, :changed_chunks]
  defstruct @enforce_keys ++ [solid_ops: []]
end

defmodule MmoContracts.Voxel.CanonicalBootstrap do
  @moduledoc "M1 CanonicalBootstrap 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [
    :identity,
    :content_version,
    :collision_revision,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :travel_min_m,
    :travel_max_exclusive_m,
    :regions
  ]
  defstruct @enforce_keys ++ [solids: []]
end

defmodule MmoContracts.Voxel.TimelineFence do
  @moduledoc "M1 TimelineFence 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :server_tick, :transaction_seq, :collision_revision]
  defstruct @enforce_keys
end

defmodule MmoContracts.Voxel.CollisionWindow do
  @moduledoc "完整移动碰撞窗口在 apply_tick 原子替换；N 仍是 World 事务水位。"
  @enforce_keys [
    :identity,
    :apply_tick,
    :content_version,
    :collision_revision,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :travel_min_m,
    :travel_max_exclusive_m,
    :regions
  ]
  defstruct @enforce_keys ++ [solids: []]
end

defmodule MmoContracts.Voxel.Relocate do
  @moduledoc """
  全局系统功能（身体闭环 H2，Hello 31）：服务端对本人移动状态的一次不连续改写（复活回会话出生点）。
  语义：`apply_tick − 1` 时刻的状态换成 `state`，`apply_tick` 起按原输入从它推进；客户端据此重放预测。
  流送会话里它紧接在同一 `apply_tick` 的 CollisionWindow 之前（新窗口覆盖出生点），非流送会话单独发出。
  """
  @enforce_keys [:identity, :apply_tick, :state]
  defstruct @enforce_keys ++ [flags: 1]
end

defmodule MmoContracts.Voxel.PropertyBatch do
  @moduledoc "全局系统功能：同一窗口与提交点的完整属性快照或状态增量。"
  @enforce_keys [
    :identity,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :complete,
    :hp_enabled,
    :digest,
    :thermal_enabled,
    :ambient_kelvin,
    :epochs,
    :states
  ]
  # 协议 19：受保护区域记录（`Voxel.Codec.encode_protection/1`）；完整批次为窗口内全部区域，增量批次为本事务的变化。
  # 魔法 v2（Hello 46）：结构记录 v2（`Voxel.Codec.encode_structures/1`，每条 160 B），完整批次为窗口内全部存在中的结构，
  # 增量批次为本事务的变化（含删除与终止事件 live 2–6）。
  # 施放前摇（协议 27）：待施放记录（`Voxel.Codec.encode_casts/1`），完整批次为窗口内全部待施放，增量批次为本事务的变化。
  # 结构状态增量（Hello 46，`Voxel.Codec.encode_structure_states/1`，每条 20 B）：只在增量批次出现。
  # 能量爆发（Hello 49，`Voxel.Codec.encode_bursts/1`，每条 69 B）：瞬时事件，只在产生它的那笔事务的增量批次出现。
  defstruct @enforce_keys ++
              [
                protection: <<>>,
                structures: <<>>,
                casts: <<>>,
                structure_states: <<>>,
                bursts: <<>>
              ]
end
