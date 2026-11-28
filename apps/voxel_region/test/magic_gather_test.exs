defmodule VoxelRegion.MagicGatherTest do
  @moduledoc """
  只测试（Test-only）：灵炁场 S1a / U-1a / U-1d——目录 v5 的 `anima` 段信任边界（含 `draw_efficiency`）、
  〈聚〉（`energy.gather`）IR v2 解码、`Magic.Cost.quote_structure/3` 取入段报价（原创决策 D5）与
  `Magic.Cost.draw/5` 蓄能石 / 灵炁独立效率分账。

  - **契约**：
    1. 目录 v5 在发布 `energy.gather` 时必须提供 `anima` 段（5 个正数浮点字段：`background_j_per_m3`、
       `recovery_s`、`snap_j`、`gather_radius_m`、`gather_power_w`，加 `0 < draw_efficiency ≤ 1`，无未知字段）；
       未发布 `energy.gather` 时不得提供 `anima` 段（`catalog.anima == nil`）。
    2. 〈聚〉位于 `caster_action` 段（下标 61 = `0x003d`），仅 1 个 `dec` 能量槽 `energy_j` ∈ [1000, 500_000] J，
       解码为 `kind: :caster_action`、`params: %{"energy_mj" => energy_j * 1000}`。
    3. 报价：`physical_mj == 0`，取入段 `T_in = energy_j / gather_power_w` 记入步骤的 `inject_s` 位置并计入
       维护损耗 `b · T_in` 与 `windup_s`；无 `numeric_checks`，因此 `rejects == []` 不受 `formation_distance_m` 影响。
    4. 取能分账：`Cost.draw/5` 支持 `:battery`（默认，`caster.draw_efficiency = 0.95`）与
       `:anima`（`anima.draw_efficiency = 0.9`），整数 mJ 分账 `taken_mj = gained_mj + loss_mj`。
  - **层次与依赖**：纯算法与协议测试（`:t0`，`async: true`），不启动 World、数据库或网络。
  - **夹具**：
    - 唯一作者源正式目录 `priv/magic/0387b4aa….json`（15 符号 + 47 预留 = 62 下标、10 预设、`caster.draw_efficiency = 0.95`、
      `anima` 6 字段、`energy.gather` 姿态 `[155, -90, -95, -45, -90, 135]`）。
    - 去 `anima` / 去下标 61 的旧风格目录（测试内从正式目录移除 `anima`、符号 61 与预设 `gather_50kj` 经 `Catalog.decode/1` 构造），
      验证不含〈聚〉的目录照常装入且 `anima == nil`、拒绝下标 61。
  - **期望来源**：全部期望值由上述契约公式独立手算并标于断言旁，不复制产品实现。
  - **不覆盖**：World 运行期灵炁场扣取、中断结账与网络协议广播（归属 `anima_world_test.exs`）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Magic.{Catalog, Cost, Program}
  alias VoxelRegion.Magic.Program.Glyph

  # 唯一作者源正式发布目录（U-1d：15 符号、10 预设、含 anima 段与 energy.gather）。
  @official_digest "0387b4aa1d25436f6bd76e1c4080f8e09b8afac83303bf2aba8b0aae03c105a3"
  @official_path Application.app_dir(:voxel_region, "priv/magic/#{@official_digest}.json")

  @gather_50kj Base.decode16!("020001003d21f4", case: :lower)
  @gather_500kj Base.decode16!("020001003d31f4", case: :lower)
  @gather_1kj Base.decode16!("020001003d03e8", case: :lower)

  @anima_keys ~w(background_j_per_m3 recovery_s snap_j gather_radius_m gather_power_w)

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  setup_all do
    official_raw = File.read!(@official_path)
    official_data = Jason.decode!(official_raw)

    # 旧风格目录（不含 anima 段、不含下标 61 与 gather_50kj 预设）。
    legacy_data =
      official_data
      |> Map.delete("anima")
      |> update_in(["symbols"], &Enum.reject(&1, fn s -> s["index"] == 61 end))
      |> update_in(["presets"], &Enum.reject(&1, fn p -> p["id"] == "gather_50kj" end))

    %{
      official_raw: official_raw,
      official_data: official_data,
      legacy_data: legacy_data
    }
  end

  defp patch(bytes, at, part),
    do:
      binary_part(bytes, 0, at) <>
        part <> binary_part(bytes, at + byte_size(part), byte_size(bytes) - at - byte_size(part))

  test "正式发布目录 v5 加载成功：digest、15 符号、10 预设、anima 6 字段与 energy.gather 姿态正确", c do
    catalog = Catalog.load(@official_path)

    assert Base.encode16(catalog.digest, case: :lower) == @official_digest
    assert :crypto.hash(:sha256, c.official_raw) == catalog.digest

    # 15 个已发布符号 + 47 个预留下标 = 62 个下标（0..61）；10 个预设。
    assert {map_size(catalog.symbols), map_size(catalog.reserved)} == {15, 47}
    assert length(catalog.presets) == 10

    # caster.draw_efficiency 供蓄能石（0.95），anima.draw_efficiency 供灵炁（0.9）。
    assert catalog.caster.draw_efficiency == 0.95

    # anima 6 个字段均为正浮点（整数 JSON 经 * 1.0 规范为 float）。
    assert catalog.anima === %{
             background_j_per_m3: 2000.0,
             recovery_s: 600.0,
             snap_j: 1.0,
             gather_radius_m: 4.0,
             gather_power_w: 20_000.0,
             draw_efficiency: 0.9
           }

    gather = catalog.symbols[61]
    assert gather.id == "energy.gather"
    assert gather.section == :caster_action
    assert gather.units == 1 and gather.precision == 0
    assert gather.numeric_checks == []

    # 姿态经 glyph_atlas.py 验证为 [155, -90, -95, -45, -90, 135]（度）。
    assert Enum.map(gather.pose, &round(&1 * 180 / :math.pi())) == [155, -90, -95, -45, -90, 135]

    assert [
             %{
               name: "energy_j",
               key: "energy_mj",
               class: :dec,
               min: 1000,
               max: 500_000,
               scale: 1000
             }
           ] = gather.params

    preset = Enum.find(catalog.presets, &(&1.id == "gather_50kj"))
    assert preset == %{id: "gather_50kj", name: "聚气 50 kJ", program: @gather_50kj}
  end

  test "去 anima / 去下标 61 的旧风格目录照常加载且 anima == nil；用它解码〈聚〉被拒绝", c do
    legacy = Catalog.decode(Jason.encode!(c.legacy_data))

    assert {map_size(legacy.symbols), map_size(legacy.reserved)} == {14, 47}
    assert length(legacy.presets) == 9
    assert legacy.anima == nil
    assert Program.diagnose_ir(@gather_50kj, legacy) == {:error, {:unknown_index, 3, 61}}
    assert Program.decode_ir(@gather_50kj, legacy) == {:error, :invalid_program}
  end

  test "目录信任边界：缺 anima、字段非正/缺失/未知、或未发布 energy.gather 却写 anima 均抛出 ArgumentError", c do
    decode! = fn data -> Catalog.decode(Jason.encode!(data)) end

    # 1. 含 energy.gather 但缺 anima 段或非对象。
    for bad <- [
          Map.delete(c.official_data, "anima"),
          Map.put(c.official_data, "anima", nil),
          Map.put(c.official_data, "anima", [])
        ] do
      assert_raise ArgumentError, ~r/magic catalog v5: anima/, fn -> decode!.(bad) end
    end

    # 2. anima 各字段缺失、为 0 或为负均拒绝。
    for key <- @anima_keys do
      assert_raise ArgumentError, ~r/magic catalog v5: anima\.#{key}/, fn ->
        decode!.(update_in(c.official_data, ["anima"], &Map.delete(&1, key)))
      end

      assert_raise ArgumentError, ~r/magic catalog v5: anima\.#{key}/, fn ->
        decode!.(put_in(c.official_data, ["anima", key], 0))
      end

      assert_raise ArgumentError, ~r/magic catalog v5: anima\.#{key}/, fn ->
        decode!.(put_in(c.official_data, ["anima", key], -1))
      end
    end

    # 2b. anima.draw_efficiency 缺失、≤ 0 或 > 1 均拒绝；取整数 1 合法并规范为 float 1.0。
    for bad <- [
          update_in(c.official_data, ["anima"], &Map.delete(&1, "draw_efficiency")),
          put_in(c.official_data, ["anima", "draw_efficiency"], 0),
          put_in(c.official_data, ["anima", "draw_efficiency"], -0.1),
          put_in(c.official_data, ["anima", "draw_efficiency"], 1.1)
        ] do
      assert_raise ArgumentError, ~r/magic catalog v5: anima\.draw_efficiency/, fn ->
        decode!.(bad)
      end
    end

    assert decode!.(put_in(c.official_data, ["anima", "draw_efficiency"], 1)).anima.draw_efficiency ===
             1.0

    # 3. anima 含未知字段拒绝。
    assert_raise ArgumentError, ~r/magic catalog v5: anima/, fn ->
      decode!.(put_in(c.official_data, ["anima", "unknown_field"], 1))
    end

    # 4. 不含 energy.gather（旧风格目录）却写了 anima 段拒绝。
    assert_raise ArgumentError, ~r/magic catalog v5: anima/, fn ->
      decode!.(Map.put(c.legacy_data, "anima", c.official_data["anima"]))
    end
  end

  test "IR v2 解码〈聚〉：合法程序与边界值通过，越界、非规范 dec 及误入结构组段均拒绝", _c do
    catalog = Catalog.load(@official_path)

    # 合法 50 kJ（dec: e=2, m=500 → 50_000 J = 50_000_000 mJ）与边界 1 kJ / 500 kJ。
    assert Program.decode_ir(@gather_50kj, catalog) ==
             {:ok,
              %Program{
                kind: :caster_action,
                bytes: @gather_50kj,
                action: %Glyph{
                  index: 61,
                  id: "energy.gather",
                  params: %{"energy_mj" => 50_000_000}
                }
              }}

    assert {:ok, %Program{action: %Glyph{params: %{"energy_mj" => 1_000_000}}}} =
             Program.decode_ir(@gather_1kj, catalog)

    assert {:ok, %Program{action: %Glyph{params: %{"energy_mj" => 500_000_000}}}} =
             Program.decode_ir(@gather_500kj, catalog)

    # 反例：999 J 越下界（0x03e7）、501_000 J（0x31f5）与 600_000 J（0x3258）越上界、非规范 dec（e=1, m=100 → 0x1064）。
    under = Base.decode16!("020001003d03e7", case: :lower)
    over_501k = Base.decode16!("020001003d31f5", case: :lower)
    over_600k = Base.decode16!("020001003d3258", case: :lower)
    noncanonical = Base.decode16!("020001003d1064", case: :lower)

    # 把下标 61 放进结构组能段（灯的偏移 24 是能段〈蓄〉下标 0x001b，两者的槽同为 2 B dec）。
    lamp_bytes = Enum.find(catalog.presets, &(&1.id == "lamp")).program
    in_structure = patch(lamp_bytes, 24, <<61::16>>)

    cases = [
      {under, {:out_of_range, 5, "energy_j", 999}},
      {over_501k, {:out_of_range, 5, "energy_j", 501_000}},
      {over_600k, {:out_of_range, 5, "energy_j", 600_000}},
      {noncanonical, {:noncanonical_dec, 5, "energy_j"}},
      {in_structure, {:section, 24, "energy.gather", :energy}}
    ]

    for {bytes, reason} <- cases do
      assert Program.diagnose_ir(bytes, catalog) == {:error, reason}
      assert Program.decode_ir(bytes, catalog) == {:error, :invalid_program}
    end
  end

  test "正式目录姿态 [155, -90, -95, -45, -90, 135] 手算报价：50 kJ 与 500 kJ 精确匹配，远程距离无 domain 拒绝",
       _c do
    catalog = Catalog.load(@official_path)

    # 独立手算：
    # rest_pose = [150, -120, -120, 30, 120, 120]°；gather_pose = [155, -90, -95, -45, -90, 135]°
    # Δq = [5, 30, 25, -75, -210, 15]° → ΣΔq² = 25 + 900 + 625 + 5625 + 44100 + 225 = 51_500 deg²
    # d = √51_500 × π / 180 ≈ 3.960782383988172 rad；S·P = 1 → b = 1000 W，η = 18 J·s/rad²。
    # adjust_s = d · √(18 / 1000) ≈ 0.5313947119555966 s
    # adjust_loss_j = 2 · d · √(18 · 1000) ≈ 1062.7894239111932 J
    # 50 kJ：inject_s = 50_000 / 20_000 = 2.5 s，hold = 0.3 s → windup_s ≈ 3.3313947119555966 s
    #        loss_j = 1062.7894239111932 + 1000 × (2.5 + 0.3) = 3862.7894239111932 J → round = 3_862_789 mJ
    d = :math.sqrt(51_500) * :math.pi() / 180
    expected_adjust_s = d * :math.sqrt(18 / 1000)
    expected_adjust_loss_j = 2 * d * :math.sqrt(18 * 1000)

    {:ok, p50} = Program.decode_ir(@gather_50kj, catalog)
    q50 = Cost.quote_structure(p50, catalog, %{@site | formation_distance_m: 100.0})

    assert q50.units == 1
    assert q50.precision == 1
    assert q50.physical_mj == 0
    assert q50.loss_mj == round((expected_adjust_loss_j + 2800.0) * 1000)
    assert q50.loss_mj == 3_862_789
    assert q50.total_mj == 3_862_789
    assert_in_delta q50.windup_s, expected_adjust_s + 2.5 + 0.3, 1.0e-12
    assert q50.rejects == []

    assert [
             %{
               symbol: "energy.gather",
               part_index: 0,
               adjust_s: adjust_s_50,
               inject_s: 2.5,
               complexity: 1,
               spent_mj: 3_862_789
             }
           ] = q50.steps

    assert_in_delta adjust_s_50, expected_adjust_s, 1.0e-12

    # staged_failure 照常生效。
    assert Cost.staged_failure(q50, 3_862_789, 16) == nil
    assert Cost.staged_failure(q50, 3_862_788, 16) == {1, 3_862_788, :energy}
    assert Cost.staged_failure(q50, 3_862_789, 0.9) == {1, 3_862_789, :omega}

    # 500 kJ：inject_s = 500_000 / 20_000 = 25.0 s；windup_s = adjust_s + 25.3 s；
    # loss_j = 1062.7894239111932 + 25_300.0 = 26_362.789423911193 J → round = 26_362_789 mJ。
    {:ok, p500} = Program.decode_ir(@gather_500kj, catalog)
    q500 = Cost.quote_structure(p500, catalog, @site)

    assert q500.physical_mj == 0
    assert q500.loss_mj == 26_362_789
    assert q500.total_mj == 26_362_789
    assert_in_delta q500.windup_s, expected_adjust_s + 25.0 + 0.3, 1.0e-12
    assert [%{adjust_s: adjust_s_500, inject_s: 25.0, spent_mj: 26_362_789}] = q500.steps
    assert_in_delta adjust_s_500, expected_adjust_s, 1.0e-12
    assert q500.rejects == []
  end

  test "报价手算（pose == rest_pose 与第一关节偏移 30°）：零姿态与简单角距分别精确匹配", c do
    with_pose = fn pose ->
      c.official_data
      |> update_in(["symbols"], fn symbols ->
        Enum.map(symbols, fn
          %{"id" => "energy.gather"} = s -> %{s | "pose" => pose}
          s -> s
        end)
      end)
      |> Jason.encode!()
      |> Catalog.decode()
    end

    # 1. pose == rest_pose → d = 0, adjust_s = 0.0, loss_mj = 2_800_000, windup_s = 2.8。
    rest_pose = c.official_data["construction"]["rest_pose"]
    zero_catalog = with_pose.(rest_pose)
    {:ok, p50} = Program.decode_ir(@gather_50kj, zero_catalog)
    q_zero = Cost.quote_structure(p50, zero_catalog, @site)

    assert q_zero.loss_mj == 2_800_000
    assert q_zero.loss_rounding_mj == 0.0
    assert_in_delta q_zero.windup_s, 2.8, 1.0e-12
    assert [%{adjust_s: +0.0, inject_s: 2.5, spent_mj: 2_800_000}] = q_zero.steps

    # 2. 第一关节偏移 −30°（d = π / 6 rad）：
    # adjust_s = (π/6)·√(18/1000) ≈ 0.07024814731040727 s；loss_mj = round((2·d·√18000 + 2800) × 1000) = 2_940_496。
    [150 | rest] = rest_pose
    shifted_catalog = with_pose.([120 | rest])
    {:ok, p50_shifted} = Program.decode_ir(@gather_50kj, shifted_catalog)
    q = Cost.quote_structure(p50_shifted, shifted_catalog, @site)

    d = :math.pi() / 6
    expected_adjust_s = d * :math.sqrt(18 / 1000)
    expected_loss_j = 2 * d * :math.sqrt(18 * 1000) + 1000 * (2.5 + 0.3)

    assert [%{symbol: "energy.gather", adjust_s: adjust_s, inject_s: 2.5, spent_mj: 2_940_496}] =
             q.steps

    assert_in_delta adjust_s, expected_adjust_s, 1.0e-12
    assert_in_delta q.windup_s, expected_adjust_s + 2.5 + 0.3, 1.0e-12
    assert q.loss_mj == round(expected_loss_j * 1000)
    assert q.loss_mj == 2_940_496
    assert q.total_mj == 2_940_496
  end

  test "Cost.draw/5 独立效率分账：:battery 用 caster 0.95（4 参默认），:anima 用 anima 0.9", _c do
    catalog = Catalog.load(@official_path)

    # 100 kJ（100_000_000 mJ），库存充裕，余额 0：
    # :battery（0.95）→ 得 95 kJ、损 5 kJ；4 参默认同 :battery。
    assert Cost.draw(100_000_000, 10_000_000_000, 0, catalog, :battery) == %{
             taken_mj: 100_000_000,
             gained_mj: 95_000_000,
             loss_mj: 5_000_000
           }

    assert Cost.draw(100_000_000, 10_000_000_000, 0, catalog) == %{
             taken_mj: 100_000_000,
             gained_mj: 95_000_000,
             loss_mj: 5_000_000
           }

    # :anima（0.9）→ 得 90 kJ、损 10 kJ。
    assert Cost.draw(100_000_000, 10_000_000_000, 0, catalog, :anima) == %{
             taken_mj: 100_000_000,
             gained_mj: 90_000_000,
             loss_mj: 10_000_000
           }

    # 可用量截断（2 kJ 可用、请求 5 kJ）：同样按来源分别取效率。
    assert Cost.draw(5_000_000, 2_000_000, 0, catalog, :anima) == %{
             taken_mj: 2_000_000,
             gained_mj: 1_800_000,
             loss_mj: 200_000
           }

    assert Cost.draw(5_000_000, 2_000_000, 0, catalog, :battery) == %{
             taken_mj: 2_000_000,
             gained_mj: 1_900_000,
             loss_mj: 100_000
           }
  end
end
