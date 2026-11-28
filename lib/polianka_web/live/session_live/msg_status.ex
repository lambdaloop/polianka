defmodule PoliankaWeb.SessionLive.MsgStatus do
  @moduledoc """
  The session page's bubble state: one projected `message_status` row per command (`Polianka.Bubble` reads it).
  `load/1` fetches the rows of the commands the page shows, `state/2` is a pending bubble's state.
  A bubble knows its command id (`cid`); one restored from the browser has only its idem key, which `load/1`
  resolves to the command id once.
  """
  alias Polianka.Bubble
  alias PoliankaWeb.Components.Data

  @doc "The bubble state of pending item `it`: from its row, nil while the page has none."
  def state(socket, it) do
    case row(socket, it) do
      nil -> nil
      r -> Bubble.status(r)
    end
  end

  @doc "The projected row of pending item `it` (nil = none known)."
  def row(socket, it) do
    with %{} = ms <- socket.assigns[:msg_status], cid when is_binary(cid) <- it[:cid], do: Map.get(ms, cid)
  end

  @doc "Assign `msg_status` (command id => row) for the queue's commands and the pending bubbles."
  def load(socket) do
    socket = resolve(socket)
    ids = Enum.map(socket.assigns[:cmds] || [], & &1["id"]) ++ Enum.map(socket.assigns[:pending] || [], & &1[:cid])
    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    case if(ids == [], do: {:ok, []}, else: Data.read(:message_status, [socket.assigns.nid, [ids: ids]])) do
      {:ok, rows} -> Phoenix.Component.assign(socket, msg_status: Map.new(rows, &{&1["cmd_id"], &1}))
      _ -> socket
    end
  end

  @doc "Resolve the command ids of the pending bubbles restored from the browser (they know only their idem key)."
  def resolve(socket) do
    pend = socket.assigns[:pending] || []

    case for(p <- pend, is_nil(p[:cid]), do: p.idem) do
      [] ->
        socket

      idems ->
        case Data.read(:commands, [socket.assigns.nid, [status: ["all"], ids: idems]]) do
          {:ok, cs} when is_list(cs) ->
            by_idem = Map.new(cs, &{&1["idem_key"], &1["id"]})

            Phoenix.Component.assign(socket,
              pending: Enum.map(pend, &if(is_nil(&1[:cid]), do: Map.put(&1, :cid, by_idem[&1.idem]), else: &1))
            )

          _ ->
            socket
        end
    end
  end
end
