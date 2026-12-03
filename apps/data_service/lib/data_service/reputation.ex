defmodule DataService.Reputation do
  @moduledoc """
  全局系统功能（经济 E4a / 阵营 §4 共用）：角色对 NPC/枢纽势力的个人声望账本（PostgreSQL 权威真值）。

  不变量：
  - 惰性读取：未产生过记录的角色对势力声望为 0，不写库；
  - 不可变流水：每笔声望变动必须附带唯一 `idempotency_key` 与 `reason`，并发重放只生效一次；
  - 原子更新：流水插入与 `character_reputations` 累加在同一 PostgreSQL 事务内完成。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  require Logger

  alias DataService.Repo
  alias MmoContracts.Reputation, as: Contract

  @doc "只读查询角色对指定势力的个人声望分（未记录返回 0，不写库）。"
  @spec score(pos_integer(), pos_integer() | nil) :: integer()
  def score(cid, org_id) when is_integer(cid) and cid > 0 and is_integer(org_id) and org_id > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           "SELECT score FROM character_reputations WHERE character_id = $1 AND org_id = $2",
           [cid, org_id]
         ).rows do
      [[s]] -> s
      [] -> 0
    end
  end

  def score(_cid, nil), do: 0

  @doc "只读查询角色对指定势力的声望流水（倒序）。"
  @spec recent_entries(pos_integer(), pos_integer(), pos_integer()) :: [map()]
  def recent_entries(cid, org_id, limit \\ 20)
      when is_integer(cid) and cid > 0 and is_integer(org_id) and org_id > 0 and
             is_integer(limit) and limit > 0 do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, idempotency_key, delta, reason, meta, inserted_at
      FROM reputation_entries
      WHERE character_id = $1 AND org_id = $2
      ORDER BY id DESC
      LIMIT $3
      """,
      [cid, org_id, limit]
    ).rows
    |> Enum.map(fn [id, key, delta, reason, meta, inserted_at] ->
      %{
        id: id,
        idempotency_key: key,
        delta: delta,
        reason: reason,
        meta: meta,
        inserted_at: inserted_at
      }
    end)
  end

  @doc "幂等记录一笔个人声望变动，返回最新声望分、档位与是否重放。"
  @spec adjust(String.t(), pos_integer(), pos_integer(), integer(), String.t(), map()) ::
          {:ok, %{score: integer(), tier: Contract.tier(), replayed: boolean()}}
          | {:error, term()}
  def adjust(idempotency_key, cid, org_id, delta, reason, meta \\ %{})

  def adjust(idempotency_key, cid, org_id, delta, reason, meta)
      when is_binary(idempotency_key) and byte_size(idempotency_key) > 0 and
             is_integer(cid) and cid > 0 and is_integer(org_id) and org_id > 0 and
             is_integer(delta) and delta != 0 and is_binary(reason) and byte_size(reason) > 0 and
             is_map(meta) do
    case Repo.transaction(fn ->
           adjust_in_tx(idempotency_key, cid, org_id, delta, reason, meta)
         end) do
      {:ok, res} ->
        unless res.replayed do
          Logger.info(
            "reputation_adjust cid=#{cid} org_id=#{org_id} delta=#{delta} new_score=#{res.score} tier=#{res.tier} reason=#{reason}"
          )
        end

        {:ok, res}

      {:error, err} ->
        {:error, err}
    end
  end

  def adjust(_key, _cid, _org_id, _delta, _reason, _meta), do: {:error, :invalid_reputation_entry}

  @doc false
  # 供同库事务内的 DataService.Market / DataService.Contracts 组合记账。
  def adjust_in_tx(idempotency_key, cid, org_id, delta, reason, meta \\ %{})
      when is_binary(idempotency_key) and byte_size(idempotency_key) > 0 and
             is_integer(cid) and cid > 0 and is_integer(org_id) and org_id > 0 and
             is_integer(delta) and delta != 0 do
    now = DateTime.utc_now()

    inserted =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO reputation_entries
          (idempotency_key, character_id, org_id, delta, reason, meta, inserted_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
        ON CONFLICT (idempotency_key) DO NOTHING
        RETURNING id
        """,
        [idempotency_key, cid, org_id, delta, reason, meta, now]
      ).rows

    case inserted do
      [] ->
        current = score(cid, org_id)
        %{score: current, tier: Contract.standing_tier(current), replayed: true}

      [[_id]] ->
        [[new_score]] =
          Ecto.Adapters.SQL.query!(
            Repo,
            """
            INSERT INTO character_reputations
              (character_id, org_id, score, revision, inserted_at, updated_at)
            VALUES ($1, $2, $3, 1, $4, $4)
            ON CONFLICT (character_id, org_id) DO UPDATE
              SET score = character_reputations.score + EXCLUDED.score,
                  revision = character_reputations.revision + 1,
                  updated_at = EXCLUDED.updated_at
            RETURNING score
            """,
            [cid, org_id, delta, now]
          ).rows

        %{score: new_score, tier: Contract.standing_tier(new_score), replayed: false}
    end
  end
end
