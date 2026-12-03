defmodule MmoContracts.WeatherWireTest do
  @moduledoc """
  只测试（2.1 协议层）：Hello 55、`:i64`、`Session.WorldClock`（kind 30）与 `Session.WeatherFrame`（kind 31）
  的往返编解码、确定性手算字节布局（供客户端 Voxim C++ 对拍）及信任边界拒收反例。
  """

  use ExUnit.Case, async: true
  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  defp id do
    %Session.Identity{session_epoch: 7, scene_id: 1, scene_epoch: 2}
  end

  defp sample(overrides \\ %{}) do
    struct!(
      Session.WeatherSample,
      Map.merge(
        %{
          month: 4,
          air_temperature_c: 12.5,
          precipitation_mm_per_h: 1.25,
          snow_share: 0.0,
          wind_direction_deg: 270.0,
          wind_speed_mps: 6.5,
          wind_gust_intensity: 0.25,
          cloud_coverage: 0.4,
          fog: 0.1,
          dust: 0.0,
          thunder_lightning: 0.05,
          season_phase: 0.25,
          season_spring: 0.6,
          season_summer: 0.4,
          season_autumn: 0.0,
          season_winter: 0.0,
          season_frost: 0.0,
          season_aridity: 0.1
        },
        overrides
      )
    )
  end

  defp encode_bin(msg) do
    {:ok, iodata} = Codec.encode(msg)
    IO.iodata_to_binary(iodata)
  end

  test "Hello 55 接纳，Hello 54 及更旧版本拒绝" do
    assert Codec.protocol_version() == 55
    hello = %Session.Hello{protocol_version: 55, kernel_id: <<1::256>>, profile_id: <<2::256>>}
    packet = encode_bin(hello)
    assert {:ok, ^hello} = Codec.decode(packet)

    <<prefix::binary-size(9), 55::16, tail::binary>> = packet
    assert {:error, :invalid_m1_message} = Codec.decode(<<prefix::binary, 54::16, tail::binary>>)
  end

  test "WorldClock (kind 30) 精确字节布局（61 B）与负 i64 偏移往返" do
    msg = %Session.WorldClock{
      identity: id(),
      epoch_us: 1_792_972_800_000_000,
      game0_us: 21_600_000_000,
      day_rate: 24,
      offset_us: -3_600_000_000
    }

    packet = encode_bin(msg)

    # 9 B envelope + 24 B identity + 8 B epoch_us + 8 B game0_us + 4 B day_rate + 8 B offset_us = 61 B
    assert byte_size(packet) == 61

    expected =
      <<255, 1::16, 1, 30, 52::32, 7::64, 1::64, 2::64, 1_792_972_800_000_000::signed-big-64,
        21_600_000_000::signed-big-64, 24::unsigned-big-32, -3_600_000_000::signed-big-64>>

    assert packet == expected
    assert {:ok, ^msg} = Codec.decode(packet)
  end

  test "WeatherFrame (kind 31) 精确字节布局（324 B）与往返" do
    from = sample()
    to = sample(%{month: 5, wind_direction_deg: 15.0, season_phase: 0.5})

    msg = %Session.WeatherFrame{
      identity: id(),
      source: 0,
      t0_us: 1_793_000_000_000_000,
      t1_us: 1_793_000_030_000_000,
      from: from,
      to: to
    }

    packet = encode_bin(msg)
    # 9 B envelope + 24 B identity + 1 B source + 16 B t0/t1 + 2 * 137 B sample = 324 B
    assert byte_size(packet) == 324
    assert <<255, 1::16, 1, 31, 315::32, _::binary>> = packet
    assert {:ok, ^msg} = Codec.decode(packet)
  end

  test "WorldClock 非法边界全部拒收" do
    base = %Session.WorldClock{
      identity: id(),
      epoch_us: 1_792_972_800_000_000,
      game0_us: 21_600_000_000,
      day_rate: 24,
      offset_us: 0
    }

    bad_cases = [
      %{base | day_rate: 0},
      %{base | game0_us: -1},
      %{base | game0_us: 86_400_000_000}
    ]

    for bad <- bad_cases do
      packet = encode_bin(bad)
      assert {:error, :invalid_m1_message} = Codec.decode(packet)
    end
  end

  test "WeatherFrame 非法边界、NaN/Inf、四季权重和偏离、截断与尾字节全部拒收" do
    base = %Session.WeatherFrame{
      identity: id(),
      source: 0,
      t0_us: 1_000,
      t1_us: 2_000,
      from: sample(),
      to: sample()
    }

    bad_frames = [
      %{base | source: 2},
      %{base | t1_us: 1_000},
      %{base | t1_us: 999},
      %{base | from: sample(%{month: 0})},
      %{base | from: sample(%{month: 13})},
      %{base | from: sample(%{air_temperature_c: -100.1})},
      %{base | from: sample(%{air_temperature_c: 100.1})},
      %{base | from: sample(%{precipitation_mm_per_h: -0.01})},
      %{base | from: sample(%{snow_share: -0.01})},
      %{base | from: sample(%{snow_share: 1.01})},
      %{base | from: sample(%{wind_direction_deg: -0.01})},
      %{base | from: sample(%{wind_direction_deg: 360.0})},
      %{base | from: sample(%{wind_speed_mps: -0.1})},
      %{base | from: sample(%{wind_gust_intensity: 1.1})},
      %{base | from: sample(%{cloud_coverage: 1.1})},
      %{base | from: sample(%{fog: -0.1})},
      %{base | from: sample(%{dust: 1.01})},
      %{base | from: sample(%{thunder_lightning: -0.01})},
      %{base | to: sample(%{season_phase: -0.01})},
      %{base | to: sample(%{season_phase: 4.0})},
      %{
        base
        | to:
            sample(%{
              season_spring: 0.5,
              season_summer: 0.4,
              season_autumn: 0.0,
              season_winter: 0.0
            })
      },
      %{base | to: sample(%{season_frost: 1.1})},
      %{base | to: sample(%{season_aridity: -0.1})}
    ]

    for bad <- bad_frames do
      packet = encode_bin(bad)
      assert {:error, :invalid_m1_message} = Codec.decode(packet)
    end

    # 截断与多余尾字节
    ok_packet = encode_bin(base)

    assert {:error, :invalid_m1_message} =
             Codec.decode(binary_part(ok_packet, 0, byte_size(ok_packet) - 1))

    assert {:error, :invalid_m1_message} = Codec.decode(ok_packet <> <<0>>)

    # 注入 IEEE 754 NaN 到 from.air_temperature_c（偏移 9 + 24 + 1 + 16 + 1 = 51）
    <<head::binary-size(51), _::64, rest::binary>> = ok_packet
    nan_packet = <<head::binary, 0x7FF8000000000000::64, rest::binary>>
    inf_packet = <<head::binary, 0x7FF0000000000000::64, rest::binary>>
    assert {:error, :invalid_m1_message} = Codec.decode(nan_packet)
    assert {:error, :invalid_m1_message} = Codec.decode(inf_packet)
  end
end
