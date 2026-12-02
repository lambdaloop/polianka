defmodule Polianka.Access.Timeline do
  @moduledoc """
  Per-session access timeline: a read-only projection of the events that touch one session's access, in
  the order they happened. A "sandbox is read-only and nobody knows why" report can be answered from it
  without reading logs.

  Stages, in the order a request normally walks them:

    * `request`  an access ask was created for the session (`ask.created`, class access)
    * `card`     where the card went (manager or human, from `access.route`)
    * `answer`   the ask was answered (`ask.answered`) or the manager answered under a delegation
                 (`approval.delegated`)
    * `applied`  the session's access row changed (`session.access_changed`)
    * `failed`   an access change or launch check failed (`audit.auto`, action `access.failed`)
    * `bound`    the launch bound the recorded access into the sandbox (`audit.auto`, action `access.bound`)
    * `erofs`    the first write inside recorded access that the sandbox refused (`audit.auto`, action
                 `access.erofs`)

  `build/2` is pure: it takes event maps (`"type"`, `"ts"`, `"node"`, `"payload"`) and never writes.
  """

  @audit_stage %{
    "access.failed" => "failed",
    "access.bound" => "bound",
    "access.erofs" => "erofs"
  }

  @types ~w(ask.created ask.answered approval.delegated session.access_changed audit.auto)

  @type entry :: %{required(String.t()) => term}

  @doc "Event types the timeline reads (for the SQL filter of the caller)."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "Timeline entries of session `sid` from `events` (any order in, oldest first out)."
  @spec build([map], String.t()) :: [entry]
  def build(events, sid) when is_list(events) and is_binary(sid) do
    events = Enum.sort_by(events, &{&1["ts"] || "", &1["seq"] || 0})
    asks = ask_ids(events, sid)

    events
    |> Enum.flat_map(&rows(&1, sid, asks))
    |> first_erofs()
  end

  defp ask_ids(events, sid) do
    for %{"type" => "ask.created", "payload" => p} <- events,
        access_ask?(p),
        session_of(p) == sid,
        into: MapSet.new() do
      p["id"]
    end
  end

  defp access_ask?(p), do: is_map(p) and (p["irreversible_class"] == "access" or is_map(p["access"]))

  defp session_of(p), do: get_in(p, ["access", "session"]) || p["session"] || p["node"]

  defp rows(%{"type" => "ask.created", "payload" => p} = e, _sid, asks) do
    if MapSet.member?(asks, p["id"]), do: created(e, p), else: []
  end

  defp rows(%{"type" => "ask.answered", "payload" => p} = e, _sid, asks) do
    if MapSet.member?(asks, p["ask"]), do: [answer(e, p)], else: []
  end

  defp rows(%{"type" => "approval.delegated", "payload" => p} = e, sid, asks) do
    if MapSet.member?(asks, p["ask"]) or p["session"] == sid, do: [delegated(e, p)], else: []
  end

  defp rows(%{"type" => "session.access_changed", "node" => sid} = e, sid, _), do: [applied(e)]

  defp rows(%{"type" => "audit.auto", "payload" => p} = e, sid, _) do
    stage = Map.get(@audit_stage, p["action"])
    if stage && (p["session"] == sid or e["node"] == sid), do: [audit(e, p, stage)], else: []
  end

  defp rows(_, _, _), do: []

  defp entry(e, stage, text, extra), do: Map.merge(%{"at" => e["ts"], "stage" => stage, "text" => text}, extra)

  defp created(e, p) do
    a = p["access"] || %{}
    route = a["route"] || "manager"

    [
      entry(e, "request", "#{a["op"] || "request"}: #{inspect(a["add"] || a["proposed"])}#{why(a)}", %{"ask" => p["id"]}),
      entry(e, "card", "card to #{route}", %{"ask" => p["id"], "route" => route})
    ]
  end

  defp why(%{"why" => w}) when is_binary(w) and w != "", do: " (#{w})"
  defp why(_), do: ""

  defp answer(e, p) do
    a = p["answer"] || %{}
    who = a["actor"] || "unknown"
    entry(e, "answer", "#{who} answered #{a["option"] || "free text"}", %{"ask" => p["ask"], "actor" => who})
  end

  defp delegated(e, p) do
    entry(e, "answer", "manager answered #{p["option"] || "?"} under delegation #{p["delegated_by"]}", %{
      "ask" => p["ask"],
      "actor" => "manager"
    })
  end

  defp applied(e) do
    p = e["payload"] || %{}
    via = p["via"] || "unknown"
    widened = if p["widened"], do: "widened", else: "narrowed or same"
    entry(e, "applied", "access changed (#{widened}) via #{via}", %{"actor" => p["actor"], "via" => via})
  end

  defp audit(e, p, stage), do: entry(e, stage, audit_text(p), %{"action" => p["action"]})

  defp audit_text(%{"why" => %{"summary" => t}}) when is_binary(t), do: t
  defp audit_text(p), do: p["takeaway"] || p["action"]

  # only the first EROFS of a session is a timeline row, later ones are the same fact repeated
  defp first_erofs(rows) do
    {kept, _} =
      Enum.reduce(rows, {[], false}, fn
        %{"stage" => "erofs"}, {acc, true} -> {acc, true}
        %{"stage" => "erofs"} = r, {acc, false} -> {[r | acc], true}
        r, {acc, seen} -> {[r | acc], seen}
      end)

    Enum.reverse(kept)
  end
end
