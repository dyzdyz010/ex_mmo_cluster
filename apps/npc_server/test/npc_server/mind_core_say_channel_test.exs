defmodule NpcServer.MindCoreSayChannelTest do
  @moduledoc """
  MindCore 发言命令的频道契约：MindCore 内部用 "nearby" / "whisper" / "party" 标签，
  发给 Body 的 `:say` 命令必须带 Speech 的整数频道（0 = 附近，1 = 密语，Body 只认 0..1，否则判 `:invalid_command`）。

  - `SAY-CH-1`：真人玩家在附近点名说话（Speech channel 0），边干边聊回复发出 `verb: :say, channel: 0`；
  - `SAY-CH-2`：真人玩家密语（Speech channel 1），回复仍走密语 `channel: 1` 并对准说话人；
  - `SAY-CH-3`：表思考用 `say` 工具主动开口（Accept 产出 `channel: :nearby`），发出 `verb: :say, channel: 0`。

  2026-12-05 青岚生产上三者都曾把字符串 / 原子频道直接交给 Body，NPC 对玩家一句话都说不出（`npc_mind_core_say_rejected reason=:invalid_command`）。
  """
  use ExUnit.Case, async: false

  alias NpcServer.Brain.MindCore
  alias NpcServer.MindCore.Accept

  @now %{day: 1, minute: 9 * 60}
  @cid 101
  @player 351_382_016_001

  defp start_mind(extra) do
    profile =
      Map.merge(
        %{
          cid: @cid,
          who: "石砚，青岚拓荒队营造总工",
          tools: %{1 => :pickaxe},
          groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
          skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}}
        },
        extra
      )

    {_cmds, mc} =
      MindCore.handle_event(
        {:observation,
         %{self: %{entity_id: @cid, position: {0.0, 516.0, 0.0}}, world_time: @now}},
        MindCore.init(profile)
      )

    mc
  end

  # 真人玩家对本角色说一句，经 Jev answer_while_working 与回复 worker，返回 MindCore 发出的命令。
  defp reply_commands(speech_channel) do
    test_pid = self()

    mc =
      start_mind(%{
        jev_fn: fn _kind, _payload -> "answer_while_working" end,
        dialogue_fn: fn fact, _ctx ->
          send(test_pid, {:dialogue_called, fact})

          {:ok,
           %{
             "text" => "还行。西门台阶刚砌好，夜里小心落脚。",
             "target_id" => fact.data["speaker_id"],
             "conversation_id" => fact.data["conversation_id"]
           }}
        end,
        outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
      })

    mc = drain_outer(mc)

    {[], mc} =
      MindCore.handle_event(
        {:heard,
         %{
           channel: speech_channel,
           speaker_id: @player,
           speaker_name: "dyz_char",
           speaker_kind: 0,
           target_id: @cid,
           conversation_id: 6_293_473_071_284_236_931,
           turn: 1,
           text: "近来可好？"
         }},
        mc
      )

    assert_receive {:mind_core, _, {:jev, :fact_stop, _, _}} = jev_ev, 1_000
    {_cmds, mc} = MindCore.handle_event(jev_ev, mc)
    assert_receive {:dialogue_called, fact}, 1_000
    assert_receive {:mind_core, _, {:dialogue_done, _}} = dlg_ev, 1_000
    {cmds, _mc} = MindCore.handle_event(dlg_ev, mc)
    {fact, cmds}
  end

  defp drain_outer(mc) do
    receive do
      {:mind_core, _, {:outer_done, _}} = ev ->
        {_cmds, mc} = MindCore.handle_event(ev, mc)
        mc
    after
      200 -> mc
    end
  end

  test "SAY-CH-1: 回复附近真人玩家发出整数频道 0" do
    {fact, cmds} = reply_commands(0)

    assert fact.data["channel"] == "nearby"

    assert [
             %{
               verb: :say,
               channel: 0,
               target_id: @player,
               conversation_id: 6_293_473_071_284_236_931
             }
           ] =
             cmds
  end

  test "SAY-CH-2: 回复密语仍走密语频道 1 并对准说话人" do
    {fact, cmds} = reply_commands(1)

    assert fact.data["channel"] == "whisper"
    assert fact.text =~ "whispered privately to you"
    assert [%{verb: :say, channel: 1, target_id: @player}] = cmds
  end

  test "SAY-CH-3: 表思考 say 工具主动开口发出整数频道 0" do
    test_pid = self()

    outer_fn = fn store, _reason, _meta, ctx ->
      {:ok, store, %{action: {:say_action, payload}}} =
        Accept.accept(
          store,
          :outer,
          "say",
          %{"text" => "西门石阶刚落成，来看看。", "target_id" => nil, "conversation_id" => nil},
          ctx.now,
          ctx.profile
        )

      ctx.say_fn.(payload)
      send(test_pid, :outer_said)
      {:ok, store}
    end

    mc = start_mind(%{jev_fn: fn _kind, _payload -> "carry_on" end, outer_fn: outer_fn})

    assert_receive :outer_said, 1_000
    assert_receive {:mind_core, _, {:say_action, _}} = say_ev, 1_000
    {cmds, _mc} = MindCore.handle_event(say_ev, mc)

    assert [%{verb: :say, channel: 0, target_id: 0, conversation_id: 0}] = cmds
  end
end
