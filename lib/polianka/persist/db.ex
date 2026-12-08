defmodule Polianka.Persist.Db do
  @moduledoc """
  The `edge_state.db` store behind `Polianka.Persist`: one SQLite file in the data dir, one writer
  process, one table per kind (`key TEXT PRIMARY KEY, v INT, body BLOB, updated_ms INT`).

  `put/4` (a `:sync` kind) commits before it replies. `put_async/4` (a `:coalesce` kind) keeps the
  latest value per key and writes the batch in one transaction every 200 ms and on terminate, so
  the last 200 ms may be lost on a crash. Reads see pending values first. Callers use explicit
  call timeouts. When the process is not running every call returns `{:error, :not_running}`.
  """
  use GenServer
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.Backoff
  alias Polianka.EventStore.Sql

  @vsn 2
  @flush_ms 200
  # a flush that keeps failing backs off from @flush_ms to @flush_cap_ms (see Polianka.Backoff)
  @flush_cap_ms 10_000

  # vsn 2: struct (vsn 1 was a plain map with the same fields)
  defmodule State do
    @moduledoc false
    @enforce_keys [:db]
    defstruct [:db, pending: %{}, timer: nil, tables: MapSet.new()]
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Supervisor child list: the store under `<data_dir>/edge_state.db`, none when no data dir is configured (tests)."
  def children do
    case Polianka.Config.get(:data_dir) do
      dir when is_binary(dir) -> [{__MODULE__, path: Path.join(dir, "edge_state.db")}]
      _ -> []
    end
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}

  @doc "Commit one row before returning."
  def put(kind, key, version, body, name \\ __MODULE__), do: call(name, {:put, kind, key, version, body})

  @doc "Queue one row; the latest per key is written within 200 ms."
  def put_async(kind, key, version, body, name \\ __MODULE__) do
    if GenServer.whereis(name), do: GenServer.cast(name, {:put, kind, key, version, body}), else: {:error, :not_running}
  end

  @doc "`{:ok, {version, body}}`, `:none` or `{:error, reason}`."
  def get(kind, key, name \\ __MODULE__), do: call(name, {:get, kind, key})

  def delete(kind, key, name \\ __MODULE__), do: call(name, {:delete, kind, key})

  @doc "Keys of `kind`, sorted."
  def list(kind, name \\ __MODULE__), do: call(name, {:list, kind})

  @doc "Write every queued row now."
  def flush(name \\ __MODULE__), do: call(name, :flush)

  @doc """
  Online copy of edge_state.db to `dest`, for the backup job. The writer only runs `VACUUM INTO` a scratch file
  next to the live db (local disk, one fast pass); the copy to `dest` (the backups dir, often a network file
  system) runs in the caller, so a slow destination never holds the writer and every `put/4` waiting behind it.
  """
  def snapshot(dest, name \\ __MODULE__) do
    scratch = scratch_path(dest)

    try do
      with :ok <- call(name, {:snapshot, scratch}),
           :ok <- File.mkdir_p(Path.dirname(dest)),
           :ok <- File.cp(scratch, dest) do
        :ok
      else
        {:error, _} = e -> e
        e -> {:error, e}
      end
    after
      File.rm(scratch)
    end
  end

  # a scratch name on the data dir's disk (the live db's), unique per caller so two copies never share a file
  defp scratch_path(dest) do
    dir =
      case Polianka.Config.get(:data_dir) do
        d when is_binary(d) -> d
        _ -> Path.dirname(dest)
      end

    Path.join(dir, "edge_state.snapshot.#{System.unique_integer([:positive])}.tmp")
  end

  defp call(name, msg) do
    if GenServer.whereis(name),
      do: GenServer.call(name, msg, Polianka.Config.get(:singleton_call_ms)),
      else: {:error, :not_running}
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(opts, :path)
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)

    Enum.each(
      ["PRAGMA journal_mode=WAL", "PRAGMA synchronous=#{sync_mode()}", "PRAGMA locking_mode=EXCLUSIVE"],
      &Sql.exec!(db, &1)
    )

    {:ok, %State{db: db}}
  end

  # FULL: a `put/4` that replied survives an OS crash. Tests turn it off (config/test.exs): one fsync per put is
  # ~11 ms, and a replay that writes the grant projection thousands of times spent its whole timeout in fsync.
  defp sync_mode, do: if(Polianka.Config.get(:persist_fsync), do: "FULL", else: "NORMAL")

  @impl true
  def handle_call({:put, kind, key, v, body}, _from, st) do
    st = %{st | pending: Map.delete(st.pending, {kind, key})}
    {r, st} = write(st, [{kind, key, v, body}])
    {:reply, r, st}
  end

  def handle_call({:get, kind, key}, _from, st) do
    {r, st} = lookup(st, kind, key)
    {:reply, r, st}
  end

  def handle_call({:delete, kind, key}, _from, st) do
    st = %{st | pending: Map.delete(st.pending, {kind, key})}
    st = ensure(st, kind)
    {:reply, exec(st, "DELETE FROM #{table(kind)} WHERE key = ?1", [key]), st}
  end

  def handle_call({:list, kind}, _from, st) do
    {r, st} = list_keys(st, kind)
    {:reply, r, st}
  end

  def handle_call(:flush, _from, st) do
    st = flush_now(st)
    {:reply, if(map_size(st.pending) == 0, do: :ok, else: {:error, :pending}), st}
  end

  def handle_call({:snapshot, dest}, _from, st) do
    st = flush_now(st)
    File.rm(dest)
    {:reply, Sqlite3.execute(st.db, "VACUUM INTO '" <> String.replace(dest, "'", "''") <> "'"), st}
  end

  # a write still waiting for the flush wins over the table
  defp lookup(st, kind, key) do
    case st.pending do
      %{{^kind, ^key} => {v, body}} -> {{:ok, {v, body}}, st}
      %{{^kind, ^key} => :deleted} -> {:none, st}
      _ -> read(st, kind, key)
    end
  end

  defp list_keys(st, kind) do
    st = flush_now(st)
    st = ensure(st, kind)

    r =
      with {:ok, rows} <- Sql.all(st.db, "SELECT key FROM #{table(kind)} ORDER BY key"),
           do: {:ok, Enum.map(rows, fn [k] -> k end)}

    {r, st}
  end

  @impl true
  def handle_cast({:put, kind, key, v, body}, st) do
    st = %{st | pending: Map.put(st.pending, {kind, key}, {v, body})}
    {:noreply, if(st.timer, do: st, else: %{st | timer: Process.send_after(self(), :flush, @flush_ms)})}
  end

  @impl true
  def handle_info(:flush, st), do: {:noreply, flush_now(%{st | timer: nil})}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old_vsn, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def terminate(_reason, st) do
    st = flush_now(st)
    Sqlite3.close(st.db)
  end

  defp flush_now(%{pending: p} = st) when map_size(p) == 0, do: st

  defp flush_now(st) do
    rows = for {{k, key}, {v, body}} <- st.pending, do: {k, key, v, body}

    case write(st, rows) do
      {:ok, st} ->
        Process.delete(:flush_failures)
        %{st | pending: %{}}

      {r, st} ->
        # a failed write keeps what is queued and tries again, slower each time: dropping it would lose the rows for
        # good. The failure count is a process-dictionary counter, not a state field (it restarts with the process).
        n = Process.get(:flush_failures, 0) + 1
        Process.put(:flush_failures, n)
        {ms, escalated?} = Backoff.step(n, @flush_ms, @flush_cap_ms)

        if escalated?,
          do:
            Logger.error(
              "persist db flush failed (#{map_size(st.pending)} rows kept, failure #{n}, retry in #{ms} ms): #{inspect(r)}"
            )

        %{st | timer: st.timer || Process.send_after(self(), :flush, ms)}
    end
  end

  defp write(st, rows) do
    st = Enum.reduce(rows, st, fn {kind, _, _, _}, acc -> ensure(acc, kind) end)
    now = System.os_time(:millisecond)

    r =
      try do
        Sql.exec!(st.db, "BEGIN IMMEDIATE")

        for {kind, key, v, body} <- rows do
          {:ok, _} =
            Sql.all(st.db, "INSERT OR REPLACE INTO #{table(kind)}(key, v, body, updated_ms) VALUES (?1, ?2, ?3, ?4)", [
              key,
              v,
              {:blob, body},
              now
            ])
        end

        Sql.exec!(st.db, "COMMIT")
        :ok
      rescue
        e ->
          Sqlite3.execute(st.db, "ROLLBACK")
          {:error, Exception.message(e)}
      end

    {r, st}
  end

  defp read(st, kind, key) do
    st = ensure(st, kind)

    case Sql.all(st.db, "SELECT v, body FROM #{table(kind)} WHERE key = ?1", [key]) do
      {:ok, [[v, body]]} -> {{:ok, {v, body}}, st}
      {:ok, []} -> {:none, st}
      {:error, e} -> {{:error, e}, st}
    end
  end

  defp exec(st, sql, args), do: with({:ok, _} <- Sql.all(st.db, sql, args), do: :ok)

  defp ensure(st, kind) do
    if MapSet.member?(st.tables, kind) do
      st
    else
      Sql.exec!(
        st.db,
        "CREATE TABLE IF NOT EXISTS #{table(kind)} (key TEXT PRIMARY KEY, v INTEGER NOT NULL, body BLOB NOT NULL, updated_ms INTEGER NOT NULL)"
      )

      %{st | tables: MapSet.put(st.tables, kind)}
    end
  rescue
    # a dead connection must surface as the failed statement's {:error, _}, not crash the singleton
    e in RuntimeError ->
      Logger.error("persist db table #{kind} not ready: #{Exception.message(e)}")
      st
  end

  # kind names are atoms declared in Polianka.Persist.kinds/0, never user input
  defp table(kind), do: "k_" <> Atom.to_string(kind)
end
