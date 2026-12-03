defmodule MmoContracts.WorldTime do
  @moduledoc """
  分类：全局系统功能（世界基础设施）。服务端的游戏钟：把 Unix 微秒墙钟换算成昼夜日、日内分钟与星期。

  纯函数、整数微秒，不持有状态、不 tick、不持久化；任何节点对同一个 `t_us` 算出同一个值。
  定义（设计页 `docs/10-active/cross-cutting/2026-11-13-world-clock-design.md` §2）：

      game_us(t) = game0 + (t - epoch_us) * rate

  参数三元组取客户端现行冻结值（第一阶段不改协议，常量在客户端与服务端各一份，靠设计页 §3 的同一组手算值对账）：
  `epoch_us = 1_792_972_800_000_000`（2026-10-26T00:00Z）、`game0` = 6 小时、`rate` = 24（现实 60 分钟 = 一个昼夜日，现实 150 秒 = 游戏 1 小时）。
  2026-11-15 由 72 改为 24：规划模型按游戏钟写的时限在 ×72 下现实里只有几十秒，太短（见设计页页首的更新说明）；
  客户端常量需同步改成 24，对账用例的手算值已按 ×24 重算。
  客户端公式出处：Voxim `Source/Voxim/Weather/VoxelWeather.cpp` 的 `HourOfDay`，
  客户端对账用例 `Voxim.Weather.WorldClockReconcile`（Voxim main `93a9cb27`，与本模块测试断言同一组手算值）与
  `Source/VoximTestOnly/Tests/VoxelWeatherTests.cpp` 的 `Voxim.Weather.Clock`，设计 `Docs/Weather.md` 昼夜时钟一行与实际作者值。

  派生量用向下取整除法，纪元之前也成立。月份与季节取天气日历，有调用方再接。

  **Test-only 世界钟偏移**（设计页“Test-only 偏移”一节）：实跑想让一轮落在游戏日开头时，部署可设
  `VOXIM_TEST_WORLD_CLOCK_OFFSET_S=<整数秒>`，`config/runtime.exs` 用 `test_offset_us!/1` 解析一次，写进
  `:npc_server, :world_clock_test_offset_us`；NPC `Runtime` 换算观察里的 `world_time` 时用 `at(墙钟 + 偏移)`。
  偏移只加在输入的墙钟上（同 Java `Clock.offset`），公式与 `params/0` 不变；两个时刻的游戏时间差与偏移无关。
  客户端昼夜不跟着偏移，开偏移时两端天色对不上（第二阶段服务端下发参数后才能一致）。生产 / 分发不得设置。
  """

  @minute_us 60_000_000
  @day_us 24 * 60 * @minute_us
  @minutes_per_day 1440
  @days_per_year 365
  # 平年月界（Voxim Docs/Weather.md §4.7.2）：月 m（0..11）为满足 month_start[m] <= 年内日 的最大 m。
  @month_starts {0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365}

  @params %{epoch_us: 1_792_972_800_000_000, game0: 6 * 60 * @minute_us, rate: 24}

  @doc "参数三元组 `%{epoch_us:, game0:, rate:}`（微秒、微秒、倍率）。"
  def params, do: @params

  @doc "游戏时间（微秒，自游戏零点起，可为负）。"
  def game_us(t_us, %{epoch_us: epoch_us, game0: game0, rate: rate} \\ @params),
    do: game0 + (t_us - epoch_us) * rate

  @doc "昼夜日内小时（浮点数 `[0.0, 24.0)`），向下取整除模，纪元前亦无负数缺陷。"
  @spec hour_of_day(integer(), map()) :: float()
  def hour_of_day(t_us, params \\ @params) do
    game_us(t_us, params)
    |> Integer.mod(@day_us)
    |> Kernel./(3_600_000_000.0)
  end

  @doc "昼夜日号 `day`、日内分钟 `minute_of_day`（0..1439）与星期 `weekday`（0..6，`day` 对 7 取模）。"
  def at(t_us, params \\ @params) do
    game = game_us(t_us, params)
    day = Integer.floor_div(game, @day_us)

    %{
      day: day,
      minute_of_day: game |> Integer.mod(@day_us) |> div(@minute_us),
      weekday: Integer.mod(day, 7)
    }
  end

  @doc "天气分钟（整数，向下取整）；`t_us >= epoch_us` 时与客户端 `WeatherMinute` 逐位一致。"
  @spec weather_minute(integer(), integer(), pos_integer()) :: integer()
  def weather_minute(t_us, epoch_us, weather_rate)
      when is_integer(t_us) and is_integer(epoch_us) and is_integer(weather_rate) and
             weather_rate > 0 do
    Integer.floor_div((t_us - epoch_us) * weather_rate, @minute_us)
  end

  @doc "天气分钟（连续浮点），供段内求值使用。"
  @spec weather_minutes(integer(), integer(), pos_integer()) :: float()
  def weather_minutes(t_us, epoch_us, weather_rate)
      when is_integer(t_us) and is_integer(epoch_us) and is_integer(weather_rate) and
             weather_rate > 0 do
    (t_us - epoch_us) * weather_rate / @minute_us
  end

  @doc "365 日平年月下标 `0..11`（`Voxim Docs/Weather.md §4.7.2`）。"
  @spec month_of_minute(integer(), integer()) :: 0..11
  def month_of_minute(epoch_day_of_year, minute)
      when is_integer(epoch_day_of_year) and is_integer(minute) do
    day =
      Integer.mod(Integer.floor_div(minute, @minutes_per_day) + epoch_day_of_year, @days_per_year)

    month_for_day(day, 0)
  end

  @doc """
  按气候年历倍率求月下标 `0..11`（与 `VoxelWeather.cpp::CalendarMonthOfMinute` 逐位对齐）：
  - `calendar_rate == 0`：沿用天气时钟（365 日平年）；
  - `calendar_rate == 1`：按真实 UTC 公历取月（含闰年）；
  - `calendar_rate > 1`：按加速倍率换算至 365 日平年。
  """
  @spec calendar_month(integer(), pos_integer(), non_neg_integer(), integer(), integer()) :: 0..11
  def calendar_month(_epoch_us, _weather_rate, calendar_rate, epoch_day_of_year, minute)
      when is_integer(calendar_rate) and calendar_rate <= 0 do
    month_of_minute(epoch_day_of_year, minute)
  end

  def calendar_month(epoch_us, weather_rate, 1, _epoch_day_of_year, minute)
      when is_integer(epoch_us) and is_integer(weather_rate) and weather_rate > 0 and
             is_integer(minute) do
    epoch_sec = Integer.floor_div(epoch_us, 1_000_000)
    delta_sec = div(minute * 60, weather_rate)
    DateTime.from_unix!(epoch_sec + delta_sec).month - 1
  end

  def calendar_month(_epoch_us, weather_rate, calendar_rate, epoch_day_of_year, minute)
      when is_integer(weather_rate) and weather_rate > 0 and is_integer(calendar_rate) and
             calendar_rate > 1 and is_integer(minute) do
    cal_minute = div(minute * calendar_rate, weather_rate)
    month_of_minute(epoch_day_of_year, cal_minute)
  end

  @doc """
  按气候年历倍率求连续年内日 `[0.0, 365.0)`（与 `VoxelWeather.cpp::CalendarDayOfYear` 对齐）。
  闰年下 `calendar_rate == 1` 将 `[0, 366)` 线性缩放至 `[0, 365)` 以匹配 365 项逐日序列。
  """
  @spec calendar_day_of_year(integer(), pos_integer(), non_neg_integer(), integer(), number()) ::
          float()
  def calendar_day_of_year(_epoch_us, _weather_rate, calendar_rate, epoch_day_of_year, minute)
      when is_integer(calendar_rate) and calendar_rate <= 0 do
    fmod_pos(minute / @minutes_per_day + epoch_day_of_year, 365.0)
  end

  def calendar_day_of_year(epoch_us, weather_rate, 1, _epoch_day_of_year, minute)
      when is_integer(epoch_us) and is_integer(weather_rate) and weather_rate > 0 do
    real_sec = epoch_us * 1.0e-6 + minute * 60.0 / weather_rate
    whole_sec = floor(real_sec)
    frac_sec = real_sec - whole_sec
    dt = DateTime.from_unix!(whole_sec)
    year_days = if Calendar.ISO.leap_year?(dt.year), do: 366.0, else: 365.0
    year_start = DateTime.new!(Date.new!(dt.year, 1, 1), ~T[00:00:00], "Etc/UTC")
    day_in_year = (DateTime.diff(dt, year_start, :second) + frac_sec) / 86_400.0
    fmod_pos(day_in_year * (365.0 / year_days), 365.0)
  end

  def calendar_day_of_year(_epoch_us, weather_rate, calendar_rate, epoch_day_of_year, minute)
      when is_integer(weather_rate) and weather_rate > 0 and is_integer(calendar_rate) and
             calendar_rate > 1 do
    cal_minute = minute * calendar_rate / weather_rate
    fmod_pos(cal_minute / @minutes_per_day + epoch_day_of_year, 365.0)
  end

  @doc """
  只测试：把环境变量 `VOXIM_TEST_WORLD_CLOCK_OFFSET_S` 的原值解析成偏移微秒。未设（`nil`）为 0；十进制整数秒
  （可带正负号，不带空白与单位）乘 10⁶；其余 raise `ArgumentError`，消息带变量名与原值。只由 `config/runtime.exs`
  在启动时调一次（格式不对即启动失败）。
  """
  def test_offset_us!(nil), do: 0

  def test_offset_us!(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {seconds, ""} ->
        seconds * 1_000_000

      _ ->
        raise ArgumentError,
              "VOXIM_TEST_WORLD_CLOCK_OFFSET_S 必须是十进制整数秒（可带正负号，不带空白与单位），实际为 #{inspect(raw)}"
    end
  end

  @doc "只测试：解析正整数倍率环境变量；未设（`nil`）返回 `default`，非法原值 raise `ArgumentError`。"
  @spec test_positive_int!(String.t(), String.t() | nil, pos_integer()) :: pos_integer()
  def test_positive_int!(_env_name, nil, default), do: default

  def test_positive_int!(env_name, raw, _default) when is_binary(env_name) and is_binary(raw) do
    case Integer.parse(raw) do
      {value, ""} when value > 0 ->
        value

      _ ->
        raise ArgumentError, "#{env_name} 必须是正十进制整数，实际为 #{inspect(raw)}"
    end
  end

  @doc "只测试：解析非负整数倍率环境变量（如日历倍率 `0 | 1 | >1`）；未设返回 `default`，非法 raise。"
  @spec test_non_neg_int!(String.t(), String.t() | nil, non_neg_integer()) :: non_neg_integer()
  def test_non_neg_int!(_env_name, nil, default), do: default

  def test_non_neg_int!(env_name, raw, _default) when is_binary(env_name) and is_binary(raw) do
    case Integer.parse(raw) do
      {value, ""} when value >= 0 ->
        value

      _ ->
        raise ArgumentError, "#{env_name} 必须是非负十进制整数，实际为 #{inspect(raw)}"
    end
  end

  defp month_for_day(day, m) when m < 11 do
    if elem(@month_starts, m + 1) <= day, do: month_for_day(day, m + 1), else: m
  end

  defp month_for_day(_day, 11), do: 11

  defp fmod_pos(x, period) do
    r = x - Float.floor(x / period) * period
    if r >= period or r < 0.0, do: 0.0, else: r
  end
end
