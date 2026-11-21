defmodule Polianka.EventStore do
  @moduledoc """
  The core event store (spec §6.2-6.3): one writer GenServer per database file.

  * Opens the file with `locking_mode=EXCLUSIVE` (before WAL), `journal_mode=WAL`,
    `synchronous=FULL`. Exclusive WAL keeps the wal-index in heap memory, so no `-shm`
    file exists on NFS, and no other connection (even read-only, even in this OS
    process) can open the file. Reads therefore go through this process too: the
    writer runs the indexed SELECT and returns raw rows; JSON decoding and upcasting
    run in the caller (`Polianka.EventStore.Reader`). See docs deviation note.
  * Lease row (host, os pid, boot id, heartbeat every 5 s, stale after 30 s) plus a
    `<db>.lease` mirror file so a refused opener can say who holds the store.
  * Group commit: every write request is queued; a `:flush` message is sent to self
    on the first queued request, so everything already in the mailbox is committed
    in one transaction; the batch is flushed early at 500 events.
  * Idempotent on event `"id"`: an existing id returns its seq.
  * SQLITE_FULL: the batch is rolled back and answered `{:error, :full}`, the store
    goes read-only (`{:error, :read_only}`), a banner is set; the heartbeat write
    probes every 5 s and clears it once a write succeeds. Never crashes.
  * Disk check every 60 s in a task (`df`): <5 % free warns, <1 % sets
    `spawns_allowed?/1` to false; events keep flowing.
  * Segments every 60 s (`Polianka.EventStore.Segments`), nightly logical online
    backup (`Polianka.EventStore.Backup`).
  """
  use GenServer
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.{Sql, Reader, Segments, Backup, Disk}

  @cap 500
  @default_timeout 5_000
  @heartbeat_ms 5_000
  @stale_ms 30_000

  # ---------------------------------------------------------------- API

  def child_spec(opts) do
    %{id: Keyword.get(opts, :name) || __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: 30_000}
  end

  @doc """
  Options: `path` (required), `name` (default `Polianka.EventStore`, `nil` for none),
  `lock_wait` ms (default 120 000), `stale_ms`, `heartbeat_ms`, `segment_ms` (60 000,
  `:off`), `disk_ms` (60 000, `:off`), `backup_hour` (UTC hour, default 3, `:off`),
  `segments_dir`, `backups_dir`, `blobs_dir` (default beside the db).
  """
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    gen_opts = [timeout: Keyword.get(opts, :lock_wait, 120_000) + 30_000] ++ if(name, do: [name: name], else: [])
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), gen_opts)
  end

  @doc "Append events (string-keyed maps without seq) to `topic`. Returns their seqs in order."
  def append(topic, events) when is_binary(topic), do: append(__MODULE__, topic, events, @default_timeout)
  def append(store, topic, events), do: append(store, topic, events, @default_timeout)

  def append(store, topic, events, timeout) when is_binary(topic) and is_list(events) do
    # Validate in the caller: one bad event must not fail a group commit shared with others.
    if Enum.all?(events, &(is_map(&1) and is_binary(&1["type"]))),
      do: call(store, {:append, topic, events}, timeout),
      else: {:error, :bad_event}
  end

  @doc """
  Raw append used by the importer and segment restore: events carry their own
  `"topic"`, optionally `"seq"` and `"rowid"` (kept when given), and `"v"`. `meta` is a
  list of `{k, v}` written in the same transaction (resume points).
  """
  def append_raw(store, events, meta \\ [], timeout \\ 60_000) do
    if Enum.all?(events, &(is_map(&1) and is_binary(&1["type"]) and is_binary(&1["topic"]))),
      do: call(store, {:raw, events, meta}, timeout),
      else: {:error, :bad_event}
  end

  defdelegate read(topic, after_seq, limit), to: Reader
  defdelegate read(store, topic, after_seq, limit), to: Reader
  defdelegate stream(fun), to: Reader
  defdelegate stream(topic, fun), to: Reader
  defdelegate stream(store, topic, fun), to: Reader
  defdelegate last_seq(topic), to: Reader
  defdelegate last_seq(store, topic), to: Reader
  defdelegate topics(), to: Reader
  defdelegate topics(store), to: Reader
  defdelegate checkpoint_get(topic), to: Reader
  defdelegate checkpoint_get(store, topic), to: Reader
  defdelegate entity_get(kind, id), to: Reader
  defdelegate entity_get(store, kind, id), to: Reader
  defdelegate entities(kind, topic), to: Reader
  defdelegate entities(store, kind, topic), to: Reader

  def checkpoint_put(topic, seq, term), do: checkpoint_put(__MODULE__, topic, seq, term)

  def checkpoint_put(store, topic, seq, term, timeout \\ @default_timeout) do
    bin = :erlang.term_to_binary(term) |> zstd()
    call(store, {:checkpoint, topic, seq, bin}, timeout)
  end

  def entity_put(kind, id, topic, map), do: entity_put(__MODULE__, kind, id, topic, map)

  def entity_put(store, kind, id, topic, map, timeout \\ @default_timeout),
    do: entity_put_many(store, [{kind, id, topic, map}], timeout)

  @doc "Batch of `{kind, id, topic, map}`; `map = nil` deletes."
  def entity_put_many(store, rows, timeout \\ @default_timeout) do
    rows = for {k, id, t, m} <- rows, do: {k, id, t, if(m, do: JSON.encode!(m))}
    call(store, {:entities, rows}, timeout)
  end

  @doc "Index row for a blob file (`Polianka.Blobs`)."
  def blob_index(store, row, timeout \\ @default_timeout), do: call(store, {:blob, row}, timeout)

  def meta_get(store, k, timeout \\ @default_timeout), do: call(store, {:meta_get, k}, timeout)
  def meta_put(store, k, v, timeout \\ @default_timeout) do
    case call(store, {:raw, [], [{k, v}]}, timeout) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  @doc "Store info: path, dirs, mode, disk, banner."
  def info(store \\ __MODULE__, timeout \\ @default_timeout), do: call(store, :info, timeout)

  @doc "Current banner for the hub UI (nil when healthy). Cheap: persistent_term."
  def banner(store \\ __MODULE__), do: :persistent_term.get({__MODULE__, store, :banner}, nil)

  @doc "False when free disk is below 1 % (stop new spawns and builds, §6.3)."
  def spawns_allowed?(store \\ __MODULE__), do: :persistent_term.get({__MODULE__, store, :disk}, :ok) != :low

  def export_segments(store \\ __MODULE__, timeout \\ 60_000), do: call(store, :segment_now, timeout)
  def backup_now(store \\ __MODULE__, timeout \\ 600_000), do: call(store, :backup_now, timeout)
  def check_disk(store \\ __MODULE__, timeout \\ 30_000), do: call(store, :disk_now, timeout)

  @doc false
  def call(store, msg, timeout) do
    GenServer.call(store, msg, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {reason, _} -> {:error, {:down, reason}}
  end

  def zstd(bin), do: :zstd.compress(bin) |> IO.iodata_to_binary()
  def unzstd(bin), do: :zstd.decompress(bin) |> IO.iodata_to_binary()

  # ---------------------------------------------------------------- init / lease

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Path.expand(Keyword.fetch!(opts, :path))
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    st = %{
      name: opts[:name] || self(),
      path: path,
      dir: dir,
      segments_dir: opts[:segments_dir] || Path.join(dir, "segments"),
      backups_dir: opts[:backups_dir] || Path.join(dir, "backups"),
      blobs_dir: opts[:blobs_dir] || Path.join(dir, "blobs"),
      stale_ms: opts[:stale_ms] || @stale_ms,
      heartbeat_ms: opts[:heartbeat_ms] || @heartbeat_ms,
      segment_ms: Keyword.get(opts, :segment_ms, 60_000),
      disk_ms: Keyword.get(opts, :disk_ms, 60_000),
      backup_hour: Keyword.get(opts, :backup_hour, 3),
      boot: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      host: host(),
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
      df: opts[:df] || (&Disk.free_pct/1),
      seg: %{last: 0, task: nil, waiters: []},
      backup: nil,
      backup_day: nil
    }

    deadline = now_ms() + Keyword.get(opts, :lock_wait, 120_000)

    case open_with_lease(st, deadline, nil) do
      {:ok, st} ->
        put_term(st, :banner, nil)
        put_term(st, :disk, :ok)
        {:ok, last} = Sql.one(st.db, "SELECT v FROM meta WHERE k = 'segment_last_rowid'")
        st = put_in(st.seg.last, String.to_integer(last || "0"))
        Process.send_after(self(), :heartbeat, st.heartbeat_ms)
        if is_integer(st.segment_ms), do: Process.send_after(self(), :segment, st.segment_ms)
        if is_integer(st.disk_ms), do: send(self(), :disk)
        if is_integer(st.backup_hour), do: Process.send_after(self(), :backup_tick, 60_000)
        {:ok, st}

      {:error, why} ->
        {:stop, why}
    end
  end

  defp open_with_lease(st, deadline, last_msg) do
    case try_open(st) do
      {:ok, st} ->
        {:ok, st}

      {:retry, msg, db} ->
        if db, do: Sqlite3.close(db)
        if msg != last_msg, do: Logger.warning("event store #{st.path}: #{msg}; retrying")

        if now_ms() >= deadline do
          Logger.error("event store #{st.path}: #{msg}; giving up")
          {:error, {:locked, msg}}
        else
          Process.sleep(min(1_000, max(deadline - now_ms(), 0)))
          open_with_lease(st, deadline, msg)
        end
    end
  end

  defp try_open(st) do
    {:ok, db} = Sqlite3.open(st.path)
    Sqlite3.set_busy_timeout(db, 0)

    with :ok <- Sqlite3.execute(db, "PRAGMA locking_mode=EXCLUSIVE"),
         {:ok, "wal"} <- Sql.one(db, "PRAGMA journal_mode=WAL"),
         :ok <- Sqlite3.execute(db, "PRAGMA synchronous=FULL"),
         :ok <- Sqlite3.execute(db, "BEGIN IMMEDIATE") do
      Enum.each(Sql.schema(), &Sql.exec!(db, &1))
      {:ok, lease} = Sql.all(db, "SELECT host, os_pid, boot, since, heartbeat_ms FROM lease")

      case lease do
        [[h, p, b, since, hb]] when b != st.boot ->
          ours = h == st.host and p == os_pid()

          if not ours and now_ms() - hb < st.stale_ms do
            Sqlite3.execute(db, "ROLLBACK")
            {:retry, "store leased by #{h} pid #{p} since #{since} (heartbeat #{div(now_ms() - hb, 1000)} s ago)", db}
          else
            take_lease(st, db)
          end

        _ ->
          take_lease(st, db)
      end
    else
      {:ok, other} -> {:retry, "journal_mode is #{inspect(other)}", db}
      {:error, e} -> {:retry, "store locked by #{lease_file_holder(st)} (#{e})", db}
    end
  end

  defp take_lease(st, db) do
    since = now_iso()
    Sql.exec!(db, "DELETE FROM lease")

    {:ok, s} = Sqlite3.prepare(db, "INSERT INTO lease VALUES (1, ?1, ?2, ?3, ?4, ?5)")
    :ok = Sql.run(db, s, [st.host, os_pid(), st.boot, since, now_ms()])
    Sqlite3.release(db, s)
    Sql.exec!(db, "COMMIT")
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
      ins: "INSERT INTO events (#{Enum.join(Sql.event_cols(), ", ")}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
      ent_put:
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES (?1, ?2, ?3, ?4, ?5) " <>
          "ON CONFLICT (kind, id) DO UPDATE SET topic = excluded.topic, data = excluded.data, updated_ms = excluded.updated_ms",
      ent_del: "DELETE FROM entities WHERE kind = ?1 AND id = ?2",
      ckpt: "INSERT OR REPLACE INTO checkpoints (topic, seq, term, updated_ms) VALUES (?1, ?2, ?3, ?4)",
      blob: "INSERT OR IGNORE INTO blobs (sha256, bytes, stored_bytes, mime, origin, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      meta: "INSERT OR REPLACE INTO meta (k, v) VALUES (?1, ?2)",
      hb: "UPDATE lease SET heartbeat_ms = ?1 WHERE boot = ?2"
    }

    %{st | stmts: Map.new(sqls, fn {k, q} -> {:ok, s} = Sqlite3.prepare(st.db, q); {k, s} end)}
  end

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({kind, _, _} = req, from, st) when kind in [:append, :raw],
    do: enqueue(req, from, length(elem(req, 2)), st)

  def handle_call({:entities, rows} = req, from, st), do: enqueue(req, from, length(rows), st)
  def handle_call({:checkpoint, _, _, _} = req, from, st), do: enqueue(req, from, 1, st)
  def handle_call({:blob, _} = req, from, st), do: enqueue(req, from, 1, st)

  def handle_call({:meta_get, k}, _from, st), do: {:reply, Sql.one(st.db, "SELECT v FROM meta WHERE k = ?1", [k]), st}

  def handle_call({:q, sql, params}, _from, st), do: {:reply, Sql.all(st.db, sql, params), st}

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

  defp enqueue(req, from, n, st) do
    if st.mode == :full and n > 0 and elem(req, 0) != :raw do
      {:reply, {:error, :read_only}, st}
    else
      st = %{st | queue: [{req, from} | st.queue], qn: st.qn + n}

      cond do
        st.qn >= @cap -> {:noreply, flush(st)}
        st.flush -> {:noreply, st}
        true -> send(self(), :flush); {:noreply, %{st | flush: true}}
      end
    end
  end

  # ---------------------------------------------------------------- group commit

  defp flush(%{queue: []} = st), do: st

  defp flush(st) do
    batch = Enum.reverse(st.queue)
    st = %{st | queue: [], qn: 0}
    t0 = System.monotonic_time(:microsecond)

    result =
      with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
        res =
          Enum.reduce_while(batch, {:ok, st.seqs, %{}, []}, fn {req, from}, {:ok, seqs, ids, replies} ->
            case apply_req(st, req, seqs, ids) do
              {:ok, reply, seqs, ids} -> {:cont, {:ok, seqs, ids, [{from, reply} | replies]}}
              {:error, _} = e -> {:halt, e}
            end
          end)

        with {:ok, seqs, _ids, replies} <- res, :ok <- Sqlite3.execute(st.db, "COMMIT") do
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

      {:error, why} ->
        full = Sql.full?(why)
        Logger.error("event store commit failed: #{inspect(why)}")
        Enum.each(batch, fn {_, from} -> GenServer.reply(from, {:error, if(full, do: :full, else: why)}) end)
        if full, do: go_full(st), else: st
    end
  end

  defp go_full(st) do
    Polianka.Metrics.event("store", :full, st.path)
    put_term(st, :banner, "Event store is full (SQLITE_FULL): read-only until space is freed")
    %{st | mode: :full, seqs: %{}}
  end

  defp apply_req(st, {:append, topic, events}, seqs, ids) do
    Enum.reduce_while(events, {:ok, [], seqs, ids}, fn ev, {:ok, acc, seqs, ids} ->
      case insert_event(st, Map.put(ev, "topic", topic), false, seqs, ids) do
        {:ok, seq, seqs, ids} -> {:cont, {:ok, [seq | acc], seqs, ids}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc, seqs, ids} -> {:ok, {:ok, Enum.reverse(acc)}, seqs, ids}
      e -> e
    end
  end

  defp apply_req(st, {:raw, events, meta}, seqs, ids) do
    res =
      Enum.reduce_while(events, {:ok, [], seqs, ids}, fn ev, {:ok, acc, seqs, ids} ->
        case insert_event(st, ev, true, seqs, ids) do
          {:ok, seq, seqs, ids} -> {:cont, {:ok, [seq | acc], seqs, ids}}
          e -> {:halt, e}
        end
      end)

    with {:ok, acc, seqs, ids} <- res,
         :ok <- each_ok(meta, fn {k, v} -> Sql.run(st.db, st.stmts.meta, [k, to_string(v)]) end) do
      {:ok, {:ok, Enum.reverse(acc)}, seqs, ids}
    end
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

  defp insert_event(st, ev, raw?, seqs, ids) do
    id = ev["id"] || "e_" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
    topic = ev["topic"]

    case Map.fetch(ids, id) do
      {:ok, seq} ->
        {:ok, seq, seqs, ids}

      :error ->
        case Sql.row(st.db, st.stmts.by_id, [id]) do
          {:ok, [seq]} ->
            {:ok, seq, seqs, Map.put(ids, id, seq)}

          {:ok, nil} ->
            {last, seqs} = last_seq(st, seqs, topic)
            seq = if raw? and is_integer(ev["seq"]) and ev["seq"] > last, do: ev["seq"], else: last + 1
            now = now_iso()

            params = [
              if(raw?, do: ev["rowid"]),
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
              payload_json(ev["payload"])
            ]

            with :ok <- Sql.run(st.db, st.stmts.ins, params),
                 do: {:ok, seq, Map.put(seqs, topic, seq), Map.put(ids, id, seq)}

          e ->
            e
        end
    end
  end

  defp payload_json(p) when is_binary(p), do: p
  defp payload_json(nil), do: "{}"
  defp payload_json(p), do: JSON.encode!(p)

  defp last_seq(st, seqs, topic) do
    case seqs do
      %{^topic => n} -> {n, seqs}
      _ -> {:ok, n} = Sql.one(st.db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [topic]); {n, Map.put(seqs, topic, n)}
    end
  end

  # ---------------------------------------------------------------- timers

  @impl true
  def handle_info(:flush, st), do: {:noreply, flush(%{st | flush: false})}

  def handle_info(:heartbeat, st) do
    Process.send_after(self(), :heartbeat, st.heartbeat_ms)
    st = flush(st)

    case Sql.run(st.db, st.stmts.hb, [now_ms(), st.boot]) do
      :ok when st.mode == :full ->
        Logger.warning("event store: writes resumed after SQLITE_FULL")
        put_term(st, :banner, disk_banner(st.disk, st.free_pct))
        {:noreply, %{st | mode: :ok}}

      :ok ->
        {:noreply, st}

      {:error, why} ->
        if Sql.full?(why) and st.mode != :full, do: {:noreply, go_full(st)}, else: {:noreply, st}
    end
  end

  def handle_info(:segment, st) do
    Process.send_after(self(), :segment, st.segment_ms)
    {:noreply, if(st.seg.task, do: st, else: Segments.start(st))}
  end

  def handle_info(:disk, st) do
    Process.send_after(self(), :disk, st.disk_ms)
    {:noreply, if(st.disk_task, do: st, else: Disk.start(st, nil))}
  end

  def handle_info(:backup_tick, st) do
    Process.send_after(self(), :backup_tick, 60_000)
    today = Date.utc_today()

    if st.backup == nil and st.backup_day != today and DateTime.utc_now().hour == st.backup_hour,
      do: {:noreply, Backup.start(%{st | backup_day: today}, nil)},
      else: {:noreply, st}
  end

  def handle_info({:backup_step, ref}, %{backup: %{ref: ref}} = st), do: {:noreply, Backup.step(st)}

  def handle_info({ref, msg}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    cond do
      st.seg.task && st.seg.task.ref == ref -> {:noreply, Segments.done(st, msg)}
      st.disk_task && st.disk_task.ref == ref -> {:noreply, Disk.done(st, msg)}
      true -> {:noreply, st}
    end
  end

  def handle_info({:DOWN, ref, :process, _, why}, st) do
    cond do
      st.seg.task && st.seg.task.ref == ref -> {:noreply, Segments.done(st, {:error, why})}
      st.disk_task && st.disk_task.ref == ref -> {:noreply, Disk.done(st, {:error, why})}
      true -> {:noreply, st}
    end
  end

  def handle_info({:EXIT, _, _}, st), do: {:noreply, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    if st.db do
      st = flush(st)
      Sql.run(st.db, st.stmts.hb, [0, st.boot])
      Sqlite3.close(st.db)
    end

    :ok
  end

  # ---------------------------------------------------------------- helpers used by submodules

  @doc false
  def put_term(st, key, val) do
    k = {__MODULE__, st.name, key}
    if :persistent_term.get(k, :__none) != val, do: :persistent_term.put(k, val)
  end

  @doc false
  def disk_banner(:low, pct), do: "Disk almost full (#{pct}% free): new spawns and builds are stopped"
  def disk_banner(:warn, pct), do: "Disk low (#{pct}% free)"
  def disk_banner(_, _), do: nil

  def now_ms, do: System.os_time(:millisecond)
  def now_iso, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  defp os_pid, do: System.pid()

  defp host do
    {:ok, h} = :inet.gethostname()
    to_string(h)
  end
end
