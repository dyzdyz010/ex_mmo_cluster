defmodule NpcServer.NpcSkillBrainTest do
  @moduledoc "只测试：主脑等待技能的一个结果；中断由独立 Jev 请求裁决，手排 Body 事件。"
  use ExUnit.Case, async: false
  alias NpcServer.Brain.Llm

  defmodule Memory do
    def recent(_, _), do: []
    def recent_notes(_, _), do: []
    def search(_, _, _), do: []

    def put(cid, kind, key, value),
      do: Agent.update(:npc_runtime_memory, &Map.put(&1, {cid, kind, key}, value))

    def get(cid, kind, key), do: Agent.get(:npc_runtime_memory, &Map.get(&1, {cid, kind, key}))

    def journal(cid, text, position) do
      send(Process.whereis(__MODULE__), {:journal, cid, text, position})
      :ok
    end
  end

  setup do
    Process.register(self(), Memory)

    start_supervised!(%{
      id: :npc_runtime_memory,
      start: {Agent, :start_link, [fn -> %{} end, [name: :npc_runtime_memory]]}
    })

    :ok
  end

  # 只测试：在技能自身调用的持久化接口内冻结退出，控制最后一个Body命令的先后。
  defmodule ExitGate do
    use Agent

    def start_link(owner),
      do: Agent.start_link(fn -> %{owner: owner, body: nil} end, name: __MODULE__)

    def body(body), do: Agent.update(__MODULE__, &%{&1 | body: body})
    def recent(_, _), do: []
    def recent_notes(_, _), do: []
    def search(_, _, _), do: []
    def journal(_, _, _), do: :ok

    def get(_, "intention", _key), do: nil

    def get(_, _, _) do
      %{owner: owner, body: body} = Agent.get(__MODULE__, & &1)
      Process.flag(:trap_exit, true)
      send(owner, {:trapping_worker, self()})

      receive do
        {:EXIT, _, :shutdown} -> send(owner, {:shutdown_received, self()})
      end

      receive do
        :finish_shutdown -> :ok
      end

      NpcServer.Body.command(body, %{
        id: {:skill, 1, 991},
        verb: :move_to,
        position: {5, 6},
        tolerance: 0.5
      })

      exit(:shutdown)
    end
  end

  defmodule Body do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init(opts),
      do:
        {:ok,
         Map.put(
           opts,
           :brain,
           NpcServer.Runtime.init({Map.get(opts, :backend, Llm), opts.profile})
         )}

    def handle_call(:brain, _, s), do: {:reply, s.brain, s}

    def handle_call(:skill_context, {worker, _}, s) do
      send(s.owner, {:skill_worker, worker})
      {:reply, {:ok, %{actor: %{cid: 7}, world: :world, scene: :scene}}, s}
    end

    def handle_cast({:command, c}, s) do
      send(s.owner, {:command, c})
      {:noreply, s}
    end

    def handle_cast({:event, event}, s) do
      NpcServer.Runtime.handle_event(event, s.brain)
      {:noreply, s}
    end

    def handle_info({:npc_runtime_outcome, outcome}, s) do
      send(s.owner, {:runtime_outcome, outcome})
      {:noreply, s}
    end

    def handle_info({:npc_status_changed, _status}, s), do: {:noreply, s}
  end

  test "Routine writes and recalls memory through the same command runtime" do
    profile = %{
      memory: Memory,
      steps: [
        %{verb: :remember, key: "plan", text: "Build after gathering"},
        %{verb: :recall, key: "plan"}
      ]
    }

    body =
      start_supervised!(
        {Body, %{owner: self(), backend: NpcServer.Brain.Routine, profile: profile}}
      )

    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:runtime_outcome, %{id: 1, verb: :remember, status: :done}}
    next = put_in(observation(), [:self, :tick], 40)
    GenServer.cast(body, {:event, {:observation, next}})

    assert_receive {:runtime_outcome,
                    %{
                      id: 2,
                      verb: :recall,
                      status: :done,
                      data: %{
                        body: %{"text" => "Build after gathering", "position" => [1.0, 2.0, 3.0]}
                      }
                    }}

    refute_receive {:command, _}, 50
  end

  # 只测试：脚本后端直接产生技能命令，不理解模型工具格式或技能 worker 协议。
  defmodule Script do
    @behaviour NpcServer.Brain
    def init(profile), do: profile

    def handle_event({:observation, _}, %{started: false} = state),
      do:
        {[
           %{
             id: 1,
             verb: :skill,
             skill: :build,
             args: %{
               "definition" => String.duplicate("11", 32),
               "anchor_micro" => [8, 8, 8],
               "orientation" => 0
             }
           }
         ], %{state | started: true}}

    def handle_event({:outcome, outcome}, state) do
      send(state.owner, {:script_outcome, outcome})
      {[], state}
    end

    def handle_event(_, state), do: {[], state}
  end

  defmodule StopPolicy do
    @behaviour NpcServer.Scheduler
    def decide(context, config) do
      send(config.owner, {:policy_context, context})
      {:interrupt, :needs_attention}
    end
  end

  test "commands before the first observation are rejected without terminating the NPC" do
    profile = %{skills: %{build: %{}}, memory: Memory, owner: self(), started: false}
    body = start_supervised!({Body, %{owner: self(), backend: Script, profile: profile}})
    runtime = GenServer.call(body, :brain)

    for command <- [
          %{id: 70, verb: :skill, skill: :build, args: %{}},
          %{id: 71, verb: :recall, key: "plan"}
        ] do
      NpcServer.Body.command(runtime, command)
      id = command.id
      assert_receive {:runtime_outcome, %{id: ^id, status: :rejected, reason: :invalid_session}}
    end

    assert Process.alive?(body)
    refute_receive {:skill_worker, _}, 50
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:command, %{id: {:skill, 1, 1}, verb: :prefab_place}}
  end

  test "a script uses a configured interruption policy without a model endpoint" do
    profile = %{
      skills: %{build: %{}},
      memory: Memory,
      owner: self(),
      started: false,
      interrupt_policy: {StopPolicy, %{owner: self()}}
    }

    body = start_supervised!({Body, %{owner: self(), backend: Script, profile: profile}})
    runtime = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:command, %{id: {:skill, 1, 1}}}
    send(runtime, {:skill_check, 1})

    assert_receive {:policy_context,
                    %{skill: :build, observation: %{self: %{entity_id: 7}}, heard: []}}

    assert_receive {:command, %{id: {:skill, 1, :stop}, verb: :stop}}

    GenServer.cast(
      body,
      {:event,
       {:outcome, %{id: {:skill, 1, :stop}, verb: :stop, status: :done, reason: nil, data: %{}}}}
    )

    assert_receive {:script_outcome,
                    %{reason: {:interrupted, :needs_attention}, data: %{metrics: metrics}}}

    assert metrics.scheduler_request_count == 1
    assert metrics.parent_jev_request_count == 0
  end

  for {status, reason, data} <- [{:done, nil, %{seq: 41}}, {:rejected, :occupied, nil}] do
    @result {status, reason, data}
    test "script backend receives one build result: #{status}" do
      {status, reason, data} = @result
      profile = %{skills: %{build: %{}}, memory: Memory, owner: self(), started: false}
      body = start_supervised!({Body, %{owner: self(), backend: Script, profile: profile}})
      GenServer.cast(body, {:event, {:observation, observation()}})
      assert_receive {:command, %{id: {:skill, 1, 1}, verb: :prefab_place}}

      GenServer.cast(
        body,
        {:event,
         {:outcome,
          %{id: {:skill, 1, 1}, verb: :prefab_place, status: status, reason: reason, data: data}}}
      )

      assert_receive {:script_outcome,
                      %{id: 1, verb: :build, status: ^status, reason: ^reason} = outcome}

      # 成功的那一例带世界回执的事务号，拒绝的那一例没有回执（data 为 nil）：按本例的 data 取期望，
      # 不在编译期已知的 status 上比较（那样一例里恒假、类型检查告警）。
      for %{seq: seq} <- [data], do: assert(outcome.data.seq == seq)
      refute_receive {:script_outcome, _}, 50
      refute_receive {:command, _}, 50
    end
  end

  test "script cancellation waits for stop and ignores late skill success" do
    profile = %{skills: %{build: %{}}, memory: Memory, owner: self(), started: false}
    body = start_supervised!({Body, %{owner: self(), backend: Script, profile: profile}})
    runtime = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:command, %{id: {:skill, 1, 1}, verb: :prefab_place}}
    NpcServer.Body.command(runtime, %{id: 90, verb: :cancel_skill, call: 1})

    assert_receive {:script_outcome,
                    %{id: 90, verb: :cancel_skill, status: :done, data: %{call: 1}}}

    assert_receive {:command, %{id: {:skill, 1, :stop}, verb: :stop, settle: 1}}
    send(runtime, {:skill_finished, 1, {:ok, %{seq: 41}}})
    refute_receive {:script_outcome, _}, 50

    GenServer.cast(
      body,
      {:event,
       {:outcome, %{id: {:skill, 1, :stop}, verb: :stop, status: :done, reason: nil, data: %{}}}}
    )

    assert_receive {:script_outcome,
                    %{id: 1, verb: :build, status: :rejected, reason: :cancelled}}

    refute_receive {:script_outcome, _}, 50
  end

  defp call(name, args),
    do: %{
      "output" => [
        %{
          "type" => "function_call",
          "name" => name,
          "call_id" => "one",
          "arguments" => Jason.encode!(args)
        }
      ]
    }

  defp observation,
    do: %{
      self: %{entity_id: 7, position: {1.0, 2.0, 3.0}, tick: 1, grounded: true},
      pending: [],
      entities: [],
      balances: nil
    }

  @activities %{
    instructions: "Choose whether the current task should continue.",
    activities: %{
      "continue_task" => "No interruption is needed.",
      "stop_task" => "A player needs attention now."
    }
  }

  # 中断检查只由 interrupt_policy 开启；scheduler 是荒野施工内部分诊用的 endpoint，两者独立。
  defp profile(request) do
    %{
      goal: "放下已有定义",
      tools: %{1 => "镐"},
      memory: Memory,
      endpoint: %{model: "llm"},
      request: request,
      scheduler: %{model: "jev"},
      skills: %{build: %{}},
      interrupt_policy:
        {NpcServer.Jev,
         %{
           scheduler: %{model: "jev"},
           request: request,
           continue_activity: "continue_task",
           activities: @activities
         }}
    }
  end

  test "a long tool suppresses repeated LLM requests and exposes exactly its final World outcome" do
    owner = self()

    request = fn _endpoint, request ->
      input = Jason.decode!(request.input)
      send(owner, {:asked, input})

      if input["outcomes"] == [],
        do:
          {:ok,
           call("build", %{
             definition: String.duplicate("11", 32),
             anchor_micro: [8, 8, 8],
             orientation: 0
           })},
        else: {:ok, call("wait", %{seconds: 300})}
    end

    body = start_supervised!({Body, %{owner: owner, profile: profile(request)}})
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:asked, %{"outcomes" => []}}
    assert_receive {:command, %{id: {:skill, 1, 1}, verb: :prefab_place}}
    GenServer.cast(body, {:event, {:observation, observation()}})
    refute_receive {:asked, _}, 1_200

    GenServer.cast(
      body,
      {:event,
       {:outcome,
        %{id: {:skill, 1, 1}, verb: :prefab_place, status: :done, reason: nil, data: %{seq: 41}}}}
    )

    assert_receive {:asked,
                    %{
                      "outcomes" => [
                        %{
                          "verb" => "build",
                          "status" => "done",
                          "data" => %{"seq" => 41},
                          "command" => %{"tool" => "build"}
                        }
                      ]
                    }},
                   2_000

    assert_receive {:journal, 7, text, {1.0, 2.0, 3.0}}
    assert text =~ "status=done" and text =~ "anchor_micro" and text =~ "seq: 41"
  end

  test "Jev can interrupt while the skill is waiting; stopping Body precedes the final interrupted outcome" do
    owner = self()

    request = fn
      %{model: "jev"}, request ->
        send(owner, {:jev, request})
        {:ok, %{"answers" => %{"activity" => %{"choice" => "stop_task", "confidence" => 1.0}}}}

      %{model: "llm"}, request ->
        input = Jason.decode!(request.input)
        send(owner, {:asked, input})

        if input["outcomes"] == [],
          do:
            {:ok,
             call("build", %{
               definition: String.duplicate("11", 32),
               anchor_micro: [8, 8, 8],
               orientation: 0
             })},
          else: {:ok, call("wait", %{seconds: 300})}
    end

    body = start_supervised!({Body, %{owner: owner, profile: profile(request)}})
    brain = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:asked, _}
    assert_receive {:command, %{id: {:skill, 1, 1}}}
    send(brain, {:skill_check, 1})
    assert_receive {:jev, jev}
    refute String.contains?(jev.state, "放下")
    assert jev.questions.activity.criteria == @activities.activities
    # 没听到任何话：明确说没有，不把布尔值拼进句子。
    assert jev.state =~ "No recent speech was received."
    refute jev.state =~ ": false"
    assert_receive {:command, %{id: {:skill, 1, :stop}, verb: :stop}}
    refute_receive {:asked, _}, 1_200

    GenServer.cast(
      body,
      {:event,
       {:outcome, %{id: {:skill, 1, :stop}, verb: :stop, status: :done, reason: nil, data: %{}}}}
    )

    assert_receive {:asked,
                    %{
                      "outcomes" => [
                        %{
                          "verb" => "build",
                          "status" => "rejected",
                          "reason" => ["interrupted", "stop_task"],
                          "data" => %{
                            "metrics" => %{
                              "request_count" => nil,
                              "jev_request_count" => nil,
                              "parent_jev_request_count" => 1
                            }
                          }
                        }
                      ]
                    }},
                   2_000
  end

  test "stopping Body also terminates its brain and waiting skill worker" do
    request = fn _, _ ->
      {:ok,
       call("build", %{
         definition: String.duplicate("11", 32),
         anchor_micro: [8, 8, 8],
         orientation: 0
       })}
    end

    body = start_supervised!({Body, %{owner: self(), profile: profile(request)}})
    brain = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:skill_worker, worker}
    assert_receive {:command, %{id: {:skill, 1, 1}}}
    brain_ref = Process.monitor(brain)
    worker_ref = Process.monitor(worker)
    GenServer.stop(body, :normal)
    assert_receive {:DOWN, ^brain_ref, :process, ^brain, :shutdown}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :shutdown}
  end

  test "interruption waits for worker DOWN before issuing stop after its last Body command" do
    owner = self()

    request = fn
      %{model: "jev"}, _ ->
        {:ok, %{"answers" => %{"activity" => %{"choice" => "stop_task", "confidence" => 1.0}}}}

      %{model: "llm"}, request ->
        input = Jason.decode!(request.input)
        send(owner, {:asked, input})

        if input["outcomes"] == [],
          do: {:ok, call("wilderness", %{goal: "Build a path", tool_id: 1})},
          else: {:ok, call("wait", %{seconds: 300})}
    end

    start_supervised!({ExitGate, owner})
    configured = %{profile(request) | memory: ExitGate, skills: %{wilderness: %{}}}
    body = start_supervised!({Body, %{owner: owner, profile: configured}})
    :ok = ExitGate.body(body)
    brain = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:asked, _}
    assert_receive {:trapping_worker, worker}
    on_exit(fn -> Process.exit(worker, :kill) end)
    send(brain, {:skill_check, 1})
    assert_receive {:shutdown_received, ^worker}
    refute_receive {:command, %{verb: :stop}}, 150
    send(worker, :finish_shutdown)
    assert_receive {:command, first}
    assert first.id == {:skill, 1, 991} and first.verb == :move_to
    assert_receive {:command, %{id: {:skill, 1, :stop}, verb: :stop}}

    GenServer.cast(
      body,
      {:event,
       {:outcome, %{id: {:skill, 1, :stop}, verb: :stop, status: :done, reason: nil, data: %{}}}}
    )

    {:ok, timer} = :timer.send_interval(50, brain, {:observation, observation()})
    on_exit(fn -> :timer.cancel(timer) end)

    assert_receive {:asked,
                    %{
                      "outcomes" => [
                        %{"verb" => "wilderness", "reason" => ["interrupted", "stop_task"]}
                      ]
                    }},
                   2_000
  end

  test "a superseded stop reports stop_failed rather than claiming the interruption stopped Body" do
    owner = self()

    request = fn
      %{model: "jev"}, _ ->
        {:ok, %{"answers" => %{"activity" => %{"choice" => "stop_task", "confidence" => 1.0}}}}

      %{model: "llm"}, request ->
        input = Jason.decode!(request.input)
        send(owner, {:asked, input})

        if input["outcomes"] == [],
          do:
            {:ok,
             call("build", %{
               definition: String.duplicate("11", 32),
               anchor_micro: [8, 8, 8],
               orientation: 0
             })},
          else: {:ok, call("wait", %{seconds: 300})}
    end

    body = start_supervised!({Body, %{owner: owner, profile: profile(request)}})
    brain = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:asked, _}
    assert_receive {:command, %{id: {:skill, 1, 1}}}
    send(brain, {:skill_check, 1})
    assert_receive {:command, %{id: {:skill, 1, :stop}, verb: :stop}}

    GenServer.cast(
      body,
      {:event,
       {:outcome,
        %{id: {:skill, 1, :stop}, verb: :stop, status: :superseded, reason: nil, data: nil}}}
    )

    {:ok, timer} = :timer.send_interval(50, brain, {:observation, observation()})
    on_exit(fn -> :timer.cancel(timer) end)

    assert_receive {:asked,
                    %{
                      "outcomes" => [
                        %{
                          "verb" => "build",
                          "status" => "rejected",
                          "reason" => ["stop_failed", "superseded", nil]
                        }
                      ]
                    }},
                   2_000

    refute_receive {:command, %{verb: :stop}}, 100
  end

  test "a crashed worker reports unknown child metrics and the known parent Jev count" do
    owner = self()

    request = fn _, request ->
      input = Jason.decode!(request.input)
      send(owner, {:asked, input})

      if input["outcomes"] == [],
        do:
          {:ok,
           call("build", %{
             definition: String.duplicate("11", 32),
             anchor_micro: [8, 8, 8],
             orientation: 0
           })},
        else: {:ok, call("wait", %{seconds: 300})}
    end

    body = start_supervised!({Body, %{owner: owner, profile: profile(request)}})
    brain = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:asked, _}
    assert_receive {:skill_worker, worker}
    assert_receive {:command, %{id: {:skill, 1, 1}}}
    Process.exit(worker, :kill)
    {:ok, timer} = :timer.send_interval(50, brain, {:observation, observation()})
    on_exit(fn -> :timer.cancel(timer) end)

    assert_receive {:asked,
                    %{
                      "outcomes" => [
                        %{
                          "reason" => ["skill_failed", "killed"],
                          "data" => %{
                            "metrics" => %{
                              "request_count" => nil,
                              "jev_request_count" => nil,
                              "parent_jev_request_count" => 0
                            }
                          }
                        }
                      ]
                    }},
                   2_000

    assert_receive {:journal, 7, text, _}
    assert text =~ "status=rejected" and text =~ "skill_failed" and text =~ "killed"
  end

  # —— 2026-10-06 评审修复的回归：取消、结算、中断策略的契约 ——

  defmodule RecordPolicy do
    @behaviour NpcServer.Scheduler
    def decide(context, config) do
      send(config.owner, {:policy_context, context})
      Map.get(config, :answer, :continue)
    end
  end

  defp script_body(extra \\ %{}) do
    profile =
      Map.merge(%{skills: %{build: %{}}, memory: Memory, owner: self(), started: false}, extra)

    body = start_supervised!({Body, %{owner: self(), backend: Script, profile: profile}})
    runtime = GenServer.call(body, :brain)
    GenServer.cast(body, {:event, {:observation, observation()}})
    assert_receive {:command, %{id: {:skill, 1, 1}, verb: :prefab_place}}
    {body, runtime}
  end

  defp body_outcome(body, outcome), do: GenServer.cast(body, {:event, {:outcome, outcome}})

  test "cancel_skill has its own outcome: a call that is not running is rejected, nothing is stopped" do
    {_body, runtime} = script_body()
    NpcServer.Body.command(runtime, %{id: 91, verb: :cancel_skill, call: 77})

    assert_receive {:script_outcome,
                    %{id: 91, verb: :cancel_skill, status: :rejected, reason: :no_active_skill}}

    refute_receive {:command, %{verb: :stop}}, 100
  end

  test "results of a cancelled skill that settle before the stop are reported in its terminal" do
    {body, runtime} = script_body()
    NpcServer.Body.command(runtime, %{id: 92, verb: :cancel_skill, call: 1})
    assert_receive {:script_outcome, %{id: 92, verb: :cancel_skill, status: :done}}
    assert_receive {:command, %{id: {:skill, 1, :stop}, verb: :stop, settle: 1}}

    # 已投递的 prefab_place 在取消请求之后才落定：它仍是这次调用造成的世界变化。
    body_outcome(body, %{
      id: {:skill, 1, 1},
      verb: :prefab_place,
      status: :done,
      reason: nil,
      data: %{seq: 55}
    })

    refute_receive {:script_outcome, %{id: 1}}, 100

    body_outcome(body, %{
      id: {:skill, 1, :stop},
      verb: :stop,
      status: :done,
      reason: nil,
      data: %{}
    })

    assert_receive {:script_outcome,
                    %{
                      id: 1,
                      verb: :build,
                      status: :rejected,
                      reason: :cancelled,
                      data: %{
                        settled: [
                          %{verb: :prefab_place, status: :done, reason: nil, data: %{seq: 55}}
                        ]
                      }
                    }}
  end

  test "an interruption policy that cannot answer leaves the skill running and is counted" do
    {body, runtime} =
      script_body(%{
        interrupt_policy: {RecordPolicy, %{owner: self(), answer: {:error, :timeout}}}
      })

    send(runtime, {:skill_check, 1})
    assert_receive {:policy_context, %{skill: :build}}
    refute_receive {:command, %{verb: :stop}}, 200

    body_outcome(body, %{
      id: {:skill, 1, 1},
      verb: :prefab_place,
      status: :done,
      reason: nil,
      data: %{seq: 41}
    })

    assert_receive {:script_outcome,
                    %{
                      id: 1,
                      status: :done,
                      data: %{metrics: %{scheduler_request_count: 1, scheduler_error_count: 1}}
                    }}
  end

  test "direct speech alone checks interruption; the ordered tail survives skill completion and the next start" do
    {body, runtime} = script_body(%{interrupt_policy: {RecordPolicy, %{owner: self()}}})
    overheard = %{speaker_id: 5, target_id: 8, text: "说给邻居听"}
    direct = %{speaker_id: 5, target_id: 7, text: "先停一下"}
    send(runtime, {:heard, overheard})
    refute_receive {:policy_context, _}, 100
    send(runtime, {:heard, direct})
    assert_receive {:policy_context, %{heard: [^overheard, ^direct]}}
    refute_receive {:command, %{verb: :stop}}, 50

    body_outcome(body, %{
      id: {:skill, 1, 1},
      verb: :prefab_place,
      status: :done,
      reason: nil,
      data: %{seq: 41}
    })

    assert_receive {:script_outcome, %{id: 1, status: :done}}
    assert NpcServer.Runtime.observe(runtime).heard == [overheard, direct]

    NpcServer.Body.command(runtime, %{
      id: 2,
      verb: :skill,
      skill: :build,
      args: %{
        "definition" => String.duplicate("11", 32),
        "anchor_micro" => [8, 8, 8],
        "orientation" => 0
      }
    })

    assert_receive {:command, %{id: {:skill, 2, 1}}}
    assert NpcServer.Runtime.observe(runtime).heard == [overheard, direct]
  end

  test "a scheduler endpoint alone (wilderness triage) does not turn on interruption checks" do
    owner = self()

    {_body, runtime} =
      script_body(%{
        scheduler: %{model: "jev"},
        activities: @activities,
        request: fn _, _ ->
          send(owner, :jev_asked)
          {:ok, %{"answers" => %{"activity" => %{"choice" => "stop_task", "confidence" => 1.0}}}}
        end
      })

    send(runtime, {:skill_check, 1})
    refute_receive :jev_asked, 300
    refute_receive {:command, %{verb: :stop}}, 50
  end

  test "observations are not queued in a skill worker that never reads them" do
    {body, runtime} = script_body()
    assert_receive {:skill_worker, worker}
    for _ <- 1..50, do: GenServer.cast(body, {:event, {:observation, observation()}})

    # 屏障：Body 已把 50 个观察转给 Runtime，Runtime 按序处理完它们之后才回这条 recall 的结果。
    GenServer.call(body, :brain)
    NpcServer.Body.command(runtime, %{id: 93, verb: :recall, key: "none"})
    assert_receive {:runtime_outcome, %{id: 93, verb: :recall}}
    assert {:message_queue_len, 0} == Process.info(worker, :message_queue_len)
  end
end
