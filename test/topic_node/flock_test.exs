defmodule Polianka.TopicNode.FlockTest do
  use ExUnit.Case, async: true

  alias Polianka.TopicNode.Flock

  setup do
    dir = Path.join(System.tmp_dir!(), "pe_flock_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, path: Path.join(dir, "x.lock")}
  end

  test "an exclusive lock is seen by another OS process and goes away on release", %{path: path} do
    refute Flock.held?(path)
    assert {:ok, lock} = Flock.take(path)
    assert Flock.held?(path)
    # the second contender is a separate flock(1) process, not this VM
    assert {_, 1} = System.cmd("/usr/bin/flock", ["-n", "-x", path, "true"], env: [])
    assert {:error, :busy} = Flock.take(path)
    assert :ok = Flock.release(lock)
    refute Flock.held?(path)
    assert {_, 0} = System.cmd("/usr/bin/flock", ["-n", "-x", path, "true"], env: [])
  end

  test "shared locks stack and block an exclusive taker", %{path: path} do
    assert {:ok, a} = Flock.take(path, mode: :shared)
    assert {:ok, b} = Flock.take(path, mode: :shared)
    assert {:error, :busy} = Flock.take(path)
    assert Flock.held?(path)
    Flock.release(a)
    assert {:error, :busy} = Flock.take(path)
    Flock.release(b)
    assert {:ok, c} = Flock.take(path)
    Flock.release(c)
  end

  test "a lock is released when its owner process dies", %{path: path} do
    parent = self()

    {pid, mon} =
      spawn_monitor(fn ->
        {:ok, _} = Flock.take(path)
        send(parent, :locked)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :locked, 5_000
    assert Flock.held?(path)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^mon, _, _, _}
    Polianka.TestWait.until(fn -> not Flock.held?(path) end)
  end

  test "release of nil and of a closed port is harmless", %{path: path} do
    assert :ok = Flock.release(nil)
    {:ok, lock} = Flock.take(path)
    assert :ok = Flock.release(lock)
    assert :ok = Flock.release(lock)
  end

  test "a waiting take gets the lock once it is freed", %{path: path} do
    {:ok, lock} = Flock.take(path)
    task = Task.async(fn -> Flock.take(path, wait_ms: 5_000) end)

    receive do
    after
      300 -> :ok
    end

    Flock.release(lock)
    assert {:ok, other} = Task.await(task, 10_000)
    Flock.release(other)
  end
end
