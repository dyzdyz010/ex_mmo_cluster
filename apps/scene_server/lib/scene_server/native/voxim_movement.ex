defmodule SceneServer.Native.VoximMovement do
  @moduledoc """
  M1 在线共享运动内核的精确 POD tuple 接口。

  Scene 构建并发布只读 world；玩家共享对应版本，Gate 不接收 resource。角色状态完全来自每次参数，
  本模块不保存第二份积分状态，不解网络 bytes，也不读取资产和材质。
  profile/state/operation tuple 顺序以 Voxim Docs/M1/plan.md §2.8 为准。
  """
  use Rustler, otp_app: :scene_server, crate: "voxim_movement_nif"

  @doc "创建空的派生碰撞世界。"
  def new_world(), do: :erlang.nif_error(:nif_not_loaded)
  @doc "Read resident native {collider_count, compound_count, compound_child_count}; no rebuild."
  def world_stats(_world), do: :erlang.nif_error(:nif_not_loaded)
  @doc "按唯一 coord 升序构建新只读版本，返回新句柄；原句柄不变，BVH 仅刷新一次。"
  def set_chunks(_world, _operations), do: :erlang.nif_error(:nif_not_loaded)
  @doc "按唯一 (seq, n) 升序批量设置或移除结构碰撞体（支持 :static / :linear / :revolute），返回新只读句柄；原句柄不变，BVH 仅刷新一次。"
  def set_structures(_world, _operations), do: :erlang.nif_error(:nif_not_loaded)
  @doc "单次克隆并原子应用有序 chunk 与结构碰撞体变更，返回新只读句柄，BVH 仅刷新一次。"
  def apply_updates(_world, _chunk_operations, _solid_operations),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc "设置或替换单个静止结构长方体碰撞体，返回新只读句柄；原句柄不变。"
  def set_structure(_world, _seq, _n, _center_m, _half_m), do: :erlang.nif_error(:nif_not_loaded)
  @doc "移除单个结构碰撞体（静止或运动学，不存在时幂等），返回新只读句柄；原句柄不变。"
  def remove_structure(_world, _seq, _n), do: :erlang.nif_error(:nif_not_loaded)

  @doc "返回当前世界所有活跃运动学结构的最大表面速度上界（m/s）；无运动结构时为 0.0。"
  def kinematic_dv_bound(_world), do: :erlang.nif_error(:nif_not_loaded)

  @doc "按 entity_id 升序以 1/60 秒各推进一次（输入项为 {id, state, {x, z, action_flags}, movement_factor, input_limit, impulses, step_time_us}，亦兼容省略 step_time_us 的 6-tuple），返回同序 {id, state, contacts, energy}（contacts 每项为 12-tuple 含 surface_class，energy 为 10-tuple 含 support_work_j、water_immersion 与 foot_surface_class）。"
  def step_characters(_world, _profile, _characters), do: :erlang.nif_error(:nif_not_loaded)

  @doc "返回共享内核本步查询的保守米制 AABB（impulse_dv_bound 为本步外力冲量 Δv 上界，kinematic_dv_bound 为活跃运动学结构最大表面速度上界）。"
  def query_bounds(profile, state, impulse_dv_bound),
    do: query_bounds(profile, state, impulse_dv_bound, 0.0)

  def query_bounds(_profile, _state, _impulse_dv_bound, _kinematic_dv_bound),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc "越界固定步停在上一合法状态，复用两端共享的活动范围接纳规则。"
  def constrain_travel(_previous, _next, _bounds), do: :erlang.nif_error(:nif_not_loaded)
  @doc "沿 probe 下扫至 min_center_y，首个接触合法才返回出生状态。"
  def find_spawn(_world, _profile, _probe, _min_center_y), do: :erlang.nif_error(:nif_not_loaded)

  @doc "几何变更拍上的纯几何有界恢复；返回 `{:clear | :recovered | :embedded, state}`，普通无变更帧不得调用。"
  def recover_geometry(_world, _profile, _state, _travel_bounds),
    do: :erlang.nif_error(:nif_not_loaded)
end
