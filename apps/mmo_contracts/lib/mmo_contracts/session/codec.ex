defmodule MmoContracts.Session.Codec do
  # Hello 50：动量切片 1a——Session.Profile 追加 mass_kg / ground_slide_friction / air_drag_coeff / max_speed_mps
  # （122 B → 154 B，profile_id 前缀升 voxim-profile-v2）；Movement.InputFrame 末字节改为 action_flags（bit 0=jump, bit 1=brace）。
  # Hello 51：动量切片 2——Movement.Codec 新增 kind 5 `Movement.Impulse`（65 B 载荷，走可靠 `:voxel` 流）；
  #           Voxel.Relocate（kind 6）末尾追加 `flags: :u8`（bit 0 清除待应用冲量，默认 1；bit 1 保留现有速度，默认 0）。
  # Hello 52：动量切片 3b——Voxel.Codec 结构 `coupling_mask` 开放位 4（`:contact`）与位 5（`:rate`），
  #           `PropertyBatch.bursts`（69 B 不变）扩展 `source = 2`（`:mechanical_impact`，用于结构/体素机械撞击广播）。
  # Hello 53：动量切片 3c（C4）——Voxel.CollisionApplied 末尾追加 `solid_ops`（LE `SolidOp` 数组），
  #           Voxel.CanonicalBootstrap 与 Voxel.CollisionWindow 末尾追加 `solids`（LE 60 B `SolidCollider` 数组）。
  # Hello 54：合并 master 云端法术书与 9 格战斗技能栏帧（control 流 kind 27..29：SpellBookState / SpellBookAction / SpellBookResult），
  #           与动量切片 Hello 50..53 全量线契约并存。
  # Hello 55：动量切片 4b（C5）——SessionStart 与 Transfer 尾部追加 timeline_origin_us:u64（+8 B BE）；
  #           SolidCollider / SolidOp（LE）扩展 motion_kind:u8（0=static 61 B / 1=linear 101 B / 2=revolute 141 B）。
  # Hello 56：经济切片 E4——新增 control 流 kind 30..33（ContractQuery / ContractView / ContractAction / ContractResult）
  #           承载阵营声望/费率/金库摘要与 EVE 式多物料打包合约；MarketDeliveryEntry.source_kind 开放 5..7 承载合约交割与退货。
  # Hello 57：动量切片 4——voxim-blocking-v3 纳入表面响应表与每材质 surface_class、冰面滑行、软垫减伤与纯水体阻力。
  # Hello 58：对话扩展——Session.Say（kind 15）与 Session.Speech（kind 16）末尾追加 channel: :u8（0=附近公开，1=密语私聊），
  #           Session.SayResult（kind 17）新增 target_offline / invalid_target，新增 control 流 kind 34 Session.NpcStatus。
  # Hello 59：PropertyBatch 结构记录的 anchor_type 开放 2（施法者身体）；记录字节布局不变。
  # Hello 60：全服权威天气与世界钟（control 流 kind 35..36：WorldClock / WeatherFrame；新增 `:i64` 线类型；
  #           WorldClock 使用 `day_duration_s: :u32` 精确支持 70 分钟游戏日，WeatherFrame 携带四季与时空平滑语义）。
  @protocol_version 60
  @max_weather_frame_span_us 86_400_000_000
  @doc "全局系统功能：当前 Hello 版本，部署组合与线编解码共用。"
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version
  alias MmoContracts.Session

  @spell_entry [
    spell_id: :u64,
    name: :utf8,
    program: :bytes,
    catalog_digest: :hash,
    updated_at_ms: :u64
  ]
  @skill_bar_slot [
    kind: :u8,
    tool_id: :u16,
    spell_id: :u64,
    preset_id: :utf8
  ]

  @trade_asset {:struct, Session.TradeAsset, [kind: :u8, id: :u32, amount: :u64]}
  @max_trade_assets 16
  @market_order_entry {:struct, Session.MarketOrderEntry,
                       [
                         order_id: :u64,
                         side: :u8,
                         asset_kind: :u8,
                         asset_id: :u32,
                         unit_pack: :u64,
                         unit_price: :u64,
                         qty_remaining: :u64,
                         owner_kind: :u8,
                         expires_at_ms: :u64
                       ]}
  @market_delivery_entry {:struct, Session.MarketDeliveryEntry,
                          [
                            delivery_id: :u64,
                            asset_kind: :u8,
                            asset_id: :u32,
                            amount: :u64,
                            source_kind: :u8
                          ]}
  @max_market_entries 64
  @contract_entry {:struct, Session.ContractEntry,
                   [
                     contract_id: :u64,
                     status: :u8,
                     issuer_cid: :u64,
                     issuer_name: :utf8,
                     assignee_cid: :u64,
                     offer_currency: :u64,
                     ask_currency: :u64,
                     offer_assets: {:array, :u16, @trade_asset},
                     ask_assets: {:array, :u16, @trade_asset},
                     expires_at_ms: :u64
                   ]}
  @max_contract_entries 32

  @weather_sample {:struct, Session.WeatherSample,
                   [
                     month: :u8,
                     air_temperature_c: :f64,
                     precipitation_mm_per_h: :f64,
                     snow_share: :f64,
                     wind_direction_deg: :f64,
                     wind_speed_mps: :f64,
                     wind_gust_intensity: :f64,
                     cloud_coverage: :f64,
                     fog: :f64,
                     dust: :f64,
                     thunder_lightning: :f64,
                     season_phase: :f64,
                     season_spring: :f64,
                     season_summer: :f64,
                     season_autumn: :f64,
                     season_winter: :f64,
                     season_frost: :f64,
                     season_aridity: :f64
                   ]}
  @world_clock_day_us 86_400_000_000

  @m1_messages %{
    1 =>
      {Session.Hello,
       [
         protocol_version: {:constant, :u16, @protocol_version},
         kernel_id: :hash,
         profile_id: :hash
       ]},
    2 =>
      {Session.Join, [request_id: :u64, username: :utf8, token: :utf8, cid: :u64, scene_id: :u64]},
    3 =>
      {Session.SessionStart,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         server_tick: :u64,
         server_time_us: :u64,
         content_version: :u64,
         collision_revision: :u64,
         baseline_transaction_seq: :u64,
         state: :state,
         profile: :profile,
         timeline_origin_us: :u64
       ]},
    4 =>
      {Session.Ready,
       [identity: :identity, baseline_transaction_seq: :u64, collision_revision: :u64]},
    5 =>
      {Session.InputStart,
       [
         identity: :identity,
         anchor_tick: :u64,
         transaction_seq: :u64,
         collision_revision: :u64,
         state: :state,
         origin_tick: :u64,
         first_input_seq: {:constant, :u32, 1},
         prediction_lead_ticks: {:constant, :u16, 8}
       ]},
    6 => {Session.TimeProbe, [request_id: :u64, client_send_us: :u64]},
    7 =>
      {Session.TimeReply,
       [
         request_id: :u64,
         client_send_us: :u64,
         server_receive_us: :u64,
         server_send_us: :u64,
         server_tick: :u64
       ]},
    8 =>
      {Session.EntityEnter,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         interest_generation: :u64,
         server_tick: :u64,
         state: :state,
         kind: :u8,
         # 阵营 P1（Hello 39）：名牌显示的名字与组织名、按观察者解析的关系字节与来源（Voxim Docs/Factions.md §10）。
         name: :utf8,
         guild_name: :utf8,
         nation_name: :utf8,
         relation: :u8,
         relation_source: :utf8,
         life_generation: :u64,
         body_status: :u8
       ]},
    9 =>
      {Session.EntityLeave,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         interest_generation: :u64,
         server_tick: :u64
       ]},
    10 => {Session.SessionEnd, [identity: :identity, reason: :reason]},
    11 =>
      {Session.Transfer,
       [
         identity: :identity,
         next_identity: :identity,
         cut_tick: :u64,
         processed_input_seq: :u32,
         transaction_seq: :u64,
         collision_revision: :u64,
         state: :state,
         timeline_origin_us: :u64
       ]},
    # 魔法增量 4（Hello 26）：本人身体的推导视图，有变化才发（Voxim Docs/Magic.md §6）。
    # 生命 0..100、状态 0 存活 / 1 濒死 / 2 死亡、核心与皮肤温度 K、伤病 [标签 utf8, 严重度 u8, 愈合进度 u8 0..100 %]、
    # 蛋白质储备 g（f64，玩家看到的“营养”）。身体闭环 H1（Hello 29）追加每条伤病的 heal 与末尾 protein_g。
    # 生命条可恢复段（Hello 30）：life 后追加 recoverable u8（伤口愈合后会回来的生命，life + recoverable ≤ 100），
    # 每条伤病 heal 后追加 remaining_s f64（按此刻速度估算的剩余愈合秒数 ≥ 0；−1 愈合停止：营养为 0；−2 愈合停止：速率为 0；
    # 不愈合的伤病为 0）。身体闭环 H2（Hello 31）线格式不变：新增复活 debuff 标签 recovery.weakness / nervous.daze（进度 = 已过时间比例，
    # remaining_s = 剩余秒数），死亡时先发一帧 status 2、下一秒复活；复活瞬移见 Voxel.Relocate。
    12 =>
      {Session.BodyState,
       [
         identity: :identity,
         life: :u8,
         recoverable: :u8,
         status: :u8,
         core_k: :f64,
         skin_k: :f64,
         injuries:
           {:array, :u16,
            {:struct, Session.BodyInjury,
             [tag: :utf8, severity: :u8, heal: :u8, remaining_s: :f64]}},
         protein_g: :f64
       ]},
    13 =>
      {Session.ToolState,
       [
         identity: :identity,
         request_id: :u64,
         source_id: :u64,
         source_session: :u64,
         source_life: :u64,
         action_seq: :u32,
         target_id: :u64,
         target_life: :u64,
         part: :utf8,
         life: :u8,
         recoverable: :u8
       ]},
    14 =>
      {Session.ProjectileHit,
       [
         identity: :identity,
         world_seq: :u64,
         projectile_seq: :u64,
         projectile_n: :u32,
         source_id: :u64,
         source_life: :u64,
         target_id: :u64,
         target_life: :u64,
         q_j: :f64,
         position: :vec3
       ]},
    15 =>
      {Session.Say,
       [
         identity: :identity,
         request_id: :u64,
         target_id: :u64,
         conversation_id: :u64,
         text: :utf8,
         channel: :u8
       ]},
    16 =>
      {Session.Speech,
       [
         identity: :identity,
         conversation_id: :u64,
         turn: :u32,
         speaker_id: :u64,
         speaker_epoch: :u64,
         speaker_kind: :u8,
         speaker_name: :utf8,
         target_id: :u64,
         at_ms: :u64,
         text: :utf8,
         channel: :u8
       ]},
    17 =>
      {Session.SayResult,
       [identity: :identity, request_id: :u64, conversation_id: :u64, turn: :u32, reason: :utf8]},
    # 经济 E1（Hello 46）：钱包只读查询与权威余额下发（不修改既有 1..17 及 G0 冻结样本）。
    18 => {Session.WalletQuery, [identity: :identity, request_id: :u64]},
    19 => {Session.WalletState, [identity: :identity, balance: :u64, revision: :u64]},
    # 经济 E2（Hello 47）：面对面双边安全交易（含单向给予）。
    20 =>
      {Session.TradeAction,
       [
         identity: :identity,
         request_id: :u64,
         trade_id: :u64,
         action: :u8,
         target_id: :u64,
         revision: :u64,
         currency: :u64,
         assets: {:array, :u16, @trade_asset}
       ]},
    21 =>
      {Session.TradeUpdate,
       [
         identity: :identity,
         trade_id: :u64,
         state: :u8,
         revision: :u64,
         peer_id: :u64,
         peer_name: :utf8,
         self_currency: :u64,
         self_assets: {:array, :u16, @trade_asset},
         peer_currency: :u64,
         peer_assets: {:array, :u16, @trade_asset},
         self_locked: :bool,
         peer_locked: :bool,
         self_confirmed: :bool,
         peer_confirmed: :bool,
         tax_bps: :u16,
         reason: :utf8
       ]},
    22 =>
      {Session.TradeResult,
       [
         identity: :identity,
         request_id: :u64,
         trade_id: :u64,
         status: :u8,
         reason: :utf8,
         world_seq: :u64
       ]},
    # 经济 E3（Hello 48）：EVE 式区域订单簿市场（盘口查询、限价/即时买卖、撤单与待领箱）。
    23 =>
      {Session.MarketQuery,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         asset_kind: :u8,
         asset_id: :u32
       ]},
    24 =>
      {Session.MarketView,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         buy_orders: {:array, :u16, @market_order_entry},
         sell_orders: {:array, :u16, @market_order_entry},
         my_orders: {:array, :u16, @market_order_entry},
         deliveries: {:array, :u16, @market_delivery_entry},
         broker_fee_bps: :u16,
         sales_tax_bps: :u16
       ]},
    25 =>
      {Session.MarketAction,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         action: :u8,
         order_id: :u64,
         asset_kind: :u8,
         asset_id: :u32,
         unit_price: :u64,
         quantity: :u64
       ]},
    26 =>
      {Session.MarketResult,
       [
         identity: :identity,
         request_id: :u64,
         status: :u8,
         reason: :utf8,
         order_id: :u64,
         filled_qty: :u64,
         balance: :u64,
         world_seq: :u64
       ]},
    # Hello 50：服务端权威云端法术书（character_spells）与 9 格战斗技能栏（character_skill_bars）。
    27 =>
      {Session.SpellBookState,
       [
         identity: :identity,
         request_id: :u64,
         max_spells: :u16,
         spells: {:array, :u16, {:struct, Session.SpellEntry, @spell_entry}},
         has_skill_bar: :u8,
         skill_bar: {:array, :u16, {:struct, Session.SkillBarSlot, @skill_bar_slot}}
       ]},
    28 =>
      {Session.SpellBookAction,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         spell_id: :u64,
         name: :utf8,
         catalog_digest: :hash,
         program: :bytes,
         skill_bar: {:array, :u16, {:struct, Session.SkillBarSlot, @skill_bar_slot}}
       ]},
    29 =>
      {Session.SpellBookResult,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         status: :u8,
         reason: :utf8,
         spell_id: :u64,
         updated_at_ms: :u64
       ]},
    # 经济 E4（Hello 56）：阵营声望/费率/金库摘要与多物料打包合约（公开/定向、创建/承接/撤销）。
    30 =>
      {Session.ContractQuery,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         scope: :u8
       ]},
    31 =>
      {Session.ContractView,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         reputation_score: :i32,
         standing_tier: :u8,
         broker_fee_bps: :u16,
         sales_tax_bps: :u16,
         guild_tax_bps: :u16,
         hub_org_share_bps: :u16,
         hub_org_balance: :u64,
         guild_org_balance: :u64,
         contracts: {:array, :u16, @contract_entry}
       ]},
    32 =>
      {Session.ContractAction,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         action: :u8,
         contract_id: :u64,
         assignee_cid: :u64,
         offer_currency: :u64,
         ask_currency: :u64,
         offer_assets: {:array, :u16, @trade_asset},
         ask_assets: {:array, :u16, @trade_asset},
         ttl_hours: :u32
       ]},
    33 =>
      {Session.ContractResult,
       [
         identity: :identity,
         request_id: :u64,
         status: :u8,
         reason: :utf8,
         contract_id: :u64,
         balance: :u64,
         world_seq: :u64
       ]},
    # 对话扩展（Hello 58）：NPC 当前活动与思考中状态投影（仅控制流推送给同 Scene 可用玩家）。
    34 =>
      {Session.NpcStatus,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         flags: :u8,
         activity: :utf8
       ]},
    # Hello 60：全服权威昼夜世界钟（kind 35，day_duration_s 精确支持 70 分钟游戏日）与天气语义关键帧区间（kind 36）。
    35 =>
      {Session.WorldClock,
       [
         identity: :identity,
         epoch_us: :i64,
         game0_us: :i64,
         day_duration_s: :u32,
         offset_us: :i64
       ]},
    36 =>
      {Session.WeatherFrame,
       [
         identity: :identity,
         source: :u8,
         t0_us: :i64,
         t1_us: :i64,
         from: @weather_sample,
         to: @weather_sample
       ]}
  }

  @moduledoc "现行认证、入场、心跳的纯字节契约；大端，入场位置仍为旧 UE/cm，不是 canonical 米。"

  @msg_enter_scene 0x02
  @msg_heartbeat 0x04
  @msg_auth_request 0x05
  @msg_result 0x80
  @msg_enter_scene_result 0x84
  @msg_heartbeat_reply 0x86
  @status_ok 0x00
  @status_error 0x01
  @max_username_bytes 1024
  @max_auth_code_bytes 4096

  @doc "当前上行 opcode 的归属，用于 Gate 纯路由选择。"
  defguard is_opcode(opcode) when opcode in [@msg_enter_scene, @msg_heartbeat, @msg_auth_request]

  @doc "当前下行消息的归属，用于 Gate 纯路由选择。"
  defguard is_message(message)
           when is_tuple(message) and tuple_size(message) > 0 and
                  elem(message, 0) in [:result, :enter_scene_result, :heartbeat_reply]

  @doc "现行帧字节（不含传输长度前缀）解码。"
  @spec decode(binary()) :: {:ok, struct() | tuple()} | {:error, term()}
  def decode(<<255, _::binary>> = bytes),
    do: MmoContracts.Session.Wire.decode(1, bytes, @m1_messages, &accept_m1/1)

  def decode(<<@msg_enter_scene, request_id::64-big, cid::64-big>>) do
    {:ok, {:enter_scene, cid, request_id}}
  end

  def decode(<<@msg_enter_scene, _rest::binary>>), do: {:error, :invalid_message}

  def decode(<<@msg_heartbeat, timestamp::64-big>>) do
    {:ok, {:heartbeat, timestamp}}
  end

  def decode(<<@msg_heartbeat, _rest::binary>>), do: {:error, :invalid_message}

  def decode(
        <<@msg_auth_request, request_id::64-big, ulen::16-big, username::binary-size(ulen),
          clen::16-big, code::binary-size(clen)>>
      )
      when ulen <= @max_username_bytes and clen <= @max_auth_code_bytes do
    {:ok, {:auth_request, username, code, request_id}}
  end

  def decode(<<@msg_auth_request, _rest::binary>>), do: {:error, :invalid_message}

  def decode(<<type::8, _::binary>>), do: {:error, {:unknown_message_type, type}}
  def decode(_), do: {:error, :invalid_message}

  @doc "协议值编码为现行帧 iodata。"
  @spec encode(struct() | tuple()) :: {:ok, iodata()} | {:error, term()}
  def encode(%{__struct__: _} = message),
    do: MmoContracts.Session.Wire.encode(1, @m1_messages, message)

  def encode({:result, :ok, packet_id}) do
    {:ok, <<@msg_result, packet_id::64-big, @status_ok>>}
  end

  def encode({:result, :error, packet_id}) do
    {:ok, <<@msg_result, packet_id::64-big, @status_error>>}
  end

  def encode({:enter_scene_result, :ok, packet_id, {x, y, z}, expected_seq})
      when is_integer(expected_seq) and expected_seq >= 0 do
    {:ok,
     <<@msg_enter_scene_result, packet_id::64-big, @status_ok, x::float-64-big, y::float-64-big,
       z::float-64-big, expected_seq::32-big>>}
  end

  def encode({:enter_scene_result, :error, packet_id}) do
    {:ok, <<@msg_enter_scene_result, packet_id::64-big, @status_error>>}
  end

  def encode({:heartbeat_reply, timestamp}) do
    {:ok, <<@msg_heartbeat_reply, timestamp::64-big>>}
  end

  def encode(_), do: {:error, :unknown_message}

  @doc "profile 身份所用的规范 154 字节，导出时把 −0 变为 +0。"
  defdelegate encode_profile(profile), to: MmoContracts.Session.Wire

  @doc "Profile 浮点区字节数（152 B，不含末尾 2 字节 fixed_hz）。"
  defdelegate profile_float_bytes(), to: MmoContracts.Session.Wire

  @doc "信任边界校验 Profile 物理域。"
  defdelegate valid_profile!(profile), to: MmoContracts.Session.Wire

  @doc "SHA256(profile v2 前缀、规范 profile、raw32 blocking_hash)。"
  defdelegate profile_id(profile, blocking_hash), to: MmoContracts.Session.Wire

  # SessionEnd 与 pre-auth close 的原因码（Voxim `Docs/M1/plan.md` §2.7）。0 与其他值保留，decoder 拒绝；
  # auth_rejected 只用于未分配 identity 的 close，不进 SessionEnd。
  @end_reasons [
    client_leave: 1,
    duplicate_character: 2,
    transport_closed: 3,
    unsupported_range: 4,
    canonical_incomplete: 5,
    history_unavailable: 6,
    clock_start_missed: 7,
    protocol_violation: 8,
    identity_mismatch: 9,
    spawn_unavailable: 10,
    scene_unavailable: 11,
    input_sequence_exhausted: 12,
    auth_rejected: 13
  ]

  @doc "原因名 => 线上数值，例如 `end_reason(:protocol_violation) == 8`。"
  @spec end_reason(atom()) :: 1..13
  def end_reason(name), do: Keyword.fetch!(@end_reasons, name)

  @doc "线上数值 => 原因名；不在表里的数值返回 nil。"
  @spec end_reason_name(integer()) :: atom() | nil
  def end_reason_name(code),
    do: Enum.find_value(@end_reasons, fn {name, value} -> if value == code, do: name end)

  @doc "全部原因名与数值（测试与日志用）。"
  @spec end_reasons() :: keyword(1..13)
  def end_reasons, do: @end_reasons

  @doc "未分配 identity 的 application close code；13（`:auth_rejected`）仅用于认证拒绝。接受原因名或数值。"
  @spec pre_auth_close(atom() | 1..13) :: pos_integer()
  def pre_auth_close(reason) when is_atom(reason), do: pre_auth_close(end_reason(reason))
  def pre_auth_close(reason) when reason in 1..13, do: 0x10000 + reason

  @doc "canonical Y-up yaw 对应水平朝向。"
  @spec yaw_forward(number()) :: {float(), float(), float()}
  def yaw_forward(yaw),
    do: {:math.cos(yaw * 2 * :math.pi() / 65536), 0.0, :math.sin(yaw * 2 * :math.pi() / 65536)}

  @doc "最短 yaw 差（量化角单位）；恰半圈选正向。"
  @spec yaw_delta(integer(), integer()) :: integer()
  def yaw_delta(from, to) do
    delta = Integer.mod(to - from, 65536)
    if delta > 32768, do: delta - 65536, else: delta
  end

  defp accept_m1(%Session.SessionStart{profile: profile}),
    do: MmoContracts.Session.Wire.valid_profile!(profile)

  defp accept_m1(%Session.InputStart{anchor_tick: a, origin_tick: origin}),
    do: true = origin == a + 30

  defp accept_m1(%Session.Transfer{
         identity: old,
         next_identity: next,
         cut_tick: tick,
         processed_input_seq: seq
       }) do
    true =
      old.session_epoch > 0 and old.scene_id > 0 and old.scene_epoch > 0 and
        next.session_epoch > old.session_epoch and next.scene_id > 0 and
        next.scene_id != old.scene_id and
        next.scene_epoch > 0 and seq > 0 and tick >= seq
  end

  defp accept_m1(%Session.BodyState{
         life: life,
         recoverable: recoverable,
         status: status,
         injuries: injuries,
         protein_g: protein
       }),
       do:
         true =
           life + recoverable <= 100 and status <= 2 and protein >= 0 and
             Enum.all?(
               injuries,
               &(&1.severity > 0 and &1.heal <= 100 and
                   (&1.remaining_s >= 0 or &1.remaining_s in [-1.0, -2.0]))
             )

  defp accept_m1(%Session.ToolState{
         target_id: id,
         target_life: generation,
         part: part,
         life: life,
         recoverable: recoverable
       }),
       do:
         true =
           id > 0 and generation > 0 and part in ["head", "torso", "legs"] and
             life + recoverable <= 100

  defp accept_m1(%Session.EntityEnter{life_generation: life, body_status: status}) do
    true = life > 0 and status in 0..2
    :ok
  end

  defp accept_m1(%Session.TradeAction{action: action, assets: assets}) do
    true = action in 1..6
    valid_trade_assets!(assets)
    :ok
  end

  defp accept_m1(%Session.TradeUpdate{
         state: state,
         self_assets: self_assets,
         peer_assets: peer_assets,
         tax_bps: tax_bps
       }) do
    true = state in 1..5 and tax_bps <= 5000
    valid_trade_assets!(self_assets)
    valid_trade_assets!(peer_assets)
    :ok
  end

  defp accept_m1(%Session.TradeResult{status: status}) do
    true = status in 0..3
    :ok
  end

  defp accept_m1(%Session.MarketQuery{hub_id: hub_id, asset_kind: kind}) do
    true = byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and kind in 0..1
    :ok
  end

  defp accept_m1(%Session.MarketView{
         hub_id: hub_id,
         buy_orders: buys,
         sell_orders: sells,
         my_orders: mine,
         deliveries: deliveries,
         broker_fee_bps: broker_bps,
         sales_tax_bps: tax_bps
       }) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        broker_bps <= 5000 and tax_bps <= 5000

    valid_market_orders!(buys)
    valid_market_orders!(sells)
    valid_market_orders!(mine)
    valid_market_deliveries!(deliveries)
    :ok
  end

  defp accept_m1(%Session.MarketAction{hub_id: hub_id, action: action, asset_kind: kind}) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        action in 1..6 and kind in 0..1

    :ok
  end

  defp accept_m1(%Session.MarketResult{status: status}) do
    true = status in 0..2
    :ok
  end

  defp accept_m1(%Session.SpellBookState{
         max_spells: max_spells,
         spells: spells,
         has_skill_bar: has_skill_bar,
         skill_bar: skill_bar
       }) do
    true =
      max_spells > 0 and length(spells) <= max_spells and
        Enum.all?(spells, &valid_spell_entry?/1) and
        has_skill_bar in [0, 1] and
        ((has_skill_bar == 0 and skill_bar == []) or
           (has_skill_bar == 1 and length(skill_bar) == 9 and
              Enum.all?(skill_bar, &valid_skill_bar_slot?/1)))

    :ok
  end

  defp accept_m1(%Session.SpellBookAction{
         action: action,
         spell_id: spell_id,
         name: name,
         program: program,
         skill_bar: skill_bar
       }) do
    true = action in 0..4 and byte_size(name) <= 64 and byte_size(program) <= 512

    true =
      case action do
        0 ->
          spell_id == 0 and name == "" and program == <<>> and skill_bar == []

        1 ->
          spell_id == 0 and byte_size(name) in 1..64 and byte_size(program) in 1..512 and
            skill_bar == []

        2 ->
          spell_id > 0 and byte_size(name) in 1..64 and byte_size(program) in 1..512 and
            skill_bar == []

        3 ->
          spell_id > 0 and name == "" and program == <<>> and skill_bar == []

        4 ->
          spell_id == 0 and name == "" and program == <<>> and
            length(skill_bar) in [0, 9] and Enum.all?(skill_bar, &valid_skill_bar_slot?/1)
      end

    :ok
  end

  defp accept_m1(%Session.SpellBookResult{action: action, status: status, reason: reason}) do
    true = action in 0..4 and status in [0, 1] and byte_size(reason) in 1..64
    :ok
  end

  defp accept_m1(%Session.ContractQuery{hub_id: hub_id, scope: scope}) do
    true = byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and scope in 0..3
    :ok
  end

  defp accept_m1(%Session.ContractView{
         hub_id: hub_id,
         standing_tier: tier,
         broker_fee_bps: broker_bps,
         sales_tax_bps: tax_bps,
         guild_tax_bps: guild_bps,
         hub_org_share_bps: org_share_bps,
         contracts: contracts
       }) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        tier in 0..5 and broker_bps <= 5000 and tax_bps <= 5000 and
        guild_bps <= 2000 and org_share_bps <= 10_000 and
        length(contracts) <= @max_contract_entries

    Enum.each(contracts, &valid_contract_entry!/1)
    :ok
  end

  defp accept_m1(%Session.ContractAction{
         hub_id: hub_id,
         action: action,
         offer_assets: offer_assets,
         ask_assets: ask_assets,
         ttl_hours: ttl_hours
       }) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        action in 1..3 and ttl_hours <= 168

    valid_trade_assets!(offer_assets)
    valid_trade_assets!(ask_assets)
    :ok
  end

  defp accept_m1(%Session.ContractResult{status: status}) do
    true = status in 0..2
    :ok
  end

  defp accept_m1(%Session.Say{channel: channel}) do
    if channel in 0..1, do: :ok, else: {:error, :invalid_channel}
  end

  defp accept_m1(%Session.Speech{channel: channel}) do
    if channel in 0..1, do: :ok, else: {:error, :invalid_channel}
  end

  defp accept_m1(%Session.NpcStatus{flags: flags, activity: activity}) do
    true = flags in 0..1 and byte_size(activity) <= 128
    :ok
  end

  defp accept_m1(%Session.WorldClock{game0_us: game0_us, day_duration_s: day_duration_s}) do
    true = game0_us >= 0 and game0_us < @world_clock_day_us and day_duration_s > 0
    :ok
  end

  defp accept_m1(%Session.WeatherFrame{
         source: source,
         t0_us: t0_us,
         t1_us: t1_us,
         from: from,
         to: to
       }) do
    true = source in [0, 1] and t1_us > t0_us and t1_us - t0_us <= @max_weather_frame_span_us
    valid_weather_sample!(from)
    valid_weather_sample!(to)
    :ok
  end

  defp accept_m1(_), do: :ok

  defp valid_contract_entry!(%Session.ContractEntry{
         contract_id: id,
         status: status,
         issuer_cid: issuer,
         issuer_name: name,
         offer_assets: offer_assets,
         ask_assets: ask_assets
       }) do
    true = id > 0 and status in 1..4 and issuer > 0 and byte_size(name) <= 64
    valid_trade_assets!(offer_assets)
    valid_trade_assets!(ask_assets)
    :ok
  end

  defp valid_weather_sample!(%Session.WeatherSample{
         month: month,
         air_temperature_c: air_t,
         precipitation_mm_per_h: precip,
         snow_share: snow,
         wind_direction_deg: wind_dir,
         wind_speed_mps: wind_speed,
         wind_gust_intensity: gust,
         cloud_coverage: cloud,
         fog: fog,
         dust: dust,
         thunder_lightning: thunder,
         season_phase: phase,
         season_spring: sp,
         season_summer: su,
         season_autumn: au,
         season_winter: wi,
         season_frost: frost,
         season_aridity: aridity
       }) do
    true =
      month in 1..12 and
        air_t >= -100.0 and air_t <= 100.0 and
        precip >= 0.0 and precip <= 10_000.0 and
        snow >= 0.0 and snow <= 1.0 and
        wind_dir >= 0.0 and wind_dir < 360.0 and
        wind_speed >= 0.0 and wind_speed <= 500.0 and
        gust >= 0.0 and gust <= 1.0 and
        cloud >= 0.0 and cloud <= 1.0 and
        fog >= 0.0 and fog <= 1.0 and
        dust >= 0.0 and dust <= 1.0 and
        thunder >= 0.0 and thunder <= 1.0 and
        phase >= 0.0 and phase < 4.0 and
        sp >= 0.0 and sp <= 1.0 and
        su >= 0.0 and su <= 1.0 and
        au >= 0.0 and au <= 1.0 and
        wi >= 0.0 and wi <= 1.0 and
        abs(sp + su + au + wi - 1.0) <= 1.0e-6 and
        frost >= 0.0 and frost <= 1.0 and
        aridity >= 0.0 and aridity <= 1.0

    :ok
  end

  defp valid_spell_entry?(%Session.SpellEntry{
         spell_id: spell_id,
         name: name,
         program: program
       }) do
    spell_id > 0 and byte_size(name) in 1..64 and byte_size(program) in 1..512
  end

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 0,
         tool_id: 0,
         spell_id: 0,
         preset_id: ""
       }),
       do: true

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 1,
         tool_id: tool_id,
         spell_id: 0,
         preset_id: ""
       })
       when tool_id > 0,
       do: true

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 2,
         tool_id: 0,
         spell_id: 0,
         preset_id: preset_id
       })
       when byte_size(preset_id) in 1..64,
       do: true

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 3,
         tool_id: 0,
         spell_id: spell_id,
         preset_id: ""
       })
       when spell_id > 0,
       do: true

  defp valid_skill_bar_slot?(_), do: false

  defp valid_market_orders!(orders) do
    true = length(orders) <= @max_market_entries

    true =
      Enum.all?(orders, fn %Session.MarketOrderEntry{
                             order_id: id,
                             side: side,
                             asset_kind: ak,
                             asset_id: aid,
                             unit_pack: pack,
                             unit_price: price,
                             owner_kind: ok
                           } ->
        id > 0 and side in 1..2 and ak == 1 and aid > 0 and pack > 0 and price > 0 and ok in 1..2
      end)
  end

  defp valid_market_deliveries!(deliveries) do
    true = length(deliveries) <= @max_market_entries

    true =
      Enum.all?(deliveries, fn %Session.MarketDeliveryEntry{
                                 delivery_id: id,
                                 asset_kind: ak,
                                 asset_id: aid,
                                 amount: amount,
                                 source_kind: sk
                               } ->
        id > 0 and ak == 1 and aid > 0 and amount > 0 and sk in 1..7
      end)
  end

  defp valid_trade_assets!(assets) do
    true = length(assets) <= @max_trade_assets

    true =
      Enum.all?(assets, fn %Session.TradeAsset{kind: kind, id: id, amount: amount} ->
        kind == 1 and id > 0 and amount > 0
      end)

    MmoContracts.Session.Wire.ordered!(Enum.map(assets, &{&1.kind, &1.id}))
  end
end
