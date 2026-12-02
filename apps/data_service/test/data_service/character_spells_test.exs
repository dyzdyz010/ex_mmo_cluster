defmodule DataService.CharacterSpellsTest do
  @moduledoc """
  只测试（真实模块集成，隔离 PostgreSQL）：
  验证 `DataService.CharacterSpells`：
  - 法术书 CRUD、名称裁剪与控制字符/长度校验、程序与摘要长度校验、`id ASC` 排序；
  - 同角色 `(cid, name)` 唯一与跨角色 `cid` 隔离；
  - 默认 `max_spells = 24` 上限及咨询锁下的并发创建竞态保护（不超发）；
  - 64 位雪花 `cid` 咨询锁兼容；
  - 9 格战斗技能栏保存、空数组重置、重复非空格与越权/不存在 `spell_id` 拒绝；
  - 删除法术在同一事务锁内原子清空技能栏中对应的 `kind == 3` 格子。
  """
  use ExUnit.Case, async: false

  alias DataService.{CharacterSpells, Repo}

  @digest :binary.copy(<<0x11>>, 32)
  @digest2 :binary.copy(<<0x22>>, 32)
  @prog <<2, 1, 1, 0, 7>>
  @prog2 <<2, 1, 1, 0, 8, 0>>

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      "TRUNCATE TABLE character_skill_bars, character_spells RESTART IDENTITY CASCADE",
      []
    )

    :ok
  end

  defp empty_slot, do: %{kind: 0, tool_id: 0, spell_id: 0, preset_id: ""}
  defp tool_slot(tid), do: %{kind: 1, tool_id: tid, spell_id: 0, preset_id: ""}
  defp preset_slot(pid), do: %{kind: 2, tool_id: 0, spell_id: 0, preset_id: pid}
  defp mine_slot(sid), do: %{kind: 3, tool_id: 0, spell_id: sid, preset_id: ""}

  test "空角色快照、CRUD、名称裁剪、字段校验与 id ASC 顺序" do
    assert CharacterSpells.max_spells() == 24

    assert %{max_spells: 24, spells: [], has_skill_bar: false, skill_bar: []} =
             CharacterSpells.snapshot(1001)

    # 非法名称、程序与摘要
    assert {:error, :invalid_name} = CharacterSpells.create(1001, "   ", @prog, @digest)
    assert {:error, :invalid_name} = CharacterSpells.create(1001, "a\nb", @prog, @digest)
    assert {:error, :invalid_name} = CharacterSpells.create(1001, "a\x7fb", @prog, @digest)

    assert {:error, :invalid_name} =
             CharacterSpells.create(1001, String.duplicate("a", 65), @prog, @digest)

    assert {:error, :invalid_program} = CharacterSpells.create(1001, "空程序", <<>>, @digest)

    assert {:error, :invalid_program} =
             CharacterSpells.create(1001, "超长", :binary.copy(<<1>>, 513), @digest)

    assert {:error, :invalid_catalog_digest} =
             CharacterSpells.create(1001, "短摘要", @prog, <<1, 2, 3>>)

    t1 = ~U[2026-12-01 00:00:01.000000Z]
    t2 = ~U[2026-12-01 00:00:02.000000Z]
    t3 = ~U[2026-12-01 00:00:03.000000Z]

    assert {:ok, s1} = CharacterSpells.create(1001, "  火球术  ", @prog, @digest, now: t1)
    assert s1.name == "火球术"
    assert s1.program == @prog
    assert s1.catalog_digest == @digest
    assert s1.updated_at_ms == DateTime.to_unix(t1, :millisecond)

    assert {:ok, s2} = CharacterSpells.create(1001, "照明术", @prog2, @digest, now: t2)
    assert s2.spell_id > s1.spell_id

    # 同名更新自身允许，且改程序与时间戳生效；改为已有他名拒绝
    assert {:ok, s1_updated} =
             CharacterSpells.update(1001, s1.spell_id, "火球术", @prog2, @digest2, now: t3)

    assert s1_updated.spell_id == s1.spell_id
    assert s1_updated.program == @prog2
    assert s1_updated.catalog_digest == @digest2
    assert s1_updated.updated_at_ms == DateTime.to_unix(t3, :millisecond)

    assert {:error, :duplicate_name} =
             CharacterSpells.update(1001, s1.spell_id, "照明术", @prog2, @digest2)

    assert {:ok, s1_renamed} =
             CharacterSpells.update(1001, s1.spell_id, " 爆裂火球 ", @prog2, @digest2, now: t3)

    assert s1_renamed.name == "爆裂火球"

    snap = CharacterSpells.snapshot(1001)

    assert Enum.map(snap.spells, &{&1.spell_id, &1.name}) == [
             {s1.spell_id, "爆裂火球"},
             {s2.spell_id, "照明术"}
           ]
  end

  test "同角色 (cid, name) 唯一与跨角色 cid 隔离（含 64 位雪花 cid）" do
    snowflake_cid = 9_123_456_789_012_345

    assert {:ok, s1} = CharacterSpells.create(1001, "炎弹", @prog, @digest)
    assert {:error, :duplicate_name} = CharacterSpells.create(1001, "炎弹", @prog2, @digest)
    assert {:error, :duplicate_name} = CharacterSpells.create(1001, " 炎弹 ", @prog2, @digest)

    # 不同角色允许同名（包括 64 位雪花 cid）
    assert {:ok, s2} = CharacterSpells.create(snowflake_cid, "炎弹", @prog, @digest)
    assert s2.spell_id != s1.spell_id

    # 跨角色更新与删除必须返回 :not_found 且不影响原角色
    assert {:error, :not_found} =
             CharacterSpells.update(snowflake_cid, s1.spell_id, "篡改", @prog2, @digest)

    assert {:error, :not_found} = CharacterSpells.delete(snowflake_cid, s1.spell_id)
    assert [%{spell_id: id, name: "炎弹"}] = CharacterSpells.snapshot(1001).spells
    assert id == s1.spell_id
  end

  test "默认 24 条上限与并发创建在事务咨询锁下绝不超限" do
    for i <- 1..24 do
      assert {:ok, _} = CharacterSpells.create(2001, "咒语-#{i}", @prog, @digest)
    end

    assert {:error, :spell_limit_reached} =
             CharacterSpells.create(2001, "咒语-25", @prog, @digest)

    assert length(CharacterSpells.snapshot(2001).spells) == 24

    # 并发竞态测试：20 个并发请求争夺 max_spells = 5
    results =
      1..20
      |> Enum.map(fn i ->
        Task.async(fn ->
          CharacterSpells.create(2002, "竞态-#{i}", @prog, @digest, max_spells: 5)
        end)
      end)
      |> Enum.map(&Task.await(&1, 15_000))

    oks = Enum.filter(results, &match?({:ok, _}, &1))
    limit_errs = Enum.filter(results, &(&1 == {:error, :spell_limit_reached}))

    assert length(oks) == 5
    assert length(limit_errs) == 15
    assert length(CharacterSpells.snapshot(2002, max_spells: 5).spells) == 5
  end

  test "技能栏保存、重置、校验（重复/非法/越权 spell_id）及删咒语原子联动清空" do
    assert {:ok, s1} = CharacterSpells.create(3001, "火球", @prog, @digest)
    assert {:ok, s2} = CharacterSpells.create(3001, "护盾", @prog2, @digest)
    assert {:ok, other} = CharacterSpells.create(3002, "他人咒语", @prog, @digest)

    valid_bar = [
      tool_slot(1),
      preset_slot("fireball"),
      mine_slot(s1.spell_id),
      mine_slot(s2.spell_id),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot()
    ]

    assert :ok = CharacterSpells.save_skill_bar(3001, valid_bar)
    snap = CharacterSpells.snapshot(3001)
    assert snap.has_skill_bar == true
    assert snap.skill_bar == valid_bar

    # 拒绝：数量不对
    assert {:error, :invalid_skill_bar} =
             CharacterSpells.save_skill_bar(3001, Enum.take(valid_bar, 8))

    # 拒绝：重复的非空格（Tool / Preset / Mine）
    dup_tool = List.replace_at(valid_bar, 4, tool_slot(1))
    dup_preset = List.replace_at(valid_bar, 4, preset_slot("fireball"))
    dup_mine = List.replace_at(valid_bar, 4, mine_slot(s1.spell_id))
    assert {:error, :invalid_skill_bar} = CharacterSpells.save_skill_bar(3001, dup_tool)
    assert {:error, :invalid_skill_bar} = CharacterSpells.save_skill_bar(3001, dup_preset)
    assert {:error, :invalid_skill_bar} = CharacterSpells.save_skill_bar(3001, dup_mine)

    # 拒绝：不存在的 spell_id 或他人的 spell_id
    unknown_mine = List.replace_at(valid_bar, 4, mine_slot(999_999))
    foreign_mine = List.replace_at(valid_bar, 4, mine_slot(other.spell_id))
    assert {:error, :invalid_skill_bar} = CharacterSpells.save_skill_bar(3001, unknown_mine)
    assert {:error, :invalid_skill_bar} = CharacterSpells.save_skill_bar(3001, foreign_mine)

    # 拒绝：字段畸形
    bad_slot = List.replace_at(valid_bar, 4, %{kind: 1, tool_id: 0, spell_id: 0, preset_id: ""})
    assert {:error, :invalid_skill_bar} = CharacterSpells.save_skill_bar(3001, bad_slot)

    # 删除 s1：原子删除法术并清空技能栏里第 3 格（index 2），保留其余格子不变
    assert :ok = CharacterSpells.delete(3001, s1.spell_id)
    assert {:error, :not_found} = CharacterSpells.delete(3001, s1.spell_id)

    after_delete = CharacterSpells.snapshot(3001)
    assert Enum.map(after_delete.spells, & &1.spell_id) == [s2.spell_id]
    assert after_delete.has_skill_bar == true
    assert after_delete.skill_bar == List.replace_at(valid_bar, 2, empty_slot())

    # 传空列表 [] 重置为默认（has_skill_bar = false）
    assert :ok = CharacterSpells.save_skill_bar(3001, [])
    after_reset = CharacterSpells.snapshot(3001)
    assert after_reset.has_skill_bar == false
    assert after_reset.skill_bar == []
  end
end
