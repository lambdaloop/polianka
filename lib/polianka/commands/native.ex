defmodule Polianka.Commands.Native do
  @moduledoc """
  The default sender of a native topic's commands. `Polianka.TopicLink.Owner.route/2` says where the topic lives:
  on the live node's edge link (enqueue on EdgeLink.Core and wait for its command.result) or on a topic node (queue in
  the hub inbox, which pushes it over the topic link, and wait for the node's answer). A topic whose node cannot be
  reached fails with the reason, it never goes to another owner.
  """

  alias Polianka.Commands.Edge, as: EdgeQueue
  alias Polianka.TopicLink.{Hub, Owner}

  # Default native sender: queue on the owner and wait until applied/failed/expired (30 s).
  def command(edge, id, frame, timeout \\ 30_000) do
    case Owner.route(frame["topic"] || "", edge: edge) do
      {:live, core} -> live(core, edge, id, frame, timeout)
      {:topic_node, hub} -> node(hub, frame["topic"], id, frame, timeout)
      {:error, text} -> {:error, text}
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
