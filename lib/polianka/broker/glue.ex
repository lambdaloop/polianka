defmodule Polianka.Broker.Glue do
  @moduledoc """
  Wires `Polianka.Broker` to the edge (docs/broker-glue.diff):

    * `broker_opts/1`: the Broker child options, deps from `Polianka.Actions.Defaults`
      (`grants`, `create_grant`, `emit`, `note` for delivery).
    * `run_approved/2`: the edge route of a session's `hub_run_approved` call.
    * `answer/4`: Lili's answer to a broker card (`once` | `topic24` | `deny`), called from
      `PoliankaWeb.Actions.answer_ask/3`.

  The ask card is emitted as `ask.created` with `irreversible_class` = the request class and
  the options once / topic24 / deny; its id is the broker id (the idempotency key).
  """
  require Logger
  alias Polianka.Broker
  alias Polianka.Actions.Defaults
  alias Polianka.ApprovalMode
  alias Polianka.Broker.Grants
  alias Polianka.Broker.ManagerBounds
  alias Polianka.Boundary.Ledger

  @classes ~w(publish data_delete jobs upload)

  def classes, do: @classes

  @doc false
  def cb_grants(sid, topic),
    do: broker_grants(Defaults.deps().grants.(), sid, topic) ++ jobs_grants(sid)

  @doc """
  The jobs patterns of the topic's access grants (`Polianka.TopicAccess`, approved once by Lili
  through the manager's topic access card). They are NOT a session's grant: a job they cover is
  routed to the manager's approval (`manager_route/4`), never run without a card.
  """
  def topic_access_grants(topic, path \\ Grants.path())

  def topic_access_grants(topic, path) when is_binary(topic) do
    for p <- Polianka.TopicAccess.topic_job_patterns(topic, path), do: %{class: "jobs", pattern: p}
  end

  def topic_access_grants(_, _), do: []

  @doc """
  The jobs route a session's own access already grants (its `job_hosts`, approved with its start
  card or the topic bounds): `[%{class: "jobs", pattern: "host: prog prog"}]`, no ttl, no card.
  """
  def jobs_grants(sid, sinfo \\ &Polianka.Session.Server.info/1, info \\ &session_info/1) do
    rec = Polianka.Access.of(sid, info: sinfo, registry: info)
    for p <- Polianka.Access.job_patterns(rec || %{}), do: %{class: "jobs", pattern: p}
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc false
  def cb_create_grant(sid, gr), do: Defaults.deps().create_grant.(grant_attrs(sid, gr))
  @doc false
  def cb_emit(type, m), do: Defaults.deps().emit.(type, m[:session], stringify(m), nil)
  @doc false
  def cb_deliver(sid, r), do: wake(sid, result_text(r))

  @doc "Options for `{Polianka.Broker, opts}` under the edge supervisor."
  def broker_opts(extra \\ []) do
    # external captures only: the broker keeps these for its lifetime, and a closure built here
    # would point at purged code after two hot loads of this module
    [
      data_dir: Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka"),
      writable_roots: &__MODULE__.writable_roots/1,
      grants: &__MODULE__.cb_grants/2,
      create_grant: &__MODULE__.cb_create_grant/2,
      emit: &__MODULE__.cb_emit/2,
      deliver: &__MODULE__.cb_deliver/2
    ]
    |> Keyword.merge(extra)
  end

  @doc """
  Standing grants (Defaults/action-server shape) that the broker matches: `[%{class, pattern}]`.
  A grant with a topic (`"topic"` or `scope.topic`) covers that topic only; a grant without one
  falls back to its session (`nil` = any).
  """
  def broker_grants(grants, sid, topic \\ nil, now_ms \\ System.system_time(:millisecond))

  def broker_grants(grants, sid, now_ms, _) when is_integer(now_ms), do: broker_grants(grants, sid, nil, now_ms)

  def broker_grants(grants, sid, topic, _now_ms) do
    for g <- grants || [],
        cls = to_string(g["class"] || g["cls"]),
        cls in @classes,
        g["state"] in [nil, "open"],
        covers?(g, sid, topic),
        do: %{class: cls, pattern: g["pattern"] || get_in(g, ["scope", "pattern"])}
  end

  defp covers?(g, sid, topic) do
    case g["topic"] || get_in(g, ["scope", "topic"]) do
      nil -> g["session"] in [nil, sid]
      t -> t == topic
    end
  end

  @doc """
  The session's writable roots: `Polianka.Access.writable/1` of `Polianka.Access.of/2` (its
  daemon's sandbox record, else its registry access). `[]` for an unknown session.
  """
  def writable_roots(sid, info \\ &session_info/1, sinfo \\ &Polianka.Session.Server.info/1),
    do: Polianka.Access.writable(Polianka.Access.of(sid, info: sinfo, registry: info))

  @doc "The host dir mounted at the session's /tmp (`Polianka.Access.tmp_host/1`), or nil."
  def private_tmp(sid, info \\ &Polianka.Session.Server.info/1),
    do: Polianka.Access.tmp_host(Polianka.Access.of(sid, info: info, registry: fn _ -> nil end))

  @doc "A path under /tmp, as the session sees it, mapped onto its private tmp dir on the host."
  def map_tmp(p, tmp) when is_binary(p) and is_binary(tmp),
    do: Polianka.Access.host_path(%{"tmp" => %{"host" => tmp, "inside" => "/tmp"}}, p)

  def map_tmp(p, _), do: p

  @doc "The edge runtime's registry entry for a session (nil when unknown or no runtime)."
  def session_info(sid) do
    Map.get(Polianka.Edge.Runtime.sessions(), sid)
  catch
    :exit, _ -> nil
  end

  @doc "Topic of a session, from the edge registry."
  def topic_of(sid), do: (session_info(sid) || %{})["topic"]

  @doc "Wake the session with the outcome: a real message that starts a turn (`Session.Server.send_message/2`)."
  def wake(sid, text) do
    case Polianka.Config.get(:test_broker_wake) do
      f when is_function(f, 2) -> f.(sid, text)
      _ -> Polianka.Session.Server.send_message(sid, text)
    end
  catch
    :exit, _ -> {:error, :no_session}
  end

  @doc """
  Publish a hub event for `sid` through the edge link (`EdgeLink.Client.publish/4`); a no-op
  without a running link. `topic` nil = the session's topic from the registry.
  """
  def publish(sid, topic, type, payload, takeaway \\ nil) do
    topic = topic || payload["topic"] || topic_of(sid)

    ev =
      %{
        "type" => type,
        "node" => sid,
        "ts" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "class" => "agent",
        "origin" => "elixir",
        "takeaway" => takeaway,
        "payload" => payload
      }
      |> Map.reject(fn {_, v} -> v == nil end)

    case Polianka.Config.get(:test_broker_publish) do
      f when is_function(f, 3) ->
        f.(sid, topic, ev)

      _ ->
        link = Polianka.EdgeLink.Client

        if Process.whereis(link),
          do: Polianka.EdgeLink.Client.publish(link, sid, topic, ev),
          else: Polianka.Events.Sink.edge_publish(link, sid, topic, ev)
    end
  end

  @doc """
  A topic24 grant: `grant.changed` (op created) published to core and reduced into the edge
  projection (`Polianka.Broker.Grants`). Returns the grant id.
  """
  def create_grant(attrs, path \\ Grants.path()) do
    p = Grants.created_payload(attrs)
    log_failed(Grants.record(path, p))
    publish(attrs["session"], attrs["topic"], "grant.changed", p, attrs["note"] || "broker grant #{p["class"]}")
    p["grant"]
  end

  # core holds the grant (published below) and the next welcome restores the cache: a lost cache write is logged
  defp log_failed({:error, e}), do: Logger.error("broker grants cache write failed: #{inspect(e)}")
  defp log_failed(_), do: :ok

  @doc "Revoke a grant: `grant.changed` (op revoked), projected and published."
  def revoke_grant(gid, sid \\ nil, topic \\ nil, path \\ Grants.path()) do
    g = Grants.load(path)[gid] || %{}
    p = Grants.revoked_payload(gid)
    log_failed(Grants.record(path, p))
    publish(sid || g["session"], topic || g["topic"], "grant.changed", p, "grant #{gid} revoked")
    :ok
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  @doc "Attrs for `create_grant` from a broker topic24 grant."
  def grant_attrs(sid, %{class: c, pattern: p} = gr, _now_ms \\ nil) do
    %{
      "cls" => c,
      "class" => c,
      "pattern" => p,
      "scope" => %{"class" => c, "pattern" => p},
      "when" => "topic",
      "session" => sid,
      "topic" => gr[:topic],
      "ask" => gr[:ask],
      "by" => gr[:approver],
      "via" => "card",
      "note" => "broker grant: #{c} #{p} (this topic, until revoked)"
    }
  end

  @doc """
  Edge route for `hub_run_approved`. ctx: `:session_id`, `:topic`, optional `:broker` (server,
  default `Polianka.Broker`), `:broker_timeout` (ms, default `Broker.request_ms/0`) and `:emit`
  (`fn type, sid, payload, takeaway end`, default `Defaults.emit/4`) for the ask card.
  """
  def run_approved(ctx, args) do
    server = ctx[:broker] || Broker
    sid = ctx[:session_id] || ctx[:session]

    tmp = private_tmp(sid)

    req = %{
      "argv" => args["argv"],
      "cwd" => map_tmp(args["cwd"], tmp),
      "class" => args["class"],
      "paths" => Enum.map(args["paths"] || [], &map_tmp(&1, tmp)),
      "reason" => args["reason"] || "",
      "topic" => ctx[:topic]
    }

    server |> Broker.request(sid, req, ctx[:broker_timeout] || Broker.request_ms()) |> approved_reply(ctx, req)
  catch
    :exit, ex -> {:error, "hub_run_approved: " <> broker_exit_text(ex, ctx[:broker] || Broker)}
  end

  @doc false
  # An exit out of a broker call: only :noproc means the broker is not running. A timeout means
  # it is alive but busy (the request may still go ahead), anything else is reported as it is.
  def broker_exit_text({:noproc, {GenServer, :call, [server | _]}}, server), do: "broker not running on this edge"

  def broker_exit_text({:timeout, {GenServer, :call, [server, _, ms]}}, server),
    do:
      "the broker is running but busy and did not answer within #{ms_text(ms)}. " <>
        "If a standing grant covers the command it may still run: wait for its outcome message before resubmitting. " <>
        "Otherwise call again with the same command: while the first request is pending, a repeat attaches to it"

  def broker_exit_text({reason, {GenServer, :call, [server | _]}}, server),
    do: "the broker stopped while answering (#{short_exit(reason)}); check before resubmitting"

  def broker_exit_text(ex, _server), do: "failed after the broker answered: #{short_exit(ex)}"

  defp short_exit(ex), do: ex |> inspect(limit: 8, printable_limit: 200) |> String.slice(0, 300)

  defp ms_text(ms) when is_integer(ms) and ms >= 1000, do: "#{div(ms, 1000)} s"
  defp ms_text(ms), do: "#{inspect(ms)} ms"

  defp approved_reply({:error, why}, _ctx, _req), do: {:error, "refused: #{why}"}

  defp approved_reply({:run, id}, _ctx, _req) do
    {:ok,
     %{
       "id" => id,
       "state" => "running",
       "text" => "Covered by a standing grant; running (#{id}). You'll get one message with the outcome."
     }}
  end

  # the request that opened this ask may have timed out on its caller before the card was emitted: an attach to an ask
  # that is still open emits the card again (same id, so `ask.created` lands on the same card)
  defp approved_reply({:attached, id}, ctx, req) do
    reemit_open_card(ctx, id, req)

    {:ok,
     %{
       "id" => id,
       "state" => "attached",
       "text" =>
         "Same request already waiting (#{id}); it runs once. End your turn; you'll get one message with the outcome."
     }}
  end

  defp approved_reply({:ask, spec}, ctx, req) do
    emit_card(ctx, manager_route(spec, req, ctx[:topic], ctx[:grants_path] || Grants.path()))

    {:ok,
     %{
       "id" => spec["id"],
       "state" => "asked",
       "text" => "Waiting for Lili's approval (#{spec["id"]}). End your turn; you'll get one message with the outcome."
     }}
  end

  defp reemit_open_card(ctx, id, req) do
    case Broker.get(ctx[:broker] || Broker, id) do
      %{"state" => "asked", "ask" => %{} = spec} ->
        emit_card(ctx, manager_route(spec, req, ctx[:topic], ctx[:grants_path] || Grants.path()))

      _ ->
        :ok
    end
  catch
    :exit, _ -> :ok
  end

  @doc """
  A broker card the topic's approval mode gives the manager goes to the manager, never to Lili.
  Inside the bounds (a job under the topic's access grants, or a publish, upload or delete the code
  bounds accept) the manager gets once or deny. Outside them it gets deny only, with the refusal
  reason in `refusal`: it declines, and nothing is approved past the bounds.
  """
  def manager_route(spec, req, topic, path \\ Grants.path()) do
    cls = to_string(req["class"])

    if ApprovalMode.manager_decides?(ApprovalMode.for_topic(topic), cls) do
      case bounds_check(req, cls, topic, path) do
        :ok ->
          spec
          |> to_manager_card(req)
          |> Map.put("options", [
            %{"id" => "once", "label" => "Allow once (your manager approves it inside the topic's bounds)"},
            %{"id" => "deny", "label" => "Deny"}
          ])

        {:error, why} ->
          reason = reason_text(why)

          spec
          |> to_manager_card(req)
          |> Map.merge(%{"refusal" => reason, "takeaway" => outside_takeaway(spec["takeaway"], reason)})
          |> Map.put("options", [%{"id" => "deny", "label" => "Deny (outside your bounds: #{reason})"}])
      end
    else
      spec
    end
  end

  defp to_manager_card(spec, req) do
    Map.merge(spec, %{
      "route" => "manager",
      "argv" => req["argv"],
      "cwd" => req["cwd"],
      "paths" => req["paths"] || []
    })
  end

  # the card's takeaway with the refusal reason after it; both are ledger values, parsed at the boundary
  defp outside_takeaway(takeaway, reason) do
    case Ledger.parse_takeaway(takeaway) do
      {:ok, text} when text != "" -> "#{text} Outside your bounds (#{reason}): decline it."
      _ -> "Outside your bounds (#{reason}): decline it."
    end
  end

  defp reason_text(why) do
    case Ledger.parse_why(why) do
      {:ok, text} -> text
      {:error, _} -> "outside your bounds"
    end
  end

  # :ok when the request is inside the bounds the manager may approve, else {:error, reason}
  defp bounds_check(req, cls, topic, path) do
    cond do
      cls == "jobs" ->
        cover = topic_access_grants(topic, path)

        if cover != [] and Broker.granted?(cover, req),
          do: :ok,
          else: {:error, "the job is outside the topic's access grant"}

      cls in ManagerBounds.classes() ->
        ManagerBounds.check(req)

      true ->
        {:error, "#{cls} has no manager bounds"}
    end
  end

  @doc "Emit the broker card as `ask.created`."
  def emit_card(ctx, spec) do
    emit = ctx[:emit] || (&Defaults.emit/4)

    payload =
      spec
      |> Map.put("topic", spec["topic"] || ctx[:topic])
      |> Map.put("node", spec["session"])
      |> Map.put("status", "open")

    emit.("ask.created", spec["session"], payload, spec["takeaway"])
  end

  @doc "Is this ask a broker card?"
  def broker_ask?(%{} = ask),
    do: to_string(ask["irreversible_class"]) in @classes and String.starts_with?(to_string(ask["id"]), "br")

  def broker_ask?(_), do: false

  @doc "Lili's answer: once | topic24 → `Broker.approve`, deny → `Broker.deny`."
  def answer(server \\ Broker, id, approver, option) do
    case to_string(option) do
      o when o in ["once", "topic", "topic24"] -> Broker.approve(server, id, approver, o)
      "deny" -> Broker.deny(server, id)
      o -> {:error, {:bad_option, o}}
    end
  catch
    :exit, _ -> {:error, :no_broker}
  end

  @doc "The one message a session gets with the outcome."
  def result_text(r) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)
    if r["denied"], do: "hub_run_approved #{r["id"]}: denied by Lili, not run.", else: run_text(r)
  end

  defp run_text(r) do
    "hub_run_approved #{r["id"]}: exit #{inspect(r["exit"])}#{if r["ms"], do: " (#{r["ms"]} ms)"}\n#{r["output_tail"]}"
  end
end
