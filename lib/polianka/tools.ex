defmodule Polianka.Tools do
  @moduledoc """
  Polianka custom agent tools (spec §4.1, §5.1, §13a), answered by `Session.Server`.

      Polianka.Tools.call(ctx, "hub_post", %{"takeaway" => "..."})
      #=> {:ok, %{"text" => "...", "details" => %{...}}} | {:error, reason}

  Tool names, descriptions and argument schemas come from `lib/polianka/tools/defs.json`
  (generated from the TS tool table, see `gen_defs.mjs`) minus the tools pruned in §4.2
  (`Polianka.Tools.Defs.pruned/0`). Arguments are validated before anything runs; the
  outbox frame is validated against the protocol bundle's `ToolReqFrame`.

  ## The ctx contract

  `ctx` is a map. Only `:session_id`, `:topic` and `:outbox` are required; every other
  callback is optional and a tool that needs a missing one returns `{:error, _}`.
  No callback may raise past us: exceptions and exits are caught and become `{:error, _}`.

    * `:session_id` (string), `:topic` (string), `:cwd` (string | nil), `:role` (string | nil).
    * `:edge` (string): this edge's id, sent as the frame's `"edge"` (default
      `Polianka.Jcode.Daemon.edge_id/0`); core uses it as the default `hub_spawn` host.
    * `:outbox` `(frame :: map) -> :ok | {:error, term}`: durably queue a `ToolReqFrame`
      (`%{"t" => "tool_req", "req_id" => ulid, "tool", "args", "session_id", "cwd"}`) in
      the edge outbox. `req_id` is the idempotency key: the edge must dedupe on it.
      Must return fast (a local edge.db write). Used by every write.
    * `:cache` `(tool :: String.t(), args :: map) -> {:ok, data, age_ms} | :miss`: the
      edge cache answer for a read tool (`Defs.reads/0`). `data` is JSON-able.
    * `:core` `(frame :: map, timeout_ms) -> {:ok, data} | {:error, term}`: a synchronous
      round trip to core with the same `ToolReqFrame`. Used for cache misses, a blocking
      `hub_ask`, and as the fallback for `hub_spawn` without `:spawn`.
    * `:worktree` `(args :: map) -> {:ok, data} | {:error, term}`: L2c Worktrees API for
      `hub_worktree` (args as given, `"op"` included) and `hub_git` (args plus `"git" => true`).
    * `:spawn` `(args :: map) -> {:ok, data} | {:error, term}`: Sessions + L2c spare for
      `hub_spawn`; a cross-machine spawn waits for core inside the callback.
    * `:watch` `(args :: map) -> {:ok, data} | {:error, term}`: local Watches registration
      for `hub_watch` (returns the first check). Without it hub_watch is a queued write.
    * `:wake` `(handle :: String.t(), result) -> any`: called when work that overran the
      budget finishes; L2a turns it into a jcode `wake_requested` message.
    * `:budget_ms` (default 10_000): the reply budget (§13a). Work still running at the
      budget returns `{:ok, %{"details" => %{"pending" => handle}}}` at once and keeps
      running unlinked; its result goes to `:wake`.
    * `:broker` (server, default `Polianka.Broker`) and `:emit` (`fn type, sid, payload,
      takeaway end`) for `hub_run_approved` (`Polianka.Broker.Glue`).
    * `:new_id` `(() -> String.t())`: id generator (default `Polianka.Tools.Id.ulid/0`).

  Writes return at once with the edge ULID. Reads come from the cache with their age, or
  from core on a miss. Only a blocking ask and a spawn (cross-machine) wait on core.
  """
  alias Polianka.Tools.{Attachments, Defs, Id, Schema}
  alias Polianka.Tools.Worktree.LandJobs
  require Logger

  @type ctx :: map
  @type result :: {:ok, %{required(String.t()) => term}} | {:error, String.t()}

  @default_budget 10_000

  # built on core (Polianka.Tools.Hub), answered synchronously: a refused ask must reach the agent, not "queued"
  @sync_or_queue ~w(hub_send contact_parent hub_access_request hub_propose_roots hub_request_topic_access
    hub_ask hub_ask_cancel)
  @lifecycle ~w(hub_kill hub_session hub_handoff hub_delegate hub_approve hub_suggest hub_view_cookie hub_access)
  # core refuses these (edge-only) and this edge has no route for them unless a clause above
  # matched: queueing would answer "queued" and do nothing, so write/2 refuses instead
  # (hub_spec/hub_fix are routed by their own lane)
  @unrouted ~w(hub_worktree hub_git hub_treevee hub_cycle
    hub_action hub_action_cancel hub_idea hub_thread propose_skill hub_run_approved)

  @doc "The jcode `configure` custom tool list for a role (nil = all ported tools)."
  def specs(role \\ nil), do: Defs.specs(role)

  @spec call(ctx, String.t(), map) :: result
  def call(ctx, name, args) when is_map(ctx) and is_binary(name) do
    args = args || %{}

    with {:ok, def} <- fetch(name),
         :ok <- check_ctx(ctx),
         :ok <- Schema.validate(def["parameters"], args) |> label(name),
         {:ok, name, args, hint} <- canonical(name, args) do
      # the reply budget starts here: attachment reads and the model catalog run under it too, so a
      # stalled file read answers "still running" at the budget instead of holding the caller's call
      id = if f = ctx[:new_id], do: f.(), else: Id.ulid()

      budgeted(reply_budget(ctx, name, args), id, fn ->
        with {:ok, args} <- attachments(ctx, name, args),
             {:ok, ctx} <- with_catalog(ctx, name, args) do
          req = frame(ctx, name, args, id)
          route(ctx, name, args, req) |> add_hint(hint)
        end
      end)
      |> human_text()
    end
  end

  # tool results name the human as configured (Polianka.Human), like the prompts
  defp human_text({:ok, %{"text" => t} = r}) when is_binary(t), do: {:ok, %{r | "text" => Polianka.Human.sub(t)}}
  defp human_text({:error, e}) when is_binary(e), do: {:error, Polianka.Human.sub(e)}
  defp human_text(r), do: r

  # hub_spawn and hub_send check a named model against jcode's own list (the picker's) before anything
  # starts: the rows go to core as the caller's models. A list jcode does not give is a refusal, not a
  # pass-through: a model jcode cannot resolve used to be accepted here and refused at connect time.
  defp with_catalog(ctx, name, args) when name in ["hub_spawn", "hub_send"] do
    model = if is_binary(args["model"]), do: String.trim(args["model"]), else: ""
    foreign = (args["harness"] || "jcode") != "jcode" and String.contains?(model, "/")

    cond do
      model == "" or foreign or not is_function(ctx[:catalog], 0) ->
        {:ok, ctx}

      true ->
        case ctx[:catalog].() do
          {:ok, [_ | _] = rows} -> {:ok, Map.put(ctx, :models, rows)}
          {:ok, _} -> cannot(name, model, "jcode did not list its models")
          {:error, why} -> cannot(name, model, why)
        end
    end
  end

  defp with_catalog(ctx, _name, _args), do: {:ok, ctx}

  defp cannot(name, model, why) do
    stop = if name == "hub_spawn", do: "nothing was started", else: "nothing was sent"
    {:error, ~s(#{name}: cannot check model "#{model}": #{why}; #{stop})}
  end

  # hub_claim / hub_note are the names agents see; core builds them as hub_result / hub_post, so
  # the stored events and every old reader stay as they are. A claim with no evidence becomes a
  # note, and the reply says so.
  @doc false
  def canonical("hub_note", args), do: note_args(args)
  def canonical("hub_claim", args), do: claim_args(args)
  def canonical(name, args), do: {:ok, name, args, nil}

  defp note_args(args) do
    t = args["text"] |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()

    cond do
      t == "" ->
        {:error, "hub_note: text is required"}

      String.length(t) > 200 ->
        {:error,
         "hub_note: text is #{String.length(t)} chars; keep it to one line of 200 or less (a finding with evidence is a hub_claim)"}

      true ->
        {:ok, "hub_post", %{"takeaway" => t, "level" => "fyi"}, nil}
    end
  end

  defp claim_args(args) do
    text = args["text"] |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()
    media = List.wrap(args["media"]) ++ List.wrap(args["attachments"])
    tables = List.wrap(args["tables"]) ++ List.wrap(args["table"])
    revises = args["revises"]
    revising = is_binary(revises) and revises != ""
    reason = args["reason"] |> to_string() |> String.trim()

    cond do
      text == "" ->
        {:error, "hub_claim: text is required"}

      revising and reason == "" ->
        {:error, "hub_claim: reason is required with revises (one line: why this version)"}

      not revising and no_evidence?(args, media, tables) ->
        a = %{"takeaway" => String.slice(text, 0, 200), "level" => "fyi"}
        a = if is_binary(args["summary"]) and args["summary"] != "", do: Map.put(a, "text", args["summary"]), else: a

        {:ok, "hub_post", a, no_evidence_hint(args)}

      true ->
        {:ok, "hub_result", claim_result_args(args, text, media, revises, reason), nil}
    end
  end

  # a claim with no figure, table, markdown, metrics or ruled-out mark is only a note
  defp no_evidence?(args, media, tables) do
    md = is_binary(args["markdown"]) and String.trim(args["markdown"]) != ""
    metrics = is_map(args["metrics"]) and map_size(args["metrics"]) > 0
    media == [] and tables == [] and not md and not metrics and args["ruled_out"] != true
  end

  defp no_evidence_hint(args) do
    dropped =
      if args["refs"] in [nil, []], do: "", else: " Its refs were not recorded: they only attach to a claim."

    "No evidence (media, tables, markdown) was given, so this is stored as a note, not a claim. Add the figure or table to make it a claim." <>
      dropped
  end

  defp claim_result_args(args, text, media, revises, reason) do
    ru = args["ruled_out"] == true

    %{"claim" => text, "attachments" => media, "title" => text}
    |> Map.merge(Map.take(args, ~w(summary method limitations tables markdown metrics label confidence)))
    |> then(
      &if(is_binary(revises) and revises != "",
        do: Map.merge(&1, %{"claim_id" => revises, "version_kind" => args["change"] || "revised", "reason" => reason}),
        else: &1
      )
    )
    |> then(
      &if(ru,
        do:
          Map.merge(&1, %{
            "state" => "ruled_out",
            "reason" => if(reason == "", do: String.slice(text, 0, 160), else: reason)
          }),
        else: &1
      )
    )
    |> then(
      &if(is_list(args["refs"]) and args["refs"] != [],
        do: Map.put(&1, "evidence", Enum.map(args["refs"], fn r -> %{"type" => "result", "ref" => to_string(r)} end)),
        else: &1
      )
    )
  end

  defp add_hint({:ok, %{"text" => t} = r}, hint) when is_binary(hint), do: {:ok, %{r | "text" => t <> " " <> hint}}
  defp add_hint(r, _), do: r

  # ctx raw_attachments: true forwards them unchanged (replaying recorded TS calls)
  defp attachments(%{raw_attachments: true}, _name, args), do: {:ok, args}

  defp attachments(ctx, name, args) when name in ["hub_post", "hub_result"],
    do: Attachments.prepare(ctx, args)

  # hub_picture: the image file becomes a blob here, so the core builder only sees the ref
  defp attachments(ctx, "hub_picture", %{"path" => p} = args) when is_binary(p) and p != "" do
    case Attachments.prepare(ctx, %{"attachments" => [p]}) do
      {:ok, %{"attachments" => [a]}} -> {:ok, Map.put(args, "picture", Map.take(a, ~w(blob kind mime name)))}
      e -> e
    end
  end

  defp attachments(_ctx, _name, args), do: {:ok, args}

  @doc "Turn a `call/3` result into a protocol `ToolResFrame`."
  def to_res_frame(req_id, {:ok, %{} = r}) do
    %{
      "t" => "tool_res",
      "req_id" => req_id,
      "ok" => true,
      "text" => r["text"],
      "details" => r["details"] || %{}
    }
  end

  def to_res_frame(req_id, {:error, msg}),
    do: %{
      "t" => "tool_res",
      "req_id" => req_id,
      "ok" => false,
      "is_error" => true,
      "text" => to_string(msg),
      "details" => %{}
    }

  # --- routing ---------------------------------------------------------------------------

  # the model's tool call id rides along so a retried remove is the same prune request (one identity)
  defp route(ctx, "hub_worktree", args, _req), do: via(ctx, :worktree, with_call_id(args, ctx), "hub_worktree")
  defp route(ctx, "hub_git", args, _req), do: via(ctx, :worktree, Map.put(args, "git", true), "hub_git")
  defp route(ctx, "hub_spawn", args, req), do: route_spawn(ctx, args, req)
  defp route(%{watches: hub} = ctx, "hub_watch", args, req) when hub != nil, do: route_watch_hub(hub, ctx, args, req)

  defp route(%{watches: hub} = ctx, "hub_unwatch", args, req) when hub != nil,
    do: route_unwatch_hub(hub, ctx, args, req)

  defp route(ctx, "hub_watch", args, req), do: route_watch(ctx, args, req)
  defp route(%{watches: hub}, "hub_watches", args, _req) when hub != nil, do: route_watches(hub, args)
  defp route(%{actions: srv} = ctx, "hub_action", args, req) when srv != nil, do: route_action(srv, ctx, args, req)

  defp route(%{actions: srv} = ctx, "hub_action_cancel", args, _req) when srv != nil,
    do: route_action_cancel(srv, ctx, args)

  defp route(ctx, "hub_run_approved", args, _req), do: route_run_approved(ctx, args)
  defp route(ctx, "hub_ask", %{"blocking" => true}, req), do: core(ctx, req)
  defp route(ctx, name, args, _req) when name in ["hub_spec", "hub_fix"], do: route_files(ctx, name, args)
  defp route(ctx, name, _args, req) when name in @sync_or_queue, do: route_sync_or_queue(ctx, req)
  defp route(ctx, name, _args, req) when name in @lifecycle, do: route_lifecycle(ctx, name, req)
  defp route(ctx, name, _args, req), do: route_default(ctx, name, req)

  defp route_spawn(ctx, args, req) do
    if ctx[:spawn], do: via(ctx, :spawn, args, "hub_spawn"), else: core(ctx, req)
  end

  # the topic's Watches hub on this edge (Polianka.Edge.Runtime.Hosts): register + first check
  defp route_watch_hub(hub, ctx, args, req) do
    host(
      fn ->
        Polianka.Watches.register(hub, args, %{
          owner: ctx.session_id,
          node: ctx.session_id,
          tool_call: ctx[:call_id] || req["req_id"]
        })
      end,
      "hub_watch"
    )
  end

  # a watch armed on this edge is stopped here: the core only records the removal, it never stops the process
  defp route_unwatch_hub(hub, ctx, args, req) do
    case live_watch(hub, args["id"]) do
      %{"id" => id, "owner" => owner} ->
        if unwatch_allowed?(ctx, owner),
          do: host(fn -> stop_watch(hub, id, args["reason"], ctx.session_id) end, "hub_unwatch"),
          else: {:error, "hub_unwatch: not your watch"}

      _ ->
        route_default(ctx, "hub_unwatch", req)
    end
  end

  defp live_watch(hub, id) when is_binary(id), do: Polianka.Watches.get(hub, id)
  defp live_watch(_hub, _id), do: nil

  defp stop_watch(hub, id, reason, by) do
    case Polianka.Watches.unregister(hub, id, reason || "removed by its owner", by) do
      {:ok, w} -> {:ok, "Watch #{w["name"]} removed.", %{"ok" => true, "watch" => w["id"]}}
      :ok -> {:ok, "Watch removed.", %{"ok" => true, "watch" => id}}
      {:error, msg} -> {:error, msg}
    end
  end

  # the core builder's rule (hub_unwatch in watch_intent.ex): owner, topic root or descendant
  defp unwatch_allowed?(ctx, owner) do
    owner == ctx.session_id or Enum.any?(topic_table(ctx, "topics"), &(&1["root_session"] == ctx.session_id)) or
      descends?(ctx, owner, topic_table(ctx, "sessions"), 0)
  end

  defp descends?(_ctx, nil, _rows, _n), do: false
  defp descends?(_ctx, _sid, _rows, 20), do: false

  defp descends?(ctx, sid, rows, n) do
    parent = Enum.find_value(rows, fn r -> if r["id"] == sid, do: r["parent"] end)
    parent == ctx.session_id or descends?(ctx, parent, rows, n + 1)
  end

  defp topic_table(ctx, table) do
    case Polianka.Locality.topic_rows(ctx.topic, table) do
      {:ok, rows} -> rows
      _ -> []
    end
  catch
    kind, why ->
      Logger.warning("hub_unwatch: reading #{table} failed: #{inspect({kind, why})}")
      []
  end

  defp route_watch(ctx, args, req) do
    if ctx[:watch], do: via(ctx, :watch, args, "hub_watch"), else: write(ctx, req)
  end

  defp route_watches(hub, args) do
    case args["reset_guard"] do
      g when is_binary(g) and g != "" ->
        host(
          fn -> Polianka.Watches.reset_guard(hub, g, %{"kind" => "manager", "reason" => args["note"]}) end,
          "hub_watches"
        )

      _ ->
        host(fn -> {:ok, Polianka.Watches.list_text(hub), %{}} end, "hub_watches")
    end
  end

  # the topic's Actions.Server (Polianka.Edge.Runtime.Hosts); the tool call id is the
  # idempotency key, so a retried call never queues or runs twice
  defp route_action(srv, ctx, args, req) do
    host(
      fn -> Polianka.Actions.Server.request(srv, ctx.session_id, args, ctx[:call_id] || req["req_id"]) end,
      "hub_action"
    )
  end

  defp route_action_cancel(srv, ctx, args) do
    host(fn -> Polianka.Actions.Server.cancel(srv, ctx.session_id, args) end, "hub_action")
  end

  # edge only: the approval broker (docs/approvals.md §2) asks Lili or runs under a grant
  defp route_run_approved(ctx, args) do
    case Polianka.Broker.Glue.run_approved(ctx, args) do
      {:ok, %{"text" => t} = d} -> {:ok, %{"text" => t, "details" => Map.delete(d, "text")}}
      e -> e
    end
  end

  # edge only: spec/fix/studio files live in the topic folder (TS root.ts:4907-4994)
  defp route_files(ctx, name, args) do
    try do
      Polianka.Tools.Files.call(ctx, name, args)
    rescue
      e -> {:error, "#{name}: " <> Exception.message(e)}
    end
  end

  # synchronous on core so the agent sees "Delivered" or the refusal; queued only without core
  defp route_sync_or_queue(ctx, req) do
    case sync(ctx, req) do
      :unavailable -> write(ctx, req)
      r -> r
    end
  end

  # lifecycle tools are built on core (events + routing to the session's edge)
  defp route_lifecycle(ctx, name, req) do
    case sync(ctx, req) do
      :unavailable -> {:error, "#{name}: core unavailable; nothing was done, try again later"}
      r -> r
    end
  end

  defp route_default(ctx, name, req) do
    if name in Defs.reads(), do: read(ctx, req), else: write(ctx, req)
  end

  defp write(_ctx, %{"tool" => t}) when t in @unrouted,
    do: {:error, "#{t}: not available on this host yet (no route for it here); nothing was done"}

  defp write(ctx, req) do
    with :ok <- Polianka.Protocol.validate("ToolReqFrame", req) |> label("frame"),
         :ok <- safe(fn -> ctx.outbox.(req) end) |> norm_ok() do
      {:ok,
       %{
         "text" => "#{req["tool"]}: queued as #{req["req_id"]}",
         "details" => %{"id" => req["req_id"], "queued" => true}
       }}
    end
  end

  defp read(ctx, req) do
    case ctx[:cache] && safe(fn -> ctx.cache.(req["tool"], req["args"]) end) do
      {:ok, data, age} ->
        {:ok,
         %{
           "text" => text(data),
           "details" => %{"data" => data, "age_ms" => age, "source" => "cache"}
         }}

      _ ->
        with {:ok, %{"details" => d} = r} <- core(ctx, req),
             do: {:ok, %{r | "details" => Map.put(d, "source", "core")}}
    end
  end

  # a core round trip whose reply text reaches the agent as is; :unavailable without core
  defp sync(ctx, req) do
    tool = req["tool"]

    if ctx[:core] do
      case safe(fn -> ctx.core.(req, core_timeout(ctx)) end) do
        {:ok, %{"text" => t} = d} when is_binary(t) -> {:ok, %{"text" => t, "details" => Map.delete(d, "text")}}
        {:ok, t} when is_binary(t) -> {:ok, %{"text" => t, "details" => %{}}}
        {:ok, d} -> {:ok, %{"text" => text(d), "details" => %{"data" => d}}}
        {:error, :offline} -> :unavailable
        {:error, m} when is_binary(m) -> {:error, if(String.starts_with?(m, tool <> ":"), do: m, else: "#{tool}: #{m}")}
        other -> err(other, tool)
      end
    else
      :unavailable
    end
  end

  defp core(ctx, req) do
    if ctx[:core] do
      case safe(fn -> ctx.core.(req, core_timeout(ctx)) end) do
        {:ok, data} -> {:ok, %{"text" => text(data), "details" => %{"data" => data}}}
        other -> err(other, req["tool"])
      end
    else
      {:error, "#{req["tool"]}: core unavailable"}
    end
  end

  # a host library call (2.5 s GenServer calls inside): exits become tool errors
  defp host(f, name) do
    case f.() do
      {:ok, %{text: t} = r} -> {:ok, %{"text" => t, "details" => stringify(r[:details] || %{})}}
      {:ok, t, d} when is_binary(t) -> {:ok, %{"text" => t, "details" => stringify(d || %{})}}
      :ok -> {:ok, %{"text" => "#{name}: done", "details" => %{}}}
      {:ok, d} -> {:ok, %{"text" => text(d), "details" => %{"data" => d}}}
      {:error, _code, msg} -> {:error, "#{name}: #{msg}"}
      {:error, msg} -> {:error, "#{name}: #{if is_binary(msg), do: msg, else: inspect(msg)}"}
      other -> {:error, "#{name}: #{inspect(other, limit: 5)}"}
    end
  catch
    :exit, {:timeout, _} -> {:error, "#{name}: the topic host timed out; try again"}
    :exit, _ -> {:error, "#{name}: the topic host is not running on this edge"}
  end

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(m), do: %{"data" => m}

  defp with_call_id(args, %{call_id: c}) when is_binary(c) and c != "", do: Map.put(args, "_call_id", c)
  defp with_call_id(args, _ctx), do: args

  defp via(ctx, key, args, name) do
    case ctx[key] do
      nil ->
        {:error, "#{name}: not available on this edge"}

      f ->
        case safe(fn -> f.(args) end) do
          {:ok, data} -> {:ok, %{"text" => text(data), "details" => %{"data" => data}}}
          other -> err(other, name)
        end
    end
  end

  # --- budget (§13a: reply within 10 s, else a handle + wake) ------------------------------

  # Protocol: the worker replies to a process alias, then waits for :ack or {:late, handle}.
  # On timeout the caller drops the alias (later sends are discarded, so no stray message
  # reaches Session.Server's mailbox), then either finds the reply already queued (:ack) or
  # tells the worker to deliver it via ctx.wake. Exactly one of reply or wake happens.
  defp budgeted(ctx, req_id, fun) do
    me = self()
    ali = :erlang.alias()

    # the wake retries of a land are read here: the worker is a separate process that does not see this one's config overrides
    land_wake = {Polianka.Config.get(:land_wake_tries), Polianka.Config.get(:land_wake_retry_ms)}
    {pid, mref} = spawn_monitor(fn -> budget_worker(ctx, me, ali, fun, land_wake) end)

    receive do
      {^ali, r} ->
        :erlang.unalias(ali)
        send(pid, {ali, :ack})
        Process.demonitor(mref, [:flush])
        r

      {:DOWN, ^mref, _, _, reason} ->
        :erlang.unalias(ali)
        {:error, "tool crashed: #{inspect(reason)}"}
    after
      budget(ctx) ->
        :erlang.unalias(ali)
        Process.demonitor(mref, [:flush])
        budget_expired(req_id, pid, ali)
    end
  end

  defp budget_worker(ctx, me, ali, fun, land_wake) do
    cref = Process.monitor(me)
    r = safe(fun)
    # a land this call queued is recorded (LandJobs): it is delivered once its result reaches the session
    job = LandJobs.take_current()
    send(ali, {ali, r})

    receive do
      {^ali, :ack} -> deliver(job)
      {^ali, :late, handle} -> late_wake(ctx, handle, r, job, if(job, do: land_wake, else: {1, 0}))
      {:DOWN, ^cref, _, _, _} -> :ok
    end
  end

  # A late result goes by wake. For a land, a wake that fails (the session is restarting or gone) is retried; once the
  # fast tries are spent, the wake goes on at a slow pace for @land_wake_give_up_ms, so a session that comes back still
  # gets the result without a hub_worktree call. A result that never arrives stays undelivered and is shown at the
  # session's next hub_worktree call.
  @land_wake_slow_factor 10
  @land_wake_give_up_ms 24 * 3_600_000

  defp late_wake(ctx, handle, r, job, {tries, retry_ms}) do
    case ctx[:wake] && safe(fn -> ctx.wake.(handle, r) end) do
      nil ->
        :ok

      {:error, _} when tries > 1 ->
        receive do
        after
          retry_ms -> :ok
        end

        if delivered?(job), do: :ok, else: late_wake(ctx, handle, r, job, {tries - 1, retry_ms})

      {:error, _} when job != nil ->
        late_wake_slow(ctx, handle, r, job, retry_ms, System.monotonic_time(:millisecond))

      {:error, why} ->
        Logger.warning([
          handle,
          ": its wake failed and it has no job record; the result is dropped: ",
          inspect(why, limit: 5)
        ])

        :ok

      _ ->
        deliver(job)
    end
  end

  defp late_wake_slow(ctx, handle, r, job, retry_ms, since) do
    receive do
    after
      retry_ms * @land_wake_slow_factor -> :ok
    end

    cond do
      delivered?(job) ->
        :ok

      System.monotonic_time(:millisecond) - since > @land_wake_give_up_ms ->
        Logger.warning("land #{handle}: no wake reached its session in 24 h; shown at its next hub_worktree call")
        :ok

      match?({:error, _}, safe(fn -> ctx.wake.(handle, r) end)) ->
        late_wake_slow(ctx, handle, r, job, retry_ms, since)

      true ->
        deliver(job)
    end
  end

  defp deliver(nil), do: :ok

  defp deliver(job) do
    LandJobs.delivered(job)
    :ok
  end

  defp delivered?(nil), do: true
  defp delivered?({topic, id}), do: match?(%{"delivered" => true}, LandJobs.get(topic, id))

  defp budget_expired(req_id, pid, ali) do
    receive do
      {^ali, r} ->
        send(pid, {ali, :ack})
        r
    after
      0 ->
        handle = "h_" <> req_id
        send(pid, {ali, :late, handle})

        {:ok,
         %{
           "text" => "still running; you will be woken with the result (handle #{handle})",
           "details" => %{"pending" => handle}
         }}
    end
  end

  # --- helpers -----------------------------------------------------------------------------

  defp fetch(name) do
    case Defs.get(name) do
      nil -> {:error, Defs.retired(name) || "unknown tool #{name}"}
      d -> {:ok, d}
    end
  end

  defp check_ctx(ctx) do
    cond do
      not is_binary(ctx[:session_id]) -> {:error, "ctx: session_id missing"}
      not is_binary(ctx[:topic]) -> {:error, "ctx: topic missing"}
      not is_function(ctx[:outbox], 1) -> {:error, "ctx: outbox missing"}
      true -> :ok
    end
  end

  defp frame(ctx, name, args, id) do
    %{
      "t" => "tool_req",
      "req_id" => id,
      "tool" => name,
      "args" => args,
      "session_id" => ctx.session_id,
      "cwd" => ctx[:cwd],
      # the requesting edge: core's hub_spawn routes host-less spawns to it
      "edge" => ctx[:edge] || Polianka.Jcode.Daemon.edge_id()
    }
    # who started this turn and Lili's latest words: core's hub_session (D53) and hub_delegate check them
    |> put_some("actor", ctx[:actor])
    |> put_some("last_human", ctx[:last_human])
    |> put_some("last_settled_at", ctx[:last_settled_at])
    # C3: the session's available models; core's hub_spawn resolves an explicit model against them
    |> put_some("models", ctx[:models])
  end

  defp put_some(m, _k, nil), do: m
  defp put_some(m, k, v), do: Map.put(m, k, v)

  defp budget(ctx), do: ctx[:budget_ms] || @default_budget

  # the core call outlives the reply budget: when it runs long the caller gets the handle and the late result
  # (or its timeout error) through the wake, instead of racing the budget and answering "still running" for an error
  @core_grace 2_000
  defp core_timeout(ctx), do: budget(ctx) + @core_grace

  # A worktree create answers with the tree on disk (the caller cds into it and waits for _build to
  # seed), so it waits for its own bound (Lifecycle @create_ms, 60 s) instead of replying "still running"
  # at the 10 s default, when the tree may not exist yet.
  @create_reply_ms 70_000
  defp reply_budget(ctx, "hub_worktree", %{"op" => "create"}),
    do: Map.put(ctx, :budget_ms, max(budget(ctx), @create_reply_ms))

  defp reply_budget(ctx, _name, _args), do: ctx

  # a bare "argument error" told a caller nothing (a hub_spawn with an access argument failed this
  # way three times): an unexpected exception (not a plain raise) now names the Polianka function and line that raised
  # it, so the report can be followed to the code
  @doc false
  def crash_message(%RuntimeError{} = e, _stack), do: Exception.message(e)

  def crash_message(e, stack) do
    msg = Exception.message(e)

    case Enum.find(stack, fn {m, _, _, _} -> m |> Atom.to_string() |> String.starts_with?("Elixir.Polianka") end) do
      {m, f, a, loc} ->
        arity = if is_list(a), do: length(a), else: a
        line = if loc[:line], do: ":#{loc[:line]}", else: ""
        "#{msg} (in #{inspect(m)}.#{f}/#{arity}#{line})"

      _ ->
        msg
    end
  end

  defp safe(f) do
    f.()
  rescue
    e -> {:error, crash_message(e, __STACKTRACE__)}
  catch
    :exit, {:timeout, _} ->
      {:error,
       "the topic host timed out before it answered; check the result (land_status for a land) before you retry"}

    :exit, :noproc ->
      {:error, "the topic host is not running on this edge"}

    :exit, {:noproc, _} ->
      {:error, "the topic host is not running on this edge"}

    k, r ->
      {:error, "#{k}: #{inspect(r)}"}
  end

  defp norm_ok(:ok), do: :ok
  defp norm_ok({:ok, _}), do: :ok
  defp norm_ok(other), do: err(other, "outbox")

  defp err({:error, m}, name) when is_binary(m), do: {:error, "#{name}: #{m}"}
  defp err({:error, m}, name), do: {:error, "#{name}: #{inspect(m)}"}
  defp err(other, name), do: {:error, "#{name}: unexpected #{inspect(other)}"}

  defp label(:ok, _), do: :ok
  defp label({:error, m}, name), do: {:error, "#{name}: #{m}"}

  defp text(d) when is_binary(d), do: d
  defp text(d), do: JSON.encode!(d)
end
