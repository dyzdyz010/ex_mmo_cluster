defmodule DataService.Economy do
  @moduledoc """
  全局系统功能：统一基础货币的 PostgreSQL 不可变复式记账账本（唯一真值）。

  所有货币移动均由借贷分录组成并满足全局零和不变量（`SUM(economy_accounts.balance) == 0`）：
  - 投放来自 `{:system, :faucet}`（允许负值，`|balance|` 为全服累计投放总量）；
  - 税收与系统回收进入 `{:system, :sink}`（非负）；
  - 非投放账户同时受业务层校验与数据库 `CHECK (balance >= 0)` 双重保护；
  - 所有多账户事务严格按 `account_id ASC` 顺序 `SELECT ... FOR UPDATE` 消除死锁；
  - 通过唯一 `idempotency_key` 与 `ON CONFLICT DO NOTHING` 实现并发幂等防重放。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  require Logger

  alias DataService.Repo
  alias MmoContracts.Economy, as: Contract

  @type settlement :: %{
          settlement_id: String.t(),
          kind: String.t(),
          scene_id: integer(),
          status: String.t(),
          payload: map(),
          world_seq: integer() | nil,
          reason: String.t() | nil,
          expires_at: DateTime.t(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @doc "只读查询角色钱包快照（惰性：未开户返回余额 0、版本 0，不写库）。"
  @spec wallet_state(pos_integer()) :: %{
          balance: non_neg_integer(),
          revision: non_neg_integer()
        }
  def wallet_state(cid) when is_integer(cid) and cid > 0 do
    {kind, owner_id} = Contract.encode_account_key({:character, cid})

    case Ecto.Adapters.SQL.query!(
           Repo,
           "SELECT balance, revision FROM economy_accounts WHERE kind = $1 AND owner_id = $2",
           [kind, owner_id]
         ).rows do
      [[balance, revision]] -> %{balance: balance, revision: revision}
      [] -> %{balance: 0, revision: 0}
    end
  end

  @doc "只读查询任意账户当前余额（未开户返回 0，不写库）。"
  @spec balance(Contract.account_key()) :: integer()
  def balance(account_key) do
    {kind, owner_id} = Contract.encode_account_key(account_key)

    case Ecto.Adapters.SQL.query!(
           Repo,
           "SELECT balance FROM economy_accounts WHERE kind = $1 AND owner_id = $2",
           [kind, owner_id]
         ).rows do
      [[bal]] -> bal
      [] -> 0
    end
  end

  @doc "只读查询账户最近分录（按分录 id 倒序）。"
  @spec recent_entries(Contract.account_key(), pos_integer()) :: [map()]
  def recent_entries(account_key, limit \\ 20) when is_integer(limit) and limit > 0 do
    {kind, owner_id} = Contract.encode_account_key(account_key)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT e.id, e.transaction_id, t.idempotency_key, t.kind, e.delta, t.meta, e.inserted_at
      FROM economy_entries e
      JOIN economy_accounts a ON a.id = e.account_id
      JOIN economy_transactions t ON t.id = e.transaction_id
      WHERE a.kind = $1 AND a.owner_id = $2
      ORDER BY e.id DESC
      LIMIT $3
      """,
      [kind, owner_id, limit]
    ).rows
    |> Enum.map(fn [id, tx_id, key, tx_kind, delta, meta, inserted_at] ->
      %{
        id: id,
        tx_id: tx_id,
        idempotency_key: key,
        kind: tx_kind,
        delta: delta,
        meta: meta,
        inserted_at: inserted_at
      }
    end)
  end

  @doc "从 `{:system, :faucet}` 向目标账户投放整数基础货币（例如 Test-only 夹具或运营发放）。"
  @spec grant(String.t(), Contract.account_key(), pos_integer(), map()) ::
          {:ok, map()} | {:error, term()}
  def grant(idempotency_key, to_account, amount, meta \\ %{})

  def grant(idempotency_key, to_account, amount, meta)
      when is_integer(amount) and amount > 0 do
    post(
      idempotency_key,
      "operator_grant",
      [{{:system, :faucet}, -amount}, {to_account, amount}],
      meta
    )
  end

  def grant(_idempotency_key, _to_account, _amount, _meta), do: {:error, :invalid_amount}

  @doc "两个账户之间的幂等防死锁转账。"
  @spec transfer(
          String.t(),
          Contract.account_key(),
          Contract.account_key(),
          pos_integer(),
          String.t(),
          map()
        ) :: {:ok, map()} | {:error, term()}
  def transfer(idempotency_key, from_account, to_account, amount, kind \\ "transfer", meta \\ %{})

  def transfer(idempotency_key, from_account, to_account, amount, kind, meta)
      when is_integer(amount) and amount > 0 do
    post(idempotency_key, kind, [{from_account, -amount}, {to_account, amount}], meta)
  end

  def transfer(_idempotency_key, _from, _to, _amount, _kind, _meta),
    do: {:error, :invalid_amount}

  @doc """
  提交一笔零和复式记账事务。

  先在事务外完成纯契约校验（非空、合法账户、非零整数、零和），再在单 PG 事务内：
  1. 以 `ON CONFLICT (idempotency_key) DO NOTHING` 占位，并发重放直接返回原事务；
  2. 按 `(kind, owner_id)` 升序惰性建户，再按 `account_id ASC` 加 `FOR UPDATE` 行锁；
  3. 校验非投放账户余额非负、更新余额与 revision、插入不可变分录；
  4. 提交成功后记录结构化日志 `economy_ledger_commit`。
  """
  @spec post(String.t(), String.t(), [{Contract.account_key(), integer()}], map()) ::
          {:ok, map()} | {:error, term()}
  def post(idempotency_key, kind, entries, meta \\ %{})

  def post(idempotency_key, kind, entries, meta)
      when is_binary(idempotency_key) and byte_size(idempotency_key) > 0 and is_binary(kind) and
             byte_size(kind) > 0 and is_map(meta) do
    with {:ok, normalized} <- Contract.validate_entries(entries) do
      case Repo.transaction(fn ->
             case post_in_tx(idempotency_key, kind, normalized, meta) do
               {:ok, result} -> result
               {:error, reason} -> Repo.rollback(reason)
             end
           end) do
        {:ok, result} ->
          unless result.replayed do
            Logger.info(
              "economy_ledger_commit tx_id=#{result.tx_id} idempotency_key=#{idempotency_key} kind=#{kind} " <>
                "accounts=#{inspect(Enum.map(normalized, &elem(&1, 0)))} deltas=#{inspect(Enum.map(normalized, &elem(&1, 1)))} total_check=0"
            )
          end

          {:ok, result}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def post(_idempotency_key, _kind, _entries, _meta), do: {:error, :invalid_transaction}

  @doc """
  结算 Step 1（单 PG 事务）：插入 `:reserved` 结算单，并在 `gross_currency > 0` 时把买方资金扣入 `{:escrow, settlement_id}`。
  同 `settlement_id` 重复调用幂等返回已存在结算单，不重复扣款。
  """
  @spec reserve_settlement(String.t(), map()) :: {:ok, settlement()} | {:error, term()}
  def reserve_settlement(settlement_id, attrs)
      when is_binary(settlement_id) and byte_size(settlement_id) > 0 and is_map(attrs) do
    with {:ok, spec} <- normalize_reserve_attrs(attrs) do
      now = DateTime.utc_now()

      stored_payload =
        spec.payload
        |> Map.put("payer_cid", spec.payer_cid)
        |> Map.put("payee_cid", spec.payee_cid)
        |> Map.put("gross_currency", spec.gross_currency)
        |> Map.put("tax_currency", spec.tax_currency)

      Repo.transaction(fn ->
        inserted =
          Ecto.Adapters.SQL.query!(
            Repo,
            """
            INSERT INTO economy_settlements
              (settlement_id, kind, scene_id, status, payload, expires_at, inserted_at, updated_at)
            VALUES ($1, $2, $3, 'reserved', $4, $5, $6, $6)
            ON CONFLICT (settlement_id) DO NOTHING
            RETURNING settlement_id, kind, scene_id, status, payload, world_seq, reason, expires_at, inserted_at, updated_at
            """,
            [settlement_id, spec.kind, spec.scene_id, stored_payload, spec.expires_at, now]
          ).rows

        case inserted do
          [row] ->
            if spec.gross_currency > 0 do
              entries = [
                {{:character, spec.payer_cid}, -spec.gross_currency},
                {{:escrow, settlement_id}, spec.gross_currency}
              ]

              with {:ok, normalized} <- Contract.validate_entries(entries),
                   {:ok, _tx} <-
                     post_in_tx(
                       "settlement:#{settlement_id}:reserve",
                       "escrow_reserve",
                       normalized,
                       %{settlement_id: settlement_id, kind: spec.kind, scene_id: spec.scene_id}
                     ) do
                decode_settlement(row)
              else
                {:error, reason} -> Repo.rollback(reason)
              end
            else
              decode_settlement(row)
            end

          [] ->
            case fetch_settlement_in_tx(settlement_id, false) do
              nil -> Repo.rollback(:settlement_not_found)
              existing -> existing
            end
        end
      end)
    end
  end

  def reserve_settlement(_settlement_id, _attrs), do: {:error, :invalid_settlement}

  @doc """
  结算 Step 3a（单 PG 事务）：将 `:reserved` 结算单推进为 `:committed`，把 Escrow 净额放款给卖方、税额记入 `{:system, :sink}`。
  已 `:committed` 时幂等返回；已 `:aborted` 时显式拒绝 `{:error, :already_aborted}`。
  """
  @spec commit_settlement(String.t(), non_neg_integer()) :: {:ok, settlement()} | {:error, term()}
  def commit_settlement(settlement_id, world_seq)
      when is_binary(settlement_id) and byte_size(settlement_id) > 0 and is_integer(world_seq) and
             world_seq >= 0 do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      case fetch_settlement_in_tx(settlement_id, true) do
        nil ->
          Repo.rollback(:settlement_not_found)

        %{status: "committed"} = existing ->
          existing

        %{status: "aborted"} ->
          Repo.rollback(:already_aborted)

        %{status: "reserved", payload: payload} = current ->
          gross = Map.fetch!(payload, "gross_currency")
          tax = Map.fetch!(payload, "tax_currency")
          payee_cid = Map.fetch!(payload, "payee_cid")

          if gross > 0 do
            net = gross - tax

            entries =
              [{{:escrow, settlement_id}, -gross}] ++
                if(net > 0, do: [{{:character, payee_cid}, net}], else: []) ++
                if(tax > 0, do: [{{:system, :sink}, tax}], else: [])

            with {:ok, normalized} <- Contract.validate_entries(entries),
                 {:ok, _tx} <-
                   post_in_tx(
                     "settlement:#{settlement_id}:release",
                     "escrow_release",
                     normalized,
                     %{
                       settlement_id: settlement_id,
                       kind: current.kind,
                       scene_id: current.scene_id,
                       world_seq: world_seq,
                       tax_currency: tax
                     }
                   ) do
              :ok
            else
              {:error, reason} -> Repo.rollback(reason)
            end
          end

          [updated] =
            Ecto.Adapters.SQL.query!(
              Repo,
              """
              UPDATE economy_settlements
              SET status = 'committed', world_seq = $2, updated_at = $3
              WHERE settlement_id = $1
              RETURNING settlement_id, kind, scene_id, status, payload, world_seq, reason, expires_at, inserted_at, updated_at
              """,
              [settlement_id, world_seq, now]
            ).rows

          decode_settlement(updated)
      end
    end)
  end

  def commit_settlement(_settlement_id, _world_seq), do: {:error, :invalid_settlement}

  @doc """
  结算 Step 3b（单 PG 事务）：将 `:reserved` 结算单推进为 `:aborted`，把 Escrow 全额退回买方。
  已 `:aborted` 时幂等返回；已 `:committed` 时显式拒绝 `{:error, :already_committed}`。
  """
  @spec abort_settlement(String.t(), atom() | String.t()) ::
          {:ok, settlement()} | {:error, term()}
  def abort_settlement(settlement_id, reason)
      when is_binary(settlement_id) and byte_size(settlement_id) > 0 do
    reason_text = to_string(reason)
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      case fetch_settlement_in_tx(settlement_id, true) do
        nil ->
          Repo.rollback(:settlement_not_found)

        %{status: "aborted"} = existing ->
          existing

        %{status: "committed"} ->
          Repo.rollback(:already_committed)

        %{status: "reserved", payload: payload} = current ->
          gross = Map.fetch!(payload, "gross_currency")
          payer_cid = Map.fetch!(payload, "payer_cid")

          if gross > 0 do
            entries = [
              {{:escrow, settlement_id}, -gross},
              {{:character, payer_cid}, gross}
            ]

            with {:ok, normalized} <- Contract.validate_entries(entries),
                 {:ok, _tx} <-
                   post_in_tx(
                     "settlement:#{settlement_id}:refund",
                     "escrow_refund",
                     normalized,
                     %{
                       settlement_id: settlement_id,
                       kind: current.kind,
                       scene_id: current.scene_id,
                       reason: reason_text
                     }
                   ) do
              :ok
            else
              {:error, err} -> Repo.rollback(err)
            end
          end

          [updated] =
            Ecto.Adapters.SQL.query!(
              Repo,
              """
              UPDATE economy_settlements
              SET status = 'aborted', reason = $2, updated_at = $3
              WHERE settlement_id = $1
              RETURNING settlement_id, kind, scene_id, status, payload, world_seq, reason, expires_at, inserted_at, updated_at
              """,
              [settlement_id, reason_text, now]
            ).rows

          decode_settlement(updated)
      end
    end)
  end

  def abort_settlement(_settlement_id, _reason), do: {:error, :invalid_settlement}

  @doc "只读查询单条结算单。"
  @spec get_settlement(String.t()) :: settlement() | nil
  def get_settlement(settlement_id) when is_binary(settlement_id) do
    fetch_settlement_in_tx(settlement_id, false)
  end

  @doc "扫描已过期且仍处于 `reserved` 状态的结算单，供超时恢复器裁决。"
  @spec expired_reserved_settlements(DateTime.t(), pos_integer()) :: [settlement()]
  def expired_reserved_settlements(%DateTime{} = now \\ DateTime.utc_now(), limit \\ 100)
      when is_integer(limit) and limit > 0 do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT settlement_id, kind, scene_id, status, payload, world_seq, reason, expires_at, inserted_at, updated_at
      FROM economy_settlements
      WHERE status = 'reserved' AND expires_at <= $1
      ORDER BY expires_at ASC, settlement_id ASC
      LIMIT $2
      """,
      [now, limit]
    ).rows
    |> Enum.map(&decode_settlement/1)
  end

  @doc """
  全库只读零和审计：
  - `total_balance`：所有账户余额总和（恒应为 0）；
  - `tx_imbalanced_count`：分录之和不为 0 的异常事务数（恒应为 0）；
  - `orphan_escrows`：余额非 0 但没有对应活跃 `reserved` 结算单的孤儿托管账户数（恒应为 0）；
  - `faucet_issued` / `sink_collected`：累计投放与累计回收总量。
  """
  @spec audit_zero_sum() :: %{
          ok: boolean(),
          total_balance: integer(),
          tx_imbalanced_count: non_neg_integer(),
          orphan_escrows: non_neg_integer(),
          faucet_issued: non_neg_integer(),
          sink_collected: non_neg_integer()
        }
  def audit_zero_sum do
    [[total_balance]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT COALESCE(SUM(balance), 0)::bigint FROM economy_accounts",
        []
      ).rows

    [[tx_imbalanced_count]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT COUNT(*)::bigint FROM (
          SELECT transaction_id FROM economy_entries GROUP BY transaction_id HAVING SUM(delta) <> 0
        ) AS imbalanced
        """,
        []
      ).rows

    [[orphan_escrows]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT COUNT(*)::bigint
        FROM economy_accounts a
        LEFT JOIN economy_settlements s
          ON s.settlement_id = a.owner_id AND s.status = 'reserved'
        LEFT JOIN market_orders m
          ON m.escrow_id = a.owner_id AND m.status = 'open'
        LEFT JOIN economy_contracts c
          ON c.escrow_id = a.owner_id AND c.status = 'open'
        WHERE a.kind = 'escrow' AND a.balance <> 0 AND s.settlement_id IS NULL AND m.id IS NULL AND c.id IS NULL
        """,
        []
      ).rows

    faucet_balance = balance({:system, :faucet})
    sink_balance = balance({:system, :sink})

    %{
      ok: total_balance == 0 and tx_imbalanced_count == 0 and orphan_escrows == 0,
      total_balance: total_balance,
      tx_imbalanced_count: tx_imbalanced_count,
      orphan_escrows: orphan_escrows,
      faucet_issued: abs(faucet_balance),
      sink_collected: sink_balance
    }
  end

  # ---- 内部事务辅助（仅在 Repo.transaction 内调用）

  @doc false
  # 供同库事务内的 DataService.Market 组合原子记账（外部请走 post/4）。
  def post_in_tx(idempotency_key, kind, normalized_entries, meta) do
    now = DateTime.utc_now()

    inserted_tx =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO economy_transactions (idempotency_key, kind, meta, inserted_at)
        VALUES ($1, $2, $3, $4)
        ON CONFLICT (idempotency_key) DO NOTHING
        RETURNING id
        """,
        [idempotency_key, kind, meta, now]
      ).rows

    case inserted_tx do
      [] ->
        # 并发重放或历史重放：等待先到事务提交后读取原事务记录
        [[tx_id, existing_kind]] =
          Ecto.Adapters.SQL.query!(
            Repo,
            "SELECT id, kind FROM economy_transactions WHERE idempotency_key = $1",
            [idempotency_key]
          ).rows

        {:ok,
         %{tx_id: tx_id, idempotency_key: idempotency_key, kind: existing_kind, replayed: true}}

      [[tx_id]] ->
        encoded_pairs =
          normalized_entries
          |> Enum.map(fn {account, delta} -> {Contract.encode_account_key(account), delta} end)

        delta_by_pair = Map.new(encoded_pairs)
        sorted_pairs = encoded_pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort()

        ensure_accounts_in_tx(sorted_pairs, now)
        locked_accounts = lock_accounts_asc_in_tx(sorted_pairs)

        with :ok <- verify_balances(locked_accounts, delta_by_pair) do
          Enum.each(locked_accounts, fn %{id: id, pair: pair} ->
            delta = Map.fetch!(delta_by_pair, pair)

            Ecto.Adapters.SQL.query!(
              Repo,
              """
              UPDATE economy_accounts
              SET balance = balance + $2, revision = revision + 1, updated_at = $3
              WHERE id = $1
              """,
              [id, delta, now]
            )

            Ecto.Adapters.SQL.query!(
              Repo,
              """
              INSERT INTO economy_entries (transaction_id, account_id, delta, inserted_at)
              VALUES ($1, $2, $3, $4)
              """,
              [tx_id, id, delta, now]
            )
          end)

          {:ok, %{tx_id: tx_id, idempotency_key: idempotency_key, kind: kind, replayed: false}}
        end
    end
  end

  # 按 (kind, owner_id) 字典序插入，避免并发首次开户时唯一索引冲突成环。
  defp ensure_accounts_in_tx(sorted_pairs, now) do
    Enum.each(sorted_pairs, fn {kind, owner_id} ->
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO economy_accounts (kind, owner_id, balance, revision, inserted_at, updated_at)
        VALUES ($1, $2, 0, 0, $3, $3)
        ON CONFLICT (kind, owner_id) DO NOTHING
        """,
        [kind, owner_id, now]
      )
    end)
  end

  # 先取全部涉及账户的主键，再严格按 id ASC 执行 SELECT ... FOR UPDATE 彻底消除多账户死锁。
  defp lock_accounts_asc_in_tx(sorted_pairs) do
    kinds = Enum.map(sorted_pairs, &elem(&1, 0))
    owners = Enum.map(sorted_pairs, &elem(&1, 1))

    ids =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT a.id
        FROM economy_accounts a
        JOIN UNNEST($1::text[], $2::text[]) AS req(kind, owner_id)
          ON a.kind = req.kind AND a.owner_id = req.owner_id
        ORDER BY a.id ASC
        """,
        [kinds, owners]
      ).rows
      |> Enum.map(&hd/1)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, kind, owner_id, balance, revision
      FROM economy_accounts
      WHERE id = ANY($1::bigint[])
      ORDER BY id ASC
      FOR UPDATE
      """,
      [ids]
    ).rows
    |> Enum.map(fn [id, kind, owner_id, balance, revision] ->
      %{id: id, pair: {kind, owner_id}, balance: balance, revision: revision}
    end)
  end

  defp verify_balances(locked_accounts, delta_by_pair) do
    Enum.reduce_while(locked_accounts, :ok, fn %{pair: pair, balance: bal}, :ok ->
      delta = Map.fetch!(delta_by_pair, pair)

      if pair == {"system", "faucet"} or bal + delta >= 0 do
        {:cont, :ok}
      else
        {:halt, {:error, :insufficient_funds}}
      end
    end)
  end

  defp fetch_settlement_in_tx(settlement_id, for_update?) do
    suffix = if for_update?, do: " FOR UPDATE", else: ""

    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT settlement_id, kind, scene_id, status, payload, world_seq, reason, expires_at, inserted_at, updated_at
           FROM economy_settlements
           WHERE settlement_id = $1#{suffix}
           """,
           [settlement_id]
         ).rows do
      [row] -> decode_settlement(row)
      [] -> nil
    end
  end

  defp decode_settlement([
         settlement_id,
         kind,
         scene_id,
         status,
         payload,
         world_seq,
         reason,
         expires_at,
         inserted_at,
         updated_at
       ]) do
    %{
      settlement_id: settlement_id,
      kind: kind,
      scene_id: scene_id,
      status: status,
      payload: payload,
      world_seq: world_seq,
      reason: reason,
      expires_at: to_datetime(expires_at),
      inserted_at: to_datetime(inserted_at),
      updated_at: to_datetime(updated_at)
    }
  end

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp normalize_reserve_attrs(attrs) do
    kind = Map.get(attrs, :kind)
    scene_id = Map.get(attrs, :scene_id)
    payer_cid = Map.get(attrs, :payer_cid)
    payee_cid = Map.get(attrs, :payee_cid)
    gross = Map.get(attrs, :gross_currency, 0)
    tax = Map.get(attrs, :tax_currency, 0)
    payload = Map.get(attrs, :payload, %{})
    expires_at = Map.get(attrs, :expires_at)

    cond do
      not (is_binary(kind) and byte_size(kind) > 0) ->
        {:error, :invalid_settlement}

      not (is_integer(scene_id) and scene_id > 0) ->
        {:error, :invalid_settlement}

      not (is_integer(gross) and gross >= 0 and is_integer(tax) and tax >= 0 and tax <= gross) ->
        {:error, :invalid_amount}

      gross > 0 and
          not (is_integer(payer_cid) and payer_cid > 0 and is_integer(payee_cid) and
                 payee_cid > 0 and payer_cid != payee_cid) ->
        {:error, :invalid_account}

      not match?(%DateTime{}, expires_at) or not is_map(payload) ->
        {:error, :invalid_settlement}

      true ->
        {:ok,
         %{
           kind: kind,
           scene_id: scene_id,
           payer_cid: payer_cid,
           payee_cid: payee_cid,
           gross_currency: gross,
           tax_currency: tax,
           payload: payload,
           expires_at: expires_at
         }}
    end
  end
end
