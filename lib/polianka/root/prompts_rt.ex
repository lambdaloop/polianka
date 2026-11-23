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
  alias Polianka.Root.{Access, Ledger, PromptCompose, PromptKinds, Text}

  def child(st, sid), do: Enum.find(st["children"] || [], &(&1["id"] == sid))
  def node_name(st, sid), do: (child(st, sid) || %{})["name"] || sid

  def node_info(st, sid) do
    root = st["root_sid"]
    if sid == root do
      %{id: sid, ancestors: [], is_root: true, mode: nil}
    else
      anc =
        Stream.unfold({child(st, sid), 0}, fn
          {nil, _} -> nil
          {_, 20} -> nil
          {c, i} -> p = c["parent"] || root; {p, {child(st, p), i + 1}}
        end)
        |> Enum.to_list()

      %{id: sid, ancestors: anc, is_root: false, mode: (child(st, sid) || %{})["mode"]}
    end
  end

  def fold(st), do: st["ledger"] || Ledger.fold_lines(st["ledger_lines"] || [])

  def card_for(st, sid) do
    t = st["topic"]
    label = if sid == st["root_sid"], do: "topic #{t["name"]}", else: "session #{node_name(st, sid)} of topic #{t["name"]}"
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

  def presence_section(st, sid) do
    p = st["presence"] || %{}
    forced = p["forced"]
    now = st["now"]

    f =
      if is_map(forced) and (forced["until"] in [nil, ""] or (Text.parse_iso_ms(forced["until"]) || 0) > now),
        do: forced, else: nil

    until =
      if f && f["until"] not in [nil, ""],
        do: f["until"] |> Text.parse_iso_ms() |> local_hhmm(st["utc_offset_min"]),
        else: "further notice"

    ping = st["presence_ping_at"]
    present = !!p["present"] or (is_integer(ping) and is_integer(now) and now - ping < 300_000)
    text =
      cond do
        f && f["state"] == "away" -> ~s|Lili is AWAY until #{until} by her choice ("don't ask me").|
        f && f["state"] == "present" -> "Lili asked to be consulted until #{until}: ask about meaningful decisions instead of assuming."
        present -> "Lili is PRESENT: answers come quickly; keep turns short."
        true -> "Lili is AWAY: expect answers in hours."
      end

    text = text <> " Autonomy #{String.upcase(to_string((st["autonomy"] || %{})[sid] || "assume"))}."
    c = if sid != st["root_sid"], do: child(st, sid)
    if c && c["mode"] == "studio" && not present, do: text <> " Studio: finish and post the current version, then stop.", else: text
  end

  @doc "The per-turn sections (TS recomposes the manager's prompt every turn): ledger card with obligations, and presence."
  def dynamic_for(st, sid),
    do: "<polianka_ledger_card>\n" <> with_obligations(st, sid, with_actions(st, sid, card_for(st, sid).text)) <>
          "\n</polianka_ledger_card>\n\n<polianka_presence>\n" <> presence_section(st, sid) <> "\n</polianka_presence>"

  @doc "Compose one session's sections. Raises PromptError. opts: :read_task (fn abs_path -> text | nil), :over (%{mode, role})."
  def compose_for(st, lib, sid, opts \\ []) do
    over = opts[:over] || %{}
    root? = sid == st["root_sid"]
    s = if root?, do: nil, else: child(st, sid)
    mode = if root?, do: nil, else: PromptKinds.normalize_mode!(over[:mode] || (s && s["mode"]) || "research")

    role =
      cond do
        root? -> "manager"
        over[:role] -> over[:role]
        s && s["role"] -> PromptKinds.role_after_switch(s["role"], mode, false)
        true -> PromptKinds.default_child_role!(mode)
      end

    repo = st["repo"]
    read_task = opts[:read_task] || fn p -> Map.get(st["tasks"] || %{}, Path.relative_to(p, repo)) end
    task = if s && s["scratch_dir"], do: read_task.(Path.join([repo, s["scratch_dir"], "task.md"]))
    t = st["topic"]
    settings = t["settings"] || %{}

    parent_name =
      if s && s["parent"] && s["parent"] != st["root_sid"],
        do: node_name(st, s["parent"]),
        else: t["name"]

    access =
      if s,
        do: Access.effective_prompt_line(s["effective"], Access.access_line(s["access"] || Access.template_for(mode, role))),
        else: nil

    paths =
      %{repo: repo}
      |> then(&if(s && s["scratch_dir"], do: Map.put(&1, :session_dir, Path.join(repo, s["scratch_dir"])), else: &1))
      |> then(&if(s && s["cwd"] not in [nil, ""], do: Map.put(&1, :cwd, s["cwd"]), else: &1))

    pf = settings["plan_fyi"]

    PromptCompose.compose!(lib, %{
      mode: mode, role: role, is_root: root?, depth: if(root?, do: 0, else: to_num((s && s["depth"]) || 1)),
      max_depth: to_num(settings["max_depth"] || 3),
      topic: %{name: t["name"], title: t["title"], dir: st["dir_key"]},
      session: %{name: if(root?, do: t["name"], else: (s && s["name"]) || sid), parent_name: parent_name},
      model: if(root?, do: st["root_model"], else: (s && s["model"]) || "?"),
      thinking: if(root?, do: st["root_thinking"], else: (s && s["thinking"]) || "off"),
      paths: paths, commit_policy: settings["commit_policy"],
      plan_fyi: pf && %{jobs: pf["jobs"], lines: pf["lines"], hours: pf["hours"], spawns: pf["spawns"]},
      explore: root? and !!st["explore"], access: access,
      models: if(root?, do: st["models_line"], else: nil),
      sections: %{
        polianka_ledger_card: with_obligations(st, sid, with_actions(st, sid, card_for(st, sid).text)),
        polianka_task: task,
        polianka_presence: presence_section(st, sid)
      },
      ext_version: st["ext_version"] || "0.1.0",
      run: run_of(st, sid, s),
      now: st["now"]
    })
  end

  defp run_of(st, sid, s) do
    case Enum.find(st["tv"] || [], &(&1["initializer"] == sid or &1["reviewer"] == sid)) do
      %{"name" => n} -> %{name: n}
      _ ->
        case Regex.run(~r/^tv[ir]-(.+)$/, to_string((s || %{})["name"] || "")) do
          [_, n] -> %{name: n}
          _ -> nil
        end
    end
  end

  defp to_num(n) when is_number(n), do: n
  defp to_num(n) when is_binary(n), do: (case Float.parse(n) do {f, ""} -> if f == trunc(f), do: trunc(f), else: f; _ -> n end)
  defp to_num(n), do: n
end
