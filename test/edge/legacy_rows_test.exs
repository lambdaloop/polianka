defmodule Polianka.Edge.Node.LegacyRowsTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Node.LegacyRows
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore

  test "texts keep the old order: pending_extra, after_restart, held (maps give their text)" do
    r = %{"held" => [%{"text" => "c"}], "after_restart" => ["b"], "pending_extra" => ["a1", "a2"]}
    assert LegacyRows.texts(r) == ["a1", "a2", "b", "c"]
    assert LegacyRows.texts(%{"id" => "s"}) == []
  end

  test "migrate drops the old keys once and leaves current rows alone" do
    dir = Path.join(System.tmp_dir!(), "lr_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"lr_test_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)

    :ok =
      SessionTable.put(pid, %{
        "id" => "old",
        "topic" => "t",
        "status" => "stopped",
        "held" => ["x"],
        "after_restart" => ["y"]
      })

    :ok = SessionTable.put(pid, %{"id" => "new", "topic" => "t", "status" => "live"})
    st = %{stab: tab, stab_pid: pid, inst: :no_such_inst, mirror: nil, o: %{}}

    assert LegacyRows.migrate(st) == :ok
    assert SessionTable.get(tab, "old") == %{"id" => "old", "topic" => "t", "status" => "stopped"}
    assert SessionTable.get(tab, "new") == %{"id" => "new", "topic" => "t", "status" => "live"}
    # second boot: nothing left to move
    assert LegacyRows.migrate(st) == :ok
  end
end
