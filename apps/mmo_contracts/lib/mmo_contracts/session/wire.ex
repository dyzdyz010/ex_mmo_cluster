defmodule MmoContracts.Session.Wire do
  @moduledoc "M1 共用大端字段读写；仅网络解码入口把不合法字节转为错误。无连接或输入槽状态。"
  import Bitwise
  alias MmoContracts.Session

  @profile_fields ~w(radius half_height speed acceleration braking air_braking friction braking_friction_factor air_control gravity jump_speed step_height snap_distance skin slope_radians mass_kg ground_slide_friction air_drag_coeff max_speed_mps)a
  @profile Enum.map(@profile_fields, &{&1, :profile_f64}) ++ [fixed_hz: {:constant, :u16, 60}]
  @identity [session_epoch: :u64, scene_id: :u64, scene_epoch: :u64]
  @state [position: :vec3, velocity: :vec3, grounded: :bool, yaw: :u16]
  @u32_max 0xFFFF_FFFF
  @u64_max 0xFFFF_FFFF_FFFF_FFFF
  @max_linear_vel_mps 60.0
  @max_revolute_omega_rad_s 20.0
  @max_revolute_angle0_rad 100.0
  @unit_axis_tol 1.0e-3

  @doc "Profile 浮点区字节数（不含末尾 2 字节 fixed_hz），供配置加载与测试推导，不写死数字。"
  def profile_float_bytes, do: length(@profile_fields) * 8

  @doc "Profile 声明顺序的浮点字段名列表。"
  def profile_fields, do: @profile_fields

  @doc "信任边界一次校验 Profile 物理域合法性；非法则抛出 MatchError。"
  def valid_profile!(%Session.Profile{
        speed: speed,
        mass_kg: mass_kg,
        ground_slide_friction: friction,
        air_drag_coeff: drag,
        max_speed_mps: max_speed,
        fixed_hz: 60
      }) do
    true =
      is_float(mass_kg) and mass_kg > 0.0 and
        is_float(friction) and friction >= 0.0 and
        is_float(drag) and drag >= 0.0 and
        is_float(max_speed) and max_speed > speed

    :ok
  end

  @doc "合法不可变消息编码为完整 M1 envelope；不含 stream purpose/长度。"
  def encode(domain, messages, %{__struct__: module} = value) do
    {kind, {^module, fields}} = Enum.find(messages, fn {_, {m, _}} -> m == module end)

    body = IO.iodata_to_binary(write_fields(fields, value))
    {:ok, <<255, 1::16, domain, kind, byte_size(body)::32, body::binary>>}
  end

  @doc "一次网络边界解析；未知版本/领域/kind、长度或字段错误统一拒绝，不返回部分值。"
  def decode(domain, bytes, messages, accept) do
    try do
      <<255, 1::16, ^domain, kind, size::32, body::binary-size(size)>> = bytes
      {module, fields} = Map.fetch!(messages, kind)
      {value, <<>>} = read_fields(fields, body, module)

      case accept.(value) do
        {:error, _} = error -> error
        _ -> {:ok, value}
      end
    rescue
      _ in [MatchError, FunctionClauseError, KeyError, ArgumentError, ErlangError] ->
        {:error, :invalid_m1_message}
    end
  end

  @doc "19 个 profile f64 按声明顺序导出（154 字节）；两种零都规范为 +0，末尾固定 60Hz。"
  def encode_profile(%Session.Profile{} = profile) do
    IO.iodata_to_binary(write(:profile, profile))
  end

  @doc "profile 与阻挡元数据的 SHA256 身份；第二参为原始 32 字节（Hello 50 升为 v2 前缀）。"
  def profile_id(profile, <<blocking_hash::binary-size(32)>>) do
    :crypto.hash(:sha256, ["voxim-profile-v2\n", encode_profile(profile), blocking_hash])
  end

  defp write_fields(fields, value),
    do: Enum.map(fields, fn {key, type} -> write(type, Map.fetch!(value, key)) end)

  defp read_fields(fields, bytes, module) do
    {pairs, rest} =
      Enum.map_reduce(fields, bytes, fn {key, type}, input ->
        {value, tail} = read(type, input)
        {{key, value}, tail}
      end)

    {struct!(module, pairs), rest}
  end

  defp write(:u8, value), do: <<value::unsigned-big-8>>
  defp write(:u16, value), do: <<value::unsigned-big-16>>
  defp write(:u32, value), do: <<value::unsigned-big-32>>

  defp write(:u64, value) when is_integer(value) and value >= 0 and value <= @u64_max,
    do: <<value::unsigned-big-64>>

  defp write(:i32, value), do: <<value::signed-big-32>>
  defp write(:i64, value), do: <<value::signed-big-64>>
  defp write(:f64, value), do: <<value::float-big-64>>
  defp write(:profile_f64, value), do: write(:f64, if(value == 0, do: 0.0, else: value))
  defp write(:axis, value), do: <<value::signed-big-16>>
  defp write(:bool, value), do: <<value>>
  defp write(:seq, value), do: write(:u32, value)
  defp write(:reason, value), do: write(:u16, value)
  defp write({:constant, type, expected}, expected), do: write(type, expected)
  defp write(:hash, <<value::binary-size(32)>>), do: value
  defp write(:utf8, value), do: [<<byte_size(value)::16>>, value]
  defp write(:bytes, value), do: [<<byte_size(value)::32>>, value]
  defp write(:coord, {x, y, z}), do: [write(:i32, x), write(:i32, y), write(:i32, z)]
  defp write(:vec3, {x, y, z}), do: [write(:f64, x), write(:f64, y), write(:f64, z)]
  defp write({:struct, _module, fields}, value), do: write_fields(fields, value)
  defp write(:identity, value), do: write_fields(@identity, value)
  defp write(:state, value), do: write_fields(@state, value)
  defp write(:profile, value), do: write_fields(@profile, value)
  defp write(:region, {coord, bytes}), do: [write(:coord, coord), write(:bytes, bytes)]

  # Hello 55（动量切片 4b）：结构运动学碰撞体（小端，61 / 101 / 141 B）与增量操作（remove 13 B / set 62 / 102 / 142 B）。
  defp write(:solid, %MmoContracts.Voxel.SolidCollider{} = solid),
    do: encode_solid_payload!(solid)

  defp write(:solid, other),
    do: raise(ArgumentError, "非法 SolidCollider：#{inspect(other)}")

  defp write(:solid_op, %MmoContracts.Voxel.SolidOp{op: :remove, seq: seq, n: n} = op) do
    unless valid_solid_id?(seq, n) do
      raise ArgumentError, "非法 SolidOp(:remove)：#{inspect(op)}"
    end

    <<0::8, seq::unsigned-little-64, n::unsigned-little-32>>
  end

  defp write(:solid_op, %MmoContracts.Voxel.SolidOp{op: :set} = op),
    do: <<1::8, encode_solid_payload!(op)::binary>>

  defp write(:solid_op, other),
    do: raise(ArgumentError, "非法 SolidOp：#{inspect(other)}")

  defp write({:array, count_type, type}, values) when type in [:solid, :solid_op] do
    encoded = Enum.map(values, &write(type, &1))

    unless strictly_ascending?(Enum.map(values, &{&1.seq, &1.n})) do
      raise ArgumentError, "solid 序列未按 {seq, n} 严格升序排列"
    end

    [write(count_type, length(values)), encoded]
  end

  defp write({:array, count_type, type}, values),
    do: [write(count_type, length(values)), Enum.map(values, &write(type, &1))]

  defp read(:u8, <<value::unsigned-big-8, rest::binary>>), do: {value, rest}
  defp read(:u16, <<value::unsigned-big-16, rest::binary>>), do: {value, rest}
  defp read(:u32, <<value::unsigned-big-32, rest::binary>>), do: {value, rest}
  defp read(:u64, <<value::unsigned-big-64, rest::binary>>), do: {value, rest}
  defp read(:i32, <<value::signed-big-32, rest::binary>>), do: {value, rest}
  defp read(:i64, <<value::signed-big-64, rest::binary>>), do: {value, rest}

  defp read(:f64, <<bits::64, rest::binary>>)
       when (bits &&& 0x7FF0000000000000) != 0x7FF0000000000000 do
    <<value::float-big-64>> = <<bits::64>>
    {value, rest}
  end

  defp read(:profile_f64, <<bits::64, _::binary>> = bytes) when bits != 0x8000000000000000,
    do: read(:f64, bytes)

  defp read(:axis, <<value::signed-big-16, rest::binary>>) when value >= -32767, do: {value, rest}
  defp read(:bool, <<value, rest::binary>>) when value in [0, 1], do: {value, rest}
  defp read(:seq, <<value::32, rest::binary>>) when value > 0, do: {value, rest}
  defp read(:reason, <<value::16, rest::binary>>) when value in 1..12, do: {value, rest}

  defp read({:constant, type, expected}, bytes) do
    {^expected, rest} = read(type, bytes)
    {expected, rest}
  end

  defp read(:hash, <<value::binary-size(32), rest::binary>>), do: {value, rest}

  defp read(:utf8, <<size::16, value::binary-size(size), rest::binary>>) do
    true = String.valid?(value)
    {value, rest}
  end

  defp read(:bytes, <<size::32, value::binary-size(size), rest::binary>>), do: {value, rest}

  defp read(:coord, <<x::signed-big-32, y::signed-big-32, z::signed-big-32, rest::binary>>),
    do: {{x, y, z}, rest}

  defp read(:vec3, bytes) do
    {x, bytes} = read(:f64, bytes)
    {y, bytes} = read(:f64, bytes)
    {z, bytes} = read(:f64, bytes)
    {{x, y, z}, bytes}
  end

  defp read({:struct, module, fields}, bytes), do: read_fields(fields, bytes, module)
  defp read(:identity, bytes), do: read_fields(@identity, bytes, Session.Identity)
  defp read(:state, bytes), do: read_fields(@state, bytes, Session.State)
  defp read(:profile, bytes), do: read_fields(@profile, bytes, Session.Profile)

  defp read(:region, bytes) do
    {coord, bytes} = read(:coord, bytes)
    {payload, rest} = read(:bytes, bytes)
    {{coord, payload}, rest}
  end

  # Hello 55（动量切片 4b）：小端解出运动学结构碰撞体（61 / 101 / 141 B）与增量操作（13 / 62 / 102 / 142 B）。
  # float-little-64 自动拒绝 NaN/±Inf，并校 seq >= 1、half > 0、motion_kind ∈ 0..2 与运动学物理域。
  defp read(:solid, bytes) do
    {fields, rest} = decode_solid_payload(bytes)
    {struct!(MmoContracts.Voxel.SolidCollider, fields), rest}
  end

  defp read(
         :solid_op,
         <<0::8, seq::unsigned-little-64, n::unsigned-little-32, rest::binary>>
       )
       when seq >= 1 do
    {%MmoContracts.Voxel.SolidOp{op: :remove, seq: seq, n: n}, rest}
  end

  defp read(:solid_op, <<1::8, bytes::binary>>) do
    {fields, rest} = decode_solid_payload(bytes)
    {struct!(MmoContracts.Voxel.SolidOp, Map.put(fields, :op, :set)), rest}
  end

  defp read({:array, count_type, type}, bytes) do
    {count, bytes} = read(count_type, bytes)
    read_array(count, type, bytes, [])
  end

  defp read_array(0, _type, bytes, acc), do: {Enum.reverse(acc), bytes}

  defp read_array(count, type, bytes, acc) do
    {value, rest} = read(type, bytes)
    read_array(count - 1, type, rest, [value | acc])
  end

  defp encode_solid_payload!(
         %{
           seq: seq,
           n: n,
           center_m: {cx, cy, cz},
           half_m: {hx, hy, hz},
           motion_kind: motion_kind
         } = solid
       ) do
    unless valid_solid_id?(seq, n) and valid_vec3?({cx, cy, cz}) and
             valid_positive_vec3?({hx, hy, hz}) do
      raise ArgumentError, "非法 SolidCollider/SolidOp 前缀：#{inspect(solid)}"
    end

    prefix =
      <<seq::unsigned-little-64, n::unsigned-little-32, cx::float-little-64, cy::float-little-64,
        cz::float-little-64, hx::float-little-64, hy::float-little-64, hz::float-little-64>>

    case motion_kind do
      :static ->
        <<prefix::binary, 0::8>>

      :linear ->
        vel = solid.vel_mps
        t0_us = solid.t0_us
        t1_us = solid.t1_us

        unless valid_linear_vel?(vel) and valid_time_interval?(t0_us, t1_us) do
          raise ArgumentError, "非法 linear SolidCollider/SolidOp：#{inspect(solid)}"
        end

        {vx, vy, vz} = vel

        <<prefix::binary, 1::8, vx::float-little-64, vy::float-little-64, vz::float-little-64,
          t0_us::unsigned-little-64, t1_us::unsigned-little-64>>

      :revolute ->
        arm = solid.arm_m
        axis = solid.axis
        angle0 = solid.angle0_rad
        omega = solid.omega_rad_s
        t0_us = solid.t0_us
        t1_us = solid.t1_us

        unless valid_vec3?(arm) and valid_unit_axis?(axis) and
                 is_number(angle0) and abs(angle0) <= @max_revolute_angle0_rad and
                 is_number(omega) and abs(omega) <= @max_revolute_omega_rad_s and
                 valid_time_interval?(t0_us, t1_us) do
          raise ArgumentError, "非法 revolute SolidCollider/SolidOp：#{inspect(solid)}"
        end

        {rx, ry, rz} = arm
        {ax, ay, az} = axis

        <<prefix::binary, 2::8, rx::float-little-64, ry::float-little-64, rz::float-little-64,
          ax::float-little-64, ay::float-little-64, az::float-little-64, angle0::float-little-64,
          omega::float-little-64, t0_us::unsigned-little-64, t1_us::unsigned-little-64>>

      _ ->
        raise ArgumentError, "未知 SolidCollider/SolidOp motion_kind：#{inspect(solid)}"
    end
  end

  defp encode_solid_payload!(other),
    do: raise(ArgumentError, "非法 SolidCollider/SolidOp：#{inspect(other)}")

  defp decode_solid_payload(
         <<seq::unsigned-little-64, n::unsigned-little-32, cx::float-little-64,
           cy::float-little-64, cz::float-little-64, hx::float-little-64, hy::float-little-64,
           hz::float-little-64, motion_kind::8, rest::binary>>
       )
       when seq >= 1 and hx > 0.0 and hy > 0.0 and hz > 0.0 do
    base = %{
      seq: seq,
      n: n,
      center_m: {cx, cy, cz},
      half_m: {hx, hy, hz},
      motion_kind: :static
    }

    decode_solid_motion(motion_kind, base, rest)
  end

  defp decode_solid_motion(0, base, rest), do: {base, rest}

  defp decode_solid_motion(
         1,
         base,
         <<vx::float-little-64, vy::float-little-64, vz::float-little-64,
           t0_us::unsigned-little-64, t1_us::unsigned-little-64, rest::binary>>
       ) do
    true = t1_us >= t0_us and valid_linear_vel?({vx, vy, vz})

    {Map.merge(base, %{
       motion_kind: :linear,
       vel_mps: {vx, vy, vz},
       t0_us: t0_us,
       t1_us: t1_us
     }), rest}
  end

  defp decode_solid_motion(
         2,
         base,
         <<rx::float-little-64, ry::float-little-64, rz::float-little-64, ax::float-little-64,
           ay::float-little-64, az::float-little-64, angle0_rad::float-little-64,
           omega_rad_s::float-little-64, t0_us::unsigned-little-64, t1_us::unsigned-little-64,
           rest::binary>>
       ) do
    true =
      t1_us >= t0_us and
        valid_unit_axis?({ax, ay, az}) and
        abs(angle0_rad) <= @max_revolute_angle0_rad and
        abs(omega_rad_s) <= @max_revolute_omega_rad_s

    {Map.merge(base, %{
       motion_kind: :revolute,
       arm_m: {rx, ry, rz},
       axis: {ax, ay, az},
       angle0_rad: angle0_rad,
       omega_rad_s: omega_rad_s,
       t0_us: t0_us,
       t1_us: t1_us
     }), rest}
  end

  defp valid_solid_id?(seq, n),
    do:
      is_integer(seq) and seq >= 1 and seq <= @u64_max and is_integer(n) and n >= 0 and
        n <= @u32_max

  defp valid_vec3?({x, y, z}), do: is_number(x) and is_number(y) and is_number(z)
  defp valid_vec3?(_), do: false

  defp valid_positive_vec3?({x, y, z}),
    do: is_number(x) and is_number(y) and is_number(z) and x > 0.0 and y > 0.0 and z > 0.0

  defp valid_time_interval?(t0_us, t1_us),
    do:
      is_integer(t0_us) and t0_us >= 0 and t0_us <= @u64_max and
        is_integer(t1_us) and t1_us >= t0_us and t1_us <= @u64_max

  defp valid_linear_vel?({vx, vy, vz})
       when is_number(vx) and is_number(vy) and is_number(vz) do
    abs(vx) <= @max_linear_vel_mps and
      abs(vy) <= @max_linear_vel_mps and
      abs(vz) <= @max_linear_vel_mps and
      :math.sqrt(vx * vx + vy * vy + vz * vz) <= @max_linear_vel_mps
  end

  defp valid_linear_vel?(_), do: false

  defp valid_unit_axis?({ax, ay, az})
       when is_number(ax) and is_number(ay) and is_number(az) do
    abs(ax) <= 2.0 and abs(ay) <= 2.0 and abs(az) <= 2.0 and
      abs(:math.sqrt(ax * ax + ay * ay + az * az) - 1.0) <= @unit_axis_tol
  end

  defp valid_unit_axis?(_), do: false

  defp strictly_ascending?(values),
    do: Enum.chunk_every(values, 2, 1, :discard) |> Enum.all?(fn [a, b] -> a < b end)

  @doc "校验序列严格递增（无重复、无乱序）；供线协议解码边界断言，不满足时抛出 MatchError。"
  def ordered!(values), do: true = strictly_ascending?(values)
end
