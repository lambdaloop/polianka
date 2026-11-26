defmodule Polianka.Persist.WriteErrorTest do
  @moduledoc """
  A failed db write is an `{:error, reason}` for the caller, never a MatchError crash inside a GenServer:
  `Persist.update/3`, `Persist.move/3`, `Grants.rebuild/2` and `record/2` (sync kinds: the async `project_roots` queue is retried by Db, see db_test).
  Sync (not async) because it swaps the shared edge_state.db connection for a closed one for a moment.
  """
  use ExUnit.Case, async: false
  alias Polianka.Broker.Grants
  alias Polianka.Persist
  alias Polianka.Persist.Db

  @moduletag :tmp_dir

  defp with_broken_db(fun) do
    good = :sys.get_state(Db).db
    {:ok, dead} = Exqlite.Sqlite3.open(":memory:")
    :ok = Exqlite.Sqlite3.close(dead)
    :sys.replace_state(Db, &%{&1 | db: dead, tables: MapSet.new()})

    try do
      fun.()
    after
      :sys.replace_state(Db, &%{&1 | db: good, tables: MapSet.new()})
    end
  end

  test "Persist.update and move return the error", %{tmp_dir: d} do
    f = Path.join(d, "a.json")
    rec = %{"g1" => %{"grant" => "g1", "state" => "open"}}
    assert :ok = Persist.put(:broker_grants, f, rec)

    with_broken_db(fn ->
      assert {:error, _} = Persist.update(:broker_grants, f, &Map.put(&1, "g2", %{}))
      assert Persist.move(:broker_grants, f, Path.join(d, "b.json")) != :ok
    end)

    assert map_size(Persist.get(:broker_grants, f)) == 1
  end

  test "Grants.rebuild, restore and record return the error", %{tmp_dir: d} do
    f = Path.join(d, "broker_grants.json")
    rows = [%{"id" => "g1", "grant" => "g1", "scope" => %{}, "state" => "open"}]

    with_broken_db(fn ->
      assert {:error, _} = Grants.rebuild(rows, f)
      assert {:error, _} = Grants.record(f, %{"op" => "created", "grant" => "g2", "scope" => %{}})
    end)

    assert %{"g1" => _} = Grants.rebuild(rows, f)
  end
end
