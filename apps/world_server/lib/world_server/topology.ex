defmodule WorldServer.Topology do
  @moduledoc """
  全局系统功能：按拓扑文件启动 Voxim 的 Scene，并登记路由、连接相邻 Scene。

  World（`VoxelRegion.World`）与 Auth / Gate 由本节点唯一拥有；每个 Scene 的节点、配置和是否消费本地只读
  Replica 写在拓扑文件里（`VOXIM_TOPOLOGY`）：

      {"scenes": [
         {"scene_id": 1, "config": "/srv/voxim/m4a/scene-1.json", "node": "local", "replica": true},
         {"scene_id": 2, "config": "/srv/voxim/m4a/scene-2.json", "node": "peer", "schedulers": "1:1"}],
       "neighbours": [[1, 2]],
       "report": "/srv/voxim/m4a/topology.json"}

  `node: "local"` 的 Scene 与 World 同节点（第一个用进程名 `SceneServer.Movement.Scene`，其余按 scene_id 命名）；
  `"peer"` 用 `:peer` 在本机另起一个 BEAM 节点，只运行该 Scene 及其 Replica，World 仍在本节点。peer 节点随本进程退出。启动在 `init/1` 里阻塞完成，所以 world_server 应用
  （以及依赖它的 Auth / Gate）在全部 Scene 就绪、路由写好之后才启动完毕。
  """

  use GenServer
  require Logger

  alias SceneServer.Movement.Scene
  alias VoxelRegion.Replica

  @ready_attempts 3000
  @peer_call_timeout 60_000

  def start_link(path), do: GenServer.start_link(__MODULE__, path, name: __MODULE__)

  @impl true
  def init(path) do
    topology = path |> File.read!() |> Jason.decode!()
    world = Process.whereis(VoxelRegion.World) || raise "VoxelRegion.World is not running"
    {local, peers} = Enum.split_with(topology["scenes"], &(&1["node"] == "local"))

    # 按显式配置而非瞬态 Process.whereis 决定是否启用天气订阅，避免 Weather 重启瞬间导致全服 Scene 永久固化 nil。
    weather_ref =
      case Application.get_env(:voxel_region, :weather) do
        opts when is_list(opts) and opts != [] -> {VoxelRegion.Weather, node()}
        _ -> nil
      end

    # 所有 Scene（含全 peer 拓扑）共用首个就绪 Scene 的时间线原点（跨 Scene 移交比较 origin_us）。
    {started, origin_us} =
      Enum.reduce(Enum.with_index(local), {[], nil}, fn {scene, index}, {acc, origin_us} ->
        {id, route, info} = start_local(scene, world, weather_ref, index, origin_us)
        {acc ++ [{id, route, info}], origin_us || ready!(route.scene_ref).origin_us}
      end)

    {started, _origin_us} =
      Enum.reduce(peers, {started, origin_us}, fn scene, {acc, origin_us} ->
        {id, route, info} = start_peer(scene, world, weather_ref, origin_us)
        {acc ++ [{id, route, info}], origin_us || ready!(route.scene_ref).origin_us}
      end)

    routes = Map.new(started, fn {id, route, _} -> {id, route} end)
    Application.put_env(:world_server, :movement_routes, routes)
    Enum.each(routes, fn {_, route} -> ready!(route.scene_ref) end)

    for [a, b] <- Map.get(topology, "neighbours", []),
        do: :ok = WorldServer.Movement.connect_neighbours(a, b, publish: false)

    validate_disjoint_authorities!(routes)

    report =
      Enum.map(started, fn {id, route, info} ->
        info |> Map.delete(:peer) |> Map.merge(%{scene_id: id, node: node_of(route)})
      end)

    if file = topology["report"],
      do: File.write!(file, Jason.encode!(%{world_node: node(), scenes: report}))

    Logger.info("voxim_topology_ready scenes=#{inspect(Map.keys(routes))} world_node=#{node()}")
    {:ok, %{routes: routes, peers: for({_, _, %{peer: peer}} <- started, do: peer)}}
  end

  defp start_local(scene, world, weather_ref, index, origin_us) do
    config = Scene.load_config!(scene["config"])
    {world_ref, world_api} = region(scene, world, config)
    name = if index == 0, do: Scene, else: :"voxim_scene#{scene["scene_id"]}"

    {:ok, _} =
      Supervisor.start_child(
        SceneServer.Supervisor,
        Supervisor.child_spec(
          {Scene,
           name: name,
           scene_id: scene["scene_id"],
           scene_epoch: 1,
           world_ref: world_ref,
           world_api: world_api,
           weather_ref: weather_ref,
           timeline_origin_us: origin_us,
           config_path: scene["config"]},
          id: name
        )
      )

    {scene["scene_id"], route({name, node()}, world), %{os_pid: System.pid()}}
  end

  # 本地只读区域：Scene 从本节点 Replica 读取碰撞与增量，编辑与权威仍在 World。
  defp region(%{"replica" => true, "scene_id" => scene_id}, world, config) do
    {:ok, replica} =
      Supervisor.start_child(
        VoxelRegion.Supervisor,
        Supervisor.child_spec(
          {Replica,
           authority_ref: world,
           l0_box: config.l0,
           name: :"voxim_replica_#{scene_id}_#{System.unique_integer([:positive])}"},
          id: {:voxim_replica, scene_id}
        )
      )

    {replica, Replica}
  end

  defp region(_scene, world, _config), do: {world, VoxelRegion.World}

  # 另一个 BEAM 节点：同一份代码路径与应用配置，本地 Replica 消费 World；时间线原点与本地 Scene 对齐。
  defp start_peer(scene, world, weather_ref, origin_us) do
    config = Scene.load_config!(scene["config"])
    [_, host] = node() |> Atom.to_string() |> String.split("@")

    {:ok, peer, peer_node} =
      :peer.start_link(%{
        name: :"voxim_scene#{scene["scene_id"]}",
        host: String.to_charlist(host),
        longnames: String.contains?(host, "."),
        connection: :standard_io,
        exec: peer_exec(),
        # 清除主节点的 ERL_FLAGS/AFLAGS/ZFLAGS，避免主节点 `+S 2:2` 覆盖拓扑里给 peer 单独配置的 `schedulers`（如 `1:1`）。
        env: [{~c"ERL_FLAGS", false}, {~c"ERL_AFLAGS", false}, {~c"ERL_ZFLAGS", false}],
        args:
          [
            ~c"+S",
            String.to_charlist(Map.get(scene, "schedulers", "1:1")),
            ~c"-setcookie",
            Atom.to_charlist(Node.get_cookie())
          ] ++ release_boot()
      })

    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()], @peer_call_timeout)

    for app <- [:elixir, :logger],
        do:
          {:ok, _} =
            :peer.call(peer, :application, :ensure_all_started, [app], @peer_call_timeout)

    :ok = :peer.call(peer, Logger, :configure, [[level: Logger.level()]], @peer_call_timeout)

    for app <- [:mmo_contracts, :data_service, :voxel_region, :scene_server],
        {key, value} <- Application.get_all_env(app),
        do: :ok = :peer.call(peer, Application, :put_env, [app, key, value], @peer_call_timeout)

    # 若主节点为 Gate（含 :quic listener 覆盖项）或 :scene_server 配置了 transfer_ready_timeout_ms，
    # 同步到 peer 的 :scene_server 环境，确保远端节点上的 InputSlots 绝对缓冲上限与 Gate Ready 超时严格对齐。
    quic_timeout =
      case Application.get_env(:gate_server, :quic) do
        opts when is_list(opts) -> Keyword.get(opts, :transfer_ready_timeout_ms)
        _ -> nil
      end

    if ready_timeout =
         Application.get_env(:scene_server, :transfer_ready_timeout_ms) ||
           quic_timeout ||
           Application.get_env(:gate_server, :transfer_ready_timeout_ms) do
      :ok =
        :peer.call(
          peer,
          Application,
          :put_env,
          [:scene_server, :transfer_ready_timeout_ms, ready_timeout],
          @peer_call_timeout
        )
    end

    :ok =
      :peer.call(
        peer,
        Application,
        :put_env,
        [
          :voxel_region,
          :replica,
          [authority_ref: world, l0_box: config.l0]
        ],
        @peer_call_timeout
      )

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:voxel_region], 300_000)
    true = Node.connect(peer_node)
    replica = :peer.call(peer, Process, :whereis, [Replica], @peer_call_timeout)

    :ok =
      :peer.call(
        peer,
        Application,
        :put_env,
        [
          :scene_server,
          Scene,
          [
            name: Scene,
            scene_id: scene["scene_id"],
            scene_epoch: 1,
            world_ref: replica,
            world_api: Replica,
            weather_ref: weather_ref,
            timeline_origin_us: origin_us,
            config_path: scene["config"]
          ]
        ],
        @peer_call_timeout
      )

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:scene_server], 300_000)
    info = %{peer: peer, os_pid: :peer.call(peer, System, :pid, [], @peer_call_timeout)}
    {scene["scene_id"], route({Scene, peer_node}, world), info}
  end

  # release 里用本发布自带 erts 的启动器与 start_clean 引导（代码路径随后从本节点复制）；Mix 运行时直接用 PATH 上的 erl。
  defp peer_exec do
    case System.get_env("RELEASE_ROOT") do
      nil -> System.find_executable("erl")
      root -> Path.join([root, "erts-#{:erlang.system_info(:version)}", "bin", "erl"])
    end
    |> String.to_charlist()
  end

  defp release_boot do
    case System.get_env("RELEASE_ROOT") do
      nil ->
        []

      root ->
        boot = Path.join([root, "releases", System.fetch_env!("RELEASE_VSN"), "start_clean"])

        [
          ~c"-boot",
          String.to_charlist(boot),
          ~c"-boot_var",
          ~c"RELEASE_LIB",
          String.to_charlist(Path.join(root, "lib"))
        ]
    end
  end

  @doc """
  校验拓扑中全部已部署 Scene 派生后的权威域：
  1. 两两严格互斥（显式拒绝 L 型、缺角或未连邻流送分区导致的权威重叠）；
  2. 流送拓扑下通过三维坐标压缩精确校验 ℝ³ 完整覆盖（拒绝风车型四盒中心空洞等零归属空穴）；
  3. 流送拓扑下任意两个权威闭包相接（共面、共边或共角）的 Scene 必须在邻接表中双向相连，避免跨角步进无目标区。
  """
  def validate_disjoint_authorities!(routes) do
    endpoints =
      routes
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {scene_id, route} ->
        {:ok, ep} = Scene.neighbour_endpoint(route.scene_ref)
        {scene_id, ep}
      end)

    for {id_a, ep_a} <- endpoints,
        {id_b, ep_b} <- endpoints,
        id_a < id_b,
        not SceneServer.Movement.Authority.disjoint?(ep_a.authority, ep_b.authority) do
      raise ArgumentError,
            "overlapping scene authorities between scene #{id_a} (#{inspect(ep_a.authority)}) " <>
              "and scene #{id_b} (#{inspect(ep_b.authority)}); streaming scenes must form a disjoint partition"
    end

    streaming = Enum.filter(endpoints, fn {_, ep} -> Map.get(ep, :streaming_radius, 0) > 0 end)

    if streaming != [] do
      case validate_streaming_partition(streaming) do
        :ok ->
          :ok = WorldServer.Movement.publish_transfer_targets(routes)

        {:error, {:overlapping_authorities, id_a, auth_a, id_b, auth_b}} ->
          raise ArgumentError,
                "overlapping scene authorities between scene #{id_a} (#{inspect(auth_a)}) " <>
                  "and scene #{id_b} (#{inspect(auth_b)}); streaming scenes must form a disjoint partition"

        {:error, {:uncovered_hole, point}} ->
          raise ArgumentError,
                "uncovered streaming authority hole at #{inspect(point)}; scenes do not partition 3D space"

        {:error, {:overlapping_at_point, owners, point}} ->
          raise ArgumentError,
                "overlapping streaming authorities #{inspect(owners)} at #{inspect(point)}"

        {:error, {:missing_touching_neighbours, id_a, id_b}} ->
          raise ArgumentError,
                "touching streaming scenes #{id_a} and #{id_b} (shared face/edge/corner) are missing a bidirectional neighbour link"
      end
    end

    :ok
  end

  @doc """
  校验流送分区列表 `[{scene_id, endpoint}, ...]` 是否满足：两两互斥、完整覆盖 ℝ³ 无空洞、
  且任意闭包相接的 Scene 均双向连邻。供启动校验与在线路由表发布共用，避免两套口径漂移。
  """
  def validate_streaming_partition([]), do: :ok

  def validate_streaming_partition(endpoints) do
    with :ok <- check_pairwise_disjoint(endpoints),
         :ok <- check_streaming_coverage(endpoints),
         :ok <- check_touching_neighbours(endpoints) do
      :ok
    end
  end

  defp check_pairwise_disjoint(endpoints) do
    Enum.find_value(endpoints, :ok, fn {id_a, ep_a} ->
      Enum.find_value(endpoints, fn {id_b, ep_b} ->
        if id_a < id_b and
             not SceneServer.Movement.Authority.disjoint?(ep_a.authority, ep_b.authority) do
          {:error, {:overlapping_authorities, id_a, ep_a.authority, id_b, ep_b.authority}}
        end
      end)
    end)
  end

  defp check_streaming_coverage(endpoints) do
    samples =
      for axis <- 0..2 do
        coords =
          endpoints
          |> Enum.flat_map(fn {_, ep} ->
            {lo, hi} = ep.authority
            Enum.filter([elem(lo, axis), elem(hi, axis)], &is_number/1)
          end)
          |> Enum.uniq()
          |> Enum.sort()

        case coords do
          [] ->
            [0.0]

          [first | _] = sorted ->
            mids =
              sorted
              |> Enum.chunk_every(2, 1, :discard)
              |> Enum.flat_map(fn [a, b] ->
                mid = a / 2.0 + b / 2.0
                if mid > a and mid < b, do: [mid], else: []
              end)

            # 必须同时采样有限边界点本身（sorted）、相邻中点（mids）以及严格落在区间外侧的采样点：
            # 当边界达到 2^54 或 binary64 极值（±1.7976931348623157e308）时，first - 1.0 会舍入回 first，
            # 而位级外步会溢出成 IEEE Infinity；使用任意精度整数 trunc(x) ± 1 严格落在外侧且永不溢出。
            Enum.uniq(
              [prev_finite_sample(first) | sorted ++ mids] ++
                [next_finite_sample(List.last(sorted))]
            )
        end
      end

    [xs, ys, zs] = samples

    Enum.find_value(xs, :ok, fn x ->
      Enum.find_value(ys, fn y ->
        Enum.find_value(zs, fn z ->
          owners =
            for {id, ep} <- endpoints,
                SceneServer.Movement.Authority.contains?({x, y, z}, ep.authority),
                do: id

          case owners do
            [_single] -> nil
            [] -> {:error, {:uncovered_hole, {x, y, z}}}
            multiple -> {:error, {:overlapping_at_point, multiple, {x, y, z}}}
          end
        end)
      end)
    end)
  end

  defp check_touching_neighbours(endpoints) do
    Enum.find_value(endpoints, :ok, fn {id_a, ep_a} ->
      Enum.find_value(endpoints, fn {id_b, ep_b} ->
        if id_a < id_b and closures_touch?(ep_a.authority, ep_b.authority) and
             not (id_b in Map.get(ep_a, :neighbours, []) and
                    id_a in Map.get(ep_b, :neighbours, [])) do
          {:error, {:missing_touching_neighbours, id_a, id_b}}
        end
      end)
    end)
  end

  defp closures_touch?({lo_a, hi_a}, {lo_b, hi_b}) do
    Enum.all?(0..2, fn axis ->
      lo = max_bound(elem(lo_a, axis), elem(lo_b, axis))
      hi = min_bound(elem(hi_a, axis), elem(hi_b, axis))
      le_bound?(lo, hi)
    end)
  end

  defp max_bound(:neg_infinity, b), do: b
  defp max_bound(a, :neg_infinity), do: a
  defp max_bound(:infinity, _), do: :infinity
  defp max_bound(_, :infinity), do: :infinity
  defp max_bound(a, b), do: max(a, b)

  defp min_bound(:infinity, b), do: b
  defp min_bound(a, :infinity), do: a
  defp min_bound(:neg_infinity, _), do: :neg_infinity
  defp min_bound(_, :neg_infinity), do: :neg_infinity
  defp min_bound(a, b), do: min(a, b)

  defp le_bound?(:neg_infinity, _), do: true
  defp le_bound?(_, :infinity), do: true
  defp le_bound?(:infinity, _), do: false
  defp le_bound?(_, :neg_infinity), do: false
  defp le_bound?(a, b), do: a <= b

  # 返回严格小于有限数 x 的数值（|x| >= 2^53 或 binary64 极值时用任意精度整数 trunc(x) - 1，永不舍入或溢出）。
  defp prev_finite_sample(x) when is_integer(x), do: x - 1

  defp prev_finite_sample(x) when is_float(x),
    do: if(x - 1.0 < x, do: x - 1.0, else: trunc(x) - 1)

  # 返回严格大于有限数 x 的数值（|x| >= 2^53 或 binary64 极值时用任意精度整数 trunc(x) + 1，永不舍入或溢出）。
  defp next_finite_sample(x) when is_integer(x), do: x + 1

  defp next_finite_sample(x) when is_float(x),
    do: if(x + 1.0 > x, do: x + 1.0, else: trunc(x) + 1)

  defp route(scene_ref, world), do: %{scene_ref: scene_ref, world_ref: world, scene_epoch: 1}

  defp node_of(%{scene_ref: {_, node}}), do: node

  defp ready!(scene_ref) do
    Enum.find_value(1..@ready_attempts, fn _ ->
      case Scene.neighbour_endpoint(scene_ref) do
        {:ok, endpoint} -> endpoint
        {:error, :scene_not_ready} -> Process.sleep(100) && nil
      end
    end) || raise "scene #{inspect(scene_ref)} not ready"
  end
end
