defmodule SceneServer.Body.MechanicalImpactTest do
  @moduledoc """
  分类：Test-only（算法层，Testing.md §2.1）。
  验证动量设计 §7.2 唯一机械外伤曲线 `Body.mechanical_impact/2`、手算标定表、蓄势缓冲、
  工具直接输入（实施稿 I7），以及 §7.3 腿伤进 `Body.movement_factor/1` 与修复闭账。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias SceneServer.Body

  @mass_kg 74.4

  test "探索友好跌落手算标定表（普通落地与蓄势缓冲）匹配设计 §7.2" do
    # {含空阻触地速 u_n, 预期普通 depth, 预期普通 life, 预期缓冲 depth, 预期缓冲 life}
    cases = [
      {6.95, 0.0, 100, 0.0, 100},
      {8.75, 0.0, 100, 0.0, 100},
      {10.66, 0.092, 91, 0.040, 96},
      {13.60, 0.364, 64, 0.193, 81},
      {16.43, 0.579, 42, 0.367, 63},
      {18.70, 0.696, 30, 0.494, 51},
      {23.74, 0.838, 16, 0.695, 30},
      {27.27, 0.887, 11, 0.781, 22}
    ]

    for {u_n, exp_depth, exp_life, exp_brace_depth, exp_brace_life} <- cases do
      dj = 0.5 * @mass_kg * u_n * u_n

      normal =
        Body.mechanical_impact(Body.new(), %{
          part: :legs,
          dissipated_j: dj,
          mass_kg: @mass_kg,
          contact_kind: :blunt,
          braced: false
        })

      braced =
        Body.mechanical_impact(Body.new(), %{
          part: :legs,
          dissipated_j: dj,
          mass_kg: @mass_kg,
          contact_kind: :blunt,
          braced: true
        })

      actual_depth = if normal.traumas[:legs], do: normal.traumas[:legs].depth, else: 0.0
      brace_depth = if braced.traumas[:legs], do: braced.traumas[:legs].depth, else: 0.0

      assert_in_delta actual_depth, exp_depth, 0.002, "u_n=#{u_n} normal"
      assert Body.life(normal) == exp_life, "u_n=#{u_n} normal life"
      assert_in_delta brace_depth, exp_brace_depth, 0.002, "u_n=#{u_n} braced"
      assert Body.life(braced) == exp_brace_life, "u_n=#{u_n} braced life"

      if normal.traumas[:legs] do
        w = normal.traumas[:legs]
        assert w.heal_s >= 30.0 and w.heal_s <= 1800.0
        assert w.protein_g >= 1.0 and w.protein_g <= 25.0
      end
    end
  end

  test "正常跑撞墙（8 m/s 躯干）与正常跳触顶（7 m/s 头顶）绝对零伤，高速撞墙产伤" do
    run_wall =
      Body.mechanical_impact(Body.new(), %{
        part: :torso,
        dissipated_j: 0.5 * @mass_kg * 8.0 * 8.0,
        mass_kg: @mass_kg,
        contact_kind: :blunt
      })

    assert run_wall == Body.new()

    jump_ceiling =
      Body.mechanical_impact(Body.new(), %{
        part: :head,
        dissipated_j: 0.5 * @mass_kg * 7.0 * 7.0,
        mass_kg: @mass_kg,
        contact_kind: :blunt
      })

    assert jump_ceiling == Body.new()

    fast_wall =
      Body.mechanical_impact(Body.new(), %{
        part: :torso,
        dissipated_j: 0.5 * @mass_kg * 15.0 * 15.0,
        mass_kg: @mass_kg,
        contact_kind: :blunt
      })

    assert fast_wall.traumas[:torso].depth > 0.4
    assert Body.life(fast_wall) < 60
  end

  test "工具直接输入不扣安全速度，按 I7 部位差异与锐器应力集中生效" do
    # 以躯干 depth = 0.2 反推：s = 0.2/0.98 = 0.2040816，E_eff = 4000 * (s/(1-s))^(2/3) ≈ 1614.43 J。
    energy_j = 1614.43

    torso =
      Body.mechanical_impact(Body.new(), %{part: :torso, energy_j: energy_j, contact_kind: :blunt})

    head =
      Body.mechanical_impact(Body.new(), %{part: :head, energy_j: energy_j, contact_kind: :blunt})

    legs =
      Body.mechanical_impact(Body.new(), %{part: :legs, energy_j: energy_j, contact_kind: :blunt})

    sharp =
      Body.mechanical_impact(Body.new(), %{part: :torso, energy_j: energy_j, contact_kind: :sharp})

    assert_in_delta torso.traumas[:torso].depth, 0.2, 0.002
    assert_in_delta torso.traumas[:torso].protein_g, 5.9, 0.05
    assert_in_delta torso.traumas[:torso].heal_s, 269.0, 2.0
    assert head.traumas[:head].depth > torso.traumas[:torso].depth
    assert_in_delta head.traumas[:head].depth, 0.35, 0.02
    assert legs.traumas[:legs].depth < torso.traumas[:torso].depth
    assert_in_delta legs.traumas[:legs].depth, 0.13, 0.02
    assert sharp.traumas[:torso].depth > torso.traumas[:torso].depth
  end

  test "腿伤降低 movement_factor，与冻伤取较小值、下限 0.25，随修复平滑恢复并蛋白闭账" do
    # 10 m 跌落腿伤：depth ≈ 0.3635 → f_legs = 1 - 0.65 * 0.3635 ≈ 0.7637。
    body =
      Body.mechanical_impact(Body.new(), %{
        part: :legs,
        dissipated_j: 0.5 * @mass_kg * 13.60 * 13.60,
        mass_kg: @mass_kg,
        contact_kind: :blunt
      })

    factor = Body.movement_factor(body)
    assert_in_delta factor, 1.0 - 0.65 * body.traumas[:legs].depth, 1.0e-12
    assert factor > 0.70 and factor < 0.80

    # 与深冻伤（0.65）并存时取较小值 0.65，不叠乘。
    frosted = %{body | frost_dose_k_s: 600.0}
    assert_in_delta Body.movement_factor(frosted), 0.65, 1.0e-12

    # 极重腿伤（depth = 0.98）保留 ≥ 0.363，绝不低于 0.25。
    severe = Body.trauma(Body.new(), :legs, %{depth: 0.98, protein_g: 25.0, heal_s: 1200.0})
    assert Body.movement_factor(severe) >= 0.35
    assert Body.movement_factor(severe) >= 0.25

    # 经 Body.Repair.heal/3 推进修复：蛋白与合成能闭账，movement_factor 平滑回升。
    {healed, account} = Body.Repair.heal(body, 60.0, 1.0)
    assert account.repair_protein_g > 0.0
    assert_in_delta body.protein_g - healed.protein_g, account.repair_protein_g, 1.0e-9

    assert_in_delta account.synth_j,
                    account.repair_protein_g * Body.params().synthesis_j_per_g,
                    1.0e-6

    assert Body.movement_factor(healed) > factor
  end
end
