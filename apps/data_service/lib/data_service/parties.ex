defmodule DataService.Parties do
  @moduledoc """
  全局系统功能：服务端权威队伍表（`parties` / `party_members`）的持久化存取。

  遵循与 `DataService.NpcSpecs`、`DataService.CharacterStore` 相同的模块函数范式：
  直接走 `DataService.Repo`，业务不变量（成员上限、队长移交、队聊规则）唯一归属 `WorldServer.Party`，
  数据库层用主键与唯一索引兜底“单角色至多一队”和 `slug` 幂等唯一性。
  """
  import Ecto.Query, only: [from: 2]

  alias DataService.Repo

  @parties "parties"
  @members "party_members"

  @doc "判断持久化仓库进程是否已启动；离线单测（`--no-start`）时安全返回 `false`。"
  @spec available?() :: boolean()
  def available?, do: Process.whereis(Repo) != nil

  @doc """
  载入全部已持久化队伍与成员（左连接 `characters` 补全姓名与角色种类）。
  按队伍 `id` 升序返回 `[%{id, slug, name, leader_cid, members: [%{cid, name, kind, role}]}]`。
  """
  @spec list_all() :: [map()]
  def list_all do
    party_rows =
      from(p in @parties,
        order_by: [asc: p.id],
        select: %{id: p.id, slug: p.slug, name: p.name, leader_cid: p.leader_cid}
      )
      |> Repo.all()

    member_rows =
      from(m in @members,
        left_join: c in "characters",
        on: c.id == m.character_id,
        order_by: [asc: m.joined_at, asc: m.character_id],
        select: %{
          party_id: m.party_id,
          cid: m.character_id,
          role: m.role,
          name: c.name,
          kind: c.kind
        }
      )
      |> Repo.all()
      |> Enum.group_by(& &1.party_id)

    Enum.map(party_rows, fn party ->
      members =
        member_rows
        |> Map.get(party.id, [])
        |> Enum.map(fn m ->
          %{
            cid: m.cid,
            name: m.name || "actor #{m.cid}",
            kind: kind_code(m.kind),
            role: role_atom(m.role)
          }
        end)

      Map.put(party, :members, members)
    end)
  end

  @doc "批量读取角色基础档案（`%{cid => %{name, kind}}`）；未知 cid 不在返回表中。"
  @spec character_profiles([integer()]) :: %{
          optional(integer()) => %{name: String.t(), kind: 0 | 1}
        }
  def character_profiles([]), do: %{}

  def character_profiles(cids) when is_list(cids) do
    if available?() do
      from(c in "characters",
        where: c.id in ^cids,
        select: {c.id, c.name, c.kind}
      )
      |> Repo.all()
      |> Map.new(fn {cid, name, kind} ->
        {cid, %{name: name || "actor #{cid}", kind: kind_code(kind)}}
      end)
    else
      %{}
    end
  end

  @doc "创建新队伍并把队长写入成员表（同一事务），返回 `{:ok, party_id}`。"
  @spec create_party(integer(), String.t(), String.t() | nil) ::
          {:ok, integer()} | {:error, term()}
  def create_party(leader_cid, name, slug \\ nil)
      when is_integer(leader_cid) and leader_cid > 0 and is_binary(name) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      {_count, [%{id: party_id}]} =
        Repo.insert_all(
          @parties,
          [
            %{
              slug: slug,
              name: name,
              leader_cid: leader_cid,
              inserted_at: now,
              updated_at: now
            }
          ],
          returning: [:id]
        )

      Repo.insert_all(@members, [
        %{
          party_id: party_id,
          character_id: leader_cid,
          role: "leader",
          joined_at: now
        }
      ])

      party_id
    end)
  rescue
    e in Postgrex.Error -> {:error, {:db_error, e.postgres.code}}
  end

  @doc "写入成员行；若同角色已在某队会触发唯一键错误（调用方应先校验）。"
  @spec add_member(integer(), integer(), :leader | :member) :: :ok | {:error, term()}
  def add_member(party_id, cid, role \\ :member)
      when is_integer(party_id) and is_integer(cid) and cid > 0 do
    now = DateTime.utc_now()

    Repo.insert_all(
      @members,
      [
        %{
          party_id: party_id,
          character_id: cid,
          role: Atom.to_string(role),
          joined_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: :character_id
    )

    :ok
  rescue
    e in Postgrex.Error -> {:error, {:db_error, e.postgres.code}}
  end

  @doc "移除某角色的队伍成员记录。"
  @spec remove_member(integer()) :: :ok
  def remove_member(cid) when is_integer(cid) and cid > 0 do
    Repo.delete_all(from(m in @members, where: m.character_id == ^cid))
    :ok
  end

  @doc "在事务内更新队伍队长并同步成员角色列。"
  @spec update_leader(integer(), integer()) :: :ok | {:error, term()}
  def update_leader(party_id, new_leader_cid)
      when is_integer(party_id) and is_integer(new_leader_cid) and new_leader_cid > 0 do
    now = DateTime.utc_now()

    case Repo.transaction(fn ->
           Repo.update_all(from(p in @parties, where: p.id == ^party_id),
             set: [leader_cid: new_leader_cid, updated_at: now]
           )

           Repo.update_all(
             from(m in @members, where: m.party_id == ^party_id and m.role == "leader"),
             set: [role: "member"]
           )

           Repo.update_all(
             from(m in @members,
               where: m.party_id == ^party_id and m.character_id == ^new_leader_cid
             ),
             set: [role: "leader"]
           )
         end) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "删除整支队伍（外键 `on_delete: :delete_all` 级联清理成员）。"
  @spec delete_party(integer()) :: :ok
  def delete_party(party_id) when is_integer(party_id) do
    Repo.delete_all(from(p in @parties, where: p.id == ^party_id))
    :ok
  end

  defp kind_code("npc"), do: 1
  defp kind_code(1), do: 1
  defp kind_code(_), do: 0

  defp role_atom("leader"), do: :leader
  defp role_atom(_), do: :member
end
