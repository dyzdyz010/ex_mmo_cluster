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
end
