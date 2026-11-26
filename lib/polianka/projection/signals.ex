defmodule Polianka.Projection.Signals do
  @moduledoc "Port of signals.py: drift.flagged/cleared, quiet turns (turn.ended tail), quiet reports (session.reported tail)."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Inbox}

  @loop_heur ["repeat_calls", "repeat_errors"]

  defp drift_on(_st, nil), do: false

  defp drift_on(st, topic) do
    case Db.get(st, "topics", topic) do
      %{"settings" => s} when is_map(s) -> s["drift_flags"] == true
      _ -> false
    end
  end

  def label(heur) do
    if Enum.any?(heur || [], &(&1 in @loop_heur)), do: {"⟳ looping", "looping"}, else: {"⚑ flag", "drifting"}
  end

  def drift_flagged(st, ev) do
    p = ev["payload"] || %{}
    fid = p["flag_id"]
    node = por(p["node"], ev["node"])

    cond do
      not truthy?(fid) or not truthy?(node) -> st
      not drift_on(st, ev["topic"]) -> st
      Db.exists?(st, "drift_flags", fid) -> st
      true -> open_flag(st, ev, p, {fid, node})
    end
  end

  defp open_flag(st, ev, p, {fid, node}) do
    by = por(p["by"], "model")
    st = if by == "rule", do: replace_rule_flags(st, ev, node), else: st
    heur = por(p["heuristics"], [])

    st =
      Db.replace(st, "drift_flags", %{
        "id" => fid,
        "node" => node,
        "topic" => ev["topic"],
        "severity" => por(p["severity"], "low"),
        "by" => by,
        "reason" => p["reason"],
        "detail" => p["detail"],
        "since" => p["since"],
        "heuristics" => heur,
        "state" => "open",
        "opened_at" => ev["ts"],
        "event_rowid" => ev["rowid"]
      })

    if by == "rule" and p["severity"] == "high", do: high_flag_item(st, ev, p, {fid, node}, heur), else: st
  end

  defp replace_rule_flags(st, ev, node) do
    st
    |> Db.where("drift_flags", &(&1["node"] == node and &1["by"] == "rule" and &1["state"] == "open"))
    |> Enum.sort_by(& &1["event_rowid"])
    |> Enum.reduce(st, fn o, st ->
      st
      |> Db.update("drift_flags", o["id"], %{"state" => "replaced", "cleared_at" => ev["ts"]})
      |> Inbox.resolve_item("drift", o["id"], "auto_resolved", "source", "replaced by a newer flag", ev["received_at"])
    end)
  end

  defp high_flag_item(st, ev, p, {fid, node}, heur) do
    name =
      case Db.get(st, "sessions", node) do
        %{"name" => n} when n != nil -> n
        _ -> node
      end

    {_, what} = label(heur)
    first = List.first(por(p["heuristics"], ["flag"]))

    {st, _} =
      Inbox.create_item(st, ev,
        source_type: "drift",
        source_id: fid,
        subkind: "drift:#{first}",
        takeaway: String.slice("#{name} is #{what}: #{por(p["detail"], p["reason"], "")}", 0, 220),
        tier: "soon",
        protected: false,
        rule: "floor:A4.drift_high",
        reason: "#{name} may be #{what}",
        node: node
      )

    st
  end

  def drift_cleared(st, ev) do
    p = ev["payload"] || %{}
    fid = p["flag_id"]

    if truthy?(fid) and Db.exists?(st, "drift_flags", fid) do
      st
      |> Db.update("drift_flags", fid, fn r ->
        if r["state"] == "open",
          do: %{r | "state" => "cleared", "cleared_at" => ev["ts"], "cleared_reason" => p["reason"]},
          else: r
      end)
      |> Inbox.resolve_item("drift", fid, "auto_resolved", "source", por(p["reason"], "cleared"), ev["received_at"])
    else
      st
    end
  end

  # a steer injected into a running turn (new_turn false) does not move the turn's start
  def note_turn_started(st, ev) do
    if truthy?(ev["node"]) and get_in(ev, ["payload", "new_turn"]) != false,
      do: Db.put_aux(st, {:last_turn_started, ev["node"]}, ev["ts"]),
      else: st
  end

  def after_turn_ended(st, ev) do
    p = ev["payload"] || %{}
    node = ev["node"]

    if not truthy?(node) or not (truthy?(p["quiet"]) or p["turn_kind"] == "housekeeping") do
      st
    else
      sts = Db.aux(st, {:last_turn_started, node})
      fin = parse_iso(ev["ts"]) || 0
      start = if sts, do: parse_iso(sts), else: nil
      start = if start == nil or start > fin, do: fin - num(p["duration_s"]), else: start

      Db.replace(st, "quiet_turns", %{
        "node" => node,
        "started_at" => iso(start),
        "ended_at" => iso(fin + 1),
        "event_rowid" => ev["rowid"]
      })
    end
  end

  defp num(x) when is_number(x), do: x * 1.0

  defp num(x) when is_binary(x) do
    case Float.parse(x) do
      {f, _} -> f
      _ -> 0.0
    end
  end

  defp num(_), do: 0.0

  def after_session_reported(st, ev) do
    p = ev["payload"] || %{}

    if truthy?(p["quiet"]) and truthy?(p["session"]) and truthy?(p["at"]) do
      {st, _} =
        Db.insert_ignore(st, "quiet_reports", %{"session" => p["session"], "at" => p["at"], "event_id" => ev["id"]})

      st
    else
      st
    end
  end
end
