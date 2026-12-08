defmodule PoliankaWeb.SessionLive.Refresh do
  @moduledoc """
  Own-event bursts, trailing refresh, node/asks/transcript refresh and the header job badge.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.Folded
  alias PoliankaWeb.SessionLive.{Composer, Load, Model, Pending, Streaming, Transcript}
  import PoliankaWeb.Components.Data, only: [g: 2]

  @jobs_debounce_ms 1_000
  @page 100
  # Lili's rule: "delivered" shows as soon as the session runtime has the message (input.delivered,
  # published when the command is applied: accepted, steered or queued), never waiting for the
  # turn to start or the model's first token. The topic folded these events into message_status before
  # announcing them, so the page re-reads the rows of its pending bubbles.
  @status_events ~w(input.delivered turn.started input.received command.created command.result command.expired)

  # after a snapshot mount: only what is newer than the snapshot
  def resync(socket) do
    top = socket.assigns.top

    socket
    |> refresh_node()
    |> Transcript.apply_page(Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]), fn e ->
      top == nil or (g(e, :ord) || 0) > top
    end)
    |> Transcript.load_asks()
    |> Pending.load_cmds_async()
  end

  def on_events(socket, evs) do
    nid = socket.assigns.nid

    mine =
      Enum.filter(List.wrap(evs), fn e ->
        n = g(e, :node) || g(e, :nid)
        n == nil or to_string(n) == nid
      end)

    socket = if Enum.any?(List.wrap(evs), &Model.job_event?/1), do: schedule_jobs(socket), else: socket
    # a turn that ends while this page is open was seen: keep the sidebar mark off
    if Enum.any?(mine, &(to_string(g(&1, :type) || "") == "turn.ended")), do: PoliankaWeb.Unread.mark(nid)

    socket =
      cond do
        mine != [] -> own_refresh(socket, Model.refresh_flags(mine))
        Transcript.card_events?(socket, evs) -> Transcript.load_asks(socket)
        true -> socket
      end

    # after the transcript read: a bubble whose stored row that read just showed is already gone, and a bubble
    # re-inserted here would otherwise be deleted in the same patch, where the insert wins and it stays beside its row
    mark_delivered(socket, mine)
  end

  defp own_refresh(socket, fl) do
    cond do
      Model.ev_ms() == 0 -> do_own_refresh(socket, fl)
      socket.assigns[:ev_timer] -> own_refresh_due(socket, fl)
      true -> own_refresh_now(socket, fl)
    end
  end

  defp own_refresh_due(socket, fl),
    do: assign(socket, ev_due: true, ev_fl: Model.merge_flags(socket.assigns[:ev_fl], fl))

  defp own_refresh_now(socket, fl) do
    if connected?(socket), do: Process.send_after(self(), :ev_flush, Model.ev_ms())
    socket |> assign(ev_timer: connected?(socket), ev_due: false, ev_fl: nil) |> do_own_refresh(fl)
  end

  defp do_own_refresh(socket, fl) do
    socket = if fl.node, do: refresh_node(socket), else: socket
    socket = if fl.tx, do: Transcript.load_latest(socket), else: socket
    socket = if fl.asks, do: Transcript.load_asks(socket), else: socket
    Streaming.live_settle(socket, 0)
  end

  def ev_flush(socket) do
    if socket.assigns[:ev_due] do
      Process.send_after(self(), :ev_flush, Model.ev_ms())
      fl = socket.assigns[:ev_fl] || Model.refresh_flags([%{}])
      socket |> assign(ev_due: false, ev_fl: nil) |> do_own_refresh(fl)
    else
      assign(socket, ev_timer: false)
    end
  end

  defp mark_delivered(socket, evs) do
    if socket.assigns[:pending] not in [nil, []] and Enum.any?(evs, &(to_string(g(&1, :type)) in @status_events)),
      do: Pending.sync_pending(socket),
      else: socket
  end

  def refresh_node(socket) do
    case Data.read(:node, [socket.assigns.nid]) do
      {:ok, n} -> socket |> assign(node: n) |> Composer.stop_settle(n)
      _ -> socket
    end
  end

  defp schedule_jobs(socket) do
    if socket.assigns[:jobs_pending] do
      socket
    else
      Process.send_after(self(), :jobs_refresh, @jobs_debounce_ms)
      assign(socket, :jobs_pending, true)
    end
  end

  def refresh_jobs(socket) do
    if socket.assigns[:jobs_dlg] == nil and socket.assigns[:node] != nil,
      do: refresh_badge(socket),
      else: refresh_jobs_full(socket)
  end

  # no dialog open: only the badge, from the slim memoized topic read (Jobs.pop reads the whole topic)
  defp refresh_badge(socket) do
    node = socket.assigns.node
    tid = Model.topic_id(node)

    case tid && Load.job_badge(socket.assigns.nid, node, tid) do
      %{} = jb -> assign(socket, jb: jb, jobs: jb[:n] || socket.assigns[:jobs] || 0)
      _ -> socket
    end
  end

  defp refresh_jobs_full(socket) do
    case socket.assigns[:nid] && PoliankaWeb.Read.Jobs.pop(socket.assigns.nid) do
      {:ok, j} ->
        jb = j.badge
        jobs = (jb && jb.n) || socket.assigns[:jobs] || 0
        socket = assign(socket, jb: jb, jobs: jobs)

        if socket.assigns[:jobs_dlg],
          do: assign(socket, :jobs_dlg, %{jobs: j, now: PoliankaWeb.Read.Jobs.now_s()}),
          else: socket

      _ ->
        socket
    end
  end

  # table-driven asks/cards reload (Folded.live?), only when a table they derive from changed
  def info({:folded, _seq, tables, keys}, socket) do
    on = Model.truthy(g(socket.assigns.node, :is_root)) and Folded.live?(Model.topic_id(socket.assigns.node))
    wanted = ~w(asks ui_dialogs grill_drafts results ledger_entries inbox_items proposals)
    if on and Folded.touches_keys?(tables, keys, wanted), do: Transcript.load_asks(socket), else: socket
  end

  # row 68: the session is gone; back to its topic
  def info({:control_done, :delete_session, _nid}, socket) do
    n = socket.assigns[:node] || %{}
    tid = (is_map(n) && (n["topic"] || n[:topic])) || nil
    push_navigate(socket, to: if(is_binary(tid), do: "/t/#{tid}", else: "/"))
  end

  def info({:control_done, _op, _nid}, socket), do: socket |> assign(menu_open: false) |> refresh_node()

  def info({:late, nid, d}, %{assigns: %{nid: nid, node: node}} = socket) when not is_nil(node),
    do: assign(socket, Map.delete(Model.head_info(node, nid, d), :topic_online))

  def info({:late, _, _}, socket), do: socket

  def info({:root_asks, nid}, %{assigns: %{nid: nid, node: node}} = socket) when not is_nil(node),
    do: Transcript.load_asks(socket)

  def info({:root_asks, _}, socket), do: socket
end
