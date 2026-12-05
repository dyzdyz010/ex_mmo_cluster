defmodule VoxelRegion.DecodedCacheTest do
  @moduledoc """
  只测试（2.1 + 2.2）：证明 `state.decoded` 由 `DecodedCache` 按字节 LRU 严格约束。

  - 纯函数层验证：命中提升 LRU 顺序、超限按最久未用淘汰、单条超预算不留驻、显式 delete/drop 不计入淘汰。
  - 真实 World 集成层验证：带热环境的 World 连续接收跨多 L0 区的 `:body_contact` 时，
    `decoded_regions` 与 `decoded_bytes` 严格受 `decoded_cache_bytes` 约束。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.TestSupport.Source
  alias VoxelRegion.World.DecodedCache

  @moduletag :t0

  defp fake_payload(region, size) do
    %Payload{level: 0, region: region, cells: :binary.copy(<<1, 0>>, div(size, 2))}
  end

  test "纯 LRU：按字节预算淘汰最久未用条目，命中刷新顺序，显式删除不计淘汰" do
    p1 = fake_payload({0, 0, 0}, 4_096)
    p2 = fake_payload({1, 0, 0}, 4_096)
    p3 = fake_payload({2, 0, 0}, 4_096)
    cost = DecodedCache.payload_bytes(p1)

    state = %{decoded: %{}, decoded_lru: DecodedCache.new(cost * 2)}
    state = state |> DecodedCache.put({0, {0, 0, 0}}, p1) |> DecodedCache.put({0, {1, 0, 0}}, p2)
    assert map_size(state.decoded) == 2
    assert state.decoded_lru.bytes == cost * 2
    assert state.decoded_lru.evictions == 0

    # 命中 p1 使其变为最近使用，写入 p3 应淘汰 p2 而保留 p1。
    {:ok, ^p1, state} = DecodedCache.get(state, {0, {0, 0, 0}})
    state = DecodedCache.put(state, {0, {2, 0, 0}}, p3)
    assert Map.has_key?(state.decoded, {0, {0, 0, 0}})
    refute Map.has_key?(state.decoded, {0, {1, 0, 0}})
    assert Map.has_key?(state.decoded, {0, {2, 0, 0}})
    assert state.decoded_lru.evictions == 1
    assert state.decoded_lru.hits == 1

    # 显式删除不计入容量淘汰。
    state = DecodedCache.delete(state, {0, {0, 0, 0}})
    assert map_size(state.decoded) == 1
    assert state.decoded_lru.bytes == cost
    assert state.decoded_lru.evictions == 1
  end

  test "零预算或单条超预算时不留驻 decoded，严格维持 bytes <= limit_bytes" do
    p = fake_payload({0, 0, 0}, 4_096)
    state = %{decoded: %{}, decoded_lru: DecodedCache.new(0)}
    state = DecodedCache.put(state, {0, {0, 0, 0}}, p)
    assert state.decoded == %{}
    assert state.decoded_lru.bytes == 0
  end

  test "SkinField 表皮 CSR 平面与独立分配的 bases 均计入 payload_bytes，不因尺寸偶同折叠漏算" do
    cells = :binary.copy(<<1, 0>>, 2_048)
    bases = :binary.copy(<<0::32-little>>, 1_024)
    maps = :binary.copy(<<7>>, 8_192)
    # 故意让 bases 字节数（4096）与 cells 字节数（4096）完全一致，验证独立分配的 bases 仍被单独计费
    assert byte_size(cells) == byte_size(bases)

    sf = %MmoContracts.Voxel.SkinField{
      rows: <<>>,
      xs: <<>>,
      faces: <<>>,
      masks: <<>>,
      bases: bases,
      fmi: <<>>,
      maps: maps,
      map_extent: 4,
      count: 1_024
    }

    bare = %Payload{level: 0, region: {0, 0, 0}, cells: cells}
    skinned = %Payload{level: 0, region: {0, 0, 0}, cells: cells, records: sf}

    bare_bytes = DecodedCache.payload_bytes(bare)
    skinned_bytes = DecodedCache.payload_bytes(skinned)
    assert skinned_bytes >= bare_bytes + byte_size(bases) + byte_size(maps)

    # 含 VXR9 嵌套细化格/实例/附件/结构映射时按真实 BEAM 堆 + 离堆二进制计入，避免紧凑 ETF 低估保留内存
    tail_refined = Map.new(1..200, fn i -> {i, %{slots: :binary.copy(<<1>>, 512), meta: [1, 2, 3, {i, i + 1}]}} end)
    with_tail = %{skinned | refined: tail_refined}
    wordsize = :erlang.system_info(:wordsize)
    assert DecodedCache.payload_bytes(with_tail) >= skinned_bytes + :erts_debug.flat_size(tail_refined) * wordsize
  end

  test "真实 World 连续跨多 L0 区收到 body_contact 时 decoded_bytes 严格受预算约束" do
    root = Path.join(System.tmp_dir!(), "decoded-cache-world-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    materials =
      for id <- 0..23 do
        material = %{
          material_id: id,
          max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
          defense: 2.0,
          tags: [],
          responses: [%{action: "damage", multiplier: 1.0}]
        }

        if id in [1, 19],
          do:
            Map.merge(material, %{
              heat_capacity_per_macro: 1000.0,
              thermal_conductivity: 10.0,
              heat_resistance_kelvin: 1.0e5
            }),
          else: material
      end

    catalog_path = Path.join(root, "thermal-properties.json")

    File.write!(
      catalog_path,
      Jason.encode!(%{
        schema_version: 1,
        tags: [%{id: "damage"}],
        materials: materials,
        tools: [],
        definitions: []
      })
    )

    env_path = Path.join(root, "environment.json")

    File.write!(
      env_path,
      Jason.encode!(%{
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 10.0,
        tolerance_kelvin: 0.05,
        circuit_min_power_w: 0.0,
        emissivity: 0.0,
        view_range_cells: 8
      })
    )

    # 预算恰好容纳 2 个解码 L0 区（每区 ~576 KB）。
    limit = 1_500_000

    {:ok, world} =
      World.start_link(
        name: nil,
        source: Source,
        root: root,
        observer: self(),
        log: OverlayLog.File,
        prefab_catalog_path: Path.join(root, "prefabs"),
        property_catalog_path: catalog_path,
        thermal_environment_path: env_path,
        decoded_cache_bytes: limit
      )

    on_exit(fn -> if Process.alive?(world), do: GenServer.stop(world) end)

    # 先让 5 个 L0 区驻留（避免页退休提前清空 decoded，专门检验 DecodedCache 自身的容量淘汰不变量）。
    assert :ok = World.set_simulation_windows(world, [{{0, 0, 0}, {5, 1, 1}}])

    for rx <- 0..4 do
      feet = {rx * 64 + 10.5, 1.0, 10.5}

      send(
        world,
        {:body_contact, 1001, self(),
         %{
           feet: feet,
           height: 1.8,
           radius: 0.3,
           area: 1.8,
           skin_k: 306.0,
           skin_c: 10_000.0,
           tissue_k: 306.0,
           tissue_c: 1_000.0,
           tissue_g: 5.0
         }}
      )
    end

    stats = World.stats(world)
    assert stats.decoded_bytes <= limit
    assert stats.decoded_regions <= 2
    assert stats.decoded_cache.evictions >= 3
  end
end
