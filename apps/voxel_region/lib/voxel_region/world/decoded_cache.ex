defmodule VoxelRegion.World.DecodedCache do
  @moduledoc """
  全局系统功能：baseline 源解码载荷（`state.decoded`）的纯字节计权 LRU 维护器。

  `state.decoded` 保存从不可变 baseline source 解码得到的 `%MmoContracts.Voxel.Payload{}`，仅用于加速
  1 Hz 身体接触、灵炁取样、热域与编辑读取；权威真值始终由 `region_bases`、overlay 与持久化日志持有。
  本模块与 `World.Cache`（编码字节缓存）和 `Residency`（页生命周期）完全正交：
  - `state.decoded` 维持普通 map 形状，兼容既有只读路径与纯算法单测；
  - 本结构体按 `:binary.referenced_byte_size/1`（沿用 OTP 27 `<= 64` 字节 heap binary 规则）计费，
    在容量超限时按 LRU 淘汰最久未用的只读解码项，避免探索路径把 `state.decoded` 推向无界增长；
  - 淘汰可随时从确定性 baseline source 无损重读，不改变任何权威状态。
  """

  alias MmoContracts.Voxel.{Payload, SkinField}

  @default_limit_bytes 64 * 1024 * 1024
  @heap_binary_limit 64
  # Payload 结构体与映射表头的保守固定开销估算（字节）。
  @struct_overhead_bytes 1024

  defstruct limit_bytes: @default_limit_bytes,
            bytes: 0,
            tick: 0,
            entries: %{},
            lru: {0, nil},
            hits: 0,
            misses: 0,
            evictions: 0

  @type key :: {0..5, {integer(), integer(), integer()}}
  @type t :: %__MODULE__{}

  @doc "默认解码缓存上限（64 MiB）。"
  @spec default_limit_bytes() :: non_neg_integer()
  def default_limit_bytes, do: @default_limit_bytes

  @doc "构造显式字节上限的空解码缓存追踪器；0 表示不保留源解码缓存。"
  @spec new(non_neg_integer()) :: t()
  def new(limit_bytes \\ @default_limit_bytes)
      when is_integer(limit_bytes) and limit_bytes >= 0,
      do: %__MODULE__{limit_bytes: limit_bytes}

  @doc """
  读取 `state.decoded` 中的源解码载荷；若 `state` 持有 `:decoded_lru` 则同步更新 LRU 与命中统计。
  未带 `:decoded_lru` 的极简测试 state 直接退化为普通 map 查询。
  """
  @spec get(map(), key()) :: {:ok, Payload.t(), map()} | {:miss, map()}
  def get(%{decoded: decoded, decoded_lru: %__MODULE__{} = lru} = state, key) do
    case Map.fetch(decoded, key) do
      {:ok, payload} ->
        {:ok, payload, %{state | decoded_lru: touch(lru, key)}}

      :error ->
        {:miss, %{state | decoded_lru: %{lru | misses: lru.misses + 1}}}
    end
  end

  def get(%{decoded: decoded} = state, key) do
    case Map.fetch(decoded, key) do
      {:ok, payload} -> {:ok, payload, state}
      :error -> {:miss, state}
    end
  end

  @doc """
  写入一条源解码载荷并在超限时按 LRU 淘汰最旧条目。
  单条体积超过总预算（含 `limit_bytes == 0`）时不留驻缓存，保持总字节严格 `<= limit_bytes`。
  """
  @spec put(map(), key(), Payload.t()) :: map()
  def put(%{decoded: decoded, decoded_lru: %__MODULE__{} = lru} = state, key, payload) do
    cost = payload_bytes(payload)
    {decoded, lru} = remove_entry(decoded, lru, key)

    if cost > lru.limit_bytes do
      %{state | decoded: decoded, decoded_lru: lru}
    else
      {decoded, lru} = make_room(decoded, lru, cost)
      tick = lru.tick + 1

      next_lru = %{
        lru
        | bytes: lru.bytes + cost,
          tick: tick,
          entries: Map.put(lru.entries, key, {tick, cost}),
          lru: :gb_trees.insert({tick, key}, true, lru.lru)
      }

      %{state | decoded: Map.put(decoded, key, payload), decoded_lru: next_lru}
    end
  end

  def put(%{decoded: decoded} = state, key, payload),
    do: %{state | decoded: Map.put(decoded, key, payload)}

  @doc "显式删除单个解码缓存条目（如换基底或装入持久基底后），不计入容量淘汰。"
  @spec delete(map(), key()) :: map()
  def delete(%{decoded: decoded, decoded_lru: %__MODULE__{} = lru} = state, key) do
    {decoded, lru} = remove_entry(decoded, lru, key)
    %{state | decoded: decoded, decoded_lru: lru}
  end

  def delete(%{decoded: decoded} = state, key),
    do: %{state | decoded: Map.delete(decoded, key)}

  @doc "批量删除多个解码缓存条目（如页退休时），不计入容量淘汰。"
  @spec drop(map(), [key()]) :: map()
  def drop(%{decoded_lru: %__MODULE__{}} = state, keys) do
    Enum.reduce(keys, state, fn key, acc -> delete(acc, key) end)
  end

  def drop(%{decoded: decoded} = state, keys),
    do: %{state | decoded: Map.drop(decoded, keys)}

  @doc "返回 O(1) 可观测统计，供 `World.stats/1` 导出。"
  @spec stats(t()) :: map()
  def stats(%__MODULE__{} = lru) do
    %{
      limit_bytes: lru.limit_bytes,
      bytes: lru.bytes,
      entries: map_size(lru.entries),
      hits: lru.hits,
      misses: lru.misses,
      evictions: lru.evictions
    }
  end

  @doc "计算解码后 Payload 引用的底层二进制与结构开销（O(1)，计入表皮 CSR 平面与独立分配的 `SkinField.bases`）。"
  @spec payload_bytes(Payload.t() | term()) :: non_neg_integer()
  def payload_bytes(%Payload{} = payload) do
    base_size = referenced_bytes(payload.cells)

    {shared_candidates, separate_bytes} =
      case payload.records do
        %SkinField{} = sf ->
          # `Payload.decode/1` 切出的 cells 与 SkinField CSR 平面（rows/xs/faces/masks/fmi/maps）通常共享同一解压父 binary，
          # 而 `sf.bases` 是规范化时单独分配的 4B/条偏移索引，必须独立计费，不能因尺寸偶同被去重折叠。
          {[sf.rows, sf.xs, sf.faces, sf.masks, sf.fmi, sf.maps, payload.fmi, payload.maps],
           referenced_bytes(sf.bases)}

        records when is_map(records) ->
          {[payload.fmi, payload.maps], map_size(records) * 64}

        _ ->
          {[payload.fmi, payload.maps], 0}
      end

    # 与 cells 共享同一父 binary 的大子二进制（父引用尺寸相同）只算一次；其余独立大段与小二进制保守累加。
    {extra_large, small} =
      Enum.reduce(shared_candidates, {0, if(base_size <= @heap_binary_limit, do: base_size, else: 0)}, fn
        bin, {lg, sm} ->
          sz = referenced_bytes(bin)

          cond do
            sz == 0 -> {lg, sm}
            sz <= @heap_binary_limit -> {lg, sm + sz}
            base_size > @heap_binary_limit and sz == base_size -> {lg, sm}
            true -> {lg + sz, sm}
          end
      end)

    base_large = if base_size > @heap_binary_limit, do: base_size, else: 0
    base_large + extra_large + small + separate_bytes + tail_bytes(payload) + @struct_overhead_bytes
  end

  def payload_bytes(_other), do: @struct_overhead_bytes

  # 计入 VXR9/VXR13 等尾部稀疏表（refined/instances/structure/attachments/liquid_units/canopy*）的真实堆与离堆二进制字节；
  # 空表 O(1) 返回 0，不增加普通 baseline 区域的开销；非空表按 BEAM 真实词大小（flat_size * wordsize）加上嵌套大二进制
  # 引用尺寸与 ETF 尺寸取大值，避免嵌套 map/list/tuple 因紧凑 ETF 表示而被低估。
  defp tail_bytes(%Payload{} = p) do
    wordsize = :erlang.system_info(:wordsize)

    Enum.reduce(
      [
        p.refined,
        p.instances,
        p.structure,
        p.attachments,
        p.liquid_units,
        p.canopy,
        p.canopy_instances,
        p.canopy_residual,
        p.canopy_residual_structure,
        p.base_instances
      ],
      0,
      fn
        m, acc when is_map(m) and map_size(m) > 0 ->
          heap_bytes = :erts_debug.flat_size(m) * wordsize + nested_refc_bytes(m)
          acc + max(heap_bytes, :erlang.external_size(m))

        _, acc ->
          acc
      end
    )
  end

  defp nested_refc_bytes(bin) when is_binary(bin) do
    if byte_size(bin) > @heap_binary_limit, do: :binary.referenced_byte_size(bin), else: 0
  end

  defp nested_refc_bytes(map) when is_map(map) do
    Enum.reduce(map, 0, fn {k, v}, acc -> acc + nested_refc_bytes(k) + nested_refc_bytes(v) end)
  end

  defp nested_refc_bytes(list) when is_list(list) do
    Enum.reduce(list, 0, fn elem, acc -> acc + nested_refc_bytes(elem) end)
  end

  defp nested_refc_bytes(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> nested_refc_bytes()
  end

  defp nested_refc_bytes(_other), do: 0

  defp touch(lru, key) do
    case Map.fetch(lru.entries, key) do
      {:ok, {old_tick, cost}} ->
        tick = lru.tick + 1

        %{
          lru
          | tick: tick,
            hits: lru.hits + 1,
            entries: Map.put(lru.entries, key, {tick, cost}),
            lru: :gb_trees.insert({tick, key}, true, :gb_trees.delete({old_tick, key}, lru.lru))
        }

      :error ->
        %{lru | hits: lru.hits + 1}
    end
  end

  defp remove_entry(decoded, lru, key) do
    decoded = Map.delete(decoded, key)

    case Map.pop(lru.entries, key) do
      {nil, _} ->
        {decoded, lru}

      {{tick, cost}, entries} ->
        next_lru = %{
          lru
          | bytes: max(lru.bytes - cost, 0),
            entries: entries,
            lru: :gb_trees.delete({tick, key}, lru.lru)
        }

        {decoded, next_lru}
    end
  end

  defp make_room(decoded, lru, required) do
    cond do
      lru.bytes + required <= lru.limit_bytes ->
        {decoded, lru}

      :gb_trees.is_empty(lru.lru) ->
        {decoded, lru}

      true ->
        {{_tick, oldest_key}, _} = :gb_trees.smallest(lru.lru)
        {decoded, next_lru} = remove_entry(decoded, lru, oldest_key)
        make_room(decoded, %{next_lru | evictions: next_lru.evictions + 1}, required)
    end
  end

  defp referenced_bytes(bin) when is_binary(bin) and byte_size(bin) <= @heap_binary_limit,
    do: byte_size(bin)

  defp referenced_bytes(bin) when is_binary(bin), do: :binary.referenced_byte_size(bin)
  defp referenced_bytes(_), do: 0
end
