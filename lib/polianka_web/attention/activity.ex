defmodule PoliankaWeb.Attention.Activity do
  @moduledoc """
  The Activity page data: every stored visit plus an index of the sessions they point at, as the JSON the
  page script (`priv/static/attention.js`) draws the Paths chart and the Rhythm notes from. The script
  works in the browser's own time zone, so the payload carries unix seconds only.

  `v` is `[[start, seconds, session_index]]` oldest first, `s` is `[[topic, name, is_manager]]`.
  Visits to a session the sidebar no longer lists take the name stored for it by the back-fill
  (`visits_names:<nid>`), and show under the topic "other" only when no name is known.
  """
  alias PoliankaWeb.Sidebar.Model
  alias PoliankaWeb.Visits
  alias PoliankaWeb.Visits.Backfill

  @doc "`%{v: visits, s: sessions, now: unix}` for the visits (default: the whole stored record)."
  def payload(side, visits \\ nil, now \\ nil, stored \\ nil) do
    now = now || System.os_time(:second)
    visits = until(visits || Visits.all(), now)
    names = Map.merge(stored || Backfill.stored_names(), names(side))
    ids = visits |> Enum.map(&Enum.at(&1, 2)) |> Enum.uniq()
    index = ids |> Enum.with_index() |> Map.new()

    %{
      v: for([s, secs, nid] <- visits, do: [s, secs, index[nid]]),
      s: for(nid <- ids, do: Map.get(names, nid, ["other", String.slice(nid, 0, 8), false])),
      now: now
    }
  end

  # The page shows nothing after now: a visit that starts later is dropped, and one still running
  # (a live visit keeps 30 s past its last ping) is cut at now. The stored record is not changed.
  defp until(visits, now) do
    for [s, secs, nid] <- visits, s <= now, do: [s, min(secs, now - s), nid]
  end

  @doc "JSON safe to put inside a script tag."
  def json(payload), do: payload |> JSON.encode!() |> String.replace("</", "<\\/")

  defp names(side) do
    Enum.reduce(side, %{}, fn t, acc ->
      acc = if t[:manager], do: Map.put(acc, t.manager, [t.name, "#{t.name} manager", true]), else: acc

      t.kids
      |> Model.flatten()
      |> Enum.filter(&(&1.kind == "session"))
      |> Enum.reduce(acc, fn n, a -> Map.put(a, n.id, [t.name, n.name, false]) end)
    end)
  end
end
