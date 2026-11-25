defmodule PoliankaWeb.SessionLive.MsgStatus do
  @moduledoc """
  Flag `:message_status`: the session page's bubble state from the projected `message_status` rows
  instead of the hub commands. `load/1` fetches the rows of the commands the page knows, `pick/3` is
  what `SessionLive.cmd_state/2` looks at: `{:proj, state}` with the flag on (or no command: `{:proj, nil}`), else the hub command.
  """
  alias Polianka.{Bubble, Flags}
  alias PoliankaWeb.Components.Data

  @doc "The hub command `c` of a bubble (flag off), or `{:proj, state}` from the projected rows (flag on)."
  def pick(%{assigns: %{msg_status: %{} = ms} = a}, _c, it) do
    cid = it[:cid] || with %{"id" => id} <- find(a, it), do: id
    if is_binary(cid) and is_map_key(ms, cid), do: {:proj, Bubble.status(Map.fetch!(ms, cid))}, else: {:proj, :sending}
  end

  def pick(_socket, c, _it), do: c || {:proj, nil}

  defp find(a, it), do: Enum.find(a[:cmds] || [], &((it[:cid] && &1["id"] == it[:cid]) || &1["idem_key"] == it.idem))

  def on?(socket) do
    case socket.assigns[:node] && topic_id(socket.assigns.node) do
      tid when is_binary(tid) -> Flags.on?(tid, :message_status)
      _ -> false
    end
  end

  defp topic_id(node) do
    case Data.g(node, :topic) do
      %{} = t -> to_string(Data.g(t, :id))
      nil -> if(t = Data.g(node, :topic_id), do: to_string(t))
      t -> to_string(t)
    end
  end

  @doc "Assign `msg_status` (command id => row) when the flag is on for the page's topic."
  def load(socket) do
    ids = Enum.map(socket.assigns[:cmds] || [], & &1["id"]) ++ Enum.map(socket.assigns[:pending] || [], & &1[:cid])
    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    with true <- on?(socket),
         {:ok, rows} <- if(ids == [], do: {:ok, []}, else: Data.read(:message_status, [socket.assigns.nid, [ids: ids]])) do
      Phoenix.Component.assign(socket, msg_status: Map.new(rows, &{&1["cmd_id"], &1}))
    else
      _ -> socket
    end
  end
end
