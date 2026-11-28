defmodule PoliankaWeb.Attention.Loose do
  @moduledoc """
  The Loose ends page model: open sessions Lili put time into and has not been back to.

  Input is the sidebar topic list (`PoliankaWeb.Sidebar.load/0`), her visit history (`PoliankaWeb.Visits`) and
  what she last typed (`Attention.Typed`). A session is a loose end when it is not complete, not marked "finished"
  by itself (those wait for her to complete them) and has been opened at least once. Order: not visited for a day
  or more first, then the time put in (a session she typed in counts 30 minutes extra), longest first.
  """
  alias PoliankaWeb.Attention.Typed
  alias PoliankaWeb.Sidebar.Model
  alias PoliankaWeb.Visits

  @day 86_400
  @typed_bonus 1_800

  @doc """
  `%{loose: [row], finished: [row], never: [row], topics: [%{id, name}]}`. `opts`: `:topic` (id or nil for all),
  `:now`, `:visits` (default the stored history), `:typed` (map nid => typed message, default read from the transcripts).
  """
  def build(side, opts \\ []) do
    now = opts[:now] || System.os_time(:second)
    visits = opts[:visits] || Visits.all()
    last = Visits.last_visits(visits)
    time = Visits.totals(visits)

    rows = for n <- open_nodes(side, opts[:topic]), do: row(n, last, time)
    {finished, rest} = Enum.split_with(rows, & &1.declared_done)
    {never, seen} = Enum.split_with(rest, &(&1.last == nil))
    typed = opts[:typed] || Typed.many(Enum.map(seen, & &1.id))
    seen = Enum.map(seen, &%{&1 | typed: typed[&1.id] != nil, typed_msg: typed[&1.id]})

    %{
      loose: rank(seen, now),
      finished: Enum.sort_by(finished, &(-(&1.last || 0))),
      never: Enum.sort_by(never, & &1.name),
      topics: for(t <- side, do: %{id: t.id, name: t.name})
    }
  end

  @doc "Order: stale (a day or more) first, then by time put in with typed above looked."
  def rank(rows, now) do
    Enum.sort_by(rows, fn r -> {if(stale?(r, now), do: 0, else: 1), -score(r), r.name} end)
  end

  def stale?(%{last: nil}, _), do: false
  def stale?(%{last: l}, now), do: now - l >= @day

  defp score(r), do: r.time + if(r.typed, do: @typed_bonus, else: 0)

  defp open_nodes(side, only) do
    for t <- side, only in [nil, "", "*", t.id], n <- Model.flatten(t.kids), n.kind == "session", not n.done do
      %{topic: t, node: n}
    end
  end

  defp row(%{topic: t, node: n}, last, time) do
    opened = if is_integer(n.opened) and n.opened > 0, do: div(n.opened, 1_000_000)
    seen = max_of(last[n.id], opened)

    %{
      id: n.id,
      name: n.name,
      topic: t.id,
      topic_name: t.name,
      href: n.href,
      last: seen,
      time: Map.get(time, n.id, 0),
      typed: false,
      typed_msg: nil,
      declared_done: n.declared_done,
      status: n.status,
      line: line(n)
    }
  end

  defp max_of(nil, b), do: b
  defp max_of(a, nil), do: a
  defp max_of(a, b), do: max(a, b)

  # the session's own status detail, else its state word
  defp line(%{now: now}) when is_binary(now) and now != "", do: now
  defp line(_), do: nil

  @doc "Add a status line from the report headline for rows without one (`headlines`: %{nid => text})."
  def with_headlines(rows, headlines), do: Enum.map(rows, &%{&1 | line: &1.line || headlines[&1.id]})

  @doc "Time since `last` as a short phrase: `just now`, `3 h ago`, `2 d ago`."
  def age(nil, _), do: "never opened"

  def age(last, now) do
    d = max(now - last, 0)

    cond do
      d < 3_600 -> "just now"
      d < @day -> "#{div(d, 3_600)} h ago"
      true -> "#{div(d, @day)} d ago"
    end
  end

  @doc "Expanded row: the session's next steps and what it left undone, from its newest turn report."
  def detail(nid), do: Polianka.Safe.run(:loose_detail, fn -> do_detail(nid) end, %{next: [], undone: []})

  defp do_detail(nid) do
    case PoliankaWeb.Read.Reports.reported(nid) do
      [r | _] ->
        v = PoliankaWeb.ReportCard.view(r)
        %{next: v.next, undone: v.not_done}

      _ ->
        %{next: [], undone: []}
    end
  end
end
