defmodule Polianka.EventStore do
  @moduledoc """
  The core event store (spec §6.2-6.3): one writer GenServer per database file.

  * Opens the file through the `unix-excl` VFS in normal locking, `journal_mode=WAL`,
    `synchronous=FULL` (docs/read-pool.md). The OS process holds one exclusive POSIX
    lock on the file, so other processes can't open it, and the wal-index lives in
    heap memory shared by this process's connections, so no `-shm` file exists on
    NFS. Reads run on `Polianka.EventStore.ReadPool` (read-only connections started
    once the store is ready) and return raw rows; JSON decoding and upcasting run in
    the caller (`Polianka.EventStore.Reader`).
  * Startup never blocks the supervisor: `init/1` returns at once and the file is
    opened in `handle_continue/2`, retried every second until `lock_wait` (default
    120 s). Calls made meanwhile wait in a pending list (bounded by their own call
    timeout) or, with `starting: :fail`, are answered `{:error, :starting}` at once.
    `await_ready/2` waits for the open. If the lock cannot be had in time, pending
    callers get `{:error, {:locked, msg}}` and the process stops with that reason.
  * Lease row (host, os pid, boot id, heartbeat every 5 s, stale after 30 s) plus a
    `<db>.lease` mirror file so a refused opener can say who holds the store. A lease
    is taken over when stale, after a clean shutdown (heartbeat 0), or at once when
    the holder ran on this host and its OS pid is gone (kill -9: the SQLite lock is
    already free, no need to wait out the stale period).
  * Fencing: every heartbeat updates our own lease row (`WHERE boot AND host AND
    os_pid`) and requires `changes() == 1`; every group commit checks the row inside
    its transaction. If the row is gone (another core took the lease over while we
    were stalled), the store stops writing, answers `{:error, :lease_lost}`, sets a
    banner and exits with `{:lease_lost, holder}` without flushing.
  * Group commit: every write request is queued; a `:flush` message is sent to self
    on the first queued request, so everything already in the mailbox is committed
    in one transaction; the batch is flushed early at 500 events. Each request runs
    under its own SAVEPOINT, so one failing request is answered with its error and
    rolled back alone; the rest of the batch commits.
  * Payloads are JSON-encoded in the caller (`append/4`), never in the writer.
  * Idempotent on event `"id"`: an existing id returns its seq. Events without an id
    get a random one in the caller, so a retry after `{:error, :timeout}` (the request
    may still commit) would append a duplicate: callers that retry must send their
    own ids, e.g. via `stamp_ids/1` once before the first attempt.
  * SQLITE_FULL (and SQLITE_IOERR, which is how NFS reports ENOSPC/EDQUOT): the
    failing batch is rolled back and answered `{:error, :full}`, the store goes
    read-only (`{:error, :read_only}`, raw/import writes still try), a banner is set;
    every heartbeat runs a rolled-back 64 KiB probe write and clears the mode once
    it succeeds and the disk is not below 1 %. Never crashes.
  * Disk check every 60 s in a task (`df`): <5 % free warns, <1 % sets
    `spawns_allowed?/1` to false and pauses segment export and backups; events keep
    flowing.
  * Segments every 60 s (`Polianka.EventStore.Segments`), nightly logical online
    backup (`Polianka.EventStore.Backup`), both under `backup_dir` (a separate path,
    default beside the db), fsynced and verified before the rename.

  Supervision: `child_spec/1` sets `shutdown: 30_000` (terminate flushes the queue)
  and `restart: :permanent`; a lease loss or lock timeout exits non-normally so the
  supervisor's restart budget applies.
  """
  use GenServer
  @behaviour Polianka.EventStore.Behaviour
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.{Sql, Reader, Segments, Backup, Disk, ReadPool}

  @cap 500
  @default_timeout 5_000
  @heartbeat_ms 5_000
  @stale_ms 30_000
  @retry_ms 1_000

  # ---------------------------------------------------------------- API

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name) || __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: 30_000,
      restart: :permanent,
      type: :worker
    }
  end

  @doc """
  Options: `path` (required), `name` (default `Polianka.EventStore`, `nil` for none),
  `lock_wait` ms (default 120 000), `starting` (`:wait` default, or `:fail`),
  `stale_ms`, `heartbeat_ms`, `segment_ms` (60 000, `nil` off), `disk_ms` (60 000,
  `nil` off), `backup_hour` (UTC hour, default 3, `nil` off), `backup_dir` (root for
  `segments/` and `backups/`, default the db's dir), `segments_dir`, `backups_dir`,
  `blobs_dir` (default beside the db).
  """
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    gen_opts = if(name, do: [name: name], else: [])
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), gen_opts)
  end

  @doc "Wait until the file is open and leased. `:ok` or `{:error, reason}`."
  @impl Polianka.EventStore.Behaviour
  def await_ready(store \\ __MODULE__, timeout \\ 130_000), do: call(store, :await_ready, timeout)

  @doc "Append events (string-keyed maps without seq) to `topic`. Returns their seqs in order."
  def append(topic, events) when is_binary(topic), do: append(__MODULE__, topic, events, @default_timeout)
  def append(store, topic, events), do: append(store, topic, events, @default_timeout)

  @impl Polianka.EventStore.Behaviour
  def append(store, topic, events, timeout) when is_binary(topic) and is_list(events) do
    # Validate and encode in the caller: one bad event must not fail a group commit shared with others.
    with {:ok, evs} <- encode_events(events, false) do
      res = call(store, {:append, topic, evs}, timeout)
      with {:ok, seqs} <- res, do: announce(store, topic, events, evs, seqs)
      res
    end
  end

  @doc """
  `append/4` plus entity rows (`{kind, id, topic, map}`) in the same savepoint of one group
  commit: the events and the rows are stored together or not at all.
  """
  @impl Polianka.EventStore.Behaviour
  def append_with_entities(store, topic, events, rows, timeout \\ @default_timeout)
  def append_with_entities(store, topic, events, [], timeout), do: append(store, topic, events, timeout)

  def append_with_entities(store, topic, events, rows, timeout) when is_binary(topic) and is_list(events) do
    with {:ok, evs} <- encode_events(events, false),
         {:ok, rows} <- encode_rows(rows) do
      res = call(store, {:append_ent, topic, evs, rows}, timeout)
      with {:ok, seqs} <- res, do: announce(store, topic, events, evs, seqs)
      res
    end
  end

  defp encode_rows(rows) do
    {:ok, for({k, id, t, m} <- rows, do: {k, id, t, if(m, do: JSON.encode!(m))})}
  rescue
    _ in [Protocol.UndefinedError, ArgumentError] -> {:error, :bad_entity}
  end

  @events_channel "store:events"
  @doc """
  PubSub channel for every committed `append/4` of the default store: `{:appended, topic, events}`
  with full events (id, topic, seq, decoded payload), sent by the caller after the commit. A retried
  append is announced again; subscribers dedupe on the event id.
  """
  def events_channel, do: @events_channel

  defp announce(store, topic, events, evs, seqs) do
    if store == __MODULE__ and Process.whereis(Polianka.PubSub) do
      full =
        Enum.zip_with([events, evs, seqs], fn [orig, enc, seq] ->
          orig
          |> Map.put("id", enc["id"])
          |> Map.put("topic", topic)
          |> Map.put("seq", seq)
          |> Map.put_new("received_at", orig["ts"])
          |> Map.put("payload", if(is_binary(orig["payload"]), do: JSON.decode!(orig["payload"]), else: orig["payload"] || %{}))
        end)

      Phoenix.PubSub.broadcast(Polianka.PubSub, @events_channel, {:appended, topic, full})
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Give every event without an `"id"` a fresh one. Call once before the first append
  attempt and reuse the result for retries: the retry is then idempotent.
  """
  def stamp_ids(events), do: Enum.map(events, &Map.put_new_lazy(&1, "id", fn -> new_id() end))

  def new_id, do: "e_" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)

  @doc """
  Raw append used by the importer and segment restore: events carry their own
  `"topic"`, optionally `"seq"` and `"rowid"` (kept when given), and `"v"`. `meta` is a
  list of `{k, v}` written in the same transaction (resume points).

  Never renumbers silently: an event whose `"seq"` is not above the topic's last seq,
  or whose `"rowid"` is taken, fails the request (`{:error, {:seq_conflict, topic,
  seq, last}}` or the SQLite constraint error) unless `renumber: true` is given, in
  which case such events get the next seq and a fresh rowid; the returned seqs are
  the mapping.
  """
  def append_raw(store, events, meta \\ [], timeout \\ 60_000, opts \\ []) do
    with true <- Enum.all?(events, &(is_map(&1) and is_binary(&1["topic"]))) || {:error, :bad_event},
         {:ok, evs} <- encode_events(events, true) do
      call(store, {:raw, evs, meta, opts[:renumber] == true}, timeout)
    end
  end

  defp encode_events(events, raw?) do
    Enum.reduce_while(events, {:ok, []}, fn ev, {:ok, acc} ->
      with true <- is_map(ev) and is_binary(ev["type"]),
           {:ok, json} <- payload_json(ev["payload"]) do
        ev = if raw?, do: ev, else: Map.put_new_lazy(ev, "id", &new_id/0)
        {:cont, {:ok, [Map.put(ev, "payload", json) | acc]}}
      else
        _ -> {:halt, {:error, :bad_event}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  defp payload_json(p) when is_binary(p), do: {:ok, p}
  defp payload_json(nil), do: {:ok, "{}"}

  defp payload_json(p) do
    {:ok, JSON.encode!(p)}
  rescue
    _ -> :error
  end

  defdelegate read(topic, after_seq, limit), to: Reader
  defdelegate read(store, topic, after_seq, limit), to: Reader
  defdelegate stream(fun), to: Reader
  defdelegate stream(topic, fun), to: Reader
  defdelegate stream(store, topic, fun), to: Reader
  defdelegate last_seq(topic), to: Reader
  defdelegate last_seq(store, topic), to: Reader
  defdelegate last_ext_seq(topic), to: Reader
  defdelegate last_ext_seq(store, topic), to: Reader
  defdelegate topics(), to: Reader
  defdelegate topics(store), to: Reader
  defdelegate checkpoint_get(topic), to: Reader
  @impl Polianka.EventStore.Behaviour
  defdelegate checkpoint_get(store, topic), to: Reader
  defdelegate entity_get(kind, id), to: Reader
  defdelegate entity_get(store, kind, id), to: Reader
  defdelegate entities(kind, topic), to: Reader
  defdelegate entities(store, kind, topic), to: Reader

  def checkpoint_put(topic, seq, term), do: checkpoint_put(__MODULE__, topic, seq, term)

  @impl Polianka.EventStore.Behaviour
  def checkpoint_put(store, topic, seq, term, timeout \\ @default_timeout) do
    bin = :erlang.term_to_binary(term) |> zstd()
    call(store, {:checkpoint, topic, seq, bin}, timeout)
  end

  def entity_put(kind, id, topic, map), do: entity_put(__MODULE__, kind, id, topic, map)

  def entity_put(store, kind, id, topic, map, timeout \\ @default_timeout),
    do: entity_put_many(store, [{kind, id, topic, map}], timeout)

  @doc "Batch of `{kind, id, topic, map}`; `map = nil` deletes."
  @impl Polianka.EventStore.Behaviour
  def entity_put_many(store, rows, timeout \\ @default_timeout) do
    rows = for {k, id, t, m} <- rows, do: {k, id, t, if(m, do: JSON.encode!(m))}
    call(store, {:entities, rows}, timeout)
  rescue
    _ in [Protocol.UndefinedError, ArgumentError] -> {:error, :bad_entity}
  end

  @doc "Index row for a blob file (`Polianka.Blobs`)."
  def blob_index(store, row, timeout \\ @default_timeout), do: call(store, {:blob, row}, timeout)

  @impl Polianka.EventStore.Behaviour
  def meta_get(store, k, timeout \\ @default_timeout), do: call(store, {:meta_get, k}, timeout)

  @impl Polianka.EventStore.Behaviour
  def meta_put(store, k, v, timeout \\ @default_timeout) do
    case call(store, {:raw, [], [{k, v}], false}, timeout) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  @doc "Store info: path, dirs, mode, disk, banner."
  @impl Polianka.EventStore.Behaviour
  def info(store \\ __MODULE__, timeout \\ @default_timeout), do: call(store, :info, timeout)

  @doc "Current banner for the hub UI (nil when healthy). Cheap: persistent_term."
  def banner(store \\ __MODULE__), do: :persistent_term.get({__MODULE__, store, :banner}, nil)

  @doc "False when free disk is below 1 % (stop new spawns and builds, §6.3)."
  def spawns_allowed?(store \\ __MODULE__), do: :persistent_term.get({__MODULE__, store, :disk}, :ok) != :low

  def export_segments(store \\ __MODULE__, timeout \\ 60_000), do: call(store, :segment_now, timeout)
  def backup_now(store \\ __MODULE__, timeout \\ 600_000), do: call(store, :backup_now, timeout)
  def check_disk(store \\ __MODULE__, timeout \\ 30_000), do: call(store, :disk_now, timeout)

  @doc """
  Bounded read on the read pool (docs/read-pool.md); falls back to the writer when the
  pool is not up (starting, `read_pool: 0`). Same results as a `{:q, ...}` call.
  """
  def pool_read(store, sql, params, timeout) do
    case :persistent_term.get({__MODULE__, store, :pool}, nil) do
      pid when is_pid(pid) and is_integer(timeout) ->
        try do
          case ReadPool.q(pid, sql, params, System.monotonic_time(:millisecond) + timeout, timeout) do
            {:error, :stopped} -> call(store, {:q, sql, params}, timeout)
            r -> r
          end
        catch
          :exit, {:timeout, _} -> {:error, :timeout}
          :exit, {:noproc, _} -> call(store, {:q, sql, params}, timeout)
          :exit, {reason, _} -> {:error, {:down, reason}}
        end

      _ ->
        call(store, {:q, sql, params}, timeout)
    end
  end

  @doc """
  Consistent, verified copy of the live database at `dest` (must not exist), taken
  inside this node with `VACUUM INTO` on a separate read connection: the writer keeps
  committing meanwhile. Returns `{:ok, %{path, bytes, events, max_rowid, ms}}`.
  """
  def snapshot(store \\ __MODULE__, dest, timeout \\ 600_000) do
    case :persistent_term.get({__MODULE__, store, :pool}, nil) do
      pid when is_pid(pid) ->
        try do
          ReadPool.snapshot(pid, dest, System.monotonic_time(:millisecond) + timeout, timeout + 5_000)
        catch
          :exit, {reason, _} -> {:error, {:down, reason}}
        end

      _ ->
        {:error, :no_read_pool}
    end
  end

  @doc false
  def call(store, msg, timeout) do
    # The deadline travels with the request: a request still queued when its caller
    # has given up is answered without doing the work, so a burst of timed-out
    # callers (reconnect storms) can't keep the single writer busy for minutes.
    msg = if is_integer(timeout), do: {:dl, System.monotonic_time(:millisecond) + timeout, msg}, else: msg
    GenServer.call(store, msg, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {reason, _} -> {:error, {:down, reason}}
  end

  def zstd(bin), do: :zstd.compress(bin) |> IO.iodata_to_binary()
  def unzstd(bin), do: :zstd.decompress(bin) |> IO.iodata_to_binary()

  # ---------------------------------------------------------------- init / lease

  @vsn 1

  @impl true
  def code_change(_old, st, _extra) when is_map(st), do: {:ok, Map.put(st, :vsn, @vsn)}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Path.expand(Keyword.fetch!(opts, :path))
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    bdir = opts[:backup_dir] || dir

    st = %{
      vsn: @vsn,
      name: opts[:name] || self(),
      path: path,
      dir: dir,
      segments_dir: opts[:segments_dir] || Path.join(bdir, "segments"),
      backups_dir: opts[:backups_dir] || Path.join(bdir, "backups"),
      blobs_dir: opts[:blobs_dir] || Path.join(dir, "blobs"),
      stale_ms: opts[:stale_ms] || @stale_ms,
      heartbeat_ms: opts[:heartbeat_ms] || @heartbeat_ms,
      segment_ms: Keyword.get(opts, :segment_ms, 60_000),
      disk_ms: Keyword.get(opts, :disk_ms, 60_000),
      backup_hour: Keyword.get(opts, :backup_hour, 3),
      backup_hours: Keyword.get(opts, :backup_hours),
      starting: Keyword.get(opts, :starting, :wait),
      boot: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      host: host(),
      phase: :starting,
      deadline: now_ms() + Keyword.get(opts, :lock_wait, 120_000),
      last_msg: nil,
      pending: [],
      fenced: false,
      db: nil,
      stmts: %{},
      queue: [],
      qn: 0,
      flush: false,
      seqs: %{},
      mode: :ok,
      disk: :ok,
      free_pct: nil,
      disk_task: nil,
      df: opts[:df] || (&Disk.free/1),
      seg: %{last: 0, task: nil, waiters: []},
      backup: nil,
      backup_day: nil,
      backup_retry: 0,
      pool: nil,
      pool_size: Keyword.get(opts, :read_pool, 4)
    }

    put_term(st, :banner, nil)
    put_term(st, :disk, :ok)
    put_term(st, :pool, nil)

    Polianka.BackupStatus.configure(st.name, %{
      dir: opts[:backup_dir] || Polianka.Config.get(:backup_dir) || Path.dirname(st.backups_dir),
      backups_dir: st.backups_dir,
      segments_dir: st.segments_dir,
      backup_hours: backup_hours(st)
    })

    {:ok, st, {:continue, :open}}
  end

  @impl true
  def handle_continue(:open, st), do: open_step(st)

  defp open_step(st) do
    case try_open(st) do
      {:ok, st} ->
        ready(st)

      {:retry, msg, db} ->
        if db, do: Sqlite3.close(db)
        if msg != st.last_msg, do: Logger.warning("event store #{st.path}: #{msg}; retrying")

        if now_ms() >= st.deadline do
          Logger.error("event store #{st.path}: #{msg}; giving up")
          why = {:locked, msg}
          Enum.each(st.pending, fn {_, from} -> GenServer.reply(from, {:error, why}) end)
          {:stop, why, %{st | pending: []}}
        else
          Process.send_after(self(), :open_retry, min(@retry_ms, max(st.deadline - now_ms(), 0)))
          {:noreply, %{st | last_msg: msg}}
        end
    end
  end

  defp ready(st) do
    {:ok, last} = Sql.one(st.db, "SELECT v FROM meta WHERE k = 'segment_last_rowid'")
    st = %{st | phase: :ready, seg: %{st.seg | last: String.to_integer(last || "0")}}
    st = start_pool(st)
    Process.send_after(self(), :heartbeat, st.heartbeat_ms)
    if is_integer(st.segment_ms), do: Process.send_after(self(), :segment, st.segment_ms)
    if is_integer(st.disk_ms), do: send(self(), :disk)
    if backup_hours(st) != [], do: Process.send_after(self(), :backup_tick, 60_000)

    # Replay calls that arrived while opening, in arrival order.
    Enum.reduce(Enum.reverse(st.pending), {:noreply, %{st | pending: []}}, fn {msg, from}, {:noreply, st} ->
      case handle_call(msg, from, st) do
        {:reply, r, st} -> GenServer.reply(from, r); {:noreply, st}
        {:noreply, st} -> {:noreply, st}
      end
    end)
  end

  # Read connections (ReadPool) share this process's unix-excl lock and heap
  # wal-index; none when `read_pool: 0` (reads then run on the writer).
  defp start_pool(%{pool_size: n} = st) when is_integer(n) and n > 0 do
    {:ok, pid} = ReadPool.start_link(path: st.path, size: n)
    put_term(st, :pool, pid)
    %{st | pool: pid}
  end

  defp start_pool(st), do: st

  defp stop_pool(st) do
    case Map.get(st, :pool) do
      pid when is_pid(pid) ->
        put_term(st, :pool, nil)
        Process.unlink(pid)
        ref = Process.monitor(pid)
        Process.exit(pid, :shutdown)
        receive do
          {:DOWN, ^ref, _, _, _} -> :ok
        after
          5_000 -> Process.exit(pid, :kill)
        end
        %{st | pool: nil}

      _ ->
        st
    end
  end

  # unix-excl VFS (docs/read-pool.md): one exclusive POSIX lock per OS process (other
  # processes, e.g. an outside sqlite3, get SQLITE_BUSY as before) and an in-heap
  # wal-index, so no -shm file on NFS. Normal locking mode lets the read pool's
  # connections in this process read committed snapshots while we write.
  defp try_open(st) do
    {:ok, db} = Sqlite3.open(ReadPool.uri(st.path))
    Sqlite3.set_busy_timeout(db, 0)

    with :ok <- Sqlite3.execute(db, "PRAGMA locking_mode=NORMAL"),
         {:ok, "wal"} <- Sql.one(db, "PRAGMA journal_mode=WAL"),
         :ok <- Sqlite3.execute(db, "PRAGMA synchronous=FULL"),
         :ok <- Sqlite3.execute(db, "BEGIN IMMEDIATE") do
      Enum.each(Sql.schema(), &Sql.exec!(db, &1))
      Sql.migrate!(db)
      {:ok, lease} = Sql.all(db, "SELECT host, os_pid, boot, since, heartbeat_ms FROM lease")

      case lease do
        [[h, p, b, since, hb]] when b != st.boot ->
          case takeover?(st, h, p, hb) do
            {true, why} ->
              if hb > 0, do: Logger.warning("event store #{st.path}: taking over lease of #{h} pid #{p} (#{why})")
              take_lease(st, db)

            false ->
              Sqlite3.execute(db, "ROLLBACK")
              {:retry, "store leased by #{h} pid #{p} since #{since} (heartbeat #{div(now_ms() - hb, 1000)} s ago)", db}
          end

        _ ->
          take_lease(st, db)
      end
    else
      {:ok, other} -> {:retry, "journal_mode is #{inspect(other)}", db}
      {:error, e} -> {:retry, "store locked by #{lease_file_holder(st)} (#{e})", db}
    end
  end

  # We already hold the SQLite lock here, so a live holder in another OS process is
  # not writing (a holder in this VM shares our process lock: the lease decides); the lease decides whether it may come back.
  defp takeover?(st, h, p, hb) do
    owner = :global.whereis_name({__MODULE__, st.path})

    cond do
      # another live store in this BEAM owns the file: never take it, whatever SQLite let through
      is_pid(owner) and owner != self() and Process.alive?(owner) ->
        Logger.warning("event store #{st.path}: SQLite lock granted while #{inspect(owner)} in this VM owns the store; refusing")
        false
      hb == 0 -> {true, "clean shutdown"}
      now_ms() - hb >= st.stale_ms -> {true, "stale"}
      h == st.host and p == os_pid() -> {true, "earlier incarnation in this OS process"}
      h == st.host and not pid_alive?(p) -> {true, "holder pid is dead on this host"}
      true -> false
    end
  end

  @doc false
  def pid_alive?(pid) do
    cond do
      File.dir?("/proc/self") -> File.dir?("/proc/#{pid}")
      true -> match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))
    end
  end

  defp take_lease(st, db) do
    since = now_iso()
    Sql.exec!(db, "DELETE FROM lease")

    {:ok, s} = Sqlite3.prepare(db, "INSERT INTO lease VALUES (1, ?1, ?2, ?3, ?4, ?5)")
    :ok = Sql.run(db, s, [st.host, os_pid(), st.boot, since, now_ms()])
    Sqlite3.release(db, s)
    Sql.exec!(db, "COMMIT")
    :global.re_register_name({__MODULE__, st.path}, self())
    File.write(st.path <> ".lease", JSON.encode!(%{host: st.host, os_pid: os_pid(), boot: st.boot, since: since}))
    {:ok, prepare(%{st | db: db})}
  end

  defp lease_file_holder(st) do
    with {:ok, b} <- File.read(st.path <> ".lease"), {:ok, m} <- JSON.decode(b) do
      "#{m["host"]} pid #{m["os_pid"]} since #{m["since"]}"
    else
      _ -> "an unknown holder (no lease file)"
    end
  end

  defp prepare(st) do
    sqls = %{
      by_id: "SELECT seq FROM events WHERE id = ?1",
      max_seq: "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1",
      ins:
        "INSERT INTO events (#{Enum.join(Sql.event_cols(), ", ")}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
      ent_put:
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES (?1, ?2, ?3, ?4, ?5) " <>
          "ON CONFLICT (kind, id) DO UPDATE SET topic = excluded.topic, data = excluded.data, updated_ms = excluded.updated_ms",
      ent_del: "DELETE FROM entities WHERE kind = ?1 AND id = ?2",
      ckpt: "INSERT OR REPLACE INTO checkpoints (topic, seq, term, updated_ms) VALUES (?1, ?2, ?3, ?4)",
      blob: "INSERT OR IGNORE INTO blobs (sha256, bytes, stored_bytes, mime, origin, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      meta: "INSERT OR REPLACE INTO meta (k, v) VALUES (?1, ?2)",
      hb: "UPDATE lease SET heartbeat_ms = ?1 WHERE boot = ?2 AND host = ?3 AND os_pid = ?4",
      mine: "SELECT count(*) FROM lease WHERE boot = ?1"
    }

    %{st | stmts: Map.new(sqls, fn {k, q} -> {:ok, s} = Sqlite3.prepare(st.db, q); {k, s} end)}
  end

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call(msg, from, %{phase: :starting} = st) do
    if st.starting == :fail and unwrap(msg) != :await_ready,
      do: {:reply, {:error, :starting}, st},
      else: {:noreply, %{st | pending: [{msg, from} | st.pending]}}
  end

  def handle_call({:dl, dl, msg}, from, st) do
    if System.monotonic_time(:millisecond) >= dl do
      expired(msg)
      {:reply, {:error, :timeout}, st}
    else
      Process.put(:pe_deadline, dl)
      t0 = System.monotonic_time(:microsecond)

      try do
        handle_call(msg, from, st)
      after
        Process.delete(:pe_deadline)
        timed(msg, t0)
      end
    end
  end

  def handle_call(:await_ready, _from, st), do: {:reply, :ok, st}

  def handle_call({:append, _, evs} = req, from, st), do: enqueue(req, from, length(evs), st)
  def handle_call({:raw, evs, _, _} = req, from, st), do: enqueue(req, from, length(evs), st)
  def handle_call({:entities, rows} = req, from, st), do: enqueue(req, from, length(rows), st)
  def handle_call({:append_ent, _, evs, rows} = req, from, st), do: enqueue(req, from, length(evs) + length(rows), st)
  def handle_call({:checkpoint, _, _, _} = req, from, st), do: enqueue(req, from, request_weight(req), st)
  def handle_call({:blob, _} = req, from, st), do: enqueue(req, from, 1, st)

  def handle_call({:meta_get, k}, _from, st), do: {:reply, Sql.one(st.db, "SELECT v FROM meta WHERE k = ?1", [k]), st}

  def handle_call({:q, sql, params}, _from, st), do: {:reply, bounded_read(st.db, sql, params), st}

  def handle_call(:info, _from, st) do
    {:reply,
     %{
       path: st.path,
       dir: st.dir,
       blobs_dir: st.blobs_dir,
       segments_dir: st.segments_dir,
       backups_dir: st.backups_dir,
       mode: st.mode,
       disk: st.disk,
       free_pct: st.free_pct,
       banner: banner(st.name),
       segment_last_rowid: st.seg.last,
       boot: st.boot
     }, st}
  end

  def handle_call(:segment_now, from, st) do
    st = update_in(st.seg.waiters, &[from | &1])
    {:noreply, if(st.seg.task, do: st, else: Segments.start(st))}
  end

  def handle_call(:backup_now, from, st) do
    case st.backup do
      nil -> {:noreply, Backup.start(st, from)}
      _ -> {:reply, {:error, :backup_running}, st}
    end
  end

  def handle_call(:disk_now, from, st), do: {:noreply, Disk.start(st, from)}

  # Group-commit cap counts weight, not requests: a checkpoint chunk weighs its size in
  # @weight_unit_bytes so a few-MB write fills the batch on its own instead of sharing a
  # transaction and fsync with 500 small appends.
  @weight_unit_bytes 2_048

  @doc false
  def request_weight({:checkpoint, _, _, bin}) when is_binary(bin), do: 1 + div(byte_size(bin), @weight_unit_bytes)
  def request_weight(_), do: 1

  defp enqueue(req, from, n, st) do
    if st.mode == :full and n > 0 and elem(req, 0) != :raw do
      {:reply, {:error, :read_only}, st}
    else
      st = %{st | queue: [{req, from} | st.queue], qn: st.qn + n}

      cond do
        st.qn >= @cap -> flushed(flush(st))
        st.flush -> {:noreply, st}
        true -> send(self(), :flush); {:noreply, %{st | flush: true}}
      end
    end
  end

  defp flushed(%{fenced: true} = st), do: {:stop, {:lease_lost, st.fenced_by}, st}
  defp flushed(st), do: {:noreply, st}

  # ---------------------------------------------------------------- group commit

  defp flush(%{queue: []} = st), do: st
  defp flush(%{fenced: true} = st), do: st

  defp flush(st) do
    batch = Enum.reverse(st.queue)
    st = %{st | queue: [], qn: 0}
    t0 = System.monotonic_time(:microsecond)

    result =
      with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
        with :ok <- check_mine(st),
             :ok <- injected_disk_fault(),
             {:ok, seqs, replies} <- run_batch(st, batch),
             :ok <- Sqlite3.execute(st.db, "COMMIT") do
          {:ok, seqs, replies}
        else
          e -> Sqlite3.execute(st.db, "ROLLBACK"); e
        end
      end

    :telemetry.execute([:polianka, :store, :commit], %{us: System.monotonic_time(:microsecond) - t0, reqs: length(batch)}, %{})

    case result do
      {:ok, seqs, replies} ->
        Enum.each(replies, fn {from, r} -> GenServer.reply(from, r) end)
        %{st | seqs: seqs}

      {:error, :lease_lost} ->
        Enum.each(batch, fn {_, from} -> GenServer.reply(from, {:error, :lease_lost}) end)
        fence(st)

      {:error, why} ->
        kind = classify(why)
        Logger.error("event store commit failed: #{inspect(why)}")
        Polianka.Counters.fallback(:store_commit_failed, why)
        # mode + banner first, so a caller that sees {:error, :full} also sees the banner
        st = if kind, do: go_full(st, kind, why), else: %{st | seqs: %{}}
        Enum.each(batch, fn {_, from} -> GenServer.reply(from, {:error, if(kind, do: :full, else: why)}) end)
        st
    end
  end

  # fault injection for tests (test/fault): `Polianka.Config.put_test(:disk_writer, fn -> {:error, why} end)`
  # makes every group commit fail as a disk write would; unset in production
  defp injected_disk_fault do
    case Polianka.Config.get(:disk_writer) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp check_mine(st) do
    case Sql.row(st.db, st.stmts.mine, [st.boot]) do
      {:ok, [1]} -> :ok
      {:ok, _} -> {:error, :lease_lost}
      e -> e
    end
  end

  # Each request under its own savepoint: a request error rolls back that request only.
  # FULL / IOERR abort the whole transaction (nothing else will fit either).
  defp run_batch(st, batch) do
    Enum.reduce_while(batch, {:ok, st.seqs, %{}, []}, fn {req, from}, {:ok, seqs, ids, replies} ->
      :ok = Sqlite3.execute(st.db, "SAVEPOINT r")

      res =
        try do
          apply_req(st, req, seqs, ids)
        rescue
          e -> {:error, {:exception, Exception.message(e)}}
        end

      case res do
        {:ok, reply, seqs2, ids2} ->
          Sqlite3.execute(st.db, "RELEASE r")
          {:cont, {:ok, seqs2, ids2, [{from, reply} | replies]}}

        {:error, why} = e ->
          if classify(why) do
            {:halt, e}
          else
            Sqlite3.execute(st.db, "ROLLBACK TO r")
            Sqlite3.execute(st.db, "RELEASE r")
            Logger.warning("event store: request failed alone: #{inspect(why)}")
            {:cont, {:ok, seqs, ids, [{from, e} | replies]}}
          end
      end
    end)
    |> case do
      {:ok, seqs, _ids, replies} -> {:ok, seqs, replies}
      e -> e
    end
  end

  defp classify(why) do
    cond do
      Sql.full?(why) -> :full
      Sql.ioerr?(why) -> :ioerr
      true -> nil
    end
  end

  defp go_full(st, kind, why) do
    Polianka.Metrics.event("store", :full, "#{st.path}: #{inspect(why)}")

    msg =
      case kind do
        :ioerr -> "Event store I/O error (#{why}; on NFS often out of space or quota): read-only until a write succeeds"
        _ -> "Event store is full (SQLITE_FULL): read-only until space is freed"
      end

    put_term(st, :banner, msg)
    st = %{st | mode: :full, seqs: %{}}
    if st.disk_task, do: st, else: Disk.start(st, nil)
  end

  defp fence(st) do
    holder =
      case Sql.all(st.db, "SELECT host, os_pid, boot, since FROM lease") do
        {:ok, [[h, p, b, s]]} -> "#{h} pid #{p} boot #{b} since #{s}"
        _ -> "nobody"
      end

    Logger.error("event store #{st.path}: lease lost (now held by #{holder}); stopping all writes")
    put_term(st, :banner, "Event store lease lost to #{holder}: this core stopped writing")
    Polianka.Metrics.event("store", :lease_lost, holder)
    Enum.each(st.queue, fn {_, from} -> GenServer.reply(from, {:error, :lease_lost}) end)
    Map.merge(st, %{fenced: true, fenced_by: holder, queue: [], qn: 0})
  end

  defp apply_req(st, {:append, topic, events}, seqs, ids) do
    Enum.reduce_while(events, {:ok, [], seqs, ids}, fn ev, {:ok, acc, seqs, ids} ->
      case insert_event(st, Map.put(ev, "topic", topic), false, false, seqs, ids) do
        {:ok, seq, seqs, ids} -> {:cont, {:ok, [seq | acc], seqs, ids}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc, seqs, ids} -> {:ok, {:ok, Enum.reverse(acc)}, seqs, ids}
      e -> e
    end
  end

  defp apply_req(st, {:raw, events, meta, renumber}, seqs, ids) do
    res =
      Enum.reduce_while(events, {:ok, [], seqs, ids}, fn ev, {:ok, acc, seqs, ids} ->
        case insert_event(st, ev, true, renumber, seqs, ids) do
          {:ok, seq, seqs, ids} -> {:cont, {:ok, [seq | acc], seqs, ids}}
          e -> {:halt, e}
        end
      end)

    with {:ok, acc, seqs, ids} <- res,
         :ok <- each_ok(meta, fn {k, v} -> Sql.run(st.db, st.stmts.meta, [k, to_string(v)]) end) do
      {:ok, {:ok, Enum.reverse(acc)}, seqs, ids}
    end
  end

  defp apply_req(st, {:append_ent, topic, events, rows}, seqs, ids) do
    with {:ok, reply, seqs, ids} <- apply_req(st, {:append, topic, events}, seqs, ids),
         {:ok, :ok, seqs, ids} <- apply_req(st, {:entities, rows}, seqs, ids),
         do: {:ok, reply, seqs, ids}
  end

  defp apply_req(st, {:entities, rows}, seqs, ids) do
    now = now_ms()

    with :ok <-
           each_ok(rows, fn
             {k, id, _t, nil} -> Sql.run(st.db, st.stmts.ent_del, [k, id])
             {k, id, t, json} -> Sql.run(st.db, st.stmts.ent_put, [k, id, t, json, now])
           end),
         do: {:ok, :ok, seqs, ids}
  end

  defp apply_req(st, {:checkpoint, topic, seq, bin}, seqs, ids) do
    with :ok <- Sql.run(st.db, st.stmts.ckpt, [topic, seq, {:blob, bin}, now_ms()]), do: {:ok, :ok, seqs, ids}
  end

  defp apply_req(st, {:blob, r}, seqs, ids) do
    params = [r.sha256, r.bytes, r.stored_bytes, r[:mime], r[:origin] || "elixir", r[:created_at] || now_iso()]
    with :ok <- Sql.run(st.db, st.stmts.blob, params), do: {:ok, :ok, seqs, ids}
  end

  defp each_ok(list, fun) do
    Enum.reduce_while(list, :ok, fn x, :ok ->
      case fun.(x) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp insert_event(st, ev, raw?, renumber, seqs, ids) do
    id = ev["id"] || new_id()
    topic = ev["topic"]

    case Map.fetch(ids, id) do
      {:ok, seq} ->
        {:ok, seq, seqs, ids}

      :error ->
        case Sql.row(st.db, st.stmts.by_id, [id]) do
          {:ok, [seq]} ->
            {:ok, seq, seqs, Map.put(ids, id, seq)}

          {:ok, nil} ->
            case status_dedupe(ev, raw?, seqs) do
              {:dup, seqs} ->
                {last, seqs} = last_seq(st, seqs, topic)
                {:ok, last, seqs, ids}

              {:keep, seqs} ->
                insert_new(st, ev, id, topic, raw?, renumber, seqs, ids)
            end

          e ->
            e
        end
    end
  end

  defp insert_new(st, ev, id, topic, raw?, renumber, seqs, ids) do
    {last, seqs} = last_seq(st, seqs, topic)
    given = if raw?, do: ev["seq"]

    seq_rowid =
      cond do
        not is_integer(given) -> {:ok, last + 1, if(raw? and not renumber, do: ev["rowid"])}
        given > last -> {:ok, given, if(renumber, do: nil, else: ev["rowid"])}
        renumber -> {:ok, last + 1, nil}
        true -> {:error, {:seq_conflict, topic, given, last}}
      end

    with {:ok, seq, rowid} <- seq_rowid do
      now = now_iso()

      params = [
        rowid,
        id,
        topic,
        seq,
        ev["node"],
        ev["gen"],
        ev["ts"] || now,
        ev["received_at"] || now,
        ev["type"],
        ev["class"] || "infra",
        ev["takeaway"],
        ev["origin"] || "elixir",
        ev["v"] || Polianka.Protocol.Upcast.current_version(),
        ev["payload"],
        if(is_integer(ev["ext_seq"]), do: ev["ext_seq"])
      ]

      with :ok <- Sql.run(st.db, st.stmts.ins, params),
           do: {:ok, seq, Map.put(seqs, topic, seq), Map.put(ids, id, seq)}
    end
  end

  # :status_dedupe on: a session.status whose payload equals the node's previous status (no other event of
  # the node in between) is not stored. The cache rides in the batch's `seqs` map (reset on a failed batch).
  @status_cache_max 20_000
  defp status_dedupe(%{"node" => node, "type" => type} = ev, false, seqs) when is_binary(node) do
    key = {:status, node}

    cond do
      type != "session.status" ->
        {:keep, if(is_map_key(seqs, key), do: Map.delete(seqs, key), else: seqs)}

      not Polianka.Flags.on?(ev["topic"], :status_dedupe) ->
        {:keep, seqs}

      Map.get(seqs, key) == ev["payload"] and is_binary(ev["payload"]) ->
        {:dup, seqs}

      true ->
        seqs = if map_size(seqs) > @status_cache_max, do: Map.reject(seqs, fn {k, _} -> match?({:status, _}, k) end), else: seqs
        {:keep, Map.put(seqs, key, ev["payload"])}
    end
  end

  defp status_dedupe(_ev, _raw?, seqs), do: {:keep, seqs}

  defp last_seq(st, seqs, topic) do
    case seqs do
      %{^topic => n} -> {n, seqs}
      _ -> {:ok, [n]} = Sql.row(st.db, st.stmts.max_seq, [topic]); {n, Map.put(seqs, topic, n)}
    end
  end

  # ---------------------------------------------------------------- timers

  @impl true
  def handle_info(:open_retry, %{phase: :starting} = st), do: open_step(st)
  def handle_info(_msg, %{phase: :starting} = st), do: {:noreply, st}

  def handle_info(:flush, st) do
    t0 = System.monotonic_time(:microsecond)
    r = flushed(flush(%{st | flush: false}))
    timed({:flush, st.qn}, t0)
    r
  end

  def handle_info(:heartbeat, st) do
    Process.send_after(self(), :heartbeat, st.heartbeat_ms)
    st = flush(st)

    if st.fenced do
      flushed(st)
    else
      case Sql.run(st.db, st.stmts.hb, [now_ms(), st.boot, st.host, os_pid()]) do
        :ok ->
          if Sqlite3.changes(st.db) == {:ok, 1}, do: {:noreply, probe(st)}, else: flushed(fence(st))

        {:error, why} ->
          kind = classify(why)
          if kind && st.mode != :full, do: {:noreply, go_full(st, kind, why)}, else: {:noreply, st}
      end
    end
  end

  def handle_info(:segment, st) do
    Process.send_after(self(), :segment, st.segment_ms)
    {:noreply, if(st.seg.task, do: st, else: Segments.start(st))}
  end

  def handle_info(:segment_retry, st), do: {:noreply, if(st.seg.task, do: st, else: Segments.start(st))}

  def handle_info(:disk, st) do
    Process.send_after(self(), :disk, st.disk_ms)
    {:noreply, if(st.disk_task, do: st, else: Disk.start(st, nil))}
  end

  def handle_info(:backup_tick, st) do
    Process.send_after(self(), :backup_tick, 60_000)
    today = Date.utc_today()

    hour = DateTime.utc_now().hour
    slot = {today, hour}

    if st.backup == nil and st.backup_day != slot and hour in backup_hours(st),
      do: {:noreply, Backup.start(%{st | backup_day: slot}, nil)},
      else: {:noreply, st}
  end

  def handle_info(:backup_retry, st), do: {:noreply, if(st.backup, do: st, else: Backup.start(st, nil))}

  def handle_info({:backup_step, ref}, %{backup: %{ref: ref}} = st), do: {:noreply, Backup.step(st)}

  def handle_info({ref, msg}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    cond do
      st.seg.task && st.seg.task.ref == ref -> {:noreply, Segments.done(st, msg)}
      st.disk_task && st.disk_task.ref == ref -> {:noreply, Disk.done(st, msg)}
      st.backup && st.backup[:task] && st.backup.task.ref == ref -> {:noreply, Backup.verified(st, msg)}
      true -> {:noreply, st}
    end
  end

  def handle_info({:DOWN, ref, :process, _, why}, st) do
    cond do
      st.seg.task && st.seg.task.ref == ref -> {:noreply, Segments.done(st, {:error, why})}
      st.disk_task && st.disk_task.ref == ref -> {:noreply, Disk.done(st, {:error, why})}
      st.backup && st.backup[:task] && st.backup.task.ref == ref -> {:noreply, Backup.verified(st, {:error, why})}
      true -> {:noreply, st}
    end
  end

  def handle_info({:EXIT, pid, why}, %{pool: pid} = st) when is_pid(pid) do
    Logger.error("event store read pool exited: #{inspect(why)}; restarting")
    put_term(st, :pool, nil)
    {:noreply, start_pool(%{st | pool: nil})}
  end

  def handle_info({:EXIT, _, _}, st), do: {:noreply, st}
  def handle_info(_, st), do: {:noreply, st}

  # In :full mode, try a rolled-back 64 KiB write; clear the mode when it fits and
  # the disk is not below 1 %.
  defp probe(%{mode: :full} = st) do
    ok =
      with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
        r = Sqlite3.execute(st.db, "INSERT OR REPLACE INTO meta (k, v) VALUES ('space_probe', zeroblob(65536))")
        Sqlite3.execute(st.db, "ROLLBACK")
        r == :ok
      else
        _ -> false
      end

    if ok and st.disk != :low do
      Logger.warning("event store: writes resumed after FULL/IOERR")
      put_term(st, :banner, disk_banner(st.disk, st.free_pct))
      %{st | mode: :ok}
    else
      st
    end
  end

  defp probe(st), do: st

  @impl true
  def terminate(_reason, st) do
    st = stop_pool(st)

    cond do
      st.db == nil ->
        :ok

      st.fenced ->
        Sqlite3.close(st.db)

      true ->
        st = flush(st)
        unless st.fenced, do: Sql.run(st.db, st.stmts.hb, [0, st.boot, st.host, os_pid()])
        Sqlite3.close(st.db)
    end

    Enum.each(st.pending, fn {_, from} -> GenServer.reply(from, {:error, :stopped}) end)
    :ok
  end

  # ---------------------------------------------------------------- helpers used by submodules

  @doc false
  def put_term(st, key, val) do
    k = {__MODULE__, st.name, key}
    if :persistent_term.get(k, :__none) != val, do: :persistent_term.put(k, val)
  end

  @doc false
  def disk_banner(:low, i), do: "Disk almost full (#{Disk.gb(i.avail)} GB free, #{i.pct}%): new spawns and builds are stopped"
  def disk_banner(:warn, i), do: "Disk low (#{Disk.gb(i.avail)} GB free, #{i.pct}%)"
  def disk_banner(_, _), do: nil

  def now_ms, do: System.os_time(:millisecond)
  def now_iso, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  defp os_pid, do: System.pid()

  defp host do
    {:ok, h} = :inet.gethostname()
    to_string(h)
  end

  # ---------------------------------------------------------------- bounded reads

  @read_budget_ms 15_000

  @doc false
  def unwrap({:dl, _, msg}), do: msg
  def unwrap(msg), do: msg

  defp expired(msg) do
    :telemetry.execute([:polianka, :store, :expired], %{count: 1}, %{req: req_kind(msg)})
  end

  # Telemetry `[:polianka, :store, :request]`: `%{us: duration}` of one writer request
  # (reads, enqueues, flushes) with `%{req: kind, sql: first 80 chars or nil}`.
  defp timed(msg, t0) do
    us = System.monotonic_time(:microsecond) - t0
    sql = case msg do
      {:q, sql, _} -> String.slice(sql, 0, 80)
      _ -> nil
    end
    :telemetry.execute([:polianka, :store, :request], %{us: us}, %{req: req_kind(msg), sql: sql})
  end

  defp req_kind(msg) when is_tuple(msg), do: elem(msg, 0)
  defp req_kind(msg), do: msg

  # Reads (pool workers, or the writer when no pool). A read may use at most
  # what is left of its caller's deadline (capped at 15 s): past that, sqlite3_interrupt
  # stops it, so one slow query can't hold every writer and reader behind it.
  defp bounded_read(db, sql, params), do: bounded_read(db, sql, params, Process.get(:pe_deadline))

  @doc false
  # `dl`: caller's monotonic deadline in ms (nil: none); `cap`: max budget in ms.
  def bounded_read(db, sql, params, dl, cap \\ @read_budget_ms) do
    budget =
      case dl do
        nil -> cap
        dl -> dl - System.monotonic_time(:millisecond)
      end
      |> min(cap)
      |> max(1)

    me = self()
    ref = make_ref()

    killer =
      spawn(fn ->
        mon = Process.monitor(me)

        receive do
          {^ref, :done} -> :ok
          {:DOWN, ^mon, _, _, _} -> :ok
        after
          budget -> Sqlite3.interrupt(db)
        end
      end)

    try do
      case Sql.all(db, sql, params) do
        {:error, e} = err ->
          if is_binary(e) and String.contains?(e, "interrupt") do
            :telemetry.execute([:polianka, :store, :read_interrupted], %{budget_ms: budget}, %{sql: String.slice(sql, 0, 120)})
            Logger.warning("store read interrupted after #{budget} ms: #{String.slice(sql, 0, 120)}")
            {:error, :timeout}
          else
            err
          end

        ok ->
          ok
      end
    after
      send(killer, {ref, :done})
    end
  end


  @doc false
  # UTC hours a backup runs in: `backup_hours` (list) wins, else the single `backup_hour`.
  def backup_hours(st) do
    case Map.get(st, :backup_hours) do
      [_ | _] = hs -> hs
      _ -> if is_integer(st.backup_hour), do: [st.backup_hour], else: []
    end
  end
end
