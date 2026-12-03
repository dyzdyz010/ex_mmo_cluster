defmodule MmoContracts.VoximM1ContractTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Session.Codec
  alias MmoContracts.{Session, Movement, Voxel}
  @root Path.expand("../../../../../Voxim/Docs/M1", __DIR__)
  Code.require_file(Path.join(@root, "tools/capture_movement_wire.exs"))

  # 历史双方样本保持冻结；Hello 53 双方黄金字节落在 movement-wire-v53（Hello 54 新增 control kind 27..29，
  # Hello 55 保留给经济 E4 kind 30..33，Hello 56 新增世界钟/天气 control kind 34..35 并升 Hello 版本号，
  # M1 既有的 profile / session_start / collision_applied / canonical_bootstrap 字节与 v53 逐字节一致）。
  @fixtures Path.join(@root, "fixtures/movement-wire-v43")
  @v42 Path.join(@root, "fixtures/movement-wire-v42")
  @v50 Path.join(@root, "fixtures/movement-wire-v50")
  @v51 Path.join(@root, "fixtures/movement-wire-v51")
  @v52 Path.join(@root, "fixtures/movement-wire-v52")
  @v53 Path.join(@root, "fixtures/movement-wire-v53")
  @v54 Path.join(@root, "fixtures/movement-wire-v54")
  @v55 Path.join(@root, "fixtures/movement-wire-v55")
  @v56 Path.join(@root, "fixtures/movement-wire-v56")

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

  test "历史双方 v42/v43/v51/v52/v53/v54/v55 Hello、旧 122 B Profile 与无 solids 的旧 Voxel 帧拒绝；Hello 56 匹配 v2 profile_id" do
    {1, value, current} = packet("hello")
    assert value.protocol_version == 56
    assert {:ok, ^value} = Codec.decode(current)

    for {version, fixtures} <- [
          {42, @v42},
          {43, @fixtures},
          {50, @v50},
          {51, @v51},
          {52, @v52},
          {53, @v53},
          {54, @v54},
          {55, @v55}
        ],
        File.dir?(fixtures),
        producer <- ["elixir", "ue"] do
      old = File.read!(Path.join(fixtures, "#{producer}_hello.bin"))
      assert binary_part(old, 9, 2) == <<version::16>>
      assert {:error, :invalid_m1_message} = Codec.decode(old)

      if version in [53, 54, 55] do
        # Hello 56 与 v53..v55 的 Hello 帧仅改变 protocol_version 字段。
        assert replace(old, 9, <<56::16>>) == current
      end
    end

    # 旧 122 B SessionStart 与旧版未携带 solids/solid_ops 的 Voxel 帧在新解码器上必须显式拒绝。
    for producer <- ["elixir", "ue"] do
      old_start = File.read!(Path.join(@fixtures, "#{producer}_session_start.bin"))
      assert {:error, :invalid_m1_message} = Codec.decode(old_start)

      old_applied = File.read!(Path.join(@v52, "#{producer}_collision_applied.bin"))
      assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(old_applied)

      old_boot = File.read!(Path.join(@v52, "#{producer}_canonical_bootstrap.bin"))
      assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(old_boot)
    end

    # 若 movement-wire-v56 已捕获则全量逐字节对拍；否则对拍 v53 的全部非 hello 矢量与 profile/profile_id。
    if File.dir?(@v56) do
      for {name, domain, value} <- VoximM1Vectors.vectors(), producer <- ["elixir", "ue"] do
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
    else
      for {name, domain, value} <- VoximM1Vectors.vectors(),
          name != "hello",
          producer <- ["elixir", "ue"] do
        golden = File.read!(Path.join(@v53, "#{producer}_#{name}.bin"))
        assert {:ok, ^value} = VoximM1Vectors.decode(domain, golden)
        assert {:ok, ^golden} = VoximM1Vectors.encode(domain, value)
      end

      for producer <- ["elixir", "ue"] do
        assert Codec.encode_profile(VoximM1Vectors.profile()) ==
                 File.read!(Path.join(@v53, "#{producer}_profile.bin"))

        assert Codec.profile_id(VoximM1Vectors.profile(), VoximM1Vectors.blocking_hash()) ==
                 File.read!(Path.join(@v53, "#{producer}_profile_id.bin"))
      end
    end
  end

  test "Hello 53 静止结构 SolidCollider / SolidOp 往返且拒绝乱序、重复、seq=0、非正半尺寸与非有限浮点" do
    {3, applied, applied_bytes} = packet("collision_applied")
    assert {:ok, ^applied} = Voxel.Codec.decode_m1(applied_bytes)
    assert length(applied.solid_ops) == 2

    # 乱序与重复 (seq, n) 均拒绝。
    for bad <- [
          %{applied | solid_ops: Enum.reverse(applied.solid_ops)},
          %{applied | solid_ops: [hd(applied.solid_ops), hd(applied.solid_ops)]},
          %{applied | solid_ops: [%Voxel.SolidOp{op: :remove, seq: 0, n: 0}]},
          %{
            applied
            | solid_ops: [
                %Voxel.SolidOp{
                  op: :set,
                  seq: 100,
                  n: 0,
                  center_m: {0.0, 1.0, 0.0},
                  half_m: {0.0, 1.0, 1.0}
                }
              ]
          },
          %{
            applied
            | solid_ops: [
                %Voxel.SolidOp{
                  op: :set,
                  seq: 100,
                  n: 0,
                  center_m: {0.0, 1.0, 0.0},
                  half_m: {1.0, -0.5, 1.0}
                }
              ]
          }
        ] do
      {:ok, bad_bytes} = Voxel.Codec.encode_m1(bad)
      assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(bad_bytes)
    end

    # 非法 op=2 与 NaN 浮点均拒绝。
    bad_op_offset = byte_size(applied_bytes) - 61 - 13

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(replace(applied_bytes, bad_op_offset, <<2>>))

    nan_offset = byte_size(applied_bytes) - 8

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(
               replace(
                 applied_bytes,
                 nan_offset,
                 <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x7F>>
               )
             )

    # CanonicalBootstrap 与 CollisionWindow 的 solids 往返及异常拒收。
    boot = VoximM1Vectors.bootstrap()
    {:ok, boot_bytes} = Voxel.Codec.encode_m1(boot)
    assert {:ok, ^boot} = Voxel.Codec.decode_m1(boot_bytes)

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
      solids: boot.solids
    }

    {:ok, window_bytes} = Voxel.Codec.encode_m1(window)
    assert {:ok, ^window} = Voxel.Codec.decode_m1(window_bytes)

    for bad <- [
          %{boot | solids: Enum.reverse(boot.solids)},
          %{boot | solids: [hd(boot.solids), hd(boot.solids)]},
          %{boot | solids: [%{hd(boot.solids) | seq: 0}]},
          %{boot | solids: [%{hd(boot.solids) | half_m: {0.25, 0.0, 1.5}}]},
          %{boot | solids: [%{hd(boot.solids) | half_m: {0.25, 1.25, -0.1}}]},
          %{window | solids: Enum.reverse(window.solids)}
        ] do
      {:ok, bad_bytes} = Voxel.Codec.encode_m1(bad)
      assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(bad_bytes)
    end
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

    # bit 1 (brace) 与 bit 0|1 (jump|brace) 均合法，保留位 bit 2..7 必须拒绝。
    for flags <- [0, 1, 2, 3] do
      assert {:ok, %Movement.InputBatch{frames: [%{action_flags: ^flags}]}} =
               Movement.Codec.decode(replace(bytes, 44, <<flags>>))
    end

    for {offset, bad} <- [
          {38, <<-32768::signed-16>>},
          {40, <<-32768::signed-16>>},
          {44, <<4>>},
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
