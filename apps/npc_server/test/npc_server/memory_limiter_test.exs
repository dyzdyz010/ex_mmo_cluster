defmodule NpcServer.MemoryLimiterTest do
  @moduledoc """
  测试节点级 Hindsight 并发限流器（`NpcServer.MindCore.MemoryLimiter`）的自维护不变量：
  - `LIM-1`：并发执行严格不超过 `max_inflight`（多余调用按 FIFO 排队放行）；
  - `LIM-2`：持证进程异常崩溃被杀后 `:DOWN` 立即释放许可，绝不泄漏；
  - `LIM-3`：等待超时返回 `{:error, :limiter_timeout}` 并清理排队项，不阻滞后续调用。
  """
  use ExUnit.Case, async: true

  alias NpcServer.MindCore.MemoryLimiter

  test "LIM-1: 并发数严格不超过 max_inflight 且结束后归零" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 2})
    counter = start_supervised!({Agent, fn -> %{cur: 0, peak: 0} end})

    tasks =
      for _ <- 1..6 do
        Task.async(fn ->
          MemoryLimiter.with_permit(limiter, 2_000, fn ->
            Agent.update(counter, fn %{cur: c, peak: p} ->
              %{cur: c + 1, peak: max(p, c + 1)}
            end)

            Process.sleep(40)

            Agent.update(counter, fn %{cur: c, peak: p} -> %{cur: c - 1, peak: p} end)
            :ok
          end)
        end)
      end

    assert Enum.all?(Task.await_many(tasks, 5_000), &(&1 == :ok))
    assert %{cur: 0, peak: peak} = Agent.get(counter, & &1)
    assert peak == 2
    assert %{inflight: 0, queued: 0, max_inflight: 2} = MemoryLimiter.observe(limiter)
  end

  test "LIM-2: 持证调用方被杀时 :DOWN 自动回收许可并唤醒排队者" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 1})
    parent = self()

    holder =
      spawn(fn ->
        MemoryLimiter.with_permit(limiter, 2_000, fn ->
          send(parent, :acquired)

          receive do
            :never -> :ok
          end
        end)
      end)

    assert_receive :acquired, 1_000
    assert %{inflight: 1} = MemoryLimiter.observe(limiter)

    waiter =
      Task.async(fn ->
        MemoryLimiter.with_permit(limiter, 2_000, fn -> :waiter_ok end)
      end)

    Process.sleep(30)
    assert %{inflight: 1, queued: 1} = MemoryLimiter.observe(limiter)

    # 强杀持证者（不走 after 块），验证 monitor 自动回收许可
    Process.exit(holder, :kill)
    assert :waiter_ok == Task.await(waiter, 2_000)
    assert %{inflight: 0, queued: 0} = MemoryLimiter.observe(limiter)
  end

  test "LIM-3: 等待许可超时返回 {:error, :limiter_timeout} 且不泄漏排队状态" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 1})
    parent = self()

    holder =
      spawn_link(fn ->
        MemoryLimiter.with_permit(limiter, 2_000, fn ->
          send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked, 1_000

    assert {:error, :limiter_timeout} =
             MemoryLimiter.with_permit(limiter, 60, fn -> :should_not_run end)

    send(holder, :release)
    Process.sleep(30)
    assert %{inflight: 0, queued: 0} = MemoryLimiter.observe(limiter)
  end
end
