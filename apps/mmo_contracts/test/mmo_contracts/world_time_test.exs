defmodule MmoContracts.WorldTimeTest do
  @moduledoc """
  只测试：游戏钟纯函数。期望来自设计页 §3 的手算表（现实 175 秒 = 游戏 1 小时，现实 70 分钟 = 4200 秒 = 一个昼夜日，
  纪元 06:00；2026-12-05 起改为 70 分钟，此前 2026-11-15 为 60 分钟 ×24、更早为 20 分钟 ×72），同一组值也是客户端
  `HourOfDay` 在同输入下的值（客户端对账用例 `Voxim.Weather.WorldClockReconcile` 与 `VoxelWeatherTests.cpp` 的
  `Voxim.Weather.Clock` 断言同一组值）。
  客户端没有日号与 weekday，这两列只在此断言。
  """
  use ExUnit.Case, async: true
  alias MmoContracts.WorldTime

  @epoch 1_792_972_800_000_000
  @sec 1_000_000
  @real_day 70 * 60 * @sec

  # {t 相对纪元的偏移（微秒）, day, 时, 分, weekday}
  # 现实 175 秒 = 游戏 1 小时；现实 52.5 分钟（3150 秒）= 游戏 18 小时（06:00 + 18 小时 = 次日 00:00）。
  @cases [
    {0, 0, 6, 0, 0},
    {175 * @sec, 0, 7, 0, 0},
    {3_150 * @sec, 1, 0, 0, 1},
    {@real_day, 1, 6, 0, 1},
    {7 * @real_day, 7, 6, 0, 0},
    {-175 * @sec, 0, 5, 0, 0},
    {-@real_day, -1, 6, 0, 6}
  ]

  test "参数三元组是客户端现行冻结值" do
    assert WorldTime.params() == %{epoch_us: @epoch, game0: 6 * 3_600 * @sec, day_duration_s: 4_200}
  end

  for {offset, day, hour, minute, weekday} <- @cases do
    test "纪元#{if offset >= 0, do: "+", else: ""}#{offset} 微秒：day #{day}、#{hour}:#{minute}、weekday #{weekday}" do
      assert WorldTime.at(@epoch + unquote(offset)) == %{
               day: unquote(day),
               minute_of_day: unquote(hour) * 60 + unquote(minute),
               weekday: unquote(weekday)
             }
    end
  end

  test "game_us 与时长换算满足 70 分钟一日（175 现实秒 = 1 游戏小时）" do
    assert WorldTime.game_us(@epoch) == 6 * 3_600 * @sec
    assert WorldTime.game_us(@epoch + 175 * @sec) - WorldTime.game_us(@epoch) == 3_600 * @sec
    assert WorldTime.game_to_real_us_ceil(3_600 * @sec) == 175 * @sec
    assert WorldTime.real_ms_to_game_minutes_round(175_000) == 60
    assert WorldTime.real_ms_to_game_minutes_ceil(175_000) == 60
    assert_in_delta WorldTime.real_ms_per_game_minute(), 4_200_000 / 1_440, 1.0e-9
  end

  # ---------- Test-only 世界钟偏移（设计页“Test-only 偏移”一节）：游戏时间 = at(墙钟 + 偏移) ----------
  # 墙钟取纪元后 3500 秒：未偏移时 3500 / 175 = 游戏 20 小时，06:00 + 20 小时 = day 1、02:00。
  @wall @epoch + 3_500 * @sec

  # {VOXIM_TEST_WORLD_CLOCK_OFFSET_S 原值, day, 时, 分, weekday}；墙钟 + 偏移后按上面同一换算手算。
  @offset_cases [
    # 未设：偏移 0，即未偏移值。
    {nil, 1, 2, 0, 1},
    {"0", 1, 2, 0, 1},
    # +700 秒：墙钟 + 偏移 = 纪元后 4200 秒（70 分钟）= 一个昼夜日 → day 1、06:00（驱动要的“落在游戏日开头”）。
    {"700", 1, 6, 0, 1},
    # 带正号同义；+175 秒：纪元后 3675 秒 = 21 游戏小时 → 03:00。
    {"+175", 1, 3, 0, 1},
    # −3500 秒：回到纪元 → day 0、06:00。
    {"-3500", 0, 6, 0, 0},
    # −8400 秒：纪元前 4900 秒（−28 游戏小时），06:00 − 28 小时 = 前一日 02:00 → day −1、weekday 6（向下取整）。
    {"-8400", -1, 2, 0, 6}
  ]

  for {raw, day, hour, minute, weekday} <- @offset_cases do
    test "偏移 #{inspect(raw)} 秒：纪元后 3500 秒的墙钟落在 day #{day}、#{hour}:#{minute}、weekday #{weekday}" do
      assert WorldTime.at(@wall + WorldTime.test_offset_us!(unquote(raw))) == %{
               day: unquote(day),
               minute_of_day: unquote(hour) * 60 + unquote(minute),
               weekday: unquote(weekday)
             }
    end
  end

  test "偏移为 0（未设或 \"0\"）时，§3 表逐行同值，参数三元组不变" do
    for raw <- [nil, "0"], {offset, day, hour, minute, weekday} <- @cases do
      assert WorldTime.at(@epoch + offset + WorldTime.test_offset_us!(raw)) == %{
               day: day,
               minute_of_day: hour * 60 + minute,
               weekday: weekday
             }
    end

    assert WorldTime.params() == %{epoch_us: @epoch, game0: 6 * 3_600 * @sec, day_duration_s: 4_200}
  end

  test "偏移原值不是十进制整数秒：raise，消息带变量名与原值" do
    for raw <- ["", " 600", "600 ", "1.5", "600s", "10m", "0x10", "abc"] do
      error = assert_raise ArgumentError, fn -> WorldTime.test_offset_us!(raw) end
      assert error.message =~ "VOXIM_TEST_WORLD_CLOCK_OFFSET_S"
      assert error.message =~ inspect(raw)
    end
  end

  test "hour_of_day 与客户端对账并在纪元前保持非负" do
    # 70 分钟游戏日（day_duration_s = 4200）：1 游戏小时 = 175 现实秒。
    assert_in_delta WorldTime.hour_of_day(@epoch), 6.0, 1.0e-12
    assert_in_delta WorldTime.hour_of_day(@epoch + 175 * @sec), 7.0, 1.0e-12
    assert_in_delta WorldTime.hour_of_day(@epoch + 3_150 * @sec), 0.0, 1.0e-12
    assert_in_delta WorldTime.hour_of_day(@epoch - 175 * @sec), 5.0, 1.0e-12
    # 纪元前 3500 秒 = -20 游戏小时，06:00 - 20h = 前一日 10:00（绝不为负）。
    assert_in_delta WorldTime.hour_of_day(@epoch - 3_500 * @sec), 10.0, 1.0e-12
  end

  test "天气分钟与平年日历手算小例（VoxelWeatherTests.Calendar）" do
    assert WorldTime.weather_minute(@epoch, @epoch, 12) == 0
    assert WorldTime.weather_minute(@epoch + 4_999_999, @epoch, 12) == 0
    assert WorldTime.weather_minute(@epoch + 5_000_000, @epoch, 12) == 1
    assert WorldTime.weather_minute(@epoch + 7_200_000_000, @epoch, 12) == 1440
    assert_in_delta WorldTime.weather_minutes(@epoch + 7_500_000, @epoch, 12), 1.5, 1.0e-12

    assert WorldTime.month_of_minute(90, 0) == 3
    assert WorldTime.month_of_minute(90, 43_199) == 3
    assert WorldTime.month_of_minute(90, 43_200) == 4
    assert WorldTime.month_of_minute(90, 395_999) == 11
    assert WorldTime.month_of_minute(90, 396_000) == 0
    assert WorldTime.month_of_minute(90, 525_600) == 3
    assert WorldTime.month_of_minute(119, 1439) == 3
    assert WorldTime.month_of_minute(119, 1440) == 4
    assert WorldTime.month_of_minute(0, 58 * 1440) == 1
    assert WorldTime.month_of_minute(0, 59 * 1440) == 2
  end

  test "calendar_rate = 1 按真实 UTC 公历查月并正确处理 2028 闰年 2/29 与 3/1（陷阱 A/B）" do
    # 2028-02-28T00:00:00Z = Unix 1_835_308_800 秒（闰年）
    feb28_us = 1_835_308_800 * 1_000_000
    w_mul = 12
    # 真实 1 天 = 86400 s → 天气分钟 = 86400 * 12 / 60 = 17280
    one_real_day_wmin = 17_280

    # 2028-02-28（0）、2028-02-29（+1 真实日）均属 2 月（下标 1）；2028-03-01（+2 真实日）进入 3 月（下标 2）。
    assert WorldTime.calendar_month(feb28_us, w_mul, 1, 90, 0) == 1
    assert WorldTime.calendar_month(feb28_us, w_mul, 1, 90, one_real_day_wmin) == 1
    assert WorldTime.calendar_month(feb28_us, w_mul, 1, 90, 2 * one_real_day_wmin - 1) == 1
    assert WorldTime.calendar_month(feb28_us, w_mul, 1, 90, 2 * one_real_day_wmin) == 2

    # 2028-03-01 为闰年第 60 日（0 起），按 365/366 缩放（忠实复现 C++ CalendarDayOfYear）。
    doy_mar1 = WorldTime.calendar_day_of_year(feb28_us, w_mul, 1, 90, 2 * one_real_day_wmin)
    assert_in_delta doy_mar1, 60.0 * 365.0 / 366.0, 1.0e-9

    # calendar_rate = 240（Test-only 加速）按平年倍率换算。
    assert WorldTime.calendar_month(@epoch, 12, 240, 90, 2160) == 4
  end

  test "test_positive_int! 与 test_non_neg_int! 解析正常值与拒绝非法值" do
    assert WorldTime.test_positive_int!("VOXIM_TEST_DAY_CLOCK_MULTIPLIER", nil, 24) == 24
    assert WorldTime.test_positive_int!("VOXIM_TEST_DAY_CLOCK_MULTIPLIER", "48", 24) == 48
    assert WorldTime.test_non_neg_int!("VOXIM_TEST_CALENDAR_CLOCK_MULTIPLIER", nil, 1) == 1
    assert WorldTime.test_non_neg_int!("VOXIM_TEST_CALENDAR_CLOCK_MULTIPLIER", "0", 1) == 0

    for bad <- ["0", "-1", "abc", "12.5"] do
      assert_raise ArgumentError, fn ->
        WorldTime.test_positive_int!("VOXIM_TEST_DAY_CLOCK_MULTIPLIER", bad, 24)
      end
    end

    for bad <- ["-1", "abc", "1.0"] do
      assert_raise ArgumentError, fn ->
        WorldTime.test_non_neg_int!("VOXIM_TEST_CALENDAR_CLOCK_MULTIPLIER", bad, 1)
      end
    end
  end
end
