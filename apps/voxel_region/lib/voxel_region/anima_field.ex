defmodule VoxelRegion.AnimaField do
  @moduledoc """
  全局系统功能（灵炁场 S1，决策稿 `docs/10-active/magic/2026-11-26-anima-field-design.md`）：每个宏格一份灵炁量 A（J），
  向背景静息量线性回补；〈聚〉从球内按比例取走。纯值计算，不读 World、不写日志、不知道施法者。

  **是什么**：灵炁是魔法自己的可再生能源。背景是显式开放边界——能量可以从背景进来、回到背景，守恒按账目闭合判定
  （“世界 + 背景账户”总量恒定，用户 2026-11-26 定）。这是填世界书 Unknown（卷一第二章“灵炁分布与局部变化”）的
  游戏侧机制，不回写正典。

  **模型**（首片没有格间流动，每格独立）：dA/dt = (rest − A) / τ，闭式解
  `A(t) = rest + (A₀ − rest) · e^{−Δt/τ}`，Δt = max(0, t − t₀)。
  - 记录 `%{a_j: A₀, at_us: t₀}` 以宏格坐标为键，只存偏离静息的格；没有记录 = 静息量。灵炁归空间格，不归材料实例。
  - 读时代入闭式解，不逐拍推进、没有活动集：未驻留页、调度延迟、停机都不会丢演化时间（值只取决于记录与此刻）。
    时间线是 `MmoContracts.ServerTime`，停机区间照常回补（用户 2026-11-26 定）；跨重启墙钟回拨时 Δt 取 0。
  - 吸附契约：|A(t) − rest| ≤ ε（目录 `snap_j`）时 A(t) 定义为 rest。因此删记录不改变状态，只改变表示。
  - 静息量 rest = μ_eff · V · φ₀：宏格 V = 1 m³；整宏格取材料 `anima_capacity`（缺省 1.0），空气与细化宏格取 1.0。

  **账**（`take/7` 与 `shift_rest/4`）：每次改写一格，把“从地标到此刻的回补”与“写回时的吸附残差”计入背景流入；
  材料变化保持 A 不变，把 `old_rest − new_rest` 计入静息移位账 `anima_rest_shift_j`。于是
  Σ_记录 (A(t) − rest) = 背景流入 + 待兑现回补 + 静息移位 − 取走总量，其中待兑现回补 = Σ_记录 (A(t) − A₀)（`pending_j/4`）。
  """

  # 宏格体积（m³）：VoxelMacroSizeCm = 100。
  @volume_m3 1.0

  @doc "宏格静息量（J）：`μ_eff · V · φ₀`，`mu` 缺省 1.0。"
  def rest_j(params, mu \\ 1.0), do: params.background_j_per_m3 * @volume_m3 * mu

  @doc "一条记录在 `now_us` 的灵炁量（J）；`nil` 记录即静息量。含吸附契约。"
  def value(record, params, now_us, mu \\ 1.0)
  def value(nil, params, _now_us, mu), do: rest_j(params, mu)

  def value(%{a_j: a, at_us: at}, params, now_us, mu) do
    rest = rest_j(params, mu)
    current = rest + (a - rest) * :math.exp(-max(now_us - at, 0) / 1.0e6 / params.recovery_s)
    if abs(current - rest) <= params.snap_j, do: rest, else: current
  end

  @doc "记录的到期时刻（µs）：偏差衰减到吸附阈值之时。已在阈值内的记录即其地标时刻。"
  def expires_at_us(%{a_j: a, at_us: at}, params, mu \\ 1.0) do
    deviation = abs(a - rest_j(params, mu))

    if deviation <= params.snap_j,
      do: at,
      else: at + ceil(params.recovery_s * :math.log(deviation / params.snap_j) * 1.0e6)
  end

  @doc "格心落在球内（含边界）的宏格，按坐标升序。球心是米坐标。"
  def sphere({cx, cy, cz}, radius) do
    span = fn c -> floor(c - radius - 0.5)..ceil(c + radius - 0.5) end

    for x <- span.(cx), y <- span.(cy), z <- span.(cz),
        (x + 0.5 - cx) ** 2 + (y + 0.5 - cy) ** 2 + (z + 0.5 - cz) ** 2 <= radius * radius,
        do: {x, y, z}
  end

  @doc "一组格此刻的量：`{[{格, A}], ΣA}`；`mu_fn` 按格给出有效聚灵系数（缺省恒 1.0）。"
  def available(records, cells, params, now_us, mu_fn \\ fn _ -> 1.0 end) do
    values = Enum.map(cells, &{&1, value(Map.get(records, &1), params, now_us, mu_fn.(&1))})
    {values, Enum.sum(Enum.map(values, &elem(&1, 1))) * 1.0}
  end

  @doc """
  从 `available/5` 给出的格里按比例取走 `taken_j`：每格 A ← A · (1 − taken / ΣA)。与遍历顺序无关，任何格都不会取成负数。
  返回 `%{delta: %{格 => 记录 | nil}, background_j: 兑现的背景流入}`；`delta` 只含记录确有变化的格（nil = 删除）。
  调用方保证 `taken_j ≤ total_j`（`Magic.Cost.draw/5` 已按可取总量截断）。
  """
  def take(records, values, total_j, taken_j, params, now_us, mu_fn \\ fn _ -> 1.0 end) do
    keep = if total_j > 0, do: 1.0 - taken_j / total_j, else: 1.0

    Enum.reduce(values, %{delta: %{}, background_j: 0.0}, fn {cell, current}, acc ->
      rest = rest_j(params, mu_fn.(cell))
      before = Map.get(records, cell)
      landmark = if before, do: before.a_j, else: rest
      left = current * keep
      record = if abs(left - rest) <= params.snap_j, do: nil, else: %{a_j: left, at_us: now_us}
      stored = if record, do: left, else: rest
      # 背景流入 = 地标到此刻的回补 (current − landmark) + 写回吸附残差 (stored − left)。
      acc = %{acc | background_j: acc.background_j + (current - landmark) + (stored - left)}
      if before == nil and record == nil, do: acc, else: %{acc | delta: Map.put(acc.delta, cell, record)}
    end)
  end

  @doc """
  材料变化引起的静息量移位（决策稿 §2.3 原创决策 D2）：灵炁归空间格不归材料实例，保持 A 不变，仅按新旧 `μ_eff`
  更新静息参考；`shifts` 为 `[{cell, old_mu, new_mu}]`，`old_mu == new_mu` 跳过。
  返回 `%{delta: %{格 => 记录 | nil}, background_j: 兑现的背景流入, rest_shift_j: 静息移位量}`。
  """
  def shift_rest(records, shifts, params, now_us) do
    Enum.reduce(shifts, %{delta: %{}, background_j: 0.0, rest_shift_j: 0.0}, fn
      {_cell, same, same}, acc ->
        acc

      {cell, old_mu, new_mu}, acc ->
        old_rest = rest_j(params, old_mu)
        new_rest = rest_j(params, new_mu)
        before = Map.get(records, cell)
        landmark = if before, do: before.a_j, else: old_rest
        current = value(before, params, now_us, old_mu)
        record = if abs(current - new_rest) <= params.snap_j, do: nil, else: %{a_j: current, at_us: now_us}
        stored = if record, do: current, else: new_rest

        # 背景流入 = 旧静息下的地标到此刻回补 + 新静息下的写回吸附残差；静息移位 = old_rest − new_rest。
        acc = %{
          acc
          | background_j: acc.background_j + (current - landmark) + (stored - current),
            rest_shift_j: acc.rest_shift_j + (old_rest - new_rest)
        }

        if before == nil and record == nil,
          do: acc,
          else: %{acc | delta: Map.put(acc.delta, cell, record)}
    end)
  end

  @doc "按格合并记录增量（nil = 删除）；在线提交与日志回放共用。"
  def apply_delta(records, delta),
    do: Enum.reduce(delta, records, fn {cell, nil}, acc -> Map.delete(acc, cell); {cell, r}, acc -> Map.put(acc, cell, r) end)

  @doc """
  筛出在 `now_us` 已吸附回静息量的灵炁记录（`|A(t) - rest| <= snap_j`），返回删除增量与应兑现的背景流入账：
  `%{delta: %{cell => nil}, background_j: Σ (rest - A₀)}`。
  因为删除已吸附记录会使该格从 `pending_j` 消失而 `deviation_j` 本就为 0，同步把 `rest - A₀` 计入
  `field_background_j` 才能保持账目闭合式恒成立。`limit` 限制单次归一化的最大格数。
  """
  def expire(records, params, now_us, mu_fn \\ fn _ -> 1.0 end, limit \\ :infinity)
  def expire(records, _params, _now_us, _mu_fn, _limit) when map_size(records) == 0,
    do: %{delta: %{}, background_j: 0.0}

  def expire(_records, _params, _now_us, _mu_fn, limit) when is_integer(limit) and limit <= 0,
    do: %{delta: %{}, background_j: 0.0}

  def expire(records, params, now_us, mu_fn, limit) do
    Enum.reduce_while(records, %{delta: %{}, background_j: 0.0, count: 0}, fn {cell, %{a_j: a, at_us: at}}, acc ->
      rest = rest_j(params, mu_fn.(cell))
      current = rest + (a - rest) * :math.exp(-max(now_us - at, 0) / 1.0e6 / params.recovery_s)

      if abs(current - rest) <= params.snap_j do
        next = %{
          delta: Map.put(acc.delta, cell, nil),
          background_j: acc.background_j + (rest - a),
          count: acc.count + 1
        }

        if limit != :infinity and next.count >= limit, do: {:halt, next}, else: {:cont, next}
      else
        {:cont, acc}
      end
    end)
    |> Map.delete(:count)
  end

  @doc "待兑现回补 Σ (A(t) − A₀)：记录自地标以来已发生、尚未计入背景流入账的回补。"
  def pending_j(records, params, now_us, mu_fn \\ fn _ -> 1.0 end),
    do: Enum.sum(Enum.map(records, fn {cell, r} -> value(r, params, now_us, mu_fn.(cell)) - r.a_j end)) * 1.0

  @doc "此刻偏离静息的总量 Σ (A(t) − rest)。"
  def deviation_j(records, params, now_us, mu_fn \\ fn _ -> 1.0 end),
    do:
      Enum.sum(
        Enum.map(records, fn {cell, r} ->
          mu = mu_fn.(cell)
          value(r, params, now_us, mu) - rest_j(params, mu)
        end)
      ) * 1.0
end
