defmodule Polianka.EventStore.SlowFlushTest do
  @moduledoc """
  A group commit slower than `store_slow_flush_ms` is a `store_flush` line in slow.log (the `:commit` telemetry
  kind only starts at 500 ms), and `meta_get` is a pool read: a writer stuck in a flush does not delay it.
  """
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, SlowLog}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    on_exit(fn -> Application.delete_env(:polianka, :test_disk_writer) end)
    start_supervised!({SlowLog, dir: Path.join(dir, "log")})

    {:ok, pid} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)

    {:ok, store: pid, log: Path.join([dir, "log", "slow.log"])}
  end

  defp ev(i),
    do: %{"id" => "e_sf#{i}_#{System.unique_integer([:positive])}", "type" => "post.created", "payload" => %{"i" => i}}

  defp lines(f) do
    case File.read(f) do
      {:ok, s} -> s |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      _ -> []
    end
  end

  defp flush_lines(log) do
    SlowLog.sync()
    Enum.filter(lines(log), &(&1["kind"] == "store_flush"))
  end

  test "a group commit over the threshold is written to slow.log with its size and result", %{store: s, log: log} do
    {:ok, _} = EventStore.append(s, "t", [ev(0)])
    assert flush_lines(log) == []

    Application.put_env(:polianka, :test_disk_writer, fn ->
      Process.sleep(Polianka.Config.get(:store_slow_flush_ms) + 100)
      :ok
    end)

    {:ok, _} = EventStore.append(s, "t", [ev(1), ev(2)])
    Application.delete_env(:polianka, :test_disk_writer)

    assert [line] = flush_lines(log)
    assert line["ms"] >= Polianka.Config.get(:store_slow_flush_ms)
    assert line["threshold_ms"] == nil
    assert %{"reqs" => 1, "weight" => w, "result" => "ok"} = line["meta"]
    assert w >= 1
  end

  test "a failed slow commit is logged as failed", %{store: s, log: log} do
    Application.put_env(:polianka, :test_disk_writer, fn ->
      Process.sleep(Polianka.Config.get(:store_slow_flush_ms) + 100)
      {:error, :injected_disk_failure}
    end)

    _ = EventStore.append(s, "t", [ev(0)])
    Application.delete_env(:polianka, :test_disk_writer)

    assert [%{"meta" => %{"result" => "failed"}}] = flush_lines(log)
  end

  test "meta_get answers while the writer is busy, and sees a finished meta_put", %{store: s} do
    assert {:ok, nil} = EventStore.meta_get(s, "nope", 2_000)
    assert :ok = EventStore.meta_put(s, "k", "v1", 2_000)
    :ok = :sys.suspend(s)
    {us, r} = :timer.tc(fn -> EventStore.meta_get(s, "k", 2_000) end)
    {_, missing} = :timer.tc(fn -> EventStore.meta_get(s, "nope", 2_000) end)
    :ok = :sys.resume(s)
    assert r == {:ok, "v1"}
    assert missing == {:ok, nil}
    assert us < 500_000
    assert :ok = EventStore.meta_put(s, "k", "v2", 2_000)
    assert {:ok, "v2"} = EventStore.meta_get(s, "k", 2_000)
  end
end
