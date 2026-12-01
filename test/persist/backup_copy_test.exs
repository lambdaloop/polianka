defmodule Polianka.Persist.BackupCopyTest do
  use ExUnit.Case, async: false
  alias Polianka.Persist.Db

  # the scratch copy lives in data_dir, which every partitioned BEAM of one run shares: give each test its own dir
  setup do
    Polianka.Config.put_test(:data_dir, PoliankaWeb.Fixtures.tmp_dir!("pe_snap"))
    on_exit(fn -> Polianka.Config.delete_test(:data_dir) end)
    :ok
  end

  test "snapshot writes a readable edge_state.db copy" do
    :ok = Db.put(:snap_kind, "k", 1, "v")
    dest = Path.join(System.tmp_dir!(), "edge_state_snap_#{System.unique_integer([:positive])}.db")
    assert :ok = Db.snapshot(dest)
    assert File.stat!(dest).size > 0
    File.rm(dest)
  end

  test "the writer only runs the local VACUUM INTO: a slow destination copy never holds it" do
    dir = Path.join(System.tmp_dir!(), "edge_state_snap_dir_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    :ok = Db.put(:snap_kind, "k2", 1, "v")
    # dest's parent is a regular file, so the copy fails after the writer's part is done
    File.mkdir_p!(dir)
    blocker = Path.join(dir, "blocker")
    File.write!(blocker, "x")
    assert {:error, _} = Db.snapshot(Path.join(blocker, "edge_state.db"))
    # the writer is free and no scratch file is left behind
    assert :ok = Db.put(:snap_kind, "k3", 1, "v")
    leftovers = Path.wildcard(Path.join(Polianka.Config.get(:data_dir), "edge_state.snapshot.*"))
    assert leftovers == []
  end

  test "snapshot is taken in the caller: the writer replies before the copy finishes" do
    :ok = Db.put(:snap_kind, "k4", 1, "v")
    dest = Path.join(System.tmp_dir!(), "edge_state_snap_#{System.unique_integer([:positive])}.db")
    task = Task.async(fn -> Db.snapshot(dest) end)

    assert :ok = Db.put(:snap_kind, "k5", 1, "v")
    assert :ok = Task.await(task, 10_000)
    assert File.stat!(dest).size > 0
    File.rm(dest)
  end
end
