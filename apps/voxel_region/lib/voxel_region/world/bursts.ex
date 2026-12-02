defmodule VoxelRegion.World.Bursts do
  @moduledoc """
  全局系统功能：能量爆发——一次性释放能量 E 于一点的瞬时事件（Hello 49，线字节 `MmoContracts.Voxel.Codec.encode_bursts/1`）。

  决策稿 `docs/10-active/magic/2026-11-29-burst-event-hello49.md`。本模块是纯函数，只回答“这次释放算不算爆发、爆发多大”；
  何时释放、释放多少能量由来源的 owner 决定（P1 唯一来源是 `World.Structures` 的结构终止）。

  ## 规则

  - 来源无关、只看物理量：一次释放的能量 E ≥ `threshold_mj/0`（25 kJ）即爆发，与终止类型（接触、衰竭、崩解、驱散、
    主动〈散〉、人物交付）无关。能量取来源已记账的释放量（结构为 `Structure` 终止事件的 `released_mj`），爆发只是它的
    只读投影，不进任何账目。
  - 半径 R = 5 m × (E / 1 MJ)^(1/3)。依据 Hopkinson–Cranz 立方根比例律：同一超压等值面的距离与装药能量的立方根成正比
    （Kinney & Graham《Explosive Shocks in Air》第 2 版，1985，第 5 章 scaling laws）。比例常数是本项目的原创标定：
    把 1 MJ 对到客户端 V8 爆炸的中档 5 m，于是 125 kJ → 2.5 m、5.832 MJ → 9 m 正好落在 V8 的小档与大档（约相当于
    Z ≈ 8 m·kg^(−1/3) TNT 当量）。半径由服务端唯一给出，后续的冲量系统按同一半径作用。
  - 门槛 25 kJ（R ≈ 1.46 m）：法杖光弹的 5 cm 球储能上限 16 MJ/m³ × 5.24e-4 m³ ≈ 8.4 kJ（施放时 〈蓄〉1.7 kJ），
    永远不到门槛；50 kJ 的灯崩解是 1.84 m 的冷爆发，火球（约 447 kJ）约 3.8 m。
  - 温度取来源给出的释放温度（结构为终态记录的端口温度 T_port；无〈热〉为 0，即冷爆发），客户端据此决定有无暖色火光。
  - 常量不放进魔法目录：爆发是与来源无关的物理规则，目录 digest 由客户端冻结，改目录会牵动全部魔法样本。

  爆发的形状即 `encode_bursts/1` 的输入：`%{{来源, {ref_seq, ref_n}} => %{t0_us, center, radius_m, energy_mj, temperature_k}}`。
  """

  @threshold_mj 25_000_000
  @reference_energy_mj 1_000_000_000
  @reference_radius_m 5.0

  @typedoc "爆发增量：`{来源, 来源内引用}` → 爆发字段。"
  @type t :: %{
          optional({atom(), {non_neg_integer(), non_neg_integer()}}) => %{
            t0_us: non_neg_integer(),
            center: {float(), float(), float()},
            radius_m: float(),
            energy_mj: pos_integer(),
            temperature_k: float()
          }
        }

  @doc "爆发门槛：一次释放至少这么多能量（整数 mJ，25 kJ）才是爆发。"
  @spec threshold_mj() :: pos_integer()
  def threshold_mj, do: @threshold_mj

  @doc "能量 `energy_mj`（整数 mJ，> 0）的爆发半径（m）：R = 5 m × (E / 1 MJ)^(1/3)。"
  @spec radius_m(pos_integer()) :: float()
  def radius_m(energy_mj) when is_integer(energy_mj) and energy_mj > 0,
    do: @reference_radius_m * :math.pow(energy_mj / @reference_energy_mj, 1 / 3)

  @doc """
  结构 `id` 在 `center` 处终止、释放 `released_mj` 时的爆发增量：达到门槛时为一条（键 `{:structure, id}`），否则为空 map。
  `temperature_k` 是终态记录的端口温度（无〈热〉为 0），`t0_us` 是提交这次终止的服务器时间线时刻。
  """
  @spec structure_release(
          {non_neg_integer(), non_neg_integer()},
          {number(), number(), number()},
          non_neg_integer(),
          number(),
          non_neg_integer()
        ) :: t()
  def structure_release(_id, _center, released_mj, _temperature_k, _t0_us)
      when released_mj < @threshold_mj,
      do: %{}

  def structure_release(id, {x, y, z}, released_mj, temperature_k, t0_us) do
    %{
      {:structure, id} => %{
        t0_us: t0_us,
        center: {x * 1.0, y * 1.0, z * 1.0},
        radius_m: radius_m(released_mj),
        energy_mj: released_mj,
        temperature_k: temperature_k * 1.0
      }
    }
  end

  @doc """
  动量切片 3b（Hello 52）：机械撞击瞬时事件（键 `{:mechanical_impact, id}`，source = 2）。
  用于广播石弹砸墙、护盾挡弹与〈破〉击碎等瞬时机械冲击；不进能量账目，仅作客户端撞击粒子/波纹呈现驱动。
  能量 `impact_mj <= 0` 时返回空 map。
  """
  @spec mechanical_impact(
          {non_neg_integer(), non_neg_integer()},
          {number(), number(), number()},
          number(),
          non_neg_integer(),
          non_neg_integer(),
          number()
        ) :: t()
  def mechanical_impact(_id, _center, _radius_m, impact_mj, _t0_us, _temperature_k \\ 0.0)

  def mechanical_impact(_id, _center, _radius_m, impact_mj, _t0_us, _temperature_k)
      when not is_integer(impact_mj) or impact_mj <= 0,
      do: %{}

  def mechanical_impact(id, {x, y, z}, radius_m, impact_mj, t0_us, temperature_k) do
    %{
      {:mechanical_impact, id} => %{
        t0_us: t0_us,
        center: {x * 1.0, y * 1.0, z * 1.0},
        radius_m: max(radius_m * 1.0, 0.25),
        energy_mj: impact_mj,
        temperature_k: max(temperature_k * 1.0, 0.0)
      }
    }
  end
end
