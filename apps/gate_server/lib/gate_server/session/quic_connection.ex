defmodule GateServer.Session.QuicConnection do
  @moduledoc "单个已接管的 QUIC 连接；唯一处理分帧、鉴权、身份路由与异步传输，不推进 Scene 时间。"
  use GenServer, restart: :temporary
  require Logger
  alias MmoContracts.{Session, Movement}
  alias GateServer.Session.Auth

  # 连接状态字段显式冻结为结构体，防止拼写错误在运行时静默写入隐式键。
  defstruct conn: nil,
            listener: nil,
            hello: nil,
            hello_seen: false,
            identity: nil,
            cid: nil,
            joined_ms: nil,
            end_reason: nil,
            route: nil,
            player: nil,
            pending_transfer: nil,
            transfer_prepared: 0,
            transfer_committed: 0,
            previous_scene_id: nil,
            transfer_pending_inputs: 0,
            transfer_last_us: 0,
            edit_worker: nil,
            edit_ref: nil,
            edit_pending: 0,
            edit_completed: 0,
            edit_queue_wait_us: 0,
            edit_worker_us: 0,
            bounds: nil,
            voxim_overlay: false,
            scene: SceneServer.Movement.Scene,
            auth: Auth,
            auth_monitor: nil,
            router: WorldServer.Movement,
            economy_wallet_reader: &DataService.Economy.wallet_state/1,
            economy_settler: &WorldServer.Economy.settle/1,
            market_mod: WorldServer.Market,
            contracts_mod: WorldServer.Contracts,
            spell_book_mod: DataService.CharacterSpells,
            world_mod: VoxelRegion.World,
            streams: %{},
            purposes: %{},
            max_datagram: 0,
            closing: false,
            stale_identity: 0,
            bytes_in: 0,
            bytes_out: 0,
            reliable: %{},
            reliable_bytes: 0,
            max_reliable_queue_bytes: 16_777_216,
            transfer_ready_timeout_ms: 30_000,
            shutdown_timer: nil,
            quicer_send: nil,
            quicer_shutdown: nil,
            busy: nil,
            queue_age_us: 0,
            reliable_completed: 0,
            pending_datagrams: nil,
            snapshot_keys: %{},
            snapshot_order: 0,
            datagram_busy: false,
            datagrams_replaced: 0,
            datagrams_sent: 0,
            snapshot_records_sent: 0,
            snapshot_datagrams_sent: 0,
            snapshot_bytes_sent: 0

  @type t :: %__MODULE__{}

  # 上行帧长度上限（信任边界首帧即拒，防止未鉴权或恶意大长度头无限攒缓冲导致 OOM）：
  # control 流最大合法帧远小于 128 KiB（单字段 UTF-8 上限 u16）；
  # voxel 流需容纳玩家运行时 VXPD 发布（VoxelRegion.Prefab.limits().bytes ≈ 15.3 MiB），留 2 倍余量至 32 MiB。
  @max_control_frame_bytes 131_072
  @max_voxel_frame_bytes 33_554_432
  # 单连接下行可靠队列字节硬上限（16 MiB）、Scene 移交等待 Ready 截止时间（30 s）与优雅关流兜底超时（5 s）：
  # 慢消费者或失联对端不得把下行队列或移交预留拖成无界内存泄漏，超限显式断连并释出目标 Scene 预留。
  @default_max_reliable_queue_bytes 16_777_216
  @default_transfer_ready_timeout_ms 30_000
  @force_shutdown_timeout_ms 5_000

  @doc "在 listener 转交连接 owner 之前创建邮箱。"
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    {:ok,
     %__MODULE__{
       conn: Keyword.fetch!(opts, :conn),
       listener: Keyword.fetch!(opts, :listener),
       hello: Keyword.fetch!(opts, :hello),
       edit_ref: make_ref(),
       bounds: Keyword.get(opts, :bounds),
       scene: Keyword.get(opts, :scene_module, SceneServer.Movement.Scene),
       auth: Keyword.get(opts, :auth_module, Auth),
       router: Keyword.get(opts, :route_module, WorldServer.Movement),
       economy_wallet_reader:
         Keyword.get(opts, :economy_wallet_reader, &DataService.Economy.wallet_state/1),
       economy_settler: Keyword.get(opts, :economy_settler, &WorldServer.Economy.settle/1),
       market_mod: Keyword.get(opts, :market_mod, WorldServer.Market),
       contracts_mod: Keyword.get(opts, :contracts_mod, WorldServer.Contracts),
       spell_book_mod: Keyword.get(opts, :spell_book_mod, DataService.CharacterSpells),
       world_mod: Keyword.get(opts, :world_mod, VoxelRegion.World),
       reliable: %{1 => :queue.new(), 2 => :queue.new()},
       reliable_bytes: 0,
       max_reliable_queue_bytes:
         Keyword.get(
           opts,
           :max_reliable_queue_bytes,
           Application.get_env(
             :gate_server,
             :max_reliable_queue_bytes,
             @default_max_reliable_queue_bytes
           )
         ),
       transfer_ready_timeout_ms:
         Keyword.get(
           opts,
           :transfer_ready_timeout_ms,
           Application.get_env(
             :gate_server,
             :transfer_ready_timeout_ms,
             @default_transfer_ready_timeout_ms
           )
         ),
       quicer_send: Keyword.get(opts, :quicer_send, &:quicer.async_send/3),
       quicer_shutdown: Keyword.get(opts, :quicer_shutdown, &:quicer.async_shutdown_connection/3),
       busy: MapSet.new(),
       pending_datagrams: :gb_trees.empty()
     }}
  end

  @impl true
  def format_status(status) do
    # OTP 异常报告不得打印携带 Join token 的原始收包或分帧缓冲。
    status
    |> Map.put(:message, :redacted)
    |> Map.put(:state, Map.take(status.state, [:identity, :closing]))
  end

  @impl true
  def handle_cast(:activate, state) do
    with {:ok, _} <- :quicer.async_accept_stream(state.conn, %{active: true}),
         :ok <- :quicer.async_handshake(state.conn) do
      {:noreply, state}
    else
      error ->
        Logger.warning("mmo_session_activate_failed error=#{inspect(error)}")
        {:stop, :normal, %{state | closing: true, end_reason: :transport_closed}}
    end
  end

  @impl true
  def handle_call(:stats, _from, state) do
    stats =
      Map.take(state, [
        :identity,
        :max_datagram,
        :stale_identity,
        :bytes_in,
        :bytes_out,
        :closing,
        :queue_age_us,
        :reliable_bytes,
        :max_reliable_queue_bytes,
        :reliable_completed,
        :datagrams_replaced,
        :datagrams_sent,
        :snapshot_records_sent,
        :snapshot_datagrams_sent,
        :snapshot_bytes_sent,
        :transfer_prepared,
        :transfer_committed,
        :transfer_pending_inputs,
        :transfer_last_us,
        :edit_pending,
        :edit_completed,
        :edit_queue_wait_us,
        :edit_worker_us
      ])

    pending =
      case state.pending_transfer do
        nil ->
          nil

        transfer ->
          transfer
          |> Map.take([
            :identity,
            :cut_tick,
            :processed_input_seq,
            :transaction_seq,
            :collision_revision,
            :input_batches
          ])
          |> Map.put(:pending_us, System.monotonic_time(:microsecond) - transfer.started_us)
      end

    stats = Map.put(stats, :pending_transfer, pending)

    stats =
      Map.put(
        stats,
        :reliable_queued,
        Enum.sum(Enum.map(state.reliable, fn {_, q} -> :queue.len(q) end))
      )

    {:reply, Map.put(stats, :quic, :quicer.getopt(state.conn, :statistics)), state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{auth_monitor: ref} = state)
      when is_reference(ref),
      do: {:stop, :normal, close(state, :auth_rejected, "auth_session_down")}

  def handle_info({:quic, :new_stream, _stream, _props}, %{closing: true} = state),
    do: {:noreply, state}

  def handle_info({:quic, :new_stream, stream, %{flags: flags}}, state) do
    if flags == 0 and map_size(state.streams) < 2 do
      with :ok <- :quicer.setopt(stream, :active, true),
           {:ok, _} <- :quicer.async_accept_stream(state.conn, %{active: true}) do
        {:noreply, put_in(state.streams[stream], %{purpose: nil, buffer: <<>>, started: false})}
      else
        error ->
          {:noreply, close(state, :transport_closed, "new_stream_error " <> inspect(error))}
      end
    else
      {:noreply, close(state, :protocol_violation, "unexpected_stream")}
    end
  end

  def handle_info({:quic, :dgram_state_changed, conn, props}, %{conn: conn} = state) do
    if props.dgram_send_enabled do
      send(self(), :flush_datagrams)
      {:noreply, %{state | max_datagram: props.dgram_max_len}}
    else
      {:noreply, close(state, :protocol_violation, "datagram_disabled")}
    end
  end

  def handle_info({:quic, bytes, conn, _flags}, %{conn: conn} = state) when is_binary(bytes) do
    state = %{state | bytes_in: state.bytes_in + byte_size(bytes)}

    cond do
      state.closing ->
        {:noreply, state}

      state.identity == nil ->
        {:noreply, close(state, :auth_rejected, "datagram_before_join")}

      true ->
        case Movement.Codec.decode(bytes) do
          {:ok, %Movement.InputBatch{} = message} ->
            {:noreply, forward_input(state, message)}

          _ ->
            {:noreply,
             close(state, :protocol_violation, "datagram_decode " <> frame_header(bytes))}
        end
    end
  end

  def handle_info({:quic, bytes, stream, _props}, state) when is_binary(bytes) do
    if state.closing do
      {:noreply, state}
    else
      case Map.fetch(state.streams, stream) do
        {:ok, entry} ->
          state = put_in(state.streams[stream].buffer, entry.buffer <> bytes)
          state = %{state | bytes_in: state.bytes_in + byte_size(bytes)}
          {:noreply, consume(state, stream)}

        :error ->
          {:noreply, close(state, :protocol_violation, "unknown_stream")}
      end
    end
  end

  # 会话 owner（World 会话表、Scene）按线上数值要求断开本连接。
  def handle_info({:mmo_close, identity, code}, %{identity: identity} = state),
    do: {:noreply, close(state, Session.Codec.end_reason_name(code), "requested_by_owner")}

  def handle_info(
        {:mmo_transfer_request, identity, player, target_scene_id},
        %{identity: identity, player: player, pending_transfer: nil, closing: false} = state
      ) do
    started = System.monotonic_time(:microsecond)

    # seal 与此前输入由同一个 Gate 发送，源处理完该输入前缀后才能交出 artifact；
    # 若本连接生效的 transfer_ready_timeout_ms 偏离默认 30 s（含 listener 级覆盖），随 artifact 直传给目标 Player，
    # 确保跨节点 InputSlots 绝对缓冲上限与本连接 Ready 截止时间严格对齐，同时保持默认路径 artifact 形态不变。
    with {:ok, artifact} <- SceneServer.Movement.Player.seal(player, identity),
         prepared_artifact =
           if(state.transfer_ready_timeout_ms != @default_transfer_ready_timeout_ms,
             do: Map.put(artifact, :transfer_ready_timeout_ms, state.transfer_ready_timeout_ms),
             else: artifact
           ),
         {:ok, fresh, route, target} <-
           WorldServer.Session.prepare_transfer(
             state.listener,
             identity,
             target_scene_id,
             prepared_artifact
           ) do
      ready_timer =
        Process.send_after(
          self(),
          {:transfer_ready_timeout, fresh},
          state.transfer_ready_timeout_ms
        )

      pending = %{
        identity: fresh,
        route: route,
        player: target,
        cid: artifact.id,
        transaction_seq: artifact.transaction_seq,
        collision_revision: artifact.simulation_revision,
        cut_tick: artifact.simulation_tick,
        processed_input_seq: artifact.slots.processed_input_seq,
        started_us: started,
        input_batches: 0,
        ready_timer: ready_timer
      }

      transfer_log(:transfer_prepare, identity, pending, started)
      state = %{state | pending_transfer: pending, transfer_prepared: state.transfer_prepared + 1}

      message = %Session.Transfer{
        identity: identity,
        next_identity: fresh,
        cut_tick: pending.cut_tick,
        processed_input_seq: pending.processed_input_seq,
        transaction_seq: pending.transaction_seq,
        collision_revision: pending.collision_revision,
        state: artifact.state,
        timeline_origin_us: Map.get(artifact, :timeline_origin_us, 0)
      }

      # Player 在 seal 回复前已把最后的倍率与 fence 发入本邮箱；排到其后，不能直接越过邮箱写流。
      send(self(), {:mmo_reliable, identity, 2, message})
      {:noreply, state}
    else
      {:error, reason} ->
        Logger.warning(
          "mmo_transfer_prepare_failed old_scene=#{identity.scene_id} target_scene=#{target_scene_id} reason=#{inspect(reason)}"
        )

        {:noreply, close(state, :scene_unavailable, "transfer_prepare_failed")}
    end
  end

  def handle_info({:mmo_transfer_request, _, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:mmo_reliable, identity, purpose, message},
        %{identity: identity, closing: false} = state
      )
      when identity != nil do
    {:noreply, send_message(state, purpose, message)}
  end

  # 编辑回执属于接纳它的连接；正常 Scene 移交不改变此引用，重连则创建新引用。
  # World 是施法成功状态和身体状态的唯一发送者；在此按邮箱顺序编码，0x83 与成功 0x68 不再绕行 Dispatch。
  def handle_info(
        {:mmo_spell_reply, ref, request, reply},
        %{edit_ref: ref, closing: false} = state
      ) do
    state =
      send_message(
        state,
        2,
        {:voxel_caster_state, Map.put(reply.caster, :request_id, request.request_id)}
      )

    state =
      if request.action == 1,
        do:
          send_message(
            state,
            2,
            GateServer.Voxel.ResultFrame.accepted(
              request,
              reply.seq,
              Atom.to_string(reply.outcome || :ok)
            )
          ),
        else: state

    {:noreply, state}
  end

  def handle_info({:mmo_spell_reply, _, _, _}, state), do: {:noreply, state}

  def handle_info({:mmo_voxel_bytes, ref, bytes}, %{edit_ref: ref, closing: false} = state),
    do: {:noreply, send_bytes(state, 2, bytes, 0)}

  def handle_info(
        {:mmo_voxel_bytes, identity, bytes},
        %{identity: identity, closing: false} = state
      ),
      do: {:noreply, send_bytes(state, 2, bytes, 0)}

  def handle_info({:mmo_voxel_bytes, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:mmo_edit_finished, ref, queue_us, elapsed_us},
        %{edit_ref: ref, closing: false} = state
      ) do
    {:noreply,
     %{
       state
       | edit_pending: state.edit_pending - 1,
         edit_completed: state.edit_completed + 1,
         edit_queue_wait_us: max(state.edit_queue_wait_us, queue_us),
         edit_worker_us: max(state.edit_worker_us, elapsed_us)
     }}
  end

  def handle_info({:mmo_edit_finished, _, _, _}, state), do: {:noreply, state}

  def handle_info({:quic, :send_shutdown_complete, stream, true}, %{closing: true} = state) do
    if state.purposes[1] == stream do
      state = cancel_shutdown_timer(state)
      do_transport_shutdown(state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(:force_shutdown, %{closing: true} = state) do
    do_transport_shutdown(state)
    {:noreply, %{state | shutdown_timer: nil}}
  end

  def handle_info(:force_shutdown, state), do: {:noreply, state}

  def handle_info({:quic, :send_complete, stream, false}, state) do
    purpose = state.streams[stream].purpose

    state = %{
      state
      | busy: MapSet.delete(state.busy, purpose),
        reliable_completed: state.reliable_completed + 1
    }

    {:noreply, flush_reliable(state, purpose)}
  end

  def handle_info({:quic, :send_complete, _stream, true}, %{closing: false} = state),
    do: {:noreply, close(state, :transport_closed, "send_canceled")}

  def handle_info(
        {:mmo_datagram, identity, message},
        %{identity: identity, closing: false} = state
      )
      when identity != nil do
    state = queue_datagram(state, message, System.monotonic_time(:microsecond))
    send(self(), :flush_datagrams)
    {:noreply, state}
  end

  def handle_info(
        :flush_datagrams,
        %{datagram_busy: false, closing: false, max_datagram: limit} = state
      )
      when limit > 0 do
    case :gb_trees.next(:gb_trees.iterator(state.pending_datagrams)) do
      :none ->
        {:noreply, state}

      {key, {message, queued_at}, iterator} ->
        bytes = datagram_bytes(message)

        if byte_size(bytes) <= state.max_datagram do
          state = delete_datagram(state, key)

          {state, bytes, queued_at, records} =
            pack_datagram(state, message, bytes, queued_at, iterator)

          case :quicer.async_send_dgram(state.conn, bytes) do
            {:ok, count} ->
              {:noreply,
               %{
                 state
                 | datagram_busy: true,
                   datagrams_sent: state.datagrams_sent + 1,
                   bytes_out: state.bytes_out + count,
                   snapshot_records_sent: state.snapshot_records_sent + records,
                   snapshot_datagrams_sent:
                     state.snapshot_datagrams_sent + if(records > 0, do: 1, else: 0),
                   snapshot_bytes_sent:
                     state.snapshot_bytes_sent + if(records > 0, do: count, else: 0),
                   queue_age_us:
                     max(state.queue_age_us, System.monotonic_time(:microsecond) - queued_at)
               }}

            {:error, :closed} ->
              {:noreply, %{state | closing: true}}

            error ->
              {:noreply, close(state, :transport_closed, "dgram_send_error " <> inspect(error))}
          end
        else
          {:noreply, close(state, :protocol_violation, "snapshot_exceeds_datagram_limit")}
        end
    end
  end

  def handle_info(:flush_datagrams, state), do: {:noreply, state}

  def handle_info({:quic, :dgram_send_state, conn, %{state: phase}}, %{conn: conn} = state)
      when phase == :dgram_send_sent do
    send(self(), :flush_datagrams)
    {:noreply, %{state | datagram_busy: false}}
  end

  # Terminal loss/cancel notifications can belong to an earlier, already-sent
  # datagram. They must never release a newer send's slot (quicer has no send ID).
  def handle_info(
        {:quic, :dgram_send_state, conn, %{state: :dgram_send_canceled}},
        %{conn: conn} = state
      ),
      do: {:noreply, close(state, :transport_closed, "datagram_canceled")}

  def handle_info({:quic, :closed, conn, _}, %{conn: conn} = state), do: {:stop, :normal, state}

  def handle_info({:quic, event, conn, _}, %{conn: conn} = state)
      when event in [:shutdown, :transport_shutdown],
      do: {:noreply, %{state | closing: true}}

  def handle_info({:quic, :peer_send_shutdown, _stream, _}, %{closing: false} = state),
    do: {:noreply, close(state, :transport_closed, "peer_send_shutdown")}

  def handle_info({:quic, event, _stream, _}, state)
      when event in [:peer_send_aborted, :peer_receive_aborted],
      do: {:noreply, close(state, :transport_closed, Atom.to_string(event))}

  # 移交已进入 :prepared 但对端超时未发 Ready：显式撤销目标 Scene 预留并断开连接，防止双 Player 与窗口长期悬空。
  def handle_info(
        {:transfer_ready_timeout, fresh},
        %{pending_transfer: %{identity: fresh} = pending, closing: false} = state
      ) do
    Logger.warning(
      "mmo_transfer_ready_timeout old_scene=#{state.identity.scene_id} new_scene=#{fresh.scene_id} cid=#{pending.cid} timeout_ms=#{state.transfer_ready_timeout_ms}"
    )

    state.scene.leave(pending.route.scene_ref, pending.identity)

    {:noreply,
     close(%{state | pending_transfer: nil}, :transport_closed, "transfer_ready_timeout")}
  end

  def handle_info({:transfer_ready_timeout, _fresh}, state), do: {:noreply, state}

  def handle_info({:quic, _, _, _}, state), do: {:noreply, state}
  def handle_info({:mmo_reliable, _, _, _}, state), do: {:noreply, state}
  def handle_info({:mmo_close, _, _}, state), do: {:noreply, state}
  def handle_info({:mmo_datagram, _, _}, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    if state.joined_ms,
      do:
        GateServer.Telemetry.session_end(
          state.cid,
          state.joined_ms,
          to_string(state.end_reason || inspect(reason))
        )

    if state.edit_worker, do: Process.exit(state.edit_worker, :kill)

    if state.pending_transfer do
      pending = state.pending_transfer
      if Map.get(pending, :ready_timer), do: Process.cancel_timer(pending.ready_timer)
      state.scene.leave(pending.route.scene_ref, pending.identity)
    end

    if state.shutdown_timer, do: Process.cancel_timer(state.shutdown_timer)
    if state.identity, do: state.scene.leave(state.route.scene_ref, state.identity)
    do_transport_shutdown(state)
  end

  defp queue_datagram(state, %Movement.OwnerAck{} = message, queued_at) do
    replaced = if :gb_trees.is_defined(:owner, state.pending_datagrams), do: 1, else: 0

    %{
      state
      | pending_datagrams: :gb_trees.enter(:owner, {message, queued_at}, state.pending_datagrams),
        datagrams_replaced: state.datagrams_replaced + replaced
    }
  end

  defp queue_datagram(state, %Movement.Snapshot{records: records} = message, queued_at) do
    Enum.reduce(records, state, fn record, acc ->
      # Replacing a payload must retain its waiting turn. Sorting by the new tick
      # and ID lets the low IDs jump ahead again on every 20 Hz producer update.
      {key, at, order, replaced} =
        case Map.fetch(acc.snapshot_keys, record.entity_id) do
          {:ok, key} ->
            {_, at} = :gb_trees.get(key, acc.pending_datagrams)
            {key, at, acc.snapshot_order, 1}

          :error ->
            {{acc.snapshot_order, record.entity_id}, queued_at, acc.snapshot_order + 1, 0}
        end

      value = {%{message | records: [record]}, at}

      %{
        acc
        | pending_datagrams: :gb_trees.enter(key, value, acc.pending_datagrams),
          snapshot_keys: Map.put(acc.snapshot_keys, record.entity_id, key),
          snapshot_order: order,
          datagrams_replaced: acc.datagrams_replaced + replaced
      }
    end)
  end

  defp delete_datagram(state, :owner) do
    %{state | pending_datagrams: :gb_trees.delete(:owner, state.pending_datagrams)}
  end

  defp delete_datagram(state, {_, entity_id} = key) do
    %{
      state
      | pending_datagrams: :gb_trees.delete(key, state.pending_datagrams),
        snapshot_keys: Map.delete(state.snapshot_keys, entity_id)
    }
  end

  defp pack_datagram(state, %Movement.OwnerAck{}, bytes, queued_at, _iterator),
    do: {state, bytes, queued_at, 0}

  defp pack_datagram(state, %Movement.Snapshot{} = message, bytes, queued_at, iterator) do
    case :gb_trees.next(iterator) do
      {key, {%Movement.Snapshot{identity: identity, server_tick: tick, records: [record]}, at},
       next}
      when identity == message.identity and tick == message.server_tick ->
        # Service order is FIFO; codec order applies only inside the bounded packet.
        candidate = %{message | records: Enum.sort_by([record | message.records], & &1.entity_id)}
        encoded = datagram_bytes(candidate)

        # 上限按 codec 完整 envelope 字节计算；放不下的记录仍留在原队列，不改时间或代际。
        if byte_size(encoded) <= state.max_datagram do
          pack_datagram(delete_datagram(state, key), candidate, encoded, min(queued_at, at), next)
        else
          {state, bytes, queued_at, length(message.records)}
        end

      _ ->
        {state, bytes, queued_at, length(message.records)}
    end
  end

  defp datagram_bytes(message) do
    {:ok, bytes} = Movement.Codec.encode(message)
    IO.iodata_to_binary(bytes)
  end

  defp consume(%{closing: true} = state, _stream), do: state

  defp consume(state, stream) do
    case state.streams[stream] do
      %{purpose: nil, buffer: <<purpose, tail::binary>>} ->
        if purpose in [1, 2] and not Map.has_key?(state.purposes, purpose) and
             (purpose == 1 or state.identity != nil) do
          state = put_in(state.streams[stream].purpose, purpose)
          state = put_in(state.streams[stream].buffer, tail)
          state = put_in(state.purposes[purpose], stream)
          consume(flush_reliable(state, purpose), stream)
        else
          close(state, :protocol_violation, "stream_purpose purpose=#{purpose}")
        end

      %{purpose: 1, buffer: <<length::32, _::binary>>} when length > @max_control_frame_bytes ->
        close(state, :protocol_violation, "frame_too_large purpose=1 length=#{length}")

      %{purpose: 2, buffer: <<length::32, _::binary>>} when length > @max_voxel_frame_bytes ->
        close(state, :protocol_violation, "frame_too_large purpose=2 length=#{length}")

      %{purpose: purpose, buffer: <<length::32, payload::binary-size(length), tail::binary>>}
      when purpose != nil ->
        state = put_in(state.streams[stream].buffer, tail)
        consume(frame(state, purpose, payload), stream)

      _ ->
        state
    end
  end

  defp frame(%{identity: identity} = state, 1, <<255, 1::16, 2, _::binary>> = bytes)
       when identity != nil do
    case Movement.Codec.decode(bytes) do
      {:ok, %Movement.InputBatch{} = message} -> forward_input(state, message)
      _ -> close(state, :protocol_violation, "input_decode " <> frame_header(bytes))
    end
  end

  defp frame(state, 1, bytes) do
    case Session.Codec.decode(bytes) do
      {:ok, message} -> control(state, message)
      _ -> close(state, :protocol_violation, "control_decode " <> frame_header(bytes))
    end
  end

  defp frame(%{identity: identity} = state, 2, bytes) when identity != nil do
    case MmoContracts.Voxel.Codec.decode(bytes) do
      {:ok, {:voxel_overlay_subscribe, _sub}} ->
        # Scene owns the single ordered world subscription, including reconnect
        # bootstrap. This admission never creates an independent Gate log sender.
        # 魔法增量 1：接纳时经编辑 worker 下发一次施法者状态（request_id 0）。
        # 传送信标：同时下发一次信标目录（request_id 0）。
        %{state | voxim_overlay: true}
        |> enqueue_edit(
          {:voxel_caster_state_request,
           %{request_id: 0, logical_scene_id: state.identity.scene_id}}
        )
        |> enqueue_edit(
          {:voxel_beacon_directory_request,
           %{request_id: 0, logical_scene_id: state.identity.scene_id}}
        )

      {:ok, {kind, request} = message}
      when kind in [:voxel_production_intent, :voxel_attachment_intent] and state.voxim_overlay ->
        # World 按当前权威角色位置校验建造距离、材料与占用；固定 probe 盒不限制正式建造。
        if edit_scene?(state, request.logical_scene_id),
          do: enqueue_edit(state, message),
          else: close(state, :unsupported_range, "edit_scene kind=#{kind}")

      {:ok, {kind, request} = message}
      when kind in [
             :voxel_tool_intent,
             :voxel_spell_intent,
             :voxel_beacon_travel,
             :voxel_prefab_publish_v1
           ] and
             state.voxim_overlay ->
        if edit_scene?(state, request.logical_scene_id),
          do: enqueue_edit(state, message),
          else: close(state, :unsupported_range, "edit_scene kind=#{kind}")

      {:ok, {kind, request} = message}
      when kind in [:voxel_prefab_place_v1, :voxel_prefab_remove_v1, :voxel_prefab_replace_v1] and
             state.voxim_overlay ->
        if edit_scene?(state, request.logical_scene_id) and
             VoxelRegion.EditBounds.prefab_within?(
               state.route.world_ref,
               kind,
               request,
               state.bounds
             ),
           do: enqueue_edit(state, message),
           else: close(state, :unsupported_range, "prefab_bounds kind=#{kind}")

      {:ok, {kind, request} = message}
      when kind in [:voxel_edit_intent, :voxel_batch_edit_intent] and state.voxim_overlay ->
        coords = GateServer.Session.Dispatch.voxim_edit_coords(message)

        if edit_scene?(state, request.logical_scene_id) and
             Enum.all?(coords, &VoxelRegion.EditBounds.within?(&1, state.bounds)) do
          enqueue_edit(state, message)
        else
          close(state, :unsupported_range, "edit_bounds kind=#{kind}")
        end

      _ ->
        close(state, :protocol_violation, "voxel_decode " <> frame_header(bytes))
    end
  end

  defp frame(state, purpose, bytes),
    do: close(state, :protocol_violation, "frame purpose=#{purpose} " <> frame_header(bytes))

  # 多区集群共用同一权威 World；control/voxel 流之间无顺序保证，编辑标签接纳当前、上一区与待提交移交目标三槽滑动窗口。
  defp edit_scene?(state, scene_id) do
    scene_id == state.identity.scene_id or scene_id == state.previous_scene_id or
      (state.pending_transfer != nil and scene_id == state.pending_transfer.identity.scene_id)
  end

  defp enqueue_edit(%{edit_worker: nil} = state, message) do
    gate = self()
    ref = state.edit_ref
    worker = spawn_link(fn -> edit_loop(gate, ref) end)
    enqueue_edit(%{state | edit_worker: worker}, message)
  end

  defp enqueue_edit(state, message) do
    queued_at = System.monotonic_time(:microsecond)
    {kind, request} = message

    Logger.info(
      "mmo_edit_ingress kind=#{kind} request_id=#{request.request_id} client_seq=#{Map.get(request, :client_intent_seq, 0)} node=#{node()} received_us=#{queued_at}"
    )

    ctx = %{
      status: :in_scene,
      voxim_overlay: true,
      world_ref: state.route.world_ref,
      player: state.player,
      scene: state.scene,
      scene_ref: state.route.scene_ref,
      economy_wallet_reader: state.economy_wallet_reader,
      economy_settler: state.economy_settler,
      market_mod: state.market_mod,
      contracts_mod: state.contracts_mod,
      spell_book_mod: state.spell_book_mod,
      world_mod: state.world_mod,
      identity: state.identity,
      cid: state.cid,
      received_us: queued_at,
      clock_node: node(),
      sink: GateServer.Session.Sink.quic(self(), state.edit_ref)
    }

    send(state.edit_worker, {message, ctx, queued_at})
    %{state | edit_pending: state.edit_pending + 1}
  end

  # 唯一 Gate 发送者与唯一 worker 接收者保证 FIFO；不创建第二条 World 写入路径。
  defp edit_loop(gate, ref) do
    receive do
      {{kind, request} = message, ctx, queued_at} ->
        started = System.monotonic_time(:microsecond)
        {:ok, _} = GateServer.Session.Dispatch.handle(message, ctx)
        elapsed = System.monotonic_time(:microsecond) - started

        Logger.info(
          "mmo_edit_completed kind=#{kind} request_id=#{request.request_id} scene_id=#{Map.get(request, :logical_scene_id, ctx.identity.scene_id)} queue_wait_us=#{started - queued_at} worker_us=#{elapsed}"
        )

        send(gate, {:mmo_edit_finished, ref, started - queued_at, elapsed})
        edit_loop(gate, ref)
    end
  end

  defp control(%{hello_seen: false} = state, %Session.Hello{} = hello) do
    if hello == state.hello do
      send_message(%{state | hello_seen: true}, 1, hello)
    else
      close(state, :identity_mismatch, "hello")
    end
  end

  defp control(%{hello_seen: true, identity: nil} = state, %Session.Join{} = join) do
    with {:ok, character, auth_monitor} <- state.auth.join(join, state.hello) do
      case state.router.route(join.scene_id) do
        {:ok, route} ->
          {identity, result} =
            WorldServer.Session.claim(
              state.listener,
              state.scene,
              Map.put(route, :scene_id, join.scene_id),
              character
            )

          state = %{
            state
            | identity: identity,
              auth_monitor: auth_monitor,
              cid: join.cid,
              route: route
          }

          case result do
            {:ok, player} ->
              GateServer.Telemetry.session_start(join.cid)
              state = %{state | player: player, joined_ms: System.monotonic_time(:millisecond)}

              if state.spell_book_mod != nil,
                do: enqueue_edit(state, {:spell_book_sync, %{request_id: 0}}),
                else: state

            {:error, :closed} ->
              state

            {:error, :stale_owner} ->
              close(state, :duplicate_character, "claim_superseded")

            {:error, reason} ->
              Logger.warning(
                "mmo_join_claim_failed cid=#{join.cid} scene_id=#{join.scene_id} reason=#{inspect(reason)}"
              )

              close(state, :scene_unavailable, "claim_failed")
          end

        _ ->
          close(state, :scene_unavailable, "route scene_id=#{join.scene_id}")
      end
    else
      _ -> close(state, :auth_rejected, "join")
    end
  end

  defp control(%{pending_transfer: pending} = state, %Session.Ready{} = ready)
       when pending != nil do
    if ready.identity == pending.identity and
         ready.baseline_transaction_seq == pending.transaction_seq and
         ready.collision_revision == pending.collision_revision do
      case WorldServer.Session.commit_transfer(
             state.listener,
             state.identity,
             pending.identity,
             pending.cid
           ) do
        :ok ->
          if Map.get(pending, :ready_timer), do: Process.cancel_timer(pending.ready_timer)
          now = System.monotonic_time(:microsecond)
          transfer_log(:transfer_commit, state.identity, pending, now)

          %{
            state
            | identity: pending.identity,
              route: pending.route,
              player: pending.player,
              previous_scene_id: state.identity.scene_id,
              pending_transfer: nil,
              transfer_committed: state.transfer_committed + 1,
              transfer_last_us: now - pending.started_us,
              pending_datagrams: :gb_trees.empty(),
              snapshot_keys: %{},
              snapshot_order: 0
          }

        {:error, reason} ->
          Logger.warning(
            "mmo_transfer_commit_failed old_scene=#{state.identity.scene_id} target_scene=#{pending.identity.scene_id} reason=#{inspect(reason)}"
          )

          close(state, :scene_unavailable, "transfer_commit_failed")
      end
    else
      close(state, :protocol_violation, "transfer_ready_mismatch")
    end
  end

  defp control(%{transfer_committed: count} = state, %Session.Ready{}) when count > 0,
    do: close(state, :protocol_violation, "ready_after_transfer")

  defp control(%{identity: identity} = state, %Session.Ready{identity: identity} = ready)
       when identity != nil do
    SceneServer.Movement.Player.ready(
      state.player,
      identity,
      ready.baseline_transaction_seq,
      ready.collision_revision
    )

    state
  end

  defp control(%{identity: identity} = state, %Session.TimeProbe{} = probe)
       when identity != nil do
    SceneServer.Movement.Player.time_probe(state.player, identity, probe)
    state
  end

  defp control(%{identity: identity} = state, %Session.Say{} = request)
       when identity != nil do
    reason =
      cond do
        request.identity != identity -> "invalid_session"
        state.pending_transfer != nil -> "transfer_in_progress"
        true -> nil
      end

    if reason do
      send_message(state, 1, %Session.SayResult{
        identity: identity,
        request_id: request.request_id,
        conversation_id: 0,
        turn: 0,
        reason: reason
      })
    else
      enqueue_edit(state, {:say, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.WalletQuery{} = request)
       when identity != nil do
    cond do
      request.identity != identity ->
        %{state | stale_identity: state.stale_identity + 1}

      state.pending_transfer != nil ->
        state

      true ->
        enqueue_edit(state, {:wallet_query, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.TradeAction{} = request)
       when identity != nil do
    reason =
      cond do
        request.identity != identity -> "invalid_session"
        state.pending_transfer != nil -> "transfer_in_progress"
        true -> nil
      end

    if reason do
      send_message(state, 1, %Session.TradeResult{
        identity: identity,
        request_id: request.request_id,
        trade_id: request.trade_id,
        status: 1,
        reason: reason,
        world_seq: 0
      })
    else
      enqueue_edit(state, {:trade_action, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.MarketQuery{} = request)
       when identity != nil do
    cond do
      request.identity != identity ->
        %{state | stale_identity: state.stale_identity + 1}

      state.pending_transfer != nil ->
        state

      true ->
        enqueue_edit(state, {:market_query, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.MarketAction{} = request)
       when identity != nil do
    reason =
      cond do
        request.identity != identity -> "invalid_session"
        state.pending_transfer != nil -> "transfer_in_progress"
        true -> nil
      end

    if reason do
      send_message(state, 1, %Session.MarketResult{
        identity: identity,
        request_id: request.request_id,
        status: 1,
        reason: reason,
        order_id: 0,
        filled_qty: 0,
        balance: 0,
        world_seq: 0
      })
    else
      enqueue_edit(state, {:market_action, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.ContractQuery{} = request)
       when identity != nil do
    cond do
      request.identity != identity ->
        %{state | stale_identity: state.stale_identity + 1}

      state.pending_transfer != nil ->
        state

      true ->
        enqueue_edit(state, {:contract_query, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.ContractAction{} = request)
       when identity != nil do
    reason =
      cond do
        request.identity != identity -> "invalid_session"
        state.pending_transfer != nil -> "transfer_in_progress"
        true -> nil
      end

    if reason do
      send_message(state, 1, %Session.ContractResult{
        identity: identity,
        request_id: request.request_id,
        status: 1,
        reason: reason,
        contract_id: 0,
        balance: 0,
        world_seq: 0
      })
    else
      enqueue_edit(state, {:contract_action, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.SpellBookAction{} = request)
       when identity != nil do
    reason =
      cond do
        request.identity != identity -> "invalid_session"
        state.pending_transfer != nil -> "transfer_in_progress"
        true -> nil
      end

    if reason do
      send_message(state, 1, %Session.SpellBookResult{
        identity: identity,
        request_id: request.request_id,
        action: request.action,
        status: 1,
        reason: reason,
        spell_id: request.spell_id,
        updated_at_ms: 0
      })
    else
      enqueue_edit(state, {:spell_book_action, request})
    end
  end

  defp control(%{identity: identity} = state, %Session.SessionEnd{identity: identity, reason: 1})
       when identity != nil,
       do: close(state, :client_leave, "client_leave")

  # 只记消息类型：Join 等消息带凭据，不能整体写进日志。
  defp control(state, %module{}),
    do: close(state, :protocol_violation, "unexpected_control kind=#{inspect(module)}")

  defp forward_input(
         %{pending_transfer: pending} = state,
         %Movement.InputBatch{identity: identity} = batch
       )
       when pending != nil do
    if identity == state.identity or identity == pending.identity do
      SceneServer.Movement.Player.input(pending.player, pending.identity, %{
        batch
        | identity: pending.identity
      })

      %{
        state
        | pending_transfer: %{pending | input_batches: pending.input_batches + 1},
          transfer_pending_inputs: state.transfer_pending_inputs + 1
      }
    else
      %{state | stale_identity: state.stale_identity + 1}
    end
  end

  defp forward_input(state, %Movement.InputBatch{identity: identity} = batch) do
    if identity == state.identity do
      SceneServer.Movement.Player.input(state.player, identity, batch)
      state
    else
      %{state | stale_identity: state.stale_identity + 1}
    end
  end

  defp transfer_log(event, old, pending, now) do
    Logger.info(
      "mmo_#{event} old_scene=#{old.scene_id} new_scene=#{pending.identity.scene_id} " <>
        "old_epoch=#{old.session_epoch} new_epoch=#{pending.identity.session_epoch} " <>
        "cut_tick=#{pending.cut_tick} cut_seq=#{pending.processed_input_seq} " <>
        "transaction_seq=#{pending.transaction_seq} collision_revision=#{pending.collision_revision} " <>
        "monotonic_us=#{now} pending_us=#{now - pending.started_us} pending_inputs=#{pending.input_batches}"
    )
  end

  defp send_message(state, purpose, message) do
    {:ok, bytes} =
      case {purpose, message} do
        {1, _} -> Session.Codec.encode(message)
        {2, %Session.Transfer{}} -> Session.Codec.encode(message)
        {2, %MmoContracts.Movement.SpeedScale{}} -> MmoContracts.Movement.Codec.encode(message)
        {2, %MmoContracts.Movement.Impulse{}} -> MmoContracts.Movement.Codec.encode(message)
        {2, %{__struct__: _}} -> MmoContracts.Voxel.Codec.encode_m1(message)
        {2, _} -> MmoContracts.Voxel.Codec.encode(message)
      end

    send_bytes(state, purpose, IO.iodata_to_binary(bytes), 0)
  end

  defp send_bytes(state, purpose, bytes, flags) do
    incoming = byte_size(bytes)

    # 字节配额只约束因慢对端或未开流而积压的等待队列；空闲已开流上的单条合法大帧直接提交，不误杀首次 bootstrap/窗口下发。
    would_queue? =
      not Map.has_key?(state.purposes, purpose) or MapSet.member?(state.busy, purpose) or
        not :queue.is_empty(state.reliable[purpose])

    if not state.closing and would_queue? and
         state.reliable_bytes + incoming > state.max_reliable_queue_bytes do
      detail =
        "reliable_queue_overflow purpose=#{purpose} queued_bytes=#{state.reliable_bytes} " <>
          "incoming_bytes=#{incoming} limit_bytes=#{state.max_reliable_queue_bytes}"

      Logger.warning("mmo_reliable_queue_overflow " <> detail)

      drained = %{
        state
        | reliable: %{1 => :queue.new(), 2 => :queue.new()},
          reliable_bytes: 0
      }

      close(drained, :transport_closed, detail)
    else
      enqueue_reliable(state, purpose, bytes, flags)
    end
  end

  defp enqueue_reliable(state, purpose, bytes, flags) do
    queue =
      :queue.in({bytes, flags, System.monotonic_time(:microsecond)}, state.reliable[purpose])

    state = %{
      put_in(state.reliable[purpose], queue)
      | reliable_bytes: state.reliable_bytes + byte_size(bytes)
    }

    flush_reliable(state, purpose)
  end

  defp flush_reliable(state, purpose) do
    if Map.has_key?(state.purposes, purpose) and not MapSet.member?(state.busy, purpose) do
      case :queue.out(state.reliable[purpose]) do
        {:empty, _} ->
          state

        {{:value, {bytes, flags, queued_at}}, queue} ->
          state = %{
            put_in(state.reliable[purpose], queue)
            | reliable_bytes: max(state.reliable_bytes - byte_size(bytes), 0)
          }

          submit_reliable(state, purpose, bytes, flags, queued_at)
      end
    else
      state
    end
  end

  defp submit_reliable(state, purpose, bytes, flags, queued_at) do
    stream = Map.fetch!(state.purposes, purpose)
    prefix = if state.streams[stream].started, do: <<>>, else: <<purpose>>

    # 0x1000 只请求完成事件；调用仍是 async_send，不等待接收者释放流控额度。
    send_fn = state.quicer_send || (&:quicer.async_send/3)

    case send_fn.(
           stream,
           [prefix, <<byte_size(bytes)::32>>, bytes],
           Bitwise.bor(flags, 0x1000)
         ) do
      {:ok, count} ->
        state = put_in(state.streams[stream].started, true)

        %{
          state
          | bytes_out: state.bytes_out + count,
            busy: MapSet.put(state.busy, purpose),
            queue_age_us: max(state.queue_age_us, System.monotonic_time(:microsecond) - queued_at)
        }

      {:error, :closed} ->
        # 对端在收到异常帧后可能已关闭流，此时前一条 SEND_COMPLETE 仍排在本邮箱里。
        if state.closing, do: do_transport_shutdown(state)
        %{state | closing: true}

      error ->
        if state.closing do
          do_transport_shutdown(state)
          state
        else
          close(state, :transport_closed, "stream_send_error " <> inspect(error))
        end
    end
  end

  # 唯一的断连出口：原因名取自 `MmoContracts.Session.Codec.end_reasons/0`，每次断连打一行 `mmo_session_closed`，
  # 联调时能从服务端日志直接看到客户端为什么被断开。`detail` 只放类型、长度等诊断字段，不放载荷与凭据。
  defp close(%{closing: true} = state, _reason, _detail), do: state

  defp close(state, reason, detail) do
    code = Session.Codec.end_reason(reason)
    level = if reason in [:client_leave, :transport_closed], do: :info, else: :warning

    Logger.log(
      level,
      "mmo_session_closed reason=#{reason} code=#{code} cid=#{inspect(state.cid)} identity=#{inspect(state.identity)} detail=#{detail}"
    )

    shutdown(%{state | end_reason: reason}, code)
  end

  defp shutdown(%{identity: nil} = state, code) do
    case :quicer.async_shutdown_connection(state.conn, 0, Session.Codec.pre_auth_close(code)) do
      :ok ->
        :ok

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.warning("mmo_pre_auth_shutdown_failed reason=#{inspect(reason)}")
    end

    %{state | closing: true}
  end

  defp shutdown(state, code) do
    {:ok, bytes} =
      Session.Codec.encode(%Session.SessionEnd{identity: state.identity, reason: code})

    # 仅在控制流完全不存在或本次 async_send 立即失败时硬关连接；
    # 若控制流存在（无论空闲或正在发送一条普通在途帧），让 SessionEnd+FIN 进入优雅路径并挂 5 s 有界兜底定时器，
    # 避免把正常在途帧之后排队的 SessionEnd 原因硬掐断，同时确保真死连接在 5 s 内必关。
    control_missing? = not Map.has_key?(state.purposes, 1)
    closing_state = %{state | closing: true}
    closing_state = enqueue_reliable(closing_state, 1, IO.iodata_to_binary(bytes), 4)

    send_failed? =
      not MapSet.member?(closing_state.busy, 1) and :queue.is_empty(closing_state.reliable[1])

    if control_missing? or send_failed? do
      do_transport_shutdown(closing_state)
      closing_state
    else
      timer = Process.send_after(self(), :force_shutdown, @force_shutdown_timeout_ms)
      %{cancel_shutdown_timer(closing_state) | shutdown_timer: timer}
    end
  end

  defp do_transport_shutdown(%{conn: conn, quicer_shutdown: shutdown_fn})
       when is_function(shutdown_fn, 3) do
    if is_reference(conn) or shutdown_fn != (&:quicer.async_shutdown_connection/3) do
      _ = shutdown_fn.(conn, 0, 0)
    end

    :ok
  end

  defp do_transport_shutdown(%{conn: conn}) when is_reference(conn) do
    _ = :quicer.async_shutdown_connection(conn, 0, 0)
    :ok
  end

  defp do_transport_shutdown(_state), do: :ok

  defp cancel_shutdown_timer(%{shutdown_timer: nil} = state), do: state

  defp cancel_shutdown_timer(%{shutdown_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | shutdown_timer: nil}
  end

  # 网络帧头的诊断描述（版本 255/1 之后的 domain 与 kind，以及总长度），不含载荷。
  defp frame_header(<<255, 1::16, domain, kind, _::binary>> = bytes),
    do: "domain=#{domain} kind=#{kind} bytes=#{byte_size(bytes)}"

  defp frame_header(bytes), do: "bytes=#{byte_size(bytes)}"
end
