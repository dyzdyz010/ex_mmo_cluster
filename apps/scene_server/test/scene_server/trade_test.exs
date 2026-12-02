defmodule SceneServer.TradeTest do
  @moduledoc """
  只测试（T0 算法与纯状态机层，经济切片 E2）：受控时钟与纯角色表验证面对面交易规则——
  距离门槛与迟滞断开、单会话忙锁、改价强制重置双方锁定与确认、过期 revision 拒绝、
  空交易拒绝与单向给予允许、结算计划冻结、超时自清理与离场/死亡自动中止。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session
  alias SceneServer.Trade

  defp identity(epoch, scene_id \\ 1),
    do: %Session.Identity{session_epoch: epoch, scene_id: scene_id, scene_epoch: 7}

  defp actor(id, pos, opts \\ []) do
    %{
      id: id,
      epoch: Keyword.get(opts, :epoch, id),
      kind: Keyword.get(opts, :kind, 0),
      name: Keyword.get(opts, :name, "角色#{id}"),
      position: pos,
      available: Keyword.get(opts, :available, true)
    }
  end

  defp req(who, action, attrs) do
    Map.merge(
      %{
        identity: who,
        request_id: 1,
        trade_id: 0,
        action: action,
        target_id: 0,
        revision: 0,
        currency: 0,
        assets: []
      },
      attrs
    )
  end

  defp mat(id, amount), do: %Session.TradeAsset{kind: 1, id: id, amount: amount}

  test "邀请/接受距离 6m 校验、NPC 与并发忙锁拒绝" do
    a = identity(1)
    b = identity(2)
    c = identity(3)
    npc = identity(4)

    roster = %{
      a => actor(10, {0.0, 0.0, 0.0}),
      b => actor(20, {0.0, 6.0, 0.0}),
      c => actor(30, {0.0, 6.01, 0.0}),
      npc => actor(40, {0.0, 1.0, 0.0}, kind: 1)
    }

    state = Trade.new(scene_id: 1)

    # 超 6m 拒绝
    assert {_state, {:error, :target_out_of_range}, []} =
             Trade.handle(state, a, req(a, 1, %{target_id: 30}), roster, 1000)

    # NPC 拒绝（面对面直交仅限玩家角色）
    assert {_state, {:error, :target_not_player}, []} =
             Trade.handle(state, a, req(a, 1, %{target_id: 40}), roster, 1000)

    # 自己交易自己拒绝
    assert {_state, {:error, :invalid_target}, []} =
             Trade.handle(state, a, req(a, 1, %{target_id: 10}), roster, 1000)

    # 恰好 6.0m 发起成功
    {state, {:ok, %{trade_id: tid, state: :invited}}, updates} =
      Trade.handle(state, a, req(a, 1, %{target_id: 20}), roster, 1000)

    assert tid > 0
    assert length(updates) == 2

    # 忙锁：A 或 B 再次发起均返回 trade_busy（C 移到 A/B 中点 {0, 3, 0}，距两者均为 3m）
    roster_near = put_in(roster[c].position, {0.0, 3.0, 0.0})

    assert {_state, {:error, :trade_busy}, []} =
             Trade.handle(state, a, req(a, 1, %{target_id: 30}), roster_near, 1100)

    assert {_state, {:error, :trade_busy}, []} =
             Trade.handle(state, c, req(c, 1, %{target_id: 20}), roster_near, 1100)
  end

  test "核心防骗：改价立即重置双方锁定与确认，过期 revision 被拒绝，双方确认冻结结算计划" do
    a = identity(1)
    b = identity(2)

    roster = %{
      a => actor(10, {0.0, 0.0, 0.0}, name: "甲"),
      b => actor(20, {2.0, 0.0, 0.0}, name: "乙")
    }

    state = Trade.new(scene_id: 1, tax_bps: 100)

    {state, {:ok, %{trade_id: tid}}, _} =
      Trade.handle(state, a, req(a, 1, %{target_id: 20}), roster, 1000)

    {state, {:ok, %{revision: rev1, state: :negotiating}}, _} =
      Trade.handle(state, b, req(b, 2, %{trade_id: tid}), roster, 1100)

    # 空报价双方不能锁定
    assert {_state, {:error, :empty_trade}, []} =
             Trade.handle(state, a, req(a, 4, %{trade_id: tid, revision: rev1}), roster, 1200)

    # 甲出铜精矿 4096，乙出 1000 维尔
    {state, {:ok, %{revision: rev2}}, _} =
      Trade.handle(state, a, req(a, 3, %{trade_id: tid, assets: [mat(16, 4096)]}), roster, 1300)

    assert rev2 > rev1

    {state, {:ok, %{revision: rev3}}, _} =
      Trade.handle(state, b, req(b, 3, %{trade_id: tid, currency: 1000}), roster, 1400)

    assert rev3 > rev2

    # 过期 revision 锁定被拒
    assert {_state, {:error, :stale_trade_revision}, []} =
             Trade.handle(state, a, req(a, 4, %{trade_id: tid, revision: rev2}), roster, 1500)

    # 甲锁定，但乙尚未锁定 → 确认必须被拒
    {state, {:ok, %{state: :negotiating}}, _} =
      Trade.handle(state, a, req(a, 4, %{trade_id: tid, revision: rev3}), roster, 1600)

    assert {_state, {:error, :trade_not_locked}, []} =
             Trade.handle(state, a, req(a, 5, %{trade_id: tid, revision: rev3}), roster, 1650)

    # 乙此时悄悄把货币改低成 10 维尔 → 必须重置甲的 locked 并递增 revision！
    {state, {:ok, %{revision: rev4, state: :negotiating}}, updates} =
      Trade.handle(state, b, req(b, 3, %{trade_id: tid, currency: 10}), roster, 1700)

    assert rev4 > rev3

    assert Enum.all?(updates, fn {_id, u} ->
             u.self_locked == 0 and u.peer_locked == 0 and u.self_confirmed == 0 and
               u.peer_confirmed == 0
           end)

    # 甲拿着旧 rev3 点确认或锁定必须失败
    assert {_state, {:error, :stale_trade_revision}, []} =
             Trade.handle(state, a, req(a, 5, %{trade_id: tid, revision: rev3}), roster, 1750)

    # 乙改回 1000 维尔，双方重新锁定并确认
    {state, {:ok, %{revision: rev5}}, _} =
      Trade.handle(state, b, req(b, 3, %{trade_id: tid, currency: 1000}), roster, 1800)

    {state, {:ok, %{state: :negotiating}}, _} =
      Trade.handle(state, a, req(a, 4, %{trade_id: tid, revision: rev5}), roster, 1900)

    {state, {:ok, %{state: :locked}}, _} =
      Trade.handle(state, b, req(b, 4, %{trade_id: tid, revision: rev5}), roster, 2000)

    {state, {:ok, %{state: :locked}}, _} =
      Trade.handle(state, a, req(a, 5, %{trade_id: tid, revision: rev5}), roster, 2100)

    # 第二方确认 → 进入 settling 并产出不可变结算计划
    {state, {:settle, plan}, _} =
      Trade.handle(state, b, req(b, 5, %{trade_id: tid, revision: rev5}), roster, 2200)

    assert plan.settlement_id == "p2p:1:#{tid}:#{rev5}"
    assert plan.kind == "p2p_trade"
    assert plan.scene_id == 1
    assert plan.payer_cid == 20
    assert plan.payee_cid == 10
    assert plan.gross_currency == 1000
    assert plan.tax_bps == 100
    assert plan.transfers == [%{from: 10, to: 20, asset: {:material, 16, 4096}}]

    # 结算完成回填
    {state, updates} = Trade.finish_settlement(state, tid, rev5, {:ok, %{world_seq: 88}})
    assert length(updates) == 2
    assert Enum.all?(updates, fn {_id, u} -> u.state == 4 and u.reason == "ok" end)
    assert Trade.observe(state).active_trades == 0
    assert Trade.observe(state).settled == 1
  end

  test "单向给予（一方报价全空）、超距 8m 自动断开、超时自动清理与离场中止" do
    a = identity(1)
    b = identity(2)
    roster = %{a => actor(10, {0.0, 0.0, 0.0}), b => actor(20, {1.0, 0.0, 0.0})}
    state = Trade.new(scene_id: 1)

    # 1) 单向纯材料给予：gross_currency == 0，双方锁定确认即可冻结结算计划
    {state, {:ok, %{trade_id: tid}}, _} =
      Trade.handle(state, a, req(a, 1, %{target_id: 20}), roster, 0)

    {state, {:ok, _}, _} = Trade.handle(state, b, req(b, 2, %{trade_id: tid}), roster, 100)

    {state, {:ok, %{revision: rev}}, _} =
      Trade.handle(state, a, req(a, 3, %{trade_id: tid, assets: [mat(11, 2048)]}), roster, 200)

    {state, {:ok, _}, _} =
      Trade.handle(state, a, req(a, 4, %{trade_id: tid, revision: rev}), roster, 300)

    {state, {:ok, _}, _} =
      Trade.handle(state, b, req(b, 4, %{trade_id: tid, revision: rev}), roster, 400)

    {state, {:ok, _}, _} =
      Trade.handle(state, a, req(a, 5, %{trade_id: tid, revision: rev}), roster, 500)

    {state, {:settle, plan}, _} =
      Trade.handle(state, b, req(b, 5, %{trade_id: tid, revision: rev}), roster, 600)

    assert plan.gross_currency == 0
    assert plan.transfers == [%{from: 10, to: 20, asset: {:material, 11, 2048}}]
    {state, _} = Trade.finish_settlement(state, tid, rev, {:ok, %{world_seq: 12}})

    # 2) 邀请 30s 超时自动清理
    {state, {:ok, _}, _} = Trade.handle(state, a, req(a, 1, %{target_id: 20}), roster, 10_000)
    assert Trade.next_expiry(state) == 40_000
    {state, expired_updates} = Trade.expire(state, 40_000)
    assert length(expired_updates) == 2
    assert Enum.all?(expired_updates, fn {_id, u} -> u.state == 5 and u.reason == "timeout" end)
    assert Trade.observe(state).active_trades == 0
    assert Trade.observe(state).timed_out == 1

    # 3) 进行中移动超 8m（迟滞防抖：7.9m 不断，8.1m 断开）
    {state, {:ok, %{trade_id: tid2}}, _} =
      Trade.handle(state, a, req(a, 1, %{target_id: 20}), roster, 50_000)

    {state, {:ok, _}, _} = Trade.handle(state, b, req(b, 2, %{trade_id: tid2}), roster, 50_100)
    {state, []} = Trade.check_proximity(state, put_in(roster[b].position, {7.9, 0.0, 0.0}))
    assert Trade.observe(state).active_trades == 1

    {state, far_updates} =
      Trade.check_proximity(state, put_in(roster[b].position, {8.1, 0.0, 0.0}))

    assert length(far_updates) == 2
    assert Enum.all?(far_updates, fn {_id, u} -> u.state == 5 and u.reason == "out_of_range" end)

    # 4) 离场/死亡自动中止并通知对端
    {state, {:ok, %{trade_id: tid3}}, _} =
      Trade.handle(state, a, req(a, 1, %{target_id: 20}), roster, 60_000)

    {state, {:ok, _}, _} = Trade.handle(state, b, req(b, 2, %{trade_id: tid3}), roster, 60_100)
    {state, leave_updates} = Trade.leave(state, a)
    assert [{^b, %{state: 5, reason: "peer_left"}}] = leave_updates
    assert Trade.observe(state).active_trades == 0
  end
end
