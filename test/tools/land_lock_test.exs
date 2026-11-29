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

    Trees.with_land_lock(ctx, fn ->
      File.write!(Path.join(lock, "owner"), "1 1 someone else\n")
    end)

    assert File.read!(Path.join(lock, "owner")) == "1 1 someone else\n"
  end
end
