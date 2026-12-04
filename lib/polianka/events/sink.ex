defmodule Polianka.Events.Sink do
  @moduledoc """
  Where a session's events go (step 21). One behaviour, two implementations:

    * `Polianka.Events.Sink.Remote` hands the event to `EdgeLink.Client` (edge.db outbox, ws, core): the
      path of an edge that is not the core node.
    * `Polianka.Events.Sink.Local` appends to core.db from the session process, no outbox, no ws: the
      only path of a node that runs core.

  `target` is what the sink needs to reach its sender: the link process for Remote, the topic for Local.
  `Session.Emit` is the only caller on the session side. The event shape is the EventStore one
  (`"type"` + `"payload"`, optional `"id"`), see `link_event/1`.
  """

  alias Polianka.Events.Sink.{Local, Remote}

  @type target :: GenServer.server() | String.t() | nil

  @callback publish(target, sid :: String.t(), topic :: String.t(), event :: map()) :: {:ok, term()} | {:error, term()}
  @callback publish_durable(target, sid :: String.t(), topic :: String.t(), event :: map()) ::
              {:ok, term()} | {:error, term()}
  @callback publish_nowait(target, sid :: String.t(), topic :: String.t(), event :: map()) :: {:ok, term()} | term()
  @callback publish_live(target, sid :: String.t(), topic :: String.t(), event :: map()) :: :ok | term()

  @doc """
  The sink module for `topic`: `Sink.Local` when core runs on this node, else `Sink.Remote`.
  """
  @spec impl(String.t() | nil) :: module
  def impl(topic \\ nil) do
    if direct?(topic), do: Local, else: Remote
  end

  @doc """
  True when `topic` publishes straight to the local store: core runs on this node (an edge-only node
  has no core PubSub and keeps the link). `config :polianka, :test_event_sink, :remote` pins the link path
  (tests of the remote edge).
  """
  def direct?(topic) when is_binary(topic) do
    Polianka.Config.get(:test_event_sink) != :remote and Polianka.Locality.core_pubsub?()
  end

  def direct?(_), do: false

  @doc "This node runs core and its own edge without `EdgeLink.Client`/`EdgeLink.Core` (`Polianka.EdgeLink.Local` is up)."
  def in_node?, do: Process.whereis(Polianka.EdgeLink.Local) != nil

  defp topic_node?, do: "topic" in (Polianka.Config.get(:roles) || [])

  @doc """
  Publish an event of the edge runtime or the broker (no session `Emit`): over the link client when one runs,
  else straight to the local store in an in-node boot or on a topic node, else nothing.
  """
  def edge_publish(link, sid, topic, ev, mod \\ nil) do
    cond do
      mod != nil -> if is_pid(link) or Process.whereis(link), do: mod.publish_nowait(link, sid, topic, ev)
      is_pid(link) or Process.whereis(link) -> Remote.publish_nowait(link, sid, topic, ev)
      # a topic node has no link either: its own writer owns the topic (the broker's events once vanished here)
      (in_node?() or topic_node?()) and is_binary(topic) -> Local.publish_nowait(nil, sid, topic, ev)
      true -> :ok
    end
  end

  @doc ~S|The EventStore shape of a session event: "type" + "payload" (with the edge's `ts`), "id" when it has one.|
  @spec link_event(map) :: map
  def link_event(ev) do
    # the edge's own clock: the transcript orders a late entry (a TUI prompt read from history) by it
    p = ev |> Map.delete("ev") |> Map.put_new_lazy("ts", fn -> DateTime.utc_now() |> DateTime.to_iso8601() end)
    base = %{"type" => ev["ev"], "payload" => p}
    if is_binary(ev["id"]), do: Map.put(base, "id", ev["id"]), else: base
  end
end
