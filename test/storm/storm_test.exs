defmodule Polianka.StormTest do
  @moduledoc """
  Reconnect storm: N TS roots come back at once and replay big snapshots (event batches plus
  transcript entries) through the single store writer while the home page polls `Read.topics/1`.
  The topic list must never come back empty, reads stay fast, the watchdog never declares the
  store wedged and every replayed event is stored.
  """
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Fixtures, Read}

  setup_all do
    Fixtures.start_core()

    start_supervised!(
      {Polianka.EventStore.Watch, store: Fixtures.store(), every_ms: 200, timeout_ms: 1_000, name: :storm_watch}
    )

    :ok
  end

  defp storm(n, events, entries) do
    topics = for _ <- 1..n, do: Fixtures.seed_topic(transcript: 0)
    # an earlier test may have left a fresh 30 s topic-id cache that predates these topics
    :ets.delete(:polianka_web_page_cache, {Read, :topic_ids})
    {:ok, before} = Read.topics()
    assert length(before) >= n

    parent = self()
    stop = make_ref()

    poller =
      spawn_link(fn ->
        loop = fn loop, acc ->
          receive do
            ^stop -> send(parent, {:polled, acc})
          after
            0 ->
              {us, r} = :timer.tc(fn -> Read.topics(timeout: 2_000) end)
              # uncached: the cached topic list hides store latency, so also time a raw read
              {sus, sr} =
                :timer.tc(fn ->
                  Polianka.EventStore.Reader.q(Fixtures.store(), Polianka.EventStore.Reader.topics_sql(), [], 2_000)
                end)

              w = Polianka.EventStore.Watch.state()
              Process.sleep(20)
              loop.(loop, [{us, r, w.wedged, sus, sr} | acc])
          end
        end

        loop.(loop, [])
      end)

    big = String.duplicate("x", 2_000)

    topics
    |> Task.async_stream(
      fn %{topic: tid, child: child} ->
        evs =
          for _ <- 1..events,
              do:
                Fixtures.ev(child, "post.created", %{
                  "id" => "p_#{System.unique_integer([:positive])}",
                  "node" => child,
                  "text" => big
                })

        for batch <- Enum.chunk_every(evs, 200),
            do: {:ok, _} = Polianka.EventStore.append(Fixtures.store(), tid, batch, 30_000)

        ents =
          for i <- 1..entries,
              do:
                {"transcript_entry", "#{child}/s#{i}", child,
                 %{"node" => child, "entry_id" => "s#{i}", "ord" => i, "kind" => "message", "body" => %{"text" => big}}}

        for batch <- Enum.chunk_every(ents, 200),
            do: :ok = ok(Polianka.EventStore.entity_put_many(Fixtures.store(), batch, 30_000))

        {:ok, _} = Read.topic(tid, timeout: 10_000)
        tid
      end,
      max_concurrency: n,
      timeout: 120_000
    )
    |> Stream.run()

    send(poller, stop)
    polls = receive do: ({:polled, acc} -> acc)
    assert length(polls) > 3

    for {_, r, wedged, _, sr} <- polls do
      assert {:ok, list} = r
      assert list != []
      refute wedged
      assert {:ok, [_ | _]} = sr
    end

    slat = polls |> Enum.map(&elem(&1, 3)) |> Enum.sort()
    sp99 = Enum.at(slat, min(length(slat) - 1, trunc(length(slat) * 0.99)))
    IO.puts("storm uncached store read: p99 #{div(sp99, 1000)} ms, max #{div(List.last(slat), 1000)} ms")
    assert sp99 < 1_000_000, "uncached store read p99 #{div(sp99, 1000)} ms"

    lat = polls |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    p99 = Enum.at(lat, min(length(lat) - 1, trunc(length(lat) * 0.99)))

    IO.puts(
      "storm n=#{n} events=#{events}: #{length(polls)} polls, p99 #{div(p99, 1000)} ms, max #{div(List.last(lat), 1000)} ms"
    )

    assert p99 < 2_000_000, "Read.topics p99 #{div(p99, 1000)} ms"

    for %{topic: tid} <- topics do
      {:ok, [[c]]} =
        Polianka.EventStore.Reader.q(Fixtures.store(), "SELECT count(*) FROM events WHERE topic=?", [tid], 10_000)

      assert c == events + 9
    end
  end

  defp ok(:ok), do: :ok
  defp ok({:ok, _}), do: :ok
  defp ok(e), do: e

  test "fast storm: 10 roots reconnect at once" do
    storm(10, 400, 200)
  end

  @tag :slow
  test "big storm: 10 roots replay large snapshots" do
    storm(10, 3_000, 2_000)
  end
end
