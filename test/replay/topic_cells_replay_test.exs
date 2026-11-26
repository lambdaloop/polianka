defmodule Polianka.Replay.TopicCellsReplayTest do
  @moduledoc """
  Step 20 proof on real data (`@tag :replay`, `mix test --only replay test/replay/topic_cells_replay_test.exs`).

  Opens a BYTE COPY of core.db (`POLIANKA_CORE_DB_COPY`, default /tmp/pe-core-copy/core.db, a path to a file that is not the live one),
  starts the busiest topics, lets them hibernate and idle-stop (flag `:topic_idle_stop` on), starts them
  again on demand and checks the folded rows are identical after every stop/start cycle (parity 0 diffs).
  Prints memory of the running cells, of the hibernated ones and after the stop.
  """
  use ExUnit.Case, async: false
  @moduletag :replay
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  alias Polianka.{EventStore, Topic}
  alias Polianka.EventStore.Reader

  @store :cells_replay_store
  @tables ~w(sessions posts reports commands signals inbox decisions)
  @cycles 3
  @n 25

  setup_all do
    path = System.get_env("POLIANKA_CORE_DB_COPY") || "/tmp/pe-core-copy/core.db"

    File.exists?(path) ||
      flunk("copy core.db (never the live file) to #{path} or set POLIANKA_CORE_DB_COPY")

    refute path =~ "var/data", "never the live directory"

    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    start_supervised!(
      {EventStore, path: path, name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    prev = Application.get_env(:polianka, Polianka.Topic)

    cfg = [
      store: EventStore,
      store_name: @store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    ]

    Application.put_env(:polianka, Polianka.Topic, cfg)
    Application.put_env(:polianka, :topic_idle_tick_ms, 50)
    Application.put_env(:polianka, :hibernate_after_ms, 200)
    Application.put_env(:polianka, :topic_idle_stop_ms, 1_000)

    :persistent_term.put({Polianka.Flags, :topic_idle_stop}, %{
      default: true,
      topics: MapSet.new()
    })

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)

      for k <- [:topic_idle_tick_ms, :hibernate_after_ms, :topic_idle_stop_ms],
          do: Application.delete_env(:polianka, k)

      :persistent_term.erase({Polianka.Flags, :topic_idle_stop})
    end)

    :ok
  end

  defp eventually(f, n \\ 600) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(50) && eventually(f, n - 1)
    end
  end

  defp print_fingerprint(t) do
    {:ok, _} = Topic.ensure_started(t)
    {:ok, %{seq: seq}} = Topic.info(t)
    rows = for tbl <- @tables, do: {tbl, Topic.rows(t, tbl)}
    {seq, :erlang.phash2(rows)}
  end

  defp mem(tids),
    do:
      tids
      |> Enum.map(&Topic.whereis/1)
      |> Enum.filter(& &1)
      |> Enum.map(&elem(Process.info(&1, :memory), 1))
      |> Enum.sum()

  test "idle topics stop and restart on demand with identical rows, no live holder lost" do
    {:ok, rows} =
      Reader.q(
        @store,
        "SELECT topic, count(*) c FROM events GROUP BY topic ORDER BY c DESC LIMIT #{@n}",
        [],
        300_000
      )

    tids = Enum.map(rows, &hd/1)
    assert length(tids) > 3

    t0 = System.monotonic_time(:millisecond)
    for t <- tids, do: {:ok, _} = Topic.ensure_started(t)
    cold_ms = System.monotonic_time(:millisecond) - t0
    base = Map.new(tids, &{&1, print_fingerprint(&1)})
    running = mem(tids)
    started = Enum.count(tids, &Topic.whereis/1)
    # one topic has a subscriber (an open page): it must stay
    [held | _] = tids
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> held)

    for cycle <- 1..@cycles do
      assert eventually(fn -> Enum.all?(tl(tids), &(Topic.whereis(&1) == nil)) end),
             "cycle #{cycle}: idle topics did not stop"

      assert Polianka.Commands.Queue.whereis(hd(tl(tids))) == nil,
             "the cell's queue outlived the cell"

      assert Topic.whereis(held) != nil, "the topic with a subscriber was stopped"
      t1 = System.monotonic_time(:millisecond)
      for t <- tl(tids), do: {:ok, _} = Topic.ensure_started(t)
      warm_ms = System.monotonic_time(:millisecond) - t1
      diffs = for t <- tids, print_fingerprint(t) != base[t], do: t

      IO.puts(
        "cycle #{cycle}: restart of #{length(tids) - 1} topics #{warm_ms} ms, parity diffs #{length(diffs)}"
      )

      assert diffs == []
    end

    IO.puts(
      "topics #{length(tids)} (#{started} still up at the first sample), first cold start #{cold_ms} ms, server memory running #{div(running, 1024)} KiB, after hibernate/stop #{div(mem(tids), 1024)} KiB (only the held topic remains)"
    )
  end
end
