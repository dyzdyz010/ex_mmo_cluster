defmodule VoxelRegion.Weather do
  @moduledoc """
  分类：全局系统功能（全服权威天气运行时唯一 Owner，Hello 56 + 空间气候平滑扩展）。

  挂在主节点 `VoxelRegion.WeatherSupervisor`（`:rest_for_one`，紧随 `:pg` scope）下，与 `VoxelRegion.World` 平级运行：
  - 统一消费 `MmoContracts.ServerTime.server_us/0` 与 `MmoContracts.WorldTime.configured/0`（单一时间线与世界钟 SSOT）；
  - 维护全服宏观天气状态（`macro_snapshot`，含马尔可夫段、日历/季节基底与 GM 覆写层），仅向各节点 `Scene` 通过 `:pg` 广播紧凑宏观帧；新成员加入或重启时经 `{:weather_sync, ...}` 同步一次空间气候配置并写入本节点常驻只读 ETS 表，避免按玩家复制网格；
  - 对外提供唯一局部求值入口 `evaluate_snapshot_endpoints/3` 与 `evaluate_snapshot_at/4`，由人类玩家（`SceneServer.Movement.Player`）与本节点 NPC（`sample_at/3` 无锁读 ETS）共同复用，保证同位置双端与 NPC 逐位同源；
  - 定时消息携带唯一 `timer_token`，杜绝陈旧 `:weather_tick` 截断覆写过渡或裂变定时器链；
  - GM 局部覆写只保存已校验的字段子集并叠加在持续自然演化的空间底帧之上，不冻结未覆写通道与日历；`clear_override` 不污染 `state.track`。
  """

  use GenServer
  require Logger

  alias MmoContracts.{ServerTime, Session, Weather, WorldTime}

  @default_pg_scope :voxim_weather_pg
  @default_pg_group :weather_subscribers
  @default_ets_table :voxim_weather_state

  @season_weight_keys [:season_spring, :season_summer, :season_autumn, :season_winter]
  @unit_float_keys [
    :snow_share,
    :wind_gust_intensity,
    :cloud_coverage,
    :fog,
    :dust,
    :thunder_lightning,
    :season_frost,
    :season_aridity,
    :relative_humidity
  ]
  @allowed_override_keys [
    :month,
    :air_temperature_c,
    :precipitation_mm_per_h,
    :wind_direction_deg,
    :wind_speed_mps,
    :season_phase
    | @unit_float_keys ++ @season_weight_keys
  ]

  @doc "全服统一的 `:pg` 进程组 scope（读取 `:voxel_region, :weather_pg_scope` 单一配置源）。"
  @spec default_pg_scope() :: atom()
  def default_pg_scope,
    do: Application.get_env(:voxel_region, :weather_pg_scope, @default_pg_scope)

  @doc "默认 `:pg` 订阅者组名。"
  @spec default_pg_group() :: atom()
  def default_pg_group, do: @default_pg_group

  @doc "默认常驻只读 ETS 表名（供本节点无锁采样）。"
  @spec default_ets_table() :: atom()
  def default_ets_table, do: @default_ets_table

  @doc "由 `VoxelRegion.Application` 在启动期建好常驻只读 ETS 表（幂等）。"
  @spec ensure_table(atom()) :: :ok
  def ensure_table(table \\ @default_ets_table) when is_atom(table) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, [:named_table, :set, :public, read_concurrency: true])
        :ok

      _ref ->
        :ok
    end
  end

  @doc "启动权威天气服务进程。"
  def start_link(opts) do
    name_opt =
      case Keyword.fetch(opts, :name) do
        {:ok, nil} -> []
        {:ok, name} -> [name: name]
        :error -> [name: __MODULE__]
      end

    GenServer.start_link(__MODULE__, opts, name_opt)
  end

  @doc "供 `Scene` 加入 `:pg` 天气订阅组（非阻塞，主节点 `:pg.monitor` 感知后立即推送当前帧）。"
  @spec join_subscribers(atom(), atom(), pid()) :: :ok
  def join_subscribers(
        pg_scope \\ default_pg_scope(),
        pg_group \\ @default_pg_group,
        pid \\ self()
      ) do
    :ok = :pg.join(pg_scope, pg_group, pid)
  end

  @doc "同步拉取当前权威 `{clock, frame, sample, meta}`（供调试与测试核验）。"
  @spec snapshot(GenServer.server()) :: {:ok, map()}
  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot)

  @doc "同步拉取线协议格式的 `{WorldClock, WeatherFrame}` 元组（`identity: nil`）。"
  @spec wire_snapshot(GenServer.server()) ::
          {:ok, {Session.WorldClock.t(), Session.WeatherFrame.t()}}
  def wire_snapshot(server \\ __MODULE__), do: GenServer.call(server, :wire_snapshot)

  @doc "将空间气候配置写入本节点常驻只读 ETS 表（供主节点与 M4a 跨节点 Scene 共享，零按玩家拷贝）。"
  @spec put_spatial_config(atom(), term(), map()) :: :ok
  def put_spatial_config(table \\ @default_ets_table, config_id, config)
      when is_atom(table) and is_map(config) do
    :ok = ensure_table(table)
    :ets.insert(table, {{:spatial_config, config_id}, config})
    :ok
  end

  @doc "无锁读取本节点常驻只读 ETS 表中的空间气候配置。"
  @spec get_spatial_config(atom(), term()) :: {:ok, map()} | :error
  def get_spatial_config(table \\ @default_ets_table, config_id) when is_atom(table) do
    case :ets.whereis(table) do
      :undefined ->
        :error

      _ref ->
        case :ets.lookup(table, {:spatial_config, config_id}) do
          [{{:spatial_config, ^config_id}, config}] -> {:ok, config}
          [] -> :error
        end
    end
  end

  @doc """
  本节点无锁空间天气采样（优先直读只读 ETS，传 `pid` 时退回进程调用以便隔离单测）。
  结合玩家/NPC 所在世界位置 `position`（canonical `{x, y, z}` 米）与当前宏观帧求值；表为空或未启动时显式返回 `:unavailable`。
  """
  @spec sample_at(atom() | pid(), {number(), number(), number()}, integer() | nil) ::
          {:ok, map()} | :unavailable
  def sample_at(target \\ @default_ets_table, position \\ {0.0, 0.0, 0.0}, t_us \\ nil)

  def sample_at(table, position, t_us) when is_atom(table) do
    case lookup_ets(table) do
      {:ok, _clock, macro_snapshot, config} ->
        t = t_us || ServerTime.server_us()
        {:ok, evaluate_snapshot_at(macro_snapshot, config, position, t)}

      :unavailable ->
        :unavailable
    end
  end

  def sample_at(pid, position, t_us) when is_pid(pid) do
    GenServer.call(pid, {:sample_at, position, t_us})
  end

  @doc """
  纯函数唯一求值入口：将宏观天气帧与空间气候配置在 `position` 处展开为 `{from_sample, to_sample}`。
  同时服务 `sample_at/3`（NPC）与 `SceneServer.Movement.Player`（玩家线协议帧），确保同位置逐位一致。
  """
  @spec evaluate_snapshot_endpoints(map(), map(), {number(), number(), number()}) :: {map(), map()}
  def evaluate_snapshot_endpoints(macro_snapshot, config, position) do
    nat_from =
      Weather.evaluate_from_macro(
        macro_snapshot.from_macro,
        config.params,
        config.climate,
        position
      )

    nat_to =
      Weather.evaluate_from_macro(
        macro_snapshot.to_macro,
        config.params,
        config.climate,
        position
      )

    {_source, from_sample, to_sample} =
      apply_override_layer(
        macro_snapshot.override,
        nat_from,
        nat_to,
        macro_snapshot.t0_us,
        macro_snapshot.t1_us,
        config.params
      )

    {from_sample, to_sample}
  end

  @doc "在宏观天气帧的 `t_us` 时刻求 `position` 处的插值样本。"
  @spec evaluate_snapshot_at(map(), map(), {number(), number(), number()}, integer()) :: map()
  def evaluate_snapshot_at(macro_snapshot, config, position, t_us) do
    {from_s, to_s} = evaluate_snapshot_endpoints(macro_snapshot, config, position)
    Weather.interpolate(from_s, to_s, macro_snapshot.t0_us, macro_snapshot.t1_us, t_us)
  end

  @doc "将宏观天气帧在 `position` 处直接包装为 Hello 56 线协议 `%Session.WeatherFrame{}`。"
  @spec frame_for_position(
          Session.Identity.t() | nil,
          map(),
          map(),
          {number(), number(), number()}
        ) :: Session.WeatherFrame.t()
  def frame_for_position(identity, macro_snapshot, config, position) do
    {from_s, to_s} = evaluate_snapshot_endpoints(macro_snapshot, config, position)

    weather_frame_msg(identity, %{
      source: macro_snapshot.source,
      t0_us: macro_snapshot.t0_us,
      t1_us: macro_snapshot.t1_us,
      from: from_s,
      to: to_s
    })
  end

  @doc "只读可观测快照（`AGENTS.md §3.2`）：返回内部段号、天气型、订阅者数、气候指纹与覆写状态。"
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc """
  设置平滑局部 GM／事件覆写层（`source = 1`），立即向全部订阅者广播。
  仅覆写 `overrides` 指定的通道子集，未指定字段（含月份、季相、日循环温度等）继续随自然气候演化。
  选项：`scope: :world`、`transition_s: 10`（非负整数秒，0 按 1 秒快速切换）。
  """
  @spec set_override(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_override(server \\ __MODULE__, overrides, opts \\ []) when is_map(overrides) do
    GenServer.call(server, {:set_override, overrides, opts})
  end

  @doc "平滑清除覆写层并归位自然气候（`source = 0`），立即广播。"
  @spec clear_override(GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def clear_override(server \\ __MODULE__, opts \\ []) do
    GenServer.call(server, {:clear_override, opts})
  end

  @doc "将内部 `clock` 映射包装为线协议 `%Session.WorldClock{}`。"
  @spec world_clock_msg(Session.Identity.t() | nil, map()) :: Session.WorldClock.t()
  def world_clock_msg(identity, clock), do: WorldTime.world_clock_msg(identity, clock)

  @doc "将内部 `frame` 映射包装为线协议 `%Session.WeatherFrame{}`（自动剔除仅服务端内部字段）。"
  @spec weather_frame_msg(Session.Identity.t() | nil, map()) :: Session.WeatherFrame.t()
  def weather_frame_msg(identity, frame) do
    %Session.WeatherFrame{
      identity: identity,
      source: frame.source,
      t0_us: frame.t0_us,
      t1_us: frame.t1_us,
      from: struct!(Session.WeatherSample, Weather.to_wire_sample(frame.from)),
      to: struct!(Session.WeatherSample, Weather.to_wire_sample(frame.to))
    }
  end

  # ---- GenServer 回调 ----

  @impl true
  def init(opts) do
    with {:ok, base_config} <- load_config(opts),
         {:ok, config, offset_us} <- apply_clock_overrides(base_config, opts) do
      pg_scope = Keyword.get(opts, :pg_scope, default_pg_scope())
      pg_group = Keyword.get(opts, :pg_group, @default_pg_group)
      ets_table = Keyword.get(opts, :ets_table, @default_ets_table)
      now_us_fn = Keyword.get(opts, :now_us_fn, &ServerTime.server_us/0)
      auto_tick = Keyword.get(opts, :auto_tick, true)
      {step_s, horizon_s} = Weather.frame_cadence(config.clock.weather_rate)

      if ets_table != nil, do: ensure_table(ets_table)

      clock_view = %{
        epoch_us: config.clock.epoch_us,
        game0_us: config.clock.game0_us,
        day_duration_s: config.clock.day_duration_s,
        offset_us: offset_us
      }

      {pg_mon_ref, initial_members} = :pg.monitor(pg_scope, pg_group)

      config_id =
        {config.source.export_blake3, config.generator_fingerprint, :erlang.phash2(config)}

      state = %{
        config: config,
        config_id: config_id,
        track: [],
        pg_scope: pg_scope,
        pg_group: pg_group,
        pg_mon_ref: pg_mon_ref,
        ets_table: ets_table,
        now_us_fn: now_us_fn,
        offset_us: offset_us,
        step_s: step_s,
        horizon_s: horizon_s,
        auto_tick: auto_tick,
        clock: clock_view,
        macro_snapshot: nil,
        frame: nil,
        current_sample: nil,
        current_meta: nil,
        override: nil,
        timer_ref: nil,
        timer_token: nil
      }

      now_us = now_us_fn.()
      state = state |> advance_frame(now_us, horizon_s) |> publish_ets()
      send_sync_to(state, initial_members)

      Logger.info(
        "voxim_weather_started climate_profile=#{config.source.climate_profile} " <>
          "blake3=#{config.source.export_blake3} generator=#{config.generator_fingerprint} " <>
          "day_duration_s=#{config.clock.day_duration_s} weather_rate=#{config.clock.weather_rate} " <>
          "calendar_rate=#{config.clock.calendar_rate} offset_us=#{offset_us} " <>
          "step_s=#{step_s} horizon_s=#{horizon_s} subscribers=#{length(initial_members)} " <>
          "spatial_enabled=#{Weather.spatial_active?(config)} " <>
          "segment=#{state.current_meta.segment_index} regime=#{state.current_meta.regime} " <>
          "month=#{state.current_sample.month} override_reset=true"
      )

      {:ok, schedule_tick(state, step_s * 1_000)}
    else
      {:error, reason} -> {:stop, {:invalid_weather_config, reason}}
    end
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    {:reply,
     {:ok,
      %{
        clock: state.clock,
        frame: state.frame,
        sample: state.current_sample,
        meta: state.current_meta
      }}, state}
  end

  def handle_call(:wire_snapshot, _from, state) do
    {:reply, {:ok, wire_tuple(state)}, state}
  end

  def handle_call({:sample_at, position, t_us}, _from, state) do
    t = t_us || state.now_us_fn.()
    sample = evaluate_snapshot_at(state.macro_snapshot, state.config, position, t)
    {:reply, {:ok, sample}, state}
  end

  def handle_call(:status, _from, state) do
    subscribers = length(:pg.get_members(state.pg_scope, state.pg_group))

    {:reply,
     %{
       source: state.frame.source,
       clock: state.clock,
       frame: state.frame,
       current_sample: state.current_sample,
       current_segment: state.current_meta,
       subscriber_count: subscribers,
       climate_profile: state.config.source.climate_profile,
       climate_blake3: state.config.source.export_blake3,
       generator_fingerprint: state.config.generator_fingerprint,
       reference_elevation_m: state.config.region.reference_elevation_m,
       spatial: spatial_summary(state.config),
       override: state.override
     }, state}
  end

  def handle_call({:set_override, overrides, opts}, _from, state) do
    with :ok <- validate_scope(Keyword.get(opts, :scope, :world)),
         {:ok, transition_s} <- validate_transition_s(Keyword.get(opts, :transition_s, 10)),
         {:ok, fields} <- validate_overrides(overrides) do
      now_us = state.now_us_fn.()
      eff_s = max(transition_s, 1)
      ov_t1_us = now_us + eff_s * 1_000_000

      # 若此前无活跃覆写，from_values 置空，令每个空间点从自身局部自然态平滑起步；
      # 若替换已有覆写，则已有覆写键延续当前过渡值，新加入的键仍从局部自然态起步。
      from_values =
        case state.override do
          %{fields: prev_fields} when map_size(prev_fields) > 0 ->
            current =
              evaluate_snapshot_at(
                state.macro_snapshot,
                state.config,
                anchor_position(state.config),
                now_us
              )

            Map.take(current, Map.keys(prev_fields))

          _ ->
            %{}
        end

      override = %{
        scope: :world,
        mode: :active,
        fields: fields,
        from_values: from_values,
        t0_us: now_us,
        t1_us: ov_t1_us
      }

      horizon_s = min(state.horizon_s, eff_s)

      state =
        %{state | override: override}
        |> advance_frame(now_us, horizon_s)
        |> publish_ets()
        |> cancel_timer()
        |> schedule_next_tick(now_us)

      subscribers = broadcast_update(state)

      Logger.info(
        "voxim_weather_override_set scope=world transition_s=#{eff_s} " <>
          "subscribers=#{subscribers} keys=#{inspect(Map.keys(fields))}"
      )

      {:reply, {:ok, state.frame}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:clear_override, opts}, _from, state) do
    with :ok <- validate_scope(Keyword.get(opts, :scope, :world)),
         {:ok, transition_s} <- validate_transition_s(Keyword.get(opts, :transition_s, 10)) do
      now_us = state.now_us_fn.()
      eff_s = max(transition_s, 1)

      {override, horizon_s} =
        case state.override do
          %{fields: fields} when map_size(fields) > 0 ->
            current =
              evaluate_snapshot_at(
                state.macro_snapshot,
                state.config,
                anchor_position(state.config),
                now_us
              )

            {%{
               scope: :world,
               mode: :clearing,
               fields: fields,
               from_values: Map.take(current, Map.keys(fields)),
               t0_us: now_us,
               t1_us: now_us + eff_s * 1_000_000
             }, min(state.horizon_s, eff_s)}

          _ ->
            {nil, state.horizon_s}
        end

      state =
        %{state | override: override}
        |> advance_frame(now_us, horizon_s)
        |> publish_ets()
        |> cancel_timer()
        |> schedule_next_tick(now_us)

      subscribers = broadcast_update(state)

      Logger.info(
        "voxim_weather_override_cleared transition_s=#{eff_s} subscribers=#{subscribers}"
      )

      {:reply, {:ok, state.frame}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  # 仅消费匹配当前 timer_token 的定时消息；已取消但残留在邮箱的陈旧 tick 一律丢弃，杜绝截断过渡与定时链裂变。
  def handle_info({:weather_tick, token}, %{timer_token: token} = state) do
    now_us = state.now_us_fn.()
    prev_seg = state.current_meta.segment_index

    state =
      %{state | timer_ref: nil, timer_token: nil}
      |> maybe_finish_clearing(now_us)
      |> then(fn s -> advance_frame(s, now_us, next_horizon_s(s, now_us)) end)
      |> publish_ets()
      |> schedule_next_tick(now_us)

    if state.current_meta.segment_index != prev_seg do
      Logger.info(
        "voxim_weather_segment index=#{state.current_meta.segment_index} " <>
          "regime=#{state.current_meta.regime} month=#{state.current_sample.month} " <>
          "air_c=#{Float.round(state.current_sample.air_temperature_c, 2)} " <>
          "precip_mm_h=#{Float.round(state.current_sample.precipitation_mm_per_h, 3)}"
      )
    end

    broadcast_update(state)
    {:noreply, state}
  end

  def handle_info({:weather_tick, _stale_token}, state), do: {:noreply, state}

  # `:pg.monitor` 感知到新加入（或跨节点重连恢复）的 Scene 成员，立即在单一发送者有序流上同步空间配置与当前宏观帧。
  def handle_info({ref, :join, _group, pids}, %{pg_mon_ref: ref} = state) do
    send_sync_to(state, pids)
    {:noreply, state}
  end

  def handle_info({ref, :leave, _group, _pids}, %{pg_mon_ref: ref} = state),
    do: {:noreply, state}

  # 兼容测试中未开启 auto_tick 时直接发 `:weather_tick` 推进一拍。
  def handle_info(:weather_tick, %{auto_tick: false} = state) do
    handle_info({:weather_tick, state.timer_token}, state)
  end

  def handle_info(:weather_tick, state), do: {:noreply, state}

  # ---- 内部帧构建与覆写叠加 ----

  defp advance_frame(state, now_us, horizon_s) do
    t1_us = now_us + horizon_s * 1_000_000

    # 仅保留当前时刻 `now_us` 的自然轨道，未来端点 `_future_track` 绝不写回 state.track，避免回退错段。
    {track, from_macro, meta} =
      Weather.evaluate_macro_at(state.config, state.track, now_us + state.offset_us)

    {_future_track, to_macro, _} =
      Weather.evaluate_macro_at(state.config, track, t1_us + state.offset_us)

    source =
      case state.override do
        %{mode: :active} -> 1
        _ -> 0
      end

    macro_snapshot = %{
      source: source,
      t0_us: now_us,
      t1_us: t1_us,
      from_macro: from_macro,
      to_macro: to_macro,
      override: state.override
    }

    {from_sample, to_sample} =
      evaluate_snapshot_endpoints(macro_snapshot, state.config, anchor_position(state.config))

    frame = %{
      source: source,
      t0_us: now_us,
      t1_us: t1_us,
      from: from_sample,
      to: to_sample
    }

    %{
      state
      | track: track,
        macro_snapshot: macro_snapshot,
        frame: frame,
        current_sample: from_sample,
        current_meta: meta
    }
  end

  defp anchor_position(%{climate: %{spatial: %{world_reference_y_m: y_ref}}}),
    do: {0.0, y_ref, 0.0}

  defp anchor_position(_config), do: {0.0, 0.0, 0.0}

  defp spatial_summary(%{climate: %{spatial: sp}}) do
    grid_info =
      case sp.grid do
        nil ->
          %{grid_dims: nil, bounds_m: nil}

        grid ->
          %{
            grid_dims: {grid.nx, grid.nz},
            bounds_m: %{
              min_x: grid.min_x_m,
              max_x: grid.max_x_m,
              min_z: grid.min_z_m,
              max_z: grid.max_z_m
            }
          }
      end

    Map.merge(
      %{
        enabled: sp.enabled,
        world_reference_y_m: sp.world_reference_y_m,
        vertical_scale: sp.vertical_scale,
        lapse_rate_c_per_m: sp.lapse_rate_c_per_m
      },
      grid_info
    )
  end

  defp spatial_summary(_), do: %{enabled: false}

  defp apply_override_layer(nil, nat_from, nat_to, _now_us, _t1_us, _params),
    do: {0, nat_from, nat_to}

  defp apply_override_layer(%{mode: :active} = ov, nat_from, nat_to, now_us, t1_us, params) do
    from_s = overlay_active(nat_from, ov, now_us, params)
    to_s = overlay_active(nat_to, ov, t1_us, params)
    {1, from_s, to_s}
  end

  defp apply_override_layer(%{mode: :clearing} = ov, nat_from, nat_to, now_us, t1_us, params) do
    from_s = overlay_clearing(nat_from, ov, now_us, params)
    to_s = overlay_clearing(nat_to, ov, t1_us, params)
    {0, from_s, to_s}
  end

  defp overlay_active(nat, ov, t_us, params) do
    a = ramp_alpha(ov.t0_us, ov.t1_us, t_us)

    blended =
      Enum.reduce(ov.fields, nat, fn {k, target_v}, acc ->
        from_v = Map.get(ov.from_values, k, Map.fetch!(nat, k))
        Map.put(acc, k, blend_field(k, from_v, target_v, a))
      end)

    maybe_sync_override_snow(blended, ov.fields, params)
  end

  defp overlay_clearing(nat, ov, t_us, params) do
    a = ramp_alpha(ov.t0_us, ov.t1_us, t_us)

    blended =
      Enum.reduce(ov.fields, nat, fn {k, _target_v}, acc ->
        from_v = Map.get(ov.from_values, k, Map.fetch!(nat, k))
        nat_v = Map.fetch!(nat, k)
        Map.put(acc, k, blend_field(k, from_v, nat_v, a))
      end)

    maybe_sync_override_snow(blended, ov.fields, params)
  end

  # GM 仅覆写气温而未显式指定 snow_share 时，按覆写后的气温重算雨雪相态，避免零下飘雨违和。
  defp maybe_sync_override_snow(sample, fields, params) do
    if Map.has_key?(fields, :air_temperature_c) and not Map.has_key?(fields, :snow_share) do
      Map.put(sample, :snow_share, Weather.snow_share(params, sample.air_temperature_c))
    else
      sample
    end
  end

  defp blend_field(:month, from_v, to_v, a), do: if(a < 0.5, do: from_v, else: to_v)

  defp blend_field(:wind_direction_deg, from_v, to_v, a),
    do: lerp_circular(from_v, to_v, a, 360.0)

  defp blend_field(:season_phase, from_v, to_v, a), do: lerp_circular(from_v, to_v, a, 4.0)
  defp blend_field(_k, from_v, to_v, a), do: from_v + (to_v - from_v) * a

  defp ramp_alpha(t0, _t1, t) when t <= t0, do: 0.0
  defp ramp_alpha(_t0, t1, t) when t >= t1, do: 1.0
  defp ramp_alpha(t0, t1, t), do: (t - t0) / (t1 - t0)

  defp maybe_finish_clearing(%{override: %{mode: :clearing, t1_us: t1_us}} = state, now_us)
       when now_us >= t1_us do
    %{state | override: nil}
  end

  defp maybe_finish_clearing(state, _now_us), do: state

  defp next_horizon_s(%{override: %{t1_us: t1_us}} = state, now_us) when now_us < t1_us do
    rem_s = max(ceil((t1_us - now_us) / 1_000_000), 1)
    min(state.horizon_s, rem_s)
  end

  defp next_horizon_s(state, _now_us), do: state.horizon_s

  defp schedule_next_tick(%{override: %{t1_us: t1_us}} = state, now_us) when now_us < t1_us do
    rem_ms = max(ceil((t1_us - now_us) / 1_000), 1)
    schedule_tick(state, min(state.step_s * 1_000, rem_ms))
  end

  defp schedule_next_tick(state, _now_us), do: schedule_tick(state, state.step_s * 1_000)

  # ---- 配置与覆写信任边界一次校验 ----

  defp load_config(opts) do
    case Keyword.fetch(opts, :config) do
      {:ok, cfg} ->
        Weather.validate_config(cfg)

      :error ->
        case Keyword.fetch(opts, :config_path) do
          {:ok, path} -> Weather.load_file(path)
          :error -> {:error, :missing_weather_config}
        end
    end
  end

  defp apply_clock_overrides(config, opts) do
    world_clock = WorldTime.configured()
    offset_us = Keyword.get(opts, :offset_us, world_clock.offset_us)

    # 昼夜钟以 WorldTime.configured() 为全服唯一基准（测试可通过 opts 显式覆盖），合并后再经 validate_clock 一次校验。
    clk =
      config.clock
      |> Map.put(:epoch_us, Keyword.get(opts, :epoch_us, world_clock.epoch_us))
      |> Map.put(:game0_us, Keyword.get(opts, :game0_us, world_clock.game0_us))
      |> Map.put(:day_duration_s, Keyword.get(opts, :day_duration_s, world_clock.day_duration_s))
      |> maybe_put_opt(opts, :weather_rate)
      |> maybe_put_opt(opts, :calendar_rate)

    with true <- is_integer(offset_us) || {:error, {:invalid_offset_us, offset_us}},
         {:ok, valid_clk} <- Weather.validate_clock(clk) do
      if offset_us != 0 or valid_clk.day_duration_s != config.clock.day_duration_s or
           valid_clk.weather_rate != config.clock.weather_rate or
           valid_clk.calendar_rate != config.clock.calendar_rate do
        Logger.warning(
          "voxim_weather_test_override offset_us=#{offset_us} day_duration_s=#{valid_clk.day_duration_s} " <>
            "weather_rate=#{valid_clk.weather_rate} calendar_rate=#{valid_clk.calendar_rate}"
        )
      end

      {:ok, %{config | clock: valid_clk}, offset_us}
    else
      {:error, _} = err -> err
    end
  end

  defp maybe_put_opt(map, opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> Map.put(map, key, value)
      :error -> map
    end
  end

  defp validate_scope(:world), do: :ok
  defp validate_scope(other), do: {:error, {:unsupported_scope, other}}

  defp validate_transition_s(s) when is_integer(s) and s >= 0 and s <= 86_400, do: {:ok, s}
  defp validate_transition_s(other), do: {:error, {:invalid_transition_s, other}}

  defp validate_overrides(overrides) when map_size(overrides) == 0,
    do: {:error, {:invalid_override, :empty_overrides}}

  defp validate_overrides(overrides) do
    unknown = Map.keys(overrides) -- @allowed_override_keys

    if unknown != [] do
      {:error, {:unknown_override_keys, unknown}}
    else
      with {:ok, normalized} <- validate_override_entries(Map.to_list(overrides), %{}),
           :ok <- validate_season_weight_group(normalized) do
        {:ok, normalized}
      end
    end
  end

  defp validate_override_entries([], acc), do: {:ok, acc}

  defp validate_override_entries([{k, v} | rest], acc) do
    case validate_one_override(k, v) do
      {:ok, norm_v} -> validate_override_entries(rest, Map.put(acc, k, norm_v))
      {:error, reason} -> {:error, {:invalid_override, {k, reason}}}
    end
  end

  defp validate_one_override(:month, v) when is_integer(v) and v in 1..12, do: {:ok, v}

  defp validate_one_override(:air_temperature_c, v)
       when is_number(v) and v >= -100.0 and v <= 100.0,
       do: {:ok, v * 1.0}

  defp validate_one_override(:precipitation_mm_per_h, v)
       when is_number(v) and v >= 0.0 and v <= 10_000.0,
       do: {:ok, v * 1.0}

  defp validate_one_override(:wind_direction_deg, v) when is_number(v) and v >= 0.0 and v < 360.0,
    do: {:ok, v * 1.0}

  defp validate_one_override(:wind_speed_mps, v) when is_number(v) and v >= 0.0 and v <= 500.0,
    do: {:ok, v * 1.0}

  defp validate_one_override(:season_phase, v) when is_number(v) and v >= 0.0 and v < 4.0,
    do: {:ok, v * 1.0}

  defp validate_one_override(k, v)
       when (k in @unit_float_keys or k in @season_weight_keys) and is_number(v) and v >= 0.0 and
              v <= 1.0,
       do: {:ok, v * 1.0}

  defp validate_one_override(_k, _v), do: {:error, :out_of_range_or_type}

  defp validate_season_weight_group(fields) do
    present = Enum.filter(@season_weight_keys, &Map.has_key?(fields, &1))

    cond do
      present == [] ->
        :ok

      length(present) != 4 ->
        {:error, {:invalid_override, :season_weights_must_all_be_provided}}

      abs(
        fields.season_spring + fields.season_summer + fields.season_autumn + fields.season_winter -
            1.0
      ) <= 1.0e-6 ->
        :ok

      true ->
        {:error, {:invalid_override, :season_weights_sum_not_one}}
    end
  end

  # ---- ETS、广播与定时器助手 ----

  defp publish_ets(%{ets_table: nil} = state), do: state

  defp publish_ets(%{ets_table: table} = state) do
    :ets.insert(table, [
      {:current, state.clock, state.macro_snapshot, state.config},
      {{:spatial_config, state.config_id}, state.config}
    ])

    state
  end

  defp lookup_ets(table) do
    case :ets.whereis(table) do
      :undefined ->
        :unavailable

      _ref ->
        case :ets.lookup(table, :current) do
          [{:current, clock, macro_snapshot, config}] -> {:ok, clock, macro_snapshot, config}
          [] -> :unavailable
        end
    end
  end

  defp wire_tuple(state) do
    {world_clock_msg(nil, state.clock), weather_frame_msg(nil, state.frame)}
  end

  defp send_sync_to(_state, []), do: 0

  defp send_sync_to(state, pids) do
    clock_msg = world_clock_msg(nil, state.clock)
    msg = {:weather_sync, clock_msg, state.macro_snapshot, state.config_id, state.config}
    Enum.each(pids, &send(&1, msg))
    length(pids)
  end

  defp send_macro_to(_state, []), do: 0

  defp send_macro_to(state, pids) do
    clock_msg = world_clock_msg(nil, state.clock)
    msg = {:weather_update, clock_msg, state.macro_snapshot, state.config_id}
    Enum.each(pids, &send(&1, msg))
    length(pids)
  end

  defp broadcast_update(state) do
    members = :pg.get_members(state.pg_scope, state.pg_group)
    send_macro_to(state, members)
  end

  defp schedule_tick(%{auto_tick: false} = state, _ms), do: state

  defp schedule_tick(state, ms) do
    token = make_ref()
    ref = Process.send_after(self(), {:weather_tick, token}, ms)
    %{state | timer_ref: ref, timer_token: token}
  end

  defp cancel_timer(%{timer_ref: nil} = state), do: %{state | timer_token: nil}

  defp cancel_timer(%{timer_ref: ref} = state) do
    Process.cancel_timer(ref)
    %{state | timer_ref: nil, timer_token: nil}
  end

  defp lerp_circular(a, b, t, period) do
    half = period * 0.5
    diff = fmod_pos(b - a + half, period) - half
    fmod_pos(a + diff * t, period)
  end

  defp fmod_pos(x, period) do
    r = x - Float.floor(x / period) * period
    if r >= period or r < 0.0, do: 0.0, else: r
  end
end
