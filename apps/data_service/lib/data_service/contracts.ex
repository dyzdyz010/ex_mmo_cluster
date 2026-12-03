defmodule DataService.Contracts do
  @moduledoc """
  全局系统功能（经济切片 E4b）：EVE 式多物料打包合约（PostgreSQL 真值）。

  不变量：
  - 单张合约支持最多 16 项 `offer_assets` 与 16 项 `ask_assets`（严格递增去重正整数）及双向货币报价，
    自然覆盖打包出售、打包求购/委托、打包以物易物与定向私密交付；
  - 锁序固定为 `economy_contracts -> market_deliveries -> economy_accounts (id ASC)`，杜绝死锁；
  - 所有托管、交割、税费、枢纽组织分润与公会交易税均在同一 PG 事务内经 `DataService.Economy.post_in_tx/4`
    零和记账；
  - 资产离线交割与并发失败退货统一复用 `market_deliveries` 待领交付箱（`contract_offer` / `contract_ask` /
    `contract_refund`），零吞料、零双花。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  alias DataService.{Economy, Market, Orgs, Repo}
  alias MmoContracts.Economy, as: Contract

  @max_assets 16
  @max_query_rows 32
  @default_ttl_hours 72
  @min_ttl_hours 1
  @max_ttl_hours 168

  @type asset_entry :: %{kind: 1, id: pos_integer(), amount: pos_integer()}

  @doc "查询指定枢纽对角色可见的活跃合约列表（公开 + 发给我的 + 我发起的）。"
  @spec query_hub(String.t(), pos_integer(), keyword()) :: [map()]
  def query_hub(hub_id, cid, opts \\ [])
      when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    scope = Keyword.get(opts, :scope, :all)
    limit = min(Keyword.get(opts, :limit, @max_query_rows), @max_query_rows)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    {scope_sql, scope_params} =
      case scope do
        s when s in [:public, 1] ->
          {" AND assignee_cid IS NULL", []}

        s when s in [:mine, 2] ->
          {" AND issuer_cid = $3", [cid]}

        s when s in [:assigned, 3] ->
          {" AND assignee_cid = $3", [cid]}

        _ ->
          {" AND (assignee_cid IS NULL OR issuer_cid = $3 OR assignee_cid = $3)", [cid]}
      end

    limit_idx = 3 + length(scope_params)

    rows =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT id, hub_id, issuer_cid, assignee_cid, acceptor_cid, status,
               offer_currency, ask_currency, offer_assets, ask_assets,
               escrow_id, broker_fee, expires_at, completed_at, inserted_at
        FROM economy_contracts
        WHERE hub_id = $1 AND status = 'open' AND expires_at > $2#{scope_sql}
        ORDER BY id DESC
        LIMIT $#{limit_idx}
        """,
        [hub_id, now] ++ scope_params ++ [limit]
      ).rows

    contracts = Enum.map(rows, &decode_contract/1)
    names = contracts |> Enum.map(& &1.issuer_cid) |> Orgs.character_names()

    Enum.map(contracts, fn c ->
      Map.put(c, :issuer_name, Map.get(names, c.issuer_cid, ""))
    end)
  end

  @doc "只读查询单条合约详情。"
  @spec get_contract(pos_integer()) :: map() | nil
  def get_contract(contract_id) when is_integer(contract_id) and contract_id > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT id, hub_id, issuer_cid, assignee_cid, acceptor_cid, status,
                  offer_currency, ask_currency, offer_assets, ask_assets,
                  escrow_id, broker_fee, expires_at, completed_at, inserted_at
           FROM economy_contracts
           WHERE id = $1
           """,
           [contract_id]
         ).rows do
      [row] -> decode_contract(row)
      [] -> nil
    end
  end

  @doc """
  校验并规范化创建合约参数（无副作用，供编排层在扣 World 材料前先拦截非法请求）。
  """
  @spec validate_create_attrs(map()) :: {:ok, map()} | {:error, term()}
  def validate_create_attrs(attrs) when is_map(attrs) do
    hub_id = Map.get(attrs, :hub_id)
    issuer_cid = Map.get(attrs, :issuer_cid)
    assignee_cid = normalize_optional_cid(Map.get(attrs, :assignee_cid))
    offer_currency = Map.get(attrs, :offer_currency, 0)
    ask_currency = Map.get(attrs, :ask_currency, 0)
    ttl_hours = Map.get(attrs, :ttl_hours, @default_ttl_hours)

    with true <- is_binary(hub_id) and byte_size(hub_id) > 0 and byte_size(hub_id) <= 64,
         true <- is_integer(issuer_cid) and issuer_cid > 0,
         true <- valid_assignee?(assignee_cid, issuer_cid),
         true <-
           is_integer(offer_currency) and offer_currency >= 0 and
             is_integer(ask_currency) and ask_currency >= 0,
         true <-
           is_integer(ttl_hours) and ttl_hours >= @min_ttl_hours and ttl_hours <= @max_ttl_hours,
         {:ok, offer_assets} <- normalize_assets(Map.get(attrs, :offer_assets, [])),
         {:ok, ask_assets} <- normalize_assets(Map.get(attrs, :ask_assets, [])),
         true <-
           offer_currency > 0 or ask_currency > 0 or offer_assets != [] or ask_assets != [] do
      {:ok,
       %{
         hub_id: hub_id,
         issuer_cid: issuer_cid,
         assignee_cid: assignee_cid,
         offer_currency: offer_currency,
         ask_currency: ask_currency,
         offer_assets: offer_assets,
         ask_assets: ask_assets,
         ttl_hours: ttl_hours
       }}
    else
      {:error, _} = err -> err
      false -> {:error, :invalid_contract}
    end
  end

  @doc """
  计算创建合约的挂单中介费（整数，受声望折扣后的 `broker_fee_bps` 调节）。
  """
  @spec calc_broker_fee(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def calc_broker_fee(offer_currency, ask_currency, broker_fee_bps) do
    basis = max(offer_currency, ask_currency)

    with {:ok, %{fee: fee}} <- Contract.fee_and_net(basis, broker_fee_bps) do
      {:ok, fee}
    end
  end

  @doc """
  创建合约（在 World 已原子扣走 `offer_assets` 后调用，或纯货币/纯求购合约直接调用）：
  - 单 PG 事务写入 `economy_contracts`、托管 `offer_currency` 入 `{:escrow, "contract:<id>"}`、
    扣 `broker_fee` 分流至 `{:org, hub_org_id}` 与 `:sink`；
  - 若并发导致资金不足且 `assets_held_by_world == true`，同事务将 `offer_assets` 退入发起人
    `market_deliveries`（`contract_refund`），绝不吞料。
  """
  @spec create_contract(map()) :: {:ok, map()} | {:error, term()}
  def create_contract(attrs) when is_map(attrs) do
    broker_fee_bps = Map.get(attrs, :broker_fee_bps, 0)
    hub_org_id = Map.get(attrs, :hub_org_id)
    org_fee_share_bps = Map.get(attrs, :org_fee_share_bps, 0)
    settlement_id = Map.fetch!(attrs, :settlement_id)
    assets_held? = Map.get(attrs, :assets_held_by_world, false)
    now = Map.get(attrs, :now, DateTime.utc_now())

    with {:ok, spec} <- validate_create_attrs(attrs),
         {:ok, broker_fee} <-
           calc_broker_fee(spec.offer_currency, spec.ask_currency, broker_fee_bps) do
      expires_at = DateTime.add(now, spec.ttl_hours * 3600, :second)

      case Repo.transaction(fn ->
             [[contract_id]] =
               Ecto.Adapters.SQL.query!(
                 Repo,
                 """
                 INSERT INTO economy_contracts
                   (hub_id, issuer_cid, assignee_cid, status, offer_currency, ask_currency,
                    offer_assets, ask_assets, broker_fee, expires_at, inserted_at, updated_at)
                 VALUES ($1, $2, $3, 'open', $4, $5, $6, $7, $8, $9, $10, $10)
                 RETURNING id
                 """,
                 [
                   spec.hub_id,
                   spec.issuer_cid,
                   spec.assignee_cid,
                   spec.offer_currency,
                   spec.ask_currency,
                   encode_assets_json(spec.offer_assets),
                   encode_assets_json(spec.ask_assets),
                   broker_fee,
                   expires_at,
                   now
                 ]
               ).rows

             escrow_id = if spec.offer_currency > 0, do: "contract:#{contract_id}", else: nil

             if escrow_id do
               Ecto.Adapters.SQL.query!(
                 Repo,
                 "UPDATE economy_contracts SET escrow_id = $2, updated_at = $3 WHERE id = $1",
                 [contract_id, escrow_id, now]
               )
             end

             total_debit = spec.offer_currency + broker_fee

             money_result =
               if total_debit > 0 do
                 entries =
                   [{{:character, spec.issuer_cid}, -total_debit}] ++
                     if(spec.offer_currency > 0,
                       do: [{{:escrow, escrow_id}, spec.offer_currency}],
                       else: []
                     ) ++
                     Market.fee_entries(broker_fee, hub_org_id, org_fee_share_bps)

                 with {:ok, normalized} <- Contract.validate_entries(entries) do
                   Economy.post_in_tx(
                     "contract:create:#{settlement_id}",
                     "contract_create",
                     normalized,
                     %{
                       hub_id: spec.hub_id,
                       contract_id: contract_id,
                       broker_fee: broker_fee
                     }
                   )
                 end
               else
                 {:ok, :zero_currency}
               end

             case money_result do
               {:ok, _} ->
                 {:ok,
                  %{
                    contract_id: contract_id,
                    broker_fee: broker_fee,
                    balance: read_balance_in_tx(spec.issuer_cid)
                  }}

               {:error, :insufficient_funds} ->
                 if assets_held? and spec.offer_assets != [] do
                   # 并发导致余额不足时绝不吞料：撤销刚建合约行并退料入待领交付箱。
                   Ecto.Adapters.SQL.query!(
                     Repo,
                     "UPDATE economy_contracts SET status = 'cancelled', updated_at = $2 WHERE id = $1",
                     [contract_id, now]
                   )

                   refund_assets_to_deliveries_in_tx(
                     spec.hub_id,
                     spec.issuer_cid,
                     spec.offer_assets,
                     "contract_refund",
                     contract_id,
                     now
                   )

                   {:error, :insufficient_funds}
                 else
                   Repo.rollback(:insufficient_funds)
                 end

               {:error, reason} ->
                 Repo.rollback(reason)
             end
           end) do
        {:ok, {:ok, res}} -> {:ok, res}
        {:ok, {:error, reason}} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  承接合约（在 World 已原子扣走 `ask_assets` 后调用，或无 `ask_assets` 时直接调用）：
  - 锁行 `economy_contracts FOR UPDATE` 严防并发双承接；
  - 若此时合约已被抢先承接/取消/过期或余额不足，且 `assets_held_by_world == true`，同事务把已扣的
    `ask_assets` 退入承接人 `market_deliveries`（`contract_refund`），绝不吞料；
  - 正常成交：双边货币零和结算（含 Sales Tax、枢纽分润与双方公会税）、双边多物料分别写入对方
    `market_deliveries`（`contract_offer` / `contract_ask`）、给双方在枢纽组织记小额正声望。
  """
  @spec accept_contract(map()) :: {:ok, map()} | {:error, term()}
  def accept_contract(attrs) when is_map(attrs) do
    hub_id = Map.fetch!(attrs, :hub_id)
    acceptor_cid = Map.fetch!(attrs, :acceptor_cid)
    contract_id = Map.fetch!(attrs, :contract_id)
    sales_tax_bps = Map.get(attrs, :sales_tax_bps, 0)
    hub_org_id = Map.get(attrs, :hub_org_id)
    org_fee_share_bps = Map.get(attrs, :org_fee_share_bps, 0)
    settlement_id = Map.fetch!(attrs, :settlement_id)
    held_ask_assets = Map.get(attrs, :held_ask_assets, [])
    now = Map.get(attrs, :now, DateTime.utc_now())

    case Repo.transaction(fn ->
           case Ecto.Adapters.SQL.query!(
                  Repo,
                  """
                  SELECT id, hub_id, issuer_cid, assignee_cid, acceptor_cid, status,
                         offer_currency, ask_currency, offer_assets, ask_assets,
                         escrow_id, broker_fee, expires_at, completed_at, inserted_at
                  FROM economy_contracts
                  WHERE id = $1
                  FOR UPDATE
                  """,
                  [contract_id]
                ).rows do
             [] ->
               fail_accept_with_refund(
                 hub_id,
                 acceptor_cid,
                 held_ask_assets,
                 nil,
                 :contract_not_found,
                 now
               )

             [row] ->
               c = decode_contract(row)

               cond do
                 c.hub_id != hub_id ->
                   fail_accept_with_refund(
                     hub_id,
                     acceptor_cid,
                     held_ask_assets,
                     c.contract_id,
                     :wrong_hub,
                     now
                   )

                 c.status != "open" ->
                   fail_accept_with_refund(
                     hub_id,
                     acceptor_cid,
                     held_ask_assets,
                     c.contract_id,
                     :contract_not_open,
                     now
                   )

                 DateTime.compare(c.expires_at, now) != :gt ->
                   fail_accept_with_refund(
                     hub_id,
                     acceptor_cid,
                     held_ask_assets,
                     c.contract_id,
                     :contract_expired,
                     now
                   )

                 c.issuer_cid == acceptor_cid ->
                   fail_accept_with_refund(
                     hub_id,
                     acceptor_cid,
                     held_ask_assets,
                     c.contract_id,
                     :cannot_accept_own_contract,
                     now
                   )

                 not is_nil(c.assignee_cid) and c.assignee_cid != acceptor_cid ->
                   fail_accept_with_refund(
                     hub_id,
                     acceptor_cid,
                     held_ask_assets,
                     c.contract_id,
                     :not_contract_assignee,
                     now
                   )

                 true ->
                   settle_open_contract_in_tx(
                     c,
                     acceptor_cid,
                     sales_tax_bps,
                     hub_org_id,
                     org_fee_share_bps,
                     settlement_id,
                     held_ask_assets,
                     now
                   )
               end
           end
         end) do
      {:ok, {:ok, res}} -> {:ok, res}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "发起人撤销尚未成交的合约：退还 `offer_currency` Escrow（不退挂单费）与 `offer_assets` 至待领交付箱。"
  @spec cancel_contract(String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def cancel_contract(hub_id, cid, contract_id, opts \\ [])
      when is_binary(hub_id) and is_integer(cid) and cid > 0 and is_integer(contract_id) and
             contract_id > 0 do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    Repo.transaction(fn ->
      case Ecto.Adapters.SQL.query!(
             Repo,
             """
             SELECT id, hub_id, issuer_cid, assignee_cid, acceptor_cid, status,
                    offer_currency, ask_currency, offer_assets, ask_assets,
                    escrow_id, broker_fee, expires_at, completed_at, inserted_at
             FROM economy_contracts
             WHERE id = $1
             FOR UPDATE
             """,
             [contract_id]
           ).rows do
        [] ->
          Repo.rollback(:contract_not_found)

        [row] ->
          c = decode_contract(row)

          cond do
            c.hub_id != hub_id ->
              Repo.rollback(:wrong_hub)

            c.issuer_cid != cid ->
              Repo.rollback(:not_contract_issuer)

            c.status != "open" ->
              Repo.rollback(:contract_not_open)

            true ->
              Ecto.Adapters.SQL.query!(
                Repo,
                "UPDATE economy_contracts SET status = 'cancelled', updated_at = $2 WHERE id = $1",
                [c.contract_id, now]
              )

              refund_closed_contract_in_tx(c, "cancel", now)
          end
      end
    end)
  end

  @doc "清扫到期合约：更新为 `expired` 并自动退还 Escrow 与 `offer_assets` 至发起人待领交付箱。"
  @spec expire_due_contracts(DateTime.t()) :: non_neg_integer()
  def expire_due_contracts(now \\ DateTime.utc_now()) do
    ids =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT id FROM economy_contracts WHERE status = 'open' AND expires_at <= $1 ORDER BY id ASC LIMIT 200",
        [now]
      ).rows
      |> Enum.map(&hd/1)

    Enum.count(ids, fn id ->
      case Repo.transaction(fn ->
             case Ecto.Adapters.SQL.query!(
                    Repo,
                    """
                    SELECT id, hub_id, issuer_cid, assignee_cid, acceptor_cid, status,
                           offer_currency, ask_currency, offer_assets, ask_assets,
                           escrow_id, broker_fee, expires_at, completed_at, inserted_at
                    FROM economy_contracts
                    WHERE id = $1 AND status = 'open' AND expires_at <= $2
                    FOR UPDATE
                    """,
                    [id, now]
                  ).rows do
               [] ->
                 :skip

               [row] ->
                 c = decode_contract(row)

                 Ecto.Adapters.SQL.query!(
                   Repo,
                   "UPDATE economy_contracts SET status = 'expired', updated_at = $2 WHERE id = $1",
                   [c.contract_id, now]
                 )

                 refund_closed_contract_in_tx(c, "expire", now)
                 :expired
             end
           end) do
        {:ok, :expired} -> true
        _ -> false
      end
    end)
  end

  # ---- 内部事务辅助

  defp settle_open_contract_in_tx(
         c,
         acceptor_cid,
         sales_tax_bps,
         hub_org_id,
         org_fee_share_bps,
         settlement_id,
         held_ask_assets,
         now
       ) do
    entries =
      build_contract_currency_entries_in_tx(
        c,
        acceptor_cid,
        sales_tax_bps,
        hub_org_id,
        org_fee_share_bps
      )

    money_res =
      if entries == [] do
        {:ok, :barter_only}
      else
        with {:ok, normalized} <- Contract.validate_entries(entries) do
          Economy.post_in_tx(
            "contract:accept:#{c.contract_id}:#{settlement_id}",
            "contract_accept",
            normalized,
            %{
              hub_id: c.hub_id,
              contract_id: c.contract_id,
              issuer_cid: c.issuer_cid,
              acceptor_cid: acceptor_cid
            }
          )
        end
      end

    case money_res do
      {:ok, _} ->
        Ecto.Adapters.SQL.query!(
          Repo,
          """
          UPDATE economy_contracts
          SET status = 'completed', acceptor_cid = $2, completed_at = $3, updated_at = $3
          WHERE id = $1
          """,
          [c.contract_id, acceptor_cid, now]
        )

        # 双方多物料写入各自在枢纽的统一待领交付箱，支持完全离线交割。
        refund_assets_to_deliveries_in_tx(
          c.hub_id,
          acceptor_cid,
          c.offer_assets,
          "contract_offer",
          c.contract_id,
          now
        )

        refund_assets_to_deliveries_in_tx(
          c.hub_id,
          c.issuer_cid,
          c.ask_assets,
          "contract_ask",
          c.contract_id,
          now
        )

        gross_total = c.offer_currency + c.ask_currency

        if gross_total > 0 do
          Market.maybe_award_rep_in_tx(
            "rep:contract_issuer:#{c.contract_id}",
            c.issuer_cid,
            hub_org_id,
            gross_total,
            "contract_completed",
            %{hub_id: c.hub_id, contract_id: c.contract_id}
          )

          Market.maybe_award_rep_in_tx(
            "rep:contract_acceptor:#{c.contract_id}",
            acceptor_cid,
            hub_org_id,
            gross_total,
            "contract_completed",
            %{hub_id: c.hub_id, contract_id: c.contract_id}
          )
        end

        {:ok,
         %{
           contract_id: c.contract_id,
           issuer_cid: c.issuer_cid,
           acceptor_cid: acceptor_cid,
           balance: read_balance_in_tx(acceptor_cid)
         }}

      {:error, :insufficient_funds} ->
        fail_accept_with_refund(
          c.hub_id,
          acceptor_cid,
          held_ask_assets,
          c.contract_id,
          :insufficient_funds,
          now
        )

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp build_contract_currency_entries_in_tx(
         c,
         acceptor_cid,
         sales_tax_bps,
         hub_org_id,
         org_fee_share_bps
       ) do
    offer_entries =
      if c.offer_currency > 0 do
        {:ok, %{fee: tax, net: net}} = Contract.fee_and_net(c.offer_currency, sales_tax_bps)

        [{{:escrow, c.escrow_id}, -c.offer_currency}] ++
          Market.payout_entries_in_tx(acceptor_cid, net) ++
          Market.fee_entries(tax, hub_org_id, org_fee_share_bps)
      else
        []
      end

    ask_entries =
      if c.ask_currency > 0 do
        {:ok, %{fee: tax, net: net}} = Contract.fee_and_net(c.ask_currency, sales_tax_bps)

        [{{:character, acceptor_cid}, -c.ask_currency}] ++
          Market.payout_entries_in_tx(c.issuer_cid, net) ++
          Market.fee_entries(tax, hub_org_id, org_fee_share_bps)
      else
        []
      end

    offer_entries ++ ask_entries
  end

  defp fail_accept_with_refund(hub_id, acceptor_cid, held_ask_assets, contract_id, reason, now) do
    if held_ask_assets != [] do
      refund_assets_to_deliveries_in_tx(
        hub_id,
        acceptor_cid,
        held_ask_assets,
        "contract_refund",
        contract_id,
        now
      )

      {:error, reason}
    else
      Repo.rollback(reason)
    end
  end

  defp refund_closed_contract_in_tx(c, reason_tag, now) do
    if c.offer_currency > 0 and is_binary(c.escrow_id) do
      entries = [
        {{:escrow, c.escrow_id}, -c.offer_currency},
        {{:character, c.issuer_cid}, c.offer_currency}
      ]

      with {:ok, normalized} <- Contract.validate_entries(entries),
           {:ok, _tx} <-
             Economy.post_in_tx(
               "contract:#{reason_tag}_refund:#{c.contract_id}",
               "contract_refund",
               normalized,
               %{hub_id: c.hub_id, contract_id: c.contract_id, reason: reason_tag}
             ) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end

    refund_assets_to_deliveries_in_tx(
      c.hub_id,
      c.issuer_cid,
      c.offer_assets,
      "contract_refund",
      c.contract_id,
      now
    )

    %{
      contract_id: c.contract_id,
      refunded_currency: c.offer_currency,
      balance: read_balance_in_tx(c.issuer_cid)
    }
  end

  defp refund_assets_to_deliveries_in_tx(
         hub_id,
         owner_cid,
         assets,
         source_kind,
         contract_id,
         now
       ) do
    Enum.each(assets, fn %{kind: kind, id: id, amount: amount} ->
      Market.insert_contract_delivery_in_tx(
        hub_id,
        owner_cid,
        kind,
        id,
        amount,
        source_kind,
        contract_id,
        now
      )
    end)
  end

  defp normalize_optional_cid(nil), do: nil
  defp normalize_optional_cid(0), do: nil
  defp normalize_optional_cid(cid) when is_integer(cid) and cid > 0, do: cid
  defp normalize_optional_cid(_), do: :invalid

  defp valid_assignee?(nil, _issuer_cid), do: true
  defp valid_assignee?(:invalid, _issuer_cid), do: false
  defp valid_assignee?(assignee, issuer_cid), do: assignee != issuer_cid

  defp normalize_assets(assets) when is_list(assets) and length(assets) <= @max_assets do
    assets
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case normalize_single_asset(item) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} ->
        list = Enum.reverse(rev)
        keys = Enum.map(list, &{&1.kind, &1.id})

        if length(keys) == length(Enum.uniq(keys)) do
          {:ok, Enum.sort_by(list, &{&1.kind, &1.id})}
        else
          {:error, :duplicate_contract_asset}
        end

      err ->
        err
    end
  end

  defp normalize_assets(_), do: {:error, :invalid_contract_assets}

  defp normalize_single_asset(%{kind: 1, id: id, amount: amount})
       when is_integer(id) and id > 0 and is_integer(amount) and amount > 0 do
    {:ok, %{kind: 1, id: id, amount: amount}}
  end

  defp normalize_single_asset(%{kind: 2, id: id, amount: amount})
       when is_integer(id) and id > 0 and is_integer(amount) and amount > 0 do
    {:error, :item_not_implemented}
  end

  defp normalize_single_asset({:material, id, amount})
       when is_integer(id) and id > 0 and is_integer(amount) and amount > 0 do
    {:ok, %{kind: 1, id: id, amount: amount}}
  end

  defp normalize_single_asset({:item, _, _, _}), do: {:error, :item_not_implemented}
  defp normalize_single_asset(_), do: {:error, :invalid_asset}

  defp encode_assets_json(assets) do
    %{
      "items" =>
        Enum.map(assets, fn %{kind: k, id: id, amount: amt} ->
          %{"kind" => k, "id" => id, "amount" => amt}
        end)
    }
  end

  defp decode_assets_json(%{"items" => items}) when is_list(items) do
    Enum.map(items, fn %{"kind" => k, "id" => id, "amount" => amt} ->
      %{kind: k, id: id, amount: amt}
    end)
  end

  defp decode_assets_json(_), do: []

  defp decode_contract([
         id,
         hub_id,
         issuer_cid,
         assignee_cid,
         acceptor_cid,
         status,
         offer_currency,
         ask_currency,
         offer_assets,
         ask_assets,
         escrow_id,
         broker_fee,
         expires_at,
         completed_at,
         inserted_at
       ]) do
    %{
      contract_id: id,
      hub_id: hub_id,
      issuer_cid: issuer_cid,
      assignee_cid: assignee_cid,
      acceptor_cid: acceptor_cid,
      status: status,
      offer_currency: offer_currency,
      ask_currency: ask_currency,
      offer_assets: decode_assets_json(offer_assets),
      ask_assets: decode_assets_json(ask_assets),
      escrow_id: escrow_id,
      broker_fee: broker_fee,
      expires_at: to_datetime(expires_at),
      completed_at: if(completed_at, do: to_datetime(completed_at), else: nil),
      inserted_at: to_datetime(inserted_at)
    }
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

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
end
