defmodule WorldServer.PartyTest do
  @moduledoc """
  测试 `WorldServer.Party` 与 `WorldServer.Party.Chat` 的队伍成员不变量、跨距离队内聊天路由与防风暴护栏：
  - `PARTY-CHAT-1`：文本合法性、个人频控、NPC 新话题冷却、8 句 NPC 连续发言上限、真人插话重置、幂等重放与空闲过期；
  - `PARTY-CORE-1`：建队、`slug` 幂等 `ensure_party`、单角色单队互斥、退队移交队长与末人解散、跨距离向全队投递 `{:mmo_party, msg}`；
  - `SESSION-LOOKUP-1`：`WorldServer.Session.lookup_owners/2` 随会话上线与退出准确反映在线归属。
  """
  use ExUnit.Case, async: true

  alias WorldServer.{Party, Session}
  alias WorldServer.Party.Chat

  defmodule FakeScene do
    def join(_ref, _identity, _character, _owner),
      do:
        {:ok,
         spawn_link(fn ->
           receive do
             _ -> :ok
           end
         end)}

    def join(_ref, _identity, _character),
      do:
        {:ok,
         spawn_link(fn ->
           receive do
             _ -> :ok
           end
         end)}

    def leave(_ref, _identity, _reason), do: :ok
  end

  defp sample_party do
    %{
      id: 1,
      name: "青岚拓荒队",
      leader_cid: 101,
      members: [
        %{cid: 101, name: "石砚", kind: 1, role: :leader},
        %{cid: 102, name: "柳莺", kind: 1, role: :member},
        %{cid: 201, name: "玩家甲", kind: 0, role: :member}
      ]
    }
  end

  describe "PARTY-CHAT-1: Party.Chat 纯接纳与防风暴护栏" do
    test "文本、频控、NPC 新话题冷却、8 句上限、玩家重置与幂等重放" do
      party = sample_party()
      state = Chat.new()

      # 1. 非法文本拒收（空串、控制字符）
      {state, {:error, :empty_text}, []} =
        Chat.say(
          state,
          party,
          101,
          %{request_id: 1, target_id: 0, conversation_id: 0, text: "   "},
          1_000,
          1_000,
          1
        )

      {state, {:error, :invalid_text}, []} =
        Chat.say(
          state,
          party,
          101,
          %{request_id: 2, target_id: 0, conversation_id: 0, text: "hello\x00world"},
          1_500,
          1_500,
          1
        )

      # 2. 正常开启队内新话题，全队成员（含自身）均在 recipients 中
      req = %{request_id: 3, target_id: 102, conversation_id: 0, text: "西门地基已平"}

      {state, {:ok, msg}, recipients} =
        Chat.say(state, party, 101, req, 5_000, 1_700_000_000_000, 10)

      assert msg.channel == :party
      assert msg.party_id == 1
      assert msg.conversation_id == 10
      assert msg.turn == 1
      assert msg.speaker_id == 101
      assert msg.target_id == 102
      assert recipients == [101, 102, 201]

      # 3. 同一 request_id + 同指纹幂等重放，不重复投递
      {state, {:ok, ^msg}, []} =
        Chat.say(state, party, 101, req, 5_100, 1_700_000_000_100, 11)

      # 4. 同一 request_id + 不同正文冲突拒收
      {state, {:error, :request_conflict}, []} =
        Chat.say(state, party, 101, %{req | text: "改口"}, 5_200, 1_700_000_000_200, 11)

      # 5. NPC 2 秒内连发被频控拦截
      {state, {:error, :rate_limited}, []} =
        Chat.say(
          state,
          party,
          101,
          %{request_id: 4, target_id: 0, conversation_id: 10, text: "太快"},
          6_000,
          1_700_000_001_000,
          11
        )

      # 6. NPC 300 秒内再开新话题被 :topic_rate_limited 拦截
      {state, {:error, :topic_rate_limited}, []} =
        Chat.say(
          state,
          party,
          101,
          %{request_id: 5, target_id: 0, conversation_id: 0, text: "再开新话题"},
          20_000,
          1_700_000_015_000,
          11
        )

      # 7. 同会话继续对话至第 8 句（当前已有 1 句），第 9 句 NPC 发言触 :conversation_limit
      {state, _} =
        Enum.reduce(2..8, {state, 6}, fn turn, {acc, req_id} ->
          speaker = if rem(turn, 2) == 0, do: 102, else: 101
          now = 25_000 + turn * 3_000

          {next, {:ok, m}, _} =
            Chat.say(
              acc,
              party,
              speaker,
              %{request_id: req_id, target_id: 0, conversation_id: 10, text: "第#{turn}句"},
              now,
              now,
              99
            )

          assert m.turn == turn
          {next, req_id + 1}
        end)

      {state, {:error, :conversation_limit}, []} =
        Chat.say(
          state,
          party,
          101,
          %{request_id: 20, target_id: 0, conversation_id: 10, text: "第9句NPC"},
          60_000,
          60_000,
          99
        )

      # 8. 真人玩家（kind=0）插话清零 npc_turns，随后 NPC 可恢复发言
      {state, {:ok, player_msg}, _} =
        Chat.say(
          state,
          party,
          201,
          %{request_id: 1, target_id: 101, conversation_id: 10, text: "辛苦了继续"},
          65_000,
          65_000,
          99
        )

      assert player_msg.speaker_kind == 0

      {state, {:ok, resumed}, _} =
        Chat.say(
          state,
          party,
          101,
          %{request_id: 21, target_id: 201, conversation_id: 10, text: "收到"},
          68_000,
          68_000,
          99
        )

      assert resumed.turn == 10

      # 9. 空闲 180 秒后会话过期
      {_state, {:error, :conversation_expired}, []} =
        Chat.say(
          state,
          party,
          102,
          %{request_id: 30, target_id: 0, conversation_id: 10, text: "太晚了"},
          68_000 + 180_000,
          68_000 + 180_000,
          99
        )
    end
  end

  describe "PARTY-CORE-1: WorldServer.Party 成员管理与跨距离投递" do
    test "ensure_party 幂等建队、成员变动推送、跨距离队聊与队长移交/解散" do
      test_pid = self()

      profiles = %{
        101 => %{name: "石砚", kind: 1},
        102 => %{name: "柳莺", kind: 1},
        103 => %{name: "岳衡", kind: 1}
      }

      # 三个独立进程模拟分布在不同 Scene / 不同坐标的在线成员
      receivers =
        for cid <- [101, 102, 103], into: %{} do
          pid =
            spawn_link(fn ->
              loop = fn loop ->
                receive do
                  msg ->
                    send(test_pid, {:delivered, cid, msg})
                    loop.(loop)
                end
              end

              loop.(loop)
            end)

          {cid, %{pid: pid, identity: %{scene_id: rem(cid, 2) + 1}, scene_id: rem(cid, 2) + 1}}
        end

      party_srv =
        start_supervised!(
          {Party,
           persist: false,
           lookup_owners_fn: fn cids -> Map.take(receivers, cids) end,
           character_lookup_fn: fn cids -> Map.take(profiles, cids) end}
        )

      {:ok, party} =
        Party.ensure_party(party_srv, "qinglan_pioneers", "青岚拓荒队", 102, [101, 102, 103])

      assert party.slug == "qinglan_pioneers"
      assert party.leader_cid == 102
      assert Enum.map(party.members, & &1.cid) == [102, 101, 103]

      # 幂等重跑得到同一 party_id
      {:ok, same} =
        Party.ensure_party(party_srv, "qinglan_pioneers", "青岚拓荒队", 102, [101, 102, 103])

      assert same.id == party.id

      # 单角色单队互斥：101 不能再建新队
      assert {:error, :already_in_party} = Party.create(party_srv, 101, "别队")

      # 队内发言：跨不同 Scene 全员即时收到 {:mmo_party, msg}
      {:ok, msg} =
        Party.say(party_srv, 103, %{
          request_id: 1,
          target_id: 101,
          conversation_id: 0,
          text: "西门台地已整平，可以铺石阶了"
        })

      assert msg.speaker_name == "岳衡"

      for cid <- [101, 102, 103] do
        assert_receive {:delivered, ^cid, {:mmo_party, ^msg}}, 1_000
      end

      # 非队员发言显式拒收
      assert {:error, :not_in_party} =
               Party.say(party_srv, 999, %{
                 request_id: 1,
                 target_id: 0,
                 conversation_id: 0,
                 text: "路人"
               })

      # 队长退队自动移交给下一位成员（101）
      assert :ok = Party.leave(party_srv, 102)
      assert :none = Party.party_of(party_srv, 102)

      assert {:ok, %{leader_cid: 101, members: [%{cid: 101}, %{cid: 103}]}} =
               Party.party_of(party_srv, 101)

      # 剩余全员退队自动解散队伍并释放 slug
      assert :ok = Party.leave(party_srv, 101)
      assert :ok = Party.leave(party_srv, 103)
      assert :none = Party.party_by_slug(party_srv, "qinglan_pioneers")
    end
  end

  describe "SESSION-LOOKUP-1: WorldServer.Session.lookup_owners/2" do
    test "返回在线角色归属并在 owner 进程退出后移除" do
      session = start_supervised!({Session, []})
      parent = self()

      owner_pid =
        spawn(fn ->
          {identity, {:ok, _player}} =
            Session.claim(
              session,
              FakeScene,
              %{scene_id: 1, scene_epoch: 1, scene_ref: :fake_scene},
              %{id: 8801, name: "测试员", kind: "npc"}
            )

          send(parent, {:claimed, identity})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:claimed, identity}, 2_000

      owners = Session.lookup_owners(session, [8801, 8802])
      assert %{8801 => %{pid: ^owner_pid, identity: ^identity, scene_id: 1}} = owners
      refute Map.has_key?(owners, 8802)

      ref = Process.monitor(owner_pid)
      send(owner_pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^owner_pid, :normal}, 1_000
      # 等待 Session 处理完 DOWN
      _ = :sys.get_state(session)
      assert %{} == Session.lookup_owners(session, [8801])
    end

    test "online_human_count/1 无锁只计真人玩家，排除 NPC，离场后归零" do
      table = :"test_online_humans_#{System.unique_integer([:positive])}"
      session = start_supervised!({Session, online_table: table})
      parent = self()

      spawn_claim = fn cid, kind ->
        spawn(fn ->
          {_id, {:ok, _p}} =
            Session.claim(
              session,
              FakeScene,
              %{scene_id: 1, scene_epoch: 1, scene_ref: :fake_scene},
              %{id: cid, name: "c#{cid}", kind: kind}
            )

          send(parent, {:claimed, cid})

          receive do
            :stop -> :ok
          end
        end)
      end

      assert Session.online_human_count(table) == 0

      npc_pid = spawn_claim.(9001, "npc")
      assert_receive {:claimed, 9001}, 2_000
      assert Session.online_human_count(table) == 0

      player_pid = spawn_claim.(9002, "player")
      assert_receive {:claimed, 9002}, 2_000
      assert Session.online_human_count(table) == 1

      send(player_pid, :stop)
      ref = Process.monitor(player_pid)
      assert_receive {:DOWN, ^ref, :process, ^player_pid, :normal}, 2_000
      _ = :sys.get_state(session)
      assert Session.online_human_count(table) == 0

      send(npc_pid, :stop)
    end
  end
end
