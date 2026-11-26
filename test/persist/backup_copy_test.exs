defmodule Polianka.Persist.BackupCopyTest do
  use ExUnit.Case, async: false
  alias Polianka.Persist.Db

  test "snapshot writes a readable edge_state.db copy" do
    :ok = Db.put(:snap_kind, "k", 1, "v")
    dest = Path.join(System.tmp_dir!(), "edge_state_snap_#{System.unique_integer([:positive])}.db")
    assert :ok = Db.snapshot(dest)
    assert File.stat!(dest).size > 0
    File.rm(dest)
  end
end
