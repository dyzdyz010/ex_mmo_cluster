defmodule WorldServer.Economy.Reconciler do
  @moduledoc """
  全局系统功能：跨 World 经济结算的超时自愈恢复器（自维护不变量）。

  进程启动时与周期性扫描 PostgreSQL 中已过 `expires_at` 的 `reserved` 结算单：
  1. 向对应 `VoxelRegion.World` 发送幂等 `cancel_trade_receipt(settlement_id)`；
  2. 若 World 返回 `{:already_committed, world_seq}` → 补跑 `DataService.Economy.commit_settlement/2`（放款净额 + 记税）；
  3. 若 World 返回 `:cancelled`（墓碑已持久化）→ 补跑 `DataService.Economy.abort_settlement/2`（Escrow 全额退回买方）；
  4. 若 World 暂时不可达 → 保留 `reserved`，留待下个周期继续恢复，确保任意单点崩溃零裂脑。
  """

  use GenServer
  require Logger

  @default_interval_ms 5_000
  @default_batch_limit 100

  @doc "启动周期恢复器进程。"
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  同步执行一轮超时结算扫描与裁决（供周期循环、测试与运维 CLI 直接调用）。

  返回 `%{committed: n, aborted: m, deferred: k}`。
  """
  @spec reconcile_once(keyword()) :: %{
          committed: non_neg_integer(),
          aborted: non_neg_integer(),
          deferred: non_neg_integer()
        }
  def reconcile_once(opts \\ []) when is_list(opts) do
    ledger_mod = Keyword.get(opts, :ledger_mod, DataService.Economy)
    world_mod = Keyword.get(opts, :world_mod, VoxelRegion.World)
    world_resolver = Keyword.get(opts, :world_resolver, &default_world_resolver/1)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    limit = Keyword.get(opts, :limit, @default_batch_limit)

    settlements = ledger_mod.expired_reserved_settlements(now, limit)

    Enum.reduce(settlements, %{committed: 0, aborted: 0, deferred: 0}, fn settlement, acc ->
      case reconcile_one(settlement, world_resolver, world_mod, ledger_mod) do
        :committed -> %{acc | committed: acc.committed + 1}
        :aborted -> %{acc | aborted: acc.aborted + 1}
        :deferred -> %{acc | deferred: acc.deferred + 1}
      end
    end)
  end

  @impl true
  def init(opts) do
    interval_ms =
      Keyword.get(
        opts,
        :interval_ms,
        Application.get_env(:world_server, :economy_reconcile_interval_ms, @default_interval_ms)
      )

    state = %{
      interval_ms: interval_ms,
      ledger_mod: Keyword.get(opts, :ledger_mod, DataService.Economy),
      world_mod: Keyword.get(opts, :world_mod, VoxelRegion.World),
      world_resolver: Keyword.get(opts, :world_resolver, &default_world_resolver/1)
    }

    if is_integer(interval_ms) and interval_ms > 0 do
      send(self(), :sweep)
    end

    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    if repo_running?(state.ledger_mod) do
      reconcile_once(
        ledger_mod: state.ledger_mod,
        world_mod: state.world_mod,
        world_resolver: state.world_resolver
      )
    end

    Process.send_after(self(), :sweep, state.interval_ms)
    {:noreply, state}
  end

  defp reconcile_one(settlement, world_resolver, world_mod, ledger_mod) do
    with {:ok, world_ref} <- world_resolver.(settlement.scene_id) do
      outcome =
        try do
          world_mod.cancel_trade_receipt(world_ref, settlement.settlement_id)
        catch
          :exit, reason -> {:world_unavailable, reason}
        end

      case outcome do
        {:already_committed, world_seq} ->
          case ledger_mod.commit_settlement(settlement.settlement_id, world_seq) do
            {:ok, _} ->
              Logger.info(
                "economy_settlement settlement_id=#{settlement.settlement_id} kind=#{settlement.kind} stage=reconciled world_seq=#{world_seq} reason=committed"
              )

              :committed

            {:error, reason} ->
              Logger.warning(
                "economy_settlement settlement_id=#{settlement.settlement_id} kind=#{settlement.kind} stage=reconcile_commit_failed reason=#{inspect(reason)}"
              )

              :deferred
          end

        :cancelled ->
          case ledger_mod.abort_settlement(settlement.settlement_id, :timeout_reconciled) do
            {:ok, _} ->
              Logger.info(
                "economy_settlement settlement_id=#{settlement.settlement_id} kind=#{settlement.kind} stage=reconciled world_seq=nil reason=aborted"
              )

              :aborted

            {:error, reason} ->
              Logger.warning(
                "economy_settlement settlement_id=#{settlement.settlement_id} kind=#{settlement.kind} stage=reconcile_abort_failed reason=#{inspect(reason)}"
              )

              :deferred
          end

        other ->
          Logger.warning(
            "economy_settlement settlement_id=#{settlement.settlement_id} kind=#{settlement.kind} stage=reconcile_deferred reason=#{inspect(other)}"
          )

          :deferred
      end
    else
      {:error, reason} ->
        Logger.warning(
          "economy_settlement settlement_id=#{settlement.settlement_id} kind=#{settlement.kind} stage=reconcile_route_unavailable reason=#{inspect(reason)}"
        )

        :deferred
    end
  end

  defp default_world_resolver(scene_id) do
    routes = Application.get_env(:world_server, :movement_routes)

    case routes do
      %{^scene_id => %{world_ref: world_ref}} ->
        {:ok, world_ref}

      _ ->
        case GenServer.whereis(VoxelRegion.World) do
          nil -> {:error, :world_unavailable}
          pid -> {:ok, pid}
        end
    end
  end

  defp repo_running?(DataService.Economy), do: Process.whereis(DataService.Repo) != nil
  defp repo_running?(_custom_ledger), do: true
end
