defmodule Polianka.EventStoreBenchTest do
  @moduledoc "Group-commit throughput on the data filesystem (NFS). Run: mix test --only bench test/event_store/bench_test.exs"
  use ExUnit.Case, async: false
  alias Polianka.EventStore

  @moduletag :bench
  @moduletag timeout: 600_000

  test "single-event appends vs batches of 50 vs 50 concurrent appenders" do
    dir = Path.expand("../../var/bench_l1a", __DIR__)
    File.rm_rf(dir)

    {:ok, s} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)

    ev = fn i -> %{"type" => "bench.x", "payload" => %{"i" => i, "pad" => String.duplicate("x", 200)}} end
    n = 1_000

    {us1, _} = :timer.tc(fn -> for i <- 1..n, do: {:ok, _} = EventStore.append(s, "t", [ev.(i)]) end)

    {us50, _} =
      :timer.tc(fn ->
        for c <- Enum.chunk_every(1..(n * 5), 50), do: {:ok, _} = EventStore.append(s, "t", Enum.map(c, ev))
      end)

    {usc, _} =
      :timer.tc(fn ->
        1..(n * 5)
        |> Task.async_stream(fn i -> {:ok, _} = EventStore.append(s, "t#{rem(i, 50)}", [ev.(i)]) end,
          max_concurrency: 50
        )
        |> Stream.run()
      end)

    IO.puts("""

    bench (#{dir}):
      sequential single appends: #{Float.round(us1 / n / 1000, 3)} ms/event (#{n})
      sequential batches of 50:  #{Float.round(us50 / (n * 5) / 1000, 3)} ms/event (#{n * 5})
      50 concurrent appenders:   #{Float.round(usc / (n * 5) / 1000, 3)} ms/event (#{n * 5}, group commit)
    """)

    GenServer.stop(s)
    File.rm_rf(dir)
  end
end
