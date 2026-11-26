defmodule Polianka.Edge.SessionTableTest do
  use ExUnit.Case, async: false
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore

  test "put, get, parity and persistence round trip" do
    dir = Path.join(System.tmp_dir!(), "st-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    {:ok, pid} = GenServer.start(SessionTable, name: __MODULE__.T, db: db)
    :ets.delete_all_objects(SessionTable.table())
    r = %{"id" => "s1", "topic" => "t1", "status" => "running"}
    assert :ok = GenServer.call(pid, {:put, r})
    assert SessionTable.get("s1") == r
    assert SessionTable.sessions("t1") == %{"s1" => r}
    assert %{diffs: []} = SessionTable.parity(%{"s1" => r})
    assert [%{"why" => "differs"}] = SessionTable.parity(%{"s1" => %{r | "status" => "x"}}).diffs
    assert [%{"why" => "extra"}] = SessionTable.parity(%{}).diffs
    GenServer.call(pid, :flush)
    assert SessionTable.load(db) == %{"s1" => r}
    GenServer.stop(pid)
    EdgeStore.close(db)
  end

  test "shadow_put is a no-op while the flag is off" do
    assert SessionTable.shadow_put(%{"id" => "zz"}) == :off
  end
end
