defmodule MmoContracts.WorldTime do
  @moduledoc """
  分类：全局系统功能（世界基础设施）。服务端的游戏钟：把 Unix 微秒墙钟换算成昼夜日、日内分钟与星期。

  纯函数、整数微秒，不持有状态、不 tick、不持久化；任何节点对同一个 `t_us` 算出同一个值。
  定义（设计页 `docs/10-active/cross-cutting/2026-11-13-world-clock-design.md` §2）：

      game_us(t) = game0 + (t - epoch_us) * rate

  参数三元组取客户端现行冻结值（第一阶段不改协议，常量在客户端与服务端各一份，靠设计页 §3 的同一组手算值对账）：
  `epoch_us = 1_792_972_800_000_000`（2026-10-26T00:00Z）、`game0` = 6 小时、`day_duration_s = 4200`
  （现实 70 分钟 = 一个昼夜日，现实 175 秒 = 游戏 1 小时，与 FF14 艾欧泽亚时间相同，避免整除现实 24 小时导致固定时段上线永见同一天色）。
  2026-12-05 由 60 分钟（×24）改为 70 分钟（`day_duration_s = 4200`，倍率 144/7）；2026-11-15 曾由 20 分钟（×72）改为 60 分钟（×24）。
  客户端 `FVoxelWeatherParams.DayDurationSeconds` 同步设为 `4200`，对账用例手算值同步按 70 分钟重算。
  客户端公式出处：Voxim `Source/Voxim/Weather/VoxelWeather.cpp` 的 `HourOfDay`，
  客户端对账用例 `Voxim.Weather.WorldClockReconcile` 与 `Source/VoximTestOnly/Tests/VoxelWeatherTests.cpp` 的 `Voxim.Weather.Clock`，
  设计 `Docs/Weather.md` 昼夜时钟一行与实际作者值（`DA_WeatherClimate`）。

  派生量用向下取整除法，纪元之前也成立。月份与季节取天气日历，有调用方再接。

  **全服世界钟单一事实源（Hello 56）**：
  - 服务端授时基准统一使用 `MmoContracts.ServerTime.server_us/0`（锚定单调时钟，避免 OS 墙钟长期漂移）。
  - `config/runtime.exs` 在启动边界一次解析 `VOXIM_TEST_WORLD_CLOCK_OFFSET_S` 与 `VOXIM_TEST_DAY_CLOCK_MULTIPLIER`，
    写入 `:mmo_contracts, :world_clock`；`configured/0` 为 `VoxelRegion.Weather`、`SceneServer.Movement.Player`（下发
    `Session.WorldClock`）与 `NpcServer`（观察与冷却）的唯一共同来源，两端与 NPC 天色、昼夜与偏移完全一致。
  - 生产 / 分发不得设置 Test-only 偏移与测试倍率环境变量。
  """

  alias MmoContracts.Session

  @minute_us 60_000_000
  @minute_us 60_000_000
  @day_seconds 24 * 60 * 60
  @day_minutes 24 * 60
  @minutes_per_day @day_minutes
  @day_us @day_minutes * @minute_us
  @days_per_year 365
  @i64_min -9_223_372_036_854_775_808
  @i64_max 9_223_372_036_854_775_807
  @u32_max 4_294_967_295
  # 平年月界（Voxim Docs/Weather.md §4.7.2）：月 m（0..11）为满足 month_start[m] <= 年内日 的最大 m。
  @month_starts {0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365}

  @params %{epoch_us: 1_792_972_800_000_000, game0: 6 * 60 * @minute_us, day_duration_s: 4_200}

  @doc "默认参数三元组 `%{epoch_us:, game0:, day_duration_s:}`（微秒、微秒、一昼夜日对应的现实秒数）。"
  def params, do: @params

  @doc """
  全服生效的世界钟配置（单一事实源，读取 `:mmo_contracts, :world_clock`，未配置时回落默认基准与 0 偏移）。
  """
  @spec configured() :: %{
          epoch_us: integer(),
          game0_us: integer(),
          day_duration_s: pos_integer(),
          offset_us: integer()
        }
  def configured do
    case Application.get_env(:mmo_contracts, :world_clock) do
      %{epoch_us: e, game0_us: g, day_duration_s: d, offset_us: o}
      when is_integer(d) and d > 0 ->
        %{epoch_us: e, game0_us: g, day_duration_s: d, offset_us: o}

      nil ->
        %{
          epoch_us: @params.epoch_us,
          game0_us: @params.game0,
          day_duration_s: @params.day_duration_s,
          offset_us: 0
        }
    end
  end

  @doc "将当前生效世界钟投影为 `at/2` / `game_us/2` / `hour_of_day/2` 所需参数三元组。"
  def configured_params do
    c = configured()
    %{epoch_us: c.epoch_us, game0: c.game0_us, day_duration_s: c.day_duration_s}
  end

  @doc "按当前生效世界钟配置与 Test-only 偏移计算 `{day, minute_of_day, weekday}`。"
  def at_configured(t_us) do
    c = configured()

    at(t_us + c.offset_us, %{
      epoch_us: c.epoch_us,
      game0: c.game0_us,
      day_duration_s: c.day_duration_s
    })
  end

  @doc "将生效世界钟包装为线协议 `%Session.WorldClock{}`（`identity` 可为 `nil` 供广播复用）。"
  @spec world_clock_msg(Session.Identity.t() | nil, map()) :: Session.WorldClock.t()
  def world_clock_msg(identity, clock \\ configured()) do
    %Session.WorldClock{
      identity: identity,
      epoch_us: clock.epoch_us,
      game0_us: clock.game0_us,
      day_duration_s: clock.day_duration_s,
      offset_us: clock.offset_us
    }
  end

  @doc "游戏时间（微秒，自游戏零点起，可为负；精确整数向下取整，无浮点漂移）。"
  def game_us(t_us, %{epoch_us: epoch_us, game0: game0, day_duration_s: day_duration_s} \\ @params)
      when is_integer(day_duration_s) and day_duration_s > 0 do
    game0 + Integer.floor_div((t_us - epoch_us) * @day_seconds, day_duration_s)
  end

  @doc "将非负游戏时长（微秒）换算为现实微秒，向上取整（用于冷却/到期时刻）。"
  def game_to_real_us_ceil(game_duration_us, %{day_duration_s: day_duration_s} \\ @params)
      when is_integer(game_duration_us) and game_duration_us >= 0 and
             is_integer(day_duration_s) and day_duration_s > 0 do
    div(game_duration_us * day_duration_s + @day_seconds - 1, @day_seconds)
  end

  @doc "将非负现实时长（毫秒）换算为游戏分钟，四舍五入（半入）。"
  def real_ms_to_game_minutes_round(real_ms, %{day_duration_s: day_duration_s} \\ @params)
      when is_integer(real_ms) and real_ms >= 0 and
             is_integer(day_duration_s) and day_duration_s > 0 do
    real_day_ms = day_duration_s * 1_000
    div(real_ms * @day_minutes + div(real_day_ms, 2), real_day_ms)
  end

  @doc "将非负现实时长（毫秒）换算为游戏分钟，向上取整。"
  def real_ms_to_game_minutes_ceil(real_ms, %{day_duration_s: day_duration_s} \\ @params)
      when is_integer(real_ms) and real_ms >= 0 and
             is_integer(day_duration_s) and day_duration_s > 0 do
    real_day_ms = day_duration_s * 1_000
    div(real_ms * @day_minutes + real_day_ms - 1, real_day_ms)
  end

  @doc "1 游戏分钟对应的现实毫秒数（浮点，供定时器缩放计算）。"
  def real_ms_per_game_minute(%{day_duration_s: day_duration_s} \\ @params)
      when is_integer(day_duration_s) and day_duration_s > 0 do
    day_duration_s * 1_000 / @day_minutes
  end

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
        us = seconds * 1_000_000

        if us >= @i64_min and us <= @i64_max do
          us
        else
          raise ArgumentError,
                "VOXIM_TEST_WORLD_CLOCK_OFFSET_S 换算微秒后超出 64 位有符号整数范围，实际为 #{inspect(raw)}"
        end

      _ ->
        raise ArgumentError,
              "VOXIM_TEST_WORLD_CLOCK_OFFSET_S 必须是十进制整数秒（可带正负号，不带空白与单位），实际为 #{inspect(raw)}"
    end
  end

  @doc "只测试：解析正整数倍率环境变量（`:u32` 上界）；未设（`nil`）返回 `default`，非法原值 raise `ArgumentError`。"
  @spec test_positive_int!(String.t(), String.t() | nil, pos_integer()) :: pos_integer()
  def test_positive_int!(_env_name, nil, default), do: default

  def test_positive_int!(env_name, raw, _default) when is_binary(env_name) and is_binary(raw) do
    case Integer.parse(raw) do
      {value, ""} when value > 0 and value <= @u32_max ->
        value

      _ ->
        raise ArgumentError, "#{env_name} 必须是 1..#{@u32_max} 之间的十进制正整数，实际为 #{inspect(raw)}"
    end
  end

  @doc "只测试：解析非负整数倍率环境变量（如日历倍率 `0 | 1 | >1`，`:u32` 上界）；未设返回 `default`，非法 raise。"
  @spec test_non_neg_int!(String.t(), String.t() | nil, non_neg_integer()) :: non_neg_integer()
  def test_non_neg_int!(_env_name, nil, default), do: default

  def test_non_neg_int!(env_name, raw, _default) when is_binary(env_name) and is_binary(raw) do
    case Integer.parse(raw) do
      {value, ""} when value >= 0 and value <= @u32_max ->
        value

      _ ->
        raise ArgumentError, "#{env_name} 必须是 0..#{@u32_max} 之间的十进制非负整数，实际为 #{inspect(raw)}"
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
