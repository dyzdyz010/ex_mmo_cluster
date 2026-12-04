defmodule DataService.Repo.Migrations.CreateEconomyE4Tables do
  use Ecto.Migration

  # 全局流通与经济系统切片 E4（docs/10-active/economy/2026-12-02-economy-e4-reputation-and-contracts-design.md）：
  # 1. orgs.tax_bps：公会成员成交净收入抽成比例（0..2000 bps），抽成入 {:org, guild_id}；
  # 2. character_reputations / reputation_entries：严格遵循 Factions.md §4 的个人对势力声望账本；
  # 3. economy_contracts：EVE 式多物料打包合约（公开/定向、双向货币与最多 16 项材料打包）；
  # 4. market_deliveries.source_contract_id：复用既有待领交付箱承载合约交割与退货。
  def up do
    alter table(:orgs) do
      add(:tax_bps, :integer, null: false, default: 0)
    end

    create(constraint(:orgs, :orgs_valid_tax_bps, check: "tax_bps >= 0 AND tax_bps <= 2000"))

    create table(:character_reputations) do
      add(:character_id, :bigint, null: false)
      add(:org_id, :bigint, null: false)
      add(:score, :bigint, null: false, default: 0)
      add(:revision, :bigint, null: false, default: 0)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:character_reputations, [:character_id, :org_id]))

    create(
      constraint(:character_reputations, :character_reputations_valid_ids,
        check: "character_id > 0 AND org_id > 0"
      )
    )

    create table(:reputation_entries) do
      add(:idempotency_key, :string, null: false)
      add(:character_id, :bigint, null: false)
      add(:org_id, :bigint, null: false)
      add(:delta, :bigint, null: false)
      add(:reason, :string, null: false)
      add(:meta, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:reputation_entries, [:idempotency_key]))
    create(index(:reputation_entries, [:character_id, :org_id, :id]))

    create(
      constraint(:reputation_entries, :reputation_entries_valid_row,
        check: "character_id > 0 AND org_id > 0 AND delta <> 0"
      )
    )

    create table(:economy_contracts) do
      add(:hub_id, :string, null: false)
      add(:issuer_cid, :bigint, null: false)
      add(:assignee_cid, :bigint)
      add(:acceptor_cid, :bigint)
      add(:status, :string, null: false, default: "open")
      add(:offer_currency, :bigint, null: false, default: 0)
      add(:ask_currency, :bigint, null: false, default: 0)
      add(:offer_assets, :map, null: false, default: %{})
      add(:ask_assets, :map, null: false, default: %{})
      add(:escrow_id, :string)
      add(:broker_fee, :bigint, null: false, default: 0)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:completed_at, :utc_datetime_usec)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:economy_contracts, :economy_contracts_valid_parties,
        check:
          "issuer_cid > 0 AND (assignee_cid IS NULL OR (assignee_cid > 0 AND assignee_cid <> issuer_cid)) AND (acceptor_cid IS NULL OR (acceptor_cid > 0 AND acceptor_cid <> issuer_cid))"
      )
    )

    create(
      constraint(:economy_contracts, :economy_contracts_valid_amounts,
        check: "offer_currency >= 0 AND ask_currency >= 0 AND broker_fee >= 0"
      )
    )

    create(
      constraint(:economy_contracts, :economy_contracts_valid_status,
        check: "status IN ('open', 'completed', 'cancelled', 'expired')"
      )
    )

    create(index(:economy_contracts, [:hub_id, :status, :expires_at]))
    create(index(:economy_contracts, [:issuer_cid, :status]))
    create(index(:economy_contracts, [:assignee_cid, :status]))

    alter table(:market_deliveries) do
      add(:source_contract_id, :bigint)
    end
  end

  def down do
    alter table(:market_deliveries) do
      remove(:source_contract_id)
    end

    drop(table(:economy_contracts))
    drop(table(:reputation_entries))
    drop(table(:character_reputations))

    drop(constraint(:orgs, :orgs_valid_tax_bps))

    alter table(:orgs) do
      remove(:tax_bps)
    end
  end
end
