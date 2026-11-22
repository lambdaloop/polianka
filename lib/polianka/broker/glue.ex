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

  @classes ~w(publish data_delete jobs)
  @day_ms 24 * 3600 * 1000

  def classes, do: @classes

  @doc "Options for `{Polianka.Broker, opts}` under the edge supervisor."
  def broker_opts(extra \\ []) do
    d = Defaults.deps()

    [
      data_dir: Application.get_env(:polianka, :data_dir) || Path.join(System.tmp_dir!(), "polianka"),
      grants: fn sid -> broker_grants(d.grants.(), sid) end,
      create_grant: fn sid, gr -> d.create_grant.(grant_attrs(sid, gr)) end,
      emit: fn type, m -> d.emit.(type, m[:session], m, nil) end,
      deliver: fn sid, r -> d.note.(sid, result_text(r), true) end
    ]
    |> Keyword.merge(extra)
  end

  @doc "Standing grants (Defaults/action-server shape) that the broker matches: `[%{class, pattern}]`."
  def broker_grants(grants, sid, now_ms \\ System.system_time(:millisecond)) do
    for g <- grants || [],
        cls = to_string(g["class"] || g["cls"]),
        cls in @classes,
        g["session"] in [nil, sid],
        not expired?(g["expires_at"], now_ms),
        do: %{class: cls, pattern: g["pattern"] || get_in(g, ["scope", "pattern"])}
  end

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

    req = %{
      "argv" => args["argv"],
      "cwd" => args["cwd"],
      "class" => args["class"],
      "paths" => args["paths"] || [],
      "reason" => args["reason"] || ""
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
    payload = spec |> Map.put("topic", ctx[:topic]) |> Map.put("status", "open")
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
    "hub_run_approved #{r["id"]}: exit #{inspect(r["exit"])}#{if r["ms"], do: " (#{r["ms"]} ms)"}\n#{r["output_tail"]}"
  end
end
