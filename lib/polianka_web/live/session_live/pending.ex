defmodule PoliankaWeb.SessionLive.Pending do
  @moduledoc """
  Pending composer bubbles: sending, resend, restore after reload, adoption by the confirming user row.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.Model
  alias PoliankaWeb.SessionLive.MsgStatus
  alias PoliankaWeb.SessionLive.Transcript
  import PoliankaWeb.Components.Data, only: [g: 2]
  import PoliankaWeb.SessionLive.Components, only: [entry_dom_id: 1]

  @max_dom 1000

  # the session's queued/sent commands (the composer's queue); a bubble's state is its projected
  # message_status row (MsgStatus), one per message whatever the command's status
  def load_cmds(socket, sync? \\ true) do
    case Data.read(:commands, [socket.assigns.nid]) do
      {:ok, cs} when is_list(cs) -> socket |> assign(cmds: cs) |> then(&if(sync?, do: sync_pending(&1), else: &1))
      _ -> socket
    end
  end

  # load the rows and give every pending bubble the state of its row (a row never moves backwards)
  def sync_pending(socket) do
    socket = MsgStatus.load(socket)
    # the projected state of each bubble, read before anything is inserted: a bubble dropped as shown is never
    # re-inserted (an insert and a delete of one DOM id in the same render leave the element on the page)
    states = Map.new(socket.assigns[:pending] || [], fn p -> {p.idem, MsgStatus.state(socket, p)} end)
    socket = drop_shown(socket, states)

    Enum.reduce(socket.assigns[:pending] || [], socket, fn p, s ->
      case Map.get(states, p.idem) do
        nil -> s
        st -> if st == Map.get(p, :state), do: s, else: put_pending(s, %{idem: p.idem, cid: p[:cid], state: st})
      end
    end)
  end

  # the restored bubbles still pending take the state of their projected row
  def restore_settle(socket, idems) do
    left = MapSet.new(socket.assigns.pending, & &1.idem)
    socket = if MapSet.size(idems) > 0, do: socket |> load_cmds(false) |> MsgStatus.load(), else: socket
    items = for it <- socket.assigns.pending, MapSet.member?(left, it.idem), MapSet.member?(idems, it.idem), do: it
    # the hub delivered it: the session has it and its row comes with the transcript, where it belongs;
    # a bubble at the bottom would only repeat an old message (also when the transcript read timed out)
    {done, items} = Enum.split_with(items, &(MsgStatus.state(socket, &1) in [:delivered, :read]))
    done_ids = MapSet.new(done, & &1.idem)
    socket = assign(socket, pending: Enum.reject(socket.assigns.pending, &MapSet.member?(done_ids, &1.idem)))

    socket =
      if done != [],
        do: push_event(socket, "pend_done", %{nid: socket.assigns.nid, idems: Enum.map(done, & &1.idem)}),
        else: socket

    Enum.reduce(items, socket, &restore_bubble/2)
  end

  # no row for it: the send never reached the hub, so it is not sent (Resend)
  defp restore_bubble(it, s) do
    st = if MsgStatus.row(s, it), do: MsgStatus.state(s, it), else: :failed
    if connected?(s) and st != :failed, do: Process.send_after(self(), {:pend_check, s.assigns.nid, it.idem}, 5_000)
    put_pending(s, Map.put(it, :state, st))
  end

  # a failed or expired message is a command that ended: Resend sends that same command again under its id
  # (one message, one id); a send that never reached the hub goes out again with its idem key
  def resend_pending(socket, it) do
    case {MsgStatus.row(socket, it), it[:cid]} do
      {%{"topic" => tid}, cid} when is_binary(tid) and is_binary(cid) ->
        case Data.act(:retry_command, [cid, [topic: tid]]) do
          {:ok, ncid} when is_binary(ncid) ->
            socket
            |> put_pending(%{idem: it.idem, cid: ncid, state: :sending, at: System.system_time(:millisecond)})
            |> assign(send_error: nil)
            |> schedule_check(it.idem)

          _ ->
            err(socket, "Couldn't resend the command, try again.")
        end

      _ ->
        case do_send(socket, it.text, it.idem, Map.get(it, :mode, :send), %{}) do
          {:ok, socket} ->
            assign(socket, send_error: nil)

          {:error, r, socket} ->
            socket |> put_pending(%{idem: it.idem, state: :failed}) |> err("Not sent (#{Model.fmt(r)}).")
        end
    end
  end

  def clear_pending(socket, entries) do
    # a stored row is the bubble's message when it carries the bubble's command id (Model.row_is_bubble?)
    users = for e <- entries, to_string(g(e, :kind)) == "user", do: e
    socket = remember_shown(socket, users)

    pend = socket.assigns[:pending] || []

    {gone, pending} =
      Enum.split_with(pend, fn p -> Enum.any?(users, &Model.row_is_bubble?(p, &1)) end)

    drop(socket, pending, gone)
  end

  # after a rebuild of the page in stored order (transcript.ex) the bubbles still in flight go back to the bottom.
  # A delivered or read bubble still pending here has no matching row in the rebuilt page (its row lies outside the
  # newest window or does not match by command id), so it is dropped, not re-placed below the newer rows.
  def reinsert(socket) do
    {done, live} = Enum.split_with(socket.assigns[:pending] || [], &(Map.get(&1, :state) in [:delivered, :read]))
    socket = drop(socket, live, done)
    Enum.reduce(live, socket, &put_pending(&2, &1))
  end

  # a bubble the hub reports delivered or read is the message whose row the page already shows, by command id or
  # text, even when the row came first and the bubble's state arrived later (the row missed the clock check then)
  defp drop_shown(socket, states) do
    shown = socket.assigns[:shown_users] || []

    {gone, pending} =
      Enum.split_with(socket.assigns[:pending] || [], fn p ->
        Map.get(states, p.idem) in [:delivered, :read] and Enum.any?(shown, &shown_match?(p, &1))
      end)

    drop(socket, pending, gone)
  end

  defp shown_match?(p, u) do
    (is_binary(p[:cid]) and u.cmd != nil and Model.base_cmd(p.cid) == u.cmd) or
      (u.text != "" and u.text == String.trim(to_string(p[:text] || "")))
  end

  # the page's latest user rows (by command id and text), kept for drop_shown
  defp remember_shown(socket, users) do
    rows =
      for e <- users,
          do: %{cmd: Model.row_cmd(e), text: String.trim(to_string(g(e, :text) || g(g(e, :body) || %{}, :text)))}

    assign(socket, shown_users: Enum.take(rows ++ (socket.assigns[:shown_users] || []), 50))
  end

  defp drop(socket, pending, gone) do
    adopted = Map.values(socket.assigns[:pend_alias] || %{})

    socket =
      gone
      |> Enum.reject(&(Model.pend_dom(&1.idem) in adopted))
      |> Enum.reduce(assign(socket, pending: pending), &stream_delete_by_dom_id(&2, :entries, Model.pend_dom(&1.idem)))

    if gone != [],
      do: push_event(socket, "pend_done", %{nid: socket.assigns.nid, idems: Enum.map(gone, & &1.idem)}),
      else: socket
  end

  # Seamless pending -> delivered: the pending bubble is a stream row ("e-pend-<idem>"); the user row
  # that confirms it takes over that DOM id, so LiveView patches the same node in place (only the
  # status mark changes: "sending…" -> the time) instead of removing one bubble and adding another.
  # The alias (real row dom id -> pending dom id) keeps later re-inserts of that row on the same node.
  # Only a row new to the page is adopted, and only by a send made from this page (it has :at): a row
  # already shown (a refresh re-reads the last page) or a bubble restored from the browser after a reload
  # would move an old message onto the bottom bubble, so it showed twice, out of order. Those bubbles are
  # just cleared (clear_pending) and the row stays where it is.
  def adopt_pending(entries, socket, before) do
    pend = socket.assigns[:pending] || []
    alias0 = socket.assigns[:pend_alias] || %{}

    # a bubble keeps its place only while it is still the newest row: rows shown after it (the agent kept
    # working before it took the steer in) or landing in this batch ahead of the user row put the stored
    # position below them, so the bubble is dropped and the row shows where it is stored
    vis0 = socket.assigns[:vis_n] || 0
    vis1 = vis0 + Enum.count(entries, &Model.new_row?(&1, before))
    socket = assign(socket, vis_n: vis1)

    {out, {alias1, _used, extra, _tail}} =
      Enum.map_reduce(entries, {alias0, MapSet.new(), [], false}, fn e, {al, used, extra, tail} ->
        nat = entry_dom_id(e)
        kind = to_string(g(e, :kind))
        tail2 = tail or Model.new_row?(e, before)

        cond do
          kind != "user" -> {e, {al, used, extra, tail2}}
          d = al[nat] -> {Map.put(e, :_dom, d), {al, used, extra, tail}}
          MapSet.member?(before, Model.entry_key(e)) -> {e, {al, used, extra, tail}}
          true -> adopt_row(e, nat, {pend, vis0}, {al, used, extra, tail})
        end
      end)

    socket = Enum.reduce(extra, assign(socket, pend_alias: alias1), &stream_delete_by_dom_id(&2, :entries, &1))
    {out, socket}
  end

  defp adopt_row(e, nat, {pend, vis0}, {al, used, extra, tail}) do
    hits =
      Enum.filter(pend, fn p ->
        is_integer(p[:at]) and not tail and vis0 <= (p[:vis_n] || 0) and not MapSet.member?(used, p.idem) and
          Model.row_is_bubble?(p, e)
      end)

    case hits do
      [] ->
        {e, {al, used, extra, tail}}

      [h | rest] ->
        # jcode joins messages queued while busy into one row: the first bubble becomes it, the rest go
        used = Enum.reduce(hits, used, &MapSet.put(&2, &1.idem))

        {Map.put(e, :_dom, Model.pend_dom(h.idem)),
         {Map.put(al, nat, Model.pend_dom(h.idem)), used, extra ++ Enum.map(rest, &Model.pend_dom(&1.idem)), tail}}
    end
  end

  # 87: a send runs through here; pending bubbles carry a state (:sending, :failed, :unconfirmed) and the
  # failed/unconfirmed ones get Resend (same idem key, so a send that did land is not duplicated)
  def do_send(socket, text, idem, mode, p) do
    # the send's clock starts before the act: jcode writes the user row while it acknowledges, so a slow ack
    # stamps the row earlier than an ack-time clock would, and the bubble would never match it
    at = System.system_time(:millisecond)

    sent =
      if PoliankaWeb.Uploads.any?(p),
        do: PoliankaWeb.Uploads.send(socket.assigns.nid, text, p, mode: mode, idem_key: idem),
        else: Data.act(:send, [socket.assigns.nid, text, [mode: mode, idem_key: idem]])

    case sent do
      {:ok, cid} ->
        if connected?(socket), do: Process.send_after(self(), {:pend_check, socket.assigns.nid, idem}, Model.pend_ms())

        {:ok,
         put_pending(socket, %{
           idem: idem,
           cid: (is_binary(cid) && cid) || nil,
           text: text,
           mode: mode,
           state: :sending,
           at: at
         })}

      {:error, r} ->
        {:error, r, socket}
    end
  end

  def put_pending(socket, item) do
    pend = socket.assigns[:pending] || []

    pend =
      if Enum.any?(pend, &(&1.idem == item.idem)),
        do: Enum.map(pend, &if(&1.idem == item.idem, do: Map.merge(&1, item), else: &1)),
        else: pend ++ [Map.put_new(item, :vis_n, socket.assigns[:vis_n] || 0)]

    socket = assign(socket, pending: pend)

    case Enum.find(pend, &(&1.idem == item.idem)) do
      %{text: t} = p when is_binary(t) and t != "" ->
        stream_insert(socket, :entries, Model.pend_row(p), limit: -@max_dom)

      _ ->
        socket
    end
  end

  # no row for a send the page made: the command never reached the log, Resend sends it again
  def check_state(socket, it), do: if(MsgStatus.row(socket, it), do: Model.pend_state(it), else: :failed)

  defp schedule_check(socket, idem) do
    if connected?(socket), do: Process.send_after(self(), {:pend_check, socket.assigns.nid, idem}, Model.pend_ms())
    socket
  end

  # the composer banner sits under the input, often off-screen: errors also raise a toast that stays until dismissed
  def err(socket, msg), do: socket |> assign(send_error: msg) |> push_event("toast", %{kind: "err", text: msg})

  @in_flight [:sending, :queued, :delivered, :restarting, :starting]

  # the send's timer fired: re-read, and keep checking while the bubble is still on its way
  def check(socket, nid, idem) do
    if nid == socket.assigns.nid and
         Enum.any?(socket.assigns[:pending] || [], &(&1.idem == idem and Model.pend_state(&1) in @in_flight)) do
      socket = socket |> Transcript.load_latest() |> load_cmds()
      recheck(socket, nid, idem, Enum.find(socket.assigns.pending, &(&1.idem == idem)))
    else
      socket
    end
  end

  defp recheck(socket, _nid, _idem, nil), do: socket

  defp recheck(socket, nid, idem, it) do
    st = check_state(socket, it)
    # still on its way (target restarting, queued behind a turn): keep checking so the bubble converges
    if st in @in_flight, do: Process.send_after(self(), {:pend_check, nid, idem}, min(Model.pend_ms(), 5_000))
    put_pending(socket, %{idem: idem, state: st})
  end
end
