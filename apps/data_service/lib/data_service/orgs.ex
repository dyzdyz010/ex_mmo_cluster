defmodule DataService.Orgs do
  @moduledoc """
  全局系统功能：组织、成员与立场的持久真值（Voxim Docs/Factions.md §2、§3）。

  `profile/1` 在登录时把角色的主链与所属组织的立场组装成 `MmoContracts.Relation` 档案，随实体值传播；
  立场在会话期间不刷新（P1 只有登录前写入的作者数据，运行时变更与补发见 Factions §10）。
  其余函数是写入入口：P1 由 Test-only 作者脚本调用，P4 的玩家公会操作复用同一组函数。
  """

  import Ecto.Query, only: [from: 2]

  alias DataService.Repo
  alias DataService.Schema.{Character, Org, OrgStanding}

  @doc "按名字取或建国家。"
  def ensure_nation(name), do: ensure(%{kind: "nation", name: name})

  @doc "按名字取或建公会；`nation_id` 为 nil 表示不属于任何国家。"
  def ensure_guild(name, nation_id),
    do: ensure(%{kind: "guild", name: name, nation_id: nation_id})

  defp ensure(attrs) do
    case Repo.get_by(Org, name: attrs.name) do
      nil -> %Org{} |> Org.changeset(attrs) |> Repo.insert()
      org -> {:ok, org}
    end
  end

  @doc "写入（覆盖）`from` 对 `to` 的立场。"
  def put_standing(from_id, to_id, relation, locked, source) do
    %OrgStanding{}
    |> OrgStanding.changeset(%{
      from_org_id: from_id,
      to_org_id: to_id,
      relation: Atom.to_string(relation),
      locked: locked,
      source: source
    })
    |> Repo.insert(
      on_conflict: {:replace, [:relation, :locked, :source, :updated_at]},
      conflict_target: [:from_org_id, :to_org_id]
    )
  end

  @doc """
  把角色放进组织。加入公会时国家随公会（无国家的公会则清空国家）；直接入籍国家时，
  若原公会不属于该国则离开公会。主链每层最多一个（Factions §2.1）。
  """
  def join(cid, org_id) do
    org = Repo.get!(Org, org_id)
    character = Repo.get!(Character, cid)

    chain =
      case org.kind do
        "guild" ->
          %{guild_id: org.id, nation_id: org.nation_id}

        "nation" ->
          guild = character.guild_id && Repo.get!(Org, character.guild_id)
          keep = guild != nil and guild.nation_id == org.id
          %{guild_id: if(keep, do: guild.id), nation_id: org.id}
      end

    character |> Ecto.Changeset.change(chain) |> Repo.update()
  end

  @doc "离开公会；国籍保留。"
  def leave_guild(cid) do
    Repo.get!(Character, cid) |> Ecto.Changeset.change(guild_id: nil) |> Repo.update()
  end

  @doc "设置组织交易税率（0..2000 bps）；成员成交净收入按该比例划入 `{:org, org_id}` 金库。"
  @spec set_tax_bps(pos_integer(), non_neg_integer()) :: {:ok, Org.t()} | {:error, term()}
  def set_tax_bps(org_id, tax_bps)
      when is_integer(org_id) and org_id > 0 and is_integer(tax_bps) and tax_bps >= 0 and
             tax_bps <= 2_000 do
    case Repo.get(Org, org_id) do
      nil -> {:error, :org_not_found}
      org -> org |> Org.changeset(%{tax_bps: tax_bps}) |> Repo.update()
    end
  end

  def set_tax_bps(_org_id, _tax_bps), do: {:error, :invalid_bps}

  @doc "从组织金库 `{:org, org_id}` 幂等划拨资金给指定角色（复用复式记账零和转账）。"
  @spec withdraw_org_funds(String.t(), pos_integer(), pos_integer(), pos_integer(), map()) ::
          {:ok, map()} | {:error, term()}
  def withdraw_org_funds(idempotency_key, org_id, to_cid, amount, meta \\ %{})
      when is_binary(idempotency_key) and is_integer(org_id) and org_id > 0 and
             is_integer(to_cid) and to_cid > 0 and is_integer(amount) and amount > 0 do
    case Repo.get(Org, org_id) do
      nil ->
        {:error, :org_not_found}

      _org ->
        DataService.Economy.transfer(
          idempotency_key,
          {:org, org_id},
          {:character, to_cid},
          amount,
          "org_withdraw",
          Map.put(meta, :org_id, org_id)
        )
    end
  end

  @doc """
  一次性查询角色与指定枢纽组织的阵营上下文：
  - `org_relation`：`hub_org_id` 视角下的组织关系（`:own | :friendly | :neutral | :hostile`）；
  - `guild_id` / `guild_tax_bps`：角色所属公会及其当前交易税率；
  - `nation_id`：角色所属国家。
  角色不存在或未加入组织时安全返回默认中立与 0 公会税。
  """
  @spec character_hub_context(pos_integer(), pos_integer() | nil) :: %{
          org_relation: :own | :friendly | :neutral | :hostile,
          guild_id: pos_integer() | nil,
          guild_tax_bps: non_neg_integer(),
          nation_id: pos_integer() | nil
        }
  def character_hub_context(cid, hub_org_id) when is_integer(cid) and cid > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT c.guild_id, c.nation_id, COALESCE(g.tax_bps, 0)
           FROM characters c
           LEFT JOIN orgs g ON g.id = c.guild_id
           WHERE c.id = $1
           """,
           [cid]
         ).rows do
      [[guild_id, nation_id, guild_tax_bps]] ->
        org_relation = resolve_org_relation(hub_org_id, guild_id, nation_id)

        %{
          org_relation: org_relation,
          guild_id: guild_id,
          guild_tax_bps: guild_tax_bps,
          nation_id: nation_id
        }

      [] ->
        %{org_relation: :neutral, guild_id: nil, guild_tax_bps: 0, nation_id: nil}
    end
  end

  @doc "批量查询角色名称映射 `%{cid => name}`，缺失角色省略。"
  @spec character_names([pos_integer()]) :: %{pos_integer() => String.t()}
  def character_names([]), do: %{}

  def character_names(cids) when is_list(cids) do
    ids = cids |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT id, name FROM characters WHERE id = ANY($1::bigint[])",
        [ids]
      ).rows
      |> Map.new(fn [id, name] -> {id, name} end)
    end
  end

  defp resolve_org_relation(nil, _guild_id, _nation_id), do: :neutral

  defp resolve_org_relation(hub_org_id, guild_id, _nation_id) when guild_id == hub_org_id,
    do: :own

  defp resolve_org_relation(hub_org_id, _guild_id, nation_id) when nation_id == hub_org_id,
    do: :own

  defp resolve_org_relation(hub_org_id, guild_id, nation_id) do
    targets = Enum.reject([guild_id, nation_id], &is_nil/1)

    if targets == [] do
      :neutral
    else
      rows =
        Ecto.Adapters.SQL.query!(
          Repo,
          """
          SELECT to_org_id, relation, locked
          FROM org_standings
          WHERE from_org_id = $1 AND to_org_id = ANY($2::bigint[])
          """,
          [hub_org_id, targets]
        ).rows

      pick_hub_standing(rows, guild_id, nation_id)
    end
  end

  defp pick_hub_standing([], _guild_id, _nation_id), do: :neutral

  defp pick_hub_standing(rows, guild_id, nation_id) do
    locked = Enum.find(rows, fn [_to, _rel, l] -> l end)

    chosen =
      locked ||
        Enum.find(rows, fn [to, _rel, _l] -> to == guild_id end) ||
        Enum.find(rows, fn [to, _rel, _l] -> to == nation_id end)

    case chosen do
      [_, "friendly", _] -> :friendly
      [_, "hostile", _] -> :hostile
      _ -> :neutral
    end
  end

  @doc "`MmoContracts.Relation` 档案：名字、主链与主链上组织对外的立场。"
  def profile(%Character{} = character) do
    ids = Enum.reject([character.guild_id, character.nation_id], &is_nil/1)
    orgs = Repo.all(from(o in Org, where: o.id in ^ids)) |> Map.new(&{&1.id, &1})
    standings = Repo.all(from(s in OrgStanding, where: s.from_org_id in ^ids))

    %{
      name: character.name,
      guild: org_ref(orgs[character.guild_id]),
      nation: org_ref(orgs[character.nation_id]),
      standings:
        for s <- standings do
          %{
            from: if(s.from_org_id == character.guild_id, do: :guild, else: :nation),
            to: s.to_org_id,
            relation: String.to_existing_atom(s.relation),
            locked: s.locked,
            source: s.source
          }
        end
    }
  end

  defp org_ref(nil), do: nil
  defp org_ref(%Org{id: id, name: name}), do: %{id: id, name: name}
end
