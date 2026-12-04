defmodule GateServer.Session.Dispatch do
  @moduledoc """
  Voxim QUIC 会话的体素意图分发：`GateServer.Session.QuicConnection` 的编辑 worker 串行调用 `handle/2`，
  每条意图转给权威 `VoxelRegion.World`，回执与余额经 `:sink` 下发。角色世界意图（工具、生产 1..5、附件、
  prefab 放 / 拆 / 换、发布）经 `SceneServer.Movement.Intent.run/3`，与 NPC Body 同一条裁决；本模块只负责按原帧编码回执。

  ## state 契约

  调用方传入的上下文 map 含 `:sink`、`:status`、`:cid`、`:voxim_overlay`、`:world_ref`、`:player`、`:identity`，
  以及工具／施法所需的 `:received_us`、`:clock_node`。本模块不碰传输私有字段；state 本身即 Intent 的 session。
  """

  require Logger

  alias GateServer.Session.Sink
  alias GateServer.Voxel.ResultFrame

  @intents [
    :voxel_tool_intent,
    :voxel_production_intent,
    :voxel_attachment_intent,
    :voxel_prefab_place_v1,
    :voxel_prefab_remove_v1,
    :voxel_prefab_replace_v1,
    :voxel_prefab_publish_v1
  ]

  @doc "Canonical macro targets used both by M1 admission and the existing R6 edit path."
  def voxim_edit_coords({:voxel_edit_intent, request}) do
    {x, y, z} = request.target_world_micro
    [{Integer.floor_div(x, 8), Integer.floor_div(y, 8), Integer.floor_div(z, 8)}]
  end

  def voxim_edit_coords({:voxel_batch_edit_intent, request}),
    do: Enum.map(request.edits, &elem(&1, 0))

  @type state :: map()

  @doc """
  处理一条已解码的上行消息，返回更新后的 state。

  未知消息回通用 `:unknown_message` 错误帧并记日志——协议层只追加不破坏，收到不认识的
  消息说明对端版本更新或编解码漂移，必须可诊断。
  """
  @spec handle(term(), state()) :: {:ok, state()}
  def handle(message, state)

  # 对话复用串行动作 worker；Scene 只处理权威发言，不等待听者模型或记忆写入。
  def handle({:say, request}, %{status: :in_scene} = state) do
    result =
      try do
        state.scene.say(state.scene_ref, state.identity, request)
      catch
        :exit, reason ->
          Logger.warning(
            "dialogue_delivery_unknown request_id=#{request.request_id} reason=#{inspect(reason)}"
          )

          {:error, :delivery_unknown}
      end

    {conversation, turn, reason} =
      case result do
        {:ok, speech} -> {speech.conversation_id, speech.turn, "ok"}
        {:error, reason} -> {0, 0, to_string(reason)}
      end

    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.SayResult{
      identity: state.identity,
      request_id: request.request_id,
      conversation_id: conversation,
      turn: turn,
      reason: reason
    })

    emit(state, "dialogue.result", %{
      request_id: request.request_id,
      conversation_id: conversation,
      turn: turn,
      reason: reason
    })

    {:ok, state}
  end

  # 经济 E1：钱包只读查询复用串行动作 worker，权威余额来自 PostgreSQL 复式账本。
  def handle({:wallet_query, request}, %{status: :in_scene, cid: cid} = state) do
    %{balance: balance, revision: revision} = read_wallet(state, cid)
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
      identity: state.identity,
      balance: balance,
      revision: revision
    })

    emit(state, "economy.wallet", %{
      request_id: request.request_id,
      balance: balance,
      revision: revision
    })

    {:ok, state}
  end

  # 经济 E2：面对面交易复用串行动作 worker；Scene 维护会话状态与距离防骗，双方确认后由
  # WorldServer.Economy 执行跨 World 幂等结算，并向双端同步推送最新钱包与材料余额。
  def handle({:trade_action, request}, %{status: :in_scene} = state) do
    scene_outcome =
      try do
        state.scene.trade_action(state.scene_ref, state.identity, request)
      catch
        :exit, reason ->
          Logger.warning(
            "trade_delivery_unknown request_id=#{request.request_id} reason=#{inspect(reason)}"
          )

          {:error, :delivery_unknown}
      end

    {gate, _} = state.sink.ref

    case scene_outcome do
      {:ok, %{trade_id: tid}} ->
        send_trade_result(gate, state.identity, request.request_id, tid, 0, "ok", 0)

        emit(state, "economy.trade_result", %{
          request_id: request.request_id,
          trade_id: tid,
          status: :ok,
          reason: "ok"
        })

      {:error, reason} ->
        reason_str = to_string(reason)

        send_trade_result(
          gate,
          state.identity,
          request.request_id,
          request.trade_id,
          1,
          reason_str,
          0
        )

        emit(state, "economy.trade_result", %{
          request_id: request.request_id,
          trade_id: request.trade_id,
          status: :rejected,
          reason: reason_str
        })

      {:settle, plan} ->
        settle_result = execute_trade_settlement(state, plan)
        notify_trade_settlement_finished(state, plan, settle_result)

        case settle_result do
          {:ok, receipt} ->
            world_seq = Map.get(receipt, :world_seq) || 0

            send_trade_result(
              gate,
              state.identity,
              request.request_id,
              plan.trade_id,
              2,
              "ok",
              world_seq
            )

            push_post_trade_balances(state, plan, request.request_id)

            emit(state, "economy.trade_result", %{
              request_id: request.request_id,
              trade_id: plan.trade_id,
              status: :settled,
              world_seq: world_seq,
              reason: "ok"
            })

          {:error, reason} ->
            reason_str = to_string(reason)

            send_trade_result(
              gate,
              state.identity,
              request.request_id,
              plan.trade_id,
              3,
              reason_str,
              0
            )

            emit(state, "economy.trade_result", %{
              request_id: request.request_id,
              trade_id: plan.trade_id,
              status: :failed,
              reason: reason_str
            })
        end
    end

    {:ok, state}
  end

  # 经济 E3：EVE 式区域订单簿市场查询（校验同 Scene 与权威位置后返回盘口与个人待领交付箱）。
  def handle({:market_query, request}, %{status: :in_scene, cid: cid} = state) do
    market_mod = Map.get(state, :market_mod, WorldServer.Market)
    {gate, _} = state.sink.ref

    opts =
      [
        asset_kind: request.asset_kind,
        asset_id: request.asset_id,
        scene_id: state.identity.scene_id
      ] ++ player_position_opt(state)

    case market_mod.query(request.hub_id, cid, opts) do
      {:ok, view} ->
        send_market_view(gate, state.identity, request.request_id, view)

      {:error, reason} ->
        send_market_result(
          gate,
          state.identity,
          request.request_id,
          1,
          to_string(reason),
          0,
          0,
          0
        )
    end

    {:ok, state}
  end

  # 经济 E3：区域市场动作（挂限价买/卖单、即时吃买/卖单、撤单、领取待领交付箱）。
  def handle({:market_action, request}, %{status: :in_scene, cid: cid} = state) do
    market_mod = Map.get(state, :market_mod, WorldServer.Market)
    {gate, _} = state.sink.ref

    opts =
      [
        scene_id: state.identity.scene_id,
        world_ref: Map.get(state, :world_ref),
        world_mod: Map.get(state, :world_mod, VoxelRegion.World)
      ] ++ player_position_opt(state)

    req_map = %{
      hub_id: request.hub_id,
      cid: cid,
      request_id: request.request_id,
      action: request.action,
      order_id: request.order_id,
      asset_kind: request.asset_kind,
      asset_id: request.asset_id,
      unit_price: request.unit_price,
      quantity: request.quantity
    }

    case market_mod.execute(req_map, opts) do
      {:ok, res} ->
        send_market_result(
          gate,
          state.identity,
          request.request_id,
          0,
          "ok",
          res.order_id,
          res.filled_qty,
          res.balance,
          res.world_seq
        )

        # 成功后向本端回推最新钱包余额、变动后的材料余额（若涉及 World）与刷新盘口。
        %{balance: bal, revision: rev} = read_wallet(state, cid)

        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
          identity: state.identity,
          balance: bal,
          revision: rev
        })

        if res.world_seq > 0 and Map.get(state, :world_ref) != nil do
          world_mod = Map.get(state, :world_mod, VoxelRegion.World)

          for row <- world_mod.material_balances(state.world_ref, cid) do
            send_encoded(
              state,
              {:voxel_material_balance, Map.put(row, :request_id, request.request_id)}
            )
          end
        end

        emit(state, "economy.market_result", %{
          request_id: request.request_id,
          hub_id: request.hub_id,
          action: request.action,
          status: :ok,
          order_id: res.order_id,
          filled_qty: res.filled_qty,
          world_seq: res.world_seq
        })

      {:error, reason} ->
        reason_str = to_string(reason)
        send_market_result(gate, state.identity, request.request_id, 1, reason_str, 0, 0, 0)

        emit(state, "economy.market_result", %{
          request_id: request.request_id,
          hub_id: request.hub_id,
          action: request.action,
          status: :rejected,
          reason: reason_str
        })
    end

    {:ok, state}
  end

  # 经济 E4（Hello 56）：阵营声望/费率/金库摘要与多物料打包合约查询。
  def handle({:contract_query, request}, %{status: :in_scene, cid: cid} = state) do
    contracts_mod = Map.get(state, :contracts_mod, WorldServer.Contracts)
    {gate, _} = state.sink.ref

    opts =
      [
        scope: request.scope,
        scene_id: state.identity.scene_id
      ] ++ player_position_opt(state)

    case contracts_mod.query(request.hub_id, cid, opts) do
      {:ok, view} ->
        send_contract_view(gate, state.identity, request.request_id, view)

      {:error, reason} ->
        send_contract_result(
          gate,
          state.identity,
          request.request_id,
          1,
          to_string(reason),
          0,
          0,
          0
        )
    end

    {:ok, state}
  end

  # 经济 E4（Hello 56）：多物料打包合约动作（创建 / 承接 / 撤销）。
  def handle({:contract_action, request}, %{status: :in_scene, cid: cid} = state) do
    contracts_mod = Map.get(state, :contracts_mod, WorldServer.Contracts)
    {gate, _} = state.sink.ref

    opts =
      [
        scene_id: state.identity.scene_id,
        world_ref: Map.get(state, :world_ref),
        world_mod: Map.get(state, :world_mod, VoxelRegion.World)
      ] ++ player_position_opt(state)

    req_map = %{
      hub_id: request.hub_id,
      cid: cid,
      request_id: request.request_id,
      action: request.action,
      contract_id: request.contract_id,
      assignee_cid: request.assignee_cid,
      offer_currency: request.offer_currency,
      ask_currency: request.ask_currency,
      offer_assets:
        Enum.map(request.offer_assets, fn a -> %{kind: a.kind, id: a.id, amount: a.amount} end),
      ask_assets:
        Enum.map(request.ask_assets, fn a -> %{kind: a.kind, id: a.id, amount: a.amount} end),
      ttl_hours: if(request.ttl_hours > 0, do: request.ttl_hours, else: 72)
    }

    case contracts_mod.execute(req_map, opts) do
      {:ok, res} ->
        send_contract_result(
          gate,
          state.identity,
          request.request_id,
          0,
          "ok",
          res.contract_id,
          res.balance,
          res.world_seq
        )

        %{balance: bal, revision: rev} = read_wallet(state, cid)

        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
          identity: state.identity,
          balance: bal,
          revision: rev
        })

        if res.world_seq > 0 and Map.get(state, :world_ref) != nil do
          world_mod = Map.get(state, :world_mod, VoxelRegion.World)

          for row <- world_mod.material_balances(state.world_ref, cid) do
            send_encoded(
              state,
              {:voxel_material_balance, Map.put(row, :request_id, request.request_id)}
            )
          end
        end

        emit(state, "economy.contract_result", %{
          request_id: request.request_id,
          hub_id: request.hub_id,
          action: request.action,
          status: :ok,
          contract_id: res.contract_id,
          world_seq: res.world_seq
        })

      {:error, reason} ->
        reason_str = to_string(reason)
        send_contract_result(gate, state.identity, request.request_id, 1, reason_str, 0, 0, 0)

        emit(state, "economy.contract_result", %{
          request_id: request.request_id,
          hub_id: request.hub_id,
          action: request.action,
          status: :rejected,
          reason: reason_str
        })
    end

    {:ok, state}
  end

  # Hello 50：登录接纳后自动下发一次云端法术书与 9 格战斗技能栏快照（request_id = 0）。
  def handle({:spell_book_sync, request}, %{status: :in_scene, cid: cid} = state) do
    spell_book_mod = Map.get(state, :spell_book_mod, DataService.CharacterSpells)
    {gate, _} = state.sink.ref
    snap = spell_book_mod.snapshot(cid)
    send_spell_book_state(gate, state.identity, request.request_id, snap)

    emit(state, "spell_book.sync", %{
      request_id: request.request_id,
      spell_count: length(snap.spells),
      has_skill_bar: snap.has_skill_bar
    })

    {:ok, state}
  end

  # Hello 50：云端法术书与战斗技能栏上行操作（0=list, 1=create, 2=update, 3=delete, 4=save_skill_bar）。
  def handle({:spell_book_action, request}, %{status: :in_scene, cid: cid} = state) do
    spell_book_mod = Map.get(state, :spell_book_mod, DataService.CharacterSpells)
    {gate, _} = state.sink.ref

    case request.action do
      0 ->
        snap = spell_book_mod.snapshot(cid)

        send_spell_book_result(
          gate,
          state.identity,
          request.request_id,
          0,
          0,
          "ok",
          0,
          0
        )

        send_spell_book_state(gate, state.identity, request.request_id, snap)

      1 ->
        with :ok <- validate_spell_program(state, request.catalog_digest, request.program),
             {:ok, spell} <-
               spell_book_mod.create(
                 cid,
                 request.name,
                 request.program,
                 request.catalog_digest
               ) do
          send_spell_book_result(
            gate,
            state.identity,
            request.request_id,
            1,
            0,
            "ok",
            spell.spell_id,
            spell.updated_at_ms
          )

          send_spell_book_state(
            gate,
            state.identity,
            request.request_id,
            spell_book_mod.snapshot(cid)
          )
        else
          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              1,
              1,
              to_string(reason),
              0,
              0
            )
        end

      2 ->
        with :ok <- validate_spell_program(state, request.catalog_digest, request.program),
             {:ok, spell} <-
               spell_book_mod.update(
                 cid,
                 request.spell_id,
                 request.name,
                 request.program,
                 request.catalog_digest
               ) do
          send_spell_book_result(
            gate,
            state.identity,
            request.request_id,
            2,
            0,
            "ok",
            spell.spell_id,
            spell.updated_at_ms
          )

          send_spell_book_state(
            gate,
            state.identity,
            request.request_id,
            spell_book_mod.snapshot(cid)
          )
        else
          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              2,
              1,
              to_string(reason),
              request.spell_id,
              0
            )
        end

      3 ->
        case spell_book_mod.delete(cid, request.spell_id) do
          :ok ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              3,
              0,
              "ok",
              request.spell_id,
              0
            )

            send_spell_book_state(
              gate,
              state.identity,
              request.request_id,
              spell_book_mod.snapshot(cid)
            )

          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              3,
              1,
              to_string(reason),
              request.spell_id,
              0
            )
        end

      4 ->
        case spell_book_mod.save_skill_bar(cid, request.skill_bar) do
          :ok ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              4,
              0,
              "ok",
              0,
              0
            )

            send_spell_book_state(
              gate,
              state.identity,
              request.request_id,
              spell_book_mod.snapshot(cid)
            )

          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              4,
              1,
              to_string(reason),
              0,
              0
            )
        end
    end

    {:ok, state}
  end

  # 只读余额取已鉴权的角色身份，不依赖移动 Ready 握手。
  def handle(
        {:voxel_production_intent, %{action: 0} = request},
        %{status: :in_scene, voxim_overlay: true, cid: cid} = state
      ) do
    send_material_balances(state, cid, request.request_id)
    {:ok, state}
  end

  # 徒手分选一份（生产 action 6，Voxim Docs/Items.md §3.2）：读条在角色 owner 里推进，回执在读条结束后才有，在独立进程里等（同信标）。
  # 提交回 0x68 accepted(seq) 并补发余额；拒绝、取消与移动打断回 0x68 rejected（reason 同工具意图的 inspect 形式），不扣料。
  def handle(
        {:voxel_production_intent, %{action: 6} = request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    reply_to =
      await_result(state, fn
        {:ok, seq} ->
          send_encoded(state, ResultFrame.accepted(request, seq))
          send_material_balances(state, state.cid, request.request_id)

        {:error, reason} ->
          send_encoded(state, ResultFrame.error(request, reason))
      end)

    SceneServer.Movement.Player.ore_sort(state.player, state.identity, request, reply_to)
    {:ok, state}
  end

  # 取消当前分选（生产 action 7）：打断成功回 accepted(0)（被取消的那份另回 rejected cast_cancelled），没有可取消的分选回 rejected already_released。
  def handle(
        {:voxel_production_intent, %{action: 7} = request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    case SceneServer.Movement.Player.cancel_sort(state.player, state.identity) do
      :ok -> reply(state, request, {:ok, 0})
      error -> reply(state, request, error)
    end

    {:ok, state}
  end

  # 角色世界意图（工具、生产 1..5、附件、prefab 放 / 拆 / 换、发布）只经 Intent.run/3，与 NPC Body 同一条裁决。
  # 回执先发：余额是另一次 World 查询，按 BalanceSeq 独立生效，不必挡在回执前面；是否补发由 Intent 的唯一规则决定。
  def handle({kind, request} = intent, %{status: :in_scene, voxim_overlay: true} = state)
      when kind in @intents do
    {result, refresh} =
      SceneServer.Movement.Intent.run(state, intent, Map.take(state, [:received_us, :clock_node]))

    reply(state, request, result)
    if match?({:ok, _}, result), do: GateServer.Telemetry.first_edit(state.cid)
    if refresh, do: send_material_balances(state, state.cid, request.request_id)

    if kind == :voxel_tool_intent and request.action == 1 and match?({:ok, _}, result) and
         beacon_tool?(state, request),
       do: send_beacon_directory(state, request.request_id)

    {:ok, state}
  end

  # 传送信标出发：读条在角色 owner 里推进，回执在读条结束后才有，在独立进程里等（同施放）；放行回 0x68 accepted(0)，
  # 拒绝与打断回 0x68 rejected（reason 同工具意图的 inspect 形式）。到达由 Voxel.Relocate 体现。
  def handle({:voxel_beacon_travel, request}, %{status: :in_scene, voxim_overlay: true} = state) do
    reply_to =
      await_result(state, fn
        {:ok, _} -> send_encoded(state, ResultFrame.accepted(request, 0))
        {:error, reason} -> send_encoded(state, ResultFrame.error(request, reason))
      end)

    SceneServer.Movement.Player.beacon_travel(state.player, state.identity, request, reply_to)
    {:ok, state}
  end

  def handle({:voxel_beacon_travel, request}, state) do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  def handle(
        {:voxel_beacon_directory_request, request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    send_beacon_directory(state, request.request_id)
    {:ok, state}
  end

  def handle({kind, request}, state)
      when kind in [:voxel_production_intent, :voxel_attachment_intent] do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  def handle({:voxel_tool_intent, request}, state) do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  # 魔法施法意图 0x82 v2（Hello 46，无拟态 id；解码后的请求原样转给 Player / World）。先回施法者状态 0x83 v2
  # （同 request_id，带报价、实际支出与施放后能量）；建成与第 k 步中断都是已提交事务，再回 0x68 accepted
  # （result_ref = seq，reason "ok" / "interrupted_omega" / "interrupted_energy"，由 World 的 outcome 给出）；
  # 报价只回 0x83；拒绝只回 0x68 rejected（reason 同工具意图的 inspect 形式，如 ":no_target"；计价数值检查违规为
  # "rejects:<检查名,…>"，见 `ResultFrame.error/2`）。
  # 施放前摇（Voxim Docs/Magic.md §13.6）：施放的回执在前摇结束后才有，在独立进程里等，编辑 worker 不被占住
  # （前摇中的再次施放要立即拿到 cast_too_soon，其他编辑意图照常）；报价同步回复。
  # 施放经角色 owner 的公共入口 Player.cast_spell/5（与 NPC Body 同一个），回复发往这里的等待进程。
  def handle(
        {:voxel_spell_intent, %{action: 1} = request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    reply_to = await_result(state, &reply_spell_result(&1, request, state))

    SceneServer.Movement.Player.cast_spell(
      state.player,
      state.identity,
      request,
      spell_ingress(state),
      reply_to
    )

    {:ok, state}
  end

  def handle({:voxel_spell_intent, request}, %{status: :in_scene, voxim_overlay: true} = state) do
    reply_spell(request, state)
    {:ok, state}
  end

  def handle({:voxel_spell_intent, request}, state) do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  # 魔法增量 1：QUIC 连接接纳 0x76 后经编辑 worker 下发一次施法者状态（与后续施法回执同一 FIFO）。
  def handle(
        {:voxel_caster_state_request, request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    send_caster_state(state, request.request_id)
    {:ok, state}
  end

  def handle({:voxel_prefab_publish_v1, _}, state) do
    result_error(state, :invalid_state, 0)
    {:ok, state}
  end

  def handle({kind, _}, state)
      when kind in [:voxel_prefab_place_v1, :voxel_prefab_remove_v1, :voxel_prefab_replace_v1] do
    result_error(state, :invalid_state, 0)
    {:ok, state}
  end

  # 原始编辑（0x70 / 0x78）以会话的角色身份交给 World；能否执行只由 `VoxelRegion.Access` 判定
  # （当前策略：原始编辑只给运维与创世 NPC，玩家角色一律回 `forbidden`），Gate 不持有任何权限规则。
  def handle(
        {:voxel_batch_edit_intent, request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    case VoxelRegion.World.apply_edits(state.world_ref, {:character, state.cid}, request.edits) do
      {:ok, seq} ->
        send_encoded(state, ResultFrame.accepted(request, seq))

      {:error, reason} ->
        send_encoded(state, ResultFrame.error(request, reason))
    end

    {:ok, state}
  end

  def handle({:voxel_batch_edit_intent, _request}, state) do
    result_error(state, :invalid_state, 0)
    {:ok, state}
  end

  def handle({:voxel_edit_intent, request}, %{status: :in_scene, voxim_overlay: true} = state) do
    [coord] = voxim_edit_coords({:voxel_edit_intent, request})

    case MmoContracts.VoxelMaterialCatalog.valid_id?(request.material_id) &&
           VoxelRegion.World.apply_edit(
             state.world_ref,
             {:character, state.cid},
             coord,
             request.material_id
           ) do
      {:ok, seq} ->
        send_encoded(state, ResultFrame.accepted(request, seq))

      {:error, reason} ->
        send_encoded(state, ResultFrame.error(request, reason))

      false ->
        send_encoded(state, ResultFrame.error(request, :invalid_material))
    end

    {:ok, state}
  end

  def handle(message, state) do
    tag = if is_tuple(message) and tuple_size(message) > 0, do: elem(message, 0), else: message
    Logger.warning("Unhandled message: #{inspect(tag)}")
    result_error(state, :unknown_message, 0)
    {:ok, state}
  end

  # ── 内部辅助 ──

  defp send_encoded(state, message), do: Sink.send_encoded(state.sink, message)

  # 读条与施法前摇类意图的结果在计时结束后才有：独立进程等 Player 的唯一回复（`{:ok, _} | {:error, reason}`），
  # 编辑 worker 不被占住；Player 先退出按 invalid_session 处理。返回交给 Player 的 `{waiter, ref}`。
  defp await_result(state, on_result) do
    ref = make_ref()

    waiter =
      spawn(fn ->
        monitor = Process.monitor(state.player)

        receive do
          {^ref, result} ->
            Process.demonitor(monitor, [:flush])
            on_result.(result)

          {:DOWN, ^monitor, :process, _, _} ->
            on_result.({:error, :invalid_session})
        end
      end)

    {waiter, ref}
  end

  # Intent 结果 → 玩家帧：身体回执走 control 流 ToolState；工具探测命中回 0x7E；
  # 发布（id 即字节 sha256，客户端自行计算）回 accepted(0)；事务回 accepted(seq)；拒绝回 0x68 error。
  defp reply(state, request, {:body, receipt}) do
    {gate, _edit_ref} = state.sink.ref

    Sink.reliable(
      gate,
      state.identity,
      :control,
      SceneServer.Movement.ToolAction.message(receipt, state.identity, request.request_id)
    )
  end

  defp reply(state, request, {:area, seq, receipts}) do
    Enum.each(receipts, &reply(state, request, {:body, &1}))
    send_encoded(state, ResultFrame.accepted(request, seq))
  end

  defp reply(state, _request, {:ok, %{} = target}),
    do: send_encoded(state, {:voxel_property_state, target})

  defp reply(state, request, {:ok, id}) when is_binary(id),
    do: send_encoded(state, ResultFrame.accepted(request, 0))

  defp reply(state, request, {:ok, seq}),
    do: send_encoded(state, ResultFrame.accepted(request, seq))

  defp reply(state, request, {:error, reason}),
    do: send_encoded(state, ResultFrame.error(request, reason))

  defp reply_spell(request, state) do
    result =
      SceneServer.Movement.Player.spell(
        state.player,
        state.identity,
        request,
        spell_ingress(state)
      )

    reply_spell_result(result, request, state)
  end

  defp reply_spell_result(result, request, state) do
    case result do
      {:ok, :controlled} ->
        :ok

      {:ok, _reply} ->
        # 成功状态与施放回执已由 World 的同一出口排入连接；此调用回复不再重复下发。
        :ok

      {:error, reason} ->
        send_encoded(state, ResultFrame.error(request, reason))
    end
  end

  defp emit(state, event, fields), do: Sink.emit(state.sink, event, fields)

  @doc """
  通用 `Result(error)` 回执。

  除 dispatch 自身外，连接进程在**进入状态机之前**的失败点（如 codec 解码拒绝）也用它，
  保证任何被拒的上行都有一帧可诊断回执，不让客户端悬等。
  """
  @spec result_error(state(), term(), non_neg_integer()) :: :ok
  def result_error(state, reason, request_id) do
    Logger.debug("Sending generic result error: #{inspect(reason)}")

    emit(state, "send_result_error", %{
      connection_pid: self(),
      request_id: request_id,
      reason: reason
    })

    send_encoded(state, {:result, :error, request_id})
  end

  defp send_caster_state(state, request_id) do
    VoxelRegion.World.send_caster_state(state.world_ref, state.cid, request_id, state.sink.ref)
  end

  defp spell_ingress(state),
    do: Map.put(Map.take(state, [:received_us, :clock_node]), :caster_recipient, state.sink.ref)

  defp beacon_tool?(state, request) do
    match?(
      {:ok, %{"action" => "beacon.use"}},
      VoxelRegion.World.tool_definition(state.world_ref, request.tool_id)
    )
  end

  defp send_beacon_directory(state, request_id) do
    entries = VoxelRegion.World.beacon_directory(state.world_ref, state.cid)
    send_encoded(state, {:voxel_beacon_directory, %{request_id: request_id, entries: entries}})
  end

  defp send_material_balances(state, cid, request_id) do
    for balance <- VoxelRegion.World.material_balances(state.world_ref, cid) do
      send_encoded(state, {:voxel_material_balance, Map.put(balance, :request_id, request_id)})
    end
  end

  defp read_wallet(%{economy_wallet_reader: reader}, cid) when is_function(reader, 1),
    do: reader.(cid)

  defp read_wallet(%{economy: mod}, cid) when is_atom(mod),
    do: mod.wallet_state(cid)

  defp read_wallet(_state, cid),
    do: DataService.Economy.wallet_state(cid)

  defp send_trade_result(gate, identity, request_id, trade_id, status, reason, world_seq) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.TradeResult{
      identity: identity,
      request_id: request_id,
      trade_id: trade_id,
      status: status,
      reason: reason,
      world_seq: world_seq
    })
  end

  defp execute_trade_settlement(state, plan) do
    request = Map.put(plan, :world_ref, Map.get(state, :world_ref))

    try do
      case state do
        %{economy_settler: settler} when is_function(settler, 1) -> settler.(request)
        %{economy_settler: mod} when is_atom(mod) and not is_nil(mod) -> mod.settle(request)
        _ -> WorldServer.Economy.settle(request)
      end
    catch
      :exit, reason ->
        Logger.warning(
          "trade_settlement_exit settlement_id=#{plan.settlement_id} reason=#{inspect(reason)}"
        )

        {:error, :settlement_pending}
    end
  end

  defp notify_trade_settlement_finished(state, plan, settle_result) do
    try do
      state.scene.finish_trade_settlement(
        state.scene_ref,
        plan.trade_id,
        plan.revision,
        settle_result
      )
    catch
      :exit, reason ->
        Logger.warning(
          "trade_finish_notify_failed trade_id=#{plan.trade_id} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  defp push_post_trade_balances(state, plan, request_id) do
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)

    for %{identity: peer_identity, cid: peer_cid, gate: peer_gate} <- Map.get(plan, :peers, []),
        is_pid(peer_gate) do
      %{balance: balance, revision: revision} = read_wallet(state, peer_cid)

      Sink.reliable(peer_gate, peer_identity, :control, %MmoContracts.Session.WalletState{
        identity: peer_identity,
        balance: balance,
        revision: revision
      })

      if plan.transfers != [] and Map.get(state, :world_ref) != nil do
        peer_sink = Sink.quic(peer_gate, peer_identity)

        for balance_row <- world_mod.material_balances(state.world_ref, peer_cid) do
          Sink.send_encoded(
            peer_sink,
            {:voxel_material_balance, Map.put(balance_row, :request_id, request_id)}
          )
        end
      end
    end

    :ok
  end

  defp player_position_opt(%{scene: scene_mod, scene_ref: scene_ref, identity: identity})
       when is_atom(scene_mod) and not is_nil(scene_ref) do
    if function_exported?(scene_mod, :player_position, 2) do
      try do
        case scene_mod.player_position(scene_ref, identity) do
          {:ok, pos} -> [position: pos]
          _ -> []
        end
      catch
        :exit, _ -> []
      end
    else
      []
    end
  end

  defp player_position_opt(_), do: []

  defp send_market_view(gate, identity, request_id, view) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.MarketView{
      identity: identity,
      request_id: request_id,
      hub_id: view.hub_id,
      buy_orders: Enum.map(view.buy_orders, &to_wire_order/1),
      sell_orders: Enum.map(view.sell_orders, &to_wire_order/1),
      my_orders: Enum.map(view.my_orders, &to_wire_order/1),
      deliveries: Enum.map(view.deliveries, &to_wire_delivery/1),
      broker_fee_bps: view.broker_fee_bps,
      sales_tax_bps: view.sales_tax_bps
    })
  end

  defp send_market_result(
         gate,
         identity,
         request_id,
         status,
         reason,
         order_id,
         filled_qty,
         balance,
         world_seq \\ 0
       ) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.MarketResult{
      identity: identity,
      request_id: request_id,
      status: status,
      reason: reason,
      order_id: order_id,
      filled_qty: filled_qty,
      balance: balance,
      world_seq: world_seq
    })
  end

  defp to_wire_order(order) do
    %MmoContracts.Session.MarketOrderEntry{
      order_id: order.order_id,
      side: if(order.side in ["buy", :buy, 1], do: 1, else: 2),
      asset_kind: order.asset_kind,
      asset_id: order.asset_id,
      unit_pack: order.unit_pack,
      unit_price: order.unit_price,
      qty_remaining: order.qty_remaining,
      owner_kind: if(order.owner_kind in ["npc_seed", :npc_seed, 2], do: 2, else: 1),
      expires_at_ms:
        case Map.get(order, :expires_at) do
          %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
          ms when is_integer(ms) -> ms
          _ -> 0
        end
    }
  end

  defp to_wire_delivery(d) do
    source_code =
      case d.source_kind do
        s when s in ["buy_fill", :buy_fill, 1] -> 1
        s when s in ["sell_cancel", :sell_cancel, 2] -> 2
        s when s in ["sell_expired", :sell_expired, 3] -> 3
        s when s in ["sell_refund", :sell_refund, 4] -> 4
        s when s in ["contract_offer", :contract_offer, 5] -> 5
        s when s in ["contract_ask", :contract_ask, 6] -> 6
        s when s in ["contract_refund", :contract_refund, 7] -> 7
        _ -> 4
      end

    %MmoContracts.Session.MarketDeliveryEntry{
      delivery_id: d.delivery_id,
      asset_kind: d.asset_kind,
      asset_id: d.asset_id,
      amount: d.amount,
      source_kind: source_code
    }
  end

  defp send_contract_view(gate, identity, request_id, view) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.ContractView{
      identity: identity,
      request_id: request_id,
      hub_id: view.hub_id,
      reputation_score: view.reputation_score,
      standing_tier: view.standing_tier_code,
      broker_fee_bps: view.broker_fee_bps,
      sales_tax_bps: view.sales_tax_bps,
      guild_tax_bps: view.guild_tax_bps,
      hub_org_share_bps: view.hub_org_share_bps,
      hub_org_balance: view.hub_org_balance,
      guild_org_balance: view.guild_org_balance,
      contracts: Enum.map(view.contracts, &to_wire_contract/1)
    })
  end

  defp send_contract_result(
         gate,
         identity,
         request_id,
         status,
         reason,
         contract_id,
         balance,
         world_seq
       ) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.ContractResult{
      identity: identity,
      request_id: request_id,
      status: status,
      reason: reason,
      contract_id: contract_id,
      balance: balance,
      world_seq: world_seq
    })
  end

  defp to_wire_contract(c) do
    status_code =
      case c.status do
        s when s in ["open", :open, 1] -> 1
        s when s in ["completed", :completed, 2] -> 2
        s when s in ["cancelled", :cancelled, 3] -> 3
        s when s in ["expired", :expired, 4] -> 4
        _ -> 1
      end

    %MmoContracts.Session.ContractEntry{
      contract_id: c.contract_id,
      status: status_code,
      issuer_cid: c.issuer_cid,
      issuer_name: Map.get(c, :issuer_name, ""),
      assignee_cid: c.assignee_cid || 0,
      offer_currency: c.offer_currency,
      ask_currency: c.ask_currency,
      offer_assets: Enum.map(c.offer_assets, &to_wire_contract_asset/1),
      ask_assets: Enum.map(c.ask_assets, &to_wire_contract_asset/1),
      expires_at_ms:
        case Map.get(c, :expires_at) do
          %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
          ms when is_integer(ms) -> ms
          _ -> 0
        end
    }
  end

  defp to_wire_contract_asset(%{kind: kind, id: id, amount: amount}) do
    %MmoContracts.Session.TradeAsset{kind: kind, id: id, amount: amount}
  end

  defp validate_spell_program(%{world_ref: nil}, _catalog_digest, _program),
    do: {:error, :magic_unavailable}

  defp validate_spell_program(state, catalog_digest, program) do
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)
    world_mod.validate_spell_program(state.world_ref, catalog_digest, program)
  end

  defp send_spell_book_state(gate, identity, request_id, snap) do
    has_skill_bar = if snap.has_skill_bar in [true, 1], do: 1, else: 0

    skill_bar =
      if has_skill_bar == 1,
        do: Enum.map(snap.skill_bar, &to_wire_skill_bar_slot/1),
        else: []

    Sink.reliable(gate, identity, :control, %MmoContracts.Session.SpellBookState{
      identity: identity,
      request_id: request_id,
      max_spells: snap.max_spells,
      spells: Enum.map(snap.spells, &to_wire_spell_entry/1),
      has_skill_bar: has_skill_bar,
      skill_bar: skill_bar
    })
  end

  defp send_spell_book_result(
         gate,
         identity,
         request_id,
         action,
         status,
         reason,
         spell_id,
         updated_at_ms
       ) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.SpellBookResult{
      identity: identity,
      request_id: request_id,
      action: action,
      status: status,
      reason: reason,
      spell_id: spell_id,
      updated_at_ms: updated_at_ms
    })
  end

  defp to_wire_spell_entry(%MmoContracts.Session.SpellEntry{} = entry), do: entry

  defp to_wire_spell_entry(entry) do
    %MmoContracts.Session.SpellEntry{
      spell_id: entry.spell_id,
      name: entry.name,
      program: entry.program,
      catalog_digest: entry.catalog_digest,
      updated_at_ms: entry.updated_at_ms
    }
  end

  defp to_wire_skill_bar_slot(%MmoContracts.Session.SkillBarSlot{} = slot), do: slot

  defp to_wire_skill_bar_slot(slot) do
    %MmoContracts.Session.SkillBarSlot{
      kind: slot.kind,
      tool_id: slot.tool_id,
      spell_id: slot.spell_id,
      preset_id: slot.preset_id
    }
  end
end
