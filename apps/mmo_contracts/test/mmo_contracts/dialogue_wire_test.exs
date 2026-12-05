defmodule MmoContracts.DialogueWireTest do
  @moduledoc "只测试：固定手写字节验证 Hello 58 对话扩展（Say/Speech channel、SayResult 新原因、NpcStatus kind 34），不以自编码自解码代替线契约。"
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Session

  @identity %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  # Say (domain 1, kind 15): 24(id) + 8(req) + 8(target) + 8(conv) + 2+6("你好") + 1(channel) = 57 B
  @say_public <<255, 1::16, 1, 15, 57::32, 1::64, 2::64, 3::64, 4::64, 5::64, 0::64, 6::16, 0xE4,
                0xBD, 0xA0, 0xE5, 0xA5, 0xBD, 0>>
  @say_whisper <<255, 1::16, 1, 15, 57::32, 1::64, 2::64, 3::64, 4::64, 5::64, 0::64, 6::16, 0xE4,
                 0xBD, 0xA0, 0xE5, 0xA5, 0xBD, 1>>

  # Speech (domain 1, kind 16): 24(id) + 8(conv) + 4(turn) + 8(spk_id) + 8(spk_epoch) + 1(kind)
  #   + 2+3("甲") + 8(target) + 8(at_ms) + 2+6("你好") + 1(channel) = 83 B
  @speech_public <<255, 1::16, 1, 16, 83::32, 1::64, 2::64, 3::64, 6::64, 1::32, 7::64, 8::64, 1,
                   3::16, 0xE7, 0x94, 0xB2, 5::64, 9::64, 6::16, 0xE4, 0xBD, 0xA0, 0xE5, 0xA5,
                   0xBD, 0>>
  @speech_whisper <<255, 1::16, 1, 16, 83::32, 1::64, 2::64, 3::64, 6::64, 1::32, 7::64, 8::64, 1,
                    3::16, 0xE7, 0x94, 0xB2, 5::64, 9::64, 6::16, 0xE4, 0xBD, 0xA0, 0xE5, 0xA5,
                    0xBD, 1>>

  # SayResult (domain 1, kind 17): 字节格式不变，覆盖 ok / target_offline / invalid_target
  @result <<255, 1::16, 1, 17, 48::32, 1::64, 2::64, 3::64, 4::64, 6::64, 1::32, 2::16, "ok">>
  @result_offline <<255, 1::16, 1, 17, 60::32, 1::64, 2::64, 3::64, 4::64, 0::64, 0::32, 14::16,
                    "target_offline">>
  @result_invalid_target <<255, 1::16, 1, 17, 60::32, 1::64, 2::64, 3::64, 4::64, 0::64, 0::32,
                           14::16, "invalid_target">>

  # NpcStatus (domain 1, kind 34): 24(id) + 8(entity_id) + 8(entity_epoch) + 1(flags) + 2+N(activity)
  # "采石中" UTF-8 = E9 87 87 E7 9F B3 E4 B8 AD (9 bytes) => body = 52 B
  @npc_status_thinking <<255, 1::16, 1, 34, 52::32, 1::64, 2::64, 3::64, 7::64, 8::64, 1, 9::16,
                         0xE9, 0x87, 0x87, 0xE7, 0x9F, 0xB3, 0xE4, 0xB8, 0xAD>>
  # idle (flags=0, activity="") => body = 43 B
  @npc_status_idle <<255, 1::16, 1, 34, 43::32, 1::64, 2::64, 3::64, 7::64, 8::64, 0, 0::16>>

  test "Hello 60 explicitly negotiates dialogue whisper and NPC status capability" do
    assert Session.Codec.protocol_version() == 60

    assert {:ok, %Session.Hello{protocol_version: 60}} =
             Session.Codec.decode(<<255, 1::16, 1, 1, 66::32, 60::16, 0::512>>)

    for old <- [39, 55, 56, 57, 58] do
      assert {:error, :invalid_m1_message} =
               Session.Codec.decode(<<255, 1::16, 1, 1, 66::32, old::16, 0::512>>)
    end
  end

  test "player Say golden covers channel 0 (public) and channel 1 (whisper)" do
    for {bytes, channel} <- [{@say_public, 0}, {@say_whisper, 1}] do
      assert {:ok, request} = Session.Codec.decode(bytes)
      assert request.__struct__ == Session.Say

      assert Map.from_struct(request) == %{
               identity: @identity,
               request_id: 4,
               target_id: 5,
               conversation_id: 0,
               text: "你好",
               channel: channel
             }

      assert {:ok, ^bytes} = Session.Codec.encode(request)
    end
  end

  test "authoritative Speech golden covers channel 0 (public) and channel 1 (whisper)" do
    for {bytes, channel} <- [{@speech_public, 0}, {@speech_whisper, 1}] do
      assert {:ok, speech} = Session.Codec.decode(bytes)
      assert speech.__struct__ == Session.Speech

      assert Map.from_struct(speech) == %{
               identity: @identity,
               conversation_id: 6,
               turn: 1,
               speaker_id: 7,
               speaker_epoch: 8,
               speaker_kind: 1,
               speaker_name: "甲",
               target_id: 5,
               at_ms: 9,
               text: "你好",
               channel: channel
             }

      assert {:ok, ^bytes} = Session.Codec.encode(speech)
    end
  end

  test "SayResult golden supports ok, target_offline, and invalid_target" do
    for {bytes, conv, turn, reason} <- [
          {@result, 6, 1, "ok"},
          {@result_offline, 0, 0, "target_offline"},
          {@result_invalid_target, 0, 0, "invalid_target"}
        ] do
      assert {:ok, result} = Session.Codec.decode(bytes)
      assert result.__struct__ == Session.SayResult

      assert Map.from_struct(result) == %{
               identity: @identity,
               request_id: 4,
               conversation_id: conv,
               turn: turn,
               reason: reason
             }

      assert {:ok, ^bytes} = Session.Codec.encode(result)
    end
  end

  test "NpcStatus (kind 34) golden covers thinking true with Chinese activity and idle false" do
    assert {:ok, status} = Session.Codec.decode(@npc_status_thinking)
    assert status.__struct__ == Session.NpcStatus

    assert Map.from_struct(status) == %{
             identity: @identity,
             entity_id: 7,
             entity_epoch: 8,
             flags: 1,
             activity: "采石中"
           }

    assert {:ok, @npc_status_thinking} = Session.Codec.encode(status)

    assert {:ok, idle} = Session.Codec.decode(@npc_status_idle)
    assert idle.__struct__ == Session.NpcStatus

    assert Map.from_struct(idle) == %{
             identity: @identity,
             entity_id: 7,
             entity_epoch: 8,
             flags: 0,
             activity: ""
           }

    assert {:ok, @npc_status_idle} = Session.Codec.encode(idle)
  end

  test "invalid channel=2 on Say/Speech and invalid flags=2 or oversized activity on NpcStatus are rejected" do
    bad_say_channel =
      <<255, 1::16, 1, 15, 57::32, 1::64, 2::64, 3::64, 4::64, 5::64, 0::64, 6::16, 0xE4, 0xBD,
        0xA0, 0xE5, 0xA5, 0xBD, 2>>

    bad_speech_channel =
      <<255, 1::16, 1, 16, 83::32, 1::64, 2::64, 3::64, 6::64, 1::32, 7::64, 8::64, 1, 3::16,
        0xE7, 0x94, 0xB2, 5::64, 9::64, 6::16, 0xE4, 0xBD, 0xA0, 0xE5, 0xA5, 0xBD, 2>>

    bad_npc_flags = <<255, 1::16, 1, 34, 43::32, 1::64, 2::64, 3::64, 7::64, 8::64, 2, 0::16>>

    long_activity = String.duplicate("a", 129)

    bad_npc_activity =
      <<255, 1::16, 1, 34, 43 + 129::32, 1::64, 2::64, 3::64, 7::64, 8::64, 0, 129::16,
        long_activity::binary>>

    assert {:error, :invalid_channel} = Session.Codec.decode(bad_say_channel)
    assert {:error, :invalid_channel} = Session.Codec.decode(bad_speech_channel)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(bad_npc_flags)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(bad_npc_activity)
  end

  test "truncated, trailing, wrong domain and invalid UTF-8 never produce partial speech or status" do
    for bytes <- [
          binary_part(@say_public, 0, byte_size(@say_public) - 1),
          @speech_public <> <<0>>,
          binary_part(@npc_status_thinking, 0, byte_size(@npc_status_thinking) - 1),
          @npc_status_idle <> <<0>>,
          <<255, 1::16, 2, 15, 0::32>>,
          <<255, 1::16, 1, 15, 52::32, 1::64, 2::64, 3::64, 4::64, 5::64, 0::64, 1::16, 255, 0>>
        ] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(bytes)
    end
  end
end
