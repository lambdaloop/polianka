defmodule Polianka.EventStore.Open do
  @moduledoc """
  Startup of `Polianka.EventStore`: the initial writer state, opening the file under the `unix-excl` VFS,
  taking (or refusing) the lease row, preparing the statements and starting the read pool.
  Pure functions over the writer's state map; the process module keeps the callbacks.
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Disk, Insert, LockHolders, ReadPool, Sql}

  @heartbeat_ms 5_000

  defp stale_ms(opts), do: opts[:stale_ms] || Polianka.Config.get(:store_stale_ms)

  @doc "Initial state for `opts`, with the persistent-term flags and the backup status configured."
  def init_state(opts) do
    path = Path.expand(Keyword.fetch!(opts, :path))
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    st = struct!(EventStore.State, Map.merge(config_state(opts, path, dir), runtime_state(opts)))

    EventStore.put_term(st, :banner, nil)
    EventStore.put_term(st, :disk, :ok)
    EventStore.put_term(st, :pool, nil)

    Polianka.BackupStatus.configure(st.name, %{
      dir: opts[:backup_dir] || Polianka.Config.get(:backup_dir) || Path.dirname(st.backups.dir),
      backups_dir: st.backups.dir,
      segments_dir: st.seg.dir,
      backup_hours: EventStore.backup_hours(st)
    })

    st
  end

  defp config_state(opts, path, dir) do
    bdir = opts[:backup_dir] || dir

    %{
      vsn: EventStore.vsn(),
      name: opts[:name] || self(),
      path: path,
      dir: dir,
      blobs_dir: opts[:blobs_dir] || Path.join(dir, "blobs"),
      stale_ms: stale_ms(opts),
      heartbeat_ms: opts[:heartbeat_ms] || @heartbeat_ms,
      starting: Keyword.get(opts, :starting, :wait),
      deadline: EventStore.now_ms() + Keyword.get(opts, :lock_wait, 120_000),
      pool_size: Keyword.get(opts, :read_pool, 4),
      seg: %{
        last: 0,
        task: nil,
        waiters: [],
        dir: opts[:segments_dir] || Path.join(bdir, "segments"),
        ms: Keyword.get(opts, :segment_ms, 60_000)
      },
      disk: %{
        mode: :ok,
        ms: Keyword.get(opts, :disk_ms, 60_000),
        df: opts[:df] || (&Disk.free/1),
        free_pct: nil,
        task: nil
      },
      backups: %{
        dir: opts[:backups_dir] || Path.join(bdir, "backups"),
        hour: Keyword.get(opts, :backup_hour, 3),
        hours: Keyword.get(opts, :backup_hours),
        day: nil,
        retry: 0
      }
    }
  end

  defp runtime_state(_opts) do
    %{
      boot: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      host: host(),
      phase: :starting,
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
      backup: nil,
      pool: nil
    }
  end

  @doc """
  One attempt to open the store. `{:ready, st}` (open, timers armed), `{:noreply, st}` (retry armed) or
  `{:stop, why, st}` (gave up at the deadline; pending callers were answered).
  """
  def step(st) do
    case try_open(st) do
      {:ok, st} ->
        {:ready, ready(st)}

      {:retry, msg, db} ->
        if db, do: Sqlite3.close(db)
        if msg != st.last_msg, do: Logger.warning("event store #{st.path}: #{msg}; retrying")
        retry_or_give_up(st, msg)

      # a stray of ours held the lock and is gone now: try again at once
      {:stopped, msg, db} ->
        if db, do: Sqlite3.close(db)
        Logger.warning("event store #{st.path}: #{msg}")
        step(%{st | last_msg: msg})

      # a holder we may not stop: waiting until the deadline would not help
      {:give_up, msg, db} ->
        if db, do: Sqlite3.close(db)
        give_up(st, msg)
    end
  end

  defp retry_or_give_up(st, msg) do
    if EventStore.now_ms() >= st.deadline do
      give_up(st, msg)
    else
      Process.send_after(
        self(),
        :open_retry,
        min(Polianka.Config.get(:store_open_retry_ms), max(st.deadline - EventStore.now_ms(), 0))
      )

      {:noreply, %{st | last_msg: msg}}
    end
  end

  defp give_up(st, msg) do
    Logger.error("event store #{st.path}: #{msg}; giving up")
    why = {:locked, msg}
    Enum.each(st.pending, fn {_, from} -> GenServer.reply(from, {:error, why}) end)
    {:stop, why, %{st | pending: []}}
  end

  defp ready(st) do
    {:ok, last} = Sql.one(st.db, "SELECT v FROM meta WHERE k = 'segment_last_rowid'")
    st = %{st | phase: :ready, seg: %{st.seg | last: String.to_integer(last || "0")}}
    st = start_pool(st)
    Process.send_after(self(), :heartbeat, st.heartbeat_ms)
    if is_integer(st.seg.ms), do: Process.send_after(self(), :segment, st.seg.ms)
    if is_integer(st.disk.ms), do: send(self(), :disk)
    if EventStore.backup_hours(st) != [], do: Process.send_after(self(), :backup_tick, 60_000)
    st
  end

  # Read connections (ReadPool) share this process's unix-excl lock and heap
  # wal-index; none when `read_pool: 0` (reads then run on the writer).
  @doc false
  def start_pool(%{pool_size: n} = st) when is_integer(n) and n > 0 do
    {:ok, pid} = ReadPool.start_link(path: st.path, size: n)
    EventStore.put_term(st, :pool, pid)
    %{st | pool: pid}
  end

  def start_pool(st), do: st

  @doc false
  def stop_pool(st) do
    case Map.get(st, :pool) do
      pid when is_pid(pid) ->
        EventStore.put_term(st, :pool, nil)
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
      check_lease(st, lease, db)
    else
      {:ok, other} -> {:retry, "journal_mode is #{inspect(other)}", db}
      {:error, e} -> locked(st, e, db)
    end
  end

  defp check_lease(st, lease, db) do
    case lease do
      [[h, p, b, since, hb]] when b != st.boot ->
        case takeover?(st, h, p, hb) do
          {true, why} ->
            if hb > 0, do: Logger.warning("event store #{st.path}: taking over lease of #{h} pid #{p} (#{why})")
            take_lease(st, db)

          false ->
            Sqlite3.execute(db, "ROLLBACK")

            {:retry,
             "store leased by #{h} pid #{p} since #{since} (heartbeat #{div(EventStore.now_ms() - hb, 1000)} s ago)",
             db}
        end

      _ ->
        take_lease(st, db)
    end
  end

  # "database is locked": another OS process holds a POSIX lock on the file (docs/read-pool.md). Name it from
  # /proc/locks. For a topic.db: stop it when it is a stray of ours (store_stop_strays), give up at once when it is
  # not ours to stop, and wait (retry) only for a node that is still exiting or when the holder cannot be seen.
  # Only a topic node's topic.db: other stores (the hub's core.db) name the holder and keep retrying as before.
  defp locked(st, e, db) do
    case LockHolders.holders(st.path) do
      [_ | _] = hs ->
        if Path.basename(st.path) == "topic.db",
          do: locked_by(st, hs, e, db),
          else: {:retry, "store locked by #{Enum.map_join(hs, "; ", &LockHolders.describe/1)} (#{e})", db}

      _ ->
        {:retry, "store locked by #{lease_file_holder(st)} (#{e})", db}
    end
  end

  defp locked_by(st, hs, e, db) do
    named = Enum.map_join(hs, "; ", &LockHolders.describe/1)
    classes = Enum.map(hs, &LockHolders.classify/1)

    cond do
      Enum.any?(classes, &(&1 in [:other, :jcode])) ->
        {:give_up, "store locked by #{named} (#{e})", db}

      :stray in classes and Polianka.Config.get(:store_stop_strays) != true ->
        {:give_up, "store locked by #{named}; store_stop_strays is off: stop it yourself (#{e})", db}

      :stray in classes ->
        stop_strays(st, Enum.filter(hs, &(LockHolders.classify(&1) == :stray)), named, e, db)

      true ->
        {:retry, "store locked by #{named} (#{e})", db}
    end
  end

  defp stop_strays(st, strays, named, e, db) do
    results = Enum.map(strays, &{&1, LockHolders.stop(&1, path: st.path)})

    case Enum.reject(results, fn {_, r} -> r == :stopped end) do
      [] ->
        {:stopped, "stopped our stray lock holder #{Enum.map_join(strays, "; ", &LockHolders.describe/1)}", db}

      left ->
        failed = Enum.map_join(left, "; ", fn {h, r} -> "#{h.pid}: #{inspect(r)}" end)
        {:give_up, "store locked by #{named}; could not stop it (#{failed}) (#{e})", db}
    end
  end

  # We already hold the SQLite lock here, so a live holder in another OS process is
  # not writing (a holder in this VM shares our process lock: the lease decides);
  # the lease decides whether it may come back.
  defp takeover?(st, h, p, hb) do
    owner = :global.whereis_name({EventStore, st.path})

    cond do
      # another live store in this BEAM owns the file: never take it, whatever SQLite let through
      is_pid(owner) and owner != self() and Process.alive?(owner) ->
        Logger.warning(
          "event store #{st.path}: SQLite lock granted while #{inspect(owner)} in this VM owns the store; refusing"
        )

        false

      hb == 0 ->
        {true, "clean shutdown"}

      EventStore.now_ms() - hb >= st.stale_ms ->
        {true, "stale"}

      h == st.host and p == System.pid() ->
        {true, "earlier incarnation in this OS process"}

      h == st.host and not pid_alive?(p) ->
        {true, "holder pid is dead on this host"}

      true ->
        false
    end
  end

  @doc false
  def pid_alive?(pid) do
    if File.dir?("/proc/self") do
      File.dir?("/proc/#{pid}")
    else
      match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true, env: Polianka.SafeEnv.env()))
    end
  end

  defp take_lease(st, db) do
    since = EventStore.now_iso()
    Sql.exec!(db, "DELETE FROM lease")

    {:ok, s} = Sqlite3.prepare(db, "INSERT INTO lease VALUES (1, ?1, ?2, ?3, ?4, ?5)")
    :ok = Sql.run(db, s, [st.host, System.pid(), st.boot, since, EventStore.now_ms()])
    Sqlite3.release(db, s)
    Sql.exec!(db, "COMMIT")
    :global.re_register_name({EventStore, st.path}, self())

    Polianka.Persist.put_bytes(
      :run_file,
      st.path <> ".lease",
      JSON.encode!(%{host: st.host, os_pid: System.pid(), boot: st.boot, since: since})
    )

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
      ins: Insert.insert_sql(),
      ent_put:
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES (?1, ?2, ?3, ?4, ?5) " <>
          "ON CONFLICT (kind, id) DO UPDATE SET topic = excluded.topic, data = excluded.data, updated_ms = excluded.updated_ms",
      ent_del: "DELETE FROM entities WHERE kind = ?1 AND id = ?2",
      ckpt: "INSERT OR REPLACE INTO checkpoints (topic, seq, term, updated_ms) VALUES (?1, ?2, ?3, ?4)",
      blob:
        "INSERT OR IGNORE INTO blobs (sha256, bytes, stored_bytes, mime, origin, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      meta: "INSERT OR REPLACE INTO meta (k, v) VALUES (?1, ?2)",
      hb: "UPDATE lease SET heartbeat_ms = ?1 WHERE boot = ?2 AND host = ?3 AND os_pid = ?4",
      mine: "SELECT count(*) FROM lease WHERE boot = ?1"
    }

    %{
      st
      | stmts:
          Map.new(sqls, fn {k, q} ->
            {:ok, s} = Sqlite3.prepare(st.db, q)
            {k, s}
          end)
    }
  end

  defp host do
    {:ok, h} = :inet.gethostname()
    to_string(h)
  end
end
