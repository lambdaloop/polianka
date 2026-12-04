defmodule Polianka.TopicNode.HubSessionsTest do
  # a topic node keeps the hub-era jcode session of each session it took over (universal-fish, 12-04)
  use ExUnit.Case, async: false
  alias Exqlite.Sqlite3
  alias Polianka.Persist.Db
  alias Polianka.TopicNode.HubSessions

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-hs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, db: Path.join(dir, "edge_state.db")}
  end

  # a hub edge_state.db as Persist.Db writes it (WAL, exclusive), rows `{key, body map, updated_ms}`
  def hub_db(db, rows, opts \\ []) do
    {:ok, c} = Sqlite3.open(db)
    :ok = Sqlite3.execute(c, "PRAGMA journal_mode=WAL")

    :ok =
      Sqlite3.execute(
        c,
        "CREATE TABLE k_session_state (key TEXT PRIMARY KEY, v INTEGER NOT NULL, body BLOB NOT NULL, updated_ms INTEGER NOT NULL)"
      )

    for {k, m, u} <- rows do
      {:ok, st} = Sqlite3.prepare(c, "INSERT INTO k_session_state VALUES (?1, 1, ?2, ?3)")
      :ok = Sqlite3.bind(st, [k, {:blob, JSON.encode!(m)}, u])
      :done = Sqlite3.step(c, st)
      Sqlite3.release(c, st)
    end

    # keep: the writer stays open (its WAL holds the rows), as the live hub's does
    if opts[:keep], do: c, else: Sqlite3.close(c)
  end

  defp key(home, sid), do: Path.join(home, "polianka-session.#{sid}.json")

  test "rows are the topic's sessions only, matched by key and body id", %{db: db} do
    hub_db(db, [
      {key("/h", "m1"), %{"id" => "m1", "jsid" => "session_a"}, 1},
      {key("/h", "w1"), %{"id" => "w1", "jsid" => "session_b"}, 2},
      {key("/h", "x9"), %{"id" => "x9", "jsid" => "session_c"}, 3},
      # a row whose key names m1 but whose body is another session's is not m1's
      {key("/other", "m1"), %{"id" => "zz", "jsid" => "session_d"}, 4}
    ])

    assert {:ok, rows} = HubSessions.rows(db, ["m1", "w1"])
    assert Enum.map(rows, &JSON.decode!(&1.body)["jsid"]) |> Enum.sort() == ["session_a", "session_b"]
    assert HubSessions.rows(db <> ".missing", ["m1"]) == {:ok, []}
  end

  test "find prefers the row at the session's own key, else its newest", %{db: db} do
    hub_db(db, [
      {key("/old", "m1"), %{"id" => "m1", "jsid" => "session_old"}, 1},
      {key("/new", "m1"), %{"id" => "m1", "jsid" => "session_new"}, 9},
      {key("/node", "m1"), %{"id" => "m1", "jsid" => "session_here"}, 5}
    ])

    assert JSON.decode!(HubSessions.find("m1", key("/node", "m1"), db).body)["jsid"] == "session_here"
    assert JSON.decode!(HubSessions.find("m1", key("/elsewhere", "m1"), db).body)["jsid"] == "session_new"
    assert HubSessions.find("m1", key("/node", "m1"), nil) == nil
  end

  test "the hub's open writer (exclusive, rows still in its WAL) never blocks the read", %{db: db} do
    c = hub_db(db, [{key("/h", "m1"), %{"id" => "m1", "jsid" => "session_wal"}, 1}], keep: true)
    :ok = Sqlite3.execute(c, "PRAGMA locking_mode=EXCLUSIVE")
    :ok = Sqlite3.execute(c, "INSERT INTO k_session_state VALUES ('/h/polianka-session.w1.json', 1, '{}', 2)")

    try do
      assert {:ok, [_, _]} = HubSessions.rows(db, ["m1", "w1"])
      assert HubSessions.hub_era?("m1", key("/h", "m1"), "session_wal", db)
      refute HubSessions.hub_era?("m1", key("/h", "m1"), "fake-1", db)
      refute HubSessions.hub_era?("m1", key("/h", "m1"), nil, db)
    after
      Sqlite3.close(c)
    end
  end

  test "seed writes the rows a node's Persist.Db reads", %{dir: dir, db: db} do
    hub_db(db, [{key("/h", "m1"), %{"id" => "m1", "jsid" => "session_a", "harness" => %{"epoch" => 3, "seq" => 41}}, 7}])

    {:ok, rows} = HubSessions.rows(db, ["m1"])
    node = Path.join(dir, "node")
    File.mkdir_p!(node)
    assert {:ok, 1} = HubSessions.seed(rows, node)

    {:ok, _} = Db.start_link(path: Path.join(node, "edge_state.db"), name: :hs_node)

    try do
      assert {:ok, {1, body}} = Db.get(:session_state, key("/h", "m1"), :hs_node)
      assert %{"jsid" => "session_a", "harness" => %{"epoch" => 3, "seq" => 41}} = JSON.decode!(body)
    after
      GenServer.stop(:hs_node)
    end
  end

  test "import copies the hub row under the node's key; nothing when the hub has none", %{dir: dir, db: db} do
    hub_db(db, [{key("/h", "m1"), %{"id" => "m1", "jsid" => "session_a"}, 1}])
    mine = key(Path.join(dir, "home"), "m1")
    assert %{"jsid" => "session_a"} = HubSessions.import("m1", mine, db)
    assert Polianka.Persist.get(:session_state, mine)["jsid"] == "session_a"
    assert HubSessions.import("w1", key(Path.join(dir, "home"), "w1"), db) == nil
  end
end
