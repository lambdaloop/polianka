defmodule Polianka.Projection.Proposals do
  @moduledoc "Port of hub proposals.py reducers (session proposals; turn.ended wrapper clears `revising`)."
  import Polianka.Projection.Util
  alias Polianka.Projection.Db

  @fields ["task_md", "model", "thinking", "mode", "role", "access", "done_when", "title", "effort", "context"]

  defp lines(nil), do: []
  defp lines(s) when not is_binary(s), do: lines(to_string(s))

  defp lines(s) do
    parts = String.split(s, ~r/\r\n|\r|\n/)
    if List.last(parts) == "", do: Enum.drop(parts, -1), else: parts
  end

  def diff_stats(a, b) do
    {la, lb} = {lines(a), lines(b)}
    m = List.myers_difference(la, lb) |> Enum.reduce(0, fn {:eq, x}, n -> n + length(x); _, n -> n end)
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
  defp to_int(v) when is_binary(v), do: String.to_integer(String.trim(v))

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
        v = %{"version" => ver, "sha" => p["sha"], "body" => body, "ts" => ev["ts"], "at" => ev["received_at"], "changed" => [], "diff_stats" => %{}}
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
      prev = Enum.find(vers, &(&1["version"] == p["prev_version"])) || List.last(vers)
      pbody = g(prev || %{}, "body")
      changed = por(p["changed"], changed_fields(pbody, body))

      stats =
        por(p["diff_stats"], if(prev, do: %{"task" => diff_stats(g(Map.get(prev, "body", %{}), "task_md"), body["task_md"])}, else: %{}))

      vers =
        if Enum.any?(vers, &(&1["version"] == ver)) do
          vers
        else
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

      latest = List.last(vers)

      if row == nil do
        Db.replace(st, "proposals", new_row(ev, pid, node, p, latest["body"], latest["version"], latest["sha"], vers))
      else
        Db.update(st, "proposals", pid, fn r ->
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
        end)
      end
    end
  end

  def session_proposal_resolved(st, ev) do
    p = ev["payload"]
    pid = p["proposal"]

    if not truthy?(pid) do
      st
    else
      node = por(p["parent"], ev["node"])
      outcome = if p["outcome"] in ["started", "cancelled"], do: p["outcome"], else: "cancelled"

      if Db.exists?(st, "proposals", pid) do
        Db.update(st, "proposals", pid, fn r ->
          Map.merge(r, %{
            "state" => "resolved",
            "outcome" => outcome,
            "target" => if(p["session"] != nil, do: p["session"], else: r["target"]),
            "note" => por(p["by"], p["via"]),
            "resolved_at" => ev["ts"],
            "revising" => 0
          })
        end)
      else
        Db.replace(st, "proposals", %{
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
        })
      end
    end
  end

  @doc "turn.ended wrapper tail (run after the core reducer)."
  def after_turn_ended(st, ev) do
    node = ev["node"]

    if truthy?(node),
      do: Db.update_where(st, "proposals", &(&1["node"] == node and &1["kind"] == "session" and &1["revising"] == 1), %{"revising" => 0}),
      else: st
  end
end
