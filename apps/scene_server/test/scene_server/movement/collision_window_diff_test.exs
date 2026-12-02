defmodule SceneServer.Movement.CollisionWindowDiffTest do
  @moduledoc """
  只测试（Test-only）：验证 `CollisionUpdates.replace_window/3` 相邻换窗增量复用未变化 chunk（只对退场发 remove、
  只对新增或变化发 set，并保持严格坐标升序），避免 1,728 个 chunk 每次换窗全量重建 Rapier BVH。
  """
  use ExUnit.Case, async: true
  alias MmoContracts.Voxel.{CanonicalSnapshot, ChunkOccupancy}
  alias SceneServer.Movement.CollisionUpdates

  defmodule RecordingNative do
    def new_world, do: {:world, %{}}

    def set_chunks({:world, chunks}, ops) do
      send(self(), {:set_chunks_ops, ops})

      next =
        Enum.reduce(ops, chunks, fn
          {:remove, coord}, acc ->
            Map.delete(acc, coord)

          {:set, coord, n, scale, origin, cells}, acc ->
            Map.put(acc, coord, {n, scale, origin, cells})
        end)

      {:world, next}
    end
  end

  defp chunk(coord, byte) do
    %ChunkOccupancy{
      coord: coord,
      n: 16,
      scale_m: 1.0,
      origin_m: {elem(coord, 0) * 16.0, elem(coord, 1) * 16.0, elem(coord, 2) * 16.0},
      cells: :binary.copy(<<byte>>, 16 * 16 * 16)
    }
  end

  test "相邻换窗仅移除退场 chunk 与更新新增/变化 chunk，未变 chunk 不重复下发且最终状态等价" do
    c0 = chunk({0, 0, 0}, 1)
    c1 = chunk({1, 0, 0}, 1)
    c2 = chunk({2, 0, 0}, 1)

    snap1 = %CanonicalSnapshot{
      content_version: 1,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      regions: [],
      transaction_seq: 10,
      chunks: [c0, c1, c2]
    }

    updates =
      CollisionUpdates.new(RecordingNative)
      |> CollisionUpdates.initialize_stream(snap1)

    assert_receive {:set_chunks_ops, init_ops}
    assert length(init_ops) == 3

    # 窗口右移：c0 退场，c1 保持不变，c2 内容变更，c3 新进入。
    c2_changed = chunk({2, 0, 0}, 0)
    c3 = chunk({3, 0, 0}, 1)

    snap2 = %CanonicalSnapshot{
      content_version: 1,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      regions: [],
      transaction_seq: 10,
      chunks: [c1, c2_changed, c3]
    }

    next = CollisionUpdates.replace_window(updates, snap2, 100)
    assert_receive {:set_chunks_ops, diff_ops}

    # 严格只含 remove(c0)、set(c2_changed)、set(c3)，不含未变的 c1，且坐标严格升序。
    assert Enum.map(diff_ops, fn
             {:remove, coord} -> {:remove, coord}
             {:set, coord, _, _, _, _} -> {:set, coord}
           end) == [
             {:remove, {0, 0, 0}},
             {:set, {2, 0, 0}},
             {:set, {3, 0, 0}}
           ]

    {:world, world_map} = next.world
    assert Map.keys(world_map) |> Enum.sort() == [{1, 0, 0}, {2, 0, 0}, {3, 0, 0}]
    assert elem(world_map[{2, 0, 0}], 3) == c2_changed.cells

    # 再次传入完全相同窗口：零 NIF 调用，直接复用原 world。
    same = CollisionUpdates.replace_window(next, snap2, 101)
    refute_receive {:set_chunks_ops, _}
    assert same.world == next.world
  end
end
