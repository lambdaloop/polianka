defmodule Polianka.EventStore.OpenHolderTest do
  @moduledoc "A topic.db held by another OS process (the universal-fish incident): the store names the holder."
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Polianka.EventStore

  @moduletag :tmp_dir

  # what the stray kernel did: a WAL-mode sqlite3 connection left open on topic.db
  @reader """
  import sqlite3, sys, time
  c = sqlite3.connect(sys.argv[1])
  c.execute("SELECT count(*) FROM events").fetchall()
  print("ready", flush=True)
  time.sleep(60)
  """

  defp opts(dir, extra) do
    Keyword.merge(
      [path: Path.join(dir, "topic.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 20_000],
      extra
    )
  end

  defp seeded(dir) do
    {:ok, s} = EventStore.start_link(opts(dir, []))
    :ok = EventStore.await_ready(s, 10_000)
    {:ok, _} = EventStore.append(s, "t", [%{"type" => "a.x", "payload" => %{}}])
    GenServer.stop(s)
  end

  defp hold(dir, name) do
    py = System.find_executable("python3") || flunk("python3 needed")
    script = Path.join(dir, name)
    File.write!(script, @reader)
    port = Port.open({:spawn_executable, py}, [:binary, :exit_status, args: [script, Path.join(dir, "topic.db")]])
    assert_receive {^port, {:data, "ready" <> _}}, 10_000
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-TERM", to_string(pid)], stderr_to_stdout: true, env: []) end)
    {port, pid}
  end

  test "a stray of ours holding topic.db is stopped and the store opens", %{tmp_dir: dir} do
    seeded(dir)
    {port, pid} = hold(dir, "ipython_driver.py")

    log =
      capture_log(fn ->
        {:ok, s} = EventStore.start_link(opts(dir, []))
        assert :ok = EventStore.await_ready(s, 15_000)
        GenServer.stop(s)
      end)

    assert_receive {^port, {:exit_status, _}}, 5_000
    assert log =~ "stopped our stray lock holder pid #{pid}"
    assert log =~ "ipython_driver.py"
  end

  test "a holder that is not ours makes the store give up at once, naming it", %{tmp_dir: dir} do
    seeded(dir)
    {_port, pid} = hold(dir, "other_reader.py")
    Process.flag(:trap_exit, true)

    log =
      capture_log(fn ->
        t0 = System.monotonic_time(:millisecond)
        {:ok, s} = EventStore.start_link(opts(dir, []))
        assert {:error, {:down, {:locked, msg}}} = EventStore.append(s, "t", [%{"type" => "a.y", "payload" => %{}}])
        assert_receive {:EXIT, ^s, {:locked, _}}, 5_000
        # lock_wait is 20 s: it did not wait for the deadline
        assert System.monotonic_time(:millisecond) - t0 < 5_000
        assert msg =~ "pid #{pid}"
        assert msg =~ "other_reader.py"
        assert msg =~ "not ours to stop"
      end)

    assert log =~ "giving up"
    assert File.dir?("/proc/#{pid}")
  end

  test "with store_stop_strays off a stray is named, not stopped", %{tmp_dir: dir} do
    seeded(dir)
    Polianka.Config.put_test(:store_stop_strays, false)
    {_port, pid} = hold(dir, "ipython_driver.py")
    Process.flag(:trap_exit, true)

    capture_log(fn ->
      {:ok, s} = EventStore.start_link(opts(dir, []))
      assert {:error, {:down, {:locked, msg}}} = EventStore.append(s, "t", [%{"type" => "a.y", "payload" => %{}}])
      assert_receive {:EXIT, ^s, {:locked, _}}, 5_000
      assert msg =~ "pid #{pid}"
      assert msg =~ "an agent ipython kernel; stop it with: kill #{pid}"
      assert msg =~ "store_stop_strays is off"
    end)

    assert File.dir?("/proc/#{pid}")
  end
end
