defmodule MmoContracts.WalletWireTest do
  @moduledoc """
  只测试（T0 协议层）：手写字节 golden 验证 Hello 47 与 WalletQuery(18) / WalletState(19)，
  不以自编码自解码代替线契约；既有 G0 31 个冻结字节样本保持原样通过。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session

  @identity %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  # domain=1, kind=18, body=24(identity) + 8(request_id) = 32B
  @wallet_query <<255, 1::16, 1, 18, 32::32, 1::64, 2::64, 3::64, 42::64>>

  # domain=1, kind=19, body=24(identity) + 8(balance) + 8(revision) = 40B
  @wallet_state <<255, 1::16, 1, 19, 40::32, 1::64, 2::64, 3::64, 123_456::64, 7::64>>

  test "Hello 58 协商钱包能力并拒绝旧版 Hello 57 / 56 / 55 / 54 / 53 / 49 / 48 / 45" do
    assert Session.Codec.protocol_version() == 58

    {:ok, packet} =
      Session.Codec.encode(%Session.Hello{
        protocol_version: 58,
        kernel_id: <<1::256>>,
        profile_id: <<2::256>>
      })

    <<prefix::binary-size(9), 58::16, tail::binary>> = IO.iodata_to_binary(packet)

    assert {:ok, %Session.Hello{protocol_version: 58}} =
             Session.Codec.decode(prefix <> <<58::16>> <> tail)

    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<57::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<56::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<55::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<54::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<49::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<48::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<45::16>> <> tail)
  end

  test "WalletQuery 手写字节 golden 编解码逐字节一致" do
    assert {:ok, msg} = Session.Codec.decode(@wallet_query)
    assert msg == %Session.WalletQuery{identity: @identity, request_id: 42}
    assert {:ok, encoded} = Session.Codec.encode(msg)
    assert IO.iodata_to_binary(encoded) == @wallet_query
  end

  test "WalletState 手写字节 golden 编解码逐字节一致" do
    assert {:ok, msg} = Session.Codec.decode(@wallet_state)
    assert msg == %Session.WalletState{identity: @identity, balance: 123_456, revision: 7}
    assert {:ok, encoded} = Session.Codec.encode(msg)
    assert IO.iodata_to_binary(encoded) == @wallet_state
  end

  test "截断、尾字节、错误 domain 与长度不符显式拒绝" do
    for bad <- [
          binary_part(@wallet_query, 0, byte_size(@wallet_query) - 1),
          @wallet_query <> <<0>>,
          binary_part(@wallet_state, 0, byte_size(@wallet_state) - 1),
          @wallet_state <> <<0>>,
          <<255, 1::16, 2, 18, 32::32, 1::64, 2::64, 3::64, 42::64>>,
          <<255, 1::16, 1, 19, 32::32, 1::64, 2::64, 3::64, 123_456::64>>
        ] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(bad)
    end
  end
end
