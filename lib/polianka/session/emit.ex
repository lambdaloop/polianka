defmodule Polianka.Session.Emit do
  @moduledoc """
  The session side of the event path: which jcode frames are stored (`@durable`, text deltas, the
  assembled `tool_exec`), their `Polianka.Events.Sink` and the `published` / `dropped` counters of
  `Session.Server`. `link_event/1` is the EventStore shape (`Sink.link_event/1`).
  """
  require Logger
  alias Polianka.Events.Sink
  alias Polianka.Events.Sink.Remote

  @durable ~w(command.result user text_done tool_done turn_done turn_failed turn_stopped message_accepted queue_update thinking model_change applied launch_failed compaction status context subagent_reconcile guard_decision)

  @doc "Event kinds that are stored besides text deltas."
  def durable, do: @durable

  @doc "Publish `ev` of session `d`: live tool row first, then the stored event. Returns `d` with the counters moved."
  def publish(d, ev), do: d |> Polianka.Session.LiveTool.cast(ev) |> durable(ev)

  defp durable(d, %{"ev" => kind} = ev) when kind in @durable or kind == "text_delta", do: send_to_sink(d, ev, kind)

  # the assembled tool input (jcode tool_exec) re-emits the running tc:<call_id> row (no "input": not published)
  defp durable(d, %{"ev" => "tool_exec", "call_id" => c, "input" => i} = ev) when is_binary(c) and i != nil,
    do: send_to_sink(d, Map.put_new(ev, "id", "#{d.jsid}:tool_exec:#{c}"), "tool_exec")

  defp durable(d, _), do: d

  defp send_to_sink(d, ev, kind) do
    sink = Sink.impl(d.topic)
    if sink != Remote or Remote.up?(d.link) do
      {:ok, _} = sink.publish(d.link, d.id, d.topic, Sink.link_event(ev))
      %{d | published: d.published + 1}
    else
      Logger.debug("session #{d.id}: no edge link client, #{kind} not persisted")
      %{d | dropped: d.dropped + 1}
    end
  end
end
