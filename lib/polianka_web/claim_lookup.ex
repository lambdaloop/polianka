defmodule PoliankaWeb.ClaimLookup do
  @moduledoc """
  One claim (or post) of a topic as the popup's feed item, found by its id. The shared fallback
  behind every claim click: a page opens the popup from its own list when the claim is in it, and
  asks here when it is not (a card outside the page's loaded window, a muted "claim narrowed" or
  update line, the Overview, the findings rows, a table card). It reads only the rows of the
  claim's session (`where:`), so a click costs one session's posts, results and attachments.
  """
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.ReportLive.Model, as: Feed

  @id ~r/\A[A-Za-z0-9_.:\-]{1,160}\z/

  @doc "The feed item of claim or post `id` in topic `tid`, or nil (unknown id, bad input, read error)."
  def item(id, tid, read \\ &Data.read/2)

  def item(id, tid, read) when is_binary(id) and is_binary(tid) do
    if Regex.match?(@id, id) and Regex.match?(@id, tid), do: find(base(id), tid, read)
  end

  def item(_, _, _), do: nil

  # a "claim narrowed" line is "<result id>-change"
  defp base(id), do: String.replace_suffix(id, "-change", "")

  defp find(id, tid, read) do
    case node_of(read, tid, id) do
      node when is_binary(node) ->
        posts = rows(read, tid, "posts", where: [{"node", node}])
        results = rows(read, tid, "results", where: [{"node", node}])

        ids =
          Enum.uniq(
            for(p <- posts, is_binary(p["id"]), do: p["id"]) ++ for(r <- results, is_binary(r["post"]), do: r["post"])
          )

        atts = if ids == [], do: [], else: rows(read, tid, "attachments", where: [{"post", ids}])
        items = Feed.chat_items(posts, results, atts, only: node, versions: true)
        Enum.find(items, &(&1.id == id)) || older(items, id)

      _ ->
        nil
    end
  end

  # a version not in the chat (a superseded head) opens its newest version
  defp older(items, id), do: Enum.find(items, fn it -> Enum.any?(it[:older_items] || [], &(&1.id == id)) end)

  defp node_of(read, tid, id) do
    Enum.find_value(["results", "posts"], fn t ->
      case rows(read, tid, t, where: [{"id", id}]) do
        [r | _] when is_binary(:erlang.map_get("node", r)) -> r["node"]
        _ -> nil
      end
    end)
  end

  defp rows(read, tid, table, opts) do
    case read.(:table, [tid, table, opts]) do
      {:ok, l} when is_list(l) -> Enum.filter(l, &is_map/1)
      _ -> []
    end
  rescue
    e in [ArgumentError, KeyError, BadMapError] ->
      require Logger
      Logger.warning("claim lookup read #{table}: #{Exception.message(e)}")
      []
  end
end
