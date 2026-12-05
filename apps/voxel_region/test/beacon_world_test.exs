defmodule VoxelRegion.BeaconWorldTest do
  @moduledoc """
  只测试：传送信标（Voxim `Docs/Gameplay/Beacon.md`）的 World 侧，经真实 World 入口。

  目录 = 当前世界测试目录 b1aca503（`fixtures/combustion/`）加锚心石材料 88（`beacon_anchor`，三种伤害响应倍率 0）、
  工具 21 `beacon.use`（reach_m 3、读条 3 s + 1 s/km）与同名标签。地形只经作者编辑入口，信标只经维护入口 `beacon_install/3`，
  调谐只经正式工具意图（先 action 0 查询命中，再以同一身份 action 1）。出发两次校验经 Player 发给 World 的同一消息。

  期望的独立依据：核心中心 = (微格 + 0.5) / 8 m 手算；两座信标核心相距 10 m（宏格 x 0 与 10），读条 = 3 + 1 × 10/1000 s。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.World
  alias VoxelRegion.TestSupport.{Actor, Log, Source, WorldClock}

  @current "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @stone 11
  @anchor 88
  @pick 1
  @beacon 21
  @a 1001

  @qinglan %{id: "qinglan", name: "青岚驿", core: {4, 20, 4}, landing: {0.5, 3.5, 1.5}}
  @ruyuan %{id: "ruyuan", name: "如园", core: {84, 20, 4}, landing: {10.5, 3.5, 1.5}}

  setup do
    root = Path.join(System.tmp_dir!(), "beacon_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    data = Jason.decode!(File.read!(Path.join(@fixtures, "combustion/#{@current}.json")))
    zero = for a <- ~w(damage damage.impact damage.impact.pick), do: %{"action" => a, "multiplier" => 0}
    anchor = %{"material_id" => @anchor, "display_name" => "Anchor", "tags" => ["material.rock"],
      "max_hp_per_macro" => 100, "defense" => 8, "density_kg_m3" => 2700, "beacon_anchor" => true, "responses" => zero}
    tool = %{"tool_id" => @beacon, "id" => "beacon.use", "action" => "beacon.use", "power" => 1, "range_macro" => 8,
      "interval_seconds" => 0.5, "reach_m" => 3, "windup_base_s" => 3, "windup_per_km_s" => 1}
    data = %{data | "materials" => data["materials"] ++ [anchor], "tools" => data["tools"] ++ [tool],
      "tags" => data["tags"] ++ [%{"id" => "beacon.use", "display_name" => "beacon.use"}]}
    catalog = Path.join(root, "properties.json")
    File.write!(catalog, Jason.encode!(data))
    File.cp!(Path.join(@fixtures, "combustion/environment-radiation.json"), Path.join(root, "environment.json"))
    File.mkdir_p!(Path.join(root, "prefabs"))
    # 调谐不提交的断言只观察本次工具事务，不让墙钟触发的模拟提交插入窗口。
    clock = start_supervised!({WorldClock, 0})
    %{root: root, catalog: catalog, clock: clock}
  end

  defp start(c, extra \\ []) do
    opts = [source: Source, log: Log, clock: {WorldClock, c.clock}, root: c.root, observer: self(), name: nil, property_catalog_path: c.catalog,
      thermal_environment_path: Path.join(c.root, "environment.json"), prefab_catalog_path: Path.join(c.root, "prefabs"),
      production_materials: [@stone]] ++ extra
    start_supervised!({World, opts}, id: :world)
  end

  defp restart(c), do: (:ok = stop_supervised(:world); start(c))

  # 地面 y 0，两座信标核心是宏格 (0,2,0) 与 (10,2,0) 的锚心石。
  defp build(w) do
    {:ok, _} = World.apply_edits(w, [{{0, 2, 0}, @anchor}, {{10, 2, 0}, @anchor} | for(x <- -2..12, z <- -2..2, do: {{x, 0, z}, @stone})])
    w
  end

  defp next, do: System.unique_integer([:positive, :monotonic])

  # 正式工具路径：先查询命中，再以同一身份执行。position 是角色胶囊中心（信标可达距离按它算）。
  defp query_tool(w, eye, position, direction, tool) do
    a = %{cid: @a, gate: self(), identity: make_ref(), refresh: &Actor.tool_context/2, eye: eye, position: position, tick_us: 16_667}
    a = Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
    seq = next()
    q = %{request_id: seq, client_intent_seq: seq, logical_scene_id: 1, action: 0, tool_id: tool, direction: direction,
      micro: {0, 0, 0}, granularity: 0, incarnation: 0, owner: {0, 0}, material: 0}

    case World.tool_intent(w, a, q) do
      {:ok, t} ->
        r = Map.merge(q, Map.take(t, [:micro, :granularity, :incarnation, :owner, :material]))
        {:ok, Map.merge(a, %{received_us: seq * 1_000_000, clock_node: node()}), %{r | action: 1}}

      error ->
        error
    end
  end

  defp use_tool(w, eye, position, direction, tool) do
    case query_tool(w, eye, position, direction, tool) do
      {:ok, actor, request} -> World.tool_intent(w, actor, Map.put(request, :beacon_id, if(elem(request.micro,0) < 40, do: "qinglan", else: "ruyuan")))
      error -> error
    end
  end

  # 站在信标 x+2 处朝 -x 看核心格。
  defp attune(w, x), do: use_tool(w, {x + 2.5, 2.5, 0.5}, {x + 2.5, 1.9, 0.5}, {-1.0, 0.0, 0.0}, @beacon)

  test "explicit directory identity disambiguates two legal records on one macro", c do
    w = c |> start() |> build()
    b = %{@ruyuan | core: {5,20,4}, landing: {2.5,3.5,1.5}}
    assert {:ok, _} = World.beacon_install(w, "shared-a", @qinglan)
    assert {:ok, _} = World.beacon_install(w, "shared-b", b)
    {:ok, actor, request} = query_tool(w, {2.5,2.5,0.5}, {2.5,1.9,0.5}, {-1.0,0.0,0.0}, @beacon)
    assert {:error, :unknown_beacon} = World.tool_intent(w, actor, Map.put(request, :beacon_id, "missing"))
    assert {:ok, _} = World.tool_intent(w, actor, Map.put(request, :beacon_id, "ruyuan"))
    assert Enum.map(World.beacon_directory(w, @a), &{&1.id, &1.attuned}) == [{"qinglan", false}, {"ruyuan", true}]
  end

  # 拼装件信标（同 2026-11-02 青岚／如园：锚心微格 + 框架微格同属一个 prefab 实例）。用户 2026-11-08：交互对象按 prefab 整体判定。
  # 只测试 VXPD v3：锚心 2×2×2 微格（局部 x/y/z 0..1）+ 框架一层（局部 x 2，y/z 0..1），框架用非锚心实心材料 13。
  defp publish(c, w, name, cells) do
    body = for {{x, y, z}, m} <- cells, into: <<>>, do: <<x::signed-little-32, y::signed-little-32, z::signed-little-32, m::16-little>>
    bytes = <<"VXPD", 3::32-little, length(cells)::32-little, body::binary, 0::32-little, 0::32-little, 0::32-little>>
    File.write!(Path.join([c.root, "prefabs", name]), bytes)
    :ok = World.publish_prefabs(w, Path.join(c.root, "prefabs"))
    :crypto.hash(:sha256, bytes)
  end

  test "拼装件信标：首个命中为本实例框架微格即调谐；另一实例的微格挡在前面仍拒绝", c do
    w = c |> start() |> build()
    core = for x <- 0..1, y <- 0..1, z <- 0..1, do: {{x, y, z}, @anchor}
    frame = for y <- 0..1, z <- 0..1, do: {{2, y, z}, 13}
    station = publish(c, w, "station.vxpd", core ++ frame)
    screen = publish(c, w, "screen.vxpd", for(y <- 0..1, z <- 0..1, do: {{0, y, z}, 13}))
    # 锚点 (40,8,4)：锚心微格 x 40..41、框架 x 42（+X 面在 43/8 = 5.375 m），都在宏格 (5,1,0)，压在地面 y 0 上。
    {:ok, birth} = World.place_prefab(w, station, {40, 8, 4}, 0)
    # 另一实例：屏风微格 x 48（6.0..6.125 m，宏格 (6,1,0)）。
    {:ok, other} = World.place_prefab(w, screen, {48, 8, 4}, 0)
    {:ok, _} = World.beacon_install(w, "s1", %{id: "station", name: "驿站", core: {40, 8, 4}, landing: {7.5, 1.5, 0.5}})
    seq = World.seq(w)

    # 眼 (6.5, 1.1, 0.6) 朝 -X：先打到屏风微格 (48,8,4)；核心中心 (5.0625,1.0625,0.5625) 离角色 < 3 m。
    {:ok, actor, request} = query_tool(w, {6.5, 1.1, 0.6}, {6.5, 1.9, 0.6}, {-1.0, 0.0, 0.0}, @beacon)
    assert {request.micro, request.material, request.owner} == {{48, 8, 4}, 13, {other, 0}}
    assert {:error, :not_an_anchor} = World.tool_intent(w, actor, Map.put(request, :beacon_id, "station"))
    assert World.seq(w) == seq

    # 眼 (5.9, 1.1, 0.6)：在屏风与框架之间，先打到本实例框架微格 (42,8,4)，不是锚心。
    {:ok, actor, request} = query_tool(w, {5.9, 1.1, 0.6}, {5.9, 1.9, 0.6}, {-1.0, 0.0, 0.0}, @beacon)
    assert {request.micro, request.material, request.owner} == {{42, 8, 4}, 13, {birth, 0}}
    assert {:ok, attuned} = World.tool_intent(w, actor, Map.put(request, :beacon_id, "station"))
    assert attuned == seq + 1 and World.seq(w) == attuned
    assert Enum.map(World.beacon_directory(w, @a), &{&1.id, &1.attuned}) == [{"station", true}]
  end

  defp travel(w, message, position, request) do
    key = make_ref()
    send(w, {message, key, %{cid: @a, player: self(), position: position}, request})
    reply = if message == :prepare_beacon, do: :beacon_prepared, else: :beacon_committed
    assert_receive {^reply, ^key, result}, 5_000
    result
  end

  # 数据库日志后端按白名单把元数据编成行（OverlayLog.rows/1）；beacon-20261023 实跑：漏列时重启后信标目录为空。
  test "数据库日志后端的行编码保留信标记录与调谐" do
    txn = %{seq: 7, entries: [], coarse: [], beacons: %{"qinglan" => @qinglan}, beacon_attunements: %{@a => ["qinglan"]}}
    [back] = txn |> VoxelRegion.OverlayLog.rows() |> VoxelRegion.OverlayLog.transactions()
    assert back.beacons == %{"qinglan" => @qinglan}
    assert back.beacon_attunements == %{@a => ["qinglan"]}
  end

  test "维护入口只在锚心石上装、同 key 只装一次；目录给出手算的核心中心与调谐", c do
    w = c |> start() |> build()
    assert {:ok, %{beacon: "qinglan"} = receipt} = World.beacon_install(w, "q1", @qinglan)
    seq = World.seq(w)
    assert {:ok, ^receipt} = World.beacon_install(w, "q1", @qinglan)
    assert World.seq(w) == seq
    assert {:error, :not_an_anchor} = World.beacon_install(w, "bad", %{@ruyuan | core: {84, 4, 4}})
    assert {:ok, _} = World.beacon_install(w, "r1", @ruyuan)

    assert World.beacon_directory(w, @a) == [
             %{id: "qinglan", name: "青岚驿", core: {0.5625, 2.5625, 0.5625}, landing: {0.5, 3.5, 1.5}, attuned: false},
             %{id: "ruyuan", name: "如园", core: {10.5625, 2.5625, 0.5625}, landing: {10.5, 3.5, 1.5}, attuned: false}
           ]
  end

  test "调谐命中身份对应的信标、重复调谐不提交、远了与非锚心拒绝、锚心石挖不动；冷重启后保留", c do
    w = c |> start() |> build()
    {:ok, _} = World.beacon_install(w, "q1", @qinglan)
    {:ok, _} = World.beacon_install(w, "r1", @ruyuan)

    assert {:error, :not_an_anchor} = use_tool(w, {2.5, 1.5, 0.5}, {2.5, 1.0, 0.5}, {0.0, -1.0, 0.0}, @beacon)
    assert {:error, :too_far} = use_tool(w, {6.5, 2.5, 0.5}, {6.5, 1.9, 0.5}, {-1.0, 0.0, 0.0}, @beacon)
    assert {:ok, seq} = attune(w, 0)
    assert seq == World.seq(w)
    assert {:ok, ^seq} = attune(w, 0)
    assert World.seq(w) == seq
    assert {:error, :ineffective_tool} = use_tool(w, {2.5, 2.5, 0.5}, {2.5, 1.9, 0.5}, {-1.0, 0.0, 0.0}, @pick)

    attuned = fn w -> for e <- World.beacon_directory(w, @a), do: {e.id, e.attuned} end
    assert attuned.(w) == [{"qinglan", true}, {"ruyuan", false}]
    assert World.beacon_directory(w, 2002) |> Enum.map(& &1.attuned) == [false, false]

    w = restart(c)
    assert attuned.(w) == [{"qinglan", true}, {"ruyuan", false}]
  end

  test "相邻信标按命中 B 调谐，B 失效后的已按下请求不转交更近的 A", c do
    w = c |> start() |> build()
    b = %{@ruyuan | core: {20, 20, 4}, landing: {2.5, 3.5, 1.5}}
    {:ok, _} = World.apply_edits(w, [{{2, 2, 0}, @anchor}])
    {:ok, _} = World.beacon_install(w, "q1", @qinglan)
    {:ok, _} = World.beacon_install(w, "r1", b)
    # 角色在 A 与 B 之间且更近 A，朝 +X 只命中 B；两核心均在 3 m 内。
    {:ok, actor, request} = query_tool(w, {1.25, 2.5, 0.5}, {1.25, 1.9, 0.5}, {1.0, 0.0, 0.0}, @beacon)
    request = Map.put(request, :beacon_id, "ruyuan")
    assert {:ok, _} = World.tool_intent(w, actor, request)
    assert Enum.map(World.beacon_directory(w, @a), &{&1.id, &1.attuned}) == [{"qinglan", false}, {"ruyuan", true}]

    {:ok, _} = World.apply_edits(w, [{{2, 2, 0}, 0}])
    seq = World.seq(w)
    assert {:error, :no_target} = World.tool_intent(w, actor, request)
    assert World.seq(w) == seq
    assert Enum.map(World.beacon_directory(w, @a), &{&1.id, &1.attuned}) == [{"qinglan", false}, {"ruyuan", true}]
  end

  test "出发：开始校验可达、调谐与完好，读条按距离；结束只认目的完好；核心挖掉即失效", c do
    w = c |> start() |> build()
    {:ok, _} = World.beacon_install(w, "q1", @qinglan)
    {:ok, _} = World.beacon_install(w, "r1", @ruyuan)
    {:ok, _} = attune(w, 0)
    near_q = {2.5, 1.9, 0.5}
    go = %{from: "qinglan", to: "ruyuan"}

    assert {:error, :not_attuned} = travel(w, :prepare_beacon, near_q, go)
    {:ok, _} = attune(w, 10)
    assert {:ok, windup} = travel(w, :prepare_beacon, near_q, go)
    assert_in_delta windup, 3.01, 1.0e-9
    assert {:error, :too_far} = travel(w, :prepare_beacon, {5.5, 1.9, 0.5}, go)
    assert {:error, :same_beacon} = travel(w, :prepare_beacon, near_q, %{go | to: "qinglan"})
    assert {:error, :unknown_beacon} = travel(w, :prepare_beacon, near_q, %{go | to: "nowhere"})
    assert {:ok, {10.5, 3.5, 1.5}} = travel(w, :commit_beacon, near_q, go)

    {:ok, _} = World.apply_edits(w, [{{10, 2, 0}, 0}])
    assert {:error, :beacon_lost} = travel(w, :commit_beacon, near_q, go)
    assert {:error, :beacon_lost} = travel(w, :prepare_beacon, near_q, go)
    assert {:error, :beacon_lost} = travel(w, :prepare_beacon, {12.5, 1.9, 0.5}, %{from: "ruyuan", to: "qinglan"})
  end

  # 回归（2026-12-05 信标传送）：目的地如园整树退休后，每次出发都要在读条开始前冷装 13 s。信标核心闭包是常驻需求：
  # 其余需求全部释放后显式维护（不等工作集窗口）仍保留两座核心所在页，同时照常退休无需求的远处页。
  # 手算：核心宏格 (0,2,0) 与 (10,2,0) 都在 L0 页 {0,0,0}；宏格 (1282,129,-127) 在 L0 页 {20,2,-2}。
  test "信标核心读取闭包常驻：其余需求释放后显式维护只退休非信标页", c do
    w = c |> start() |> build()
    {:ok, _} = World.beacon_install(w, "q1", @qinglan)
    {:ok, _} = World.beacon_install(w, "r1", @ruyuan)
    {:ok, _} = World.apply_edits(w, [{{1282, 129, -127}, @stone}])
    assert :ok = World.compact(w)

    status = World.maintain_residency(w)
    state = :sys.get_state(w)
    assert status.status == :ready
    assert VoxelRegion.World.Pages.resident?(state, {0, {0, 0, 0}})
    refute VoxelRegion.World.Pages.resident?(state, {0, {20, 2, -2}})
    assert status.reasons[:beacons] > 0
  end

  # 开发期部署开关（用户 2026-10-30）：未到访的角色也视为已调谐全部信标，不写调谐账；其余校验照旧。
  test "全员已调谐开关：未到访角色目录全为已调谐、可直接出发，不写调谐账；距离与完好校验照旧", c do
    w = c |> start(beacons_all_attuned: true) |> build()
    {:ok, _} = World.beacon_install(w, "q1", @qinglan)
    {:ok, _} = World.beacon_install(w, "r1", @ruyuan)
    seq = World.seq(w)
    near_q = {2.5, 1.9, 0.5}
    go = %{from: "qinglan", to: "ruyuan"}

    assert World.beacon_directory(w, @a) |> Enum.map(& &1.attuned) == [true, true]
    assert {:ok, windup} = travel(w, :prepare_beacon, near_q, go)
    assert_in_delta windup, 3.01, 1.0e-9
    assert {:ok, {10.5, 3.5, 1.5}} = travel(w, :commit_beacon, near_q, go)
    assert World.seq(w) == seq
    assert {:error, :too_far} = travel(w, :prepare_beacon, {5.5, 1.9, 0.5}, go)
    {:ok, _} = World.apply_edits(w, [{{10, 2, 0}, 0}])
    assert {:error, :beacon_lost} = travel(w, :prepare_beacon, near_q, go)
  end
end
