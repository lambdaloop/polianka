defmodule Polianka.Projection.Proposals do
  @moduledoc "Port of hub proposals.py reducers (session proposals; turn.ended wrapper clears `revising`)."
  import Polianka.Projection.Util
  alias Polianka.Projection.Db
  alias Polianka.Projection.Reports

  @fields ["task_md", "model", "thinking", "mode", "role", "access", "done_when", "title", "effort", "context"]

  defp lines(nil), do: []
  defp lines(s) when not is_binary(s), do: lines(to_string(s))

  defp lines(s) do
    parts = String.split(s, ~r/\r\n|\r|\n/)
    if List.last(parts) == "", do: Enum.drop(parts, -1), else: parts
  end

  def diff_stats(a, b) do
    {la, lb} = {lines(a), lines(b)}

    m =
      List.myers_difference(la, lb)
      |> Enum.reduce(0, fn
        {:eq, x}, n -> n + length(x)
        _, n -> n
      end)

    %{"plus" => length(lb) - m, "minus" => length(la) - m}
  end

  def changed_fields(prev, body) do
    if not truthy?(prev) do
      []
    else
      body = por(body, %{})
      for k <- @fields, Map.get(prev, k) != Map.get(body, k), do: if(k == "task_md", do: "task", else: k)
    end
  end

  defp versions(nil), do: []
  defp versions(row), do: por(row["versions"], [])

  defp sort_vers(vers), do: Enum.sort_by(vers, &por(&1["version"], 0))

  defp new_row(ev, pid, node, p, body, ver, sha, vers) do
    %{
      "id" => pid,
      "topic" => ev["topic"],
      "node" => node,
      "kind" => "session",
      "body" => body,
      "state" => "open",
      "outcome" => nil,
      "target" => nil,
      "note" => nil,
      "takeaway" => ev["takeaway"],
      "created_at" => ev["ts"],
      "resolved_at" => nil,
      "event_rowid" => ev["rowid"],
      "name" => p["name"],
      "version" => ver,
      "current_sha" => sha,
      "versions" => vers,
      "ask" => p["ask"],
      "revising" => 0
    }
  end

  defp to_int(nil), do: 0
  defp to_int(v) when is_integer(v), do: v
  defp to_int(v) when is_float(v), do: trunc(v)
  defp to_int(v) when is_binary(v), do: Reports.to_i(v)
  defp to_int(_), do: 0

  def session_proposed(st, ev) do
    p = ev["payload"]
    pid = p["proposal"]

    if not truthy?(pid) do
      st
    else
      node = por(p["parent"], ev["node"])
      body = por(p["body"], %{})
      ver = to_int(por(p["version"], 1))
      row = Db.get(st, "proposals", pid)
      vers = versions(row)

      if Enum.any?(vers, &(&1["version"] == ver)) do
        st
      else
        v = %{
          "version" => ver,
          "sha" => p["sha"],
          "body" => body,
          "ts" => ev["ts"],
          "at" => ev["received_at"],
          "changed" => [],
          "diff_stats" => %{}
        }

        vers = sort_vers(vers ++ [v])

        if row == nil,
          do: Db.replace(st, "proposals", new_row(ev, pid, node, p, body, ver, p["sha"], vers)),
          else: Db.update(st, "proposals", pid, %{"versions" => vers})
      end
    end
  end

  def session_proposal_revised(st, ev) do
    p = ev["payload"]
    pid = p["proposal"]

    if not truthy?(pid) do
      st
    else
      node = por(p["parent"], ev["node"])
      body = por(p["body"], %{})
      row = Db.get(st, "proposals", pid)
      vers = versions(row)
      ver = to_int(por(p["version"], 0))
      ver = if ver == 0, do: Enum.reduce(vers, 0, &max(por(&1["version"], 0), &2)) + 1, else: ver
      vers = add_version(vers, ev, p, body, ver)
      latest = List.last(vers)

      if row == nil do
        Db.replace(st, "proposals", new_row(ev, pid, node, p, latest["body"], latest["version"], latest["sha"], vers))
      else
        Db.update(st, "proposals", pid, &revise_row(&1, row, ev, p, {latest, vers, ver}))
      end
    end
  end

  defp add_version(vers, ev, p, body, ver) do
    if Enum.any?(vers, &(&1["version"] == ver)) do
      vers
    else
      prev = Enum.find(vers, &(&1["version"] == p["prev_version"])) || List.last(vers)
      changed = por(p["changed"], changed_fields(g(prev || %{}, "body"), body))

      stats =
        por(
          p["diff_stats"],
          if(prev, do: %{"task" => diff_stats(g(Map.get(prev, "body", %{}), "task_md"), body["task_md"])}, else: %{})
        )

      sort_vers(
        vers ++
          [
            %{
              "version" => ver,
              "sha" => p["sha"],
              "body" => body,
              "ts" => ev["ts"],
              "at" => ev["received_at"],
              "changed" => changed,
              "diff_stats" => stats,
              "after_msg" => p["after_msg"]
            }
          ]
      )
    end
  end

  defp revise_row(r, row, ev, p, {latest, vers, ver}) do
    ask = if latest["version"] == ver, do: p["ask"], else: nil

    Map.merge(r, %{
      "body" => latest["body"],
      "version" => latest["version"],
      "current_sha" => latest["sha"],
      "versions" => vers,
      "ask" => if(ask != nil, do: ask, else: r["ask"]),
      "takeaway" => por(ev["takeaway"], row["takeaway"]),
      "name" => if(p["name"] != nil, do: p["name"], else: r["name"]),
      "revising" => 0
    })
  end

  def session_proposal_resolved(st, ev) do
    p = ev["payload"]
    pid = p["proposal"]

    if not truthy?(pid) do
      st
    else
      node = por(p["parent"], ev["node"])
      outcome = if p["outcome"] in ["started", "cancelled"], do: p["outcome"], else: "cancelled"

      if Db.exists?(st, "proposals", pid),
        do: Db.update(st, "proposals", pid, &resolve_row(&1, ev, p, outcome)),
        else: Db.replace(st, "proposals", resolved_row(ev, p, pid, node, outcome))
    end
  end

  defp resolve_row(r, ev, p, outcome) do
    Map.merge(r, %{
      "state" => "resolved",
      "outcome" => outcome,
      "target" => if(p["session"] != nil, do: p["session"], else: r["target"]),
      "note" => por(p["by"], p["via"]),
      "resolved_at" => ev["ts"],
      "revising" => 0
    })
  end

  defp resolved_row(ev, p, pid, node, outcome) do
    %{
      "id" => pid,
      "topic" => ev["topic"],
      "node" => node,
      "kind" => "session",
      "body" => %{},
      "state" => "resolved",
      "outcome" => outcome,
      "target" => p["session"],
      "note" => p["via"],
      "takeaway" => ev["takeaway"],
      "created_at" => ev["ts"],
      "resolved_at" => ev["ts"],
      "event_rowid" => ev["rowid"],
      "name" => p["name"],
      "version" => p["version"],
      "current_sha" => p["sha"],
      "versions" => [],
      "ask" => p["ask"],
      "revising" => 0
    }
  end

  @revise_ms 10 * 60_000

  @doc """
  B50: Lili's Edit (or feedback) on an open session proposal's start card sets `revising` while
  the author rewrites it (TS proposals.ts); `revising?/2` lets the lock lapse after 10 minutes
  so a crashed or silent author never leaves the Start button disabled.
  """
  def ask_answered(st, ev) do
    p = ev["payload"] || %{}
    ans = p["answer"]
    opt = if is_map(ans), do: ans["option"] || ans["id"], else: ans

    row =
      is_binary(p["ask"]) &&
        Db.first(st, "proposals", &(&1["ask"] == p["ask"] and &1["state"] == "open" and &1["kind"] == "session"))

    if is_map(row) and opt == "edit",
      do: Db.update(st, "proposals", row["id"], %{"revising" => 1, "revising_at" => ev["received_at"] || ev["ts"]}),
      else: st
  end

  def revising?(row, now) do
    is_map(row) and row["revising"] in [1, true] and row["state"] == "open" and
      case {ms(row["revising_at"]), ms(now)} do
        {nil, _} -> true
        {_, nil} -> true
        {a, b} -> b - a < @revise_ms
      end
  end

  defp ms(nil), do: nil
  defp ms(%DateTime{} = d), do: DateTime.to_unix(d, :millisecond)

  defp ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> DateTime.to_unix(d, :millisecond)
      _ -> nil
    end
  end

  defp ms(_), do: nil

  @doc "turn.ended wrapper tail (run after the core reducer)."
  def after_turn_ended(st, ev) do
    node = ev["node"]

    if truthy?(node),
      do:
        Db.update_where(st, "proposals", &(&1["node"] == node and &1["kind"] == "session" and &1["revising"] == 1), %{
          "revising" => 0
        }),
      else: st
  end
end
