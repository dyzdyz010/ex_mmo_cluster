defmodule DataService.Repo.Migrations.CreateCharacterSpells do
  use Ecto.Migration

  # 全局系统功能（Hello 50）：角色云端法术书（character_spells）与 9 格战斗技能栏（character_skill_bars）。
  def up do
    create table(:character_spells) do
      add(:cid, :bigint, null: false)
      add(:name, :text, null: false)
      add(:program, :binary, null: false)
      add(:catalog_digest, :binary, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:character_spells, :character_spells_valid_cid, check: "cid > 0"))

    create(
      constraint(:character_spells, :character_spells_valid_name,
        check: "octet_length(name) BETWEEN 1 AND 64"
      )
    )

    create(
      constraint(:character_spells, :character_spells_valid_program,
        check: "octet_length(program) BETWEEN 1 AND 512"
      )
    )

    create(
      constraint(:character_spells, :character_spells_valid_catalog_digest,
        check: "octet_length(catalog_digest) = 32"
      )
    )

    create(unique_index(:character_spells, [:cid, :name]))
    create(index(:character_spells, [:cid, :id]))

    create table(:character_skill_bars, primary_key: false) do
      add(:cid, :bigint, primary_key: true, null: false)
      add(:slots, :jsonb, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:character_skill_bars, :character_skill_bars_valid_cid, check: "cid > 0"))
  end

  def down do
    drop(table(:character_skill_bars))
    drop(table(:character_spells))
  end
end
