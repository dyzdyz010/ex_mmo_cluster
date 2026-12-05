defmodule MmoContracts.MarketWireTest do
  @moduledoc """
  只测试（T0 协议层，经济切片 E3）：手写跨端字节 golden 验证 Hello 48 与
  MarketQuery(23) / MarketView(24) / MarketAction(25) / MarketResult(26)，
  不以自编码自解码代替线契约；既有 G0 31 个冻结字节样本与 1..22 保持原样通过。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session

  @identity %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @hub "qinglan_market"

  # MarketQuery(kind=23):
  # identity(24B) + request_id(8B=42) + hub_id(2B+14B) + asset_kind(1B=1) + asset_id(4B=16)
  # body = 24 + 8 + 16 + 1 + 4 = 53B
  @market_query <<
    255,
    1::16,
    1,
    23,
    53::32,
    1::64,
    2::64,
    3::64,
    42::64,
    byte_size(@hub)::16,
    @hub::binary,
    1::8,
    16::32
  >>

  # MarketOrderEntry = order_id(8B)+side(1B)+asset_kind(1B)+asset_id(4B)+unit_pack(8B)+unit_price(8B)+qty_remaining(8B)+owner_kind(1B)+expires_at_ms(8B) = 47B
  # MarketDeliveryEntry = delivery_id(8B)+asset_kind(1B)+asset_id(4B)+amount(8B)+source_kind(1B) = 22B
  # MarketView(kind=24):
  # identity(24B) + request_id(8B=42) + hub_id(16B)
  # + buy_orders(2B + 47B) + sell_orders(2B + 0) + my_orders(2B + 0) + deliveries(2B + 22B)
  # + broker_fee_bps(2B=150) + sales_tax_bps(2B=250)
  # body = 24+8+16 + 49 + 2 + 2 + 24 + 2 + 2 = 129B
  @market_view <<
    255,
    1::16,
    1,
    24,
    129::32,
    1::64,
    2::64,
    3::64,
    42::64,
    byte_size(@hub)::16,
    @hub::binary,
    1::16,
    101::64,
    1::8,
    1::8,
    16::32,
    4096::64,
    35::64,
    20::64,
    2::8,
    1_700_000_000_000::64,
    0::16,
    0::16,
    1::16,
    501::64,
    1::8,
    16::32,
    8192::64,
    1::8,
    150::16,
    250::16
  >>

  # MarketAction(kind=25):
  # identity(24B) + request_id(8B=43) + hub_id(16B) + action(1B=1 place_buy)
  # + order_id(8B=0) + asset_kind(1B=1) + asset_id(4B=16) + unit_price(8B=40) + quantity(8B=10)
  # body = 24+8+16+1+8+1+4+8+8 = 78B
  @market_action <<
    255,
    1::16,
    1,
    25,
    78::32,
    1::64,
    2::64,
    3::64,
    43::64,
    byte_size(@hub)::16,
    @hub::binary,
    1::8,
    0::64,
    1::8,
    16::32,
    40::64,
    10::64
  >>

  # MarketResult(kind=26):
  # identity(24B) + request_id(8B=43) + status(1B=0 ok) + reason(2B+2B="ok")
  # + order_id(8B=101) + filled_qty(8B=10) + balance(8B=12000) + world_seq(8B=600)
  # body = 24+8+1+4+8+8+8+8 = 69B
  @market_result <<
    255,
    1::16,
    1,
    26,
    69::32,
    1::64,
    2::64,
    3::64,
    43::64,
    0::8,
    2::16,
    "ok",
    101::64,
    10::64,
    12_000::64,
    600::64
  >>

  test "Hello 60 保留区域订单簿市场能力（Hello 48 引入）并拒绝旧版 Hello 57 / 56 / 55 / 54 / 53 / 49 / 48 / 47" do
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
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<47::16>> <> tail)
  end

  test "MarketQuery / MarketView / MarketAction / MarketResult 手写字节 golden 逐字节一致" do
    assert {:ok, q} = Session.Codec.decode(@market_query)

    assert q == %Session.MarketQuery{
             identity: @identity,
             request_id: 42,
             hub_id: @hub,
             asset_kind: 1,
             asset_id: 16
           }

    assert {:ok, eq} = Session.Codec.encode(q)
    assert IO.iodata_to_binary(eq) == @market_query

    assert {:ok, v} = Session.Codec.decode(@market_view)

    assert v == %Session.MarketView{
             identity: @identity,
             request_id: 42,
             hub_id: @hub,
             buy_orders: [
               %Session.MarketOrderEntry{
                 order_id: 101,
                 side: 1,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_pack: 4096,
                 unit_price: 35,
                 qty_remaining: 20,
                 owner_kind: 2,
                 expires_at_ms: 1_700_000_000_000
               }
             ],
             sell_orders: [],
             my_orders: [],
             deliveries: [
               %Session.MarketDeliveryEntry{
                 delivery_id: 501,
                 asset_kind: 1,
                 asset_id: 16,
                 amount: 8192,
                 source_kind: 1
               }
             ],
             broker_fee_bps: 150,
             sales_tax_bps: 250
           }

    assert {:ok, ev} = Session.Codec.encode(v)
    assert IO.iodata_to_binary(ev) == @market_view

    assert {:ok, a} = Session.Codec.decode(@market_action)

    assert a == %Session.MarketAction{
             identity: @identity,
             request_id: 43,
             hub_id: @hub,
             action: 1,
             order_id: 0,
             asset_kind: 1,
             asset_id: 16,
             unit_price: 40,
             quantity: 10
           }

    assert {:ok, ea} = Session.Codec.encode(a)
    assert IO.iodata_to_binary(ea) == @market_action

    assert {:ok, r} = Session.Codec.decode(@market_result)

    assert r == %Session.MarketResult{
             identity: @identity,
             request_id: 43,
             status: 0,
             reason: "ok",
             order_id: 101,
             filled_qty: 10,
             balance: 12_000,
             world_seq: 600
           }

    assert {:ok, er} = Session.Codec.encode(r)
    assert IO.iodata_to_binary(er) == @market_result
  end

  test "非法枚举、空 hub_id、截断与尾字节显式拒绝" do
    empty_hub_query =
      <<255, 1::16, 1, 23, 39::32, 1::64, 2::64, 3::64, 42::64, 0::16, 0::8, 0::32>>

    bad_action =
      <<255, 1::16, 1, 25, 78::32, 1::64, 2::64, 3::64, 43::64, byte_size(@hub)::16, @hub::binary,
        7::8, 0::64, 1::8, 16::32, 40::64, 10::64>>

    bad_status =
      <<255, 1::16, 1, 26, 69::32, 1::64, 2::64, 3::64, 43::64, 3::8, 2::16, "ok", 101::64,
        10::64, 0::64, 0::64>>

    for bad <- [
          empty_hub_query,
          bad_action,
          bad_status,
          binary_part(@market_query, 0, byte_size(@market_query) - 1),
          @market_query <> <<0>>,
          binary_part(@market_view, 0, byte_size(@market_view) - 1),
          @market_view <> <<0>>,
          binary_part(@market_action, 0, byte_size(@market_action) - 1),
          @market_action <> <<0>>,
          binary_part(@market_result, 0, byte_size(@market_result) - 1),
          @market_result <> <<0>>
        ] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(bad)
    end
  end
end
