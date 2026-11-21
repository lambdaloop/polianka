defmodule Polianka.Topic.Ingest do
  @moduledoc """
  Ack bookkeeping for ext-origin events (the hub's `topic_ingest` table, eventlog.py `advance_ingest`):
  the ext numbers its events per topic (`seq` in the wire envelope, kept as `"ext_seq"` on the stored event,
  since the store assigns its own per-topic seq); the hub acks the highest contiguous one.
  A gap older than `gap_timeout_ms` is declared (skipped) so the ack can move on (hub.py `declare_gaps`).
  Pure; lives in `Topic.Server` state and in its checkpoint.
  """
  defstruct ch: 0, max_seen: 0, above: MapSet.new(), gap_since: nil

  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{}

  @doc "Record one ext seq (duplicates and already-acked seqs are no-ops)."
  def note(s, seq, now_ms \\ System.monotonic_time(:millisecond))

  def note(%__MODULE__{} = s, seq, now_ms) when is_integer(seq) do
    s =
      cond do
        seq <= s.ch -> s
        true -> %{s | above: MapSet.put(s.above, seq), max_seen: max(s.max_seen, seq)}
      end

    s |> advance() |> gap_clock(now_ms)
  end

  def note(s, _seq, _now), do: s

  @doc "Skip the first gap if it has been open for `timeout_ms`. Returns {state, nil | {from, to}}."
  def declare_gap(%__MODULE__{gap_since: nil} = s, _now, _timeout), do: {s, nil}

  def declare_gap(%__MODULE__{} = s, now_ms, timeout_ms) do
    if now_ms - s.gap_since >= timeout_ms and MapSet.size(s.above) > 0 do
      nxt = Enum.min(s.above)
      gap = {s.ch + 1, nxt - 1}
      {%{s | ch: nxt - 1} |> advance() |> gap_clock(now_ms), gap}
    else
      {s, nil}
    end
  end

  def contiguous_high(%__MODULE__{ch: ch}), do: ch

  defp advance(%__MODULE__{} = s) do
    if MapSet.member?(s.above, s.ch + 1),
      do: advance(%{s | ch: s.ch + 1, above: MapSet.delete(s.above, s.ch + 1)}),
      else: s
  end

  defp gap_clock(%__MODULE__{} = s, now_ms) do
    cond do
      MapSet.size(s.above) == 0 -> %{s | gap_since: nil}
      s.gap_since == nil -> %{s | gap_since: now_ms}
      true -> s
    end
  end
end
