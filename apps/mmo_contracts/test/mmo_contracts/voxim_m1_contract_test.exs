defmodule MmoContracts.VoximM1ContractTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Session.Codec
  alias MmoContracts.{Session, Movement, Voxel}
  @root System.get_env("VOXIM_M1_ROOT") || Path.expand("../../../../../Voxim/Docs/M1", __DIR__)
  Code.require_file(Path.join(@root, "tools/capture_movement_wire.exs"))

  # 历史双方样本保持冻结；Hello 55 新增 SessionStart/Transfer timeline_origin_us 与运动学 SolidCollider/SolidOp；
  # Hello 56 新增经济 E4 阵营声望/费率/金库与打包合约控制帧（kind 30..33）；
  # Hello 57 升级 voxim-blocking-v3 表面响应表与每材质 surface_class（动量切片 4）；
  # Hello 58 新增对话密语 channel 字段（Say/Speech）与 NPC 状态投影（kind 34）。
  @fixtures Path.join(@root, "fixtures/movement-wire-v43")
  @v42 Path.join(@root, "fixtures/movement-wire-v42")
  @v50 Path.join(@root, "fixtures/movement-wire-v50")
  @v51 Path.join(@root, "fixtures/movement-wire-v51")
  @v52 Path.join(@root, "fixtures/movement-wire-v52")
  @v53 Path.join(@root, "fixtures/movement-wire-v53")
  @v54 Path.join(@root, "fixtures/movement-wire-v54")
  @v55 Path.join(@root, "fixtures/movement-wire-v55")
  @v56 Path.join(@root, "fixtures/movement-wire-v56")
  @v57 Path.join(@root, "fixtures/movement-wire-v57")
  @v58 Path.join(@root, "fixtures/movement-wire-v58")

  defp replace(bytes, offset, value) do
    <<prefix::binary-size(^offset), _::binary-size(byte_size(^value)), rest::binary>> = bytes
    prefix <> value <> rest
  end

  defp packet(name) do
    {_, domain, value} = Enum.find(VoximM1Vectors.vectors(), &(elem(&1, 0) == name))
    {:ok, bytes} = VoximM1Vectors.encode(domain, value)
    {domain, value, bytes}
  end

  test "M1 rejects an unsupported envelope version at the network boundary" do
    assert Codec.decode(<<255, 0, 2, 1, 6, 0, 0, 0, 16, 0::128>>) ==
             {:error, :invalid_m1_message}
  end

  test "fixed slot scenarios share decoded data with S1 without a contracts slot runtime" do
    scenarios = Jason.decode!(File.read!(Path.join(@fixtures, "input-slot-scenarios.json")))
    assert scenarios["origin_tick"] == 100

    for scenario <- scenarios["scenarios"], event <- scenario["events"] do
      case event do
        %{"packet" => name} ->
          assert {:ok, %Movement.InputBatch{} = batch} =
                   Movement.Codec.decode(File.read!(Path.join(@fixtures, "elixir_#{name}.bin")))

          if name == "input_old_epoch" do
            assert batch.identity.session_epoch != VoximM1Vectors.identity().session_epoch
          else
            assert batch.identity == VoximM1Vectors.identity()
          end

        %{"ack" => name} ->
          assert {:ok, %Movement.OwnerAck{} = ack} =
                   Movement.Codec.decode(File.read!(Path.join(@fixtures, "elixir_#{name}.bin")))

          assert ack.server_tick == event["server_tick"]
          assert ack.processed_input_seq == event["expected_processed_input_seq"]
          assert ack.substituted_through_seq == event["expected_substituted_through_seq"]
      end
    end
  end

  test "profile identity helper exists before consumers implement identity" do
    assert byte_size(Codec.encode_profile(VoximM1Vectors.profile())) == 154

    # 独立 Python struct.pack('>19dH') + sha256("voxim-profile-v2\n" || profile || blocking_hash) 算出。
    assert Base.encode16(
             Codec.profile_id(VoximM1Vectors.profile(), VoximM1Vectors.blocking_hash()),
             case: :lower
           ) ==
             "3f500289511b3b112e428b5e5b3724d4f4dd581dc2cdbd332e6a74283b41c0ea"
  end

  test "非 Hello/Profile/Solids 消息仍消费实际双方冻结样本并逐字节相等" do
    for {name, domain, value} <- VoximM1Vectors.vectors(),
        name not in [
          "hello",
          "session_start",
          "profile_order",
          "collision_applied",
          "canonical_bootstrap"
        ],
        producer <- ["elixir", "ue"] do
      golden = File.read!(Path.join(@fixtures, "#{producer}_#{name}.bin"))
      assert {:ok, ^value} = VoximM1Vectors.decode(domain, golden)
      assert {:ok, ^golden} = VoximM1Vectors.encode(domain, value)
    end
  end

  test "历史双方 v42..v58 Hello、旧 SessionStart 与旧 Voxel solids 帧拒绝；Hello 59 匹配 v2 profile_id" do
    {1, value, current} = packet("hello")
    assert value.protocol_version == 59
    assert {:ok, ^value} = Codec.decode(current)

    for {version, fixtures} <- [
          {42, @v42},
          {43, @fixtures},
          {50, @v50},
          {51, @v51},
          {52, @v52},
          {53, @v53},
          {54, @v54},
          {55, @v55},
          {56, @v56},
          {57, @v57},
          {58, @v58}
        ],
        File.dir?(fixtures),
        producer <- ["elixir", "ue"] do
      old = File.read!(Path.join(fixtures, "#{producer}_hello.bin"))
      assert binary_part(old, 9, 2) == <<version::16>>
      assert {:error, :invalid_m1_message} = Codec.decode(old)

      if version in [57, 58] do
        # Hello 59 只改变 Hello 帧本身的 protocol_version。
        assert replace(old, 9, <<59::16>>) == current
      end
    end

    # 旧 122 B / 285 B SessionStart 与旧版 60 B 或无 solids 的 Voxel 帧在当前解码器上必须显式拒绝。
    for producer <- ["elixir", "ue"] do
      for fixtures <- [@fixtures, @v53, @v54], File.dir?(fixtures) do
        old_start = File.read!(Path.join(fixtures, "#{producer}_session_start.bin"))
        assert {:error, :invalid_m1_message} = Codec.decode(old_start)
      end

      for fixtures <- [@v52, @v53, @v54], File.dir?(fixtures) do
        old_applied = File.read!(Path.join(fixtures, "#{producer}_collision_applied.bin"))
        assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(old_applied)

        old_boot = File.read!(Path.join(fixtures, "#{producer}_canonical_bootstrap.bin"))
        assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(old_boot)
      end
    end

    # 保持历史样本不变，用最新快照对拍全部非 Hello 矢量与 profile/profile_id。
    cond do
      File.dir?(@v58) ->
        for {name, domain, value} <- VoximM1Vectors.vectors(),
            name != "hello",
            producer <- ["elixir", "ue"] do
          golden = File.read!(Path.join(@v58, "#{producer}_#{name}.bin"))
          assert {:ok, ^value} = VoximM1Vectors.decode(domain, golden)
          assert {:ok, ^golden} = VoximM1Vectors.encode(domain, value)
        end

        for producer <- ["elixir", "ue"] do
          assert Codec.encode_profile(VoximM1Vectors.profile()) ==
                   File.read!(Path.join(@v58, "#{producer}_profile.bin"))

          assert Codec.profile_id(VoximM1Vectors.profile(), VoximM1Vectors.blocking_hash()) ==
                   File.read!(Path.join(@v58, "#{producer}_profile_id.bin"))
        end

      File.dir?(@v57) ->
        for {name, domain, value} <- VoximM1Vectors.vectors(),
            name != "hello",
            producer <- ["elixir", "ue"] do
          golden = File.read!(Path.join(@v57, "#{producer}_#{name}.bin"))
          assert {:ok, ^value} = VoximM1Vectors.decode(domain, golden)
          assert {:ok, ^golden} = VoximM1Vectors.encode(domain, value)
        end

        for producer <- ["elixir", "ue"] do
          assert Codec.encode_profile(VoximM1Vectors.profile()) ==
                   File.read!(Path.join(@v57, "#{producer}_profile.bin"))

          assert Codec.profile_id(VoximM1Vectors.profile(), VoximM1Vectors.blocking_hash()) ==
                   File.read!(Path.join(@v57, "#{producer}_profile_id.bin"))
        end

      File.dir?(@v56) ->
        for {name, domain, value} <- VoximM1Vectors.vectors(),
            name != "hello",
            producer <- ["elixir", "ue"] do
          golden = File.read!(Path.join(@v56, "#{producer}_#{name}.bin"))
          assert {:ok, ^value} = VoximM1Vectors.decode(domain, golden)
          assert {:ok, ^golden} = VoximM1Vectors.encode(domain, value)
        end

        for producer <- ["elixir", "ue"] do
          assert Codec.encode_profile(VoximM1Vectors.profile()) ==
                   File.read!(Path.join(@v56, "#{producer}_profile.bin"))

          assert Codec.profile_id(VoximM1Vectors.profile(), VoximM1Vectors.blocking_hash()) ==
                   File.read!(Path.join(@v56, "#{producer}_profile_id.bin"))
        end

      true ->
        prev = if File.dir?(@v55), do: @v55, else: @v54

        for {name, domain, value} <- VoximM1Vectors.vectors(),
            name not in [
              "hello",
              "session_start",
              "profile_order",
              "collision_applied",
              "canonical_bootstrap"
            ],
            producer <- ["elixir", "ue"] do
          golden = File.read!(Path.join(prev, "#{producer}_#{name}.bin"))
          assert {:ok, ^value} = VoximM1Vectors.decode(domain, golden)
          assert {:ok, ^golden} = VoximM1Vectors.encode(domain, value)
        end

        for producer <- ["elixir", "ue"] do
          assert Codec.encode_profile(VoximM1Vectors.profile()) ==
                   File.read!(Path.join(prev, "#{producer}_profile.bin"))

          assert Codec.profile_id(VoximM1Vectors.profile(), VoximM1Vectors.blocking_hash()) ==
                   File.read!(Path.join(prev, "#{producer}_profile_id.bin"))
        end
    end
  end

  test "Hello 55 SessionStart (293 B) 与 Transfer (135 B) timeline_origin_us 往返且拒绝截断与尾随字节" do
    {1, base_start, base_start_bytes} = packet("session_start")
    assert base_start.timeline_origin_us == 0
    assert byte_size(base_start_bytes) == 9 + 293
    assert binary_part(base_start_bytes, 9 + 285, 8) == <<0::unsigned-big-64>>
    assert {:ok, ^base_start} = Codec.decode(base_start_bytes)

    for origin_us <- [0, 1_764_720_000_123_456, 0xFFFF_FFFF_FFFF_FFFF] do
      msg = %{base_start | timeline_origin_us: origin_us}
      {:ok, bytes} = Codec.encode(msg)
      assert byte_size(bytes) == 9 + 293
      assert binary_part(bytes, 9 + 285, 8) == <<origin_us::unsigned-big-64>>
      assert {:ok, ^msg} = Codec.decode(bytes)
    end

    # 截断为旧 285 B 载荷（声明长度同步改 285）或尾部多 1 B 均拒绝。
    old_body = binary_part(base_start_bytes, 9, 285)

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<255, 1::16, 1, 3, 285::32, old_body::binary>>)

    extra_body = binary_part(base_start_bytes, 9, 293) <> <<0>>

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<255, 1::16, 1, 3, 294::32, extra_body::binary>>)

    assert {:error, :invalid_m1_message} =
             Codec.decode(binary_part(base_start_bytes, 0, byte_size(base_start_bytes) - 1))

    assert {:error, :invalid_m1_message} = Codec.decode(base_start_bytes <> <<0>>)

    # Transfer: 24(id) + 24(next_id) + 8(cut_tick) + 4(processed_input_seq) + 8(txn_seq) + 8(rev) + 51(state) + 8(origin_us) = 135 B
    id = VoximM1Vectors.identity()
    next_id = %{id | session_epoch: id.session_epoch + 1, scene_id: id.scene_id + 1}

    base_transfer = %Session.Transfer{
      identity: id,
      next_identity: next_id,
      cut_tick: 250,
      processed_input_seq: 12,
      transaction_seq: 0x2233445566778899,
      collision_revision: 9,
      state: VoximM1Vectors.state()
    }

    assert base_transfer.timeline_origin_us == 0
    {:ok, base_transfer_bytes} = Codec.encode(base_transfer)
    assert byte_size(base_transfer_bytes) == 9 + 135
    assert binary_part(base_transfer_bytes, 9 + 127, 8) == <<0::unsigned-big-64>>
    assert {:ok, ^base_transfer} = Codec.decode(base_transfer_bytes)

    for origin_us <- [0, 1_764_720_000_654_321, 0xFFFF_FFFF_FFFF_FFFF] do
      msg = %{base_transfer | timeline_origin_us: origin_us}
      {:ok, bytes} = Codec.encode(msg)
      assert byte_size(bytes) == 9 + 135
      assert binary_part(bytes, 9 + 127, 8) == <<origin_us::unsigned-big-64>>
      assert {:ok, ^msg} = Codec.decode(bytes)
    end

    old_transfer_body = binary_part(base_transfer_bytes, 9, 127)

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<255, 1::16, 1, 11, 127::32, old_transfer_body::binary>>)

    extra_transfer_body = binary_part(base_transfer_bytes, 9, 135) <> <<0>>

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<255, 1::16, 1, 11, 136::32, extra_transfer_body::binary>>)

    assert {:error, :invalid_m1_message} =
             Codec.decode(binary_part(base_transfer_bytes, 0, byte_size(base_transfer_bytes) - 1))

    assert {:error, :invalid_m1_message} = Codec.decode(base_transfer_bytes <> <<0>>)
  end

  test "Hello 55 运动学 SolidCollider / SolidOp (:static 61B / :linear 101B / :revolute 141B) 逐字节往返与双端严格校验" do
    {3, applied, applied_bytes} = packet("collision_applied")
    assert {:ok, ^applied} = Voxel.Codec.decode_m1(applied_bytes)
    assert length(applied.solid_ops) == 2

    # 1. 手写黄金 LE 字节精确校验三种 motion_kind 的载荷尺寸与布局。
    {:ok, empty_applied_bytes} = Voxel.Codec.encode_m1(%{applied | solid_ops: []})

    op_remove = %Voxel.SolidOp{op: :remove, seq: 1000, n: 1}

    op_static = %Voxel.SolidOp{
      op: :set,
      seq: 1001,
      n: 0,
      center_m: {4.0, 2.25, -3.5},
      half_m: {0.25, 1.25, 1.5},
      motion_kind: :static
    }

    op_linear = %Voxel.SolidOp{
      op: :set,
      seq: 1002,
      n: 0,
      center_m: {1.0, 10.5, -2.0},
      half_m: {1.5, 0.25, 1.5},
      motion_kind: :linear,
      vel_mps: {36.0, 48.0, 0.0},
      t0_us: 1_000_000,
      t1_us: 2_500_000
    }

    inv_sqrt2 = 1.0 / :math.sqrt(2.0)

    op_revolute = %Voxel.SolidOp{
      op: :set,
      seq: 1003,
      n: 2,
      center_m: {5.0, 3.0, -1.0},
      half_m: {0.2, 1.5, 2.0},
      motion_kind: :revolute,
      arm_m: {0.0, 0.0, 2.0},
      axis: {inv_sqrt2, inv_sqrt2, 0.0},
      angle0_rad: -1.5,
      omega_rad_s: 3.141592653589793,
      t0_us: 3_000_000,
      t1_us: 3_000_000
    }

    expected_ops_bin =
      <<0::8, 1000::unsigned-little-64, 1::unsigned-little-32>> <>
        <<1::8, 1001::unsigned-little-64, 0::unsigned-little-32, 4.0::float-little-64,
          2.25::float-little-64, -3.5::float-little-64, 0.25::float-little-64,
          1.25::float-little-64, 1.5::float-little-64, 0::8>> <>
        <<1::8, 1002::unsigned-little-64, 0::unsigned-little-32, 1.0::float-little-64,
          10.5::float-little-64, -2.0::float-little-64, 1.5::float-little-64,
          0.25::float-little-64, 1.5::float-little-64, 1::8, 36.0::float-little-64,
          48.0::float-little-64, 0.0::float-little-64, 1_000_000::unsigned-little-64,
          2_500_000::unsigned-little-64>> <>
        <<1::8, 1003::unsigned-little-64, 2::unsigned-little-32, 5.0::float-little-64,
          3.0::float-little-64, -1.0::float-little-64, 0.2::float-little-64, 1.5::float-little-64,
          2.0::float-little-64, 2::8, 0.0::float-little-64, 0.0::float-little-64,
          2.0::float-little-64, inv_sqrt2::float-little-64, inv_sqrt2::float-little-64,
          0.0::float-little-64, -1.5::float-little-64, 3.141592653589793::float-little-64,
          3_000_000::unsigned-little-64, 3_000_000::unsigned-little-64>>

    # 13 (remove) + 62 (static) + 102 (linear) + 142 (revolute) = 319 B
    assert byte_size(expected_ops_bin) == 13 + 62 + 102 + 142

    kinematic_applied = %{applied | solid_ops: [op_remove, op_static, op_linear, op_revolute]}
    {:ok, kinematic_applied_bytes} = Voxel.Codec.encode_m1(kinematic_applied)
    assert byte_size(kinematic_applied_bytes) == byte_size(empty_applied_bytes) + 319

    assert binary_part(kinematic_applied_bytes, byte_size(empty_applied_bytes), 319) ==
             expected_ops_bin

    assert {:ok, ^kinematic_applied} = Voxel.Codec.decode_m1(kinematic_applied_bytes)

    # 2. CanonicalBootstrap 与 CollisionWindow 的三类 SolidCollider 精确尺寸与往返。
    solid_static = %Voxel.SolidCollider{
      seq: 1001,
      n: 0,
      center_m: {4.0, 2.25, -3.5},
      half_m: {0.25, 1.25, 1.5}
    }

    solid_linear = %Voxel.SolidCollider{
      seq: 1002,
      n: 1,
      center_m: {0.0, 5.0, 0.0},
      half_m: {2.0, 0.25, 2.0},
      motion_kind: :linear,
      vel_mps: {0.0, 3.0, 0.0},
      t0_us: 10_000,
      t1_us: 2_010_000
    }

    solid_revolute = %Voxel.SolidCollider{
      seq: 1003,
      n: 0,
      center_m: {-2.0, 1.5, 4.0},
      half_m: {1.0, 1.2, 0.15},
      motion_kind: :revolute,
      arm_m: {1.0, 0.0, 0.0},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 100.0,
      omega_rad_s: -20.0,
      t0_us: 50_000,
      t1_us: 1_550_000
    }

    boot = VoximM1Vectors.bootstrap()
    {:ok, empty_boot_bytes} = Voxel.Codec.encode_m1(%{boot | solids: []})
    kinematic_boot = %{boot | solids: [solid_static, solid_linear, solid_revolute]}
    {:ok, kinematic_boot_bytes} = Voxel.Codec.encode_m1(kinematic_boot)
    assert byte_size(kinematic_boot_bytes) == byte_size(empty_boot_bytes) + 61 + 101 + 141
    assert {:ok, ^kinematic_boot} = Voxel.Codec.decode_m1(kinematic_boot_bytes)

    window = %Voxel.CollisionWindow{
      identity: boot.identity,
      apply_tick: 0x100000123,
      content_version: boot.content_version,
      collision_revision: boot.collision_revision,
      transaction_seq: boot.transaction_seq,
      l0_min: boot.l0_min,
      l0_max_exclusive: boot.l0_max_exclusive,
      travel_min_m: boot.travel_min_m,
      travel_max_exclusive_m: boot.travel_max_exclusive_m,
      regions: boot.regions,
      solids: [solid_static, solid_linear, solid_revolute]
    }

    {:ok, empty_window_bytes} = Voxel.Codec.encode_m1(%{window | solids: []})
    {:ok, window_bytes} = Voxel.Codec.encode_m1(window)
    assert byte_size(window_bytes) == byte_size(empty_window_bytes) + 61 + 101 + 141
    assert {:ok, ^window} = Voxel.Codec.decode_m1(window_bytes)

    # 3. 编码端严格拒收：乱序、重复、seq=0、half<=0、未知 motion_kind、t1<t0、|vel|>60、|omega|>20、|angle0|>100、非单位 axis。
    bad_ops = [
      Enum.reverse(applied.solid_ops),
      [hd(applied.solid_ops), hd(applied.solid_ops)],
      [%Voxel.SolidOp{op: :remove, seq: 0, n: 0}],
      [%Voxel.SolidOp{op: :remove, seq: 1, n: -1}],
      [%{op_static | half_m: {0.0, 1.0, 1.0}}],
      [%{op_static | half_m: {1.0, -0.5, 1.0}}],
      [%{op_static | motion_kind: :bogus}],
      [%{op_linear | t0_us: 200, t1_us: 199}],
      [%{op_linear | vel_mps: {60.001, 0.0, 0.0}}],
      [%{op_linear | vel_mps: {40.0, 40.0, 40.0}}],
      [%{op_revolute | t0_us: 200, t1_us: 199}],
      [%{op_revolute | omega_rad_s: 20.001}],
      [%{op_revolute | omega_rad_s: -20.001}],
      [%{op_revolute | angle0_rad: 100.001}],
      [%{op_revolute | angle0_rad: -100.001}],
      [%{op_revolute | axis: {0.0, 0.0, 0.0}}],
      [%{op_revolute | axis: {2.0, 0.0, 0.0}}],
      [%{op_revolute | axis: {1.002, 0.0, 0.0}}]
    ]

    for ops <- bad_ops do
      assert_raise ArgumentError, fn -> Voxel.Codec.encode_m1(%{applied | solid_ops: ops}) end
    end

    bad_solids = [
      Enum.reverse(boot.solids),
      [hd(boot.solids), hd(boot.solids)],
      [%{solid_static | seq: 0}],
      [%{solid_static | half_m: {0.25, 0.0, 1.5}}],
      [%{solid_static | half_m: {0.25, 1.25, -0.1}}],
      [%{solid_static | motion_kind: :bogus}],
      [%{solid_linear | t0_us: 500, t1_us: 499}],
      [%{solid_linear | vel_mps: {-60.001, 0.0, 0.0}}],
      [%{solid_linear | vel_mps: {40.0, 40.0, 40.0}}],
      [%{solid_revolute | t0_us: 500, t1_us: 499}],
      [%{solid_revolute | omega_rad_s: 20.1}],
      [%{solid_revolute | angle0_rad: 100.1}],
      [%{solid_revolute | axis: {0.0, 0.0, 0.0}}],
      [%{solid_revolute | axis: {2.0, 0.0, 0.0}}]
    ]

    for solids <- bad_solids do
      assert_raise ArgumentError, fn -> Voxel.Codec.encode_m1(%{boot | solids: solids}) end
      assert_raise ArgumentError, fn -> Voxel.Codec.encode_m1(%{window | solids: solids}) end
    end

    # 4. 解码端严格拒收（直接构造原始线字节，验证边界解析器不依赖编码器自律）。
    build_applied_raw = fn count, ops_bin ->
      prefix = binary_part(empty_applied_bytes, 9, byte_size(empty_applied_bytes) - 9 - 4)
      body = <<prefix::binary, count::unsigned-big-32, ops_bin::binary>>
      <<255, 1::16, 3, 1, byte_size(body)::32, body::binary>>
    end

    build_boot_raw = fn count, solids_bin ->
      prefix = binary_part(empty_boot_bytes, 9, byte_size(empty_boot_bytes) - 9 - 4)
      body = <<prefix::binary, count::unsigned-big-32, solids_bin::binary>>
      <<255, 1::16, 3, 2, byte_size(body)::32, body::binary>>
    end

    static_raw = fn seq, n, {hx, hy, hz}, kind ->
      <<seq::unsigned-little-64, n::unsigned-little-32, 0.0::float-little-64,
        1.0::float-little-64, 0.0::float-little-64, hx::float-little-64, hy::float-little-64,
        hz::float-little-64, kind::8>>
    end

    linear_raw = fn seq, n, {vx, vy, vz}, t0, t1 ->
      static_raw.(seq, n, {1.0, 1.0, 1.0}, 1) <>
        <<vx::float-little-64, vy::float-little-64, vz::float-little-64, t0::unsigned-little-64,
          t1::unsigned-little-64>>
    end

    revolute_raw = fn seq, n, {ax, ay, az}, angle0, omega, t0, t1 ->
      static_raw.(seq, n, {1.0, 1.0, 1.0}, 2) <>
        <<1.0::float-little-64, 0.0::float-little-64, 0.0::float-little-64, ax::float-little-64,
          ay::float-little-64, az::float-little-64, angle0::float-little-64,
          omega::float-little-64, t0::unsigned-little-64, t1::unsigned-little-64>>
    end

    nan_le = <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x7F>>
    pos_inf_le = <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x7F>>
    neg_inf_le = <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0xFF>>

    raw_invalid_solids = [
      # seq=0
      {1, static_raw.(0, 0, {1.0, 1.0, 1.0}, 0)},
      # half <= 0
      {1, static_raw.(10, 0, {0.0, 1.0, 1.0}, 0)},
      {1, static_raw.(10, 0, {1.0, -0.5, 1.0}, 0)},
      # motion_kind = 3 / 255
      {1, static_raw.(10, 0, {1.0, 1.0, 1.0}, 3)},
      {1, static_raw.(10, 0, {1.0, 1.0, 1.0}, 255)},
      # 乱序与重复 {seq, n}
      {2, static_raw.(20, 0, {1.0, 1.0, 1.0}, 0) <> static_raw.(10, 0, {1.0, 1.0, 1.0}, 0)},
      {2, static_raw.(10, 1, {1.0, 1.0, 1.0}, 0) <> static_raw.(10, 1, {1.0, 1.0, 1.0}, 0)},
      # linear: t1 < t0, |vel| > 60, huge float overflow check, truncated
      {1, linear_raw.(10, 0, {1.0, 0.0, 0.0}, 500, 499)},
      {1, linear_raw.(10, 0, {60.001, 0.0, 0.0}, 100, 200)},
      {1, linear_raw.(10, 0, {40.0, 40.0, 40.0}, 100, 200)},
      {1, linear_raw.(10, 0, {1.0e200, 0.0, 0.0}, 100, 200)},
      {1, binary_part(linear_raw.(10, 0, {1.0, 0.0, 0.0}, 100, 200), 0, 100)},
      # revolute: t1 < t0, non-unit axis, |omega| > 20, |angle0| > 100, truncated
      {1, revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 0.0, 1.0, 500, 499)},
      {1, revolute_raw.(10, 0, {0.0, 0.0, 0.0}, 0.0, 1.0, 100, 200)},
      {1, revolute_raw.(10, 0, {2.0, 0.0, 0.0}, 0.0, 1.0, 100, 200)},
      {1, revolute_raw.(10, 0, {1.002, 0.0, 0.0}, 0.0, 1.0, 100, 200)},
      {1, revolute_raw.(10, 0, {1.0e200, 0.0, 0.0}, 0.0, 1.0, 100, 200)},
      {1, revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 0.0, 20.001, 100, 200)},
      {1, revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 0.0, -20.001, 100, 200)},
      {1, revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 100.001, 1.0, 100, 200)},
      {1, revolute_raw.(10, 0, {0.0, 1.0, 0.0}, -100.001, 1.0, 100, 200)},
      {1, binary_part(revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 0.0, 1.0, 100, 200), 0, 140)},
      # NaN / +Inf / -Inf in prefix, linear vel, revolute axis/omega
      {1, replace(static_raw.(10, 0, {1.0, 1.0, 1.0}, 0), 12, nan_le)},
      {1, replace(static_raw.(10, 0, {1.0, 1.0, 1.0}, 0), 36, pos_inf_le)},
      {1, replace(static_raw.(10, 0, {1.0, 1.0, 1.0}, 0), 52, neg_inf_le)},
      {1, replace(linear_raw.(10, 0, {1.0, 0.0, 0.0}, 100, 200), 61, nan_le)},
      {1, replace(linear_raw.(10, 0, {1.0, 0.0, 0.0}, 100, 200), 69, pos_inf_le)},
      {1, replace(revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 0.0, 1.0, 100, 200), 85, nan_le)},
      {1, replace(revolute_raw.(10, 0, {0.0, 1.0, 0.0}, 0.0, 1.0, 100, 200), 109, neg_inf_le)}
    ]

    for {count, raw_bin} <- raw_invalid_solids do
      assert {:error, :invalid_m1_message} =
               Voxel.Codec.decode_m1(build_boot_raw.(count, raw_bin))

      if count == 1 do
        assert {:error, :invalid_m1_message} =
                 Voxel.Codec.decode_m1(build_applied_raw.(1, <<1::8, raw_bin::binary>>))
      end
    end

    # 非法 SolidOp op=2 与 remove seq=0
    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(
               build_applied_raw.(1, <<2::8, 10::unsigned-little-64, 0::unsigned-little-32>>)
             )

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(
               build_applied_raw.(1, <<0::8, 0::unsigned-little-64, 0::unsigned-little-32>>)
             )
  end

  test "Hello 51 Movement.Impulse 65 B 载荷往返且拒绝零冲量、非法 source_kind 与 NaN" do
    id = VoximM1Vectors.identity()

    for source_kind <- 0..3 do
      msg = %Movement.Impulse{
        identity: id,
        apply_tick: 120,
        impulse_seq: source_kind + 1,
        impulse_ns: {300.0, 120.5, -45.25},
        source_kind: source_kind
      }

      {:ok, bytes} = Movement.Codec.encode(msg)
      bin = IO.iodata_to_binary(bytes)
      assert byte_size(bin) == 9 + 65
      assert {:ok, ^msg} = Movement.Codec.decode(bin)
    end

    # 零冲量、apply_tick=0、impulse_seq=0、source_kind=4 全部拒绝
    {:ok, valid} =
      Movement.Codec.encode(%Movement.Impulse{
        identity: id,
        apply_tick: 120,
        impulse_seq: 1,
        impulse_ns: {1.0, 0.0, 0.0},
        source_kind: 0
      })

    valid = IO.iodata_to_binary(valid)
    zero_j = replace(valid, 9 + 40, <<0.0::float-64, 0.0::float-64, 0.0::float-64>>)
    nan_j = replace(valid, 9 + 40, <<0x7FF8000000000000::64>>)
    bad_kind = replace(valid, 9 + 64, <<4>>)
    zero_tick = replace(valid, 9 + 24, <<0::64>>)
    zero_seq = replace(valid, 9 + 32, <<0::64>>)

    for bad <- [zero_j, nan_j, bad_kind, zero_tick, zero_seq] do
      assert {:error, :invalid_m1_message} = Movement.Codec.decode(bad)
    end
  end

  test "every envelope rejects truncation extra bytes and wrong framing fields" do
    for {_name, domain, value} <- VoximM1Vectors.vectors() do
      {:ok, bytes} = VoximM1Vectors.encode(domain, value)

      for invalid <- [
            binary_part(bytes, 0, byte_size(bytes) - 1),
            bytes <> <<0>>,
            replace(bytes, 1, <<0, 2>>),
            replace(bytes, 3, <<4>>),
            replace(bytes, 4, <<255>>),
            replace(bytes, 5, <<0xFFFFFFFF::32>>)
          ] do
        assert {:error, :invalid_m1_message} = VoximM1Vectors.decode(domain, invalid)
      end
    end
  end

  test "state admits finite negative values and preserves both zero signs while all network f64 reject nonfinite" do
    {1, value, bytes} = packet("session_start")
    assert {:ok, ^value} = Codec.decode(bytes)
    assert binary_part(bytes, 121, 8) == <<0x8000000000000000::64>>
    assert binary_part(bytes, 129, 8) == <<0::64>>

    for offset <- Enum.map(0..5, &(89 + 8 * &1)) ++ Enum.map(0..18, &(140 + 8 * &1)),
        bad <- [0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000001] do
      assert {:error, :invalid_m1_message} = Codec.decode(replace(bytes, offset, <<bad::64>>))
    end

    {3, _, bootstrap} = packet("canonical_bootstrap")

    for offset <- Enum.map(0..5, &(81 + 8 * &1)) do
      assert {:error, :invalid_m1_message} =
               Voxel.Codec.decode_m1(replace(bootstrap, offset, <<0x7FF0000000000000::64>>))
    end

    assert {:error, :invalid_m1_message} = Codec.decode(replace(bytes, 137, <<2>>))
  end

  test "profile export normalizes signed zero but receive rejects noncanonical profile zero and wrong hz" do
    {1, _, bytes} = packet("session_start")
    profile = %{VoximM1Vectors.profile() | radius: -0.0}
    assert binary_part(Codec.encode_profile(profile), 0, 8) == <<0::64>>

    assert Codec.profile_id(profile, VoximM1Vectors.blocking_hash()) ==
             Codec.profile_id(%{profile | radius: 0.0}, VoximM1Vectors.blocking_hash())

    for offset <- Enum.map(0..18, &(140 + 8 * &1)) do
      assert {:error, :invalid_m1_message} =
               Codec.decode(replace(bytes, offset, <<0x8000000000000000::64>>))
    end

    # 非法物理域：mass_kg <= 0、ground_slide_friction < 0、air_drag_coeff < 0、max_speed_mps <= speed。
    {1, start_val, _} = packet("session_start")

    for bad_profile <- [
          %{start_val.profile | mass_kg: 0.0},
          %{start_val.profile | mass_kg: -1.0},
          %{start_val.profile | ground_slide_friction: -0.1},
          %{start_val.profile | air_drag_coeff: -0.001},
          %{start_val.profile | max_speed_mps: start_val.profile.speed},
          %{start_val.profile | max_speed_mps: start_val.profile.speed - 1.0}
        ] do
      {:ok, bad_bytes} = Codec.encode(%{start_val | profile: bad_profile})
      assert {:error, :invalid_m1_message} = Codec.decode(bad_bytes)
    end

    assert {:error, :invalid_m1_message} = Codec.decode(replace(bytes, 292, <<59::16>>))
    {1, value, order} = packet("profile_order")
    assert {:ok, ^value} = Codec.decode(order)

    assert binary_part(order, 140, 154) ==
             IO.iodata_to_binary([for(i <- 1..19, do: <<i + 0.125::float-64>>), <<60::16>>])
  end

  test "input frame authority is only seq axes yaw action_flags and finite normalized axes" do
    {2, value, bytes} = packet("input_seq1")
    assert byte_size(bytes) == 9 + 24 + 1 + 11
    assert {:ok, ^value} = Movement.Codec.decode(bytes)
    {x, z} = Movement.Codec.axes(hd(value.frames))
    assert_in_delta x, -:math.sqrt(0.5), 1.0e-15
    assert_in_delta z, :math.sqrt(0.5), 1.0e-15

    # bit 0 (jump) 与 bit 1 (brace) 任意组合 0..3 均合法，保留位 bit 2..7 (4..255) 必须拒绝。
    assert Movement.Codec.action_jump() == 1
    assert Movement.Codec.action_brace() == 2

    for flags <- 0..3 do
      encoded_flags = replace(bytes, 44, <<flags>>)

      assert {:ok, %Movement.InputBatch{frames: [%{action_flags: ^flags}]} = batch} =
               Movement.Codec.decode(encoded_flags)

      assert {:ok, ^encoded_flags} = Movement.Codec.encode(batch)
    end

    # constrain/2 在 limit < 1.0 时仅清除 bit 0 (jump)，保留 bit 1 (brace)。
    assert Movement.Codec.constrain({1.0, 0.0, 3}, 0.5) == {0.5, 0.0, 2}
    assert Movement.Codec.constrain({1.0, 0.0, 1}, 0.5) == {0.5, 0.0, 0}
    assert Movement.Codec.constrain({0.2, 0.0, 2}, 0.5) == {0.2, 0.0, 2}
    assert Movement.Codec.constrain({1.0, 0.0, 3}, 1.0) == {1.0, 0.0, 3}

    for bad_flags <- 4..255 do
      assert {:error, :invalid_m1_message} =
               Movement.Codec.decode(replace(bytes, 44, <<bad_flags>>))
    end

    for {offset, bad} <- [
          {38, <<-32768::signed-16>>},
          {40, <<-32768::signed-16>>},
          {44, <<4>>},
          {44, <<7>>},
          {44, <<255>>},
          {34, <<0::32>>},
          {33, <<0>>},
          {33, <<7>>}
        ] do
      assert {:error, :invalid_m1_message} = Movement.Codec.decode(replace(bytes, offset, bad))
    end

    for extra <- [<<1.0::float-64>>, <<1.0::float-64, 2.0::float-64, 3.0::float-64>>] do
      injected = replace(bytes <> extra, 5, <<byte_size(bytes) - 9 + byte_size(extra)::32>>)
      assert {:error, :invalid_m1_message} = Movement.Codec.decode(injected)
    end
  end

  test "ordered unique arrays reject duplicate and reversed sequences entities and chunks" do
    {2, input, _} = packet("input_gap")
    {2, snapshot, _} = packet("snapshot")
    {3, collision, _} = packet("collision_applied")

    for {domain, value} <- [
          {2, %{input | frames: Enum.reverse(input.frames)}},
          {2, %{input | frames: [hd(input.frames), hd(input.frames)]}},
          {2, %{snapshot | records: Enum.reverse(snapshot.records)}},
          {2, %{snapshot | records: [hd(snapshot.records), hd(snapshot.records)]}},
          {3, %{collision | changed_chunks: Enum.reverse(collision.changed_chunks)}},
          {3,
           %{
             collision
             | changed_chunks: [hd(collision.changed_chunks), hd(collision.changed_chunks)]
           }}
        ] do
      {:ok, bytes} = VoximM1Vectors.encode(domain, value)
      assert {:error, :invalid_m1_message} = VoximM1Vectors.decode(domain, bytes)
    end
  end

  test "bootstrap requires complete ordered box exact nested header N content coordinate and full length" do
    value = VoximM1Vectors.bootstrap()
    [{coord, payload} | tail] = value.regions
    {:ok, original, raw} = Voxel.Codec.decode_payload_body(payload)

    bad_payloads = [
      Voxel.Codec.encode_payload(0, coord, value.transaction_seq - 1, value.content_version, raw),
      Voxel.Codec.encode_payload(0, coord, value.transaction_seq, value.content_version + 1, raw),
      Voxel.Codec.encode_payload(1, coord, value.transaction_seq, value.content_version, raw),
      Voxel.Codec.encode_payload(0, {9, 8, 7}, value.transaction_seq, value.content_version, raw),
      binary_part(payload, 0, byte_size(payload) - 1),
      payload <> <<0>>,
      replace(payload, 45, <<2>>),
      replace(payload, 46, <<original.raw_bytes + 1::little-32>>)
    ]

    invalid = [
      %{value | regions: tail},
      %{value | regions: Enum.reverse(value.regions)},
      %{value | regions: [{coord, payload}, {coord, payload} | tl(tail)]}
    ]

    invalid = invalid ++ Enum.map(bad_payloads, &%{value | regions: [{coord, &1} | tail]})

    for bad <- invalid do
      {:ok, bytes} = Voxel.Codec.encode_m1(bad)
      assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(bytes)
    end
  end

  test "InputStart uses fresh anchor A plus thirty fixed ticks and protocol constants" do
    {1, _, bytes} = packet("input_start")

    for {offset, invalid} <- [{108, <<241::64>>}, {116, <<2::32>>}, {120, <<7::16>>}] do
      assert {:error, :invalid_m1_message} = Codec.decode(replace(bytes, offset, invalid))
    end
  end

  test "yaw quarter turns and positive exact half turn have canonical Y-up semantics" do
    for {yaw, {x, z}} <- [{0, {1, 0}}, {16384, {0, 1}}, {32768, {-1, 0}}, {49152, {0, -1}}] do
      {fx, fy, fz} = Codec.yaw_forward(yaw)
      assert fy == 0.0
      assert_in_delta fx, x, 1.0e-15
      assert_in_delta fz, z, 1.0e-15
    end

    assert Codec.yaw_delta(0, 32768) == 32768
    assert Codec.yaw_delta(32768, 0) == 32768
    assert Codec.yaw_delta(65535, 0) == 1
  end

  # 原因名与数值逐一对照 Voxim Docs/M1/plan.md §2.7，名字只是数值的别名，线上字节不变。
  test "reason names match the frozen numbering" do
    assert Codec.end_reasons() == [
             client_leave: 1,
             duplicate_character: 2,
             transport_closed: 3,
             unsupported_range: 4,
             canonical_incomplete: 5,
             history_unavailable: 6,
             clock_start_missed: 7,
             protocol_violation: 8,
             identity_mismatch: 9,
             spawn_unavailable: 10,
             scene_unavailable: 11,
             input_sequence_exhausted: 12,
             auth_rejected: 13
           ]

    for {name, code} <- Codec.end_reasons() do
      assert Codec.end_reason_name(code) == name
      assert Codec.pre_auth_close(name) == Codec.pre_auth_close(code)
    end

    assert Codec.end_reason_name(0) == nil
  end

  test "reasons have exact authenticated and pre-auth representation and reserve unknown values" do
    for reason <- 1..12 do
      value = %Session.SessionEnd{identity: VoximM1Vectors.identity(), reason: reason}
      assert {:ok, bytes} = Codec.encode(value)
      assert {:ok, ^value} = Codec.decode(bytes)
      assert Codec.pre_auth_close(reason) == 0x10000 + reason
    end

    assert Codec.pre_auth_close(13) == 0x1000D
    {1, _, bytes} = packet("session_end_1")

    for bad <- [0, 13, 65535],
        do: assert({:error, :invalid_m1_message} = Codec.decode(replace(bytes, 33, <<bad::16>>)))

    {1, _, hello} = packet("hello")
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<1::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<6::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<7::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<8::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<9::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<10::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<11::16>>))
    assert {:error, :invalid_m1_message} = Codec.decode(replace(hello, 9, <<12::16>>))
    version = Codec.protocol_version()
    assert {:ok, %Session.Hello{protocol_version: ^version}} = Codec.decode(hello)
    {1, _, join} = packet("join")
    assert {:error, :invalid_m1_message} = Codec.decode(replace(join, 19, <<255>>))
  end

  test "canonical snapshot delta and occupancy are immutable value structs without runtime ownership" do
    chunk = %Voxel.ChunkOccupancy{
      coord: {-4, 28, -3},
      n: 16,
      scale_m: 1.0,
      origin_m: {-64.0, 448.0, -48.0},
      cells: :binary.copy(<<0>>, 16 * 16 * 16)
    }

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 3,
      transaction_seq: 99,
      l0_min: {-1, 7, -1},
      l0_max_exclusive: {1, 9, 1},
      regions: [],
      chunks: [chunk]
    }

    delta = %Voxel.CanonicalDelta{
      transaction_seq: 100,
      transaction: %{seq: 100, entries: [], coarse: []},
      chunks: [
        %{chunk | cells: <<1, binary_part(chunk.cells, 1, byte_size(chunk.cells) - 1)::binary>>}
      ]
    }

    assert hd(snapshot.chunks).cells != hd(delta.chunks).cells
    assert :binary.at(hd(snapshot.chunks).cells, 0) == 0

    assert Map.keys(delta) |> Enum.sort() == [
             :__struct__,
             :chunks,
             :solid_ops,
             :transaction,
             :transaction_seq
           ]
  end

  test "nested R6 body rejects zero map extent, wrong field extent and ignored trailing bytes" do
    bootstrap = VoximM1Vectors.bootstrap()
    [{coord, payload} | tail] = bootstrap.regions
    {:ok, _, raw} = Voxel.Codec.decode_payload_body(payload)
    extent_offset = 4 + Voxel.Payload.extent() ** 3 * 2

    for bad_raw <- [
          raw <> <<0>>,
          replace(raw, extent_offset, <<-1::little-signed-32>>),
          replace(raw, extent_offset + 12, <<0::32>>)
        ] do
      bad_payload =
        Voxel.Codec.encode_payload(
          0,
          coord,
          bootstrap.transaction_seq,
          bootstrap.content_version,
          bad_raw
        )

      {:ok, bytes} = Voxel.Codec.encode_m1(%{bootstrap | regions: [{coord, bad_payload} | tail]})
      assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(bytes)
    end
  end
end
