defmodule Polianka.Tools.LandLockTest do
  use ExUnit.Case, async: true
  @tag :tmp_dir
  test "dead owner on this host is reclaimable", %{tmp_dir: d} do
    {:ok, h} = :inet.gethostname()
    File.write!(Path.join(d, "owner"), "999999 1 #{h}\n")
    assert Polianka.Tools.Worktree.land_owner_dead?(d)
    File.write!(Path.join(d, "owner"), "#{System.pid()} 1 #{h}\n")
    refute Polianka.Tools.Worktree.land_owner_dead?(d)
    File.write!(Path.join(d, "owner"), "999999 1 otherhost\n")
    refute Polianka.Tools.Worktree.land_owner_dead?(d)
  end

  alias Polianka.Tools.Worktree.Trees

  @tag :tmp_dir
  test "B181: a lock whose owner file is fresh is not stale however old the folder is", %{tmp_dir: d} do
    lock = Path.join(d, "l")
    File.mkdir_p!(lock)
    File.write!(Path.join(lock, "owner"), "999999 1 otherhost\n")
    File.touch!(lock, System.os_time(:second) - 3_600)
    refute Trees.lock_stale?(lock)
    File.touch!(Path.join(lock, "owner"), System.os_time(:second) - 3_600)
    assert Trees.lock_stale?(lock)
  end

  @tag :tmp_dir
  test "B181: the release leaves a lock that another holder took over", %{tmp_dir: d} do
    ctx = %{cwd: d, wt_root: d}
    lock = Path.join(Trees.dev(ctx), ".land.lock")

    Trees.with_land_lock(ctx, "test", fn _held ->
      File.write!(Path.join(lock, "owner"), "1 1 someone else\n")
    end)

    assert File.read!(Path.join(lock, "owner")) == "1 1 someone else\n"
  end

  # quint model stale_fixed: a holder that stalled loses the lock to a takeover and must not move main after it
  @tag :tmp_dir
  test "a holder whose lock was taken over has its guard fail and leaves the new holder's lock", %{tmp_dir: d} do
    ctx = %{cwd: d, wt_root: d}
    lock = Path.join(Trees.dev(ctx), ".land.lock")

    Trees.with_land_lock(ctx, "stalled", fn held ->
      assert held.()
      File.rm_rf!(lock)
      File.mkdir!(lock)
      File.write!(Path.join(lock, "owner"), "1 1 new holder\n")
      refute held.()
    end)

    assert File.read!(Path.join(lock, "owner")) == "1 1 new holder\n"
  end

  @tag :tmp_dir
  test "B181: two waiters that both find the lock stale never hold it at once", %{tmp_dir: d} do
    ctx = %{cwd: d, wt_root: d}
    lock = Path.join(Trees.dev(ctx), ".land.lock")
    File.mkdir_p!(lock)
    File.write!(Path.join(lock, "owner"), "999999 1 otherhost\n")
    File.touch!(Path.join(lock, "owner"), System.os_time(:second) - 3_600)
    inside = :counters.new(2, [])

    run = fn ->
      Trees.with_land_lock(ctx, "test", fn _held ->
        :counters.add(inside, 1, 1)
        :counters.put(inside, 2, max(:counters.get(inside, 2), :counters.get(inside, 1)))
        Process.sleep(500)
        :counters.sub(inside, 1, 1)
        :done
      end)
    end

    tasks = for _ <- 1..4, do: Task.async(run)
    results = Enum.map(tasks, &Task.await(&1, 30_000))
    assert Enum.all?(results, &(&1 == :done or &1 == {:ok, :done}))
    assert :counters.get(inside, 2) == 1
  end

  @tag :tmp_dir
  test "lands take the land lock in the order they queued", %{tmp_dir: d} do
    ctx = %{cwd: d, wt_root: d}
    me = self()

    holder =
      Task.async(fn ->
        Trees.with_land_lock(ctx, "holder", fn _held ->
          send(me, :holding)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :holding, 10_000

    waiters =
      for i <- 1..3 do
        t =
          Task.async(fn ->
            Trees.with_land_lock(ctx, "w#{i}", fn _held ->
              send(me, {:in, i})
              Process.sleep(50)
            end)
          end)

        # each waiter queues after the one before it
        Process.sleep(500)
        t
      end

    send(holder.pid, :release)
    Task.await(holder, 30_000)
    Enum.each(waiters, &Task.await(&1, 30_000))

    order =
      for _ <- 1..3 do
        receive do
          {:in, i} -> i
        after
          1_000 -> :timeout
        end
      end

    assert order == [1, 2, 3]
    refute File.exists?(Path.join(Trees.dev(ctx), ".land.lock"))
  end
end
