defmodule NpcServer.MindCore.Store do
  @moduledoc """
  四层心智（MindCore）不可变单写者状态存储（P-5）。

  所有心智栏位集中于单一不可变结构体，通过 `commit/4`（或 `commit!/4`）在信任边界一次性校验写者权限与结构不变量：
  - 每个受保护栏位只有一个授权写者，越权写一律返回 `{:error, {:unauthorized_writer, writer, column}}`；
  - 事实日志按事实种类严格限定单写者；`:said`（`:outer` 写）与 `:stuck`（`:decide` 写）恒带 `judged: true`，
    从结构上消除 P2-2 自打断缺陷；
  - `consume_slot_answer/3` 原子地消费并移除 `slot_answers` 中的补槽答案，同时把槽名记入 `frame_binding[fid].answered_slots`，
    使 B-7 区域收窄回退永不撤回已由表思考显式回答的区域槽（结构上根治 P0-1）；
  - `:add_node` 在提交时运行 `indirect_ancestors_wait_on?/3`，同时检查 `after` 边与父子等待边，保证待办树无环；
  - `to_map/1` 与 `from_map/1` 提供全字符串键、元组列表编码的无损 JSON 冷重启持久化往返。
  """

  alias NpcServer.Abilities

  @max_regions_queried 32
  @max_active_concerns 8
  @max_boot_roles 8
  @max_direction_title_chars 120
  @max_direction_note_chars 300
  @default_tree_retention_minutes 48 * 60
  @default_keep_recent_facts 120
  @default_keep_recent_diary 48
  @default_keep_recent_judgments 64
  @default_max_closed_concerns 16
  @natural_terminal_states [:done, :failed, :expired, :upstream_failed]
  @role_id_regex ~r/^[a-z][a-z0-9_]{0,30}$/
  @minutes_per_day 1440

  @node_kinds [:schedule, :todo, :subgoal, :command]
  @closed_outcomes [:done, :given_up]
  @run_statuses [:completed, :failed, :interrupted]
  @concern_statuses [:active, :paused, :resolved, :dropped]
  @active_concern_statuses [:active, :paused]
  @frame_states [
    :binding,
    :suspended_for_thinking,
    :running,
    :suspended,
    :completed,
    :failed,
    :interrupted,
    :voided
  ]
  @terminal_frame_states [:completed, :failed, :interrupted, :voided]
  @voidable_frame_states [:binding, :suspended_for_thinking, :suspended]
  @awaiting_reasons [:stop_and_think, :stuck, :slot_open, :review, :idle_gap]
  @slot_answer_modes [:pick, :values]
  @exp_sources [:g0, :outer, :inner]
  @judgment_verdicts [:judged, :dropped]
  @role_allowed_keys MapSet.new([:id, :title, :description, "id", "title", "description"])
  @concern_allowed_keys MapSet.new([
                          :id,
                          :title,
                          :note,
                          :phase,
                          :status,
                          "id",
                          "title",
                          "note",
                          "phase",
                          "status"
                        ])

  @fact_writers %{
    outcome: :slot,
    world_event: :slot,
    fell_asleep: :slot,
    woke_up: :slot,
    heard: :body,
    hit: :body,
    projectile_hit: :body,
    body_changed: :body,
    said: :outer,
    window_ended_unstarted: :decide,
    after_not_done: :decide,
    cannot_start: :decide,
    stuck: :decide,
    review: :decide
  }

  # 每种操作唯一归属一栏；该栏再唯一归属一个写者（:facts 按事实种类分派写者）。
  @op_columns %{
    add_node: :tree,
    close_node: :tree,
    set_not_before: :not_before_planned,
    clear_not_before: :not_before_planned,
    set_tier: :tier,
    set_last_run: :last_run,
    open_frame: :frame_binding,
    bind_slot: :frame_binding,
    retry_region: :frame_binding,
    await_thought_on_frame: :frame_binding,
    resume_frame_binding: :frame_binding,
    void_frame: :frame_binding,
    run_frame: :frame_progress,
    step_frame: :frame_progress,
    suspend_frame: :frame_progress,
    end_frame: :frame_progress,
    append_fact: :facts,
    write_experience: :experiences,
    retire_experience: :experiences,
    record_experience_stat: :experience_stats,
    append_way_judgment: :way_judgments,
    append_diary: :diary,
    set_understanding: :understanding,
    note_region: :regions_noted,
    record_queried_region: :regions_queried,
    note_source: :sources_noted,
    add_concern: :concerns,
    update_concern: :concerns,
    advance_decide_cursor: :decide_cursor,
    advance_inner_cursor: :inner_cursor,
    advance_retain_cursor: :retain_cursor,
    advance_retain_diary_cursor: :retain_diary_cursor,
    set_awaiting_thought: :awaiting_thought,
    clear_awaiting_thought: :awaiting_thought,
    put_slot_answer: :slot_answers,
    set_boot: :boot
  }

  @column_writers %{
    tree: :accept,
    not_before_planned: :accept,
    tier: :importance,
    last_run: :slot,
    frame_binding: :decide,
    frame_progress: :slot,
    experiences: :accept,
    experience_stats: :slot,
    way_judgments: :accept,
    diary: :accept,
    understanding: :accept,
    regions_noted: :accept,
    regions_queried: :slot,
    sources_noted: :accept,
    concerns: :accept,
    decide_cursor: :decide,
    inner_cursor: :inner,
    retain_cursor: :memory,
    retain_diary_cursor: :memory,
    awaiting_thought: :decide,
    slot_answers: :accept,
    boot: :boot
  }

  @id_prefixes %{
    schedule: "s",
    todo: "t",
    subgoal: "g",
    command: "c",
    frame: "f",
    concern: "k"
  }

  @required_map_keys [
    "version",
    "tree",
    "not_before_planned",
    "tier",
    "last_run",
    "frame_binding",
    "frame_progress",
    "facts",
    "experiences",
    "experience_stats",
    "way_judgments",
    "diary",
    "understanding",
    "regions_noted",
    "regions_queried",
    "sources_noted",
    "decide_cursor",
    "inner_cursor",
    "awaiting_thought",
    "slot_answers",
    "boot",
    "seq"
  ]
  @optional_map_keys ["retain_cursor", "retain_diary_cursor", "diary_dropped", "concerns"]

  @type game_time :: %{day: integer(), minute: non_neg_integer()}
  @type window :: %{day: integer(), from: non_neg_integer(), to: non_neg_integer()}
  @type node_kind :: :schedule | :todo | :subgoal | :command
  @type frame_state ::
          :binding
          | :suspended_for_thinking
          | :running
          | :suspended
          | :completed
          | :failed
          | :interrupted
          | :voided

  @type t :: %__MODULE__{
          version: non_neg_integer(),
          tree: %{optional(String.t()) => map()},
          not_before_planned: %{optional(String.t()) => game_time()},
          tier: %{optional(String.t()) => 1..4},
          last_run: %{optional(String.t()) => map()},
          frame_binding: %{optional(String.t()) => map()},
          frame_progress: %{optional(String.t()) => map()},
          facts: [map()],
          experiences: %{optional(String.t()) => map()},
          experience_stats: %{optional({String.t(), pos_integer()}) => map()},
          way_judgments: [map()],
          diary: [map()],
          diary_dropped: non_neg_integer(),
          understanding: String.t(),
          regions_noted: %{optional(String.t()) => map()},
          regions_queried: [map()],
          sources_noted: %{optional(String.t()) => map()},
          concerns: %{optional(String.t()) => map()},
          decide_cursor: non_neg_integer(),
          inner_cursor: non_neg_integer(),
          retain_cursor: non_neg_integer(),
          retain_diary_cursor: non_neg_integer(),
          awaiting_thought: map() | nil,
          slot_answers: %{optional({String.t(), String.t()}) => map()},
          boot: map() | nil,
          seq: map()
        }

  defstruct version: 0,
            tree: %{},
            not_before_planned: %{},
            tier: %{},
            last_run: %{},
            frame_binding: %{},
            frame_progress: %{},
            facts: [],
            experiences: %{},
            experience_stats: %{},
            way_judgments: [],
            diary: [],
            diary_dropped: 0,
            understanding: "",
            regions_noted: %{},
            regions_queried: [],
            sources_noted: %{},
            concerns: %{},
            decide_cursor: 0,
            inner_cursor: 0,
            retain_cursor: 0,
            retain_diary_cursor: 0,
            awaiting_thought: nil,
            slot_answers: %{},
            boot: nil,
            seq: %{
              schedule: 0,
              todo: 0,
              subgoal: 0,
              command: 0,
              frame: 0,
              fact: 0,
              concern: 0,
              order: 0
            }

  # ---------------------------------------------------------------- 构造与时间换算

  @doc "创建新的空心智存储；可选 `:experiences` 列表用于登记启动经验（如 `G0.experiences/0`）。"
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    seeded =
      opts
      |> Keyword.get(:experiences, [])
      |> Map.new(fn exp ->
        normalized = %{
          name: exp.name,
          version: Map.get(exp, :version, 1),
          intent: exp.intent,
          params: Map.get(exp, :params, %{}),
          steps: Map.get(exp, :steps, %{}),
          source: Map.get(exp, :source, :g0),
          retired: Map.get(exp, :retired, false),
          updated_at: normalize_time(Map.get(exp, :updated_at, %{day: 1, minute: 0}))
        }

        {normalized.name, normalized}
      end)

    %__MODULE__{experiences: seeded}
  end

  @doc "将游戏时刻（`%{day, minute}` 或 `MmoContracts.WorldTime.at/1` 的 `%{day, minute_of_day}`）换算为绝对游戏分钟。"
  @spec to_game_minute(map()) :: integer()
  def to_game_minute(%{day: d, minute: m}) when is_integer(d) and is_integer(m),
    do: d * @minutes_per_day + m

  def to_game_minute(%{day: d, minute_of_day: m}) when is_integer(d) and is_integer(m),
    do: d * @minutes_per_day + m

  @doc "将绝对游戏分钟换算为标准游戏时刻 `%{day, minute}`。"
  @spec from_game_minute(integer()) :: game_time()
  def from_game_minute(abs_min) when is_integer(abs_min) do
    %{
      day: Integer.floor_div(abs_min, @minutes_per_day),
      minute: Integer.mod(abs_min, @minutes_per_day)
    }
  end

  @doc "将输入时刻规范化为 `%{day, minute}`。"
  @spec normalize_time(map()) :: game_time()
  def normalize_time(%{day: d, minute: m}) when is_integer(d) and is_integer(m),
    do: %{day: d, minute: m}

  def normalize_time(%{day: d, minute_of_day: m}) when is_integer(d) and is_integer(m),
    do: %{day: d, minute: m}

  @doc "返回时段 `%{day, from, to}` 的绝对游戏分钟闭开区间 `{abs_from, abs_to}`。"
  @spec window_bounds(window()) :: {integer(), integer()}
  def window_bounds(%{day: d, from: f, to: t})
      when is_integer(d) and is_integer(f) and is_integer(t) do
    {d * @minutes_per_day + f, d * @minutes_per_day + t}
  end

  # ---------------------------------------------------------------- 统一单写者提交入口

  @doc """
  按单写者表提交一次状态变更，返回 `{:ok, new_store}` 或 `{:error, reason}`。

  若写者不是该栏位（或该事实种类）的唯一授权写者，返回 `{:error, {:unauthorized_writer, writer, column}}`。
  """
  @spec commit(t(), atom(), atom(), map()) :: {:ok, t()} | {:error, term()}
  def commit(%__MODULE__{} = store, writer, op, payload)
      when is_atom(writer) and is_atom(op) and is_map(payload) do
    case Map.fetch(@op_columns, op) do
      :error ->
        {:error, {:unknown_op, op}}

      {:ok, :facts} ->
        apply_append_fact(store, writer, payload)

      {:ok, column} ->
        case Map.fetch!(@column_writers, column) do
          ^writer -> apply_op(store, op, payload)
          _expected -> {:error, {:unauthorized_writer, writer, column}}
        end
    end
  end

  @doc "同 `commit/4`，失败时抛出 `ArgumentError`。"
  @spec commit!(t(), atom(), atom(), map()) :: t()
  def commit!(%__MODULE__{} = store, writer, op, payload) do
    case commit(store, writer, op, payload) do
      {:ok, new_store} -> new_store
      {:error, reason} -> raise ArgumentError, "Store commit failed: #{inspect(reason)}"
    end
  end

  @doc """
  决策循环（`:decide`）消费指定帧与槽的补槽答案：
  - 若存在：原子移除 `slot_answers[{frame_id, slot}]` 并将 `slot` 记入 `frame_binding[frame_id].answered_slots`，
    返回 `{:ok, answer, new_store}`；
  - 若不存在或帧不存在：返回 `:none`。
  """
  @spec consume_slot_answer(t(), String.t(), String.t()) :: {:ok, map(), t()} | :none
  def consume_slot_answer(%__MODULE__{} = store, frame_id, slot)
      when is_binary(frame_id) and is_binary(slot) do
    key = {frame_id, slot}

    with {:ok, answer} <- Map.fetch(store.slot_answers, key),
         {:ok, frame} <- Map.fetch(store.frame_binding, frame_id) do
      answered =
        if slot in frame.answered_slots,
          do: frame.answered_slots,
          else: frame.answered_slots ++ [slot]

      updated_frame = %{frame | answered_slots: answered}

      new_store = %{
        store
        | version: store.version + 1,
          slot_answers: Map.delete(store.slot_answers, key),
          frame_binding: Map.put(store.frame_binding, frame_id, updated_frame)
      }

      {:ok, answer, new_store}
    else
      :error -> :none
    end
  end

  # ---------------------------------------------------------------- 只读查询辅助函数

  @doc "查看某类型（`:schedule | :todo | :subgoal | :command | :frame | :fact`）的下一个单调 ID。"
  @spec next_id(t(), :schedule | :todo | :subgoal | :command | :frame | :fact) ::
          String.t() | pos_integer()
  def next_id(%__MODULE__{seq: seq}, :fact), do: seq.fact + 1

  def next_id(%__MODULE__{seq: seq}, kind) when is_map_key(@id_prefixes, kind) do
    Map.fetch!(@id_prefixes, kind) <> Integer.to_string(Map.fetch!(seq, kind) + 1)
  end

  @doc "返回决策游标之后所有尚未判过的事实（`:said` 与 `:stuck` 恒为 `judged: true`，自动跳过）。"
  @spec unjudged_facts(t()) :: [map()]
  def unjudged_facts(%__MODULE__{facts: facts, decide_cursor: cursor}) do
    Enum.filter(facts, fn fact -> fact.id > cursor and not fact.judged end)
  end

  @doc "返回合并后的命名区域表（启动区域 + 表思考记下的区域，按名字索引）。"
  @spec named_regions(t()) :: %{optional(String.t()) => map()}
  def named_regions(%__MODULE__{boot: boot, regions_noted: noted}) do
    boot_regions =
      case boot do
        %{regions: regions} when is_list(regions) ->
          Map.new(regions, fn r -> {r.name, Map.put(r, :source, :boot)} end)

        _ ->
          %{}
      end

    noted_regions =
      Map.new(noted, fn {name, r} -> {name, Map.put(r, :source, :noted)} end)

    Map.merge(boot_regions, noted_regions)
  end

  @doc "返回活跃自驱牵挂（`:active` / `:paused`）的结构上限（#{@max_active_concerns}）。"
  @spec max_active_concerns() :: pos_integer()
  def max_active_concerns, do: @max_active_concerns

  @doc "返回 `boot.roles` 常驻岗位的结构上限（#{@max_boot_roles}）。"
  @spec max_boot_roles() :: pos_integer()
  def max_boot_roles, do: @max_boot_roles

  @doc "校验并规范化单条 `boot.roles` 岗位定义（`Registry` 与 `Store` 共享唯一真相源，拒绝执行字段）。"
  @spec validate_boot_role(term()) :: {:ok, map()} | {:error, term()}
  def validate_boot_role(role) when is_map(role) do
    bad_keys = Map.keys(role) |> Enum.reject(&MapSet.member?(@role_allowed_keys, &1))

    id = Map.get(role, :id, Map.get(role, "id"))
    title = Map.get(role, :title, Map.get(role, "title"))
    desc = Map.get(role, :description, Map.get(role, "description", ""))

    cond do
      bad_keys != [] ->
        {:error, {:invalid_role_keys, bad_keys}}

      not is_binary(id) or not Regex.match?(@role_id_regex, id) ->
        {:error, {:invalid_role_id, id}}

      not is_binary(title) or String.trim(title) == "" or
          String.length(title) > @max_direction_title_chars ->
        {:error, {:invalid_role_title, id}}

      not is_binary(desc) or String.length(desc) > @max_direction_note_chars ->
        {:error, {:invalid_role_description, id}}

      true ->
        {:ok, %{id: id, title: String.trim(title), description: String.trim(desc)}}
    end
  end

  def validate_boot_role(_other), do: {:error, :invalid_role}

  @doc """
  校验并规范化单条初始 concern 定义（`Registry` 与 `Store` 共享唯一真相源，拒绝执行字段）。

  支持可选 `id`（省略则开局自动分配 `k1..`）、必填 `title`、可选 `note` 或 `phase`（二选一，
  均规范化为 `Store.concerns` 的 `note` 栏）以及可选 `status`（缺省 `:active`，仅允许 `:active` / `:paused`）。
  """
  @spec validate_initial_concern(term()) :: {:ok, map()} | {:error, term()}
  def validate_initial_concern(concern) when is_map(concern) do
    bad_keys = Map.keys(concern) |> Enum.reject(&MapSet.member?(@concern_allowed_keys, &1))

    has_note? = Map.has_key?(concern, :note) or Map.has_key?(concern, "note")
    has_phase? = Map.has_key?(concern, :phase) or Map.has_key?(concern, "phase")

    raw_id = Map.get(concern, :id, Map.get(concern, "id"))
    title = Map.get(concern, :title, Map.get(concern, "title"))

    raw_note =
      if has_phase?,
        do: Map.get(concern, :phase, Map.get(concern, "phase")),
        else: Map.get(concern, :note, Map.get(concern, "note", ""))

    raw_status = Map.get(concern, :status, Map.get(concern, "status", :active))

    cond do
      bad_keys != [] ->
        {:error, {:invalid_concern_keys, bad_keys}}

      has_note? and has_phase? ->
        {:error, :ambiguous_concern_note_phase}

      raw_id != nil and (not is_binary(raw_id) or not Regex.match?(@role_id_regex, raw_id)) ->
        {:error, {:invalid_concern_id, raw_id}}

      not is_binary(title) or String.trim(title) == "" or
          String.length(title) > @max_direction_title_chars ->
        {:error, :invalid_concern_title}

      not is_binary(raw_note) or String.length(raw_note) > @max_direction_note_chars ->
        {:error, :invalid_concern_note}

      true ->
        case normalize_initial_concern_status(raw_status) do
          {:ok, status} ->
            {:ok,
             %{
               id: raw_id,
               title: String.trim(title),
               note: String.trim(raw_note),
               status: status
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  def validate_initial_concern(_other), do: {:error, :invalid_concern}

  defp normalize_initial_concern_status(s) when s in [:active, "active"], do: {:ok, :active}
  defp normalize_initial_concern_status(s) when s in [:paused, "paused"], do: {:ok, :paused}
  defp normalize_initial_concern_status(other), do: {:error, {:invalid_concern_status, other}}

  @doc "返回 `boot.roles` 列表（写者 `:boot`，不可被表思考关闭）。"
  @spec boot_roles(t()) :: [map()]
  def boot_roles(%__MODULE__{boot: %{roles: roles}}) when is_list(roles), do: roles
  def boot_roles(_), do: []

  @doc "返回全部未终结（`:active` / `:paused`）的自驱牵挂列表（按单调序号稳定排序）。"
  @spec active_concerns(t()) :: [map()]
  def active_concerns(%__MODULE__{concerns: concerns}) do
    concerns
    |> Map.values()
    |> Enum.filter(&(&1.status in @active_concern_statuses))
    |> Enum.sort_by(&concern_sort_key/1)
  end

  @doc "返回合并后的长期方向与职责只读视图（固定岗位在前、活跃自驱牵挂在后）。"
  @spec directions(t()) :: [map()]
  def directions(%__MODULE__{} = store) do
    roles =
      store
      |> boot_roles()
      |> Enum.map(fn r ->
        %{
          id: r.id,
          source: :boot,
          closable?: false,
          title: r.title,
          note: r.description,
          status: :duty
        }
      end)

    concerns =
      store
      |> active_concerns()
      |> Enum.map(fn c ->
        %{
          id: c.id,
          source: :concern,
          closable?: true,
          title: c.title,
          note: c.note,
          status: c.status
        }
      end)

    roles ++ concerns
  end

  @doc "查询 `ref_id` 在 `boot.roles` / `store.concerns` 中的归属与状态。"
  @spec direction_status(t(), String.t()) :: :boot_role | {:concern, atom()} | :not_found
  def direction_status(%__MODULE__{} = store, ref_id) when is_binary(ref_id) do
    cond do
      Enum.any?(boot_roles(store), &(&1.id == ref_id)) ->
        :boot_role

      match?(%{status: _}, Map.get(store.concerns, ref_id)) ->
        {:concern, store.concerns[ref_id].status}

      true ->
        :not_found
    end
  end

  def direction_status(_store, _other), do: :not_found

  @doc """
  纯派生履职事实：从 `store.tree` 与 `store.last_run` 现算某个岗位或牵挂（`ref_id`）最近一次实际执行记录。

  节点自身 `for == ref_id` 或其任意祖先 `for == ref_id` 均视为服务该方向；无执行记录返回 `nil`。
  """
  @spec last_acted_on(t(), String.t()) :: map() | nil
  def last_acted_on(%__MODULE__{} = store, ref_id) when is_binary(ref_id) do
    store.last_run
    |> Enum.flat_map(fn {nid, run} ->
      case Map.get(store.tree, nid) do
        nil ->
          []

        node ->
          if node_serves_direction?(store, nid, ref_id) do
            [
              %{
                node_id: nid,
                what: node.what,
                status: run.status,
                reason: run.reason,
                at: run.at,
                order: node.order
              }
            ]
          else
            []
          end
      end
    end)
    |> case do
      [] ->
        nil

      runs ->
        Enum.max_by(runs, fn r -> {to_game_minute(r.at), r.order} end)
        |> Map.delete(:order)
    end
  end

  @doc "返回表思考记下的命名料源表（按名字索引）。"
  @spec named_sources(t()) :: %{optional(String.t()) => map()}
  def named_sources(%__MODULE__{sources_noted: sources}), do: sources

  @doc "返回当前正在执行槽中运行（有效状态为 `:running`）的帧记录（含进度）；空闲则返回 `nil`。"
  @spec active_frame(t()) :: map() | nil
  def active_frame(%__MODULE__{frame_binding: bindings, frame_progress: progresses} = store) do
    Enum.find_value(bindings, fn {fid, binding} ->
      if frame_state(store, fid) == :running do
        binding
        |> Map.put(:state, :running)
        |> Map.put(:progress, Map.get(progresses, fid))
      end
    end)
  end

  @doc "计算指定帧此刻的有效状态（作废优先；进过执行槽取执行栏状态；否则取绑定栏状态）。"
  @spec frame_state(t(), String.t()) :: frame_state() | nil
  def frame_state(%__MODULE__{frame_binding: bindings, frame_progress: progresses}, frame_id) do
    case Map.get(bindings, frame_id) do
      nil ->
        nil

      %{state: :voided} ->
        :voided

      %{state: binding_state} ->
        case Map.get(progresses, frame_id) do
          %{state: progress_state} when not is_nil(progress_state) -> progress_state
          _ -> binding_state
        end
    end
  end

  @doc "返回节点上尚未进入终态的活跃帧 ID（至多一个）；没有则返回 `nil`。"
  @spec live_frame_of(t(), String.t()) :: String.t() | nil
  def live_frame_of(%__MODULE__{frame_binding: bindings} = store, node_id) do
    Enum.find_value(bindings, fn {fid, binding} ->
      if binding.node == node_id and frame_state(store, fid) not in @terminal_frame_states do
        fid
      end
    end)
  end

  @doc "返回从节点自身到根节点的谱系链 `[node, parent, ..., root]`。"
  @spec lineage(t(), String.t()) :: [map()]
  def lineage(%__MODULE__{tree: tree}, node_id) do
    do_lineage(tree, node_id, []) |> Enum.reverse()
  end

  @doc "返回节点所属意图的根节点 ID。"
  @spec root_of(t(), String.t()) :: String.t()
  def root_of(%__MODULE__{} = store, node_id) do
    store |> lineage(node_id) |> List.last() |> Map.fetch!(:id)
  end

  @doc "返回从节点到根首个已关闭的节点（自身或祖先）；全部未关则返回 `nil`。"
  @spec closed_by(t(), String.t()) :: map() | nil
  def closed_by(%__MODULE__{} = store, node_id) do
    store |> lineage(node_id) |> Enum.find(fn n -> n.closed_outcome != nil end)
  end

  @doc "返回节点继承自根节点的档位（1..4）；未评档返回 `nil`。"
  @spec tier_of(t(), String.t()) :: 1..4 | nil
  def tier_of(%__MODULE__{tier: tiers} = store, node_id) do
    Map.get(tiers, root_of(store, node_id))
  end

  @doc """
  完整间接环检测：在 `parent_id` 下新增以 `after_target`（单个 ID 或 ID 列表）为前驱的节点时，
  检测 `after_target` 顺着「父等子（parent -> children）」与「等前驱（self/ancestor -> after）」两条等待边
  是否能到达 `parent_id` 或其任意祖先。若返回 `true`，说明会形成直接或间接死锁环。
  """
  @spec indirect_ancestors_wait_on?(t(), String.t() | nil, String.t() | [String.t()]) :: boolean()
  def indirect_ancestors_wait_on?(_store, nil, _after_target), do: false

  def indirect_ancestors_wait_on?(%__MODULE__{} = store, parent_id, after_ids)
      when is_binary(parent_id) and is_list(after_ids) do
    Enum.any?(after_ids, &indirect_ancestors_wait_on?(store, parent_id, &1))
  end

  def indirect_ancestors_wait_on?(%__MODULE__{tree: tree} = store, parent_id, after_id)
      when is_binary(parent_id) and is_binary(after_id) do
    if Map.has_key?(tree, parent_id) and Map.has_key?(tree, after_id) do
      ancestors = store |> lineage(parent_id) |> MapSet.new(& &1.id)
      children_map = build_children_map(tree)

      bfs_reaches?(
        store,
        children_map,
        :queue.from_list([after_id]),
        MapSet.new([after_id]),
        ancestors
      )
    else
      false
    end
  end

  @doc "返回自创角以来累计写入的日记总条数（已压缩前缀偏移 `diary_dropped` + 当前保留条目数）。"
  @spec diary_total(t()) :: non_neg_integer()
  def diary_total(%__MODULE__{diary: diary, diary_dropped: dropped}), do: dropped + length(diary)

  @doc """
  窗口化压缩（P1 #7）：在严格守住全部运行时与长期记忆不变量的前提下，回收跨日/跨周累积的超龄历史数据，
  使内存、Prompt 渲染与 PG 持久化快照体积有上界。

  返回 `{new_store, stats}`；若未回收任何条目，原样返回 `{store, stats}`（不递增 `version`）。

  保护的不变量：
  - `seq` 全部单调计数器绝不回退；
  - 仅按整根原子清理终态计划树，绝不剪断父子谱系、活跃帧、`awaiting_thought`、被活跃节点 `after` 依赖的祖先根，
    以及各 `boot.roles` / `concerns` 的最新 `last_acted_on` 履职记录；
  - 绝不丢弃尚未被 `decide_cursor` / `inner_cursor` /（启用时）`retain_cursor` 消费的事实，
    以及昨日/今日事实、最新 `:review`/`:woke_up`/`:fell_asleep` 锚点和仍指向存活树节点的 `:cannot_start`/`:stuck` 事实；
  - 截断 `diary` 前缀时仅清理已写入 Hindsight 的部分（启用时），并同步推进 `diary_dropped` 以保证日记文档 ID 严格单调。
  """
  @spec compact(t(), map(), keyword()) :: {t(), map()}
  def compact(%__MODULE__{} = store, now, opts \\ []) do
    norm_now = normalize_time(now)
    now_abs = to_game_minute(norm_now)
    statuses = Keyword.get(opts, :statuses)
    tree_retention = Keyword.get(opts, :tree_retention_minutes, @default_tree_retention_minutes)
    keep_facts = Keyword.get(opts, :keep_recent_facts, @default_keep_recent_facts)
    keep_diary = Keyword.get(opts, :keep_recent_diary, @default_keep_recent_diary)
    keep_judgments = Keyword.get(opts, :keep_recent_judgments, @default_keep_recent_judgments)
    max_closed_concerns = Keyword.get(opts, :max_closed_concerns, @default_max_closed_concerns)
    retain_enabled? = Keyword.get(opts, :retain_enabled?, false)

    cutoff_abs = now_abs - tree_retention

    {new_tree, new_tier, new_last_run, new_not_before, pruned_nodes} =
      compact_tree(store, statuses, cutoff_abs)

    surviving_nodes = MapSet.new(Map.keys(new_tree))

    {new_fb, new_fp, new_slot_answers, pruned_frames} =
      compact_frames(store, surviving_nodes, new_last_run, cutoff_abs)

    {new_facts, pruned_facts} =
      compact_facts(store, norm_now, surviving_nodes, keep_facts, retain_enabled?)

    {new_diary, new_diary_dropped, pruned_diary} =
      compact_diary(store, keep_diary, retain_enabled?)

    {new_judgments, pruned_judgments} = compact_way_judgments(store.way_judgments, keep_judgments)

    {new_concerns, pruned_concerns} =
      compact_concerns(store.concerns, new_tree, max_closed_concerns)

    stats = %{
      pruned_nodes: pruned_nodes,
      pruned_frames: pruned_frames,
      pruned_facts: pruned_facts,
      pruned_diary: pruned_diary,
      pruned_judgments: pruned_judgments,
      pruned_concerns: pruned_concerns
    }

    total_pruned =
      pruned_nodes + pruned_frames + pruned_facts + pruned_diary + pruned_judgments +
        pruned_concerns

    if total_pruned == 0 do
      {store, stats}
    else
      updated = %{
        store
        | version: store.version + 1,
          tree: new_tree,
          tier: new_tier,
          last_run: new_last_run,
          not_before_planned: new_not_before,
          frame_binding: new_fb,
          frame_progress: new_fp,
          slot_answers: new_slot_answers,
          facts: new_facts,
          diary: new_diary,
          diary_dropped: new_diary_dropped,
          way_judgments: new_judgments,
          concerns: new_concerns
      }

      {updated, stats}
    end
  end

  # ---------------------------------------------------------------- JSON 持久化往返

  @doc "将心智存储编码为纯 JSON 安全 map（全部字符串键、元组键编码为二元列表）。"
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = store) do
    %{
      "version" => store.version,
      "tree" => Map.new(store.tree, fn {id, n} -> {id, encode_node(n)} end),
      "not_before_planned" =>
        Map.new(store.not_before_planned, fn {id, t} -> {id, encode_time(t)} end),
      "tier" => store.tier,
      "last_run" => Map.new(store.last_run, fn {id, r} -> {id, encode_last_run(r)} end),
      "frame_binding" =>
        Map.new(store.frame_binding, fn {fid, f} -> {fid, encode_frame_binding(f)} end),
      "frame_progress" =>
        Map.new(store.frame_progress, fn {fid, p} -> {fid, encode_frame_progress(p)} end),
      "facts" => Enum.map(store.facts, &encode_fact/1),
      "experiences" =>
        Map.new(store.experiences, fn {name, e} -> {name, encode_experience(e)} end),
      "experience_stats" =>
        Enum.map(store.experience_stats, fn {{name, ver}, stat} ->
          [[name, ver], encode_experience_stat(stat)]
        end),
      "way_judgments" => Enum.map(store.way_judgments, &encode_way_judgment/1),
      "diary" => Enum.map(store.diary, &encode_diary_entry/1),
      "diary_dropped" => store.diary_dropped,
      "understanding" => store.understanding,
      "regions_noted" =>
        Map.new(store.regions_noted, fn {name, r} -> {name, encode_region_noted(r)} end),
      "regions_queried" => Enum.map(store.regions_queried, &encode_region_queried/1),
      "sources_noted" =>
        Map.new(store.sources_noted, fn {name, s} -> {name, encode_source_noted(s)} end),
      "concerns" => Map.new(store.concerns, fn {id, c} -> {id, encode_concern(c)} end),
      "decide_cursor" => store.decide_cursor,
      "inner_cursor" => store.inner_cursor,
      "retain_cursor" => store.retain_cursor,
      "retain_diary_cursor" => store.retain_diary_cursor,
      "awaiting_thought" => encode_awaiting(store.awaiting_thought),
      "slot_answers" =>
        Enum.map(store.slot_answers, fn {{fid, slot}, ans} ->
          [[fid, slot], encode_slot_answer(ans)]
        end),
      "boot" => encode_boot(store.boot),
      "seq" => encode_seq(store.seq)
    }
  end

  @doc "从持久化 JSON map 校验并还原 `%Store{}`，数据损坏或缺栏时显式返回 `{:error, reason}`。"
  @spec from_map(term()) :: {:ok, t()} | {:error, term()}
  def from_map(map) when not is_map(map), do: {:error, :invalid_store_map}

  def from_map(map) do
    missing = @required_map_keys -- Map.keys(map)
    unknown = Map.keys(map) -- (@required_map_keys ++ @optional_map_keys)

    cond do
      missing != [] ->
        {:error, {:missing_columns, missing}}

      unknown != [] ->
        {:error, {:unknown_columns, unknown}}

      true ->
        with {:ok, version} <- decode_non_neg_int(map["version"], :version),
             {:ok, tree} <- decode_map_values(map["tree"], &decode_node/1, :tree),
             {:ok, not_before} <-
               decode_map_values(map["not_before_planned"], &decode_time/1, :not_before_planned),
             {:ok, tier} <- decode_tier_map(map["tier"]),
             {:ok, last_run} <- decode_map_values(map["last_run"], &decode_last_run/1, :last_run),
             {:ok, frame_binding} <-
               decode_map_values(map["frame_binding"], &decode_frame_binding/1, :frame_binding),
             {:ok, frame_progress} <-
               decode_map_values(map["frame_progress"], &decode_frame_progress/1, :frame_progress),
             {:ok, facts} <- decode_list(map["facts"], &decode_fact/1, :facts),
             {:ok, experiences} <-
               decode_map_values(map["experiences"], &decode_experience/1, :experiences),
             {:ok, exp_stats} <- decode_experience_stats(map["experience_stats"]),
             {:ok, judgments} <-
               decode_list(map["way_judgments"], &decode_way_judgment/1, :way_judgments),
             {:ok, diary} <- decode_list(map["diary"], &decode_diary_entry/1, :diary),
             {:ok, diary_dropped} <-
               decode_non_neg_int(Map.get(map, "diary_dropped", 0), :diary_dropped),
             {:ok, understanding} <- decode_string(map["understanding"], :understanding),
             {:ok, regions_noted} <-
               decode_map_values(map["regions_noted"], &decode_region_noted/1, :regions_noted),
             {:ok, regions_queried} <-
               decode_list(map["regions_queried"], &decode_region_queried/1, :regions_queried),
             {:ok, sources_noted} <-
               decode_map_values(map["sources_noted"], &decode_source_noted/1, :sources_noted),
             {:ok, concerns} <-
               decode_map_values(Map.get(map, "concerns", %{}), &decode_concern/1, :concerns),
             {:ok, decide_cursor} <- decode_non_neg_int(map["decide_cursor"], :decide_cursor),
             {:ok, inner_cursor} <- decode_non_neg_int(map["inner_cursor"], :inner_cursor),
             {:ok, retain_cursor} <-
               decode_non_neg_int(Map.get(map, "retain_cursor", 0), :retain_cursor),
             {:ok, retain_diary_cursor} <-
               decode_non_neg_int(
                 Map.get(map, "retain_diary_cursor", 0),
                 :retain_diary_cursor
               ),
             {:ok, awaiting} <- decode_awaiting(map["awaiting_thought"]),
             {:ok, slot_answers} <- decode_slot_answers(map["slot_answers"]),
             {:ok, boot} <- decode_boot(map["boot"]),
             {:ok, seq} <- decode_seq(map["seq"]) do
          {:ok,
           %__MODULE__{
             version: version,
             tree: tree,
             not_before_planned: not_before,
             tier: tier,
             last_run: last_run,
             frame_binding: frame_binding,
             frame_progress: frame_progress,
             facts: facts,
             experiences: experiences,
             experience_stats: exp_stats,
             way_judgments: judgments,
             diary: diary,
             diary_dropped: diary_dropped,
             understanding: understanding,
             regions_noted: regions_noted,
             regions_queried: regions_queried,
             sources_noted: sources_noted,
             concerns: concerns,
             decide_cursor: decide_cursor,
             inner_cursor: inner_cursor,
             retain_cursor: retain_cursor,
             retain_diary_cursor: retain_diary_cursor,
             awaiting_thought: awaiting,
             slot_answers: slot_answers,
             boot: boot,
             seq: seq
           }}
        end
    end
  end

  # ---------------------------------------------------------------- 各栏提交实现

  defp apply_append_fact(store, writer, payload) do
    kind = Map.get(payload, :kind)

    case Map.fetch(@fact_writers, kind) do
      :error ->
        {:error, {:unknown_fact_kind, kind}}

      {:ok, ^writer} ->
        with {:ok, at} <- fetch_time(payload, :at),
             text when is_binary(text) <- Map.get(payload, :text) do
          fact_id = store.seq.fact + 1

          # P2-2 / F-8 / P0-2 结构性保证：:said / :stuck / :review / :fell_asleep / :woke_up 恒为 judged: true，永不进 Jev 判停。
          judged =
            kind in [:said, :stuck, :review, :fell_asleep, :woke_up] or
              Map.get(payload, :judged, false) == true

          data = payload |> Map.get(:data, %{}) |> stringify_json_data()
          at_ms = Map.get(payload, :at_ms, System.system_time(:millisecond))

          fact = %{
            id: fact_id,
            kind: kind,
            writer: writer,
            text: text,
            at: at,
            at_ms: at_ms,
            data: data,
            judged: judged
          }

          new_seq = %{store.seq | fact: fact_id}

          {:ok,
           %{
             store
             | version: store.version + 1,
               facts: store.facts ++ [fact],
               seq: new_seq
           }}
        else
          {:error, reason} -> {:error, reason}
          _ -> {:error, :invalid_fact_payload}
        end

      {:ok, _other_writer} ->
        {:error, {:unauthorized_writer, writer, :facts}}
    end
  end

  defp apply_op(store, :add_node, payload) do
    kind = Map.get(payload, :kind)
    parent = Map.get(payload, :parent)
    how = Map.get(payload, :how)
    calls = Map.get(payload, :calls)
    window = Map.get(payload, :window)
    after_ids = Map.get(payload, :after, [])
    bindings = Map.get(payload, :bindings, %{})
    what = Map.get(payload, :what)
    why = Map.get(payload, :why)
    for_ref = Map.get(payload, :for)

    with :ok <- validate_node_shape(kind, what, parent, how, calls, window, after_ids, bindings),
         :ok <- validate_for_ref(store, for_ref),
         {:ok, created_at} <- fetch_time(payload, :created_at),
         :ok <- validate_parent(store, parent),
         dedup_after = Enum.uniq(after_ids),
         :ok <- validate_after_list(store, parent, dedup_after),
         {:ok, node_id, new_seq} <- allocate_id(store, kind, Map.get(payload, :id)),
         :ok <- ensure_node_id_free(store, node_id) do
      order = new_seq.order + 1
      final_seq = %{new_seq | order: order}

      node = %{
        id: node_id,
        kind: kind,
        what: what,
        why: why,
        for: for_ref,
        how: normalize_how(how),
        bindings: stringify_json_data(bindings),
        calls: if(is_list(calls), do: Enum.map(calls, &stringify_json_data/1), else: nil),
        parent: parent,
        after: dedup_after,
        window: window,
        closed_outcome: nil,
        closed_at: nil,
        created_at: created_at,
        order: order
      }

      {:ok,
       %{
         store
         | version: store.version + 1,
           tree: Map.put(store.tree, node_id, node),
           seq: final_seq
       }}
    end
  end

  defp apply_op(store, :close_node, %{node_id: node_id, outcome: outcome} = payload)
       when outcome in @closed_outcomes do
    with {:ok, node} <- fetch_tree_node(store, node_id),
         :ok <-
           if(node.closed_outcome == nil, do: :ok, else: {:error, {:already_closed, node_id}}),
         {:ok, at} <- fetch_time(payload, :at) do
      updated = %{node | closed_outcome: outcome, closed_at: at}

      {:ok, %{store | version: store.version + 1, tree: Map.put(store.tree, node_id, updated)}}
    end
  end

  defp apply_op(_store, :close_node, _payload), do: {:error, :invalid_close_node_payload}

  defp apply_op(store, :set_not_before, %{node_id: node_id} = payload) do
    with {:ok, _node} <- fetch_open_tree_node(store, node_id),
         {:ok, at} <- fetch_time(payload, :at) do
      {:ok,
       %{
         store
         | version: store.version + 1,
           not_before_planned: Map.put(store.not_before_planned, node_id, at)
       }}
    end
  end

  defp apply_op(store, :clear_not_before, %{node_id: node_id}) do
    with {:ok, _node} <- fetch_open_tree_node(store, node_id) do
      {:ok,
       %{
         store
         | version: store.version + 1,
           not_before_planned: Map.delete(store.not_before_planned, node_id)
       }}
    end
  end

  defp apply_op(store, :set_tier, %{node_id: node_id, tier: tier}) when tier in 1..4 do
    with {:ok, node} <- fetch_tree_node(store, node_id) do
      cond do
        node.parent != nil ->
          {:error, {:not_a_root, node_id}}

        Map.has_key?(store.tier, node_id) ->
          {:error, {:tier_already_set, node_id}}

        true ->
          {:ok, %{store | version: store.version + 1, tier: Map.put(store.tier, node_id, tier)}}
      end
    end
  end

  defp apply_op(_store, :set_tier, _payload), do: {:error, :invalid_tier_payload}

  defp apply_op(
         store,
         :set_last_run,
         %{node_id: node_id, frame_id: frame_id, status: status} = payload
       )
       when status in @run_statuses and is_binary(frame_id) do
    with {:ok, node} <- fetch_tree_node(store, node_id),
         :ok <- if(node.closed_outcome == nil, do: :ok, else: {:error, {:node_closed, node_id}}),
         {:ok, at} <- fetch_time(payload, :at) do
      record = %{
        frame_id: frame_id,
        status: status,
        reason: Map.get(payload, :reason),
        at: at
      }

      {:ok,
       %{store | version: store.version + 1, last_run: Map.put(store.last_run, node_id, record)}}
    end
  end

  defp apply_op(_store, :set_last_run, _payload), do: {:error, :invalid_last_run_payload}

  defp apply_op(store, :open_frame, %{node: node_id} = payload) do
    with {:ok, _node} <- fetch_open_tree_node(store, node_id),
         :ok <-
           if(live_frame_of(store, node_id) == nil,
             do: :ok,
             else: {:error, {:live_frame_exists, node_id}}
           ),
         {:ok, started_at} <- fetch_time(payload, :started_at),
         {:ok, fid, new_seq} <- allocate_id(store, :frame, Map.get(payload, :id)),
         :ok <-
           if(Map.has_key?(store.frame_binding, fid),
             do: {:error, {:duplicate_frame_id, fid}},
             else: :ok
           ) do
      frame = %{
        id: fid,
        node: node_id,
        way: Map.get(payload, :way),
        way_version: Map.get(payload, :way_version),
        params: Map.get(payload, :params, []),
        bound: payload |> Map.get(:bound, %{}) |> stringify_json_data(),
        state: :binding,
        pending_slot: nil,
        tried_regions: %{},
        asked_slots: [],
        answered_slots: [],
        started_at: started_at
      }

      {:ok,
       %{
         store
         | version: store.version + 1,
           frame_binding: Map.put(store.frame_binding, fid, frame),
           seq: new_seq
       }}
    end
  end

  defp apply_op(store, :bind_slot, %{frame_id: fid, slot: slot, value: value})
       when is_binary(fid) and is_binary(slot) do
    with {:ok, frame} <- fetch_binding_frame(store, fid) do
      if slot in frame.params do
        updated = %{frame | bound: Map.put(frame.bound, slot, stringify_json_data(value))}

        {:ok,
         %{
           store
           | version: store.version + 1,
             frame_binding: Map.put(store.frame_binding, fid, updated)
         }}
      else
        {:error, {:unknown_slot, fid, slot}}
      end
    end
  end

  defp apply_op(
         store,
         :retry_region,
         %{frame_id: fid, slot: slot, region_slot: region_slot, shown: shown, total: total}
       ) do
    with {:ok, frame} <- fetch_binding_frame(store, fid) do
      cond do
        # P0-1 结构性防线：已由表思考显式补槽回答的区域槽绝不可被 B-7 回退重选。
        region_slot in frame.answered_slots ->
          {:error, {:region_slot_answered, region_slot}}

        slot == region_slot or slot not in frame.params or Map.has_key?(frame.bound, slot) ->
          {:error, {:invalid_retry_slot, fid, slot}}

        true ->
          case Map.get(frame.bound, region_slot) do
            %{"region" => region} when is_map(region) ->
              prev = Map.get(frame.tried_regions, slot, [])

              if Enum.any?(prev, &(&1["region"] == region)) do
                {:error, {:region_already_tried, fid, slot}}
              else
                entry = %{"region" => region, "shown" => shown, "total" => total}
                tried = Map.put(frame.tried_regions, slot, prev ++ [entry])

                updated = %{
                  frame
                  | tried_regions: tried,
                    bound: Map.delete(frame.bound, region_slot)
                }

                {:ok,
                 %{
                   store
                   | version: store.version + 1,
                     frame_binding: Map.put(store.frame_binding, fid, updated)
                 }}
              end

            _ ->
              {:error, {:no_bound_region, fid, region_slot}}
          end
      end
    end
  end

  defp apply_op(store, :await_thought_on_frame, %{frame_id: fid, slot: slot} = payload)
       when is_binary(fid) and is_binary(slot) do
    with {:ok, frame} <- fetch_binding_frame(store, fid) do
      cond do
        slot not in frame.params or Map.has_key?(frame.bound, slot) ->
          {:error, {:slot_not_unbound, fid, slot}}

        slot in frame.asked_slots ->
          {:error, {:slot_already_asked, fid, slot}}

        true ->
          pending =
            payload
            |> Map.get(:pending_slot, %{"slot" => slot, "options" => %{}})
            |> stringify_json_data()

          updated = %{
            frame
            | state: :suspended_for_thinking,
              pending_slot: pending,
              asked_slots: frame.asked_slots ++ [slot]
          }

          {:ok,
           %{
             store
             | version: store.version + 1,
               frame_binding: Map.put(store.frame_binding, fid, updated)
           }}
      end
    end
  end

  defp apply_op(store, :resume_frame_binding, %{frame_id: fid}) do
    with {:ok, frame} <- fetch_frame(store, fid) do
      if frame_state(store, fid) == :suspended_for_thinking do
        updated = %{frame | state: :binding, pending_slot: nil}

        {:ok,
         %{
           store
           | version: store.version + 1,
             frame_binding: Map.put(store.frame_binding, fid, updated)
         }}
      else
        {:error, {:frame_not_waiting_for_thought, fid}}
      end
    end
  end

  defp apply_op(store, :void_frame, %{frame_id: fid}) do
    with {:ok, frame} <- fetch_frame(store, fid) do
      if frame_state(store, fid) in @voidable_frame_states do
        updated = %{frame | state: :voided, pending_slot: nil}

        {:ok,
         %{
           store
           | version: store.version + 1,
             frame_binding: Map.put(store.frame_binding, fid, updated)
         }}
      else
        {:error, {:frame_not_voidable, fid, frame_state(store, fid)}}
      end
    end
  end

  defp apply_op(store, :run_frame, %{frame_id: fid} = payload) do
    with {:ok, frame} <- fetch_frame(store, fid),
         {:ok, updated_at} <- fetch_time(payload, :updated_at) do
      state = frame_state(store, fid)
      all_bound = Enum.all?(frame.params, &Map.has_key?(frame.bound, &1))

      cond do
        active_frame(store) != nil ->
          {:error, {:slot_busy, active_frame(store).id}}

        state != :suspended and not (state == :binding and all_bound) ->
          {:error, {:frame_not_ready_to_run, fid, state}}

        true ->
          prev_step =
            case Map.get(store.frame_progress, fid) do
              %{step: s} -> s
              _ -> Map.get(payload, :step, 0)
            end

          progress = %{
            state: :running,
            step: prev_step,
            atom: Map.get(payload, :atom),
            updated_at: updated_at
          }

          {:ok,
           %{
             store
             | version: store.version + 1,
               frame_progress: Map.put(store.frame_progress, fid, progress)
           }}
      end
    end
  end

  defp apply_op(store, :step_frame, %{frame_id: fid, step: step} = payload)
       when is_integer(step) and step >= 0 do
    with {:ok, _frame} <- fetch_frame(store, fid),
         :ok <- ensure_frame_running(store, fid),
         {:ok, updated_at} <- fetch_time(payload, :updated_at) do
      progress = %{
        state: :running,
        step: step,
        atom: Map.get(payload, :atom),
        updated_at: updated_at
      }

      {:ok,
       %{
         store
         | version: store.version + 1,
           frame_progress: Map.put(store.frame_progress, fid, progress)
       }}
    end
  end

  defp apply_op(store, :suspend_frame, %{frame_id: fid} = payload) do
    with {:ok, _frame} <- fetch_frame(store, fid),
         :ok <- ensure_frame_running(store, fid),
         {:ok, updated_at} <- fetch_time(payload, :updated_at) do
      prev = Map.fetch!(store.frame_progress, fid)

      progress = %{
        state: :suspended,
        step: Map.get(payload, :step, prev.step),
        atom: Map.get(payload, :atom, prev.atom),
        updated_at: updated_at
      }

      {:ok,
       %{
         store
         | version: store.version + 1,
           frame_progress: Map.put(store.frame_progress, fid, progress)
       }}
    end
  end

  defp apply_op(store, :end_frame, %{frame_id: fid, status: status} = payload)
       when status in @run_statuses do
    with {:ok, _frame} <- fetch_frame(store, fid),
         :ok <- ensure_frame_running(store, fid),
         {:ok, updated_at} <- fetch_time(payload, :updated_at) do
      prev = Map.fetch!(store.frame_progress, fid)

      progress = %{
        state: status,
        step: Map.get(payload, :step, prev.step),
        atom: Map.get(payload, :atom, prev.atom),
        updated_at: updated_at
      }

      {:ok,
       %{
         store
         | version: store.version + 1,
           frame_progress: Map.put(store.frame_progress, fid, progress)
       }}
    end
  end

  defp apply_op(store, :write_experience, %{name: name, intent: intent} = payload)
       when is_binary(name) and is_binary(intent) do
    with {:ok, updated_at} <- fetch_time(payload, :updated_at) do
      current = Map.get(store.experiences, name)
      based_on = Map.get(payload, :based_on)

      cond do
        current == nil and based_on != nil ->
          {:error, {:experience_not_found, name}}

        current != nil and not current.retired and based_on != current.version ->
          {:error, {:version_mismatch, name, current.version, based_on}}

        true ->
          next_version = if current == nil, do: 1, else: current.version + 1

          exp = %{
            name: name,
            version: next_version,
            intent: intent,
            params: Map.get(payload, :params, %{}),
            steps: stringify_json_data(Map.get(payload, :steps, %{})),
            source: Map.get(payload, :source, :outer),
            retired: false,
            updated_at: updated_at
          }

          {:ok,
           %{
             store
             | version: store.version + 1,
               experiences: Map.put(store.experiences, name, exp)
           }}
      end
    end
  end

  defp apply_op(store, :retire_experience, %{name: name, based_on: based_on} = payload)
       when is_binary(name) and is_integer(based_on) do
    with {:ok, updated_at} <- fetch_time(payload, :updated_at) do
      case Map.get(store.experiences, name) do
        nil ->
          {:error, {:experience_not_found, name}}

        %{version: ^based_on, retired: false} = exp ->
          updated = %{exp | retired: true, updated_at: updated_at}

          {:ok,
           %{
             store
             | version: store.version + 1,
               experiences: Map.put(store.experiences, name, updated)
           }}

        %{retired: true} ->
          {:error, {:experience_already_retired, name}}

        %{version: actual} ->
          {:error, {:version_mismatch, name, actual, based_on}}
      end
    end
  end

  defp apply_op(
         store,
         :record_experience_stat,
         %{name: name, version: ver, status: status} = payload
       )
       when is_binary(name) and is_integer(ver) and ver > 0 and status in @run_statuses do
    with {:ok, at} <- fetch_time(payload, :at) do
      key = {name, ver}

      base =
        Map.get(store.experience_stats, key, %{
          completed: 0,
          failed: 0,
          interrupted: 0,
          last_reason: nil,
          last_at: at
        })

      updated =
        base
        |> Map.update!(status, &(&1 + 1))
        |> Map.put(:last_reason, Map.get(payload, :reason))
        |> Map.put(:last_at, at)

      {:ok,
       %{
         store
         | version: store.version + 1,
           experience_stats: Map.put(store.experience_stats, key, updated)
       }}
    end
  end

  defp apply_op(
         store,
         :append_way_judgment,
         %{name: name, version: ver, verdict: verdict, note: note} = payload
       )
       when is_binary(name) and is_integer(ver) and ver > 0 and verdict in @judgment_verdicts and
              is_binary(note) do
    with {:ok, at} <- fetch_time(payload, :at) do
      entry = %{name: name, version: ver, verdict: verdict, note: note, at: at}

      {:ok, %{store | version: store.version + 1, way_judgments: store.way_judgments ++ [entry]}}
    end
  end

  defp apply_op(store, :append_diary, %{text: text} = payload) when is_binary(text) do
    with {:ok, at} <- fetch_time(payload, :at) do
      at_ms = Map.get(payload, :at_ms, System.system_time(:millisecond))
      entry = %{text: text, at: at, at_ms: at_ms}
      {:ok, %{store | version: store.version + 1, diary: store.diary ++ [entry]}}
    end
  end

  defp apply_op(store, :set_understanding, %{text: text}) when is_binary(text) do
    {:ok, %{store | version: store.version + 1, understanding: text}}
  end

  defp apply_op(store, :note_region, %{name: name, min: min, max: max} = payload)
       when is_binary(name) and is_list(min) and is_list(max) do
    with {:ok, at} <- fetch_time(payload, :at) do
      entry = %{name: name, min: min, max: max, note: Map.get(payload, :note, ""), at: at}

      {:ok,
       %{
         store
         | version: store.version + 1,
           regions_noted: Map.put(store.regions_noted, name, entry)
       }}
    end
  end

  defp apply_op(store, :record_queried_region, %{min: min, max: max} = payload)
       when is_list(min) and is_list(max) do
    with {:ok, at} <- fetch_time(payload, :at) do
      entry = %{min: min, max: max, at: at}
      updated = (store.regions_queried ++ [entry]) |> Enum.take(-@max_regions_queried)
      {:ok, %{store | version: store.version + 1, regions_queried: updated}}
    end
  end

  defp apply_op(store, :note_source, %{name: name, box: box, material: material} = payload)
       when is_binary(name) and is_list(box) and is_integer(material) do
    with {:ok, at} <- fetch_time(payload, :at) do
      entry = %{
        name: name,
        box: box,
        material: material,
        note: Map.get(payload, :note, ""),
        at: at
      }

      {:ok,
       %{
         store
         | version: store.version + 1,
           sources_noted: Map.put(store.sources_noted, name, entry)
       }}
    end
  end

  defp apply_op(store, :add_concern, %{title: title} = payload) when is_binary(title) do
    note = Map.get(payload, :note, "")
    status = Map.get(payload, :status, :active)
    trimmed_title = String.trim(title)

    cond do
      trimmed_title == "" or String.length(trimmed_title) > @max_direction_title_chars ->
        {:error, :invalid_concern_title}

      not is_binary(note) or String.length(note) > @max_direction_note_chars ->
        {:error, :invalid_concern_note}

      status not in @active_concern_statuses ->
        {:error, {:invalid_concern_status, status}}

      length(active_concerns(store)) >= @max_active_concerns ->
        {:error, {:concerns_limit_reached, @max_active_concerns}}

      true ->
        with {:ok, at} <- fetch_time(payload, :at),
             {:ok, concern_id, new_seq} <- resolve_concern_id(store, Map.get(payload, :id)) do
          entry = %{
            id: concern_id,
            title: trimmed_title,
            note: String.trim(note),
            status: status,
            created_at: at,
            updated_at: at
          }

          {:ok,
           %{
             store
             | version: store.version + 1,
               concerns: Map.put(store.concerns, concern_id, entry),
               seq: new_seq
           }}
        end
    end
  end

  defp apply_op(store, :update_concern, %{id: id} = payload) when is_binary(id) do
    cond do
      direction_status(store, id) == :boot_role ->
        {:error, {:cannot_modify_boot_role, id}}

      not Map.has_key?(store.concerns, id) ->
        {:error, {:concern_not_found, id}}

      true ->
        existing = Map.fetch!(store.concerns, id)
        next_status = Map.get(payload, :status, existing.status)
        next_note = Map.get(payload, :note, existing.note)
        next_title = Map.get(payload, :title, existing.title)
        trimmed_title = if is_binary(next_title), do: String.trim(next_title), else: ""

        reopening? =
          existing.status not in @active_concern_statuses and
            next_status in @active_concern_statuses

        cond do
          next_status not in @concern_statuses ->
            {:error, {:invalid_concern_status, next_status}}

          trimmed_title == "" or String.length(trimmed_title) > @max_direction_title_chars ->
            {:error, :invalid_concern_title}

          not is_binary(next_note) or String.length(next_note) > @max_direction_note_chars ->
            {:error, :invalid_concern_note}

          reopening? and length(active_concerns(store)) >= @max_active_concerns ->
            {:error, {:concerns_limit_reached, @max_active_concerns}}

          true ->
            with {:ok, at} <- fetch_time(payload, :at) do
              updated = %{
                existing
                | title: trimmed_title,
                  note: String.trim(next_note),
                  status: next_status,
                  updated_at: at
              }

              {:ok,
               %{
                 store
                 | version: store.version + 1,
                   concerns: Map.put(store.concerns, id, updated)
               }}
            end
        end
    end
  end

  defp apply_op(store, :advance_decide_cursor, payload) do
    max_id = store.seq.fact

    target =
      case Map.fetch(payload, :to) do
        {:ok, to} ->
          to

        :error ->
          case unjudged_facts(store) do
            [first | _] -> first.id
            [] -> store.decide_cursor + 1
          end
      end

    if is_integer(target) and target >= store.decide_cursor and target <= max_id do
      {:ok, %{store | version: store.version + 1, decide_cursor: target}}
    else
      {:error, {:invalid_cursor, target, store.decide_cursor, max_id}}
    end
  end

  defp apply_op(store, :advance_inner_cursor, %{to: target}) do
    max_id = store.seq.fact

    if is_integer(target) and target >= store.inner_cursor and target <= max_id do
      {:ok, %{store | version: store.version + 1, inner_cursor: target}}
    else
      {:error, {:invalid_cursor, target, store.inner_cursor, max_id}}
    end
  end

  defp apply_op(store, :advance_retain_cursor, %{to: target}) do
    max_id = store.seq.fact

    if is_integer(target) and target >= store.retain_cursor and target <= max_id do
      {:ok, %{store | version: store.version + 1, retain_cursor: target}}
    else
      {:error, {:invalid_cursor, target, store.retain_cursor, max_id}}
    end
  end

  defp apply_op(store, :advance_retain_diary_cursor, %{to: target}) do
    max_len = diary_total(store)

    if is_integer(target) and target >= store.retain_diary_cursor and target <= max_len do
      {:ok, %{store | version: store.version + 1, retain_diary_cursor: target}}
    else
      {:error, {:invalid_cursor, target, store.retain_diary_cursor, max_len}}
    end
  end

  defp apply_op(store, :set_awaiting_thought, %{reason: reason} = payload)
       when reason in @awaiting_reasons do
    with {:ok, requested_at} <- fetch_time(payload, :requested_at) do
      awaiting = %{
        reason: reason,
        root: Map.get(payload, :root),
        frame_id: Map.get(payload, :frame_id),
        requested_at: requested_at
      }

      {:ok, %{store | version: store.version + 1, awaiting_thought: awaiting}}
    end
  end

  defp apply_op(store, :clear_awaiting_thought, _payload) do
    {:ok, %{store | version: store.version + 1, awaiting_thought: nil}}
  end

  defp apply_op(
         store,
         :put_slot_answer,
         %{frame_id: fid, slot: slot, mode: mode, value: value} = payload
       )
       when is_binary(fid) and is_binary(slot) and mode in @slot_answer_modes do
    with {:ok, _frame} <- fetch_frame(store, fid),
         :ok <-
           if(frame_state(store, fid) == :suspended_for_thinking,
             do: :ok,
             else: {:error, {:frame_not_waiting_for_thought, fid}}
           ),
         {:ok, at} <- fetch_time(payload, :at) do
      key = {fid, slot}

      if Map.has_key?(store.slot_answers, key) do
        {:error, {:slot_answer_already_exists, fid, slot}}
      else
        answer = %{
          value: stringify_json_data(value),
          mode: mode,
          pick: Map.get(payload, :pick),
          at: at
        }

        {:ok,
         %{
           store
           | version: store.version + 1,
             slot_answers: Map.put(store.slot_answers, key, answer)
         }}
      end
    end
  end

  defp apply_op(store, :set_boot, payload) do
    if store.boot != nil do
      {:error, :boot_already_set}
    else
      with {:ok, roles} <- validate_boot_roles(Map.get(payload, :roles, [])) do
        regions =
          payload
          |> Map.get(:regions, [])
          |> Enum.map(fn r ->
            %{
              name: r.name,
              min: r.min,
              max: r.max,
              note: Map.get(r, :note, ""),
              at: normalize_time(Map.get(r, :at, %{day: 1, minute: 0}))
            }
          end)

        boot = %{
          known: Map.get(payload, :known, ""),
          designs: Map.get(payload, :designs, []),
          needs: stringify_json_data(Map.get(payload, :needs, %{})),
          scene_id: Map.get(payload, :scene_id),
          regions: regions,
          roles: roles
        }

        {:ok, %{store | version: store.version + 1, boot: boot}}
      end
    end
  end

  defp apply_op(_store, op, _payload), do: {:error, {:invalid_payload, op}}

  # ---------------------------------------------------------------- 校验辅助函数

  defp validate_node_shape(kind, what, parent, how, calls, window, after_ids, bindings) do
    cond do
      kind not in @node_kinds ->
        {:error, {:invalid_node_kind, kind}}

      not is_binary(what) ->
        {:error, :invalid_what}

      kind == :subgoal != (parent != nil) ->
        {:error, :invalid_parent_for_kind}

      kind == :schedule and not valid_window?(window) ->
        {:error, :invalid_window}

      kind in [:todo, :command] and window != nil ->
        {:error, :unexpected_window}

      window != nil and not valid_window?(window) ->
        {:error, :invalid_window}

      kind == :command != is_list(calls) ->
        {:error, :invalid_calls_for_kind}

      kind == :command and how != nil ->
        {:error, :command_cannot_have_how}

      not is_list(after_ids) or not Enum.all?(after_ids, &is_binary/1) ->
        {:error, :invalid_after_list}

      not is_map(bindings) ->
        {:error, :invalid_bindings}

      map_size(bindings) > 0 and (kind == :command or not way_how?(how)) ->
        {:error, :bindings_require_way}

      true ->
        :ok
    end
  end

  defp valid_window?(%{day: d, from: f, to: t})
       when is_integer(d) and is_integer(f) and is_integer(t) and f >= 0 and t <= @minutes_per_day and
              f < t,
       do: true

  defp valid_window?(_), do: false

  defp way_how?(%{way: w}) when is_binary(w) and w != "", do: true
  defp way_how?(_), do: false

  defp normalize_how(nil), do: nil
  defp normalize_how(%{way: w}) when is_binary(w), do: %{way: w}
  defp normalize_how(%{sleep_until: t}), do: %{sleep_until: normalize_time(t)}
  defp normalize_how(other), do: other

  defp validate_for_ref(_store, nil), do: :ok

  defp validate_for_ref(store, ref_id) when is_binary(ref_id) do
    case direction_status(store, ref_id) do
      :not_found -> {:error, {:for_target_not_found, ref_id}}
      _ -> :ok
    end
  end

  defp validate_for_ref(_store, other), do: {:error, {:invalid_for_target, other}}

  defp validate_boot_roles(raw_roles) when is_list(raw_roles) do
    if length(raw_roles) > @max_boot_roles do
      {:error, {:boot_roles_limit_reached, @max_boot_roles}}
    else
      Enum.reduce_while(raw_roles, {:ok, {[], MapSet.new()}}, fn raw, {:ok, {acc, seen}} ->
        case validate_boot_role(raw) do
          {:ok, role} ->
            if MapSet.member?(seen, role.id) do
              {:halt, {:error, {:duplicate_role_id, role.id}}}
            else
              {:cont, {:ok, {[role | acc], MapSet.put(seen, role.id)}}}
            end

          {:error, _} = err ->
            {:halt, err}
        end
      end)
      |> case do
        {:ok, {acc, _seen}} -> {:ok, Enum.reverse(acc)}
        err -> err
      end
    end
  end

  defp validate_boot_roles(_other), do: {:error, :invalid_boot_roles}

  defp resolve_concern_id(store, nil) do
    {id, new_seq} = allocate_concern_id(store)
    {:ok, id, new_seq}
  end

  defp resolve_concern_id(store, explicit_id) when is_binary(explicit_id) do
    cond do
      not Regex.match?(@role_id_regex, explicit_id) ->
        {:error, {:invalid_concern_id, explicit_id}}

      direction_status(store, explicit_id) == :boot_role ->
        {:error, {:concern_id_conflicts_with_role, explicit_id}}

      Map.has_key?(store.concerns, explicit_id) ->
        {:error, {:duplicate_concern_id, explicit_id}}

      true ->
        current = Map.get(store.seq, :concern, 0)

        next_n =
          case explicit_id do
            "k" <> rest ->
              case Integer.parse(rest) do
                {n, ""} when n > current -> n
                _ -> current
              end

            _ ->
              current
          end

        {:ok, explicit_id, Map.put(store.seq, :concern, next_n)}
    end
  end

  defp resolve_concern_id(_store, bad_id), do: {:error, {:invalid_concern_id, bad_id}}

  defp allocate_concern_id(store) do
    role_ids = store |> boot_roles() |> MapSet.new(& &1.id)

    do_allocate_concern_id(
      Map.get(store.seq, :concern, 0) + 1,
      store.concerns,
      role_ids,
      store.seq
    )
  end

  defp do_allocate_concern_id(n, concerns, role_ids, seq) do
    id = "k" <> Integer.to_string(n)

    if Map.has_key?(concerns, id) or MapSet.member?(role_ids, id) do
      do_allocate_concern_id(n + 1, concerns, role_ids, seq)
    else
      {id, Map.put(seq, :concern, n)}
    end
  end

  defp concern_sort_key(%{id: "k" <> rest} = c) do
    case Integer.parse(rest) do
      {n, ""} -> {0, n, c.id}
      _ -> {1, 0, c.id}
    end
  end

  defp concern_sort_key(%{id: id}), do: {1, 0, id}

  defp node_serves_direction?(store, node_id, ref_id) do
    store
    |> lineage(node_id)
    |> Enum.any?(fn n -> Map.get(n, :for) == ref_id end)
  end

  defp validate_parent(_store, nil), do: :ok

  defp validate_parent(store, parent_id) do
    with {:ok, parent} <- fetch_open_tree_node(store, parent_id) do
      if parent.how != nil or parent.calls != nil do
        {:error, {:parent_has_execution, parent_id}}
      else
        :ok
      end
    end
  end

  defp validate_after_list(store, parent_id, after_ids) do
    Enum.reduce_while(after_ids, :ok, fn after_id, :ok ->
      cond do
        not Map.has_key?(store.tree, after_id) ->
          {:halt, {:error, {:after_missing, after_id}}}

        indirect_ancestors_wait_on?(store, parent_id, after_id) ->
          {:halt, {:error, {:after_cycle, after_id}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp allocate_id(store, kind, nil) do
    next_n = Map.fetch!(store.seq, kind) + 1
    id = Map.fetch!(@id_prefixes, kind) <> Integer.to_string(next_n)
    {:ok, id, Map.put(store.seq, kind, next_n)}
  end

  defp allocate_id(store, kind, explicit_id) when is_binary(explicit_id) do
    prefix = Map.fetch!(@id_prefixes, kind)
    current = Map.fetch!(store.seq, kind)

    updated_n =
      case String.replace_prefix(explicit_id, prefix, "") do
        ^explicit_id ->
          current

        rest ->
          case Integer.parse(rest) do
            {n, ""} when n > current -> n
            _ -> current
          end
      end

    {:ok, explicit_id, Map.put(store.seq, kind, updated_n)}
  end

  defp allocate_id(_store, _kind, bad_id), do: {:error, {:invalid_id, bad_id}}

  defp ensure_node_id_free(store, node_id) do
    if Map.has_key?(store.tree, node_id), do: {:error, {:duplicate_node_id, node_id}}, else: :ok
  end

  defp fetch_tree_node(store, node_id) do
    case Map.fetch(store.tree, node_id) do
      {:ok, node} -> {:ok, node}
      :error -> {:error, {:node_not_found, node_id}}
    end
  end

  defp fetch_open_tree_node(store, node_id) do
    with {:ok, node} <- fetch_tree_node(store, node_id) do
      case closed_by(store, node_id) do
        nil -> {:ok, node}
        closer -> {:error, {:node_closed, closer.id}}
      end
    end
  end

  defp fetch_frame(store, fid) do
    case Map.fetch(store.frame_binding, fid) do
      {:ok, frame} -> {:ok, frame}
      :error -> {:error, {:frame_not_found, fid}}
    end
  end

  defp fetch_binding_frame(store, fid) do
    with {:ok, frame} <- fetch_frame(store, fid) do
      if frame_state(store, fid) == :binding do
        {:ok, frame}
      else
        {:error, {:frame_not_binding, fid, frame_state(store, fid)}}
      end
    end
  end

  defp ensure_frame_running(store, fid) do
    if frame_state(store, fid) == :running do
      :ok
    else
      {:error, {:frame_not_running, fid, frame_state(store, fid)}}
    end
  end

  defp fetch_time(payload, key) do
    case Map.get(payload, key) do
      %{day: d, minute: m} when is_integer(d) and is_integer(m) ->
        {:ok, %{day: d, minute: m}}

      %{day: d, minute_of_day: m} when is_integer(d) and is_integer(m) ->
        {:ok, %{day: d, minute: m}}

      _ ->
        {:error, {:invalid_time, key}}
    end
  end

  defp do_lineage(tree, node_id, acc) do
    node = Map.fetch!(tree, node_id)
    next_acc = [node | acc]

    case node.parent do
      nil -> next_acc
      parent_id -> do_lineage(tree, parent_id, next_acc)
    end
  end

  defp build_children_map(tree) do
    Enum.reduce(tree, %{}, fn {_id, node}, acc ->
      case node.parent do
        nil -> acc
        parent_id -> Map.update(acc, parent_id, [node.id], &[node.id | &1])
      end
    end)
  end

  defp bfs_reaches?(store, children_map, queue, visited, targets) do
    case :queue.out(queue) do
      {:empty, _} ->
        false

      {{:value, current}, rest} ->
        if MapSet.member?(targets, current) do
          true
        else
          # 等待边：1) parent -> children；2) self 与全部祖先的 after 前驱。
          child_neighbors = Map.get(children_map, current, [])

          after_neighbors =
            store
            |> lineage(current)
            |> Enum.flat_map(& &1.after)

          {next_queue, next_visited} =
            Enum.reduce(child_neighbors ++ after_neighbors, {rest, visited}, fn nb, {q, v} ->
              if MapSet.member?(v, nb) do
                {q, v}
              else
                {:queue.in(nb, q), MapSet.put(v, nb)}
              end
            end)

          bfs_reaches?(store, children_map, next_queue, next_visited, targets)
        end
    end
  end

  # 仅在动态 JSON 负载边界将键统一为字符串，确保 JSON 往返无损一致。
  defp stringify_json_data(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify_json_data(v)} end)
  end

  defp stringify_json_data(list) when is_list(list),
    do: Enum.map(list, &stringify_json_data/1)

  defp stringify_json_data(val) when is_boolean(val) or is_nil(val), do: val
  defp stringify_json_data(val) when is_atom(val), do: Atom.to_string(val)
  defp stringify_json_data(val), do: val

  # ---------------------------------------------------------------- 编码 / 解码内部实现

  defp encode_time(nil), do: nil
  defp encode_time(%{day: d, minute: m}), do: %{"day" => d, "minute" => m}

  defp decode_time(%{"day" => d, "minute" => m}) when is_integer(d) and is_integer(m),
    do: {:ok, %{day: d, minute: m}}

  defp decode_time(_), do: {:error, :invalid_time}

  defp decode_nullable_time(nil), do: {:ok, nil}
  defp decode_nullable_time(t), do: decode_time(t)

  defp encode_window(nil), do: nil
  defp encode_window(%{day: d, from: f, to: t}), do: %{"day" => d, "from" => f, "to" => t}

  defp decode_window(nil), do: {:ok, nil}

  defp decode_window(%{"day" => d, "from" => f, "to" => t})
       when is_integer(d) and is_integer(f) and is_integer(t) and f < t do
    {:ok, %{day: d, from: f, to: t}}
  end

  defp decode_window(_), do: {:error, :invalid_window}

  defp encode_how(nil), do: nil
  defp encode_how(%{way: w}), do: %{"way" => w}
  defp encode_how(%{sleep_until: t}), do: %{"sleep_until" => encode_time(t)}

  defp decode_how(nil), do: {:ok, nil}
  defp decode_how(%{"way" => w}) when is_binary(w), do: {:ok, %{way: w}}

  defp decode_how(%{"sleep_until" => t}) do
    with {:ok, time} <- decode_time(t), do: {:ok, %{sleep_until: time}}
  end

  defp decode_how(_), do: {:error, :invalid_how}

  defp encode_node(n) do
    %{
      "id" => n.id,
      "kind" => Atom.to_string(n.kind),
      "what" => n.what,
      "why" => n.why,
      "for" => Map.get(n, :for),
      "how" => encode_how(n.how),
      "bindings" => n.bindings,
      "calls" => n.calls,
      "parent" => n.parent,
      "after" => n.after,
      "window" => encode_window(n.window),
      "closed_outcome" => if(n.closed_outcome, do: Atom.to_string(n.closed_outcome), else: nil),
      "closed_at" => encode_time(n.closed_at),
      "created_at" => encode_time(n.created_at),
      "order" => n.order
    }
  end

  defp decode_node(
         %{
           "id" => id,
           "kind" => kind_str,
           "what" => what,
           "why" => why,
           "how" => raw_how,
           "bindings" => bindings,
           "calls" => calls,
           "parent" => parent,
           "after" => after_ids,
           "window" => raw_window,
           "closed_outcome" => raw_outcome,
           "closed_at" => raw_closed_at,
           "created_at" => raw_created_at,
           "order" => order
         } = raw
       )
       when is_binary(id) and is_binary(what) and is_map(bindings) and is_list(after_ids) and
              is_integer(order) do
    for_ref = Map.get(raw, "for")

    with :ok <-
           if(is_nil(for_ref) or is_binary(for_ref), do: :ok, else: {:error, :invalid_node_for}),
         {:ok, kind} <- decode_enum_atom(kind_str, @node_kinds, :node_kind),
         {:ok, how} <- decode_how(raw_how),
         {:ok, window} <- decode_window(raw_window),
         {:ok, closed_outcome} <-
           decode_nullable_enum_atom(raw_outcome, @closed_outcomes, :closed_outcome),
         {:ok, closed_at} <- decode_nullable_time(raw_closed_at),
         {:ok, created_at} <- decode_time(raw_created_at) do
      {:ok,
       %{
         id: id,
         kind: kind,
         what: what,
         why: why,
         for: for_ref,
         how: how,
         bindings: bindings,
         calls: calls,
         parent: parent,
         after: after_ids,
         window: window,
         closed_outcome: closed_outcome,
         closed_at: closed_at,
         created_at: created_at,
         order: order
       }}
    end
  end

  defp decode_node(_), do: {:error, :invalid_node}

  defp encode_last_run(r) do
    %{
      "frame_id" => r.frame_id,
      "status" => Atom.to_string(r.status),
      "reason" => r.reason,
      "at" => encode_time(r.at)
    }
  end

  defp decode_last_run(%{
         "frame_id" => fid,
         "status" => status_str,
         "reason" => reason,
         "at" => raw_at
       })
       when is_binary(fid) do
    with {:ok, status} <- decode_enum_atom(status_str, @run_statuses, :run_status),
         {:ok, at} <- decode_time(raw_at) do
      {:ok, %{frame_id: fid, status: status, reason: reason, at: at}}
    end
  end

  defp decode_last_run(_), do: {:error, :invalid_last_run}

  defp encode_frame_binding(f) do
    %{
      "id" => f.id,
      "node" => f.node,
      "way" => f.way,
      "way_version" => f.way_version,
      "params" => f.params,
      "bound" => f.bound,
      "state" => Atom.to_string(f.state),
      "pending_slot" => f.pending_slot,
      "tried_regions" => f.tried_regions,
      "asked_slots" => f.asked_slots,
      "answered_slots" => f.answered_slots,
      "started_at" => encode_time(f.started_at)
    }
  end

  defp decode_frame_binding(%{
         "id" => id,
         "node" => node,
         "way" => way,
         "way_version" => way_ver,
         "params" => params,
         "bound" => bound,
         "state" => state_str,
         "pending_slot" => pending,
         "tried_regions" => tried,
         "asked_slots" => asked,
         "answered_slots" => answered,
         "started_at" => raw_started
       })
       when is_binary(id) and is_binary(node) and is_list(params) and is_map(bound) and
              is_map(tried) and is_list(asked) and is_list(answered) do
    with {:ok, state} <- decode_enum_atom(state_str, @frame_states, :frame_state),
         {:ok, started_at} <- decode_time(raw_started) do
      {:ok,
       %{
         id: id,
         node: node,
         way: way,
         way_version: way_ver,
         params: params,
         bound: bound,
         state: state,
         pending_slot: pending,
         tried_regions: tried,
         asked_slots: asked,
         answered_slots: answered,
         started_at: started_at
       }}
    end
  end

  defp decode_frame_binding(_), do: {:error, :invalid_frame_binding}

  defp encode_frame_progress(p) do
    %{
      "state" => if(p.state, do: Atom.to_string(p.state), else: nil),
      "step" => p.step,
      "atom" => p.atom,
      "updated_at" => encode_time(p.updated_at)
    }
  end

  defp decode_frame_progress(%{
         "state" => state_str,
         "step" => step,
         "atom" => atom,
         "updated_at" => raw_at
       })
       when is_integer(step) and step >= 0 do
    with {:ok, state} <- decode_nullable_enum_atom(state_str, @frame_states, :frame_state),
         {:ok, updated_at} <- decode_time(raw_at) do
      {:ok, %{state: state, step: step, atom: atom, updated_at: updated_at}}
    end
  end

  defp decode_frame_progress(_), do: {:error, :invalid_frame_progress}

  defp encode_fact(f) do
    base = %{
      "id" => f.id,
      "kind" => Atom.to_string(f.kind),
      "writer" => Atom.to_string(f.writer),
      "text" => f.text,
      "at" => encode_time(f.at),
      "data" => f.data,
      "judged" => f.judged
    }

    if is_integer(Map.get(f, :at_ms)), do: Map.put(base, "at_ms", f.at_ms), else: base
  end

  defp decode_fact(
         %{
           "id" => id,
           "kind" => kind_str,
           "writer" => writer_str,
           "text" => text,
           "at" => raw_at,
           "data" => data,
           "judged" => judged
         } = raw
       )
       when is_integer(id) and id > 0 and is_binary(text) and is_map(data) and is_boolean(judged) do
    with {:ok, kind} <- decode_enum_atom(kind_str, Map.keys(@fact_writers), :fact_kind),
         {:ok, writer} <-
           decode_enum_atom(writer_str, [:slot, :body, :outer, :decide], :fact_writer),
         {:ok, at} <- decode_time(raw_at),
         {:ok, at_ms} <- decode_optional_int(Map.get(raw, "at_ms"), :fact_at_ms) do
      base = %{id: id, kind: kind, writer: writer, text: text, at: at, data: data, judged: judged}
      {:ok, if(at_ms != nil, do: Map.put(base, :at_ms, at_ms), else: base)}
    end
  end

  defp decode_fact(_), do: {:error, :invalid_fact}

  defp encode_experience(e) do
    %{
      "name" => e.name,
      "version" => e.version,
      "intent" => e.intent,
      "params" => Map.new(e.params, fn {k, spec} -> {k, encode_param_spec(spec)} end),
      "steps" => e.steps,
      "source" => Atom.to_string(e.source),
      "retired" => e.retired,
      "updated_at" => encode_time(e.updated_at)
    }
  end

  defp decode_experience(%{
         "name" => name,
         "version" => version,
         "intent" => intent,
         "params" => raw_params,
         "steps" => steps,
         "source" => source_str,
         "retired" => retired,
         "updated_at" => raw_at
       })
       when is_binary(name) and is_integer(version) and version > 0 and is_binary(intent) and
              is_map(raw_params) and is_map(steps) and is_boolean(retired) do
    with {:ok, params} <- decode_map_values(raw_params, &decode_param_spec/1, :experience_params),
         {:ok, source} <- decode_enum_atom(source_str, @exp_sources, :experience_source),
         {:ok, updated_at} <- decode_time(raw_at) do
      {:ok,
       %{
         name: name,
         version: version,
         intent: intent,
         params: params,
         steps: steps,
         source: source,
         retired: retired,
         updated_at: updated_at
       }}
    end
  end

  defp decode_experience(_), do: {:error, :invalid_experience}

  defp encode_param_spec(spec) when is_map(spec) do
    Map.new(spec, fn
      {:sem, sem} ->
        {"sem", Atom.to_string(sem)}

      {:items, items} when is_map(items) ->
        {"items", encode_param_spec(items)}

      {:properties, props} when is_map(props) ->
        {"properties", Map.new(props, fn {pk, pv} -> {to_string(pk), encode_param_spec(pv)} end)}

      {k, v} ->
        {to_string(k), v}
    end)
  end

  @param_spec_keys %{
    "type" => :type,
    "sem" => :sem,
    "description" => :description,
    "minimum" => :minimum,
    "maximum" => :maximum,
    "items" => :items,
    "minItems" => :minItems,
    "maxItems" => :maxItems,
    "properties" => :properties,
    "required" => :required
  }

  defp decode_param_spec(map) when is_map(map) do
    valid_sems = Abilities.sem_types()

    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case Map.fetch(@param_spec_keys, k) do
        {:ok, :sem} ->
          case decode_enum_atom(v, valid_sems, :sem) do
            {:ok, sem_atom} -> {:cont, {:ok, Map.put(acc, :sem, sem_atom)}}
            {:error, _} = err -> {:halt, err}
          end

        {:ok, :items} when is_map(v) ->
          case decode_param_spec(v) do
            {:ok, decoded} -> {:cont, {:ok, Map.put(acc, :items, decoded)}}
            {:error, _} = err -> {:halt, err}
          end

        {:ok, :properties} when is_map(v) ->
          case decode_map_values(v, &decode_param_spec/1, :properties) do
            {:ok, decoded} -> {:cont, {:ok, Map.put(acc, :properties, decoded)}}
            {:error, _} = err -> {:halt, err}
          end

        {:ok, atom_key} ->
          {:cont, {:ok, Map.put(acc, atom_key, v)}}

        :error ->
          {:halt, {:error, {:unknown_param_spec_key, k}}}
      end
    end)
  end

  defp decode_param_spec(_), do: {:error, :invalid_param_spec}

  defp encode_experience_stat(s) do
    %{
      "completed" => s.completed,
      "failed" => s.failed,
      "interrupted" => s.interrupted,
      "last_reason" => s.last_reason,
      "last_at" => encode_time(s.last_at)
    }
  end

  defp decode_experience_stats(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn
      [
        [name, ver],
        %{
          "completed" => c,
          "failed" => f,
          "interrupted" => i,
          "last_reason" => r,
          "last_at" => raw_at
        }
      ],
      {:ok, acc}
      when is_binary(name) and is_integer(ver) and ver > 0 and is_integer(c) and is_integer(f) and
             is_integer(i) ->
        case decode_time(raw_at) do
          {:ok, last_at} ->
            stat = %{completed: c, failed: f, interrupted: i, last_reason: r, last_at: last_at}
            {:cont, {:ok, Map.put(acc, {name, ver}, stat)}}

          {:error, _} = err ->
            {:halt, err}
        end

      _, _ ->
        {:halt, {:error, :invalid_experience_stats}}
    end)
  end

  defp decode_experience_stats(_), do: {:error, :invalid_experience_stats}

  defp encode_way_judgment(j) do
    %{
      "name" => j.name,
      "version" => j.version,
      "verdict" => Atom.to_string(j.verdict),
      "note" => j.note,
      "at" => encode_time(j.at)
    }
  end

  defp decode_way_judgment(%{
         "name" => name,
         "version" => ver,
         "verdict" => v_str,
         "note" => note,
         "at" => raw_at
       })
       when is_binary(name) and is_integer(ver) and ver > 0 and is_binary(note) do
    with {:ok, verdict} <- decode_enum_atom(v_str, @judgment_verdicts, :verdict),
         {:ok, at} <- decode_time(raw_at) do
      {:ok, %{name: name, version: ver, verdict: verdict, note: note, at: at}}
    end
  end

  defp decode_way_judgment(_), do: {:error, :invalid_way_judgment}

  defp encode_diary_entry(d) do
    base = %{"text" => d.text, "at" => encode_time(d.at)}
    if is_integer(Map.get(d, :at_ms)), do: Map.put(base, "at_ms", d.at_ms), else: base
  end

  defp decode_diary_entry(%{"text" => text, "at" => raw_at} = raw) when is_binary(text) do
    with {:ok, at} <- decode_time(raw_at),
         {:ok, at_ms} <- decode_optional_int(Map.get(raw, "at_ms"), :diary_at_ms) do
      base = %{text: text, at: at}
      {:ok, if(at_ms != nil, do: Map.put(base, :at_ms, at_ms), else: base)}
    end
  end

  defp decode_diary_entry(_), do: {:error, :invalid_diary_entry}

  defp decode_optional_int(nil, _field), do: {:ok, nil}
  defp decode_optional_int(v, _field) when is_integer(v), do: {:ok, v}
  defp decode_optional_int(_, field), do: {:error, {:invalid_int, field}}

  defp encode_region_noted(r) do
    %{
      "name" => r.name,
      "min" => r.min,
      "max" => r.max,
      "note" => r.note,
      "at" => encode_time(r.at)
    }
  end

  defp decode_region_noted(%{
         "name" => name,
         "min" => min,
         "max" => max,
         "note" => note,
         "at" => raw_at
       })
       when is_binary(name) and is_list(min) and is_list(max) and is_binary(note) do
    with {:ok, at} <- decode_time(raw_at) do
      {:ok, %{name: name, min: min, max: max, note: note, at: at}}
    end
  end

  defp decode_region_noted(_), do: {:error, :invalid_region_noted}

  defp encode_region_queried(r),
    do: %{"min" => r.min, "max" => r.max, "at" => encode_time(r.at)}

  defp decode_region_queried(%{"min" => min, "max" => max, "at" => raw_at})
       when is_list(min) and is_list(max) do
    with {:ok, at} <- decode_time(raw_at), do: {:ok, %{min: min, max: max, at: at}}
  end

  defp decode_region_queried(_), do: {:error, :invalid_region_queried}

  defp encode_source_noted(s) do
    %{
      "name" => s.name,
      "box" => s.box,
      "material" => s.material,
      "note" => s.note,
      "at" => encode_time(s.at)
    }
  end

  defp decode_source_noted(%{
         "name" => name,
         "box" => box,
         "material" => mat,
         "note" => note,
         "at" => raw_at
       })
       when is_binary(name) and is_list(box) and is_integer(mat) and is_binary(note) do
    with {:ok, at} <- decode_time(raw_at) do
      {:ok, %{name: name, box: box, material: mat, note: note, at: at}}
    end
  end

  defp decode_source_noted(_), do: {:error, :invalid_source_noted}

  defp encode_awaiting(nil), do: nil

  defp encode_awaiting(a) do
    %{
      "reason" => Atom.to_string(a.reason),
      "root" => a.root,
      "frame_id" => a.frame_id,
      "requested_at" => encode_time(a.requested_at)
    }
  end

  defp decode_awaiting(nil), do: {:ok, nil}

  defp decode_awaiting(%{
         "reason" => r_str,
         "root" => root,
         "frame_id" => fid,
         "requested_at" => raw_at
       }) do
    with {:ok, reason} <- decode_enum_atom(r_str, @awaiting_reasons, :awaiting_reason),
         {:ok, requested_at} <- decode_time(raw_at) do
      {:ok, %{reason: reason, root: root, frame_id: fid, requested_at: requested_at}}
    end
  end

  defp decode_awaiting(_), do: {:error, :invalid_awaiting_thought}

  defp encode_slot_answer(a) do
    %{
      "value" => a.value,
      "mode" => Atom.to_string(a.mode),
      "pick" => a.pick,
      "at" => encode_time(a.at)
    }
  end

  defp decode_slot_answers(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn
      [[fid, slot], %{"value" => val, "mode" => mode_str, "pick" => pick, "at" => raw_at}],
      {:ok, acc}
      when is_binary(fid) and is_binary(slot) ->
        with {:ok, mode} <- decode_enum_atom(mode_str, @slot_answer_modes, :slot_answer_mode),
             {:ok, at} <- decode_time(raw_at) do
          {:cont, {:ok, Map.put(acc, {fid, slot}, %{value: val, mode: mode, pick: pick, at: at})}}
        else
          {:error, _} = err -> {:halt, err}
        end

      _, _ ->
        {:halt, {:error, :invalid_slot_answers}}
    end)
  end

  defp decode_slot_answers(_), do: {:error, :invalid_slot_answers}

  defp encode_concern(c) do
    %{
      "id" => c.id,
      "title" => c.title,
      "note" => c.note,
      "status" => Atom.to_string(c.status),
      "created_at" => encode_time(c.created_at),
      "updated_at" => encode_time(c.updated_at)
    }
  end

  defp decode_concern(%{
         "id" => id,
         "title" => title,
         "note" => note,
         "status" => status_str,
         "created_at" => raw_created,
         "updated_at" => raw_updated
       })
       when is_binary(id) and is_binary(title) and is_binary(note) do
    with {:ok, status} <- decode_enum_atom(status_str, @concern_statuses, :concern_status),
         {:ok, created_at} <- decode_time(raw_created),
         {:ok, updated_at} <- decode_time(raw_updated) do
      {:ok,
       %{
         id: id,
         title: title,
         note: note,
         status: status,
         created_at: created_at,
         updated_at: updated_at
       }}
    end
  end

  defp decode_concern(_), do: {:error, :invalid_concern}

  defp encode_boot_role(r) do
    %{"id" => r.id, "title" => r.title, "description" => r.description}
  end

  defp encode_boot(nil), do: nil

  defp encode_boot(b) do
    %{
      "known" => b.known,
      "designs" => b.designs,
      "needs" => b.needs,
      "scene_id" => b.scene_id,
      "regions" => Enum.map(b.regions, &encode_region_noted/1),
      "roles" => Enum.map(Map.get(b, :roles, []), &encode_boot_role/1)
    }
  end

  defp decode_boot(nil), do: {:ok, nil}

  defp decode_boot(
         %{
           "known" => known,
           "designs" => designs,
           "needs" => needs,
           "scene_id" => scene_id,
           "regions" => raw_regions
         } = raw
       )
       when is_binary(known) and is_list(designs) and is_map(needs) do
    with {:ok, regions} <- decode_list(raw_regions, &decode_region_noted/1, :boot_regions),
         {:ok, roles} <- validate_boot_roles(Map.get(raw, "roles", [])) do
      {:ok,
       %{
         known: known,
         designs: designs,
         needs: needs,
         scene_id: scene_id,
         regions: regions,
         roles: roles
       }}
    end
  end

  defp decode_boot(_), do: {:error, :invalid_boot}

  defp encode_seq(seq) do
    %{
      "schedule" => seq.schedule,
      "todo" => seq.todo,
      "subgoal" => seq.subgoal,
      "command" => seq.command,
      "frame" => seq.frame,
      "fact" => seq.fact,
      "concern" => Map.get(seq, :concern, 0),
      "order" => seq.order
    }
  end

  defp decode_seq(
         %{
           "schedule" => s,
           "todo" => t,
           "subgoal" => g,
           "command" => c,
           "frame" => f,
           "fact" => fact,
           "order" => order
         } = raw
       )
       when is_integer(s) and is_integer(t) and is_integer(g) and is_integer(c) and
              is_integer(f) and is_integer(fact) and is_integer(order) do
    concern = Map.get(raw, "concern", 0)

    if is_integer(concern) and concern >= 0 do
      {:ok,
       %{
         schedule: s,
         todo: t,
         subgoal: g,
         command: c,
         frame: f,
         fact: fact,
         concern: concern,
         order: order
       }}
    else
      {:error, :invalid_seq}
    end
  end

  defp decode_seq(_), do: {:error, :invalid_seq}

  # ---------------------------------------------------------------- 窗口化压缩辅助（P1 #7）

  defp compact_tree(%__MODULE__{tree: tree} = store, _statuses, _cutoff_abs)
       when map_size(tree) == 0 do
    {tree, store.tier, store.last_run, store.not_before_planned, 0}
  end

  defp compact_tree(%__MODULE__{tree: tree} = store, statuses, cutoff_abs) do
    root_of_node = Map.new(tree, fn {nid, _} -> {nid, root_of(store, nid)} end)

    nodes_by_root =
      Enum.reduce(root_of_node, %{}, fn {nid, rid}, acc ->
        Map.update(acc, rid, [nid], &[nid | &1])
      end)

    live_frame_nodes =
      store.frame_binding
      |> Enum.reduce(MapSet.new(), fn {fid, f}, acc ->
        if frame_state(store, fid) not in @terminal_frame_states do
          MapSet.put(acc, f.node)
        else
          acc
        end
      end)

    direction_pinned_roots =
      store
      |> directions()
      |> Enum.reduce(MapSet.new(), fn d, acc ->
        case last_acted_on(store, d.id) do
          %{node_id: nid} ->
            case Map.get(root_of_node, nid) do
              nil -> acc
              rid -> MapSet.put(acc, rid)
            end

          nil ->
            acc
        end
      end)

    awaiting_root = store.awaiting_thought && store.awaiting_thought.root

    initial_pinned =
      Enum.reduce(nodes_by_root, MapSet.new(), fn {rid, nids}, acc ->
        pinned? =
          rid == awaiting_root or
            MapSet.member?(direction_pinned_roots, rid) or
            Enum.any?(nids, fn nid ->
              MapSet.member?(live_frame_nodes, nid) or
                not node_terminal_for_compaction?(store, nid, statuses) or
                node_latest_activity_abs(store, nid, statuses) >= cutoff_abs
            end)

        if pinned?, do: MapSet.put(acc, rid), else: acc
      end)

    pinned_roots = close_after_dependencies(tree, root_of_node, nodes_by_root, initial_pinned)

    pruned_nids =
      Enum.reduce(root_of_node, MapSet.new(), fn {nid, rid}, acc ->
        if MapSet.member?(pinned_roots, rid), do: acc, else: MapSet.put(acc, nid)
      end)

    pruned_count = MapSet.size(pruned_nids)

    if pruned_count == 0 do
      {tree, store.tier, store.last_run, store.not_before_planned, 0}
    else
      keep_fn = fn {nid, _} -> not MapSet.member?(pruned_nids, nid) end

      {
        Map.filter(tree, keep_fn),
        Map.filter(store.tier, keep_fn),
        Map.filter(store.last_run, keep_fn),
        Map.filter(store.not_before_planned, keep_fn),
        pruned_count
      }
    end
  end

  defp node_terminal_for_compaction?(store, nid, statuses) do
    cond do
      closed_by(store, nid) != nil ->
        true

      is_map(statuses) ->
        case Map.get(statuses, nid) do
          %{state: st} when st in @natural_terminal_states -> true
          _ -> false
        end

      true ->
        false
    end
  end

  defp node_latest_activity_abs(store, nid, statuses) do
    node = Map.fetch!(store.tree, nid)
    st = if is_map(statuses), do: Map.get(statuses, nid), else: nil
    run = Map.get(store.last_run, nid)

    times =
      [
        to_game_minute(node.created_at),
        if(node.closed_at, do: to_game_minute(node.closed_at), else: nil),
        if(node.window, do: elem(window_bounds(node.window), 1), else: nil),
        if(st && st.at, do: to_game_minute(st.at), else: nil),
        if(run && run.at, do: to_game_minute(run.at), else: nil)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.max(times)
  end

  defp close_after_dependencies(tree, root_of_node, nodes_by_root, pinned_roots) do
    newly_pinned =
      Enum.reduce(pinned_roots, MapSet.new(), fn rid, acc ->
        nids = Map.get(nodes_by_root, rid, [])

        Enum.reduce(nids, acc, fn nid, acc2 ->
          node = Map.fetch!(tree, nid)

          Enum.reduce(node.after, acc2, fn dep_id, acc3 ->
            case Map.get(root_of_node, dep_id) do
              nil ->
                acc3

              dep_rid ->
                if MapSet.member?(pinned_roots, dep_rid),
                  do: acc3,
                  else: MapSet.put(acc3, dep_rid)
            end
          end)
        end)
      end)

    if MapSet.size(newly_pinned) == 0 do
      pinned_roots
    else
      close_after_dependencies(
        tree,
        root_of_node,
        nodes_by_root,
        MapSet.union(pinned_roots, newly_pinned)
      )
    end
  end

  defp compact_frames(store, surviving_nodes, surviving_last_run, cutoff_abs) do
    awaiting_fid = store.awaiting_thought && store.awaiting_thought.frame_id

    referenced_fids =
      surviving_last_run
      |> Map.values()
      |> Enum.reduce(MapSet.new(), fn r, acc ->
        if is_binary(r.frame_id), do: MapSet.put(acc, r.frame_id), else: acc
      end)

    kept_fb =
      Map.filter(store.frame_binding, fn {fid, binding} ->
        st = frame_state(store, fid)

        cond do
          st not in @terminal_frame_states ->
            true

          fid == awaiting_fid ->
            true

          not MapSet.member?(surviving_nodes, binding.node) ->
            false

          MapSet.member?(referenced_fids, fid) ->
            true

          true ->
            prog = Map.get(store.frame_progress, fid)
            at = (prog && prog.updated_at) || binding.started_at
            to_game_minute(at) >= cutoff_abs
        end
      end)

    pruned_frames = map_size(store.frame_binding) - map_size(kept_fb)

    if pruned_frames == 0 do
      {store.frame_binding, store.frame_progress, store.slot_answers, 0}
    else
      kept_fp = Map.filter(store.frame_progress, fn {fid, _} -> Map.has_key?(kept_fb, fid) end)

      kept_sa =
        Map.filter(store.slot_answers, fn {{fid, _slot}, _} -> Map.has_key?(kept_fb, fid) end)

      {kept_fb, kept_fp, kept_sa, pruned_frames}
    end
  end

  defp compact_facts(store, norm_now, surviving_nodes, keep_recent, retain_enabled?) do
    base_cursor = min(store.decide_cursor, store.inner_cursor)
    safe_cursor = if retain_enabled?, do: min(base_cursor, store.retain_cursor), else: base_cursor

    tail_ids =
      store.facts
      |> Enum.take(-keep_recent)
      |> MapSet.new(& &1.id)

    anchor_ids =
      [:review, :woke_up, :fell_asleep]
      |> Enum.reduce(MapSet.new(), fn kind, acc ->
        case store.facts |> Enum.reverse() |> Enum.find(&(&1.kind == kind)) do
          %{id: id} -> MapSet.put(acc, id)
          nil -> acc
        end
      end)

    min_day = norm_now.day - 1

    kept =
      Enum.filter(store.facts, fn f ->
        f.id > safe_cursor or
          MapSet.member?(tail_ids, f.id) or
          f.at.day >= min_day or
          MapSet.member?(anchor_ids, f.id) or
          (f.kind == :cannot_start and MapSet.member?(surviving_nodes, f.data["node_id"])) or
          (f.kind == :stuck and MapSet.member?(surviving_nodes, f.data["root"]))
      end)

    {kept, length(store.facts) - length(kept)}
  end

  defp compact_diary(store, keep_recent, retain_enabled?) do
    len = length(store.diary)

    if len <= keep_recent do
      {store.diary, store.diary_dropped, 0}
    else
      excess = len - keep_recent

      droppable =
        if retain_enabled? do
          min(excess, max(0, store.retain_diary_cursor - store.diary_dropped))
        else
          excess
        end

      if droppable <= 0 do
        {store.diary, store.diary_dropped, 0}
      else
        {Enum.drop(store.diary, droppable), store.diary_dropped + droppable, droppable}
      end
    end
  end

  defp compact_way_judgments(judgments, keep_recent) do
    len = length(judgments)

    if len <= keep_recent do
      {judgments, 0}
    else
      indexed = Enum.with_index(judgments)
      cutoff_idx = len - keep_recent

      latest_by_way =
        Enum.reduce(indexed, %{}, fn {j, idx}, acc ->
          Map.put(acc, {j.name, j.version}, idx)
        end)

      latest_indices = MapSet.new(Map.values(latest_by_way))

      kept =
        indexed
        |> Enum.filter(fn {_j, idx} ->
          idx >= cutoff_idx or MapSet.member?(latest_indices, idx)
        end)
        |> Enum.map(&elem(&1, 0))

      {kept, len - length(kept)}
    end
  end

  defp compact_concerns(concerns, surviving_tree, max_closed) do
    closed =
      concerns
      |> Enum.filter(fn {_id, c} -> c.status not in @active_concern_statuses end)

    if length(closed) <= max_closed do
      {concerns, 0}
    else
      referenced_for =
        surviving_tree
        |> Map.values()
        |> Enum.reduce(MapSet.new(), fn n, acc ->
          case Map.get(n, :for) do
            id when is_binary(id) -> MapSet.put(acc, id)
            _ -> acc
          end
        end)

      newest_closed_ids =
        closed
        |> Enum.sort_by(fn {id, c} -> {to_game_minute(c.updated_at), id} end, :desc)
        |> Enum.take(max_closed)
        |> MapSet.new(&elem(&1, 0))

      kept =
        Map.filter(concerns, fn {id, c} ->
          c.status in @active_concern_statuses or
            MapSet.member?(referenced_for, id) or
            MapSet.member?(newest_closed_ids, id)
        end)

      {kept, map_size(concerns) - map_size(kept)}
    end
  end

  defp decode_tier_map(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      if is_binary(k) and is_integer(v) and v in 1..4 do
        {:cont, {:ok, Map.put(acc, k, v)}}
      else
        {:halt, {:error, {:invalid_tier, k, v}}}
      end
    end)
  end

  defp decode_tier_map(_), do: {:error, :invalid_tier_map}

  defp decode_non_neg_int(v, _field) when is_integer(v) and v >= 0, do: {:ok, v}
  defp decode_non_neg_int(_, field), do: {:error, {:invalid_integer, field}}

  defp decode_string(v, _field) when is_binary(v), do: {:ok, v}
  defp decode_string(_, field), do: {:error, {:invalid_string, field}}

  defp decode_enum_atom(str, allowed, field) when is_binary(str) do
    case Enum.find(allowed, &(Atom.to_string(&1) == str)) do
      nil -> {:error, {:invalid_enum, field, str}}
      atom -> {:ok, atom}
    end
  end

  defp decode_enum_atom(other, _allowed, field), do: {:error, {:invalid_enum, field, other}}

  defp decode_nullable_enum_atom(nil, _allowed, _field), do: {:ok, nil}
  defp decode_nullable_enum_atom(val, allowed, field), do: decode_enum_atom(val, allowed, field)

  defp decode_map_values(map, decoder, _field) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case decoder.(v) do
        {:ok, decoded} -> {:cont, {:ok, Map.put(acc, k, decoded)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp decode_map_values(_, _decoder, field), do: {:error, {:invalid_map, field}}

  defp decode_list(list, decoder, _field) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case decoder.(item) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      err -> err
    end
  end

  defp decode_list(_, _decoder, field), do: {:error, {:invalid_list, field}}
end
