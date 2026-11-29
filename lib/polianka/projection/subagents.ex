defmodule Polianka.Projection.Subagents do
  @moduledoc "Port of subagents.py reducers (subagent.updated, subagent.message)."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Reports}

  defp canon(ts) when is_binary(ts) do
    case parse_iso(ts) do
      nil -> ""
      t -> iso(t)
    end
  end

  defp canon(_), do: ""

  defp f(x) do
    cond do
      not truthy?(x) -> 0.0
      is_number(x) -> x * 1.0
      true -> parse_float(x)
    end
  end

  defp parse_float(x) do
    case Float.parse(to_string(x)) do
      {n, _} -> n
      :error -> 0.0
    end
  end

  defp i(x, d), do: if(truthy?(x), do: Reports.to_i(x), else: d)

  def subagent_updated(st, ev) do
    p = ev["payload"] || %{}
    node = por(p["node"], ev["node"])
    sid = p["id"]

    if not truthy?(node) or not truthy?(sid) or not truthy?(p["name"]) do
      st
    else
      at = por(canon(p["at"]), canon(ev["ts"]), "")
      cur = Db.get(st, "subagents", {node, sid})

      if cur != nil and (cur["at"] || "") > at do
        st
      else
        Db.replace(st, "subagents", subagent_row(ev, p, {node, sid}, at, cur))
      end
    end
  end

  defp subagent_row(ev, p, {node, sid}, at, cur) do
    %{
      "node" => node,
      "id" => sid,
      "kind" => por(p["kind"], "agent"),
      "parent" => p["parent"],
      "name" => to_string(p["name"]),
      "task" => p["task"],
      "model" => p["model"],
      "thinking" => p["thinking"],
      "depth" => i(p["depth"], 1),
      "status" => por(p["status"], "running"),
      "reason" => p["reason"],
      "started_at" => p["started_at"],
      "ended_at" => p["ended_at"],
      "last_activity_at" => p["last_activity_at"],
      "activity" => p["activity"],
      "cost_usd" => f(p["cost_usd"]),
      "tokens" => i(p["tokens"], 0),
      "turns" => i(p["turns"], 0),
      "msgs_in" => i(p["msgs_in"], 0),
      "msgs_out" => i(p["msgs_out"], 0),
      "session_file" => p["session_file"],
      "command" => p["command"],
      "log_path" => p["log_path"],
      "last_line" => p["last_line"],
      "exit_code" => if(is_integer(p["exit_code"]), do: p["exit_code"], else: nil),
      "deleted" => if(truthy?(p["deleted"]), do: 1, else: 0),
      "at" => at,
      "first_seen" => if(cur, do: cur["first_seen"], else: ev["ts"]),
      "topic" => ev["topic"],
      "event_rowid" => ev["rowid"]
    }
  end

  # subagents.py r_reconcile: the host's full running set of bg tasks and swarm members for a jcode session; the
  # node's other live bg:/swarm: rows not touched after the event are phantoms and get cancelled.
  def subagent_reconcile(st, ev) do
    p = ev["payload"] || %{}
    node = por(p["node"], ev["node"])
    live = p["live"]

    # a reducer must replay the same: with no time on the event there is nothing to compare rows
    # against (the wall clock would cancel a different set on every replay), so it changes nothing
    at = por(canon(p["at"]), canon(ev["ts"]), nil)

    if not truthy?(node) or not is_list(live) or is_nil(at) do
      st
    else
      keep = MapSet.new(live, &to_string/1)
      reason = String.slice(to_string(por(p["reason"], "no longer running in jcode")), 0, 200)

      Db.update_where(st, "subagents", &phantom?(&1, node, keep, at), &cancel_phantom(&1, reason, at, ev))
    end
  end

  defp phantom?(r, node, keep, at) do
    r["node"] == node and r["status"] in ["running", "idle"] and r["deleted"] in [0, nil, false] and
      String.starts_with?(to_string(r["id"]), ["bg:", "swarm:"]) and not MapSet.member?(keep, to_string(r["id"])) and
      (r["at"] || "") <= at
  end

  defp cancel_phantom(r, reason, at, ev) do
    Map.merge(r, %{
      "status" => "cancelled",
      "reason" => reason,
      "ended_at" => r["ended_at"] || at,
      "at" => at,
      "event_rowid" => ev["rowid"]
    })
  end

  def subagent_message(st, ev) do
    p = ev["payload"] || %{}
    node = por(p["node"], ev["node"])
    {sid, eid} = {p["subagent"], p["entry_id"]}

    if not truthy?(node) or not truthy?(sid) or not truthy?(eid) do
      st
    else
      {st, _} =
        Db.insert_ignore(st, "subagent_messages", %{
          "node" => node,
          "subagent" => sid,
          "entry_id" => to_string(eid),
          "dir" => por(p["dir"], "from_parent"),
          "from_name" => p["from_name"],
          "to_name" => p["to_name"],
          "text" => por(p["text"], ""),
          "truncated" => if(truthy?(p["truncated"]), do: 1, else: 0),
          "ts" => por(p["ts"], ev["ts"], ""),
          "event_rowid" => ev["rowid"]
        })

      st
    end
  end
end
