defmodule Polianka.Core.ToolHandler.Tools do
  @moduledoc """
  Per-tool event builders for `Polianka.Core.ToolHandler`, ported from the TS runtime
  handlers (`ext/src/runtime/root.ts` toolHub*, `asks.ts`, `ledger/ledger.ts`,
  `watch/watches.ts`, `runtime/children.ts`, `runtime/reports.ts`).

  `build(tool, args, ctx)` is pure: it returns `{:ok, events, %{"text", "details"}}` or
  `{:error, msg}`. Every id and timestamp comes from `ctx` (derived from the req_id), so
  the same frame always builds the same events and reply.

  Tools whose work is a side effect outside the event log (worktrees, git, process
  launch and kill, studio/spec/fix files, delegation, cycles) are answered by the edge
  (`Polianka.Tools` `:worktree`/`:spawn` callbacks, L2a/L2c) and return an error here.
  """
  alias Polianka.Projection.Db
  alias Polianka.Core.ToolHandler.{Inline, Lookup, Report}
  require Logger

  @edge_only ~w(hub_worktree hub_git hub_spec hub_fix hub_studio hub_treevee hub_cycle
    hub_action hub_action_cancel hub_idea hub_thread propose_skill hub_run_approved)

  alias Polianka.EdgeLink.Core, as: EdgeCore

  @child_spawn_refused "hub_spawn is for the topic manager only. For parallel work use subagents: jcode's swarm or subagent tools (pi: its subagent tool), never hub sessions. For something only a new hub session can do (another mode, harness or access), ask your manager with contact_parent."
  def child_spawn_refused, do: @child_spawn_refused

  @handoff_headings ["## Takeaway", "## State", "## Next steps", "## Open loops"]
  @delegable ~w(access upload publish data_delete)
  @optional_classes ~w(build_spec action)
  @approve %{"start" => ~w(start cancel), "request" => ~w(allow deny), "gate" => ~w(approve reject), "build_spec" => ~w(approve reject), "action" => ~w(approve reject)}

  @session_words %{
    "complete" => ~r/(\b(complete[ds]?|done|finish(ed)?|resolved?|close[ds]?|wrap(ped)?\s+(it\s+)?up|mark\s+(it\s+)?(as\s+)?(complete|done|resolved))\b|✔|✅)/iu,
    "reopen" => ~r/\b(re-?open(ed)?|resume|continue)\b/i,
    "archive" => ~r/\barchive\b/i,
    "unarchive" => ~r/\bunarchive\b/i
  }
  @ledger_types ~w(fact decision policy agreement question idea todo risk result note assumption thread dead_end glossary)

  # --------------------------------------------------------------------- ctx

  def ctx(frame, topic, proj) do
    req = frame["req_id"]
    sid = frame["session_id"]
    topic = frame["topic"] || topic || session_topic(proj, sid)

    %{
      req: req,
      key: slug(req),
      session: sid,
      topic: topic,
      cwd: frame["cwd"],
      edge: frame["edge"],
      ts: ulid_ts(req),
      proj: proj,
      # true when `proj` is one topic's projection (tools run in the topic server): other topics are read through Lookup
      per_topic: false,
      # who started the turn and Lili's latest words (Polianka.Tools frame): hub_session D53, hub_delegate
      actor: frame["actor"],
      last_human: frame["last_human"],
      last_settled_at: frame["last_settled_at"],
      # C3: the caller's available models (`[%{"provider", "id"}]`); nil = catalog unknown, the model passes through
      models: frame["models"]
    }
  end

  defp session_topic(proj, sid), do: proj |> Db.get("sessions", sid) |> then(&(&1 && &1["topic"]))

  defp slug(req), do: req |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  @doc "ISO timestamp from a ULID's 48-bit time; non-ULIDs get a fixed hash-derived epoch time."
  def ulid_ts(<<t::binary-size(10), _::binary-size(16)>> = req) do
    ms =
      t
      |> String.upcase()
      |> String.to_charlist()
      |> Enum.reduce_while(0, fn c, acc ->
        case Enum.find_index(@alphabet, &(&1 == c)) do
          nil -> {:halt, nil}
          i -> {:cont, acc * 32 + i}
        end
      end)

    if ms, do: iso(ms), else: hash_ts(req)
  end

  def ulid_ts(req), do: hash_ts(req)

  defp hash_ts(req), do: iso(1_700_000_000_000 + :erlang.phash2(req, 1_000_000_000))
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # id helpers: deterministic per (req_id, purpose)
  defp oid(ctx, prefix), do: "#{prefix}_#{ctx.key}"

  defp ev(ctx, n, type, payload, takeaway \\ nil) do
    %{
      "id" => "tq_#{ctx.key}_#{n}",
      "type" => type,
      "node" => ctx.session,
      "ts" => ctx.ts,
      "received_at" => ctx.ts,
      "class" => "agent",
      "origin" => "elixir",
      "takeaway" => takeaway && trunc(takeaway, 200),
      "payload" => payload
    }
  end

  defp ok(events, text, details), do: {:ok, events, %{"text" => text, "details" => details}}
  defp trunc(s, n) when is_binary(s), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)
  defp trunc(s, n), do: trunc(to_string(s || ""), n)

  # the `why` of a ledger-bound request: any shape an agent sends reads as text, never raises
  defp ledger_why(v) do
    case Polianka.Boundary.Ledger.parse_why(v) do
      {:ok, s} -> s
      {:error, why} ->
        Polianka.Boundary.rejected(:ledger_why, v, why)
        ""
    end
  end
  defp blank?(s), do: not is_binary(s) or String.trim(s) == ""
  defp no_arg?(v), do: v == nil or (is_binary(v) and String.trim(v) == "")
  defp by(ctx), do: %{"kind" => "agent", "node" => ctx.session, "via" => "tool"}

  # --------------------------------------------------------------------- build

  def build(tool, _args, _ctx) when tool in @edge_only,
    do: {:error, "#{tool}: handled on the edge (Polianka.Tools callbacks), not by core"}

  # hub_post (root.ts toolHubPost): post.created; attachments are passed through as given
  def build("hub_post", a, ctx) do
    pid = oid(ctx, "p")

    with :ok <- if(blank?(a["takeaway"]), do: {:error, "hub_post: takeaway is required"}, else: :ok),
         {:ok, inl, preview} <- inline(a, ctx, pid, "hub_post") do
      post = post(ctx, a, pid) |> Map.update!("attachments", &(inl ++ &1))
      atts = post["attachments"]
      n = length(atts)

      ok(
        [ev(ctx, 0, "post.created", post, post["takeaway"]), status_note(ctx, 1, post["takeaway"])],
        "Posted #{post["id"]}: #{post["takeaway"]}#{if n > 0, do: " (#{n} attachment#{if n > 1, do: "s"})"}.#{preview}",
        %{"post" => post["id"], "attachments" => Enum.map(atts, &Map.take(&1, ["blob", "local_path", "kind"]))}
      )
    end
  end

  # hub_result (root.ts toolHubResult): ledger result entry + result.created
  def build("hub_result", a, ctx) do
    claim = a["claim"]

    cond do
      blank?(claim) ->
        {:error, "hub_result: claim is required"}

      a["supersedes"] && not Db.exists?(ctx.proj, "results", a["supersedes"]) ->
        {:error, "hub_result: unknown result #{a["supersedes"]} in supersedes"}

      err = claim_arg_error(a, ctx) ->
        {:error, "hub_result: " <> err}

      true ->
        rid = oid(ctx, "r")
        a = claim_chain(a, ctx)

        case inline(a, ctx, rid, "hub_result") do
          {:ok, inl, preview} -> build_result(a, ctx, String.trim(claim), rid, inl, preview)
          err -> err
        end
    end
  end

  # hub_status: session.status with the agent's own board fields
  def build("hub_status", a, ctx) do
    p =
      %{"status" => "working"}
      |> put_if("status_detail", a["status_detail"] && trunc(a["status_detail"], 200))
      |> put_if("next_step", a["next_step"] && trunc(a["next_step"], 200))
      |> then(fn p -> if is_boolean(a["done"]), do: Map.put(p, "declared_done", a["done"]), else: p end)
      |> then(fn p -> if Map.has_key?(a, "waiting_on"), do: Map.put(p, "waiting_on", List.wrap(a["waiting_on"])), else: p end)

    events = [ev(ctx, 0, "session.status", p)]
    cur = Db.get(ctx.proj, "reports", ctx.session)

    events =
      case Report.set_now(cur && cur["report"], p["status_detail"], p["next_step"]) do
        nil -> events
        doc ->
          doc = Map.put(doc, "updated_at", ctx.ts)
          events ++ [ev(ctx, 2, "report.updated", %{"session" => ctx.session, "rev" => doc["rev"] || cur["rev"], "minor" => true,
                    "ops" => [%{"op" => "set", "id" => "now", "kind" => "now"}], "diff_line" => "now changed", "changed_blocks" => ["now"], "figure_ids" => [], "report" => doc}, "now changed")]
      end

    events =
      if blank?(a["surprise"]),
        do: events,
        else: events ++ [ev(ctx, 1, "post.created", post(ctx, %{"takeaway" => a["surprise"], "level" => "surprise"}, oid(ctx, "p")), a["surprise"])]

    ok(events, if(a["quiet"], do: "ok", else: "Status set: #{p["status_detail"] || p["next_step"] || "working"}."), %{"status" => p})
  end

  # hub_ask (asks.ts create): ask.created
  def build("hub_ask", a, ctx) do
    if blank?(a["takeaway"]) do
      {:error, "hub_ask: takeaway is required"}
    else
      case ask_errors(a, ctx) do
        # R13: no presence modes; every ask opens a card (Root.LateConversion goes ahead after 10 min)
        [] -> build_ask(a, ctx)
        errs -> {:error, "hub_ask: " <> Enum.join(errs, "; ")}
      end
    end
  end

  def build("hub_ask_cancel", a, ctx) do
    case Lookup.get(ctx, "ledger_entries", to_string(a["id"])) do
      %{"type" => "assumption"} = l -> withdraw_assumption(l, a, ctx)
      _ -> cancel_ask(a, ctx)
    end
  end

  # hub_spawn (children.ts spawn): session.spawned; launching the process is the edge's job
  def build("hub_spawn", a, ctx) do
    a = spawn_harness(a, ctx)
    limit = live_limit(ctx)
    parent_mode = if root?(ctx), do: nil, else: g(Lookup.get(ctx, "sessions", ctx.session), "mode")
    plan = Polianka.Core.ToolHandler.SpawnPlan.resolve(a, parent_mode, ctx[:actor])

    cond do
      not root?(ctx) and ctx[:actor] != "human" ->
        {:error, @child_spawn_refused}

      blank?(a["task"]) and blank?(a["name"]) ->
      {:error, "hub_spawn: task is required"}

      # F42: the name becomes a path component (dev/sessions/<name>)
      a["name"] != nil and not Polianka.PathSafe.valid_name?(a["name"]) ->
        {:error, "hub_spawn: bad name #{inspect(a["name"])}: 1-64 chars, no /, \\, .., NUL or leading dot"}

      limit != nil and live_count(ctx) >= limit ->
        {:error, "hub_spawn: this topic allows #{limit} live sessions (topic setting max_live_sessions)"}

      (host = spawn_host(a, ctx)) && match?({:error, _}, edge_up(host)) ->
        {:error, "hub_spawn: " <> elem(edge_up(host), 1)}

      # C2/C4: mode, role and access resolved and validated before anything is written
      match?({:error, _}, plan) ->
        {:error, "hub_spawn: " <> elem(plan, 1)}

      # C5 (children.ts plan): jcode cannot fork a context
      a["context"] == "fork" and (a["harness"] || "jcode") == "jcode" ->
        {:error, ~s(hub_spawn: refused: Cross-harness and jcode forks are not supported; use context:"fresh")}

      # thinking levels are checked before anything starts (jcode used to refuse an unknown one at connect)
      match?({:error, _}, thinking_check(a)) ->
        {:error, "hub_spawn: " <> elem(thinking_check(a), 1)}

      # C3: the model resolves against the caller's catalog before launch
      match?({:error, _}, model = spawn_model(a, ctx)) ->
        {:error, "hub_spawn: " <> elem(model, 1)}

      true ->
        {:ok, plan} = plan
        {:ok, model, thinking} = spawn_model(a, ctx)
        a = a |> Map.put("model", model) |> Map.put("thinking", a["thinking"] || thinking)
        name = a["name"] || "child-#{String.slice(ctx.key, -6, 6)}"
        human_start = ctx[:actor] == "human" and truthy?(a["start"])
        # Option E (#7): what the task mentions beyond the planned access, warned once at spawn
        cov = Polianka.Core.ToolHandler.Coverage.uncovered(a["task"], plan.access, spawn_root(ctx))
        a = if cov != [], do: Map.put(a, "not_covered", cov), else: a

        with_coverage(cov, case open_proposal(ctx, a["name"]) || same_task_proposal(ctx, a) do
          # G31/C52 (proposals.ts): a respawn on an open proposal's name starts, cancels or revises it
          # (Option E / review M3: an unnamed re-proposal of the same task revises it too)
          %{} = prop ->
            name = prop["name"] || name
            cond do
              truthy?(a["cancel"]) and ctx[:actor] == "human" -> cancel_proposal(ctx, prop, "cancelled")
              truthy?(a["start"]) and ctx[:actor] != "human" -> {:error, "hub_spawn: not_started: only Lili starts a session (the start card for #{name} is with her)"}
              truthy?(a["start"]) -> launch(ctx, a, plan, name, prop)
              true ->
                try do
                  propose(ctx, a, plan, name, prop, nil)
                catch
                  {:task_edit, old} -> {:error, "hub_spawn: task_edits old text must match the waiting task exactly once: #{inspect(String.slice(old, 0, 80))}"}
                end
            end

          nil ->
            # a name already taken by a live session (e.g. its Start card was answered a moment ago):
            # send it the new task instead of starting a second session with the same name
            case live_named(ctx, a["name"]) do
              %{} = s -> {:error, "hub_spawn: name_taken: #{s["name"]} (#{s["id"]}) is already running; send it the new task with hub_send instead of spawning it again"}
              nil -> spawn_new(ctx, a, plan, name, human_start)
            end
        end)
    end
  end

  # hub_access_request (accessrt.ts request): a Lili-only access card (ask.created irreversible_class
  # "access", access op "request") plus session.access_proposed; applying an allowed request (grant on
  # the edge, restart with the new profile at the turn boundary) is the edge runtime's job
  @net_rank %{"off" => 0, "hub-only" => 1, "on" => 2}
  @request_options [
    %{"id" => "allow", "label" => "Allow", "description" => "added; applies at the session's next tool call"},
    %{"id" => "deny", "label" => "Deny", "description" => "the session is told no and continues without it"},
    %{"id" => "edit", "label" => "Edit", "description" => "allow your edited access instead"}
  ]
  def build("hub_access_request", a, ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    why = ledger_why(a["why"])
    add = access_add(a)

    cond do
      me == nil -> {:error, "hub_access_request: unknown session #{ctx.session}"}
      root?(ctx) -> {:error, "hub_access_request: the manager's access is fixed (read-only): delegate the work to a session"}
      why == "" -> {:error, "hub_access_request: why: one line on why the task needs it"}
      is_map(a["add"]) and Enum.any?(~w(upload publish data_delete), &Map.has_key?(a["add"], &1)) ->
        {:error, "hub_access_request: upload / publish / data_delete are not sandbox access: run the exact command through hub_run_approved (class upload, publish or data_delete); Lili approves it there, or proposes a standing grant on that card"}
      (unknown = unknown_access_keys(a)) != [] ->
        {:error, "hub_access_request: #{Enum.join(unknown, ", ")} cannot be granted as sandbox access, nothing was requested. " <>
                   "Expressible: write, data_write, commit, network, jobs, job_hosts. " <> unknown_routes(unknown)}
      true ->
        cur = current_access(me)
        name = me["name"] || ctx.session
        open = Db.first(ctx.proj, "asks", &(&1["status"] == "open" and &1["irreversible_class"] == "access" and
                 g(&1["access"], "op") == "request" and (&1["session"] == ctx.session or g(&1["access"], "session") == ctx.session)))
        # judged against the one enforced record (what the sandbox really allows), with every path
        # spelled canonically: only what that record lacks can reach Lili
        cwd = me["cwd"] || ctx.cwd
        rec = Polianka.Access.of_row(Map.put(me, "access", cur))
        full = add
        add = Polianka.Access.Judge.missing(rec, add, cwd, cur)
        lines = add_lines(%{}, add)
        cond do
          lines == [] -> granted_request(ctx, name, rec, full, cwd, why)
          # Option E: an identical (or narrower) ask attaches to the open card; a wider one replaces it below
          open && add_lines(open["access"]["proposed"] || %{}, add) == [] ->
            ok([], "Access request #{open["id"]} (#{Enum.join(open["access"]["lines_add"] || open["access"]["lines"] || [], ", ")}) already covers this and is with Lili; wait for her answer.",
               %{"ask" => open["id"], "duplicate" => true})
          true ->
            case auto_access(ctx, me, name, cur, add, open, why) do
              nil ->
                # inside Lili's topic access the manager answers it (no card to her); a still-open card stays hers
                route = if open == nil and topic_covers?(ctx, me, cur, full, cwd), do: "manager"
                {:ok, evs, res} = access_card(ctx, me, name, cur, add, open, why, a["meanwhile"], route)
                {:ok, evs, update_in(res["details"], &Map.delete(&1, "ask_record"))}
              res -> res
            end
        end
    end
  end

  # hub_propose_roots: the manager proposes project roots; Lili's card (Approve/Reject) saves them
  # to the topic settings exactly as the settings page does (edge runtime, :access handler,
  # access op "project_roots"). The manager can neither save roots nor answer this card.
  @roots_options [
    %{"id" => "approve", "label" => "Approve", "description" => "saved as the topic's project roots, as in topic settings"},
    %{"id" => "reject", "label" => "Reject", "description" => "project roots stay as they are"}
  ]
  def build("hub_propose_roots", a, ctx) do
    why = ledger_why(a["why"])
    raw = List.wrap(a["paths"] || a["roots"]) |> Enum.filter(&is_binary/1) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    checked = Enum.map(raw, &{&1, Polianka.ProjectRoots.validate(&1)})
    bad = for {p, {:error, e}} <- checked, do: "#{p}: #{e}"
    {have, _} = topic_roots(ctx)
    paths = for({_, {:ok, p}} <- checked, uniq: true, do: p) -- have
    cond do
      not root?(ctx) -> {:error, "hub_propose_roots: the topic manager's tool"}
      raw == [] -> {:error, "hub_propose_roots: paths: the absolute folders to approve as project roots"}
      bad != [] -> {:error, "hub_propose_roots: " <> Enum.join(bad, "; ")}
      paths == [] -> ok([], "Already approved project roots; nothing to ask.", %{"noop" => true})
      why == "" -> {:error, "hub_propose_roots: why: one line on why the topic needs these roots"}
      true ->
        id = oid(ctx, "a")
        access = %{"op" => "project_roots", "session" => ctx.session, "paths" => paths, "lines" => paths, "current" => have, "why" => why}
        list = Enum.map_join(paths, "\n", &("- `" <> &1 <> "`"))
        ask = %{"id" => id, "node" => ctx.session, "session" => ctx.session, "status" => "open", "created_at" => ctx.ts,
                "kind" => "question", "takeaway" => "Approve #{length(paths)} project root#{if length(paths) == 1, do: "", else: "s"}: #{Enum.map_join(paths, ", ", &Path.basename/1)}",
                "body" => "The manager proposes these project roots:\n\n#{list}\n\nWhy: #{why}" <>
                          if(have == [], do: "", else: "\n\nAlready approved: #{Enum.join(have, ", ")}"),
                "options" => @roots_options, "blocking" => false, "meanwhile" => "carries on without them",
                "allow_free_text" => false, "irreversible_class" => "access", "auto_assume" => false, "access" => access}
        ok([ev(ctx, 0, "ask.created", ask, ask["takeaway"])],
           "Project roots card #{id} is with Lili (only she decides). Carry on; her answer arrives as a message.", %{"ask" => id, "paths" => paths})
    end
  end

  # hub_request_topic_access: the manager asks, at any time and in advance, for access that every
  # session of the topic will need (write paths, network, jobs, commit...). ONE Lili-only card (ask
  # access op "topic_grant"); her Allow records a topic grant (class access, kept until she revokes
  # it) that bounds what the manager may approve for sessions: nothing applies to a session by itself. The irreversible
  # classes (publish, upload, data_delete) are never part of it: they stay one card per action.
  @topic_grant_options [
    %{"id" => "allow", "label" => "Allow", "description" => "every session of the topic gets it, now and later, until you revoke it"},
    %{"id" => "deny", "label" => "Deny", "description" => "the topic stays as it is"}
  ]
  def build("hub_request_topic_access", a, ctx) do
    why = ledger_why(a["why"])
    add = access_add(a)
    raw = if is_map(a["add"]), do: a["add"], else: %{}
    wants_read = Map.has_key?(raw, "read") or Map.has_key?(a, "read")
    a2 = a |> Map.delete("read") |> Map.update("add", %{}, &if(is_map(&1), do: Map.delete(&1, "read"), else: &1))
    topic = ctx.topic
    cur = topic_access_now(ctx)
    open = Db.first(ctx.proj, "asks", &(&1["status"] == "open" and g(&1["access"], "op") == "topic_grant" and &1["session"] == ctx.session))

    cond do
      not root?(ctx) ->
        {:error, "hub_request_topic_access: the topic manager's tool (a session asks for itself with hub_access_request)"}
      Enum.any?(~w(upload publish data_delete), &Map.has_key?(raw, &1)) ->
        {:error, "hub_request_topic_access: upload / publish / data_delete are not topic access: they stay one card per action (a session runs them through hub_run_approved, class upload, publish or data_delete)"}
      (unknown = unknown_access_keys(a2)) != [] ->
        {:error, "hub_request_topic_access: #{Enum.join(unknown, ", ")} cannot be granted as topic access, nothing was requested. " <>
                   "Expressible: write, data_write, commit, network, jobs, job_hosts. " <> unknown_routes(unknown)}
      why == "" -> {:error, "hub_request_topic_access: why: one line on why the topic needs it"}
      (rel = Enum.reject(add["write"] ++ add["data_write"], &String.starts_with?(&1, ["/", "~/"]))) != [] ->
        {:error, "hub_request_topic_access: write paths must be absolute (every session has its own folder): #{Enum.join(rel, ", ")}"}
      add_lines(%{}, add) == [] and wants_read ->
        ok([], "Reading needs no grant: every session can already read everything except the masked secrets (~/.ssh and the like), which no grant unmasks. Nothing to ask.", %{"noop" => true})
      add_lines(%{}, add) == [] -> {:error, "hub_request_topic_access: add: name at least one of write, data_write, commit, network, jobs, job_hosts"}
      add_lines(cur, add) == [] ->
        ok([], "Lili already allowed the manager this topic-wide access; nothing to ask.", %{"noop" => true})
      open && add_lines(open["access"]["proposed"] || %{}, add) == [] ->
        ok([], "Topic access request #{open["id"]} already covers this and is with Lili; wait for her answer.", %{"ask" => open["id"], "duplicate" => true})
      true ->
        # a wider ask replaces the open one: Lili sees one card with everything
        prior = if open, do: open["access"]["proposed"] || %{}, else: %{}
        proposed = merge_add(prior, add)
        lines = add_lines(cur, proposed)
        id = oid(ctx, "a")
        access = %{"op" => "topic_grant", "session" => ctx.session, "topic" => topic, "proposed" => proposed, "lines" => lines, "lines_add" => lines,
                   "current" => cur, "why" => why}
        list = Enum.map_join(lines, "\n", &("- " <> &1))
        ask = %{"id" => id, "node" => ctx.session, "session" => ctx.session, "status" => "open", "created_at" => ctx.ts,
                "kind" => "question", "takeaway" => "Allow topic-wide access: #{Enum.join(topic_access_titles(proposed), ", ")}",
                "body" => "The manager asks for this access as its allowance: it may approve session requests inside it (kept until you revoke it in Access). Sessions get nothing automatically.\n\n#{list}\n\nWhy: #{why}\n\n" <>
                          "Upload, publish and data_delete stay one card per action either way.",
                "options" => @topic_grant_options, "blocking" => false, "meanwhile" => a["meanwhile"] || "carries on without it",
                "allow_free_text" => false, "irreversible_class" => "access", "auto_assume" => false, "access" => access}
        cancel = if open, do: [ev(ctx, 2, "ask.cancelled", %{"ask" => open["id"], "reason" => "merged_into_new_request"})], else: []
        ok([ev(ctx, 0, "ask.created", ask, ask["takeaway"])] ++ cancel,
           "Topic access card #{id} is with Lili (#{Enum.join(lines, "; ")}). One approval covers every session of the topic, jobs included. Carry on; her answer arrives as a message.",
           %{"ask" => id, "lines" => lines})
    end
  end

  # hub_send / contact_parent: input.received addressed to another session, and the message
  # routed to the target's edge as an idempotent rpc command (key = the tool call), as TS root.ts
  def build("hub_send", a, ctx) do
    to = find_session(ctx, a["to"])
    text = String.trim(to_string(a["text"] || ""))
    cond do
      to == nil -> {:error, "hub_send: unknown session #{a["to"]}"}
      to["id"] == ctx.session -> {:error, "hub_send: that is you"}
      to["status"] in ["stopped", "killed", "paused", "errored"] and a["lili_asked"] == true and root?(ctx) and text != "" ->
        resume_and_send(ctx, to, text, a)
      to["status"] in ["stopped", "killed"] ->
        {:error, "hub_send: target_stopped: #{to["name"] || to["id"]} was stopped. If Lili asked to resume it, the manager sends with lili_asked: true."}
      # Lili 11-24: a message to a ✔ session reopens it (session.reopened) and runs the message;
      # wake-only notices go through deliver/notify, never here, so they leave it complete
      to["status"] == "complete" and text != "" and not switch_requested?(a) ->
        me = Lookup.get(ctx, "sessions", ctx.session)
        from = (me && (me["name"] || me["id"])) || ctx.session
        session_op("reopen", to, %{"text" => "[polianka] message from #{from} (reply with hub_send to \"#{from}\"):\n#{text}"}, ctx, {"agent", "socket"})
      to["status"] == "complete" -> {:error, "hub_send: target_complete: #{to["name"]} is marked complete; send it text to reopen it."}
      switch_requested?(a) and not descendant?(ctx, to["id"]) ->
        {:error, "hub_send: model/thinking can only be switched on your own descendants"}
      text == "" and not switch_requested?(a) -> {:error, "hub_send: text required"}
      match?({:error, _}, switch_rpc(a, to, ctx)) -> {:error, "hub_send: " <> elem(switch_rpc(a, to, ctx), 1)}
      text == "" -> hub_send_switch(ctx, to, a)
      true ->
        me = Lookup.get(ctx, "sessions", ctx.session)
        from = (me && (me["name"] || me["id"])) || ctx.session
        anc = ancestor?(ctx, ctx.session, to["id"])
        # "[polianka]" marks it as a notice, not Lili's prompt: jcode's TUI shows one dim ◈ row and the hub folds it
        msg = "[polianka] message from #{from}#{if anc, do: "", else: " (reply with hub_send to \"#{from}\")"}:\n#{text}"
        # agent messages interleave with the target's steps (Lili 11-23): a steer goes in at its next
        # tool boundary, starts a turn when idle, and falls back to a follow-up if the turn ends first
        as = if a["as"] == "follow_up", do: "follow_up", else: "steer"
        # a model / thinking switch goes first: the message then runs on the new model
        sw = if switch_requested?(a), do: hub_send_switch_deliver(ctx, to, a), else: nil
        case deliver(ctx, to["id"], as, msg) do
          {:ok, how} ->
            ok([ev(ctx, 0, "input.received", %{"node" => to["id"], "from" => ctx.session, "actor" => "agent", "text" => text, "as" => as})],
               (if sw, do: sw <> " ", else: "") <>
               case busy_note(to) do
                 nil -> "Delivered to #{to["name"] || to["id"]}#{if how == :queued, do: " (queued; it gets it when its host reconnects)", else: ""}. Don't wait or poll; continue or end your turn."
                 why when as == "steer" -> "Delivered to #{to["name"] || to["id"]} (#{why}): it sees your message at its next step. Don't wait or poll; continue or end your turn."
                 why -> "queued: #{to["name"] || to["id"]} is busy (#{why}); it gets your message when that ends. Don't wait or poll; continue or end your turn."
               end,
               %{"to" => to["id"], "delivered" => to_string(how)} |> then(&if(w = busy_note(to), do: Map.put(&1, "queued", w), else: &1)))
          {:error, e} -> {:error, "hub_send: #{e}"}
        end
    end
  end

  def build("contact_parent", a, ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    reason = if a["reason"] in ~w(blocked fyi done message), do: a["reason"], else: "fyi"
    case g(me, "parent") do
      nil -> {:error, "contact_parent: this session has no parent"}
      parent ->
        name = g(me, "name") || ctx.session
        pname = node_name(ctx, parent)
        body = to_string(a["message"] || "")
        msg =
          if reason == "message",
            do: "[polianka] message from #{name} (reply with hub_send to \"#{name}\"):\n#{body}",
            else: "[polianka] report from #{name} (#{reason}):\n#{body}"
        # the topic manager gets reports through its wake queue (Root.Server.report: blocked or
        # next: manager wakes it, done/fyi wait as polianka.report cards for its next wake); a
        # sub-manager parent gets done/blocked as a follow_up, fyi stays a card on the hub
        routed =
          cond do
            reason == "message" -> deliver(ctx, parent, "steer", msg)
            root_report(ctx, parent, me, reason, body, a["next"]) -> {:ok, :queued}
            reason == "fyi" -> {:ok, :recorded}
            true -> deliver(ctx, parent, "follow_up", msg)
          end
        case routed do
          {:ok, _} when reason == "message" ->
            p = %{"node" => parent, "from" => ctx.session, "actor" => "agent", "text" => body, "reason" => reason, "turn_kind" => a["turn_kind"]}
            ok([ev(ctx, 0, "input.received", p, body)],
               "Sent to #{pname}; it will act on it and reply with hub_send if needed. Don't wait or poll; continue other work or end your turn.",
               %{"to" => parent, "reason" => reason, "routed_to" => pname})
          {:ok, _} ->
            # a report (children.ts report): session.reported, on done report.json + report.snapshot, waiting siblings told
            p = %{"node" => parent, "from" => ctx.session, "actor" => "agent", "text" => body, "reason" => reason, "turn_kind" => a["turn_kind"]}
            evs = [ev(ctx, 0, "input.received", p, body) | report_events(ctx, me, reason, body, 1)]
            ok(evs, "Delivered to #{pname}. Do not wait or poll; continue other work or end your turn.", %{"to" => parent, "reason" => reason, "routed_to" => pname})
          {:error, e} -> {:error, "contact_parent: #{e}"}
        end
    end
  end

  # core records session.stopped and tells each session's edge to stop it quietly
  def build("hub_kill", a, ctx) do
    rec = find_session(ctx, a["id"])
    cond do
      rec == nil -> {:error, "hub_kill: unknown_target #{a["id"]}"}
      not descendant?(ctx, rec["id"]) -> {:error, "hub_kill: not_your_descendant"}
      rec["status"] in ["stopped", "killed"] -> {:error, "hub_kill: already_stopped"}
      rec["status"] == "complete" -> {:error, "hub_kill: already_complete: #{rec["name"]} is marked complete (✔) and not running"}
      claimed = Enum.find([rec | descendants(ctx, rec["id"])], &truthy_claim?/1) ->
        {:error, "hub_kill: #{claimed["name"]} is claimed by Lili (release it first)"}
      true ->
        reason = "killed by #{node_name(ctx, ctx.session)}#{if blank?(a["reason"]), do: "", else: ": #{a["reason"]}"}"
        targets = [rec | Enum.reject(descendants(ctx, rec["id"]), &(&1["status"] in ["stopped", "killed", "complete"]))]
        with :ok <- edge_all(ctx, targets, "kill", &%{"op" => "kill", "session" => &1["id"], "topic" => ctx.topic, "reason" => reason, "quiet" => true}) do
          evs = targets |> Enum.with_index() |> Enum.map(fn {s, i} ->
            on(ev(ctx, i, "session.stopped", %{"actor" => "agent", "reason" => reason, "via" => "tool"}, "stopped #{s["name"]}"), s["id"]) end)
          n = length(targets)
          # G29 (accessrt.ts onKill): withdraw a killed session's open access/start card
          ids = Enum.map(targets, & &1["id"])
          cards = Db.where(ctx.proj, "asks", &(&1["status"] == "open" and &1["irreversible_class"] == "access" and g(&1["access"], "session") in ids))
          evs = evs ++ (cards |> Enum.with_index(n) |> Enum.map(fn {c, i} -> ev(ctx, i, "ask.cancelled", %{"ask" => c["id"], "reason" => "session_killed"}) end))
          ok(evs, "Stopped #{rec["name"]}#{if n > 1, do: " and #{n - 1} descendant(s)", else: ""}.", %{"stopped" => Enum.map(targets, & &1["id"])})
        end
    end
  end

  # hub_session (root.ts:4434): manager only; an agent acts only when Lili's latest words ask (D53)
  def build("hub_session", a, ctx) do
    op = to_string(a["op"] || "")
    rec = find_session(ctx, a["name"] || a["id"])
    human = ctx[:actor] == "human"
    cond do
      op not in ~w(complete reopen archive unarchive) -> {:error, "hub_session: op: complete|reopen|archive|unarchive"}
      not root?(ctx) -> {:error, "hub_session: manager only"}
      rec == nil -> {:error, "hub_session: unknown_target #{a["name"] || ""}"}
      not human and not human_asked?(ctx, @session_words[op]) ->
        Logger.info("hub_session #{op} refused for #{ctx.session}: actor=#{inspect(ctx[:actor])} last_human=#{inspect(ctx[:last_human], limit: 6, printable_limit: 120)} settled=#{inspect(ctx[:last_settled_at])}")
        {:error, "hub_session: " <> if(op == "complete",
          do: "only Lili marks sessions complete — her latest message must ask for it (complete/done/wrap up …); tell her it looks finished and let her decide",
          else: "only Lili #{%{"reopen" => "reopens", "archive" => "archives", "unarchive" => "unarchives"}[op]} sessions — her latest message must ask for it")}
      true -> session_op(op, rec, a, ctx, if(human, do: {"human", "tui"}, else: {"agent", "socket"}))
    end
  end

  # hub_handoff (handoff.ts:261): the note must carry the required headings; core records it
  # (the edge's handoff flow picks up session.handoff)
  def build("hub_handoff", a, ctx) do
    note = to_string(a["note"] || "")
    missing = Enum.reject(@handoff_headings, fn h -> Regex.match?(Regex.compile!("^" <> String.replace(h, " ", "\\s+") <> "\\b", "mi"), note) end)
    me = Lookup.get(ctx, "sessions", ctx.session)
    cond do
      missing != [] -> {:error, "hub_handoff: note is missing headings: #{Enum.join(missing, ", ")}"}
      true ->
        t = Db.get(ctx.proj, "topics", ctx.topic)
        next =
          cond do
            g(t, "presence") == "present" -> "Lili approves the handoff (inbox); keep working until then."
            (g(me, "autonomy_effective") || "assume") == "assume" -> "Lili is away: the handoff proceeds after this turn."
            true -> "Lili is away and autonomy isn't 'assume': it waits for her."
          end
        _ = edge_cmd(ctx, ctx.session, "hnote:" <> ctx.key, %{"op" => "handoff_note", "session" => ctx.session, "topic" => ctx.topic, "note" => note})
        take = note |> String.split("\n") |> Enum.drop_while(&(not Regex.match?(~r/^##\s+Takeaway\b/i, &1))) |> Enum.drop(1) |> Enum.find("", &(String.trim(&1) != "")) |> String.trim()
        ok([ev(ctx, 0, "session.handoff", %{"trigger" => "agent", "state" => "offered", "note" => note}, "handoff offered: #{default(take, node_name(ctx, ctx.session))}")],
           "Handoff note kept. #{next}", %{"state" => "offered"})
    end
  end

  # hub_delegate (root.ts:2858): only in a turn Lili started; written to the topic settings
  def build("hub_delegate", a, ctx) do
    names = (if is_list(a["sessions"]), do: a["sessions"], else: []) |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))
    quote = to_string(a["quote"] || "")
    q = String.downcase(quote)
    folder = g(Db.get(ctx.proj, "topics", ctx.topic), "folder") || ctx.cwd || "/"
    raw = (if is_list(a["extra_paths"]), do: a["extra_paths"], else: []) |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))
    _ = folder
    # delegation.ts:61-64: absolute folders only, >= 3 levels deep, never home or a mount root
    extra = Enum.map(raw, &String.trim_trailing(&1, "/"))
    valid_extra = Polianka.Core.ToolHandler.Starts.routine_roots(raw, System.get_env("HOME"), List.wrap(ctx[:mounts]))
    bad_extra = Enum.reject(extra, &(&1 in valid_extra))
    unquoted =
      Enum.zip(extra, raw) |> Enum.reject(fn {abs, r} ->
        r = String.trim_trailing(r, "/")
        String.contains?(q, String.downcase(abs)) or String.contains?(q, String.downcase(r)) or
          (String.length(Path.basename(abs)) >= 4 and String.contains?(q, String.downcase(Path.basename(abs))))
      end) |> Enum.map(&elem(&1, 0))
    hours = min(168, max(1, num(a["hours"], 24)))
    cond do
      not root?(ctx) -> {:error, "hub_delegate: hub_delegate is the manager's tool"}
      ctx[:actor] != "human" and not human_asked?(ctx, ~r/\S/) -> {:error, "hub_delegate: delegation is only created in a turn Lili started (she must say it to you). Next: ask her to tap \"Let the manager decide these\" on a card or in the topic settings."}
      length(names) > 20 -> {:error, "hub_delegate: delegation.sessions: up to 20 session names"}
      not (is_nil(a["extra_paths"]) or is_list(a["extra_paths"])) or length(raw) > 10 -> {:error, "hub_delegate: delegation.extra_paths: up to 10 absolute folders"}
      bad_extra != [] -> {:error, "hub_delegate: delegation.extra_paths: #{hd(bad_extra)} must be an absolute folder at least 3 levels deep (no .., globs, ~, home or a mount root)"}
      names == [] -> {:error, "hub_delegate: sessions: the names of the sessions she named (a topic-wide delegation is set by her in Settings)"}
      (unknown = Enum.reject(names, &find_session(ctx, &1))) != [] -> {:error, "hub_delegate: unknown session(s): #{Enum.join(unknown, ", ")}"}
      unquoted != [] -> {:error, "hub_delegate: extra_paths: her quote must mention #{Enum.join(unquoted, ", ")} (a path she did not name is never added). Ask her which folders she means, then pass her words in quote."}
      a["jobs"] == true and not Regex.match?(~r/\b(jobs?|cluster|background)\b/i, quote) -> {:error, "hub_delegate: jobs: her quote must mention jobs (background/cluster) for the delegation to cover them. Ask her, then pass her words in quote."}
      Enum.reject(List.wrap(a["classes"]), &(&1 in @delegable ++ @optional_classes)) != [] -> {:error, "hub_delegate: delegation.classes: any of #{Enum.join(@delegable ++ @optional_classes, ", ")}"}
      true ->
        now = ms(ctx.ts)
        classes = if is_list(a["classes"]) and a["classes"] != [], do: a["classes"], else: @delegable
        d =
          %{"id" => "D" <> String.downcase(Integer.to_string(div(now, 1000), 36)), "classes" => Enum.filter(classes, &(&1 in @delegable)),
            "include" => Enum.filter(classes, &(&1 in @optional_classes)), "until" => iso(now + trunc_h(hours) ), "created_at" => ctx.ts,
            "by" => "human", "via" => "chat", "sessions" => Enum.uniq(names)}
          |> put_if("quote", if(quote != "", do: String.slice(quote, 0, 300)))
          |> put_if("extra_paths", if(extra != [], do: Enum.uniq(extra)))
          |> put_if("jobs", if(a["jobs"] == true, do: true))
        from = g(g(Db.get(ctx.proj, "topics", ctx.topic), "settings"), "delegation")
        ok([ev(ctx, 0, "topic.settings_changed", %{"patch" => %{"delegation" => d}, "actor" => "human", "via" => "chat", "from" => %{"delegation" => from}}, "delegation #{d["id"]} for #{Enum.join(names, ", ")}")],
           "Delegation #{d["id"]} is on for #{Enum.join(names, ", ")} until #{d["until"]} (#{fmt_h(hours)} h#{if extra != [], do: "; extra paths #{Enum.join(d["extra_paths"], ", ")}", else: ""}#{if d["jobs"], do: "; jobs", else: ""}). Answer their cards with hub_approve{for: \"<session>\", option}; the bounds are checked in code and anything outside stays Lili's. She sees a chip with Undo.",
           %{"delegation" => d["id"], "sessions" => names, "until" => d["until"]})
    end
  end

  # hub_approve (root.ts:2883, guards/delegation.ts checkDelegated): the manager answers a
  # routine card under Lili's delegation; anything outside the bounds stays hers
  def build("hub_approve", a, ctx) do
    option = to_string(a["option"] || "")
    with :ok <- (if root?(ctx), do: :ok, else: {:error, "hub_approve: hub_approve is the manager's tool"}),
         {:ok, id} <- approve_target(a, ctx),
         ask when is_map(ask) <- Lookup.get(ctx, "asks", id) || {:error, "hub_approve: unknown ask #{id}"},
         {:ok, chk, d} <- approve_check(ask, option, ctx) do
      sess = (chk.session && Lookup.get(ctx, "sessions", chk.session)) || (g(ask["access"], "session_name") && find_session(ctx, ask["access"]["session_name"]))
      sid2 = g(sess, "id") || chk.session
      sname = g(sess, "name") || g(ask["access"], "session_name") || node_name(ctx, ask["session"] || ask["node"])
      what = if option in ~w(reject deny cancel), do: "declined", else: "approved"
      summary =
        case chk.kind do
          "start" -> "start of #{sname}"
          "request" -> "#{sname}'s access request"
          "gate" -> "#{chk.class}: #{trunc(to_string(g(ask["gate"], "allows") || ask["takeaway"] || ""), 100)}"
          k -> to_string(ask["takeaway"] || k)
        end
      prev = if chk.kind == "request", do: g(ask["access"], "current")
      undo =
        cond do
          what == "declined" -> nil
          chk.kind == "start" and sid2 -> %{"op" => "kill", "args" => %{"node" => sid2}, "label" => "Undo: stop the session"}
          chk.kind == "request" and sid2 && prev -> %{"op" => "set_access", "args" => %{"node" => sid2, "access" => prev}, "label" => "Undo: restore the previous access"}
          true -> nil
        end
      asker = ask["session"] || ask["node"]
      cmd = %{"op" => "answer_ask", "session" => asker, "topic" => ctx.topic, "ask" => id, "option" => option, "args" => %{"actor" => "manager", "via" => "delegation"}}
      with {:ok, _} <- job_answer(ctx, chk, id, option, asker),
           {:ok, how} <- edge_cmd(ctx, asker, "ans:" <> ctx.key, cmd) do
        p = %{"ask" => id, "option" => option, "session" => sid2, "session_name" => sname, "class" => chk.class, "kind" => chk.kind, "summary" => summary,
              "delegated_by" => d["id"], "actor" => "manager", "bounds" => chk.bounds, "undo" => undo, "what" => what}
        evs = [on(ev(ctx, 0, "approval.delegated", p, String.slice("manager #{what} #{summary} #{under(d)}", 0, 120)), asker)]
        # no edge link: the answer is recorded on core alone
        evs = if how == :recorded, do: evs ++ [on(ev(ctx, 1, "ask.answered", %{"ask" => id, "answer" => %{"option" => option}, "actor" => "manager", "via" => "delegation"}), asker)], else: evs
        ok(evs, "#{String.capitalize(what)} #{summary} #{under(d)} (#{chk.bounds}). Lili sees one muted line and can undo it.",
           %{"ask" => id, "option" => option, "delegated_by" => d["id"], "undo" => undo})
      else
        {:error, e} -> {:error, "hub_approve: #{e}"}
      end
    else
      {:error, "hub_approve: " <> _ = e} -> {:error, e}
      {:error, e} -> {:error, "hub_approve: #{e}"}
    end
  end

  # hub_suggest (root.ts:4995, build/suggest.ts fileSuggestion): proposal.created + the
  # dev/suggestions/<id>.md (+ .patch) files written by the caller's edge
  def build("hub_suggest", a, ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    mode = mode_or(g(me, "mode"))
    title = String.trim(to_string(a["title"] || ""))
    errs =
      [if(title == "" or String.length(title) > 120 or String.contains?(title, "\n"), do: "title: one line, at most 120 chars"),
       if(blank?(a["what"]), do: "what: describe the code change"),
       if(blank?(a["why"]), do: "why: say why it should be built"),
       if(not blank?(a["worktree"]) and not blank?(a["patch"]), do: "give either worktree or patch, not both")] |> Enum.reject(&is_nil/1)
    cond do
      not root?(ctx) and mode not in ["research", "studio"] -> {:error, "hub_suggest: wrong_kind: hub_suggest is for research and studio sessions (you are #{mode}); build sessions change code through their spec"}
      errs != [] -> {:error, "hub_suggest: invalid: #{Enum.join(errs, "; ")}"}
      not blank?(a["worktree"]) -> {:error, "hub_suggest: worktree patches are not available on this host yet; pass the diff as patch"}
      true ->
        id = oid(ctx, "pr")
        patch = if blank?(a["patch"]), do: nil, else: (if String.ends_with?(a["patch"], "\n"), do: a["patch"], else: a["patch"] <> "\n")
        md = "dev/suggestions/#{id}.md"
        pp = patch && "dev/suggestions/#{id}.patch"
        stats = patch && patch_stats(patch)
        evidence = Enum.map(List.wrap(a["evidence"]), fn e when is_binary(e) -> %{"ref" => e}; e -> %{"ref" => to_string(e["ref"]), "note" => e["note"]} end)
        body = %{"title" => title, "what" => String.trim(a["what"]), "why" => String.trim(a["why"]), "evidence" => evidence, "path" => md, "patch_path" => pp,
                 "patch_stats" => stats, "patch" => patch && byte_size(patch) <= 256 * 1024 && patch || nil, "patch_truncated" => !!(patch && byte_size(patch) > 256 * 1024),
                 "worktree" => nil, "base_commit" => nil, "from_node" => ctx.session, "mode" => mode, "graduated_from" => a["graduated_from"]}
        files = [%{"path" => md, "text" => render_suggestion(id, body, ctx.ts)}] ++ if(patch, do: [%{"path" => pp, "text" => patch}], else: [])
        root = g(Db.get(ctx.proj, "topics", ctx.topic), "folder") || ctx.cwd
        cmd = %{"op" => "write_files", "session" => ctx.session, "topic" => ctx.topic, "root" => root, "files" => files}
        case edge_cmd(ctx, ctx.session, "sug:" <> ctx.key, cmd) do
          {:ok, _} ->
            ok([ev(ctx, 0, "proposal.created", %{"proposal" => id, "kind" => "build_suggestion", "body" => body}, "build suggestion: #{title}")],
               "Build suggestion #{id} filed (#{md}#{if pp, do: ", patch #{pp}", else: ""}). Lili decides whether to build it.",
               %{"proposal" => id, "path" => md, "patch_path" => pp})
          {:error, e} -> {:error, "hub_suggest: #{e}"}
        end
    end
  end

  # ledger (ledger.ts append/supersede)
  def build("ledger_append", a, ctx) do
    cond do
      a["type"] not in @ledger_types -> {:error, "ledger_append: type must be one of #{Enum.join(@ledger_types, ", ")}"}
      blank?(a["text"]) -> {:error, "ledger_append: text is required"}
      true ->
        active = Lookup.active_ledger(ctx)

        case Polianka.Root.Ledger.duplicate_of(active, a["type"], a["text"]) do
          {:duplicate, id} -> ok([], "Ledger: duplicate of #{id}; not recorded.", %{"id" => id, "duplicate" => true})
          near ->
            e = ledger_entry(ctx, oid(ctx, "L"), Map.take(a, ~w(type text body level tags links thread pinned scope source_msg fields)))
            warn = with {:near, id, _} <- near, do: " (similar to #{id}; consider ledger_supersede)", else: (_ -> "")
            ok([ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "#{e["type"]} #{e["id"]}: #{e["text"]}")],
               "Ledger #{e["type"]} #{e["id"]} recorded.#{warn}", %{"id" => e["id"]})
        end
    end
  end

  def build("ledger_supersede", a, ctx) do
    old = Lookup.get(ctx, "ledger_entries", a["id"])

    cond do
      old == nil -> {:error, "ledger_supersede: unknown entry #{a["id"]}"}
      old["status"] != "active" -> {:error, "ledger_supersede: #{a["id"]} is #{old["status"]}"}
      true ->
        new = Map.merge(%{"type" => old["type"], "tags" => old["tags"], "thread" => old["thread"]}, a["entry"] || %{})
        e = ledger_entry(ctx, oid(ctx, "L"), Map.merge(new, %{"supersedes" => a["id"], "supersede_reason" => a["reason"]}))
        ok([ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "#{e["type"]} #{e["id"]}: #{e["text"]}")],
           "Ledger #{e["id"]} supersedes #{a["id"]}.", %{"id" => e["id"], "supersedes" => a["id"]})
    end
  end

  def build("hub_rule", a, ctx) do
    if blank?(a["text"]) do
      {:error, "hub_rule: text is required"}
    else
      e = ledger_entry(ctx, oid(ctx, "L"), %{"type" => "policy", "text" => a["text"], "level" => a["level"], "why" => a["why"],
            "scope" => if(a["modes"], do: %{"modes" => a["modes"]}), "fields" => %{"role" => "rule", "source_ref" => a["source_ref"]}})
      ok([ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "policy #{e["id"]}: #{e["text"]}")], "Rule #{e["id"]} recorded.", %{"id" => e["id"]})
    end
  end

  def build("ledger_query", a, ctx) do
    rows =
      Db.where(ctx.proj, "ledger_entries", fn e -> e["topic"] == ctx.topic end)
      |> filter_in("type", a["types"])
      |> filter_in("status", a["status"] && List.wrap(a["status"]) || ["active"])
      |> Enum.filter(fn e -> a["tags"] == nil or Enum.any?(List.wrap(a["tags"]), &(&1 in (e["tags"] || []))) end)
      |> Enum.filter(fn e -> a["text"] == nil or String.contains?(String.downcase(e["text"] || ""), String.downcase(a["text"])) end)
      |> Enum.filter(fn e -> a["ids"] == nil or e["id"] in a["ids"] end)
      |> Enum.filter(fn e -> a["thread"] == nil or e["thread"] == a["thread"] end)
      |> Enum.filter(fn e -> a["pinned"] == nil or (e["pinned"] == 1) == a["pinned"] end)
      |> Enum.sort_by(& &1["event_rowid"])
      |> Enum.take(-(a["limit"] || 50))
      |> Enum.map(&Map.take(&1, ~w(id type text status thread tags pinned ts)))

    ok([], rows |> Enum.map(&"#{&1["id"]} [#{&1["type"]}] #{&1["text"]}") |> Enum.join("\n") |> default("(no entries)"), %{"entries" => rows})
  end

  # watches (watches.ts register/unregister)
  def build("hub_watch", a, ctx) do
    if blank?(a["name"]) or a["check"] == nil do
      {:error, "hub_watch: name and check are required"}
    else
      id = oid(ctx, "w")
      w = %{"id" => id, "owner" => ctx.session, "name" => a["name"], "title" => a["title"], "spec" => Map.put(a, "cwd", a["cwd"] || ctx.cwd),
            "state" => "armed", "guard" => a["guard"] || "jobs", "created_at" => ctx.ts}
      ok([ev(ctx, 0, "watch.registered", w, "watch #{a["name"]}"), ev(ctx, 1, "session.status", %{"status_detail" => "watch #{id} #{a["name"]}"})],
         "Watch #{id} (#{a["name"]}) armed. You will be woken when it fires.", %{"id" => id})
    end
  end

  def build("hub_unwatch", a, ctx) do
    w = Lookup.get(ctx, "watches", a["id"])

    cond do
      w == nil or w["state"] == "removed" -> {:error, "hub_unwatch: unknown watch #{a["id"]}"}
      w["owner"] != ctx.session and not descendant?(ctx, w["owner"]) -> {:error, "hub_unwatch: not your watch"}
      true -> ok([ev(ctx, 0, "watch.removed", %{"watch" => w["id"], "reason" => a["reason"] || "removed by its owner"})], "Watch #{w["name"]} removed.", %{"ok" => true})
    end
  end

  def build("hub_watches", a, ctx) do
    if a["reset_guard"] not in [nil, "", false] do
      {:error, "hub_watches: reset_guard is handled by the edge Watches"}
    else
      ws = Db.where(ctx.proj, "watches", &(&1["topic"] == ctx.topic and (a["all"] == true or &1["state"] not in ["removed", "done", "failed"])))
           |> Enum.sort_by(& &1["id"])
      ok([], ws |> Enum.map(&"#{&1["id"]} #{&1["name"]} [#{&1["state"]}]") |> Enum.join("\n") |> default("No watches."), %{"count" => length(ws)})
    end
  end

  # intents (root.ts intent_begin/intent_end)
  def build("intent_begin", a, ctx) do
    action = if a["action"] in ~w(compute_submit download upload publish data_delete custom), do: a["action"], else: "custom"
    det = a["details"] || %{}
    det = Map.put_new(det, "summary", trunc(det["cmd"] || action, 120))
    id = oid(ctx, "i")
    ok([ev(ctx, 0, "intent.recorded", %{"id" => id, "node" => ctx.session, "action" => action, "auto" => false, "details" => det, "ts" => ctx.ts})],
       "Intent #{id} recorded. Call intent_end({id:\"#{id}\", outcome}) when it completes.", %{"id" => id})
  end

  def build("intent_end", a, ctx) do
    rec = Lookup.get(ctx, "intents", a["id"])

    cond do
      rec == nil -> {:error, "intent_end: unknown intent #{a["id"]}"}
      rec["node"] != ctx.session and not root?(ctx) -> {:error, "intent_end: only the session that began it (or the manager) may end it"}
      a["outcome"] not in ~w(ok failed launched) -> {:error, "intent_end: outcome: ok | failed | launched"}
      true ->
        p = %{"intent" => rec["id"], "outcome" => a["outcome"], "evidence" => a["evidence"], "extracted" => a["extracted"] || %{}}
        ok([ev(ctx, 0, "intent.completed", p)], "Intent #{rec["id"]} #{a["outcome"]}.", %{"ok" => true})
    end
  end

  # C35 (reports.ts noteCommit): a git commit the session made joins its report's commits block,
  # a minor update (no new revision); already listed, or no report / block room: nothing
  def build("report_update", %{"commit" => %{"sha" => sha} = c}, ctx) when is_binary(sha) do
    cur = Db.get(ctx.proj, "reports", ctx.session)
    short = String.slice(sha, 0, 7)
    msg = trunc(to_string(c["msg"] || ""), 200)
    doc = cur && cur["report"]
    blocks = (doc && doc["blocks"]) || []
    blk = Enum.find(blocks, &(&1["kind"] == "commits"))
    said = Enum.any?(List.wrap(blk && blk["items"]), fn
      i when is_binary(i) -> String.contains?(i, short)
      i -> String.contains?("#{i["sha"]} #{i["msg"]}", short)
    end)
    cond do
      not Regex.match?(~r/^[0-9a-f]{7,40}$/, sha) -> {:error, "report_update: bad commit sha"}
      doc == nil or said or (blk == nil and length(blocks) >= 24) -> ok([], "Commit #{short} already noted.", %{"noted" => false})
      true ->
        rev = cur["rev"] || doc["rev"] || 0
        blk = blk || %{"id" => "commits", "kind" => "commits", "rev" => rev, "items" => []}
        blk = Map.put(blk, "items", List.wrap(blk["items"]) ++ [%{"sha" => short, "msg" => msg}])
        doc = doc |> put_block(blk, blk["rev"] || rev) |> Map.put("updated_at", ctx.ts)
        p = %{"session" => ctx.session, "rev" => rev, "minor" => true, "ops" => [%{"op" => "set", "id" => blk["id"], "kind" => "commits"}],
              "diff_line" => "commits changed", "changed_blocks" => [blk["id"]], "figure_ids" => [], "report" => doc}
        ok([ev(ctx, 0, "report.updated", p, "commits changed")], "Commit #{short} noted.", %{"noted" => true})
    end
  end

  # report_update (reports.ts update): validated ops → a new report revision with its diff line and outline
  def build("report_update", a, ctx) do
    cur = Db.get(ctx.proj, "reports", ctx.session)
    mine = fn t -> Db.where(ctx.proj, t, &(&1["node"] == ctx.session)) |> MapSet.new(& &1["id"]) end
    own = %{posts: mine.("posts"), results: mine.("results")}

    case Report.update(cur && cur["report"], ctx.session, a, own, ctx.ts, upload: &upload_attachment(ctx, &1)) do
      {:error, msg} -> {:error, msg}
      {:ok, %{changed?: false} = r} ->
        ok([], Enum.join(["report v#{r.rev} · no change" | r.notes] ++ [Report.outline(r.doc)], "\n"), %{"rev" => r.rev, "diff_line" => "no change", "changed_blocks" => [], "dropped" => r.notes})

      {:ok, r} ->
        note = if is_binary(a["note"]) and a["note"] != "", do: String.slice(a["note"], 0, 600)
        p = %{"session" => ctx.session, "rev" => r.rev, "minor" => false, "ops" => r.ops, "diff_line" => r.diff_line,
              "changed_blocks" => r.changed_blocks, "figure_ids" => figure_ids(r.doc, r.rev), "note" => note, "report" => r.doc}
        d = %{"rev" => r.rev, "diff_line" => r.diff_line, "changed_blocks" => r.changed_blocks}
        d = if r.notes != [], do: Map.put(d, "dropped", r.notes), else: d
        text = Enum.join(["report v#{r.rev} · #{r.diff_line}" | r.notes] ++ [Report.outline(r.doc)], "\n")
        ok([ev(ctx, 0, "report.updated", p, String.slice("report v#{r.rev} · #{r.diff_line}", 0, 200))], text, d)
    end
  end

  def build("hub_result_update", a, ctx) do
    case Lookup.get(ctx, "results", a["result"]) do
      nil -> {:error, "hub_result_update: unknown result #{a["result"]}"}
      r ->
        patch = Map.take(a, ~w(key series thread)) |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()
        if patch == %{}, do: {:error, "hub_result_update: nothing to change"},
          else: ok([ev(ctx, 0, "result.updated", %{"result" => r["id"], "patch" => patch, "reason" => a["reason"]})], "Result #{r["id"]} updated.", %{"result" => r["id"], "patch" => patch})
    end
  end

  def build("hub_results", a, ctx) do
    rs = Db.where(ctx.proj, "results", &(&1["topic"] == ctx.topic))
         |> filter_in("status", a["status"] && List.wrap(a["status"]))
         |> Enum.filter(&(a["key"] == nil or (&1["key"] == 1) == a["key"]))
         |> Enum.filter(&(a["series"] == nil or &1["series"] == a["series"]))
         |> Enum.sort_by(& &1["created_at"]) |> Enum.take(-(a["limit"] || 20))
         |> Enum.map(&Map.take(&1, ~w(id claim key status series thread)))
    ok([], rs |> Enum.map(&"#{&1["id"]} [#{&1["status"]}] #{&1["claim"]}") |> Enum.join("\n") |> default("No results."), %{"results" => rs})
  end

  def build("hub_list", a, ctx) do
    ss = Db.where(ctx.proj, "sessions", &(&1["topic"] == ctx.topic))
    ss = if a["scope"] in ["children", nil], do: Enum.filter(ss, &(&1["parent"] == ctx.session)), else: ss
    jobs = live_jobs(ctx)
    ss = ss |> Enum.sort_by(& &1["id"]) |> Enum.map(&(Map.take(&1, ~w(id name status status_detail parent)) |> Map.put("jobs", Map.get(jobs, &1["id"], []))))
    line = fn x ->
      js = Enum.map_join(x["jobs"], ", ", &"#{&1["name"]} (#{&1["status"]})")
      "#{x["name"]} (#{x["id"]}) #{status_text(x)}" <> if(js == "", do: "", else: " · jobs: " <> js)
    end
    ok([], ss |> Enum.map(line) |> Enum.join("\n") |> default("No sessions."), %{"sessions" => ss})
  end

  # hub_view_cookie: a ≤1 h read-only `_polianka_elixir` cookie for this session's own look at the
  # live hub (playwright scripts read PE_COOKIE); PoliankaWeb.ViewOnly refuses every write with it.
  # The audit event never carries the cookie itself.
  def build("hub_view_cookie", a, ctx) do
    now = System.os_time(:second)
    mins = a["minutes"]
    mins = if is_integer(mins) and mins > 0, do: min(mins, 60), else: 60

    case safe_mint(ctx.session, now + mins * 60, now) do
      {:ok, c} ->
        Logger.info("view_cookie.issued viewer=#{ctx.session} topic=#{ctx.topic} exp=#{c["expires_at"]}")
        p = %{"viewer" => ctx.session, "topic" => ctx.topic, "exp" => c["exp"], "expires_at" => c["expires_at"], "read_only" => true}

        ok([ev(ctx, 0, "view_cookie.issued", p, "read-only hub view until #{c["expires_at"]}")],
           "Read-only hub view cookie (until #{c["expires_at"]}, GET only; writes answer \"read-only view\").\n" <>
             "export PE_COOKIE='#{c["cookie"]}' PE_BASE='#{c["base_url"]}'\n" <>
             "cookie name #{c["name"]}; scripts/live_ui_check.sh, click_check.py, overlap_check.py, broken_images.py read PE_COOKIE.",
           c)

      {:error, e} ->
        {:error, "hub_view_cookie: #{e}"}
    end
  end

  # hub_access: the one enforced access record, read-only (the same data the prompt line, the
  # sandbox and hub_access_request's judge use)
  def build("hub_access", _a, ctx) do
    case Lookup.get(ctx, "sessions", ctx.session) do
      nil ->
        {:error, "hub_access: unknown session #{ctx.session}"}

      me ->
        rec = Polianka.Access.of_row(Map.put(me, "access", current_access(me)))
        v = Polianka.Access.view(rec)
        w = Enum.map_join(v["writable"], "\n", &"  #{&1["path"]}#{if &1["delete"], do: "", else: " (no delete)"}")
        masked = if v["masked"] == [], do: "none", else: Enum.join(Enum.take(v["masked"], 12), ", ") <> if(length(v["masked"]) > 12, do: ", … (#{length(v["masked"])})", else: "")
        ro = if v["read_only"] == [], do: "none", else: Enum.join(v["read_only"], ", ")
        routes = Enum.map_join(v["routes"], "\n", &"  #{&1["name"]}: #{&1["for"]}\n    #{&1["call"]}")

        ok([], "Your access (source: #{v["source"]}; cwd #{v["cwd"]}):\nWritable:\n#{w}\n" <>
             "Private /tmp: #{v["tmp"] || "no"}\nRead-only overlays: #{ro}\nMasked (secrets, unreadable): #{masked}\n" <>
             "Network: #{v["network"]} · commits: #{v["commit"]} · jobs: #{v["jobs"]}\nRoutes:\n#{routes}\n" <>
             "Anything listed as writable needs no request. If a write there still fails, it is a polianka bug: tell the manager, don't work around it.",
           v)
    end
  end

  def build(tool, _a, _ctx), do: {:error, "unknown tool #{tool}"}

  defp safe_mint(viewer, exp, now) when is_binary(viewer) do
    {:ok, PoliankaWeb.ViewOnly.mint(viewer, exp, now)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp safe_mint(_, _, _), do: {:error, "no session id"}

  @live_job ~w(running idle queued spawned starting working waiting)
  # session id -> live job rows (swarm workers, bg tasks, sub-agents) from the projection's subagents table,
  # the same rows the hub's jobs view shows
  @doc false
  def live_jobs(ctx) do
    Db.where(ctx.proj, "subagents", &(&1["topic"] in [nil, ctx.topic] and &1["deleted"] in [0, nil, false] and to_string(&1["status"]) in @live_job))
    |> Enum.group_by(&(&1["node"] || &1["session"]))
    # a finished session's leftover rows (its host stopped before retiring them) are not live work
    |> Enum.reject(fn {node, _} -> to_string(g(Lookup.get(ctx, "sessions", node), "status")) in ~w(complete completed stopped killed archived) end)
    |> Map.new(fn {node, rs} ->
      {node, rs |> Enum.sort_by(&to_string(&1["id"])) |> Enum.map(&job_row/1)}
    end)
  end

  defp job_row(r) do
    id = to_string(r["id"])
    name = r["name"] || r["label"] || swarm_name(id) || id
    task = r["task_label"] || r["task"]
    %{"id" => id, "kind" => r["kind"], "status" => to_string(r["status"]),
      "name" => if(is_binary(task) and task != "" and task != name, do: "#{name} · #{String.slice(task, 0, 60)}", else: name)}
  end

  defp swarm_name("swarm:session_" <> rest) do
    case Regex.run(~r/^([a-z][a-z0-9-]*)_\d+_[0-9a-f]+$/, rest) do
      [_, n] -> n
      _ -> nil
    end
  end

  defp swarm_name(_), do: nil

  defp build_ask(a, ctx) do
    id = oid(ctx, "a")

    ask =
      a
      |> Map.take(~w(kind takeaway body options questions allow_partial recommended evidence irreversible_class
                     blocking meanwhile allow_free_text supersedes unblocks reversible files risk))
      |> Map.merge(%{"id" => id, "node" => ctx.session, "session" => ctx.session, "status" => "open", "created_at" => ctx.ts})
      |> Map.put_new("kind", "question")
      # the hub_ask tool call this card came from (bugs.md #6): never a pending jcode ask
      |> then(fn x -> if is_binary(ctx[:call_id]), do: Map.put(x, "call_id", ctx[:call_id]), else: x end)
      |> Map.put_new("blocking", true)

    events = [ev(ctx, 0, "ask.created", ask, a["takeaway"])]

    events =
      if a["supersedes"] && open_ask?(ctx, a["supersedes"]),
        do: [ev(ctx, 1, "ask.cancelled", %{"ask" => a["supersedes"], "reason" => "superseded by #{id}"}) | events],
        else: events

    blocking = ask["blocking"] != false

    ok(events, "Ask #{id} is open#{if blocking, do: " (blocking): end your turn; the answer arrives as a message", else: "; carry on meanwhile"}.",
       %{"ask" => id, "blocking" => blocking})
  end

  # R25 (asks.ts validateAsk/create): open-ask cap, question cap, agent irreversible classes
  @agent_irreversible ~w(data_delete publish upload)
  @reserved_irreversible %{"build_spec" => "hub_spec", "fix_diff" => "hub_fix", "treevee_launch" => "hub_treevee",
    "access" => "hub_access_request", "action" => "hub_action", "gate" => "the guard", "start" => "hub_spawn"}
  def max_open_asks, do: 6
  def max_questions, do: 8

  def ask_errors(a, ctx) do
    irr = a["irreversible_class"]
    open = Db.where(ctx.proj, "asks", &(&1["session"] == ctx.session and &1["status"] == "open")) |> length()
    qs = a["questions"]
    [
      open >= max_open_asks() && "too_many_open_asks: resolve or cancel some (hub_ask_cancel)",
      is_binary(irr) and Map.has_key?(@reserved_irreversible, irr) && "irreversible_class: #{irr} asks are created by #{@reserved_irreversible[irr]}",
      is_binary(irr) and not Map.has_key?(@reserved_irreversible, irr) and irr not in @agent_irreversible && "irreversible_class: unknown class #{irr}",
      a["action"] != nil and irr not in @agent_irreversible && "action: only for data_delete, publish or upload",
      qs != nil and not is_list(qs) && "questions: an array of {id, question, options[], recommended?}",
      is_list(qs) and (length(qs) < 1 or length(qs) > max_questions()) && "questions: give 1-#{max_questions()} questions",
      qs != nil and is_binary(irr) && "questions: an irreversible_class ask is a single question"
    ]
    |> Enum.filter(&is_binary/1)
    |> Kernel.++(ask_shape_errors(a))
  end

  # TS asks.ts validateAsk/normalizeQuestions: every failed rule at once, so the agent fixes it in one go
  defp ask_shape_errors(a) do
    kind = if a["kind"] == "review", do: "review", else: "question"
    tk = if is_binary(a["takeaway"]), do: String.trim(a["takeaway"]), else: ""
    irr = a["irreversible_class"]
    qs = a["questions"]
    allow = Map.get(a, "allow_free_text", true) not in [false, nil]
    opts = ask_options(a["options"])
    opts = if kind == "review" and opts == [], do: [%{"id" => "approve"}, %{"id" => "edit"}, %{"id" => "reject"}], else: opts
    max_opts = if is_binary(irr), do: 8, else: 5
    blocking = Map.get(a, "blocking", is_binary(irr))
    mw = if is_binary(a["meanwhile"]), do: String.trim(a["meanwhile"]), else: ""
    rec = a["recommended"]
    top =
      if qs != nil do
        [kind == "review" && "questions: not for review asks",
         is_list(a["options"]) and a["options"] != [] && "options: put the options inside questions[], not beside them"]
      else
        [opts == [] and not allow && "options: give 2-5 options, each with its consequence (or allow_free_text)",
         length(opts) > max_opts && "options: give 2-#{max_opts} options, each with its consequence",
         not uniq?(opts) && "options: option ids must be unique",
         kind == "question" and rec != nil and not Enum.any?(opts, &(&1["id"] == to_string(rec))) &&
           "recommended: pick one option id; you'll proceed with it if Lili is away",
         # R13: every ask carries a recommendation (it goes ahead with it after 10 min unless irreversible)
         kind == "question" and opts != [] and rec in [nil, ""] &&
           "recommended: required; pick the option you'd take (after 10 min without an answer you go ahead with it, unless irreversible)"]
      end
    [(tk == "" or String.length(tk) > 120 or String.contains?(tk, "\n")) &&
       "takeaway: state the decision in one line of at most 120 chars, e.g. \"Drop pair-r24m labels from training?\"",
     is_binary(a["body"]) and String.length(a["body"]) > 4000 && "body: at most 4000 chars",
     is_list(a["evidence"]) and length(a["evidence"]) > 6 && "evidence: at most 6 attachments",
     blocking not in [false, nil] and mw == "" && "meanwhile: say what you'll do while waiting (or \"nothing else: blocked on this\")",
     String.length(mw) > 300 && "meanwhile: at most 300 chars"]
    |> Kernel.++(top)
    |> Kernel.++(if is_list(qs), do: question_errors(qs), else: [])
    |> Enum.filter(&is_binary/1)
  end

  defp question_errors(qs) do
    errs =
      qs
      |> Enum.with_index()
      |> Enum.flat_map(fn {q, i} ->
        q = if is_map(q), do: q, else: %{}
        at = "questions[#{i}]"
        text = if is_binary(q["question"]), do: String.trim(q["question"]), else: ""
        opts = ask_options(q["options"])
        allow = Map.get(q, "allow_free_text", true) not in [false, nil]
        recs = case q["recommended"] do nil -> []; l when is_list(l) -> Enum.map(l, &to_string/1); r -> [to_string(r)] end
        why = if q["why"] != nil, do: String.trim(to_string(q["why"])), else: ""
        [(text == "" or String.length(text) > 300) && "#{at}.question: the question in at most 300 chars",
         opts == [] and not allow && "#{at}.options: give 2-5 options (or allow_free_text)",
         length(opts) > 5 && "#{at}.options: give 2-5 options, each with its consequence",
         not uniq?(opts) && "#{at}.options: option ids must be unique",
         Enum.any?(recs, fn r -> not Enum.any?(opts, &(&1["id"] == r)) end) && "#{at}.recommended: pick option id(s) of this question",
         opts != [] and recs == [] && "#{at}.recommended: required; pick the option you'd take",
         length(recs) > 1 and !q["multi"] && "#{at}.recommended: several only for multi questions",
         String.length(why) > 300 && "#{at}.why: at most 300 chars"]
      end)
    ids = qs |> Enum.with_index(1) |> Enum.map(fn {q, i} -> String.trim(to_string((is_map(q) && q["id"]) || i)) end)
    errs ++ [length(Enum.uniq(ids)) != length(ids) && "questions: question ids must be unique"]
  end

  defp ask_options(raw) when is_list(raw) do
    raw
    |> Enum.with_index(1)
    |> Enum.map(fn
      {o, i} when is_binary(o) -> %{"id" => if(String.length(o) <= 24 and not String.match?(o, ~r/\s/), do: o, else: to_string(i))}
      {o, i} when is_map(o) -> %{"id" => to_string(o["id"] || i)}
      {_, i} -> %{"id" => to_string(i)}
    end)
  end
  defp ask_options(_), do: []

  defp uniq?(opts), do: length(Enum.uniq_by(opts, & &1["id"])) == length(opts)


  # Inside ToolHandler.run the command is stored in the same group commit as the tool's events
  # and pushed after it (one fsync instead of two serial ones). Elsewhere: EdgeCore.command.
  defp command(host, idem, cmd) do
    with store when store != nil <- Process.get(:pk_cmd_store),
         {:new, row, ^store} <- EdgeCore.prepare_command(host, idem, cmd, 86_400_000, edge_core()) do
      Process.put(:pk_cmd_rows, [row | Process.get(:pk_cmd_rows, [])])
      {:ok, :pending}
    else
      nil -> edge_command(host, idem, cmd, 86_400_000)
      {:dup, status} -> {:ok, status}
      {:new, _row, _other} -> edge_command(host, idem, cmd, 86_400_000)
      other -> other
    end
  end

  # A command to a host's edge link can take as long as its timeout (a spawn: minutes). It runs in
  # the io task, so the tool handler keeps serving other sessions meanwhile; a retry joins the wait.
  defp edge_command(host, idem, cmd, timeout) do
    io({:edge_cmd, host, idem}, {:error, "host #{host} did not answer the command"},
      fn -> EdgeCore.command(host, idem, cmd, timeout, edge_core()) end, timeout + 5_000)
  end

  # The link table is a call into the edge link; io keeps the handler free while it answers.
  defp edge_list do
    io({:edge_list}, {:error, :link_unavailable}, fn -> EdgeCore.edges(edge_core()) end, 10_000)
  end

  # The home edge of a session: a call into the edge link, answered by the io task like edge_list.
  defp edge_owner(sid) do
    io({:edge_owner, sid}, nil, fn -> EdgeCore.owner(sid, edge_core()) end, 10_000)
  end

  defp deliver(ctx, sid, as, msg) do
    host = msg_host(ctx, sid)
    if host == nil do
      {:ok, :recorded}
    else
      # actor "agent": a session's message is never Lili's input (no input.received, no naming relay)
      cmd = %{"op" => "rpc", "session" => sid, "topic" => ctx.topic, "actor" => "agent", "from" => ctx[:session_id],
              "rpc" => %{"type" => as, "message" => msg}}
      # durable on core and delivered once; a message waits up to a day for an offline host
      case command(host, "msg:" <> ctx.key, cmd) do
        {:ok, _} -> {:ok, if(edge_up(host) == :ok, do: :delivered, else: :queued)}
        {:error, e} -> {:error, "could not deliver via host #{host}: #{inspect(e)}"}
        other -> {:error, "could not deliver via host #{host}: #{inspect(other)}"}
      end
    end
  end

  defp msg_host(ctx, sid) do
    row = Lookup.get(ctx, "sessions", sid)
    cond do
      is_binary(g(row, "host")) and g(row, "host") != "" -> row["host"]
      not Polianka.Locality.local?(edge_core_name()) -> nil
      is_binary(o = edge_owner(sid)) -> o
      is_binary(ctx[:edge]) -> ctx[:edge]
      true -> nil
    end
  end

  defp ancestor?(ctx, anc, sid, n \\ 0)
  defp ancestor?(_ctx, _anc, nil, _), do: false
  defp ancestor?(_ctx, _anc, _sid, n) when n > 20, do: false
  defp ancestor?(ctx, anc, sid, n) do
    case g(Lookup.get(ctx, "sessions", sid), "parent") do
      ^anc -> true
      p -> ancestor?(ctx, anc, p, n + 1)
    end
  end

  # ------------------------------------------------------------------ lifecycle (root.ts)

  # hub_kill (root.ts:4720): root or an ancestor stops a session and its live descendants;

  # --------------------------------------------------------------------- helpers

  defp post(ctx, a, id) do
    links = a["link_to"] || %{}
    %{
      "id" => id, "node" => ctx.session, "takeaway" => trunc(String.trim(a["takeaway"]), 300), "text" => a["text"],
      "level" => a["level"] || "fyi", "links" => links, "created_at" => ctx.ts,
      "attachments" => Enum.map(List.wrap(a["attachments"]), &attachment/1)
    }
    |> then(fn p -> if a["to_topic"] == true, do: Map.put(p, "to_topic", true), else: p end)
  end

  defp attachment(a) when is_binary(a), do: %{"local_path" => a, "kind" => "file", "name" => Path.basename(a)}
  defp attachment(%{} = a), do: Map.put_new(a, "kind", "file")
  defp attachment(_), do: %{"kind" => "file"}

  # D41: the latest post takeaway rides on session.status
  defp status_note(ctx, n, takeaway),
    do: ev(ctx, n, "session.status", %{"last_post_takeaway" => trunc(takeaway, 200), "last_post_at" => ctx.ts})

  defp ledger_entry(ctx, id, a) do
    a
    |> Enum.reject(fn {_, v} -> v == nil end)
    |> Map.new()
    |> Map.merge(%{"id" => id, "ts" => ctx.ts, "by" => by(ctx), "status" => "active", "topic" => ctx.topic})
    |> Map.put_new("tags", [])
    |> Map.put_new("links", [])
  end

  defp put_block(doc, b, rev) do
    b = Map.put(b, "rev", rev)
    blocks = doc["blocks"] || []
    blocks = if Enum.any?(blocks, &(&1["id"] == b["id"])), do: Enum.map(blocks, &if(&1["id"] == b["id"], do: Map.merge(&1, b), else: &1)), else: blocks ++ [b]
    Map.put(doc, "blocks", blocks)
  end

  @doc false
  # Slow file or cross-process work inside a build. Under the tool handler the first call throws
  # and the handler runs `fun` in its own process, then runs the build again with the answer
  # (cached by `key`; `default` if the work crashed or timed out). Anywhere else it runs inline.
  def io(key, default, fun, timeout_ms \\ nil) do
    case Process.get(:pk_io) do
      nil ->
        fun.()

      %{^key => {:ok, v}} ->
        v

      %{^key => :error} ->
        default

      _ ->
        throw({:pk_io_needed, key, fun, timeout_ms})
    end
  end

  # a figure attachment path (relative to the session cwd) → blob hex; nil keeps the path
  defp upload_attachment(ctx, path) do
    full = if Path.type(path) == :absolute, do: path, else: Path.expand(path, ctx.cwd || File.cwd!())
    io({:upload, full}, nil, fn -> put_attachment(full) end)
  end

  defp put_attachment(full) do
    with {:ok, bytes} <- File.read(full),
         {:ok, sha} <- Polianka.Blobs.put(bytes, store: Polianka.Config.get(:blob_store), mime: MIME.from_path(full), origin: "report") do
      sha
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # a report to the topic's root session goes to its Root.Server wake queue; false: no root server here
  defp root_report(ctx, parent, me, reason, body, next) do
    root = g(Db.get(ctx.proj, "topics", ctx.topic), "root_session")

    with true <- parent == root,
         pid when is_pid(pid) <- Polianka.Locality.root_server(ctx.topic, cross: true) do
      r = %{"session" => ctx.session, "name" => g(me, "name") || ctx.session, "reason" => reason, "takeaway" => trunc(body, 600),
            "next" => if(next == "manager", do: "manager", else: next), "fyi" => reason in ["done", "fyi"]}
      io({:root_report, ctx.session, reason, :erlang.phash2(body)}, false, fn ->
        try do
          Polianka.Root.Server.report(pid, r) == :ok
        catch
          :exit, _ -> false
        end
      end)
    else
      _ -> false
    end
  end

  # No session limit by default (Lili, 22:38Z): only a topic that sets an
  # integer settings.max_live_sessions is limited.
  defp live_limit(ctx) do
    case g(Db.get(ctx.proj, "topics", ctx.topic), "settings") do
      %{"max_live_sessions" => n} when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp live_count(ctx) do
    Db.where(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["status"] not in ["complete", "stopped", "archived"]))
    |> length()
  end

  defp open_ask?(ctx, id), do: g(Lookup.get(ctx, "asks", id), "status") == "open"

  # "manager" is the topic's root session and "parent" the caller's parent, as in TS
  defp find_session(ctx, "manager") do
    root = g(Db.get(ctx.proj, "topics", ctx.topic), "root_session")
    (root && Lookup.get(ctx, "sessions", root)) ||
      Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == "manager"))
  end

  defp find_session(ctx, "parent") do
    case g(Lookup.get(ctx, "sessions", ctx.session), "parent") do
      nil -> Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == "parent"))
      p -> Lookup.get(ctx, "sessions", p)
    end
  end

  defp find_session(ctx, to) when is_binary(to) do
    Lookup.get(ctx, "sessions", to) ||
      Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == to))
  end

  defp find_session(_, _), do: nil

  defp root?(ctx), do: g(Db.get(ctx.proj, "topics", ctx.topic), "root_session") == ctx.session

  defp descendant?(ctx, sid), do: root?(ctx) or descendant?(ctx, sid, 0)
  defp descendant?(_ctx, nil, _), do: false
  defp descendant?(_ctx, _, 20), do: false

  defp descendant?(ctx, sid, n) do
    parent = g(Lookup.get(ctx, "sessions", sid), "parent")
    parent == ctx.session or descendant?(ctx, parent, n + 1)
  end

  # rows of `table` that belong to session `sid`: from the topic that owns the session when tools run per topic
  defp swhere(ctx, table, sid, fun) do
    case Lookup.rows_of_session(ctx, table, sid) do
      rows when is_list(rows) -> Enum.filter(rows, fun)
      _ -> Db.where(ctx.proj, table, fun)
    end
  end

  defp filter_in(rows, _k, nil), do: rows
  defp filter_in(rows, k, vals), do: Enum.filter(rows, &(&1[k] in List.wrap(vals)))
  defp put_if(m, _k, nil), do: m
  defp put_if(m, k, v), do: Map.put(m, k, v)
  defp default("", d), do: d
  defp default(s, _), do: s
  defp g(nil, _), do: nil
  defp g(m, k) when is_map(m), do: m[k]
  defp g(_, _), do: nil

  # explicit `host`, else the caller's own edge (frame edge, else the edge owning the session);
  # nil when there is no edge link (core-only), then the edge that reads the event launches it
  defp spawn_host(a, ctx) do
    cond do
      is_binary(a["host"]) and a["host"] != "" -> a["host"]
      is_binary(ctx[:edge]) -> ctx[:edge]
      not Polianka.Locality.local?(edge_core_name()) -> nil
      true ->
        case edge_owner(ctx.session) do
          e when is_binary(e) -> e
          _ -> nil
        end
    end
  end

  defp edge_up(host) do
    case edge_list() do
      %{^host => %{up: true}} -> :ok
      %{^host => %{up: false, since: t}} -> {:error, "host #{host} is offline since #{iso(t)}"}
      %{} -> {:error, "host #{host} is offline since never (no link from it yet)"}
      {:error, _} -> {:error, "host #{host} is offline since unknown (edge link unavailable)"}
    end
  end

  def edge_core, do: (Polianka.Config.get(:edge_core) || EdgeCore)
  defp edge_core_name do
    case edge_core() do
      a when is_atom(a) -> a
      _ -> EdgeCore
    end
  end

  # ------------------------------------------------------------------ access requests (accessrt.ts)

  def request_options, do: @request_options

  defp access_card(ctx, me, name, cur, add, open, why, meanwhile, route \\ nil) do
    # a still-open request merges into the new one (TS merged_into_new_request)
    {base_add, cancel} =
      if open, do: {merge_add(open["access"]["add"] || %{}, add), [ev(ctx, 2, "ask.cancelled", %{"ask" => open["id"], "reason" => "merged_into_new_request"})]},
        else: {add, []}
    next = merge_access(cur, base_add)
    lines = add_lines(cur, base_add)
    id = oid(ctx, "a")
    meanwhile = if is_binary(meanwhile) and String.trim(meanwhile) != "", do: String.trim(meanwhile)
    access = %{"op" => "request", "session" => ctx.session, "session_name" => name, "mode" => me["mode"], "role" => me["role"],
               "model" => me["model"], "thinking" => me["thinking"], "task" => me["title"], "proposed" => next, "current" => cur,
               "lines" => lines, "add" => base_add, "why" => why, "lines_add" => lines, "widened" => true, "meanwhile" => meanwhile}
    access = if route, do: Map.put(access, "route", route), else: access
    ask = %{"id" => id, "node" => ctx.session, "session" => ctx.session, "status" => "open", "created_at" => ctx.ts,
            "kind" => "question", "takeaway" => "#{name} asks for more access: #{Enum.join(lines, ", ")}",
            "body" => "**#{name}** asks for: #{Enum.join(lines, " · ")}\n\nWhy: #{why}\n\nNow: #{Polianka.Root.Access.access_line(cur)}",
            "options" => @request_options, "blocking" => meanwhile == nil, "meanwhile" => meanwhile || "nothing else: waiting for this",
            "allow_free_text" => false, "irreversible_class" => "access", "auto_assume" => false, "access" => access}
    prop = %{"node" => ctx.session, "session" => ctx.session, "op" => "request", "ask" => id, "access" => next, "current" => cur,
             "add" => base_add, "why" => why, "by" => "agent"}
    evs = [ev(ctx, 0, "ask.created", ask, ask["takeaway"]), ev(ctx, 1, "session.access_proposed", prop, "#{name} asks for access: #{Enum.join(lines, ", ")}")] ++ cancel
    who = if route, do: "is with your manager (it fits Lili's topic access; she sees one muted line)", else: "is with Lili (only she decides)"
    text =
      if meanwhile,
        do: "Access request #{id} #{who}. Continue with: #{meanwhile}. Her answer arrives as a message.",
        else: "Access request #{id} #{who}. End your turn now; the answer arrives as a message (if allowed, after a restart with the new access)."
    ok(evs, text, %{"ask" => id, "lines" => lines, "proposed" => next, "merged" => open && open["id"], "ask_record" => ask})
  end

  # the args as an access delta (TS accepts the fields flat or under `access`)
  # TS 03b5f97 (accessrt.ts:283-299): asking for commits/writes the session already has usually
  # means the sandbox refused them (a read-only .git): tell the manager once, tell the agent to stop
  # asking, and stop the session on a repeat. Kept in memory per (session, add), as TS.
  @noop_table :polianka_access_noops
  defp granted_request(ctx, name, rec, add, cwd, why) do
    line = Polianka.Access.line(rec)
    lines = Polianka.Access.Judge.explain(rec, add, cwd)
    what =
      cond do
        truthy?(add["commit"]) -> "commits"
        Enum.any?(~w(write data_write), &match?([_ | _], add[&1])) -> "these writes"
        true -> nil
      end
    covered = "Already allowed, nothing to request: " <> Enum.join(lines, "; ") <> ". Your enforced access: #{line}."

    if what == nil do
      ok([], covered, %{"noop" => true, "covered" => lines})
    else
      key = {ctx.proj, ctx.session, :erlang.phash2(add)}
      again = noop_seen?(key)
      root = g(Db.get(ctx.proj, "topics", ctx.topic), "root_session")

      if again do
        _ = edge_cmd(ctx, ctx.session, "noopstop:" <> ctx.key, %{"op" => "pause", "session" => ctx.session, "topic" => ctx.topic,
                                                                "reason" => "repeated a request for access it already has (sandbox bug)"})
      else
        Logger.warning("access request for granted #{what} by #{name}: #{why} (likely a sandbox bug)")
        if is_binary(root) and root != ctx.session,
          do: deliver(%{ctx | key: ctx.key <> "noop"}, root, "follow_up",
                      "[polianka] #{name} asked for #{what}, which its enforced access already allows (#{line}): the sandbox blocked it, a polianka bug (why: \"#{trunc(why, 200)}\"). Tell Lili.")
        mark_noop(key)
      end

      ok([], "[polianka access] " <> covered <> " If a write still failed with \"Read-only file system\", the sandbox blocked it: that is a polianka bug, reported to the manager, not something to request. Don't request it again or work around it; continue with other work or report what is blocked.",
         %{"noop" => true, "covered" => lines, "sandbox_bug" => true, "repeated" => again, "terminate" => again})
    end
  end

  # Read-only: the marker is written after the delivery (mark_noop), so a build re-run after an io
  # park sees the same first-time decision instead of its own marker.
  defp noop_seen?(key) do
    ensure_noop_table()
    :ets.lookup(@noop_table, key) != []
  end

  defp mark_noop(key) do
    ensure_noop_table()
    :ets.insert(@noop_table, {key, true})
  end

  defp ensure_noop_table do
    if :ets.whereis(@noop_table) == :undefined do
      try do
        :ets.new(@noop_table, [:named_table, :public, :set])
      rescue
        ArgumentError -> :ok
      end
    end
  end

  # what the topic's open topic grants already add (core grants table), as one access delta
  defp topic_access_now(ctx) do
    ctx.proj
    |> Db.where("grants", &(&1["topic"] == ctx.topic and &1["state"] == "open" and to_string(&1["d12_class"]) == "access"))
    |> Enum.map(&(get_in(&1, ["scope", "access"]) || %{}))
    |> Enum.reduce(%{}, &merge_add(&2, &1))
  end

  # the request fits what Lili's topic grants allow (the union of its open topic access grants, judged
  # like the session's own record) and asks for no broad write; then the manager may answer it
  defp topic_covers?(ctx, me, cur, full, cwd) do
    topic = topic_access_now(ctx)
    topic != %{} and not broad_write?(full) and
      Polianka.Access.Judge.covered?(Polianka.Access.Judge.missing(Polianka.Access.of_row(Map.put(me, "access", merge_access(cur, topic))), full, cwd, cur))
  end

  # "/", "/**", "~", "*" and the like: never granted to a session through the manager
  defp broad_write?(add) do
    (List.wrap(add["write"]) ++ List.wrap(add["data_write"]))
    |> Enum.any?(&(String.trim_trailing(to_string(&1), "/") in ["", "*", "**", "/*", "/**", "~", "~/*", "~/**"]))
  end

  @doc "A card the topic's access routes to the manager (an access request or a job inside Lili's topic grant)."
  def manager_routed?(ask), do: g(ask["access"], "route") == "manager" or ask["route"] == "manager"

  defp topic_access_titles(p) do
    Enum.map(p["write"] || [], &("write " <> Path.basename(String.trim_trailing(&1, "/**")))) ++
      Enum.map(p["data_write"] || [], &("data " <> Path.basename(String.trim_trailing(&1, "/**")))) ++
      if(p["commit"] == true, do: ["commit"], else: []) ++
      if(p["network"], do: ["network #{p["network"]}"], else: []) ++
      if(p["jobs"] == true or (p["job_hosts"] || []) != [], do: ["jobs"], else: [])
  end

  defp access_add(a) do
    src = Enum.reduce(["access", "add"], a, fn k, acc -> if is_map(a[k]), do: Map.merge(acc, a[k]), else: acc end)
    net = case src["network"] do
      n when is_binary(n) -> n
      %{} -> "on"
      _ -> nil
    end
    %{"write" => strs(src["write"]), "data_write" => strs(src["data_write"]), "job_hosts" => strs(src["job_hosts"]),
      "commit" => src["commit"] == true, "jobs" => src["jobs"] == true, "network" => if(Map.has_key?(@net_rank, net), do: net)}
  end

  @access_keys ~w(write data_write commit network jobs job_hosts)
  @wrapper_keys ~w(access add why meanwhile session node intent reason)
  # keys a request names that no sandbox dimension expresses (delete, ssh, a path to unmask...):
  # silently dropping them made the request look covered ("Already allowed", access-v2-fix shape 6)
  defp unknown_access_keys(a) do
    flat = for {k, _} <- a, k not in @wrapper_keys, do: k
    nested = for k <- ["access", "add"], is_map(a[k]), {kk, _} <- a[k], do: kk
    Enum.uniq(flat ++ nested) -- @access_keys
  end

  defp unknown_routes(keys) do
    hints = [
      {~w(delete rm data_delete), "Deleting files: hub_run_approved with class data_delete."},
      {~w(ssh bjobs bsub cluster lsf), "Cluster jobs and ssh: hub_run_approved with class jobs (the allowlisted jobs route); ~/.ssh stays masked in the sandbox."},
      {~w(upload publish push), "Push/upload: hub_run_approved with class publish or upload."}
    ]
    t = for {ks, h} <- hints, Enum.any?(keys, fn k -> Enum.any?(ks, &String.contains?(String.downcase(k), &1)) end), do: h
    Enum.join(if(t == [], do: ["Ask Lili in a hub_ask if you need it."], else: t), " ")
  end

  defp strs(x), do: x |> List.wrap() |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "")) |> Enum.uniq()

  defp current_access(me) do
    base = Polianka.Root.Access.template_for(me["mode"], me["role"])
    if is_map(me["access"]), do: Map.merge(base, me["access"]), else: base
  end

  defp merge_add(x, y) do
    %{"write" => Enum.uniq((x["write"] || []) ++ (y["write"] || [])), "data_write" => Enum.uniq((x["data_write"] || []) ++ (y["data_write"] || [])),
      "job_hosts" => Enum.uniq((x["job_hosts"] || []) ++ (y["job_hosts"] || [])), "commit" => x["commit"] == true or y["commit"] == true,
      "jobs" => x["jobs"] == true or y["jobs"] == true, "network" => wider(x["network"], y["network"])}
  end

  defp wider(nil, b), do: b
  defp wider(a, nil), do: a
  defp wider(a, b), do: if(Map.get(@net_rank, b, 0) > Map.get(@net_rank, a, 0), do: b, else: a)

  @doc "The access after adding `add` to `cur` (lists union, flags OR, the wider network)."
  def merge_access(cur, add) do
    cur
    |> Map.put("write", Enum.uniq((cur["write"] || []) ++ (add["write"] || [])))
    |> Map.put("data_write", Enum.uniq((cur["data_write"] || []) ++ (add["data_write"] || [])))
    |> Map.put("job_hosts", Enum.uniq((cur["job_hosts"] || []) ++ (add["job_hosts"] || [])))
    |> Map.put("commit", cur["commit"] == true or add["commit"] == true)
    |> Map.put("jobs", cur["jobs"] == true or add["jobs"] == true or (add["job_hosts"] || []) != [])
    |> Map.put("network", wider(cur["network"], add["network"]))
  end

  defp add_lines(cur, add) do
    Enum.map((add["write"] || []) -- (cur["write"] || []), &"+ writes #{&1}") ++
      Enum.map((add["data_write"] || []) -- (cur["data_write"] || []), &"+ data #{&1}") ++
      if(add["commit"] == true and cur["commit"] != true, do: ["+ commits"], else: []) ++
      if(add["network"] && wider(cur["network"], add["network"]) != cur["network"], do: ["+ network: #{add["network"]}"], else: []) ++
      if(add["jobs"] == true and cur["jobs"] != true, do: ["+ jobs"], else: []) ++
      Enum.map((add["job_hosts"] || []) -- (cur["job_hosts"] || []), &"+ job host #{&1}")
  end

  @doc """
  Lili answered an access request card (accessrt.ts onAnswer). Returns the texts as TS:
  `{:deny, session_text, manager_text}` or `{:allow, next_access, session_text, manager_text}`
  (`next_access` is the edited access for "edit"). The edge runtime applies an allow (grant,
  restart with the new profile at the turn boundary) and queues `session_text` for after the
  restart; a deny is delivered at once (see `access_answered/5`).
  """
  def access_answer(ask, ans) do
    acc = ask["access"] || %{}
    id = ask["id"]
    name = acc["session_name"] || acc["session"]
    opt = ans["option"] || ans["choice"]
    text = ans["text"]
    lines = Enum.join(acc["lines_add"] || acc["lines"] || [], " · ")
    case opt do
      o when o in ["allow", "edit"] ->
        next = if o == "edit" and is_map(ans["access"]), do: ans["access"], else: acc["proposed"]
        word = if o == "edit", do: "allowed (edited)", else: "allowed"
        line = Polianka.Root.Access.access_line(next || %{})
        {:allow, next,
         "[polianka] access granted: #{line} (applies now). Lili #{word} request #{id}; your sandbox was restarted with it at this tool call. Re-run what was blocked and continue.",
         "[polianka access] Lili allowed #{name}'s access request #{id}: #{line}."}
      _ ->
        quote_ = if is_binary(text) and String.trim(text) != "", do: ": \"#{String.trim(text)}\"", else: ""
        tail = if acc["meanwhile"], do: "", else: " or report what you can't do"
        {:deny,
         "[polianka access] Lili denied your access request #{id} (#{lines})#{quote_}. Don't retry it or work around it; continue without it#{tail}.",
         "[polianka access] Lili denied #{name}'s access request #{id}."}
    end
  end

  @doc """
  The `{:handler, :access, ask, ans}` route for a request card on a native topic: a deny is
  delivered to the session (durable, one per ask) and noted to the manager; an allow returns
  `{:allow, next_access, session_text}` for the edge runtime to apply. Start cards return `:ignore`.
  """
  def access_answered(proj, topic, ask, ans, now) do
    acc = ask["access"] || %{}
    if acc["op"] != "request" do
      :ignore
    else
      key = "acc" <> String.replace(to_string(ask["id"]), ~r/[^A-Za-z0-9]/, "")
      trow = Db.get(proj, "topics", topic)
      host = g(trow, "host")
      ctx = %{proj: proj, topic: topic, ts: now, key: key, session: nil, edge: if(is_binary(host) and host != "", do: host)}
      root = g(trow, "root_session")
      case access_answer(ask, ans) do
        {:deny, stext, mtext} ->
          r = deliver(ctx, acc["session"], "follow_up", stext)
          if is_binary(root), do: deliver(%{ctx | key: key <> "m"}, root, "follow_up", mtext)
          case r do
            {:ok, _} -> {:deny, stext}
            e -> e
          end
        {:allow, next, stext, mtext} ->
          if is_binary(root), do: deliver(%{ctx | key: key <> "m"}, root, "follow_up", mtext)
          {:allow, next, stext}
      end
    end
  end

  # ------------------------------------------------------------------ session reports (children.ts report)

  @doc """
  A session reported (`reason` done | blocked | errored | aborted | ...) outside a tool call, as TS
  children.report at turn settle: the same events as contact_parent's report, for the caller to
  append (`session.reported`, on done `report.snapshot`), report.json written on done, and waiting
  siblings messaged. Idempotent per (session, `key`): pass a stable key such as the turn id.
  """
  def session_report(proj, topic, sid, reason, takeaway, now, key) do
    me = Db.get(proj, "sessions", sid)
    trow = Db.get(proj, "topics", topic)
    host = g(trow, "host")
    ctx = %{proj: proj, topic: topic, ts: now, session: sid, key: "rep" <> String.replace("#{sid}#{key}", ~r/[^A-Za-z0-9]/, ""),
            edge: if(is_binary(host) and host != "", do: host), cwd: nil}
    if me == nil, do: {:error, "unknown session #{sid}"}, else: {:ok, report_events(ctx, me, reason, takeaway, 0)}
  end

  @doc """
  TS ledgerRefreshText (root.ts:4058) after a compaction: the text reminding session `sid` of its
  ledger card and its own report outline; nil for an unknown session.
  """
  def ledger_refresh_text(proj, sid) do
    if Db.get(proj, "sessions", sid) do
      doc = g(Db.get(proj, "reports", sid), "report")
      outline = if is_map(doc), do: Report.outline(doc), else: "(no report yet: start one with report_update)"
      "[polianka ledger_refresh] Context was compacted. Your ledger card is in the polianka_ledger_card section; your task card in <polianka_task>.\n\n" <>
        "Your report (outline; update it with report_update):\n" <> outline
    end
  end

  @doc "Deliver `ledger_refresh_text/2` to `sid` (best effort; `key` makes it once per compaction)."
  def ledger_refresh(proj, topic, sid, key) do
    case ledger_refresh_text(proj, sid) do
      nil -> {:error, :unknown_session}
      text ->
        ctx = %{proj: proj, topic: topic, session_id: nil, key: "lr" <> String.replace("#{sid}#{key}", ~r/[^A-Za-z0-9]/, "")}
        deliver(ctx, sid, "follow_up", text)
    end
  end

  defp report_events(ctx, me, reason, takeaway, n0) do
    sid = me["id"]
    name = me["name"] || sid
    parent = me["parent"] || g(Db.get(ctx.proj, "topics", ctx.topic), "root_session")
    role = me["role"] || "thread"
    scratch = me["scratch_dir"] || if(Polianka.PathSafe.valid_name?(name), do: "dev/sessions/#{name}")
    rj_path = report_file(ctx, scratch)
    snap = if reason == "done", do: swhere(ctx, "report_snapshots", sid, &(&1["session"] == sid)) |> Enum.max_by(&to_string(&1["at"]), fn -> nil end)
    hand = if reason == "done" and rj_path, do: io({:hand_report, rj_path}, nil, fn -> read_hand_report(rj_path) |> fresh_hand(rj_path, snap) end)
    rj =
      cond do
        reason != "done" -> nil
        hand != nil -> hand
        true -> derive_report(ctx, sid, role, takeaway)
      end
    if reason == "done" and hand == nil and rj_path, do: io({:write_report, rj_path}, nil, fn -> write_report(rj_path, rj) end)
    asks = swhere(ctx, "asks", sid, &(&1["status"] == "open" and (&1["session"] == sid or &1["node"] == sid))) |> Enum.map(& &1["id"])
    tk = if reason == "done" and is_map(rj) and is_binary(rj["takeaway"]) and String.trim(rj["takeaway"]) != "", do: rj["takeaway"], else: takeaway
    item = %{"session" => sid, "name" => name, "reason" => reason, "takeaway" => trunc(to_string(takeaway || ""), 8192),
             "report_path" => if(rj != nil, do: "#{scratch}/report.json"),
             "result_ids" => Enum.take((rj && rj["result_ids"]) || session_result_ids(ctx, sid), 6),
             "ask_ids" => asks, "duration_s" => nil, "cost_usd" => me["cost_usd"] || 0, "at" => ctx.ts, "parent" => parent,
             "report_takeaway" => trunc(String.trim(to_string(tk || "")), 800)}
    one = String.replace(to_string(takeaway || ""), ~r/\s+/, " ")
    evs = [on(ev(ctx, n0, "session.reported", item, "#{name} #{reason}: #{one}"), sid)]
    evs = if reason == "done" and rj != nil do
      rev = g(Lookup.get(ctx, "reports", sid), "rev") || 0
      evs ++ [on(ev(ctx, n0 + 1, "report.snapshot", %{"session" => sid, "rev" => rev, "report_json" => augment_report(ctx, sid, rj)}), sid)]
    else
      evs
    end
    if reason == "done", do: notify_dependents(ctx, me, "[polianka] #{name} finished: #{trunc(String.replace(to_string(tk || ""), ~r/\s+/, " "), 200)} — you declared you wait on it.")
    evs
  end

  @doc "Sessions of the topic that declared they wait on `me` (waiting_on by id or name)."
  def dependents(proj, topic, me) do
    Db.where(proj, "sessions", &(&1["topic"] == topic and &1["id"] != me["id"] and &1["status"] not in ["complete", "stopped", "killed", "archived"]))
    |> Enum.filter(fn s ->
      Enum.any?(List.wrap(s["waiting_on"]), fn
        t when is_binary(t) -> t in [me["id"], me["name"]]
        %{} = m -> Enum.any?([m["id"], m["session"], m["target"], m["name"]], &(&1 != nil and &1 in [me["id"], me["name"]]))
        _ -> false
      end)
    end)
  end

  # TS notifyDependents: a sibling message to each session that said it waits on this one
  defp notify_dependents(ctx, me, text) do
    for d <- dependents(ctx.proj, ctx.topic, me), do: deliver(%{ctx | key: ctx.key <> "d" <> String.replace(d["id"], ~r/[^A-Za-z0-9]/, "")}, d["id"], "follow_up", text)
    :ok
  end

  defp report_file(ctx, scratch) do
    folder = g(Db.get(ctx.proj, "topics", ctx.topic), "folder")
    with true <- is_binary(folder) and folder != "" and File.dir?(folder),
         true <- is_binary(scratch) and not String.starts_with?(scratch, "/"),
         {:ok, dir} <- Polianka.PathSafe.normalize(scratch, folder),
         {:ok, base} <- Polianka.PathSafe.normalize(folder),
         true <- dir != base do
      Path.join(dir, "report.json")
    else
      _ -> nil
    end
  end

  # a hand-written report.json (no derived_from) wins on done (TS: fresh this run; core has no run start)
  defp read_hand_report(path) do
    with {:ok, b} <- File.read(path), {:ok, %{} = rj} <- JSON.decode(b), false <- Map.has_key?(rj, "derived_from"), do: rj, else: (_ -> nil)
  end

  # a hand report.json already taken by an earlier done (snapshot at or after its mtime) is stale:
  # the living report wins again
  defp fresh_hand(nil, _, _), do: nil
  defp fresh_hand(hand, _, nil), do: hand
  defp fresh_hand(hand, path, snap) do
    with {:ok, %{mtime: mt}} <- File.stat(path, time: :posix),
         {:ok, at, _} <- DateTime.from_iso8601(to_string(snap["at"])),
         true <- DateTime.to_unix(at) >= mt do
      nil
    else
      _ -> hand
    end
  end

  defp write_report(path, rj) do
    File.mkdir_p(Path.dirname(path))
    tmp = path <> ".tmp#{System.unique_integer([:positive])}"
    with :ok <- File.write(tmp, JSON.encode!(rj)), do: File.rename(tmp, path)
  end

  defp session_result_ids(ctx, sid),
    do: swhere(ctx, "results", sid, &(&1["node"] == sid or &1["session"] == sid)) |> Enum.sort_by(&(&1["created_at"] || "")) |> Enum.map(& &1["id"])

  defp augment_report(ctx, sid, rj), do: if(Map.has_key?(rj, "outputs"), do: rj, else: Map.put(rj, "outputs", outputs_of(ctx, sid)))

  defp outputs_of(ctx, sid) do
    # reports.ts outputsOf: result heads with their supersede chain collapsed under them; posts
    # not tied to a result; asks; actions (intents); commits (the report's commits block)
    by_ts = &Enum.sort_by(&1, fn r -> to_string(r["created_at"] || r["began_at"] || "") end)
    rs = swhere(ctx, "results", sid, &(&1["node"] == sid or &1["session"] == sid)) |> by_ts.()
    by_id = Map.new(rs, &{&1["id"], &1})
    older = fn r ->
      Stream.unfold(r["supersedes"], fn c -> if c && Map.has_key?(by_id, c), do: {c, by_id[c]["supersedes"]} end)
      |> Enum.reduce_while([], fn c, acc -> if c in acc or c == r["id"], do: {:halt, acc}, else: {:cont, acc ++ [c]} end)
    end
    under = rs |> Enum.flat_map(older) |> MapSet.new()
    result_posts = MapSet.new(Enum.map(rs, & &1["post"]))
    atts = fn pid -> length(Db.where(ctx.proj, "attachments", &(&1["post"] == pid))) end
    posts =
      swhere(ctx, "posts", sid, &(&1["node"] == sid and is_nil(&1["result_id"]) and g(&1["links"], "result") == nil and &1["id"] not in result_posts))
      |> by_ts.()
      |> Enum.map(&%{"id" => &1["id"], "takeaway" => trunc(to_string(&1["takeaway"] || ""), 200), "level" => to_string(&1["level"] || "fyi"), "attachments" => atts.(&1["id"])})
    asks =
      swhere(ctx, "asks", sid, &(&1["session"] == sid or &1["node"] == sid)) |> by_ts.()
      |> Enum.map(fn a ->
        ans = case a["answer"] do %{} = m -> m["option"] || m["text"]; x -> x end
        %{"id" => a["id"], "takeaway" => trunc(to_string(a["takeaway"] || ""), 200), "status" => a["status"] || "open",
          "answer" => case a["status"] do "answered" -> trunc(to_string(ans || ""), 200); "cancelled" -> to_string(a["cancel_reason"] || ""); _ -> nil end}
      end)
    actions =
      swhere(ctx, "intents", sid, &(&1["node"] == sid)) |> by_ts.()
      |> Enum.map(&%{"id" => &1["id"], "action" => to_string(&1["action"] || "action"), "outcome" => &1["outcome"] && to_string(&1["outcome"])})
    doc = g(Lookup.get(ctx, "reports", sid), "report") || %{}
    commits =
      (doc["blocks"] || []) |> Enum.filter(&(&1["kind"] == "commits")) |> Enum.flat_map(&List.wrap(&1["items"]))
      |> Enum.map(fn
        %{"sha" => s} = i when is_binary(s) -> %{"sha" => s, "msg" => i["msg"] || ""}
        s when is_binary(s) -> case String.split(s, " ", parts: 2) do [h, m] -> %{"sha" => h, "msg" => m}; [h] -> %{"sha" => h, "msg" => ""} end
        _ -> nil
      end)
      |> Enum.reject(&is_nil/1) |> Enum.uniq_by(&String.slice(&1["sha"], 0, 7))
    %{"results" => rs |> Enum.reject(&MapSet.member?(under, &1["id"]))
        |> Enum.map(&%{"id" => &1["id"], "claim" => &1["claim"], "key" => &1["key"] == 1 or &1["key"] == true, "status" => &1["status"], "older" => older.(&1)}),
      "posts" => posts, "asks" => asks, "actions" => actions, "commits" => commits}
  end

  # A done-when item is a bare string, a legacy [text, done] pair or an item map {text, need, state, ...};
  # the done report must render all of them (to_string/1 on a map raised Protocol.UndefinedError).
  @doc false
  def done_when_json(item) do
    g = Report.goal_item(item)
    base = %{"text" => g["text"], "done" => g["state"] == "done"}
    if is_map(item), do: Map.merge(Map.take(g, ~w(need note evidence)), Map.put(base, "state", g["state"])), else: base
  end

  defp item_text(%{"text" => t}), do: to_string(t)
  defp item_text(x) when is_map(x) or is_list(x), do: JSON.encode!(x)
  defp item_text(x), do: to_string(x)

  @doc "report.json derived from the living report at done (reports.ts derive; schema polianka.report/<role>/1)."
  def derive_report(ctx, sid, role, fallback) do
    row = Lookup.get(ctx, "reports", sid)
    doc = row && (row["report"] || %{})
    bl = (doc && doc["blocks"]) || []
    items = fn k -> bl |> Enum.filter(&(&1["kind"] == k)) |> Enum.flat_map(&List.wrap(&1["items"])) end
    claims = Enum.filter(bl, &(&1["kind"] == "claim"))
    now = Enum.find(bl, &(&1["kind"] == "now"))
    result = (doc && doc["result"]) || (row && row["result"])
    fb = trunc(String.trim(String.replace(to_string(fallback || ""), ~r/\s+/, " ")), 800)
    rj = %{
      "schema" => "polianka.report/#{role}/1", "derived_from" => if(row, do: "report v#{row["rev"] || doc["rev"] || 0}"),
      "takeaway" => if(not blank?(result), do: result, else: if(fb != "", do: fb, else: "(no result line)")),
      "found" => claims |> Enum.reject(&(&1["label"] == "speculative")) |> Enum.map(&%{"claim" => &1["text"], "label" => &1["label"], "confidence" => &1["confidence"], "evidence" => &1["evidence"] || [], "result" => &1["result"]}),
      "ruled_out" => claims |> Enum.filter(&Regex.match?(~r/^(ruled out|not |no )/i, to_string(&1["text"]))) |> Enum.map(& &1["text"]),
      "next" => (if(now && now["next"], do: [now["next"]], else: [])) ++ Enum.map(items.("notdone"), &item_text/1),
      "result_ids" => Enum.uniq(Enum.filter(Enum.map(claims, & &1["result"]), & &1) ++ session_result_ids(ctx, sid)),
      "done_when" => Enum.map(List.wrap(now && now["done_when"]), &done_when_json/1)
    }
    rj = if is_list(doc && doc["pin"]) and doc["pin"] != [], do: Map.put(rj, "pin", doc["pin"]), else: rj
    rj = Map.put(rj, "outputs", outputs_of(ctx, sid))
    rj =
      if role in ~w(builder worker operator) do
        commits = items.("commits") |> Enum.map(fn %{"sha" => s} -> s; s when is_binary(s) -> s; _ -> nil end) |> Enum.reject(&is_nil/1) |> Enum.uniq()
        Map.merge(rj, %{"commits" => commits, "not_done" => Enum.map(items.("notdone"), &item_text/1)})
      else
        rj
      end
    rj = if role == "operator", do: Map.put(rj, "state", if(Enum.all?(rj["done_when"], & &1["done"]), do: "done", else: "partial")), else: rj
    if role == "reviewer", do: Map.put(rj, "summary", rj["takeaway"]), else: rj
  end

  # reports.ts seed: v1 at spawn, Now (first task line) + the done-when items unticked
  defp seed_report(ctx, n, sid, title, task, done_when, mode) do
    body = (task || "") |> String.replace(~r/^#.*\n/m, "") |> String.trim()
    first = body |> String.split("\n") |> Enum.map(&String.trim(String.replace(&1, ~r/^[-*\d.\s]+/, ""))) |> Enum.find(&(&1 != "")) || title
    dw = done_when |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.map(&[trunc(&1, 500), false])
    light = mode in ["build", "ops"]
    blocks = [%{"id" => "now", "kind" => "now", "rev" => 1, "doing" => trunc("Starting: #{first}", 500), "next" => nil, "done_when" => dw}] ++
      if(light, do: [%{"id" => "commits", "kind" => "commits", "rev" => 1, "items" => []}, %{"id" => "notdone", "kind" => "notdone", "rev" => 1, "items" => []}], else: [])
    doc = %{"session" => sid, "rev" => 1, "variant" => if(light, do: "light", else: "full"), "title" => title, "subtitle" => nil, "result" => nil,
            "blocks" => blocks, "folded" => [], "updated_at" => ctx.ts}
    diff = "report v1 · #{length(blocks)} section#{if length(blocks) == 1, do: "", else: "s"}"
    p = %{"session" => sid, "rev" => 1, "minor" => false, "ops" => [%{"op" => "seed"}], "diff_line" => diff, "changed_blocks" => Enum.map(blocks, & &1["id"]),
          "figure_ids" => [], "note" => "seeded from the task card", "report" => doc}
    on(ev(ctx, n, "report.updated", p, diff), sid)
  end

  # ------------------------------------------------------------------ lifecycle helpers

  defp on(e, node), do: Map.put(e, "node", node)
  defp node_name(ctx, sid), do: g(Lookup.get(ctx, "sessions", sid), "name") || sid
  defp truthy_claim?(s), do: s["claimed_by"] not in [nil, ""]

  defp descendants(ctx, sid) do
    Db.where(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["id"] != sid))
    |> Enum.filter(&ancestor?(ctx, sid, &1["id"]))
    |> Enum.sort_by(&{&1["depth"] || 0, &1["created_at"] || ""})
  end

  # the human's latest words (frame "last_human" %{"text", "at"}) asked for this op, and came after
  # the last settled turn (frame "last_settled_at"), as TS lastHumanInput / lastSettledAt
  defp human_asked?(ctx, re) do
    case ctx[:last_human] do
      %{"text" => t} = h when is_binary(t) ->
        settled = ctx[:last_settled_at]
        at = h["at"]
        # epoch ms from Session.Server (numeric compare); ISO strings compare as text
        fresh = cond do
          is_integer(at) and is_integer(settled) -> at >= settled
          is_binary(at) and is_binary(settled) -> at >= settled
          true -> true
        end
        fresh and Regex.match?(re, t)
      _ -> false
    end
  end

  # one edge command per session (idem key per tool call + session); the first failure stops
  defp edge_all(ctx, sessions, tag, cmd_fun) do
    Enum.reduce_while(sessions, :ok, fn s, :ok ->
      case edge_cmd(ctx, s["id"], "#{tag}:#{ctx.key}:#{s["id"]}", cmd_fun.(s)) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, "#{tag}: #{e}"}}
      end
    end)
  end

  # a durable edge command for the session's host; no edge link -> the event alone
  defp edge_cmd(ctx, sid, idem, cmd) do
    case msg_host(ctx, sid) do
      nil -> {:ok, :recorded}
      host ->
        case EdgeCore.command(host, idem, cmd, 86_400_000, edge_core()) do
          {:ok, _} -> {:ok, :sent}
          {:error, e} -> {:error, "could not reach host #{host}: #{inspect(e)}"}
          other -> {:error, "could not reach host #{host}: #{inspect(other)}"}
        end
    end
  end

  # an explicit resume waits for the host's answer (its first start, bounded ~30 s on the edge): a start
  # failure comes back as "resume failed: <reason>", not as a resume that failed in the background
  # The wait itself runs after the tool's commands are pushed, outside the handler (see
  # ToolHandler.await_resumes/2): here the resume is only registered as one to wait for.
  defp resume_cmd(ctx, sid, idem, cmd) do
    case edge_cmd(ctx, sid, idem, cmd) do
      {:ok, :sent} = ok -> Process.put(:pk_await, [idem | Process.get(:pk_await, [])]); ok
      other -> other
    end
  end

  @doc false
  def resume_ack_ms, do: Polianka.Config.get(:resume_ack_ms)

  @doc "Waits for an edge command's answer: :ok, {:error, reason}, or :pending at the deadline."
  def await_ack(core, idem, deadline) do
    st = try do EdgeCore.command_status(idem, core) catch _, _ -> nil end
    case st do
      %{"status" => "applied", "result" => %{"accepted" => false} = r} -> {:error, to_string(r["error"] || "resume failed")}
      %{"status" => "applied"} -> :ok
      %{"status" => "failed", "result" => r} -> {:error, to_string((is_map(r) && r["error"]) || "resume failed")}
      %{"status" => "expired"} -> {:error, "resume failed: the host did not answer"}
      _ ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: :pending,
          else: (Process.sleep(100); await_ack(core, idem, deadline))
    end
  end

  # hub_send model / thinking (descendants only): the same rpc the web picker sends, delivered before the text.
  # The host applies it when jcode accepts it: at once when idle, at the end of a running turn when busy.
  defp switch_requested?(a), do: not blank?(a["model"]) or not blank?(a["thinking"])

  @levels ~w(off minimal low medium high xhigh)

  # :none | {:ok, rpc} | {:error, why}
  defp switch_rpc(a, to, ctx) do
    m = a["model"]
    th = if blank?(a["thinking"]), do: nil, else: String.downcase(String.trim(to_string(a["thinking"])))
    models = ctx[:models]
    cond do
      th != nil and th not in @levels -> {:error, Polianka.Tools.Models.unknown_thinking(th)}
      blank?(m) and th == nil -> :none
      blank?(m) -> {:ok, %{"type" => "set_thinking_level", "level" => th}}
      is_list(models) and models != [] ->
        prefer = case g(Lookup.get(ctx, "sessions", to["id"]), "model") do
          p when is_binary(p) -> p |> String.split("/") |> hd()
          _ -> nil
        end
        case Polianka.Tools.Models.resolve(m, models, prefer) do
          {:ok, r, mth} ->
            {:ok, put_if(%{"type" => "set_model", "provider" => r["provider"], "modelId" => r["id"]}, "level", th || mth)}
          {:error, _} -> {:error, Polianka.Tools.Models.unknown_model(m, models)}
        end
      true ->
        # no model list on this link: the host resolves it ("provider/id", "provider:id" or an id)
        {base, mth} = case Regex.run(~r/^(.*):(#{Enum.join(@levels, "|")})$/, String.trim(to_string(m))) do
          [_, b, l] -> {b, l}
          _ -> {String.trim(to_string(m)), nil}
        end
        {:ok, put_if(%{"type" => "set_model", "model" => base}, "level", th || mth)}
    end
  end

  defp hub_send_switch_deliver(ctx, to, a) do
    with {:ok, rpc} <- switch_rpc(a, to, ctx),
         host when host != nil <- msg_host(ctx, to["id"]) do
      cmd = %{"op" => "rpc", "session" => to["id"], "topic" => ctx.topic, "actor" => "agent", "from" => ctx[:session_id], "rpc" => rpc}
      what = [rpc["modelId"] || rpc["model"], rpc["level"] && "thinking #{rpc["level"]}"] |> Enum.reject(&is_nil/1) |> Enum.join(", ")
      case command(host, "switch:" <> ctx.key, cmd) do
        {:ok, _} -> "Switch to #{what} sent: jcode applies it when idle, or at the end of its running turn."
        other -> "Switch to #{what} NOT delivered: #{inspect(other)}."
      end
    else
      _ -> nil
    end
  end

  defp hub_send_switch(ctx, to, a) do
    note = hub_send_switch_deliver(ctx, to, a) || "No host for #{to["name"] || to["id"]}: the switch is recorded only."
    ok([], "#{note} (#{to["name"] || to["id"]}). Don't wait or poll; continue or end your turn.", %{"to" => to["id"], "switch" => true})
  end

  # thinking level check for hub_spawn: nil or one of jcode's levels
  defp thinking_check(a) do
    th = if blank?(a["thinking"]), do: nil, else: String.downcase(String.trim(to_string(a["thinking"])))
    if th == nil or th in Polianka.Tools.Models.thinking_levels(), do: :ok, else: {:error, Polianka.Tools.Models.unknown_thinking(th)}
  end

  # C3 (children.ts plan): an explicit model resolves against the available models (exact provider/id,
  # id, then fragment); unknown -> an error that names it and lists the valid ones. No catalog (nil / []) or another harness's
  # provider/id passes through: the host validates its own.
  defp spawn_model(a, ctx) do
    models = ctx[:models]
    m = a["model"]
    cond do
      blank?(m) or not is_list(models) or models == [] -> {:ok, m, nil}
      a["harness"] not in [nil, "jcode"] and String.contains?(to_string(m), "/") -> {:ok, m, nil}
      true ->
        prefer = case g(Lookup.get(ctx, "sessions", ctx.session), "model") do
          p when is_binary(p) -> p |> String.split("/") |> hd()
          _ -> nil
        end
        case Polianka.Tools.Models.resolve(m, models, prefer) do
          {:ok, r, th} -> {:ok, "#{r["provider"]}/#{r["id"]}", th}
          {:error, _} -> {:error, Polianka.Tools.Models.unknown_model(m, models)}
        end
    end
  end

  defp session_op("complete", rec, a, ctx, {actor, via}) do
    kids = if a["children"] == "keep", do: [], else: Enum.reject(descendants(ctx, rec["id"]), &(&1["status"] == "complete"))
    all = [rec | kids]
    live = Enum.reject(all, &(&1["status"] in ["stopped", "killed"]))
    outcome = if is_binary(a["outcome"]), do: a["outcome"]
    with :ok <- edge_all(ctx, live, "complete", &%{"op" => "complete_session", "session" => &1["id"], "topic" => ctx.topic, "quiet" => true}) do
      evs = all |> Enum.with_index() |> Enum.map(fn {s, i} ->
        p = %{"completed_at" => ctx.ts, "completed_by" => actor, "actor" => actor, "via" => via, "when" => "now",
              "children" => if(a["children"] == "keep", do: "keep", else: "complete")}
        p = if s["id"] == rec["id"], do: put_if(p, "outcome", outcome), else: Map.put(p, "parent_completed", rec["id"])
        on(ev(ctx, i, "session.completed", p, "✔ #{s["name"]} complete"), s["id"])
      end)
      more = length(all) - 1
      ok(evs, "✔ #{rec["name"]} marked complete#{if outcome, do: ": #{outcome}", else: ""}#{if more > 0, do: " (with #{more} child session#{if more == 1, do: "", else: "s"})", else: ""}.",
         %{"completed" => Enum.map(all, & &1["id"])})
    end
  end

  defp session_op("reopen", rec, a, ctx, {actor, via}) do
    status = if rec["status"] == "complete", do: "idle", else: rec["status"]
    text = if is_binary(a["text"]) and String.trim(a["text"]) != "", do: a["text"]
    # C46: a completed / stopped session has no process: relaunch it from its session file (edge resume)
    # before any follow-up, which then queues behind the relaunch on the same durable link
    relaunch = rec["status"] in ["complete", "stopped", "killed", "paused", "errored"]
    routed =
      with {:ok, _} <- (if relaunch, do: resume_cmd(ctx, rec["id"], "reopen:#{ctx.key}:#{rec["id"]}",
                          %{"op" => "resume", "session" => rec["id"], "topic" => ctx.topic, "reason" => "reopened", "actor" => actor}),
                        else: {:ok, :live}) do
        if text, do: deliver(ctx, rec["id"], "follow_up", text), else: {:ok, :recorded}
      end
    case routed do
      {:ok, _} ->
        p = %{"actor" => actor, "via" => via, "prev_completed_at" => rec["completed_at"], "prev_outcome" => rec["outcome"], "with_message" => text != nil, "relaunched" => relaunch}
        ok([on(ev(ctx, 0, "session.reopened", p, "↺ #{rec["name"]} reopened"), rec["id"])], "↺ #{rec["name"]} reopened (#{status}).", %{"session" => rec["id"], "status" => status})
      {:error, e} -> {:error, "hub_session: #{e}"}
    end
  end

  defp session_op(op, rec, _a, ctx, {actor, via}) do
    type = if op == "archive", do: "session.archived", else: "session.unarchived"
    word = if op == "archive", do: "archived", else: "unarchived"
    ok([on(ev(ctx, 0, type, %{"node" => rec["id"], "topic" => ctx.topic, "actor" => actor, "via" => via}, "#{rec["name"]} #{word}"), rec["id"])],
       "#{rec["name"]} #{word}.", %{"session" => rec["id"], "archived" => op == "archive"})
  end

  defp approve_target(a, ctx) do
    cond do
      not blank?(a["ask"]) -> {:ok, a["ask"]}
      not blank?(a["for"]) ->
        who = a["for"]
        cands =
          Db.where(ctx.proj, "asks", &(&1["topic"] == ctx.topic and &1["status"] == "open" and
            to_string(&1["irreversible_class"]) in ~w(access jobs upload publish data_delete build_spec action) and
            (g(&1["access"], "session_name") == who or node_name(ctx, &1["session"] || &1["node"]) == who)))
        case cands do
          [one] -> {:ok, one["id"]}
          [] -> {:error, "hub_approve: #{who} has no open card"}
          many -> {:error, "hub_approve: #{who} has #{length(many)} open cards (#{Enum.map_join(many, ", ", & &1["id"])}): give the ask id"}
        end
      true -> {:error, "hub_approve: unknown ask "}
    end
  end

  @doc """
  A session under an active delegation opened a card the manager may answer (TS root.ts
  wakeForDelegatedCard, guards/delegation.ts delegatedWakeOption): wake the manager with the card
  id so it can hub_approve at once. Only for cards hub_approve would accept; one wake per card
  (the delivery key is the ask id). Returns `{:ok, line}` after delivering, or `nil`.
  """
  def wake_for_delegated_card(proj, topic, ask, now) do
    trow = Db.get(proj, "topics", topic)
    host = g(trow, "host")
    ctx = %{proj: proj, topic: topic, ts: now, key: "card" <> String.replace(to_string(ask["id"]), ~r/[^A-Za-z0-9]/, ""), session: nil,
            edge: if(is_binary(host) and host != "", do: host)}
    root = g(trow, "root_session")

    with true <- is_binary(ask["id"]) and is_binary(root) and not truthy?(ask["reopened"]),
         false <- ask["session"] == root and ask["irreversible_class"] != "access",
         {d, opt} when is_binary(opt) <- wake_option(ask, ctx) do
      acc = ask["access"] || %{}
      who = wake_text(acc["session_name"]) || wake_text(node_name_or_nil(ctx, ask["session"])) || wake_text(ask["session"]) || "a session"
      kind = case acc["op"] do
        "request" -> "access request"
        "start" -> "start card"
        _ -> "#{wake_text(ask["irreversible_class"])} card"
      end
      line = "• #{who}: #{kind} #{ask["id"]} is open #{under(d)}: #{String.slice(wake_text(ask["takeaway"]) || "", 0, 140)} — answer it with hub_approve{ask: \"#{ask["id"]}\", option: \"#{opt}\"} (or decline)"
      case deliver(ctx, root, "follow_up", line) do
        {:ok, _} -> {:ok, line}
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp under(%{"id" => "project root"}), do: "inside the approved project roots"
  defp under(%{"id" => "topic grant"}), do: "inside Lili's topic access"
  defp under(d) when is_map(d), do: "under delegation #{wake_text(d["id"]) || "?"}"
  defp under(_), do: "under a delegation"

  # card fields may hold maps (a structured takeaway or name): never crash String.Chars on them
  @doc false
  def wake_text(nil), do: nil
  def wake_text(v) when is_binary(v), do: v
  def wake_text(v) when is_atom(v) or is_number(v), do: to_string(v)
  def wake_text(%{"text" => t}) when is_binary(t), do: t
  def wake_text(%{"name" => t}) when is_binary(t), do: t
  def wake_text(v), do: inspect(v, limit: 5)

  # a session's routed card goes to the manager with its in-grant option (allow, or once for a job);
  # when the grant no longer covers it, the routine wake applies (Lili's delegation, project roots)
  defp wake_option(ask, ctx) do
    if manager_routed?(ask) do
      opt = if to_string(ask["irreversible_class"]) == "jobs", do: "once", else: "allow"
      case check_topic(ask, opt, ctx) do
        {:ok, _} -> {%{"id" => "topic grant"}, opt}
        _ -> wake_option_routine(ask, ctx)
      end
    else
      wake_option_routine(ask, ctx)
    end
  end

  defp wake_option_routine(ask, ctx) do
    case active_delegation(ctx) do
      d when is_map(d) -> {d, delegated_wake_option(ask, d, ctx)}
      _ ->
        opt = if (ask["access"] || %{})["op"] == "request", do: "allow", else: "start"
        if match?({:ok, _}, check_rooted(ask, opt, ctx)), do: {%{"id" => "project root"}, opt}, else: nil
    end
  end

  defp delegated_wake_option(ask, d, ctx) do
    cls = to_string(ask["irreversible_class"] || "")
    kind = cond do
      cls == "access" -> if (ask["access"] || %{})["op"] == "request", do: "request", else: "start"
      cls in ~w(build_spec action) -> cls
      true -> "gate"
    end
    opt = List.first(@approve[kind] || [])
    if opt && match?({:ok, _}, check_delegated(ask, opt, d, ctx)), do: opt
  end

  defp active_delegation(ctx) do
    d = g(g(Db.get(ctx.proj, "topics", ctx.topic), "settings"), "delegation")
    if is_map(d) and d["by"] == "human" and is_binary(d["until"]) and ms(d["until"]) > ms(ctx.ts), do: d
  end

  defp refuse(why), do: {:error, "not delegated: #{why}. This card stays Lili's: leave it on her list (don't work around it); tell her only if it blocks something."}

  # guards/delegation.ts checkDelegated; access approvals need the routine-access bounds, which
  # are not ported, so they stay Lili's (declines are always in bounds)
  defp check_delegated(_ask, _opt, nil, _ctx), do: refuse("no delegation is active for this topic (Lili can allow one on a card or in Settings)")
  defp check_delegated(ask, opt, d, ctx) do
    cls = to_string(ask["irreversible_class"] || "")
    gate = ask["gate"] || %{}
    acc = ask["access"] || %{}
    who = Enum.reject([acc["session_name"], node_name_or_nil(ctx, acc["session"] || ask["session"])], &is_nil/1)
    sessions = d["sessions"] || []
    include = d["include"] || []
    classes = d["classes"] || []
    cond do
      ask["status"] != "open" -> refuse("that ask is not open")
      String.starts_with?(opt, "grant_") or g(gate, "proposal") -> refuse("standing grants are only ever created by Lili's own tap")
      sessions != [] and not Enum.any?(who, &(&1 in sessions)) -> refuse("this delegation covers only #{Enum.join(sessions, ", ")}")
      cls == "access" ->
        kind = if acc["op"] == "request", do: "request", else: "start"
        cond do
          "access" not in classes -> refuse("access cards are not in the delegation")
          opt not in @approve[kind] -> refuse("on a #{kind} card the manager may answer #{Enum.join(@approve[kind], " or ")} (edits and other options are Lili's)")
          opt in ~w(cancel deny) -> chk(kind, "declining is always within bounds", "access", acc["session"])
          true -> refuse("outside the bounds: the access bounds check is not available on this host, so access approvals stay Lili's")
        end
      cls in @optional_classes ->
        cond do
          cls not in include -> refuse("#{if cls == "build_spec", do: "spec approval", else: "actions (deploy)"} stay Lili's unless she adds them to the delegation")
          opt not in @approve[cls] -> refuse("only #{Enum.join(@approve[cls], " or ")}")
          true -> chk(cls, "added by Lili to the delegation", cls, ask["session"])
        end
      cls in ~w(upload publish data_delete) ->
        sid = ask["session"]
        s = sid && Lookup.get(ctx, "sessions", sid)
        task = String.downcase(to_string(g(s, "prompt") || g(s, "task_excerpt") || ""))
        cond do
          cls not in classes -> refuse("#{cls} cards are not in the delegation")
          not truthy?(gate["fingerprint"]) -> refuse("not a gate card")
          (gate["policy_ids"] || []) != [] or gate["check"] == "policy" -> refuse("protected by a policy: only Lili decides")
          "tracked_code" in (gate["classes"] || []) -> refuse("tracked code is never delegated")
          opt not in @approve["gate"] -> refuse("on a gate card the manager may answer approve or reject (never always-allow, never \"never\")")
          opt == "reject" -> chk("gate", "declining is always within bounds", cls, sid)
          s == nil -> refuse("the asking session is gone")
          cls in ~w(upload publish) -> gate_hosts(gate, task, cls, sid)
          true -> gate_delete(gate, s, task, cls, sid, ctx, sessions != [])
        end
      true -> refuse("#{if cls == "", do: "this kind of", else: cls} card is not delegable")
    end
  end

  # option C: a request inside the topic's approved project roots (writes/commit only, no data areas,
  # network or jobs) is allowed at once, card-less: the ask is created and answered in one go by
  # "auto (project root)" so the edge applies it exactly as Lili's Allow; anything else stays her card
  defp auto_access(ctx, me, name, cur, add, open, why) do
    {roots, base} = topic_roots(ctx)
    # a still-open card merges into this one, so the merged whole must be routine, not just the new part
    whole = if open, do: merge_add(open["access"]["add"] || %{}, add), else: add
    with {:ok, bounds} <- Polianka.ProjectRoots.routine_add(whole, roots, base, commit: g(cur, "commit") == true),
         {:ok, evs, %{"details" => %{"ask" => id} = det}} <- access_card(ctx, me, name, cur, add, open, why, "continue: allowed by the project root") do
      by = Polianka.ProjectRoots.auto_by()
      {rec, det} = Map.pop(det, "ask_record")
      # the ask record routes the answer to the edge's access handler (Root.Server → access_request_answered);
      # without it the edge took the allow for a plain answer and never set the access
      cmd = %{"op" => "answer_ask", "session" => ctx.session, "topic" => ctx.topic, "ask" => id, "option" => "allow",
              "args" => %{"actor" => by, "via" => "project_root", "ask_record" => rec}}
      case edge_cmd(ctx, ctx.session, "auto:" <> ctx.key, cmd) do
        {:ok, how} ->
          p = %{"ask" => id, "option" => "allow", "session" => ctx.session, "session_name" => name, "class" => "access", "kind" => "request",
                "summary" => "#{name}'s access request", "actor" => by, "by" => by, "bounds" => bounds, "what" => "approved",
                "undo" => %{"op" => "set_access", "args" => %{"node" => ctx.session, "access" => cur}, "label" => "Undo: restore the previous access"}}
          n = length(evs)
          evs = evs ++ [on(ev(ctx, n, "approval.delegated", p, String.slice("auto (project root) allowed #{name}: #{Enum.join(det["lines"], ", ")}", 0, 120)), ctx.session)]
          evs = if how == :recorded, do: evs ++ [on(ev(ctx, n + 1, "ask.answered", %{"ask" => id, "answer" => %{"option" => "allow"}, "actor" => by, "via" => "project_root"}), ctx.session)], else: evs
          ok(evs, "Allowed at once (#{bounds}): #{Enum.join(det["lines"], ", ")}. Your session restarts with it at your next tool call; continue, then re-run what was blocked.",
             Map.merge(det, %{"auto" => by}))
        {:error, _} -> nil
      end
    else
      _ -> nil
    end
  end

  # the topic's approved project roots (Lili's settings entries) and its folder for relative globs
  defp topic_roots(ctx) do
    t = Db.get(ctx.proj, "topics", ctx.topic)
    {Polianka.ProjectRoots.paths(g(t, "settings") || %{}), g(t, "folder") || ctx[:cwd]}
  end

  # a live delegation first; else (option C) a routine card inside the topic's approved project roots
  defp approve_check(%{"access" => %{"op" => "project_roots"}}, _opt, _ctx),
    do: {:error, "hub_approve: project roots are Lili's to approve (she answers that card herself)"}

  defp approve_check(%{"access" => %{"op" => "topic_grant"}}, _opt, _ctx),
    do: {:error, "hub_approve: topic-wide access is Lili's to approve (she answers that card herself)"}

  defp approve_check(ask, opt, ctx) do
    case check_topic(ask, opt, ctx) do
      {:ok, chk} -> {:ok, chk, %{"id" => "topic grant"}}
      {:error, nil} -> approve_check_routine(ask, opt, ctx)
      {:error, why} -> {:error, why}
    end
  end

  defp approve_check_routine(ask, opt, ctx) do
    case check_delegated(ask, opt, active_delegation(ctx), ctx) do
      {:ok, chk} -> {:ok, chk, active_delegation(ctx)}
      {:error, deleg} ->
        case check_rooted(ask, opt, ctx) do
          {:ok, chk} -> {:ok, chk, %{"id" => "project root"}}
          {:error, nil} -> {:error, deleg}
          {:error, why} -> refuse(why)
        end
    end
  end

  # a session's access request or job that Lili's topic access covers is the manager's to answer
  # (the topic grant is its allowance; Lili sees one muted line). {:error, nil}: not such a card.
  defp check_topic(ask, opt, ctx) do
    cls = to_string(ask["irreversible_class"] || "")
    cond do
      not manager_routed?(ask) -> {:error, nil}
      ask["status"] != "open" -> {:error, "that card is not open"}
      opt in ~w(deny cancel reject) ->
        chk(if(cls == "jobs", do: "jobs", else: "request"), "declining is always within bounds", cls, ask["session"] || ask["node"])
      cls == "jobs" -> check_topic_job(ask, opt, ctx)
      (ask["access"] || %{})["op"] == "request" -> check_topic_access(ask, opt, ctx)
      true -> {:error, nil}
    end
  end

  defp check_topic_access(ask, "allow", ctx) do
    acc = ask["access"] || %{}
    sid = acc["session"] || ask["session"]
    me = Lookup.get(ctx, "sessions", sid)
    cwd = (me && me["cwd"]) || ctx[:cwd]
    cond do
      me == nil -> {:error, "that session is gone"}
      topic_covers?(ctx, me, acc["current"] || %{}, acc["add"] || %{}, cwd) -> chk("request", "inside Lili's topic access", "access", sid)
      true -> {:error, "not inside Lili's topic access any more: leave it on her list"}
    end
  end

  defp check_topic_access(_ask, _opt, _ctx),
    do: {:error, "on an access request inside Lili's topic access the manager may answer allow or deny"}

  defp check_topic_job(ask, "once", ctx) do
    r = %{"class" => "jobs", "argv" => ask["argv"] || [], "cwd" => ask["cwd"], "paths" => ask["paths"] || [], "topic" => ctx.topic}
    if Polianka.Broker.granted?(Polianka.Broker.Glue.topic_access_grants(ctx.topic), r),
      do: chk("jobs", "inside Lili's topic access (runs once)", "jobs", ask["session"] || ask["node"]),
      else: {:error, "not inside Lili's topic access any more: the job goes to Lili"}
  end

  defp check_topic_job(_ask, _opt, _ctx),
    do: {:error, "a job inside Lili's topic access runs once: the manager may answer once or deny"}

  # the broker runs an approved job: the same answer Lili's own card would send, approver = manager
  defp job_answer(ctx, %{class: "jobs"}, id, option, asker) do
    c = %{"op" => "broker_answer", "ask" => id, "option" => option, "approver" => "manager", "session" => asker}
    case edge_cmd(ctx, asker, "bro:" <> id, c) do
      {:ok, :recorded} ->
        case Polianka.Broker.Glue.answer(Polianka.Broker, id, "manager", option) do
          {:error, e} -> {:error, "the job could not be answered: #{inspect(e)}"}
          _ -> {:ok, :recorded}
        end
      other -> other
    end
  end

  defp job_answer(_ctx, _chk, _id, _option, _asker), do: {:ok, :none}

  # routine = an access request/start card whose access stays inside the approved roots (writes,
  # commit; no data areas, network or jobs). Irreversible classes (upload, publish, data_delete),
  # spec approval and action cards (an action without a grant) stay Lili's. {:error, nil}: roots
  # do not apply here (the delegation's refusal is shown).
  defp check_rooted(ask, opt, ctx) do
    {roots, base} = topic_roots(ctx)
    acc = ask["access"] || %{}
    cond do
      ask["status"] != "open" or ask["irreversible_class"] != "access" -> {:error, nil}
      true ->
        kind = if acc["op"] == "request", do: "request", else: "start"
        res = if kind == "request", do: Polianka.ProjectRoots.routine_add(acc["add"] || %{}, roots, base, commit: g(acc["current"], "commit") == true),
                else: Polianka.ProjectRoots.routine_access(acc["proposed"], roots, base)
        cond do
          roots == [] and not match?({:ok, _}, res) -> {:error, nil}
          opt not in @approve[kind] -> {:error, "on a #{kind} card the manager may answer #{Enum.join(@approve[kind], " or ")} (edits and other options are Lili's)"}
          opt in ~w(cancel deny) -> chk(kind, "declining is always within bounds", "access", acc["session"])
          match?({:ok, _}, res) -> chk(kind, elem(res, 1), "access", acc["session"])
          true -> {:error, "outside the project roots: #{elem(res, 1)}"}
        end
    end
  end

  defp chk(kind, bounds, cls, sid), do: {:ok, %{kind: kind, bounds: bounds, class: cls, session: sid}}
  defp node_name_or_nil(_ctx, nil), do: nil
  defp node_name_or_nil(ctx, sid), do: g(Lookup.get(ctx, "sessions", sid), "name")
  defp truthy?(v), do: v not in [nil, false, "", 0]

  # used hosts (answered gate cards, grants) are not projected here: only the task's names count
  defp gate_hosts(gate, task, cls, sid) do
    sc = gate["grant_scope"] || %{}
    dests = Enum.map((sc["hosts"] || []) ++ (sc["remotes"] || []), &String.downcase(to_string(&1)))
    cond do
      sc["any"] -> refuse("no destination is named on this card (any host): only Lili decides")
      dests == [] -> refuse("no destination host or remote on the card")
      (bad = Enum.reject(dests, &String.contains?(task, &1))) != [] -> refuse("#{Enum.join(bad, ", ")} is not a host this session already used or its task names")
      true -> chk("gate", "destinations already used or named in the task: #{Enum.join(dests, ", ")}", cls, sid)
    end
  end

  # TS R6: a session-scoped delegation also accepts targets inside the session's approved
  # access write/data_write globs, and dynamic targets only when the session is sandboxed
  defp scoped_ok?(t, s, root) do
    acc = if is_map(s["access"]), do: s["access"], else: %{}
    globs = Enum.map(List.wrap(acc["write"]) ++ List.wrap(acc["data_write"]), &to_string/1)
    rel = t |> String.replace_prefix(root <> "/", "") |> String.replace_prefix("./", "")
    cond do
      t == "(unknown)" or String.contains?(t, ["$", "`"]) -> s["sandbox"] == "on" or s["sandbox_state"] == "on" or (is_map(s["sandbox"]) and s["sandbox"]["state"] == "on")
      true -> Enum.any?(globs, fn gl -> gl = String.replace_prefix(gl, "./", ""); Polianka.Tools.Files.glob_match(rel, gl) or Polianka.Tools.Files.glob_match(t, gl) end)
    end
  end

  # absolute paths named in the (lowercased) task text; a delete target must lie inside one
  @doc false
  def task_paths(task) do
    Regex.scan(~r/(?<![\w.~])\/[^\s"'`,;()<>\[\]{}]+/, to_string(task))
    |> Enum.map(fn [p] -> String.trim_trailing(p, ".") |> String.trim_trailing("/") end)
    |> Enum.filter(&(&1 != "" and not Polianka.PathSafe.dotdot?(&1)))
  end

  defp gate_delete(gate, s, task, cls, sid, ctx, scoped) do
    targets = Enum.map(gate["targets"] || [], &to_string/1)
    root = String.trim_trailing(g(Db.get(ctx.proj, "topics", ctx.topic), "folder") || ctx.cwd || "", "/")
    wts = Db.where(ctx.proj, "worktrees", &(&1["topic"] == ctx.topic and &1["node"] == sid)) |> Enum.map(& &1["path"]) |> Enum.reject(&is_nil/1)
    own = Enum.reject([s["scratch_dir"] && "#{root}/#{s["scratch_dir"]}"], &is_nil/1) ++ wts ++ ["/tmp"]
    under = fn p, d -> d != "/tmp" and Polianka.PathSafe.under?(p, d) or (d == "/tmp" and String.starts_with?(p, "/tmp/")) end
    named = task_paths(task)
    bad = Enum.filter(targets, fn t ->
      if scoped and scoped_ok?(t, s, root), do: false, else:
      not String.starts_with?(t, "/") or Polianka.PathSafe.dotdot?(t) or t == "/" or
        not (Enum.any?(own, &under.(t, &1)) or Enum.any?(named, &Polianka.PathSafe.under?(String.downcase(t), &1)))
    end)
    cond do
      targets == [] -> refuse("the card names no paths")
      bad != [] -> refuse("#{hd(bad)} is not inside the session's scratch dir or worktree, nor named in its task")
      true -> chk("gate", "deletes inside the session's own scratch/worktree or named in its task", cls, sid)
    end
  end

  defp ms(iso) do
    case DateTime.from_iso8601(to_string(iso)) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  defp num(v, _d) when is_number(v), do: v
  defp num(_, d), do: d
  defp trunc_h(h), do: round(h * 3_600_000)
  defp fmt_h(h) when is_float(h), do: if(h == Float.round(h), do: trunc(h), else: h)
  defp fmt_h(h), do: h

  defp mode_or(m) when m in ["research", "build", "studio"], do: m
  defp mode_or("exploration"), do: "research"
  defp mode_or("experiment"), do: "research"
  defp mode_or(nil), do: "research"
  defp mode_or(m), do: to_string(m)

  defp patch_stats(patch) do
    lines = String.split(patch, "\n")
    files = lines |> Enum.filter(&String.starts_with?(&1, "+++ ")) |> length()
    changed = Enum.count(lines, &((String.starts_with?(&1, "+") and not String.starts_with?(&1, "+++")) or (String.starts_with?(&1, "-") and not String.starts_with?(&1, "---"))))
    %{"files" => files, "lines" => changed}
  end

  defp render_suggestion(id, b, at) do
    fm = [
      "proposal: #{id}", "kind: build_suggestion", "title: #{JSON.encode!(b["title"])}", "from_node: #{b["from_node"]}", "mode: #{b["mode"]}",
      b["graduated_from"] && "graduated_from: #{b["graduated_from"]}", "created_at: #{at}"
    ] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
    ev = if b["evidence"] == [], do: "- (none given)", else: Enum.map_join(b["evidence"], "\n", &"- #{&1["ref"]}#{if &1["note"], do: " — #{&1["note"]}", else: ""}")
    patch = if b["patch_path"], do: "[`#{Path.basename(b["patch_path"])}`](#{Path.basename(b["patch_path"])}) — #{b["patch_stats"]["files"]} file(s), #{b["patch_stats"]["lines"]} changed line(s)", else: "(no patch)"
    "---\n#{fm}\n---\n# #{b["title"]}\n\n## What\n#{b["what"]}\n\n## Why\n#{b["why"]}\n\n## Evidence\n#{ev}\n\n## Patch\n#{patch}\n"
  end

  # ------------------------------------------------------------------ start cards (proposals.ts, accessrt.ts)

  defp starts_without_card(ctx, a, plan) do
    topic = Db.get(ctx.proj, "topics", ctx.topic)
    set = g(topic, "settings") || %{}
    root = g(topic, "folder") || ctx.cwd || "/"
    parent_acc = if root?(ctx), do: nil, else: Polianka.Core.ToolHandler.Starts.parent_access(Lookup.get(ctx, "sessions", ctx.session))
    task = to_string(a["task"] || "")
    Polianka.Core.ToolHandler.Starts.without_card(plan.access || %{}, plan.mode, plan.role, parent_acc, %{
      auto_approve: set["auto_approve_starts"] != false,
      root: root,
      project_roots: Polianka.ProjectRoots.paths(set),
      extra_roots: Polianka.Core.ToolHandler.Starts.routine_roots(set["routine_roots"], System.get_env("HOME")),
      task_wants_network: Regex.match?(~r/\b(internet|download|web|network|fetch|pip install|npm install|http)/i, task)
    })
  end

  defp open_proposal(_ctx, n) when not is_binary(n) or n == "", do: nil
  defp open_proposal(ctx, n),
    do: Db.first(ctx.proj, "proposals", &(&1["kind"] == "session" and &1["state"] == "open" and &1["name"] == n and &1["topic"] in [ctx.topic, nil]))

  defp with_coverage([], r), do: r
  defp with_coverage(cov, {:ok, evs, %{"text" => t, "details" => d} = res}),
    do: {:ok, evs, %{res | "text" => t <> " Warning: " <> Polianka.Core.ToolHandler.Coverage.warning(cov), "details" => Map.put(d || %{}, "not_covered", cov)}}
  defp with_coverage(_, r), do: r

  defp spawn_root(ctx), do: g(Db.get(ctx.proj, "topics", ctx.topic), "folder") || ctx.cwd

  # an unnamed hub_spawn whose task matches an open proposal of the same parent: the same session
  # re-proposed (e.g. after an access edit), so it revises that card instead of adding one
  defp same_task_proposal(ctx, a) do
    task = norm_task(a["task"])
    if blank?(a["name"]) and task != "" do
      Db.first(ctx.proj, "proposals", &(&1["kind"] == "session" and &1["state"] == "open" and &1["node"] == ctx.session and
        &1["topic"] in [ctx.topic, nil] and norm_task(g(&1["body"], "task_md")) == task))
    end
  end

  defp norm_task(t) when is_binary(t), do: t |> String.downcase() |> String.split() |> Enum.join(" ")
  defp norm_task(_), do: ""

  defp proposal_body(a, plan, name) do
    %{"task_md" => a["task"], "model" => a["model"], "thinking" => a["thinking"], "mode" => plan.mode, "role" => plan.role,
      "access" => plan.access, "done_when" => a["done_when"], "title" => a["title"] || name, "effort" => a["effort"],
      "context" => a["context"], "harness" => a["harness"], "host" => a["host"], "waiting_on" => a["waiting_on"]}
    |> then(&if(a["not_covered"], do: Map.put(&1, "not_covered", a["not_covered"]), else: &1))
  end

  @start_options [%{"id" => "start", "label" => "Start"}, %{"id" => "edit", "label" => "Edit"}, %{"id" => "cancel", "label" => "Cancel"}]
  @retry_options [%{"id" => "retry", "label" => "Retry"}, %{"id" => "stop", "label" => "Stop"}]
  def start_options, do: @start_options

  defp start_ask(ctx, n, pid, name, body, reasons, opts \\ @start_options, failed \\ nil) do
    id = oid(ctx, if(failed, do: "af", else: "a"))
    acc = body["access"] || %{}
    access = %{"op" => "start", "proposal" => pid, "session_name" => name, "mode" => body["mode"], "role" => body["role"],
               "model" => body["model"], "thinking" => body["thinking"], "task" => body["title"], "proposed" => acc,
               "lines" => [Polianka.Root.Access.access_line(acc)], "why" => reasons, "failed" => failed}
    head = if failed, do: "**#{name}** could not start: #{failed}", else: "Start **#{name}** (#{body["mode"]})?"
    ask = %{"id" => id, "node" => ctx.session, "session" => ctx.session, "status" => "open", "created_at" => ctx.ts, "kind" => "question",
            "takeaway" => if(failed, do: "#{name} failed to start", else: "start #{name}?"),
            "body" => head <> "\n\n" <> trunc(to_string(body["task_md"] || ""), 600) <> "\n\nAccess: #{Polianka.Root.Access.access_line(acc)}" <>
              if(reasons not in [nil, []], do: "\n\nNeeds you because: " <> Enum.join(List.wrap(reasons), "; "), else: "") <>
              if(body["not_covered"] not in [nil, []], do: "\n\n⚠ " <> Polianka.Core.ToolHandler.Coverage.warning(body["not_covered"]), else: ""),
            "options" => opts, "blocking" => false, "allow_free_text" => not is_binary(failed), "irreversible_class" => "access",
            "auto_assume" => false, "access" => access}
    {id, ev(ctx, n, "ask.created", ask, ask["takeaway"])}
  end

  defp apply_task_edits(task, edits) do
    Enum.reduce(edits, task, fn e, acc ->
      old = to_string(e["old"] || ""); new = to_string(e["new"] || "")
      case String.split(acc, old) do
        [x, y] when old != "" -> x <> new <> y
        _ -> throw({:task_edit, old})
      end
    end)
  end

  defp propose(ctx, a, plan, name, prev, reasons) do
    # a revision names only what changes (often just access): the rest, the task above all, carries over
    # from the open version, else the started session has no task card and never gets a first turn
    a = if prev && is_list(a["task_edits"]) && blank?(a["task"]), do: Map.put(a, "task", apply_task_edits(g(g(prev, "body") || %{}, "task_md") || "", a["task_edits"])), else: a
    body = proposal_body(a, plan, name)
    body = if prev, do: Map.merge(g(prev, "body") || %{}, body, fn _, old, new -> if new in [nil, ""], do: old, else: new end), else: body
    # plan.access is the mode template when the revision names no access: keep the open version's
    # access (and mode/role) instead of silently dropping its writes and commit
    pb = (prev && g(prev, "body")) || %{}
    body = if prev && no_arg?(a["access"]) && pb["access"], do: Map.put(body, "access", pb["access"]), else: body
    body = if prev && no_arg?(a["mode"]) && pb["mode"], do: Map.merge(body, Map.take(pb, ["mode", "role"])), else: body
    pid = (prev && prev["id"]) || oid(ctx, "p")
    ver = if prev, do: (prev["version"] || 1) + 1, else: 1
    sha = :crypto.hash(:sha256, :erlang.term_to_binary(body)) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    {ask, card} = start_ask(ctx, 1, pid, name, body, reasons)
    base = %{"proposal" => pid, "name" => name, "parent" => ctx.session, "version" => ver, "sha" => sha, "ask" => ask, "body" => body}
    {evs, verb} =
      if prev do
        sup = if prev["ask"], do: [ev(ctx, 2, "ask.cancelled", %{"ask" => prev["ask"], "reason" => "superseded"})], else: []
        {[ev(ctx, 0, "session.proposal_revised", Map.merge(base, %{"prev_version" => prev["version"], "changed" => Polianka.Projection.Proposals.changed_fields(prev["body"], body)}), "revised #{name} v#{ver}"), card] ++ sup, "Revised"}
      else
        {[ev(ctx, 0, "session.proposed", base, "proposed #{name}"), card], "Proposed"}
      end
    ok(evs, "#{verb} #{name} (#{pid}, v#{ver}). Its start card waits for Lili (Start / Edit / Cancel); nothing runs until she starts it." <>
         if(reasons not in [nil, []], do: " Needs her because: #{Enum.join(reasons, "; ")}.", else: ""),
       %{"proposal" => pid, "name" => name, "version" => ver, "ask" => ask, "access_pending" => true, "launch" => false})
  end

  @doc """
  TS root.ts:1159 (P2 review): a Start card cancelled on any path (hub_ask_cancel, the proposer
  killed or completed, ...) resolves its open proposal; appended to a tool's events unless they already
  resolve it. A superseded card does not (its revision keeps the proposal open).
  """
  def close_cancelled_proposals({:ok, events, res}, ctx) when is_list(events) do
    resolved = MapSet.new(for e <- events, e["type"] == "session.proposal_resolved", do: g(e["payload"], "proposal"))
    cancelled = for e <- events, e["type"] == "ask.cancelled", (r = g(e["payload"], "reason")) != "superseded",
                    not String.starts_with?(to_string(r), "superseded"), do: g(e["payload"], "ask")

    extra =
      for ask <- Enum.uniq(cancelled), is_binary(ask),
          prop = Db.first(ctx.proj, "proposals", &(&1["ask"] == ask and &1["state"] == "open")),
          prop != nil, not MapSet.member?(resolved, prop["id"]) do
        prop
      end
      |> Enum.with_index(100)
      |> Enum.map(fn {prop, n} ->
        ev(ctx, n, "session.proposal_resolved", %{"proposal" => prop["id"], "parent" => prop["node"], "name" => prop["name"], "outcome" => "cancelled",
                                                  "by" => "system", "via" => "start card cancelled", "ask" => prop["ask"], "version" => prop["version"]},
           "cancelled #{prop["name"]}")
      end)

    {:ok, events ++ extra, res}
  end

  def close_cancelled_proposals(other, _ctx), do: other

  defp cancel_proposal(ctx, prop, via) do
    evs = [ev(ctx, 0, "session.proposal_resolved", %{"proposal" => prop["id"], "parent" => prop["node"], "name" => prop["name"], "outcome" => "cancelled", "via" => via, "ask" => prop["ask"]}, "cancelled #{prop["name"]}")] ++
      if(prop["ask"] && open_ask?(ctx, prop["ask"]), do: [ev(ctx, 1, "ask.cancelled", %{"ask" => prop["ask"], "reason" => "proposal_cancelled"})], else: [])
    ok(evs, "Cancelled the proposal #{prop["name"]} (#{prop["id"]}).", %{"proposal" => prop["id"], "outcome" => "cancelled"})
  end

  @doc """
  Lili answered a start card (G31/C41): `start`/`retry` launches the proposal, `cancel`/`stop`
  resolves it, `edit` leaves it (the parent revises). Returns the hub_spawn result or `:ignore`.
  """
  def answer_start_card(proj, topic, ask, option, now) do
    acc = ask["access"] || %{}
    prop = is_binary(acc["proposal"]) && Db.get(proj, "proposals", acc["proposal"])
    ctx = %{proj: proj, topic: topic, ts: now, key: "st" <> String.replace(to_string(ask["id"]), ~r/[^A-Za-z0-9]/, ""), session: ask["session"] || ask["node"],
            cwd: nil, edge: nil, actor: "human", models: nil, req: nil}
    cond do
      acc["op"] != "start" or not is_map(prop) or prop["state"] != "open" -> :ignore
      option in ~w(cancel stop) -> cancel_proposal(ctx, prop, "card")
      option in ~w(start retry) ->
        b = prop["body"] || %{}
        a = %{"name" => prop["name"], "task" => b["task_md"], "title" => b["title"], "mode" => b["mode"], "role" => b["role"],
              "access" => b["access"], "done_when" => b["done_when"], "effort" => b["effort"], "context" => b["context"],
              "harness" => b["harness"], "host" => b["host"], "waiting_on" => b["waiting_on"], "model" => b["model"], "thinking" => b["thinking"], "start" => true}
          |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()
        # the card answer comes from the web, not an edge: with no host the spawned events would be
        # appended and nothing launched (silently). Resolve one, or fail onto a Retry card.
        case start_host(a, ctx) do
          {:error, e} ->
            Logger.warning("start card #{ask["id"]} (proposal #{prop["id"]}): #{e}")
            start_failed(ctx, prop, e)
          host ->
            a = if is_binary(host), do: Map.put(a, "host", host), else: a
            case build("hub_spawn", a, ctx) do
              {:error, e} ->
                Logger.warning("start card #{ask["id"]} (proposal #{prop["id"]}): #{e}")
                start_failed(ctx, prop, e)
              r -> r
            end
        end
      true -> :ignore
    end
  end

  # host for a start-card launch: the proposal's, the parent's edge, else the only edge that is up;
  # nil when no edge link runs at all (tests, TS hub)
  @doc false
  def start_host(a, ctx) do
    cond do
      is_binary(a["host"]) and a["host"] != "" -> a["host"]
      not Polianka.Locality.local?(edge_core_name()) -> nil
      is_binary(h = edge_owner(ctx.session)) -> h
      true ->
        case edge_list() do
          %{} = m ->
            case for({h, %{up: true}} <- m, do: h) do
              [h] -> h
              [] -> {:error, "no edge host is up to launch on"}
              hs -> {:error, "parent #{ctx.session} has no edge and several are up (#{Enum.join(hs, ", ")}); set host"}
            end
          _ -> {:error, "edge link unavailable"}
        end
    end
  end

  @doc """
  Core hook for freshly appended events (glue: `Polianka.Core.ToolHandler` `{:appended, ...}`, after
  applying them): Lili's answers on start cards become the start/cancel/retry events to append.
  """
  def start_card_followups(proj, topic, events) do
    Enum.flat_map(events, fn
      %{"type" => "ask.answered", "payload" => %{"ask" => id} = p} = e ->
        ask = Db.get(proj, "asks", id)
        ans = p["answer"]
        opt = (if is_map(ans), do: ans["option"] || ans["id"], else: ans) |> to_string() |> String.downcase()
        if is_map(ask) and (ask["access"] || %{})["op"] == "start" do
          case answer_start_card(proj, topic, ask, opt, e["ts"] || e["received_at"]) do
            {:ok, evs, _} -> evs
            _ -> []
          end
        else
          []
        end
      _ -> []
    end)
  end

  # C41 (retryStart): a failed start keeps the proposal open with a fresh Retry/Stop card
  defp start_failed(ctx, prop, e) do
    {ask, card} = start_ask(ctx, 1, prop["id"], prop["name"], prop["body"] || %{}, nil, @retry_options, e)
    rev = ev(ctx, 0, "session.proposal_revised", %{"proposal" => prop["id"], "parent" => prop["node"], "name" => prop["name"], "version" => prop["version"],
                                                   "sha" => prop["current_sha"], "body" => prop["body"], "ask" => ask})
    ok([rev, card], "#{prop["name"]} could not start (#{e}); a Retry / Stop card is with Lili.", %{"proposal" => prop["id"], "ask" => ask, "failed" => e})
  end

  # every new session runs on jcode (pi sessions are no longer started; a pi root's children are jcode too)
  @doc false
  def spawn_harness(a, _ctx), do: Map.put(a, "harness", "jcode")

  defp launch(ctx, a, plan, name, prop) do
      # a proposal started by name alone (hub_spawn start:true) launches with the proposed task
      a = if prop && blank?(a["task"]), do: Map.put(a, "task", g(prop["body"], "task_md")), else: a
      sid = oid(ctx, "s")
      parent = Lookup.get(ctx, "sessions", ctx.session)
      # a host-routed launch is "starting" from the moment the hub records it: worktree prep can take ~20 s
      host = spawn_host(a, ctx)

      s =
        %{"id" => sid, "name" => name, "title" => a["title"], "parent" => ctx.session, "depth" => (g(parent, "depth") || 0) + 1,
          "kind" => a["harness"] || "jcode", "status" => if(host, do: "starting", else: "idle"), "model" => a["model"], "thinking" => a["thinking"],
          "mode" => plan.mode, "role" => plan.role, "created_at" => ctx.ts}
        |> Enum.reject(fn {_, v} -> v == nil end)
        |> Map.new()
        # C8: session.spawned carries the resolved access; the sandbox state follows in the edge's sandbox.changed
        |> Map.merge(%{"access" => plan.access, "sandbox" => nil})

      p = %{"session" => s, "task_card_ref" => nil, "task_excerpt" => a["task"] && trunc(a["task"], 300), "actor" => ctx.session, "spawn" => Map.take(a, ~w(task context done_when access start thread waiting_on effort))}
      p = if host, do: Map.put(p, "host", host), else: p

      # the launch goes to the host edge's link as an idempotent command (key = the session id)
      routed =
        case host && edge_command(host, "spawn:" <> sid, %{"op" => "spawn", "session" => sid, "spawn" => p["spawn"], "name" => name, "topic" => ctx.topic, "parent" => ctx.session, "role" => plan.role, "mode" => plan.mode, "access" => plan.access, "model" => a["model"], "thinking" => a["thinking"]} |> Map.merge(first_start_bounds(ctx, a, plan)), 600_000) do
          nil -> :ok
          {:ok, _} -> :ok
          e -> e
        end

      case routed do
        :ok ->
          waits = a["waiting_on"] |> List.wrap() |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.map(&%{"session" => &1})
          resolved =
            if prop,
              do: [ev(ctx, 3, "session.proposal_resolved", %{"proposal" => prop["id"], "parent" => prop["node"], "name" => name, "outcome" => "started", "session" => sid, "via" => "start", "ask" => prop["ask"]}, "started #{name}")] ++
                    if(prop["ask"] && open_ask?(ctx, prop["ask"]), do: [ev(ctx, 4, "ask.cancelled", %{"ask" => prop["ask"], "reason" => "started"})], else: []),
              else: []
          evs = [ev(ctx, 0, "session.spawned", p, "spawned #{name}"), seed_report(ctx, 1, sid, a["title"] || name, a["task"], a["done_when"], a["mode"])] ++
            if(waits != [], do: [on(ev(ctx, 2, "session.status", %{"node" => sid, "waiting_on" => waits}), sid)], else: []) ++ resolved
          ok(evs, "Spawned #{name} (#{sid})#{host && " on #{host}"}.",
             %{"session" => sid, "name" => name, "launch" => true} |> then(&if(host, do: Map.put(&1, "host", host), else: &1)))
        {:error, e} -> {:error, "hub_spawn: could not route to host #{host}: #{inspect(e)}"}
      end
  end

  # Rule 3: Lili's Start card on a topic with no approved bounds yet is the bounds card: answering
  # Start also saves the proposed bounds (topic folder + the start's write folders) as the topic's
  # project roots, once. Later sessions of the topic then launch inside them with no card.
  defp first_start_bounds(ctx, a, plan) do
    topic = Db.get(ctx.proj, "topics", ctx.topic)
    set = g(topic, "settings") || %{}

    with true <- ctx[:actor] == "human" and truthy?(a["start"]),
         [] <- Polianka.ProjectRoots.paths(set),
         [_ | _] = paths <- Polianka.Access.Bounds.proposed(g(topic, "folder") || ctx.cwd, plan.access) do
      %{"bounds" => paths}
    else
      _ -> %{}
    end
  end

  # F47: the ask's own session, one of its ancestors in the same topic, or Lili
  defp cancel_ask(a, ctx) do
    cond do
      not open_ask?(ctx, a["id"]) -> {:error, "hub_ask_cancel: no open ask #{a["id"]}"}
      not may_cancel_ask?(ctx, Lookup.get(ctx, "asks", a["id"])) -> {:error, "hub_ask_cancel: not your ask #{a["id"]} (only its session, an ancestor, or Lili)"}
      true -> ok([ev(ctx, 0, "ask.cancelled", %{"ask" => a["id"], "reason" => a["reason"] || "cancelled by its author"})], "Ask #{a["id"]} cancelled.", %{"ok" => true})
    end
  end

  # an obsolete assumption (resolved in text, overtaken by a new design): its session or an ancestor
  # withdraws it; the ledger entry is reverted by the agent (not a human confirm), so it leaves the
  # chat, Needs you and the feed, and the note keeps "withdrawn: <reason>" as the trace
  defp withdraw_assumption(l, a, ctx) do
    reason = a["reason"] |> to_string() |> String.trim()
    owner = l["by_node"]

    cond do
      l["topic"] not in [nil, ctx.topic] -> {:error, "hub_ask_cancel: #{l["id"]} is not in this topic"}
      l["status"] != "active" -> {:error, "hub_ask_cancel: assumption #{l["id"]} is already #{l["status"]}"}
      reason == "" -> {:error, "hub_ask_cancel: give a one-line reason why assumption #{l["id"]} is obsolete"}
      not (ctx[:actor] == "human" or owner == ctx.session or (owner == nil and root?(ctx)) or descendant?(ctx, owner)) ->
        {:error, "hub_ask_cancel: not your assumption #{l["id"]} (only its session, an ancestor, or Lili)"}
      true ->
        s = %{"target" => l["id"], "op" => "revert", "by" => by(ctx), "note" => "withdrawn: #{trunc(reason, 200)}", "ts" => ctx.ts}
        ok([ev(ctx, 0, "ledger.appended", %{"kind" => "status", "status" => s}, "assumption withdrawn: #{trunc(reason, 120)}")],
           "Assumption #{l["id"]} withdrawn: #{trunc(reason, 120)}", %{"ok" => true, "withdrawn" => l["id"]})
    end
  end

  defp may_cancel_ask?(ctx, ask) do
    owner = g(ask, "session") || g(ask, "node")
    cond do
      ctx[:actor] == "human" -> true
      g(ask, "topic") not in [nil, ctx.topic] -> false
      owner == nil -> root?(ctx)
      owner == ctx.session -> true
      true -> descendant?(ctx, owner)
    end
  end

  # Lili asked (the manager says so with lili_asked: true): relaunch a stopped session from its session
  # file (edge resume, like hub_session reopen) and queue the message behind the relaunch.
  @doc false
  # why a message to this session waits (its row's queued detail, a running turn or question), nil when it starts a turn
  def busy_note(%{"status_detail" => "queued: busy (" <> rest}), do: String.trim_trailing(rest, ")")
  def busy_note(%{"status" => "working"}), do: "working on a turn"
  def busy_note(%{"status" => "asking"}), do: "waiting for an answer"
  def busy_note(%{"status" => "starting"}), do: "starting"
  def busy_note(_), do: nil

  @doc false
  # an errored session says why ("errored: <short reason>"), a busy one what holds its messages
  def status_text(%{"status" => "errored"} = x), do: "errored" <> detail_suffix(x["status_detail"])
  def status_text(%{"status" => st, "status_detail" => "queued" <> _ = d}), do: "#{st} (#{d})"
  def status_text(x), do: to_string(x["status"])

  defp detail_suffix(d) when is_binary(d) and d != "", do: ": " <> d
  defp detail_suffix(_), do: ""

  defp resume_and_send(ctx, to, text, a) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    from = (me && (me["name"] || me["id"])) || ctx.session
    msg = "[polianka] message from #{from}:\n#{text}"
    as = if a["as"] == "follow_up", do: "follow_up", else: "steer"

    routed =
      with {:ok, _} <- resume_cmd(ctx, to["id"], "resume:#{ctx.key}:#{to["id"]}",
                               %{"op" => "resume", "session" => to["id"], "topic" => ctx.topic, "reason" => "resumed (Lili asked)", "actor" => "human", "via" => "manager"}) do
        deliver(ctx, to["id"], as, msg)
      end

    case routed do
      {:ok, how} ->
        p = %{"actor" => "human", "via" => "manager", "prev_completed_at" => to["completed_at"], "prev_outcome" => to["outcome"], "with_message" => true, "relaunched" => true}
        ok([on(ev(ctx, 0, "session.reopened", p, "↺ #{to["name"]} resumed"), to["id"]),
            ev(ctx, 1, "input.received", %{"node" => to["id"], "from" => ctx.session, "actor" => "agent", "text" => text, "as" => as})],
           "Resumed #{to["name"] || to["id"]} (it was #{to["status"]}) and delivered your message#{if how == :queued, do: " (queued until its host reconnects)", else: ""}. Don't wait or poll; continue or end your turn.",
           %{"to" => to["id"], "resumed" => true, "delivered" => to_string(how)})

      {:error, e} -> {:error, "hub_send: #{e}"}
    end
  end


  defp spawn_new(ctx, a, plan, name, human_start) do
            # G21/G22/G23 (accessrt.ts startsWithoutCard): widening starts wait for Lili's Start card
            case if(human_start, do: {:ok, "human"}, else: starts_without_card(ctx, a, plan)) do
              {:ok, _via} -> launch(ctx, a, plan, name, nil)
              {:card, reasons} -> propose(ctx, a, plan, name, nil, reasons)
            end
  end

  @ended ~w(complete completed stopped killed archived dead)
  defp live_named(_ctx, n) when not is_binary(n) or n == "", do: nil
  defp live_named(ctx, n),
    do: Db.first(ctx.proj, "sessions", &(&1["name"] == n and &1["topic"] in [ctx.topic, nil] and &1["status"] not in @ended and not truthy?(&1["is_root"])))

  # inline tables / markdown (root.ts:2373-2412) → attachments placed before the given ones
  defp inline(a, ctx, stem, tool) do
    tables = Inline.tables(a)
    snips = Inline.markdown(a)
    atts = Inline.table_attachments(tables, stem) ++ Inline.markdown_attachments(snips, stem, ctx.topic)
    tp = if tables == [], do: "", else: "\n\n" <> Enum.map_join(tables, "\n\n", &Inline.table_md/1)
    mp = Inline.markdown_preview(atts)
    {:ok, atts, tp <> if(mp == "", do: "", else: "\n\n" <> mp)}
  rescue
    e in ArgumentError -> {:error, "#{tool}: #{Exception.message(e)}"}
  end

  defp build_result(a, ctx, claim, rid, inl, preview) do
        key = a["key"] == true or (a["supersedes"] != nil and g(Lookup.get(ctx, "results", a["supersedes"]), "key") == 1)
        post = post(ctx, %{"takeaway" => claim, "text" => a["text"], "level" => if(key, do: "milestone", else: "fyi"),
                           "link_to" => %{"result" => rid}, "attachments" => a["attachments"]}, oid(ctx, "p"))
        post = Map.update!(post, "attachments", &(inl ++ &1))

        claim_fields =
          Map.take(a, ~w(label confidence evidence claim_id version_kind reason title summary method limitations ruled_out state))
          |> Enum.reject(fn {_, v} -> v in [nil, "", []] end)
          |> Map.new()
          |> Map.put_new("claim_id", rid)

        result =
          Map.merge(claim_fields, %{
            "id" => rid, "post" => post["id"], "node" => ctx.session, "created_at" => ctx.ts, "updated_at" => ctx.ts,
            "claim" => claim, "key" => key, "status" => "accepted", "thread" => a["thread"], "series" => a["series"],
            "metrics" => a["metrics"] || %{}, "supersedes" => a["supersedes"], "superseded_by" => nil,
            "provenance" => %{}, "review" => nil, "reviews" => []
          })

        prev_entry =
          a["supersedes"] &&
            Enum.find(Lookup.active_ledger(ctx), fn e ->
              e["type"] == "result" and g(e["fields"], "result") == a["supersedes"] and e["status"] == "active"
            end)

        entry =
          ledger_entry(ctx, oid(ctx, "L"), %{
            "type" => "result", "text" => trunc(claim, 300), "links" => [%{"kind" => "result", "ref" => rid}],
            "thread" => a["thread"], "fields" => %{"result" => rid, "claim" => claim, "key" => key, "review_status" => "accepted"}
          })
          |> then(fn e -> if prev_entry, do: Map.merge(e, %{"supersedes" => prev_entry["id"], "supersede_reason" => "superseded by #{rid}"}), else: e end)

        ok(
          [
            ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => entry}, "result #{entry["id"]}: #{entry["text"]}"),
            ev(ctx, 1, "result.created", %{"result" => result, "post" => post}, claim),
            status_note(ctx, 2, claim)
          ],
          "Result #{rid}#{if key, do: " (key)"}: #{claim}#{preview}",
          %{"result" => rid, "post" => post["id"], "key" => key}
        )
  end

  @version_kinds ~w(revised superseded narrowed retracted contested)

  # Claim versions (spec 1.3): claim_id names a claim (its first result id);
  # version_kind and reason go together; ruled_out needs a reason.
  defp claim_arg_error(a, ctx) do
    cid = a["claim_id"]
    kind = a["version_kind"]

    cond do
      not blank?(cid) and claim_head(ctx.proj, to_string(cid)) == nil -> "unknown claim #{cid} in claim_id"
      not blank?(cid) and blank?(kind) -> "version_kind is required with claim_id (#{Enum.join(@version_kinds, " | ")})"
      not blank?(kind) and kind not in @version_kinds -> "version_kind must be one of #{Enum.join(@version_kinds, " | ")}"
      not blank?(kind) and blank?(cid) and blank?(a["supersedes"]) -> "version_kind needs claim_id"
      not blank?(kind) and blank?(a["reason"]) -> "reason is required with version_kind"
      a["state"] not in [nil, "", "current", "ruled_out"] -> "state must be current or ruled_out"
      a["state"] == "ruled_out" and blank?(a["reason"]) -> "reason is required with state ruled_out"
      true -> nil
    end
  end

  # A new version supersedes the claim's newest result, so the old card leaves the feed as before.
  defp claim_chain(a, ctx) do
    cond do
      not blank?(a["claim_id"]) ->
        head = claim_head(ctx.proj, to_string(a["claim_id"]))
        Map.merge(a, %{"claim_id" => claim_of(ctx.proj, head), "supersedes" => a["supersedes"] || head["id"]})

      not blank?(a["supersedes"]) ->
        a
        |> Map.put("claim_id", claim_of(ctx.proj, Lookup.get(ctx, "results", a["supersedes"])))
        |> Map.put_new("version_kind", "revised")

      true ->
        a
    end
  end

  @doc false
  def claim_of(proj, r, depth \\ 0)
  def claim_of(_proj, nil, _), do: nil
  def claim_of(_proj, %{"claim_id" => cid}, _) when is_binary(cid) and cid != "", do: cid

  def claim_of(proj, r, depth) do
    case r["supersedes"] && depth < 50 && Db.get(proj, "results", r["supersedes"]) do
      prev when is_map(prev) -> claim_of(proj, prev, depth + 1)
      _ -> r["id"]
    end
  end

  # The newest result of a claim: the one nothing supersedes.
  defp claim_head(proj, cid) do
    case Db.get(proj, "results", cid) do
      nil -> Db.first(proj, "results", &(&1["claim_id"] == cid and &1["superseded_by"] in [nil, ""]))
      r -> follow(proj, r, 0)
    end
  end

  defp follow(proj, r, d) do
    case d < 50 && r["superseded_by"] not in [nil, ""] && Db.get(proj, "results", r["superseded_by"]) do
      nxt when is_map(nxt) -> follow(proj, nxt, d + 1)
      _ -> r
    end
  end

  defp figure_ids(doc, rev), do: for(b <- doc["blocks"], b["kind"] == "figure", b["rev"] == rev, b["blob"], do: to_string(b["blob"]))
end
