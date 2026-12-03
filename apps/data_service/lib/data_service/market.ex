defmodule DataService.Market do
  @moduledoc """
  全局系统功能（经济切片 E3）：EVE 式区域订单簿市场与待领交付箱（PostgreSQL 真值）。

  不变量：
  - 同一 `(hub_id, asset_kind, asset_id)` 按价格优先、时间优先撮合（买单高价优先、卖单低价优先，同价先挂先成交）；
  - 全部涉及货币的挂单托管、成交结算、中介费（Broker Fee）、交易税（Sales Tax）与撤单退款均与订单行更新在同一
    PostgreSQL 事务内经 `DataService.Economy.post_in_tx/4` 提交，严格维持全库零和不变量；
  - 全局锁序固定为 `market_orders` -> `market_deliveries` -> `economy_accounts (id ASC)`，杜绝多事务死锁；
  - `market_deliveries` 采用 `pending -> claiming -> claimed` 与幂等 `claim_settlement_id` 领取，崩溃重放不刷料。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  alias DataService.{Economy, Repo, Reputation}
  alias MmoContracts.Economy, as: Contract
  alias MmoContracts.Reputation, as: RepContract

  @default_order_ttl_seconds 7 * 24 * 3600
  @max_book_rows 64

  @doc "查询指定枢纽的盘口视图（买盘降序、卖盘升序、本人活跃挂单与待领交付箱）。"
  @spec query_hub(String.t(), pos_integer(), keyword()) :: map()
  def query_hub(hub_id, cid, opts \\ [])
      when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    asset_kind = Keyword.get(opts, :asset_kind, 0)
    asset_id = Keyword.get(opts, :asset_id, 0)
    limit = min(Keyword.get(opts, :limit, 32), @max_book_rows)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    {filter_sql, filter_params} =
      if asset_kind == 1 and is_integer(asset_id) and asset_id > 0 do
        {" AND asset_kind = $3 AND asset_id = $4", [asset_kind, asset_id]}
      else
        {"", []}
      end

    limit_idx = 3 + length(filter_params)

    buy_orders =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT id, hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_total, qty_remaining,
               owner_kind, owner_cid, status, escrow_id, expires_at, inserted_at
        FROM market_orders
        WHERE hub_id = $1 AND side = 'buy' AND status = 'open' AND expires_at > $2#{filter_sql}
        ORDER BY unit_price DESC, inserted_at ASC, id ASC
        LIMIT $#{limit_idx}
        """,
        [hub_id, now] ++ filter_params ++ [limit]
      ).rows
      |> Enum.map(&decode_order/1)

    sell_orders =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT id, hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_total, qty_remaining,
               owner_kind, owner_cid, status, escrow_id, expires_at, inserted_at
        FROM market_orders
        WHERE hub_id = $1 AND side = 'sell' AND status = 'open' AND expires_at > $2#{filter_sql}
        ORDER BY unit_price ASC, inserted_at ASC, id ASC
        LIMIT $#{limit_idx}
        """,
        [hub_id, now] ++ filter_params ++ [limit]
      ).rows
      |> Enum.map(&decode_order/1)

    my_orders =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT id, hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_total, qty_remaining,
               owner_kind, owner_cid, status, escrow_id, expires_at, inserted_at
        FROM market_orders
        WHERE hub_id = $1 AND owner_kind = 'character' AND owner_cid = $2 AND status = 'open'
        ORDER BY inserted_at DESC, id DESC
        LIMIT $3
        """,
        [hub_id, cid, @max_book_rows]
      ).rows
      |> Enum.map(&decode_order/1)

    deliveries = list_pending_deliveries(hub_id, cid)

    %{
      hub_id: hub_id,
      buy_orders: buy_orders,
      sell_orders: sell_orders,
      my_orders: my_orders,
      deliveries: deliveries
    }
  end

  @doc "仅查询角色本人在指定枢纽的待领交付箱条目（敌对清退路径复用，零市场情报泄露）。"
  @spec list_pending_deliveries(String.t(), pos_integer()) :: [map()]
  def list_pending_deliveries(hub_id, cid)
      when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, hub_id, owner_cid, asset_kind, asset_id, amount, source_kind, source_order_id, status, claim_settlement_id
      FROM market_deliveries
      WHERE hub_id = $1 AND owner_cid = $2 AND status IN ('pending', 'claiming')
      ORDER BY id ASC
      LIMIT $3
      """,
      [hub_id, cid, @max_book_rows]
    ).rows
    |> Enum.map(&decode_delivery/1)
  end

  @doc """
  挂限价买单（单 PG 事务）：托管 `unit_price * quantity` 至订单 Escrow，并预扣不可退还 Broker Fee 进 `:sink`。
  """
  @spec place_buy_order(map()) :: {:ok, map()} | {:error, term()}
  def place_buy_order(attrs) when is_map(attrs) do
    hub_id = Map.fetch!(attrs, :hub_id)
    cid = Map.fetch!(attrs, :cid)
    asset_kind = Map.get(attrs, :asset_kind, 1)
    asset_id = Map.fetch!(attrs, :asset_id)
    unit_pack = Map.fetch!(attrs, :unit_pack)
    unit_price = Map.fetch!(attrs, :unit_price)
    quantity = Map.fetch!(attrs, :quantity)
    broker_fee_bps = Map.get(attrs, :broker_fee_bps, 0)
    hub_org_id = Map.get(attrs, :hub_org_id)
    org_fee_share_bps = Map.get(attrs, :org_fee_share_bps, 0)
    ttl_s = Map.get(attrs, :ttl_seconds, @default_order_ttl_seconds)
    now = Map.get(attrs, :now, DateTime.utc_now())

    with true <-
           valid_order_params?(hub_id, cid, asset_kind, asset_id, unit_pack, unit_price, quantity),
         gross = unit_price * quantity,
         {:ok, %{fee: broker_fee}} <- Contract.fee_and_net(gross, broker_fee_bps) do
      expires_at = DateTime.add(now, ttl_s, :second)

      Repo.transaction(fn ->
        [[order_id]] =
          Ecto.Adapters.SQL.query!(
            Repo,
            """
            INSERT INTO market_orders
              (hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_total, qty_remaining,
               owner_kind, owner_cid, status, expires_at, inserted_at, updated_at)
            VALUES ($1, 'buy', $2, $3, $4, $5, $6, $6, 'character', $7, 'open', $8, $9, $9)
            RETURNING id
            """,
            [hub_id, asset_kind, asset_id, unit_pack, unit_price, quantity, cid, expires_at, now]
          ).rows

        escrow_id = "market_buy:#{order_id}"

        Ecto.Adapters.SQL.query!(
          Repo,
          "UPDATE market_orders SET escrow_id = $2, updated_at = $3 WHERE id = $1",
          [order_id, escrow_id, now]
        )

        entries =
          [
            {{:character, cid}, -(gross + broker_fee)},
            {{:escrow, escrow_id}, gross}
          ] ++ fee_entries(broker_fee, hub_org_id, org_fee_share_bps)

        with {:ok, normalized} <- Contract.validate_entries(entries),
             {:ok, _tx} <-
               Economy.post_in_tx(
                 "market:buy_place:#{order_id}",
                 "market_buy_escrow",
                 normalized,
                 %{hub_id: hub_id, order_id: order_id, broker_fee: broker_fee}
               ) do
          %{
            order_id: order_id,
            escrow_id: escrow_id,
            gross: gross,
            broker_fee: broker_fee,
            balance: read_balance_in_tx(cid)
          }
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    else
      false -> {:error, :invalid_order}
      {:error, _} = err -> err
    end
  end

  @doc """
  激活限价卖单（在 World 已原子扣料入市场托管后调用）：扣 Broker Fee 进 `:sink` 并落盘开单；
  若此时余额因并发不足以支付 Broker Fee，则自动写入 `sell_refund` 待领交付箱退还材料并返回 `:insufficient_funds`。
  """
  @spec activate_sell_order(map()) :: {:ok, map()} | {:error, term()}
  def activate_sell_order(attrs) when is_map(attrs) do
    hub_id = Map.fetch!(attrs, :hub_id)
    cid = Map.fetch!(attrs, :cid)
    asset_kind = Map.get(attrs, :asset_kind, 1)
    asset_id = Map.fetch!(attrs, :asset_id)
    unit_pack = Map.fetch!(attrs, :unit_pack)
    unit_price = Map.fetch!(attrs, :unit_price)
    quantity = Map.fetch!(attrs, :quantity)
    broker_fee_bps = Map.get(attrs, :broker_fee_bps, 0)
    hub_org_id = Map.get(attrs, :hub_org_id)
    org_fee_share_bps = Map.get(attrs, :org_fee_share_bps, 0)
    settlement_id = Map.fetch!(attrs, :settlement_id)
    ttl_s = Map.get(attrs, :ttl_seconds, @default_order_ttl_seconds)
    now = Map.get(attrs, :now, DateTime.utc_now())

    with true <-
           valid_order_params?(hub_id, cid, asset_kind, asset_id, unit_pack, unit_price, quantity),
         gross = unit_price * quantity,
         {:ok, %{fee: broker_fee}} <- Contract.fee_and_net(gross, broker_fee_bps) do
      expires_at = DateTime.add(now, ttl_s, :second)

      case Repo.transaction(fn ->
             fee_result =
               if broker_fee > 0 do
                 entries =
                   [{{:character, cid}, -broker_fee}] ++
                     fee_entries(broker_fee, hub_org_id, org_fee_share_bps)

                 with {:ok, normalized} <- Contract.validate_entries(entries) do
                   Economy.post_in_tx(
                     "market:sell_fee:#{settlement_id}",
                     "market_broker_fee",
                     normalized,
                     %{hub_id: hub_id, settlement_id: settlement_id}
                   )
                 end
               else
                 {:ok, :zero_fee}
               end

             case fee_result do
               {:ok, _} ->
                 [[order_id]] =
                   Ecto.Adapters.SQL.query!(
                     Repo,
                     """
                     INSERT INTO market_orders
                       (hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_total, qty_remaining,
                        owner_kind, owner_cid, status, expires_at, inserted_at, updated_at)
                     VALUES ($1, 'sell', $2, $3, $4, $5, $6, $6, 'character', $7, 'open', $8, $9, $9)
                     RETURNING id
                     """,
                     [
                       hub_id,
                       asset_kind,
                       asset_id,
                       unit_pack,
                       unit_price,
                       quantity,
                       cid,
                       expires_at,
                       now
                     ]
                   ).rows

                 {:ok,
                  %{order_id: order_id, broker_fee: broker_fee, balance: read_balance_in_tx(cid)}}

               {:error, :insufficient_funds} ->
                 # 并发导致 Broker Fee 不足时绝不吞料：直接落入待领交付箱退还。
                 insert_delivery_in_tx(
                   hub_id,
                   cid,
                   asset_kind,
                   asset_id,
                   quantity * unit_pack,
                   "sell_refund",
                   nil,
                   now
                 )

                 {:error, :insufficient_funds}

               {:error, reason} ->
                 Repo.rollback(reason)
             end
           end) do
        {:ok, {:ok, result}} -> {:ok, result}
        {:ok, {:error, reason}} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    else
      false -> {:error, :invalid_order}
      {:error, _} = err -> err
    end
  end

  @doc """
  即时买入（吃最低价卖单，价格优先、时间优先，单 PG 事务）：
  跳过本人挂单防自成交，按单价升序吃单；买方付总额、玩家卖家收净额（离线直接入 PG 钱包）、
  交易税与 NPC 种子货款入 `:sink`，买到的货物落入买方 `market_deliveries` 待领箱。
  """
  @spec instant_buy(map()) :: {:ok, map()} | {:error, term()}
  def instant_buy(attrs) when is_map(attrs) do
    hub_id = Map.fetch!(attrs, :hub_id)
    buyer_cid = Map.fetch!(attrs, :cid)
    asset_kind = Map.get(attrs, :asset_kind, 1)
    asset_id = Map.fetch!(attrs, :asset_id)
    unit_pack = Map.fetch!(attrs, :unit_pack)
    quantity = Map.fetch!(attrs, :quantity)
    max_price = Map.get(attrs, :max_price, 0)
    sales_tax_bps = Map.get(attrs, :sales_tax_bps, 0)
    hub_org_id = Map.get(attrs, :hub_org_id)
    org_fee_share_bps = Map.get(attrs, :org_fee_share_bps, 0)
    idempotency_key = Map.fetch!(attrs, :idempotency_key)
    now = Map.get(attrs, :now, DateTime.utc_now())

    with true <-
           is_binary(hub_id) and is_integer(buyer_cid) and buyer_cid > 0 and asset_kind == 1 and
             is_integer(asset_id) and asset_id > 0 and is_integer(unit_pack) and unit_pack > 0 and
             is_integer(quantity) and quantity > 0 and is_integer(max_price) and max_price >= 0 do
      Repo.transaction(fn ->
        {price_sql, price_params} =
          if max_price > 0, do: {" AND unit_price <= $6", [max_price]}, else: {"", []}

        rows =
          Ecto.Adapters.SQL.query!(
            Repo,
            """
            SELECT id, unit_pack, unit_price, qty_remaining, owner_kind, owner_cid
            FROM market_orders
            WHERE hub_id = $1 AND side = 'sell' AND asset_kind = $2 AND asset_id = $3
              AND status = 'open' AND expires_at > $4
              AND (owner_cid IS NULL OR owner_cid <> $5)
              #{price_sql}
            ORDER BY unit_price ASC, inserted_at ASC, id ASC
            FOR UPDATE
            """,
            [hub_id, asset_kind, asset_id, now, buyer_cid] ++ price_params
          ).rows

        {filled, total_spent, entries, affected_orders} =
          Enum.reduce_while(rows, {0, 0, [], []}, fn
            [id, pack, price, rem_qty, owner_kind, owner_cid],
            {acc_qty, acc_spent, acc_entries, acc_orders} ->
              need = quantity - acc_qty

              if need <= 0 do
                {:halt, {acc_qty, acc_spent, acc_entries, acc_orders}}
              else
                take = min(need, rem_qty)
                new_rem = rem_qty - take
                new_status = if new_rem == 0, do: "filled", else: "open"
                fill_gross = take * price

                Ecto.Adapters.SQL.query!(
                  Repo,
                  "UPDATE market_orders SET qty_remaining = $2, status = $3, updated_at = $4 WHERE id = $1",
                  [id, new_rem, new_status, now]
                )

                new_entries =
                  case owner_kind do
                    "character" ->
                      {:ok, %{fee: tax, net: net}} =
                        Contract.fee_and_net(fill_gross, sales_tax_bps)

                      [{{:character, buyer_cid}, -fill_gross}] ++
                        payout_entries_in_tx(owner_cid, net) ++
                        fee_entries(tax, hub_org_id, org_fee_share_bps)

                    "npc_seed" ->
                      [
                        {{:character, buyer_cid}, -fill_gross},
                        {{:system, :sink}, fill_gross}
                      ]
                  end

                {:cont,
                 {acc_qty + take, acc_spent + fill_gross, new_entries ++ acc_entries,
                  [%{order_id: id, take: take, unit_pack: pack, unit_price: price} | acc_orders]}}
              end
          end)

        if filled == 0 do
          Repo.rollback(:no_matching_orders)
        else
          with {:ok, normalized} <- Contract.validate_entries(entries),
               {:ok, _tx} <-
                 Economy.post_in_tx(
                   idempotency_key,
                   "market_instant_buy",
                   normalized,
                   %{
                     hub_id: hub_id,
                     buyer_cid: buyer_cid,
                     filled: filled,
                     total_spent: total_spent
                   }
                 ) do
            maybe_award_rep_in_tx(
              "rep:market_buy:#{idempotency_key}",
              buyer_cid,
              hub_org_id,
              total_spent,
              "market_instant_buy",
              %{hub_id: hub_id}
            )

            delivery_id =
              insert_delivery_in_tx(
                hub_id,
                buyer_cid,
                asset_kind,
                asset_id,
                filled * unit_pack,
                "buy_fill",
                hd(affected_orders).order_id,
                now
              )

            %{
              filled_qty: filled,
              total_currency: total_spent,
              delivery_id: delivery_id,
              balance: read_balance_in_tx(buyer_cid)
            }
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end
      end)
    else
      _ -> {:error, :invalid_order}
    end
  end

  @doc "预检当前盘口可立即吃单的买盘总量（在动 World 扣料前快速拦截无流动性）。"
  @spec preview_instant_sell(String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, pos_integer()} | {:error, :no_matching_orders}
  def preview_instant_sell(hub_id, seller_cid, asset_id, opts \\ []) do
    asset_kind = Keyword.get(opts, :asset_kind, 1)
    min_price = Keyword.get(opts, :min_price, 0)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    {price_sql, price_params} =
      if min_price > 0, do: {" AND unit_price >= $6", [min_price]}, else: {"", []}

    [[avail]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT COALESCE(SUM(qty_remaining), 0)::bigint
        FROM market_orders
        WHERE hub_id = $1 AND side = 'buy' AND asset_kind = $2 AND asset_id = $3
          AND status = 'open' AND expires_at > $4
          AND (owner_cid IS NULL OR owner_cid <> $5)
          #{price_sql}
        """,
        [hub_id, asset_kind, asset_id, now, seller_cid] ++ price_params
      ).rows

    if avail > 0, do: {:ok, avail}, else: {:error, :no_matching_orders}
  end

  @doc """
  执行即时卖出（在 World 已原子扣走 `quantity * unit_pack` 后调用，单 PG 事务）：
  按买单价格降序、时间升序撮合；玩家买单从其 Escrow 放款并给买方写入 `market_deliveries`，
  NPC 种子买单由 `:faucet` 出资，Sales Tax 入 `:sink`；若有并发余量未成交，自动退回卖方 `market_deliveries`。
  """
  @spec execute_instant_sell(map()) :: {:ok, map()} | {:error, term()}
  def execute_instant_sell(attrs) when is_map(attrs) do
    hub_id = Map.fetch!(attrs, :hub_id)
    seller_cid = Map.fetch!(attrs, :cid)
    asset_kind = Map.get(attrs, :asset_kind, 1)
    asset_id = Map.fetch!(attrs, :asset_id)
    unit_pack = Map.fetch!(attrs, :unit_pack)
    quantity = Map.fetch!(attrs, :quantity)
    min_price = Map.get(attrs, :min_price, 0)
    sales_tax_bps = Map.get(attrs, :sales_tax_bps, 0)
    hub_org_id = Map.get(attrs, :hub_org_id)
    org_fee_share_bps = Map.get(attrs, :org_fee_share_bps, 0)
    idempotency_key = Map.fetch!(attrs, :idempotency_key)
    now = Map.get(attrs, :now, DateTime.utc_now())

    Repo.transaction(fn ->
      {price_sql, price_params} =
        if min_price > 0, do: {" AND unit_price >= $6", [min_price]}, else: {"", []}

      rows =
        Ecto.Adapters.SQL.query!(
          Repo,
          """
          SELECT id, unit_pack, unit_price, qty_remaining, owner_kind, owner_cid, escrow_id
          FROM market_orders
          WHERE hub_id = $1 AND side = 'buy' AND asset_kind = $2 AND asset_id = $3
            AND status = 'open' AND expires_at > $4
            AND (owner_cid IS NULL OR owner_cid <> $5)
            #{price_sql}
          ORDER BY unit_price DESC, inserted_at ASC, id ASC
          FOR UPDATE
          """,
          [hub_id, asset_kind, asset_id, now, seller_cid] ++ price_params
        ).rows

      {filled, total_net, entries, buyer_deliveries} =
        Enum.reduce_while(rows, {0, 0, [], []}, fn
          [id, pack, price, rem_qty, owner_kind, owner_cid, escrow_id],
          {acc_qty, acc_net, acc_entries, acc_deliv} ->
            need = quantity - acc_qty

            if need <= 0 do
              {:halt, {acc_qty, acc_net, acc_entries, acc_deliv}}
            else
              take = min(need, rem_qty)
              new_rem = rem_qty - take
              new_status = if new_rem == 0, do: "filled", else: "open"
              fill_gross = take * price
              {:ok, %{fee: tax, net: net}} = Contract.fee_and_net(fill_gross, sales_tax_bps)

              Ecto.Adapters.SQL.query!(
                Repo,
                "UPDATE market_orders SET qty_remaining = $2, status = $3, updated_at = $4 WHERE id = $1",
                [id, new_rem, new_status, now]
              )

              source_account =
                case owner_kind do
                  "character" -> {:escrow, escrow_id}
                  "npc_seed" -> {:system, :faucet}
                end

              new_entries =
                [{source_account, -fill_gross}] ++
                  payout_entries_in_tx(seller_cid, net) ++
                  fee_entries(tax, hub_org_id, org_fee_share_bps)

              new_deliv =
                if owner_kind == "character",
                  do: [{owner_cid, take * pack, id} | acc_deliv],
                  else: acc_deliv

              {:cont, {acc_qty + take, acc_net + net, new_entries ++ acc_entries, new_deliv}}
            end
        end)

      if filled > 0 do
        with {:ok, normalized} <- Contract.validate_entries(entries),
             {:ok, _tx} <-
               Economy.post_in_tx(
                 idempotency_key,
                 "market_instant_sell",
                 normalized,
                 %{hub_id: hub_id, seller_cid: seller_cid, filled: filled, total_net: total_net}
               ) do
          maybe_award_rep_in_tx(
            "rep:market_sell:#{idempotency_key}",
            seller_cid,
            hub_org_id,
            total_net,
            "market_instant_sell",
            %{hub_id: hub_id}
          )

          Enum.each(buyer_deliveries, fn {buyer_cid, amount, order_id} ->
            insert_delivery_in_tx(
              hub_id,
              buyer_cid,
              asset_kind,
              asset_id,
              amount,
              "buy_fill",
              order_id,
              now
            )
          end)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end

      unfilled = quantity - filled

      refund_delivery_id =
        if unfilled > 0 do
          insert_delivery_in_tx(
            hub_id,
            seller_cid,
            asset_kind,
            asset_id,
            unfilled * unit_pack,
            "sell_refund",
            nil,
            now
          )
        else
          nil
        end

      %{
        filled_qty: filled,
        unfilled_qty: unfilled,
        total_net: total_net,
        refund_delivery_id: refund_delivery_id,
        balance: read_balance_in_tx(seller_cid)
      }
    end)
  end

  @doc "撤单（单 PG 事务）：买单退剩余 Escrow（不退 Broker Fee），卖单余货进入卖方待领交付箱。"
  @spec cancel_order(String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def cancel_order(hub_id, cid, order_id, opts \\ [])
      when is_binary(hub_id) and is_integer(cid) and cid > 0 and is_integer(order_id) and
             order_id > 0 do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    Repo.transaction(fn ->
      case Ecto.Adapters.SQL.query!(
             Repo,
             """
             SELECT id, hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_remaining,
                    owner_kind, owner_cid, status, escrow_id
             FROM market_orders
             WHERE id = $1
             FOR UPDATE
             """,
             [order_id]
           ).rows do
        [] ->
          Repo.rollback(:order_not_found)

        [
          [
            id,
            row_hub,
            side,
            asset_kind,
            asset_id,
            unit_pack,
            unit_price,
            qty_rem,
            "character",
            owner_cid,
            "open",
            escrow_id
          ]
        ]
        when row_hub == hub_id and owner_cid == cid ->
          Ecto.Adapters.SQL.query!(
            Repo,
            "UPDATE market_orders SET status = 'cancelled', updated_at = $2 WHERE id = $1",
            [id, now]
          )

          close_order_remainder_in_tx(
            id,
            row_hub,
            side,
            asset_kind,
            asset_id,
            unit_pack,
            unit_price,
            qty_rem,
            owner_cid,
            escrow_id,
            "cancel",
            now
          )

        [[_id, _row_hub, _side, _ak, _aid, _pack, _price, _rem, _ok, owner_cid, status, _escrow]] ->
          cond do
            owner_cid != cid -> Repo.rollback(:not_order_owner)
            status != "open" -> Repo.rollback(:order_not_open)
            true -> Repo.rollback(:wrong_hub)
          end
      end
    end)
  end

  @doc "领取待领交付箱 Step 1：锁定行并生成稳定幂等 `claim_settlement_id`（支持崩溃重试）。"
  @spec begin_claim_delivery(String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def begin_claim_delivery(hub_id, cid, delivery_id)
      when is_binary(hub_id) and is_integer(cid) and cid > 0 and is_integer(delivery_id) and
             delivery_id > 0 do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      case Ecto.Adapters.SQL.query!(
             Repo,
             """
             SELECT id, hub_id, owner_cid, asset_kind, asset_id, amount, source_kind, source_order_id, status, claim_settlement_id
             FROM market_deliveries
             WHERE id = $1
             FOR UPDATE
             """,
             [delivery_id]
           ).rows do
        [] ->
          Repo.rollback(:delivery_not_found)

        [
          [
            id,
            row_hub,
            owner_cid,
            asset_kind,
            asset_id,
            amount,
            source_kind,
            source_order_id,
            status,
            existing_sid
          ]
        ] ->
          cond do
            row_hub != hub_id ->
              Repo.rollback(:wrong_hub)

            owner_cid != cid ->
              Repo.rollback(:not_delivery_owner)

            status == "claimed" ->
              Repo.rollback(:already_claimed)

            status in ["pending", "claiming"] ->
              sid = existing_sid || "market_claim:#{id}"

              Ecto.Adapters.SQL.query!(
                Repo,
                """
                UPDATE market_deliveries
                SET status = 'claiming', claim_settlement_id = $2, updated_at = $3
                WHERE id = $1
                """,
                [id, sid, now]
              )

              %{
                id: id,
                hub_id: row_hub,
                owner_cid: owner_cid,
                asset_kind: asset_kind,
                asset_id: asset_id,
                amount: amount,
                source_kind: source_kind,
                source_order_id: source_order_id,
                claim_settlement_id: sid
              }
          end
      end
    end)
  end

  @doc "领取待领交付箱 Step 3：World 确认入包后将交付行标为 `claimed`。"
  @spec finish_claim_delivery(pos_integer()) :: :ok
  def finish_claim_delivery(delivery_id) when is_integer(delivery_id) and delivery_id > 0 do
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE market_deliveries SET status = 'claimed', updated_at = $2 WHERE id = $1",
      [delivery_id, DateTime.utc_now()]
    )

    :ok
  end

  @doc "清扫到期挂单：角色买单退剩余 Escrow，角色卖单退剩余货物至待领箱，NPC 种子单直接过期。"
  @spec expire_due_orders(DateTime.t()) :: non_neg_integer()
  def expire_due_orders(now \\ DateTime.utc_now()) do
    ids =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT id FROM market_orders WHERE status = 'open' AND expires_at <= $1 ORDER BY id ASC LIMIT 200",
        [now]
      ).rows
      |> Enum.map(&hd/1)

    Enum.count(ids, fn id ->
      case Repo.transaction(fn ->
             case Ecto.Adapters.SQL.query!(
                    Repo,
                    """
                    SELECT id, hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_remaining,
                           owner_kind, owner_cid, status, escrow_id
                    FROM market_orders
                    WHERE id = $1 AND status = 'open' AND expires_at <= $2
                    FOR UPDATE
                    """,
                    [id, now]
                  ).rows do
               [] ->
                 :skip

               [
                 [
                   oid,
                   hub_id,
                   side,
                   ak,
                   aid,
                   pack,
                   price,
                   rem_qty,
                   owner_kind,
                   owner_cid,
                   "open",
                   escrow_id
                 ]
               ] ->
                 Ecto.Adapters.SQL.query!(
                   Repo,
                   "UPDATE market_orders SET status = 'expired', updated_at = $2 WHERE id = $1",
                   [oid, now]
                 )

                 if owner_kind == "character" do
                   close_order_remainder_in_tx(
                     oid,
                     hub_id,
                     side,
                     ak,
                     aid,
                     pack,
                     price,
                     rem_qty,
                     owner_cid,
                     escrow_id,
                     "expire",
                     now
                   )
                 end

                 :expired
             end
           end) do
        {:ok, :expired} -> true
        _ -> false
      end
    end)
  end

  @doc "按配置周期幂等补充枢纽的 NPC 种子挂单（保底收购价与基础供应价，防通胀限量）。"
  @spec ensure_seed_orders(String.t(), [map()], keyword()) :: :ok
  def ensure_seed_orders(hub_id, seeds, opts \\ []) when is_binary(hub_id) and is_list(seeds) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    Enum.each(seeds, fn seed ->
      seed_key = Map.fetch!(seed, :seed_key)
      side = to_string(Map.fetch!(seed, :side))
      asset_kind = Map.get(seed, :asset_kind, 1)
      asset_id = Map.fetch!(seed, :asset_id)
      unit_pack = Map.fetch!(seed, :unit_pack)
      unit_price = Map.fetch!(seed, :unit_price)
      target_qty = Map.fetch!(seed, :target_qty)
      ttl_s = Map.get(seed, :ttl_seconds, @default_order_ttl_seconds)
      expires_at = DateTime.add(now, ttl_s, :second)

      Repo.transaction(fn ->
        case Ecto.Adapters.SQL.query!(
               Repo,
               """
               SELECT id, qty_remaining
               FROM market_orders
               WHERE hub_id = $1 AND seed_key = $2 AND status = 'open'
               FOR UPDATE
               """,
               [hub_id, seed_key]
             ).rows do
          [[id, current_rem]] ->
            next_qty = max(current_rem, target_qty)

            Ecto.Adapters.SQL.query!(
              Repo,
              """
              UPDATE market_orders
              SET unit_price = $2, qty_total = GREATEST(qty_total, $3), qty_remaining = $3,
                  expires_at = $4, updated_at = $5
              WHERE id = $1
              """,
              [id, unit_price, next_qty, expires_at, now]
            )

          [] ->
            Ecto.Adapters.SQL.query!(
              Repo,
              """
              INSERT INTO market_orders
                (hub_id, side, asset_kind, asset_id, unit_pack, unit_price, qty_total, qty_remaining,
                 owner_kind, owner_cid, seed_key, status, expires_at, inserted_at, updated_at)
              VALUES ($1, $2, $3, $4, $5, $6, $7, $7, 'npc_seed', NULL, $8, 'open', $9, $10, $10)
              """,
              [
                hub_id,
                side,
                asset_kind,
                asset_id,
                unit_pack,
                unit_price,
                target_qty,
                seed_key,
                expires_at,
                now
              ]
            )
        end
      end)
    end)

    :ok
  end

  defp close_order_remainder_in_tx(
         order_id,
         hub_id,
         side,
         asset_kind,
         asset_id,
         unit_pack,
         unit_price,
         qty_rem,
         owner_cid,
         escrow_id,
         reason_tag,
         now
       ) do
    cond do
      qty_rem == 0 ->
        %{
          order_id: order_id,
          refunded_currency: 0,
          delivery_id: nil,
          balance: read_balance_in_tx(owner_cid)
        }

      side == "buy" ->
        refund = qty_rem * unit_price
        entries = [{{:escrow, escrow_id}, -refund}, {{:character, owner_cid}, refund}]

        with {:ok, normalized} <- Contract.validate_entries(entries),
             {:ok, _tx} <-
               Economy.post_in_tx(
                 "market:buy_#{reason_tag}:#{order_id}",
                 "market_buy_refund",
                 normalized,
                 %{hub_id: hub_id, order_id: order_id, reason: reason_tag}
               ) do
          %{
            order_id: order_id,
            refunded_currency: refund,
            delivery_id: nil,
            balance: read_balance_in_tx(owner_cid)
          }
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      side == "sell" ->
        source_kind = if reason_tag == "expire", do: "sell_expired", else: "sell_cancel"

        delivery_id =
          insert_delivery_in_tx(
            hub_id,
            owner_cid,
            asset_kind,
            asset_id,
            qty_rem * unit_pack,
            source_kind,
            order_id,
            now
          )

        %{
          order_id: order_id,
          refunded_currency: 0,
          delivery_id: delivery_id,
          balance: read_balance_in_tx(owner_cid)
        }
    end
  end

  @doc false
  # 供同库事务内的 DataService.Contracts 复用统一待领交付箱（不造第二套待领箱表与领取协议）。
  def insert_contract_delivery_in_tx(
        hub_id,
        owner_cid,
        asset_kind,
        asset_id,
        amount,
        source_kind,
        source_contract_id,
        now
      ) do
    [[id]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO market_deliveries
          (hub_id, owner_cid, asset_kind, asset_id, amount, source_kind, source_contract_id, status, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $8)
        RETURNING id
        """,
        [hub_id, owner_cid, asset_kind, asset_id, amount, source_kind, source_contract_id, now]
      ).rows

    id
  end

  @doc false
  # 供同库事务内的 Market / Contracts 共用：将税费按枢纽分润比例拆给 `{:org, hub_org_id}` 与 `{:system, :sink}`。
  def fee_entries(fee, _hub_org_id, _org_fee_share_bps) when not is_integer(fee) or fee <= 0,
    do: []

  def fee_entries(fee, hub_org_id, org_fee_share_bps)
      when is_integer(hub_org_id) and hub_org_id > 0 and is_integer(org_fee_share_bps) and
             org_fee_share_bps > 0 do
    {:ok, %{org_share: org_share, sink_share: sink_share}} =
      RepContract.split_fee(fee, org_fee_share_bps)

    if(org_share > 0, do: [{{:org, hub_org_id}, org_share}], else: []) ++
      if(sink_share > 0, do: [{{:system, :sink}, sink_share}], else: [])
  end

  def fee_entries(fee, _hub_org_id, _org_fee_share_bps), do: [{{:system, :sink}, fee}]

  @doc false
  # 供同库事务内的 Market / Contracts 共用：将成员税后净收入按其公会 `tax_bps` 抽成至 `{:org, guild_id}`。
  def payout_entries_in_tx(_cid, net) when not is_integer(net) or net <= 0, do: []

  def payout_entries_in_tx(cid, net) when is_integer(cid) and cid > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT c.guild_id, COALESCE(g.tax_bps, 0)
           FROM characters c
           LEFT JOIN orgs g ON g.id = c.guild_id
           WHERE c.id = $1
           """,
           [cid]
         ).rows do
      [[guild_id, tax_bps]] when is_integer(guild_id) and guild_id > 0 and tax_bps > 0 ->
        {:ok, %{guild_share: guild_share, member_net: member_net}} =
          RepContract.split_guild_tax(net, tax_bps)

        if(member_net > 0, do: [{{:character, cid}, member_net}], else: []) ++
          if(guild_share > 0, do: [{{:org, guild_id}, guild_share}], else: [])

      _ ->
        [{{:character, cid}, net}]
    end
  end

  @doc false
  def maybe_award_rep_in_tx(key, cid, hub_org_id, gross, reason, meta)
      when is_integer(hub_org_id) and hub_org_id > 0 do
    gain = RepContract.trade_reputation_gain(gross)

    if gain > 0 do
      Reputation.adjust_in_tx(key, cid, hub_org_id, gain, reason, meta)
    end

    :ok
  end

  def maybe_award_rep_in_tx(_key, _cid, _hub_org_id, _gross, _reason, _meta), do: :ok

  defp insert_delivery_in_tx(
         hub_id,
         owner_cid,
         asset_kind,
         asset_id,
         amount,
         source_kind,
         source_order_id,
         now
       ) do
    [[id]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO market_deliveries
          (hub_id, owner_cid, asset_kind, asset_id, amount, source_kind, source_order_id, status, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $8)
        RETURNING id
        """,
        [hub_id, owner_cid, asset_kind, asset_id, amount, source_kind, source_order_id, now]
      ).rows

    id
  end

  defp read_balance_in_tx(cid) do
    case Ecto.Adapters.SQL.query!(
           Repo,
           "SELECT balance FROM economy_accounts WHERE kind = 'character' AND owner_id = $1",
           [Integer.to_string(cid)]
         ).rows do
      [[bal]] -> bal
      [] -> 0
    end
  end

  defp valid_order_params?(hub_id, cid, asset_kind, asset_id, unit_pack, unit_price, quantity) do
    is_binary(hub_id) and byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
      is_integer(cid) and cid > 0 and asset_kind == 1 and
      is_integer(asset_id) and asset_id > 0 and
      is_integer(unit_pack) and unit_pack > 0 and
      is_integer(unit_price) and unit_price > 0 and
      is_integer(quantity) and quantity > 0
  end

  defp decode_order([
         id,
         hub_id,
         side,
         asset_kind,
         asset_id,
         unit_pack,
         unit_price,
         qty_total,
         qty_remaining,
         owner_kind,
         owner_cid,
         status,
         escrow_id,
         expires_at,
         inserted_at
       ]) do
    %{
      order_id: id,
      hub_id: hub_id,
      side: side,
      asset_kind: asset_kind,
      asset_id: asset_id,
      unit_pack: unit_pack,
      unit_price: unit_price,
      qty_total: qty_total,
      qty_remaining: qty_remaining,
      owner_kind: owner_kind,
      owner_cid: owner_cid,
      status: status,
      escrow_id: escrow_id,
      expires_at: to_datetime(expires_at),
      inserted_at: to_datetime(inserted_at)
    }
  end

  defp decode_delivery([
         id,
         hub_id,
         owner_cid,
         asset_kind,
         asset_id,
         amount,
         source_kind,
         source_order_id,
         status,
         claim_settlement_id
       ]) do
    %{
      delivery_id: id,
      hub_id: hub_id,
      owner_cid: owner_cid,
      asset_kind: asset_kind,
      asset_id: asset_id,
      amount: amount,
      source_kind: source_kind,
      source_order_id: source_order_id,
      status: status,
      claim_settlement_id: claim_settlement_id
    }
  end

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
end
