defmodule VoxelRegion.MagicStructureWireSamplesTest do
  @moduledoc """
  只测试：结构记录 v2 与状态增量的字段样本 `fixtures/magic/structure-v2-samples.json` 与当前实现不漂移（魔法 v2 切片 4a，
  决策稿 `docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md` §3、§9、§13 C4-1–C4-3）。

  - 契约：样本里每条记录的动态字段（装载、相干、状态、失效段、温度、发光）都等于对同一结构调用 `Structure.wire/1`
    的结果；结构由冻结程序 `fixtures/magic/ir-v2-samples.json` 经真实 `Program.decode_ir/2`、`Cost.quote_structure/3`、
    `Structure.new/4`（终止样本再经 `Structure.step/4`、`Structure.respond/3`）产生，都是玩家施放能产生的结构。
  - 静态与运动字段由 World 的真实结构记录生产者给出（切片 4c）：`World.Structures.body/6` 从解码后的结构组与发射求物理体，
    `World.Structures.launch/4` 把 `Semblance.trace/8` 在一个测试世界（y < 1 m 的宏格为实占用地面）里的求交结果换成运动字段，
    `World.Structures.record/3` 拼出完整记录；`:flying` 状态位与 live 编号（`Codec.structure_end_live/1`）按样本场景给出。
    样本字节在 4a 冻结：生产者换成 World 的实现后逐字段不变，证明生产者与 golden 一致。
  - 生成：本文件的 `document/1` 是样本文件的唯一生成器；实现或目录有意改变时设置 `WRITE_STRUCTURE_WIRE_SAMPLES=1`
    运行本测试重写文件，再核对 diff，然后重跑 `apps/mmo_contracts/test/fixtures/gen_wire_v2_samples.py` 生成线字节。
    默认只比较、不写。浮点照原值写入（JSON 最短往返表示），线字节因此可逐位复现。
  - 能量爆发（Hello 49，决策稿 `docs/10-active/magic/2026-11-29-burst-event-hello49.md`）：每条终止样本（live 2–6）的
    释放能量取该样本终止事件 `{:terminated, _, %{released_mj: _}}`（`Structure.step/4` 或 `respond/3` 的产出），爆发字段由
    World 的同一生产者 `World.Bursts.structure_release/5` 给出（中心 = 终态 rest，温度 = 终态端口温度，t0 = 样本时间线上
    第 k 拍的提交时刻 t0 + k × 0.5 s）；未到门槛的记为 null。
  - 不在这里证明：字段的数值正确性（`magic_structure_test.exs` 按设计附录对拍）、字节布局（mmo_contracts 的
    `magic_wire_test.exs` 用独立生成器的字节对拍）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Semblance, Structure}
  alias VoxelRegion.World.{Bursts, Structures}

  @digest "0387b4aa1d25436f6bd76e1c4080f8e09b8afac83303bf2aba8b0aae03c105a3"
  @catalog_path Application.app_dir(:voxel_region, "priv/magic/#{@digest}.json")
  @ir_samples Path.expand("fixtures/magic/ir-v2-samples.json", __DIR__)
  @path Path.expand("fixtures/magic/structure-v2-samples.json", __DIR__)

  # 与 `magic_quote_samples_test.exs` 相同的施放处读数（环境 293.15 K，形成距离 3 m，A.7 示意热环境）。
  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }
  @caster 1001
  @t0_us 1_700_000_000_000_000
  # 施法者手边（〈握〉形成位置）与〈附〉目标面上的块中心（地面顶面 y = 1 m 上方半边长 0.15 m）。
  @hand {0.5, 2.5, 1.0}
  @face {2.5, 1.15, 4.5}
  @floor_y 1.0

  setup_all do
    catalog = Catalog.load(@catalog_path)
    ir = Jason.decode!(File.read!(@ir_samples))
    bytes = Map.new(ir["samples"], &{&1["id"], Base.decode16!(&1["program_hex"], case: :lower)})
    %{catalog: catalog, bytes: bytes}
  end

  # 空闲环境读数：所在格 293.15 K、无净热、无供能、无邻居与干预场。
  defp inputs(overrides \\ []) do
    Map.merge(
      %{
        net_heat_j: 0,
        feed_w: 0,
        temperature_k: @site.ambient_k,
        cell_heat_capacity_j_per_k: 1200.0,
        embedded: false,
        neighbors: [],
        fields: [],
        release_doses: [],
        contact: false
      },
      Map.new(overrides)
    )
  end

  defp born(c, preset, sid) do
    {:ok, %Program{kind: :structure, groups: [group]} = program} =
      Program.decode_ir(c.bytes[preset], c.catalog)

    quote = Cost.quote_structure(program, c.catalog, @site)
    {Structure.new(sid, group, quote, 0), group, quote}
  end

  # 逐拍步进到 `stop?.(结构, outputs)` 成立，返回 {拍号, {结构, outputs}}；400 拍内必须停下。
  defp run_until(s, c, inputs, stop?) do
    Enum.reduce_while(1..400, s, fn tick, s ->
      {s, out} = Structure.step(s, inputs, tick, c.catalog)
      if stop?.(s, out), do: {:halt, {tick, {s, out}}}, else: {:cont, s}
    end)
    |> tap(fn result -> assert is_tuple(result), "400 拍内未出现目标事件" end)
  end

  defp terminated?(s, _out), do: s.status != :running

  defp glyph(glyphs, id), do: Enum.find(glyphs, &(&1.id == id))

  # 运动字段：静止结构停在形成位置；带〈投〉的结构自手边沿 +Z 抛出，在测试世界里求落点（弹道与 World 同一函数）。
  # 预测长度取报价推导的预计飞行时长（`Structures.flight_horizon_s/4`，切片 5b）；施法者站在地面 y = 1 m 上，脚下支撑格
  # 底面 y = 0，下降高度 D = 2.5 m。
  defp launch(_group, _half, _massless, {:at, point}, _catalog),
    do: Structures.launch({:free, point}, point, {0.0, 0.0, 0.0}, true)

  defp launch(group, half, massless, {:thrown, quote}, _catalog) do
    velocity = {0.0, 0.0, glyph(group.motion, "act.throw").params["speed_mmps"] / 1000}

    horizon =
      Structures.flight_horizon_s(quote, velocity, massless, elem(@hand, 1) - (@floor_y - 1))

    {trace, nil} =
      Semblance.trace(@hand, @hand, velocity, half, horizon, nil, &ground_cast/4, massless)

    assert {:hit, _, _, %{granularity: 0}} = trace
    Structures.launch(trace, @hand, velocity, massless)
  end

  # 测试世界：y < 1 m 的宏格都是实占用地面，其余是空气。返回弦段首个进入的实占用微格（1/8 m）。
  defp ground_cast({ax, ay, az}, {dx, dy, dz}, length, state) do
    if ay >= @floor_y and dy < 0 and ay + dy * length < @floor_y do
      s = (ay - @floor_y) / -dy
      micro = {floor((ax + dx * s) * 8), 7, floor((az + dz * s) * 8)}

      {{%{micro: micro, granularity: 0, owner: {0, 0}, incarnation: 0, material: 11}, micro},
       state}
    else
      {nil, state}
    end
  end

  # 一条完整记录：World 的生产者（物理体 + `Structure.wire/1` 的动态字段 + 样本场景给出的状态位与 live）。
  defp record(c, group, live, place, wire, world_status \\ []) do
    # 物理体的半尺寸与无质量位只取决于程序；先以静止发射求一次，再按样本场景的发射求真实物理体。
    probe =
      Structures.body(
        group,
        c.catalog,
        %{cid: @caster, controller: :player},
        launch(group, nil, true, {:at, @hand}, c.catalog),
        @t0_us,
        nil
      )

    place = if match?({:thrown, _}, place), do: place, else: {:at, place}

    body =
      Structures.body(
        group,
        c.catalog,
        %{cid: @caster, controller: :player},
        launch(group, probe.half, probe.massless, place, c.catalog),
        @t0_us,
        nil
      )

    Structures.record(body, %{wire | status: wire.status ++ world_status}, live)
  end

  # 样本：{名字, 结构 id, 预设, 说明, 拍号, 事件, 记录}。
  defp records(c) do
    # 灯：出生记录（未步进），无质量、静止在手边。
    {lamp, lamp_group, lamp_quote} = born(c, "lamp", {101, 0})
    lamp_born = record(c, lamp_group, 1, @hand, Structure.wire({lamp, lamp_quote}))

    # 火球：出生记录，飞行中（World 补 :flying），落点是测试世界地面上的命中点。
    {fireball, fireball_group, fireball_quote} = born(c, "fireball", {102, 0})

    fireball_flight =
      record(
        c,
        fireball_group,
        1,
        {:thrown, fireball_quote},
        Structure.wire({fireball, fireball_quote}),
        [:flying]
      )

    # 火球接触：第 1 拍带接触步进，〈遇〉→〈散〉触发，respond 主动终止 → live 2，快照取同拍步进结果。
    {hit, hit_group, hit_quote} = born(c, "fireball", {103, 0})
    {hit_stepped, hit_out} = Structure.step(hit, inputs(contact: true), 1, c.catalog)
    assert [%{outcome: :met, responses: [%{id: "resp.release"} = release]}] = hit_out.triggered
    {hit_ended, hit_release} = Structure.respond(hit_stepped, release, c.catalog)
    assert hit_ended.status == {:terminated, :released}

    fireball_contact =
      record(
        c,
        hit_group,
        Codec.structure_end_live(:contact),
        {:thrown, hit_quote},
        Structure.wire({hit_stepped, hit_out})
      )

    # 灯断供衰竭（附录 A.3：约 132 s）→ live 3。
    {spent, spent_group, _} = born(c, "lamp", {104, 0})
    {spent_tick, spent_result} = run_until(spent, c, inputs(), &terminated?/2)
    assert elem(spent_result, 0).status == {:terminated, :exhausted}

    lamp_exhausted =
      record(
        c,
        spent_group,
        Codec.structure_end_live(:exhausted),
        @hand,
        Structure.wire(spent_result)
      )

    # 灯举在 800 K 的火场格里：env 抬高、欠账累积，相干跌破 0.3 且 x ≥ 0.8·x* → 过载崩解，live 4。
    {hot, hot_group, _} = born(c, "lamp", {105, 0})

    {hot_tick, hot_result} =
      run_until(hot, c, inputs(temperature_k: 800.0), &terminated?/2)

    assert elem(hot_result, 0).status == {:terminated, :collapsed}

    lamp_collapsed =
      record(
        c,
        hot_group,
        Codec.structure_end_live(:collapsed),
        @hand,
        Structure.wire(hot_result)
      )

    # 灯在驱散脉冲中心（d = 0，附录 A.4）：第 1 拍驱散 → live 5。场取发出者的拍首状态。
    {pulse, _, _} = born(c, "dispel_pulse", {99, 0})
    field = Structure.disruption_field(pulse, 0.0, 1, c.catalog)
    {dispelled, dispelled_group, _} = born(c, "lamp", {106, 0})
    dispelled_result = Structure.step(dispelled, inputs(fields: [field]), 1, c.catalog)
    assert elem(dispelled_result, 0).status == {:terminated, :dispelled}

    lamp_dispelled =
      record(
        c,
        dispelled_group,
        Codec.structure_end_live(:dispelled),
        @hand,
        Structure.wire(dispelled_result)
      )

    # 定时火种：〈时〉30 s 到期 → 〈散〉，非接触读数触发 → live 6；快照取同拍步进结果。
    {ember, ember_group, _} = born(c, "timed_ember", {107, 0})

    {ember_tick, {ember_stepped, ember_out} = ember_result} =
      run_until(ember, c, inputs(), fn _s, out -> out.triggered != [] end)

    assert [%{outcome: :met, responses: [%{id: "resp.release"} = release]}] = ember_out.triggered

    assert {%{status: {:terminated, :released}}, ember_release} =
             Structure.respond(ember_stepped, release, c.catalog)

    ember_released =
      record(
        c,
        ember_group,
        Codec.structure_end_live(:released),
        @face,
        Structure.wire(ember_result)
      )

    # 各终止样本的释放能量：取该样本终止事件（`Structure` 的产出），与 World 记录 `voxel_structure_end released_mj` 同一来源。
    released =
      for {name, out} <- [
            {"fireball_contact", hit_release},
            {"lamp_exhausted", elem(spent_result, 1)},
            {"lamp_collapsed", elem(hot_result, 1)},
            {"lamp_dispelled", elem(dispelled_result, 1)},
            {"timed_ember_released", ember_release}
          ],
          into: %{} do
        assert [mj] = for({:terminated, _, %{released_mj: mj}} <- out.events, do: mj), name
        {name, mj}
      end

    samples = [
      {"deleted", {100, 0}, nil, "无事件删除（live 0）：id 之外全 0", 0, nil, nil},
      {"lamp_born", {101, 0}, "lamp", "灯刚出生（未步进）：无质量、静止在手边，发光取〈辉〉标称 100 W", 0, nil, lamp_born},
      {"fireball_flight", {102, 0}, "fireball", "火球刚出生、飞行中（World 补 flying 位）：有质量弹道，落点为测试地面命中点", 0,
       nil, fireball_flight},
      {"fireball_contact", {103, 0}, "fireball", "火球第 1 拍接触：〈遇〉→〈散〉触发，live 2 终态快照（同拍步进结果）", 1,
       "contact", fireball_contact},
      {"lamp_exhausted", {104, 0}, "lamp", "灯无供能逐拍出账至 E_op < E_min：断供衰竭 live 3", spent_tick,
       "exhausted", lamp_exhausted},
      {"lamp_collapsed", {105, 0}, "lamp", "灯举在 800 K 火场格：相干跌破 0.3 且 x ≥ 0.8·x*，过载崩解 live 4",
       hot_tick, "collapsed", lamp_collapsed},
      {"lamp_dispelled", {106, 0}, "lamp", "灯在驱散脉冲中心（d = 0）：第 1 拍驱散 live 5", 1, "dispelled",
       lamp_dispelled},
      {"timed_ember_released", {107, 0}, "timed_ember", "定时火种（〈附〉块）：〈时〉30 s 到期 → 〈散〉，live 6",
       ember_tick, "released", ember_released}
    ]

    {samples, released}
  end

  # 能量爆发样本（Hello 49）：每条终止样本一项，爆发字段由 World 的生产者 `Bursts.structure_release/5` 给出，未到门槛为 nil。
  # t0 取样本时间线上终止那一拍的提交时刻（出生 t0 + 拍号 × 0.5 s）。
  defp bursts({samples, released}) do
    for {name, sid, _preset, _design, tick, event, record} <- samples, event != nil do
      mj = Map.fetch!(released, name)
      t0_us = @t0_us + tick * Structure.tick_ms() * 1000

      burst =
        case Bursts.structure_release(sid, record.rest, mj, record.temperature_k, t0_us) do
          empty when empty == %{} -> nil
          %{{:structure, ^sid} => b} -> b
        end

      {name, sid, mj, burst}
    end
  end

  # 状态增量样本：同一结构相邻两拍的装载分箱 ⌊x·32⌋ 改变的第一拍（决策稿 §3.3 的发送条件之一）。
  defp states(c) do
    for {preset, sid} <- [{"lamp", {101, 0}}, {"timed_ember", {107, 0}}] do
      {s, _, quote} = born(c, preset, sid)

      {tick, {_, out} = result} =
        Enum.reduce_while(1..400, {s, floor(quote.x0 * 32)}, fn tick, {s, bin} ->
          {s, out} = Structure.step(s, inputs(), tick, c.catalog)
          next = floor(out.metrics.load * 32)
          if next != bin, do: {:halt, {tick, {s, out}}}, else: {:cont, {s, next}}
        end)

      assert out.events == []
      {preset, sid, tick, Structure.wire(result)}
    end
  end

  defp document(c) do
    records = records(c)

    %{
      "source" =>
        "ex_mmo_cluster docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md §3；" <>
          "由 Program.decode_ir/2、Cost.quote_structure/3、Structure.new/4、step/4、respond/3、wire/1 算出",
      "catalog_digest" => @digest,
      "ir_samples" => "ir-v2-samples.json（程序字节的唯一来源）",
      "generator" =>
        "apps/voxel_region/test/magic_structure_wire_samples_test.exs；重新生成（仅 Linux）：cd apps/voxel_region && " <>
          "WRITE_STRUCTURE_WIRE_SAMPLES=1 mix test --no-start test/magic_structure_wire_samples_test.exs；" <>
          "之后重跑 apps/mmo_contracts/test/fixtures/gen_wire_v2_samples.py 生成线字节",
      "site" => @site,
      "note" =>
        "fields 是结构记录 v2 的字段值（MmoContracts.Voxel.Codec.encode_structures/1 的输入形状）：" <>
          "coupling、status 为位名列表（按线上位序），anchor_ref 为 12 B 的十六进制，坐标与速度为 [x, y, z]；" <>
          "浮点为原值。state 是状态增量对应结构在该拍的动态字段（温度、发光未量化；量化在线字节生成器与 codec 各自实现）。",
      "records" =>
        for {name, {seq, n}, preset, design, tick, event, fields} <- elem(records, 0) do
          %{
            "id" => name,
            "sid" => [seq, n],
            "preset" => preset,
            "design" => design,
            "tick" => tick,
            "event" => event,
            "fields" => fields && json(fields)
          }
        end,
      "states" =>
        for {preset, {seq, n}, tick, wire} <- states(c) do
          %{"sid" => [seq, n], "preset" => preset, "tick" => tick, "state" => json(wire)}
        end,
      "burst_threshold_mj" => Bursts.threshold_mj(),
      "bursts" =>
        for {name, {seq, n}, mj, burst} <- bursts(records) do
          %{
            "id" => name,
            "source" => "structure",
            "ref" => [seq, n],
            "released_mj" => mj,
            "fields" => burst && json(burst)
          }
        end
    }
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp json(%{} = map), do: Map.new(map, fn {k, v} -> {Atom.to_string(k), json(v)} end)
  defp json(tuple) when is_tuple(tuple), do: Tuple.to_list(tuple)
  defp json(list) when is_list(list), do: Enum.map(list, &json/1)
  defp json(<<_::96>> = ref), do: Base.encode16(ref, case: :lower)
  defp json(atom) when is_atom(atom) and atom not in [true, false, nil], do: Atom.to_string(atom)
  defp json(other), do: other

  test "structure-v2-samples.json 与当前实现逐字段一致；样本覆盖 live 0–6 与两条状态增量", c do
    expected = document(c)

    if System.get_env("WRITE_STRUCTURE_WIRE_SAMPLES") == "1" do
      File.write!(
        @path,
        Jason.encode_to_iodata!(expected, pretty: true)
        |> IO.iodata_to_binary()
        |> Kernel.<>("\n")
      )
    end

    file = Jason.decode!(File.read!(@path))

    assert Enum.map(file["records"], &(&1["fields"] && &1["fields"]["live"])) ==
             [nil, 1, 1, 2, 3, 4, 5, 6]

    assert length(file["states"]) == 2

    # 爆发样本至少一热一冷（温度 > 0 与 = 0），且至少一条终止未到门槛（客户端不播爆炸的一侧）。
    emitted = for %{"fields" => f} <- file["bursts"], f != nil, do: f
    assert Enum.any?(emitted, &(&1["temperature_k"] > 0)) and Enum.any?(emitted, &(&1["temperature_k"] == 0))
    assert Enum.any?(file["bursts"], &(&1["fields"] == nil))

    for key <- (Map.keys(expected) ++ Map.keys(file)) |> Enum.uniq(),
        do:
          assert(
            file[key] == expected[key],
            "字段 #{key} 与实现不一致；如属有意改变，按 generator 重新生成"
          )
  end
end
