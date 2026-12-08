defmodule PoliankaWeb.SessionLive.Pending do
  @moduledoc """
  Pending composer bubbles: sending, resend, restore after reload, dropped once their stored row is on the page.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.Model
  alias PoliankaWeb.SessionLive.MsgStatus
  alias PoliankaWeb.SessionLive.Transcript
  import PoliankaWeb.Components.Data, only: [g: 2]

  # the session's queued/sent commands (the composer's queue); a bubble's state is its projected
  # message_status row (MsgStatus), one per message whatever the command's status
  def load_cmds(socket, sync? \\ true) do
    case Data.read(:commands, [socket.assigns.nid]) do
      {:ok, cs} when is_list(cs) -> socket |> assign(cmds: cs) |> then(&if(sync?, do: sync_pending(&1), else: &1))
      _ -> socket
    end
  end

  # the same read off the LiveView process (the page renders while it loads; result in SessionLive handle_async :cmds)
  def load_cmds_async(socket) do
    nid = socket.assigns.nid
    start_async(socket, :cmds, fn -> {nid, Data.read(:commands, [nid])} end)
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

  # moved?: rows new to the page landed below. A delivered or read message is stored before them, so its bubble
  # (the container sits below the transcript) would show it after rows written later: it goes, its row is in
  # the transcript where it is stored (or above the loaded window).
  def clear_pending(socket, entries, moved? \\ false) do
    # a stored row is the bubble's message when it carries the bubble's command id (Model.row_is_bubble?)
    users = for e <- entries, to_string(g(e, :kind)) == "user", do: e
    socket = remember_shown(socket, users)

    pend = socket.assigns[:pending] || []

    {gone, pending} =
      Enum.split_with(pend, fn p ->
        Enum.any?(users, &Model.row_is_bubble?(p, &1)) or
          (moved? and (Map.get(p, :state) in [:delivered, :read] or MsgStatus.state(socket, p) in [:delivered, :read]))
      end)

    drop(socket, pending, gone)
  end

  # after a rebuild of the page in stored order (transcript.ex) the bubbles still in flight stay in their container.
  # A delivered or read bubble still pending here has no matching row in the rebuilt page (its row lies outside the
  # newest window or does not match by command id), so it is dropped, not re-placed below the newer rows.
  def reinsert(socket) do
    {done, live} = Enum.split_with(socket.assigns[:pending] || [], &(Map.get(&1, :state) in [:delivered, :read]))
    drop(socket, live, done)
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
    socket = assign(socket, pending: pending)

    if gone != [],
      do: push_event(socket, "pend_done", %{nid: socket.assigns.nid, idems: Enum.map(gone, & &1.idem)}),
      else: socket
  end

  # Bubbles are not transcript rows: they render from @pending in their own container below the transcript
  # (session_live.ex), keyed by idem. A stored row always keeps its own DOM id, so a row can never be shown under
  # a bubble's id (the old adoption alias put an already shown row at the bottom a second time). A bubble whose
  # command already has a row on the page is never rendered (visible/2), so a message shows once at any moment.
  def visible(pending, row_cmds) do
    for p <- pending || [],
        is_binary(p[:text]) and p[:text] != "",
        not (is_binary(p[:cid]) and Map.has_key?(row_cmds || %{}, Model.base_cmd(p.cid))),
        do: p
  end

  # a send the hub has not recorded yet is sent again at most this often (same idem key, so a
  # recorded one is not doubled)
  @max_retries 2

  # 87: a send runs through here; pending bubbles carry a state (:sending, :failed, :unconfirmed) and the
  # failed/unconfirmed ones get Resend (same idem key, so a send that did land is not duplicated)
  def do_send(socket, text, idem, mode, p) do
    # the send's clock starts before the act: jcode writes the user row while it acknowledges, so a slow ack
    # stamps the row earlier than an ack-time clock would, and the bubble would never match it
    at = System.system_time(:millisecond)

    images? = PoliankaWeb.Uploads.any?(p)

    sent =
      if images?,
        do: PoliankaWeb.Uploads.send(socket.assigns.nid, text, p, mode: mode, idem_key: idem),
        else: Data.act(:send, [socket.assigns.nid, text, [mode: mode, idem_key: idem]])

    sent_result(socket, sent, %{text: text, idem: idem, mode: mode, at: at, images?: images?})
  end

  defp sent_result(socket, sent, %{text: text, idem: idem, mode: mode, at: at, images?: images?}) do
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

      # the page waited past its cap, but the write runs on in its task and the hub may still record it: queued,
      # not refused (a refusal would put the text back beside a message that lands)
      {:error, :still_running} ->
        {:ok, queue_unsent(socket, text, idem, mode, at)}

      # the topic call timed out: the hub may well have recorded it (12-08: "Not sent (timeout)" four times, and four
      # copies of one message delivered), so it is queued and checked, never refused. An image send is not sent
      # again from here (the retry has the text only): a check that finds no row leaves it for Resend.
      {:error, :timeout} when images? ->
        {:ok,
         socket
         |> put_pending(%{idem: idem, cid: nil, text: text, mode: mode, state: :queued, at: at})
         |> schedule_check(idem)}

      {:error, :timeout} ->
        {:ok, queue_unsent(socket, text, idem, mode, at)}

      {:error, r} ->
        {:error, r, socket}
    end
  end

  @doc false
  def queue_unsent(socket, text, idem, mode, at) do
    socket
    |> put_pending(%{idem: idem, cid: nil, text: text, mode: mode, state: :queued, at: at, retries: 0})
    |> schedule_check(idem)
  end

  # the hub never recorded the send: the same send again under its idem key (a command already recorded under that
  # key answers with the stored one, so a retry cannot make a second message)
  @doc false
  def retry_unsent(socket, it) do
    base = %{idem: it.idem, retries: Map.get(it, :retries, 0) + 1}

    case Data.act(:send, [socket.assigns.nid, it.text, [mode: it.mode, idem_key: it.idem]]) do
      {:ok, cid} ->
        socket
        |> put_pending(Map.merge(base, %{cid: (is_binary(cid) && cid) || nil, state: :sending}))
        |> schedule_check(it.idem)

      {:error, :still_running} ->
        socket |> put_pending(Map.put(base, :state, :queued)) |> schedule_check(it.idem)

      {:error, _} ->
        put_pending(socket, Map.put(base, :state, :failed))
    end
  end

  def put_pending(socket, item) do
    pend = socket.assigns[:pending] || []

    pend =
      if Enum.any?(pend, &(&1.idem == item.idem)),
        do: Enum.map(pend, &if(&1.idem == item.idem, do: Map.merge(&1, item), else: &1)),
        else: pend ++ [item]

    assign(socket, pending: pend)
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

  @doc false
  def recheck(socket, _nid, _idem, nil), do: socket

  @doc false
  def recheck(socket, nid, idem, it) do
    st = check_state(socket, it)
    # still on its way (target restarting, queued behind a turn): keep checking so the bubble converges
    if st in @in_flight, do: Process.send_after(self(), {:pend_check, nid, idem}, min(Model.pend_ms(), 5_000))

    # a queued send the hub never recorded is sent again, up to @max_retries times; then it is Resend's
    if st == :failed and Map.has_key?(it, :retries) and it.retries < @max_retries,
      do: retry_unsent(socket, it),
      else: put_pending(socket, %{idem: idem, state: st})
  end
end
