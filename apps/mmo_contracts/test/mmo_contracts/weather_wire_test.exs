defmodule MmoContracts.WeatherWireTest do
  @moduledoc """
  只测试（2.1 协议层）：Hello 60、`:i64`、`Session.WorldClock`（kind 35，61 B）与
  `Session.WeatherFrame`（kind 36，324 B）的独立手算逐字节布局（防同型字段互换假绿）及信任边界拒收反例。
  """

  use ExUnit.Case, async: true
  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  defp id do
    %Session.Identity{session_epoch: 7, scene_id: 1, scene_epoch: 2}
  end

  # 所有字段取值互不相同，任何字段线序错位都会立即被逐字节布局断言抓出。
  defp sample(overrides \\ %{}) do
    struct!(
      Session.WeatherSample,
      Map.merge(
        %{
          month: 4,
          air_temperature_c: 12.5,
          precipitation_mm_per_h: 1.25,
          snow_share: 0.125,
          wind_direction_deg: 270.0,
          wind_speed_mps: 6.5,
          wind_gust_intensity: 0.25,
          cloud_coverage: 0.375,
          fog: 0.0625,
          dust: 0.03125,
          thunder_lightning: 0.5,
          season_phase: 0.75,
          season_spring: 0.5,
          season_summer: 0.25,
          season_autumn: 0.125,
          season_winter: 0.125,
          season_frost: 0.1875,
          season_aridity: 0.3125
        },
        overrides
      )
    )
  end

  defp encode_bin(msg) do
    {:ok, iodata} = Codec.encode(msg)
    IO.iodata_to_binary(iodata)
  end

  defp manual_sample_bytes(s) do
    <<s.month::8, s.air_temperature_c::float-big-64, s.precipitation_mm_per_h::float-big-64,
      s.snow_share::float-big-64, s.wind_direction_deg::float-big-64,
      s.wind_speed_mps::float-big-64, s.wind_gust_intensity::float-big-64,
      s.cloud_coverage::float-big-64, s.fog::float-big-64, s.dust::float-big-64,
      s.thunder_lightning::float-big-64, s.season_phase::float-big-64,
      s.season_spring::float-big-64, s.season_summer::float-big-64, s.season_autumn::float-big-64,
      s.season_winter::float-big-64, s.season_frost::float-big-64,
      s.season_aridity::float-big-64>>
  end

  test "Hello 60 接纳，Hello 59 及更旧版本拒绝" do
    assert Codec.protocol_version() == 60
    hello = %Session.Hello{protocol_version: 60, kernel_id: <<1::256>>, profile_id: <<2::256>>}
    packet = encode_bin(hello)
    assert {:ok, ^hello} = Codec.decode(packet)

    <<prefix::binary-size(9), 60::16, tail::binary>> = packet

    for old <- [59, 58, 57, 56, 55] do
      assert {:error, :invalid_m1_message} =
               Codec.decode(<<prefix::binary, old::16, tail::binary>>)
    end
  end

  test "WorldClock (kind 35) 精确字节布局（61 B）与负 i64 偏移往返" do
    msg = %Session.WorldClock{
      identity: id(),
      epoch_us: 1_792_972_800_000_000,
      game0_us: 21_600_000_000,
      day_duration_s: 4_200,
      offset_us: -3_600_000_000
    }

    packet = encode_bin(msg)

    # 9 B envelope + 24 B identity + 8 B epoch_us + 8 B game0_us + 4 B day_duration_s + 8 B offset_us = 61 B
    assert byte_size(packet) == 61

    expected =
      <<255, 1::16, 1, 35, 52::32, 7::64, 1::64, 2::64, 1_792_972_800_000_000::signed-big-64,
        21_600_000_000::signed-big-64, 4_200::unsigned-big-32, -3_600_000_000::signed-big-64>>

    assert packet == expected
    assert {:ok, ^msg} = Codec.decode(packet)
  end

  test "WeatherFrame (kind 36) 完整 324 B 手算二进制布局（全字段非对称区分）与往返" do
    from = sample()

    to =
      sample(%{
        month: 5,
        air_temperature_c: 14.25,
        precipitation_mm_per_h: 2.5,
        wind_direction_deg: 15.0,
        season_phase: 1.25
      })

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

    expected =
      <<255, 1::16, 1, 36, 315::32, 7::64, 1::64, 2::64, 0::8,
        1_793_000_000_000_000::signed-big-64, 1_793_000_030_000_000::signed-big-64,
        manual_sample_bytes(from)::binary, manual_sample_bytes(to)::binary>>

    assert packet == expected
    assert {:ok, ^msg} = Codec.decode(packet)
  end

  test "WorldClock 非法边界全部拒收" do
    base = %Session.WorldClock{
      identity: id(),
      epoch_us: 1_792_972_800_000_000,
      game0_us: 21_600_000_000,
      day_duration_s: 4_200,
      offset_us: 0
    }

    for bad <- [
          %{base | day_duration_s: 0},
          %{base | game0_us: -1},
          %{base | game0_us: 86_400_000_000}
        ] do
      assert {:error, :invalid_m1_message} = bad |> encode_bin() |> Codec.decode()
    end
  end

  test "WeatherFrame 非法边界、物理上界、帧跨度上限、NaN/Inf、截断与尾字节全部拒收" do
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
      # 单帧跨度超 24 小时拒收（防 C++ 差值溢出）
      %{base | t1_us: 1_000 + 86_400_000_001},
      %{base | from: sample(%{month: 0})},
      %{base | from: sample(%{month: 13})},
      %{base | from: sample(%{air_temperature_c: -100.1})},
      %{base | from: sample(%{air_temperature_c: 100.1})},
      %{base | from: sample(%{precipitation_mm_per_h: -0.01})},
      %{base | from: sample(%{precipitation_mm_per_h: 10_000.1})},
      %{base | from: sample(%{snow_share: -0.01})},
      %{base | from: sample(%{snow_share: 1.01})},
      %{base | from: sample(%{wind_direction_deg: -0.01})},
      %{base | from: sample(%{wind_direction_deg: 360.0})},
      %{base | from: sample(%{wind_speed_mps: -0.1})},
      %{base | from: sample(%{wind_speed_mps: 500.1})},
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
      assert {:error, :invalid_m1_message} = bad |> encode_bin() |> Codec.decode()
    end

    ok_packet = encode_bin(base)

    assert {:error, :invalid_m1_message} =
             Codec.decode(binary_part(ok_packet, 0, byte_size(ok_packet) - 1))

    assert {:error, :invalid_m1_message} = Codec.decode(ok_packet <> <<0>>)

    # 注入 IEEE 754 NaN / +Inf 到 from.air_temperature_c（偏移 9 + 24 + 1 + 16 + 1 = 51）
    <<head::binary-size(51), _::64, rest::binary>> = ok_packet

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<head::binary, 0x7FF8000000000000::64, rest::binary>>)

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<head::binary, 0x7FF0000000000000::64, rest::binary>>)
  end
end
