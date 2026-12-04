defmodule Polianka.Migrate.RollbackUseTest do
  # Rollback of a finished window after the topic nodes ran: events the nodes wrote, a runtime row, a new blob and
  # a topic made on a node come back; a corrupt blob stops the rollback; every step can be killed and rerun.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Polianka.Config
  alias Polianka.EdgeStore
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Migrate.{FakeLive, Journal, Window}
  alias Polianka.Topic.Export.Verify
  alias Polianka.Topic.{Owner, Store}
  alias Polianka.TopicLink.{Catalog, Inbox}
  alias Polianka.TopicNode.Registry

  @blob "bytes a node wrote"
  @sha :crypto.hash(:sha256, @blob) |> Base.encode16(case: :lower)

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-ru-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a", "b"])
    %{runtime_db: rt} = FakeLive.hub_fixture(dir, store)
    FakeLive.start(%{"a" => [head: 3, sessions: []], "b" => [head: 2, sessions: []]}, runtime_db: rt)
    {:ok, nodes} = Agent.start_link(fn -> %{stopped: MapSet.new(), calls: []} end)

    on_exit(fn ->
      Owner.thaw_all()
      for t <- ~w(a b), do: Owner.unmark(t)
      FakeLive.unflag()
      FakeLive.stop()
      Config.delete_test(:migration_fault)
      Config.delete_test(:migration_window_enabled)
      File.rm_rf(dir)
    end)

    topics = Path.join(dir, "topics")

    node_fun = fn
      ["stop", id] ->
        Agent.update(nodes, &%{&1 | stopped: MapSet.put(&1.stopped, id), calls: [{:stop, id} | &1.calls]})
        {:ok, "stopping"}

      ["status", id] ->
        if MapSet.member?(Agent.get(nodes, & &1.stopped), id), do: {:error, {1, "down"}}, else: {:ok, "{}"}
    end

    opts = [
      store: store,
      live: FakeLive,
      journal: [dir: Path.join(dir, "migration"), echo: nil],
      preflight: FakeLive.preflight_opts(dir),
      work_dir: Path.join(dir, "work"),
      blobs_dir: Path.join(dir, "blobs"),
      poll_ms: 10,
      stable_ms: 10,
      close_ms: 300,
      drain_ms: 300,
      ack_ms: 50,
      stop_ms: 300,
      node_fun: node_fun,
      smoke_fun: &smoke(topics, &1)
    ]

    assert {:ok, %{state: "done"}} = Window.run(opts)
    %{opts: opts, store: store, dir: dir, topics: topics, rt: rt, nodes: nodes}
  end

  defp smoke(topics, id) do
    {:ok, db} = Sqlite3.open(Path.join([topics, id, "topic.db"]), mode: :readonly)
    [[head]] = Verify.rows(db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [id])
    Sqlite3.close(db)
    {:ok, %{"head_seq" => head, "schema_version" => Store.schema_version()}}
  end

  # what a node did while it ran: two events (one names a new blob), a session row, an applied command
  defp use_nodes(c) do
    {:ok, db} = Sqlite3.open(Path.join([c.topics, "a", "topic.db"]))

    for {seq, payload} <- [{4, %{"id" => "pa4"}}, {5, %{"id" => "pa5", "blob" => "sha256:" <> @sha}}] do
      {:ok, _} =
        Sql.all(
          db,
          "INSERT INTO events (id, topic, seq, ts, received_at, type, class, origin, v, payload) VALUES (?1, 'a', ?2, ?3, ?3, 'post.created', 'fact', 'node', 1, ?4)",
          ["a-#{seq}", seq, "2026-12-04T10:00:0#{seq}Z", JSON.encode!(payload)]
        )
    end

    Sqlite3.close(db)

    path = Polianka.Blobs.path(Path.join([c.topics, "a", "blobs"]), @sha)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, EventStore.zstd(@blob))

    rdb = EdgeStore.open(Path.join([c.topics, "a", "runtime.db"]))

    :ok =
      EdgeStore.kv_put_many(rdb, [
        {"s:w2", %{"topic" => "a", "role" => "worker"}},
        {"session_index", ["m1", "w1", "w2"]}
      ])

    :ok = EdgeStore.applied_put(rdb, "ap2", %{"topic" => "a", "status" => "ok"})
    EdgeStore.close(rdb)

    File.mkdir_p!(Path.join(c.topics, "zzz"))
    File.write!(Path.join([c.topics, "zzz", "topic.db"]), "x")
  end

  defp enable(fault) do
    Config.put_test(:migration_window_enabled, true)
    Config.put_test(:migration_fault, fault)
  end

  defp in_process(fun) do
    caller = self()

    spawn_monitor(fn ->
      Process.put(:"$callers", [caller])
      send(caller, {:result, fun.()})
    end)
  end

  defp owners(store), do: store |> Catalog.all() |> Map.new(fn {t, r} -> {t, r["owner"]} end)

  test "what only the nodes hold comes back, then every owner is live", c do
    use_nodes(c)
    assert :ok = Window.rollback(c.opts)

    # the replica holds the node's events with their ids; the other topic is untouched
    assert Reader.last_seq(c.store, "a") == 5
    assert {:ok, evs} = EventStore.read(c.store, "a", 3, 10)
    assert Enum.map(evs, & &1["id"]) == ["a-4", "a-5"]
    assert Reader.last_seq(c.store, "b") == 2

    # the new blob is in the hub's blobs dir, hardlinked from the node's, and indexed
    hub = Polianka.Blobs.path(c.opts[:blobs_dir], @sha)
    assert File.regular?(hub)

    assert File.stat!(hub).inode ==
             File.stat!(Polianka.Blobs.path(Path.join([c.topics <> "/a.used-1", "blobs"]), @sha)).inode

    assert {:ok, [[@sha]]} = Reader.q(c.store, "SELECT sha256 FROM blobs WHERE sha256 = ?1", [@sha], 5_000)

    # the runtime rows went back to the live runtime
    assert Enum.any?(FakeLive.calls(), fn
             {:restore_rows, "a", %{sessions: s}} -> "w2" in Enum.map(s, & &1["id"])
             _ -> false
           end)

    db = EdgeStore.open(c.rt)
    assert %{"topic" => "a"} = EdgeStore.kv_get(db, "s:w2")
    assert %{"status" => "ok"} = EdgeStore.applied_get(db, "ap2")
    EdgeStore.close(db)

    # the commands waiting in the inbox keep their ids and are listed
    assert [%{"id" => "c-pending-a"}] = Inbox.pending(c.store, "a")
    lines = Journal.read(1, dir: Path.join(c.dir, "migration"))
    assert Enum.any?(lines, &(&1["topic"] == "a" and &1["msg"] =~ "c-pending-a"))
    # a topic dir the window did not move is listed and kept
    assert Enum.any?(lines, &(&1["topic"] == "zzz"))
    assert File.regular?(Path.join([c.topics, "zzz", "topic.db"]))

    # every owner live, marks and registry gone, dirs set aside (never deleted), hub thawed
    assert owners(c.store) == %{"a" => "live", "b" => "live"}
    assert Owner.local?("a") and Owner.window() == nil
    assert Registry.read(c.topics) == %{}
    assert File.dir?(c.topics <> "/a.used-1") and File.dir?(c.topics <> "/b.used-1")
    refute File.exists?(Path.join(c.topics, "a"))
    assert %{"state" => "rolled_back"} = Catalog.window_get(c.store)
    assert Agent.get(c.nodes, & &1.calls) |> Enum.map(&elem(&1, 1)) |> Enum.sort() == ["a", "b"]
  end

  test "the replica that already holds the events is not given them twice", c do
    use_nodes(c)
    {:ok, db} = Sqlite3.open(Path.join([c.topics, "a", "topic.db"]), mode: :readonly)

    rows =
      Verify.rows(
        db,
        "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE topic = 'a' AND seq > 3 ORDER BY seq",
        []
      )

    Sqlite3.close(db)
    assert {:ok, 5, 2} = Polianka.TopicLink.Replica.apply(c.store, "a", Enum.map(rows, &Reader.decode/1))

    assert :ok = Window.rollback(c.opts)
    assert Reader.last_seq(c.store, "a") == 5
    assert {:ok, evs} = EventStore.read(c.store, "a", 0, 100)
    assert length(evs) == 5
  end

  test "a corrupt blob fails the rollback, the hub stays frozen, a rerun after the fix finishes", c do
    use_nodes(c)
    path = Polianka.Blobs.path(Path.join([c.topics, "a", "blobs"]), @sha)
    File.write!(path, EventStore.zstd("not what the name says"))

    assert {:error, {:blob, "a", {:blob_corrupt, @sha}}} = Window.rollback(c.opts)
    assert %{"state" => "rolling_back"} = Catalog.window_get(c.store)
    assert Owner.window() != nil
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}
    refute File.exists?(Polianka.Blobs.path(c.opts[:blobs_dir], @sha))

    File.write!(path, EventStore.zstd(@blob))
    assert :ok = Window.rollback(c.opts)
    assert owners(c.store) == %{"a" => "live", "b" => "live"}
  end

  test "a node that does not stop keeps the rollback from going on", c do
    opts =
      Keyword.put(c.opts, :node_fun, fn
        ["stop", _] -> {:ok, "stopping"}
        ["status", _] -> {:ok, "{}"}
      end)

    assert {:error, {:node_still_up, "a"}} = Window.rollback(opts)
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}
    assert Owner.window() != nil
  end

  for step <- ~w(r_freeze r_stop r_catch_up r_restore r_flip), pos <- ~w(before after) do
    test "killed at #{pos}:#{step}, a second rollback finishes and never leaves two owners", c do
      use_nodes(c)
      enable("#{unquote(pos)}:#{unquote(step)}=exit")
      {_pid, ref} = in_process(fn -> Window.rollback(c.opts) end)
      assert_receive {:DOWN, ^ref, _, _, :fault}, 10_000

      assert Enum.uniq(Map.values(owners(c.store))) in [["topic_node"], ["live"]]

      Config.put_test(:migration_fault, "")
      assert :ok = Window.rollback(c.opts)
      assert owners(c.store) == %{"a" => "live", "b" => "live"}
      assert Reader.last_seq(c.store, "a") == 5
      assert Owner.window() == nil
    end
  end
end
