defmodule PoliankaWeb.SessionLive.Composer do
  @moduledoc """
  Composer events of the session page: send, resend, discard, restore after reload, edit a queued
  message, stop the turn. Each returns the new socket.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias Polianka.Records.Monitors
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.{Components, Model, MsgStatus, Pending}
  import PoliankaWeb.Components.Data, only: [g: 2]

  @page 100
  @stop_ui_ms 10_000
  @in_flight [:sending, :delivered, :queued, :restarting, :starting]

  def event("send", p, socket), do: send_message(p, socket)
  def event("cmd_resend", %{"cid" => cid}, socket), do: cmd_resend(cid, socket)
  def event("resend", %{"idem" => idem}, socket), do: resend(idem, socket)
  def event("discard_pending", %{"idem" => idem}, socket), do: discard(idem, socket)
  def event("restore_pending", %{"items" => items}, socket) when is_list(items), do: restore(items, socket)
  def event("restore_pending", _p, socket), do: socket
  def event("edit_queued", _p, socket), do: edit_queued(socket)
  def event("send_now", _p, socket), do: send_now(socket)
  def event("abort", _p, socket), do: abort(socket)

  defp send_message(p, socket) do
    text = to_string(p["text"] || "")
    idem = Model.present(p["idem"]) || "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    cond do
      String.trim(text) == "" and not PoliankaWeb.Uploads.any?(p) ->
        Pending.err(socket, "Nothing to send: type a message or attach a file.")

      Enum.any?(socket.assigns[:pending] || [], &(&1.idem == idem and Model.pend_state(&1) in @in_flight)) ->
        push_event(socket, "sent", %{nid: socket.assigns.nid, idem: idem})

      true ->
        deliver(socket, text, idem, mode(p["as"]), p)
    end
  end

  defp mode("steer"), do: :steer
  defp mode("follow_up"), do: :follow_up
  defp mode(_), do: :send

  # the draft is cleared (event "sent") only on an accepted send (DraftOnlyOnAccept); an answer that says refused
  # is a NeverRefused breach (the store takes every send, `Polianka.Records.Message.store_command/5`)
  defp deliver(socket, text, idem, mode, p) do
    ev = %{nid: socket.assigns.nid, idem: idem}
    Monitors.watch(["NeverRefused", "DraftOnlyOnAccept"])

    case Pending.do_send(socket, text, idem, mode, p) do
      {:ok, socket} ->
        socket |> assign(send_error: nil) |> push_event("sent", ev)

      {:error, :empty_message, socket} ->
        socket
        |> Pending.err("Nothing to send: the attachment isn't uploaded yet, wait for the ✓ and try again.")
        |> push_event("send_failed", ev)

      {:error, reason, socket} ->
        refused(socket.assigns.nid, idem, reason)

        socket
        |> Pending.err("Not sent (#{Model.fmt(reason)}): your draft is kept, try again.")
        |> push_event("send_failed", ev)
    end
  end

  defp refused(nid, idem, reason) do
    if String.contains?(String.downcase(Model.fmt(reason)), "refused"),
      do: Monitors.breach("NeverRefused", nil, %{node: nid, idem: idem, reason: Model.fmt(reason)})
  end

  # 87: Resend a failed / unconfirmed bubble with its own idem key
  defp cmd_resend(cid, socket) do
    case Enum.find(socket.assigns[:cmds] || [], &(&1["id"] == cid)) do
      %{"topic" => tid} ->
        case Data.act(:retry_command, [cid, [topic: tid]]) do
          {:ok, _} -> socket |> assign(send_error: nil) |> Pending.load_cmds()
          _ -> Pending.err(socket, "Couldn't resend the command, try again.")
        end

      _ ->
        socket
    end
  end

  defp resend(idem, socket) do
    case Enum.find(socket.assigns[:pending] || [], &(&1.idem == idem)) do
      nil -> socket
      it -> Pending.resend_pending(socket, it)
    end
  end

  defp discard(idem, socket) do
    pend = Enum.reject(socket.assigns[:pending] || [], &(&1.idem == idem))

    socket
    |> assign(pending: pend)
    |> push_event("pend_done", %{nid: socket.assigns.nid, idems: [idem]})
  end

  # 87 / 130: after a reload or reconnect the browser hands back what it sent but never saw in the
  # transcript; those already in show up as done, the rest come back as unconfirmed bubbles with Resend
  defp restore(items, socket) do
    items =
      for %{"idem" => i, "text" => t} = it <- Enum.take(items, 20),
          is_binary(i) and is_binary(t) and t != "",
          not Enum.any?(socket.assigns[:pending] || [], &(&1.idem == i)),
          do: Model.restore_item(it)

    # drop those already in the transcript first, then show the rest (no insert + delete in one diff)
    socket = assign(socket, pending: (socket.assigns[:pending] || []) ++ items)
    # a page row matches a restored bubble by its command id, which the browser does not have: resolve it first
    socket = if items != [], do: MsgStatus.resolve(socket), else: socket

    socket =
      case items != [] && Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]) do
        {:ok, page} -> Pending.clear_pending(socket, g(page, :entries) || [])
        _ -> socket
      end

    Pending.restore_settle(socket, MapSet.new(items, & &1.idem))
  end

  # the queued-message chip's Edit: drop the session's queue and put its text back in the box
  defp edit_queued(socket) do
    case Model.queued(socket.assigns[:pending]) do
      [] -> socket
      q -> clear_queue(socket, q)
    end
  end

  # Send now on an After-turn bubble: end the running turn and deliver the queued messages at once
  defp send_now(socket) do
    case Data.act(:send_now, [socket.assigns.nid]) do
      {:error, r} when r not in [:still_running, :timeout] -> Pending.err(socket, "Send now failed (#{Model.fmt(r)}).")
      _ -> socket
    end
  end

  defp clear_queue(socket, q) do
    case Data.act(:clear_queue, [socket.assigns.nid]) do
      {:ok, _} ->
        idems = Enum.map(q, & &1.idem)

        socket
        |> assign(pending: Enum.reject(socket.assigns.pending, &(&1.idem in idems)))
        |> push_event("pend_done", %{nid: socket.assigns.nid, idems: idems})
        |> push_event("edit_draft", %{nid: socket.assigns.nid, text: Enum.map_join(q, "\n\n", & &1.text)})

      {:error, r} ->
        Pending.err(socket, "Could not take the queued message back (#{Model.fmt(r)}).")
    end
  end

  # Stop shows "Stopping…" at once: the edge call runs off the render path (the click used to wait
  # up to 2 s for the reply before the page could change). The Stopping state ends after @stop_ui_ms
  # even if the turn has not, so the button goes back to Stop and can be pressed again.
  defp abort(socket) do
    nid = socket.assigns.nid
    Process.send_after(self(), {:stop_timeout, nid}, @stop_ui_ms)

    socket
    |> assign(:stop_nid, nid)
    |> start_async({:stop, nid}, fn -> Data.act(:abort, [nid]) end)
  end

  @doc "Result of the Stop call: a failure reverts the button and says why."
  def stop_done({:ok, {:ok, _}}, socket), do: socket
  def stop_done({:ok, {:error, r}}, socket), do: stop_failed(socket, r)
  def stop_done(_, socket), do: stop_failed(socket, :crashed)

  defp stop_failed(socket, r) do
    socket |> assign(:stop_nid, nil) |> Pending.err("Stop failed (#{Model.fmt(r)}).")
  end

  @doc "Ends the Stopping state once the node is no longer working, so a turn started right after a Stop is not shown as stopping."
  def stop_settle(socket, node) do
    if socket.assigns[:stop_nid] && not Components.working?(node),
      do: assign(socket, :stop_nid, nil),
      else: socket
  end

  @doc "Ends the Stopping state for `nid` if it is still the one shown."
  def stop_timeout(nid, socket) do
    if socket.assigns[:stop_nid] == nid, do: assign(socket, :stop_nid, nil), else: socket
  end
end
