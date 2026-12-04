defmodule Polianka.Events.Sink.Local do
  @moduledoc """
  The direct path of `Polianka.Events.Sink` (every node that runs core): the session appends to core.db
  through the topic's `Topic.Writer`, no edge.db outbox, no ws, no `EdgeLink.Core`. Every call is bounded by `deadline/0`
  (2 s): a slow or down store answers `{:error, :timeout | {:down, why}}` and `Session.Emit` holds the session's
  reading from jcode instead of queueing without limit. `target` is unused (the writer is found by topic).
  Text deltas never come here: `Emit` relays them to the topic PubSub itself (`publish_live/4`).
  """
  @behaviour Polianka.Events.Sink
  alias Polianka.EdgeLink.Native
  alias Polianka.Jcode.Daemon
  alias Polianka.Latency
  alias Polianka.Topic.Writer

  @deadline 2_000
  # the first try of a live event, made inside the session process: a store that does not answer in this time
  # puts the event on the session's hold (`Session.SinkHold`), which retries from a task. The id is fixed before
  # the try, so a write that lands late is deduped by the retry.
  @live_deadline 500

  @doc "Call deadline in ms."
  def deadline, do: @deadline

  @doc "Deadline in ms of the first try of a live event (the session process waits that long, no longer)."
  def live_deadline, do: @live_deadline

  @impl true
  def publish(_target, sid, topic, ev), do: write(sid, topic, [ev])
  @impl true
  def publish_durable(target, sid, topic, ev), do: publish(target, sid, topic, ev)
  @impl true
  def publish_nowait(_target, sid, topic, ev) do
    case Writer.write_nowait(topic, sid, event_node(), [ev]) do
      :ok -> {:ok, :queued}
      e -> e
    end
  end

  @impl true
  def publish_live(_target, sid, topic, ev), do: Native.relay_delta(sid, topic, ev)

  @doc "Append `evs` (EventStore shape) of session `sid`; `{:ok, ids}` | `{:error, reason}`."
  def write(sid, topic, evs, deadline \\ @deadline) do
    Enum.each(evs, &Latency.start(&1["id"]))
    Writer.write(topic, sid, event_node(), evs, deadline)
  end

  @doc """
  The `"node"` stamped on the session's events, also the identity the writer checks the session owner row against:
  `Daemon.edge_id/0` (`nonode@nohost` on a topic node). Do not rename it: rows claimed under the old name refuse the
  session's events (`not_owner`), which dropped them on 2026-12-04.
  """
  def event_node, do: Daemon.edge_id()

  @doc "True when the store answers now (the backlog retry probes with it)."
  def ready?(topic), do: Writer.ready?(topic)
end
