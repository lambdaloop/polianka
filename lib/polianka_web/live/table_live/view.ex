defmodule PoliankaWeb.TableLive.View do
  @moduledoc """
  The table's model, pure: one note per topic and one card per open session, each with its position.

  Built from the sidebar model (`@side`), the sidebar prefs (pictures, stars, the topic sentence) and the user's saved
  layout. Items Lili never moved get the default layout: topics in columns (each next topic goes under the shortest
  column), a topic's cards in two columns under its note. A card whose note was moved keeps its place relative to it.
  """

  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.Sidebar.Model
  alias PoliankaWeb.TableLive.Card

  @col_w 540
  @note_h 290
  @card_w 250
  @card_h 110
  @gap 90
  @default_cols 4

  @doc "`%{notes: [note], cards: [card], keys: MapSet of item ids}` for the sidebar model `side`."
  def build(side, prefs, layout, opts \\ []) do
    cols = Keyword.get(opts, :cols, @default_cols)

    ctx = %{
      prefs: prefs,
      starred: MapSet.new(Map.get(prefs, :starred, [])),
      layout: layout,
      own: Keyword.get(opts, :own, %{}),
      cards: Keyword.get(opts, :cards, %{}),
      starts: Keyword.get(opts, :starts, %{}),
      claims: Keyword.get(opts, :claims, %{}),
      names: names(side)
    }

    {topics, _heights} =
      side
      |> Enum.filter(&(&1[:kind] == "topic"))
      |> Enum.map_reduce(List.duplicate(0, cols), fn t, heights -> place(t, heights, ctx) end)

    notes = Enum.map(topics, &elem(&1, 0))
    cards = Enum.flat_map(topics, &elem(&1, 1))
    %{notes: notes, cards: cards, keys: MapSet.new(Enum.map(notes, & &1.key) ++ Enum.map(cards, & &1.key))}
  end

  defp place(t, heights, %{layout: layout} = ctx) do
    open = t.kids |> Model.flatten() |> Enum.reject(& &1.done)
    tid = to_string(t.id)
    starts = Map.get(ctx.starts, tid, [])
    {col, y0, heights} = slot(heights, length(open) + length(starts))
    view = PoliankaWeb.SidebarPrefs.topic_view(ctx.prefs, tid)
    {note, origin} = placed_note(t, tid, view, {open, starts}, layout, {col * @col_w, y0})
    {{note, kids(open, starts, note, origin, ctx, view.pic)}, heights}
  end

  defp kids(open, starts, note, origin, %{layout: layout} = ctx, pic) do
    cards = for {s, i} <- Enum.with_index(open), do: card(s, note, ctx, pic, Map.get(layout, s.key, at(origin, i)))

    pending =
      for {p, i} <- Enum.with_index(starts, length(open)),
          do: start(p, note, Map.get(layout, start_key(p), at(origin, i)))

    cards ++ pending
  end

  # cards of a moved note travel with it: their default place is relative to the note's actual one
  defp placed_note(t, tid, view, {open, starts}, layout, {cx, y0}) do
    {dx, dy} = def_note = {cx + (@card_w * 2 - 240) / 2, y0 / 1}
    note = note(t, tid, view, open, Map.get(layout, t.key, def_note))
    note = %{note | waiting: note.waiting ++ Enum.map(starts, &%{key: start_key(&1), name: "start " <> &1.name})}
    {note, {cx + note.x - dx, y0 + @note_h + note.y - dy}}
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

  defp card(s, note, ctx, pic, {x, y}) do
    d = Card.data(Map.get(ctx.cards, to_string(s.id)), ctx.names)
    own = Map.get(ctx.own, to_string(s.id)) || Card.pic(d)

    %{
      key: s.key,
      id: to_string(s.id),
      tid: note.id,
      name: to_string(s.name),
      href: s.href,
      kind: Model.left_kind(s),
      hollow: Model.has_jobs?(s),
      star: MapSet.member?(ctx.starred, to_string(s.id)),
      new: s.unread == :report,
      now: blank(s.now),
      word: s |> Model.state_word() |> elem(1),
      cost: Model.money(s.cost),
      pic: own,
      own: own != nil,
      topic_pic: pic,
      claim: Map.get(ctx.claims, to_string(s.id)),
      d: d,
      born: Card.ms(s[:created]),
      color: note.color,
      x: x,
      y: y
    }
  end

  # a session waiting for Lili's start card: a card that opens the card (Start / Edit / Cancel)
  defp start(p, note, {x, y}) do
    %{
      key: start_key(p),
      start: true,
      aid: p.aid,
      tid: note.id,
      name: p.name,
      take: p.take,
      pop: "/frag/start/#{p.aid}?topic=#{URI.encode_www_form(note.id)}",
      color: note.color,
      x: x,
      y: y
    }
  end

  defp start_key(p), do: "s:start-" <> p.aid

  @doc """
  The open start cards in a topic's `asks` rows, oldest first: `[%{aid, name, take}]`. Failed starts (Retry /
  Stop) and closed cards are left out.
  """
  def starts(rows) when is_list(rows) do
    for r <- rows,
        is_map(r),
        to_string(r["status"] || "open") == "open",
        r = Map.update(r, "access", nil, &jmap/1),
        Polianka.Projection.Inbox.start_card?(r),
        is_binary(r["id"]) and r["id"] =~ ~r/\A[A-Za-z0-9_.\-]{1,70}\z/ do
      %{
        aid: r["id"],
        name: to_string(r["access"]["session_name"] || "session"),
        take: r["takeaway"],
        at: r["created_at"]
      }
    end
    |> Enum.sort_by(&to_string(&1.at))
  end

  def starts(_), do: []

  defp jmap(v) when is_binary(v) do
    case JSON.decode(v) do
      {:ok, %{} = m} -> m
      _ -> nil
    end
  end

  defp jmap(v), do: v

  @doc """
  `%{session id => picture url}` from `session_cards` rows: the session's own picture (`hub_picture`) as a
  480px thumbnail. Rows without one, or with a blob that is not a sha256, are left out.
  """
  def own_pics(rows) when is_list(rows) do
    for r <- rows, is_map(r), url = own_pic(r), into: %{}, do: {to_string(Data.g(r, :sid)), url}
  end

  def own_pics(_), do: %{}

  defp own_pic(r) do
    with %{} = p <- Data.g(r, :picture),
         "sha256:" <> h when byte_size(h) == 64 <- Data.g(p, :blob),
         true <- Data.g(r, :sid) != nil and h =~ ~r/\A[0-9a-f]{64}\z/ do
      "/blob/" <> h <> "/d/thumb480"
    else
      _ -> nil
    end
  end

  @doc """
  `%{session id => picture url}` from a topic's `results` and `attachments`: the first image (or video
  poster) of each session's newest claim that has one. Superseded and retracted claims are skipped.
  """
  def figure_pics(results, attachments) when is_list(results) and is_list(attachments),
    do: Map.new(figures(results, attachments), fn {n, {url, _id}} -> {n, url} end)

  def figure_pics(_, _), do: %{}

  @doc """
  `%{session id => claim id}`: the claim each card's picture comes from (as `figure_pics/2`), else the
  session's newest live claim. The open card's picture and its "Newest claim" button open it.
  """
  def card_claims(results, attachments) when is_list(results) and is_list(attachments) do
    newest =
      for r <- live(results), Data.g(r, :id) not in [nil, ""], reduce: %{} do
        acc -> Map.put_new(acc, to_string(Data.g(r, :node)), to_string(Data.g(r, :id)))
      end

    figs = for {n, {_url, id}} <- figures(results, attachments), id != "", into: %{}, do: {n, id}
    Map.merge(newest, figs)
  end

  def card_claims(_, _), do: %{}

  defp live(results) do
    results
    |> Enum.filter(&(is_map(&1) and Data.g(&1, :node) != nil and live_claim?(&1)))
    |> Enum.sort_by(&to_string(Data.g(&1, :created_at) || ""), :desc)
  end

  defp figures(results, attachments) do
    imgs =
      attachments
      |> Enum.filter(&is_map/1)
      |> Enum.sort_by(&(Data.g(&1, :idx) || 0))
      |> Enum.reduce(%{}, fn a, acc ->
        case fig_url(a) do
          nil -> acc
          url -> Map.put_new(acc, Data.g(a, :post), url)
        end
      end)

    Enum.reduce(live(results), %{}, fn r, acc ->
      case Map.get(imgs, Data.g(r, :post)) do
        nil -> acc
        url -> Map.put_new(acc, to_string(Data.g(r, :node)), {url, to_string(Data.g(r, :id))})
      end
    end)
  end

  defp live_claim?(r), do: Data.g(r, :superseded_by) in [nil, ""] and Data.g(r, :status) != "retracted"

  defp fig_url(a) do
    blob =
      case Data.g(a, :kind) do
        "image" -> Data.g(a, :blob)
        _ -> Data.g(a, :preview_blob)
      end

    case blob do
      "sha256:" <> h -> hex_url(h)
      h when is_binary(h) -> hex_url(h)
      _ -> nil
    end
  end

  defp hex_url(h), do: if(h =~ ~r/\A[0-9a-f]{64}\z/, do: "/blob/" <> h <> "/d/thumb480")

  # session id => name, for related-session chips
  defp names(side) do
    for t <- side, t[:kind] == "topic", s <- Model.flatten(t.kids), into: %{}, do: {to_string(s.id), to_string(s.name)}
  end

  @doc "A topic's colour, stable for its id (the table's strings and stripes): `hsl(h 55% 62%)`."
  def color(tid), do: "hsl(#{:erlang.phash2(to_string(tid), 360)} 55% 62%)"

  @doc "Search text of an item (lowercase), matched by the table's find box."
  def q(%{name: n} = item) do
    d = Map.get(item, :d) || %{}
    String.downcase(Enum.join([n, Map.get(item, :now), d[:trying], d[:brief]] |> Enum.filter(&is_binary/1), " "))
  end

  defp blank(nil), do: nil
  defp blank(s), do: if(String.trim(to_string(s)) == "", do: nil, else: to_string(s))
end
