defmodule DataService.Repo.Migrations.CreateMarketTables do
  use Ecto.Migration

  # 全局流通与经济系统切片 E3（EVE 式区域订单簿市场）：
  # - market_orders：按枢纽 hub_id 隔离的区域买/卖限价单与 NPC 种子挂单，按价格优先/时间优先撮合；
  # - market_deliveries：待领交付箱，保存买入成交与撤单/过期退货资产，领取时通过幂等 settlement_id 入 World 包。
  def up do
    create table(:market_orders) do
      add(:hub_id, :string, null: false)
      add(:side, :string, null: false)
      add(:asset_kind, :integer, null: false, default: 1)
      add(:asset_id, :integer, null: false)
      add(:unit_pack, :bigint, null: false)
      add(:unit_price, :bigint, null: false)
      add(:qty_total, :bigint, null: false)
      add(:qty_remaining, :bigint, null: false)
      add(:owner_kind, :string, null: false)
      add(:owner_cid, :bigint)
      add(:seed_key, :string)
      add(:status, :string, null: false, default: "open")
      add(:escrow_id, :string)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:market_orders, :market_orders_valid_side, check: "side IN ('buy', 'sell')"))
    create(constraint(:market_orders, :market_orders_valid_asset, check: "asset_kind = 1 AND asset_id > 0"))
    create(constraint(:market_orders, :market_orders_positive_pack_price, check: "unit_pack > 0 AND unit_price > 0"))

    create(
      constraint(:market_orders, :market_orders_valid_qty,
        check: "qty_total > 0 AND qty_remaining >= 0 AND qty_remaining <= qty_total"
      )
    )

    create(
      constraint(:market_orders, :market_orders_valid_owner,
        check:
          "(owner_kind = 'character' AND owner_cid IS NOT NULL AND owner_cid > 0) OR (owner_kind = 'npc_seed' AND owner_cid IS NULL)"
      )
    )

    create(
      constraint(:market_orders, :market_orders_valid_status,
        check: "status IN ('open', 'filled', 'cancelled', 'expired')"
      )
    )

    create(
      index(:market_orders, [:hub_id, :asset_kind, :asset_id, :side, :status, :unit_price, :inserted_at])
    )

    create(index(:market_orders, [:owner_cid, :status]))
    create(index(:market_orders, [:status, :expires_at]))

    create(
      unique_index(:market_orders, [:hub_id, :seed_key],
        where: "status = 'open' AND seed_key IS NOT NULL",
        name: :market_orders_open_seed_key_idx
      )
    )

    create table(:market_deliveries) do
      add(:hub_id, :string, null: false)
      add(:owner_cid, :bigint, null: false)
      add(:asset_kind, :integer, null: false, default: 1)
      add(:asset_id, :integer, null: false)
      add(:amount, :bigint, null: false)
      add(:source_kind, :string, null: false)
      add(:source_order_id, :bigint)
      add(:status, :string, null: false, default: "pending")
      add(:claim_settlement_id, :string)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:market_deliveries, :market_deliveries_valid_owner, check: "owner_cid > 0"))
    create(constraint(:market_deliveries, :market_deliveries_valid_asset, check: "asset_kind = 1 AND asset_id > 0"))
    create(constraint(:market_deliveries, :market_deliveries_positive_amount, check: "amount > 0"))

    create(
      constraint(:market_deliveries, :market_deliveries_valid_status,
        check: "status IN ('pending', 'claiming', 'claimed')"
      )
    )

    create(index(:market_deliveries, [:owner_cid, :hub_id, :status]))
  end

  def down do
    drop(table(:market_deliveries))
    drop(table(:market_orders))
  end
end
