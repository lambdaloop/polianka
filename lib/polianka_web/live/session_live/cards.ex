defmodule PoliankaWeb.SessionLive.Cards do
  @moduledoc "Inline transcript cards on the session page: windowing and merging into the entries stream."
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [stream_insert: 3]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.Read.Timeline

  def merge(socket, cards) do
    old = MapSet.new(socket.assigns.cards)
    lo = socket.assigns.card_lo

    socket =
      cards
      |> Enum.reject(&MapSet.member?(old, &1))
      |> Enum.filter(&in_window?(&1, lo))
      |> Enum.reduce(socket, &stream_insert(&2, :entries, &1))

    # only the window is kept on the socket
    assign(socket, cards: Enum.filter(cards, &in_window?(&1, lo)))
  end

  def in_window?(_c, :unloaded), do: false
  def in_window?(c, lo), do: Timeline.tkey(c.ts) >= lo or open_card?(c)

  defp open_card?(c), do: c._card == :ask and Timeline.status(c.row) == "open"

  # oldest loaded time: cards before it are not on the page (0 when the whole transcript is loaded)
  def card_lo(entries, cursor) do
    ts = for e <- entries, g(e, :kind) != "card", t = g(g(e, :body) || %{}, :ts) || g(e, :ts), do: Timeline.tkey(t)
    if cursor == nil or ts == [], do: 0, else: Enum.min(ts)
  end
end
