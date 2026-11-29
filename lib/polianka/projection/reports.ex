defmodule Polianka.Projection.Reports do
  @moduledoc "Port of reports.py reducers (report.updated, report.snapshot)."
  import Polianka.Projection.Util
  alias Polianka.Projection.Db

  def to_i(nil), do: 0
  def to_i(false), do: 0
  def to_i(true), do: 1
  def to_i(x) when is_integer(x), do: x
  def to_i(x) when is_float(x), do: trunc(x)

  def to_i(x) when is_binary(x) do
    case x |> String.trim() |> Integer.parse() do
      {n, _} -> n
      :error -> 0
    end
  end

  def to_i(_), do: 0

  defp ival(v), do: if(truthy?(v), do: to_i(v), else: 0)

  def report_updated(st, ev) do
    p = ev["payload"] || %{}
    sid = por(p["session"], ev["node"])
    doc = p["report"]

    if not truthy?(sid) or not is_map(doc) do
      st
    else
      rev = ival(por(p["rev"], doc["rev"]))
      at = por(doc["updated_at"], ev["ts"])
      st = if not truthy?(p["minor"]) and rev > 0, do: insert_revision(st, ev, p, {sid, rev, at}, doc), else: st
      cur = Db.get(st, "reports", sid)

      if cur != nil and {cur["rev"] || 0, cur["updated_at"] || ""} > {rev, at},
        do: st,
        else: replace_report(st, ev, {sid, rev, at}, doc)
    end
  end

  defp insert_revision(st, ev, p, {sid, rev, at}, doc) do
    {st, _} =
      Db.insert_ignore(st, "report_revisions", %{
        "session" => sid,
        "rev" => rev,
        "ops" => por(p["ops"], []),
        "diff_line" => p["diff_line"],
        "changed" => por(p["changed_blocks"], []),
        "note" => p["note"],
        "report" => doc,
        "at" => at,
        "event_rowid" => ev["rowid"]
      })

    st
  end

  defp replace_report(st, ev, {sid, rev, at}, doc) do
    st =
      Db.replace(st, "reports", %{
        "session" => sid,
        "topic" => ev["topic"],
        "rev" => rev,
        "variant" => por(doc["variant"], "full"),
        "title" => doc["title"],
        "subtitle" => doc["subtitle"],
        "result" => doc["result"],
        "report" => doc,
        "updated_at" => at,
        "event_rowid" => ev["rowid"]
      })
      |> Db.delete_where("report_blocks", &(&1["session"] == sid))

    (doc["blocks"] || [])
    |> Enum.with_index()
    |> Enum.reduce(st, fn {b, i}, st ->
      if is_map(b) and truthy?(b["id"]) do
        Db.replace(st, "report_blocks", %{
          "session" => sid,
          "block_id" => to_string(b["id"]),
          "kind" => to_string(por(b["kind"], "text")),
          "body" => b,
          "rev" => ival(por(b["rev"], rev)),
          "pos" => i
        })
      else
        st
      end
    end)
  end

  def report_snapshot(st, ev) do
    p = ev["payload"] || %{}
    sid = por(p["session"], ev["node"])

    if not truthy?(sid) or not is_map(p["report_json"]) do
      st
    else
      Db.replace(st, "report_snapshots", %{
        "session" => sid,
        "rev" => ival(p["rev"]),
        "report_json" => p["report_json"],
        "at" => ev["ts"],
        "event_rowid" => ev["rowid"]
      })
    end
  end
end
