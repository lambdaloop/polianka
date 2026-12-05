defmodule Polianka.Session.Emit do
  @moduledoc """
  The session side of the event path: which jcode frames are stored (`@durable`, text deltas, the
  assembled `tool_exec`), their `Polianka.Events.Sink` and the `published` / `dropped` counters of
  `Session.Server`. `link_event/1` is the EventStore shape (`Sink.link_event/1`).
  """
  require Logger
  alias Polianka.EdgeLink.Ulid
  alias Polianka.Events.Sink
  alias Polianka.Events.Sink.{Local, Remote}
  alias Polianka.Session.{Delta, SinkHold}

  @durable ~w(command.result user text_done tool_done turn_done turn_failed turn_stopped message_accepted queue_update thinking model_change applied launch_failed compaction status context subagent_reconcile guard_decision wake.fallback)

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

  # direct path wherever core runs. A v2 connection gives replayed frames the same ids (event seq); a
  # session without event seq has nothing to resume or replay.
  defp local?(d), do: Sink.direct?(d.topic) or (SinkHold.holding?(d) and not Remote.up?(d.link))

  defp remote(d, ev, kind) do
    if Remote.up?(d.link) do
      ev = ev |> Sink.link_event() |> Map.put_new_lazy("id", &Ulid.generate/0)
      remote_publish(d, ev, kind)
    else
      Logger.debug("session #{d.id}: no edge link client, #{kind} not persisted")
      %{d | dropped: d.dropped + 1}
    end
  end

  # behind a held event every stored event queues (order). The id is fixed before the first try, so a retry dedupes.
  # `{:store, _}`: edge.db refused it, the link client holds it in memory and retries (not held twice).
  defp remote_publish(d, ev, kind) do
    if SinkHold.holding?(d) and kind != "text_delta" do
      SinkHold.enqueue(d, ev, :backlog)
    else
      case Remote.publish_durable(d.link, d.id, d.topic, ev) do
        {:ok, _} ->
          %{d | published: d.published + 1}

        {:error, {:store, e}} ->
          Logger.warning("session #{d.id}: edge.db refused #{kind} (#{inspect(e)}), the link client retries it")
          %{d | published: d.published + 1}

        {:error, e} when kind == "text_delta" ->
          Logger.warning("session #{d.id}: edge link refused #{kind} (#{inspect(e)})")
          %{d | dropped: d.dropped + 1}

        {:error, e} ->
          Logger.warning("session #{d.id}: edge link refused #{kind} (#{inspect(e)}), held for retry")
          SinkHold.enqueue(d, ev, e)
      end
    end
  end

  defp local(d, %{"ev" => "text_delta"} = ev, _kind),
    do: d |> Delta.add(Sink.link_event(ev)) |> then(&%{&1 | published: &1.published + 1})

  defp local(d, ev, kind) do
    d = Delta.flush(d)
    ev = Sink.link_event(with_id(d, ev, kind))

    if SinkHold.holding?(d) do
      SinkHold.enqueue(d, ev, :backlog)
    else
      case Local.write(d.id, d.topic, [ev], Local.live_deadline()) do
        {:ok, _} ->
          %{d | published: d.published + 1}

        {:error, e} when e in [:not_owner, :bad_event] ->
          Logger.warning("session #{d.id}: #{kind} refused by the store (#{e})")
          %{d | dropped: d.dropped + 1}

        {:error, e} ->
          SinkHold.enqueue(d, ev, e)
      end
    end
  end

  # a replayed frame (resume_after) must produce the same row: the id is the frame's seq, the kind and the content
  defp with_id(_d, %{"id" => i} = ev, _kind) when is_binary(i), do: ev

  defp with_id(d, %{"seq" => s} = ev, kind) when is_integer(s),
    do: Map.put(ev, "id", "#{d.jsid}:s#{s}:#{kind}:#{:erlang.phash2(ev)}")

  defp with_id(_d, ev, _kind), do: Map.put(ev, "id", Ulid.generate())
end
