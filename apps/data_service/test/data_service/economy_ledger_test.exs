defmodule DataService.EconomyLedgerTest do
  @moduledoc """
  只测试（真实模块集成，隔离 PostgreSQL）：
  验证 `DataService.Economy` 复式记账账本：
  - 惰性钱包查询不写库、系统账户 `{:system, :faucet}` / `{:system, :sink}` 零和守恒；
  - 双向并发转账（50×2）按 `account_id ASC` 加锁零死锁且余额精确守恒；
  - 同 `idempotency_key` 并发重放只记账一次；
  - 余额不足被业务层与 PG `CHECK (balance >= 0)` 双重拒绝；
  - Escrow 结算单 `reserve / commit(含税) / abort(退款)` 幂等与防裂脑、`audit_zero_sum/0` 审计。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Repo}

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      "TRUNCATE TABLE economy_entries, economy_transactions, economy_settlements, economy_accounts RESTART IDENTITY CASCADE",
      []
    )

    :ok
  end

  test "惰性钱包查询返回 0 且不写库；投放后 faucet 为负且全局零和" do
    assert %{balance: 0, revision: 0} = Economy.wallet_state(1001)
    assert Economy.balance({:character, 1001}) == 0
    assert Repo.aggregate("economy_accounts", :count) == 0

    assert {:ok, tx} =
             Economy.grant("grant-1001", {:character, 1001}, 2_500, %{reason: "fixture"})

    assert is_integer(tx.tx_id)
    assert %{balance: 2_500, revision: 1} = Economy.wallet_state(1001)
    assert Economy.balance({:system, :faucet}) == -2_500

    assert %{
             ok: true,
             total_balance: 0,
             tx_imbalanced_count: 0,
             orphan_escrows: 0,
             faucet_issued: 2_500,
             sink_collected: 0
           } = Economy.audit_zero_sum()

    entries = Economy.recent_entries({:character, 1001}, 10)
    assert [%{delta: 2_500, kind: "operator_grant"}] = entries
  end

  test "双向并发转账（A->B 与 B->A 各 50 并发）零死锁且余额精确守恒" do
    assert {:ok, _} = Economy.grant("seed-a", {:character, 1001}, 10_000)
    assert {:ok, _} = Economy.grant("seed-b", {:character, 1002}, 10_000)

    tasks_ab =
      for i <- 1..50 do
        Task.async(fn ->
          Economy.transfer("ab-#{i}", {:character, 1001}, {:character, 1002}, 100)
        end)
      end

    tasks_ba =
      for i <- 1..50 do
        Task.async(fn ->
          Economy.transfer("ba-#{i}", {:character, 1002}, {:character, 1001}, 60)
        end)
      end

    results = Enum.map(tasks_ab ++ tasks_ba, &Task.await(&1, 30_000))
    assert Enum.all?(results, &match?({:ok, _}, &1))

    assert Economy.balance({:character, 1001}) == 10_000 - 50 * 100 + 50 * 60
    assert Economy.balance({:character, 1002}) == 10_000 + 50 * 100 - 50 * 60
    assert %{balance: 8_000, revision: 101} = Economy.wallet_state(1001)
    assert %{balance: 12_000, revision: 101} = Economy.wallet_state(1002)

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end

  test "同一 idempotency_key 并发重放只记账一次" do
    assert {:ok, _} = Economy.grant("seed-replay", {:character, 1001}, 1_000)

    results =
      1..20
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Economy.transfer("dup-key-1", {:character, 1001}, {:character, 1002}, 300)
        end)
      end)
      |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.all?(results, &match?({:ok, _}, &1))
    tx_ids = results |> Enum.map(fn {:ok, res} -> res.tx_id end) |> Enum.uniq()
    assert length(tx_ids) == 1

    assert Economy.balance({:character, 1001}) == 700
    assert Economy.balance({:character, 1002}) == 300
    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "余额不足被业务层与数据库 CHECK 约束双重拒绝" do
    assert {:ok, _} = Economy.grant("seed-chk", {:character, 1001}, 100)

    assert {:error, :insufficient_funds} =
             Economy.transfer("overdraft-1", {:character, 1001}, {:character, 1002}, 101)

    assert %{balance: 100, revision: 1} = Economy.wallet_state(1001)
    assert %{balance: 0, revision: 0} = Economy.wallet_state(1002)

    # 数据库物理 CHECK 防线：绕过应用层直接把角色账户改成负值必须被 PostgreSQL 拒绝
    assert_raise Postgrex.Error, fn ->
      Ecto.Adapters.SQL.query!(
        Repo,
        "UPDATE economy_accounts SET balance = -1 WHERE kind = 'character' AND owner_id = '1001'",
        []
      )
    end

    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "Escrow 结算单 reserve / commit(含税) / abort(退款) 幂等且防裂脑" do
    assert {:ok, _} = Economy.grant("seed-escrow", {:character, 1001}, 5_000)
    now = DateTime.utc_now()
    past = DateTime.add(now, -10, :second)
    future = DateTime.add(now, 60, :second)

    # 结算单 1：托管 1000（税 25），最终提交
    assert {:ok, s1} =
             Economy.reserve_settlement("settle-commit-1", %{
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 1001,
               payee_cid: 1002,
               gross_currency: 1_000,
               tax_currency: 25,
               payload: %{"transfers" => []},
               expires_at: future
             })

    assert s1.status == "reserved"
    assert Economy.balance({:character, 1001}) == 4_000
    assert Economy.balance({:escrow, "settle-commit-1"}) == 1_000

    # 幂等重调用 reserve 不重复扣款
    assert {:ok, ^s1} =
             Economy.reserve_settlement("settle-commit-1", %{
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 1001,
               payee_cid: 1002,
               gross_currency: 1_000,
               tax_currency: 25,
               payload: %{"transfers" => []},
               expires_at: future
             })

    assert Economy.balance({:character, 1001}) == 4_000

    # 终结放款：卖方实收 975，sink 实收 25，escrow 归零
    assert {:ok, committed} = Economy.commit_settlement("settle-commit-1", 77)
    assert committed.status == "committed"
    assert committed.world_seq == 77
    assert Economy.balance({:escrow, "settle-commit-1"}) == 0
    assert Economy.balance({:character, 1002}) == 975
    assert Economy.balance({:system, :sink}) == 25

    # 重复 commit 幂等，随后 abort 被显式拒绝
    assert {:ok, ^committed} = Economy.commit_settlement("settle-commit-1", 77)
    assert {:error, :already_committed} = Economy.abort_settlement("settle-commit-1", :late_abort)

    # 结算单 2：托管 500 且已过期，供 Reconciler 扫描并退款
    assert {:ok, _s2} =
             Economy.reserve_settlement("settle-abort-2", %{
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 1001,
               payee_cid: 1002,
               gross_currency: 500,
               tax_currency: 0,
               payload: %{"transfers" => []},
               expires_at: past
             })

    assert [%{settlement_id: "settle-abort-2"}] = Economy.expired_reserved_settlements(now, 50)
    assert {:ok, aborted} = Economy.abort_settlement("settle-abort-2", :insufficient_material)
    assert aborted.status == "aborted"
    assert aborted.reason == "insufficient_material"
    assert Economy.balance({:character, 1001}) == 4_000
    assert Economy.balance({:escrow, "settle-abort-2"}) == 0
    assert {:ok, ^aborted} = Economy.abort_settlement("settle-abort-2", :insufficient_material)
    assert {:error, :already_aborted} = Economy.commit_settlement("settle-abort-2", 88)
    assert [] == Economy.expired_reserved_settlements(now, 50)

    assert %{
             ok: true,
             total_balance: 0,
             tx_imbalanced_count: 0,
             orphan_escrows: 0,
             faucet_issued: 5_000,
             sink_collected: 25
           } = Economy.audit_zero_sum()
  end
end
