defmodule Polianka.EventStore.WedgeTest do
  # Reconnect storms and slow or foreign readers must not wedge the single store writer.
  use ExUnit.Case, async: true
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Watch}

  @moduletag :tmp_dir

  defp start(dir) do
    {:ok, pid} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    {:ok, _} = EventStore.append(pid, "t", [ev(0)])
    pid
  end

  defp ev(i), do: %{"id" => "e_w#{i}", "type" => "post.created", "payload" => %{"i" => i}}

  defp wait_until(fun, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> fun.() || (Process.sleep(20) && false) end)
    |> Enum.find(fn ok -> ok or System.monotonic_time(:millisecond) > deadline end)
  end

  test "requests whose callers already gave up are answered without doing the work", %{tmp_dir: dir} do
    s = start(dir)
    :ok = :sys.suspend(s)

    results =
      1..50
      |> Enum.map(fn i -> Task.async(fn -> EventStore.call(s, {:append, "t", [ev(i)]}, 100) end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.all?(results, &(&1 == {:error, :timeout}))
    :ok = :sys.resume(s)
    {us, r} = :timer.tc(fn -> Reader.q(s, "SELECT count(*) FROM events", [], 2_000) end)
    assert r == {:ok, [[1]]}
    assert us < 1_000_000
  end

  test "a slow read stops at its caller's deadline and the writer moves on", %{tmp_dir: dir} do
    s = start(dir)

    slow =
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 100000000000) SELECT count(*) FROM c"

    {us, r} = :timer.tc(fn -> Reader.q(s, slow, [], 300) end)
    assert r == {:error, :timeout}
    assert us < 1_000_000
    {us2, r2} = :timer.tc(fn -> EventStore.append(s, "t", [ev(1)]) end)
    assert {:ok, [2]} = r2
    assert us2 < 1_000_000
  end

  test "the watchdog reports a stuck writer and its recovery", %{tmp_dir: dir} do
    s = start(dir)
    {:ok, w} = Watch.start_link(store: s, every_ms: 50, timeout_ms: 50, name: nil)
    assert wait_until(fn -> Watch.state().latency_ms != nil and not Watch.state().wedged end)
    :ok = :sys.suspend(s)
    assert wait_until(fn -> Watch.state().wedged end)
    assert %{queue: q} = Watch.state().writer
    assert is_integer(q)
    assert Polianka.Health.report().ok == false
    :ok = :sys.resume(s)
    assert wait_until(fn -> not Watch.state().wedged end)
    GenServer.stop(w)
  end

  @tag :python
  test "an outside sqlite reader can't block the writer", %{tmp_dir: dir} do
    case System.find_executable("python3") do
      nil ->
        :ok

      py ->
        s = start(dir)
        path = Path.join(dir, "core.db")

        code = """
        import sqlite3, time
        try:
            c = sqlite3.connect('file:#{path}?mode=ro', uri=True, timeout=3)
            c.execute('select count(*) from events').fetchone()
            print('read'); time.sleep(3)
        except Exception as e:
            print('refused', e)
        """

        reader = Task.async(fn -> System.cmd(py, ["-c", code], stderr_to_stdout: true) end)
        Process.sleep(200)

        for i <- 1..5 do
          {us, r} = :timer.tc(fn -> EventStore.append(s, "t", [ev(i)]) end)
          assert {:ok, [_]} = r
          assert us < 1_000_000
        end

        Task.await(reader, 10_000)
    end
  end
end
