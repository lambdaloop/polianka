defmodule Polianka.EdgeLink.AppliedCmdReadTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeStore
  alias Polianka.EventStore.Sql

  @moduletag :tmp_dir

  test "an unreadable applied_cmds table is an error value, not a crash", %{tmp_dir: dir} do
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    assert EdgeStore.applied_get(db, "c1") == nil
    :ok = EdgeStore.applied_put(db, "c1", %{"status" => "applied"})
    assert %{"status" => "applied"} = EdgeStore.applied_get(db, "c1")

    Sql.exec!(db, "DROP TABLE applied_cmds")
    assert {:error, _} = EdgeStore.applied_get(db, "c1")
    EdgeStore.close(db)
  end
end
