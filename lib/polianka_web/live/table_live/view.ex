defmodule PoliankaWeb.TableLive.View do
  @moduledoc """
  The table's model, pure: one note per topic and one card per open session, each with its position.

  Built from the sidebar model (`@side`), the sidebar prefs (pictures, stars, the topic sentence) and the user's saved
  layout. Items Lili never moved get the default layout: topics in columns (each next topic goes under the shortest
  column), a topic's cards in two columns under its note. A card whose note was moved keeps its place relative to it.
  """

  alias PoliankaWeb.Sidebar.Model

  @col_w 540
  @note_h 290
  @card_w 250
  @card_h 180
  @gap 90
  @default_cols 4

  @doc "`%{notes: [note], cards: [card], keys: MapSet of item ids}` for the sidebar model `side`."
  def build(side, prefs, layout, opts \\ []) do
    cols = Keyword.get(opts, :cols, @default_cols)
    starred = MapSet.new(Map.get(prefs, :starred, []))

    {topics, _heights} =
      side
      |> Enum.filter(&(&1[:kind] == "topic"))
      |> Enum.map_reduce(List.duplicate(0, cols), fn t, heights -> place(t, heights, prefs, starred, layout) end)

    notes = Enum.map(topics, &elem(&1, 0))
    cards = Enum.flat_map(topics, &elem(&1, 1))
    %{notes: notes, cards: cards, keys: MapSet.new(Enum.map(notes, & &1.key) ++ Enum.map(cards, & &1.key))}
  end

  defp place(t, heights, prefs, starred, layout) do
    open = t.kids |> Model.flatten() |> Enum.reject(& &1.done)
    {col, y0, heights} = slot(heights, length(open))
    tid = to_string(t.id)
    view = PoliankaWeb.SidebarPrefs.topic_view(prefs, tid)
    def_note = {col * @col_w + (@card_w * 2 - 240) / 2, y0 / 1}
    note = note(t, tid, view, open, Map.get(layout, t.key, def_note))
    # cards of a moved note travel with it: their default place is relative to the note's actual one
    origin = {col * @col_w + note.x - elem(def_note, 0), y0 + @note_h + note.y - elem(def_note, 1)}

    cards =
      for {s, i} <- Enum.with_index(open), do: card(s, note, view.pic, starred, Map.get(layout, s.key, at(origin, i)))

    {{note, cards}, heights}
  end

  # the shortest column takes the next topic; it grows by the note and two columns of cards
  defp slot(heights, n) do
    {y0, col} = heights |> Enum.with_index() |> Enum.min()
    {col, y0, List.replace_at(heights, col, y0 + @note_h + div(n + 1, 2) * @card_h + @gap)}
  end

  defp at({x, y}, i), do: {x + rem(i, 2) * @card_w, y + div(i, 2) * @card_h}

  defp note(t, tid, view, open, {x, y}) do
    %{
      key: t.key,
      id: tid,
      name: to_string(t.name),
      pic: view.pic,
      brief: view.note,
      color: color(tid),
      n_open: length(open),
      manager: t[:alt],
      kind: Model.left_kind(%{done: false, status: t.status, live: t.status in ~w(working waiting_watch starting)}),
      waiting: for(s <- open, s.status == "needs_you", do: %{key: s.key, name: to_string(s.name)}),
      x: x,
      y: y
    }
  end

  defp card(s, note, pic, starred, {x, y}) do
    %{
      key: s.key,
      id: to_string(s.id),
      tid: note.id,
      name: to_string(s.name),
      href: s.href,
      kind: Model.left_kind(s),
      hollow: Model.has_jobs?(s),
      star: MapSet.member?(starred, to_string(s.id)),
      new: s.unread == :report,
      now: blank(s.now),
      word: s |> Model.state_word() |> elem(1),
      cost: Model.money(s.cost),
      pic: pic,
      color: note.color,
      x: x,
      y: y
    }
  end

  @doc "A topic's colour, stable for its id (the table's strings and stripes): `hsl(h 55% 62%)`."
  def color(tid), do: "hsl(#{:erlang.phash2(to_string(tid), 360)} 55% 62%)"

  @doc "Search text of an item (lowercase), matched by the table's find box."
  def q(%{name: n} = item), do: String.downcase(n <> " " <> (Map.get(item, :now) || ""))

  defp blank(nil), do: nil
  defp blank(s), do: if(String.trim(to_string(s)) == "", do: nil, else: to_string(s))
end
