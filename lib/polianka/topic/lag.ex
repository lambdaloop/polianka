defmodule Polianka.Topic.Lag do
  @moduledoc """
  How far a topic's ETS projection trails its event store (spec item 5). `lag_seqs` is the store head
  sequence minus the projected sequence; `lag_ms` is the time since the projection last moved to a new
  sequence (0 when nothing is behind). A topic is stale when it is behind and has not moved for
  `stale_ms/0`. Read-only: one store query per topic, capped at `@max_topics` in `report/0`.
  """
  alias Polianka.EventStore.{Reader, Watch}
  alias Polianka.Topic
  alias Polianka.Topic.Tables

  @stale_ms 5_000
  @max_topics 50

  @doc "Milliseconds behind which a topic that is behind the store counts as stale."
  def stale_ms, do: @stale_ms

  @doc """
  Lag of `tid` at `now` (ms). `head` returns the store head sequence (nil when unknown); tests inject it.
  """
  def of(tid, now \\ now_ms(), head \\ &head/1) do
    projected = Tables.seq(tid)
    store = head.(tid)
    lag_seqs = if is_integer(store) and is_integer(projected), do: max(store - projected, 0)
    lag_ms = lag_ms(lag_seqs, Tables.seq_at(tid), now)

    %{
      topic: tid,
      store_head_seq: store,
      projected_seq: projected,
      lag_seqs: lag_seqs,
      lag_ms: lag_ms,
      stale: stale?(lag_seqs, lag_ms)
    }
  end

  @doc "Lag of every ready topic (at most `@max_topics`); empty while the store is wedged."
  def report(now \\ now_ms()) do
    if Watch.state().wedged do
      []
    else
      Tables.ready_topics() |> Enum.take(@max_topics) |> Enum.map(&of(&1, now))
    end
  end

  @doc "One warning per stale topic, for the health report."
  def warnings(rows \\ report()) do
    for %{stale: true} = r <- rows do
      %{
        topic: r.topic,
        warning: "Topic #{r.topic} projection is #{r.lag_seqs} events behind the store for #{div(r.lag_ms, 1000)}s."
      }
    end
  end

  defp lag_ms(nil, _at, _now), do: nil
  defp lag_ms(0, _at, _now), do: 0
  defp lag_ms(_, nil, _now), do: nil
  defp lag_ms(_, at, now), do: max(now - at, 0)

  defp stale?(lag, ms), do: is_integer(lag) and lag > 0 and is_integer(ms) and ms > @stale_ms

  defp head(tid) do
    case Reader.last_seq(Topic.store_name(), tid) do
      n when is_integer(n) -> n
      _ -> nil
    end
  end

  defp now_ms, do: System.os_time(:millisecond)
end
