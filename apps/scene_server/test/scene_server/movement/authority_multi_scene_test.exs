defmodule SceneServer.Movement.AuthorityMultiSceneTest do
  @moduledoc """
  只测试 N 区权威分工域（`SceneServer.Movement.Authority`）的几何与拓扑不变量：
  - 2 区、3 区条带、2×2 / 3×3 网格与 3D 垂直分层均派生出精确、两两互斥且覆盖全域的广义权威盒；
  - 对角邻接（仅共边/共角）不错误截断公共面；
  - 派生结果与邻接列表顺序无关。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias SceneServer.Movement.Authority

  test "3 区条带：中区两端封闭、外区向外无限延伸、两两互斥且顺序无关" do
    b1 = {{0.0, 0.0, 0.0}, {40.0, 64.0, 64.0}}
    b2 = {{40.0, 0.0, 0.0}, {80.0, 64.0, 64.0}}
    b3 = {{80.0, 0.0, 0.0}, {120.0, 64.0, 64.0}}

    a1 = Authority.derive(b1, [b2])
    a2 = Authority.derive(b2, [b1, b3])
    a2_rev = Authority.derive(b2, [b3, b1])
    a3 = Authority.derive(b3, [b2])

    assert a2 == a2_rev
    assert a1 == {{:neg_infinity, :neg_infinity, :neg_infinity}, {40.0, :infinity, :infinity}}
    assert a2 == {{40.0, :neg_infinity, :neg_infinity}, {80.0, :infinity, :infinity}}
    assert a3 == {{80.0, :neg_infinity, :neg_infinity}, {:infinity, :infinity, :infinity}}

    assert Authority.disjoint?(a1, a2)
    assert Authority.disjoint?(a2, a3)
    assert Authority.disjoint?(a1, a3)

    # 任意极远点与边界点均恰落入唯一一区（左闭右开）
    for {pt, expected} <- [
          {{-9999.0, 100.0, -5000.0}, :a1},
          {{39.999, 0.0, 0.0}, :a1},
          {{40.0, 0.0, 0.0}, :a2},
          {{79.999, -200.0, 300.0}, :a2},
          {{80.0, 0.0, 0.0}, :a3},
          {{9999.0, 500.0, 9999.0}, :a3}
        ] do
      hits =
        Enum.filter([a1: a1, a2: a2, a3: a3], fn {_, dom} -> Authority.contains?(pt, dom) end)
        |> Enum.map(&elem(&1, 0))

      assert hits == [expected], "点 #{inspect(pt)} 期望归属 #{expected}，实际 #{inspect(hits)}"
    end
  end

  test "3×3 九宫格（含对角邻接）：中心四面封闭、边区三面封闭、角区两面封闭且对角不误截" do
    boxes =
      for gx <- 0..2, gz <- 0..2, into: %{} do
        {{gx, gz}, {{gx * 40.0, 0.0, gz * 40.0}, {(gx + 1) * 40.0, 64.0, (gz + 1) * 40.0}}}
      end

    # 包含全部 8 邻域（正交 + 对角）
    domains =
      for {coord = {gx, gz}, own} <- boxes, into: %{} do
        peers =
          for dx <- -1..1,
              dz <- -1..1,
              {dx, dz} != {0, 0},
              Map.has_key?(boxes, {gx + dx, gz + dz}),
              do: boxes[{gx + dx, gz + dz}]

        {coord, Authority.derive(own, peers)}
      end

    # 中心格 {1, 1} 在 X 与 Z 上四面封闭 [40, 80) × [40, 80)
    assert domains[{1, 1}] == {{40.0, :neg_infinity, 40.0}, {80.0, :infinity, 80.0}}
    # 西南角 {0, 0} 向 -X/-Z 无限延伸，向 +X/+Z 截断于 40
    assert domains[{0, 0}] ==
             {{:neg_infinity, :neg_infinity, :neg_infinity}, {40.0, :infinity, 40.0}}

    # 东边中格 {2, 1} 向 +X 无限延伸，其余三面封闭
    assert domains[{2, 1}] == {{80.0, :neg_infinity, 40.0}, {:infinity, :infinity, 80.0}}

    # 9 区两两互斥
    coords = Map.keys(domains)

    for c1 <- coords, c2 <- coords, c1 < c2 do
      assert Authority.disjoint?(domains[c1], domains[c2])
    end

    # 覆盖全域采样（含四向极远点与全部接缝点）
    for x <- [-1000.0, 0.0, 39.9, 40.0, 79.9, 80.0, 1000.0],
        z <- [-1000.0, 0.0, 39.9, 40.0, 79.9, 80.0, 1000.0] do
      hits = Enum.count(domains, fn {_, dom} -> Authority.contains?({x, 10.0, z}, dom) end)
      assert hits == 1, "采样点 (#{x}, #{z}) 命中 #{hits} 个区，应恰为 1"
    end
  end

  test "3D 垂直分层（Y 轴相接）：同样按共享面精确切分" do
    lower = {{0.0, 0.0, 0.0}, {64.0, 32.0, 64.0}}
    upper = {{0.0, 32.0, 0.0}, {64.0, 64.0, 64.0}}

    assert Authority.shared_face(lower, upper) == {:upper, 1, 32.0}

    assert Authority.derive(lower, [upper]) ==
             {{:neg_infinity, :neg_infinity, :neg_infinity}, {:infinity, 32.0, :infinity}}

    assert Authority.derive(upper, [lower]) ==
             {{:neg_infinity, 32.0, :neg_infinity}, {:infinity, :infinity, :infinity}}
  end
end
