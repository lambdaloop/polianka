defmodule Polianka.Tools.Hub.AccessRequests do
  @moduledoc """
  Access tools: `hub_access_request`, `hub_propose_roots`, `hub_request_topic_access`, `hub_access`,
  and the answers to their cards.
  """

  alias Polianka.Access.Judge
  alias Polianka.Access.Policy
  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.Lookup
  require Logger
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @request_options [
    %{"id" => "allow", "label" => "Allow", "description" => "added; applies at the session's next tool call"},
    %{"id" => "deny", "label" => "Deny", "description" => "the session is told no and continues without it"},
    %{"id" => "edit", "label" => "Edit", "description" => "allow your edited access instead"}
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
      "description" => "every session of the topic gets it, now and later, until you revoke it"
    },
    %{"id" => "deny", "label" => "Deny", "description" => "the topic stays as it is"}
  ]

  @noop_table :polianka_access_noops

  @access_keys ~w(write data_write commit network jobs job_hosts)

  @wrapper_keys ~w(access add why meanwhile session node intent reason)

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

    open =
      Db.first(
        ctx.proj,
        "asks",
        &(&1["status"] == "open" and &1["irreversible_class"] == "access" and
            &1["access"]["op"] == "request" and (&1["session"] == ctx.session or &1["access"]["session"] == ctx.session))
      )

    cwd = me["cwd"] || ctx.cwd
    rec = Judge.running(me, cur)
    missing = Judge.missing(rec, add, cwd, cur)
    lines = add_lines(%{}, missing)

    cond do
      lines == [] ->
        granted_request(ctx, name, rec, add, cwd, why)

      # Option E: an identical (or narrower) ask attaches to the open card; a wider one replaces it below
      open && add_lines(open["access"]["proposed"] || %{}, missing) == [] ->
        ok(
          [],
          "Access request #{open["id"]} (#{Enum.join(open["access"]["lines_add"] || open["access"]["lines"] || [], ", ")}) already covers this and is with Lili; wait for her answer.",
          %{"ask" => open["id"], "duplicate" => true}
        )

      true ->
        request_card(a, ctx, me, {name, cur, cwd}, {missing, add, open}, why)
    end
  end

  defp request_card(a, ctx, me, {name, cur, cwd}, {missing, full, open}, why) do
    case auto_access(ctx, me, name, cur, missing, open, why) do
      nil ->
        # inside Lili's topic access the manager answers it (no card to her); a still-open card stays hers
        route = if open == nil and topic_covers?(ctx, me, cur, full, cwd), do: "manager"
        {:ok, evs, res} = access_card(ctx, me, name, cur, missing, open, why, a["meanwhile"], route)
        {:ok, evs, update_in(res["details"], &Map.delete(&1, "ask_record"))}

      res ->
        res
    end
  end

  @doc false
  def hub_propose_roots(a, ctx) do
    why = ledger_why(a["why"])

    raw =
      List.wrap(a["paths"] || a["roots"])
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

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
        id = oid(ctx, "a")

        access = %{
          "op" => "project_roots",
          "session" => ctx.session,
          "paths" => paths,
          "lines" => paths,
          "current" => have,
          "why" => why
        }

        list = Enum.map_join(paths, "\n", &("- `" <> &1 <> "`"))

        ask = %{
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

        ok(
          [ev(ctx, 0, "ask.created", ask, ask["takeaway"])],
          "Project roots card #{id} is with Lili (only she decides). Carry on; her answer arrives as a message.",
          %{"ask" => id, "paths" => paths}
        )
    end
  end

  @doc false
  def hub_request_topic_access(a, ctx) do
    why = ledger_why(a["why"])
    add = access_add(a)
    raw = if is_map(a["add"]), do: a["add"], else: %{}
    wants_read = Map.has_key?(raw, "read") or Map.has_key?(a, "read")
    a2 = a |> Map.delete("read") |> Map.update("add", %{}, &if(is_map(&1), do: Map.delete(&1, "read"), else: &1))
    cur = topic_access_now(ctx)

    open =
      Db.first(
        ctx.proj,
        "asks",
        &(&1["status"] == "open" and &1["access"]["op"] == "topic_grant" and &1["session"] == ctx.session)
      )

    cond do
      not root?(ctx) ->
        {:error,
         "hub_request_topic_access: the topic manager's tool (a session asks for itself with hub_access_request)"}

      Enum.any?(~w(upload publish data_delete), &Map.has_key?(raw, &1)) ->
        {:error,
         "hub_request_topic_access: upload / publish / data_delete are not topic access: they stay one card per action (a session runs them through hub_run_approved, class upload, publish or data_delete)"}

      (unknown = unknown_access_keys(a2)) != [] ->
        {:error,
         "hub_request_topic_access: #{Enum.join(unknown, ", ")} cannot be granted as topic access, nothing was requested. " <>
           "Expressible: write, data_write, commit, network, jobs, job_hosts. " <> unknown_routes(unknown)}

      why == "" ->
        {:error, "hub_request_topic_access: why: one line on why the topic needs it"}

      (rel = Enum.reject(add["write"] ++ add["data_write"], &String.starts_with?(&1, ["/", "~/"]))) != [] ->
        {:error,
         "hub_request_topic_access: write paths must be absolute (every session has its own folder): #{Enum.join(rel, ", ")}"}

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

  defp topic_card(a, ctx, cur, add, open, why) do
    # a wider ask replaces the open one: Lili sees one card with everything
    prior = if open, do: open["access"]["proposed"] || %{}, else: %{}
    proposed = merge_add(prior, add)
    lines = add_lines(cur, proposed)
    id = oid(ctx, "a")

    access = %{
      "op" => "topic_grant",
      "session" => ctx.session,
      "topic" => ctx.topic,
      "proposed" => proposed,
      "lines" => lines,
      "lines_add" => lines,
      "current" => cur,
      "why" => why
    }

    list = Enum.map_join(lines, "\n", &("- " <> &1))

    ask = %{
      "id" => id,
      "node" => ctx.session,
      "session" => ctx.session,
      "status" => "open",
      "created_at" => ctx.ts,
      "kind" => "question",
      "takeaway" => "Allow topic-wide access: #{Enum.join(topic_access_titles(proposed), ", ")}",
      "body" =>
        "The manager asks for this access as its allowance: it may approve session requests inside it (kept until you revoke it in Access). Sessions get nothing automatically.\n\n#{list}\n\nWhy: #{why}\n\n" <>
          "Upload, publish and data_delete stay one card per action either way.",
      "options" => @topic_grant_options,
      "blocking" => false,
      "meanwhile" => a["meanwhile"] || "carries on without it",
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => access
    }

    cancel =
      if open,
        do: [ev(ctx, 2, "ask.cancelled", %{"ask" => open["id"], "reason" => "merged_into_new_request"})],
        else: []

    ok(
      [ev(ctx, 0, "ask.created", ask, ask["takeaway"])] ++ cancel,
      "Topic access card #{id} is with Lili (#{Enum.join(lines, "; ")}). One approval covers every session of the topic, jobs included. Carry on; her answer arrives as a message.",
      %{"ask" => id, "lines" => lines}
    )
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

  defp access_card(ctx, me, name, cur, add, open, why, meanwhile, route \\ nil) do
    # a still-open request merges into the new one (TS merged_into_new_request)
    {base_add, cancel} =
      if open,
        do:
          {merge_add(open["access"]["add"] || %{}, add),
           [ev(ctx, 2, "ask.cancelled", %{"ask" => open["id"], "reason" => "merged_into_new_request"})]},
        else: {add, []}

    next = merge_access(cur, base_add)
    lines = add_lines(cur, base_add)
    id = oid(ctx, "a")
    meanwhile = if is_binary(meanwhile) and String.trim(meanwhile) != "", do: String.trim(meanwhile)

    access = %{
      "op" => "request",
      "session" => ctx.session,
      "session_name" => name,
      "mode" => me["mode"],
      "role" => me["role"],
      "model" => me["model"],
      "thinking" => me["thinking"],
      "task" => me["title"],
      "proposed" => next,
      "current" => cur,
      "lines" => lines,
      "add" => base_add,
      "why" => why,
      "lines_add" => lines,
      "widened" => true,
      "meanwhile" => meanwhile
    }

    access = if route, do: Map.put(access, "route", route), else: access

    ask = %{
      "id" => id,
      "node" => ctx.session,
      "session" => ctx.session,
      "status" => "open",
      "created_at" => ctx.ts,
      "kind" => "question",
      "takeaway" => "#{name} asks for more access: #{Enum.join(lines, ", ")}",
      "body" =>
        "**#{name}** asks for: #{Enum.join(lines, " · ")}\n\nWhy: #{why}\n\nNow: #{Polianka.Root.Access.access_line(cur)}",
      "options" => @request_options,
      "blocking" => meanwhile == nil,
      "meanwhile" => meanwhile || "nothing else: waiting for this",
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => access
    }

    prop = %{
      "node" => ctx.session,
      "session" => ctx.session,
      "op" => "request",
      "ask" => id,
      "access" => next,
      "current" => cur,
      "add" => base_add,
      "why" => why,
      "by" => "agent"
    }

    evs =
      [
        ev(ctx, 0, "ask.created", ask, ask["takeaway"]),
        ev(ctx, 1, "session.access_proposed", prop, "#{name} asks for access: #{Enum.join(lines, ", ")}")
      ] ++ cancel

    who =
      if route,
        do: "is with your manager (it fits Lili's topic access; she sees one muted line)",
        else: "is with Lili (only she decides)"

    text =
      if meanwhile,
        do: "Access request #{id} #{who}. Continue with: #{meanwhile}. Her answer arrives as a message.",
        else:
          "Access request #{id} #{who}. End your turn now; the answer arrives as a message (if allowed, after a restart with the new access)."

    ok(evs, text, %{
      "ask" => id,
      "lines" => lines,
      "proposed" => next,
      "merged" => open && open["id"],
      "ask_record" => ask
    })
  end

  defp granted_request(ctx, name, rec, add, cwd, why) do
    line = Polianka.Access.line(rec)
    lines = Judge.explain(rec, add, cwd)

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
      key = {Polianka.Projection.version(ctx.proj, ctx.topic), ctx.session, :erlang.phash2(add)}
      again = noop_seen?(key)
      root = Db.get(ctx.proj, "topics", ctx.topic)["root_session"]

      if again do
        _ =
          edge_cmd(ctx, ctx.session, "noopstop:" <> ctx.key, %{
            "op" => "pause",
            "session" => ctx.session,
            "topic" => ctx.topic,
            "reason" => "repeated a request for access it already has (sandbox bug)"
          })
      else
        Logger.warning("access request for granted #{what} by #{name}: #{why} (likely a sandbox bug)")

        if is_binary(root) and root != ctx.session,
          do:
            deliver(
              %{ctx | key: ctx.key <> "noop"},
              root,
              "follow_up",
              "[polianka] #{name} asked for #{what}, which its enforced access already allows (#{line}): the sandbox blocked it, a polianka bug (why: \"#{trunc(why, 200)}\"). Tell Lili."
            )

        mark_noop(key)
      end

      ok(
        [],
        "[polianka access] " <>
          covered <>
          " If a write still failed with \"Read-only file system\", the sandbox blocked it: that is a polianka bug, reported to the manager, not something to request. Don't request it again or work around it; continue with other work or report what is blocked.",
        %{"noop" => true, "covered" => lines, "sandbox_bug" => true, "repeated" => again, "terminate" => again}
      )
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
    |> Db.where(
      "grants",
      &(&1["topic"] == ctx.topic and &1["state"] == "open" and to_string(&1["d12_class"]) == "access")
    )
    |> Enum.map(&(get_in(&1, ["scope", "access"]) || %{}))
    |> Enum.reduce(%{}, &merge_add(&2, &1))
  end

  # the request fits what Lili's topic grants allow (the union of its open topic access grants, judged
  # like the session's own record) and asks for no broad write; then the manager may answer it
  @doc false
  def topic_covers?(ctx, me, cur, full, cwd) do
    topic = topic_access_now(ctx)
    rec = Judge.running(me, merge_access(cur, topic))
    topic != %{} and not broad_write?(full) and Judge.covered?(Judge.missing(rec, full, cwd, cur))
  end

  # "/", "/**", "~", "*" and the like: never granted to a session through the manager
  defp broad_write?(add) do
    (List.wrap(add["write"]) ++ List.wrap(add["data_write"]))
    |> Enum.any?(&(String.trim_trailing(to_string(&1), "/") in ["", "*", "**", "/*", "/**", "~", "~/*", "~/**"]))
  end

  defp topic_access_titles(p) do
    Enum.map(p["write"] || [], &("write " <> Path.basename(String.trim_trailing(&1, "/**")))) ++
      Enum.map(p["data_write"] || [], &("data " <> Path.basename(String.trim_trailing(&1, "/**")))) ++
      if(p["commit"] == true, do: ["commit"], else: []) ++
      if(p["network"], do: ["network #{p["network"]}"], else: []) ++
      if(p["jobs"] == true or (p["job_hosts"] || []) != [], do: ["jobs"], else: [])
  end

  defp access_add(a) do
    src = Enum.reduce(["access", "add"], a, fn k, acc -> if is_map(a[k]), do: Map.merge(acc, a[k]), else: acc end)

    net =
      case src["network"] do
        n when is_binary(n) -> n
        %{} -> "on"
        _ -> nil
      end

    %{
      "write" => strs(src["write"]),
      "data_write" => strs(src["data_write"]),
      "job_hosts" => strs(src["job_hosts"]),
      "commit" => src["commit"] == true,
      "jobs" => src["jobs"] == true,
      "network" => if(Policy.level?(net), do: net)
    }
  end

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
      {~w(ssh bjobs bsub cluster lsf),
       "Cluster jobs and ssh: hub_run_approved with class jobs (the allowlisted jobs route); ~/.ssh stays masked in the sandbox."},
      {~w(upload publish push), "Push/upload: hub_run_approved with class publish or upload."}
    ]

    t =
      for {ks, h} <- hints, Enum.any?(keys, fn k -> Enum.any?(ks, &String.contains?(String.downcase(k), &1)) end), do: h

    Enum.join(if(t == [], do: ["Ask Lili in a hub_ask if you need it."], else: t), " ")
  end

  defp current_access(me) do
    base = Polianka.Root.Access.template_for(me["mode"], me["role"])
    if is_map(me["access"]), do: Map.merge(base, me["access"]), else: base
  end

  defp merge_add(x, y) do
    %{
      "write" => Enum.uniq((x["write"] || []) ++ (y["write"] || [])),
      "data_write" => Enum.uniq((x["data_write"] || []) ++ (y["data_write"] || [])),
      "job_hosts" => Enum.uniq((x["job_hosts"] || []) ++ (y["job_hosts"] || [])),
      "commit" => x["commit"] == true or y["commit"] == true,
      "jobs" => x["jobs"] == true or y["jobs"] == true,
      "network" => wider(x["network"], y["network"])
    }
  end

  defp wider(a, b), do: Policy.wider(a, b)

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
      if(add["network"] && wider(cur["network"], add["network"]) != cur["network"],
        do: ["+ network: #{add["network"]}"],
        else: []
      ) ++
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
      # the ask record routes the answer to the edge's access handler (Root.Server → access_request_answered);
      # without it the edge took the allow for a plain answer and never set the access
      cmd = %{
        "op" => "answer_ask",
        "session" => ctx.session,
        "topic" => ctx.topic,
        "ask" => id,
        "option" => "allow",
        "args" => %{"actor" => by, "via" => "project_root", "ask_record" => rec}
      }

      case edge_cmd(ctx, ctx.session, "auto:" <> ctx.key, cmd) do
        {:ok, how} ->
          p = %{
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

          n = length(evs)

          evs =
            evs ++
              [
                on(
                  ev(
                    ctx,
                    n,
                    "approval.delegated",
                    p,
                    String.slice("auto (project root) allowed #{name}: #{Enum.join(det["lines"], ", ")}", 0, 120)
                  ),
                  ctx.session
                )
              ]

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
            "Allowed at once (#{bounds}): #{Enum.join(det["lines"], ", ")}. Your session restarts with it at your next tool call; continue, then re-run what was blocked.",
            Map.merge(det, %{"auto" => by})
          )

        {:error, _} ->
          nil
      end
    else
      _ -> nil
    end
  end

  # the topic's approved project roots (Lili's settings entries) and its folder for relative globs
  @doc false
  def topic_roots(ctx) do
    t = Db.get(ctx.proj, "topics", ctx.topic)
    {Polianka.ProjectRoots.paths(t["settings"] || %{}), t["folder"] || ctx[:cwd]}
  end
end
