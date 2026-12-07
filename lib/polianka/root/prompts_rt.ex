defmodule Polianka.Root.PromptsRt do
  @moduledoc """
  Per-session prompt composition (port of runtime/promptsrt.ts composeFor/presenceSection/withActions and
  root.ts nodeInfo/cardFor). Pure over a root state snapshot.

  State (string keys, as in test/root/fixtures/input_compose.json): "now" (ms), "repo", "root_sid", "dir_key",
  "root_model", "root_thinking", "ext_version", "explore", "models_line", "topic" %{name,title,settings},
  "children" [child session map], "tasks" %{relpath => text} (or pass `:read_task` opt), "presence"
  %{forced, present}, "autonomy" %{sid => level}, "actions" %{sid => section}, "tv" [%{name,initializer,reviewer}],
  "ledger" (a `Ledger.fold_lines/1` fold) or "ledger_lines".

  Times print in UTC (the TS prints the host's local HH:MM).
  """
  alias Polianka.Root.{Access, Ledger, PromptCompose, PromptKinds, PromptRules}
  alias Polianka.Settings

  def child(st, sid), do: Enum.find(st["children"] || [], &(&1["id"] == sid))
  def node_name(st, sid), do: (child(st, sid) || %{})["name"] || sid

  def node_info(st, sid) do
    root = st["root_sid"]

    if sid == root do
      %{id: sid, ancestors: [], is_root: true, mode: nil}
    else
      anc =
        Stream.unfold({child(st, sid), 0}, fn
          {nil, _} ->
            nil

          {_, 20} ->
            nil

          {c, i} ->
            p = c["parent"] || root
            {p, {child(st, p), i + 1}}
        end)
        |> Enum.to_list()

      row = child(st, sid) || %{}
      settings = Settings.of_row(row)
      %{id: sid, ancestors: anc, is_root: false, mode: Settings.family(settings), settings: settings}
    end
  end

  def fold(st), do: st["ledger"] || Ledger.fold_lines(st["ledger_lines"] || [])

  def card_for(st, sid) do
    t = st["topic"]

    label =
      if sid == st["root_sid"], do: "topic #{t["name"]}", else: "session #{node_name(st, sid)} of topic #{t["name"]}"

    budget = get_in(t, ["settings", "ledger", "task_card_budget"]) || 1500
    Ledger.card(fold(st), node_info(st, sid), label, to_num(budget), st["now"])
  end

  @doc "The task card's ledger slice for `sid` (TS children.ts spawn: ledger.slice(ni, task, [], null, 1000))."
  def slice_for(st, sid, task), do: Ledger.slice(fold(st), node_info(st, sid), to_string(task || ""), [], nil, 1000)

  def with_actions(st, sid, card) do
    case (st["actions"] || %{})[sid] do
      a when a in [nil, ""] -> card
      a -> card <> "\n\n" <> a
    end
  end

  @doc "The manager's card gets who-waits-on-whom (TS root.ts lines(null)) when the view carries `obligation_lines`."
  def with_obligations(st, sid, card) do
    root = st["root_sid"]

    case st["obligation_lines"] do
      [_ | _] = ls when sid == root -> card <> "\n\n" <> Enum.join(ls, "\n")
      _ -> card
    end
  end

  @doc "HH:MM of `ms` in local time (TS formats with the host's timezone). `offset_min` overrides the host zone (tests, a topic's configured zone)."
  def local_hhmm(ms, offset_min \\ nil)

  def local_hhmm(ms, off) when is_number(off),
    do: (ms + round(off * 60_000)) |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%H:%M")

  def local_hhmm(ms, _) do
    utc = ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_naive() |> NaiveDateTime.to_erl()
    {{_, _, _}, {h, m, _}} = :calendar.universal_time_to_local_time(utc)
    :io_lib.format("~2..0B:~2..0B", [h, m]) |> IO.iodata_to_binary()
  end

  # R13: no present/away modes and no autonomy levels; the section only states the ask timeout.
  # c12 K6: with ask_answer records live the timeout is each ask's deadline and the fallback a recorded assumption.
  def presence_section(st, _sid, modes \\ nil) do
    if PromptRules.new?(modes || st["record_modes"], ["ask_answer"]),
      do:
        "Every ask waits until its deadline for Lili's answer. After that, a reversible ask goes ahead with your " <>
          "recommendation as a recorded assumption (you get a message; she can still change it, and then you redo what " <>
          "depended on it). Irreversible actions keep waiting.",
      else:
        "Every ask waits up to 10 min for Lili's answer. After that, a reversible ask goes ahead with your recommendation " <>
          "(you get a message; she can still change it, and then you redo what depended on it). Irreversible actions keep waiting."
  end

  @doc "The per-turn sections (TS recomposes the manager's prompt every turn): ledger card with obligations, and presence."
  def dynamic_for(st, sid),
    do:
      "<polianka_ledger_card>\n" <>
        with_obligations(st, sid, with_actions(st, sid, card_for(st, sid).text)) <>
        "\n</polianka_ledger_card>\n\n<polianka_presence>\n" <> presence_section(st, sid) <> "\n</polianka_presence>"

  @doc "Compose one session's sections. Raises PromptError. opts: :read_task (fn abs_path -> text | nil), :over (%{mode, role})."
  def compose_for(st, lib, sid, opts \\ []) do
    over = opts[:over] || %{}
    root? = sid == st["root_sid"]
    s = if root?, do: nil, else: child(st, sid)
    mode = if root?, do: nil, else: Settings.family(settings_for(s, over))

    role =
      cond do
        root? -> "manager"
        over[:role] -> over[:role]
        s && s["role"] -> PromptKinds.role_after_switch(s["role"], mode, false)
        true -> PromptKinds.default_child_role!(mode)
      end

    PromptCompose.compose!(lib, compose_input(st, sid, s, {root?, mode, role}, opts))
  end

  @doc "Rendered prompt blocks `ids` for session `sid` (see `PromptCompose.blocks_text!/3`)."
  def blocks_for(st, lib, sid, ids) do
    s = child(st, sid)
    mode = Settings.family(settings_for(s, %{}))

    role =
      (s && s["role"] && PromptKinds.role_after_switch(s["role"], mode, false)) || PromptKinds.default_child_role!(mode)

    PromptCompose.blocks_text!(lib, compose_input(st, sid, s, {false, mode, role}, []), ids)
  end

  # the session's three settings: a preview's preset when `over[:mode]` names one, else the row's
  defp settings_for(s, over) do
    cond do
      over[:mode] -> Settings.preset(PromptKinds.normalize_mode!(over[:mode]))
      s -> Settings.of_row(s)
      true -> Settings.preset("research")
    end
  end

  defp settings_of(nil, _opts), do: nil
  defp settings_of(s, opts), do: settings_for(s, opts[:over] || %{})

  defp compose_input(st, sid, s, {root?, mode, role}, opts) do
    repo = st["repo"]
    read_task = opts[:read_task] || fn p -> Map.get(st["tasks"] || %{}, Path.relative_to(p, repo)) end
    task = if s && s["scratch_dir"], do: read_task.(Path.join([repo, s["scratch_dir"], "task.md"]))

    %{
      mode: mode,
      role: role,
      settings: settings_of(s, opts),
      is_root: root?,
      paths: session_paths(repo, s),
      explore: root? and !!st["explore"],
      access: session_access(s, mode, role),
      sections: %{
        polianka_ledger_card: with_obligations(st, sid, with_actions(st, sid, card_for(st, sid).text)),
        polianka_task: task,
        polianka_presence: presence_section(st, sid, opts[:record_modes])
      },
      ext_version: st["ext_version"] || "0.1.0",
      run: run_of(st, sid, s),
      now: st["now"],
      # c12: records switch modes of the topic (kind => mode), picking each rule fragment's text
      record_modes: opts[:record_modes] || st["record_modes"]
    }
    |> Map.merge(model_fields(st, s, root?))
    |> Map.merge(topic_fields(st, sid, s, root?))
  end

  defp topic_fields(st, sid, s, root?) do
    t = st["topic"]
    settings = t["settings"] || %{}

    %{
      depth: if(root?, do: 0, else: to_num((s && s["depth"]) || 1)),
      max_depth: to_num(settings["max_depth"] || 3),
      topic: %{name: t["name"], title: t["title"], dir: st["dir_key"]},
      session: %{name: if(root?, do: t["name"], else: (s && s["name"]) || sid), parent_name: parent_name(st, s, t)},
      commit_policy: settings["commit_policy"],
      plan_fyi: plan_fyi(settings["plan_fyi"])
    }
  end

  defp model_fields(st, _s, true),
    do: %{model: st["root_model"], thinking: st["root_thinking"], models: st["models_line"]}

  defp model_fields(_st, s, false),
    do: %{model: (s && s["model"]) || "?", thinking: (s && s["thinking"]) || "off", models: nil}

  defp plan_fyi(nil), do: nil
  defp plan_fyi(pf), do: %{jobs: pf["jobs"], lines: pf["lines"], hours: pf["hours"], spawns: pf["spawns"]}

  defp session_access(nil, _mode, _role), do: nil

  defp session_access(s, mode, role) do
    Access.effective_prompt_line(
      s["effective"],
      Access.access_line(s["access"] || Access.template_for(mode, role))
    )
  end

  defp parent_name(st, s, t) do
    if s && s["parent"] && s["parent"] != st["root_sid"],
      do: node_name(st, s["parent"]),
      else: t["name"]
  end

  defp session_paths(repo, s) do
    %{repo: repo}
    |> then(&if(s && s["scratch_dir"], do: Map.put(&1, :session_dir, Path.join(repo, s["scratch_dir"])), else: &1))
    |> then(&if(s && s["cwd"] not in [nil, ""], do: Map.put(&1, :cwd, s["cwd"]), else: &1))
  end

  defp run_of(st, sid, s) do
    case Enum.find(st["tv"] || [], &(&1["initializer"] == sid or &1["reviewer"] == sid)) do
      %{"name" => n} ->
        %{name: n}

      _ ->
        case Regex.run(~r/^tv[ir]-(.+)$/, to_string((s || %{})["name"] || "")) do
          [_, n] -> %{name: n}
          _ -> nil
        end
    end
  end

  defp to_num(n) when is_number(n), do: n

  defp to_num(n) when is_binary(n),
    do:
      (case Float.parse(n) do
         {f, ""} -> if f == trunc(f), do: trunc(f), else: f
         _ -> n
       end)

  defp to_num(n), do: n
end
