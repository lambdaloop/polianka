defmodule Polianka.EventStore.ReadPool do
  @moduledoc """
  Read-only connections to core.db beside the writer (docs/read-pool.md).

  The writer opens the file through SQLite's `unix-excl` VFS in normal WAL locking:
  the process holds one exclusive POSIX lock on the file (other OS processes are
  refused, as with `locking_mode=EXCLUSIVE`), and the wal-index lives in heap memory
  shared by every connection to that file inside this OS process (no `-shm` file on
  NFS). So connections opened here, after the writer holds the lock and lease, read
  committed snapshots concurrently with the writer and never block its commits.

  * One manager process, started and linked by the writer once it is ready; it starts
    `size` workers (default 4), each owning one connection (`query_only`). When the
    writer exits, the link takes the manager and the workers (and so their
    connections and the process lock) down with it.
  * `q/5`: the request goes to the manager, which hands it to a free worker or queues
    it (bounded: `max_queue`, default 2 000, then `{:error, :overloaded}`). Requests
    whose caller deadline passed while queued are dropped and answered
    `{:error, :timeout}`. The worker replies to the caller directly.
  * Every read carries its caller's deadline: past it (capped at 15 s), the worker
    calls `sqlite3_interrupt` on its own connection (`EventStore.bounded_read/4`).
  * A crashed worker answers its in-flight caller `{:error, {:reader_down, reason}}`
    and is restarted with a fresh connection (backoff 100 ms .. 5 s); the writer
    does not notice.
  * `snapshot/4`: consistent copy of the database (`VACUUM INTO` on a separate
    connection, one at a time). It reads one snapshot; the writer keeps committing.
  """
  alias Polianka.Persist.Raw

  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:path, :size, :max_queue]
    defstruct [
      :path,
      :size,
      :max_queue,
      free: [],
      busy: %{},
      queue: :queue.new(),
      qlen: 0,
      restarts: 0,
      backoff: 100,
      snap: nil
    ]
  end

  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Sql, Fsync}

  @size 4
  @max_queue 2_000

  # ---------------------------------------------------------------- API

  @doc "Started by the writer (linked). `opts`: `path`, `size`, `max_queue`."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "SQLite URI opening `path` through the unix-excl VFS (shared with the writer)."
  def uri(path) do
    esc = path |> String.replace("%", "%25") |> String.replace("?", "%3f") |> String.replace("#", "%23")
    "file:#{esc}?vfs=unix-excl"
  end

  @doc false
  # Run one bounded read; `dl` is the caller's monotonic deadline (ms).
  def q(pool, sql, params, dl, timeout) do
    GenServer.call(pool, {:q, sql, params, dl}, timeout)
  end

  @doc "Pool status: size, free, busy, queued, restarts."
  def status(pool), do: GenServer.call(pool, :status, 5_000)

  @doc "Worker pids (tests)."
  def workers(pool), do: GenServer.call(pool, :workers, 5_000)

  @doc false
  def snapshot(pool, dest, dl, timeout), do: GenServer.call(pool, {:snapshot, dest, dl}, timeout)

  # ---------------------------------------------------------------- manager

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    st = %State{
      path: Keyword.fetch!(opts, :path),
      size: max(Keyword.get(opts, :size, @size), 1),
      max_queue: Keyword.get(opts, :max_queue, @max_queue)
    }

    {:ok, Enum.reduce(1..st.size, st, fn _, st -> spawn_worker(st) end)}
  end

  defp spawn_worker(st) do
    case GenServer.start_link(__MODULE__.Worker, {st.path, self()}) do
      {:ok, pid} ->
        %{st | free: [pid | st.free]}

      {:error, why} ->
        Logger.error("event store reader failed to open: #{inspect(why)}")
        Process.send_after(self(), :respawn, st.backoff)
        %{st | backoff: min(st.backoff * 2, 5_000)}
    end
  end

  @impl true
  def handle_call({:q, _, _, dl} = req, from, st) do
    cond do
      now() >= dl -> {:reply, {:error, :timeout}, st}
      st.free != [] -> {:noreply, dispatch(st, {req, from})}
      st.qlen >= st.max_queue -> {:reply, {:error, :overloaded}, st}
      true -> {:noreply, %{st | queue: :queue.in({req, from}, st.queue), qlen: st.qlen + 1}}
    end
  end

  def handle_call(:status, _from, st) do
    {:reply, %{size: st.size, free: length(st.free), busy: map_size(st.busy), queued: st.qlen, restarts: st.restarts},
     st}
  end

  def handle_call(:workers, _from, st), do: {:reply, st.free ++ Map.keys(st.busy), st}

  def handle_call({:snapshot, _, _}, _from, %{snap: s} = st) when s != nil,
    do: {:reply, {:error, :snapshot_running}, st}

  def handle_call({:snapshot, dest, dl}, from, st) do
    path = st.path
    {pid, _} = spawn_monitor(fn -> exit({:snap_result, do_snapshot(path, dest, dl)}) end)
    {:noreply, %{st | snap: {pid, from}}}
  end

  defp dispatch(%{free: [w | rest]} = st, {{:q, sql, params, dl}, from}) do
    send(w, {:q, sql, params, dl, from})
    %{st | free: rest, busy: Map.put(st.busy, w, from)}
  end

  # Next live request from the queue, dropping the expired ones.
  defp drain(%{free: []} = st), do: st

  defp drain(st) do
    case :queue.out(st.queue) do
      {:empty, _} ->
        st

      {{:value, {{:q, _, _, dl}, from} = item}, q} ->
        st = %{st | queue: q, qlen: st.qlen - 1}

        if now() >= dl do
          :telemetry.execute([:polianka, :store, :expired], %{count: 1}, %{req: :q})
          GenServer.reply(from, {:error, :timeout})
          drain(st)
        else
          drain(dispatch(st, item))
        end
    end
  end

  @impl true
  def handle_info({:done, w}, st) do
    if Map.has_key?(st.busy, w),
      do: {:noreply, drain(%{st | free: [w | st.free], busy: Map.delete(st.busy, w), backoff: 100})},
      else: {:noreply, st}
  end

  def handle_info(:respawn, st), do: {:noreply, drain(spawn_worker(st))}

  def handle_info({:DOWN, _, :process, pid, why}, %{snap: {pid, from}} = st) do
    res =
      case why do
        {:snap_result, r} -> r
        other -> {:error, {:snapshot_crashed, other}}
      end

    GenServer.reply(from, res)
    {:noreply, %{st | snap: nil}}
  end

  def handle_info({:EXIT, pid, why}, st) do
    cond do
      Map.has_key?(st.busy, pid) or pid in st.free ->
        {from, busy} = Map.pop(st.busy, pid)
        if from, do: GenServer.reply(from, {:error, {:reader_down, why}})
        Logger.warning("event store reader #{inspect(pid)} exited: #{inspect(why)}; restarting")
        :telemetry.execute([:polianka, :store, :reader_down], %{count: 1}, %{reason: why})
        st = %{st | busy: busy, free: List.delete(st.free, pid), restarts: st.restarts + 1}
        Process.send_after(self(), :respawn, st.backoff)
        {:noreply, %{st | backoff: min(st.backoff * 2, 5_000)}}

      true ->
        # the writer (our parent) or anything else linked: stop, taking the workers along
        {:stop, why, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_why, st) do
    for w <- st.free ++ Map.keys(st.busy), do: Process.exit(w, :kill)
    for {_, from} <- :queue.to_list(st.queue), do: GenServer.reply(from, {:error, :stopped})
    for {_, from} <- st.busy, do: GenServer.reply(from, {:error, :stopped})
    if st.snap, do: Process.exit(elem(st.snap, 0), :kill)
    :ok
  end

  # ---------------------------------------------------------------- snapshot

  @doc false
  def do_snapshot(path, dest, dl) do
    dest = Path.expand(dest)
    tmp = dest <> ".tmp-#{System.unique_integer([:positive])}"
    t0 = System.monotonic_time(:millisecond)

    with :ok <- File.mkdir_p(Path.dirname(dest)),
         false <- File.exists?(dest) && {:error, {:exists, dest}},
         {:ok, db} <- Sqlite3.open(uri(path)) do
      try do
        Sqlite3.set_busy_timeout(db, 1_000)

        with {:ok, _} <- EventStore.bounded_read(db, "VACUUM INTO ?1", [tmp], dl, :infinity),
             :ok <- Fsync.sync_file(tmp),
             {:ok, info} <- check(tmp),
             :ok <- Raw.rename(:eventlog, tmp, dest),
             :ok <- Fsync.sync_dir(Path.dirname(dest)) do
          ms = System.monotonic_time(:millisecond) - t0
          {:ok, Map.merge(info, %{path: dest, bytes: File.stat!(dest).size, ms: ms})}
        end
      after
        Sqlite3.close(db)
        File.rm(tmp)
      end
    end
  end

  defp check(file) do
    with {:ok, db} <- Sqlite3.open(file, mode: :readonly) do
      try do
        with {:ok, "ok"} <- Sql.one(db, "PRAGMA quick_check"),
             {:ok, n} <- Sql.one(db, "SELECT count(*) FROM events"),
             {:ok, r} <- Sql.one(db, "SELECT coalesce(max(rowid), 0) FROM events") do
          {:ok, %{events: n, max_rowid: r}}
        else
          {:ok, bad} -> {:error, {:quick_check, bad}}
          e -> e
        end
      after
        Sqlite3.close(db)
      end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # ---------------------------------------------------------------- worker

  defmodule Worker do
    @moduledoc false
    use GenServer
    alias Exqlite.Sqlite3
    alias Polianka.EventStore
    alias Polianka.EventStore.ReadPool

    @impl true
    def init({path, mgr}) do
      with {:ok, db} <- Sqlite3.open(ReadPool.uri(path)),
           :ok <- Sqlite3.set_busy_timeout(db, 1_000),
           :ok <- Sqlite3.execute(db, "PRAGMA query_only=1") do
        {:ok, %{db: db, mgr: mgr}}
      else
        {:error, why} -> {:stop, why}
      end
    end

    @impl true
    def handle_info({:q, sql, params, dl, from}, st) do
      t0 = System.monotonic_time(:microsecond)
      r = EventStore.bounded_read(st.db, sql, params, dl)
      GenServer.reply(from, r)
      send(st.mgr, {:done, self()})

      :telemetry.execute([:polianka, :store, :read], %{us: System.monotonic_time(:microsecond) - t0}, %{
        sql: String.slice(sql, 0, 80)
      })

      {:noreply, st}
    end

    def handle_info(_, st), do: {:noreply, st}

    @impl true
    def terminate(_, st), do: Sqlite3.close(st.db)
  end
end
