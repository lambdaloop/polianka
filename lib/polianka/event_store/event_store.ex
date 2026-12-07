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
  alias Polianka.EventStore.{Sql, Reader, Segments, Backup, Disk, ReadPool, Insert, Open, Commit, Ticks, Bounded}

  @cap 500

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

  @doc """
  Append events (string-keyed maps without seq) to `topic`. Returns their seqs in order; an event the
  status dedupe dropped (a repeat of the node's last status) was not stored and has `:deduped` in
  place of a seq, and is not announced.
  """
  def append(topic, events) when is_binary(topic),
    do: append(__MODULE__, topic, events, Polianka.Config.get(:store_call_ms))

  def append(store, topic, events), do: append(store, topic, events, Polianka.Config.get(:store_call_ms))

  @impl Polianka.EventStore.Behaviour
  def append(store, topic, events, timeout) when is_binary(topic) and is_list(events) do
    # Validate and encode in the caller: one bad event must not fail a group commit shared with others.
    case Polianka.TopicLink.Forward.guard(store, topic, events, timeout) do
      {:forwarded, res} -> res
      :local -> append_local(store, topic, events, timeout)
    end
  end

  defp append_local(store, topic, events, timeout) do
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
  def append_with_entities(store, topic, events, rows, timeout \\ Polianka.Config.get(:store_call_ms))
  def append_with_entities(store, topic, events, [], timeout), do: append(store, topic, events, timeout)

  def append_with_entities(store, topic, events, rows, timeout) when is_binary(topic) and is_list(events) do
    case Polianka.TopicLink.Forward.guard(store, topic, events, timeout) do
      # the node numbers the events; the rows of the hub's own projection are not part of the node's log
      {:forwarded, {:ok, _} = res} -> if put_rows(store, rows, timeout) == :ok, do: res, else: {:error, :rows_failed}
      {:forwarded, err} -> err
      :local -> append_entities_local(store, topic, events, rows, timeout)
    end
  end

  defp put_rows(store, rows, timeout) do
    case encode_rows(rows) do
      {:ok, rows} -> call(store, {:entities, rows}, timeout)
      e -> e
    end
  end

  defp append_entities_local(store, topic, events, rows, timeout) do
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

  @doc """
  Announce events another path stored with their own seq (the topic link's replica of a node-owned topic) on
  `events_channel/0`, as `append/4` does for its own: without it the hub's Topic.Server, pages and search see a
  node's events only when the hub writes something itself. `events` carry `"seq"` and `"id"`. Announced whichever
  store holds them: the replica is the only writer of such a topic.
  """
  def announce_stored(topic, events) do
    full = for e <- events, is_integer(e["seq"]), do: e
    announce(__MODULE__, topic, full, full, Enum.map(full, & &1["seq"]))
  end

  defp announce(store, topic, events, evs, seqs) do
    if store == __MODULE__ and Process.whereis(Polianka.PubSub) do
      full =
        [events, evs, seqs]
        |> Enum.zip()
        |> Enum.reject(fn {_, _, seq} -> seq == :deduped end)
        |> Enum.map(fn {orig, enc, seq} ->
          orig
          |> Map.put("id", enc["id"])
          |> Map.put("topic", topic)
          |> Map.put("seq", seq)
          |> Map.put_new("received_at", orig["ts"])
          |> Map.put(
            "payload",
            if(is_binary(orig["payload"]), do: JSON.decode!(orig["payload"]), else: orig["payload"] || %{})
          )
        end)

      if full != [], do: Phoenix.PubSub.broadcast(Polianka.PubSub, @events_channel, {:appended, topic, full})
    end

    :ok
  rescue
    e ->
      Logger.error("store announce of #{topic} failed: " <> Exception.format(:error, e, __STACKTRACE__))
      :ok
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
  the mapping. `fill: true` (copy repair, `Polianka.TopicLink.CopyCheck`) keeps a given seq at or below the last one:
  the event fills a hole, a taken seq fails with the SQLite constraint error.
  """
  def append_raw(store, events, meta \\ [], timeout \\ 60_000, opts \\ []) do
    mode = if opts[:fill] == true, do: :fill, else: opts[:renumber] == true

    with true <- Enum.all?(events, &(is_map(&1) and is_binary(&1["topic"]))) || {:error, :bad_event},
         {:ok, evs} <- encode_events(events, true) do
      call(store, {:raw, evs, meta, mode}, timeout)
    end
  end

  @doc """
  Move the events of `topic` from `from_seq` up into the topic `into` (ids prefixed `stray~`, the writer's seq cache
  and the topic's checkpoints from there on dropped), as one request. `{:ok, moved}`. Used by the topic link to set
  aside what the hub wrote into a topic its node owns (`Polianka.TopicLink.Replica.heal/4`); nothing is deleted.
  """
  def quarantine(store, topic, from_seq, into, timeout \\ 60_000)
      when is_binary(topic) and is_integer(from_seq) and is_binary(into),
      do: call(store, {:quarantine, topic, from_seq, into}, timeout)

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
  def checkpoint_put(store, topic, seq, term, timeout \\ Polianka.Config.get(:store_call_ms)) do
    bin = :erlang.term_to_binary(term) |> zstd()
    call(store, {:checkpoint, topic, seq, bin}, timeout)
  end

  def entity_put(kind, id, topic, map), do: entity_put(__MODULE__, kind, id, topic, map)

  def entity_put(store, kind, id, topic, map, timeout \\ Polianka.Config.get(:store_call_ms)),
    do: entity_put_many(store, [{kind, id, topic, map}], timeout)

  @doc "Batch of `{kind, id, topic, map}`; `map = nil` deletes."
  @impl Polianka.EventStore.Behaviour
  def entity_put_many(store, rows, timeout \\ Polianka.Config.get(:store_call_ms)) do
    rows = for {k, id, t, m} <- rows, do: {k, id, t, if(m, do: JSON.encode!(m))}
    call(store, {:entities, rows}, timeout)
  rescue
    _ in [Protocol.UndefinedError, ArgumentError] -> {:error, :bad_entity}
  end

  @doc """
  Check and write record ops (`Polianka.Records.Rules`) as `writer` in the writer's group commit, all or nothing.
  Returns `{:ok, written_records}` or `{:error, {op_index, reason}}`; a rejection writes nothing and does not fail the
  other requests in the same commit.
  """
  def records(store, writer, ops, timeout \\ Polianka.Config.get(:store_call_ms)),
    do: call(store, {:records, writer, ops}, timeout)

  @doc "Index row for a blob file (`Polianka.Blobs`)."
  def blob_index(store, row, timeout \\ Polianka.Config.get(:store_call_ms)), do: call(store, {:blob, row}, timeout)

  def delete_superseded(store, rowids, timeout \\ Polianka.Config.get(:store_call_ms)),
    do: call(store, {:rows, :delete_superseded, rowids}, timeout)

  def reencode(store, rowids, timeout \\ Polianka.Config.get(:store_call_ms)),
    do: call(store, {:rows, :reencode, rowids}, timeout)

  def incremental_vacuum(store, pages, timeout \\ Polianka.Config.get(:store_call_ms)),
    do: call(store, {:q, "PRAGMA incremental_vacuum(#{pages})", []}, timeout)

  @impl Polianka.EventStore.Behaviour
  def meta_get(store, k, timeout \\ Polianka.Config.get(:store_call_ms)) do
    # a read on the read pool, so a busy writer (a long flush, a backup step) does not delay it; a store without a
    # pool (starting, `read_pool: 0`) asks the writer. meta_put replies after its commit, so a later get sees it.
    case :persistent_term.get({__MODULE__, store, :pool}, nil) do
      pid when is_pid(pid) and is_integer(timeout) ->
        case pool_read(store, "SELECT v FROM meta WHERE k = ?1", [k], timeout) do
          {:ok, [[v | _] | _]} -> {:ok, v}
          {:ok, _} -> {:ok, nil}
          e -> e
        end

      _ ->
        call(store, {:meta_get, k}, timeout)
    end
  end

  @impl Polianka.EventStore.Behaviour
  def meta_put(store, k, v, timeout \\ Polianka.Config.get(:store_call_ms)) do
    case call(store, {:raw, [], [{k, v}], false}, timeout) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  @doc "Store info: path, dirs, mode, disk, banner."
  @impl Polianka.EventStore.Behaviour
  def info(store \\ __MODULE__, timeout \\ Polianka.Config.get(:store_call_ms)), do: call(store, :info, timeout)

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

  # vsn 3: struct (vsn 2 was a plain map with the same keys; fenced_by was only set once fenced)
  # vsn 4: the backup schedule, the disk monitor and the segment exporter settings are nested maps
  @vsn 4

  defmodule State do
    @moduledoc false
    @enforce_keys [:name, :path, :dir]
    defstruct [
      :name,
      :path,
      :dir,
      :blobs_dir,
      :stale_ms,
      :heartbeat_ms,
      :deadline,
      :boot,
      :host,
      :last_msg,
      :fenced_by,
      :db,
      :backup,
      :pool,
      vsn: 4,
      starting: :wait,
      pool_size: 4,
      phase: :starting,
      pending: [],
      fenced: false,
      stmts: %{},
      queue: [],
      qn: 0,
      flush: false,
      seqs: %{},
      mode: :ok,
      # backup schedule: dir, UTC hour(s), last slot started, retries after a failed run (`backup` is the running one)
      backups: %{dir: nil, hour: nil, hours: nil, day: nil, retry: 0},
      # disk monitor: level (:ok | :low ...), check interval, free-space fn, last reading, running check
      disk: %{mode: :ok, ms: 60_000, df: nil, free_pct: nil, task: nil},
      # segment exporter: last exported rowid, running export, waiters, target dir, interval
      seg: %{last: 0, task: nil, waiters: [], dir: nil, ms: 60_000}
    ]
  end

  @doc false
  def vsn, do: @vsn

  # v2: the `ins` statement has the enc column, so a v1 process re-prepares it (Insert.upgrade/1)
  @impl true
  def code_change(_old, st, _extra) when is_map(st),
    do: {:ok, st |> Insert.upgrade() |> Polianka.EventStore.Migrate.state()}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, Open.init_state(opts), {:continue, :open}}
  end

  @impl true
  def handle_continue(:open, st), do: open_step(st)

  defp open_step(st) do
    case Open.step(st) do
      {:ready, st} -> replay_pending(st)
      other -> other
    end
  end

  # Replay calls that arrived while opening, in arrival order.
  defp replay_pending(st) do
    Enum.reduce(Enum.reverse(st.pending), {:noreply, %{st | pending: []}}, fn {msg, from}, {:noreply, st} ->
      case handle_call(msg, from, st) do
        {:reply, r, st} ->
          GenServer.reply(from, r)
          {:noreply, st}

        {:noreply, st} ->
          {:noreply, st}
      end
    end)
  end

  defdelegate pid_alive?(pid), to: Open

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call(msg, from, %{phase: :starting} = st), do: starting_call(msg, from, st)
  def handle_call({:dl, dl, msg}, from, st), do: deadline_call(dl, msg, from, st)
  def handle_call(:await_ready, _from, st), do: {:reply, :ok, st}
  def handle_call({:append, _, evs} = req, from, st), do: enqueue(req, from, length(evs), st)
  def handle_call({:raw, evs, _, _} = req, from, st), do: enqueue(req, from, length(evs), st)
  def handle_call({:entities, rows} = req, from, st), do: enqueue(req, from, length(rows), st)
  def handle_call({:append_ent, _, evs, rows} = req, from, st), do: enqueue(req, from, length(evs) + length(rows), st)
  def handle_call({:records, _writer, ops} = req, from, st), do: enqueue(req, from, max(length(ops), 1), st)

  def handle_call(req, from, st) when elem(req, 0) in [:checkpoint, :blob, :rows, :quarantine],
    do: enqueue(req, from, request_weight(req), st)

  def handle_call({:meta_get, k}, _from, st), do: {:reply, Sql.one(st.db, "SELECT v FROM meta WHERE k = ?1", [k]), st}
  def handle_call({:q, sql, params}, _from, st), do: {:reply, Bounded.bounded_read(st.db, sql, params), st}
  def handle_call(:info, _from, st), do: {:reply, info_map(st), st}
  def handle_call(:segment_now, from, st), do: start_segment(from, st)
  def handle_call(:backup_now, from, st), do: start_backup(from, st)
  def handle_call(:disk_now, from, st), do: {:noreply, Disk.start(st, from)}

  defp starting_call(msg, from, st) do
    if st.starting == :fail and unwrap(msg) != :await_ready,
      do: {:reply, {:error, :starting}, st},
      else: {:noreply, %{st | pending: [{msg, from} | st.pending]}}
  end

  defp deadline_call(dl, msg, from, st) do
    if System.monotonic_time(:millisecond) >= dl do
      Bounded.expired(msg)
      {:reply, {:error, :timeout}, st}
    else
      Process.put(:pe_deadline, dl)
      t0 = System.monotonic_time(:microsecond)

      try do
        handle_call(msg, from, st)
      after
        Process.delete(:pe_deadline)
        Bounded.timed(msg, t0)
      end
    end
  end

  defp info_map(st) do
    %{
      path: st.path,
      dir: st.dir,
      blobs_dir: st.blobs_dir,
      segments_dir: st.seg.dir,
      backups_dir: st.backups.dir,
      mode: st.mode,
      disk: st.disk.mode,
      free_pct: st.disk.free_pct,
      banner: banner(st.name),
      segment_last_rowid: st.seg.last,
      boot: st.boot
    }
  end

  defp start_segment(from, st) do
    st = update_in(st.seg.waiters, &[from | &1])
    {:noreply, if(st.seg.task, do: st, else: Segments.start(st))}
  end

  defp start_backup(from, st) do
    case st.backup do
      nil -> {:noreply, Backup.start(st, from)}
      _ -> {:reply, {:error, :backup_running}, st}
    end
  end

  # Group-commit cap counts weight, not requests: a checkpoint chunk weighs its size in
  # @weight_unit_bytes so a few-MB write fills the batch on its own instead of sharing a
  # transaction and fsync with 500 small appends.
  @weight_unit_bytes 2_048

  @doc false
  def request_weight({:checkpoint, _, _, bin}) when is_binary(bin), do: 1 + div(byte_size(bin), @weight_unit_bytes)
  def request_weight({:rows, _, ids}), do: max(length(ids), 1)
  def request_weight(_), do: 1

  defp enqueue(req, from, n, st) do
    if st.mode == :full and n > 0 and elem(req, 0) != :raw do
      {:reply, {:error, :read_only}, st}
    else
      st = %{st | queue: [{req, from} | st.queue], qn: st.qn + n}

      cond do
        st.qn >= @cap ->
          Commit.flushed(Commit.flush(st))

        st.flush ->
          {:noreply, st}

        true ->
          send(self(), :flush)
          {:noreply, %{st | flush: true}}
      end
    end
  end

  # ---------------------------------------------------------------- timers

  @impl true
  def handle_info(:open_retry, %{phase: :starting} = st), do: open_step(st)
  def handle_info(_msg, %{phase: :starting} = st), do: {:noreply, st}
  def handle_info(:flush, st), do: Ticks.flush(st)
  def handle_info(:heartbeat, st), do: Ticks.heartbeat(st)
  def handle_info(:segment, st), do: Ticks.segment(st)
  def handle_info(:segment_retry, st), do: Ticks.segment_retry(st)
  def handle_info(:disk, st), do: Ticks.disk(st)
  def handle_info(:backup_tick, st), do: Ticks.backup_tick(st)
  def handle_info(:backup_retry, st), do: Ticks.backup_retry(st)
  def handle_info({:backup_step, ref}, %{backup: %{ref: ref}} = st), do: {:noreply, Backup.step(st)}
  def handle_info({ref, msg}, st) when is_reference(ref), do: Ticks.task_result(st, ref, msg)
  def handle_info({:DOWN, ref, :process, _, why}, st), do: Ticks.task_down(st, ref, why)
  def handle_info({:EXIT, pid, why}, %{pool: pid} = st) when is_pid(pid), do: Ticks.pool_exit(st, why)
  def handle_info({:EXIT, _, _}, st), do: {:noreply, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    st = Open.stop_pool(st)

    cond do
      st.db == nil ->
        :ok

      st.fenced ->
        Sqlite3.close(st.db)

      true ->
        st = Commit.flush(st)
        unless st.fenced, do: Sql.run(st.db, st.stmts.hb, [0, st.boot, st.host, System.pid()])
        Sqlite3.close(st.db)
    end

    Enum.each(st.pending, fn {_, from} -> GenServer.reply(from, {:error, :stopped}) end)
    :ok
  end

  @doc false
  defdelegate start_pool(st), to: Open

  # ---------------------------------------------------------------- helpers used by submodules

  @doc false
  def put_term(st, key, val) do
    k = {__MODULE__, st.name, key}
    if :persistent_term.get(k, :__none) != val, do: :persistent_term.put(k, val)
  end

  @doc false
  def disk_banner(:low, i),
    do: "Disk almost full (#{Disk.gb(i.avail)} GB free, #{i.pct}%): new spawns and builds are stopped"

  def disk_banner(:warn, i), do: "Disk low (#{Disk.gb(i.avail)} GB free, #{i.pct}%)"
  def disk_banner(_, _), do: nil

  def now_ms, do: System.os_time(:millisecond)
  def now_iso, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  @doc false
  def unwrap({:dl, _, msg}), do: msg
  def unwrap(msg), do: msg

  @doc false
  defdelegate bounded_read(db, sql, params, dl, cap \\ 15_000), to: Bounded

  @doc false
  # UTC hours a backup runs in: `backups.hours` (list) wins, else the single `backups.hour`.
  def backup_hours(%{backups: b}) do
    case b.hours do
      [_ | _] = hs -> hs
      _ -> if is_integer(b.hour), do: [b.hour], else: []
    end
  end
end
