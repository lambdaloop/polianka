defmodule Polianka.Machine.TrialTest do
  use ExUnit.Case, async: true

  alias Polianka.Machine.Trial
  alias Polianka.Records.Store

  defp file_store do
    path = Path.join(System.tmp_dir!(), "trial_#{System.unique_integer([:positive])}.db")
    on_exit(fn -> File.rm(path) end)
    {:ok, db} = Exqlite.Sqlite3.open(path)
    Polianka.Records.Sql.create!(db)
    {path, {:conn, db}}
  end

  test "no store or an empty one passes: nothing to read" do
    assert Trial.check(nil) == {:ok, 0}
    assert Trial.check("/nonexistent/x.db") == {:ok, 0}
    {path, _} = file_store()
    assert Trial.check(path) == {:ok, 0}
  end

  test "reads the newest record of each kind the running release wrote" do
    {path, store} = file_store()
    {:ok, _} = Store.want(store, "hub", "release", "h1", owner: "machine:h1", data: %{"version" => "v2"})
    {:ok, _} = Store.want(store, "hub", "sandbox", "t1", owner: "machine:h1", data: %{"state" => "running"})
    assert Trial.check(path) == {:ok, 2}
  end

  test "a record older than schema N-1 fails the trial" do
    {path, {:conn, db} = store} = file_store()
    {:ok, _} = Store.want(store, "hub", "release", "h1", owner: "machine:h1", data: %{"version" => "v2"})
    :ok = Exqlite.Sqlite3.execute(db, "UPDATE records SET schema_v = -5")
    assert {:error, "release: schema -5 is older than N-1"} = Trial.check(path)
  end
end
