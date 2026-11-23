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
end
