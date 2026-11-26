defmodule Polianka.Tools.Hub.Spawn do
  @moduledoc """
  `hub_spawn` and its start cards: proposals, launch, cancellation and the answers to start cards.
  """

  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Lookup, SessionReports}
  require Logger
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @child_spawn_refused "hub_spawn is for the topic manager only. For parallel work use subagents: jcode's swarm or subagent tools (pi: its subagent tool), never hub sessions. For something only a new hub session can do (another mode, harness or access), ask your manager with contact_parent."

  @start_options [
    %{"id" => "start", "label" => "Start"},
    %{"id" => "edit", "label" => "Edit"},
    %{"id" => "cancel", "label" => "Cancel"}
  ]

  @retry_options [%{"id" => "retry", "label" => "Retry"}, %{"id" => "stop", "label" => "Stop"}]

  @ended ~w(complete completed stopped killed archived dead)

  # hub_spawn (children.ts spawn): session.spawned; launching the process is the edge's job
  @doc false
  def hub_spawn(a, ctx) do
    a = spawn_harness(a, ctx)
    parent_mode = if root?(ctx), do: nil, else: Lookup.get(ctx, "sessions", ctx.session)["mode"]
    plan = Polianka.Tools.Hub.SpawnPlan.resolve(a, parent_mode, ctx[:actor])

    case spawn_refusal(a, ctx, plan) do
      nil -> spawn_resolved(a, ctx, elem(plan, 1))
      refusal -> refusal
    end
  end

  # the first refusal, or nil when the spawn may go ahead
  defp spawn_refusal(a, ctx, plan) do
    limit = live_limit(ctx)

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
        nil
    end
  end

  defp spawn_resolved(a, ctx, plan) do
    {:ok, model, thinking} = spawn_model(a, ctx)
    a = a |> Map.put("model", model) |> Map.put("thinking", a["thinking"] || thinking)
    name = a["name"] || "child-#{String.slice(ctx.key, -6, 6)}"
    human_start = ctx[:actor] == "human" and truthy?(a["start"])
    # Option E (#7): what the task mentions beyond the planned access, warned once at spawn
    cov = Polianka.Tools.Hub.Coverage.uncovered(a["task"], plan.access, spawn_root(ctx))
    a = if cov != [], do: Map.put(a, "not_covered", cov), else: a

    with_coverage(
      cov,
      case open_proposal(ctx, a["name"]) || same_task_proposal(ctx, a) do
        # G31/C52 (proposals.ts): a respawn on an open proposal's name starts, cancels or revises it
        # (Option E / review M3: an unnamed re-proposal of the same task revises it too)
        %{} = prop ->
          respawn_proposal(ctx, a, plan, prop["name"] || name, prop)

        nil ->
          # a name already taken by a live session (e.g. its Start card was answered a moment ago):
          # send it the new task instead of starting a second session with the same name
          case live_named(ctx, a["name"]) do
            %{} = s ->
              {:error,
               "hub_spawn: name_taken: #{s["name"]} (#{s["id"]}) is already running; send it the new task with hub_send instead of spawning it again"}

            nil ->
              spawn_new(ctx, a, plan, name, human_start)
          end
      end
    )
  end

  defp respawn_proposal(ctx, a, plan, name, prop) do
    cond do
      truthy?(a["cancel"]) and ctx[:actor] == "human" ->
        cancel_proposal(ctx, prop, "cancelled")

      truthy?(a["start"]) and ctx[:actor] != "human" ->
        {:error, "hub_spawn: not_started: only Lili starts a session (the start card for #{name} is with her)"}

      truthy?(a["start"]) ->
        launch(ctx, a, plan, name, prop)

      true ->
        try do
          propose(ctx, a, plan, name, prop, nil)
        catch
          {:task_edit, old} ->
            {:error,
             "hub_spawn: task_edits old text must match the waiting task exactly once: #{inspect(String.slice(old, 0, 80))}"}
        end
    end
  end

  # No session limit by default (Lili, 22:38Z): only a topic that sets an
  # integer settings.max_live_sessions is limited.
  defp live_limit(ctx) do
    case Db.get(ctx.proj, "topics", ctx.topic)["settings"] do
      %{"max_live_sessions" => n} when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp live_count(ctx) do
    Db.where(
      ctx.proj,
      "sessions",
      &(&1["topic"] == ctx.topic and &1["status"] not in ["complete", "stopped", "archived"])
    )
    |> length()
  end

  # thinking level check for hub_spawn: nil or one of jcode's levels
  defp thinking_check(a) do
    th = if blank?(a["thinking"]), do: nil, else: String.downcase(String.trim(to_string(a["thinking"])))

    if th == nil or th in Polianka.Tools.Models.thinking_levels(),
      do: :ok,
      else: {:error, Polianka.Tools.Models.unknown_thinking(th)}
  end

  # C3 (children.ts plan): an explicit model resolves against the available models (exact provider/id,
  # id, then fragment); unknown -> an error that names it and lists the valid ones. No catalog (nil / []) or another harness's
  # provider/id passes through: the host validates its own.
  defp spawn_model(a, ctx) do
    models = ctx[:models]
    m = a["model"]

    cond do
      blank?(m) or not is_list(models) or models == [] ->
        {:ok, m, nil}

      a["harness"] not in [nil, "jcode"] and String.contains?(to_string(m), "/") ->
        {:ok, m, nil}

      true ->
        prefer =
          case Lookup.get(ctx, "sessions", ctx.session)["model"] do
            p when is_binary(p) -> p |> String.split("/") |> hd()
            _ -> nil
          end

        case Polianka.Tools.Models.resolve(m, models, prefer) do
          {:ok, r, th} -> {:ok, "#{r["provider"]}/#{r["id"]}", th}
          {:error, _} -> {:error, Polianka.Tools.Models.unknown_model(m, models)}
        end
    end
  end

  defp starts_without_card(ctx, a, plan) do
    topic = Db.get(ctx.proj, "topics", ctx.topic)
    set = topic["settings"] || %{}
    root = topic["folder"] || ctx.cwd || "/"

    parent_acc =
      if root?(ctx), do: nil, else: Polianka.Tools.Hub.Starts.parent_access(Lookup.get(ctx, "sessions", ctx.session))

    task = to_string(a["task"] || "")

    Polianka.Tools.Hub.Starts.without_card(plan.access || %{}, plan.mode, plan.role, parent_acc, %{
      auto_approve: set["auto_approve_starts"] != false,
      root: root,
      project_roots: Polianka.ProjectRoots.paths(set),
      extra_roots: Polianka.Tools.Hub.Starts.routine_roots(set["routine_roots"], System.get_env("HOME")),
      task_wants_network: Regex.match?(~r/\b(internet|download|web|network|fetch|pip install|npm install|http)/i, task)
    })
  end

  defp open_proposal(_ctx, n) when not is_binary(n) or n == "", do: nil

  defp open_proposal(ctx, n),
    do:
      Db.first(
        ctx.proj,
        "proposals",
        &(&1["kind"] == "session" and &1["state"] == "open" and &1["name"] == n and &1["topic"] in [ctx.topic, nil])
      )

  defp with_coverage([], r), do: r

  defp with_coverage(cov, {:ok, evs, %{"text" => t, "details" => d} = res}),
    do:
      {:ok, evs,
       %{
         res
         | "text" => t <> " Warning: " <> Polianka.Tools.Hub.Coverage.warning(cov),
           "details" => Map.put(d || %{}, "not_covered", cov)
       }}

  defp with_coverage(_, r), do: r

  defp spawn_root(ctx), do: Db.get(ctx.proj, "topics", ctx.topic)["folder"] || ctx.cwd

  # an unnamed hub_spawn whose task matches an open proposal of the same parent: the same session
  # re-proposed (e.g. after an access edit), so it revises that card instead of adding one
  defp same_task_proposal(ctx, a) do
    task = norm_task(a["task"])

    if blank?(a["name"]) and task != "" do
      Db.first(
        ctx.proj,
        "proposals",
        &(&1["kind"] == "session" and &1["state"] == "open" and &1["node"] == ctx.session and
            &1["topic"] in [ctx.topic, nil] and norm_task(&1["body"]["task_md"]) == task)
      )
    end
  end

  defp norm_task(t) when is_binary(t), do: t |> String.downcase() |> String.split() |> Enum.join(" ")
  defp norm_task(_), do: ""

  defp proposal_body(a, plan, name) do
    %{
      "task_md" => a["task"],
      "model" => a["model"],
      "thinking" => a["thinking"],
      "mode" => plan.mode,
      "role" => plan.role,
      "access" => plan.access,
      "done_when" => a["done_when"],
      "title" => a["title"] || name,
      "effort" => a["effort"],
      "context" => a["context"],
      "harness" => a["harness"],
      "host" => a["host"],
      "waiting_on" => a["waiting_on"]
    }
    |> then(&if(a["not_covered"], do: Map.put(&1, "not_covered", a["not_covered"]), else: &1))
  end

  def start_options, do: @start_options

  defp start_ask(ctx, n, pid, name, body, reasons, opts \\ @start_options, failed \\ nil) do
    id = oid(ctx, if(failed, do: "af", else: "a"))
    acc = body["access"] || %{}

    access = %{
      "op" => "start",
      "proposal" => pid,
      "session_name" => name,
      "mode" => body["mode"],
      "role" => body["role"],
      "model" => body["model"],
      "thinking" => body["thinking"],
      "task" => body["title"],
      "proposed" => acc,
      "lines" => [Polianka.Root.Access.access_line(acc)],
      "why" => reasons,
      "failed" => failed
    }

    head = if failed, do: "**#{name}** could not start: #{failed}", else: "Start **#{name}** (#{body["mode"]})?"

    ask = %{
      "id" => id,
      "node" => ctx.session,
      "session" => ctx.session,
      "status" => "open",
      "created_at" => ctx.ts,
      "kind" => "question",
      "takeaway" => if(failed, do: "#{name} failed to start", else: "start #{name}?"),
      "body" =>
        head <>
          "\n\n" <>
          trunc(to_string(body["task_md"] || ""), 600) <>
          "\n\nAccess: #{Polianka.Root.Access.access_line(acc)}" <>
          if(reasons not in [nil, []], do: "\n\nNeeds you because: " <> Enum.join(List.wrap(reasons), "; "), else: "") <>
          if(body["not_covered"] not in [nil, []],
            do: "\n\n⚠ " <> Polianka.Tools.Hub.Coverage.warning(body["not_covered"]),
            else: ""
          ),
      "options" => opts,
      "blocking" => false,
      "allow_free_text" => not is_binary(failed),
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => access
    }

    {id, ev(ctx, n, "ask.created", ask, ask["takeaway"])}
  end

  defp apply_task_edits(task, edits) do
    Enum.reduce(edits, task, fn e, acc ->
      old = to_string(e["old"] || "")
      new = to_string(e["new"] || "")

      case String.split(acc, old) do
        [x, y] when old != "" -> x <> new <> y
        _ -> throw({:task_edit, old})
      end
    end)
  end

  defp propose(ctx, a, plan, name, prev, reasons) do
    # a revision names only what changes (often just access): the rest, the task above all, carries over
    # from the open version, else the started session has no task card and never gets a first turn
    a =
      if prev && is_list(a["task_edits"]) && blank?(a["task"]),
        do: Map.put(a, "task", apply_task_edits((prev["body"] || %{})["task_md"] || "", a["task_edits"])),
        else: a

    body = proposal_body(a, plan, name)

    body =
      if prev,
        do: Map.merge(prev["body"] || %{}, body, fn _, old, new -> if new in [nil, ""], do: old, else: new end),
        else: body

    # plan.access is the mode template when the revision names no access: keep the open version's
    # access (and mode/role) instead of silently dropping its writes and commit
    pb = (prev && prev["body"]) || %{}
    body = if prev && no_arg?(a["access"]) && pb["access"], do: Map.put(body, "access", pb["access"]), else: body
    body = if prev && no_arg?(a["mode"]) && pb["mode"], do: Map.merge(body, Map.take(pb, ["mode", "role"])), else: body
    pid = (prev && prev["id"]) || oid(ctx, "p")
    ver = if prev, do: (prev["version"] || 1) + 1, else: 1
    sha = :crypto.hash(:sha256, :erlang.term_to_binary(body)) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    {ask, card} = start_ask(ctx, 1, pid, name, body, reasons)

    base = %{
      "proposal" => pid,
      "name" => name,
      "parent" => ctx.session,
      "version" => ver,
      "sha" => sha,
      "ask" => ask,
      "body" => body
    }

    {evs, verb} =
      if prev do
        sup =
          if prev["ask"], do: [ev(ctx, 2, "ask.cancelled", %{"ask" => prev["ask"], "reason" => "superseded"})], else: []

        {[
           ev(
             ctx,
             0,
             "session.proposal_revised",
             Map.merge(base, %{
               "prev_version" => prev["version"],
               "changed" => Polianka.Projection.Proposals.changed_fields(prev["body"], body)
             }),
             "revised #{name} v#{ver}"
           ),
           card
         ] ++ sup, "Revised"}
      else
        {[ev(ctx, 0, "session.proposed", base, "proposed #{name}"), card], "Proposed"}
      end

    ok(
      evs,
      "#{verb} #{name} (#{pid}, v#{ver}). Its start card waits for Lili (Start / Edit / Cancel); nothing runs until she starts it." <>
        if(reasons not in [nil, []], do: " Needs her because: #{Enum.join(reasons, "; ")}.", else: ""),
      %{"proposal" => pid, "name" => name, "version" => ver, "ask" => ask, "access_pending" => true, "launch" => false}
    )
  end

  @doc """
  TS root.ts:1159 (P2 review): a Start card cancelled on any path (hub_ask_cancel, the proposer
  killed or completed, ...) resolves its open proposal; appended to a tool's events unless they already
  resolve it. A superseded card does not (its revision keeps the proposal open).
  """
  def close_cancelled_proposals({:ok, events, res}, ctx) when is_list(events) do
    resolved = MapSet.new(for e <- events, e["type"] == "session.proposal_resolved", do: e["payload"]["proposal"])

    cancelled =
      for e <- events,
          e["type"] == "ask.cancelled",
          (r = e["payload"]["reason"]) != "superseded",
          not String.starts_with?(to_string(r), "superseded"),
          do: e["payload"]["ask"]

    extra =
      for ask <- Enum.uniq(cancelled),
          is_binary(ask),
          prop = Db.first(ctx.proj, "proposals", &(&1["ask"] == ask and &1["state"] == "open")),
          prop != nil,
          not MapSet.member?(resolved, prop["id"]) do
        prop
      end
      |> Enum.with_index(100)
      |> Enum.map(fn {prop, n} ->
        ev(
          ctx,
          n,
          "session.proposal_resolved",
          %{
            "proposal" => prop["id"],
            "parent" => prop["node"],
            "name" => prop["name"],
            "outcome" => "cancelled",
            "by" => "system",
            "via" => "start card cancelled",
            "ask" => prop["ask"],
            "version" => prop["version"]
          },
          "cancelled #{prop["name"]}"
        )
      end)

    {:ok, events ++ extra, res}
  end

  def close_cancelled_proposals(other, _ctx), do: other

  defp cancel_proposal(ctx, prop, via) do
    evs =
      [
        ev(
          ctx,
          0,
          "session.proposal_resolved",
          %{
            "proposal" => prop["id"],
            "parent" => prop["node"],
            "name" => prop["name"],
            "outcome" => "cancelled",
            "via" => via,
            "ask" => prop["ask"]
          },
          "cancelled #{prop["name"]}"
        )
      ] ++
        if(prop["ask"] && open_ask?(ctx, prop["ask"]),
          do: [ev(ctx, 1, "ask.cancelled", %{"ask" => prop["ask"], "reason" => "proposal_cancelled"})],
          else: []
        )

    ok(evs, "Cancelled the proposal #{prop["name"]} (#{prop["id"]}).", %{
      "proposal" => prop["id"],
      "outcome" => "cancelled"
    })
  end

  @doc """
  Lili answered a start card (G31/C41): `start`/`retry` launches the proposal, `cancel`/`stop`
  resolves it, `edit` leaves it (the parent revises). Returns the hub_spawn result or `:ignore`.
  """
  def answer_start_card(proj, topic, ask, option, now) do
    acc = ask["access"] || %{}
    prop = is_binary(acc["proposal"]) && Db.get(proj, "proposals", acc["proposal"])

    ctx = %{
      proj: proj,
      topic: topic,
      ts: now,
      key: "st" <> String.replace(to_string(ask["id"]), ~r/[^A-Za-z0-9]/, ""),
      session: ask["session"] || ask["node"],
      cwd: nil,
      edge: nil,
      actor: "human",
      models: nil,
      req: nil
    }

    cond do
      acc["op"] != "start" or not is_map(prop) or prop["state"] != "open" ->
        :ignore

      option in ~w(cancel stop) ->
        cancel_proposal(ctx, prop, "card")

      option in ~w(start retry) ->
        b = prop["body"] || %{}

        a =
          %{
            "name" => prop["name"],
            "task" => b["task_md"],
            "title" => b["title"],
            "mode" => b["mode"],
            "role" => b["role"],
            "access" => b["access"],
            "done_when" => b["done_when"],
            "effort" => b["effort"],
            "context" => b["context"],
            "harness" => b["harness"],
            "host" => b["host"],
            "waiting_on" => b["waiting_on"],
            "model" => b["model"],
            "thinking" => b["thinking"],
            "start" => true
          }
          |> Enum.reject(fn {_, v} -> v == nil end)
          |> Map.new()

        # the card answer comes from the web, not an edge: with no host the spawned events would be
        # appended and nothing launched (silently). Resolve one, or fail onto a Retry card.
        case start_host(a, ctx) do
          {:error, e} ->
            Logger.warning("start card #{ask["id"]} (proposal #{prop["id"]}): #{e}")
            start_failed(ctx, prop, e)

          host ->
            a = if is_binary(host), do: Map.put(a, "host", host), else: a

            case hub_spawn(a, ctx) do
              {:error, e} ->
                Logger.warning("start card #{ask["id"]} (proposal #{prop["id"]}): #{e}")
                start_failed(ctx, prop, e)

              r ->
                r
            end
        end

      true ->
        :ignore
    end
  end

  # host for a start-card launch: the proposal's, the parent's edge, else the only edge that is up;
  # nil when no edge link runs at all (tests, TS hub)
  @doc false
  def start_host(a, ctx) do
    cond do
      is_binary(a["host"]) and a["host"] != "" ->
        a["host"]

      not Polianka.Locality.local?(edge_core_name()) ->
        nil

      is_binary(h = edge_owner(ctx.session)) ->
        h

      true ->
        case edge_list() do
          %{} = m ->
            case for({h, %{up: true}} <- m, do: h) do
              [h] -> h
              [] -> {:error, "no edge host is up to launch on"}
              hs -> {:error, "parent #{ctx.session} has no edge and several are up (#{Enum.join(hs, ", ")}); set host"}
            end

          _ ->
            {:error, "edge link unavailable"}
        end
    end
  end

  @doc """
  Core hook for freshly appended events (glue: `Polianka.Topic.Server`, after
  folding them): Lili's answers on start cards become the start/cancel/retry events to append.
  """
  def start_card_followups(proj, topic, events) do
    Enum.flat_map(events, fn
      %{"type" => "ask.answered", "payload" => %{"ask" => id} = p} = e ->
        ask = Db.get(proj, "asks", id)
        ans = p["answer"]
        opt = if(is_map(ans), do: ans["option"] || ans["id"], else: ans) |> to_string() |> String.downcase()

        if is_map(ask) and (ask["access"] || %{})["op"] == "start" do
          case answer_start_card(proj, topic, ask, opt, e["ts"] || e["received_at"]) do
            {:ok, evs, _} -> evs
            _ -> []
          end
        else
          []
        end

      _ ->
        []
    end)
  end

  # C41 (retryStart): a failed start keeps the proposal open with a fresh Retry/Stop card
  defp start_failed(ctx, prop, e) do
    {ask, card} = start_ask(ctx, 1, prop["id"], prop["name"], prop["body"] || %{}, nil, @retry_options, e)

    rev =
      ev(ctx, 0, "session.proposal_revised", %{
        "proposal" => prop["id"],
        "parent" => prop["node"],
        "name" => prop["name"],
        "version" => prop["version"],
        "sha" => prop["current_sha"],
        "body" => prop["body"],
        "ask" => ask
      })

    ok([rev, card], "#{prop["name"]} could not start (#{e}); a Retry / Stop card is with Lili.", %{
      "proposal" => prop["id"],
      "ask" => ask,
      "failed" => e
    })
  end

  # every new session runs on jcode (pi sessions are no longer started; a pi root's children are jcode too)
  @doc false
  def spawn_harness(a, _ctx), do: Map.put(a, "harness", "jcode")

  defp launch(ctx, a, plan, name, prop) do
    # a proposal started by name alone (hub_spawn start:true) launches with the proposed task
    a = if prop && blank?(a["task"]), do: Map.put(a, "task", prop["body"]["task_md"]), else: a
    sid = oid(ctx, "s")
    # a host-routed launch is "starting" from the moment the hub records it: worktree prep can take ~20 s
    host = spawn_host(a, ctx)
    p = launch_payload(ctx, a, plan, name, sid, host)

    # the launch goes to the host edge's link as an idempotent command (key = the session id)
    routed =
      case host &&
             edge_command(
               host,
               "spawn:" <> sid,
               %{
                 "op" => "spawn",
                 "session" => sid,
                 "spawn" => p["spawn"],
                 "name" => name,
                 "topic" => ctx.topic,
                 "parent" => ctx.session,
                 "role" => plan.role,
                 "mode" => plan.mode,
                 "access" => plan.access,
                 "model" => a["model"],
                 "thinking" => a["thinking"]
               }
               |> Map.merge(first_start_bounds(ctx, a, plan)),
               600_000
             ) do
        nil -> :ok
        {:ok, _} -> :ok
        e -> e
      end

    case routed do
      :ok ->
        evs = launch_events(ctx, a, name, sid, p, prop)

        ok(
          evs,
          "Spawned #{name} (#{sid})#{host && " on #{host}"}.",
          %{"session" => sid, "name" => name, "launch" => true}
          |> then(&if(host, do: Map.put(&1, "host", host), else: &1))
        )

      {:error, e} ->
        {:error, "hub_spawn: could not route to host #{host}: #{inspect(e)}"}
    end
  end

  defp launch_payload(ctx, a, plan, name, sid, host) do
    parent = Lookup.get(ctx, "sessions", ctx.session)

    s =
      %{
        "id" => sid,
        "name" => name,
        "title" => a["title"],
        "parent" => ctx.session,
        "depth" => (parent["depth"] || 0) + 1,
        "kind" => a["harness"] || "jcode",
        "status" => if(host, do: "starting", else: "idle"),
        "model" => a["model"],
        "thinking" => a["thinking"],
        "mode" => plan.mode,
        "role" => plan.role,
        "created_at" => ctx.ts
      }
      |> Enum.reject(fn {_, v} -> v == nil end)
      |> Map.new()
      # C8: session.spawned carries the resolved access; the sandbox state follows in the edge's sandbox.changed
      |> Map.merge(%{"access" => plan.access, "sandbox" => nil})

    p = %{
      "session" => s,
      "task_card_ref" => nil,
      "task_excerpt" => a["task"] && trunc(a["task"], 300),
      "actor" => ctx.session,
      "spawn" => Map.take(a, ~w(task context done_when access start thread waiting_on effort))
    }

    if host, do: Map.put(p, "host", host), else: p
  end

  defp launch_events(ctx, a, name, sid, p, prop) do
    waits =
      a["waiting_on"] |> List.wrap() |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.map(&%{"session" => &1})

    resolved =
      if prop,
        do:
          [
            ev(
              ctx,
              3,
              "session.proposal_resolved",
              %{
                "proposal" => prop["id"],
                "parent" => prop["node"],
                "name" => name,
                "outcome" => "started",
                "session" => sid,
                "via" => "start",
                "ask" => prop["ask"]
              },
              "started #{name}"
            )
          ] ++
            if(prop["ask"] && open_ask?(ctx, prop["ask"]),
              do: [ev(ctx, 4, "ask.cancelled", %{"ask" => prop["ask"], "reason" => "started"})],
              else: []
            ),
        else: []

    [
      ev(ctx, 0, "session.spawned", p, "spawned #{name}"),
      SessionReports.seed_report(ctx, 1, sid, a["title"] || name, a["task"], a["done_when"], a["mode"])
    ] ++
      if(waits != [], do: [on(ev(ctx, 2, "session.status", %{"node" => sid, "waiting_on" => waits}), sid)], else: []) ++
      resolved
  end

  # Rule 3: Lili's Start card on a topic with no approved bounds yet is the bounds card: answering
  # Start also saves the proposed bounds (topic folder + the start's write folders) as the topic's
  # project roots, once. Later sessions of the topic then launch inside them with no card.
  defp first_start_bounds(ctx, a, plan) do
    topic = Db.get(ctx.proj, "topics", ctx.topic)
    set = topic["settings"] || %{}

    with true <- ctx[:actor] == "human" and truthy?(a["start"]),
         [] <- Polianka.ProjectRoots.paths(set),
         [_ | _] = paths <- Polianka.Access.Bounds.proposed(topic["folder"] || ctx.cwd, plan.access) do
      %{"bounds" => paths}
    else
      _ -> %{}
    end
  end

  defp spawn_new(ctx, a, plan, name, human_start) do
    # G21/G22/G23 (accessrt.ts startsWithoutCard): widening starts wait for Lili's Start card
    case if(human_start, do: {:ok, "human"}, else: starts_without_card(ctx, a, plan)) do
      {:ok, _via} -> launch(ctx, a, plan, name, nil)
      {:card, reasons} -> propose(ctx, a, plan, name, nil, reasons)
    end
  end

  defp live_named(_ctx, n) when not is_binary(n) or n == "", do: nil

  defp live_named(ctx, n),
    do:
      Db.first(
        ctx.proj,
        "sessions",
        &(&1["name"] == n and &1["topic"] in [ctx.topic, nil] and &1["status"] not in @ended and
            not truthy?(&1["is_root"]))
      )
end
