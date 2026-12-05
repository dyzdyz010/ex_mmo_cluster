defmodule DataService.Repo.Migrations.CreateParties do
  use Ecto.Migration

  # 全局系统功能：服务端权威队伍与成员表（WorldServer.Party 持久化真值）。
  # 数据库层一次性约束单角色至多归属一支队伍（party_members.character_id 唯一）与命名队伍幂等（parties.slug 部分唯一）。
  def up do
    create table(:parties) do
      add(:slug, :text)
      add(:name, :text, null: false)
      add(:leader_cid, :bigint, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:parties, :parties_valid_name, check: "octet_length(name) BETWEEN 1 AND 64")
    )

    create(constraint(:parties, :parties_valid_leader, check: "leader_cid > 0"))

    create(
      unique_index(:parties, [:slug],
        where: "slug IS NOT NULL",
        name: :parties_slug_unique_index
      )
    )

    create table(:party_members, primary_key: false) do
      add(:party_id, references(:parties, on_delete: :delete_all), null: false)
      add(:character_id, :bigint, primary_key: true, null: false)
      add(:role, :text, null: false, default: "member")
      add(:joined_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:party_members, :party_members_valid_cid, check: "character_id > 0"))

    create(
      constraint(:party_members, :party_members_valid_role, check: "role IN ('leader', 'member')")
    )

    create(index(:party_members, [:party_id]))
  end

  def down do
    drop(table(:party_members))
    drop(table(:parties))
  end
end
