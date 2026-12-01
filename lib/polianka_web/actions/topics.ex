defmodule PoliankaWeb.Actions.Topics do
  @moduledoc """
  Topic-level write ops: pause, hold, autonomy, delegation, settings, spawn.
  """
  alias PoliankaWeb.Actions.{Cmd, Review}
  alias PoliankaWeb.Read

  @topic_settings ~w(llm_ranking auto_approve_starts auto_relaunch specs_to_manager approval_mode)
  @modes ~w(research ops build studio)
  @stop ~w(the a an and or to of for in on at with from by is are be please can you could should it this that my our all into then check)

  # ------------------------------------------------------------------ audit #3 write ops (TS web/routes.py)
  # Root commands unless noted. Errors mirror the TS JSON errors: invalid_args → {:bad_arg, detail},
  # refused → {:refused, detail}, confirm_needed → {:confirm_needed, detail, widens},
  # grant_scope_too_broad → {:grant_scope_too_broad, detail}, tracked_code_not_grantable, 404 → :not_found.

  @doc "Pause a session (TS /api/nodes/{nid}/pause): `pause {node}` to the session."
  @spec pause(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def pause(nid, opts \\ []), do: Cmd.node_cmd(nid, "pause", %{"node" => nid}, opts)

  @doc "Drop the session's queued messages (TS /clear_queue): rpc clear_queue."
  @spec clear_queue(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def clear_queue(nid, opts \\ []), do: Cmd.node_cmd(nid, "rpc", %{"rpc" => %{"type" => "clear_queue"}}, opts)

  @doc "Send now (TS /send_now, routes.py:969): end the running step and run the queued messages. Not a Stop."
  @spec send_now(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def send_now(nid, opts \\ []),
    do: Cmd.node_cmd(nid, "rpc", %{"rpc" => %{"type" => "abort", "send_now" => true}}, opts)

  @doc "Compact the session's context (TS /compact): rpc compact."
  @spec compact(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def compact(nid, opts \\ []), do: Cmd.node_cmd(nid, "rpc", %{"rpc" => %{"type" => "compact"}}, opts)

  @doc "Handoff (TS /api/nodes/{sid}/handoff): `when` now | after_task | never."
  @spec handoff(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def handoff(nid, w, opts \\ []) do
    if w in ~w(now after_task never),
      do: Cmd.node_cmd(nid, "handoff", %{"node" => nid, "when" => w}, opts),
      else: {:error, {:bad_arg, "when must be now|after_task|never"}}
  end

  @doc "Autonomy level of a session (TS /api/nodes/{nid}/autonomy): \"hold\" | \"ask\" | \"assume\" | nil (inherit)."
  @spec set_autonomy(String.t(), String.t() | nil, keyword) :: PoliankaWeb.Actions.cmd_result()
  def set_autonomy(nid, level, opts \\ []) do
    with {:ok, lv} <- level(level), do: Cmd.node_cmd(nid, "set_autonomy", %{"node" => nid, "level" => lv}, opts)
  end

  @doc "Autonomy level of a whole topic (TS /api/topics/{tid}/autonomy): `set_autonomy {node: nil, level}`."
  @spec set_topic_autonomy(String.t(), String.t() | nil, keyword) :: PoliankaWeb.Actions.cmd_result()
  def set_topic_autonomy(tid, level, opts \\ []) do
    with {:ok, lv} <- level(level), do: Cmd.topic_cmd(tid, "set_autonomy", %{"node" => nil, "level" => lv}, opts)
  end

  @doc "Hold: autonomy \"hold\" for a session (`s_…`) or a topic (`t_…`)."
  @spec hold(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def hold("t_" <> _ = tid, opts), do: set_topic_autonomy(tid, "hold", opts)
  def hold(nid, opts), do: set_autonomy(nid, "hold", opts)
  def hold(id), do: hold(id, [])

  defp level(v) when v in [nil, "", "null", "None"], do: {:ok, nil}
  defp level(v) when v in ~w(hold ask assume), do: {:ok, v}
  defp level(_), do: {:error, {:bad_arg, "level must be hold|ask|assume"}}

  @doc "Pause (or `resume: true` resume) every session of a topic (TS /pause_all): `pause_all {resume}`."
  @spec pause_all(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def pause_all(tid, opts \\ []), do: Cmd.topic_cmd(tid, "pause_all", %{"resume" => opts[:resume] == true}, opts)

  @doc """
  ■ Stop all (TS /stop_all): rpc abort to every working/claimed session of the topic, manager first. Returns
  `{:ok, [command_id]}` (`[]` when nothing is working). `idem_key:` becomes `"<idem_key>:<nid>"` per session.
  """
  @spec stop_all(String.t(), keyword) :: {:ok, [String.t()]} | {:error, term}
  def stop_all(tid, opts \\ []) do
    with {:ok, rows} <- Read.table(tid, "sessions", opts) do
      rows
      |> Enum.filter(&(&1["topic"] in [tid, nil] and &1["status"] in ~w(working claimed)))
      |> Enum.sort_by(&{if(&1["is_root"] in [true, 1], do: 0, else: 1), &1["depth"] || 0, &1["id"]})
      |> Enum.map(&abort_session(tid, &1, opts))
      |> stop_result()
    end
  end

  # One session failing to take the abort must not leave the others running: every
  # working session gets its abort, and the error is only returned when none went out.
  defp abort_session(tid, s, opts) do
    o = if opts[:idem_key], do: Keyword.put(opts, :idem_key, "#{opts[:idem_key]}:#{s["id"]}"), else: opts
    Cmd.cmd(tid, s["id"], "rpc", %{"rpc" => %{"type" => "abort"}}, o)
  end

  @doc false
  def stop_result(results) do
    case {for({:ok, id} <- results, do: id), Enum.find(results, &(not match?({:ok, _}, &1)))} do
      {[], err} when err != nil -> err
      {ids, _} -> {:ok, ids}
    end
  end

  @doc "Archive a topic from the web (same op as the TUI's /api/topics/{tid}/archive): live sessions are paused first."
  @spec archive_topic(String.t(), keyword) :: {:ok, map} | {:error, term}
  def archive_topic(tid, _opts \\ []) do
    case PoliankaWeb.ExtHttp.Ops.archive_topic(tid, true, "human", "web") do
      {:ok, m} -> {:ok, m}
      {:error, _code, %{} = m} -> {:error, m["detail"] || m["error"] || "archive failed"}
    end
  end

  @doc "Relaunch now (TS /api/topics/{tid}/relaunch): `relaunch_root {}`, the root reloads when its turn ends."
  @spec relaunch_root(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def relaunch_root(tid, opts \\ []), do: Cmd.topic_cmd(tid, "relaunch_root", %{}, opts)

  @doc "Stale build: move every live session still on an old jcode build onto the current one once its run is idle. dry_run (default true) only lists the plan."
  @spec relaunch_stale(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def relaunch_stale(tid, opts \\ []),
    do: Cmd.topic_cmd(tid, "relaunch_stale", %{"dry_run" => Keyword.get(opts, :dry_run, true)}, opts)

  @doc "Close a topic on purpose: its live sessions stop when their turns end; reopening the manager resumes the children on the current jcode build."
  @spec close_topic(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def close_topic(tid, opts \\ []), do: Cmd.topic_cmd(tid, "close_topic", %{"topic" => tid}, opts)

  @doc "Topic switches (TS /llm_ranking, /auto_approve_starts, /auto_relaunch): `topic_settings {patch}`; the ext validates."
  @spec topic_settings(String.t(), map, keyword) :: PoliankaWeb.Actions.cmd_result()
  def topic_settings(tid, patch, opts \\ []) when is_map(patch) do
    patch = for {k, v} <- patch, k = to_string(k), k in @topic_settings, into: %{}, do: {k, switch_value(k, v)}

    if patch == %{},
      do: {:error, {:bad_arg, "patch: " <> Enum.join(@topic_settings, "|")}},
      else: Cmd.topic_cmd(tid, "topic_settings", %{"patch" => patch}, opts)
  end

  defp switch_value("approval_mode", v), do: to_string(v)
  defp switch_value(_key, v), do: truthy(v)

  defp truthy(v) when is_boolean(v), do: v
  defp truthy(v), do: String.downcase(to_string(v)) in ~w(true 1 on yes)

  @doc """
  59: topic manager delegation (TS /api/topics/{tid}/delegation): `topic_settings {patch: {delegation: d}}`,
  d = %{"classes" => [...], "until" => iso} (built by TopicSettingsLive.delegation_patch/3) or nil to stop.
  The ext validates the record again and echoes topic.settings_changed.
  """
  @spec set_delegation(String.t(), map | nil, keyword) :: PoliankaWeb.Actions.cmd_result()
  def set_delegation(tid, d, opts \\ []) when is_map(d) or is_nil(d) do
    if is_map(d) and not (is_list(d["classes"]) and is_binary(d["until"])),
      do: {:error, {:bad_arg, "delegation: {classes, until} | nil"}},
      else: Cmd.topic_cmd(tid, "topic_settings", %{"patch" => %{"delegation" => d}}, opts)
  end

  @doc """
  Option C: the topic's approved project roots (`topic_settings {patch: {project_roots: list}}`), the
  whole list of `%{"path", "by", "at"}` (built with `Polianka.ProjectRoots.add/3` / `remove/2`). Every
  path must pass `Polianka.ProjectRoots.validate/1`; the edge validates again.
  """
  @spec set_project_roots(String.t(), list, keyword) :: PoliankaWeb.Actions.cmd_result()
  def set_project_roots(tid, list, opts \\ []) when is_list(list) do
    bad = Enum.find(list, &(not (is_map(&1) and match?({:ok, _}, Polianka.ProjectRoots.validate(&1["path"])))))

    if bad,
      do: {:error, {:bad_arg, "project_roots: #{inspect(bad)}"}},
      else: Cmd.topic_cmd(tid, "topic_settings", %{"patch" => %{"project_roots" => list}}, opts)
  end

  @doc """
  Delegate a task (TS /api/topics/{tid}/delegate, routes.py:338). `how:` "manager" (default: `delegate` to the
  manager, queued while offline) | "direct" (`spawn` a fresh session, `context: fresh`). opts: `mode:` (default
  research), `name:`, `model:`, `thinking:`, `harness:` "jcode" (direct only; pi sessions are no longer started).
  """
  @spec delegate(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def delegate(tid, task, opts \\ []) do
    task = String.trim(task || "")
    how = to_string(opts[:how] || "manager")
    mode = to_string(opts[:preset] || opts[:mode] || "research")
    harness = to_string(opts[:harness] || "")
    name = Cmd.blank(opts[:name])

    with {:ok, ts} <- Read.table(tid, "topics", opts),
         %{} = tr <- Enum.find(ts, &(&1["id"] == tid)) || {:error, :not_found} do
      {dm, dt} = PoliankaWeb.SessionModels.default_for(tid, mode)
      extra = %{"model" => Cmd.blank(opts[:model]) || dm, "thinking" => Cmd.blank(opts[:thinking]) || dt}
      base = %{"task" => task, "mode" => mode, "name" => name}
      delegate_checked({tid, tr, opts}, {how, harness}, base, extra)
    end
  end

  defp delegate_checked({tid, tr, opts}, {how, harness}, base, extra) do
    with {:ok, extra} <- settings_extra(extra, base["mode"], opts),
         nil <- delegate_problem(tr, base, how, harness) do
      delegate_cmd(
        {tid, tr["root_session"], opts},
        how,
        base,
        extra,
        {harness, fn -> slug_name(tid, base["task"], opts) end}
      )
    else
      {:error, err} -> {:error, {:bad_arg, err}}
      err -> {:error, {:bad_arg, err}}
    end
  end

  # the three session settings picked in the form: a preset (build | research | ops | studio) with `pace:`,
  # `plan:` and `access:` (list of read | code | jobs | data) overriding single settings of it. Nothing is added
  # when none were given, so the session shows the preset of its mode.
  defp settings_extra(extra, mode, opts) do
    given = for k <- [:pace, :plan, :access], Cmd.blank(opts[k]) != nil and opts[k] != [], do: k

    if given == [] and Cmd.blank(opts[:preset]) == nil do
      {:ok, extra}
    else
      base = Polianka.Settings.preset(mode) || Polianka.Settings.preset("research")

      Enum.reduce_while(given, {:ok, base}, fn k, {:ok, acc} ->
        case Polianka.Settings.check(to_string(k), opts[k]) do
          {:ok, v} -> {:cont, {:ok, Map.put(acc, to_string(k), v)}}
          {:error, e} -> {:halt, {:error, e}}
        end
      end)
      |> case do
        {:ok, s} -> {:ok, Map.merge(extra, %{"settings" => s, "access" => settings_access(mode, s)})}
        err -> err
      end
    end
  end

  defp settings_access(mode, %{"access" => tags}) do
    Polianka.Settings.apply_access(Polianka.Access.template(mode, nil), tags, %{})
  end

  defp delegate_problem(tr, %{"task" => task, "mode" => mode, "name" => name}, how, harness) do
    cond do
      task == "" ->
        "Write the task first."

      how not in ~w(manager direct) ->
        "unknown action #{inspect(how)}"

      mode not in @modes ->
        "unknown mode #{inspect(mode)}"

      harness not in ["", "jcode"] or (harness != "" and how != "direct") ->
        "Sessions run on jcode."

      not is_binary(tr["root_session"]) ->
        "This topic's manager hasn't connected yet."

      name && not Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) ->
        "Name: lowercase letters, digits and dashes (max 40)."

      true ->
        nil
    end
  end

  defp delegate_cmd({tid, root, opts}, "manager", base, extra, _direct),
    do: Cmd.cmd(tid, root, "delegate", base |> Map.merge(extra) |> Cmd.drop_nil(), opts)

  defp delegate_cmd({tid, root, opts}, _how, base, extra, {harness, slug}) do
    args =
      %{
        "name" => base["name"] || slug.(),
        "task" => base["task"],
        "mode" => base["mode"],
        "context" => "fresh",
        "harness" => Cmd.blank(harness)
      }
      |> Map.merge(extra)
      |> Cmd.drop_nil()

    Cmd.cmd(tid, root, "spawn", args, opts)
  end

  @doc "Start a session directly (TS delegate how=direct → `spawn`)."
  @spec spawn(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def spawn(tid, task, opts \\ []), do: delegate(tid, task, Keyword.put(opts, :how, "direct"))

  defp slug_name(tid, task, opts) do
    words =
      Regex.scan(~r/[a-z0-9]+/, String.downcase(task)) |> List.flatten() |> Enum.reject(&(&1 in @stop)) |> Enum.take(3)

    base =
      if(words == [], do: ["task"], else: words)
      |> Enum.join("-")
      |> String.slice(0, 32)
      |> String.trim("-")
      |> then(&if(&1 == "", do: "task", else: &1))

    taken =
      case Read.table(tid, "sessions", opts) do
        {:ok, rs} -> MapSet.new(rs, & &1["name"])
        _ -> MapSet.new()
      end

    Stream.iterate(2, &(&1 + 1))
    |> Enum.reduce_while(base, fn i, n ->
      if MapSet.member?(taken, n), do: {:cont, "#{String.slice(base, 0, 30)}-#{i}"}, else: {:halt, n}
    end)
  end

  @doc "Review a result (TS /api/results/{rid}/review): status accepted | rejected | unreview. opts `note:`, `superseded_by:`, `topic:`."
  @spec review_result(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def review_result(rid, status, opts \\ []) do
    if status in ~w(accepted rejected unreview) do
      args =
        for k <- [:note, :superseded_by],
            v = Cmd.blank(opts[k]),
            into: %{"result" => rid, "status" => status},
            do: {to_string(k), v}

      with {:ok, tid} <- Review.result_topic(rid, opts), do: Cmd.root_cmd(tid, "review_result", args, opts)
    else
      {:error, {:bad_arg, "status must be accepted|rejected|unreview"}}
    end
  end
end
