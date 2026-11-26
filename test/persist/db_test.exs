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

  defp flag(kind, on), do: :persistent_term.put({Polianka.Flags, Persist.flag(kind)}, %{default: false, topics: if(on, do: MapSet.new(["_persist"]), else: MapSet.new())})

  setup do
    on_exit(fn -> for k <- ~w(broker_grants project_roots broker_request root_state actions_state)a, do: :persistent_term.erase({Polianka.Flags, Persist.flag(k)}) end)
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

  test "dual write: file bytes unchanged, db holds the same bytes, reads come from the db", %{dir: dir} do
    f = Path.join(dir, "broker_grants.json")
    flag(:broker_grants, true)
    :ok = Persist.put(:broker_grants, f, %{"a" => 1})
    assert File.read!(f) == JSON.encode!(%{"a" => 1})
    assert {:ok, {1, body}} = Db.get(:broker_grants, f)
    assert body == File.read!(f)
    File.rm!(f)
    assert Persist.get(:broker_grants, f) == %{"a" => 1}
  end

  test "Latest with a kind also writes the db when the flag is on, and Persist.get reads it", %{dir: dir} do
    f = Path.join(dir, "root.json")
    flag(:root_state, true)
    w = Latest.new(f, :t, :root_state)
    Latest.put(w, JSON.encode!(%{"a" => 2}))
    :ok = Latest.flush(w)
    assert File.read!(f) == JSON.encode!(%{"a" => 2})
    Process.sleep(300)
    Db.flush()
    assert {:ok, {1, _}} = Db.get(:root_state, f)
    File.rm!(f)
    assert Persist.get(:root_state, f) == %{"a" => 2}
  end

  test "flag off: db is not touched", %{dir: dir} do
    f = Path.join(dir, "g.json")
    :ok = Persist.put(:broker_grants, f, %{"a" => 1})
    assert :none = Db.get(:broker_grants, f)
  end

  test "migrate moves the file, is idempotent and keeps the old file", %{dir: dir} do
    f = Path.join(dir, "g.json")
    File.write!(f, JSON.encode!(%{"a" => 1}))
    assert :ok = Persist.migrate(:broker_grants, f, ~D[2026-11-26])
    refute File.exists?(f)
    assert File.exists?(f <> ".migrated-2026-11-26")
    assert {:ok, {1, _}} = Db.get(:broker_grants, f)
    assert :skip = Persist.migrate(:broker_grants, f)
  end

  test "not running returns an error, not a crash" do
    assert {:error, :not_running} = Db.get(:broker_grants, "x", :nope)
  end
end
