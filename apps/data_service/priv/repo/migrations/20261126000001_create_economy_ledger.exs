defmodule DataService.Repo.Migrations.CreateEconomyLedger do
  use Ecto.Migration

  # 全局流通与经济复式记账账本（docs/10-active/economy/2026-11-26-circulation-and-economy-design.md）：
  # - economy_accounts：货币账户真值，非系统投放账户施加 CHECK (balance >= 0) 物理防线；
  # - economy_transactions：不可变事务头，唯一 idempotency_key 防网络重试重放；
  # - economy_entries：借贷分录明细，每条非零且单笔事务提交前强制零和；
  # - economy_settlements：跨 World 托管结算单，供超时恢复器按 (status, expires_at) 扫描自愈。
  def up do
    create table(:economy_accounts) do
      add(:kind, :string, null: false)
      add(:owner_id, :string, null: false)
      add(:balance, :bigint, null: false, default: 0)
      add(:revision, :bigint, null: false, default: 0)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:economy_accounts, [:kind, :owner_id]))

    create(
      constraint(:economy_accounts, :economy_accounts_valid_kind,
        check: "kind IN ('character', 'escrow', 'system', 'org')"
      )
    )

    create(
      constraint(:economy_accounts, :economy_accounts_non_negative_balance,
        check: "(kind = 'system' AND owner_id = 'faucet') OR balance >= 0"
      )
    )

    create table(:economy_transactions) do
      add(:idempotency_key, :string, null: false)
      add(:kind, :string, null: false)
      add(:meta, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:economy_transactions, [:idempotency_key]))

    create table(:economy_entries) do
      add(:transaction_id, references(:economy_transactions, on_delete: :restrict), null: false)
      add(:account_id, references(:economy_accounts, on_delete: :restrict), null: false)
      add(:delta, :bigint, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:economy_entries, :economy_entries_non_zero_delta, check: "delta <> 0")
    )

    create(index(:economy_entries, [:transaction_id]))
    create(index(:economy_entries, [:account_id, :id]))

    create table(:economy_settlements, primary_key: false) do
      add(:settlement_id, :string, primary_key: true)
      add(:kind, :string, null: false)
      add(:scene_id, :bigint, null: false)
      add(:status, :string, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:world_seq, :bigint)
      add(:reason, :string)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:economy_settlements, :economy_settlements_valid_status,
        check: "status IN ('reserved', 'committed', 'aborted')"
      )
    )

    create(index(:economy_settlements, [:status, :expires_at]))

    # 预置固定系统账户：faucet（投放源头，允许负值）与 sink（回收黑洞，非负）。
    execute("""
    INSERT INTO economy_accounts (kind, owner_id, balance, revision, inserted_at, updated_at)
    VALUES
      ('system', 'faucet', 0, 0, NOW(), NOW()),
      ('system', 'sink', 0, 0, NOW(), NOW())
    ON CONFLICT (kind, owner_id) DO NOTHING
    """)
  end

  def down do
    drop(table(:economy_settlements))
    drop(table(:economy_entries))
    drop(table(:economy_transactions))
    drop(table(:economy_accounts))
  end
end
