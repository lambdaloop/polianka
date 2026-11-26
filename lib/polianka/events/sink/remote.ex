defmodule Polianka.Events.Sink.Remote do
  @moduledoc """
  The edge-link path of `Polianka.Events.Sink`: every call is the same call on `EdgeLink.Client`
  (edge.db outbox, ws frame, core append). `target` is the client pid or registered name.
  """
  @behaviour Polianka.Events.Sink
  alias Polianka.EdgeLink.Client

  @impl true
  def publish(link, sid, topic, ev), do: Client.publish(link, sid, topic, ev)
  @impl true
  def publish_durable(link, sid, topic, ev), do: Client.publish_durable(link, sid, topic, ev)
  @impl true
  def publish_nowait(link, sid, topic, ev), do: Client.publish_nowait(link, sid, topic, ev)
  @impl true
  def publish_live(link, sid, topic, ev), do: Client.publish_live(link, sid, topic, ev)

  @doc "True when the link process is up (the session counts a miss as dropped)."
  def up?(link), do: not is_nil(link) and not is_nil(GenServer.whereis(link))
end
