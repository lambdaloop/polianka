defmodule Polianka.MachineNodeFx do
  @moduledoc """
  A homed topic's node for the machine pages tests (lane L2): the topic's `Polianka.EventStore` (the only
  connection to its `topic.db`, owned by its own process, under the `unix-excl` VFS as in a real node) and its
  `cli.sock` (`Polianka.TopicNode.CliSocket`, whose `page` verb runs the machine's reads and sends on that store).
  The node's session rows are its tables (`Polianka.Topic.Tables`), as its projection keeps them.

  Call from a test process (`setup` or `setup_all`): the processes are supervised by the test.
  """
  import ExUnit.Callbacks
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql
  alias Polianka.TopicNode.{Boot, CliSocket}

  @doc """
  Create `<dir>/<tid>/topic.db` (core schema, then `seed.(db)` on a connection closed before the node opens the
  file), start the node's store and `cli.sock`. Returns `%{store: name, cli: name}`; `Read.Home.store/0` in this
  BEAM is the node's store (`config :page_store`) for the duration.
  """
  def start(dir, tid, seed \\ fn _ -> :ok end) do
    path = Path.join([dir, tid, "topic.db"])
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    {:ok, db} = Exqlite.Sqlite3.open(path)
    Sql.exec!(db, "PRAGMA journal_mode = WAL")
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)
    seed.(db)
    :ok = Exqlite.Sqlite3.close(db)

    n = System.unique_integer([:positive])
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"machine_node_store_#{n}"
    opts = [path: path, name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts}, id: store)
    :ok = EventStore.await_ready(store, 30_000)

    prev = Application.get_env(:polianka, :page_store)
    Application.put_env(:polianka, :page_store, store)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, :page_store, prev),
        else: Application.delete_env(:polianka, :page_store)
    end)

    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    cli = :"machine_node_cli_#{n}"
    cfg = Boot.config(id: tid, topics_dir: dir, halt: false, stop_fun: fn _ -> :ok end)
    start_supervised!({CliSocket, [name: cli, cfg: cfg, runtime: :machine_node_fx_none, records_store: store]}, id: cli)
    %{store: store, cli: cli}
  end

  @doc "The node's session (and other) rows: its tables, replaced by `rows` (`[{table, key, row}]`)."
  def tables(tid, rows, seq \\ 1), do: Polianka.Topic.Tables.rebuild(tid, rows, seq)

  @doc "A transcript entry as the node's projection writes it (the entities row `view_transcript` follows)."
  def entry(store, nid, eid, ord, text) do
    data = %{"node" => nid, "entry_id" => eid, "ord" => ord, "kind" => "user", "body" => %{"text" => text}}
    :ok = ok(EventStore.entity_put(store, "transcript_entry", nid <> "/" <> eid, nid, data))
  end

  @doc "The same entry inserted on a seed connection (before the node opens the file)."
  def seed_entry(db, nid, eid, ord, text) do
    data =
      JSON.encode!(%{"node" => nid, "entry_id" => eid, "ord" => ord, "kind" => "user", "body" => %{"text" => text}})

    q = "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('transcript_entry', ?1, ?2, ?3, 0)"
    {:ok, _} = Sql.all(db, q, [nid <> "/" <> eid, nid, data])
  end

  defp ok({:ok, _}), do: :ok
  defp ok(:ok), do: :ok
  defp ok(other), do: other
end
