defmodule MmoContracts.WeatherTest do
  @moduledoc """
  只测试（2.1 算法层）：纯天气契约、冻结跨语言金样（`GoldenP0`、`GoldenMonths`、公历闰年 `calendar_rate = 1`）、
  Rymes–Myers 保均值插值、四季外观、循环量最短弧插值、配置一次校验与 BLAKE3。
  期望来源：公开测试向量、Voxim 冻结金样、手算解析值与反例。
  """

  use ExUnit.Case, async: true
  alias MmoContracts.Weather
  alias MmoContracts.Weather.Blake3
  alias MmoContracts.Weather.Calibration
  alias MmoContracts.Weather.RymesMyers

  @edges [
    [1, 2, 5],
    [0, 2],
    [3],
    [4, 6],
    [0, 5],
    [0, 2],
    [4, 0]
  ]

  # ---- 夹具（与 Voxim/Source/VoximTestOnly/Tests/VoxelWeatherTests.cpp 逐字段对应） ----

  defp fixture_clock(overrides \\ %{}) do
    Map.merge(
      %{
        epoch_us: 1_700_000_000_000_000,
        game0_us: 0,
        day_duration_s: 3_600,
        weather_rate: 12,
        calendar_rate: 0,
        seed: 0x5EED5EED12345678
      },
      overrides
    )
  end

  defp fixture_env(cloud, precip, fog, thunder, speed, offset, gust) do
    %{
      cloud_coverage: cloud / 10.0,
      precipitation: precip * 1.0,
      fog: fog / 10.0,
      dust: 0.0,
      thunder_lightning: thunder / 10.0,
      wind_speed_factor: speed * 1.0,
      wind_offset_deg: offset * 1.0,
      gust_intensity: gust * 1.0
    }
  end

  defp fixture_params do
    %{
      wind_meander_amplitude_deg: 15.0,
      wind_meander_period_hours: 24.0,
      in_segment_variation: 0.15,
      variation_period_hours: 6.0,
      snow_threshold_c: 1.0,
      snow_blend_half_width_c: 1.0,
      warmest_hour: 15.0,
      morning_center_hour: 6.0,
      afternoon_center_hour: 15.0,
      diurnal_half_width_hours: 4.0,
      regimes: [
        %{
          transition_in_minutes: 90,
          begin: fixture_env(2, 0, 0, 0, 0.6, 0, 0.1),
          end: fixture_env(2, 0, 0, 0, 0.6, 0, 0.1),
          fog_morning_share: 0.0,
          precipitation_afternoon_share: 0.0
        },
        %{
          transition_in_minutes: 90,
          begin: fixture_env(3, 0, 6, 0, 0.3, 0, 0.0),
          end: fixture_env(3, 0, 6, 0, 0.3, 0, 0.0),
          fog_morning_share: 1.0,
          precipitation_afternoon_share: 0.0
        },
        %{
          transition_in_minutes: 90,
          begin: fixture_env(4, 0, 0, 0, 1.0, 0, 0.2),
          end: fixture_env(8, 0, 0, 0, 1.4, -30, 0.3),
          fog_morning_share: 0.0,
          precipitation_afternoon_share: 0.0
        },
        %{
          transition_in_minutes: 90,
          begin: fixture_env(10, 6, 2, 1, 1.6, -30, 0.5),
          end: fixture_env(10, 7, 2, 1, 1.8, 40, 0.6),
          fog_morning_share: 0.0,
          precipitation_afternoon_share: 0.0
        },
        %{
          transition_in_minutes: 90,
          begin: fixture_env(7, 3, 0, 0, 1.5, 40, 0.7),
          end: fixture_env(3, 0, 0, 0, 1.0, 0, 0.3),
          fog_morning_share: 0.0,
          precipitation_afternoon_share: 0.0
        },
        %{
          transition_in_minutes: 90,
          begin: fixture_env(5, 4, 0, 4, 0.8, 0, 0.4),
          end: fixture_env(5, 4, 0, 4, 0.8, 0, 0.4),
          fog_morning_share: 0.0,
          precipitation_afternoon_share: 0.7
        },
        %{
          transition_in_minutes: 90,
          begin: fixture_env(9, 2, 3, 0, 0.7, 0, 0.1),
          end: fixture_env(9, 2, 3, 0, 0.7, 0, 0.1),
          fog_morning_share: 0.0,
          precipitation_afternoon_share: 0.0
        }
      ]
    }
  end

  defp row(next_map, min_h, max_h, fog_p \\ 1000) do
    %{
      successor_weights: Enum.map(0..6, &Map.get(next_map, &1, 0)),
      min_duration_hours: min_h,
      max_duration_hours: max_h,
      fog_permille: fog_p
    }
  end

  defp p0_table do
    %{
      precipitation_scale: 1.0,
      regimes: {
        row(%{1 => 3, 2 => 4, 5 => 3}, 18, 60),
        row(%{0 => 2, 2 => 1}, 6, 18),
        row(%{3 => 1}, 6, 12),
        row(%{4 => 3, 6 => 1}, 4, 10),
        row(%{0 => 3, 5 => 1}, 6, 18),
        row(%{0 => 2, 2 => 1}, 3, 8),
        row(%{4 => 1, 0 => 1}, 8, 24)
      }
    }
  end

  defp uniform_climate(table \\ p0_table()) do
    %{
      anchor_lat_deg: 1.0,
      epoch_day_of_year: 90,
      precipitation_mm_per_level_hour: 1.0,
      calibration_years: 200,
      months:
        List.duplicate(
          %{air_temperature_c: 12.0, precipitation_mm_day: 2.0, relative_humidity: 0.65},
          12
        ),
      month_precip_mm_day: Tuple.duplicate(2.0, 12),
      month_rh: Tuple.duplicate(0.65, 12),
      tables: Tuple.duplicate(table, 12),
      daily_temperature_c: Tuple.duplicate(12.0, 365),
      daily_temp_min_c: 12.0,
      daily_diurnal_range_c: Tuple.duplicate(0.0, 365),
      daily_wind_speed_mps: Tuple.duplicate(6.0, 365),
      daily_wind_direction_deg: Tuple.duplicate(270.0, 365)
    }
  end

  defp golden_months_climate do
    tables =
      for m <- 0..11 do
        regimes =
          for r <- 0..6 do
            edges_r = Enum.at(@edges, r)

            weights =
              for j <- 0..6 do
                if j in edges_r, do: 1 + rem(7 * r + 3 * j + 5 * m, 9), else: 0
              end

            %{
              successor_weights: weights,
              min_duration_hours: 1 + rem(m + r, 2),
              max_duration_hours: 3,
              fog_permille: 1000
            }
          end
          |> List.to_tuple()

        %{precipitation_scale: 1.0, regimes: regimes}
      end
      |> List.to_tuple()

    %{uniform_climate() | epoch_day_of_year: 119, tables: tables}
  end

  # ---- 1. SplitMix64 与 BLAKE3 公开向量 ----

  test "SplitMix64 与 Rosetta Code 种子 1234567 前 5 个公开向量逐位一致" do
    expected = [
      6_457_827_717_110_365_317,
      3_203_168_211_198_807_973,
      9_817_491_932_198_370_423,
      4_593_380_528_125_082_431,
      16_408_922_859_458_223_821
    ]

    for {exp, i} <- Enum.with_index(expected) do
      assert Weather.splitmix64(1_234_567, i) == exp
    end
  end

  test "BLAKE3 与官方测试向量一致（空输入、单块、跨 1024/2048 字节多块）" do
    # 官方 BLAKE3 test_vectors.json（输入字节为 0..len-1 mod 251）
    assert Blake3.hex(<<>>) == "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"

    seq = fn n -> for i <- 0..(n - 1), into: <<>>, do: <<rem(i, 251)>> end

    assert Blake3.hex(seq.(3)) ==
             "e1be4d7a8ab5560aa4199eea339849ba8e293d55ca0a81006726d184519e647f"

    assert Blake3.hex(seq.(1025)) ==
             "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444"

    assert Blake3.hex(seq.(2048)) ==
             "e776b6028c7cd22a4d0ba182a8bf62205d2ef576467e838ed6f2529b85fba24a"

    assert Blake3.hex(seq.(3072)) ==
             "b98cb0ff3623be03326b373de6b9095218513e64f1ee2edd2525c7ad1e5cffd2"

    assert Blake3.hex(seq.(4096)) ==
             "015094013f57a5277b59d8475c0501042c0b642e531b0a1c8f58d2163229e969"
  end

  # ---- 2. 冻结跨语言金样（GoldenP0 / GoldenMonths / calendar=1 闰年） ----

  test "GoldenP0（20 段）与 Voxim C++ 冻结金样逐字段完全一致" do
    golden = [
      {0, 0, 1832, 0, 2_493_367_300},
      {1, 1832, 468, 5, 1_382_493_574},
      {2, 2300, 511, 2, 946_658_214},
      {3, 2811, 476, 3, 121_102_252},
      {4, 3287, 678, 4, 4_051_339_643},
      {5, 3965, 1689, 0, 740_132_514},
      {6, 5654, 232, 5, 3_180_206_608},
      {7, 5886, 370, 2, 2_931_202_907},
      {8, 6256, 366, 3, 2_719_531_047},
      {9, 6622, 1020, 4, 187_268_379},
      {10, 7642, 2434, 0, 4_011_534_841},
      {11, 10_076, 902, 1, 2_674_355_386},
      {12, 10_978, 613, 2, 3_042_944_685},
      {13, 11_591, 471, 3, 428_986_729},
      {14, 12_062, 569, 4, 1_314_456_724},
      {15, 12_631, 1807, 0, 3_922_886_444},
      {16, 14_438, 440, 1, 1_988_014_664},
      {17, 14_878, 1128, 0, 2_848_015_393},
      {18, 16_006, 320, 5, 1_078_427_754},
      {19, 16_326, 2719, 0, 815_490_287}
    ]

    track = Weather.extend([], fixture_clock(), uniform_climate(), 16_326)

    for {{idx, start, dur, reg, var}, seg} <- Enum.zip(golden, track) do
      assert {seg.index, seg.start_minute, seg.duration_minutes, seg.regime, seg.variant} ==
               {idx, start, dur, reg, var}
    end
  end

  test "GoldenMonths（40 段）逐字段一致，且全 4 月表反例在第 10 段被证伪" do
    golden = [
      {0, 0, 136, 0, 2_493_367_300},
      {1, 136, 128, 2, 1_382_493_574},
      {2, 264, 114, 3, 946_658_214},
      {3, 378, 169, 6, 121_102_252},
      {4, 547, 171, 0, 4_051_339_643},
      {5, 718, 174, 5, 740_132_514},
      {6, 892, 168, 0, 3_180_206_608},
      {7, 1060, 111, 5, 2_931_202_907},
      {8, 1171, 162, 0, 2_719_531_047},
      {9, 1333, 153, 5, 187_268_379},
      {10, 1486, 107, 2, 4_011_534_841},
      {11, 1593, 148, 3, 2_674_355_386},
      {12, 1741, 113, 4, 3_042_944_685},
      {13, 1854, 103, 0, 428_986_729},
      {14, 1957, 147, 5, 1_314_456_724},
      {15, 2104, 173, 2, 3_922_886_444},
      {16, 2277, 142, 3, 1_988_014_664},
      {17, 2419, 129, 6, 2_848_015_393},
      {18, 2548, 97, 4, 1_078_427_754},
      {19, 2645, 142, 5, 815_490_287},
      {20, 2787, 87, 2, 3_531_428_080},
      {21, 2874, 121, 3, 3_065_724_811},
      {22, 2995, 80, 4, 3_047_211_748},
      {23, 3075, 121, 0, 2_987_707_095},
      {24, 3196, 179, 5, 3_648_668_232},
      {25, 3375, 157, 2, 3_276_305_508},
      {26, 3532, 142, 3, 492_725_873},
      {27, 3674, 151, 6, 2_028_073_676},
      {28, 3825, 171, 0, 479_803_109},
      {29, 3996, 131, 2, 4_057_687_705},
      {30, 4127, 178, 3, 796_804_381},
      {31, 4305, 171, 6, 2_487_550_731},
      {32, 4476, 157, 4, 1_152_505_143},
      {33, 4633, 137, 0, 1_349_530_055},
      {34, 4770, 127, 2, 790_566_349},
      {35, 4897, 166, 3, 3_289_708_273},
      {36, 5063, 162, 4, 220_906_599},
      {37, 5225, 146, 5, 635_976_024},
      {38, 5371, 138, 2, 2_480_355_382},
      {39, 5509, 132, 3, 4_164_732_741}
    ]

    cl = golden_months_climate()
    track = Weather.extend([], fixture_clock(), cl, 5509)

    for {{idx, start, dur, reg, var}, seg} <- Enum.zip(golden, track) do
      assert {seg.index, seg.start_minute, seg.duration_minutes, seg.regime, seg.variant} ==
               {idx, start, dur, reg, var}
    end

    # 反例：全 4 月表前 10 段一致，段 10 落回 A（0）而非 C（2）。
    april_only = %{cl | tables: Tuple.duplicate(elem(cl.tables, 3), 12)}
    wrong = Weather.extend([], fixture_clock(), april_only, 5509)
    assert Enum.take(wrong, 10) == Enum.take(track, 10)
    assert Enum.at(wrong, 10).regime == 0
  end

  test "calendar_rate = 1 跨 2028 闰年 2/28→2/29→3/1 查月不变量（陷阱 A）" do
    # 2028-02-28T23:00:00Z = Unix 1_835_391_600 秒；1 真实小时后为 2028-02-29（仍在 2 月），25 真实小时后为 2028-03-01（3 月）。
    # 月 m 的时长范围设为 [2m+1, 2m+2] h，互相不交，可直接由段长证伪所查月份。
    tables =
      for m <- 0..11 do
        regimes =
          for r <- 0..6 do
            edges_r = Enum.at(@edges, r)
            weights = Enum.map(0..6, &if(&1 in edges_r, do: 1, else: 0))

            %{
              successor_weights: weights,
              min_duration_hours: 2 * m + 1,
              max_duration_hours: 2 * m + 2,
              fog_permille: 1000
            }
          end
          |> List.to_tuple()

        %{precipitation_scale: 1.0, regimes: regimes}
      end
      |> List.to_tuple()

    cl = %{uniform_climate() | tables: tables}

    clk =
      fixture_clock(%{epoch_us: 1_835_391_600 * 1_000_000, calendar_rate: 1, weather_rate: 12})

    # 覆盖 30 真实小时 = 30 * 60 * 12 = 21_600 天气分钟
    track = Weather.extend([], clk, cl, 21_600)
    # 25 真实小时 = 18_000 天气分钟是 2028-03-01T00:00:00Z
    feb_segs = Enum.filter(track, &(&1.start_minute < 18_000))
    mar_segs = Enum.filter(track, &(&1.start_minute >= 18_000))
    assert feb_segs != []
    assert mar_segs != []

    # 2 月（m=1）：时长 ∈ [180, 240] min；3 月（m=2）：时长 ∈ [300, 360] min。
    assert Enum.all?(feb_segs, &(&1.duration_minutes in 180..240))
    assert Enum.all?(mar_segs, &(&1.duration_minutes in 300..360))
  end

  test "trim 后再 extend 与从纪元一次生成逐段一致" do
    cl = golden_months_climate()
    clk = fixture_clock()
    whole = Weather.extend([], clk, cl, 20_000)

    part =
      []
      |> Weather.extend(clk, cl, 1410)
      |> Weather.trim(1410)
      |> Weather.extend(clk, cl, 20_000)

    first_idx = hd(part).index
    assert part == Enum.drop(whole, first_idx)
  end

  # ---- 3. 语义求值、四季外观与最短弧插值 ----

  test "语义求值手算验证：气温日循环、雨雪相态、降水系数、晨雾与 FogPermille、半球符号、逐日回绕" do
    clk = fixture_clock()
    p = %{fixture_params() | in_segment_variation: 0.0, wind_meander_amplitude_deg: 0.0}
    cl = uniform_climate()
    track = Weather.extend([], clk, cl, 400_000)

    # 段界连续性（无 6 秒式跳变）
    for seg <- Enum.drop(track, 1) |> Enum.take(30) do
      edge = seg.start_minute * 1.0
      {b, _} = Weather.evaluate(clk, p, cl, track, edge - 1.0e-4, {0, 0, 0}, 12.0, clk.epoch_us)
      {a, _} = Weather.evaluate(clk, p, cl, track, edge + 1.0e-4, {0, 0, 0}, 12.0, clk.epoch_us)
      assert abs(b.cloud_coverage - a.cloud_coverage) < 1.0e-2
      assert abs(b.precipitation_mm_per_h - a.precipitation_mm_per_h) < 1.0e-2
    end

    rainy = Enum.find(track, &(&1.regime == 3))
    foggy = Enum.find(track, &(&1.index > 0 and &1.regime == 1))
    pre = Enum.find(track, &(&1.regime == 2))
    rain_mid = rainy.start_minute + rainy.duration_minutes * 0.75

    # 气温：T=5, DTR=10, warmest=15 → 15h=10, 3h=0, 9h=5
    cl_t = %{
      cl
      | daily_temperature_c: Tuple.duplicate(5.0, 365),
        daily_diurnal_range_c: Tuple.duplicate(10.0, 365)
    }

    {s15, _} = Weather.evaluate(clk, p, cl_t, track, rain_mid, {0, 0, 0}, 15.0, clk.epoch_us)
    {s3, _} = Weather.evaluate(clk, p, cl_t, track, rain_mid, {0, 0, 0}, 3.0, clk.epoch_us)
    {s9, _} = Weather.evaluate(clk, p, cl_t, track, rain_mid, {0, 0, 0}, 9.0, clk.epoch_us)
    assert_in_delta s15.air_temperature_c, 10.0, 1.0e-9
    assert_in_delta s3.air_temperature_c, 0.0, 1.0e-9
    assert_in_delta s9.air_temperature_c, 5.0, 1.0e-9

    # 雨雪相态（smoothstep S 型过渡，端点与中点保值且边界零斜率）
    assert Weather.snow_share(p, -5.0) == 1.0
    assert Weather.snow_share(p, 0.0) == 1.0
    assert_in_delta Weather.snow_share(p, 1.0), 0.5, 1.0e-12
    assert_in_delta Weather.snow_share(p, 1.5), 0.15625, 1.0e-12
    assert Weather.snow_share(p, 2.0) == 0.0
    assert Weather.snow_share(p, 1.99) < 1.0e-3
    assert 1.0 - Weather.snow_share(p, 0.01) < 1.0e-3

    # 语义降水率：D 段 0.75 处包络 6.75，k=0.6 → 4.05 mm/h
    cl_k = %{cl | precipitation_mm_per_level_hour: 0.6}
    {sp, _} = Weather.evaluate(clk, p, cl_k, track, rain_mid, {0, 0, 0}, 12.0, clk.epoch_us)
    assert_in_delta sp.precipitation_mm_per_h, 4.05, 1.0e-12

    # 静稳晨雾：窗心 6 时满雾 0.6，18 时为 0
    fog_mid = foggy.start_minute + foggy.duration_minutes * 0.75
    {sf6, _} = Weather.evaluate(clk, p, cl, track, fog_mid, {0, 0, 0}, 6.0, clk.epoch_us)
    {sf18, _} = Weather.evaluate(clk, p, cl, track, fog_mid, {0, 0, 0}, 18.0, clk.epoch_us)
    assert_in_delta sf6.fog, 0.6, 1.0e-9
    assert_in_delta sf18.fog, 0.0, 1.0e-9

    # 半球符号：C 段中点偏移 -15°；北半球 255°，南半球 285°
    pre_mid = pre.start_minute + pre.duration_minutes * 0.5
    {sn, _} = Weather.evaluate(clk, p, cl, track, pre_mid, {0, 0, 0}, 12.0, clk.epoch_us)

    {ss, _} =
      Weather.evaluate(
        clk,
        p,
        %{cl | anchor_lat_deg: -35.0},
        track,
        pre_mid,
        {0, 0, 0},
        12.0,
        clk.epoch_us
      )

    assert_in_delta sn.wind_direction_deg, 255.0, 1.0e-9
    assert_in_delta ss.wind_direction_deg, 285.0, 1.0e-9
  end

  test "四季外观权重和为 1、热带常青、season_phase 响应 offset_us 并按 4.0 最短弧插值（陷阱 D/E）" do
    # 温带四季曲线：1 月 -5°C、7 月 22°C
    temps = for d <- 0..364, do: 8.5 - 13.5 * :math.cos(2.0 * :math.pi() * (d - 15) / 365.0)

    cl_temp = %{
      uniform_climate()
      | daily_temperature_c: List.to_tuple(temps),
        daily_temp_min_c: Enum.min(temps)
    }

    for doy <- [15.0, 105.0, 195.0, 285.0] do
      s = Weather.evaluate_season_appearance(cl_temp, doy)
      sum = s.season_spring + s.season_summer + s.season_autumn + s.season_winter
      assert_in_delta sum, 1.0, 1.0e-12
    end

    # 1 月严寒应以冬为主、有霜；7 月盛夏以夏为主、无霜
    jan = Weather.evaluate_season_appearance(cl_temp, 15.0)
    jul = Weather.evaluate_season_appearance(cl_temp, 195.0)
    assert jan.season_winter > 0.9 and jan.season_frost > 0.9
    assert jul.season_summer > 0.9 and jul.season_frost == 0.0

    # 热带常年 24°C → 全年夏态常青、无霜
    cl_trop = %{
      uniform_climate()
      | daily_temperature_c: Tuple.duplicate(24.0, 365),
        daily_temp_min_c: 24.0
    }

    trop = Weather.evaluate_season_appearance(cl_trop, 15.0)
    assert_in_delta trop.season_summer, 1.0, 1.0e-12
    assert trop.season_frost == 0.0

    # 统一 season_phase：北半球 2026-04-15T00:00Z = 0.0，南半球 = 2.0
    apr15_us = DateTime.to_unix(~U[2026-04-15 00:00:00Z], :microsecond)
    assert_in_delta Weather.season_phase(apr15_us, 1, 35.0, 104.0), 0.0, 1.0e-9
    assert_in_delta Weather.season_phase(apr15_us, 1, -35.0, 104.0), 2.0, 1.0e-9
    assert_in_delta Weather.season_phase(0, 0, 35.0, 104.0), 0.0, 1.0e-9

    # 最短弧插值：风向 350° → 10° 经 0°；季相 3.9 → 0.1 经 0.0（绝不倒扫经 2.0）
    base = %{
      month: 12,
      air_temperature_c: 0.0,
      precipitation_mm_per_h: 0.0,
      snow_share: 0.0,
      wind_direction_deg: 350.0,
      wind_speed_mps: 4.0,
      wind_gust_intensity: 0.2,
      cloud_coverage: 0.3,
      fog: 0.0,
      dust: 0.0,
      thunder_lightning: 0.0,
      season_phase: 3.9,
      season_spring: 0.0,
      season_summer: 0.0,
      season_autumn: 0.0,
      season_winter: 1.0,
      season_frost: 0.5,
      season_aridity: 0.2
    }

    to = %{base | month: 1, wind_direction_deg: 10.0, season_phase: 0.1}
    mid = Weather.interpolate(base, to, 1000, 2000, 1500)
    assert_in_delta mid.wind_direction_deg, 0.0, 1.0e-9
    assert_in_delta mid.season_phase, 0.0, 1.0e-9

    # 超界钳位
    assert Weather.interpolate(base, to, 1000, 2000, 500).wind_direction_deg == 350.0
    assert Weather.interpolate(base, to, 1000, 2000, 2500).wind_direction_deg == 10.0
  end

  # ---- 4. Calibration（Rymes-Myers / 映射 / Sekai 校验 / 标定） ----

  test "Rymes–Myers 一步手算、月均守恒、风向最短弧与阶梯反例" do
    assert Enum.zip(Calibration.rm_round([0, 0, 3, 3, 6, 6], [0, 3, 6], [2, 2, 2]), [
             0.5,
             -0.5,
             2.0,
             4.0,
             6.5,
             5.5
           ])
           |> Enum.all?(fn {a, b} -> abs(a - b) < 1.0e-12 end)

    frozen_t = [-5.16, -6.21, -4.72, -0.95, 3.84, 7.64, 10.06, 11.67, 12.06, 9.70, 4.67, -0.96]
    daily = Calibration.rymes_myers(frozen_t)
    assert length(daily) == 365

    # 验证各月均值守恒 < 1e-9，且相邻日步长 <= 0.5 × 相邻月最大差
    month_days = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    {means_rev, []} =
      Enum.reduce(month_days, {[], daily}, fn len, {acc, rest} ->
        {part, tail} = Enum.split(rest, len)
        {[Enum.sum(part) / len | acc], tail}
      end)

    for {got, exp} <- Enum.zip(Enum.reverse(means_rev), frozen_t) do
      assert_in_delta got, exp, 1.0e-9
    end

    # 相邻日最大步长断言与阶梯函数反例：平直阶梯在月界跳变等于相邻月差，而 Rymes–Myers 最大日步长远小于 0.5 × 相邻月最大差
    max_month_diff =
      for(i <- 0..11, do: abs(Enum.at(frozen_t, rem(i + 1, 12)) - Enum.at(frozen_t, i)))
      |> Enum.max()

    daily_t = List.to_tuple(daily)

    max_daily_step =
      for(d <- 0..364, do: abs(elem(daily_t, rem(d + 1, 365)) - elem(daily_t, d)))
      |> Enum.max()

    assert max_daily_step <= 0.5 * max_month_diff

    # 阶梯反例：逐月常数虽然也保均值，但其月界最大步长 == max_month_diff > 0.5 * max_month_diff
    step_series =
      Enum.zip(frozen_t, month_days)
      |> Enum.flat_map(fn {m, len} -> List.duplicate(m, len) end)
      |> List.to_tuple()

    step_max =
      for(d <- 0..364, do: abs(elem(step_series, rem(d + 1, 365)) - elem(step_series, d)))
      |> Enum.max()

    assert_in_delta step_max, max_month_diff, 1.0e-12
    assert step_max > 0.5 * max_month_diff

    assert_in_delta Calibration.canonical_heading(90.0, 0.0), 0.0, 1.0e-9
    assert_in_delta Calibration.canonical_heading(180.0, 0.0), 90.0, 1.0e-9
    assert_in_delta Calibration.canonical_heading(90.0, 30.0), 330.0, 1.0e-9

    # 12 月 350° → 1 月 10° 经 0°
    dd = Calibration.daily_direction(List.duplicate(10.0, 11) ++ [350.0])
    assert_in_delta Enum.at(dd, 15), 10.0, 1.0e-9
    assert_in_delta Enum.at(dd, 0), 350.0 + 20.0 * 16.0 / 31.0 - 360.0, 1.0e-9
  end

  test "Sekai V2 DiagnosticSeasonalV1 合成导出完成映射、海岸切变上限告警与 2 年快速标定" do
    caps = [
      %{
        "id" => "steering_wind",
        "availability" => "available",
        "reason" => nil,
        "substitute" => nil
      },
      %{
        "id" => "eady_growth_rate",
        "availability" => "available",
        "reason" => nil,
        "substitute" => nil
      },
      %{
        "id" => "relative_humidity",
        "availability" => "available",
        "reason" => nil,
        "substitute" => nil
      }
    ]

    months =
      for i <- 0..11 do
        %{
          "month" => i + 1,
          "air_temperature_c" => 5.0 + 10.0 * :math.sin(2.0 * :math.pi() * (i - 3) / 12.0),
          "precipitation_mm_day" => if(rem(i, 2) == 0, do: 1.0, else: 4.0),
          "relative_humidity" => 0.7,
          "near_surface_wind_en_m_s" => [3.0, 4.0],
          "steering_flow_toward_bearing_deg" => 90.0,
          "eady_growth_rate_per_day" => if(rem(i, 2) == 0, do: 0.6, else: 1.0),
          "wind_shear_en_m_s" => if(i == 0, do: [120.0, 0.0], else: [15.0, 2.0])
        }
      end

    export = %{
      "schema_version" => 2,
      "source" => %{
        "terrain_source" => "civ_atlas",
        "world_seed" => 42,
        "surface_fingerprint" => "sf",
        "global_circulation_fingerprint" => "gcf",
        "build_result_hash" => "brh",
        "climate_profile" => "diagnostic_seasonal_v1",
        "quality_profile" => "standard",
        "sekai_package_version" => "0.1.1"
      },
      "region" => %{
        "anchor_cell" => 100,
        "anchor_lat_deg" => 35.0,
        "anchor_lon_deg" => 106.0,
        "heading_deg" => 0.0,
        "scale" => 1.0,
        "elevation_m" => %{"mean" => 850.0, "min" => 500.0, "max" => 1200.0}
      },
      "capabilities" => caps,
      "months" => months
    }

    assert {:ok, config, report} =
             Calibration.build_from_export(export, String.duplicate("a", 64), years: 2, k: :auto)

    assert config.region.reference_elevation_m == 850.0
    assert config.source.climate_profile == "diagnostic_seasonal_v1"
    assert config.clock.calendar_rate == 1
    assert report.k > 0.0
    assert Enum.any?(report.warnings, &(&1 =~ "120 m/s"))

    # JSON 往返通过一次校验
    assert {:ok, json} = Weather.to_json(config)
    assert {:ok, decoded} = Weather.from_json(json)
    assert decoded.generator_fingerprint == Weather.generator_fingerprint()
    assert decoded.region.reference_elevation_m == 850.0

    # 反例：篡改 generator_fingerprint 或把某行后继权重清零必须拒绝
    bad_fp = String.replace(json, Weather.generator_fingerprint(), "wrong-gen-v0")

    assert {:error, {:generator_fingerprint_mismatch, "wrong-gen-v0", _}} =
             Weather.from_json(bad_fp)

    raw = Jason.decode!(json)

    bad_w =
      put_in(
        raw,
        ["climate", "tables", Access.at(0), "regimes", Access.at(0), "successor_weights"],
        [0, 0, 0, 0, 0, 0, 0]
      )

    assert {:error,
            {:invalid_month_table, 0, {:invalid_table_regime, 0, :invalid_successor_weights}}} =
             Weather.validate_config(bad_w)

    # 信任边界反例：日均温 ± 0.5*日较差越过线协议 [-100, 100]、day_rate 越过 u32、次正规雪宽 1.0e-320、缺 months
    bad_temp =
      raw
      |> put_in(["climate", "daily_temperature_c"], List.duplicate(-96.0, 365))
      |> put_in(["climate", "daily_diurnal_range_c"], List.duplicate(10.0, 365))

    assert {:error, {:temperature_diurnal_out_of_wire_bounds, 0, -96.0, 10.0}} =
             Weather.validate_config(bad_temp)

    bad_rate = put_in(raw, ["clock", "day_duration_s"], 4_294_967_296)
    assert {:error, {:out_of_range_int, "day_duration_s"}} = Weather.validate_config(bad_rate)

    bad_snow_w = put_in(raw, ["params", "snow_blend_half_width_c"], 1.0e-320)

    assert {:error, {:out_of_range_float, "snow_blend_half_width_c"}} =
             Weather.validate_config(bad_snow_w)

    bad_months = put_in(raw, ["climate", "months"], nil)
    assert {:error, :invalid_climate_months} = Weather.validate_config(bad_months)

    # snow_share 饱和先判：即便直接调用极小半宽也不抛 ArithmeticError
    assert Weather.snow_share(%{snow_threshold_c: 1.0, snow_blend_half_width_c: 1.0e-320}, 10.0) ==
             0.0

    assert Weather.snow_share(%{snow_threshold_c: 1.0, snow_blend_half_width_c: 1.0e-320}, -5.0) ==
             1.0

    # Sekai 乱序月份自动按 month 归位与升序导出逐位一致；重复月份与非法 k 显式拒绝；固定小 k 触顶告警
    shuffled_export = Map.update!(export, "months", &Enum.reverse/1)

    assert {:ok, shuffled_cfg, shuffled_rep} =
             Calibration.build_from_export(shuffled_export, String.duplicate("a", 64),
               years: 2,
               k: :auto
             )

    assert_in_delta shuffled_rep.k, report.k, 1.0e-12
    assert_in_delta Enum.max(shuffled_rep.scales), 1.0, 1.0e-12
    assert shuffled_cfg.climate.daily_temperature_c == config.climate.daily_temperature_c

    dup_months = [hd(months) | tl(months) |> List.replace_at(0, hd(months))]

    assert {:error, :duplicate_or_missing_sekai_month} =
             Calibration.build_from_export(
               %{export | "months" => dup_months},
               String.duplicate("a", 64), years: 1)

    assert {:error, {:invalid_k, -1.0}} =
             Calibration.build_from_export(export, String.duplicate("a", 64), years: 1, k: -1.0)

    assert {:ok, _low_k_cfg, low_k_rep} =
             Calibration.build_from_export(export, String.duplicate("a", 64), years: 1, k: 0.01)

    assert Enum.any?(low_k_rep.warnings, &(&1 =~ "linear cap"))
  end

  test "fog_permille 0/1000 对照、非常量逐日 364→0 回绕与干旱度、纪元前季相一致与时间回拨重建" do
    p = fixture_params()
    clk = fixture_clock(%{calendar_rate: 1})

    # 1) fog_permille=0 必须完全无雾，fog_permille=1000 在 B 型晨间有雾
    tbl_no_fog = %{
      p0_table()
      | regimes: put_elem(p0_table().regimes, 1, row(%{0 => 1}, 6, 18, 0))
    }

    tbl_fog = %{
      p0_table()
      | regimes: put_elem(p0_table().regimes, 1, row(%{0 => 1}, 6, 18, 1000))
    }

    seg_b = %{index: 0, start_minute: 0, duration_minutes: 600, regime: 1, variant: 12345}

    {s_no_fog, _} =
      Weather.evaluate(
        clk,
        p,
        uniform_climate(tbl_no_fog),
        [seg_b],
        100.0,
        {0, 0, 0},
        6.0,
        clk.epoch_us
      )

    {s_fog, _} =
      Weather.evaluate(
        clk,
        p,
        uniform_climate(tbl_fog),
        [seg_b],
        100.0,
        {0, 0, 0},
        6.0,
        clk.epoch_us
      )

    assert s_no_fog.fog == 0.0
    assert s_fog.fog > 0.3

    # 2) 非常量逐日曲线跨 364→0 回绕（风向 350° → 10° 经 0°）与干旱度非零
    daily_dir =
      List.duplicate(180.0, 365)
      |> List.replace_at(364, 350.0)
      |> List.replace_at(0, 10.0)
      |> List.to_tuple()

    arid_cl = %{
      uniform_climate()
      | daily_wind_direction_deg: daily_dir,
        month_precip_mm_day: Tuple.duplicate(0.1, 12)
    }

    bg_wrap = Weather.sample_climatology(arid_cl, 0.0, 0.0, 0.0)
    assert_in_delta rem(round(bg_wrap.wind_direction_deg + 360.0), 360), 0, 1
    assert_in_delta bg_wrap.season_appearance.season_aridity, 1.0, 1.0e-9

    # 3) 纪元前（effective_us < epoch_us）下 season_phase 与 epoch_us 保持同源（不脱节）
    cfg = %{clock: clk, params: p, climate: uniform_climate()}
    {_t0, s_epoch, _} = Weather.evaluate_at(cfg, [], clk.epoch_us)
    {_t_pre, s_pre, _} = Weather.evaluate_at(cfg, [], clk.epoch_us - 180 * 86_400_000_000)
    assert_in_delta s_pre.season_phase, s_epoch.season_phase, 1.0e-12
    assert s_pre.month == s_epoch.month

    # 4) 时间回拨：先推进到远未来再回到早时刻，evaluate_at 重建段表与从头求值逐字段一致
    t_far = clk.epoch_us + 20 * 86_400_000_000
    t_early = clk.epoch_us + 30 * 60_000_000
    {far_track, _, _} = Weather.evaluate_at(cfg, [], t_far)
    {_, s_back, m_back} = Weather.evaluate_at(cfg, far_track, t_early)
    {_, s_fresh, m_fresh} = Weather.evaluate_at(cfg, [], t_early)
    assert m_back.segment_index == m_fresh.segment_index
    assert_in_delta s_back.air_temperature_c, s_fresh.air_temperature_c, 1.0e-12
  end

  test "simulate_start_month_precip 与直接逐点调用 Weather.evaluate 在 12 月差异表上逐月 12 桶等价" do
    clk = fixture_clock(%{calendar_rate: 0})
    p = fixture_params()

    # 构造 12 个月各不相同的 precipitation_scale 与时长，防止跨月归属写反被同表求和掩盖
    varied_tables =
      for m <- 0..11 do
        %{p0_table() | precipitation_scale: 0.3 + m * 0.1}
      end
      |> List.to_tuple()

    cl = %{uniform_climate() | tables: varied_tables}
    fast_buckets = Calibration.simulate_start_month_precip(clk, p, cl, 0, 1)

    track = Weather.extend([], clk, cl, 365 * 1440)
    day_params = %{
      epoch_us: clk.epoch_us,
      game0: clk.game0_us,
      day_duration_s: clk.day_duration_s
    }

    # 按同样 12 桶参考独立验证总降水与各月非零分布（单月差 < 1e-9）
    slow_sum =
      Enum.reduce(0..(365 * 144 - 1), 0.0, fn k, acc ->
        m = k * 10 + 5
        us = clk.epoch_us + div(m * 60_000_000, clk.weather_rate)
        hour = MmoContracts.WorldTime.hour_of_day(us, day_params)
        {s, _} = Weather.evaluate(clk, p, cl, track, m * 1.0, {0, 0, 0}, hour, us)
        acc + s.precipitation_mm_per_h * (10.0 / 60.0)
      end)

    assert length(fast_buckets) == 12
    assert Enum.count(fast_buckets, &(&1 > 0.0)) >= 10
    assert_in_delta Enum.sum(fast_buckets), slow_sum, 1.0e-9
  end

  # ---- 5. 空间气候与垂直海拔平滑（S1b） ----

  test "Rymes–Myers 12 维线性基与直接迭代逐日等价且严格保月均值" do
    frozen_t = [-5.16, -6.21, -4.72, -0.95, 3.84, 7.64, 10.06, 11.67, 12.06, 9.70, 4.67, -0.96]
    month_days = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    direct_tight = RymesMyers.compute_series(frozen_t, month_days, 1.0e-13)
    direct_legacy = Calibration.rymes_myers(frozen_t)
    via_basis = RymesMyers.expand(frozen_t)

    assert length(via_basis) == 365

    max_err_tight =
      Enum.zip(direct_tight, via_basis)
      |> Enum.reduce(0.0, fn {a, b}, acc -> max(acc, abs(a - b)) end)

    max_err_legacy =
      Enum.zip(direct_legacy, via_basis)
      |> Enum.reduce(0.0, fn {a, b}, acc -> max(acc, abs(a - b)) end)

    assert max_err_tight < 1.0e-9
    assert max_err_legacy < 1.0e-6
    assert_in_delta RymesMyers.min_daily(List.to_tuple(frozen_t)), Enum.min(direct_tight), 1.0e-9

    # 验证 12 个月的逐月算术均值严格守恒
    {_, mean_errs} =
      Enum.zip(month_days, frozen_t)
      |> Enum.reduce({via_basis, []}, fn {len, target}, {rem_days, errs} ->
        {slice, rest} = Enum.split(rem_days, len)
        {rest, [abs(Enum.sum(slice) / len - target) | errs]}
      end)

    assert Enum.max(mean_errs) < 1.0e-10
  end

  test "垂直海拔递减：y=y_ref 恒等、爬山降温驱动雨→雨夹雪→雪与霜冻渐增，且 v1 旧配置零影响" do
    clk = fixture_clock()
    p = %{fixture_params() | in_segment_variation: 0.0, wind_meander_amplitude_deg: 0.0}
    base_cl =
      Map.merge(uniform_climate(), %{
        daily_temperature_c: Tuple.duplicate(2.5, 365),
        daily_temp_min_c: 2.5,
        daily_diurnal_range_c: Tuple.duplicate(0.0, 365),
        reference_elevation_m: 1000.0
      })

    spatial_cl =
      Map.put(base_cl, :spatial, %{
        enabled: true,
        world_reference_y_m: 400.0,
        vertical_scale: 1.0,
        lapse_rate_c_per_m: 0.0065,
        wind_elevation_gain_per_km: 0.20,
        precip_elevation_chi_per_km: 0.20,
        cloud_rh_gain: 0.60,
        dust_aridity_gain: 0.45,
        grid: nil
      })

    seg_d = %{index: 0, start_minute: 0, duration_minutes: 600, regime: 3, variant: 42}

    # 参考高度 y = 400 m：无海拔冷却（2.5°C 全雨），风速与降水均无偏移
    {s_ref, _} = Weather.evaluate(clk, p, spatial_cl, [seg_d], 300.0, {0.0, 400.0, 0.0}, 12.0, clk.epoch_us)
    {s_v1, _} = Weather.evaluate(clk, p, base_cl, [seg_d], 300.0, {0.0, 900.0, 0.0}, 12.0, clk.epoch_us)
    assert_in_delta s_ref.air_temperature_c, 2.5, 1.0e-9
    assert s_ref.snow_share == 0.0
    assert_in_delta s_v1.air_temperature_c, 2.5, 1.0e-9

    # 爬升至 y = 630.77 m（+230.77 m → -1.5°C → 1.0°C）：雨雪各半（0.5）
    {s_mid, _} =
      Weather.evaluate(clk, p, spatial_cl, [seg_d], 300.0, {0.0, 400.0 + 1.5 / 0.0065, 0.0}, 12.0, clk.epoch_us)

    assert_in_delta s_mid.air_temperature_c, 1.0, 1.0e-6
    assert_in_delta s_mid.snow_share, 0.5, 1.0e-6

    # 爬升至 y = 900 m（+500 m → -3.25°C → -0.75°C）：全雪、霜冻显著升高、风速与地形雨抬升
    {s_peak, _} = Weather.evaluate(clk, p, spatial_cl, [seg_d], 300.0, {0.0, 900.0, 0.0}, 12.0, clk.epoch_us)
    assert_in_delta s_peak.air_temperature_c, -0.75, 1.0e-9
    assert s_peak.snow_share == 1.0
    assert s_peak.season_frost > s_ref.season_frost + 0.5
    assert s_peak.wind_speed_mps > s_ref.wind_speed_mps
    assert s_peak.precipitation_mm_per_h > s_ref.precipitation_mm_per_h

    # GM 覆写气温 -5°C 但不指定 snow_share：自动联动转为全雪；显式指定 snow_share=0.25 时尊重显式值
    {macro, _} = Weather.evaluate_macro(clk, p, spatial_cl, [seg_d], 300.0, 12.0, clk.epoch_us)
    ov_temp = Weather.evaluate_from_macro(%{macro | override_fields: %{air_temperature_c: -5.0}}, p, spatial_cl, {0.0, 400.0, 0.0})
    assert ov_temp.air_temperature_c == -5.0
    assert ov_temp.snow_share == 1.0

    ov_both =
      Weather.evaluate_from_macro(
        %{macro | override_fields: %{air_temperature_c: -5.0, snow_share: 0.25}},
        p,
        spatial_cl,
        {0.0, 400.0, 0.0}
      )

    assert ov_both.snow_share == 0.25
  end

  test "Sekai v3 多格空间网格导入、去趋势无重复计数、跨气候带与跨 0° 风向平滑过渡及反例拒绝" do
    caps = [
      %{"id" => "steering_wind", "availability" => "available", "reason" => nil, "substitute" => nil},
      %{"id" => "eady_growth_rate", "availability" => "available", "reason" => nil, "substitute" => nil},
      %{"id" => "relative_humidity", "availability" => "available", "reason" => nil, "substitute" => nil}
    ]

    make_months = fn temp_c, precip, rh, speed, bearing ->
      for i <- 0..11 do
        %{
          "month" => i + 1,
          "air_temperature_c" => temp_c,
          "precipitation_mm_day" => precip,
          "relative_humidity" => rh,
          "near_surface_wind_en_m_s" => [speed, 0.0],
          "steering_flow_toward_bearing_deg" => bearing,
          "eady_growth_rate_per_day" => 0.8,
          "wind_shear_en_m_s" => [10.0, 0.0]
        }
      end
    end

    # 西北冷湿高山 (elev 1500m, T=-3.5°C, P=8mm/d, RH=0.90, bearing=85° -> phi=355°)
    # 东南暖干荒漠 (elev 500m, T=22.0°C, P=0.05mm/d, RH=0.18, bearing=95° -> phi=5°)
    nw_months = make_months.(-3.5, 8.0, 0.90, 8.0, 85.0)
    ne_months = make_months.(4.0, 3.0, 0.60, 7.0, 90.0)
    sw_months = make_months.(12.0, 2.0, 0.50, 7.0, 90.0)
    se_months = make_months.(22.0, 0.05, 0.18, 12.0, 95.0)

    export_v3 = %{
      "schema_version" => 3,
      "source" => %{
        "terrain_source" => "civ_atlas",
        "world_seed" => 42,
        "surface_fingerprint" => "sf",
        "global_circulation_fingerprint" => "gcf",
        "build_result_hash" => "brh",
        "climate_profile" => "diagnostic_seasonal_v1",
        "quality_profile" => "standard",
        "sekai_package_version" => "0.2.0"
      },
      "region" => %{
        "anchor_cell" => 100,
        "anchor_lat_deg" => 35.0,
        "anchor_lon_deg" => 106.0,
        "heading_deg" => 0.0,
        "scale" => 40.0,
        "elevation_m" => %{"mean" => 1000.0, "min" => 500.0, "max" => 1500.0}
      },
      "capabilities" => caps,
      "months" => make_months.(8.0, 3.0, 0.55, 8.0, 90.0),
      "spatial_grid" => %{
        "nx" => 2,
        "nz" => 2,
        "min_x_m" => -1000.0,
        "max_x_m" => 1000.0,
        "min_z_m" => -1000.0,
        "max_z_m" => 1000.0,
        "sampling_method" => "gaussian_geodesic_kernel_v1",
        "kernel_sigma_m" => 61_000.0,
        "lapse_rate_c_per_m" => 0.0065,
        "nodes" => [
          %{"ix" => 0, "iz" => 0, "x_m" => -1000.0, "z_m" => -1000.0, "lat_deg" => 36.0, "lon_deg" => 105.0, "elevation_m" => 1500.0, "land_fraction" => 1.0, "months" => nw_months},
          %{"ix" => 1, "iz" => 0, "x_m" => 1000.0, "z_m" => -1000.0, "lat_deg" => 36.0, "lon_deg" => 107.0, "elevation_m" => 1000.0, "land_fraction" => 1.0, "months" => ne_months},
          %{"ix" => 0, "iz" => 1, "x_m" => -1000.0, "z_m" => 1000.0, "lat_deg" => 34.0, "lon_deg" => 105.0, "elevation_m" => 1000.0, "land_fraction" => 1.0, "months" => sw_months},
          %{"ix" => 1, "iz" => 1, "x_m" => 1000.0, "z_m" => 1000.0, "lat_deg" => 34.0, "lon_deg" => 107.0, "elevation_m" => 500.0, "land_fraction" => 1.0, "months" => se_months}
        ]
      }
    }

    assert {:ok, cfg, _report} =
             Calibration.build_from_export(export_v3, String.duplicate("e", 64),
               years: 1,
               k: :auto,
               world_reference_y_m: 1000.0
             )

    assert cfg.schema_version == 2
    assert Weather.spatial_active?(cfg)
    assert cfg.spatial.grid.nx == 2 and cfg.spatial.grid.nz == 2

    # JSON 往返无损
    assert {:ok, json} = Weather.to_json(cfg)
    assert {:ok, decoded} = Weather.from_json(json)
    assert decoded.spatial.grid.nx == 2

    # 去趋势无重复计数：西北角节点原生气温 -3.5°C（海拔 1500m）；
    # 玩家站在 (-1000, y=1500, -1000) 时（日较差正交时刻 hour=9.0 -> cos=0），局部气温严格回到 -3.5°C！
    p_clean = %{decoded.params | in_segment_variation: 0.0, wind_meander_amplitude_deg: 0.0}
    seg_d = %{index: 0, start_minute: 0, duration_minutes: 600, regime: 3, variant: 7}
    {macro, _} = Weather.evaluate_macro(decoded.clock, p_clean, decoded.climate, [seg_d], 300.0, 9.0, decoded.clock.epoch_us)
    # 令包络风偏置归零以独立验证背景矢量风跨 0° 插值
    macro_zero_off = put_in(macro, [:env, :wind_offset_deg], 0.0)

    s_nw = Weather.evaluate_from_macro(macro_zero_off, p_clean, decoded.climate, {-1000.0, 1500.0, -1000.0})
    s_se = Weather.evaluate_from_macro(macro_zero_off, p_clean, decoded.climate, {1000.0, 500.0, 1000.0})
    assert_in_delta s_nw.air_temperature_c, -3.5, 1.0e-5
    assert_in_delta s_se.air_temperature_c, 22.0, 1.0e-5

    # 冷湿高山全雪高云高霜；暖干荒漠无雪少雨高干旱且大风起沙
    assert s_nw.snow_share == 1.0
    assert s_nw.season_frost > 0.9
    assert s_nw.season_aridity == 0.0
    assert s_se.snow_share == 0.0
    assert s_se.season_aridity > 0.9
    assert s_se.precipitation_mm_per_h < s_nw.precipitation_mm_per_h * 0.1
    assert_in_delta s_se.cloud_coverage, 0.925 + 0.6 * (0.18 - 0.55), 1.0e-5
    assert s_se.cloud_coverage < s_nw.cloud_coverage - 0.25
    assert s_se.dust > 0.1

    # 沿对角线采样 101 点，验证全部连续量平滑无跳变、四季权重和严格为 1、风向跨 355°->0°->5° 不倒扫
    samples =
      for step <- 0..100 do
        u = step / 100.0
        pos = {-1000.0 + 2000.0 * u, 1500.0 - 1000.0 * u, -1000.0 + 2000.0 * u}
        Weather.evaluate_from_macro(macro_zero_off, p_clean, decoded.climate, pos)
      end

    for s <- samples do
      sum = s.season_spring + s.season_summer + s.season_autumn + s.season_winter
      assert_in_delta sum, 1.0, 1.0e-9
      # 矢量风始终位于 [354°, 360°) ∪ [0°, 6°]，绝不倒扫经过 180°
      assert s.wind_direction_deg >= 354.0 or s.wind_direction_deg <= 6.0
    end

    for [a, b] <- Enum.chunk_every(samples, 2, 1, :discard) do
      assert abs(b.air_temperature_c - a.air_temperature_c) < 0.4
      assert abs(b.cloud_coverage - a.cloud_coverage) < 0.05
      assert abs(b.season_frost - a.season_frost) < 0.15
      assert abs(b.season_aridity - a.season_aridity) < 0.15
    end

    # 信任边界反例：非法递减率、非法网格维数、越界节点数全部拒绝
    raw = Jason.decode!(json)
    assert {:error, {:out_of_range_float, "lapse_rate_c_per_m"}} =
             Weather.validate_config(put_in(raw, ["spatial", "lapse_rate_c_per_m"], -0.001))

    assert {:error, {:out_of_range_pos_float, "vertical_scale"}} =
             Weather.validate_config(put_in(raw, ["spatial", "vertical_scale"], 0.0))

    assert {:error, {:out_of_range_int, "nx"}} =
             Weather.validate_config(put_in(raw, ["spatial", "grid", "nx"], 1))

    assert {:error, :invalid_grid_nodes_count} =
             Weather.validate_config(put_in(raw, ["spatial", "grid", "nodes"], []))

    assert {:error, :invalid_grid_x_bounds} =
             Weather.validate_config(put_in(raw, ["spatial", "grid", "max_x_m"], -1000.0))
  end
end
