defmodule PoliankaWeb.SessionLive.Composer do
  @moduledoc """
  Composer events of the session page: send, resend, discard, restore after reload, edit a queued
  message, stop the turn. Each returns the new socket.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.{Model, MsgStatus, Pending}
  import PoliankaWeb.Components.Data, only: [g: 2]

  @page 100
  @in_flight [:sending, :delivered, :queued, :restarting, :starting]

  def event("send", p, socket), do: send_message(p, socket)
  def event("cmd_resend", %{"cid" => cid}, socket), do: cmd_resend(cid, socket)
  def event("resend", %{"idem" => idem}, socket), do: resend(idem, socket)
  def event("discard_pending", %{"idem" => idem}, socket), do: discard(idem, socket)
  def event("restore_pending", %{"items" => items}, socket) when is_list(items), do: restore(items, socket)
  def event("restore_pending", _p, socket), do: socket
  def event("edit_queued", _p, socket), do: edit_queued(socket)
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

  defp deliver(socket, text, idem, mode, p) do
    ev = %{nid: socket.assigns.nid, idem: idem}

    case Pending.do_send(socket, text, idem, mode, p) do
      {:ok, socket} ->
        socket |> assign(send_error: nil) |> push_event("sent", ev)

      {:error, :empty_message, socket} ->
        socket
        |> Pending.err("Nothing to send: the attachment isn't uploaded yet, wait for the ✓ and try again.")
        |> push_event("send_failed", ev)

      {:error, reason, socket} ->
        socket
        |> Pending.err("Not sent (#{Model.fmt(reason)}): your draft is kept, try again.")
        |> push_event("send_failed", ev)
    end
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
    |> stream_delete_by_dom_id(:entries, Model.pend_dom(idem))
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

  defp clear_queue(socket, q) do
    case Data.act(:clear_queue, [socket.assigns.nid]) do
      {:ok, _} ->
        idems = Enum.map(q, & &1.idem)
        socket = Enum.reduce(idems, socket, &stream_delete_by_dom_id(&2, :entries, Model.pend_dom(&1)))

        socket
        |> assign(pending: Enum.reject(socket.assigns.pending, &(&1.idem in idems)))
        |> push_event("pend_done", %{nid: socket.assigns.nid, idems: idems})
        |> push_event("edit_draft", %{nid: socket.assigns.nid, text: Enum.map_join(q, "\n\n", & &1.text)})

      {:error, r} ->
        Pending.err(socket, "Could not take the queued message back (#{Model.fmt(r)}).")
    end
  end

  defp abort(socket) do
    case Data.act(:abort, [socket.assigns.nid]) do
      {:ok, _} -> socket
      {:error, r} -> Pending.err(socket, "Stop failed (#{Model.fmt(r)}).")
    end
  end
end
