defmodule Polianka.Session.SinkHold do
  @moduledoc """
  Backpressure and core-down handling of the direct event path (step 21, `Events.Sink.Local`).

  A write that fails (store down, 2 s deadline) puts the event on `d.sink_backlog` (`{n, newest-first list}`, at most
  `@cap`) and schedules `:sink_retry`. At `@high` queued events the jcode socket is paused (`H.pause/1`, so the
  mailbox cannot fill); below it replies to requests (send_message) still get through.
  While the backlog is not empty every new event queues behind it (order). `retry/1` writes the backlog in
  batches with a growing wait (200 ms to 2 s); when it is empty the socket is read again.

  `last_committed_seq`: `Acks.seq/2` moves `d.jcode_seq` for every frame. `settle/2` puts it back to the seq
  of the last frame whose events are all stored (`:committed_seq`) while the backlog is not empty, and
  `retry/1` restores the newest seen one (`:seen_seq`) when it drains. A crash or reattach in between resumes
  from the committed seq (`resume_after`) and the replayed frames carry the same ids, which the store dedupes.

  A node without core (edge link path) holds the events a failed `Remote.publish` returned an error for and retries
  them through the link (`Remote.publish_durable/4`, same ids: core dedupes).

  Past `@cap` an event is dropped, never silently: `Polianka.Counters` site `:sink_hold_dropped` (in `/health`
  `counters`) counts every drop, `d.dropped` moves, and one warning is logged per overflow burst (the
  burst ends when the backlog is below `@cap` again; the flag lives in the process dictionary, so no state shape).
  """
  require Logger
  alias Polianka.Events.Sink
  alias Polianka.Events.Sink.{Local, Remote}
  alias Polianka.Harness.H

  @cap 2_000
  @high 200
  @overflow {__MODULE__, :overflow}
  @batch 100
  @first_wait 200
  @max_wait 2_000

  @doc "Events waiting to be stored."
  def pending(d), do: (Map.get(d, :sink_backlog) || {0, []}) |> elem(0)

  def holding?(d), do: pending(d) > 0

  @doc "Queue `ev` (already has its id) behind the failed write; `reason` is logged once when the hold starts."
  def enqueue(d, ev, reason) do
    {n, l} = Map.get(d, :sink_backlog) || {0, []}

    cond do
      n >= @cap ->
        overflow(d)
        %{d | dropped: d.dropped + 1}

      n == 0 ->
        Logger.warning(
          "session #{d.id}: event sink down (#{inspect(reason)}), reading continues up to #{@high} held events"
        )

        Process.send_after(self(), :sink_retry, @first_wait)
        d |> Map.merge(%{sink_backlog: {1, [ev]}, sink_wait: @first_wait}) |> Map.put(:published, d.published + 1)

      true ->
        if n + 1 == @high and d.conn do
          Logger.warning("session #{d.id}: #{@high} events held, reading from jcode paused")
          H.pause(d.conn)
        end

        d |> Map.put(:sink_backlog, {n + 1, [ev | l]}) |> Map.put(:published, d.published + 1)
    end
  end

  defp overflow(d) do
    Polianka.Counters.fallback(:sink_hold_dropped, {d.id, @cap})

    unless Process.get(@overflow) do
      Process.put(@overflow, true)
      Logger.warning("session #{d.id}: sink backlog full (#{@cap}), events are dropped until it drains")
    end
  end

  @doc """
  Frame handler result wrapper: while holding, `jcode_seq` stays at the last committed frame. When a hold starts
  `persist.(d, state)` (the server's state-file write) records that seq, so even a killed session resumes from it.
  """
  def settle({:keep_state, d}, seq0, st, w), do: {:keep_state, hold(d, seq0, st, w)}
  def settle({:keep_state, d, a}, seq0, st, w), do: {:keep_state, hold(d, seq0, st, w), a}
  def settle({:next_state, s, d}, seq0, _st, w), do: {:next_state, s, hold(d, seq0, s, w)}
  def settle({:next_state, s, d, a}, seq0, _st, w), do: {:next_state, s, hold(d, seq0, s, w), a}
  def settle(other, _seq0, _st, _w), do: other

  defp hold(d, seq0, st, persist) do
    cond do
      not holding?(d) ->
        d

      is_nil(d.jcode_seq) ->
        %{d | committed_seq: :none, seen_seq: nil}

      true ->
        first? = d.committed_seq == :none
        committed = if first?, do: seq0, else: d.committed_seq
        seen = d.jcode_seq
        d = Map.merge(d, %{committed_seq: committed, seen_seq: seen})
        d = if is_nil(committed), do: Map.put(d, :jcode_seq, nil), else: %{d | jcode_seq: committed}
        if first?, do: persist.(d, st)
        d
    end
  end

  @doc "The `:sink_retry` timer: write the backlog (oldest first, batches), release the socket when it is empty."
  def retry(d) do
    case Map.get(d, :sink_backlog) do
      {n, l} when n > 0 -> flush(d, Enum.reverse(l))
      _ -> d
    end
  end

  defp flush(d, []), do: release(d)

  defp flush(d, evs) do
    {now, later} = Enum.split(evs, @batch)

    case write(d, now) do
      {:ok, _} ->
        flush(store(d, later), later)

      {:error, e} when e in [:not_owner, :bad_event] ->
        Logger.error("session #{d.id}: #{length(now)} held events refused (#{e})")
        flush(store(%{d | dropped: d.dropped + length(now)}, later), later)

      {:error, e} ->
        wait = min((d.sink_wait || @first_wait) * 2, @max_wait)
        Logger.debug("session #{d.id}: sink still down (#{inspect(e)}), retry in #{wait} ms")
        Process.send_after(self(), :sink_retry, wait)
        d |> store(evs) |> Map.put(:sink_wait, wait)
    end
  end

  # the path the events came by: the store here when core runs on this node, else the edge link
  defp write(d, evs) do
    cond do
      Sink.direct?(d.topic) -> Local.write(d.id, d.topic, evs)
      Remote.up?(d.link) -> write_link(d, evs)
      true -> {:error, :no_link}
    end
  end

  defp write_link(d, evs) do
    Enum.reduce_while(evs, {:ok, []}, fn ev, {:ok, ids} ->
      case Remote.publish_durable(d.link, d.id, d.topic, ev) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        # edge.db refused it: the link client holds it and retries
        {:error, {:store, _}} -> {:cont, {:ok, ids}}
        {:error, e} -> {:halt, {:error, e}}
      end
    end)
  end

  defp store(d, evs) do
    if length(evs) < @cap, do: Process.delete(@overflow)
    Map.put(d, :sink_backlog, {length(evs), Enum.reverse(evs)})
  end

  defp release(d) do
    Process.delete(@overflow)
    if d.conn, do: H.resume(d.conn)
    d = if seen = d.seen_seq, do: %{d | jcode_seq: seen}, else: d
    %{d | sink_backlog: nil, sink_wait: nil, committed_seq: :none, seen_seq: nil}
  end
end
