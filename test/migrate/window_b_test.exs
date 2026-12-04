defmodule Polianka.Migrate.WindowBTest do
  # The data plane of the window against a fake live node: a real hub store, a real runtime.db, a stand-in for the
  # smoke boot. Export, flip, smoke and thaw; all or nothing; rollback before and right after the flip.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Polianka.Config
  alias Polianka.EdgeStore
  alias Polianka.Migrate.{FakeLive, Journal, Smoke, Window}
  alias Polianka.Topic.Export.Verify
  alias Polianka.Topic.{Owner, Store}
  alias Polianka.TopicLink.{Catalog, Inbox}
  alias Polianka.TopicNode.Registry

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-wb-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a", "b"])
    %{runtime_db: rt} = FakeLive.hub_fixture(dir, store)

    on_exit(fn ->
      Owner.thaw_all()
      for t <- ~w(a b), do: Owner.unmark(t)
      FakeLive.unflag()
      FakeLive.stop()
      Config.delete_test(:migration_fault)
      Config.delete_test(:migration_window_enabled)
      File.rm_rf(dir)
    end)

    live = %{
      "a" => [head: 3, sessions: [%{"id" => "m1", "status" => "live"}, %{"id" => "w1", "status" => "live"}]],
      "b" => [head: 2, sessions: [%{"id" => "m2", "status" => "live"}]]
    }

    FakeLive.start(live, runtime_db: rt)
    topics_dir = Path.join(dir, "topics")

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
      smoke_fun: &smoke(topics_dir, &1)
    ]

    %{opts: opts, store: store, dir: dir, topics: topics_dir, rt: rt}
  end

  # what the node's read-only boot reports: the head of the topic.db it finds
  defp smoke(topics, id, bump \\ 0) do
    {:ok, db} = Sqlite3.open(Path.join([topics, id, "topic.db"]), mode: :readonly)
    [[head]] = Verify.rows(db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [id])
    Sqlite3.close(db)
    {:ok, %{"head_seq" => head + bump, "schema_version" => Store.schema_version()}}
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

  defp live_again(store, topics, dir) do
    assert Enum.all?(Map.values(owners(store)), &(&1 == "live"))
    assert Owner.window() == nil
    assert Owner.local?("a")
    assert Registry.read(topics) == %{}
    refute File.exists?(Path.join(topics, "a"))
    refute File.exists?(Path.join(topics, "b"))
    refute File.exists?(Path.join(dir, "work/stage"))
  end

  test "export, flip, smoke and thaw: every topic ends on its node", c do
    assert {:ok, %{epoch: 1, state: "done"}} = Window.run(c.opts)

    for t <- ~w(a b), f <- ~w(topic.db runtime.db export.json pending_cmds.json) do
      assert File.regular?(Path.join([c.topics, t, f])), "#{t}/#{f}"
    end

    assert %{"a" => %{"owner" => "topic_node", "slug" => "a", "cwd" => "/work/a", "window_epoch" => 1}} =
             Catalog.all(c.store)

    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}
    refute Owner.local?("a")
    assert Owner.window() == nil
    assert %{"a" => %{"slug" => "a", "cwd" => "/work/a"}, "b" => _} = Registry.read(c.topics)

    # the topic's own rows only, the global rows whole
    db = EdgeStore.open(Path.join([c.topics, "a", "runtime.db"]))
    assert Enum.sort(EdgeStore.kv_get(db, "session_index")) == ["m1", "w1"]
    assert EdgeStore.kv_get(db, "s:m2") == nil
    assert EdgeStore.kv_get(db, "policy") == %{"p" => 1}
    assert EdgeStore.kv_get(db, "topic_settings:a") == %{"x" => 1}
    assert %{"status" => "ok"} = EdgeStore.applied_get(db, "ap1")
    EdgeStore.close(db)

    # the pending commands of the old edge log came along with their ids
    assert [%{"id" => "c-pending-a"}] = Inbox.pending(c.store, "a")
    assert [%{"id" => "c-pending-b"}] = Inbox.pending(c.store, "b")

    # no session start, spawn or restart in the whole window: the live node only closed
    assert Enum.all?(FakeLive.calls(), &match?({:close, _, true}, &1))

    lines = Journal.read(1, dir: Path.join(c.dir, "migration"))
    ph = for %{"phase" => p} <- lines, do: p
    first = fn name -> Enum.find_index(ph, &(&1 == name)) end
    assert first.("drain") < first.("export")
    assert first.("export") < first.("flip")
    assert first.("flip") < first.("smoke")
    assert first.("smoke") < first.("thaw")
    assert Enum.any?(lines, &(&1["phase"] == "done" and is_integer(&1["window_ms"])))
    assert %{"phase_ms" => %{"export" => _, "flip" => _, "smoke" => _}} = Catalog.window_get(c.store)
  end

  test "a topic.db held after thaw is named in the journal and summary, the window stays done", c do
    a_db = Path.join([c.topics, "a", "topic.db"])

    kernel = %{
      pid: 4_242_424,
      type: "READ",
      uid: 1,
      ppid: 1,
      cmd: "/x/bin/python -u /x/ipython/ipython_driver.py",
      parent_cmd: "uv",
      age_s: 90
    }

    opts = Keyword.put(c.opts, :holders_fun, fn db -> if db == a_db, do: [kernel], else: [] end)
    assert {:ok, %{state: "done", held: [line]}} = Window.run(opts)
    assert line =~ "a: pid 4242424 (python -u ipython_driver.py, up 1m30s"
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}

    lines = Journal.read(1, dir: Path.join(c.dir, "migration"))
    assert Enum.any?(lines, &(&1["phase"] == "done" and &1["msg"] =~ "topic.db held by a: pid 4242424"))
    assert %{"state" => "done", "held" => [_]} = Catalog.window_get(c.store)
  end

  test "one topic failing to export undoes everything: no dir, no owner, no inbox entry, thawed", c do
    enable("topic:export:b=fail")
    assert {:error, {:export_failed, [{"b", {:fault, "topic:export:b"}}]}} = Window.run(c.opts)
    live_again(c.store, c.topics, c.dir)
    assert Inbox.pending(c.store, "a") == []
    assert %{"state" => "aborted"} = Catalog.window_get(c.store)
  end

  test "a time budget that runs out aborts before the flip", c do
    assert {:error, {:export_failed, fails}} = Window.run(Keyword.put(c.opts, :time_budget_ms, 1))
    assert Enum.all?(fails, &match?({_, :time_budget}, &1))
    live_again(c.store, c.topics, c.dir)
  end

  test "a session row with no topic fails the phase and is listed, nothing moves", c do
    db = EdgeStore.open(c.rt)

    :ok =
      EdgeStore.kv_put_many(db, [{"s:loose", %{"role" => "worker"}}, {"session_index", ["m1", "w1", "m2", "loose"]}])

    EdgeStore.close(db)

    assert {:error, {:unassigned_rows, ["loose"]}} = Window.run(c.opts)
    assert File.regular?(Path.join(c.opts[:work_dir], "unassigned.json"))
    live_again(c.store, c.topics, c.dir)
  end

  test "killed before the flip: all live, a rerun resumes the export", c do
    enable("before:flip=exit")
    {_pid, ref} = in_process(fn -> Window.run(c.opts) end)
    assert_receive {:DOWN, ^ref, _, _, :fault}, 10_000
    assert %{"state" => "exporting"} = Catalog.window_get(c.store)
    assert Catalog.all(c.store) == %{}

    Config.put_test(:migration_fault, "")
    assert {:ok, %{state: "done"}} = Window.resume(c.opts)
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}
    assert [%{"id" => "c-pending-a"}] = Inbox.pending(c.store, "a")
  end

  test "killed right after the flip: all moved, a rerun resumes at the smoke boot", c do
    enable("after:flip=exit")
    {_pid, ref} = in_process(fn -> Window.run(c.opts) end)
    assert_receive {:DOWN, ^ref, _, _, :fault}, 10_000
    assert %{"state" => "flipped"} = Catalog.window_get(c.store)
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}

    Config.put_test(:migration_fault, "")
    assert {:ok, %{state: "done"}} = Window.resume(c.opts)
  end

  test "a failure right after the flip gives every owner back", c do
    enable("after:flip=fail")
    assert {:error, {:fault, "after:flip"}} = Window.run(c.opts)
    live_again(c.store, c.topics, c.dir)
    assert Inbox.pending(c.store, "a") == []
    assert %{"state" => "aborted"} = Catalog.window_get(c.store)
  end

  test "the operator's rollback after the flip and before any use", c do
    enable("before:smoke=exit")
    {_pid, ref} = in_process(fn -> Window.run(c.opts) end)
    assert_receive {:DOWN, ^ref, _, _, :fault}, 10_000
    assert %{"state" => "flipped"} = Catalog.window_get(c.store)

    Config.put_test(:migration_fault, "")
    assert :ok = Window.rollback(c.opts)
    live_again(c.store, c.topics, c.dir)
    assert %{"state" => "rolled_back"} = Catalog.window_get(c.store)
  end

  test "a topic.db that moved on is not rolled back by the quick path", c do
    enable("before:smoke=exit")
    {_pid, ref} = in_process(fn -> Window.run(c.opts) end)
    assert_receive {:DOWN, ^ref, _, _, :fault}, 10_000

    {:ok, db} = Sqlite3.open(Path.join([c.topics, "a", "topic.db"]))
    Polianka.EventStore.Sql.exec!(db, "DELETE FROM events WHERE topic = 'a' AND seq = 3")
    Sqlite3.close(db)

    Config.put_test(:migration_fault, "")
    assert {:error, {:used, ["a"]}} = Window.rollback(c.opts)
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}
  end

  test "a smoke boot that disagrees rolls everything back by default", c do
    smoke = fn id -> smoke(c.topics, id, if(id == "b", do: 1, else: 0)) end
    assert {:error, {:smoke_failed, [{"b", {:head_seq, 3, 2}}]}} = Window.run(Keyword.put(c.opts, :smoke_fun, smoke))
    live_again(c.store, c.topics, c.dir)
  end

  test "a smoke boot that changes topic.db fails the topic", c do
    topics = c.topics

    smoke = fn id ->
      {:ok, res} = smoke(topics, id)
      File.write!(Path.join([topics, id, "topic.db"]), "x", [:append])
      {:ok, res}
    end

    assert {:error, {:smoke_failed, failed}} = Window.run(Keyword.put(c.opts, :smoke_fun, smoke))
    assert Enum.any?(failed, &match?({_, {:topic_db_changed, _, _}}, &1))
  end

  test "keep leaves the hub frozen and the topics moved when the smoke boot fails", c do
    smoke = fn id -> smoke(c.topics, id, 1) end
    opts = c.opts |> Keyword.put(:smoke_fun, smoke) |> Keyword.put(:keep, true)
    assert {:error, {:smoke_failed, _}} = Window.run(opts)
    assert %{"state" => "smoke", "reason" => _} = Catalog.window_get(c.store)
    assert Owner.window() != nil
    assert owners(c.store) == %{"a" => "topic_node", "b" => "topic_node"}
  end

  test "smoke boots at most four topics at once", c do
    ids = for i <- 1..9, do: "s#{i}"

    for id <- ids do
      File.mkdir_p!(Path.join(c.topics, id))
      File.write!(Path.join([c.topics, id, "topic.db"]), "x")
    end

    {:ok, counter} = Agent.start_link(fn -> {0, 0} end)

    fun = fn _id ->
      Agent.update(counter, fn {n, max} -> {n + 1, max(max, n + 1)} end)

      receive do
      after
        30 -> :ok
      end

      Agent.update(counter, fn {n, max} -> {n - 1, max} end)
      {:ok, %{"head_seq" => 0, "schema_version" => Store.schema_version()}}
    end

    o = %{topics_dir: c.topics, store: c.store, smoke_fun: fun}
    assert :ok = Smoke.run(o, ids, Map.new(ids, &{&1, 0}))
    assert {0, max} = Agent.get(counter, & &1)
    assert max in 2..4
  end
end
