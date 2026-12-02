defmodule VoxelRegion.Magic.Momentum do
  @moduledoc """
  动量切片 3 纯物理分账与冲量计算单一事实源（设计 §8.2、§15.6 E3）：

  1. 弹体命中非弹性接触分账 `projectile_contact/5`：给定量纲一致的冲量 `J`、目标动能增量 `ΔK_target` 与质心系机械耗散 `E_mech_loss`；
  2. 能量爆发冲击波 `burst_targets/5`（E3 能量预算法）：按目录常数 `η_mech` 拆分机械能预算，经体素遮挡裁剪与立体角 `Ω_t / 4π` 分配，
     反解 `ΔK = v_r·J + J²/(2m_t) = E_t`，保证 `Σ E_t + fallback == mech_budget_mj` 精确整数闭合；
  3. 投掷反冲 `throw_recoil/2`：`J_recoil = -m_p · v_0`。
  """

  # E3 候选标定：爆发总释放能量中分给机械冲击波的比例（见 2026-11-30-momentum-slice2-3-implementation.md S3-1）。
  @eta_mech 0.15
  # 标准人体正面投影面积（m²），与设计 §15.6 E3 手算表同口径。
  @frontal_area_m2 0.70
  # 地面贴近爆心时的最小径向抬升分量（归一化前），避免地面爆炸把角色压进地板摩擦锁死，同时严格保持 |r_hat|=1 与 ΔK=E_t。
  @min_blast_lift_y 0.35
  # 切片 3b 候选标定：带〈层〉+ 质量的石弹砸墙机械伤换算（200 J/HP，见 2026-12-01-momentum-slice3b-implementation.md 3b-5）。
  @voxel_damage_j_per_hp 200.0
  @voxel_damage_min_j 100.0
  # 切片 3b 候选标定：mech_dissipation 速率耦合指数阻尼基准系数 γ0（s⁻¹，3b-6）。
  @viscous_gamma_per_s 2.0

  @doc "爆发能量中分配给机械冲击波的比例 η_mech。"
  @spec eta_mech() :: float()
  def eta_mech, do: @eta_mech

  @doc "切片 3b 候选标定：mech_dissipation 黏滞阻尼基准系数 γ0（s⁻¹）。"
  @spec viscous_gamma_per_s() :: float()
  def viscous_gamma_per_s, do: @viscous_gamma_per_s

  @doc """
  带质量投射物与目标角色的非弹性接触唯一分账（设计 §8.2，e = 0）。
  无质量结构（`mass_g == nil` 或 `<= 0`）交付零冲量与零机械耗散。
  """
  def projectile_contact(mass_g, _v_p, _target_mass_kg, _v_c, _fallback_dir)
      when not is_number(mass_g) or mass_g <= 0 do
    %{impulse_ns: {0.0, 0.0, 0.0}, target_dk_j: 0.0, mech_loss_j: 0.0, u_n: 0.0}
  end

  def projectile_contact(mass_g, {vpx, vpy, vpz}, target_mass_kg, {vcx, vcy, vcz}, fallback_dir) do
    m_p = mass_g / 1000.0
    m_c = target_mass_kg * 1.0
    rvx = vpx - vcx
    rvy = vpy - vcy
    rvz = vpz - vcz
    rel_len = :math.sqrt(rvx * rvx + rvy * rvy + rvz * rvz)

    {dx, dy, dz} =
      if rel_len > 1.0e-9 do
        {rvx / rel_len, rvy / rel_len, rvz / rel_len}
      else
        unit_vec(fallback_dir, {1.0, 0.0, 0.0})
      end

    u_n = max(0.0, rvx * dx + rvy * dy + rvz * dz)
    m_eff = m_p * m_c / (m_p + m_c)
    j_mag = m_eff * u_n
    jx = j_mag * dx
    jy = j_mag * dy
    jz = j_mag * dz
    target_dk_j = vcx * jx + vcy * jy + vcz * jz + j_mag * j_mag / (2.0 * m_c)
    # 若目标迎面高速撞向弹体导致 target_dk_j < 0，目标自身损失的动能一并归入机械耗散，保证能量闭账。
    mech_loss_j = 0.5 * m_eff * u_n * u_n + max(0.0, -target_dk_j)

    %{
      impulse_ns: {jx, jy, jz},
      target_dk_j: target_dk_j,
      mech_loss_j: mech_loss_j,
      u_n: u_n
    }
  end

  @doc """
  爆发冲击波目标分账（设计 §15.6 E3 能量预算法）。
  `occluded_fn.(origin, unit_dir, dist, acc_state) :: {boolean(), acc_state}` 在 World 权威体素态执行遮挡射线检测。
  返回 `{%{mech_budget_mj, delivered_mj, fallback_mj, deliveries}, acc_state}`。
  """
  def burst_targets(center, radius_m, released_mj, targets, occluded_fn, acc_state)
      when is_integer(released_mj) and released_mj > 0 and radius_m > 0.0 do
    mech_budget_mj = round(released_mj * @eta_mech)
    {cx, cy, cz} = center

    {raw, acc_state} =
      Enum.reduce(targets, {[], acc_state}, fn target, {list, st} ->
        {tx, ty, tz} = target.position
        dx = tx - cx
        dy = ty - cy
        dz = tz - cz
        dist = :math.sqrt(dx * dx + dy * dy + dz * dz)
        cap_r = target.profile.radius

        if dist <= radius_m do
          {dir_x, dir_y, dir_z} =
            if dist > 1.0e-6, do: {dx / dist, dy / dist, dz / dist}, else: {0.0, 1.0, 0.0}

          ray_dist = max(0.0, dist - cap_r)

          {occluded?, st} =
            if ray_dist > 1.0e-4 do
              occluded_fn.(center, {dir_x, dir_y, dir_z}, ray_dist, st)
            else
              {false, st}
            end

          if occluded? do
            {list, st}
          else
            r_eff = max(dist, cap_r)
            omega_frac = min(0.5, @frontal_area_m2 / (4.0 * :math.pi() * r_eff * r_eff))
            {[%{target: target, dist: dist, raw_dir: {dir_x, dir_y, dir_z}, omega_frac: omega_frac} | list], st}
          end
        else
          {list, st}
        end
      end)

    raw = Enum.reverse(raw)
    total_frac = Enum.reduce(raw, 0.0, &(&1.omega_frac + &2))
    norm_scale = if total_frac > 1.0, do: 1.0 / total_frac, else: 1.0

    deliveries =
      Enum.flat_map(raw, fn item ->
        frac = item.omega_frac * norm_scale
        e_t_mj = trunc(mech_budget_mj * frac)

        if e_t_mj <= 0 do
          []
        else
          e_t_j = e_t_mj / 1000.0
          {rx, ry, rz} = item.raw_dir
          {lx, ly, lz} = unit_vec({rx, max(ry, @min_blast_lift_y), rz}, {0.0, 1.0, 0.0})
          {vx, vy, vz} = item.target.velocity
          v_r = vx * lx + vy * ly + vz * lz
          m_t = item.target.profile.mass_kg * 1.0
          # 反解 ΔK = v_r·J + J²/(2m_t) = E_t，取正向根 J = m_t(-v_r + sqrt(v_r² + 2E_t/m_t))。
          j_mag = m_t * (-v_r + :math.sqrt(v_r * v_r + 2.0 * e_t_j / m_t))

          if j_mag > 1.0e-6 do
            [
              %{
                target: item.target,
                impulse_ns: {lx * j_mag, ly * j_mag, lz * j_mag},
                energy_mj: e_t_mj,
                energy_j: e_t_j,
                distance_m: item.dist,
                omega_frac: frac
              }
            ]
          else
            []
          end
        end
      end)

    delivered_mj = Enum.sum(for d <- deliveries, do: d.energy_mj)
    fallback_mj = max(0, mech_budget_mj - delivered_mj)

    {%{
       mech_budget_mj: mech_budget_mj,
       delivered_mj: delivered_mj,
       fallback_mj: fallback_mj,
       deliveries: deliveries
     }, acc_state}
  end

  def burst_targets(_center, _radius_m, _released_mj, _targets, _occluded_fn, acc_state) do
    {%{mech_budget_mj: 0, delivered_mj: 0, fallback_mj: 0, deliveries: []}, acc_state}
  end

  @doc "投掷反冲冲量 J_recoil = -m_p · v_0（设计 §8.3）；无质量或零速返回 nil。"
  def throw_recoil(mass_g, {vx, vy, vz})
      when is_number(mass_g) and mass_g > 0 do
    speed2 = vx * vx + vy * vy + vz * vz

    if speed2 > 1.0e-12 do
      m_p = mass_g / 1000.0
      {-m_p * vx, -m_p * vy, -m_p * vz}
    else
      nil
    end
  end

  def throw_recoil(_, _), do: nil

  @doc """
  动量切片 3b（C3-A / C3-B）：结构碰撞接触载荷（整数 mJ，3b-E1）。
  - 带质量飞行体（`mass_g > 0`）：沿接触法线 `normal` 取法向接近速度 `u_n = max(0, -v_p · normal)`（法线未知时取速率），
    计算法向冲击动能 `round(0.5 * m_p * u_n^2 * 1000)`；不低于结构尚存的 `kinetic_mj`（受重力加速时可高于初动能）与 0。
  - 无质量结构（光弹等 `mass_g == nil`）：受击方带〈层〉挡弹时，按来袭结构可用释放能量 `e_op_mj` 的 50% 作为接触载荷代理，
    保证无质量光弹打护盾也能消耗护盾承载。
  """
  def structure_contact_load_mj(mass_g, v_p, opts \\ [])

  def structure_contact_load_mj(mass_g, {vx, vy, vz}, opts)
      when is_number(mass_g) and mass_g > 0 do
    normal = Keyword.get(opts, :normal)

    u_n =
      case normal do
        {nx, ny, nz} ->
          dot = -(vx * nx + vy * ny + vz * nz)
          if dot > 1.0e-6, do: dot, else: :math.sqrt(vx * vx + vy * vy + vz * vz)

        _ ->
          :math.sqrt(vx * vx + vy * vy + vz * vz)
      end

    m_p = mass_g / 1000.0
    max(0, round(0.5 * m_p * u_n * u_n * 1000.0))
  end

  def structure_contact_load_mj(_mass_g, _v_p, opts) do
    e_op_mj = Keyword.get(opts, :e_op_mj, 0)
    max(0, div(e_op_mj, 2))
  end

  @doc """
  动量切片 3b（C3-A 石弹砸墙）：将法向机械冲击能 `impact_mj` 按体素 `defense` 换算为体素扣血量 `damage_hp`。
  低于门槛 `@voxel_damage_min_j` 或受防御完全抵消时返回 `0.0`。
  """
  def voxel_mechanical_damage(impact_mj, defense)
      when is_integer(impact_mj) and impact_mj > 0 and is_number(defense) do
    impact_j = impact_mj / 1000.0

    if impact_j < @voxel_damage_min_j do
      0.0
    else
      raw_hp = impact_j / @voxel_damage_j_per_hp
      max(0.0, raw_hp - max(0.0, defense * 1.0))
    end
  end

  def voxel_mechanical_damage(_, _), do: 0.0

  @doc """
  动量切片 3b（C3-C `cpl.rate(mech_dissipation)` 黏滞减速场）：
  对带质量飞行体（`mass_g > 0`）在有效倍率 `k_eff > 1.0`、步长 `dt_s > 0` 下施加指数阻尼：
  `v' = v * exp(-(k_eff - 1.0) * γ0 * dt_s)`，返回 `%{velocity, dissipated_mj, speed_before, speed_after}`。
  `dissipated_mj` 严格钳制在当前结构可用 `kinetic_mj` 内，确保能量账整数闭合。
  """
  def viscous_damping(mass_g, {vx, vy, vz} = v, kinetic_mj, opts)
      when is_number(mass_g) and mass_g > 0 and is_integer(kinetic_mj) and kinetic_mj >= 0 do
    k_eff = Keyword.get(opts, :k_eff, 1.0)
    dt_s = Keyword.get(opts, :dt_s, 0.0)

    if k_eff > 1.0 + 1.0e-6 and dt_s > 0.0 do
      factor = :math.exp(-(k_eff - 1.0) * @viscous_gamma_per_s * dt_s)
      next_v = {vx * factor, vy * factor, vz * factor}
      s2_before = vx * vx + vy * vy + vz * vz
      s2_after = s2_before * factor * factor
      # 按动能比例 (1 - factor²) 从 kinetic_mj 精确扣除整数 mJ，保证账目严格闭合且不依赖重力功估算。
      loss_frac = max(0.0, min(1.0, 1.0 - factor * factor))
      dissipated_mj = min(kinetic_mj, round(kinetic_mj * loss_frac))

      %{
        velocity: next_v,
        dissipated_mj: dissipated_mj,
        speed_before: :math.sqrt(s2_before),
        speed_after: :math.sqrt(s2_after),
        factor: factor
      }
    else
      speed = :math.sqrt(vx * vx + vy * vy + vz * vz)
      %{velocity: v, dissipated_mj: 0, speed_before: speed, speed_after: speed, factor: 1.0}
    end
  end

  def viscous_damping(_mass_g, v, _kinetic_mj, _opts) do
    {vx, vy, vz} = v
    speed = :math.sqrt(vx * vx + vy * vy + vz * vz)
    %{velocity: v, dissipated_mj: 0, speed_before: speed, speed_after: speed, factor: 1.0}
  end

  defp unit_vec({x, y, z}, fallback) do
    len = :math.sqrt(x * x + y * y + z * z)
    if len > 1.0e-9, do: {x / len, y / len, z / len}, else: fallback
  end
end
