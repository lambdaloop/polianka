defmodule Polianka.Persist.DbTest do
  use ExUnit.Case, async: false
  alias Polianka.Persist
  alias Polianka.Persist.Db
  alias Polianka.Persist.Latest

  setup do
    dir = Path.join(System.tmp_dir!(), "persist_db_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  test "put/get/list/delete in the db", %{} do
    k = "a#{System.unique_integer([:positive])}"
    assert :ok = Db.put(:broker_grants, k, 1, "{}")
    assert {:ok, {1, "{}"}} = Db.get(:broker_grants, k)
    assert {:ok, keys} = Db.list(:broker_grants)
    assert k in keys
    assert :ok = Db.delete(:broker_grants, k)
    assert :none = Db.get(:broker_grants, k)
  end

  test "coalesce keeps the latest and flushes on terminate", %{dir: dir} do
    path = Path.join(dir, "own.db")
    {:ok, pid} = Db.start_link(path: path, name: :own_db)
    for i <- 1..5, do: Db.put_async(:project_roots, "k", 1, "v#{i}", :own_db)
    assert {:ok, {1, "v5"}} = Db.get(:project_roots, "k", :own_db)
    GenServer.stop(pid)
    {:ok, _} = Db.start_link(path: path, name: :own_db)
    assert {:ok, {1, "v5"}} = Db.get(:project_roots, "k", :own_db)
  end

  test "put writes the db row, not a file; get reads it back", %{dir: dir} do
    f = Path.join(dir, "broker_grants.json")
    :ok = Persist.put(:broker_grants, f, %{"a" => 1})
    refute File.exists?(f)
    assert {:ok, {1, body}} = Db.get(:broker_grants, f)
    assert body == JSON.encode!(%{"a" => 1})
    assert Persist.get(:broker_grants, f) == %{"a" => 1}
  end

  test "Latest with a kind writes through Persist and Persist.get reads it", %{dir: dir} do
    f = Path.join(dir, "root.json")
    w = Latest.new(f, :t, :root_state)
    Latest.put(w, JSON.encode!(%{"a" => 2}))
    :ok = Latest.flush(w)
    refute File.exists?(f)
    assert Persist.get(:root_state, f) == %{"a" => 2}
  end

  test "a failed flush keeps the queued rows and the next flush writes them", %{dir: dir} do
    path = Path.join(dir, "retry.db")
    {:ok, _} = Db.start_link(path: path, name: :retry_db)
    :ok = Db.put(:project_roots, "warm", 1, "w", :retry_db)
    good = :sys.get_state(:retry_db).db
    :ok = Exqlite.Sqlite3.close(good)

    Db.put_async(:project_roots, "k", 1, "queued", :retry_db)
    assert {:error, :pending} = Db.flush(:retry_db)
    assert map_size(:sys.get_state(:retry_db).pending) == 1
    assert {:ok, {1, "queued"}} = Db.get(:project_roots, "k", :retry_db)

    {:ok, db} = Exqlite.Sqlite3.open(path)
    :sys.replace_state(:retry_db, &%{&1 | db: db})
    assert :ok = Db.flush(:retry_db)
    assert :sys.get_state(:retry_db).pending == %{}
    assert {:ok, {1, "queued"}} = Db.get(:project_roots, "k", :retry_db)
  end

  test "not running returns an error, not a crash" do
    assert {:error, :not_running} = Db.get(:broker_grants, "x", :nope)
  end
end
