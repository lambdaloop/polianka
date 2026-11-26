defmodule Polianka.Commands.LoadTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    unless Process.whereis(Polianka.Commands.QueueSup) do
      start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})
    end

    dir = Path.join(System.tmp_dir!(), "pe_cmdload_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :cmd_load_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    :ok
  end

  setup do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      _ = {me, edge, id, frame}
      {:ok, %{"accepted" => true}}
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)
    :ok
  end

  defp create(name) do
    me = self()

    {:ok, r} =
      Topic.create(name,
        host: "edge-a",
        command: fn e, idem_key, cmd ->
          send(me, {:spawn, e, idem_key, cmd})
          {:ok, "pending"}
        end
      )

    r
  end

  # spec 06 load test: 30 topics x 5 commands at once through the command log, p99 of command -> result < 500 ms
  test "30 topics x 5 commands: p99 under 500 ms and every command has a result" do
    topics = for i <- 1..30, do: create("load #{i} #{System.unique_integer([:positive])}")

    lat =
      topics
      |> Task.async_stream(
        fn %{topic: t, manager: m} ->
          for _ <- 1..5 do
            t0 = System.monotonic_time(:millisecond)
            {:ok, c} = Topic.command(t, %{"op" => "kill", "node" => m, "args" => %{"node" => m}, "actor" => "u"})
            {:ok, done} = Topic.await_command(t, c["id"], 5_000)
            assert done["status"] == "ok"
            System.monotonic_time(:millisecond) - t0
          end
        end,
        max_concurrency: 30,
        timeout: 60_000
      )
      |> Enum.flat_map(fn {:ok, l} -> l end)
      |> Enum.sort()

    assert length(lat) == 150
    p99 = Enum.at(lat, ceil(0.99 * length(lat)) - 1)
    IO.puts("command log load: n=#{length(lat)} p50=#{Enum.at(lat, 74)}ms p99=#{p99}ms max=#{List.last(lat)}ms")
    assert p99 < 500
  end
end
