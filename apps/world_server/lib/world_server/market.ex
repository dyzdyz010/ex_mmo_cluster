defmodule WorldServer.Market do
  @moduledoc """
  全局系统功能（经济切片 E3）：EVE 式区域订单簿市场枢纽编排器。

  职责：
  - 维护区域市集枢纽配置（含默认青岚市集 `qinglan_market` 与 NPC 种子挂单表）；
  - 执行枢纽同 Scene 与完整 XYZ 6.0 m 权威距离校验；
  - 预留声望/组织费率挂点 `fee_rates/2`（E3 默认返回基准 Broker Fee / Sales Tax，后续直连 Factions P2）；
  - 编排 6 类市场动作（`place_buy` / `place_sell` / `instant_buy` / `instant_sell` / `cancel_order` / `claim_delivery`）
    与 `VoxelRegion.World.settle_trade` 的幂等交割。
  """

  require Logger

  alias DataService.{Economy, Market}
  alias WorldServer.Economy.HubPolicy

  @default_unit_pack 4096
  @default_broker_fee_bps 150
  @default_sales_tax_bps 250
  @default_org_fee_share_bps 2_000
  @default_radius_m 6.0

  @default_hubs %{
    "qinglan_market" => %{
      hub_id: "qinglan_market",
      name: "青岚市集",
      scene_id: 1,
      org_id: 1,
      position: {16.0, 517.0, 32.0},
      radius_m: @default_radius_m,
      broker_fee_bps: @default_broker_fee_bps,
      sales_tax_bps: @default_sales_tax_bps,
      org_fee_share_bps: @default_org_fee_share_bps,
      unit_packs: %{},
      seed_orders: [
        %{
          seed_key: "seed_buy_16",
          side: :buy,
          asset_kind: 1,
          asset_id: 16,
          unit_pack: 4096,
          unit_price: 25,
          target_qty: 200
        },
        %{
          seed_key: "seed_sell_16",
          side: :sell,
          asset_kind: 1,
          asset_id: 16,
          unit_pack: 4096,
          unit_price: 45,
          target_qty: 100
        },
        %{
          seed_key: "seed_buy_24",
          side: :buy,
          asset_kind: 1,
          asset_id: 24,
          unit_pack: 4096,
          unit_price: 60,
          target_qty: 120
        },
        %{
          seed_key: "seed_sell_24",
          side: :sell,
          asset_kind: 1,
          asset_id: 24,
          unit_pack: 4096,
          unit_price: 95,
          target_qty: 80
        },
        %{
          seed_key: "seed_buy_15",
          side: :buy,
          asset_kind: 1,
          asset_id: 15,
          unit_pack: 4096,
          unit_price: 12,
          target_qty: 300
        },
        %{
          seed_key: "seed_sell_15",
          side: :sell,
          asset_kind: 1,
          asset_id: 15,
          unit_pack: 4096,
          unit_price: 22,
          target_qty: 200
        },
        %{
          seed_key: "seed_buy_11",
          side: :buy,
          asset_kind: 1,
          asset_id: 11,
          unit_pack: 4096,
          unit_price: 4,
          target_qty: 500
        },
        %{
          seed_key: "seed_sell_11",
          side: :sell,
          asset_kind: 1,
          asset_id: 11,
          unit_pack: 4096,
          unit_price: 10,
          target_qty: 300
        }
      ]
    }
  }

  @doc "返回全部已配置枢纽。"
  @spec hubs() :: %{String.t() => map()}
  def hubs do
    Application.get_env(:world_server, :market_hubs, @default_hubs)
  end

  @doc "查找枢纽配置。"
  @spec fetch_hub(String.t()) :: {:ok, map()} | {:error, :unknown_hub}
  def fetch_hub(hub_id) when is_binary(hub_id) do
    case Map.fetch(hubs(), hub_id) do
      {:ok, hub} -> {:ok, hub}
      :error -> {:error, :unknown_hub}
    end
  end

  def fetch_hub(_), do: {:error, :unknown_hub}

  @doc "声望费率挂点：返回 `{broker_fee_bps, sales_tax_bps}`（经由 HubPolicy 结合个人声望与组织立场计算）。"
  @spec fee_rates(map(), pos_integer()) :: {non_neg_integer(), non_neg_integer()}
  def fee_rates(hub, cid) do
    case HubPolicy.authorize_and_quote(hub, cid) do
      {:ok, q} ->
        {q.broker_fee_bps, q.sales_tax_bps}

      {:error, _} ->
        {Map.get(hub, :broker_fee_bps, @default_broker_fee_bps),
         Map.get(hub, :sales_tax_bps, @default_sales_tax_bps)}
    end
  end

  @doc "同步全部枢纽的 NPC 种子挂单。"
  @spec seed_all_hubs(keyword()) :: :ok
  def seed_all_hubs(opts \\ []) do
    Enum.each(hubs(), fn {hub_id, hub} ->
      Market.ensure_seed_orders(hub_id, Map.get(hub, :seed_orders, []), opts)
    end)

    :ok
  end

  @doc """
  查询指定枢纽的订单簿与个人待领箱视图（含同 Scene、完整 XYZ 距离与声望准入校验）。

  防谍策略（敌对清退边界）：当角色与枢纽所属势力处于敌对关系时，不查询也不下发任何盘口行情、
  挂单列表或费率细节（全部为空/0），仅返回该角色本人在本枢纽的既有待领交付箱条目。
  """
  @spec query(String.t(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def query(hub_id, cid, opts \\ []) when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    with {:ok, hub} <- fetch_hub(hub_id) do
      case HubPolicy.authorize_and_quote(hub, cid, opts) do
        {:ok, quote} ->
          view = Market.query_hub(hub_id, cid, opts)

          {:ok,
           Map.merge(view, %{
             broker_fee_bps: quote.broker_fee_bps,
             sales_tax_bps: quote.sales_tax_bps,
             reputation_score: quote.reputation_score,
             standing_tier: quote.standing_tier,
             guild_tax_bps: quote.guild_tax_bps,
             hub_org_share_bps: quote.hub_org_share_bps
           })}

        {:error, :hub_hostile_access_denied} ->
          {:ok,
           %{
             hub_id: hub_id,
             buy_orders: [],
             sell_orders: [],
             my_orders: [],
             deliveries: Market.list_pending_deliveries(hub_id, cid),
             broker_fee_bps: 0,
             sales_tax_bps: 0,
             standing_tier: :hostile,
             hostile_locked: true
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc "执行一条市场动作并回传结构化结果。"
  @spec execute(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(req, opts \\ []) when is_map(req) and is_list(opts) do
    hub_id = Map.get(req, :hub_id)
    cid = Map.get(req, :cid)
    action = Map.get(req, :action)
    request_id = Map.get(req, :request_id, 0)
    world_mod = Keyword.get(opts, :world_mod, VoxelRegion.World)

    # 敌对清退例外：允许已敌对角色在枢纽范围内领走自己既有的待领交付箱货品，其余所有市集交易动作一律拦截。
    if action in [:claim_delivery, 6] do
      with {:ok, hub} <- fetch_hub(hub_id),
           :ok <- HubPolicy.check_proximity(hub, opts) do
        result = handle_claim_delivery(hub, req, cid, world_mod, opts)
        log_market_action(hub_id, cid, action, request_id, result)
        result
      end
    else
      with {:ok, hub} <- fetch_hub(hub_id),
           {:ok, quote} <- HubPolicy.authorize_and_quote(hub, cid, opts) do
        broker_fee_bps = quote.broker_fee_bps
        sales_tax_bps = quote.sales_tax_bps
        unit_pack = unit_pack_for(hub, Map.get(req, :asset_id, 0))

        sid =
          Keyword.get(opts, :settlement_id) ||
            "market:#{hub_id}:#{cid}:#{request_id}:#{System.unique_integer([:positive, :monotonic])}"

        result =
          case action do
            a when a in [:place_buy, 1] ->
              with {:ok, res} <-
                     Market.place_buy_order(%{
                       hub_id: hub_id,
                       cid: cid,
                       asset_kind: Map.get(req, :asset_kind, 1),
                       asset_id: Map.get(req, :asset_id),
                       unit_pack: unit_pack,
                       unit_price: Map.get(req, :unit_price),
                       quantity: Map.get(req, :quantity),
                       broker_fee_bps: broker_fee_bps,
                       hub_org_id: quote.hub_org_id,
                       org_fee_share_bps: quote.hub_org_share_bps
                     }) do
                {:ok,
                 %{order_id: res.order_id, filled_qty: 0, balance: res.balance, world_seq: 0}}
              end

            a when a in [:place_sell, 2] ->
              handle_place_sell(hub, req, cid, unit_pack, quote, sid, world_mod, opts)

            a when a in [:instant_buy, 3] ->
              with {:ok, res} <-
                     Market.instant_buy(%{
                       hub_id: hub_id,
                       cid: cid,
                       asset_kind: Map.get(req, :asset_kind, 1),
                       asset_id: Map.get(req, :asset_id),
                       unit_pack: unit_pack,
                       quantity: Map.get(req, :quantity),
                       max_price: Map.get(req, :unit_price, 0),
                       sales_tax_bps: sales_tax_bps,
                       hub_org_id: quote.hub_org_id,
                       org_fee_share_bps: quote.hub_org_share_bps,
                       idempotency_key: sid
                     }) do
                {:ok,
                 %{
                   order_id: res.delivery_id,
                   filled_qty: res.filled_qty,
                   balance: res.balance,
                   world_seq: 0
                 }}
              end

            a when a in [:instant_sell, 4] ->
              handle_instant_sell(hub, req, cid, unit_pack, quote, sid, world_mod, opts)

            a when a in [:cancel_order, 5] ->
              with {:ok, res} <- Market.cancel_order(hub_id, cid, Map.get(req, :order_id)) do
                {:ok,
                 %{order_id: res.order_id, filled_qty: 0, balance: res.balance, world_seq: 0}}
              end

            _ ->
              {:error, :invalid_market_action}
          end

        log_market_action(hub_id, cid, action, request_id, result)
        result
      end
    end
  end

  defp handle_place_sell(hub, req, cid, unit_pack, quote, sid, world_mod, opts) do
    broker_fee_bps = quote.broker_fee_bps
    asset_id = Map.get(req, :asset_id)
    unit_price = Map.get(req, :unit_price)
    quantity = Map.get(req, :quantity)

    with true <-
           is_integer(asset_id) and asset_id > 0 and is_integer(unit_price) and unit_price > 0 and
             is_integer(quantity) and quantity > 0,
         {:ok, %{fee: broker_fee}} <-
           MmoContracts.Economy.fee_and_net(unit_price * quantity, broker_fee_bps),
         true <- Economy.balance({:character, cid}) >= broker_fee || {:error, :insufficient_funds},
         {:ok, world_ref} <- resolve_world(hub.scene_id, opts),
         transfers = [
           %{from: cid, to: :system, asset: {:material, asset_id, quantity * unit_pack}}
         ],
         {:ok, world_seq} <-
           call_world_settle(world_mod, world_ref, sid, transfers, %{
             kind: "market_place_sell",
             hub_id: hub.hub_id
           }),
         {:ok, res} <-
           Market.activate_sell_order(%{
             hub_id: hub.hub_id,
             cid: cid,
             asset_kind: 1,
             asset_id: asset_id,
             unit_pack: unit_pack,
             unit_price: unit_price,
             quantity: quantity,
             broker_fee_bps: broker_fee_bps,
             hub_org_id: quote.hub_org_id,
             org_fee_share_bps: quote.hub_org_share_bps,
             settlement_id: sid
           }) do
      {:ok, %{order_id: res.order_id, filled_qty: 0, balance: res.balance, world_seq: world_seq}}
    else
      false -> {:error, :invalid_order}
      {:error, _} = err -> err
    end
  end

  defp handle_instant_sell(hub, req, cid, unit_pack, quote, sid, world_mod, opts) do
    sales_tax_bps = quote.sales_tax_bps
    asset_id = Map.get(req, :asset_id)
    min_price = Map.get(req, :unit_price, 0)
    quantity = Map.get(req, :quantity)

    with true <-
           is_integer(asset_id) and asset_id > 0 and is_integer(quantity) and quantity > 0 and
             is_integer(min_price) and min_price >= 0,
         {:ok, avail} <-
           Market.preview_instant_sell(hub.hub_id, cid, asset_id, min_price: min_price),
         sell_qty = min(quantity, avail),
         {:ok, world_ref} <- resolve_world(hub.scene_id, opts),
         transfers = [
           %{from: cid, to: :system, asset: {:material, asset_id, sell_qty * unit_pack}}
         ],
         {:ok, world_seq} <-
           call_world_settle(world_mod, world_ref, sid, transfers, %{
             kind: "market_instant_sell",
             hub_id: hub.hub_id
           }),
         {:ok, res} <-
           Market.execute_instant_sell(%{
             hub_id: hub.hub_id,
             cid: cid,
             asset_kind: 1,
             asset_id: asset_id,
             unit_pack: unit_pack,
             quantity: sell_qty,
             min_price: min_price,
             sales_tax_bps: sales_tax_bps,
             hub_org_id: quote.hub_org_id,
             org_fee_share_bps: quote.hub_org_share_bps,
             idempotency_key: sid
           }) do
      {:ok,
       %{order_id: 0, filled_qty: res.filled_qty, balance: res.balance, world_seq: world_seq}}
    else
      false -> {:error, :invalid_order}
      {:error, _} = err -> err
    end
  end

  defp handle_claim_delivery(hub, req, cid, world_mod, opts) do
    delivery_id = Map.get(req, :order_id)

    with true <- is_integer(delivery_id) and delivery_id > 0,
         {:ok, delivery} <- Market.begin_claim_delivery(hub.hub_id, cid, delivery_id),
         {:ok, world_ref} <- resolve_world(hub.scene_id, opts),
         transfers = [
           %{from: :system, to: cid, asset: {:material, delivery.asset_id, delivery.amount}}
         ],
         {:ok, world_seq} <-
           call_world_settle(
             world_mod,
             world_ref,
             delivery.claim_settlement_id,
             transfers,
             %{kind: "market_claim", hub_id: hub.hub_id, delivery_id: delivery.id}
           ) do
      :ok = Market.finish_claim_delivery(delivery.id)
      %{balance: bal} = Economy.wallet_state(cid)

      {:ok,
       %{order_id: delivery.id, filled_qty: delivery.amount, balance: bal, world_seq: world_seq}}
    else
      false -> {:error, :invalid_delivery}
      {:error, _} = err -> err
    end
  end

  defp call_world_settle(world_mod, world_ref, sid, transfers, meta) do
    try do
      world_mod.settle_trade(world_ref, sid, transfers, meta)
    catch
      :exit, reason -> {:error, {:world_exit, reason}}
    end
  end

  defp resolve_world(scene_id, opts) do
    case Keyword.get(opts, :world_ref) do
      nil ->
        case WorldServer.Movement.route(scene_id) do
          {:ok, %{world_ref: world_ref}} -> {:ok, world_ref}
          {:error, reason} -> {:error, reason}
        end

      world_ref ->
        {:ok, world_ref}
    end
  end

  defp unit_pack_for(hub, asset_id) do
    hub |> Map.get(:unit_packs, %{}) |> Map.get(asset_id, @default_unit_pack)
  end

  defp log_market_action(hub_id, cid, action, request_id, result) do
    case result do
      {:ok, res} ->
        Logger.info(
          "market_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=ok order_id=#{res.order_id} filled=#{res.filled_qty} balance=#{res.balance} world_seq=#{res.world_seq}"
        )

      {:error, reason} ->
        Logger.info(
          "market_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=error reason=#{inspect(reason)}"
        )
    end
  end
end
