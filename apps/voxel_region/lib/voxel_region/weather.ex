defmodule VoxelRegion.Weather do
  @moduledoc """
  分类：全局系统功能（全服权威天气与世界钟唯一运行时 Owner，决策稿 v2 Hello 55）。

  挂在主节点 `VoxelRegion.Application` 监督树下，与 `VoxelRegion.World` 平级运行，不占用体素热路径：
  - 启动时在信任边界一次校验气候配置（不合法即显式失败，不静默兜底）；
  - 通过 OTP `:pg` 进程组（默认 scope `:voxim_weather_pg`，主节点与 M4a peer 节点均启动同名 scope）向所有在线 `Scene` 广播 `{:weather_update, clock, frame}`；
  - 启动或崩溃重启后立即向组内全部成员主动广播当前帧，由 owner 自维护活性不变量；
  - 对外暴露空间前向接口 `sample_at/3`（一期忽略位置，供 `NpcServer.Runtime` 与未来 P2/P3 统一调用）及只读观测 `status/1`；
  - 支持 `scope: :world` 的平滑 GM／事件覆写层（`set_override/3`、`clear_override/2`），不破坏底层自然气候轨道；进程重启丢弃临时覆写并记日志。
  """

  use GenServer
  require Logger

  alias MmoContracts.Session
  alias MmoContracts.Weather

  @default_pg_scope :voxim_weather_pg
  @default_pg_group :weather_subscribers

  @doc "默认 `:pg` 进程组 scope（主节点与 `:replica` peer 节点均须启动）。"
  @spec default_pg_scope() :: atom()
  def default_pg_scope, do: @default_pg_scope

  @doc "默认 `:pg` 订阅者组名。"
  @spec default_pg_group() :: atom()
  def default_pg_group, do: @default_pg_group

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

  @doc "供 `Scene` 在 `init/1` 中加入 `:pg` 天气订阅组。"
  @spec join_subscribers(atom(), atom(), pid()) :: :ok
  def join_subscribers(
        pg_scope \\ @default_pg_scope,
        pg_group \\ @default_pg_group,
        pid \\ self()
      ) do
    :ok = :pg.join(pg_scope, pg_group, pid)
  end

  @doc "同步拉取当前权威 `{clock, frame, sample, meta}`（新启或重启的 `Scene` 在 join `:pg` 后调用，避免漏接启动广播）。"
  @spec snapshot(GenServer.server()) :: {:ok, map()}
  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot)

  @doc "同步拉取线协议格式的 `{WorldClock, WeatherFrame}` 元组（`identity: nil`，供 Scene 与 :pg 广播共用同一形状）。"
  @spec wire_snapshot(GenServer.server()) ::
          {:ok, {Session.WorldClock.t(), Session.WeatherFrame.t()}}
  def wire_snapshot(server \\ __MODULE__), do: GenServer.call(server, :wire_snapshot)

  @doc "空间前向只读天气采样（D5）：返回 `{:ok, sample}`（含内部 `relative_humidity`），一期忽略 `position`。"
  @spec sample_at(GenServer.server(), {number(), number(), number()}, integer() | nil) ::
          {:ok, map()}
  def sample_at(server \\ __MODULE__, position \\ {0.0, 0.0, 0.0}, t_us \\ nil) do
    GenServer.call(server, {:sample_at, position, t_us})
  end

  @doc "只读可观测快照（`AGENTS.md §3.2`）：返回内部段号、天气型、订阅者数量、气候指纹与覆写状态。"
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc """
  设置平滑 GM／事件覆写层（`source = 1`），立即向全部订阅者广播。
  `overrides` 为要覆写的语义字段子集（如 `%{precipitation_mm_per_h: 8.0, cloud_coverage: 0.95, wind_speed_mps: 18.0}`）。
  选项：`scope: :world`、`transition_s: 10`（正整数秒，或 0 表示 1 秒快速切换）。
  """
  @spec set_override(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_override(server \\ __MODULE__, overrides, opts \\ []) when is_map(overrides) do
    GenServer.call(server, {:set_override, overrides, opts})
  end

  @doc "平滑清除覆写层并归位自然气候（`source = 0`），立即广播。"
  @spec clear_override(GenServer.server(), keyword()) :: {:ok, map()}
  def clear_override(server \\ __MODULE__, opts \\ []) do
    GenServer.call(server, {:clear_override, opts})
  end

  @doc "将内部 `clock` 映射包装为线协议 `%Session.WorldClock{}`。"
  @spec world_clock_msg(Session.Identity.t() | nil, map()) :: Session.WorldClock.t()
  def world_clock_msg(identity, clock) do
    %Session.WorldClock{
      identity: identity,
      epoch_us: clock.epoch_us,
      game0_us: clock.game0_us,
      day_rate: clock.day_rate,
      offset_us: clock.offset_us
    }
  end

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
    with {:ok, raw_config} <- load_config(opts),
         {:ok, config} <- apply_test_overrides(raw_config, opts) do
      pg_scope = Keyword.get(opts, :pg_scope, @default_pg_scope)
      pg_group = Keyword.get(opts, :pg_group, @default_pg_group)
      now_us_fn = Keyword.get(opts, :now_us_fn, fn -> System.system_time(:microsecond) end)
      offset_us = Keyword.get(opts, :offset_us, 0)
      auto_tick = Keyword.get(opts, :auto_tick, true)
      {step_s, horizon_s} = Weather.frame_cadence(config.clock.weather_rate)

      clock_view = %{
        epoch_us: config.clock.epoch_us,
        game0_us: config.clock.game0_us,
        day_rate: config.clock.day_rate,
        offset_us: offset_us
      }

      now_us = now_us_fn.()
      {track, frame, sample, meta} = build_natural_frame(config, [], now_us, offset_us, horizon_s)

      state = %{
        config: config,
        track: track,
        pg_scope: pg_scope,
        pg_group: pg_group,
        now_us_fn: now_us_fn,
        offset_us: offset_us,
        step_s: step_s,
        horizon_s: horizon_s,
        auto_tick: auto_tick,
        clock: clock_view,
        frame: frame,
        current_sample: sample,
        current_meta: meta,
        override: nil,
        timer_ref: nil
      }

      subscribers = broadcast_update(state)

      Logger.info(
        "voxim_weather_started climate_profile=#{config.source.climate_profile} " <>
          "blake3=#{config.source.export_blake3} generator=#{config.generator_fingerprint} " <>
          "day_rate=#{config.clock.day_rate} weather_rate=#{config.clock.weather_rate} " <>
          "calendar_rate=#{config.clock.calendar_rate} offset_us=#{offset_us} " <>
          "step_s=#{step_s} horizon_s=#{horizon_s} subscribers=#{subscribers} " <>
          "segment=#{meta.segment_index} regime=#{meta.regime} month=#{sample.month}"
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

  def handle_call({:sample_at, _position, t_us}, _from, state) do
    t = t_us || state.now_us_fn.()

    sample =
      Weather.interpolate(
        state.frame.from,
        state.frame.to,
        state.frame.t0_us,
        state.frame.t1_us,
        t
      )

    {:reply, {:ok, sample}, state}
  end

  def handle_call(:status, _from, state) do
    subscribers = length(pg_members(state.pg_scope, state.pg_group))

    {:reply,
     %{
       source: state.frame.source,
       clock: state.clock,
       current_segment: state.current_meta,
       current_sample: state.current_sample,
       frame: state.frame,
       subscriber_count: subscribers,
       climate_blake3: state.config.source.export_blake3,
       climate_profile: state.config.source.climate_profile,
       generator_fingerprint: state.config.generator_fingerprint,
       reference_elevation_m: state.config.region.reference_elevation_m,
       override: state.override
     }, state}
  end

  def handle_call({:set_override, overrides, opts}, _from, state) do
    scope = Keyword.get(opts, :scope, :world)

    if scope != :world do
      {:reply, {:error, {:unsupported_scope, scope}}, state}
    else
      transition_s = max(Keyword.get(opts, :transition_s, 10), 1)
      now_us = state.now_us_fn.()

      current =
        Weather.interpolate(
          state.frame.from,
          state.frame.to,
          state.frame.t0_us,
          state.frame.t1_us,
          now_us
        )

      target = merge_override_sample(current, overrides)

      case validate_override_sample(target) do
        :ok ->
          t1_us = now_us + transition_s * 1_000_000
          frame = %{source: 1, t0_us: now_us, t1_us: t1_us, from: current, to: target}
          override = %{scope: scope, mode: :active, t0_us: now_us, t1_us: t1_us, target: target}

          state =
            %{state | frame: frame, current_sample: current, override: override}
            |> cancel_timer()
            |> schedule_tick(transition_s * 1_000)

          subscribers = broadcast_update(state)

          Logger.info(
            "voxim_weather_override_set scope=#{scope} transition_s=#{transition_s} " <>
              "subscribers=#{subscribers} keys=#{inspect(Map.keys(overrides))}"
          )

          {:reply, {:ok, frame}, state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  def handle_call({:clear_override, opts}, _from, state) do
    transition_s = max(Keyword.get(opts, :transition_s, 10), 1)
    now_us = state.now_us_fn.()

    current =
      Weather.interpolate(
        state.frame.from,
        state.frame.to,
        state.frame.t0_us,
        state.frame.t1_us,
        now_us
      )

    t1_us = now_us + transition_s * 1_000_000

    {track, target_natural, meta} =
      Weather.evaluate_at(state.config, state.track, t1_us + state.offset_us)

    frame = %{source: 0, t0_us: now_us, t1_us: t1_us, from: current, to: target_natural}

    override = %{
      scope: :world,
      mode: :clearing,
      t0_us: now_us,
      t1_us: t1_us,
      target: target_natural
    }

    state =
      %{
        state
        | track: track,
          frame: frame,
          current_sample: current,
          current_meta: meta,
          override: override
      }
      |> cancel_timer()
      |> schedule_tick(transition_s * 1_000)

    subscribers = broadcast_update(state)

    Logger.info(
      "voxim_weather_override_cleared transition_s=#{transition_s} subscribers=#{subscribers}"
    )

    {:reply, {:ok, frame}, state}
  end

  @impl true
  def handle_info(:weather_tick, state) do
    now_us = state.now_us_fn.()
    state = %{state | timer_ref: nil}

    case state.override do
      %{mode: :active, target: target} = ov ->
        # 覆写过渡完成后维持静态目标帧，直到显式 clear_override。
        t1_us = now_us + state.horizon_s * 1_000_000
        frame = %{source: 1, t0_us: now_us, t1_us: t1_us, from: target, to: target}
        state = %{state | frame: frame, current_sample: target, override: ov}
        broadcast_update(state)
        {:noreply, schedule_tick(state, state.step_s * 1_000)}

      _ ->
        # 正常自然演化（或清除覆写归位后恢复自然推帧）。
        prev_seg = state.current_meta.segment_index

        {track, frame, sample, meta} =
          build_natural_frame(state.config, state.track, now_us, state.offset_us, state.horizon_s)

        if meta.segment_index != prev_seg do
          Logger.info(
            "voxim_weather_segment index=#{meta.segment_index} regime=#{meta.regime} " <>
              "month=#{sample.month} air_c=#{Float.round(sample.air_temperature_c, 2)} " <>
              "precip_mm_h=#{Float.round(sample.precipitation_mm_per_h, 3)}"
          )
        end

        state = %{
          state
          | track: track,
            frame: frame,
            current_sample: sample,
            current_meta: meta,
            override: nil
        }

        broadcast_update(state)
        {:noreply, schedule_tick(state, state.step_s * 1_000)}
    end
  end

  # ---- 内部助手 ----

  defp load_config(opts) do
    case Keyword.fetch(opts, :config) do
      {:ok, cfg} ->
        Weather.validate_config(cfg)

      :error ->
        case Keyword.fetch(opts, :config_path) do
          {:ok, path} -> Weather.load_file(path)
          :error -> {:error, :missing_config_or_config_path}
        end
    end
  end

  defp apply_test_overrides(config, opts) do
    day_rate = Keyword.get(opts, :day_rate, config.clock.day_rate)
    weather_rate = Keyword.get(opts, :weather_rate, config.clock.weather_rate)
    calendar_rate = Keyword.get(opts, :calendar_rate, config.clock.calendar_rate)
    offset_us = Keyword.get(opts, :offset_us, 0)

    if day_rate != config.clock.day_rate or weather_rate != config.clock.weather_rate or
         calendar_rate != config.clock.calendar_rate or offset_us != 0 do
      Logger.warning(
        "voxim_weather_test_override offset_us=#{offset_us} day_rate=#{day_rate} " <>
          "weather_rate=#{weather_rate} calendar_rate=#{calendar_rate}"
      )
    end

    updated = %{
      config
      | clock: %{
          config.clock
          | day_rate: day_rate,
            weather_rate: weather_rate,
            calendar_rate: calendar_rate
        }
    }

    {:ok, updated}
  end

  defp build_natural_frame(config, track, now_us, offset_us, horizon_s) do
    t0_us = now_us
    t1_us = now_us + horizon_s * 1_000_000
    {track, from_sample, meta} = Weather.evaluate_at(config, track, t0_us + offset_us)
    {_track2, to_sample, _meta2} = Weather.evaluate_at(config, track, t1_us + offset_us)
    frame = %{source: 0, t0_us: t0_us, t1_us: t1_us, from: from_sample, to: to_sample}
    {track, frame, from_sample, meta}
  end

  defp wire_tuple(state) do
    {world_clock_msg(nil, state.clock), weather_frame_msg(nil, state.frame)}
  end

  defp broadcast_update(state) do
    members = pg_members(state.pg_scope, state.pg_group)
    {clock_msg, frame_msg} = wire_tuple(state)
    msg = {:weather_update, clock_msg, frame_msg}
    Enum.each(members, &send(&1, msg))
    length(members)
  end

  defp pg_members(pg_scope, pg_group) do
    :pg.get_members(pg_scope, pg_group)
  catch
    :exit, _ -> []
  end

  defp schedule_tick(%{auto_tick: false} = state, _ms), do: state

  defp schedule_tick(state, ms) do
    ref = Process.send_after(self(), :weather_tick, ms)
    %{state | timer_ref: ref}
  end

  defp cancel_timer(%{timer_ref: nil} = state), do: state

  defp cancel_timer(%{timer_ref: ref} = state) do
    Process.cancel_timer(ref)
    %{state | timer_ref: nil}
  end

  defp merge_override_sample(current, overrides) do
    allowed = Map.keys(current)

    Enum.reduce(overrides, current, fn {k, v}, acc ->
      if k in allowed, do: Map.put(acc, k, v), else: acc
    end)
  end

  defp validate_override_sample(sample) do
    wire = struct!(Session.WeatherSample, Weather.to_wire_sample(sample))
    dummy_id = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    frame = %Session.WeatherFrame{
      identity: dummy_id,
      source: 1,
      t0_us: 0,
      t1_us: 1,
      from: wire,
      to: wire
    }

    case Session.Codec.encode(frame) do
      {:ok, iodata} ->
        case Session.Codec.decode(IO.iodata_to_binary(iodata)) do
          {:ok, _} -> :ok
          {:error, _} -> {:error, {:invalid_override, :out_of_range}}
        end

      _ ->
        {:error, {:invalid_override, :encode_failed}}
    end
  end
end
