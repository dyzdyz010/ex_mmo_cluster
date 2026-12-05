defmodule MmoContracts.SpellBookWireTest do
  @moduledoc """
  只测试（T0 协议层，Hello 50）：手写跨端字节 golden 验证 Hello 50 与
  SpellBookState(27) / SpellBookAction(28) / SpellBookResult(29)，
  不以自编码自解码代替线契约；覆盖所有动作、技能栏 4 类槽位以及非法帧反例。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Session

  @identity %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @digest :binary.copy(<<0xAB>>, 32)
  @program <<2, 1, 1, 0, 7>>

  defp empty_slot, do: %Session.SkillBarSlot{kind: 0, tool_id: 0, spell_id: 0, preset_id: ""}

  defp tool_slot(tid),
    do: %Session.SkillBarSlot{kind: 1, tool_id: tid, spell_id: 0, preset_id: ""}

  defp preset_slot(pid),
    do: %Session.SkillBarSlot{kind: 2, tool_id: 0, spell_id: 0, preset_id: pid}

  defp mine_slot(sid),
    do: %Session.SkillBarSlot{kind: 3, tool_id: 0, spell_id: sid, preset_id: ""}

  defp nine_slots do
    [
      tool_slot(1),
      preset_slot("fireball"),
      mine_slot(77),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot()
    ]
  end

  defp slot_bytes(%Session.SkillBarSlot{
         kind: k,
         tool_id: t,
         spell_id: s,
         preset_id: p
       }) do
    <<k::8, t::16, s::64, byte_size(p)::16, p::binary>>
  end

  test "Hello 60 协商云端法术书与技能栏能力，并拒绝 Hello 57 及更早版本" do
    assert Session.Codec.protocol_version() == 60

    {:ok, packet} =
      Session.Codec.encode(%Session.Hello{
        protocol_version: 60,
        kernel_id: <<1::256>>,
        profile_id: <<2::256>>
      })

    <<prefix::binary-size(9), 60::16, tail::binary>> = IO.iodata_to_binary(packet)

    assert {:ok, %Session.Hello{protocol_version: 60}} =
             Session.Codec.decode(prefix <> <<60::16>> <> tail)

    for old <- [57, 56, 55, 54, 53, 52, 51, 50, 49, 48, 47, 46, 1, 58] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<old::16>> <> tail)
    end
  end

  test "SpellBookState(27) 手写字节 golden（含空技能栏与 9 格技能栏）逐字节一致" do
    # SpellEntry: spell_id(8B=77) + name(2B+6B="火球") + program(4B+5B) + digest(32B) + updated_at_ms(8B=1_700_000_000_123)
    name = "火球"

    entry_bin =
      <<77::64, byte_size(name)::16, name::binary, byte_size(@program)::32, @program::binary,
        @digest::binary, 1_700_000_000_123::64>>

    # has_skill_bar = 0, skill_bar = []
    body_default =
      <<1::64, 2::64, 3::64, 0::64, 24::16, 1::16, entry_bin::binary, 0::8, 0::16>>

    frame_default = <<255, 1::16, 1, 27, byte_size(body_default)::32, body_default::binary>>

    assert {:ok, state_default} = Session.Codec.decode(frame_default)

    assert state_default == %Session.SpellBookState{
             identity: @identity,
             request_id: 0,
             max_spells: 24,
             spells: [
               %Session.SpellEntry{
                 spell_id: 77,
                 name: name,
                 program: @program,
                 catalog_digest: @digest,
                 updated_at_ms: 1_700_000_000_123
               }
             ],
             has_skill_bar: 0,
             skill_bar: []
           }

    assert {:ok, encoded_default} = Session.Codec.encode(state_default)
    assert IO.iodata_to_binary(encoded_default) == frame_default

    # has_skill_bar = 1, skill_bar = 9 slots
    slots = nine_slots()
    slots_bin = IO.iodata_to_binary(Enum.map(slots, &slot_bytes/1))

    body_with_bar =
      <<1::64, 2::64, 3::64, 9::64, 24::16, 1::16, entry_bin::binary, 1::8, 9::16,
        slots_bin::binary>>

    frame_with_bar = <<255, 1::16, 1, 27, byte_size(body_with_bar)::32, body_with_bar::binary>>

    assert {:ok, state_with_bar} = Session.Codec.decode(frame_with_bar)
    assert state_with_bar.has_skill_bar == 1
    assert state_with_bar.skill_bar == slots

    assert {:ok, encoded_with_bar} = Session.Codec.encode(state_with_bar)
    assert IO.iodata_to_binary(encoded_with_bar) == frame_with_bar
  end

  test "SpellBookAction(28) 全部 5 种动作（含 9 格保存与空数组重置）手写字节 golden 逐字节一致" do
    zero_digest = <<0::256>>
    slots = nine_slots()
    slots_bin = IO.iodata_to_binary(Enum.map(slots, &slot_bytes/1))

    cases = [
      # 0 = list
      {
        %Session.SpellBookAction{
          identity: @identity,
          request_id: 10,
          action: 0,
          spell_id: 0,
          name: "",
          catalog_digest: zero_digest,
          program: <<>>,
          skill_bar: []
        },
        <<1::64, 2::64, 3::64, 10::64, 0::8, 0::64, 0::16, zero_digest::binary, 0::32, 0::16>>
      },
      # 1 = create
      {
        %Session.SpellBookAction{
          identity: @identity,
          request_id: 11,
          action: 1,
          spell_id: 0,
          name: "炎弹",
          catalog_digest: @digest,
          program: @program,
          skill_bar: []
        },
        <<1::64, 2::64, 3::64, 11::64, 1::8, 0::64, byte_size("炎弹")::16, "炎弹", @digest::binary,
          byte_size(@program)::32, @program::binary, 0::16>>
      },
      # 2 = update
      {
        %Session.SpellBookAction{
          identity: @identity,
          request_id: 12,
          action: 2,
          spell_id: 77,
          name: "烈焰弹",
          catalog_digest: @digest,
          program: @program,
          skill_bar: []
        },
        <<1::64, 2::64, 3::64, 12::64, 2::8, 77::64, byte_size("烈焰弹")::16, "烈焰弹", @digest::binary,
          byte_size(@program)::32, @program::binary, 0::16>>
      },
      # 3 = delete
      {
        %Session.SpellBookAction{
          identity: @identity,
          request_id: 13,
          action: 3,
          spell_id: 77,
          name: "",
          catalog_digest: zero_digest,
          program: <<>>,
          skill_bar: []
        },
        <<1::64, 2::64, 3::64, 13::64, 3::8, 77::64, 0::16, zero_digest::binary, 0::32, 0::16>>
      },
      # 4 = save_skill_bar (9 slots)
      {
        %Session.SpellBookAction{
          identity: @identity,
          request_id: 14,
          action: 4,
          spell_id: 0,
          name: "",
          catalog_digest: zero_digest,
          program: <<>>,
          skill_bar: slots
        },
        <<1::64, 2::64, 3::64, 14::64, 4::8, 0::64, 0::16, zero_digest::binary, 0::32, 9::16,
          slots_bin::binary>>
      },
      # 4 = save_skill_bar ([] reset)
      {
        %Session.SpellBookAction{
          identity: @identity,
          request_id: 15,
          action: 4,
          spell_id: 0,
          name: "",
          catalog_digest: zero_digest,
          program: <<>>,
          skill_bar: []
        },
        <<1::64, 2::64, 3::64, 15::64, 4::8, 0::64, 0::16, zero_digest::binary, 0::32, 0::16>>
      }
    ]

    for {expected, body} <- cases do
      frame = <<255, 1::16, 1, 28, byte_size(body)::32, body::binary>>
      assert {:ok, ^expected} = Session.Codec.decode(frame)
      assert {:ok, encoded} = Session.Codec.encode(expected)
      assert IO.iodata_to_binary(encoded) == frame
    end
  end

  test "SpellBookResult(29) 手写字节 golden 逐字节一致" do
    reason = "spell_limit_reached"

    body =
      <<1::64, 2::64, 3::64, 11::64, 1::8, 1::8, byte_size(reason)::16, reason::binary, 0::64,
        0::64>>

    frame = <<255, 1::16, 1, 29, byte_size(body)::32, body::binary>>

    expected = %Session.SpellBookResult{
      identity: @identity,
      request_id: 11,
      action: 1,
      status: 1,
      reason: reason,
      spell_id: 0,
      updated_at_ms: 0
    }

    assert {:ok, ^expected} = Session.Codec.decode(frame)
    assert {:ok, encoded} = Session.Codec.encode(expected)
    assert IO.iodata_to_binary(encoded) == frame
  end

  test "SpellBookState / SpellBookAction / SpellBookResult 非法帧反例在线边界全部显式拒绝" do
    valid_entry = %Session.SpellEntry{
      spell_id: 1,
      name: "火球",
      program: @program,
      catalog_digest: @digest,
      updated_at_ms: 10
    }

    base_state = %Session.SpellBookState{
      identity: @identity,
      request_id: 1,
      max_spells: 24,
      spells: [valid_entry],
      has_skill_bar: 1,
      skill_bar: nine_slots()
    }

    base_action = %Session.SpellBookAction{
      identity: @identity,
      request_id: 2,
      action: 1,
      spell_id: 0,
      name: "火球",
      catalog_digest: @digest,
      program: @program,
      skill_bar: []
    }

    base_result = %Session.SpellBookResult{
      identity: @identity,
      request_id: 2,
      action: 1,
      status: 0,
      reason: "ok",
      spell_id: 1,
      updated_at_ms: 10
    }

    bad_structs = [
      # SpellBookState 反例
      %{base_state | max_spells: 0},
      %{base_state | max_spells: 1, spells: [valid_entry, %{valid_entry | spell_id: 2}]},
      %{base_state | spells: [%{valid_entry | spell_id: 0}]},
      %{base_state | spells: [%{valid_entry | name: ""}]},
      %{base_state | spells: [%{valid_entry | name: String.duplicate("a", 65)}]},
      %{base_state | spells: [%{valid_entry | program: <<>>}]},
      %{base_state | spells: [%{valid_entry | program: :binary.copy(<<1>>, 513)}]},
      %{base_state | has_skill_bar: 2},
      %{base_state | has_skill_bar: 0, skill_bar: nine_slots()},
      %{base_state | has_skill_bar: 1, skill_bar: Enum.take(nine_slots(), 8)},
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 0,
              tool_id: 1,
              spell_id: 0,
              preset_id: ""
            })
      },
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 1,
              tool_id: 0,
              spell_id: 0,
              preset_id: ""
            })
      },
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 1,
              tool_id: 1,
              spell_id: 2,
              preset_id: ""
            })
      },
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 2,
              tool_id: 0,
              spell_id: 0,
              preset_id: ""
            })
      },
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 2,
              tool_id: 0,
              spell_id: 0,
              preset_id: String.duplicate("p", 65)
            })
      },
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 3,
              tool_id: 0,
              spell_id: 0,
              preset_id: ""
            })
      },
      %{
        base_state
        | skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 4,
              tool_id: 0,
              spell_id: 0,
              preset_id: ""
            })
      },
      # SpellBookAction 反例
      %{base_action | action: 5},
      %{base_action | action: 0, spell_id: 1, name: "", program: <<>>},
      %{base_action | action: 0, name: "x", program: <<>>},
      %{base_action | action: 0, name: "", program: @program},
      %{base_action | action: 0, name: "", program: <<>>, skill_bar: nine_slots()},
      %{base_action | action: 1, spell_id: 1},
      %{base_action | action: 1, name: ""},
      %{base_action | action: 1, name: String.duplicate("a", 65)},
      %{base_action | action: 1, program: <<>>},
      %{base_action | action: 1, program: :binary.copy(<<1>>, 513)},
      %{base_action | action: 1, skill_bar: nine_slots()},
      %{base_action | action: 2, spell_id: 0},
      %{base_action | action: 2, spell_id: 1, name: ""},
      %{base_action | action: 2, spell_id: 1, program: <<>>},
      %{base_action | action: 3, spell_id: 0, name: "", program: <<>>},
      %{base_action | action: 3, spell_id: 1, name: "x", program: <<>>},
      %{base_action | action: 3, spell_id: 1, name: "", program: @program},
      %{base_action | action: 4, spell_id: 1, name: "", program: <<>>, skill_bar: []},
      %{base_action | action: 4, spell_id: 0, name: "x", program: <<>>, skill_bar: []},
      %{base_action | action: 4, spell_id: 0, name: "", program: @program, skill_bar: []},
      %{
        base_action
        | action: 4,
          spell_id: 0,
          name: "",
          program: <<>>,
          skill_bar: Enum.take(nine_slots(), 8)
      },
      %{
        base_action
        | action: 4,
          spell_id: 0,
          name: "",
          program: <<>>,
          skill_bar:
            List.replace_at(nine_slots(), 0, %Session.SkillBarSlot{
              kind: 3,
              tool_id: 0,
              spell_id: 0,
              preset_id: ""
            })
      },
      # SpellBookResult 反例
      %{base_result | action: 5},
      %{base_result | status: 2},
      %{base_result | reason: ""},
      %{base_result | reason: String.duplicate("r", 65)}
    ]

    for bad <- bad_structs do
      {:ok, encoded} = Session.Codec.encode(bad)
      assert {:error, :invalid_m1_message} = Session.Codec.decode(IO.iodata_to_binary(encoded))
    end

    # 截断与尾字节
    for good <- [base_state, base_action, base_result] do
      {:ok, encoded} = Session.Codec.encode(good)
      bytes = IO.iodata_to_binary(encoded)
      assert {:ok, ^good} = Session.Codec.decode(bytes)

      assert {:error, :invalid_m1_message} =
               Session.Codec.decode(binary_part(bytes, 0, byte_size(bytes) - 1))

      assert {:error, :invalid_m1_message} = Session.Codec.decode(bytes <> <<0>>)
    end
  end
end
