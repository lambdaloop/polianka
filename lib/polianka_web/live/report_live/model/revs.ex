defmodule PoliankaWeb.ReportLive.Model.Revs do
  @moduledoc """
  Report revisions and ET time formatting for the report page model.
  """
  alias PoliankaWeb.ReportLive.Model.Util

  @kind_label %{
    "now" => "Now",
    "text" => "Note",
    "list" => "List",
    "figure" => "Figure",
    "table" => "Numbers",
    "claim" => "Finding",
    "commits" => "Commits",
    "assumptions" => "Assumptions",
    "notdone" => "Not done",
    "decision" => "Decision",
    "link" => "Link"
  }

  @doc "When the current one line was first set: the oldest revision of the trailing run carrying `line`."
  def result_at(_revs, nil), do: nil

  def result_at(revs, line) do
    revs
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(&Util.int(&1["rev"]), :desc)
    |> Enum.take_while(&(rev_result(&1) == line))
    |> List.last()
    |> then(&(&1 && &1["at"]))
  end

  defp rev_result(r) do
    doc = r["report"]

    doc =
      if is_binary(doc),
        do:
          (case JSON.decode(doc) do
             {:ok, d} -> d
             _ -> %{}
           end),
        else: doc

    if is_map(doc), do: Util.one(doc["result"]), else: nil
  end

  @doc """
  US Eastern wall time of an ISO timestamp as "Nov 10 17:18" (R7: times in ET, the zone named once
  per page). No tz database: the US rule (second Sunday of March 2:00 to first Sunday of November 2:00).
  """
  def et(nil), do: nil
  def et(""), do: nil

  def et(iso) do
    case DateTime.from_iso8601(to_string(iso)) do
      {:ok, dt, _} ->
        fmt_et(dt)

      _ ->
        case NaiveDateTime.from_iso8601(to_string(iso)) do
          {:ok, n} -> fmt_et(DateTime.from_naive!(n, "Etc/UTC"))
          _ -> nil
        end
    end
  end

  defp fmt_et(dt) do
    y = dt.year
    start = DateTime.new!(nth_sunday(y, 3, 2), ~T[07:00:00], "Etc/UTC")
    stop = DateTime.new!(nth_sunday(y, 11, 1), ~T[06:00:00], "Etc/UTC")
    off = if DateTime.compare(dt, start) != :lt and DateTime.compare(dt, stop) == :lt, do: -4, else: -5
    l = DateTime.add(dt, off * 3600, :second)
    mon = ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec) |> Enum.at(l.month - 1)
    "#{mon} #{l.day} #{pad(l.hour)}:#{pad(l.minute)}"
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp nth_sunday(y, m, n) do
    d1 = Date.new!(y, m, 1)
    first = Date.add(d1, rem(7 - Date.day_of_week(d1), 7))
    Date.add(first, 7 * (n - 1))
  end

  @doc """
  One revision of the report for the history panel (TS `reports.rev_model`): its blocks as rows
  `%{id, kind, gist, chg}` (chg = changed in that rev), the blocks it removed (`gone`), and prev/next.
  `revs` are `report_revisions` rows (any order); nil when `rev` is unknown.
  """
  def rev_model(revs, rev) do
    revs = revs |> Enum.filter(&is_map/1) |> Enum.sort_by(&Util.int(&1["rev"]))
    nums = Enum.map(revs, &Util.int(&1["rev"]))
    i = Enum.find_index(nums, &(&1 == rev))

    if i do
      r = Enum.at(revs, i)
      prev = if i > 0, do: Enum.at(revs, i - 1)
      cur = rev_blocks(r)
      ids = MapSet.new(cur, & &1["id"])
      changed = MapSet.new(List.wrap(r["changed"]) |> Enum.map(&to_string/1))

      row = fn b ->
        %{
          id: b["id"],
          kind: @kind_label[b["kind"]] || to_string(b["kind"]),
          gist: gist(b),
          chg: MapSet.member?(changed, to_string(b["id"]))
        }
      end

      %{
        rev: rev,
        at: r["at"],
        note: r["note"],
        diff_line: r["diff_line"],
        rows: Enum.map(cur, row),
        gone:
          if(prev, do: prev |> rev_blocks() |> Enum.reject(&MapSet.member?(ids, &1["id"])) |> Enum.map(row), else: []),
        prev: if(i > 0, do: Enum.at(nums, i - 1)),
        next: Enum.at(nums, i + 1),
        latest: List.last(nums)
      }
    end
  end

  defp rev_blocks(r) do
    doc = r["report"]

    doc =
      if is_binary(doc),
        do:
          (case JSON.decode(doc) do
             {:ok, d} -> d
             _ -> %{}
           end),
        else: doc

    if is_map(doc), do: Enum.filter(doc["blocks"] || [], &is_map/1), else: []
  end

  defp gist(b) do
    t = Util.one(b["title"])

    case b["kind"] do
      "now" ->
        "#{Util.one(b["doing"]) || "—"}#{if b["next"], do: " → next: #{Util.one(b["next"])}"}" <> done_progress(b)

      "claim" ->
        Util.one(b["text"]) || ""

      "figure" ->
        Util.one(b["caption"]) || "figure"

      "table" ->
        "#{t || "table"} (#{length(List.wrap(b["rows"]))} rows)"

      "decision" ->
        t || "decision"

      "link" ->
        t || to_string(b["href"])

      "text" ->
        t || String.slice(to_string(b["md"] || b["text"]), 0, 160)

      k ->
        l = List.wrap(b["items"])
        first = first_item_text(l)

        t || "#{k}: #{length(l)} items#{if first != "", do: " — #{first}"}"
    end
  end

  defp done_progress(b) do
    case b["done_when"] do
      l when is_list(l) and l != [] ->
        " · done #{Enum.count(l, &(Polianka.Tools.Hub.Report.goal_item(&1)["state"] == "done"))}/#{length(l)}"

      _ ->
        ""
    end
  end

  defp first_item_text(l) do
    case List.first(l) do
      %{} = x -> x["text"] || x["label"] || ""
      x -> to_string(x || "")
    end
  end
end
