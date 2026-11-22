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

  @edge_only ~w(hub_worktree hub_git hub_kill hub_spec hub_fix hub_studio hub_treevee hub_cycle
    hub_delegate hub_approve hub_access_request hub_action hub_action_cancel hub_session hub_idea
    hub_thread hub_suggest propose_skill hub_handoff hub_run_approved)

  alias Polianka.EdgeLink.Core, as: EdgeCore

  @ledger_types ~w(fact decision policy agreement question idea todo risk result note assumption)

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
      proj: proj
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
  defp blank?(s), do: not is_binary(s) or String.trim(s) == ""
  defp by(ctx), do: %{"kind" => "agent", "node" => ctx.session, "via" => "tool"}

  # --------------------------------------------------------------------- build

  def build(tool, _args, _ctx) when tool in @edge_only,
    do: {:error, "#{tool}: handled on the edge (Polianka.Tools callbacks), not by core"}

  # hub_post (root.ts toolHubPost): post.created; attachments are passed through as given
  def build("hub_post", a, ctx) do
    if blank?(a["takeaway"]) do
      {:error, "hub_post: takeaway is required"}
    else
      post = post(ctx, a, oid(ctx, "p"))
      atts = post["attachments"]
      n = length(atts)

      ok(
        [ev(ctx, 0, "post.created", post, post["takeaway"]), status_note(ctx, 1, post["takeaway"])],
        "Posted #{post["id"]}: #{post["takeaway"]}#{if n > 0, do: " (#{n} attachment#{if n > 1, do: "s"})"}.",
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

      true ->
        claim = String.trim(claim)
        rid = oid(ctx, "r")
        key = a["key"] == true or (a["supersedes"] != nil and g(Db.get(ctx.proj, "results", a["supersedes"]), "key") == 1)
        post = post(ctx, %{"takeaway" => claim, "text" => a["text"], "level" => if(key, do: "milestone", else: "fyi"),
                           "link_to" => %{"result" => rid}, "attachments" => a["attachments"]}, oid(ctx, "p"))

        claim_fields = Map.take(a, ~w(label confidence evidence)) |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()

        result =
          Map.merge(claim_fields, %{
            "id" => rid, "post" => post["id"], "node" => ctx.session, "created_at" => ctx.ts, "updated_at" => ctx.ts,
            "claim" => claim, "key" => key, "status" => "accepted", "thread" => a["thread"], "series" => a["series"],
            "metrics" => a["metrics"] || %{}, "supersedes" => a["supersedes"], "superseded_by" => nil,
            "provenance" => %{}, "review" => nil, "reviews" => []
          })

        prev_entry =
          a["supersedes"] &&
            Db.first(ctx.proj, "ledger_entries", fn e ->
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
          "Result #{rid}#{if key, do: " (key)"}: #{claim}",
          %{"result" => rid, "post" => post["id"], "key" => key}
        )
    end
  end

  # hub_status: session.status with the agent's own board fields
  def build("hub_status", a, ctx) do
    p =
      %{"status" => "working"}
      |> put_if("status_detail", a["status_detail"] && trunc(a["status_detail"], 200))
      |> put_if("next_step", a["next_step"] && trunc(a["next_step"], 200))
      |> then(fn p -> if Map.has_key?(a, "waiting_on"), do: Map.put(p, "waiting_on", List.wrap(a["waiting_on"])), else: p end)

    events = [ev(ctx, 0, "session.status", p)]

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
      id = oid(ctx, "a")

      ask =
        a
        |> Map.take(~w(kind takeaway body options questions allow_partial recommended evidence irreversible_class
                       blocking meanwhile allow_free_text supersedes unblocks reversible files risk))
        |> Map.merge(%{"id" => id, "node" => ctx.session, "session" => ctx.session, "status" => "open", "created_at" => ctx.ts})
        |> Map.put_new("kind", "question")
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
  end

  def build("hub_ask_cancel", a, ctx) do
    if open_ask?(ctx, a["id"]),
      do: ok([ev(ctx, 0, "ask.cancelled", %{"ask" => a["id"], "reason" => a["reason"] || "cancelled by its author"})], "Ask #{a["id"]} cancelled.", %{"ok" => true}),
      else: {:error, "hub_ask_cancel: no open ask #{a["id"]}"}
  end

  # hub_spawn (children.ts spawn): session.spawned; launching the process is the edge's job
  def build("hub_spawn", a, ctx) do
    limit = live_limit(ctx)

    cond do
      blank?(a["task"]) and blank?(a["name"]) ->
      {:error, "hub_spawn: task is required"}

      limit != nil and live_count(ctx) >= limit ->
        {:error, "hub_spawn: this topic allows #{limit} live sessions (topic setting max_live_sessions)"}

      (host = spawn_host(a, ctx)) && match?({:error, _}, edge_up(host)) ->
        {:error, "hub_spawn: " <> elem(edge_up(host), 1)}

      true ->
      sid = oid(ctx, "s")
      parent = Db.get(ctx.proj, "sessions", ctx.session)
      name = a["name"] || "child-#{String.slice(ctx.key, -6, 6)}"

      s =
        %{"id" => sid, "name" => name, "title" => a["title"], "parent" => ctx.session, "depth" => (g(parent, "depth") || 0) + 1,
          "kind" => a["harness"] || "jcode", "status" => "idle", "model" => a["model"], "thinking" => a["thinking"],
          "mode" => a["mode"], "role" => a["role"], "created_at" => ctx.ts}
        |> Enum.reject(fn {_, v} -> v == nil end)
        |> Map.new()

      p = %{"session" => s, "task_card_ref" => nil, "task_excerpt" => a["task"] && trunc(a["task"], 300), "actor" => ctx.session, "spawn" => Map.take(a, ~w(task context done_when access start thread waiting_on effort))}
      host = spawn_host(a, ctx)
      p = if host, do: Map.put(p, "host", host), else: p

      # the launch goes to the host edge's link as an idempotent command (key = the session id)
      routed =
        case host && EdgeCore.command(host, "spawn:" <> sid, %{"op" => "spawn", "session" => sid, "spawn" => p["spawn"], "name" => name, "topic" => ctx.topic, "parent" => ctx.session, "role" => a["role"], "mode" => a["mode"], "model" => a["model"], "thinking" => a["thinking"]}, 600_000, edge_core()) do
          nil -> :ok
          {:ok, _} -> :ok
          e -> e
        end

      case routed do
        :ok ->
          ok([ev(ctx, 0, "session.spawned", p, "spawned #{name}")], "Spawned #{name} (#{sid})#{host && " on #{host}"}.",
             %{"session" => sid, "name" => name, "launch" => true} |> then(&if(host, do: Map.put(&1, "host", host), else: &1)))
        {:error, e} -> {:error, "hub_spawn: could not route to host #{host}: #{inspect(e)}"}
      end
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
      to["status"] in ["stopped", "killed"] -> {:error, "hub_send: target_stopped"}
      to["status"] == "complete" -> {:error, "hub_send: target_complete: #{to["name"]} is marked complete. Reopen it only if Lili asked, else start a new session."}
      text == "" -> {:error, "hub_send: text required"}
      true ->
        me = Db.get(ctx.proj, "sessions", ctx.session)
        from = (me && (me["name"] || me["id"])) || ctx.session
        anc = ancestor?(ctx, ctx.session, to["id"])
        msg = "[from #{from}#{if anc, do: "", else: "; reply with hub_send to \"#{from}\""}] #{text}"
        as = if a["as"] == "steer", do: "steer", else: "follow_up"
        case deliver(ctx, to["id"], as, msg) do
          {:ok, how} ->
            ok([ev(ctx, 0, "input.received", %{"node" => to["id"], "from" => ctx.session, "actor" => "agent", "text" => text, "as" => as})],
               "Delivered to #{to["name"] || to["id"]}#{if how == :queued, do: " (queued; it gets it when its host reconnects)", else: ""}. Don't wait or poll; continue or end your turn.",
               %{"to" => to["id"], "delivered" => to_string(how)})
          {:error, e} -> {:error, "hub_send: #{e}"}
        end
    end
  end

  def build("contact_parent", a, ctx) do
    me = Db.get(ctx.proj, "sessions", ctx.session)
    reason = if a["reason"] in ~w(blocked fyi done message), do: a["reason"], else: "fyi"
    case g(me, "parent") do
      nil -> {:error, "contact_parent: this session has no parent"}
      parent ->
        name = g(me, "name") || ctx.session
        body = to_string(a["message"] || "")
        msg =
          if reason == "message",
            do: "[polianka] message from #{name} (reply with hub_send to \"#{name}\"):\n#{body}",
            else: "[polianka] report from #{name} (#{reason}):\n#{body}"
        # reports for Lili (fyi) stay cards; messages, blocked and done reach the parent agent
        routed = if reason == "fyi", do: {:ok, :recorded}, else: deliver(ctx, parent, "follow_up", msg)
        case routed do
          {:ok, _} ->
            p = %{"node" => parent, "from" => ctx.session, "actor" => "agent", "text" => body, "reason" => reason, "turn_kind" => a["turn_kind"]}
            ok([ev(ctx, 0, "input.received", p, body)], "Delivered to your parent. Don't wait or poll; continue other work or end your turn.", %{"to" => parent, "reason" => reason})
          {:error, e} -> {:error, "contact_parent: #{e}"}
        end
    end
  end

  # the target's edge (session row host, else the link's owner of the session, else the caller's edge);
  # no edge link (core only / TS-hosted) → the event alone, the TS root delivers it
  defp deliver(ctx, sid, as, msg) do
    host = msg_host(ctx, sid)
    if host == nil do
      {:ok, :recorded}
    else
      cmd = %{"op" => "rpc", "session" => sid, "topic" => ctx.topic, "rpc" => %{"type" => as, "message" => msg}}
      # durable on core and delivered once; a message waits up to a day for an offline host
      case EdgeCore.command(host, "msg:" <> ctx.key, cmd, 86_400_000, edge_core()) do
        {:ok, _} -> {:ok, if(edge_up(host) == :ok, do: :delivered, else: :queued)}
        {:error, e} -> {:error, "could not deliver via host #{host}: #{inspect(e)}"}
        other -> {:error, "could not deliver via host #{host}: #{inspect(other)}"}
      end
    end
  end

  defp msg_host(ctx, sid) do
    row = Db.get(ctx.proj, "sessions", sid)
    cond do
      is_binary(g(row, "host")) and g(row, "host") != "" -> row["host"]
      Process.whereis(edge_core_name()) == nil -> nil
      is_binary(o = EdgeCore.owner(sid, edge_core())) -> o
      is_binary(ctx[:edge]) -> ctx[:edge]
      true -> nil
    end
  end

  defp ancestor?(ctx, anc, sid, n \\ 0)
  defp ancestor?(_ctx, _anc, nil, _), do: false
  defp ancestor?(_ctx, _anc, _sid, n) when n > 20, do: false
  defp ancestor?(ctx, anc, sid, n) do
    case g(Db.get(ctx.proj, "sessions", sid), "parent") do
      ^anc -> true
      p -> ancestor?(ctx, anc, p, n + 1)
    end
  end

  # ledger (ledger.ts append/supersede)
  def build("ledger_append", a, ctx) do
    cond do
      a["type"] not in @ledger_types -> {:error, "ledger_append: type must be one of #{Enum.join(@ledger_types, ", ")}"}
      blank?(a["text"]) -> {:error, "ledger_append: text is required"}
      true ->
        e = ledger_entry(ctx, oid(ctx, "L"), Map.take(a, ~w(type text body level tags links thread pinned scope source_msg fields)))
        ok([ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "#{e["type"]} #{e["id"]}: #{e["text"]}")],
           "Ledger #{e["type"]} #{e["id"]} recorded.", %{"id" => e["id"]})
    end
  end

  def build("ledger_supersede", a, ctx) do
    old = Db.get(ctx.proj, "ledger_entries", a["id"])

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
    w = Db.get(ctx.proj, "watches", a["id"])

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
    rec = Db.get(ctx.proj, "intents", a["id"])

    cond do
      rec == nil -> {:error, "intent_end: unknown intent #{a["id"]}"}
      rec["node"] != ctx.session and not root?(ctx) -> {:error, "intent_end: only the session that began it (or the manager) may end it"}
      a["outcome"] not in ~w(ok failed launched) -> {:error, "intent_end: outcome: ok | failed | launched"}
      true ->
        p = %{"intent" => rec["id"], "outcome" => a["outcome"], "evidence" => a["evidence"], "extracted" => a["extracted"] || %{}}
        ok([ev(ctx, 0, "intent.completed", p)], "Intent #{rec["id"]} #{a["outcome"]}.", %{"ok" => true})
    end
  end

  # report_update (reports.ts): a new report revision
  def build("report_update", a, ctx) do
    cur = Db.get(ctx.proj, "reports", ctx.session)
    doc = (cur && cur["report"]) || %{"blocks" => []}
    rev = ((cur && cur["rev"]) || 0) + 1

    doc =
      Enum.reduce(~w(title subtitle result next), doc, fn k, d -> if Map.has_key?(a, k), do: Map.put(d, k, a[k]), else: d end)
      |> then(fn d -> if a["body"], do: put_block(d, %{"id" => "body", "kind" => "text", "text" => a["body"]}, rev), else: d end)
      |> apply_ops(a["ops"] || [], rev)
      |> Map.merge(%{"rev" => rev, "updated_at" => ctx.ts})

    p = %{"session" => ctx.session, "rev" => rev, "ops" => a["ops"] || [], "note" => a["note"], "report" => doc, "pin" => a["pin"]}
    ok([ev(ctx, 0, "report.updated", p, a["note"] || "report rev #{rev}")], "Report updated to rev #{rev}.", %{"rev" => rev})
  end

  def build("hub_result_update", a, ctx) do
    case Db.get(ctx.proj, "results", a["result"]) do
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
    ss = ss |> Enum.sort_by(& &1["id"]) |> Enum.map(&Map.take(&1, ~w(id name status status_detail parent)))
    ok([], ss |> Enum.map(&"#{&1["name"]} (#{&1["id"]}) #{&1["status"]}") |> Enum.join("\n") |> default("No sessions."), %{"sessions" => ss})
  end

  def build(tool, _a, _ctx), do: {:error, "unknown tool #{tool}"}

  # --------------------------------------------------------------------- helpers

  defp post(ctx, a, id) do
    links = a["link_to"] || %{}
    %{
      "id" => id, "node" => ctx.session, "takeaway" => trunc(String.trim(a["takeaway"]), 300), "text" => a["text"],
      "level" => a["level"] || "fyi", "links" => links, "created_at" => ctx.ts,
      "attachments" => Enum.map(List.wrap(a["attachments"]), &attachment/1)
    }
    |> then(fn p -> if a["to_topic"], do: Map.put(p, "to_topic", a["to_topic"]), else: p end)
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

  defp apply_ops(doc, ops, rev) do
    Enum.reduce(List.wrap(ops), doc, fn
      %{"op" => op, "id" => id} = o, d when op in ["remove", "delete"] ->
        _ = o
        Map.update(d, "blocks", [], fn bs -> Enum.reject(bs, &(&1["id"] == id)) end)

      %{"id" => _} = o, d ->
        put_block(d, Map.drop(o, ["op"]), rev)

      _, d ->
        d
    end)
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

  defp open_ask?(ctx, id), do: g(Db.get(ctx.proj, "asks", id), "status") == "open"

  defp find_session(ctx, to) when is_binary(to) do
    Db.get(ctx.proj, "sessions", to) ||
      Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == to))
  end

  defp find_session(_, _), do: nil

  defp root?(ctx), do: g(Db.get(ctx.proj, "topics", ctx.topic), "root_session") == ctx.session

  defp descendant?(ctx, sid), do: root?(ctx) or descendant?(ctx, sid, 0)
  defp descendant?(_ctx, nil, _), do: false
  defp descendant?(_ctx, _, 20), do: false

  defp descendant?(ctx, sid, n) do
    parent = g(Db.get(ctx.proj, "sessions", sid), "parent")
    parent == ctx.session or descendant?(ctx, parent, n + 1)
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
      Process.whereis(edge_core_name()) == nil -> nil
      true ->
        case EdgeCore.owner(ctx.session, edge_core()) do
          e when is_binary(e) -> e
          _ -> nil
        end
    end
  end

  defp edge_up(host) do
    case EdgeCore.edges(edge_core()) do
      %{^host => %{up: true}} -> :ok
      %{^host => %{up: false, since: t}} -> {:error, "host #{host} is offline since #{iso(t)}"}
      %{} -> {:error, "host #{host} is offline since never (no link from it yet)"}
      {:error, _} -> {:error, "host #{host} is offline since unknown (edge link unavailable)"}
    end
  end

  defp edge_core, do: Application.get_env(:polianka, :edge_core, EdgeCore)
  defp edge_core_name do
    case edge_core() do
      a when is_atom(a) -> a
      _ -> EdgeCore
    end
  end

end
