defmodule NpcServer.MindCore.Render do
  @moduledoc """
  四层心智（MindCore）世界感知渲染器（P-5 / P0-2）。

  将不可变 `%Store{}` 与此刻 `observe` 投影为表思考（`mind/4`）、里思考（`inner_view/3`）与补槽上下文
  （`slot_facts/2`）使用的确定性可读文本：
  - 修 P0-2：`# Right now` 完整渲染生存状态（`status`、`life`/`recoverable`、`core_k`/`skin_k` 摄氏温、
    `protein_g`、全部活跃 `injuries` 含 `nutrition.hunger`）、`caster` 能量与相干度、`recent_hits`、
    含 `conversation_id` 的近期对话、附近人物与非零余额；
  - 全部计划节点状态通过 `QueueView.compute/2` 现算（单一事实源）；
  - 方式槽位标记由 `Abilities.forbidden_binding_sems/0` 与 `Formats.way_slots/3` 实时派生，
    自动隐藏 `%{"region" => nil}` 内部哨兵值。
  """

  alias NpcServer.Abilities
  alias NpcServer.MindCore.{Formats, QueueView, Store}

  @max_facts 20
  @max_jev_facts 8
  @max_diary 24
  @terminal_display_window_minutes 12 * 60
  @natural_terminal_states [:done, :failed, :expired, :upstream_failed]
  @kelvin_offset 273.15

  @doc """
  渲染表思考完整心智视图。

  可选 `opts`：
  - `persona`：角色身份简介文本；
  - `profile`：当前角色能力白名单（供 `Formats.way_slots/3` 与 `with_atoms: true` 消费）；
  - `recalled`：Hindsight 召回的长期记忆片段列表；
  - `with_atoms`：布尔值，为 `true` 时追加 `# Basic actions the world provides`（读 `Abilities.atom_specs(profile)` 的 `en_description`）。
  """
  @spec mind(Store.t(), map(), map(), keyword()) :: String.t()
  def mind(%Store{} = store, observe, now, opts \\ []) when is_map(observe) do
    norm_now = Store.normalize_time(now)
    profile = Keyword.get(opts, :profile, %{})
    qv = QueueView.compute(store, norm_now)

    # 段落按“变得多慢”从前往后排：DeepSeek 上下文缓存只命中从请求开头起完整匹配的前缀，越稳定的段越靠前，
    # 同一角色的各次请求（各种 Jev 判定、边干边聊、表思考首轮）才能共享人设、方式、地志等大段内容。
    # 此刻（时间、位置、生存态、附近的人）每次都变，放最后；调用方要问的事接在整份视图之后。
    sections =
      [
        # 几乎不变：身份、方式（只有用过后的统计会变）、原子能力。
        render_who_i_am(store, observe, opts),
        render_ways(store, profile),
        if(Keyword.get(opts, :with_atoms, false), do: render_atoms(profile), else: nil),
        # 偶尔变：地志、区域、材料来源、设计、认识、日记。
        render_known_place(store),
        render_regions(store),
        render_sources(store),
        render_designs(store, opts),
        render_understanding(store.understanding),
        render_journal(store.diary),
        # 随计划推进而变：职责与牵挂（含最近一次履职）、日程、计划项、在途调用。
        render_directions(store),
        render_today_schedule(store, qv, norm_now),
        render_plan_items(store, qv, norm_now),
        render_active_calls(store),
        # 每次都可能不同：召回的长期记忆、近期事实、此刻。
        render_recalled(Keyword.get(opts, :recalled)),
        render_recent_facts(store.facts),
        render_right_now(store, observe, norm_now)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(sections, "\n\n")
  end

  @doc """
  渲染 Jev 分类判断（`fact_stop` / `tier` / `slot` / `idle_gap`）专用的精简心智视图。

  省略 Jev 分类无需的大段冗余节（日记、完整 Ways / Basic actions、图纸、区域与料源清单），
  截短近期事实至最近 #{@max_jev_facts} 条，并将静态/低频段排在最前、`# Right now` 置于尾部，
  配合 `Jev` 固定输出契约 system prompt 压低输入 token 量并提升跨请求前缀缓存命中率。
  """
  @spec jev_view(Store.t(), map(), map(), keyword()) :: String.t()
  def jev_view(%Store{} = store, observe, now, opts \\ []) when is_map(observe) do
    norm_now = Store.normalize_time(now)
    qv = QueueView.compute(store, norm_now)

    [
      render_who_i_am(store, observe, opts),
      render_known_place(store),
      render_understanding(store.understanding),
      render_directions(store),
      render_today_schedule(store, qv, norm_now),
      render_plan_items(store, qv, norm_now),
      render_active_calls(store),
      render_recent_facts(store.facts, @max_jev_facts),
      render_right_now(store, observe, norm_now)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @doc "渲染里思考使用的紧凑心智视图（静态/低频段在前，动态事实、长期召回与此刻状态在后）。"
  @spec inner_view(Store.t(), map(), map(), keyword()) :: String.t()
  def inner_view(%Store{} = store, observe, now, opts \\ []) when is_map(observe) do
    norm_now = Store.normalize_time(now)

    recent_facts =
      store.facts
      |> Enum.filter(&(&1.id > store.inner_cursor))
      |> case do
        [] -> Enum.take(store.facts, -@max_facts)
        list -> Enum.take(list, -@max_facts)
      end

    [
      render_directions(store),
      render_ways(store, %{}),
      render_understanding_and_diary(store),
      render_recent_facts(recent_facts),
      render_recalled(Keyword.get(opts, :recalled)),
      render_right_now(store, observe, norm_now)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @doc """
  渲染等待表思考补槽的帧上下文（`pending_slot`），包括 `[v1..vN]` 候选、B-7 区域收窄目标与已试区域，
  以及按 `Abilities.forbidden_binding_sems/0` 精确生成的 `fill_slot` 填写指引。
  """
  @spec slot_facts(Store.t(), String.t()) :: String.t()
  def slot_facts(%Store{} = store, frame_id) when is_binary(frame_id) do
    case Map.get(store.frame_binding, frame_id) do
      nil ->
        "No frame #{frame_id}."

      frame ->
        pending = frame.pending_slot || %{}
        slot = Map.get(pending, "slot", "?")
        sem_str = Map.get(pending, "sem", "open")
        narrowed = Map.get(pending, "narrowed_slot") || get_in(pending, ["narrowed", "slot"])
        listed = pending_listed(pending)
        total = Map.get(pending, "total", length(listed))
        note = Map.get(pending, "note")
        forbidden_strs = Enum.map(Abilities.forbidden_binding_sems(), &Atom.to_string/1)
        forbidden? = sem_str in forbidden_strs

        header = [
          "# Open slot to fill",
          "- Plan item: #{frame.node} (frame #{frame.id}), way: #{frame.way}",
          "- Open slot: \"#{slot}\" (sem: #{sem_str})"
        ]

        narrow_lines =
          if is_binary(narrowed) do
            tried = Map.get(frame.tried_regions, narrowed, [])

            tried_str =
              if tried == [] do
                ""
              else
                desc =
                  Enum.map_join(tried, "; ", fn t ->
                    r = Map.get(t, "region", %{})
                    name = Map.get(r, "name", "unnamed")
                    "#{name} (shown #{Map.get(t, "shown", 0)}/#{Map.get(t, "total", 0)})"
                  end)

                "\n- Regions already tried for \"#{narrowed}\": #{desc}"
              end

            ["- Area slot narrowing target slot: \"#{narrowed}\"#{tried_str}"]
          else
            tried = Map.get(frame.tried_regions, slot, [])

            if tried == [] do
              []
            else
              desc =
                Enum.map_join(tried, "; ", fn t ->
                  r = Map.get(t, "region", %{})
                  name = Map.get(r, "name", "unnamed")
                  "#{name} (shown #{Map.get(t, "shown", 0)}/#{Map.get(t, "total", 0)})"
                end)

              ["- Regions already tried for \"#{slot}\": #{desc}"]
            end
          end

        bound_pairs = visible_bound_entries(frame.bound)

        bound_lines =
          if bound_pairs == [] do
            []
          else
            [
              "- Already bound: " <>
                Enum.map_join(bound_pairs, ", ", fn {k, v} -> "#{k}=#{format_val(v)}" end)
            ]
          end

        option_lines =
          if listed == [] do
            ["- Candidates: (none listed; total=#{total})"]
          else
            ["- Candidates (#{length(listed)} of #{total}):"] ++
              Enum.map(listed, fn item ->
                "  [#{item["key"]}] #{item["text"]}"
              end)
          end

        note_lines = if is_binary(note) and note != "", do: ["- Note: #{note}"], else: []

        instruction =
          cond do
            forbidden? ->
              "- How to answer: call fill_slot(item: \"#{frame.node}\", slot: \"#{slot}\", pick: \"vK\", values: null). " <>
                "This slot holds a runtime handle (sem=#{sem_str}): pick only — you cannot supply direct values."

            is_binary(narrowed) ->
              "- How to answer: call fill_slot(item: \"#{frame.node}\", slot: \"#{slot}\", pick: \"vK\", values: null) " <>
                "or values: [{\"param\": \"#{slot}\", \"value\": \"<region_name>\"}]; " <>
                "or bypass the area slot directly by answering slot: \"#{narrowed}\" with values."

            listed != [] ->
              "- How to answer: call fill_slot(item: \"#{frame.node}\", slot: \"#{slot}\", pick: \"vK\", values: null) " <>
                "OR supply direct values (pick: null, values: [...])."

            true ->
              "- How to answer: call fill_slot(item: \"#{frame.node}\", slot: \"#{slot}\", pick: null, values: [...])."
          end

        (header ++ narrow_lines ++ bound_lines ++ option_lines ++ note_lines ++ [instruction])
        |> Enum.join("\n")
    end
  end

  # ---------------------------------------------------------------- 各段渲染实现

  defp render_who_i_am(store, observe, opts) do
    persona = Keyword.get(opts, :persona)
    cid = get_field(observe, :cid) || get_in(observe, [:self, :entity_id])
    scene = store.boot && store.boot.scene_id

    lines =
      []
      |> maybe_add(is_binary(persona) and persona != "", persona)
      |> maybe_add(cid != nil, "Character ID: #{cid}")
      |> maybe_add(scene != nil, "Scene: #{scene}")

    body = if lines == [], do: "(resident)", else: Enum.join(lines, "\n")
    "# Who I am\n" <> body
  end

  # P0-3：将 boot.roles（写者 :boot，不可关闭）与 store.concerns（写者 :accept，自生牵挂）合并渲染，
  # 并从 L2 计划树与 last_run 纯派生履职事实（last acted on）。
  defp render_directions(store) do
    items = Store.directions(store)

    body =
      case items do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn d ->
            tag =
              case d.source do
                :boot -> "[duty: #{d.id}]"
                :concern -> "[concern: #{d.id}, #{d.status}]"
              end

            note_str = if is_binary(d.note) and d.note != "", do: " — #{d.note}", else: ""
            acted_str = format_last_acted_on(Store.last_acted_on(store, d.id))
            "- #{tag} #{d.title}#{note_str} | #{acted_str}"
          end)
      end

    "# My duties & ongoing concerns\n" <> body
  end

  defp format_last_acted_on(nil), do: "last acted on: never"

  defp format_last_acted_on(%{at: at, status: status, what: what}) do
    "last acted on: #{format_time(at)} (#{status}: \"#{what}\")"
  end

  # P0-2 / P1-A：完整渲染自然时段、纯派生连续清醒时长、坐标、生存态、施法者状态、受击回执、近期对话、附近人物与非零余额。
  defp render_right_now(store, observe, now) do
    pos = get_field(observe, :position) || get_in(observe, [:self, :position])
    body_state = get_field(observe, :body_state) || get_in(observe, [:self, :body_state])
    caster = get_field(observe, :caster) || get_in(observe, [:self, :caster])
    hits = get_field(observe, :recent_hits, []) || []
    dialogue = get_field(observe, :dialogue) || get_field(observe, :heard) || []
    people = normalize_people(observe)
    party = get_field(observe, :party)
    balances = normalize_nonzero_balances(observe)
    rest_line = render_rest_status_line(store, now)

    lines =
      ["- Time: #{format_time_with_period(now)}"]
      |> maybe_add(rest_line != nil, rest_line)
      |> maybe_add(pos != nil, "- Position (x, z, y): #{format_position_xzy(pos)}")
      |> Kernel.++(render_party_lines(party))
      |> Kernel.++(render_body_state_lines(body_state))
      |> Kernel.++(render_caster_lines(caster))
      |> Kernel.++(render_recent_hits_lines(hits))
      |> Kernel.++(render_dialogue_lines(dialogue))
      |> Kernel.++(render_people_lines(people, pos))
      |> Kernel.++(render_balances_lines(balances))

    "# Right now\n" <> Enum.join(lines, "\n")
  end

  # 从既有事实流纯派生连续清醒时长（零新状态）：在傍晚/夜间或清醒已满 12 游戏小时时呈现，
  # 让无排班角色自然感知夜色与疲惫并自行决定是否安排 sleep_until。
  defp render_rest_status_line(%Store{facts: facts}, %{minute: min} = now) do
    now_min = Store.to_game_minute(now)

    last_woke =
      facts
      |> Enum.reverse()
      |> Enum.find(&(&1.kind == :woke_up))

    since_min =
      cond do
        last_woke != nil ->
          Store.to_game_minute(last_woke.at)

        facts != [] ->
          Store.to_game_minute(hd(facts).at)

        true ->
          nil
      end

    awake_min = if is_integer(since_min), do: max(0, now_min - since_min), else: nil
    evening_or_night? = min >= 20 * 60 or min < 5 * 60

    cond do
      is_integer(awake_min) and (awake_min >= 12 * 60 or (evening_or_night? and awake_min >= 60)) ->
        h = div(awake_min, 60)
        m = rem(awake_min, 60)
        suffix = if last_woke == nil, do: " (no sleep recorded yet)", else: " since last sleep"
        "- Rest / circadian: awake ~#{h}h #{m}m#{suffix}"

      evening_or_night? ->
        "- Rest / circadian: night hours — consider resting via sleep_until when current work wraps up"

      true ->
        nil
    end
  end

  defp render_rest_status_line(_, _), do: nil

  defp render_body_state_lines(nil), do: []

  defp render_body_state_lines(bs) when is_map(bs) do
    status = get_field(bs, :status, :unknown)
    life = get_field(bs, :life)
    rec = get_field(bs, :recoverable)
    core_k = get_field(bs, :core_k)
    skin_k = get_field(bs, :skin_k)
    protein = get_field(bs, :protein_g)
    injuries = get_field(bs, :injuries, []) || []

    vitals =
      ["status=#{status}"]
      |> maybe_add(is_number(life), "life=#{format_num(life)}/#{format_num(rec)}")
      |> maybe_add(is_number(core_k), "core=#{kelvin_to_c(core_k)}°C")
      |> maybe_add(is_number(skin_k), "skin=#{kelvin_to_c(skin_k)}°C")
      |> maybe_add(is_number(protein), "protein=#{format_num(protein)}g")

    injury_line =
      if injuries == [] do
        []
      else
        desc =
          Enum.map_join(injuries, "; ", fn inj ->
            kind = get_field(inj, :kind) || get_field(inj, :name) || inspect(inj)
            sev = get_field(inj, :severity) || get_field(inj, :level)
            part = get_field(inj, :part)

            [
              to_string(kind),
              if(part != nil, do: "part=#{part}"),
              if(sev != nil, do: "severity=#{format_num(sev)}")
            ]
            |> Enum.reject(&is_nil/1)
            |> Enum.join(" ")
          end)

        ["- Active injuries / conditions: #{desc}"]
      end

    ["- Body: " <> Enum.join(vitals, ", ")] ++ injury_line
  end

  defp render_caster_lines(nil), do: []

  defp render_caster_lines(caster) when is_map(caster) do
    energy = get_field(caster, :energy_j)
    cap = get_field(caster, :capacity_j)
    coh = get_field(caster, :coherence)

    parts =
      []
      |> maybe_add(is_number(energy), "energy_j=#{format_num(energy)}")
      |> maybe_add(is_number(cap), "capacity_j=#{format_num(cap)}")
      |> maybe_add(is_number(coh), "coherence=#{format_num(coh)}")

    if parts == [], do: [], else: ["- Caster: " <> Enum.join(parts, ", ")]
  end

  defp render_recent_hits_lines([]), do: []

  defp render_recent_hits_lines(hits) when is_list(hits) do
    desc =
      Enum.map_join(hits, "; ", fn h ->
        src = get_field(h, :source_id, "?")
        part = get_field(h, :part, "?")
        dmg = get_field(h, :damage)
        dmg_str = if is_number(dmg), do: " damage=#{format_num(dmg)}", else: ""
        "from source_id=#{src} on part=#{part}#{dmg_str}"
      end)

    ["- Recent hits: #{desc}"]
  end

  defp render_dialogue_lines([]), do: []

  defp render_dialogue_lines(msgs) when is_list(msgs) do
    lines =
      msgs
      |> Enum.take(-8)
      |> Enum.map(fn m ->
        sname = get_field(m, :speaker_name) || "actor #{get_field(m, :speaker_id, "?")}"
        sid = get_field(m, :speaker_id, "?")
        conv = get_field(m, :conversation_id, 0)
        turn = get_field(m, :turn)
        turn_str = if is_integer(turn), do: ", turn=#{turn}", else: ""
        channel = get_field(m, :channel)
        chan_str = if channel in [:party, "party"], do: "[party] ", else: ""
        text = get_field(m, :text, "")

        "  * #{chan_str}#{sname} (speaker_id=#{sid}, conversation_id=#{conv}#{turn_str}): \"#{text}\""
      end)

    ["- Recent dialogue / heard:"] ++ lines
  end

  defp render_people_lines([], _self_pos), do: []

  defp render_people_lines(people, self_pos) do
    lines =
      Enum.map(people, fn p ->
        dist = distance_3d(p.position, normalize_pos(self_pos))
        dist_str = if is_number(dist), do: ", #{Float.round(dist * 1.0, 1)}m", else: ""
        name = if p.name in [nil, ""], do: "actor #{p.entity_id}", else: p.name

        "  * #{name} (kind=#{p.kind}, entity_id=#{p.entity_id}, entity_epoch=#{p.entity_epoch}, relation=#{p.relation}#{dist_str})"
      end)

    ["- People nearby:"] ++ lines
  end

  defp render_party_lines(nil), do: []

  defp render_party_lines(party) when is_map(party) do
    name = get_field(party, :name, "party")
    pid = get_field(party, :id)
    members = get_field(party, :members, []) || []

    member_desc =
      Enum.map_join(members, ", ", fn m ->
        cid = get_field(m, :cid, "?")
        mname = get_field(m, :name) || "actor #{cid}"
        role = get_field(m, :role)
        tag = if role in [:leader, "leader"], do: " [leader]", else: ""
        "#{mname}##{cid}#{tag}"
      end)

    id_str = if pid != nil, do: "id=#{pid}; ", else: ""

    [
      "- Party: #{name} (#{id_str}members: #{member_desc}; use party_say to talk across any distance)"
    ]
  end

  defp render_party_lines(_), do: []

  defp render_balances_lines([]), do: ["- Balances: (empty)"]

  # 创世丰裕供给（>12 种非零材料且存在 >=1000 整格余额）时折叠丰裕项，避免 80+ 材料撑大每次 Prompt；
  # 普通角色（<=12 种）或低余量材料保持逐项精确展开，100% 兼容既有渲染契约。
  defp render_balances_lines(balances) when length(balances) > 12 do
    {abundant, normal} = Enum.split_with(balances, &abundant_balance?/1)

    if abundant == [] do
      render_balances_verbatim(balances)
    else
      sample_ids =
        abundant
        |> Enum.take(6)
        |> Enum.map_join(", ", fn {mat, _, _} -> "mat##{mat}" end)

      more = if length(abundant) > 6, do: ", ...", else: ""

      summary =
        "abundant genesis supply (>=1000 full blocks each, no gathering needed) for #{length(abundant)} materials (#{sample_ids}#{more})"

      case normal do
        [] ->
          ["- Balances: #{summary}"]

        rest ->
          rest_desc = format_balances_verbatim(rest)
          ["- Balances: #{summary}; other: #{rest_desc}"]
      end
    end
  end

  defp render_balances_lines(balances), do: render_balances_verbatim(balances)

  defp abundant_balance?({_mat, bal, cost}) when is_integer(bal) do
    unit = if is_integer(cost) and cost > 0, do: cost, else: 16_777_216
    bal >= unit * 1_000
  end

  defp abundant_balance?(_), do: false

  defp render_balances_verbatim(balances),
    do: ["- Balances: #{format_balances_verbatim(balances)}"]

  defp format_balances_verbatim(balances) do
    Enum.map_join(balances, ", ", fn {mat, bal, cost} ->
      if is_integer(cost) and cost > 0,
        do: "mat##{mat}=#{bal} (cost #{cost})",
        else: "mat##{mat}=#{bal}"
    end)
  end

  defp render_known_place(%Store{boot: %{known: known}}) when is_binary(known) and known != "" do
    "# What I know about this place\n" <> known
  end

  defp render_known_place(_), do: "# What I know about this place\n(nothing noted yet)"

  defp render_regions(store) do
    regions = store |> Store.named_regions() |> Map.values() |> Enum.sort_by(& &1.name)

    body =
      case regions do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn r ->
            note = if r.note != "", do: " — #{r.note}", else: ""
            "- #{r.name}: (#{Enum.join(r.min, ",")})-(#{Enum.join(r.max, ",")})#{note}"
          end)
      end

    "# Regions I know\n" <> body
  end

  defp render_sources(store) do
    sources = store |> Store.named_sources() |> Map.values() |> Enum.sort_by(& &1.name)

    body =
      case sources do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn s ->
            note = if Map.get(s, :note, "") != "", do: " — #{s.note}", else: ""
            "- #{s.name}: material=#{s.material} box=#{inspect(s.box)}#{note}"
          end)
      end

    "# Sources I noted\n" <> body
  end

  defp render_designs(store, opts) do
    boot_designs =
      case store.boot do
        %{designs: list} when is_list(list) -> list
        _ -> []
      end

    extra = Keyword.get(opts, :prefabs, []) || []
    all = boot_designs ++ extra

    body =
      case all do
        [] ->
          "(none)"

        list ->
          list
          |> Enum.uniq_by(&design_id/1)
          |> Enum.map_join("\n", fn d ->
            id = design_id(d)
            name = design_name(d)
            if name != "", do: "- #{name}: #{id}", else: "- #{id}"
          end)
      end

    "# Designs I know\n" <> body
  end

  defp render_recalled(nil), do: nil
  defp render_recalled([]), do: nil

  defp render_recalled(recalled) when is_list(recalled) do
    lines =
      Enum.map(recalled, fn
        item when is_binary(item) -> "- #{item}"
        %{text: text} -> "- #{text}"
        %{"text" => text} -> "- #{text}"
        other -> "- #{inspect(other)}"
      end)

    "# What I remember (recalled)\n" <> Enum.join(lines, "\n")
  end

  defp render_recalled(text) when is_binary(text) and text != "" do
    "# What I remember (recalled)\n" <> text
  end

  defp render_recalled(_), do: nil

  defp render_recent_facts(facts, limit \\ @max_facts) do
    bounded = Enum.take(facts, -limit)

    body =
      case bounded do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn f ->
            "- [##{f.id} #{format_time(f.at)} #{f.kind}] #{f.text}"
          end)
      end

    "# What happened recently\n" <> body
  end

  defp render_understanding(""), do: "# What I have come to understand\n(nothing written yet)"
  defp render_understanding(text), do: "# What I have come to understand\n" <> text

  defp render_journal(diary) do
    bounded = Enum.take(diary, -@max_diary)

    body =
      case bounded do
        [] ->
          "(empty)"

        list ->
          Enum.map_join(list, "\n", fn entry ->
            "- [#{format_time(entry.at)}] #{entry.text}"
          end)
      end

    "# My journal\n" <> body
  end

  defp render_understanding_and_diary(store) do
    u = render_understanding(store.understanding)
    j = render_journal(Enum.take(store.diary, -8))
    u <> "\n\n" <> j
  end

  defp render_today_schedule(store, qv, now) do
    today_items =
      store.tree
      |> Map.values()
      |> Enum.filter(fn n ->
        n.kind == :schedule and n.window != nil and n.window.day == now.day and
          Store.closed_by(store, n.id) == nil
      end)
      |> Enum.sort_by(fn n -> {n.window.from, n.window.to, n.order} end)

    body =
      case today_items do
        [] ->
          "(nothing scheduled for today)"

        list ->
          Enum.map_join(list, "\n", fn n ->
            st = Map.get(qv.statuses, n.id)
            state_str = if st, do: Atom.to_string(st.state), else: "closed"
            tier = Store.tier_of(store, n.id)
            tier_str = if tier, do: "T#{tier}", else: "unrated"

            "- #{n.id} [#{format_hhmm(n.window.from)}-#{format_hhmm(n.window.to)}] (#{state_str}, #{tier_str}) #{n.what}"
          end)
      end

    "# My schedule for today\n" <> body
  end

  # F-H-3：终态节点在终态后 12 游戏小时内照旧显示并附终态时刻，超过 12 游戏小时后不再渲染进推送心智（底层 Store 数据照留）。
  defp render_plan_items(store, qv, norm_now) do
    now_abs = Store.to_game_minute(norm_now)

    open_nodes =
      store.tree
      |> Map.values()
      |> Enum.filter(fn n ->
        Store.closed_by(store, n.id) == nil and
          within_terminal_display_window?(Map.get(qv.statuses, n.id), now_abs)
      end)
      |> Enum.sort_by(& &1.order)

    body =
      case open_nodes do
        [] ->
          "(no open plan items)"

        list ->
          Enum.map_join(list, "\n", fn n ->
            st = Map.get(qv.statuses, n.id)
            state_str = format_node_state(st)
            tier = Store.tier_of(store, n.id)
            tier_str = if tier, do: "T#{tier}", else: "unrated"
            how_str = format_how(n)
            visible_bindings = visible_bound_entries(n.bindings)

            extras =
              []
              |> maybe_add(Map.get(n, :for) != nil, "for=#{Map.get(n, :for)}")
              |> maybe_add(n.parent != nil, "parent=#{n.parent}")
              |> maybe_add(how_str != nil, "how=#{how_str}")
              |> maybe_add(
                visible_bindings != [],
                "bindings={" <>
                  Enum.map_join(visible_bindings, ", ", fn {k, v} -> "#{k}: #{format_val(v)}" end) <>
                  "}"
              )
              |> maybe_add(n.after != [], "after=#{Enum.join(n.after, ",")}")
              |> maybe_add(
                Map.has_key?(store.last_run, n.id),
                format_last_run(Map.get(store.last_run, n.id))
              )

            extra_str = if extras == [], do: "", else: " | " <> Enum.join(extras, "; ")
            "- #{n.id} (#{n.kind}, #{state_str}, #{tier_str}): #{n.what}#{extra_str}"
          end)
      end

    "# Things I mean to do\n" <> body
  end

  defp within_terminal_display_window?(%{state: state, at: %{day: _, minute: _} = at}, now_abs)
       when state in @natural_terminal_states do
    now_abs - Store.to_game_minute(at) <= @terminal_display_window_minutes
  end

  defp within_terminal_display_window?(_st, _now_abs), do: true

  defp format_node_state(%{state: state, at: %{day: _, minute: _} = at})
       when state in @natural_terminal_states do
    "#{state} at #{format_time(at)}"
  end

  defp format_node_state(%{state: state}), do: Atom.to_string(state)
  defp format_node_state(_), do: "unknown"

  defp render_active_calls(store) do
    live_frames =
      store.frame_binding
      |> Map.values()
      |> Enum.filter(fn f ->
        Store.frame_state(store, f.id) not in [:completed, :failed, :interrupted, :voided]
      end)
      |> Enum.sort_by(& &1.id)

    body =
      case live_frames do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn f ->
            state = Store.frame_state(store, f.id)
            bound_entries = visible_bound_entries(f.bound)

            bound_str =
              if bound_entries == [],
                do: "",
                else:
                  " bound={" <>
                    Enum.map_join(bound_entries, ", ", fn {k, v} -> "#{k}: #{format_val(v)}" end) <>
                    "}"

            pending_str =
              case f.pending_slot do
                %{"slot" => s} -> " pending_slot=\"#{s}\""
                _ -> ""
              end

            "- #{f.id} for #{f.node} (#{f.way}, #{state})#{bound_str}#{pending_str}"
          end)
      end

    "# Calls I have started\n" <> body
  end

  defp render_ways(store, profile) do
    forbidden = Abilities.forbidden_binding_sems()

    active_exps =
      store.experiences
      |> Map.values()
      |> Enum.reject(& &1.retired)
      |> Enum.sort_by(& &1.name)

    body =
      case active_exps do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn exp ->
            slots =
              store
              |> Formats.way_slots(exp.name, profile)
              |> Enum.reject(& &1.synthetic?)

            slot_desc =
              Enum.map_join(slots, ", ", fn s ->
                base = "#{s.slot} (#{s.sem})"
                rt_note = if s.sem in forbidden, do: ", picked at run time", else: ""

                area_note =
                  if s.region_from != nil, do: " [area slot: \"#{s.region_from}\"]", else: ""

                base <> rt_note <> area_note
              end)

            stat_str = format_exp_stat(Map.get(store.experience_stats, {exp.name, exp.version}))

            "- #{exp.name} v#{exp.version} (#{exp.source}): #{exp.intent} | params: [#{slot_desc}]#{stat_str}"
          end)
      end

    "# Ways of doing things\n" <> body
  end

  defp render_atoms(profile) do
    specs = Abilities.atom_specs(profile)

    body =
      case specs do
        [] ->
          "(none)"

        list ->
          Enum.map_join(list, "\n", fn s ->
            "- #{s.name} [#{s.group}]: #{s.en_description}"
          end)
      end

    "# Basic actions the world provides\n" <> body
  end

  # ---------------------------------------------------------------- 内部：格式辅助

  # 过滤 %{"region" => nil} 内部哨兵值，不向模型暴露无意义的空区域占位。
  defp visible_bound_entries(map) when is_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> v == %{"region" => nil} end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp visible_bound_entries(_), do: []

  defp pending_listed(pending) do
    case Map.get(pending, "listed") do
      list when is_list(list) ->
        list

      _ ->
        case Map.get(pending, "options") do
          %{} = opts ->
            opts
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map(fn {k, v} -> %{"key" => k, "text" => format_val(v), "args" => v} end)

          _ ->
            []
        end
    end
  end

  defp normalize_people(observe) do
    raw = get_field(observe, :people) || get_field(observe, :entities) || []

    list =
      cond do
        is_list(raw) -> raw
        is_map(raw) -> Enum.map(raw, fn {id, e} -> Map.put_new(e, :entity_id, id) end)
        true -> []
      end

    list
    |> Enum.flat_map(fn p ->
      id = get_field(p, :entity_id)

      if is_integer(id) do
        [
          %{
            entity_id: id,
            entity_epoch: get_field(p, :entity_epoch, 0),
            name: get_field(p, :name),
            kind: get_field(p, :kind, :unknown),
            relation: get_field(p, :relation, :neutral),
            position: normalize_pos(get_field(p, :position))
          }
        ]
      else
        []
      end
    end)
    |> Enum.sort_by(& &1.entity_id)
  end

  defp normalize_nonzero_balances(observe) do
    raw = get_field(observe, :balances, [])

    cond do
      is_list(raw) ->
        raw
        |> Enum.flat_map(fn row ->
          id = get_field(row, :material)
          bal = get_field(row, :balance, 0)
          cost = get_field(row, :cost, 0)
          if is_integer(id) and is_number(bal) and bal > 0, do: [{id, bal, cost}], else: []
        end)
        |> Enum.sort_by(&elem(&1, 0))

      is_map(raw) ->
        raw
        |> Enum.flat_map(fn {id, bal} ->
          if is_number(bal) and bal > 0, do: [{id, bal, 0}], else: []
        end)
        |> Enum.sort_by(&elem(&1, 0))

      true ->
        []
    end
  end

  defp format_position_xzy({x, y, z}),
    do: "(#{format_num(x)}, #{format_num(z)}, #{format_num(y)})"

  defp format_position_xzy([x, y, z]),
    do: "(#{format_num(x)}, #{format_num(z)}, #{format_num(y)})"

  defp format_position_xzy(other), do: inspect(other)

  defp format_how(%{kind: :command, calls: calls}) when is_list(calls),
    do: "command(#{length(calls)} calls)"

  defp format_how(%{how: %{way: w}}), do: w
  defp format_how(%{how: %{sleep_until: t}}), do: "sleep_until(#{format_time(t)})"
  defp format_how(_), do: nil

  defp format_last_run(nil), do: ""

  defp format_last_run(%{status: st, reason: reason, at: at}) do
    r_str = if reason != nil, do: ":#{reason}", else: ""
    "last_run=#{st}#{r_str} at #{format_time(at)}"
  end

  defp format_exp_stat(nil), do: ""

  defp format_exp_stat(%{completed: c, failed: f, interrupted: i}) do
    " [runs: ok=#{c}, fail=#{f}, int=#{i}]"
  end

  defp format_time(%{day: d, minute: m}), do: "Day #{d} #{format_hhmm(m)}"
  defp format_time(other), do: inspect(other)

  defp format_time_with_period(%{day: d, minute: m}) when is_integer(m) do
    "Day #{d} #{format_hhmm(m)} (#{time_period(m)})"
  end

  defp format_time_with_period(other), do: format_time(other)

  defp time_period(m) when m >= 5 * 60 and m < 8 * 60, do: "early morning"
  defp time_period(m) when m >= 8 * 60 and m < 12 * 60, do: "morning"
  defp time_period(m) when m >= 12 * 60 and m < 14 * 60, do: "midday"
  defp time_period(m) when m >= 14 * 60 and m < 18 * 60, do: "afternoon"
  defp time_period(m) when m >= 18 * 60 and m < 21 * 60, do: "evening"
  defp time_period(_), do: "night"

  defp format_hhmm(min) when is_integer(min) do
    h = div(min, 60)
    m = rem(min, 60)
    :io_lib.format("~2..0B:~2..0B", [h, m]) |> IO.iodata_to_binary()
  end

  defp kelvin_to_c(k) when is_number(k), do: Float.round((k - @kelvin_offset) * 1.0, 1)

  defp format_num(nil), do: "?"
  defp format_num(n) when is_integer(n), do: Integer.to_string(n)

  defp format_num(n) when is_float(n) do
    :erlang.float_to_binary(Float.round(n, 2), [:compact, decimals: 2])
  end

  defp format_num(other), do: inspect(other)

  defp format_val(v) when is_binary(v), do: v
  defp format_val(v), do: inspect(v)

  defp design_id(id) when is_binary(id), do: id
  defp design_id(m) when is_map(m), do: get_field(m, :definition_id) || get_field(m, :id, "?")
  defp design_id(other), do: inspect(other)

  defp design_name(m) when is_map(m), do: to_string(get_field(m, :name, "") || "")
  defp design_name(_), do: ""

  defp normalize_pos({x, y, z}) when is_number(x) and is_number(y) and is_number(z), do: {x, y, z}
  defp normalize_pos([x, y, z]) when is_number(x) and is_number(y) and is_number(z), do: {x, y, z}
  defp normalize_pos(_), do: nil

  defp distance_3d({x, y, z}, {px, py, pz}),
    do: :math.sqrt((x - px) * (x - px) + (y - py) * (y - py) + (z - pz) * (z - pz))

  defp distance_3d(_, _), do: nil

  defp get_field(map, key, default \\ nil)

  defp get_field(map, key, default) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp get_field(_, _key, default), do: default

  defp maybe_add(list, true, item), do: list ++ [item]
  defp maybe_add(list, false, _item), do: list
end
