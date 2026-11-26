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

  @doc "True when `topic` publishes straight to the local store."
  def direct?(topic) when is_binary(topic), do: Polianka.Flags.on?(topic, :direct_events) and Polianka.Locality.core_pubsub?()
  def direct?(_), do: false

  @doc "The EventStore shape of a session event: `\"type\"` + `\"payload\"` (with the edge's `ts`), `\"id\"` when it has one."
  @spec link_event(map) :: map
  def link_event(ev) do
    # the edge's own clock: the transcript orders a late entry (a TUI prompt read from history) by it
    p = ev |> Map.delete("ev") |> Map.put_new_lazy("ts", fn -> DateTime.utc_now() |> DateTime.to_iso8601() end)
    base = %{"type" => ev["ev"], "payload" => p}
    if is_binary(ev["id"]), do: Map.put(base, "id", ev["id"]), else: base
  end
end
