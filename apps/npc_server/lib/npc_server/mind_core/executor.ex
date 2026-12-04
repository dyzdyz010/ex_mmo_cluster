defmodule NpcServer.MindCore.Executor do
  @moduledoc """
  四层心智（MindCore）L1 纯函数可恢复树执行器（P-5 / P1-7 / P2-4）。

  使用显式延续栈（continuation stack）逐步求值经验树（`do_in_order`、`try_in_order`、`repeat` 1..20、
  `wait_seconds`、`do_listed`、原子步骤含 `as` 结果捕获）、直接原子、一次性 `:command` 与 `sleep_until`：
  - 将 `%{"$param" => name}` 替换为帧绑定值，将 `%{"$result" => ref, "path" => path}` 替换为已捕获的上游结果，
    并统一通过 `NpcServer.Abilities.command/4` 译码为规范 Body 命令；
  - 修 P1-7：`sleep_tick/2` 每次滴答均将 `step_done` 置为 `true`，使高档位计划项可在任意滴答抢占睡眠；
  - 修 P2-4：`go_idle/2` 严格校验 `exec.frame_id == target_frame_id`，迟到的旧帧 `GoIdle` 恒为空操作，绝不误杀新帧；
  - 支持 `suspend/1` 与 `resume/1` 完整保留延续栈与中间 `$result` 状态。
  """

  alias NpcServer.Abilities
  alias NpcServer.MindCore.{Formats, Store}

  @max_repeat 20

  @type status :: :running | :suspended | :completed | :failed | :interrupted

  @type t :: %__MODULE__{
          frame_id: String.t(),
          node_id: String.t(),
          way: String.t() | nil,
          profile: map(),
          params: map(),
          sleep_until: Store.game_time() | nil,
          stack: [term()],
          results: %{optional(String.t()) => term()},
          last_result: term(),
          inflight: map() | {:wait, number()} | nil,
          step: non_neg_integer(),
          cmd_seq: pos_integer(),
          step_done: boolean(),
          status: status(),
          reason: term()
        }

  defstruct [
    :frame_id,
    :node_id,
    :way,
    :profile,
    :params,
    :sleep_until,
    stack: [],
    results: %{},
    last_result: nil,
    inflight: nil,
    step: 0,
    cmd_seq: 1,
    step_done: false,
    status: :running,
    reason: nil
  ]

  @type step_result ::
          {:command, map(), t()}
          | {:wait, number(), t()}
          | {:sleep_tick, t()}
          | {:done, :completed | :failed | :interrupted, term(), t()}

  @doc """
  基于帧与可执行程序构造新的 L1 执行器状态。

  `program` 支持：
  - `{:experience, steps_map}` 或直接传入 `steps_map`；
  - `{:atom, atom_name}`（直接原子方式）；
  - `{:command, calls_list}`（一次性指令）；
  - `{:sleep_until, game_time}`（睡眠节点）。
  """
  @spec start(map(), term(), keyword()) :: t()
  def start(frame, program, opts \\ []) when is_map(frame) do
    profile = Keyword.get(opts, :profile, %{})
    cmd_seq = Keyword.get(opts, :cmd_seq, 1)
    flat_params = flatten_bound(Map.get(frame, :bound, %{}))

    base = %__MODULE__{
      frame_id: frame.id,
      node_id: frame.node,
      way: Map.get(frame, :way),
      profile: profile,
      params: flat_params,
      cmd_seq: cmd_seq
    }

    case program do
      {:sleep_until, target_time} ->
        %{base | sleep_until: Store.normalize_time(target_time), stack: []}

      {:command, calls} when is_list(calls) ->
        %{base | stack: [{:do_in_order, Enum.map(calls, &jsonize/1)}]}

      {:atom, atom_name} when is_binary(atom_name) ->
        args = build_direct_atom_args(atom_name, flat_params, profile)
        %{base | stack: [{:node, %{"atom" => atom_name, "args" => args}}]}

      {:experience, steps} when is_map(steps) ->
        %{base | stack: [{:node, jsonize(steps)}]}

      steps when is_map(steps) ->
        %{base | stack: [{:node, jsonize(steps)}]}
    end
  end

  @doc """
  推进执行器以产出下一条规范 Body 命令、等待指令、睡眠滴答或终态结果。
  """
  @spec next_command(t(), map() | nil) :: step_result()
  def next_command(exec, now \\ nil)

  def next_command(%__MODULE__{status: status, reason: reason} = exec, _now)
      when status in [:completed, :failed, :interrupted] do
    {:done, status, reason, exec}
  end

  def next_command(%__MODULE__{sleep_until: target} = exec, now) when target != nil do
    if now != nil do
      sleep_tick(exec, now)
    else
      {:sleep_tick, %{exec | step_done: true}}
    end
  end

  def next_command(%__MODULE__{} = exec, _now) do
    step_stack(exec)
  end

  @doc """
  提交当前在途命令或等待的权威结局，推进延续栈并返回 `{:continue, new_exec}` 或终态 `{:done, ...}`。

  成功且步骤带 `"as"` 时，将 `outcome.data` 规范化为 JSON 形态存入 `results[as]` 供后续 `$result` 引用；
  失败时沿延续栈回退至最近的 `try_in_order` 备选分支，否则以 `:failed` 结束。
  """
  @spec apply_outcome(t(), term(), map() | nil) ::
          {:continue, t()} | {:done, :completed | :failed | :interrupted, term(), t()}
  def apply_outcome(%__MODULE__{} = exec, outcome, _now \\ nil) do
    cond do
      exec.status in [:completed, :failed, :interrupted] ->
        {:done, exec.status, exec.reason, exec}

      outcome_succeeded?(outcome) ->
        next_results = maybe_capture_result(exec.results, exec.inflight, outcome)

        last_res =
          if is_map(outcome), do: Map.get(outcome, :data) || Map.get(outcome, "data"), else: nil

        exec1 = %{
          exec
          | results: next_results,
            last_result: last_res,
            inflight: nil,
            step_done: true
        }

        advance_after_success(exec1)

      true ->
        reason = outcome_reason(outcome)
        exec1 = %{exec | inflight: nil, step_done: true}
        unwind_after_failure(exec1, reason)
    end
  end

  @doc """
  推进一次睡眠滴答（修 P1-7）：每次滴答必置 `step_done: true`，允许更高档位计划项在任意步界抢占睡眠；
  到达或超过 `sleep_until` 时返回 `{:done, :completed, nil, new_exec}`。
  """
  @spec sleep_tick(t(), map()) ::
          {:sleep_tick, t()} | {:done, :completed | :failed | :interrupted, term(), t()}
  def sleep_tick(%__MODULE__{status: status, reason: reason} = exec, _now)
      when status in [:completed, :failed, :interrupted] do
    {:done, status, reason, exec}
  end

  def sleep_tick(%__MODULE__{sleep_until: target} = exec, now) when target != nil do
    if Store.to_game_minute(now) >= Store.to_game_minute(target) do
      done = %{exec | status: :completed, reason: nil, step_done: true}
      {:done, :completed, nil, done}
    else
      ticked = %{exec | step_done: true, step: exec.step + 1}
      {:sleep_tick, ticked}
    end
  end

  @doc """
  处理来自决策层的 `GoIdle(target_frame_id)` 中断请求（修 P2-4）。

  只有当 `exec.frame_id == target_frame_id` 时才将执行器置为 `:interrupted`；
  帧 ID 不匹配时安全返回 `{:noop, exec}`，防止迟到的旧帧 `GoIdle` 误杀新帧。
  """
  @spec go_idle(t(), String.t()) ::
          {:noop, t()} | {:done, :interrupted, :interrupted, t()}
  def go_idle(%__MODULE__{frame_id: fid} = exec, target_frame_id) when fid == target_frame_id do
    stopped = %{exec | status: :interrupted, reason: :interrupted, inflight: nil, step_done: true}
    {:done, :interrupted, :interrupted, stopped}
  end

  def go_idle(%__MODULE__{} = exec, _other_frame_id), do: {:noop, exec}

  @doc "挂起当前执行器并完整保留延续栈与中间结果，以便后续高档位让位后恢复。"
  @spec suspend(t()) :: {:suspended, t()}
  def suspend(%__MODULE__{} = exec) do
    {:suspended, %{exec | status: :suspended, inflight: nil}}
  end

  @doc "将挂起的执行器恢复为 `:running` 状态。"
  @spec resume(t()) :: {:ok, t()} | {:error, {:cannot_resume, status()}}
  def resume(%__MODULE__{status: :suspended} = exec), do: {:ok, %{exec | status: :running}}
  def resume(%__MODULE__{status: status}), do: {:error, {:cannot_resume, status}}

  # ---------------------------------------------------------------- 内部：延续栈求值器

  defp step_stack(%__MODULE__{stack: []} = exec) do
    done = %{exec | status: :completed, reason: nil, step_done: true}
    {:done, :completed, nil, done}
  end

  defp step_stack(%__MODULE__{stack: [{:do_in_order, []} | rest]} = exec) do
    step_stack(%{exec | stack: rest})
  end

  defp step_stack(%__MODULE__{stack: [{:do_in_order, [first | more]} | rest]} = exec) do
    step_stack(%{exec | stack: [{:node, first}, {:do_in_order, more} | rest]})
  end

  defp step_stack(%__MODULE__{stack: [{:try_in_order, _remaining} | rest]} = exec) do
    # 栈顶出现 try_in_order 表示前一条分支已成功退出，跳过其余备选分支。
    step_stack(%{exec | stack: rest})
  end

  defp step_stack(%__MODULE__{stack: [{:repeat, n, body} | rest]} = exec) when n > 0 do
    step_stack(%{exec | stack: [{:node, body}, {:repeat, n - 1, body} | rest]})
  end

  defp step_stack(%__MODULE__{stack: [{:repeat, 0, _body} | rest]} = exec) do
    step_stack(%{exec | stack: rest})
  end

  defp step_stack(%__MODULE__{stack: [{:node, node} | rest]} = exec) do
    eval_node(node, %{exec | stack: rest})
  end

  defp eval_node(%{"do_in_order" => list}, exec) when is_list(list) do
    step_stack(%{exec | stack: [{:do_in_order, list} | exec.stack]})
  end

  defp eval_node(%{"try_in_order" => []}, exec) do
    fail_or_unwind(exec, :try_exhausted)
  end

  defp eval_node(%{"try_in_order" => [first | more]}, exec) do
    step_stack(%{exec | stack: [{:node, first}, {:try_in_order, more} | exec.stack]})
  end

  defp eval_node(%{"repeat" => %{"times" => times_expr, "body" => body}}, exec) do
    case resolve_expr(times_expr, exec) do
      {:ok, n} when is_integer(n) and n in 1..@max_repeat ->
        step_stack(%{exec | stack: [{:node, body}, {:repeat, n - 1, body} | exec.stack]})

      _ ->
        fail_or_unwind(exec, :invalid_repeat_times)
    end
  end

  defp eval_node(%{"wait_seconds" => secs_expr}, exec) do
    case resolve_expr(secs_expr, exec) do
      {:ok, secs} when is_number(secs) and secs > 0 ->
        updated = %{
          exec
          | inflight: {:wait, secs},
            step: exec.step + 1,
            step_done: false
        }

        {:wait, secs, updated}

      _ ->
        fail_or_unwind(exec, :invalid_wait_seconds)
    end
  end

  defp eval_node(%{"do_listed" => ref}, exec) do
    case resolve_expr(ref, exec) do
      {:ok, calls} when is_list(calls) ->
        step_stack(%{exec | stack: [{:do_in_order, Enum.map(calls, &jsonize/1)} | exec.stack]})

      _ ->
        fail_or_unwind(exec, :invalid_do_listed)
    end
  end

  defp eval_node(%{"atom" => atom_name} = step, exec) when is_binary(atom_name) do
    raw_args = Map.get(step, "args", %{})

    case resolve_expr(raw_args, exec) do
      {:ok, resolved_args} when is_map(resolved_args) ->
        cmd_id = {exec.frame_id, exec.cmd_seq}
        cmd = Abilities.command(atom_name, resolved_args, cmd_id, exec.profile)

        if cmd.verb in [:unknown_tool, :invalid_tool_arguments] do
          fail_or_unwind(exec, {cmd.verb, atom_name})
        else
          inflight = %{cmd_id: cmd_id, atom: atom_name, as: Map.get(step, "as")}

          updated = %{
            exec
            | inflight: inflight,
              cmd_seq: exec.cmd_seq + 1,
              step: exec.step + 1,
              step_done: false
          }

          {:command, cmd, updated}
        end

      {:error, reason} ->
        fail_or_unwind(exec, reason)

      _ ->
        fail_or_unwind(exec, {:invalid_step_args, atom_name})
    end
  end

  defp eval_node(_bad, exec), do: fail_or_unwind(exec, :invalid_tree_node)

  # ---------------------------------------------------------------- 内部：成功推进与失败回退

  defp advance_after_success(exec) do
    case prune_completed_frames(exec.stack) do
      [] ->
        done = %{exec | stack: [], status: :completed, reason: nil}
        {:done, :completed, nil, done}

      remaining ->
        {:continue, %{exec | stack: remaining}}
    end
  end

  defp prune_completed_frames([]), do: []
  defp prune_completed_frames([{:do_in_order, []} | rest]), do: prune_completed_frames(rest)
  defp prune_completed_frames([{:try_in_order, _more} | rest]), do: prune_completed_frames(rest)
  defp prune_completed_frames([{:repeat, 0, _body} | rest]), do: prune_completed_frames(rest)
  defp prune_completed_frames(stack), do: stack

  defp unwind_after_failure(exec, reason) do
    case find_try_fallback(exec.stack) do
      {:ok, next_stack} ->
        {:continue, %{exec | stack: next_stack}}

      :none ->
        failed = %{exec | stack: [], status: :failed, reason: reason}
        {:done, :failed, reason, failed}
    end
  end

  defp fail_or_unwind(exec, reason) do
    case find_try_fallback(exec.stack) do
      {:ok, next_stack} ->
        step_stack(%{exec | stack: next_stack})

      :none ->
        failed = %{exec | stack: [], status: :failed, reason: reason, step_done: true}
        {:done, :failed, reason, failed}
    end
  end

  defp find_try_fallback([]), do: :none

  defp find_try_fallback([{:try_in_order, [next | more]} | rest]),
    do: {:ok, [{:node, next}, {:try_in_order, more} | rest]}

  defp find_try_fallback([_other | rest]), do: find_try_fallback(rest)

  # ---------------------------------------------------------------- 内部：表达式替换与结果捕获

  defp resolve_expr(val, exec) do
    cond do
      Formats.param_ref?(val) ->
        p = val["$param"]

        case Map.fetch(exec.params, p) do
          {:ok, bound_val} -> {:ok, bound_val}
          :error -> {:error, {:missing_param, p}}
        end

      Formats.result_ref?(val) ->
        ref = val["$result"]
        path = val["path"]

        with {:ok, data} <- Map.fetch(exec.results, ref),
             {:ok, extracted} <- walk_path(data, path) do
          {:ok, extracted}
        else
          :error -> {:error, {:missing_result, ref, path}}
        end

      is_map(val) ->
        Enum.reduce_while(val, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
          case resolve_expr(v, exec) do
            {:ok, rv} -> {:cont, {:ok, Map.put(acc, to_string(k), rv)}}
            {:error, _} = err -> {:halt, err}
          end
        end)

      is_list(val) ->
        Enum.reduce_while(val, {:ok, []}, fn item, {:ok, acc} ->
          case resolve_expr(item, exec) do
            {:ok, ri} -> {:cont, {:ok, [ri | acc]}}
            {:error, _} = err -> {:halt, err}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          err -> err
        end

      true ->
        {:ok, val}
    end
  end

  defp walk_path(data, []), do: {:ok, data}

  defp walk_path(data, [seg | rest]) when is_map(data) do
    case Map.fetch(data, seg) do
      {:ok, sub} -> walk_path(sub, rest)
      :error -> :error
    end
  end

  defp walk_path(data, [seg | rest]) when is_list(data) do
    case Integer.parse(seg) do
      {idx, ""} when idx >= 0 and idx < length(data) ->
        walk_path(Enum.at(data, idx), rest)

      _ ->
        :error
    end
  end

  defp walk_path(_, _), do: :error

  defp outcome_succeeded?(:ok), do: true
  defp outcome_succeeded?(:wait_done), do: true
  defp outcome_succeeded?({:ok, _}), do: true
  defp outcome_succeeded?(%{status: :done}), do: true
  defp outcome_succeeded?(%{"status" => "done"}), do: true
  defp outcome_succeeded?(_), do: false

  defp outcome_reason({:error, reason}), do: reason
  defp outcome_reason(%{reason: reason}) when not is_nil(reason), do: reason
  defp outcome_reason(%{"reason" => reason}) when not is_nil(reason), do: reason
  defp outcome_reason(%{status: st}), do: st
  defp outcome_reason(_), do: :step_failed

  defp maybe_capture_result(results, %{as: as_name}, outcome) when is_binary(as_name) do
    data =
      case outcome do
        %{data: d} -> d
        %{"data" => d} -> d
        {:ok, d} -> d
        _ -> %{}
      end

    Map.put(results, as_name, jsonize(data))
  end

  defp maybe_capture_result(results, _inflight, _outcome), do: results

  # 将帧槽位绑定展平为参数名 -> JSON 值映射，同时兼容单参/多参槽与裸句柄。
  defp flatten_bound(bound) when is_map(bound) do
    Enum.reduce(bound, %{}, fn {slot, val}, acc ->
      slot_str = to_string(slot)

      cond do
        String.starts_with?(slot_str, "region for ") ->
          acc

        is_map(val) ->
          jval = jsonize(val)

          if Map.has_key?(jval, "granularity") do
            Map.put(acc, slot_str, jval)
          else
            Map.merge(acc, jval)
          end

        true ->
          Map.put(acc, slot_str, jsonize(val))
      end
    end)
  end

  defp flatten_bound(_), do: %{}

  defp build_direct_atom_args(atom_name, flat_params, profile) do
    case Enum.find(Formats.profile_atoms(profile), &(&1.name == atom_name)) do
      %{parameters: %{"properties" => props}} when is_map(props) ->
        Map.take(flat_params, Map.keys(props))

      _ ->
        flat_params
    end
  end

  # 将 Body 返回的原子键/元组数据规范化为 JSON 字符串键/列表，便于 $result 路径导航与 Abilities.command/4 译码。
  defp jsonize(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), jsonize(v)} end)

  defp jsonize(list) when is_list(list), do: Enum.map(list, &jsonize/1)
  defp jsonize(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&jsonize/1)
  defp jsonize(val) when is_boolean(val) or is_nil(val), do: val
  defp jsonize(val) when is_atom(val), do: Atom.to_string(val)
  defp jsonize(val), do: val
end
