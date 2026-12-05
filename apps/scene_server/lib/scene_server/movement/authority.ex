defmodule SceneServer.Movement.Authority do
  @moduledoc """
  Scene 权威分工域（与碰撞驻留窗口正交，支持任意 N 区拓扑：单区、条带、2D 网格、3D 分层）。

  每个权威域表示为广义轴对齐包围盒 `{{lx, ly, lz}, {hx, hy, hz}}`，每个端点可以是有限数值，
  也可以是 `:neg_infinity` / `:infinity`（外侧无邻居时向外无限延伸）。

  - 非流送模式（`streaming_radius == 0`）：Scene 权威域即配置里的有限 `travel` 盒。
  - 流送模式（`streaming_radius > 0`）：由本区 `base_travel` 与全部已连邻居的 `base_travel`
    纯函数派生——凡是共享二维公共面的方向，按共享面坐标截断本区边界；无邻接面的外侧方向保持开放
    （`:neg_infinity` / `:infinity`）。派生结果与连边顺序无关，且保证任意网格/条带划分覆盖全域、两两互斥。
  """

  @type bound :: number() | :neg_infinity | :infinity
  @type domain :: {{bound(), bound(), bound()}, {bound(), bound(), bound()}}
  @type finite_box :: {{number(), number(), number()}, {number(), number(), number()}}

  @unbounded {{:neg_infinity, :neg_infinity, :neg_infinity}, {:infinity, :infinity, :infinity}}

  @doc "全域无界盒（未连任何邻居的流送 Scene 初始域）。"
  @spec unbounded() :: domain()
  def unbounded, do: @unbounded

  @doc "判断坐标点是否落入权威域（左闭右开 `[lo, hi)`，开放端点恒成立）。"
  @spec contains?({number(), number(), number()}, domain()) :: boolean()
  def contains?({x, y, z}, {{lx, ly, lz}, {hx, hy, hz}}) do
    ge_bound?(x, lx) and lt_bound?(x, hx) and
      ge_bound?(y, ly) and lt_bound?(y, hy) and
      ge_bound?(z, lz) and lt_bound?(z, hz)
  end

  @doc """
  判断两个有限盒是否共享一个二维公共面（沿某轴相接，且在另外两轴上有正长度重叠）。
  返回 `{:upper, axis, border}`（邻居在本区正侧）、`{:lower, axis, border}`（邻居在本区负侧）或 `:none`
  （对角邻接、仅共边/共点、分离或重叠）。
  """
  @spec shared_face(finite_box(), finite_box()) ::
          {:lower | :upper, 0 | 1 | 2, number()} | :none
  def shared_face({lo, hi}, {other_lo, other_hi}) do
    Enum.find_value(0..2, :none, fn axis ->
      other_axes_overlap? =
        Enum.all?(0..2, fn j ->
          j == axis or max(elem(lo, j), elem(other_lo, j)) < min(elem(hi, j), elem(other_hi, j))
        end)

      cond do
        not other_axes_overlap? -> nil
        elem(hi, axis) == elem(other_lo, axis) -> {:upper, axis, elem(hi, axis)}
        elem(lo, axis) == elem(other_hi, axis) -> {:lower, axis, elem(lo, axis)}
        true -> nil
      end
    end)
  end

  @doc """
  由本区 `own_box` 与全部邻居盒 `neighbour_boxes` 派生流送模式下的广义权威盒。
  结果只取决于邻接集合，与 `connect_neighbours` 调用顺序无关。
  """
  @spec derive(finite_box(), [finite_box()]) :: domain()
  def derive(own_box, neighbour_boxes) do
    Enum.reduce(neighbour_boxes, @unbounded, fn other_box, {cur_lo, cur_hi} = acc ->
      case shared_face(own_box, other_box) do
        {:upper, axis, border} ->
          {cur_lo, put_elem(cur_hi, axis, min_upper(elem(cur_hi, axis), border))}

        {:lower, axis, border} ->
          {put_elem(cur_lo, axis, max_lower(elem(cur_lo, axis), border)), cur_hi}

        :none ->
          acc
      end
    end)
  end

  @doc "新增一条邻边并返回更新后的 `{neighbour_boxes, authority}`；供 Scene 与 WorldServer.Movement 共用（SSOT）。"
  @spec with_neighbour(finite_box(), map(), term(), finite_box()) :: {map(), domain()}
  def with_neighbour(own_box, neighbour_boxes, peer_id, peer_box) do
    next_boxes = Map.put(neighbour_boxes, peer_id, peer_box)
    {next_boxes, derive(own_box, Map.values(next_boxes))}
  end

  @doc "移除一条邻边并返回更新后的 `{neighbour_boxes, authority}`；供半连回滚复用。"
  @spec without_neighbour(finite_box(), map(), term()) :: {map(), domain()}
  def without_neighbour(own_box, neighbour_boxes, peer_id) do
    next_boxes = Map.delete(neighbour_boxes, peer_id)
    {next_boxes, derive(own_box, Map.values(next_boxes))}
  end

  @doc "取两个广义权威域的交集；用于单边连邻时在不放松既有约束的前提下叠加新边界。"
  @spec intersect(domain(), domain()) :: domain()
  def intersect({lo_a, hi_a}, {lo_b, hi_b}) do
    lo =
      {max_lower(elem(lo_a, 0), elem(lo_b, 0)), max_lower(elem(lo_a, 1), elem(lo_b, 1)),
       max_lower(elem(lo_a, 2), elem(lo_b, 2))}

    hi =
      {min_upper(elem(hi_a, 0), elem(hi_b, 0)), min_upper(elem(hi_a, 1), elem(hi_b, 1)),
       min_upper(elem(hi_a, 2), elem(hi_b, 2))}

    {lo, hi}
  end

  @doc "判断两个广义权威域是否两两互斥（无公共内点）。"
  @spec disjoint?(domain(), domain()) :: boolean()
  def disjoint?({lo_a, hi_a}, {lo_b, hi_b}) do
    Enum.any?(0..2, fn axis ->
      lo = max_lower(elem(lo_a, axis), elem(lo_b, axis))
      hi = min_upper(elem(hi_a, axis), elem(hi_b, axis))
      empty_interval?(lo, hi)
    end)
  end

  defp ge_bound?(_v, :neg_infinity), do: true
  defp ge_bound?(_v, :infinity), do: false
  defp ge_bound?(v, bound), do: v >= bound

  defp lt_bound?(_v, :infinity), do: true
  defp lt_bound?(_v, :neg_infinity), do: false
  defp lt_bound?(v, bound), do: v < bound

  defp max_lower(:neg_infinity, b), do: b
  defp max_lower(a, :neg_infinity), do: a
  defp max_lower(:infinity, _b), do: :infinity
  defp max_lower(_a, :infinity), do: :infinity
  defp max_lower(a, b), do: max(a, b)

  defp min_upper(:infinity, b), do: b
  defp min_upper(a, :infinity), do: a
  defp min_upper(:neg_infinity, _b), do: :neg_infinity
  defp min_upper(_a, :neg_infinity), do: :neg_infinity
  defp min_upper(a, b), do: min(a, b)

  defp empty_interval?(:neg_infinity, :infinity), do: false
  defp empty_interval?(:neg_infinity, :neg_infinity), do: true
  defp empty_interval?(:infinity, :infinity), do: true
  defp empty_interval?(:infinity, _), do: true
  defp empty_interval?(_, :neg_infinity), do: true
  defp empty_interval?(:neg_infinity, _), do: false
  defp empty_interval?(_, :infinity), do: false
  defp empty_interval?(lo, hi), do: lo >= hi
end
