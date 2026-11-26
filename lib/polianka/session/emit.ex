defmodule Polianka.Session.Emit do
  @moduledoc """
  The session side of the event path: which jcode frames are stored (`@durable`, text deltas, the
  assembled `tool_exec`), their `Polianka.Events.Sink` and the `published` / `dropped` counters of
  `Session.Server`. `link_event/1` is the EventStore shape (`Sink.link_event/1`).
  """
  require Logger
  alias Polianka.Events.Sink
  alias Polianka.Events.Sink.{Local, Remote}
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Session.{Delta, SinkHold}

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
    if local?(d), do: local(d, ev, kind), else: remote(d, ev, kind)
  end

  # direct path: the flag (per topic) and a v2 connection (event seq: replays of a frame carry the same ids).
  # In-node there is no link to fall back to (a session without event seq has nothing to resume or replay).
  defp local?(d), do: SinkHold.holding?(d) or (Sink.direct?(d.topic) and (Acks.v2?(d) or Sink.in_node?()))

  defp remote(d, ev, kind) do
    if Remote.up?(d.link) do
      {:ok, _} = Remote.publish(d.link, d.id, d.topic, shadow(d, ev, kind))
      %{d | published: d.published + 1}
    else
      Logger.debug("session #{d.id}: no edge link client, #{kind} not persisted")
      %{d | dropped: d.dropped + 1}
    end
  end

  defp local(d, %{"ev" => "text_delta"} = ev, _kind), do: d |> Delta.add(Sink.link_event(ev)) |> then(&%{&1 | published: &1.published + 1})

  defp local(d, ev, kind) do
    d = Delta.flush(d)
    ev = Sink.link_event(with_id(d, ev, kind))

    if SinkHold.holding?(d) do
      SinkHold.enqueue(d, ev, :backlog)
    else
      case Local.write(d.id, d.topic, [ev]) do
        {:ok, _} -> %{d | published: d.published + 1}
        {:error, e} when e in [:not_owner, :bad_event] ->
          Logger.warning("session #{d.id}: #{kind} refused by the store (#{e})")
          %{d | dropped: d.dropped + 1}
        {:error, e} -> SinkHold.enqueue(d, ev, e)
      end
    end
  end

  # shadow mode: the edge link stays authoritative, `Events.Shadow` checks the rows the direct path would write
  defp shadow(d, ev, kind) do
    if kind != "text_delta" and Polianka.Flags.on?(d.topic, :direct_events_shadow) do
      lev = d |> with_id(ev, kind) |> Sink.link_event()
      Polianka.Events.Shadow.expect(d.topic, d.id, Polianka.Jcode.Daemon.edge_id(), lev)
      lev
    else
      Sink.link_event(ev)
    end
  end

  # a replayed frame (resume_after) must produce the same row: the id is the frame's seq, the kind and the content
  defp with_id(_d, %{"id" => i} = ev, _kind) when is_binary(i), do: ev
  defp with_id(d, %{"seq" => s} = ev, kind) when is_integer(s), do: Map.put(ev, "id", "#{d.jsid}:s#{s}:#{kind}:#{:erlang.phash2(ev)}")
  defp with_id(_d, ev, _kind), do: Map.put(ev, "id", Polianka.EdgeLink.Ulid.generate())
end
