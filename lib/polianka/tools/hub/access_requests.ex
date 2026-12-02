defmodule Polianka.Tools.Hub.AccessRequests do
  @moduledoc """
  Access tools: `hub_access_request`, `hub_propose_roots`, `hub_request_topic_access`, `hub_access`,
  and the answers to their cards.
  """

  alias Polianka.Access.Judge
  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.AccessDelta
  alias Polianka.Tools.Hub.AccessNoops
  alias Polianka.Tools.Hub.Lookup
  alias Polianka.Tools.Hub.SettingsRequests
  require Logger
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  import Polianka.Tools.Hub.AccessDelta,
    only: [
      access_add: 1,
      add_lines: 2,
      broad_write?: 1,
      merge_add: 2,
      topic_access_titles: 1,
      unknown_access_keys: 1,
      unknown_routes: 1
    ]

  @request_options [
    %{
      "id" => "allow",
      "label" => "Allow",
      "description" => "added; the session restarts with it at a tool-call boundary or when its turn ends"
    },
    %{"id" => "deny", "label" => "Deny", "description" => "the session is told no and continues without it"},
    %{"id" => "edit", "label" => "Edit", "description" => "allow your edited access instead"}
  ]

  # a broad write (/, *, ~) is past the manager's bounds: it may only decline the request
  @broad_refusal "a broad write (/, *, ~)"

  @refused_options [
    %{
      "id" => "deny",
      "label" => "Deny",
      "description" => "outside your bounds: the session is told no and continues without it"
    }
  ]

  @roots_options [
    %{
      "id" => "approve",
      "label" => "Approve",
      "description" => "saved as the topic's project roots, as in topic settings"
    },
    %{"id" => "reject", "label" => "Reject", "description" => "project roots stay as they are"}
  ]

  @topic_grant_options [
    %{
      "id" => "allow",
      "label" => "Allow",
      "description" => "the topic manager may approve requests inside it without asking you, until you revoke it"
    },
    %{"id" => "deny", "label" => "Deny", "description" => "the topic stays as it is"}
  ]

  @doc false
  def hub_access_request(a, ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    why = ledger_why(a["why"])
    add = access_add(a)

    cond do
      me == nil ->
        {:error, "hub_access_request: unknown session #{ctx.session}"}

      root?(ctx) ->
        {:error, "hub_access_request: the manager's access is fixed (read-only): delegate the work to a session"}

      why == "" ->
        {:error, "hub_access_request: why: one line on why the task needs it"}

      is_map(a["add"]) and Enum.any?(~w(upload publish data_delete), &Map.has_key?(a["add"], &1)) ->
        {:error,
         "hub_access_request: upload / publish / data_delete are not sandbox access: run the exact command through hub_run_approved (class upload, publish or data_delete); Lili approves it there, or proposes a standing grant on that card"}

      SettingsRequests.keys?(a) ->
        SettingsRequests.request(a, ctx, me, why)

      (unknown = unknown_access_keys(a)) != [] ->
        {:error,
         "hub_access_request: #{Enum.join(unknown, ", ")} cannot be granted as sandbox access, nothing was requested. " <>
           "Expressible: write, data_write, commit, network, jobs, job_hosts. " <> unknown_routes(unknown)}

      true ->
        request_judged(a, ctx, me, add, why)
    end
  end

  # judged against the one enforced record (what the sandbox really allows), with every path
  # spelled canonically: only what that record lacks can reach Lili
  defp request_judged(a, ctx, me, add, why) do
    cur = current_access(me)
    name = me["name"] || ctx.session
    open = open_access_ask(ctx)
    cwd = me["cwd"] || ctx.cwd
    rec = Judge.running(me, cur)
    missing = Judge.missing(rec, add, cwd, cur)
    lines = add_lines(%{}, missing)
    # what the running sandbox lacks even though the declared access has it: granted, not yet applied
    unapplied = add_lines(%{}, Judge.missing(rec, add, cwd))

    cond do
      lines == [] and unapplied != [] -> granted_not_applied(unapplied)
      lines == [] -> granted_request(ctx, name, rec, add, cwd, why)
      # Option E: an identical (or narrower) ask attaches to the open card; a wider one replaces it below
      open && add_lines(open["access"]["proposed"] || %{}, missing) == [] -> attach_to_open(open)
      true -> request_card(a, ctx, me, {name, cur, cwd}, {missing, add, open}, why)
    end
  end

  defp open_access_ask(ctx) do
    Db.first(
      ctx.proj,
      "asks",
      &(&1["status"] == "open" and &1["irreversible_class"] == "access" and
          &1["access"]["op"] == "request" and (&1["session"] == ctx.session or &1["access"]["session"] == ctx.session))
    )
  end

  defp attach_to_open(open) do
    {who, answerer} =
      if open["access"]["route"] == "manager",
        do: {"is with your manager", "its"},
        else: {"is with Lili", "her"}

    ok(
      [],
      "Access request #{open["id"]} (#{Enum.join(open["access"]["lines_add"] || open["access"]["lines"] || [], ", ")}) already covers this and #{who}; wait for #{answerer} answer.",
      %{"ask" => open["id"], "duplicate" => true}
    )
  end

  defp request_card(a, ctx, me, {name, cur, _cwd}, {missing, full, open}, why) do
    case auto_access(ctx, me, name, cur, missing, open, why) do
      nil ->
        # the topic's manager answers every access request (no card to her); a broad write (/, *, ~) is
        # outside its bounds, so it may only decline that one, with the refusal on the card
        merged = if open, do: merge_add(open["access"]["add"] || %{}, full), else: full
        route = if manager_routes?(ctx), do: "manager"
        refusal = if route && not manager_answers?(ctx, merged), do: @broad_refusal
        {:ok, evs, res} = access_card(ctx, me, name, cur, missing, open, why, a["meanwhile"], route, refusal)
        {:ok, evs, update_in(res["details"], &Map.delete(&1, "ask_record"))}

      res ->
        res
    end
  end

  @doc false
  def hub_propose_roots(a, ctx) do
    why = ledger_why(a["why"])
    raw = root_paths(a)
    checked = Enum.map(raw, &{&1, Polianka.ProjectRoots.validate(&1)})
    bad = for {p, {:error, e}} <- checked, do: "#{p}: #{e}"
    {have, _} = topic_roots(ctx)
    paths = for({_, {:ok, p}} <- checked, uniq: true, do: p) -- have

    cond do
      not root?(ctx) ->
        {:error, "hub_propose_roots: the topic manager's tool"}

      raw == [] ->
        {:error, "hub_propose_roots: paths: the absolute folders to approve as project roots"}

      bad != [] ->
        {:error, "hub_propose_roots: " <> Enum.join(bad, "; ")}

      paths == [] ->
        ok([], "Already approved project roots; nothing to ask.", %{"noop" => true})

      why == "" ->
        {:error, "hub_propose_roots: why: one line on why the topic needs these roots"}

      true ->
        roots_card(ctx, paths, have, why)
    end
  end

  defp root_paths(a) do
    List.wrap(a["paths"] || a["roots"])
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp roots_card(ctx, paths, have, why) do
    id = oid(ctx, "a")

    access = %{
      "op" => "project_roots",
      "session" => ctx.session,
      "paths" => paths,
      "lines" => paths,
      "current" => have,
      "why" => why
    }

    ask = roots_ask(ctx, id, {paths, have}, why, access) |> route_to_manager(ctx)

    ok(
      [ev(ctx, 0, "ask.created", ask, ask["takeaway"])],
      "Project roots card #{id} #{where_card(ctx)}. Carry on; her answer arrives as a message.",
      %{"ask" => id, "paths" => paths}
    )
  end

  defp roots_ask(ctx, id, {paths, have}, why, access) do
    list = Enum.map_join(paths, "\n", &("- `" <> &1 <> "`"))

    %{
      "id" => id,
      "node" => ctx.session,
      "session" => ctx.session,
      "status" => "open",
      "created_at" => ctx.ts,
      "kind" => "question",
      "takeaway" =>
        "Approve #{length(paths)} project root#{if length(paths) == 1, do: "", else: "s"}: #{Enum.map_join(paths, ", ", &Path.basename/1)}",
      "body" =>
        "The manager proposes these project roots:\n\n#{list}\n\nWhy: #{why}" <>
          if(have == [], do: "", else: "\n\nAlready approved: #{Enum.join(have, ", ")}"),
      "options" => @roots_options,
      "blocking" => false,
      "meanwhile" => "carries on without them",
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => access
    }
  end

  @doc false
  def hub_request_topic_access(a, ctx) do
    why = ledger_why(a["why"])
    add = access_add(a)
    raw = if is_map(a["add"]), do: a["add"], else: %{}
    wants_read = Map.has_key?(raw, "read") or Map.has_key?(a, "read")
    a2 = a |> Map.delete("read") |> Map.update("add", %{}, &if(is_map(&1), do: Map.delete(&1, "read"), else: &1))

    case topic_request_error(ctx, {a2, raw}, why, add) do
      nil -> topic_request_decide(a, ctx, add, wants_read, why)
      msg -> {:error, msg}
    end
  end

  # the error a topic access request is refused with, or nil when it is well formed
  defp topic_request_error(ctx, {a2, raw}, why, add) do
    cond do
      not root?(ctx) ->
        "hub_request_topic_access: the topic manager's tool (a session asks for itself with hub_access_request)"

      Enum.any?(~w(upload publish data_delete), &Map.has_key?(raw, &1)) ->
        "hub_request_topic_access: upload / publish / data_delete are not topic access: they stay one card per action (a session runs them through hub_run_approved, class upload, publish or data_delete)"

      (unknown = unknown_access_keys(a2)) != [] ->
        "hub_request_topic_access: #{Enum.join(unknown, ", ")} cannot be granted as topic access, nothing was requested. " <>
          "Expressible: write, data_write, commit, network, jobs, job_hosts. " <> unknown_routes(unknown)

      why == "" ->
        "hub_request_topic_access: why: one line on why the topic needs it"

      (rel = Enum.reject(add["write"] ++ add["data_write"], &String.starts_with?(&1, ["/", "~/"]))) != [] ->
        "hub_request_topic_access: write paths must be absolute (every session has its own folder): #{Enum.join(rel, ", ")}"

      true ->
        nil
    end
  end

  defp topic_request_decide(a, ctx, add, wants_read, why) do
    cur = topic_access_now(ctx)
    open = open_topic_grant(ctx)

    cond do
      add_lines(%{}, add) == [] and wants_read ->
        ok(
          [],
          "Reading needs no grant: every session can already read everything except the masked secrets (~/.ssh and the like), which no grant unmasks. Nothing to ask.",
          %{"noop" => true}
        )

      add_lines(%{}, add) == [] ->
        {:error,
         "hub_request_topic_access: add: name at least one of write, data_write, commit, network, jobs, job_hosts"}

      add_lines(cur, add) == [] ->
        ok([], "Lili already allowed the manager this topic-wide access; nothing to ask.", %{"noop" => true})

      open && add_lines(open["access"]["proposed"] || %{}, add) == [] ->
        ok([], "Topic access request #{open["id"]} already covers this and is with Lili; wait for her answer.", %{
          "ask" => open["id"],
          "duplicate" => true
        })

      true ->
        topic_card(a, ctx, cur, add, open, why)
    end
  end

  defp open_topic_grant(ctx) do
    Db.first(
      ctx.proj,
      "asks",
      &(&1["status"] == "open" and &1["access"]["op"] == "topic_grant" and &1["session"] == ctx.session)
    )
  end

  defp topic_card(a, ctx, cur, add, open, why) do
    # a wider ask replaces the open one: Lili sees one card with everything
    prior = if open, do: open["access"]["proposed"] || %{}, else: %{}
    proposed = merge_add(prior, add)
    lines = add_lines(cur, proposed)
    id = oid(ctx, "a")

    ask =
      topic_ask(ctx, id, a["meanwhile"], {proposed, lines}, topic_grant_access(ctx, proposed, lines, cur, why))
      |> route_to_manager(ctx)

    cancel =
      if open,
        do: [ev(ctx, 2, "ask.cancelled", %{"ask" => open["id"], "reason" => "merged_into_new_request"})],
        else: []

    ok(
      [ev(ctx, 0, "ask.created", ask, ask["takeaway"])] ++ cancel,
      "Topic access card #{id} #{where_card(ctx)} (#{Enum.join(lines, "; ")}). One approval covers every session of the topic, jobs included. Carry on; her answer arrives as a message.",
      %{"ask" => id, "lines" => lines}
    )
  end

  defp topic_grant_access(ctx, proposed, lines, cur, why) do
    %{
      "op" => "topic_grant",
      "session" => ctx.session,
      "topic" => ctx.topic,
      "proposed" => proposed,
      "lines" => lines,
      "lines_add" => lines,
      "current" => cur,
      "why" => why
    }
  end

  defp topic_ask(ctx, id, meanwhile, {proposed, lines}, access) do
    list = Enum.map_join(lines, "\n", &("- " <> &1))

    %{
      "id" => id,
      "node" => ctx.session,
      "session" => ctx.session,
      "status" => "open",
      "created_at" => ctx.ts,
      "kind" => "question",
      "takeaway" => "Allow topic-wide access: #{Enum.join(topic_access_titles(proposed), ", ")}",
      "body" =>
        "The manager asks for this access as its allowance: it may approve session requests inside it (kept until you revoke it in Access). Sessions get nothing automatically.\n\n#{list}\n\nWhy: #{access["why"]}\n\n" <>
          "Upload, publish and data_delete stay one card per action either way.",
      "options" => @topic_grant_options,
      "blocking" => false,
      "meanwhile" => meanwhile || "carries on without it",
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => access
    }
  end

  # hub_access: the one enforced access record, read-only (the same data the prompt line, the
  # sandbox and hub_access_request's judge use)
  @doc false
  def hub_access(_a, ctx) do
    case Lookup.get(ctx, "sessions", ctx.session) do
      nil ->
        {:error, "hub_access: unknown session #{ctx.session}"}

      me ->
        rec = Polianka.Access.of_row(Map.put(me, "access", current_access(me)))
        v = Polianka.Access.view(rec)
        w = Enum.map_join(v["writable"], "\n", &"  #{&1["path"]}#{if &1["delete"], do: "", else: " (no delete)"}")

        masked =
          if v["masked"] == [],
            do: "none",
            else:
              Enum.join(Enum.take(v["masked"], 12), ", ") <>
                if(length(v["masked"]) > 12, do: ", … (#{length(v["masked"])})", else: "")

        ro = if v["read_only"] == [], do: "none", else: Enum.join(v["read_only"], ", ")
        routes = Enum.map_join(v["routes"], "\n", &"  #{&1["name"]}: #{&1["for"]}\n    #{&1["call"]}")

        ok(
          [],
          "Your access (source: #{v["source"]}; cwd #{v["cwd"]}):\nWritable:\n#{w}\n" <>
            "Private /tmp: #{v["tmp"] || "no"}\nRead-only overlays: #{ro}\nMasked (secrets, unreadable): #{masked}\n" <>
            "Network: #{v["network"]} · commits: #{v["commit"]} · jobs: #{v["jobs"]}\nRoutes:\n#{routes}\n" <>
            "Anything listed as writable needs no request. If a write there still fails, it is a polianka bug: tell the manager, don't work around it.",
          v
        )
    end
  end

  def request_options, do: @request_options

  defp access_card(ctx, me, name, cur, add, open, why, meanwhile, route \\ nil, refusal \\ nil) do
    # a still-open request merges into the new one (TS merged_into_new_request)
    {base_add, cancel} =
      if open,
        do:
          {merge_add(open["access"]["add"] || %{}, add),
           [ev(ctx, 2, "ask.cancelled", %{"ask" => open["id"], "reason" => "merged_into_new_request"})]},
        else: {add, []}

    r = %{
      ctx: ctx,
      id: oid(ctx, "a"),
      name: name,
      cur: cur,
      why: why,
      add: base_add,
      next: merge_access(cur, base_add),
      lines: add_lines(cur, base_add),
      meanwhile: if(is_binary(meanwhile) and String.trim(meanwhile) != "", do: String.trim(meanwhile)),
      refusal: refusal
    }

    ask = request_ask(r, request_access(r, me, route))

    ok(request_events(r, ask) ++ cancel, request_text(r.id, route, r.meanwhile), %{
      "ask" => r.id,
      "lines" => r.lines,
      "proposed" => r.next,
      "merged" => open && open["id"],
      "ask_record" => ask
    })
  end

  defp request_events(r, ask) do
    [
      ev(r.ctx, 0, "ask.created", ask, ask["takeaway"]),
      ev(
        r.ctx,
        1,
        "session.access_proposed",
        request_proposed(r),
        "#{r.name} asks for access: #{Enum.join(r.lines, ", ")}"
      )
    ]
  end

  defp request_access(r, me, route) do
    access = %{
      "op" => "request",
      "session" => r.ctx.session,
      "session_name" => r.name,
      "mode" => me["mode"],
      "settings" => Polianka.Settings.of_row(me),
      "role" => me["role"],
      "model" => me["model"],
      "thinking" => me["thinking"],
      "task" => me["title"],
      "proposed" => r.next,
      "current" => r.cur,
      "lines" => r.lines,
      "add" => r.add,
      "why" => r.why,
      "lines_add" => r.lines,
      "widened" => true,
      "meanwhile" => r.meanwhile
    }

    access = if r.refusal, do: Map.put(access, "refusal", r.refusal), else: access
    if route, do: Map.put(access, "route", route), else: access
  end

  defp request_ask(r, access) do
    %{
      "id" => r.id,
      "node" => r.ctx.session,
      "session" => r.ctx.session,
      "status" => "open",
      "created_at" => r.ctx.ts,
      "kind" => "question",
      "takeaway" => "#{r.name} asks for more access: #{Enum.join(r.lines, ", ")}",
      "body" =>
        "**#{r.name}** asks for: #{Enum.join(r.lines, " · ")}\n\nWhy: #{r.why}\n\nNow: #{Polianka.Root.Access.access_line(r.cur)}" <>
          refusal_line(r.refusal),
      "options" => if(r.refusal, do: @refused_options, else: @request_options),
      "blocking" => r.meanwhile == nil,
      "meanwhile" => r.meanwhile || "nothing else: waiting for this",
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => access
    }
  end

  defp request_proposed(r) do
    %{
      "node" => r.ctx.session,
      "session" => r.ctx.session,
      "op" => "request",
      "ask" => r.id,
      "access" => r.next,
      "current" => r.cur,
      "add" => r.add,
      "why" => r.why,
      "by" => "agent"
    }
  end

  defp request_text(id, route, meanwhile) do
    who =
      if route,
        do: "is with your manager (Lili sees no card)",
        else: "is with Lili (only she decides)"

    if meanwhile,
      do: "Access request #{id} #{who}. Continue with: #{meanwhile}. Her answer arrives as a message.",
      else:
        "Access request #{id} #{who}. End your turn now; the answer arrives as a message (if allowed, after a restart with the new access)."
  end

  # allowed on the session's record already, but its sandbox still runs the older access
  defp granted_not_applied(lines) do
    ok(
      [],
      "Already granted, nothing to request: " <>
        Enum.join(lines, "; ") <>
        ". Your sandbox has not picked it up yet: it restarts with the new access when your turn ends (a write before then still fails read-only, that is expected). End your turn or continue with other work.",
      %{"noop" => true, "covered" => lines, "pending_restart" => true}
    )
  end

  defp granted_request(ctx, name, rec, add, cwd, why) do
    line = Polianka.Access.line(rec)
    lines = explained(Judge.explain(rec, add, cwd), add)
    what = granted_what(add)
    covered = "Already allowed, nothing to request: " <> Enum.join(lines, "; ") <> ". Your enforced access: #{line}."

    if what == nil do
      ok([], covered, %{"noop" => true, "covered" => lines})
    else
      again = report_noop_bug(ctx, name, add, {what, line}, why)

      ok(
        [],
        "[polianka access] " <>
          covered <>
          " If a write still failed with \"Read-only file system\", the sandbox blocked it: that is a polianka bug, reported to the manager, not something to request. Don't request it again or work around it; continue with other work or report what is blocked.",
        %{"noop" => true, "covered" => lines, "sandbox_bug" => true, "repeated" => again, "terminate" => again}
      )
    end
  end

  # a request judge has no per-item line for (the network switch) still names what it asked for
  defp explained([], add) do
    case add |> Map.keys() |> Enum.filter(&truthy?(add[&1])) |> Enum.sort() do
      [] -> ["the access you asked for"]
      keys -> Enum.map(keys, &"#{&1} is already granted")
    end
  end

  defp explained(lines, _), do: lines

  defp granted_what(add) do
    cond do
      truthy?(add["commit"]) -> "commits"
      Enum.any?(~w(write data_write), &match?([_ | _], add[&1])) -> "these writes"
      true -> nil
    end
  end

  # a repeat pauses the session; the first time tells the manager. Returns whether it was a repeat.
  defp report_noop_bug(ctx, name, add, {what, line}, why) do
    # not the topic version: it changes with every event, so a repeat would never be recognized
    key = {ctx.topic, ctx.session, :erlang.phash2(add)}
    again = AccessNoops.seen?(key)

    if again do
      pause_repeat(ctx)
    else
      Logger.warning("access request for granted #{what} by #{name}: #{why} (likely a sandbox bug)")
      tell_manager_noop_bug(ctx, name, {what, line}, why)
      AccessNoops.mark(key)
    end

    again
  end

  defp pause_repeat(ctx) do
    _ =
      edge_cmd(ctx, ctx.session, "noopstop:" <> ctx.key, %{
        "op" => "pause",
        "session" => ctx.session,
        "topic" => ctx.topic,
        "reason" => "repeated a request for access it already has (sandbox bug)"
      })
  end

  defp tell_manager_noop_bug(ctx, name, {what, line}, why) do
    root = Db.get(ctx.proj, "topics", ctx.topic)["root_session"]

    if is_binary(root) and root != ctx.session,
      do:
        deliver(
          %{ctx | key: ctx.key <> "noop"},
          root,
          "follow_up",
          "[polianka] #{name} asked for #{what}, which its enforced access already allows (#{line}): the sandbox blocked it, a polianka bug (why: \"#{trunc(why, 200)}\"). Tell Lili."
        )
  end

  # what the topic's open topic grants already add (core grants table), as one access delta
  defp topic_access_now(ctx) do
    ctx.proj
    |> Db.where(
      "grants",
      &(&1["topic"] == ctx.topic and &1["state"] == "open" and to_string(&1["d12_class"]) == "access")
    )
    |> Enum.map(&(get_in(&1, ["scope", "access"]) || %{}))
    |> Enum.reduce(%{}, &merge_add(&2, &1))
  end

  # the manager may allow an access request that asks for no broad write (/, *, ~); it declines the rest
  @doc false
  def manager_answers?(ctx, full), do: not broad_write?(full) and manager_routes?(ctx)

  # the topic's approval mode lets the manager decide access: every session access request goes to it
  @doc false
  def manager_routes?(ctx),
    do: Polianka.ApprovalMode.manager_decides?(Polianka.ApprovalMode.for_topic(ctx.topic), "access")

  # a card the topic's manager decides: routed to it, and past the bounds of its kind it may only decline it
  @doc false
  def route_to_manager(ask, ctx) do
    if manager_routes?(ctx), do: route_manager(ask, bounds_refusal(ask["access"] || %{})), else: ask
  end

  # a start that failed waits for Retry or Stop: the manager may retry or stop it, whatever the bounds (nothing runs yet)
  @doc false
  def route_failed_start(ask, ctx) do
    if manager_routes?(ctx), do: Map.put(ask, "route", "manager"), else: ask
  end

  defp route_manager(ask, nil), do: Map.put(ask, "route", "manager")

  defp route_manager(ask, refusal) do
    acc = Map.put(ask["access"] || %{}, "refusal", refusal)
    keep = decline_id(acc["op"])
    options = Enum.filter(ask["options"] || [], &(&1["id"] == keep))

    ask
    |> Map.put("route", "manager")
    |> Map.put("access", acc)
    |> Map.put("options", if(options == [], do: @refused_options, else: options))
    |> Map.update("body", refusal_line(refusal), &(&1 <> refusal_line(refusal)))
  end

  # the option that declines a card of this kind
  @doc false
  def decline_id("start"), do: "cancel"
  def decline_id("project_roots"), do: "reject"
  def decline_id(_), do: "deny"

  # why the card is past the manager's bounds for its kind (nil: inside them)
  @doc false
  def bounds_refusal(acc) do
    case acc["op"] do
      "request" ->
        if broad_write?(acc["add"] || %{}), do: @broad_refusal

      op when op in ~w(topic_grant start) ->
        if broad_write?(acc["proposed"] || %{}), do: @broad_refusal

      "project_roots" ->
        if Enum.any?(acc["paths"] || [], &AccessDelta.broad_path?/1), do: "a broad project root (/, *, ~)"

      "settings" ->
        if get_in(acc, ["changes", "plan"]) == "off", do: "turning Plan off"

      _ ->
        "this kind of access"
    end
  end

  @doc false
  def where_card(ctx),
    do: if(manager_routes?(ctx), do: "is with your manager (Lili sees no card)", else: "is with Lili")

  defp refusal_line(nil), do: ""
  defp refusal_line(text), do: "\n\nOutside your bounds: #{text}. Decline it."

  defp current_access(me) do
    base = Polianka.Root.Access.template_for(Polianka.Settings.of_row(me), me["role"])
    if is_map(me["access"]), do: Map.merge(base, me["access"]), else: base
  end

  defdelegate merge_access(cur, add), to: AccessDelta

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
      host = trow["host"]

      ctx = %{
        proj: proj,
        topic: topic,
        ts: now,
        key: key,
        session: nil,
        edge: if(is_binary(host) and host != "", do: host)
      }

      root = trow["root_session"]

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

  # option C: a request inside the topic's approved project roots (writes/commit only, no data areas,
  # network or jobs) is allowed at once, card-less: the ask is created and answered in one go by
  # "auto (project root)" so the edge applies it exactly as Lili's Allow; anything else stays her card
  defp auto_access(ctx, me, name, cur, add, open, why) do
    {roots, base} = topic_roots(ctx)
    # a still-open card merges into this one, so the merged whole must be routine, not just the new part
    whole = if open, do: merge_add(open["access"]["add"] || %{}, add), else: add

    with {:ok, bounds} <- Polianka.ProjectRoots.routine_add(whole, roots, base, commit: cur["commit"] == true),
         {:ok, evs, %{"details" => %{"ask" => id} = det}} <-
           access_card(ctx, me, name, cur, add, open, why, "continue: allowed by the project root") do
      by = Polianka.ProjectRoots.auto_by()
      {rec, det} = Map.pop(det, "ask_record")

      case edge_cmd(ctx, ctx.session, "auto:" <> ctx.key, auto_answer_cmd(ctx, id, by, rec)) do
        {:ok, how} -> auto_allowed(ctx, {name, cur}, {evs, det, id}, {by, bounds, how})
        {:error, _} -> nil
      end
    else
      _ -> nil
    end
  end

  # the ask record routes the answer to the edge's access handler (Root.Server → access_request_answered);
  # without it the edge took the allow for a plain answer and never set the access
  defp auto_answer_cmd(ctx, id, by, rec) do
    %{
      "op" => "answer_ask",
      "session" => ctx.session,
      "topic" => ctx.topic,
      "ask" => id,
      "option" => "allow",
      "args" => %{"actor" => by, "via" => "project_root", "ask_record" => rec}
    }
  end

  defp auto_allowed(ctx, {name, cur}, {evs, det, id}, {by, bounds, how}) do
    p = auto_approval(ctx, {name, cur}, id, by, bounds)
    n = length(evs)
    title = String.slice("auto (project root) allowed #{name}: #{Enum.join(det["lines"], ", ")}", 0, 120)
    evs = evs ++ [on(ev(ctx, n, "approval.delegated", p, title), ctx.session)]

    evs =
      if how == :recorded,
        do:
          evs ++
            [
              on(
                ev(ctx, n + 1, "ask.answered", %{
                  "ask" => id,
                  "answer" => %{"option" => "allow"},
                  "actor" => by,
                  "via" => "project_root"
                }),
                ctx.session
              )
            ],
        else: evs

    ok(
      evs,
      "Allowed at once (#{bounds}): #{Enum.join(det["lines"], ", ")}. Your session restarts with it at a tool-call boundary or when your turn ends; continue, then re-run what was blocked.",
      Map.merge(det, %{"auto" => by})
    )
  end

  defp auto_approval(ctx, {name, cur}, id, by, bounds) do
    %{
      "ask" => id,
      "option" => "allow",
      "session" => ctx.session,
      "session_name" => name,
      "class" => "access",
      "kind" => "request",
      "summary" => "#{name}'s access request",
      "actor" => by,
      "by" => by,
      "bounds" => bounds,
      "what" => "approved",
      "undo" => %{
        "op" => "set_access",
        "args" => %{"node" => ctx.session, "access" => cur},
        "label" => "Undo: restore the previous access"
      }
    }
  end

  # the topic's approved project roots (Lili's settings entries) and its folder for relative globs
  @doc false
  def topic_roots(ctx) do
    t = Db.get(ctx.proj, "topics", ctx.topic)
    {Polianka.ProjectRoots.paths(t["settings"] || %{}), t["folder"] || ctx[:cwd]}
  end
end
