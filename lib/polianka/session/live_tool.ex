defmodule Polianka.Session.LiveTool do
  @moduledoc """
  Live-first tool rows (spec 11, I11). A tool event (`tool_start`, `tool_exec`, `tool_done`) reaches the session
  page at once, ahead of the durable path (edge outbox fsync, core commit, fold, page read). The durable event
  that follows carries the same entry id (`tc:<call_id>`), so the page row is replaced in place, never duplicated.

  Same-node core: `Session.Server.fanout/2` already broadcasts `{:stream, sid, ev}` on `"node:<sid>"`, nothing to do here.
  Remote edge: `cast/2` sends one `stream` frame over the link (a cast, never waits, never stored); core relays it
  with `Native.relay_delta/3`. Always on (the flag is gone): one frame per tool event.
  """
  alias Polianka.EdgeLink.Client

  @kinds ~w(tool_start tool_exec tool_done)

  @doc "Tool event kinds that travel live."
  def kinds, do: @kinds

  @doc "Send `ev` live when it is a tool event, core is not on this node. Returns `d`."
  def cast(d, %{"ev" => k, "call_id" => c} = ev) when k in @kinds and is_binary(c) do
    pid = d.link && GenServer.whereis(d.link)

    if pid && is_binary(d.topic) && not Polianka.Locality.core_pubsub?(),
      do: Client.publish_live(pid, d.id, d.topic, Polianka.Session.Server.link_event(ev))

    d
  end

  def cast(d, _), do: d
end
