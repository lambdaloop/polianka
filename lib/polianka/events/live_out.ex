defmodule Polianka.Events.LiveOut do
  @moduledoc """
  The way live text and tool events leave a topic node. A session on a node broadcasts them on the node's own PubSub,
  which no browser reads: the page lives on the hub. `TopicNode.Link` registers here (its pid in a `:persistent_term`, a process has only one name), and every site that broadcasts a
  live event (`Session.Delta.flush/1`, `Session.Server.Fanout.fanout/2`) hands it to `relay/2`, which passes it to the
  link as `{:live, sid, ev}` (`ev` in the shape of the `{:stream, sid, ev}` message). Best effort and never stored: a
  busy or missing link drops the event, the durable `text_done` / tool rows carry the truth. On the hub (or any node
  without a link) nobody is registered and `relay/2` does nothing.
  """
  @name :polianka_live_out
  @max_queue 500
  @kinds ~w(tool_start tool_exec tool_done)
  # turn-end events close the page's live draft; the durable text_done row carries the text, so only the kind goes out
  @done_kinds ~w(text_done turn_done turn_stopped turn_failed end done)

  @doc "Register the calling process as the live-event relay of this node."
  def register do
    :persistent_term.put(@name, self())
    :ok
  end

  @doc "Tool event kinds that are relayed besides `text_delta`."
  def kinds, do: @kinds

  @doc "Hand a live event of session `sid` to the link, when there is one and it keeps up."
  def relay(sid, %{"ev" => k} = ev) when is_binary(sid) and (k == "text_delta" or k in @kinds), do: hand(sid, ev, k)

  def relay(sid, %{"ev" => k}) when is_binary(sid) and k in @done_kinds, do: hand(sid, %{"ev" => k}, k)

  def relay(_, _), do: :ok

  defp hand(sid, ev, k) do
    case :persistent_term.get(@name, nil) do
      pid when is_pid(pid) -> deliver(pid, sid, ev, k)
      _ -> :ok
    end
  end

  # a link that is busy or gone drops the event; counted as live_out:drop (the durable text_done and tool rows remain)
  defp deliver(pid, sid, ev, k) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n < @max_queue -> send(pid, {:live, sid, ev})
      _ -> Polianka.Counters.fallback("live_out:drop", k)
    end

    :ok
  end
end
