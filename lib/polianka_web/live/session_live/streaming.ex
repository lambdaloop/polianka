defmodule PoliankaWeb.SessionLive.Streaming do
  @moduledoc """
  Live text chunks and live tool rows of the in-flight message.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.SessionLive.{Components, LiveText, LiveTools, Model, Order, Transcript}
  import PoliankaWeb.Components.Data, only: [g: 2]

  @wait_ms 400
  @wait_max 10

  def live_tool(socket, []), do: socket

  def live_tool(socket, rows) do
    socket = assign(socket, live_tools: LiveTools.track(socket.assigns[:live_tools], rows))
    Transcript.apply_page(socket, {:ok, %{entries: rows, cursor: socket.assigns.cursor}})
  end

  def on_stream(socket, ev) do
    case g(ev, :ev) || g(ev, :kind) do
      "text_delta" ->
        live_add(socket, to_string(g(ev, :text) || ""))

      k when k in ["text_done", "turn_done", "turn_stopped", "turn_failed", "end", "done", :end, :done] ->
        live_done(socket)

      _ ->
        socket
    end
  end

  @doc false
  def live_add(socket, ""), do: socket

  def live_add(socket, t) do
    socket = if socket.assigns[:live] == :done, do: live_clear(socket), else: ensure_live(socket)
    # where this draft began: a committed assistant entry past it replaces the draft (no double message)
    socket = if socket.assigns[:live] != :on, do: assign(socket, live_top: socket.assigns[:top]), else: socket
    seq = System.unique_integer([:positive, :monotonic])

    if socket.assigns[:live] != :on and connected?(socket),
      do: Process.send_after(self(), {:live_tick, socket.assigns.nid}, 5_000)

    socket
    |> stream_insert(:live, %{id: "lc#{seq}", t: t})
    |> assign(
      live: :on,
      live_ms: Model.live_now_ms(),
      live_stalled: false,
      partial: nil,
      live_len: (socket.assigns[:live_len] || 0) + byte_size(t)
    )
  end

  # a chunk at byte offset `o` of the current message: drop the part a replay already showed (no doubled text)
  def live_chunk(socket, o, t) do
    have = if socket.assigns[:live] == :on, do: socket.assigns[:live_len] || 0, else: 0
    skip = have - o

    cond do
      skip <= 0 -> live_add(socket, t)
      skip >= byte_size(t) -> socket
      true -> live_add(socket, binary_part(t, skip, byte_size(t) - skip))
    end
  end

  @doc false
  def live_clear(socket) do
    socket
    |> ensure_live()
    |> stream(:live, [], reset: true)
    |> assign(live: nil, live_stalled: false, live_top: nil, partial: nil, live_len: 0)
  end

  def live_done(socket) do
    if socket.assigns[:live] == :on do
      socket = socket |> assign(live: :done, live_stalled: false) |> Transcript.load_latest()
      live_settle(socket, 1)
    else
      # a second :done (text_done then turn/message_end) loads the committed entry: drop the draft with it
      socket |> Transcript.load_latest() |> live_settle(@wait_max)
    end
  end

  def live_wait(socket, n) do
    if socket.assigns[:live] == :done, do: socket |> Transcript.load_latest() |> live_settle(n + 1), else: socket
  end

  # a committed assistant entry landed past where the draft began (the page cursor applied it): the draft is a copy now
  def live_landed(socket) do
    if socket.assigns[:live] in [:on, :done] and landed?(socket), do: live_clear(socket), else: socket
  end

  # the committed entry is in (the newest ord moved past where it was when the message ended): drop the copy
  def live_settle(socket, n) do
    cond do
      socket.assigns[:live] not in [:on, :done] ->
        socket

      landed?(socket) ->
        live_clear(socket)

      socket.assigns[:live] == :on ->
        socket

      n > @wait_max ->
        live_clear(socket)

      true ->
        if connected?(socket), do: Process.send_after(self(), {:live_wait, socket.assigns.nid, n}, @wait_ms)
        socket
    end
  end

  defp landed?(socket) do
    top0 = socket.assigns[:live_top]
    atop = socket.assigns[:atop]
    atop != nil and (top0 == nil or atop > top0)
  end

  def live_tick(socket) do
    if socket.assigns[:live] == :on do
      Process.send_after(self(), {:live_tick, socket.assigns.nid}, 5_000)
      stalled = Model.live_now_ms() - (socket.assigns[:live_ms] || 0) > Model.stall_ms()
      if stalled != socket.assigns[:live_stalled], do: assign(socket, live_stalled: stalled), else: socket
    else
      socket
    end
  end

  # reconnect / open mid-turn: the text so far comes back in one chunk (H3, 130)
  def live_replay(socket) do
    with true <- connected?(socket), {t, :on} <- LiveText.get(socket.assigns.nid) do
      # reply already committed in the window: a replayed draft repeating it would show twice, at the bottom
      if String.trim(t) in (socket.assigns[:atexts] || []),
        do: live_clear(socket),
        else: socket |> live_clear() |> live_add(t)
    else
      _ -> socket
    end
  end

  # a page from before a hot load has no :live stream yet
  defp ensure_live(socket) do
    if Map.has_key?(socket.assigns[:streams] || %{}, :live), do: socket, else: stream(socket, :live, [])
  end

  # live text arrives coalesced on "live:<nid>" (LiveText); the raw sources ({:stream, nid, ev} on "node:",
  # {:ext_stream, ...} on "stream:<tid>", which a page from before a hot load may still get) are LiveText's.
  def info({:live, nid, :chunk, t}, socket) when is_binary(t), do: mine(socket, nid, &live_add(&1, t))

  def info({:live, nid, :chunk, o, t}, socket) when is_binary(t) and is_integer(o),
    do: mine(socket, nid, &live_chunk(&1, o, t))

  def info({:live, nid, :reset}, socket), do: mine(socket, nid, &live_clear/1)
  def info({:live, nid, :done}, socket), do: mine(socket, nid, &live_done/1)
  def info({:live_wait, nid, n}, socket), do: mine(socket, nid, &live_wait(&1, n))
  def info({:live_tick, nid}, socket), do: mine(socket, nid, &live_tick/1)
  # a thinking block's one-line summary landed (ThinkSum): the page swaps it into the row's summary
  def info({:think_sum, key, line}, socket), do: push_event(socket, "think_sum", %{key: key, line: line})
  # legacy shape without a node id: only this page's own Session.Server sends it
  def info({:stream, %{} = ev}, socket), do: on_stream(socket, ev)
  # live tool rows (I11): a running row shows; a finished call adds none (its stored rows come from the store)
  def info({:stream, nid, %{"ev" => _} = ev}, %{assigns: %{nid: nid}} = socket) do
    LiveTools.arm_settle(ev)
    live_tool(socket, LiveTools.entries(nid, Model.topic_id(socket.assigns.node), ev))
  end

  def info({:stream, _, _}, socket), do: socket
  def info({:ext_stream, _, _}, socket), do: socket

  # a finished call's running row goes if the store still lacks it 30 s after the call finished,
  # since a refresh would not show it either
  def info({:tool_settle, cid}, socket) do
    case socket.assigns[:live_tools] do
      %{^cid => _} = live ->
        dom = Components.entry_dom_id(%{"entry_id" => "tc:" <> cid})

        socket
        |> assign(live_tools: Map.delete(live, cid))
        |> stream_delete_by_dom_id(:entries, dom)
        |> Order.forget(dom)

      _ ->
        socket
    end
  end

  defp mine(socket, nid, f), do: if(nid == socket.assigns.nid, do: f.(socket), else: socket)
end
