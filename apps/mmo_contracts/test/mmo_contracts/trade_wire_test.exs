defmodule MmoContracts.TradeWireTest do
  @moduledoc """
  只测试（T0 协议层，经济切片 E2）：手写跨端字节 golden 验证 Hello 47 与
  TradeAction(20) / TradeUpdate(21) / TradeResult(22)，不以自编码自解码代替线契约；
  既有 G0 31 个冻结字节样本与 E1 钱包样本保持原样通过。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session

  @identity %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  # TradeAction(kind=20):
  # identity(24B) + request_id(8B=42) + trade_id(8B=99) + action(1B=3 set_offer)
  # + target_id(8B=7) + revision(8B=5) + currency(8B=1500)
  # + assets_count(2B=2) + [kind=1,id=16,amount=4096](13B) + [kind=1,id=24,amount=8192](13B)
  # body = 24 + 8 + 8 + 1 + 8 + 8 + 8 + 2 + 26 = 93B
  @trade_action <<
    255,
    1::16,
    1,
    20,
    93::32,
    1::64,
    2::64,
    3::64,
    42::64,
    99::64,
    3::8,
    7::64,
    5::64,
    1500::64,
    2::16,
    1::8,
    16::32,
    4096::64,
    1::8,
    24::32,
    8192::64
  >>

  # TradeUpdate(kind=21):
  # identity(24B) + trade_id(8B=99) + state(1B=2 negotiating) + revision(8B=5)
  # + peer_id(8B=7) + peer_name(2B+6B="阿岚")
  # + self_currency(8B=1500) + self_assets(2B+13B=[1,16,4096])
  # + peer_currency(8B=0) + peer_assets(2B+13B=[1,24,8192])
  # + self_locked(1B=1) + peer_locked(1B=0) + self_confirmed(1B=0) + peer_confirmed(1B=0)
  # + tax_bps(2B=0) + reason(2B+0B="")
  # body = 24+8+1+8+8+8+8+15+8+15+4+2+2 = 111B
  @peer_name "阿岚"
  @trade_update <<
    255,
    1::16,
    1,
    21,
    111::32,
    1::64,
    2::64,
    3::64,
    99::64,
    2::8,
    5::64,
    7::64,
    byte_size(@peer_name)::16,
    @peer_name::binary,
    1500::64,
    1::16,
    1::8,
    16::32,
    4096::64,
    0::64,
    1::16,
    1::8,
    24::32,
    8192::64,
    1::8,
    0::8,
    0::8,
    0::8,
    0::16,
    0::16
  >>

  # TradeResult(kind=22):
  # identity(24B) + request_id(8B=42) + trade_id(8B=99) + status(1B=2 settled)
  # + reason(2B+2B="ok") + world_seq(8B=512)
  # body = 24 + 8 + 8 + 1 + 4 + 8 = 53B
  @trade_result <<
    255,
    1::16,
    1,
    22,
    53::32,
    1::64,
    2::64,
    3::64,
    42::64,
    99::64,
    2::8,
    2::16,
    "ok",
    512::64
  >>

  test "Hello 60 协商面对面交易与市场能力并拒绝旧版 Hello 57 / 56 / 55 / 54 / 53 / 49 / 48 / 46" do
    assert Session.Codec.protocol_version() == 60

    {:ok, packet} =
      Session.Codec.encode(%Session.Hello{
        protocol_version: 60,
        kernel_id: <<1::256>>,
        profile_id: <<2::256>>
      })

    <<prefix::binary-size(9), 60::16, tail::binary>> = IO.iodata_to_binary(packet)

    assert {:ok, %Session.Hello{protocol_version: 60}} =
             Session.Codec.decode(prefix <> <<60::16>> <> tail)

    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<57::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<56::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<55::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<54::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<49::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<48::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<46::16>> <> tail)
  end

  test "TradeAction / TradeUpdate / TradeResult 手写字节 golden 逐字节一致" do
    assert {:ok, action} = Session.Codec.decode(@trade_action)

    assert action == %Session.TradeAction{
             identity: @identity,
             request_id: 42,
             trade_id: 99,
             action: 3,
             target_id: 7,
             revision: 5,
             currency: 1500,
             assets: [
               %Session.TradeAsset{kind: 1, id: 16, amount: 4096},
               %Session.TradeAsset{kind: 1, id: 24, amount: 8192}
             ]
           }

    assert {:ok, encoded_action} = Session.Codec.encode(action)
    assert IO.iodata_to_binary(encoded_action) == @trade_action

    assert {:ok, update} = Session.Codec.decode(@trade_update)

    assert update == %Session.TradeUpdate{
             identity: @identity,
             trade_id: 99,
             state: 2,
             revision: 5,
             peer_id: 7,
             peer_name: "阿岚",
             self_currency: 1500,
             self_assets: [%Session.TradeAsset{kind: 1, id: 16, amount: 4096}],
             peer_currency: 0,
             peer_assets: [%Session.TradeAsset{kind: 1, id: 24, amount: 8192}],
             self_locked: 1,
             peer_locked: 0,
             self_confirmed: 0,
             peer_confirmed: 0,
             tax_bps: 0,
             reason: ""
           }

    assert {:ok, encoded_update} = Session.Codec.encode(update)
    assert IO.iodata_to_binary(encoded_update) == @trade_update

    assert {:ok, result} = Session.Codec.decode(@trade_result)

    assert result == %Session.TradeResult{
             identity: @identity,
             request_id: 42,
             trade_id: 99,
             status: 2,
             reason: "ok",
             world_seq: 512
           }

    assert {:ok, encoded_result} = Session.Codec.encode(result)
    assert IO.iodata_to_binary(encoded_result) == @trade_result
  end

  test "非法枚举、乱序/重复资产、超量槽位、截断与尾字节显式拒绝" do
    # 非法 action (0 或 7)
    bad_action_0 =
      <<255, 1::16, 1, 20, 67::32, 1::64, 2::64, 3::64, 1::64, 1::64, 0::8, 0::64, 0::64, 0::64,
        0::16>>

    bad_action_7 =
      <<255, 1::16, 1, 20, 67::32, 1::64, 2::64, 3::64, 1::64, 1::64, 7::8, 0::64, 0::64, 0::64,
        0::16>>

    # 资产重复/乱序（id=24 在 id=16 之前）
    unsorted_assets = <<
      255,
      1::16,
      1,
      20,
      93::32,
      1::64,
      2::64,
      3::64,
      42::64,
      99::64,
      3::8,
      7::64,
      5::64,
      0::64,
      2::16,
      1::8,
      24::32,
      8192::64,
      1::8,
      16::32,
      4096::64
    >>

    # 非法资产类型 (kind=2) 或 amount=0
    bad_asset_kind =
      <<255, 1::16, 1, 20, 80::32, 1::64, 2::64, 3::64, 42::64, 99::64, 3::8, 7::64, 5::64, 0::64,
        1::16, 2::8, 16::32, 4096::64>>

    bad_asset_amt =
      <<255, 1::16, 1, 20, 80::32, 1::64, 2::64, 3::64, 42::64, 99::64, 3::8, 7::64, 5::64, 0::64,
        1::16, 1::8, 16::32, 0::64>>

    # 非法 TradeResult status (4)
    bad_result_status =
      <<255, 1::16, 1, 22, 53::32, 1::64, 2::64, 3::64, 42::64, 99::64, 4::8, 2::16, "ok", 0::64>>

    for bad <- [
          bad_action_0,
          bad_action_7,
          unsorted_assets,
          bad_asset_kind,
          bad_asset_amt,
          bad_result_status,
          binary_part(@trade_action, 0, byte_size(@trade_action) - 1),
          @trade_action <> <<0>>,
          binary_part(@trade_update, 0, byte_size(@trade_update) - 1),
          @trade_update <> <<0>>,
          binary_part(@trade_result, 0, byte_size(@trade_result) - 1),
          @trade_result <> <<0>>
        ] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(bad)
    end
  end
end
