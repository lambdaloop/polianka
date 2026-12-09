defmodule Polianka.Tools.Hub.Lifecycle do
  @moduledoc """
  Session lifecycle tools: `hub_kill`, `hub_session`, `hub_handoff`, `hub_list`, `hub_view_cookie`.
  """

  alias Polianka.Projection.Db
  alias Polianka.SessionNames
  alias Polianka.Tools.Hub.{Lookup, ReportTool}
  alias PoliankaWeb.SidebarPrefs
  require Logger
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @handoff_headings ["## Takeaway", "## State", "## Next steps", "## Open loops"]

  @session_words %{
    "complete" =>
      ~r/(\b(complete[ds]?|done|finish(ed)?|resolved?|close[ds]?|wrap(ped)?\s+(it\s+)?up|mark\s+(it\s+)?(as\s+)?(complete|done|resolved))\b|✔|✅)/iu,
    "reopen" => ~r/\b(re-?open(ed)?|resume|continue)\b/i,
    "archive" => ~r/\barchive\b/i,
    "unarchive" => ~r/\bunarchive\b/i
  }

  # core records session.stopped and tells each session's edge to stop it quietly
  @doc false
  def hub_kill(a, ctx) do
    rec = local_session(ctx, find_session(ctx, a["id"]))

    cond do
      rec == nil ->
        {:error, "hub_kill: unknown_target #{a["id"]}"}

      not descendant?(ctx, rec["id"]) ->
        {:error, "hub_kill: not_your_descendant"}

      rec["status"] in ["stopped", "killed"] ->
        {:error, "hub_kill: already_stopped"}

      rec["status"] == "complete" ->
        {:error, "hub_kill: already_complete: #{rec["name"]} is marked complete (✔) and not running"}

      claimed = Enum.find([rec | descendants(ctx, rec["id"])], &truthy_claim?/1) ->
        {:error, "hub_kill: #{claimed["name"]} is claimed by Lili (release it first)"}

      starred = starred_refusal(rec, "stop") ->
        {:error, "hub_kill: refused: " <> starred}

      true ->
        kill_targets(a, ctx, rec)
    end
  end

  # a manager acts on its own topic's sessions only: a session of another topic is unknown to it
  defp local_session(ctx, %{"topic" => t} = rec) when is_binary(t), do: if(t == ctx.topic, do: rec)
  defp local_session(_ctx, rec), do: rec

  defp kill_targets(a, ctx, rec) do
    reason = "killed by #{node_name(ctx, ctx.session)}#{if blank?(a["reason"]), do: "", else: ": #{a["reason"]}"}"

    {running, kept} =
      split_starred(Enum.reject(descendants(ctx, rec["id"]), &(&1["status"] in ["stopped", "killed", "complete"])))

    targets = [rec | running]

    with :ok <-
           edge_all(
             ctx,
             targets,
             "kill",
             &%{"op" => "kill", "session" => &1["id"], "topic" => ctx.topic, "reason" => reason, "quiet" => true}
           ) do
      n = length(targets)
      evs = stopped_events(ctx, targets, reason) ++ cancelled_cards(ctx, targets, n)

      ok(evs, "Stopped #{rec["name"]}#{if n > 1, do: " and #{n - 1} descendant(s)", else: ""}.#{kept_note(kept)}", %{
        "stopped" => Enum.map(targets, & &1["id"]),
        "kept" => Enum.map(kept, & &1["id"])
      })
    end
  end

  defp stopped_events(ctx, targets, reason) do
    targets
    |> Enum.with_index()
    |> Enum.map(fn {s, i} ->
      on(
        ev(
          ctx,
          i,
          "session.stopped",
          %{"actor" => "agent", "reason" => reason, "via" => "tool"},
          "stopped #{s["name"]}"
        ),
        s["id"]
      )
    end)
  end

  # G29 (accessrt.ts onKill): withdraw a killed session's open access/start card
  defp cancelled_cards(ctx, targets, n) do
    ids = Enum.map(targets, & &1["id"])

    Db.where(
      ctx.proj,
      "asks",
      &(&1["status"] == "open" and &1["irreversible_class"] == "access" and &1["access"]["session"] in ids)
    )
    |> Enum.with_index(n)
    |> Enum.map(fn {c, i} -> ev(ctx, i, "ask.cancelled", %{"ask" => c["id"], "reason" => "session_killed"}) end)
  end

  # hub_session (root.ts:4434): manager only; an agent acts only when Lili's latest words ask (D53)
  @doc false
  def hub_session(%{"op" => op} = a, ctx) when op in ["rename", "undo_rename"] do
    rec = local_session(ctx, find_session(ctx, a["name"] || a["id"]))

    cond do
      not root?(ctx) -> {:error, "hub_session: manager only"}
      rec == nil -> {:error, "hub_session: unknown_target #{a["name"] || ""}"}
      truthy?(rec["is_root"]) -> {:error, "hub_session: #{op}: " <> SessionNames.error_text(:root)}
      true -> rename_op(op, rec, a, ctx)
    end
  end

  def hub_session(a, ctx) do
    op = to_string(a["op"] || "")
    rec = local_session(ctx, find_session(ctx, a["name"] || a["id"]))
    human = ctx[:actor] == "human"
    # Lili's star: the manager never completes or archives a starred session, whatever her words say
    starred = if not human and op in ~w(complete archive) and rec != nil, do: starred_refusal(rec, op)

    cond do
      op not in ~w(complete reopen archive unarchive) ->
        {:error, "hub_session: op: complete|reopen|archive|unarchive|rename|undo_rename"}

      not root?(ctx) ->
        {:error, "hub_session: manager only"}

      rec == nil ->
        {:error, "hub_session: unknown_target #{a["name"] || ""}"}

      starred ->
        {:error, "hub_session: #{op} refused: " <> starred}

      not human and not human_asked?(ctx, @session_words[op], negations: true) ->
        Logger.info(
          "hub_session #{op} refused for #{ctx.session}: actor=#{inspect(ctx[:actor])} last_human=#{inspect(ctx[:last_human], limit: 6, printable_limit: 120)} settled=#{inspect(ctx[:last_settled_at])}"
        )

        {:error,
         "hub_session: " <>
           if(op == "complete",
             do:
               "only Lili marks sessions complete — her latest message must ask for it (complete/done/wrap up …); tell her it looks finished and let her decide",
             else:
               "only Lili #{%{"reopen" => "reopens", "archive" => "archives", "unarchive" => "unarchives"}[op]} sessions — her latest message must ask for it"
           )}

      true ->
        session_op(op, rec, a, ctx, if(human, do: {"human", "tui"}, else: {"agent", "socket"}))
    end
  end

  # a rename is harmless and undoable: no Lili's-words gate (only the manager, never the manager's own row)
  defp rename_op(op, rec, a, ctx) do
    sid = rec["id"]
    sessions = Db.where(ctx.proj, "sessions", &(&1["topic"] == rec["topic"]))
    names = Db.where(ctx.proj, "session_names", &(&1["topic"] == rec["topic"]))
    row = Enum.find(names, &(&1["sid"] == sid))

    target =
      if op == "rename" do
        with {:ok, n} <- SessionNames.check(sessions, names, sid, a["new_name"]), do: {:ok, n, nil}
      else
        case SessionNames.last(row) do
          nil -> {:error, :nothing_to_undo}
          h -> with {:ok, n} <- SessionNames.check(sessions, names, sid, h["from"]), do: {:ok, n, h["id"]}
        end
      end

    case target do
      {:error, r} ->
        {:error, "hub_session: #{op}: " <> SessionNames.error_text(r)}

      {:ok, to, undo_of} ->
        p = %{"sid" => sid, "from" => rec["name"], "to" => to, "by" => "manager", "rid" => oid(ctx, "rn")}
        p = put_if(p, "undo_of", undo_of)
        word = if undo_of, do: "rename undone", else: "renamed"

        ok(
          [ev(ctx, 0, "session.renamed", p, "#{word}: #{rec["name"]} to #{to}")],
          "#{word} #{rec["name"]} to #{to} (the old name keeps reaching it; undo: hub_session{op:\"undo_rename\", name:\"#{to}\"})",
          %{"sid" => sid, "from" => rec["name"], "to" => to}
        )
    end
  end

  # hub_handoff (handoff.ts:261): the note must carry the required headings; core records it
  # (the edge's handoff flow picks up session.handoff)
  @doc false
  def hub_handoff(a, ctx) do
    note = to_string(a["note"] || "")

    missing =
      Enum.reject(@handoff_headings, fn h ->
        Regex.match?(Regex.compile!("^" <> String.replace(h, " ", "\\s+") <> "\\b", "mi"), note)
      end)

    if missing != [] do
      {:error, "hub_handoff: note is missing headings: #{Enum.join(missing, ", ")}"}
    else
      _ =
        edge_cmd(ctx, ctx.session, "hnote:" <> ctx.key, %{
          "op" => "handoff_note",
          "session" => ctx.session,
          "topic" => ctx.topic,
          "note" => note
        })

      ok(
        [
          ev(
            ctx,
            0,
            "session.handoff",
            %{"trigger" => "agent", "state" => "offered", "note" => note},
            "handoff offered: #{default(handoff_takeaway(note), node_name(ctx, ctx.session))}"
          )
        ],
        "Handoff note kept. #{handoff_next(ctx)}",
        %{"state" => "offered"}
      )
    end
  end

  defp handoff_next(ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    t = Db.get(ctx.proj, "topics", ctx.topic)

    cond do
      t["presence"] == "present" -> "Lili approves the handoff (inbox); keep working until then."
      (me["autonomy_effective"] || "assume") == "assume" -> "Lili is away: the handoff proceeds after this turn."
      true -> "Lili is away and autonomy isn't 'assume': it waits for her."
    end
  end

  defp handoff_takeaway(note) do
    note
    |> String.split("\n")
    |> Enum.drop_while(&(not Regex.match?(~r/^##\s+Takeaway\b/i, &1)))
    |> Enum.drop(1)
    |> Enum.find("", &(String.trim(&1) != ""))
    |> String.trim()
  end

  @live_since ~w(working starting waiting_ask waiting_watch claimed)

  # hub_list: by default the open sessions (every status but complete) as short rows (id, name, status, thread).
  # `include_status_line` adds each row's status line and live jobs, the costly part. Filters status, since,
  # thread, name and needs combine with AND, after `scope`.
  @doc false
  def hub_list(a, ctx) do
    case list_filters(a) do
      {:ok, f} ->
        ss = list_sessions(a, ctx, f)
        if f.line?, do: list_full(ss, ctx), else: list_short(ss)

      {:error, e} ->
        {:error, "hub_list: " <> e}
    end
  end

  defp list_sessions(a, ctx, f) do
    ss = Db.where(ctx.proj, "sessions", &(&1["topic"] == ctx.topic))
    ss = if a["scope"] in ["children", nil], do: Enum.filter(ss, &(&1["parent"] == ctx.session)), else: ss
    who = [ctx.session, Lookup.get(ctx, "sessions", ctx.session)["name"]] |> Enum.reject(&is_nil/1)
    ss |> Enum.filter(&list_match?(&1, f, who)) |> Enum.sort_by(& &1["id"])
  end

  defp list_full(ss, ctx) do
    jobs = ReportTool.live_jobs(ctx)

    rows =
      Enum.map(
        ss,
        &(short_row(&1)
          |> Map.put("status_detail", &1["status_detail"])
          |> Map.put("jobs", Map.get(jobs, &1["id"], [])))
      )

    ok([], Enum.map_join(rows, "\n", &full_line/1) |> default("No sessions."), %{"sessions" => rows})
  end

  defp list_short(ss) do
    rows = Enum.map(ss, &short_row/1)
    ok([], Enum.map_join(rows, "\n", &short_line/1) |> default("No sessions."), %{"sessions" => rows})
  end

  defp list_filters(a) do
    with {:ok, since} <- list_since(blank(a["since"])),
         {:ok, needs} <- list_needs(blank(a["needs"])) do
      {:ok,
       %{
         status: blank(a["status"]) || "open",
         since: since,
         thread: blank(a["thread"]),
         name: String.downcase(to_string(a["name"] || "")),
         needs: needs,
         line?: a["include_status_line"] == true
       }}
    end
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  defp list_since(nil), do: {:ok, nil}
  defp list_since("active"), do: {:ok, :active}

  defp list_since(s) when is_binary(s) do
    case Regex.run(~r/^(\d+)([mhd])$/, s) do
      [_, n, unit] ->
        {:ok, DateTime.add(DateTime.utc_now(), -String.to_integer(n) * unit_seconds(unit))}

      nil ->
        case DateTime.from_iso8601(s) do
          {:ok, dt, _} -> {:ok, dt}
          _ -> {:error, "since must be active, a duration like 2h, or an ISO 8601 time"}
        end
    end
  end

  defp list_since(_), do: {:error, "since must be active, a duration like 2h, or an ISO 8601 time"}

  defp unit_seconds("m"), do: 60
  defp unit_seconds("h"), do: 3600
  defp unit_seconds("d"), do: 86_400

  defp list_needs(nil), do: {:ok, nil}
  defp list_needs(n) when n in ["lili", "manager", "session"], do: {:ok, n}
  defp list_needs(_), do: {:error, "needs must be lili, manager or session"}

  defp list_match?(s, f, who) do
    status_ok?(s["status"], f.status) and since_ok?(s, f.since) and
      (f.thread == nil or s["thread"] == f.thread) and
      (f.name == "" or String.contains?(String.downcase(to_string(s["name"])), f.name)) and
      needs_ok?(s, f.needs, who)
  end

  defp status_ok?(st, "open"), do: st != "complete"
  defp status_ok?(st, want), do: st == want

  defp since_ok?(_s, nil), do: true
  defp since_ok?(s, :active), do: s["status"] in @live_since

  defp since_ok?(s, %DateTime{} = t) do
    case DateTime.from_iso8601(to_string(s["updated_at"])) do
      {:ok, u, _} -> DateTime.compare(u, t) != :lt
      _ -> false
    end
  end

  defp needs_ok?(_s, nil, _who), do: true
  defp needs_ok?(s, "lili", _who), do: s["status"] == "waiting_ask"
  defp needs_ok?(s, "manager", who), do: Enum.any?(waits_on(s), &(&1 in who))
  defp needs_ok?(s, "session", who), do: Enum.any?(waits_on(s), &(&1 not in who))

  # waiting_on entries name the session by id or name (a string, or a map with the id under one of these keys)
  defp waits_on(s) do
    s["waiting_on"]
    |> List.wrap()
    |> Enum.flat_map(fn
      t when is_binary(t) -> [t]
      %{} = m -> Enum.filter([m["id"], m["session"], m["target"], m["name"]], &is_binary/1)
      _ -> []
    end)
  end

  defp short_row(s), do: %{"id" => s["id"], "name" => s["name"], "status" => s["status"], "thread" => s["thread"]}

  defp short_line(x), do: "#{x["name"]} (#{x["id"]}) #{x["status"]}" <> thread_suffix(x["thread"])

  defp full_line(x) do
    js = Enum.map_join(x["jobs"], ", ", &"#{&1["name"]} (#{&1["status"]})")

    "#{x["name"]} (#{x["id"]}) #{ReportTool.status_text(x)}" <>
      thread_suffix(x["thread"]) <>
      if(js == "", do: "", else: " · jobs: " <> js)
  end

  defp thread_suffix(t) when t in [nil, ""], do: ""
  defp thread_suffix(t), do: " · " <> to_string(t)

  @view_cookie_ask_ms 20_000
  @view_cookie_io_ms 25_000

  # hub_view_cookie: a ≤1 h read-only `_polianka_elixir` cookie for this session's own look at the
  # live hub (playwright scripts read PE_COOKIE); PoliankaWeb.ViewOnly refuses every write with it.
  # The audit event never carries the cookie itself.
  @doc false
  def hub_view_cookie(a, ctx) do
    now = System.os_time(:second)
    mins = a["minutes"]
    mins = if is_integer(mins) and mins > 0, do: min(mins, 60), else: 60

    case mint_cookie(ctx.session, mins, now) do
      {:ok, c} ->
        Logger.info("view_cookie.issued viewer=#{ctx.session} topic=#{ctx.topic} exp=#{c["expires_at"]}")

        p = %{
          "viewer" => ctx.session,
          "topic" => ctx.topic,
          "exp" => c["exp"],
          "expires_at" => c["expires_at"],
          "read_only" => true
        }

        ok(
          [ev(ctx, 0, "view_cookie.issued", p, "read-only hub view until #{c["expires_at"]}")],
          "Read-only hub view cookie (until #{c["expires_at"]}, GET only; writes answer \"read-only view\").\n" <>
            "export PE_COOKIE='#{c["cookie"]}' PE_BASE='#{c["base_url"]}'\n" <>
            "cookie name #{c["name"]}; scripts/live_ui_check.sh, click_check.py, overlap_check.py, broken_images.py read PE_COOKIE.",
          c
        )

      {:error, e} ->
        {:error, "hub_view_cookie: #{e}"}
    end
  end

  defp safe_mint(viewer, exp, now) when is_binary(viewer) do
    {:ok, PoliankaWeb.ViewOnly.mint(viewer, exp, now)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp safe_mint(_, _, _), do: {:error, "no session id"}

  # A topic node has no endpoint secret (core alone mints), so it asks core over the topic link. The io parks the
  # question like a slow file read: the build runs it in the topic's own process, with the answer cached.
  defp mint_cookie(viewer, mins, now) do
    if topic_node?() do
      io(
        {:view_cookie, viewer, mins},
        {:error, :no_answer},
        fn -> ask_core_cookie(viewer, mins) end,
        @view_cookie_io_ms
      )
      |> view_cookie_reply()
    else
      safe_mint(viewer, now + mins * 60, now)
    end
  end

  defp ask_core_cookie(viewer, mins) do
    Polianka.TopicNode.Link.ask(
      Polianka.TopicNode.Link,
      "view_cookie",
      %{"viewer" => viewer, "minutes" => mins},
      @view_cookie_ask_ms
    )
  catch
    :exit, _ -> {:error, :down}
  end

  # the reply holds the cookie: it is passed on as the mint result and never logged or put in an error text
  defp view_cookie_reply({:ok, %{"cookie" => _} = c}), do: {:ok, c}
  defp view_cookie_reply({:ok, _}), do: {:error, "core answered without a cookie"}

  defp view_cookie_reply({:error, :down}),
    do: {:error, "core cannot be reached: the topic link is down, retry once the node is synced"}

  defp view_cookie_reply({:error, :timeout}),
    do: {:error, "core did not answer within #{div(@view_cookie_ask_ms, 1000)} s"}

  defp view_cookie_reply({:error, :no_answer}), do: {:error, "core did not answer (the question was lost or timed out)"}
  defp view_cookie_reply(:no_cap), do: {:error, "this hub does not answer questions over the topic link"}
  defp view_cookie_reply({:error, text}) when is_binary(text), do: {:error, "core refused: #{text}"}
  defp view_cookie_reply(_), do: {:error, "core answered unexpectedly"}

  defp truthy_claim?(s), do: s["claimed_by"] not in [nil, ""]

  # Lili's stars (SidebarPrefs): the manager never stops, completes or archives a starred session, and a
  # cascade leaves starred sessions running. An unreadable star list refuses too: nothing is assumed unstarred.
  defp starred_refusal(rec, verb) do
    case SidebarPrefs.starred_ids() do
      {:ok, starred} ->
        if rec["id"] in starred, do: "#{rec["name"]} is starred: only Lili can #{verb} it (she does it from the UI)"

      :error ->
        "the star list is unreadable, so #{rec["name"]} cannot be checked"
    end
  end

  # {unstarred, starred}: an unreadable star list keeps every session running (fails closed)
  defp split_starred(sessions) do
    case SidebarPrefs.starred_ids() do
      {:ok, starred} -> Enum.split_with(sessions, &(&1["id"] not in starred))
      :error -> {[], sessions}
    end
  end

  defp kept_note([]), do: ""
  defp kept_note(kept), do: " Kept running (starred): #{Enum.map_join(kept, ", ", & &1["name"])}."

  @doc false
  def session_op("complete", rec, a, ctx, av), do: session_complete(rec, a, ctx, av)
  def session_op("reopen", rec, a, ctx, av), do: session_reopen(rec, a, ctx, av)
  def session_op(op, rec, _a, ctx, av), do: session_archive(op, rec, ctx, av)

  defp session_complete(rec, a, ctx, {actor, via}) do
    {kids, kept} =
      if a["children"] == "keep",
        do: {[], []},
        else: split_starred(Enum.reject(descendants(ctx, rec["id"]), &(&1["status"] == "complete")))

    all = [rec | kids]
    live = Enum.reject(all, &(&1["status"] in ["stopped", "killed"]))
    outcome = if is_binary(a["outcome"]), do: a["outcome"]

    with :ok <-
           edge_all(
             ctx,
             live,
             "complete",
             &%{"op" => "complete_session", "session" => &1["id"], "topic" => ctx.topic, "quiet" => true}
           ) do
      evs =
        all
        |> Enum.with_index()
        |> Enum.map(&completed_event(&1, rec, a, ctx, {actor, via}, outcome))

      more = length(all) - 1

      ok(
        evs,
        "✔ #{rec["name"]} marked complete#{if outcome, do: ": #{outcome}", else: ""}#{if more > 0, do: " (with #{more} child session#{if more == 1, do: "", else: "s"})", else: ""}.#{kept_note(kept)}",
        %{"completed" => Enum.map(all, & &1["id"]), "kept" => Enum.map(kept, & &1["id"])}
      )
    end
  end

  defp completed_event({s, i}, rec, a, ctx, {actor, via}, outcome) do
    p = %{
      "completed_at" => ctx.ts,
      "completed_by" => actor,
      "actor" => actor,
      "via" => via,
      "when" => "now",
      "children" => if(a["children"] == "keep", do: "keep", else: "complete")
    }

    p = if s["id"] == rec["id"], do: put_if(p, "outcome", outcome), else: Map.put(p, "parent_completed", rec["id"])

    on(ev(ctx, i, "session.completed", p, "✔ #{s["name"]} complete"), s["id"])
  end

  defp session_reopen(rec, a, ctx, {actor, via}) do
    status = if rec["status"] == "complete", do: "idle", else: rec["status"]
    text = if is_binary(a["text"]) and String.trim(a["text"]) != "", do: a["text"]
    # C46: a completed / stopped session has no process: relaunch it from its session file (edge resume)
    # before any follow-up, which then queues behind the relaunch on the same durable link
    relaunch = rec["status"] in ["complete", "stopped", "killed", "paused", "errored"]

    routed = reopen_route(rec, ctx, actor, relaunch, text)

    case routed do
      {:ok, _} ->
        p = %{
          "actor" => actor,
          "via" => via,
          "prev_completed_at" => rec["completed_at"],
          "prev_outcome" => rec["outcome"],
          "with_message" => text != nil,
          "relaunched" => relaunch
        }

        ok(
          [on(ev(ctx, 0, "session.reopened", p, "↺ #{rec["name"]} reopened"), rec["id"])],
          "↺ #{rec["name"]} reopened (#{status}).",
          %{"session" => rec["id"], "status" => status}
        )

      {:error, e} ->
        {:error, "hub_session: #{e}"}
    end
  end

  defp reopen_route(rec, ctx, actor, relaunch, text) do
    with {:ok, _} <-
           if(relaunch,
             do:
               resume_cmd(ctx, rec["id"], "reopen:#{ctx.key}:#{rec["id"]}", %{
                 "op" => "resume",
                 "session" => rec["id"],
                 "topic" => ctx.topic,
                 "reason" => "reopened",
                 "actor" => actor
               }),
             else: {:ok, :live}
           ) do
      if text, do: deliver(ctx, rec["id"], "follow_up", text), else: {:ok, :recorded}
    end
  end

  defp session_archive(op, rec, ctx, {actor, via}) do
    type = if op == "archive", do: "session.archived", else: "session.unarchived"
    word = if op == "archive", do: "archived", else: "unarchived"

    ok(
      [
        on(
          ev(
            ctx,
            0,
            type,
            %{"node" => rec["id"], "topic" => ctx.topic, "actor" => actor, "via" => via},
            "#{rec["name"]} #{word}"
          ),
          rec["id"]
        )
      ],
      "#{rec["name"]} #{word}.",
      %{"session" => rec["id"], "archived" => op == "archive"}
    )
  end
end
