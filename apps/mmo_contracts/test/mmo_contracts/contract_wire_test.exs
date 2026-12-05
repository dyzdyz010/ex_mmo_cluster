defmodule MmoContracts.ContractWireTest do
  @moduledoc """
  只测试（T0 协议层，经济切片 E4）：手写跨端字节 golden 验证 Hello 56 与
  ContractQuery(30) / ContractView(31) / ContractAction(32) / ContractResult(33)
  及 MarketDeliveryEntry.source_kind 5..7；不以自编码自解码代替线契约。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session

  @identity %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @hub "qinglan_market"
  @issuer_name "lin"

  # ContractQuery(kind=30):
  # identity(24B) + request_id(8B=77) + hub_id(2B+14B) + scope(1B=0) = 49B
  @contract_query <<
    255,
    1::16,
    1,
    30,
    49::32,
    1::64,
    2::64,
    3::64,
    77::64,
    byte_size(@hub)::16,
    @hub::binary,
    0::8
  >>

  # TradeAsset = kind(1B) + id(4B) + amount(8B) = 13B
  # ContractEntry:
  # contract_id(8B=901) + status(1B=1) + issuer_cid(8B=101) + issuer_name(2B+3B="lin")
  # + assignee_cid(8B=0) + offer_currency(8B=0) + ask_currency(8B=500)
  # + offer_assets(2B+13B) + ask_assets(2B+0B) + expires_at_ms(8B=1_750_000_000_000)
  # entry = 8+1+8+5+8+8+8+15+2+8 = 71B
  # ContractView(kind=31):
  # identity(24B) + request_id(8B=77) + hub_id(16B) + reputation_score(4B signed=-250)
  # + standing_tier(1B=2) + broker_fee_bps(2B=150) + sales_tax_bps(2B=250)
  # + guild_tax_bps(2B=500) + hub_org_share_bps(2B=2000)
  # + hub_org_balance(8B=8000) + guild_org_balance(8B=1200)
  # + contracts(2B + 71B)
  # body = 24+8+16+4+1+2+2+2+2+8+8+73 = 150B
  @contract_view <<
    255,
    1::16,
    1,
    31,
    150::32,
    1::64,
    2::64,
    3::64,
    77::64,
    byte_size(@hub)::16,
    @hub::binary,
    -250::signed-big-32,
    2::8,
    150::16,
    250::16,
    500::16,
    2000::16,
    8000::64,
    1200::64,
    1::16,
    901::64,
    1::8,
    101::64,
    byte_size(@issuer_name)::16,
    @issuer_name::binary,
    0::64,
    0::64,
    500::64,
    1::16,
    1::8,
    16::32,
    8192::64,
    0::16,
    1_750_000_000_000::64
  >>

  # ContractAction(kind=32):
  # identity(24B) + request_id(8B=78) + hub_id(16B) + action(1B=1 create)
  # + contract_id(8B=0) + assignee_cid(8B=202) + offer_currency(8B=100) + ask_currency(8B=0)
  # + offer_assets(2B+0) + ask_assets(2B+26B) + ttl_hours(4B=48)
  # body = 24+8+16+1+8+8+8+8+2+28+4 = 115B
  @contract_action <<
    255,
    1::16,
    1,
    32,
    115::32,
    1::64,
    2::64,
    3::64,
    78::64,
    byte_size(@hub)::16,
    @hub::binary,
    1::8,
    0::64,
    202::64,
    100::64,
    0::64,
    0::16,
    2::16,
    1::8,
    16::32,
    4096::64,
    1::8,
    24::32,
    2048::64,
    48::32
  >>

  # ContractResult(kind=33):
  # identity(24B) + request_id(8B=78) + status(1B=0 ok) + reason(2B+2B="ok")
  # + contract_id(8B=901) + balance(8B=9500) + world_seq(8B=777)
  # body = 24+8+1+4+8+8+8 = 61B
  @contract_result <<
    255,
    1::16,
    1,
    33,
    61::32,
    1::64,
    2::64,
    3::64,
    78::64,
    0::8,
    2::16,
    "ok",
    901::64,
    9500::64,
    777::64
  >>

  test "Hello 60 升级且拒绝旧版 Hello 59 / 57 / 56 / 55 / 54 / 53" do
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

    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<59::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<57::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<56::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<55::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<54::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<53::16>> <> tail)
  end

  test "ContractQuery / ContractView / ContractAction / ContractResult 手写字节 golden 逐字节一致" do
    assert {:ok, q} = Session.Codec.decode(@contract_query)

    assert q == %Session.ContractQuery{
             identity: @identity,
             request_id: 77,
             hub_id: @hub,
             scope: 0
           }

    assert {:ok, eq} = Session.Codec.encode(q)
    assert IO.iodata_to_binary(eq) == @contract_query

    assert {:ok, v} = Session.Codec.decode(@contract_view)

    assert v == %Session.ContractView{
             identity: @identity,
             request_id: 77,
             hub_id: @hub,
             reputation_score: -250,
             standing_tier: 2,
             broker_fee_bps: 150,
             sales_tax_bps: 250,
             guild_tax_bps: 500,
             hub_org_share_bps: 2000,
             hub_org_balance: 8000,
             guild_org_balance: 1200,
             contracts: [
               %Session.ContractEntry{
                 contract_id: 901,
                 status: 1,
                 issuer_cid: 101,
                 issuer_name: "lin",
                 assignee_cid: 0,
                 offer_currency: 0,
                 ask_currency: 500,
                 offer_assets: [%Session.TradeAsset{kind: 1, id: 16, amount: 8192}],
                 ask_assets: [],
                 expires_at_ms: 1_750_000_000_000
               }
             ]
           }

    assert {:ok, ev} = Session.Codec.encode(v)
    assert IO.iodata_to_binary(ev) == @contract_view

    assert {:ok, a} = Session.Codec.decode(@contract_action)

    assert a == %Session.ContractAction{
             identity: @identity,
             request_id: 78,
             hub_id: @hub,
             action: 1,
             contract_id: 0,
             assignee_cid: 202,
             offer_currency: 100,
             ask_currency: 0,
             offer_assets: [],
             ask_assets: [
               %Session.TradeAsset{kind: 1, id: 16, amount: 4096},
               %Session.TradeAsset{kind: 1, id: 24, amount: 2048}
             ],
             ttl_hours: 48
           }

    assert {:ok, ea} = Session.Codec.encode(a)
    assert IO.iodata_to_binary(ea) == @contract_action

    assert {:ok, r} = Session.Codec.decode(@contract_result)

    assert r == %Session.ContractResult{
             identity: @identity,
             request_id: 78,
             status: 0,
             reason: "ok",
             contract_id: 901,
             balance: 9500,
             world_seq: 777
           }

    assert {:ok, er} = Session.Codec.encode(r)
    assert IO.iodata_to_binary(er) == @contract_result
  end

  test "MarketDeliveryEntry.source_kind 支持合约交割与退货 5..7 并拒绝 8" do
    for sk <- [5, 6, 7] do
      view = %Session.MarketView{
        identity: @identity,
        request_id: 1,
        hub_id: @hub,
        buy_orders: [],
        sell_orders: [],
        my_orders: [],
        deliveries: [
          %Session.MarketDeliveryEntry{
            delivery_id: 10,
            asset_kind: 1,
            asset_id: 16,
            amount: 4096,
            source_kind: sk
          }
        ],
        broker_fee_bps: 150,
        sales_tax_bps: 250
      }

      {:ok, bytes} = Session.Codec.encode(view)
      assert {:ok, ^view} = Session.Codec.decode(IO.iodata_to_binary(bytes))
    end

    bad_view = %Session.MarketView{
      identity: @identity,
      request_id: 1,
      hub_id: @hub,
      buy_orders: [],
      sell_orders: [],
      my_orders: [],
      deliveries: [
        %Session.MarketDeliveryEntry{
          delivery_id: 10,
          asset_kind: 1,
          asset_id: 16,
          amount: 4096,
          source_kind: 8
        }
      ],
      broker_fee_bps: 150,
      sales_tax_bps: 250
    }

    {:ok, bad_bytes} = Session.Codec.encode(bad_view)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(IO.iodata_to_binary(bad_bytes))
  end

  test "截断、非法枚举、超 16 项与未排序资产全部显式拒绝" do
    assert {:error, :invalid_m1_message} =
             Session.Codec.decode(binary_part(@contract_query, 0, byte_size(@contract_query) - 1))

    # 非法 scope=4
    {:ok, bad_scope} =
      Session.Codec.encode(%Session.ContractQuery{
        identity: @identity,
        request_id: 1,
        hub_id: @hub,
        scope: 4
      })

    assert {:error, :invalid_m1_message} = Session.Codec.decode(IO.iodata_to_binary(bad_scope))

    # 未排序资产（id 24 在 16 前）
    {:ok, unsorted} =
      Session.Codec.encode(%Session.ContractAction{
        identity: @identity,
        request_id: 1,
        hub_id: @hub,
        action: 1,
        contract_id: 0,
        assignee_cid: 0,
        offer_currency: 0,
        ask_currency: 100,
        offer_assets: [
          %Session.TradeAsset{kind: 1, id: 24, amount: 1},
          %Session.TradeAsset{kind: 1, id: 16, amount: 1}
        ],
        ask_assets: [],
        ttl_hours: 24
      })

    assert {:error, :invalid_m1_message} = Session.Codec.decode(IO.iodata_to_binary(unsorted))

    # 超上限 17 项资产
    {:ok, too_many} =
      Session.Codec.encode(%Session.ContractAction{
        identity: @identity,
        request_id: 1,
        hub_id: @hub,
        action: 1,
        contract_id: 0,
        assignee_cid: 0,
        offer_currency: 0,
        ask_currency: 100,
        offer_assets: Enum.map(1..17, &%Session.TradeAsset{kind: 1, id: &1, amount: 1}),
        ask_assets: [],
        ttl_hours: 24
      })

    assert {:error, :invalid_m1_message} = Session.Codec.decode(IO.iodata_to_binary(too_many))
  end
end
