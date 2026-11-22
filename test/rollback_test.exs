defmodule Polianka.RollbackTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Rollback}

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-rb-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :"rb_store_#{System.unique_integer([:positive])}"
    start_supervised!({EventStore, path: Path.join(dir, "core.db"), name: store, backups_dir: Path.join(dir, "b")})
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, store: store}
  end

  defp ev(i, extra \\ %{}) do
    Map.merge(%{"id" => "e#{i}", "topic" => "t1", "node" => "n1", "type" => "post.created", "class" => "behavior",
      "origin" => "ext", "ts" => "2026-11-21T00:00:00Z", "payload" => %{"i" => i}}, extra)
  end

  defp rows(path) do
    {:ok, c} = Exqlite.Sqlite3.open(path)
    {:ok, s} = Exqlite.Sqlite3.prepare(c, "SELECT id, class, origin, json_extract(payload, '$.i') FROM events ORDER BY rowid")
    {:ok, r} = Exqlite.Sqlite3.fetch_all(c, s)
    Exqlite.Sqlite3.close(c)
    r
  end

  test "copies core events into a hub-compatible table and resumes after a restart", %{dir: dir, store: store} do
    {:ok, _} = EventStore.append(store, "t1", Enum.map(1..2500, &ev/1))
    path = Path.join(dir, "rollback.db")
    pid = start_supervised!({Rollback, path: path, store: store, name: :rb1}, id: :rb1)
    :ok = Rollback.sync(:rb1)
    wait(fn -> not Rollback.info(:rb1).catching_up end)
    assert length(rows(path)) == 2500
    stop_supervised!(:rb1)
    refute Process.alive?(pid)

    {:ok, _} = EventStore.append(store, "t1", [ev(9001, %{"class" => "weird", "origin" => "edge"})])
    start_supervised!({Rollback, path: path, store: store, name: :rb2}, id: :rb2)
    wait(fn -> not Rollback.info(:rb2).catching_up and length(rows(path)) == 2501 end)
    assert List.last(rows(path)) == ["e9001", "infra", "hub", 9001]
    assert Rollback.info(:rb2).written == 1
  end

  test "events missed by announcements are copied by the next tick, in core order", %{dir: dir, store: store} do
    path = Path.join(dir, "rollback.db")
    pid = start_supervised!({Rollback, path: path, store: store, name: :rb3}, id: :rb3)
    wait(fn -> not Rollback.info(:rb3).catching_up end)
    # nothing is subscribed for a non-default store: these commits are never announced
    {:ok, _} = EventStore.append(store, "t2", [ev(1, %{"topic" => "t2"})])
    {:ok, _} = EventStore.append(store, "t1", [ev(2)])
    send(pid, :tick)
    wait(fn -> length(rows(path)) == 2 end)
    # an announcement carrying a different body is only a trigger: stored values win
    {:ok, _} = EventStore.append(store, "t1", [ev(3)])
    send(pid, {:appended, "t1", [ev(3, %{"ts" => nil, "class" => "bogus"})]})
    wait(fn -> length(rows(path)) == 3 end)
    assert Enum.map(rows(path), &hd/1) == ["e1", "e2", "e3"]
    assert Enum.at(rows(path), 2) == ["e3", "behavior", "ext", 3]
  end

  defp wait(f, n \\ 200) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("timed out")
      true -> Process.sleep(25); wait(f, n - 1)
    end
  end
end
