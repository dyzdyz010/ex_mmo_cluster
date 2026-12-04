defmodule WorldServer.Contracts do
  @moduledoc """
  全局系统功能（经济切片 E4b）：EVE 式多物料打包合约的枢纽编排器。

  职责：
  - 复用 `WorldServer.Market.fetch_hub/1` 与 `WorldServer.Economy.HubPolicy.authorize_and_quote/3`
    做唯一枢纽距离、同 Scene 与声望准入/费率裁决；
  - 编排 `create` / `accept` / `cancel` 与 `VoxelRegion.World.settle_trade` 的多物料原子扣料；
  - 所有交割与失败退料复用 `market_deliveries` 待领交付箱，支持离线承接与幂等领取。
  """

  require Logger

  alias DataService.{Contracts, Economy}
  alias WorldServer.Economy.HubPolicy
  alias WorldServer.Market, as: HubMarket

  @doc "查询指定枢纽对角色可见的合约视图，以及声望、有效费率、公会税与金库余额摘要。"
  @spec query(String.t(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def query(hub_id, cid, opts \\ []) when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    with {:ok, hub} <- HubMarket.fetch_hub(hub_id),
         {:ok, quote} <- HubPolicy.authorize_and_quote(hub, cid, opts) do
      contracts = Contracts.query_hub(hub_id, cid, opts)
      treasuries = HubPolicy.treasury_balances(quote)

      {:ok,
       %{
         hub_id: hub_id,
         reputation_score: quote.reputation_score,
         standing_tier: quote.standing_tier,
         standing_tier_code: quote.standing_tier_code,
         broker_fee_bps: quote.broker_fee_bps,
         sales_tax_bps: quote.sales_tax_bps,
         guild_tax_bps: quote.guild_tax_bps,
         hub_org_share_bps: quote.hub_org_share_bps,
         hub_org_balance: treasuries.hub_org_balance,
         guild_org_balance: treasuries.guild_org_balance,
         contracts: contracts
       }}
    end
  end

  @doc "执行一条合约动作（`create(1)` / `accept(2)` / `cancel(3)`）并返回结构化结果。"
  @spec execute(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(req, opts \\ []) when is_map(req) and is_list(opts) do
    hub_id = Map.get(req, :hub_id)
    cid = Map.get(req, :cid)
    action = Map.get(req, :action)
    request_id = Map.get(req, :request_id, 0)
    world_mod = Keyword.get(opts, :world_mod, VoxelRegion.World)

    with {:ok, hub} <- HubMarket.fetch_hub(hub_id),
         {:ok, quote} <- HubPolicy.authorize_and_quote(hub, cid, opts) do
      sid =
        Keyword.get(opts, :settlement_id) ||
          "contract:#{hub_id}:#{cid}:#{request_id}:#{System.unique_integer([:positive, :monotonic])}"

      result =
        case action do
          a when a in [:create, 1] ->
            handle_create(hub, req, cid, quote, sid, world_mod, opts)

          a when a in [:accept, 2] ->
            handle_accept(hub, req, cid, quote, sid, world_mod, opts)

          a when a in [:cancel, 3] ->
            handle_cancel(hub, req, cid)

          _ ->
            {:error, :invalid_contract_action}
        end

      log_contract_action(hub_id, cid, action, request_id, result)
      result
    end
  end

  defp handle_create(hub, req, cid, quote, sid, world_mod, opts) do
    create_input = %{
      hub_id: hub.hub_id,
      issuer_cid: cid,
      assignee_cid: Map.get(req, :assignee_cid, 0),
      offer_currency: Map.get(req, :offer_currency, 0),
      ask_currency: Map.get(req, :ask_currency, 0),
      offer_assets: Map.get(req, :offer_assets, []),
      ask_assets: Map.get(req, :ask_assets, []),
      ttl_hours: Map.get(req, :ttl_hours, 72)
    }

    with {:ok, spec} <- Contracts.validate_create_attrs(create_input),
         {:ok, broker_fee} <-
           Contracts.calc_broker_fee(spec.offer_currency, spec.ask_currency, quote.broker_fee_bps),
         needed = spec.offer_currency + broker_fee,
         true <-
           (needed == 0 or Economy.balance({:character, cid}) >= needed) ||
             {:error, :insufficient_funds},
         {:ok, world_seq, held?} <-
           maybe_hold_world_assets(
             hub.scene_id,
             cid,
             spec.offer_assets,
             sid,
             "contract_create",
             hub.hub_id,
             world_mod,
             opts
           ),
         {:ok, res} <-
           Contracts.create_contract(
             Map.merge(spec, %{
               broker_fee_bps: quote.broker_fee_bps,
               hub_org_id: quote.hub_org_id,
               org_fee_share_bps: quote.hub_org_share_bps,
               settlement_id: sid,
               assets_held_by_world: held?
             })
           ) do
      {:ok,
       %{
         contract_id: res.contract_id,
         balance: res.balance,
         world_seq: world_seq
       }}
    end
  end

  defp handle_accept(hub, req, cid, quote, sid, world_mod, opts) do
    contract_id = Map.get(req, :contract_id)

    with true <- (is_integer(contract_id) and contract_id > 0) || {:error, :invalid_contract},
         %{} = contract <- Contracts.get_contract(contract_id) || {:error, :contract_not_found},
         :ok <- precheck_accept(hub.hub_id, cid, contract),
         true <-
           (contract.ask_currency == 0 or
              Economy.balance({:character, cid}) >= contract.ask_currency) ||
             {:error, :insufficient_funds},
         {:ok, world_seq, held?} <-
           maybe_hold_world_assets(
             hub.scene_id,
             cid,
             contract.ask_assets,
             sid,
             "contract_accept",
             hub.hub_id,
             world_mod,
             opts
           ),
         {:ok, res} <-
           Contracts.accept_contract(%{
             hub_id: hub.hub_id,
             acceptor_cid: cid,
             contract_id: contract_id,
             sales_tax_bps: quote.sales_tax_bps,
             hub_org_id: quote.hub_org_id,
             org_fee_share_bps: quote.hub_org_share_bps,
             settlement_id: sid,
             held_ask_assets: if(held?, do: contract.ask_assets, else: [])
           }) do
      {:ok,
       %{
         contract_id: res.contract_id,
         balance: res.balance,
         world_seq: world_seq
       }}
    end
  end

  defp handle_cancel(hub, req, cid) do
    contract_id = Map.get(req, :contract_id)

    with true <- (is_integer(contract_id) and contract_id > 0) || {:error, :invalid_contract},
         {:ok, res} <- Contracts.cancel_contract(hub.hub_id, cid, contract_id) do
      {:ok, %{contract_id: res.contract_id, balance: res.balance, world_seq: 0}}
    end
  end

  defp precheck_accept(hub_id, cid, c) do
    now = DateTime.utc_now()

    cond do
      c.hub_id != hub_id -> {:error, :wrong_hub}
      c.status != "open" -> {:error, :contract_not_open}
      DateTime.compare(c.expires_at, now) != :gt -> {:error, :contract_expired}
      c.issuer_cid == cid -> {:error, :cannot_accept_own_contract}
      not is_nil(c.assignee_cid) and c.assignee_cid != cid -> {:error, :not_contract_assignee}
      true -> :ok
    end
  end

  defp maybe_hold_world_assets(_scene_id, _cid, [], _sid, _kind, _hub_id, _world_mod, _opts) do
    {:ok, 0, false}
  end

  defp maybe_hold_world_assets(scene_id, cid, assets, sid, kind, hub_id, world_mod, opts) do
    transfers =
      Enum.map(assets, fn %{kind: 1, id: id, amount: amount} ->
        %{from: cid, to: :system, asset: {:material, id, amount}}
      end)

    with {:ok, world_ref} <- resolve_world(scene_id, opts),
         {:ok, world_seq} <-
           call_world_settle(world_mod, world_ref, sid, transfers, %{kind: kind, hub_id: hub_id}) do
      {:ok, world_seq, true}
    end
  end

  defp call_world_settle(world_mod, world_ref, sid, transfers, meta) do
    try do
      world_mod.settle_trade(world_ref, sid, transfers, meta)
    catch
      :exit, reason -> {:error, {:world_exit, reason}}
    end
  end

  defp resolve_world(scene_id, opts) do
    case Keyword.get(opts, :world_ref) do
      nil ->
        case WorldServer.Movement.route(scene_id) do
          {:ok, %{world_ref: world_ref}} -> {:ok, world_ref}
          {:error, reason} -> {:error, reason}
        end

      world_ref ->
        {:ok, world_ref}
    end
  end

  defp log_contract_action(hub_id, cid, action, request_id, result) do
    case result do
      {:ok, res} ->
        Logger.info(
          "contract_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=ok contract_id=#{res.contract_id} balance=#{res.balance} world_seq=#{res.world_seq}"
        )

      {:error, reason} ->
        Logger.info(
          "contract_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=error reason=#{inspect(reason)}"
        )
    end
  end
end
