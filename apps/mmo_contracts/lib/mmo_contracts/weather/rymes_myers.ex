defmodule MmoContracts.Weather.RymesMyers do
  @moduledoc """
  分类：全局系统功能（Rymes–Myers 2001 保均值平滑的 12 维线性基算子，SSOT）。

  Rymes & Myers (2001, *Solar Energy* 71(4):225–231) 三点循环平滑与月均值守恒修正均为严格线性变换，
  因此对任意 12 个月均值向量 `M = (M_0, ..., M_11)`，收敛后的 365 日序列满足线性叠加：

      RM(M)[d] = Σ_{m=0..11} M_m * B_{d, m}

  本模块在编译期预计算全部 12 组单位基向量并按日转置为 365×12 元组，运行期求任意空间插值点在年内日 `doy`
  的保均值日气温仅需 12 次乘加（与直接迭代等价精度 `< 1e-11`，零启动迭代开销）。
  """

  @month_days [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  @days_per_year 365
  @rm_tolerance 1.0e-13

  @doc false
  def compute_series(means, lengths \\ @month_days, tol \\ @rm_tolerance) do
    init =
      Enum.zip(means, lengths)
      |> Enum.flat_map(fn {m, len} -> List.duplicate(m * 1.0, len) end)

    rm_loop(init, means, lengths, tol)
  end

  @doc "单轮三点循环平滑并逐月恢复均值（与 `Calibration.rm_round/3` 共用唯一实现）。"
  @spec rm_round([float()], [float()], [pos_integer()]) :: [float()]
  def rm_round(series, means, lengths \\ @month_days) do
    t = List.to_tuple(series)
    n = tuple_size(t)

    smoothed =
      for d <- 0..(n - 1) do
        prev = elem(t, Integer.mod(d - 1, n))
        cur = elem(t, d)
        nxt = elem(t, Integer.mod(d + 1, n))
        (prev + cur + nxt) / 3.0
      end

    {out_rev, []} =
      Enum.zip(means, lengths)
      |> Enum.reduce({[], smoothed}, fn {mean, len}, {acc, rest} ->
        {part, tail} = Enum.split(rest, len)
        c = mean - Enum.sum(part) / len
        shifted = Enum.map(part, &(&1 + c))
        {[shifted | acc], tail}
      end)

    out_rev |> Enum.reverse() |> List.flatten()
  end

  defp rm_loop(t, means, lengths, tol) do
    u = rm_round(t, means, lengths)

    max_diff =
      Enum.zip(u, t)
      |> Enum.reduce(0.0, fn {a, b}, acc -> max(acc, abs(a - b)) end)

    if max_diff < tol, do: u, else: rm_loop(u, means, lengths, tol)
  end

  # 编译期预计算 12 组单位基向量并按日转置为 365 元组（每日为 12 维权重元组）。
  basis_by_month =
    for m <- 0..11 do
      unit = List.replace_at(List.duplicate(0.0, 12), m, 1.0)
      List.to_tuple(
        (fn ->
           init =
             Enum.zip(unit, @month_days)
             |> Enum.flat_map(fn {v, len} -> List.duplicate(v, len) end)

           step = fn step_fn, cur ->
             t = List.to_tuple(cur)

             smoothed =
               for d <- 0..(@days_per_year - 1) do
                 (elem(t, Integer.mod(d - 1, @days_per_year)) +
                    elem(t, d) +
                    elem(t, Integer.mod(d + 1, @days_per_year))) / 3.0
               end

             {out_rev, []} =
               Enum.zip(unit, @month_days)
               |> Enum.reduce({[], smoothed}, fn {mean, len}, {acc, rest} ->
                 {part, tail} = Enum.split(rest, len)
                 c = mean - Enum.sum(part) / len
                 {[Enum.map(part, &(&1 + c)) | acc], tail}
               end)

             nxt = out_rev |> Enum.reverse() |> List.flatten()

             max_d =
               Enum.zip(nxt, cur)
               |> Enum.reduce(0.0, fn {a, b}, acc -> max(acc, abs(a - b)) end)

             if max_d < @rm_tolerance, do: nxt, else: step_fn.(step_fn, nxt)
           end

           step.(step, init)
         end).()
      )
    end
    |> List.to_tuple()

  @day_weights (for d <- 0..(@days_per_year - 1) do
                  for(m <- 0..11, do: elem(elem(basis_by_month, m), d)) |> List.to_tuple()
                end)
               |> List.to_tuple()

  @doc "按 12 月均值元组与整数日下标 `0..364` 以 12 次乘加求 Rymes–Myers 日值。"
  @spec eval_day(tuple(), non_neg_integer()) :: float()
  def eval_day(month_tuple, day_idx)
      when tuple_size(month_tuple) == 12 and day_idx >= 0 and day_idx < @days_per_year do
    w = elem(@day_weights, day_idx)

    elem(month_tuple, 0) * elem(w, 0) +
      elem(month_tuple, 1) * elem(w, 1) +
      elem(month_tuple, 2) * elem(w, 2) +
      elem(month_tuple, 3) * elem(w, 3) +
      elem(month_tuple, 4) * elem(w, 4) +
      elem(month_tuple, 5) * elem(w, 5) +
      elem(month_tuple, 6) * elem(w, 6) +
      elem(month_tuple, 7) * elem(w, 7) +
      elem(month_tuple, 8) * elem(w, 8) +
      elem(month_tuple, 9) * elem(w, 9) +
      elem(month_tuple, 10) * elem(w, 10) +
      elem(month_tuple, 11) * elem(w, 11)
  end

  @doc "在连续年内日 `day_of_year ∈ [0, 365)` 上求保均值平滑日值（日中点 `d + 0.5` 线性插值，跨年回绕）。"
  @spec eval_continuous(tuple(), number()) :: float()
  def eval_continuous(month_tuple, day_of_year) when tuple_size(month_tuple) == 12 do
    x = day_of_year - 0.5
    low = floor(x)
    i = Integer.mod(low, @days_per_year)
    j = Integer.mod(i + 1, @days_per_year)
    a = eval_day(month_tuple, i)
    b = eval_day(month_tuple, j)
    a + (b - a) * (x - low)
  end

  @doc "求 12 月均值对应的 365 日保均值序列最小值（供配置加载期一次性派生每节点 `daily_temp_min_ref_c`）。"
  @spec min_daily(tuple()) :: float()
  def min_daily(month_tuple) when tuple_size(month_tuple) == 12 do
    Enum.reduce(0..(@days_per_year - 1), eval_day(month_tuple, 0), fn d, acc ->
      min(acc, eval_day(month_tuple, d))
    end)
  end

  @doc "返回全部 365 日保均值序列列表（与 `Calibration.rymes_myers/1` 等价）。"
  @spec expand(tuple() | [number()]) :: [float()]
  def expand(months) when is_list(months) and length(months) == 12 do
    expand(List.to_tuple(Enum.map(months, &(&1 * 1.0))))
  end

  def expand(month_tuple) when tuple_size(month_tuple) == 12 do
    for d <- 0..(@days_per_year - 1), do: eval_day(month_tuple, d)
  end
end
