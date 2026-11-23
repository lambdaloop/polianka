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
  alias Polianka.Broker
  alias Polianka.Actions.Defaults
  alias Polianka.Broker.Grants

  @classes ~w(publish data_delete jobs upload)
  @day_ms 24 * 3600 * 1000

  def classes, do: @classes

  @doc false
  def cb_grants(sid, topic), do: broker_grants(Defaults.deps().grants.(), sid, topic)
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
      data_dir: Application.get_env(:polianka, :data_dir) || Path.join(System.tmp_dir!(), "polianka"),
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

  def broker_grants(grants, sid, topic, now_ms) do
    for g <- grants || [],
        cls = to_string(g["class"] || g["cls"]),
        cls in @classes,
        g["state"] in [nil, "open"],
        covers?(g, sid, topic),
        not expired?(g["expires_at"], now_ms),
        do: %{class: cls, pattern: g["pattern"] || get_in(g, ["scope", "pattern"])}
  end

  defp covers?(g, sid, topic) do
    case g["topic"] || get_in(g, ["scope", "topic"]) do
      nil -> g["session"] in [nil, sid]
      t -> t == topic
    end
  end

  @doc """
  The session's writable roots, from `Polianka.Sandbox.Session.input/1` over its registry entry
  (`Polianka.Edge.Runtime.sessions/0`): access `write` plus `data_write`. `[]` for an unknown
  session (every request is refused).
  """
  def writable_roots(sid, info \\ &session_info/1) do
    case info.(sid) do
      %{} = s ->
        cwd = s["cwd"]
        input =
          Polianka.Sandbox.Session.input(%{
            id: sid, access: s["access"] || %{}, cwd: cwd, run: s["run"] || cwd, home: s["home"],
            repo: s["repo"], egress: false, landlock: nil, user_home: s["user_home"] || System.user_home!()
          })

        (List.wrap(input.access["write"]) ++ List.wrap(input.access["data_write"]) ++ sandbox_rw(sid) ++
           List.wrap(private_tmp(sid)))
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  @doc """
  The rw binds of the sandbox the session's daemon actually runs in (`<run>/sandbox.json`, written
  at launch). The registry entry can lack the access of an adopted session (its sandbox was built
  from the TS access), so what the session can already write counts too; the daemon's own run dir
  and jcode home are left out.
  """
  def sandbox_rw(sid, info \\ &Polianka.Session.Server.info/1) do
    with %{} = i <- (try do info.(sid) catch :exit, _ -> nil end),
         run when is_binary(run) <- i[:run] || i["run"],
         {:ok, bin} <- File.read(Path.join(run, "sandbox.json")),
         {:ok, %{"rw" => rw}} when is_list(rw) <- JSON.decode(bin) do
      skip = Enum.reject([run, i[:home] || i["home"]], &is_nil/1)
      Enum.filter(rw, &(is_binary(&1) and &1 not in skip))
    else
      _ -> []
    end
  end

  @doc """
  The host dir mounted at the session's /tmp (from `<run>/sandbox.json`), or nil. Every session
  can write its /tmp, so it is a writable root, and request paths under /tmp mean this dir.
  """
  def private_tmp(sid, info \\ &Polianka.Session.Server.info/1) do
    with %{} = i <- (try do info.(sid) catch :exit, _ -> nil end),
         run when is_binary(run) <- i[:run] || i["run"],
         {:ok, bin} <- File.read(Path.join(run, "sandbox.json")),
         {:ok, %{"tmp" => %{"host" => src, "inside" => "/tmp"}}} when is_binary(src) <- JSON.decode(bin) do
      src
    else
      _ -> nil
    end
  end

  @doc "A path under /tmp, as the session sees it, mapped onto its private tmp dir on the host."
  def map_tmp(p, tmp) when is_binary(p) and is_binary(tmp) do
    cond do
      p == "/tmp" -> tmp
      String.starts_with?(p, "/tmp/") and not String.starts_with?(p, tmp) -> Path.join(tmp, String.replace_prefix(p, "/tmp/", ""))
      true -> p
    end
  end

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
    case Application.get_env(:polianka, :broker_wake) do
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
      %{"type" => type, "node" => sid, "ts" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "class" => "agent", "origin" => "elixir", "takeaway" => takeaway, "payload" => payload}
      |> Map.reject(fn {_, v} -> v == nil end)

    case Application.get_env(:polianka, :broker_publish) do
      f when is_function(f, 3) ->
        f.(sid, topic, ev)

      _ ->
        link = Polianka.EdgeLink.Client
        if Process.whereis(link), do: Polianka.EdgeLink.Client.publish(link, sid, topic, ev), else: :ok
    end
  end

  @doc """
  A topic24 grant: `grant.changed` (op created) published to core and reduced into the edge
  projection (`Polianka.Broker.Grants`). Returns the grant id.
  """
  def create_grant(attrs, path \\ Grants.path()) do
    p = Grants.created_payload(attrs)
    Grants.record(path, p)
    publish(attrs["session"], attrs["topic"], "grant.changed", p, attrs["note"] || "broker grant #{p["class"]}")
    p["grant"]
  end

  @doc "Revoke a grant: `grant.changed` (op revoked), projected and published."
  def revoke_grant(gid, sid \\ nil, topic \\ nil, path \\ Grants.path()) do
    g = Grants.load(path)[gid] || %{}
    p = Grants.revoked_payload(gid)
    Grants.record(path, p)
    publish(sid || g["session"], topic || g["topic"], "grant.changed", p, "grant #{gid} revoked")
    :ok
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  @doc "Attrs for `create_grant` from a broker topic24 grant."
  def grant_attrs(sid, %{class: c, pattern: p} = gr, now_ms \\ System.system_time(:millisecond)) do
    ttl = gr[:ttl_ms] || @day_ms

    %{
      "cls" => c,
      "class" => c,
      "pattern" => p,
      "scope" => %{"class" => c, "pattern" => p},
      "when" => "24h",
      "session" => sid,
      "topic" => gr[:topic],
      "ask" => gr[:ask],
      "by" => gr[:approver],
      "expires_at" => (now_ms + ttl) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "via" => "card",
      "note" => "broker grant: #{c} #{p} (24 h)"
    }
  end

  defp expired?(nil, _), do: false
  defp expired?(ms, now) when is_integer(ms), do: ms <= now

  defp expired?(iso, now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond) <= now
      _ -> false
    end
  end

  defp expired?(_, _), do: false

  @doc """
  Edge route for `hub_run_approved`. ctx: `:session_id`, `:topic`, optional `:broker` (server,
  default `Polianka.Broker`) and `:emit` (`fn type, sid, payload, takeaway end`, default
  `Defaults.emit/4`) for the ask card.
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

    case Broker.request(server, sid, req) do
      {:error, why} ->
        {:error, "refused: #{why}"}

      {:run, id} ->
        {:ok, %{"id" => id, "state" => "running",
                "text" => "Covered by a standing grant; running (#{id}). You'll get one message with the outcome."}}

      {:attached, id} ->
        {:ok, %{"id" => id, "state" => "attached",
                "text" => "Same request already waiting (#{id}); it runs once. End your turn; you'll get one message with the outcome."}}

      {:ask, spec} ->
        emit_card(ctx, spec)

        {:ok, %{"id" => spec["id"], "state" => "asked",
                "text" => "Waiting for Lili's approval (#{spec["id"]}). End your turn; you'll get one message with the outcome."}}
    end
  catch
    :exit, _ -> {:error, "hub_run_approved: broker not running on this edge"}
  end

  @doc "Emit the broker card as `ask.created`."
  def emit_card(ctx, spec) do
    emit = ctx[:emit] || (&Defaults.emit/4)
    payload = spec |> Map.put("topic", spec["topic"] || ctx[:topic]) |> Map.put("node", spec["session"]) |> Map.put("status", "open")
    emit.("ask.created", spec["session"], payload, spec["takeaway"])
  end

  @doc "Is this ask a broker card?"
  def broker_ask?(%{} = ask),
    do: to_string(ask["irreversible_class"]) in @classes and String.starts_with?(to_string(ask["id"]), "br")

  def broker_ask?(_), do: false

  @doc "Lili's answer: once | topic24 → `Broker.approve`, deny → `Broker.deny`."
  def answer(server \\ Broker, id, approver, option) do
    case to_string(option) do
      o when o in ["once", "topic24"] -> Broker.approve(server, id, approver, o)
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
