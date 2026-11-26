defmodule Polianka.Events.Sink do
  @moduledoc """
  Where a session's events go (step 21). One behaviour, two implementations:

    * `Polianka.Events.Sink.Remote` hands the event to `EdgeLink.Client` (edge.db outbox, ws, core): the
      path of an edge that is not the core node.
    * `Polianka.Events.Sink.Local` (flag `:direct_events`, per topic) appends to core.db from the session
      process, no outbox, no ws.

  `target` is what the sink needs to reach its sender: the link process for Remote, the topic for Local.
  `Session.Emit` is the only caller on the session side. The event shape is the EventStore one
  (`"type"` + `"payload"`, optional `"id"`), see `link_event/1`.
  """

  @type target :: GenServer.server() | String.t() | nil

  @callback publish(target, sid :: String.t(), topic :: String.t(), event :: map()) :: {:ok, term()} | {:error, term()}
  @callback publish_durable(target, sid :: String.t(), topic :: String.t(), event :: map()) :: {:ok, term()} | {:error, term()}
  @callback publish_nowait(target, sid :: String.t(), topic :: String.t(), event :: map()) :: {:ok, term()} | term()
  @callback publish_live(target, sid :: String.t(), topic :: String.t(), event :: map()) :: :ok | term()

  @doc """
  The sink module for `topic`: `Sink.Local` when the flag `:direct_events` is on for the topic and a
  core store runs on this node, else `Sink.Remote`.
  """
  @spec impl(String.t() | nil) :: module
  def impl(topic \\ nil) do
    if direct?(topic), do: Polianka.Events.Sink.Local, else: Polianka.Events.Sink.Remote
  end

  @doc """
  True when `topic` publishes straight to the local store: the node runs the local edge without link
  processes (`in_node?/0`, the flag is on for all of them), or the flag `:direct_events` is on for the topic.
  `config :polianka, :event_sink, :remote` pins the link path (tests of the remote edge).
  """
  def direct?(topic) when is_binary(topic) do
    cond do
      Polianka.Config.get(:event_sink) == :remote -> false
      not Polianka.Locality.core_pubsub?() -> false
      in_node?() -> true
      true -> Polianka.Flags.on?(topic, :direct_events)
    end
  end

  def direct?(_), do: false

  @doc "This node runs core and its own edge without `EdgeLink.Client`/`EdgeLink.Core` (`Polianka.EdgeLink.Local` is up)."
  def in_node?, do: Process.whereis(Polianka.EdgeLink.Local) != nil

  @doc """
  Publish an event of the edge runtime or the broker (no session `Emit`): over the link client when one runs,
  else straight to the local store in an in-node boot, else nothing.
  """
  def edge_publish(link, sid, topic, ev, mod \\ nil) do
    cond do
      mod != nil -> if is_pid(link) or Process.whereis(link), do: mod.publish_nowait(link, sid, topic, ev)
      is_pid(link) or Process.whereis(link) -> Polianka.Events.Sink.Remote.publish_nowait(link, sid, topic, ev)
      in_node?() and is_binary(topic) -> Polianka.Events.Sink.Local.publish_nowait(nil, sid, topic, ev)
      true -> :ok
    end
  end

  @doc "The EventStore shape of a session event: `\"type\"` + `\"payload\"` (with the edge's `ts`), `\"id\"` when it has one."
  @spec link_event(map) :: map
  def link_event(ev) do
    # the edge's own clock: the transcript orders a late entry (a TUI prompt read from history) by it
    p = ev |> Map.delete("ev") |> Map.put_new_lazy("ts", fn -> DateTime.utc_now() |> DateTime.to_iso8601() end)
    base = %{"type" => ev["ev"], "payload" => p}
    if is_binary(ev["id"]), do: Map.put(base, "id", ev["id"]), else: base
  end
end
