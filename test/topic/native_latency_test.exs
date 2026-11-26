defmodule Polianka.Topic.NativeLatencyTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic

  # the web composer's server hop: Topic.command returns after one durable commit, and the native
  # sender (EdgeCore.command) is invoked right behind it, not after a poll
  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.get_env("LAT_DIR") || System.tmp_dir!(), "pe_natlat_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :native_lat_store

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

    on_exit(fn -> File.rm_rf(dir) end)
    :ok
  end

  test "a web prompt command returns and reaches the native sender within tens of ms" do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      send(me, {:native, System.monotonic_time(:microsecond), edge, id, frame})
      {:ok, %{"accepted" => true}}
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)

    {:ok, %{topic: t, manager: m}} =
      Topic.create("lat #{System.unique_integer([:positive])}",
        host: "edge-a",
        command: fn _, _, _ -> {:ok, "pending"} end
      )

    rows =
      for i <- 1..60 do
        t0 = System.monotonic_time(:microsecond)

        {:ok, c} =
          Topic.command(t, %{
            "op" => "rpc",
            "node" => m,
            "args" => %{"rpc" => %{"type" => "prompt", "message" => "hi #{i}"}},
            "actor" => "human",
            "via" => "web",
            "idem_key" => "web-#{i}"
          })

        t1 = System.monotonic_time(:microsecond)
        assert_receive {:native, t2, "edge-a", id, _}, 2_000
        assert id == c["id"]
        {(t1 - t0) / 1000, (t2 - t0) / 1000}
      end

    pct = fn l, p -> l |> Enum.sort() |> Enum.at(min(length(l) - 1, trunc(length(l) * p))) |> Float.round(2) end
    ret = Enum.map(rows, &elem(&1, 0))
    snd = Enum.map(rows, &elem(&1, 1))

    IO.puts(
      "Topic.command return: p50 #{pct.(ret, 0.5)} p95 #{pct.(ret, 0.95)} ms; to native sender: p50 #{pct.(snd, 0.5)} p95 #{pct.(snd, 0.95)} ms (n=60, dir #{System.get_env("LAT_DIR") || "local tmp"})"
    )

    assert pct.(snd, 0.95) < 250
  end
end
