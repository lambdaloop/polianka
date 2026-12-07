defmodule Polianka.Commands.Native do
  @moduledoc """
  The default sender of a native topic's commands. `Polianka.TopicLink.Owner.route/2` says where the topic lives:
  on the live node's edge link (enqueue on EdgeLink.Core and wait for its command.result) or on a topic node (queue in
  the hub inbox, which pushes it over the topic link, and wait for the node's answer). A topic whose node cannot be
  reached fails with the reason, it never goes to another owner.
  """

  alias Polianka.Commands.Edge, as: EdgeQueue
  alias Polianka.Records.Message
  alias Polianka.TopicLink.{Hub, Owner}

  # Default native sender: queue on the owner and wait until applied/failed/expired (30 s).
  def command(edge, id, frame, timeout \\ 30_000) do
    case Owner.route(frame["topic"] || "", edge: edge) do
      {:live, core} -> live(core, edge, id, frame, timeout)
      {:topic_node, hub} -> node(hub, frame["topic"], id, frame, timeout)
      {:error, text} -> down(frame["topic"], id, frame, timeout, text)
    end
  end

  defp live(core, edge, id, frame, timeout) do
    case EdgeQueue.enqueue(edge, "topic:" <> id, frame, timeout, core) do
      # a resume answers with its first start (the edge waits up to 30 s for it)
      {:ok, _} ->
        wait = if frame["op"] == "resume", do: max(timeout, 45_000), else: timeout
        await(fn key -> EdgeQueue.status(key, core) end, "topic:" <> id, wait)

      other ->
        {:error, other}
    end
  end

  defp node(hub, topic, id, frame, timeout) do
    key = "topic:" <> id

    case message_route(topic, frame) do
      :records -> record(topic, key, frame, timeout, false)
      route -> old_node(hub, topic, key, frame, timeout, route)
    end
  end

  # records (lane D1): in mode new a message is stored as a `message` request (id = inbox key) and answered queued at
  # once, also while the link is down (row 2); the node's reconciler delivers it. Other ops and mode old: unchanged.
  # c13 rule 5: only while the node's last hello lists `records/1:message`
  defp message_route(topic, frame), do: Message.route(rstore(), topic, frame, Hub.known_caps(topic))

  defp record(topic, key, frame, timeout, shadow?),
    do: Message.store_command(rstore(), topic, key, frame, timeout, shadow?)

  defp rstore, do: (Polianka.Config.get(:test_topic_link_owner) || [])[:store] || Polianka.EventStore

  defp down(topic, id, frame, timeout, text) do
    if Owner.lookup(topic).kind == :topic_node and message_route(topic, frame) == :records,
      do: record(topic, "topic:" <> id, frame, timeout, false),
      else: {:error, text}
  rescue
    e -> Polianka.Safe.fallback(:native_down, :error, e, {:error, text})
  end

  defp old_node(hub, topic, key, frame, timeout, route) do
    # shadow: the old frame carries the record id as cmd id, so the session's delivery event names the record
    frame =
      if route == :shadow and record(topic, key, frame, timeout, true), do: Map.put(frame, "cmd_id", key), else: frame

    case Hub.enqueue(hub, topic, key, frame, timeout) do
      {:ok, _} ->
        await(&node_status(hub, topic, &1), key, if(frame["op"] == "resume", do: max(timeout, 45_000), else: timeout))

      other ->
        {:error, other}
    end
  end

  # the node answers delivered (it ran the command) or failed/expired/superseded: the shape the edge queue uses
  defp node_status(hub, topic, key) do
    case Hub.command_status(hub, topic, key) do
      %{"status" => s} = c when s in ["delivered", "accepted"] -> %{c | "status" => "applied"}
      %{"status" => "superseded"} = c -> %{c | "status" => "failed", "result" => %{"error" => "superseded"}}
      other -> other
    end
  end

  # the answer for the command it queued (see Commands.Edge.await/3: woken by its broadcast, re-read as a fallback)
  defp await(status, idem_key, wait) do
    case Polianka.Commands.await(nil, idem_key, wait, status: status) do
      {:ok, %{"status" => "applied", "result" => r}} ->
        {:ok, r}

      {:ok, %{"status" => s} = r} when s in ["failed", "expired"] ->
        {:error, (is_map(r["result"]) && r["result"]["error"]) || (is_binary(r["result"]) && r["result"]) || s}

      # the edge crashed after it started the command: it never re-applies it, so waiting is pointless (G3)
      {:ok, %{"status" => "unknown"}} ->
        {:error, "unknown: the edge restarted while it applied the command"}

      {:error, :timeout} ->
        {:error, "timeout"}
    end
  end
end
