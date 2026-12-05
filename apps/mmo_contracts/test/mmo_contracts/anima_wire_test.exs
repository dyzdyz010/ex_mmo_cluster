defmodule MmoContracts.AnimaWireTest do
  @moduledoc """
  只测试（Test-only）：Hello 47 灵炁场与聚灵石（材料 91）线协议——`0x7E` 属性行 flags 位 4（`16`）的
  24 字节灵炁后缀（地标灵炁量 `anima_j` f64、地标时刻 `anima_at_us` u64、静息量 `anima_rest_j` f64）。

  - **样本来源**：全部手写大端字节（IEEE 754 binary64），不由编码器生成；与客户端 C++ 单测逐字节对拍。
  - **边界**：纯协议编码/解码测试（`:t0`，`async: true`），不启动 World、数据库或网络。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.{Session, Voxel}

  @digest :binary.copy(<<0x11>>, 32)

  # 样本 1：聚灵石宏格（材料 91 = 0x005b，微格原点 (8, 16, -24)），300 K，
  # 灵炁 a0_j = 250_000.0、at_us = 1_000_000_000、rest_j = 1_000_000.0；flags = 16 (0x10)，总长 153 B。
  @anima_stone_hex "7e" <>
                     "0000000000000000" <>
                     "000000000000002a" <>
                     "0000000000000008" <>
                     "0000000000000010" <>
                     "ffffffffffffffe8" <>
                     "00" <>
                     "0000000000000000" <>
                     "0000000000000000" <>
                     "00000000" <>
                     "005b" <>
                     "4059000000000000" <>
                     "4059000000000000" <>
                     "4020000000000000" <>
                     String.duplicate("11", 32) <>
                     "10" <>
                     "4072c00000000000" <>
                     "410e848000000000" <>
                     "000000003b9aca00" <>
                     "412e848000000000"

  # 样本 2：蓄能石宏格（材料 42 = 0x002a，微格原点 (8, 16, -24)），300 K，
  # 电源（2.5 MJ、24 V、-12.5 A）24 B 在前 + 灵炁（1_500.0 J、at_us 1_000_000_000、rest_j 2_000.0 J）24 B 在后；
  # flags = 8 + 16 = 24 (0x18)，总长 177 B。
  @battery_and_anima_hex "7e" <>
                           "0000000000000000" <>
                           "000000000000002a" <>
                           "0000000000000008" <>
                           "0000000000000010" <>
                           "ffffffffffffffe8" <>
                           "00" <>
                           "0000000000000000" <>
                           "0000000000000000" <>
                           "00000000" <>
                           "002a" <>
                           "4059000000000000" <>
                           "4059000000000000" <>
                           "4020000000000000" <>
                           String.duplicate("11", 32) <>
                           "18" <>
                           "4072c00000000000" <>
                           "414312d000000000" <>
                           "4038000000000000" <>
                           "c029000000000000" <>
                           "4097700000000000" <>
                           "000000003b9aca00" <>
                           "409f400000000000"

  defp base_row(material) do
    %{
      request_id: 0,
      seq: 42,
      micro: {8, 16, -24},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: material,
      hp: 100.0,
      max_hp: 100.0,
      defense: 8.0,
      digest: @digest,
      flags: 0,
      temperature_kelvin: 300.0
    }
  end

  defp encode_row(row) do
    {:ok, packet} = Voxel.Codec.encode({:voxel_property_state, row})
    IO.iodata_to_binary(packet)
  end

  test "1. 聚灵石宏格（材料 91）：flags 位 4（0x10），末尾 24 B 灵炁后缀，总长 153 B 逐字节等于手写 hex" do
    expected = Base.decode16!(@anima_stone_hex, case: :lower)
    assert byte_size(expected) == 153

    encoded =
      encode_row(
        Map.merge(base_row(91), %{
          anima_j: 250_000.0,
          anima_at_us: 1_000_000_000,
          anima_rest_j: 1_000_000.0
        })
      )

    assert encoded == expected
    assert binary_part(encoded, 120, 1) == <<16>>
    assert Base.encode16(encoded, case: :lower) == @anima_stone_hex

    # 省略 :anima_at_us 时默认编码为 0（静息满格惯例）。
    resting =
      encode_row(Map.merge(base_row(91), %{anima_j: 1_000_000.0, anima_rest_j: 1_000_000.0}))

    assert byte_size(resting) == 153

    assert binary_part(resting, 129, 24) ==
             <<1_000_000.0::float-64, 0::64, 1_000_000.0::float-64>>
  end

  test "2. 电源与灵炁后缀同时存在（蓄能石 42）：flags 24（0x18），电源 24 B 在前、灵炁 24 B 在后，总长 177 B" do
    expected = Base.decode16!(@battery_and_anima_hex, case: :lower)
    assert byte_size(expected) == 177

    encoded =
      encode_row(
        Map.merge(base_row(42), %{
          stored_j: 2_500_000.0,
          source_emf_v: 24.0,
          source_current_a: -12.5,
          anima_j: 1_500.0,
          anima_at_us: 1_000_000_000,
          anima_rest_j: 2_000.0
        })
      )

    assert encoded == expected
    assert binary_part(encoded, 120, 1) == <<24>>
    assert Base.encode16(encoded, case: :lower) == @battery_and_anima_hex
  end

  test "3. 删除位与灵炁后缀互不干扰：flags 17（0x11）" do
    removed =
      encode_row(
        Map.merge(base_row(91), %{
          flags: 1,
          anima_j: 250_000.0,
          anima_at_us: 1_000_000_000,
          anima_rest_j: 1_000_000.0
        })
      )

    assert byte_size(removed) == 153
    assert binary_part(removed, 120, 1) == <<17>>

    assert binary_part(removed, 129, 24) ==
             <<250_000.0::float-64, 1_000_000_000::64, 1_000_000.0::float-64>>
  end

  test "4. 无 :anima_j 字段时与旧版逐字节相同：总长 129 B，flags 位 4 为 0" do
    plain = encode_row(base_row(91))
    assert byte_size(plain) == 129
    assert binary_part(plain, 120, 1) == <<0>>
    assert binary_part(plain, 121, 8) == <<300.0::float-64>>
  end

  test "5. Hello 59 通过，Hello 45 / 46 / 47 / 48 / 49 / 53 / 54 / 55 / 56 / 57 在线边界拒绝" do
    assert Session.Codec.protocol_version() == 59
    hello = %Session.Hello{protocol_version: 59, kernel_id: <<1::256>>, profile_id: <<2::256>>}
    {:ok, packet} = Session.Codec.encode(hello)
    bytes = IO.iodata_to_binary(packet)
    <<prefix::binary-size(9), 59::16, tail::binary>> = bytes

    assert {:ok, ^hello} = Session.Codec.decode(bytes)

    for old <- [45, 46, 47, 48, 49, 53, 54, 55, 56, 57, 58] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<old::16>> <> tail)
    end
  end
end
