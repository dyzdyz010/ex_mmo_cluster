defmodule VoxelRegion.AnimaFieldTest do
  @moduledoc """
  只测试：灵炁场纯函数（决策稿 `docs/10-active/magic/2026-11-26-anima-field-design.md` §2、§8.1）。

  参数取首片草案：φ₀ 2000 J/m³、τ 600 s、ε 1 J，宏格 1 m³ → rest = 2000 J。期望全部按契约公式手算（独立 Python 复算，
  数值写在断言旁），不取自被测函数。球内格数按“格心到球心距离 ≤ r”独立枚举得出。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.AnimaField

  @p %{background_j_per_m3: 2000.0, recovery_s: 600.0, snap_j: 1.0, gather_radius_m: 4.0, gather_power_w: 20_000.0}
  @tau_us 600_000_000

  test "闭式回补：无记录即静息；抽空的格经 τ 回到 2000·(1 − e⁻¹)；此刻早于地标时 Δt 取 0" do
    assert AnimaField.rest_j(@p) == 2000.0
    assert AnimaField.value(nil, @p, 123) == 2000.0
    r = %{a_j: 0.0, at_us: 1_000}
    # 2000·(1 − e^{−1}) = 1264.2411176571154
    assert_in_delta AnimaField.value(r, @p, 1_000 + @tau_us), 1264.2411176571154, 1.0e-9
    # 跨重启墙钟回拨：t < t₀ 时 Δt = 0，值仍为 A₀，不让偏差反向放大。
    assert AnimaField.value(r, @p, 0) == 0.0
    # 高于静息的格同样回落：4000 → 2000 + 2000·e^{−1} = 2735.758882342885
    assert_in_delta AnimaField.value(%{a_j: 4000.0, at_us: 0}, @p, @tau_us), 2735.758882342885, 1.0e-9
  end

  test "吸附契约：偏差 ≤ ε 即静息；到期时刻 = t₀ + ⌈τ·ln(|A₀ − rest| / ε)⌉" do
    assert AnimaField.value(%{a_j: 2001.0, at_us: 0}, @p, 0) == 2000.0
    assert AnimaField.value(%{a_j: 1999.0, at_us: 0}, @p, 0) == 2000.0
    assert AnimaField.value(%{a_j: 2001.5, at_us: 0}, @p, 0) == 2001.5
    # 600 s × ln 2000 = 4560.541475725249 s → 4 560 541 476 µs（向上取整）
    assert AnimaField.expires_at_us(%{a_j: 0.0, at_us: 0}, @p) == 4_560_541_476
    assert AnimaField.value(%{a_j: 0.0, at_us: 0}, @p, 4_560_541_476) == 2000.0
    # 到期前 1 s 偏差 1.0016680563 J > ε，仍未吸附。
    assert AnimaField.value(%{a_j: 0.0, at_us: 0}, @p, 4_559_541_476) < 2000.0
    # 已在阈值内的记录到期即其地标。
    assert AnimaField.expires_at_us(%{a_j: 2000.5, at_us: 77}, @p) == 77
  end

  test "球：格心落在球内（含边界）" do
    assert AnimaField.sphere({0.5, 0.5, 0.5}, 0.6) == [{0, 0, 0}]
    # 半径 1 m、球心在格心：本格 + 6 个面邻（格心距恰为 1 m，含边界）。
    assert Enum.sort(AnimaField.sphere({0.5, 0.5, 0.5}, 1.0)) ==
             Enum.sort([{0, 0, 0}, {1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}])
    # 世界测试的手边点 (1.0, 2.5, 0.5)、r = 4 m：独立枚举 256 格。
    assert length(AnimaField.sphere({1.0, 2.5, 0.5}, 4.0)) == 256
  end

  test "按比例取用：1000 / 3000 取 2000 → 500 / 1500；未触及静息格不写；Σ写回变化 = 背景流入 − 取走" do
    records = %{{0, 0, 0} => %{a_j: 1000.0, at_us: 0}, {1, 0, 0} => %{a_j: 3000.0, at_us: 0}}
    {values, total} = AnimaField.available(records, [{0, 0, 0}, {1, 0, 0}], @p, 0)
    assert total == 4000.0
    change = AnimaField.take(records, values, total, 2000.0, @p, 0)
    assert change.delta == %{{0, 0, 0} => %{a_j: 500.0, at_us: 0}, {1, 0, 0} => %{a_j: 1500.0, at_us: 0}}
    assert change.background_j == 0.0

    # 取 0：静息格保持无记录，不进增量。
    {values, total} = AnimaField.available(%{}, [{5, 5, 5}], @p, 0)
    assert AnimaField.take(%{}, values, total, 0.0, @p, 0).delta == %{}
  end

  test "写回兑现回补：抽空格经 τ 有 1264.24 J，取 264.24 J 后记 1000 J；背景流入 = 1264.24 J" do
    records = %{{0, 0, 0} => %{a_j: 0.0, at_us: 0}}
    {values, total} = AnimaField.available(records, [{0, 0, 0}], @p, @tau_us)
    change = AnimaField.take(records, values, total, 264.2411176571154, @p, @tau_us)
    assert_in_delta change.delta[{0, 0, 0}].a_j, 1000.0, 1.0e-9
    assert change.delta[{0, 0, 0}].at_us == @tau_us
    assert_in_delta change.background_j, 1264.2411176571154, 1.0e-9
    # 闭合：S − L = 1000 − 0 = 背景 1264.24 − 取走 264.24。
    assert_in_delta change.background_j - 264.2411176571154, 1000.0, 1.0e-9
  end

  test "写回吸附：2002 J 取 1 J 余 2001 J（偏差 = ε）→ 删记录，残差 −1 J 计入背景流入" do
    records = %{{0, 0, 0} => %{a_j: 2002.0, at_us: 0}}
    {values, total} = AnimaField.available(records, [{0, 0, 0}], @p, 0)
    change = AnimaField.take(records, values, total, 1.0, @p, 0)
    assert change.delta == %{{0, 0, 0} => nil}
    # 闭合：S − L = 2000 − 2002 = −2 = 背景 (−1) − 取走 1。
    assert_in_delta change.background_j, -1.0, 1.0e-9
    assert AnimaField.apply_delta(records, change.delta) == %{}
  end

  test "读数：偏离总量与待兑现回补" do
    records = %{{0, 0, 0} => %{a_j: 0.0, at_us: 0}, {1, 0, 0} => %{a_j: 4000.0, at_us: 0}}
    # τ 后：1264.2411 − 2000 = −735.7589；2735.7589 − 2000 = +735.7589 → 偏离和 0。
    assert_in_delta AnimaField.deviation_j(records, @p, @tau_us), 0.0, 1.0e-9
    # 待兑现：(1264.2411 − 0) + (2735.7589 − 4000) = 0。
    assert_in_delta AnimaField.pending_j(records, @p, @tau_us), 0.0, 1.0e-9
    assert_in_delta AnimaField.pending_j(Map.take(records, [{0, 0, 0}]), @p, @tau_us), 1264.2411176571154, 1.0e-9
  end

  test "聚灵系数 μ = 500：静息量 1 MJ、闭式回补、到期时刻与混合球按比例取用" do
    assert AnimaField.rest_j(@p, 500.0) == 1_000_000.0
    assert AnimaField.value(nil, @p, 0, 500.0) == 1_000_000.0

    # 从 0 经 τ 回补：1_000_000 · (1 − e⁻¹) = 632_120.5588285577 J。
    assert_in_delta AnimaField.value(%{a_j: 0.0, at_us: 0}, @p, @tau_us, 500.0),
                    632_120.5588285577,
                    1.0e-6

    # 从 2000 经 τ 回补：1_000_000 + (2000 − 1_000_000)·e⁻¹ = 632_856.3177109006 J。
    assert_in_delta AnimaField.value(%{a_j: 2000.0, at_us: 0}, @p, @tau_us, 500.0),
                    632_856.3177109006,
                    1.0e-6

    # 600 s × ln(1_000_000 / 1) = 8289.306334572496 s → 8_289_306_335 µs（向上取整）。
    assert AnimaField.expires_at_us(%{a_j: 0.0, at_us: 0}, @p, 500.0) == 8_289_306_335

    # 混合球：聚灵石 1 MJ ({0, 0, 0}) + 普通格 2 kJ ({1, 0, 0})，总计 1_002_000 J，按比例取走 501_000 J（恰一半）。
    mu_fn = fn
      {0, 0, 0} -> 500.0
      _ -> 1.0
    end

    {values, total} = AnimaField.available(%{}, [{0, 0, 0}, {1, 0, 0}], @p, 0, mu_fn)
    assert total == 1_002_000.0
    change = AnimaField.take(%{}, values, total, 501_000.0, @p, 0, mu_fn)
    assert change.delta == %{{0, 0, 0} => %{a_j: 500_000.0, at_us: 0}, {1, 0, 0} => %{a_j: 1000.0, at_us: 0}}
    assert change.background_j == 0.0

    next = AnimaField.apply_delta(%{}, change.delta)
    # 偏离：(500_000 − 1_000_000) + (1000 − 2000) = −501_000 J；此刻待兑现 0。
    assert_in_delta AnimaField.deviation_j(next, @p, 0, mu_fn), -501_000.0, 1.0e-9
    assert_in_delta AnimaField.pending_j(next, @p, 0, mu_fn), 0.0, 1.0e-9
  end

  test "shift_rest/4：空气→聚灵石不白嫖、满聚灵石→空气保留并回落、回补后挖掉精确闭合" do
    # 相同 μ 跳过，零增量。
    assert AnimaField.shift_rest(%{}, [{{0, 0, 0}, 1.0, 1.0}], @p, 0) == %{
             delta: %{},
             background_j: 0.0,
             rest_shift_j: 0.0
           }

    # 1) 空气(2 kJ) → 聚灵石(rest 1 MJ)：A 保持 2 kJ，rest_shift = −998 kJ，无白嫖。
    s1 = AnimaField.shift_rest(%{}, [{{0, 0, 0}, 1.0, 500.0}], @p, 0)
    assert s1.delta == %{{0, 0, 0} => %{a_j: 2000.0, at_us: 0}}
    assert s1.background_j == 0.0
    assert s1.rest_shift_j == -998_000.0

    # 2) 满聚灵石(无记录 = 1 MJ) → 空气(rest 2 kJ)：A 保持 1 MJ，rest_shift = +998 kJ，随后经 τ 回落。
    s2 = AnimaField.shift_rest(%{}, [{{1, 0, 0}, 500.0, 1.0}], @p, 0)
    assert s2.delta == %{{1, 0, 0} => %{a_j: 1_000_000.0, at_us: 0}}
    assert s2.background_j == 0.0
    assert s2.rest_shift_j == 998_000.0
    # 2000 + (1_000_000 − 2000)·e⁻¹ = 369_143.68228909944 J。
    assert_in_delta AnimaField.value(s2.delta[{1, 0, 0}], @p, @tau_us, 1.0),
                    369_143.68228909944,
                    1.0e-6

    # 3) 空气 2 kJ → 聚灵石，经 τ 回补至 632_856.3177109006 J 后挖掉变空气：核对 background_j、rest_shift_j 与闭合式。
    r1 = AnimaField.apply_delta(%{}, s1.delta)
    mu_stone = fn _ -> 500.0 end
    mu_air = fn _ -> 1.0 end

    # 挖掉前在 τ 时刻闭合：deviation = bg(0) + pending + rest_shift(-998_000)。
    assert_in_delta AnimaField.deviation_j(r1, @p, @tau_us, mu_stone),
                    AnimaField.pending_j(r1, @p, @tau_us, mu_stone) + s1.rest_shift_j,
                    1.0e-6

    s3 = AnimaField.shift_rest(r1, [{{0, 0, 0}, 500.0, 1.0}], @p, @tau_us)
    assert_in_delta s3.delta[{0, 0, 0}].a_j, 632_856.3177109006, 1.0e-6
    assert s3.delta[{0, 0, 0}].at_us == @tau_us
    assert_in_delta s3.background_j, 630_856.3177109006, 1.0e-6
    assert s3.rest_shift_j == 998_000.0

    r2 = AnimaField.apply_delta(r1, s3.delta)
    total_bg = s1.background_j + s3.background_j
    total_shift = s1.rest_shift_j + s3.rest_shift_j
    assert total_shift == 0.0
    # 挖掉后在 τ 与 2τ 时刻均精确闭合：deviation = total_bg + pending + total_shift。
    for t <- [@tau_us, 2 * @tau_us] do
      assert_in_delta AnimaField.deviation_j(r2, @p, t, mu_air),
                      total_bg + AnimaField.pending_j(r2, @p, t, mu_air) + total_shift,
                      1.0e-6
    end
  end
end
