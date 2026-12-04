defmodule VoxelRegion.Magic.Catalog do
  @moduledoc """
  全局系统功能（魔法）：魔法目录 v5——施法者常数、上限、构造与运行期参数、配额与符号清单的唯一服务端读取入口。

  schema 见 `docs/10-active/magic/2026-11-19-catalog-v5-schema.md`（符号组合魔法 v2，切片 0a）。
  唯一作者源是本仓 `apps/voxel_region/priv/magic/<sha256>.json`（不可变、按内容寻址，切片 3 决策 P9）：
  Voxim 按 sha256 校验后拷入 `Content/Voxel/Magic/Published/`，部署照旧拷成 `catalogs/magic-catalog.json`，
  World 启动时读取（`:magic_catalog_path`），digest = 文件字节 sha256，与属性目录同法（`VoxelRegion.Damage.load/1`）。
  部署文件是信任边界：结构在这里校验一次，之后 `Program`、`Signature`、`Cost` 与 World 直接消费。

  解码为 `%VoxelRegion.Magic.Catalog{}`：符号表按 u16 下标索引（`Catalog.Symbol` / `Catalog.Slot`）、预留下标表
  （`reserved`，设计 v2.4 K3：未开放阶段的下标只占位，解码层按未知下标拒绝）、计数上限、`backup_modes`、配额、
  运行期常数、可选的灵炁场段（`anima`，仅在符号表发布 `energy.gather` 时必填且须含 5 个正浮点常数与
  `draw_efficiency ∈ (0, 1]`，未发布时不得提供）
  与预设字节；任何不符都抛出带字段路径的 `ArgumentError`。
  预设逐个经 `Program.diagnose_ir/2` 解码，保证发布的预设都是合法程序。

  版本 4（v1 JSON 程序的旧目录）已随切片 3 删除（决策稿 `2026-11-19-slice3-protocol.md` §6）：部署 v4 文件时
  World 启动即显式失败，升级须同时替换 `magic-catalog.json`（决策稿 §5.2）。
  """

  alias VoxelRegion.Magic.Program

  defmodule Slot do
    @moduledoc """
    目录 v5 的一个参数槽（设计 §11.4.2）。字节宽度由量化类决定，取值约束全部来自目录。

    - `key`：解码后程序参数表里的键。能量槽换算为整数 mJ，键名随之由 `_j` 改为 `_mj`；其余与 `name` 相同。
    - `scale`：槽单位 → 内部单位的整数倍数（能量 1000，其余 1）。
    - `min` / `max`：以槽单位计的闭区间；为 `nil` 时由符号的 `ranges_by_param` 给出。
    - `enum`：`enum8` 的 `%{编号 => 名称}`；`bits`：`mask8` 的 `%{位 => 名称}`；都只含已发布项。
    """
    @enforce_keys [:name, :key, :class]
    defstruct [
      :name,
      :key,
      :class,
      :unit,
      :min,
      :max,
      scale: 1,
      enum: %{},
      bits: %{},
      zero_means_absent: false,
      refs_enabled: false
    ]
  end

  defmodule Symbol do
    @moduledoc """
    目录 v5 的一个已发布符号：下标、id、所属段、参数槽（顺序即字节顺序）与类型签名数据（设计 §3.2、§11.4.5）。

    签名字段只由 `Magic.Signature` 解释；`numeric_checks`、计价（`units`、`precision` 及其 `*_by_param`）与
    `pose`（弧度）由 Cost 消费。`*_by_param` 的形状为 `%{槽名 => %{取值键 => 值}}`，取值键规则见 schema 文档 §5。
    `refs` 为 `[%{param: 槽名, kind: :group | :rule}]`（位置约束目前只有“严格在前”）。
    `property_class`：质段耦合写入的性质类别（设计 v2.9 §4.5 Q21(a)），`nil` 表示不写入性质类；同组写入两类以上
    时由 Cost 按“从零定义”计价。
    `reading_source`：读数段符号读的是外部信号（`:external`，外人可伪造）还是结构自身（`:self`）（设计 v2.10 E2，
    §4.2、§11.4.5）；只有读数段符号有，其余为 `nil`。Cost 据此数 `entries_spoof`。
    """
    @enforce_keys [:index, :id, :section, :phase, :params]
    defstruct [
      :index,
      :id,
      :section,
      :phase,
      :params,
      :max_per_group,
      :max_per_rule,
      :units,
      :precision,
      :pose,
      :property_class,
      :reading_source,
      in_program: true,
      ranges_by_param: %{},
      provides: [],
      provides_by_param: %{},
      requires_all: [],
      requires_any: [],
      requires_by_param: %{},
      excludes: [],
      unique_by: [],
      refs: [],
      numeric_checks: [],
      units_by_param: %{},
      precision_by_param: %{}
    ]
  end

  defmodule SignalDef do
    @moduledoc """
    目录 v6 的可读信号定义（统一端口接口，供 `cond.read` 查表校验、计价与运行期求值）。
    """
    @enforce_keys [:code, :id, :reading_source, :class, :min, :max, :ops, :units, :precision, :pose]
    defstruct [
      :code,
      :id,
      :reading_source,
      :class,
      :unit,
      :min,
      :max,
      :ops,
      :units,
      :precision,
      :pose,
      provider_tags: [],
      enum: %{},
      timer: false
    ]
  end

  defmodule KnobDef do
    @moduledoc """
    目录 v6 的可调旋钮定义（统一端口接口，供 `resp.adjust` 与 `act.adjust` 查表校验、计价与运行期调度）。
    """
    @enforce_keys [
      :code,
      :id,
      :value_type,
      :class,
      :min,
      :max,
      :cooldown_cs,
      :units,
      :precision,
      :adjust_dissipation_j,
      :callable_by,
      :pose
    ]
    defstruct [
      :code,
      :id,
      :value_type,
      :class,
      :unit,
      :min,
      :max,
      :cooldown_cs,
      :units,
      :precision,
      :adjust_dissipation_j,
      :callable_by,
      :pose,
      provider_tags: [],
      enum: %{}
    ]
  end

  @typedoc "目录 v5/v6 的已校验值；字段含义见 schema 文档。"
  @type t :: %__MODULE__{}
  defstruct [
    :digest,
    :caster,
    :construction,
    :limits,
    :quotas,
    :runtime,
    :semblance,
    :group_requires_all,
    :symbols,
    :reserved,
    :presets,
    version: 5,
    anima: nil,
    retired: %{},
    signals: %{},
    knobs: %{},
    rate_modulation: nil
  ]

  # 段名：目录字符串 → 程序布局中的段（设计 §11.4.1）。
  @sections %{
    "caster_action" => :caster_action,
    "anchor.form" => :form_anchor,
    "anchor.ref" => :ref_anchor,
    "shape" => :shape,
    "quality" => :quality,
    "energy" => :energy,
    "motion" => :motion,
    "rule.reading" => :reading,
    "rule.response" => :response
  }
  # 这些段内同一下标能否重复由 `max_per_group` 决定，所以必须写明（§11.4.3 第 2 条）。
  @segment_sections [:ref_anchor, :shape, :quality, :energy, :motion]
  # `id16`、`sid96` 随 P2 符号（〈仿〉、〈调〉）开放，现在出现即拒绝加载。
  @classes %{
    "dec" => :dec,
    "lin16" => :lin16,
    "u8" => :u8,
    "enum8" => :enum8,
    "mask8" => :mask8,
    "ref8" => :ref8
  }
  # 单位 → {量化类, 槽名后缀, 内部单位倍数, 解码后键后缀}（设计 §11.4.2 单位表与 N7；能量内部单位为整数 mJ）。
  @units %{
    "J" => {:dec, "_j", 1000, "_mj"},
    "W" => {:dec, "_w", 1, "_w"},
    "g" => {:dec, "_g", 1, "_g"},
    "mm" => {:lin16, "_mm", 1, "_mm"},
    "dK" => {:lin16, "_dk", 1, "_dk"},
    "mm/s" => {:lin16, "_mmps", 1, "_mmps"},
    "cs" => {:lin16, "_cs", 1, "_cs"},
    "cdeg" => {:lin16, "_cdeg", 1, "_cdeg"},
    "bp" => {:lin16, "_bp", 1, "_bp"}
  }
  @class_max %{dec: 4095 * 10 ** 15, lin16: 0xFFFF, u8: 0xFF}
  # 性质类别（设计 v2.9 §4.5、魔法 v3）：P1 发布 thermal（〈热〉）与 emission（〈辉〉），P2 起 appearance、mechanical、rate_modulation。
  @property_classes ~w(thermal emission appearance mechanical rate_modulation)
  # 读数来源（设计 v2.10 E2、魔法 v3）：读数段符号必填；v6 的通用〈读〉由所引信号决定来源，写 dynamic。
  @reading_sources %{"external" => :external, "self" => :self}
  @reading_sources_v6 Map.put(@reading_sources, "dynamic", :dynamic)
  @top_fields ~w(version caster construction limits quotas runtime semblance anima group_signature symbols
    reserved_symbols presets)
  @top_fields_v6 @top_fields ++ ~w(retired_symbols signals knobs rate_modulation)
  @signal_fields ~w(code id provider_tags reading_source class unit min max ops units precision pose enum timer)
  @signal_ops ~w(trigger gt lt eq rise fall)
  @knob_fields ~w(code id provider_tags value_type class unit min max enum cooldown_cs units precision
    adjust_dissipation_j callable_by pose)
  @knob_value_types %{"bool" => :bool, "enum" => :enum, "numeric" => :numeric}
  @knob_callers ~w(rule caster_adjust)
  @rate_modulation_fields ~w(max_cells rate_k_bp_min rate_k_bp_max disturbance_per_kw default_cooldown_cs
    default_adjust_dissipation_j)
  @anima_fields ~w(background_j_per_m3 recovery_s snap_j gather_radius_m gather_power_w)a
  @symbol_fields ~w(index id section phase in_program property_class reading_source params ranges_by_param provides
    provides_by_param
    requires_all requires_any requires_by_param excludes max_per_group max_per_rule unique_by refs numeric_checks units
    units_by_param precision precision_by_param pose)
  @slot_fields ~w(name class unit min max enum bits zero_means_absent refs_enabled)
  @quotas ~w(structures_per_caster folded_per_caster flights_per_caster region_budget_units region_reserve_units
    fair_share_ratio structure_weight_base structure_weight_awake_thermal_node structure_weight_per_rule
    structure_weight_per_sensing_coupling structures_per_npc npc_budget_ratio region_flight_slots_base
    awake_thermal_nodes_per_region triggers_per_region_tick triggers_per_caster_tick quotes_per_caster_per_s
    present_floor_structures region_flight_slots_per_present)a
  # `windup_interrupt_dose` 起的 14 项是设计 v2.3 §11.4.5.1 建议补入的常数（名称与值照抄该表）；
  # 末尾 2 项是设计 v2.9 §4.5（Q21(a)）从零定义计价的单元与精度步长。
  @runtime ~w(run_loss_ratio reference_volume_m3 disruption_rate_per_s disruption_load_gain repair_rate_per_s
    repair_unit_cost_j coherence_loss_per_debt segment_debt_limit coherence_min min_energy_per_complexity_j
    storage_density_j_per_m3 throughput_density_w_per_m2 env_temperature_gain env_neighbor_gain env_embedded_gain
    disruption_dose_gain release_dose_ratio leak_deposit_max_j leak_deposit_temperature_k thermal_step_min_ms
    thermal_check_temperature_k windup_interrupt_dose env_neighbor_radius_m env_neighbor_max env_temperature_ref_k
    env_temperature_scale_k release_dose_radius_m overline_leak_factor dropout_debt_scale dropout_max
    leak_heat_fraction release_heat_fraction thermal_sleep_delta_k thermal_sleep_power_w quote_life_slices
    scratch_unit_step scratch_precision_step)a

  @published_digest "d59b76c4d00bf7ea3932e8a0045894e29d9091e04d1662475f00ef6a55f271a9"

  @doc "当前正式发布目录（v6）的 sha256 十六进制摘要。"
  def published_digest, do: @published_digest

  @doc "当前正式发布目录（v6）的文件路径。"
  def published_path do
    app_path = Application.app_dir(:voxel_region, "priv/magic/#{@published_digest}.json")

    if File.exists?(app_path),
      do: app_path,
      else: Path.expand("../../../priv/magic/#{@published_digest}.json", __DIR__)
  end

  @doc "读取并校验已发布目录文件；返回带 digest 的不可变值。"
  def load(path), do: decode(File.read!(path))

  @doc """
  目录字节 → `%Catalog{}`；字节即发布物，digest 取其 sha256。接受版本 5 与版本 6，其余版本与任何不合规都抛出
  `ArgumentError`（消息带字段路径）。
  """
  def decode(bytes) do
    data = Jason.decode!(bytes)

    case data["version"] do
      5 -> decode_v5(bytes, data)
      6 -> decode_v6(bytes, data)
      other -> fail!("version", "只接受 5 或 6，收到 #{inspect(other)}")
    end
  end

  # ---------------------------------------------------------------------------
  # 版本 5 与版本 6
  # ---------------------------------------------------------------------------

  defp decode_v5(bytes, data) do
    known!(data, @top_fields, "目录")
    symbols = symbols!(list!(data, "symbols"), 5)
    reserved = reserved!(list!(data, "reserved_symbols"), symbols, %{})

    catalog =
      build_catalog(bytes, data, 5, symbols, reserved, %{}, %{}, %{}, nil)

    %{catalog | presets: presets!(list!(data, "presets"), catalog)}
  end

  defp decode_v6(bytes, data) do
    known!(data, @top_fields_v6, "目录")
    symbols = symbols!(list!(data, "symbols"), 6)
    retired = retired!(list!(data, "retired_symbols"), symbols)
    reserved = reserved!(list!(data, "reserved_symbols"), symbols, retired)
    signals = signals!(list!(data, "signals"))
    knobs = knobs!(list!(data, "knobs"))
    rate_modulation = rate_modulation!(object!(data, "rate_modulation"))

    catalog =
      build_catalog(bytes, data, 6, symbols, reserved, retired, signals, knobs, rate_modulation)

    %{catalog | presets: presets!(list!(data, "presets"), catalog)}
  end

  defp build_catalog(bytes, data, version, symbols, reserved, retired, signals, knobs, rate_modulation) do
    caster = object!(data, "caster")
    construction = object!(data, "construction")
    limits = object!(data, "limits")
    semblance = object!(data, "semblance")
    known!(caster, ~w(resolution_omega capacity_j max_power_w draw_efficiency), "caster")

    known!(
      construction,
      ~w(b0_w b_floor alpha e_ref_j eta_j_s_per_rad2 release_lead_s rest_pose),
      "construction"
    )

    known!(
      limits,
      ~w(program_max_bytes range_m local_domain_m cast_interval_ms backup_modes counts),
      "limits"
    )

    known!(semblance, ~w(specific_heat_j_per_kg_k thermal_conductivity_w_per_m_k), "semblance")
    known!(object!(data, "group_signature"), ["requires_all"], "group_signature")

    %__MODULE__{
      version: version,
      digest: :crypto.hash(:sha256, bytes),
      caster: %{
        resolution_omega: positive!(caster, "resolution_omega", "caster"),
        capacity_j: positive!(caster, "capacity_j", "caster"),
        max_power_w: positive!(caster, "max_power_w", "caster"),
        draw_efficiency: fraction!(caster, "draw_efficiency", "caster")
      },
      construction: %{
        b0_w: positive!(construction, "b0_w", "construction"),
        b_floor: positive!(construction, "b_floor", "construction"),
        alpha: positive!(construction, "alpha", "construction"),
        e_ref_j: positive!(construction, "e_ref_j", "construction"),
        eta_j_s_per_rad2: positive!(construction, "eta_j_s_per_rad2", "construction"),
        release_lead_s: non_negative!(construction, "release_lead_s", "construction"),
        rest_pose: pose!(construction["rest_pose"], "construction.rest_pose")
      },
      limits: limits!(limits),
      quotas: numbers!(object!(data, "quotas"), @quotas, "quotas"),
      runtime: runtime!(object!(data, "runtime")),
      semblance: %{
        specific_heat_j_per_kg_k: positive!(semblance, "specific_heat_j_per_kg_k", "semblance"),
        thermal_conductivity_w_per_m_k:
          positive!(semblance, "thermal_conductivity_w_per_m_k", "semblance")
      },
      anima: anima!(data, symbols),
      group_requires_all:
        tags!(object!(data, "group_signature")["requires_all"], "group_signature.requires_all"),
      symbols: symbols,
      reserved: reserved,
      retired: retired,
      signals: signals,
      knobs: knobs,
      rate_modulation: rate_modulation,
      presets: []
    }
  end

  defp limits!(limits) do
    hard = Program.hard_limits()
    max_bytes = integer!(limits["program_max_bytes"], "limits.program_max_bytes")

    check!(
      max_bytes in 1..hard.program_max_bytes,
      "limits.program_max_bytes",
      "须在 1..#{hard.program_max_bytes}"
    )

    range = positive!(limits, "range_m", "limits")
    domain = positive!(limits, "local_domain_m", "limits")
    check!(domain <= range, "limits.local_domain_m", "不得大于 range_m")

    modes = list!(limits, "backup_modes")

    check!(
      0 in modes and Enum.all?(modes, &(&1 in [0, 1, 2])) and
        length(Enum.uniq(modes)) == length(modes),
      "limits.backup_modes",
      "须为含 0 的 {0, 1, 2} 子集"
    )

    counts = object!(limits, "counts")

    counts =
      Map.new(hard.counts, fn {name, hard_max} ->
        value = integer!(counts[Atom.to_string(name)], "limits.counts.#{name}")
        check!(value in 0..hard_max, "limits.counts.#{name}", "不得超过解码器硬上限 #{hard_max}")
        {name, value}
      end)

    known!(
      object!(limits, "counts"),
      Enum.map(Map.keys(hard.counts), &Atom.to_string/1),
      "limits.counts"
    )

    check!(counts.n_act == 1, "limits.counts.n_act", "须为 1")
    check!(counts.n_grp >= 1, "limits.counts.n_grp", "须 ≥ 1")

    %{
      program_max_bytes: max_bytes,
      range_m: range,
      local_domain_m: domain,
      cast_interval_us: round(positive!(limits, "cast_interval_ms", "limits") * 1000),
      backup_modes: modes,
      counts: counts
    }
  end

  defp runtime!(runtime) do
    numbers!(runtime, @runtime, "runtime", ["grade_multipliers", "repair_quality"])
    |> Map.put(
      :grade_multipliers,
      triple!(runtime["grade_multipliers"], "runtime.grade_multipliers")
    )
    |> Map.put(:repair_quality, triple!(runtime["repair_quality"], "runtime.repair_quality"))
  end

  # 灵炁场常数段：当且仅当符号表发布 `energy.gather` 时必填，5 项正数与 `draw_efficiency`（0 < η ≤ 1）统一规范为 float；
  # 未发布时禁止出现。
  defp anima!(data, symbols) do
    has_gather = Enum.any?(Map.values(symbols), &(&1.id == "energy.gather"))

    if has_gather do
      anima = object!(data, "anima")

      anima
      |> numbers!(@anima_fields, "anima", ["draw_efficiency"])
      |> Map.put(:draw_efficiency, fraction!(anima, "draw_efficiency", "anima"))
      |> Map.new(fn {key, value} -> {key, value * 1.0} end)
    else
      check!(not Map.has_key?(data, "anima"), "anima", "未发布 energy.gather 时不得提供 anima 段")
      nil
    end
  end

  defp symbols!(entries, version) do
    symbols = Enum.map(entries, &symbol!(&1, version))
    check!(length(Enum.uniq_by(symbols, & &1.index)) == length(symbols), "symbols", "index 重复")
    check!(length(Enum.uniq_by(symbols, & &1.id)) == length(symbols), "symbols", "id 重复")
    Map.new(symbols, &{&1.index, &1})
  end

  # 永久封存下标（目录 v6）：不进入 `symbols`，解码层见之必按未知下标拒绝，永不复用。
  defp retired!(entries, symbols) do
    retired = index_id_table!(entries, "retired_symbols")
    published_ids = MapSet.new(Map.values(symbols), & &1.id)

    check!(
      Enum.all?(Map.keys(retired), &(not Map.has_key?(symbols, &1))),
      "retired_symbols",
      "index 与已发布符号重复"
    )

    check!(
      Enum.all?(Map.values(retired), &(not MapSet.member?(published_ids, &1))),
      "retired_symbols",
      "id 与已发布符号重复"
    )

    retired
  end

  # 预留下标（设计 v2.4 K3）：未开放阶段的符号只占位、不发布。
  # 预留项不进入 `symbols`，所以解码层照旧按“未知下标”拒绝；发布时从预留表移入符号表，下标不变、永不复用。
  # 已发布、预留与（v6）封存三表下标与 id 均互斥，且下标并集恰好覆盖 0..n−1，不留空洞。
  defp reserved!(entries, symbols, retired) do
    reserved = index_id_table!(entries, "reserved_symbols")
    published_ids = MapSet.new(Map.values(symbols), & &1.id)
    retired_ids = MapSet.new(Map.values(retired))

    check!(
      Enum.all?(Map.keys(reserved), &(not Map.has_key?(symbols, &1))),
      "reserved_symbols",
      "index 与已发布符号重复"
    )

    check!(
      Enum.all?(Map.values(reserved), &(not MapSet.member?(published_ids, &1))),
      "reserved_symbols",
      "id 与已发布符号重复"
    )

    check!(
      Enum.all?(Map.keys(reserved), &(not Map.has_key?(retired, &1))),
      "reserved_symbols",
      "index 与已封存符号重复"
    )

    check!(
      Enum.all?(Map.values(reserved), &(not MapSet.member?(retired_ids, &1))),
      "reserved_symbols",
      "id 与已封存符号重复"
    )

    all = Map.keys(symbols) ++ Map.keys(reserved) ++ Map.keys(retired)

    check!(
      Enum.sort(all) == Enum.to_list(0..(length(all) - 1)//1),
      "reserved_symbols",
      "已发布、预留与封存下标须恰好覆盖 0..n−1"
    )

    reserved
  end

  defp index_id_table!(entries, field) do
    table =
      Map.new(entries, fn entry ->
        check!(is_map(entry), "#{field}[]", "须为对象")
        known!(entry, ~w(index id), "#{field}[]")
        id = entry["id"]
        check!(is_binary(id), "#{field}[].id", "须为字符串")
        index = integer!(entry["index"], "#{field}[#{id}].index")
        {index, id}
      end)

    check!(map_size(table) == length(entries), field, "index 重复")

    check!(
      length(Enum.uniq(Map.values(table))) == map_size(table),
      field,
      "id 重复"
    )

    table
  end

  # 可读信号注册表（目录 v6）：同时以 code（整数）与 id（字符串）作为键存入，零冲突。
  defp signals!(entries) do
    defs = Enum.map(entries, &signal!/1)
    check!(length(Enum.uniq_by(defs, & &1.code)) == length(defs), "signals", "code 重复")
    check!(length(Enum.uniq_by(defs, & &1.id)) == length(defs), "signals", "id 重复")

    Enum.reduce(defs, %{}, fn s, acc ->
      acc |> Map.put(s.code, s) |> Map.put(s.id, s)
    end)
  end

  defp signal!(entry) do
    check!(is_map(entry), "signals[]", "须为对象")
    id = entry["id"]
    check!(is_binary(id), "signals[].id", "须为字符串")
    at = "signals[#{id}]"
    known!(entry, @signal_fields, at)
    code = integer!(entry["code"], "#{at}.code")
    check!(code in 0..0xFF, "#{at}.code", "须为 u8")

    reading_source =
      Map.get(@reading_sources, entry["reading_source"]) ||
        fail!("#{at}.reading_source", "须为 external 或 self")

    class =
      case Map.get(@classes, entry["class"]) do
        c when c in [:dec, :lin16, :u8, :enum8] -> c
        _ -> fail!("#{at}.class", "信号只支持 dec、lin16、u8、enum8")
      end

    unit = entry["unit"]
    check!(unit == nil or is_binary(unit), "#{at}.unit", "须为字符串或 null")
    class_max = if class == :enum8, do: 0xFF, else: Map.fetch!(@class_max, class)
    min = integer!(entry["min"], "#{at}.min")
    max = integer!(entry["max"], "#{at}.max")
    check!(0 <= min and min <= max and max <= class_max, "#{at}.min", "须满足 0 ≤ min ≤ max ≤ 量化类上限")

    ops = list!(entry, "ops")

    check!(
      ops != [] and Enum.all?(ops, &(&1 in @signal_ops)) and length(Enum.uniq(ops)) == length(ops),
      "#{at}.ops",
      "须为非空无重复算子子集"
    )

    timer = Map.get(entry, "timer", false)
    check!(is_boolean(timer), "#{at}.timer", "须为布尔值")
    enum = published!(entry, class == :enum8, "enum", "code", 0..0xFF, at)

    %SignalDef{
      code: code,
      id: id,
      provider_tags: tags!(Map.get(entry, "provider_tags", []), "#{at}.provider_tags"),
      reading_source: reading_source,
      class: class,
      unit: unit,
      min: min,
      max: max,
      ops: ops,
      units: non_negative!(entry, "units", at),
      precision: non_negative!(entry, "precision", at),
      pose: pose!(entry["pose"], "#{at}.pose"),
      enum: enum,
      timer: timer
    }
  end

  # 可调旋钮注册表（目录 v6）：同时以 code（整数）与 id（字符串）作为键存入，零冲突。
  defp knobs!(entries) do
    defs = Enum.map(entries, &knob!/1)
    check!(length(Enum.uniq_by(defs, & &1.code)) == length(defs), "knobs", "code 重复")
    check!(length(Enum.uniq_by(defs, & &1.id)) == length(defs), "knobs", "id 重复")

    Enum.reduce(defs, %{}, fn k, acc ->
      acc |> Map.put(k.code, k) |> Map.put(k.id, k)
    end)
  end

  defp knob!(entry) do
    check!(is_map(entry), "knobs[]", "须为对象")
    id = entry["id"]
    check!(is_binary(id), "knobs[].id", "须为字符串")
    at = "knobs[#{id}]"
    known!(entry, @knob_fields, at)
    code = integer!(entry["code"], "#{at}.code")
    check!(code in 0..0xFF, "#{at}.code", "须为 u8")

    value_type =
      Map.get(@knob_value_types, entry["value_type"]) ||
        fail!("#{at}.value_type", "须为 bool、enum 或 numeric")

    class =
      case Map.get(@classes, entry["class"]) do
        c when c in [:dec, :lin16, :u8, :enum8] -> c
        _ -> fail!("#{at}.class", "旋钮只支持 dec、lin16、u8、enum8")
      end

    unit = entry["unit"]
    check!(unit == nil or is_binary(unit), "#{at}.unit", "须为字符串或 null")
    class_max = if class == :enum8, do: 0xFF, else: Map.fetch!(@class_max, class)
    min = integer!(entry["min"], "#{at}.min")
    max = integer!(entry["max"], "#{at}.max")
    check!(0 <= min and min <= max and max <= class_max, "#{at}.min", "须满足 0 ≤ min ≤ max ≤ 量化类上限")
    check!(value_type != :bool or (min == 0 and max == 1), "#{at}.min", "bool 旋钮区间须为 [0, 1]")

    cooldown_cs = integer!(entry["cooldown_cs"], "#{at}.cooldown_cs")
    check!(cooldown_cs >= 200, "#{at}.cooldown_cs", "防振荡冷却须 ≥ 200 cs（2.0 s）")

    callable_by = list!(entry, "callable_by")

    check!(
      callable_by != [] and Enum.all?(callable_by, &(&1 in @knob_callers)) and
        length(Enum.uniq(callable_by)) == length(callable_by),
      "#{at}.callable_by",
      "须为非空无重复调用者子集"
    )

    enum = published!(entry, value_type == :enum, "enum", "code", 0..0xFF, at)

    %KnobDef{
      code: code,
      id: id,
      provider_tags: tags!(Map.get(entry, "provider_tags", []), "#{at}.provider_tags"),
      value_type: value_type,
      class: class,
      unit: unit,
      min: min,
      max: max,
      enum: enum,
      cooldown_cs: cooldown_cs,
      units: non_negative!(entry, "units", at),
      precision: non_negative!(entry, "precision", at),
      adjust_dissipation_j: non_negative!(entry, "adjust_dissipation_j", at),
      callable_by: callable_by,
      pose: pose!(entry["pose"], "#{at}.pose")
    }
  end

  # 速率耦合全局参数表（目录 v6）。
  defp rate_modulation!(data) do
    known!(data, @rate_modulation_fields, "rate_modulation")
    max_cells = positive_integer!(data["max_cells"], "rate_modulation.max_cells")
    min_bp = positive_integer!(data["rate_k_bp_min"], "rate_modulation.rate_k_bp_min")
    max_bp = positive_integer!(data["rate_k_bp_max"], "rate_modulation.rate_k_bp_max")
    check!(min_bp <= max_bp and max_bp <= 0xFFFF, "rate_modulation.rate_k_bp_max", "须满足 0 < min ≤ max ≤ 65535")
    cooldown_cs = integer!(data["default_cooldown_cs"], "rate_modulation.default_cooldown_cs")
    check!(cooldown_cs >= 200, "rate_modulation.default_cooldown_cs", "须 ≥ 200 cs")

    %{
      max_cells: max_cells,
      rate_k_bp_min: min_bp,
      rate_k_bp_max: max_bp,
      disturbance_per_kw: non_negative!(data, "disturbance_per_kw", "rate_modulation"),
      default_cooldown_cs: cooldown_cs,
      default_adjust_dissipation_j: non_negative!(data, "default_adjust_dissipation_j", "rate_modulation")
    }
  end

  defp symbol!(entry, version) do
    id = entry["id"]
    check!(is_binary(id), "symbols[].id", "须为字符串")
    at = "symbols[#{id}]"
    known!(entry, @symbol_fields, at)
    index = integer!(entry["index"], "#{at}.index")
    check!(index in 0..0xFFFF, "#{at}.index", "须为 u16")

    section =
      Map.get(@sections, entry["section"]) ||
        fail!("#{at}.section", "未知段 #{inspect(entry["section"])}")

    params = Enum.map(list!(entry, "params"), &slot!(&1, at, version))
    check!(length(Enum.uniq_by(params, & &1.name)) == length(params), "#{at}.params", "槽名重复")
    names = MapSet.new(params, & &1.name)
    ranges = ranges_by_param!(entry["ranges_by_param"] || %{}, params, at)

    # 多态端口槽（unit == "raw"）的数值区间由 Program 按所引信号/旋钮定义校验，这里不要求静态区间。
    for slot <- params, slot.class in [:dec, :lin16, :u8], slot.min == nil, slot.unit != "raw" do
      covered =
        Map.values(ranges)
        |> Enum.flat_map(&Map.values/1)
        |> Enum.all?(&Map.has_key?(&1, slot.name))

      check!(
        covered and ranges != %{},
        "#{at}.params.#{slot.name}",
        "数值槽须有 [min, max] 或被 ranges_by_param 每项覆盖"
      )
    end

    max_per_group = optional_count!(entry["max_per_group"], "#{at}.max_per_group")

    check!(
      max_per_group != nil or section not in @segment_sections,
      "#{at}.max_per_group",
      "段符号必须写明"
    )

    unique_by = Map.get(entry, "unique_by", [])

    check!(
      is_list(unique_by) and Enum.all?(unique_by, &(&1 in names)),
      "#{at}.unique_by",
      "须为本符号的槽名"
    )

    in_program = Map.get(entry, "in_program", true)
    check!(is_boolean(in_program), "#{at}.in_program", "须为布尔值")

    refs = Enum.map(Map.get(entry, "refs", []), &ref!(&1, params, at))

    # ref8 的非 0xFF 值只由签名层按 `refs` 判“严格在前”（设计 v2.6 S4），所以每个 ref8 槽都必须有对应声明。
    for slot <- params, slot.class == :ref8 do
      check!(
        Enum.any?(refs, &(&1.param == slot.name)),
        "#{at}.params.#{slot.name}",
        "ref8 槽须在 refs 中声明"
      )
    end

    # 计价层数值检查名（设计 §3.3）只有线协议一份定义：0x83 `rejects` 的位序（T5、T6、T13、T14、T15）。
    known_checks = Enum.map(MmoContracts.Voxel.Codec.spell_reject_checks(), &Atom.to_string/1)
    checks = Map.get(entry, "numeric_checks", [])

    check!(
      is_list(checks) and Enum.all?(checks, &(&1 in known_checks)),
      "#{at}.numeric_checks",
      "只允许 #{Enum.join(known_checks, "、")}"
    )

    # 施法者动作不建结构，数值检查只可能是 T6（设计 v2.10 E4）；Cost 的〈取〉报价只有施放处读数可判。
    check!(
      section != :caster_action or checks -- ["domain"] == [],
      "#{at}.numeric_checks",
      "施法者动作段只允许 domain"
    )

    # 可选；只有质段耦合写入性质类，其余符号不写（§4.5）。
    property_class = entry["property_class"]

    check!(
      not Map.has_key?(entry, "property_class") or
        (section == :quality and property_class in @property_classes),
      "#{at}.property_class",
      "只允许质段符号取 #{Enum.join(@property_classes, "、")}"
    )

    # 读数段必填、其余段不得写（v2.10 E2）：外部与否只看这个字段，不从签名推断；v6 的通用〈读〉允许写 dynamic。
    allowed_sources = if version >= 6, do: @reading_sources_v6, else: @reading_sources

    reading_source =
      cond do
        section != :reading ->
          check!(not Map.has_key?(entry, "reading_source"), "#{at}.reading_source", "只允许读数段符号写")
          nil

        source = allowed_sources[entry["reading_source"]] ->
          source

        true ->
          fail!("#{at}.reading_source", "读数段符号必填，取 external 或 self")
      end

    %Symbol{
      index: index,
      id: id,
      section: section,
      phase: positive_integer!(entry["phase"], "#{at}.phase"),
      in_program: in_program,
      property_class: property_class,
      reading_source: reading_source,
      params: params,
      ranges_by_param: ranges,
      provides: tags!(Map.get(entry, "provides", []), "#{at}.provides"),
      provides_by_param:
        by_param!(entry["provides_by_param"], params, &tags!/2, "#{at}.provides_by_param"),
      requires_all: tags!(Map.get(entry, "requires_all", []), "#{at}.requires_all"),
      requires_any:
        Enum.map(Map.get(entry, "requires_any", []), &tags!(&1, "#{at}.requires_any")),
      requires_by_param:
        by_param!(entry["requires_by_param"], params, &tags!/2, "#{at}.requires_by_param"),
      excludes: tags!(Map.get(entry, "excludes", []), "#{at}.excludes"),
      max_per_group: max_per_group,
      max_per_rule: optional_count!(entry["max_per_rule"], "#{at}.max_per_rule"),
      unique_by: unique_by,
      refs: refs,
      numeric_checks: checks,
      units: non_negative!(entry, "units", at),
      units_by_param:
        by_param!(entry["units_by_param"], params, &non_negative_value!/2, "#{at}.units_by_param"),
      precision: non_negative!(entry, "precision", at),
      precision_by_param:
        by_param!(
          entry["precision_by_param"],
          params,
          &non_negative_value!/2,
          "#{at}.precision_by_param"
        ),
      pose: pose!(entry["pose"], "#{at}.pose")
    }
  end

  defp slot!(entry, symbol_at, version) do
    name = entry["name"]
    check!(is_binary(name), "#{symbol_at}.params[].name", "须为字符串")
    at = "#{symbol_at}.params.#{name}"
    known!(entry, @slot_fields, at)

    class =
      Map.get(@classes, entry["class"]) ||
        fail!("#{at}.class", "不支持的量化类 #{inspect(entry["class"])}")

    slot = %Slot{name: name, key: name, class: class}

    slot =
      case class do
        numeric when numeric in [:dec, :lin16] ->
          if version >= 6 and entry["unit"] == "raw" do
            # 多态端口槽（cond.read.threshold_raw / resp.adjust.value_raw）：后缀 _raw，倍数 1。
            check!(String.ends_with?(name, "_raw"), at, "槽名须以单位后缀 _raw 结尾（N7）")
            %{slot | unit: "raw", scale: 1, key: name}
          else
            {unit_class, suffix, scale, key_suffix} =
              Map.get(@units, entry["unit"]) ||
                fail!("#{at}.unit", "未知单位 #{inspect(entry["unit"])}")

            check!(unit_class == class, "#{at}.unit", "单位 #{entry["unit"]} 不属于 #{entry["class"]}")

            rate_cdeg? = entry["unit"] == "cdeg" and String.ends_with?(name, "_cdeg_s")

            check!(
              String.ends_with?(name, suffix) or rate_cdeg?,
              at,
              "槽名须以单位后缀 #{suffix} 结尾（N7）"
            )

            key = if rate_cdeg?, do: name, else: String.replace_suffix(name, suffix, key_suffix)
            %{slot | unit: entry["unit"], scale: scale, key: key}
          end

        _ ->
          check!(not Map.has_key?(entry, "unit"), "#{at}.unit", "#{entry["class"]} 槽不带单位")
          slot
      end

    slot =
      case {Map.has_key?(entry, "min"), Map.has_key?(entry, "max")} do
        {false, false} ->
          slot

        {true, true} ->
          check!(class in [:dec, :lin16, :u8], at, "#{entry["class"]} 槽不带区间")
          {min, max} = interval!([entry["min"], entry["max"]], class, at)

          cdeg_limit = if String.ends_with?(slot.name, "_cdeg_s"), do: 36_000, else: 35_999

          check!(
            slot.unit != "cdeg" or max <= cdeg_limit,
            "#{at}.max",
            "角度上限须 ≤ #{cdeg_limit}（N6）"
          )

          %{slot | min: min, max: max}

        _ ->
          fail!(at, "min 与 max 须同时给出")
      end

    %{
      slot
      | enum: published!(entry, class == :enum8, "enum", "code", 0..0xFF, at),
        bits: published!(entry, class == :mask8, "bits", "bit", 0..7, at),
        zero_means_absent: flag!(entry, "zero_means_absent", class in [:dec, :lin16, :u8], at),
        refs_enabled: flag!(entry, "refs_enabled", class == :ref8, at)
    }
  end

  # 枚举表与位表：只列已发布项（B4）；名称是解码后的值，也是 `*_by_param` 的取值键。
  defp published!(entry, wanted, field, number, range, at) do
    case {wanted, Map.get(entry, field)} do
      {false, nil} ->
        %{}

      {true, items} when is_list(items) and items != [] ->
        table =
          Map.new(items, fn item ->
            code = integer!(item[number], "#{at}.#{field}[].#{number}")

            check!(
              code in range and is_binary(item["name"]),
              "#{at}.#{field}",
              "项须为 {#{number}, name}"
            )

            {code, item["name"]}
          end)

        check!(
          map_size(table) == length(items) and
            length(Enum.uniq(Map.values(table))) == length(items),
          "#{at}.#{field}",
          "编号或名称重复"
        )

        table

      _ ->
        fail!("#{at}.#{field}", if(wanted, do: "须为非空数组", else: "该量化类不带 #{field}"))
    end
  end

  defp flag!(entry, field, allowed, at) do
    case Map.get(entry, field, false) do
      false -> false
      true -> if allowed, do: true, else: fail!("#{at}.#{field}", "该量化类不支持")
      _ -> fail!("#{at}.#{field}", "须为布尔值")
    end
  end

  # ranges_by_param：键为本符号的 enum8 槽，必须覆盖其每个已发布名称；区间对象只能列本符号的数值槽。
  defp ranges_by_param!(table, params, at) do
    check!(is_map(table), "#{at}.ranges_by_param", "须为对象")

    Map.new(table, fn {param, by_value} ->
      slot =
        Enum.find(params, &(&1.name == param)) ||
          fail!("#{at}.ranges_by_param.#{param}", "不是本符号的槽")

      check!(slot.class == :enum8, "#{at}.ranges_by_param.#{param}", "只能按 enum8 槽取值")

      check!(
        is_map(by_value) and Enum.sort(Map.keys(by_value)) == Enum.sort(Map.values(slot.enum)),
        "#{at}.ranges_by_param.#{param}",
        "须覆盖每个已发布枚举名"
      )

      {param,
       Map.new(by_value, fn {value, ranges} ->
         {value,
          Map.new(ranges, fn {name, interval} ->
            target = Enum.find(params, &(&1.name == name and &1.class in [:dec, :lin16, :u8]))
            check!(target != nil, "#{at}.ranges_by_param.#{param}.#{value}.#{name}", "不是本符号的数值槽")

            {name,
             interval!(interval, target.class, "#{at}.ranges_by_param.#{param}.#{value}.#{name}")}
          end)}
       end)}
    end)
  end

  # `*_by_param` 的取值键：枚举名；数值的十进制字符串；`"present"` 匹配任何已写入的值（schema 文档 §5）。
  defp by_param!(nil, _params, _value!, _at), do: %{}

  defp by_param!(table, params, value!, at) do
    check!(is_map(table), at, "须为对象")

    Map.new(table, fn {param, by_value} ->
      slot = Enum.find(params, &(&1.name == param)) || fail!("#{at}.#{param}", "不是本符号的槽")
      check!(is_map(by_value), "#{at}.#{param}", "须为对象")

      {param,
       Map.new(by_value, fn {key, value} ->
         check!(key_allowed?(slot, key), "#{at}.#{param}.#{key}", "不是该槽可能的取值键")
         {key, value!.(value, "#{at}.#{param}.#{key}")}
       end)}
    end)
  end

  defp key_allowed?(_slot, "present"), do: true
  defp key_allowed?(%Slot{class: :enum8, enum: enum}, key), do: key in Map.values(enum)
  defp key_allowed?(%Slot{class: :ref8}, _key), do: false
  defp key_allowed?(_slot, key), do: match?({_, ""}, Integer.parse(key))

  defp ref!(entry, params, at) do
    param = entry["param"]

    check!(
      Enum.any?(params, &(&1.name == param and &1.class == :ref8)),
      "#{at}.refs",
      "param 须为本符号的 ref8 槽"
    )

    check!(entry["must_be"] == "earlier", "#{at}.refs", "must_be 目前只支持 earlier")

    kind =
      case entry["kind"] do
        "group" -> :group
        "rule" -> :rule
        other -> fail!("#{at}.refs", "未知引用种类 #{inspect(other)}")
      end

    %{param: param, kind: kind}
  end

  defp presets!(entries, catalog) do
    presets =
      Enum.map(entries, fn entry ->
        at = "presets[#{entry["id"]}]"
        check!(is_binary(entry["id"]) and is_binary(entry["name"]), at, "须有 id 与 name")
        # 小写十六进制、无空格（N8）。
        bytes =
          case is_binary(entry["program_hex"]) &&
                 Base.decode16(entry["program_hex"], case: :lower) do
            {:ok, bytes} -> bytes
            _ -> fail!("#{at}.program_hex", "须为小写十六进制字符串")
          end

        case Program.diagnose_ir(bytes, catalog) do
          {:ok, _} -> %{id: entry["id"], name: entry["name"], program: bytes}
          {:error, reason} -> fail!("#{at}.program_hex", "不是合法程序：#{inspect(reason)}")
        end
      end)

    check!(length(Enum.uniq_by(presets, & &1.id)) == length(presets), "presets", "id 重复")
    presets
  end

  # ---- 字段读取与校验小工具：失败一律带字段路径抛出 ArgumentError ----

  defp object!(data, field) do
    case data[field] do
      value when is_map(value) -> value
      _ -> fail!(field, "须为对象")
    end
  end

  defp list!(data, field) do
    case data[field] do
      value when is_list(value) -> value
      _ -> fail!(field, "须为数组")
    end
  end

  defp numbers!(data, keys, at, list_fields \\ []) do
    known!(data, Enum.map(keys, &Atom.to_string/1) ++ list_fields, at)
    Map.new(keys, &{&1, positive!(data, Atom.to_string(&1), at)})
  end

  # 拒绝拼错或未定义的字段，避免签名等数据被静默忽略。
  defp known!(data, fields, at) do
    extra = Map.keys(data) -- fields
    check!(extra == [], at, "含未知字段 #{Enum.join(extra, "、")}")
  end

  defp triple!(value, at) do
    check!(
      is_list(value) and length(value) == 3 and Enum.all?(value, &(is_number(&1) and &1 > 0)),
      at,
      "须为 3 个正数"
    )

    value
  end

  defp tags!(value, at) do
    check!(is_list(value) and Enum.all?(value, &is_binary/1), at, "须为标签字符串数组")
    value
  end

  defp positive!(data, field, at) do
    value = data[field]
    check!(is_number(value) and value > 0, "#{at}.#{field}", "须为正数")
    value
  end

  defp non_negative!(data, field, at), do: non_negative_value!(data[field], "#{at}.#{field}")

  defp non_negative_value!(value, at) do
    check!(is_number(value) and value >= 0, at, "须为非负数")
    value
  end

  defp fraction!(data, field, at) do
    value = positive!(data, field, at)
    check!(value <= 1, "#{at}.#{field}", "须 ≤ 1")
    value
  end

  defp integer!(value, at) do
    check!(is_integer(value), at, "须为整数")
    value
  end

  defp positive_integer!(value, at) do
    check!(is_integer(value) and value > 0, at, "须为正整数")
    value
  end

  defp optional_count!(nil, _at), do: nil
  defp optional_count!(value, at), do: positive_integer!(value, at)

  # 区间以槽单位计、闭区间；上界不得超过量化类能表示的最大值。
  defp interval!([min, max], class, at) when is_integer(min) and is_integer(max) do
    check!(
      0 <= min and min <= max and max <= Map.fetch!(@class_max, class),
      at,
      "须为 0 ≤ min ≤ max ≤ 量化类上限"
    )

    {min, max}
  end

  defp interval!(_, _class, at), do: fail!(at, "须为整数 [min, max]")

  defp pose!(value, at) do
    check!(pose?(value), at, "须为 6 个整数度、5 的倍数、|q| ≤ 175")
    Enum.map(value, &(&1 * :math.pi() / 180))
  end

  defp check!(true, _at, _reason), do: :ok
  defp check!(_, at, reason), do: fail!(at, reason)

  defp fail!(at, reason), do: raise(ArgumentError, "magic catalog v5: #{at}: #{reason}")

  defp pose?(p),
    do:
      is_list(p) and length(p) == 6 and
        Enum.all?(p, &(is_integer(&1) and rem(&1, 5) == 0 and abs(&1) <= 175))
end
