defmodule Polianka.Migrate.WindowFullTest do
  # A whole window and a whole rollback leave every topic's projection as it was, and a second window can follow.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.Migrate.{FakeLive, Window}
  alias Polianka.Projection
  alias Polianka.Projection.Portable
  alias Polianka.Topic.Export.Verify
  alias Polianka.Topic.{Owner, Store}
  alias Polianka.TopicLink.Catalog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-wf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a", "b"])
    %{runtime_db: rt} = FakeLive.hub_fixture(dir, store)
    FakeLive.start(%{"a" => [head: 3, sessions: []], "b" => [head: 2, sessions: []]}, runtime_db: rt)
    {:ok, down} = Agent.start_link(fn -> MapSet.new() end)

    on_exit(fn ->
      Owner.thaw_all()
      for t <- ~w(a b), do: Owner.unmark(t)
      FakeLive.unflag()
      FakeLive.stop()
      File.rm_rf(dir)
    end)

    topics = Path.join(dir, "topics")

    node_fun = fn
      ["stop", id] ->
        Agent.update(down, &MapSet.put(&1, id))
        {:ok, "stopping"}

      ["status", id] ->
        if MapSet.member?(Agent.get(down, & &1), id), do: {:error, {1, "down"}}, else: {:ok, "{}"}
    end

    smoke = fn id ->
      Agent.update(down, &MapSet.delete(&1, id))
      {:ok, db} = Sqlite3.open(Path.join([topics, id, "topic.db"]), mode: :readonly)
      [[head]] = Verify.rows(db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [id])
      Sqlite3.close(db)
      {:ok, %{"head_seq" => head, "schema_version" => Store.schema_version()}}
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
      smoke_fun: smoke
    ]

    %{opts: opts, store: store}
  end

  defp proj_hash(store, topic), do: store |> replay(topic, 0, Projection.new()) |> Projection.dump() |> Portable.hash()

  defp replay(store, topic, after_seq, st) do
    case EventStore.read(store, topic, after_seq, 250) do
      {:ok, [_ | _] = evs} ->
        replay(store, topic, List.last(evs)["seq"], Enum.reduce(evs, st, &Projection.apply(&2, &1)))

      _ ->
        st
    end
  end

  test "window then rollback: every projection hash as before, and a second window works", c do
    before = Map.new(~w(a b), &{&1, proj_hash(c.store, &1)})

    assert {:ok, %{epoch: 1, state: "done"}} = Window.run(c.opts)
    assert :ok = Window.rollback(c.opts)
    assert Map.new(~w(a b), &{&1, proj_hash(c.store, &1)}) == before
    assert %{"state" => "rolled_back"} = Catalog.window_get(c.store)
    assert Owner.local?("a")

    assert {:ok, %{epoch: 2, state: "done"}} = Window.run(c.opts)
    refute Owner.local?("a")
    assert Map.new(~w(a b), &{&1, proj_hash(c.store, &1)}) == before
  end
end
