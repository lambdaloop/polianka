defmodule Polianka.Topic.LagTest do
  use ExUnit.Case, async: false
  alias Polianka.Topic.{Lag, Tables}

  setup do
    if Process.whereis(Tables) == nil, do: start_supervised!(Tables)
    topic = "t_lag_#{System.unique_integer([:positive])}"
    on_exit(fn -> if Process.whereis(Tables), do: Tables.drop(topic) end)
    {:ok, topic: topic}
  end

  test "a projection at the store head has no lag", %{topic: topic} do
    Tables.ready(topic, 5)

    assert %{projected_seq: 5, store_head_seq: 5, lag_seqs: 0, lag_ms: 0, stale: false} =
             Lag.of(topic, now(), fn _ -> 5 end)
  end

  test "a projection behind the store and unmoved for over 5 s is stale", %{topic: topic} do
    Tables.ready(topic, 4)
    at = Tables.seq_at(topic)

    assert %{store_head_seq: 10, projected_seq: 4, lag_seqs: 6, lag_ms: 9_000, stale: true} =
             Lag.of(topic, at + 9_000, fn _ -> 10 end)
  end

  test "a projection behind the store that moved recently is not stale", %{topic: topic} do
    Tables.ready(topic, 4)
    at = Tables.seq_at(topic)

    assert %{lag_seqs: 6, lag_ms: 1_000, stale: false} = Lag.of(topic, at + 1_000, fn _ -> 10 end)
  end

  test "an unknown store head or an unready topic reports no lag", %{topic: topic} do
    Tables.ready(topic, 4)

    assert %{lag_seqs: nil, lag_ms: nil, stale: false} = Lag.of(topic, now(), fn _ -> nil end)
    assert %{projected_seq: nil, lag_seqs: nil, stale: false} = Lag.of(topic <> "_none", now(), fn _ -> 3 end)
  end

  test "each stale topic gets one warning", %{topic: topic} do
    Tables.ready(topic, 4)
    at = Tables.seq_at(topic)
    rows = [Lag.of(topic, at + 9_000, fn _ -> 10 end), Lag.of(topic, at + 1_000, fn _ -> 10 end)]

    assert [%{topic: ^topic, warning: warning}] = Lag.warnings(rows)
    assert warning =~ "6 events behind"
  end

  test "a topic whose tables are ready is listed", %{topic: topic} do
    Tables.ready(topic, 0)
    assert topic in Tables.ready_topics()
  end

  defp now, do: System.os_time(:millisecond)
end
