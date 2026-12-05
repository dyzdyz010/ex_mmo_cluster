defmodule MmoContracts.Session.Identity do
  @moduledoc "M1 Identity 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:session_epoch, :scene_id, :scene_epoch]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          session_epoch: non_neg_integer(),
          scene_id: non_neg_integer(),
          scene_epoch: non_neg_integer()
        }
end

defmodule MmoContracts.Session.State do
  @moduledoc "M1 State 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:position, :velocity, :grounded, :yaw]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Profile do
  @moduledoc "M1 Profile 不可变契约值；Hello 50 起追加 4 个动量标量（共 19 个 f64 + fixed_hz）。"
  @enforce_keys [
    :radius,
    :half_height,
    :speed,
    :acceleration,
    :braking,
    :air_braking,
    :friction,
    :braking_friction_factor,
    :air_control,
    :gravity,
    :jump_speed,
    :step_height,
    :snap_distance,
    :skin,
    :slope_radians,
    :mass_kg,
    :ground_slide_friction,
    :air_drag_coeff,
    :max_speed_mps,
    :fixed_hz
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Hello do
  @moduledoc "M1 Hello 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:protocol_version, :kernel_id, :profile_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Join do
  @moduledoc "M1 Join 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:request_id, :username, :token, :cid, :scene_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SessionStart do
  @moduledoc "M1 SessionStart 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 55 尾部追加 timeline_origin_us。"
  @enforce_keys [
    :identity,
    :entity_id,
    :entity_epoch,
    :server_tick,
    :server_time_us,
    :content_version,
    :collision_revision,
    :baseline_transaction_seq,
    :state,
    :profile
  ]
  defstruct @enforce_keys ++ [timeline_origin_us: 0]
end

defmodule MmoContracts.Session.Ready do
  @moduledoc "M1 Ready 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :baseline_transaction_seq, :collision_revision]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.InputStart do
  @moduledoc "M1 InputStart 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [
    :identity,
    :anchor_tick,
    :transaction_seq,
    :collision_revision,
    :state,
    :origin_tick,
    :first_input_seq,
    :prediction_lead_ticks
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TimeProbe do
  @moduledoc "M1 TimeProbe 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:request_id, :client_send_us]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TimeReply do
  @moduledoc "M1 TimeReply 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:request_id, :client_send_us, :server_receive_us, :server_send_us, :server_tick]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EntityEnter do
  @moduledoc """
  M1 EntityEnter 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。
  `kind`（协议 16 起，末尾 1 字节）：0 = 玩家，1 = NPC；真值是 characters 表的 kind 列。
  阵营 P1（协议 39，kind 之后）：`name`、`guild_name`、`nation_name`（无则空串）、`relation`（`MmoContracts.Relation.code/1`）、
  `relation_source`（玩家悬停名牌时看到的来源文字）。关系按本条消息的观察者计算（Voxim Docs/Factions.md §3）。
  """
  @enforce_keys [
    :identity,
    :entity_id,
    :entity_epoch,
    :interest_generation,
    :server_tick,
    :state,
    :kind,
    :name,
    :guild_name,
    :nation_name,
    :relation,
    :relation_source,
    :life_generation,
    :body_status
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EntityLeave do
  @moduledoc "M1 EntityLeave 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :entity_id, :entity_epoch, :interest_generation, :server_tick]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Transfer do
  @moduledoc "同一角色在公共时间线上移交的不可变切点；Hello 55 尾部追加 timeline_origin_us。"
  @enforce_keys [
    :identity,
    :next_identity,
    :cut_tick,
    :processed_input_seq,
    :transaction_seq,
    :collision_revision,
    :state
  ]
  defstruct @enforce_keys ++ [timeline_origin_us: 0]
end

defmodule MmoContracts.Session.SessionEnd do
  @moduledoc "M1 SessionEnd 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :reason]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.BodyState do
  @moduledoc "魔法增量 4（Hello 26）：本人身体的推导视图（生命、状态、核心/皮肤温度、伤病）；Hello 29 追加蛋白质储备 protein_g（g）；Hello 30 追加可恢复生命 recoverable（生命条另一色的那一截）。真值在 Scene 的 SceneServer.Body。"
  @enforce_keys [:identity, :life, :recoverable, :status, :core_k, :skin_k, :injuries, :protein_g]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.BodyInjury do
  @moduledoc "BodyState 的一条伤病：标签（如 trauma.thermal.burn）、严重度 1..、愈合进度 0..100 %（Hello 29；不愈合的伤病为 0）、剩余愈合秒数估算 remaining_s（Hello 30；−1 停止：营养为 0，−2 停止：速率为 0，不愈合的伤病为 0）。复活 debuff（Hello 31 起出现，线格式不变）：`recovery.weakness`、`nervous.daze` 的愈合进度 = 已过时间比例，remaining_s = 剩余秒数。"
  @enforce_keys [:tag, :severity, :heal, :remaining_s]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ProjectileHit do
  @moduledoc "全局系统功能 Hello37：World 命中事务与 Player 已接纳的局部热能收据，双方字段一致；身体状态仍由 BodyState 表达。"
  @enforce_keys [
    :identity,
    :world_seq,
    :projectile_seq,
    :projectile_n,
    :source_id,
    :source_life,
    :target_id,
    :target_life,
    :q_j,
    :position
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ToolState do
  @moduledoc "Global system Hello35：准星人物确认或机械命中回执。source_id=0 为只读确认；有来源则双方共享动作与目标生命身份。"
  @enforce_keys [
    :identity,
    :request_id,
    :source_id,
    :source_session,
    :source_life,
    :action_seq,
    :target_id,
    :target_life,
    :part,
    :life,
    :recoverable
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Say do
  @moduledoc "全局对话 Hello40 / Hello58：已鉴权角色的发言意图；channel 0 = 附近公开（0 目标为附近公开），1 = 密语私聊；0 会话为新话题。"
  @enforce_keys [:identity, :request_id, :target_id, :conversation_id, :text]
  defstruct @enforce_keys ++ [channel: 0]
end

defmodule MmoContracts.Session.Speech do
  @moduledoc "全局对话 Hello40 / Hello58：权威发言；identity 是接收者，conversation_id/turn 是事件唯一键；channel 0 = 附近公开，1 = 密语私聊。"
  @enforce_keys [
    :identity,
    :conversation_id,
    :turn,
    :speaker_id,
    :speaker_epoch,
    :speaker_kind,
    :speaker_name,
    :target_id,
    :at_ms,
    :text
  ]
  defstruct @enforce_keys ++ [channel: 0]
end

defmodule MmoContracts.Session.SayResult do
  @moduledoc "全局对话 Hello40 / Hello58：request_id 关联受理回执；reason=ok 表示排入当时听众的可靠出口，密语新增 target_offline / invalid_target。"
  @enforce_keys [:identity, :request_id, :conversation_id, :turn, :reason]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WalletQuery do
  @moduledoc "全局经济 Hello46：已鉴权角色查询自身权威基础货币余额（底层中性字段，玩家层默认显示为维尔 / Vael）。"
  @enforce_keys [:identity, :request_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WalletState do
  @moduledoc "全局经济 Hello46：服务端权威基础货币余额快照；balance 为非负整数最小单位，revision 随账本入账单调递增。"
  @enforce_keys [:identity, :balance, :revision]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeAsset do
  @moduledoc "全局经济 Hello47：面对面交易单条资产报价；kind=1 为材料（id=material_id，amount=units），预留物品堆叠。"
  @enforce_keys [:kind, :id, :amount]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeAction do
  @moduledoc """
  全局经济 Hello47：面对面双边交易上行操作（含单向给予）。
  action: 1=invite, 2=accept, 3=set_offer, 4=lock, 5=confirm, 6=cancel。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :trade_id,
    :action,
    :target_id,
    :revision,
    :currency,
    :assets
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeUpdate do
  @moduledoc """
  全局经济 Hello47：面对面交易双端视角推送；每方收到以自己为 self、对端为 peer 的不可变快照。
  state: 1=invited, 2=negotiating, 3=locked, 4=settled, 5=cancelled。
  """
  @enforce_keys [
    :identity,
    :trade_id,
    :state,
    :revision,
    :peer_id,
    :peer_name,
    :self_currency,
    :self_assets,
    :peer_currency,
    :peer_assets,
    :self_locked,
    :peer_locked,
    :self_confirmed,
    :peer_confirmed,
    :tax_bps,
    :reason
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeResult do
  @moduledoc """
  全局经济 Hello47：与 TradeAction.request_id 关联的受理/结算回执。
  status: 0=ok, 1=rejected, 2=settled, 3=failed。
  """
  @enforce_keys [:identity, :request_id, :trade_id, :status, :reason, :world_seq]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketOrderEntry do
  @moduledoc """
  全局经济 Hello48：区域订单簿单条挂单快照。
  side: 1=buy, 2=sell；asset_kind: 1=material；owner_kind: 1=character, 2=npc_seed。
  """
  @enforce_keys [
    :order_id,
    :side,
    :asset_kind,
    :asset_id,
    :unit_pack,
    :unit_price,
    :qty_remaining,
    :owner_kind,
    :expires_at_ms
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketDeliveryEntry do
  @moduledoc """
  全局经济 Hello48 / Hello56：区域市集与打包合约共用待领交付箱单条条目。
  source_kind: 1=buy_fill, 2=sell_cancel, 3=sell_expired, 4=sell_refund,
               5=contract_offer, 6=contract_ask, 7=contract_refund。
  """
  @enforce_keys [:delivery_id, :asset_kind, :asset_id, :amount, :source_kind]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketQuery do
  @moduledoc "全局经济 Hello48：查询指定枢纽的订单簿、本人挂单与待领交付箱；asset_kind=0 表示不过滤。"
  @enforce_keys [:identity, :request_id, :hub_id, :asset_kind, :asset_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketView do
  @moduledoc "全局经济 Hello48：区域市集盘口与个人待领交付箱快照。"
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :buy_orders,
    :sell_orders,
    :my_orders,
    :deliveries,
    :broker_fee_bps,
    :sales_tax_bps
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketAction do
  @moduledoc """
  全局经济 Hello48：区域订单簿市场上行操作。
  action: 1=place_buy, 2=place_sell, 3=instant_buy, 4=instant_sell, 5=cancel_order, 6=claim_delivery。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :action,
    :order_id,
    :asset_kind,
    :asset_id,
    :unit_price,
    :quantity
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketResult do
  @moduledoc """
  全局经济 Hello48：与 MarketAction.request_id 关联的受理/成交回执。
  status: 0=ok, 1=rejected, 2=failed。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :status,
    :reason,
    :order_id,
    :filled_qty,
    :balance,
    :world_seq
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellEntry do
  @moduledoc "全局系统功能 Hello50：角色云端法术书单条已保存咒语。"
  @enforce_keys [:spell_id, :name, :program, :catalog_digest, :updated_at_ms]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SkillBarSlot do
  @moduledoc """
  全局系统功能 Hello50：角色 9 格战斗技能栏单格定义。
  kind: 0=Empty, 1=Tool (tool_id>0), 2=Preset (preset_id 1..64B), 3=Mine (spell_id>0)。
  """
  @enforce_keys [:kind, :tool_id, :spell_id, :preset_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellBookState do
  @moduledoc "全局系统功能 Hello50：服务端权威云端法术书与 9 格战斗技能栏完整快照。"
  @enforce_keys [:identity, :request_id, :max_spells, :spells, :has_skill_bar, :skill_bar]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellBookAction do
  @moduledoc """
  全局系统功能 Hello50：云端法术书与战斗技能栏上行操作。
  action: 0=list, 1=create, 2=update, 3=delete, 4=save_skill_bar。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :action,
    :spell_id,
    :name,
    :catalog_digest,
    :program,
    :skill_bar
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellBookResult do
  @moduledoc """
  全局系统功能 Hello50：与 SpellBookAction.request_id 关联的受理回执。
  action: 0..4；status: 0=ok, 1=rejected。
  """
  @enforce_keys [:identity, :request_id, :action, :status, :reason, :spell_id, :updated_at_ms]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractEntry do
  @moduledoc """
  全局经济 Hello56（切片 E4b）：单条多物料打包合约快照。
  status: 1=open, 2=completed, 3=cancelled, 4=expired；assignee_cid=0 表示公开合约。
  """
  @enforce_keys [
    :contract_id,
    :status,
    :issuer_cid,
    :issuer_name,
    :assignee_cid,
    :offer_currency,
    :ask_currency,
    :offer_assets,
    :ask_assets,
    :expires_at_ms
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractQuery do
  @moduledoc """
  全局经济 Hello56（切片 E4）：查询指定枢纽的可见合约列表与声望/费率/金库摘要。
  scope: 0=all_visible, 1=public, 2=mine, 3=assigned_to_me。
  """
  @enforce_keys [:identity, :request_id, :hub_id, :scope]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractView do
  @moduledoc """
  全局经济 Hello56（切片 E4）：指定枢纽的声望档位、有效费率、公会税、金库余额与可见合约快照。
  standing_tier: 0=hostile, 1=unfriendly, 2=neutral, 3=amiable, 4=friendly, 5=honored。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :reputation_score,
    :standing_tier,
    :broker_fee_bps,
    :sales_tax_bps,
    :guild_tax_bps,
    :hub_org_share_bps,
    :hub_org_balance,
    :guild_org_balance,
    :contracts
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractAction do
  @moduledoc """
  全局经济 Hello56（切片 E4b）：多物料打包合约上行操作。
  action: 1=create, 2=accept, 3=cancel。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :action,
    :contract_id,
    :assignee_cid,
    :offer_currency,
    :ask_currency,
    :offer_assets,
    :ask_assets,
    :ttl_hours
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractResult do
  @moduledoc """
  全局经济 Hello56（切片 E4b）：与 ContractAction/ContractQuery.request_id 关联的受理回执。
  status: 0=ok, 1=rejected, 2=failed。
  """
  @enforce_keys [:identity, :request_id, :status, :reason, :contract_id, :balance, :world_seq]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.NpcStatus do
  @moduledoc """
  全局对话 Hello58：NPC 当前活动与思考中状态投影（仅控制流推送给同 Scene 可用玩家）。
  flags: bit 0 = thinking (0/1)；activity: 当前活动简短中文短语（UTF-8 <= 128 bytes，空闲为空串）。
  """
  @enforce_keys [:identity, :entity_id, :entity_epoch, :flags, :activity]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WorldClock do
  @moduledoc """
  全局系统功能 Hello60：服务端权威昼夜世界钟参数（kind 35，可靠 `:control` 流，按到达顺序生效）。
  `day_duration_s` 为一游戏日对应的现实秒数（默认 4200 = 70 分钟），客户端按精确整数向下取整除模算 `Time of Day`，
  不再持有本地纪元／昼夜时长常量。
  """
  @enforce_keys [:identity, :epoch_us, :game0_us, :day_duration_s, :offset_us]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WeatherSample do
  @moduledoc """
  全局系统功能 Hello60：参考海拔 `z_ref` 的宏观背景天气与四季呈现语义样本（137 B）。
  不含任何气候模型私有状态（无 `regime`/`segment_index`）；`wind_direction_deg`（mod 360）与
  `season_phase`（mod 4）为循环量，客户端插值必须走最短弧。
  """
  @enforce_keys [
    :month,
    :air_temperature_c,
    :precipitation_mm_per_h,
    :snow_share,
    :wind_direction_deg,
    :wind_speed_mps,
    :wind_gust_intensity,
    :cloud_coverage,
    :fog,
    :dust,
    :thunder_lightning,
    :season_phase,
    :season_spring,
    :season_summer,
    :season_autumn,
    :season_winter,
    :season_frost,
    :season_aridity
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WeatherFrame do
  @moduledoc """
  全局系统功能 Hello60：服务端权威天气语义关键帧区间 `[t0_us, t1_us]`（kind 36，可靠 `:control` 流）。
  `source`: `0 = natural`（自然演化），`1 = override`（GM／事件覆写）。
  依赖有序 `:control` 流“最后到达即生效”，不附带跨进程全局单调 revision。
  """
  @enforce_keys [:identity, :source, :t0_us, :t1_us, :from, :to]
  defstruct @enforce_keys
end
