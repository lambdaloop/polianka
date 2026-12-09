defmodule PoliankaWeb.SessionLive.Order do
  @moduledoc """
  The transcript stream's DOM order, mirrored on the server (`assigns.order`: `[{dom_id, key}]`, oldest first).

  The client puts a new stream row at `at:`, an index into its children, and prunes the front after a row
  with a negative `limit`. The mirror follows the same rules, so the server knows every index. A row's key is
  its `ord`; a row without one (a card) takes the key of the row before it in the batch, or of the newest row
  shown. The list stays sorted by key, so a new row goes right after the last row at or below its key. A late
  row lands in place with no stream reset: the rows around it keep their DOM nodes and the scroll position.
  """
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [stream_delete_by_dom_id: 3, stream_insert: 4]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.SessionLive.Components

  @floor -1.0e18

  @doc "Stream-inserts display-ordered rows at their key position. A dom id already shown is updated in place."
  def insert(socket, entries, opts \\ []) do
    limit = Keyword.get(opts, :limit)
    order = socket.assigns[:order] || []

    {socket, order, _prev} =
      Enum.reduce(entries, {socket, order, last_key(order)}, fn e, {s, ord, prev} ->
        put_row(s, ord, prev, e, limit)
      end)

    assign(socket, order: order)
  end

  defp put_row(s, ord, prev, e, limit) do
    dom = Components.entry_dom_id(e)

    case {List.keyfind(ord, dom, 0), g(e, :ord)} do
      # shown, and its ord moved (a row stored at its position pushes this one down): the client moves a row
      # only when it is deleted and inserted again, so delete it and place it at its new key
      {{^dom, k}, o} when is_number(o) and o != k ->
        s = stream_delete_by_dom_id(s, :entries, dom)
        {at, ord} = ord |> List.keydelete(dom, 0) |> place(dom, o, limit)
        {stream_insert(s, :entries, e, stream_opts(at, limit)), ord, o}

      # shown: updated in place, it keeps its position
      {{^dom, k}, _} ->
        {stream_insert(s, :entries, e, []), ord, k}

      {nil, _} ->
        k = key(e, prev)
        {at, ord} = place(ord, dom, k, limit)
        {stream_insert(s, :entries, e, stream_opts(at, limit)), ord, k}
    end
  end

  @doc "Stream-inserts older rows at the top, oldest first. A dom id already shown is updated in place."
  def prepend(socket, entries) do
    order = socket.assigns[:order] || []

    {socket, order, _next} =
      entries
      |> Enum.reverse()
      |> Enum.reduce({socket, order, head_key(order)}, fn e, {s, ord, next} ->
        dom = Components.entry_dom_id(e)

        case List.keyfind(ord, dom, 0) do
          {^dom, k} ->
            {stream_insert(s, :entries, e, at: 0), ord, k}

          nil ->
            k = key(e, next)
            {stream_insert(s, :entries, e, at: 0), [{dom, k} | ord], k}
        end
      end)

    assign(socket, order: order)
  end

  @doc "Drops a row the stream deletes (the caller deletes it from the stream)."
  def forget(socket, dom) do
    assign(socket, order: List.keydelete(socket.assigns[:order] || [], dom, 0))
  end

  @doc "Where a new row with key `k` goes: `{at, order}`, with `at` nil when it appends. Pure."
  def place(order, dom, k, limit) do
    i = order |> Enum.take_while(fn {_, kk} -> kk <= k end) |> length()
    at = if i < length(order), do: i
    {at, order |> List.insert_at(i, {dom, k}) |> trim(limit)}
  end

  @doc "The key of a row: its `ord`, or `prev` (the row before it) when it has none."
  def key(e, prev) do
    case g(e, :ord) do
      o when is_number(o) -> o
      _ -> prev
    end
  end

  defp stream_opts(at, limit) do
    opts = if at, do: [at: at], else: []
    if limit, do: opts ++ [limit: limit], else: opts
  end

  # the client prunes the front once the list passes |limit| (a negative limit), after each new row
  defp trim(order, limit) when is_integer(limit) and limit < 0 do
    drop = length(order) + limit
    if drop > 0, do: Enum.drop(order, drop), else: order
  end

  defp trim(order, _limit), do: order

  defp last_key(order) do
    case List.last(order) do
      {_, k} -> k
      nil -> @floor
    end
  end

  defp head_key(order) do
    case order do
      [{_, k} | _] -> k
      [] -> @floor
    end
  end
end
