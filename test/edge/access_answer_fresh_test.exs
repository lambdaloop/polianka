defmodule Polianka.Edge.AccessAnswerFreshTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.Restarts
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore

  setup do
    dir = Path.join(System.tmp_dir!(), "aaf_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    on_exit(fn -> File.rm_rf(dir) end)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"aaf_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)
    {:ok, tab: tab, pid: pid}
  end

  test "an allow adds the request to the access the session has now, not the card's snapshot", c do
    now = %{"write" => ["/a", "/b"], "network" => false}
    :ok = SessionTable.put(c.pid, %{"id" => "s1", "topic" => "t", "access" => now})
    st = %{stab: c.tab}
    stale = %{"write" => ["/a"], "network" => false}
    ask = %{"access" => %{"add" => %{"write" => ["/c"]}}}

    next = Restarts.fresh_next(st, "s1", ask, %{"option" => "allow"}, Map.put(stale, "write", ["/a", "/c"]))
    assert Enum.sort(next["write"]) == ["/a", "/b", "/c"]
  end

  test "an edit is kept as Lili wrote it", c do
    :ok = SessionTable.put(c.pid, %{"id" => "s1", "topic" => "t", "access" => %{"write" => ["/b"]}})
    st = %{stab: c.tab}
    ask = %{"access" => %{"add" => %{"write" => ["/c"]}}}
    mine = %{"write" => ["/only"]}
    assert Restarts.fresh_next(st, "s1", ask, %{"option" => "edit"}, mine) == mine
  end
end
