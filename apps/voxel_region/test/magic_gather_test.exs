defmodule VoxelRegion.MagicGatherTest do
  @moduledoc """
  只测试（Test-only）：灵炁场 S1a——目录 v5 的 `anima` 段信任边界、〈聚〉（`energy.gather`）IR v2 解码与
  `Magic.Cost.quote_structure/3` 取入段报价（原创决策 D5）。

  - **契约**：
    1. 目录 v5 在发布 `energy.gather` 时必须提供 `anima` 段（5 个正数浮点字段：`background_j_per_m3`、
       `recovery_s`、`snap_j`、`gather_radius_m`、`gather_power_w`，无未知字段）；未发布 `energy.gather` 时
       不得提供 `anima` 段（`catalog.anima == nil`）。
    2. 〈聚〉位于 `caster_action` 段（下标 61 = `0x003d`），仅 1 个 `dec` 能量槽 `energy_j` ∈ [1000, 500_000] J，
       解码为 `kind: :caster_action`、`params: %{"energy_mj" => energy_j * 1000}`。
    3. 报价：`physical_mj == 0`，取入段 `T_in = energy_j / gather_power_w` 记入步骤的 `inject_s` 位置并计入
       维护损耗 `b · T_in` 与 `windup_s`；无 `numeric_checks`，因此 `rejects == []` 不受 `formation_distance_m` 影响。
  - **层次与依赖**：纯算法与协议测试（`:t0`，`async: true`），不启动 World、数据库或网络。
  - **夹具**：基于现行正式目录 `priv/magic/22c459f0….json` 派生的只测试（Test-only）v5 目录夹具
    `test/fixtures/magic/583ae029….json`（仅增加顶层 `anima` 段、下标 61 `energy.gather` 与预设 `gather_50kj`），
    不改动正式发布目录。
  - **期望来源**：全部期望值由上述契约公式独立手算并标于断言旁，不复制产品实现。
  - **不覆盖**：World 运行期灵炁场扣取、中断结账与网络协议广播（归属后续切片）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Magic.{Catalog, Cost, Program}
  alias VoxelRegion.Magic.Program.Glyph

  # 现行正式发布目录（不含 energy.gather 与 anima 段）。
  @official_digest "22c459f0a8beb59d2396131d935736b98f4a6d0933f77152103f25e0b6b1ecdc"
  @official_path Application.app_dir(:voxel_region, "priv/magic/#{@official_digest}.json")

  # Test-only 含〈聚〉与 anima 段的 v5 目录夹具。
  @gather_digest "583ae0294b375bda33950f517be91b2f3a0f6509220bc5a7d1681aa88105f850"
  @gather_path Path.expand("fixtures/magic/#{@gather_digest}.json", __DIR__)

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
    %{
      official_raw: File.read!(@official_path),
      official_data: Jason.decode!(File.read!(@official_path)),
      gather_raw: File.read!(@gather_path),
      gather_data: Jason.decode!(File.read!(@gather_path))
    }
  end

  defp patch(bytes, at, part),
    do:
      binary_part(bytes, 0, at) <>
        part <> binary_part(bytes, at + byte_size(part), byte_size(bytes) - at - byte_size(part))

  test "含〈聚〉的 Test-only v5 夹具加载成功：digest、anima 浮点字段、下标 61 与 gather_50kj 预设正确", c do
    catalog = Catalog.load(@gather_path)

    assert Base.encode16(catalog.digest, case: :lower) == @gather_digest
    assert :crypto.hash(:sha256, c.gather_raw) == catalog.digest

    # anima 5 个字段均为正浮点（整数 JSON 经 * 1.0 规范为 float）。
    assert catalog.anima === %{
             background_j_per_m3: 2000.0,
             recovery_s: 600.0,
             snap_j: 1.0,
             gather_radius_m: 4.0,
             gather_power_w: 20_000.0
           }

    gather = catalog.symbols[61]
    assert gather.id == "energy.gather"
    assert gather.section == :caster_action
    assert gather.units == 1 and gather.precision == 0
    assert gather.numeric_checks == []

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

  test "现行正式目录照常加载且 anima == nil；用它解码〈聚〉被拒绝", _c do
    official = Catalog.load(@official_path)

    assert Base.encode16(official.digest, case: :lower) == @official_digest
    assert official.anima == nil
    assert Program.diagnose_ir(@gather_50kj, official) == {:error, {:unknown_index, 3, 61}}
    assert Program.decode_ir(@gather_50kj, official) == {:error, :invalid_program}
  end

  test "目录信任边界：缺 anima、字段非正/缺失/未知、或未发布 energy.gather 却写 anima 均抛出 ArgumentError", c do
    decode! = fn data -> Catalog.decode(Jason.encode!(data)) end

    # 1. 含 energy.gather 但缺 anima 段或非对象。
    for bad <- [
          Map.delete(c.gather_data, "anima"),
          Map.put(c.gather_data, "anima", nil),
          Map.put(c.gather_data, "anima", [])
        ] do
      assert_raise ArgumentError, ~r/magic catalog v5: anima/, fn -> decode!.(bad) end
    end

    # 2. anima 各字段缺失、为 0 或为负均拒绝。
    for key <- @anima_keys do
      assert_raise ArgumentError, ~r/magic catalog v5: anima\.#{key}/, fn ->
        decode!.(update_in(c.gather_data, ["anima"], &Map.delete(&1, key)))
      end

      assert_raise ArgumentError, ~r/magic catalog v5: anima\.#{key}/, fn ->
        decode!.(put_in(c.gather_data, ["anima", key], 0))
      end

      assert_raise ArgumentError, ~r/magic catalog v5: anima\.#{key}/, fn ->
        decode!.(put_in(c.gather_data, ["anima", key], -1))
      end
    end

    # 3. anima 含未知字段拒绝。
    assert_raise ArgumentError, ~r/magic catalog v5: anima/, fn ->
      decode!.(put_in(c.gather_data, ["anima", "unknown_field"], 1))
    end

    # 4. 不含 energy.gather（正式目录）却写了 anima 段拒绝。
    assert_raise ArgumentError, ~r/magic catalog v5: anima/, fn ->
      decode!.(Map.put(c.official_data, "anima", c.gather_data["anima"]))
    end
  end

  test "IR v2 解码〈聚〉：合法程序与边界值通过，越界、非规范 dec 及误入结构组段均拒绝", _c do
    catalog = Catalog.load(@gather_path)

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

  test "报价手算（pose == rest_pose）：50 kJ 与 500 kJ 精确匹配，远程距离无 domain 拒绝", _c do
    catalog = Catalog.load(@gather_path)

    # 50 kJ：pose == rest_pose → d = 0, adjust_s = 0.0；S·P = 1 → b = 1000 W；
    # T_in = 50_000 / 20_000 = 2.5 s；hold = 0.3 s；windup_s = 2.8 s；
    # loss = 1000 × (2.5 + 0.3) = 2800 J = 2_800_000 mJ。
    {:ok, p50} = Program.decode_ir(@gather_50kj, catalog)
    q50 = Cost.quote_structure(p50, catalog, %{@site | formation_distance_m: 100.0})

    assert q50.units == 1
    assert q50.precision == 1
    assert q50.physical_mj == 0
    assert q50.loss_mj == 2_800_000
    assert q50.total_mj == 2_800_000
    assert q50.loss_rounding_mj == 0.0
    assert_in_delta q50.windup_s, 2.8, 1.0e-12
    assert q50.rejects == []

    assert q50.steps == [
             %{
               symbol: "energy.gather",
               part_index: 0,
               adjust_s: 0.0,
               inject_s: 2.5,
               complexity: 1,
               spent_mj: 2_800_000
             }
           ]

    # staged_failure 照常生效。
    assert Cost.staged_failure(q50, 2_800_000, 16) == nil
    assert Cost.staged_failure(q50, 2_799_999, 16) == {1, 2_799_999, :energy}
    assert Cost.staged_failure(q50, 2_800_000, 0.9) == {1, 2_800_000, :omega}

    # 500 kJ：T_in = 500_000 / 20_000 = 25.0 s；windup_s = 25.3 s；loss = total = 25_300_000 mJ。
    {:ok, p500} = Program.decode_ir(@gather_500kj, catalog)
    q500 = Cost.quote_structure(p500, catalog, @site)

    assert q500.physical_mj == 0
    assert q500.loss_mj == 25_300_000
    assert q500.total_mj == 25_300_000
    assert_in_delta q500.windup_s, 25.3, 1.0e-12
    assert [%{adjust_s: adjust_s_500, inject_s: 25.0, spent_mj: 25_300_000}] = q500.steps
    assert adjust_s_500 == 0.0
    assert q500.rejects == []
  end

  test "报价手算（非零姿态）：第一关节偏移 30°（d = π/6 rad），adjust_s、inject_s、loss_mj 精确匹配", c do
    # rest_pose 第一关节为 150°；目录姿态约束 |q| ≤ 175°，因此改第一关节 −30° 到 120°（欧氏距离同为 d = π/6 rad）。
    shifted_data =
      update_in(c.gather_data, ["symbols"], fn symbols ->
        Enum.map(symbols, fn
          %{"id" => "energy.gather", "pose" => [150 | rest]} = s -> %{s | "pose" => [120 | rest]}
          s -> s
        end)
      end)

    catalog = Catalog.decode(Jason.encode!(shifted_data))
    {:ok, p50} = Program.decode_ir(@gather_50kj, catalog)
    q = Cost.quote_structure(p50, catalog, @site)

    # 手算：
    # d = π / 6 ≈ 0.5235987755982988 rad，S·P = 1 → b = 1000 W，η = 18 J·s/rad²。
    # adjust_s = d · √(18 / 1000) ≈ 0.07024814731040727 s
    # inject_s = 50_000 / 20_000 = 2.5 s
    # loss_j = 2 · d · √(18 · 1000) + 1000 · (2.5 + 0.3) ≈ 140.49629462081455 + 2800.0 = 2940.4962946208145 J
    # round(loss_j * 1000) = 2_940_496 mJ
    d = :math.pi() / 6
    expected_adjust_s = d * :math.sqrt(18 / 1000)
    expected_loss_j = 2 * d * :math.sqrt(18 * 1000) + 1000 * (2.5 + 0.3)

    assert [%{symbol: "energy.gather", adjust_s: adjust_s, inject_s: 2.5, spent_mj: spent_mj}] =
             q.steps

    assert_in_delta adjust_s, expected_adjust_s, 1.0e-12
    assert_in_delta adjust_s, 0.07024814731040727, 1.0e-12
    assert_in_delta q.windup_s, expected_adjust_s + 2.5 + 0.3, 1.0e-12
    assert q.physical_mj == 0
    assert q.loss_mj == round(expected_loss_j * 1000)
    assert q.loss_mj == 2_940_496
    assert q.total_mj == 2_940_496
    assert spent_mj == 2_940_496
    assert q.rejects == []
  end
end
