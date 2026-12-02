defmodule VoxelRegion.MagicMomentumTest do
  use ExUnit.Case, async: true

  alias VoxelRegion.Magic.{Momentum, Semblance}

  defp target(id, pos, vel \\ {0.0, 0.0, 0.0}, mass_kg \\ 74.4) do
    %{
      id: id,
      position: pos,
      velocity: vel,
      profile: %{radius: 0.35, half_height: 0.9, mass_kg: mass_kg}
    }
  end

  test "Semblance.velocity/3 按重力衰减，无质量结构保持恒速" do
    assert Semblance.velocity({12.0, 5.0, 0.0}, 1.0, false) == {12.0, 5.0 - 9.81, 0.0}
    assert Semblance.velocity({30.0, 0.0, 0.0}, 2.0, true) == {30.0, 0.0, 0.0}
  end

  test "有质量投射物非弹性碰撞唯一分账满足动量与能量闭合，无质量交付零冲量" do
    # 0.5 kg 火球 12 m/s 撞击静止 74.4 kg 目标：m_eff = 0.5*74.4/74.9 ≈ 0.49666 kg
    c = Momentum.projectile_contact(500, {12.0, 0.0, 0.0}, 74.4, {0.0, 0.0, 0.0}, {1.0, 0.0, 0.0})
    {jx, jy, jz} = c.impulse_ns
    m_eff = 0.5 * 74.4 / (0.5 + 74.4)
    assert_in_delta jx, m_eff * 12.0, 1.0e-9
    assert_in_delta jy, 0.0, 1.0e-9
    assert_in_delta jz, 0.0, 1.0e-9
    # 发射初动能 36 J == 目标动能增量 + 机械耗散（质心系损失）+ 弹体残余动能近似（非弹性合并后总耗散+目标动能 <= 36 J）
    assert_in_delta c.target_dk_j, jx * jx / (2.0 * 74.4), 1.0e-9
    assert_in_delta c.mech_loss_j, 0.5 * m_eff * 144.0, 1.0e-9
    assert c.target_dk_j + c.mech_loss_j <= 36.0 + 1.0e-6

    # 无质量光弹交付零冲量
    zero = Momentum.projectile_contact(nil, {30.0, 0.0, 0.0}, 74.4, {0.0, 0.0, 0.0}, {1.0, 0.0, 0.0})
    assert zero.impulse_ns == {0.0, 0.0, 0.0}
    assert zero.mech_loss_j == 0.0
  end

  test "E3 爆发冲击波：账目严格闭合、ΔK 精确等于 E_t、墙后遮挡零冲量" do
    center = {10.0, 524.5, 32.5}
    released_mj = 450_000_000 # 450 kJ 火球
    radius_m = 3.82

    # 目标 1 在 1.5 m 无遮挡；目标 2 在 2.0 m 被体素墙遮挡；目标 3 在半径外（5.0 m）
    t1 = target(1, {11.5, 524.9, 32.5}, {2.0, 0.0, 0.0})
    t2 = target(2, {8.0, 524.9, 32.5})
    t3 = target(3, {15.0, 524.9, 32.5})

    occluded_fn = fn _origin, {dx, _dy, _dz}, _dist, st ->
      # -X 方向有墙遮挡目标 2
      {dx < 0.0, st}
    end

    {plan, :ok} = Momentum.burst_targets(center, radius_m, released_mj, [t1, t2, t3], occluded_fn, :ok)

    assert plan.mech_budget_mj == round(released_mj * Momentum.eta_mech())
    assert plan.delivered_mj + plan.fallback_mj == plan.mech_budget_mj
    assert [d] = plan.deliveries
    assert d.target.id == 1

    # 校验反解出的冲量 J 满足 ΔK = v_c·J + |J|²/(2m) == E_t（含已有径向速度交叉项）
    {jx, jy, jz} = d.impulse_ns
    {vx, vy, vz} = t1.velocity
    m = t1.profile.mass_kg
    dk = vx * jx + vy * jy + vz * jz + (jx * jx + jy * jy + jz * jz) / (2.0 * m)
    assert_in_delta dk, d.energy_j, 1.0e-6
    # 地面爆心带向上抬升角，确保离地击飞
    assert jy > 0.0
  end

  test "E3 多目标近距立体角总和超过 100% 时自动归一化，Σ E_t 永不超出 mech_budget_mj" do
    center = {0.0, 0.0, 0.0}
    released_mj = 1_000_000_000
    targets = for i <- 1..5, do: target(i, {0.35, 0.0, 0.0})

    {plan, :ok} = Momentum.burst_targets(center, 5.0, released_mj, targets, fn _, _, _, s -> {false, s} end, :ok)
    assert plan.delivered_mj <= plan.mech_budget_mj
    assert plan.delivered_mj + plan.fallback_mj == plan.mech_budget_mj
    assert length(plan.deliveries) == 5
  end

  test "act.throw 施法者反冲等于 -m_p·v_0，无质量或零速为 nil" do
    assert Momentum.throw_recoil(2000, {12.0, 2.0, -4.0}) == {-24.0, -4.0, 8.0}
    assert Momentum.throw_recoil(nil, {30.0, 0.0, 0.0}) == nil
    assert Momentum.throw_recoil(500, {0.0, 0.0, 0.0}) == nil
  end
end
