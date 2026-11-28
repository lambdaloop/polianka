defmodule PoliankaWeb.Attention.Findings do
  @moduledoc """
  The Findings pages model: per topic, one row per session that has a report or a claim, and one findings page
  per session. Built from the topic's raw rows (`PoliankaWeb.Read.Reports.overview/1`), pure in `rows/1`.

  A row: `%{nid, name, open, headline, thumb, at, ruled_out: [%{title, reason}]}`. The headline is the session's report
  line, else its key claim, else its first standing claim; the thumbnail is its first figure. `open` is true until the session is complete.
  """
  alias PoliankaWeb.ReportLive.Model.Feed

  @doc "Rows for a topic, newest activity first: `{:ok, [row]}`."
  def topic(tid) do
    with {:ok, ov} <- PoliankaWeb.Read.Reports.overview(tid), do: {:ok, rows(ov)}
  end

  @doc "One session's findings page: `{:ok, %{nid, name, open, headline, claims}}` or `:error`."
  def session(tid, nid) do
    with {:ok, ov} <- PoliankaWeb.Read.Reports.overview(tid) do
      case Enum.find(rows(ov), &(&1.nid == nid)) do
        nil -> :error
        row -> {:ok, row}
      end
    end
  end

  @doc "Rows from an overview map (`sessions`, `results`, `posts`, `attachments`, `reports`)."
  def rows(ov) do
    post_by = Map.new(ov.posts, &{&1["id"], &1})
    att_by = ov.attachments |> Enum.sort_by(&(&1["idx"] || 0)) |> Enum.group_by(& &1["post"])

    claims =
      ov.results
      |> Enum.map(&Feed.result(&1, post_by, att_by))
      |> Feed.heads()
      |> Enum.map(&claim/1)
      |> Enum.group_by(& &1.node)

    reports = Map.new(ov.reports, &{&1["session"], &1})

    ov.sessions
    |> Enum.filter(&(Map.has_key?(claims, &1["id"]) or Map.has_key?(reports, &1["id"])))
    |> Enum.map(&row(&1, Enum.sort_by(Map.get(claims, &1["id"], []), fn c -> c.at end, :desc), reports[&1["id"]]))
    |> Enum.sort_by(& &1.at, :desc)
  end

  defp row(s, claims, rep) do
    key = Enum.find(claims, &(&1.key and not &1.ruled))
    first = Enum.reverse(claims)
    head = key || Enum.find(first, &(not &1.ruled)) || List.first(first)

    %{
      nid: s["id"],
      name: s["name"] || s["id"],
      open: s["status"] != "complete",
      headline: report_line(rep) || (head && head.title),
      thumb: Enum.find_value(first, & &1.thumb),
      at: Enum.max([s["last_activity_at"] || "", (rep && rep["updated_at"]) || "" | Enum.map(claims, & &1.at)]),
      claims: claims,
      ruled_out: for(c <- claims, c.ruled, do: %{title: c.title, reason: c.reason})
    }
  end

  defp report_line(nil), do: nil

  defp report_line(r) do
    t = [r["result"], r["title"]] |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
    t && t |> String.trim() |> String.split("\n") |> hd() |> Feed.plain_title()
  end

  defp claim(r) do
    c = Feed.claim_of(r)

    %{
      id: r["id"],
      node: r["node"],
      title: c.title,
      summary: c.summary,
      at: r["created_at"] || "",
      key: r["key"] in [true, 1],
      ruled: c.state == "ruled_out",
      reason: c.reason,
      thumb: thumb(r["figs"] || [])
    }
  end

  defp thumb(figs) do
    case Enum.find(figs, &(Feed.fig_kind(&1) == "image")) do
      %{"blob" => b} -> %{src: "/blob/#{Feed.bare(b)}/d/thumb480", full: "/blob/#{Feed.bare(b)}"}
      _ -> nil
    end
  end

  @doc "Day label from an ISO timestamp: `Fri, Nov 28`."
  def day(iso) when is_binary(iso) and byte_size(iso) >= 10 do
    case Date.from_iso8601(binary_part(iso, 0, 10)) do
      {:ok, d} -> Calendar.strftime(d, "%a, %b %-d")
      _ -> "Earlier"
    end
  end

  def day(_), do: "Earlier"
end
