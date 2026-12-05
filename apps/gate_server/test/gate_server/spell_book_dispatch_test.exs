defmodule GateServer.SpellBookDispatchTest do
  @moduledoc """
  只测试（真实 PostgreSQL + 正式 Gate 分帧/分发与 World 校验替身）：
  验证 Hello 50 云端法术书与 9 格战斗技能栏端到端流程：
  - Join 接纳后自动经 edit_worker 下发 `SpellBookState(request_id: 0)`；
  - `create / update / rename / delete / save_skill_bar / reset / list` 经正式 `QuicConnection` + `Dispatch`
    与真实 `DataService.CharacterSpells` 往返；
  - IR v2 校验拒绝、24 条上限拒绝（`"spell_limit_reached"`）、过期身份与移交中拒绝；
  - 重连后新连接立即自动同步持久化法术与技能栏。
  """
  use ExUnit.Case, async: false

  alias DataService.Repo
  alias GateServer.Session.QuicConnection
  alias MmoContracts.Session

  @digest :binary.copy(<<0xAA>>, 32)
  @wrong_digest :binary.copy(<<0xBB>>, 32)
  @valid_prog <<2, 1, 1, 0, 7>>
  @valid_prog2 <<2, 1, 1, 0, 8, 1>>
  @invalid_prog <<0xFF, 0x00>>

  defmodule FakeAuth do
    def join(join, _hello), do: {:ok, %{id: join.cid}, nil}
  end

  defmodule FakeRoute do
    def route(1), do: {:ok, %{scene_ref: :fake_scene, world_ref: :fake_world, scene_epoch: 1}}
  end

  defmodule FakeWorld do
    def validate_spell_program(:fake_world, digest, program) do
      cond do
        digest != :binary.copy(<<0xAA>>, 32) -> {:error, :stale_magic_catalog}
        program == <<0xFF, 0x00>> -> {:error, :invalid_program}
        true -> :ok
      end
    end
  end

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      "TRUNCATE TABLE character_skill_bars, character_spells RESTART IDENTITY CASCADE",
      []
    )

    :ok
  end

  defp empty_slot, do: %Session.SkillBarSlot{kind: 0, tool_id: 0, spell_id: 0, preset_id: ""}

  defp tool_slot(tid),
    do: %Session.SkillBarSlot{kind: 1, tool_id: tid, spell_id: 0, preset_id: ""}

  defp preset_slot(pid),
    do: %Session.SkillBarSlot{kind: 2, tool_id: 0, spell_id: 0, preset_id: pid}

  defp mine_slot(sid),
    do: %Session.SkillBarSlot{kind: 3, tool_id: 0, spell_id: sid, preset_id: ""}

  defp joined_connection(cid, session_epoch) do
    identity = %Session.Identity{session_epoch: session_epoch, scene_id: 1, scene_epoch: 1}

    # World 会话登记处替身：`WorldServer.Session.claim/5` 在调用方冻结截止时间后发
    # `{:claim_deadline, req_ref, deadline_ms, scene, route, character}`。
    listener =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:claim_deadline, _, _, _, _, %{id: ^cid}}} ->
            GenServer.reply(from, {identity, {:ok, self()}})
        end
      end)

    hello = %Session.Hello{
      protocol_version: Session.Codec.protocol_version(),
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    {:ok, state} =
      QuicConnection.init(
        conn: :test_conn,
        listener: listener,
        hello: hello,
        auth_module: FakeAuth,
        route_module: FakeRoute,
        world_mod: FakeWorld
      )

    state = %{state | streams: %{control: %{purpose: 1, buffer: <<>>, started: true}}}
    join = %Session.Join{request_id: 1, username: "mage", token: "ok", cid: cid, scene_id: 1}

    state =
      Enum.reduce([hello, join], state, fn msg, acc ->
        {:ok, bytes} = Session.Codec.encode(msg)
        bytes = IO.iodata_to_binary(bytes)

        {:noreply, next} =
          QuicConnection.handle_info(
            {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
            acc
          )

        next
      end)

    if state.edit_worker do
      Process.unlink(state.edit_worker)

      on_exit(fn ->
        if Process.alive?(state.edit_worker), do: Process.exit(state.edit_worker, :kill)
      end)
    end

    state
  end

  defp send_action(state, %Session.SpellBookAction{} = action) do
    {:ok, bytes} = Session.Codec.encode(action)
    bytes = IO.iodata_to_binary(bytes)

    {:noreply, next} =
      QuicConnection.handle_info(
        {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
        state
      )

    next
  end

  defp action_msg(identity, request_id, action, opts \\ []) do
    %Session.SpellBookAction{
      identity: identity,
      request_id: request_id,
      action: action,
      spell_id: Keyword.get(opts, :spell_id, 0),
      name: Keyword.get(opts, :name, ""),
      catalog_digest: Keyword.get(opts, :catalog_digest, <<0::256>>),
      program: Keyword.get(opts, :program, <<>>),
      skill_bar: Keyword.get(opts, :skill_bar, [])
    }
  end

  test "Join 自动同步、全量 CRUD、技能栏保存/联动删除/重置、上限拒绝与重连持久化" do
    cid = 4001
    state = joined_connection(cid, 1)
    id = state.identity

    # 1. Join 自动下发 SpellBookState(request_id: 0)
    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookState{
                      request_id: 0,
                      max_spells: 24,
                      spells: [],
                      has_skill_bar: 0,
                      skill_bar: []
                    }}

    # 2. 创建合法咒语
    state =
      send_action(
        state,
        action_msg(id, 10, 1, name: "火球术", catalog_digest: @digest, program: @valid_prog)
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookResult{
                      request_id: 10,
                      action: 1,
                      status: 0,
                      reason: "ok",
                      spell_id: sid1,
                      updated_at_ms: ts1
                    }}

    assert sid1 > 0 and ts1 > 0

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookState{
                      request_id: 10,
                      spells: [%Session.SpellEntry{spell_id: ^sid1, name: "火球术"}]
                    }}

    # 3. 过期目录摘要与非法 IR v2 被 World 校验拒绝（不落库）
    state =
      send_action(
        state,
        action_msg(id, 11, 1,
          name: "旧目录",
          catalog_digest: @wrong_digest,
          program: @valid_prog
        )
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookResult{
                      request_id: 11,
                      action: 1,
                      status: 1,
                      reason: "stale_magic_catalog"
                    }}

    state =
      send_action(
        state,
        action_msg(id, 12, 1, name: "坏程序", catalog_digest: @digest, program: @invalid_prog)
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookResult{
                      request_id: 12,
                      action: 1,
                      status: 1,
                      reason: "invalid_program"
                    }}

    # 4. 更新与重命名
    state =
      send_action(
        state,
        action_msg(id, 13, 2,
          spell_id: sid1,
          name: "烈焰火球",
          catalog_digest: @digest,
          program: @valid_prog2
        )
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookResult{
                      request_id: 13,
                      action: 2,
                      status: 0,
                      reason: "ok",
                      spell_id: ^sid1
                    }}

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookState{
                      request_id: 13,
                      spells: [
                        %Session.SpellEntry{
                          spell_id: ^sid1,
                          name: "烈焰火球",
                          program: @valid_prog2
                        }
                      ]
                    }}

    # 5. 保存 9 格战斗技能栏（含 Mine 引用 sid1）
    slots = [
      tool_slot(1),
      preset_slot("fireball"),
      mine_slot(sid1),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot(),
      empty_slot()
    ]

    _state = send_action(state, action_msg(id, 14, 4, skill_bar: slots))

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookResult{request_id: 14, action: 4, status: 0, reason: "ok"}}

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookState{
                      request_id: 14,
                      has_skill_bar: 1,
                      skill_bar: ^slots
                    }}

    # 6. 重连持久化验证：新连接加入同一 cid，自动收到持久化后的法术与技能栏
    reconnected = joined_connection(cid, 2)
    id2 = reconnected.identity

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookState{
                      request_id: 0,
                      max_spells: 24,
                      spells: [%Session.SpellEntry{spell_id: ^sid1, name: "烈焰火球"}],
                      has_skill_bar: 1,
                      skill_bar: ^slots
                    }}

    # 7. 删除咒语自动清空技能栏里对应的 Mine 槽位
    reconnected = send_action(reconnected, action_msg(id2, 15, 3, spell_id: sid1))

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookResult{
                      request_id: 15,
                      action: 3,
                      status: 0,
                      reason: "ok",
                      spell_id: ^sid1
                    }}

    expected_after_del = List.replace_at(slots, 2, empty_slot())

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookState{
                      request_id: 15,
                      spells: [],
                      has_skill_bar: 1,
                      skill_bar: ^expected_after_del
                    }}

    # 8. 空列表重置技能栏 + list 查询
    reconnected = send_action(reconnected, action_msg(id2, 16, 4, skill_bar: []))

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookResult{request_id: 16, action: 4, status: 0, reason: "ok"}}

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookState{
                      request_id: 16,
                      has_skill_bar: 0,
                      skill_bar: []
                    }}

    reconnected = send_action(reconnected, action_msg(id2, 17, 0))

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookResult{request_id: 17, action: 0, status: 0, reason: "ok"}}

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookState{request_id: 17, spells: [], has_skill_bar: 0}}

    # 9. 填满 24 条后第 25 条返回 spell_limit_reached
    reconnected =
      Enum.reduce(1..24, reconnected, fn i, acc ->
        next =
          send_action(
            acc,
            action_msg(id2, 100 + i, 1,
              name: "槽位-#{i}",
              catalog_digest: @digest,
              program: @valid_prog
            )
          )

        assert_receive {:mmo_reliable, ^id2, 1,
                        %Session.SpellBookResult{action: 1, status: 0, reason: "ok"}}

        assert_receive {:mmo_reliable, ^id2, 1, %Session.SpellBookState{}}
        next
      end)

    _reconnected =
      send_action(
        reconnected,
        action_msg(id2, 200, 1, name: "槽位-25", catalog_digest: @digest, program: @valid_prog)
      )

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookResult{
                      request_id: 200,
                      action: 1,
                      status: 1,
                      reason: "spell_limit_reached",
                      spell_id: 0
                    }}

    refute_receive {:mmo_reliable, ^id2, 1, %Session.SpellBookState{request_id: 200}}, 100
  end

  test "过期身份与移交中拒绝 SpellBookAction 且不路由至 worker" do
    state = joined_connection(4002, 5)
    id = state.identity
    assert_receive {:mmo_reliable, ^id, 1, %Session.SpellBookState{request_id: 0}}
    # 排空初始可靠队列以便精准断言后续回复
    state = put_in(state.reliable[1], :queue.new())

    stale_action = action_msg(%{id | session_epoch: 99}, 31, 0)
    rejected = send_action(state, stale_action)
    [{bytes, _, _}] = :queue.to_list(rejected.reliable[1])

    assert {:ok,
            %Session.SpellBookResult{
              identity: ^id,
              request_id: 31,
              action: 0,
              status: 1,
              reason: "invalid_session"
            }} = Session.Codec.decode(bytes)

    transfer_state = %{state | pending_transfer: %{identity: id}}
    in_transfer = send_action(transfer_state, action_msg(id, 32, 0))
    [{bytes2, _, _}] = :queue.to_list(in_transfer.reliable[1])

    assert {:ok,
            %Session.SpellBookResult{
              identity: ^id,
              request_id: 32,
              action: 0,
              status: 1,
              reason: "transfer_in_progress"
            }} = Session.Codec.decode(bytes2)
  end
end
