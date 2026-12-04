defmodule Polianka.Topic.WriterTest do
  use ExUnit.Case, async: false
  alias Polianka.Events.Sink.Local
  alias Polianka.{EventStore, Topic}
  alias Polianka.Topic.Writer

  @store :writer_test_store

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    dir = Path.join(System.tmp_dir!(), "pe_writer_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    prev = Application.get_env(:polianka, Polianka.Topic)
    cfg = [store: EventStore, store_name: @store, projection: Polianka.Projection, blobs: Polianka.Blobs]
    Application.put_env(:polianka, Polianka.Topic, cfg)
    on_exit(fn -> if prev, do: Application.put_env(:polianka, Polianka.Topic, prev) end)
    :ok
  end

  defp ev(i), do: %{"type" => "tool.call", "payload" => %{"name" => "bash", "n" => i}}

  test "a write is committed once with node and sid stamped, ids are kept on a replay" do
    t = "wr_#{System.unique_integer([:positive])}"
    e = Map.put(ev(1), "id", "fixed-1")
    assert {:ok, ["fixed-1"]} = Local.write("s1", t, [e])
    assert {:ok, ["fixed-1"]} = Local.write("s1", t, [e])
    {:ok, rows} = Polianka.EventStore.Reader.read(@store, t, 0, 10)
    assert [%{"id" => "fixed-1", "payload" => %{"sid" => "s1"}}] = rows
    assert is_binary(hd(rows)["node"])
  end

  test "a second session cannot write to a session owned by another edge" do
    t = "wr_#{System.unique_integer([:positive])}"
    assert {:ok, _} = Writer.write(t, "own1", "edge-a", [ev(1)], 2_000)
    Polianka.Counters.ensure()
    before = Polianka.Counters.count(:event_not_owner)
    assert {:error, :not_owner} = Writer.write(t, "own1", "edge-b", [ev(2)], 2_000)
    assert Polianka.Counters.count(:event_not_owner) == before + 1
  end

  test "B228: writers of two topics racing for one fresh session: exactly one edge claims it" do
    n = System.unique_integer([:positive])

    results =
      for i <- 1..8 do
        Task.async(fn -> Writer.write("wr_race#{n}_#{rem(i, 4)}", "race#{n}", "edge-#{i}", [ev(i)], 5_000) end)
      end
      |> Task.await_many(15_000)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :not_owner})) == 7
  end

  test "B228: a transferred session is refused for the old edge once the writer's owner cache expired" do
    t = "wr_#{System.unique_integer([:positive])}"
    assert {:ok, _} = Writer.write(t, "xfer1", "edge-a", [ev(1)], 2_000)
    assert :ok = EventStore.entity_put(@store, "session_owner", "xfer1", "edge:edge-b", %{"edge" => "edge-b"})
    # the cached owner still answers until the ttl passes: age the cache by hand
    :sys.replace_state(Writer.whereis(t), fn st ->
      Process.put(:owners_since, System.monotonic_time(:millisecond) - 100_000) && st
    end)

    assert {:error, :not_owner} = Writer.write(t, "xfer1", "edge-a", [ev(2)], 2_000)
  end

  test "a topic on its own topic.db claims session owners there, with no core store running" do
    t = "wr_file_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "pe_writer_file_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = :"writer_test_file_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {EventStore, path: Path.join(dir, "topic.db"), name: file, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: file
      )
    )

    :ok = Polianka.Topic.Store.put_file(t, file)
    prev = Application.get_env(:polianka, Polianka.Topic)
    # a topic node runs no core store: the old lookup in Topic.store_name() exited with :noproc
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(prev, :store_name, :no_core_store))

    on_exit(fn ->
      Application.put_env(:polianka, Polianka.Topic, prev)
      Polianka.Topic.Store.put_core(t)
    end)

    assert {:ok, _} = Writer.write(t, "fs1", "edge-a", [ev(1)], 2_000)
    assert %{"edge" => "edge-a"} = EventStore.entity_get(file, "session_owner", "fs1")
    assert {:error, :not_owner} = Writer.write(t, "fs1", "edge-b", [ev(2)], 2_000)
  end

  test "one writer blocked for 2 s does not slow the 29 others (I11: p99 under 300 ms)" do
    n = System.unique_integer([:positive])
    tids = for i <- 1..30, do: "wr_l#{n}_#{i}"
    for t <- tids, do: {:ok, _} = Topic.ensure_started(t)
    [slow | rest] = tids
    slow_pid = Writer.whereis(slow)
    Task.start(fn -> :sys.replace_state(slow_pid, fn st -> Process.sleep(2_000) && st end, 5_000) end)
    Process.sleep(50)

    slow_call = Task.async(fn -> Local.write("slow", slow, [ev(0)]) end)
    t_end = System.monotonic_time(:millisecond) + 1_800

    lat =
      Stream.repeatedly(fn ->
        t0 = System.monotonic_time(:microsecond)
        for t <- rest, do: {:ok, _} = Local.write("s-" <> t, t, [ev(1)])
        (System.monotonic_time(:microsecond) - t0) / 1000 / length(rest)
      end)
      |> Enum.take_while(fn _ -> System.monotonic_time(:millisecond) < t_end end)
      |> Enum.sort()

    assert length(lat) > 3
    p99 = Enum.at(lat, min(length(lat) - 1, trunc(length(lat) * 0.99)))

    IO.puts(
      "slow writer blocked 2 s: other writers commit p99 #{Float.round(p99, 2)} ms over #{length(lat)} rounds of 29"
    )

    assert p99 < 300

    # the blocked caller got its answer within the 2 s deadline (an error, or ok if it got through in time)
    assert {tag, _} = Task.await(slow_call, 5_000)
    assert tag in [:ok, :error]
    assert Writer.whereis(slow) == slow_pid
    assert {:ok, _} = Local.write("slow", slow, [ev(2)])
  end
end
