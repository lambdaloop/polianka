defmodule Polianka.Search do
  @moduledoc """
  Full-text search (spec §6.2, port of the hub's `search` module and `/api/search`).

  Owns `search.db` in the data dir: a rebuildable SQLite file (delete it and it is
  rebuilt from the event store) with `docs` plus two external-content FTS5 indexes,
  `fts` (porter unicode61, prefixes) and `tri` (trigram over titles and doc ids only, schema 2; v1 indexed bodies too).

    * Live: subscribes to `EventStore.events_channel/0` (`{:appended, topic, events}`)
      and indexes each event as it is committed (upserts by doc id, so re-announced
      appends are harmless).
    * Backfill: on first start (meta `backfill_done` unset) a Task pages the store's
      events by rowid with `EventStore.Reader` and hands each page to the server; the
      cursor is persisted per page, so a crash resumes where it stopped. The same rowid
      catch-up runs after every (re)subscribe and every minute, so commits that were
      never announced to this process (restart, PubSub crash) still get indexed.
    * Transcripts are entities (kind `transcript_entry`), not events: a Task tails them
      by entity rowid on start and every `:transcript_ms`.

  Every public call is bounded by a timeout and returns `{:error, :timeout}` or
  `{:error, :unavailable}` instead of exiting the caller.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:db, :path, :store, :backfill, :transcript_ms, :want_sub, :want_backfill]
    defstruct [
      :db,
      :path,
      :store,
      :backfill,
      :transcript_ms,
      :want_sub,
      :want_backfill,
      task: nil,
      ttask: nil,
      subscribed: false
    ]
  end

  require Logger

  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Search.{Indexer, Query}

  @schema_version 2
  @timeout 5_000
  @page 500
  # transcript entries carry their text (~1.5 KiB average): smaller pages
  @tpage 200
  @inactive ~w(superseded reverted rejected expired)
  @kind_weight %{
    "ledger" => 1.6,
    "result" => 1.5,
    "msg_user" => 1.4,
    "ask" => 1.3,
    "post" => 1.2,
    "briefing" => 1.2,
    "proposal" => 1.2,
    "report" => 1.2,
    "grant" => 1.0,
    "msg_agent" => 1.0,
    "tool" => 0.8,
    "watch" => 0.6,
    "session" => 0.8
  }

  @kinds ~w(post result ask ledger report msg_user msg_agent tool briefing proposal watch grant session)
  def kinds, do: @kinds

  # ------------------------------------------------------------------ API

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}, shutdown: 5_000}

  @doc """
  Options: `:name` (default `#{inspect(__MODULE__)}`, nil for none), `:path` (default
  `<data_dir>/search.db`), `:store` (default `Polianka.EventStore`), `:subscribe`
  (default true), `:backfill` (default true), `:transcript_ms` (default 30_000, nil off).
  """
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Ranked hits for `q`: `{:ok, %{hits: [...], total: n, query: parsed}}`. Opts: `:kinds`
  (list), `:topic`, `:node`, `:author`, `:include_inactive`, `:limit` (max 100), `:offset`,
  `:server`, `:timeout`. A hit has doc_id, kind, topic, node, author, ts, title, status,
  snippet (matches wrapped in ⟦ ⟧), rank and link.
  """
  def search(q, opts \\ []) do
    call(opts[:server] || __MODULE__, {:search, q, opts}, opts[:timeout] || @timeout)
  end

  @doc "Index events now (what the PubSub handler does), mainly for tests and importers."
  def index_events(server \\ __MODULE__, events, timeout \\ @timeout), do: call(server, {:index, events}, timeout)

  @doc "Backfill progress and doc count."
  def status(server \\ __MODULE__, timeout \\ @timeout), do: call(server, :status, timeout)

  @doc "Wait until the backfill finished (true) or the timeout ran out (false)."
  def await_backfill(server \\ __MODULE__, timeout \\ 30_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn ->
      case status(server) do
        {:ok, %{backfill: :done}} ->
          true

        _ ->
          if System.monotonic_time(:millisecond) > deadline,
            do: false,
            else:
              (
                Process.sleep(20)
                nil
              )
      end
    end)
    |> Enum.find(&is_boolean/1)
  end

  @doc "Link for a hit, as the hub's `link_for` (ledger page needs a topic here)."
  def link_for(%{kind: "ledger", topic: t}) when is_binary(t) and t != "", do: "/t/#{t}/ledger"
  def link_for(%{node: n}) when is_binary(n) and n != "", do: "/n/#{n}"
  def link_for(%{topic: t}) when is_binary(t) and t != "", do: "/t/#{t}"
  def link_for(_), do: "/"

  defp call(server, msg, timeout) do
    GenServer.call(server, msg, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  # ------------------------------------------------------------------ server

  # rowid catch-up period after the first backfill (covers lost announcements)
  @catch_up_ms 60_000

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    path = opts[:path] || Path.join(Polianka.Config.get(:data_dir) || "var/data", "search.db")
    File.mkdir_p!(Path.dirname(path))
    db = open!(path)

    st = %State{
      db: db,
      path: path,
      store: Keyword.get(opts, :store, EventStore),
      backfill: if(meta(db, "backfill_done") == "1", do: :done, else: :pending),
      transcript_ms: Keyword.get(opts, :transcript_ms, 30_000),
      want_sub: Keyword.get(opts, :subscribe, true),
      want_backfill: Keyword.get(opts, :backfill, true)
    }

    send(self(), :subscribe)
    # bulk store reads wait for topic warm-up: they share the single store writer with
    # the topic replays a fresh boot (and every reconnecting root) is waiting on
    if st.want_backfill, do: Polianka.Topic.Warmer.after_warmup(:backfill)
    if st.transcript_ms, do: Polianka.Topic.Warmer.after_warmup(:transcripts)
    if st.want_backfill, do: Process.send_after(self(), :catch_up_tick, @catch_up_ms)
    {:ok, st}
  end

  defp open!(path) do
    case try_open(path) do
      {:ok, db} ->
        db

      {:error, why} ->
        Logger.warning("search.db unusable (#{inspect(why)}), rebuilding #{path}")
        for f <- [path, path <> "-wal", path <> "-shm"], do: File.rm(f)
        {:ok, db} = try_open(path)
        db
    end
  end

  defp try_open(path) do
    with {:ok, db} <- Sqlite3.open(path) do
      try do
        Sql.exec!(
          db,
          "PRAGMA locking_mode=EXCLUSIVE; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=2000"
        )

        case Sql.one(db, "PRAGMA user_version") do
          {:ok, @schema_version} -> :ok
          {:ok, 0} -> create!(db)
          {:ok, v} -> raise "schema version #{v}"
          {:error, e} -> raise to_string(e)
        end

        {:ok, _} = Sql.one(db, "SELECT count(*) FROM docs")
        {:ok, db}
      rescue
        e ->
          Sqlite3.close(db)
          {:error, Exception.message(e)}
      end
    end
  end

  defp create!(db) do
    Sql.exec!(db, """
    BEGIN;
    CREATE TABLE docs (rowid INTEGER PRIMARY KEY, doc_id TEXT UNIQUE NOT NULL, kind TEXT NOT NULL, topic TEXT,
      node TEXT, author TEXT NOT NULL, ts TEXT NOT NULL, title TEXT NOT NULL DEFAULT '', body TEXT NOT NULL, status TEXT);
    CREATE INDEX docs_topic ON docs(topic);
    CREATE VIRTUAL TABLE fts USING fts5(title, body, content='docs', content_rowid='rowid',
      tokenize = "porter unicode61 remove_diacritics 2 tokenchars '_-./'", prefix = '3');
    CREATE VIRTUAL TABLE tri USING fts5(title, doc_id, content='docs', content_rowid='rowid', tokenize = 'trigram case_sensitive 0');
    CREATE TRIGGER docs_ai AFTER INSERT ON docs BEGIN
      INSERT INTO fts(rowid, title, body) VALUES (new.rowid, new.title, new.body);
      INSERT INTO tri(rowid, title, doc_id) VALUES (new.rowid, new.title, new.doc_id);
    END;
    CREATE TRIGGER docs_ad AFTER DELETE ON docs BEGIN
      INSERT INTO fts(fts, rowid, title, body) VALUES ('delete', old.rowid, old.title, old.body);
      INSERT INTO tri(tri, rowid, title, doc_id) VALUES ('delete', old.rowid, old.title, old.doc_id);
    END;
    CREATE TRIGGER docs_au AFTER UPDATE OF title, body, doc_id ON docs BEGIN
      INSERT INTO fts(fts, rowid, title, body) VALUES ('delete', old.rowid, old.title, old.body);
      INSERT INTO tri(tri, rowid, title, doc_id) VALUES ('delete', old.rowid, old.title, old.doc_id);
      INSERT INTO fts(rowid, title, body) VALUES (new.rowid, new.title, new.body);
      INSERT INTO tri(rowid, title, doc_id) VALUES (new.rowid, new.title, new.doc_id);
    END;
    CREATE TABLE meta (k TEXT PRIMARY KEY, v TEXT);
    PRAGMA user_version = #{@schema_version};
    COMMIT;
    """)
  end

  defp meta(db, k) do
    case Sql.one(db, "SELECT v FROM meta WHERE k = ?1", [k]) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  defp meta_put(db, k, v),
    do:
      Sql.all(db, "INSERT INTO meta(k, v) VALUES (?1, ?2) ON CONFLICT(k) DO UPDATE SET v = excluded.v", [
        k,
        to_string(v)
      ])

  @impl true
  def handle_call({:search, q, opts}, _from, st), do: {:reply, {:ok, do_search(st.db, q, opts)}, st}

  def handle_call({:index, events}, _from, st),
    do: {:reply, apply_ops(st.db, Enum.flat_map(events, &Indexer.event/1)), st}

  # a page from the backfill / transcript task, with the cursor to persist in the same transaction
  def handle_call({:page, ops, cursor_key, cursor}, _from, st),
    do: {:reply, apply_ops(st.db, ops, [{cursor_key, cursor}]), st}

  def handle_call(:status, _from, st) do
    {:ok, n} = Sql.one(st.db, "SELECT count(*) FROM docs")
    {:reply, {:ok, %{backfill: st.backfill, docs: n, subscribed: st.subscribed, path: st.path}}, st}
  end

  @impl true
  def handle_info(:subscribe, st), do: on_subscribe(st)
  def handle_info({:appended, _topic, events}, st), do: on_appended(events, st)
  def handle_info(:backfill, st), do: on_backfill(st)
  def handle_info(:catch_up_tick, st), do: on_catch_up_tick(st)
  def handle_info(:transcripts, st), do: on_transcripts(st)
  def handle_info({ref, res}, %{task: %Task{ref: ref}} = st), do: on_backfill_result(res, st)
  def handle_info({ref, _res}, %{ttask: %Task{ref: ref}} = st), do: on_transcripts_done(st)
  def handle_info({:DOWN, ref, :process, _, why}, %{task: %Task{ref: ref}} = st), do: on_backfill_down(why, st)
  def handle_info({:DOWN, ref, :process, _, _}, %{ttask: %Task{ref: ref}} = st), do: on_transcripts_done(st)
  def handle_info({Polianka.Topic.Warmer, :wait, msg, every, max, t0}, st), do: on_warm_wait({msg, every, max, t0}, st)
  def handle_info(_, st), do: {:noreply, st}

  defp on_subscribe(%{want_sub: false} = st), do: {:noreply, st}

  defp on_subscribe(st) do
    case Polianka.PubSubSafe.subscribe(EventStore.events_channel()) do
      :ok ->
        # catch up by rowid from the persisted cursor: commits made while unsubscribed
        # (restart, PubSub crash) were never announced to us
        if st.want_backfill, do: send(self(), :backfill)
        {:noreply, %{st | subscribed: true}}

      _ ->
        Process.send_after(self(), :subscribe, Polianka.PubSubSafe.retry_ms())
        {:noreply, st}
    end
  end

  defp on_appended(events, st) do
    apply_ops(st.db, Enum.flat_map(events, &Indexer.event/1))
    {:noreply, st}
  end

  defp on_catch_up_tick(st) do
    Process.send_after(self(), :catch_up_tick, @catch_up_ms)
    if st.want_backfill, do: send(self(), :backfill)
    {:noreply, st}
  end

  defp on_backfill(%{task: t} = st) when t != nil, do: {:noreply, st}

  defp on_backfill(st) do
    me = self()
    store = st.store
    from = String.to_integer(meta(st.db, "backfill_rowid") || "0")
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> backfill(me, store, from) end)
    {:noreply, %{st | task: task, backfill: if(st.backfill == :done, do: :done, else: :running)}}
  end

  defp on_transcripts(%{ttask: t} = st) when t != nil, do: {:noreply, st}

  defp on_transcripts(st) do
    me = self()
    store = st.store
    from = String.to_integer(meta(st.db, "transcript_rowid") || "0")
    {:noreply, %{st | ttask: Task.Supervisor.async_nolink(Polianka.Tasks, fn -> transcripts(me, store, from) end)}}
  end

  defp on_backfill_result(res, %{task: %Task{ref: ref}} = st) do
    Process.demonitor(ref, [:flush])

    case res do
      :ok ->
        meta_put(st.db, "backfill_done", "1")
        {:noreply, %{st | task: nil, backfill: :done}}

      e ->
        Logger.warning("search backfill: #{inspect(e)}, retrying")
        Process.send_after(self(), :backfill, 5_000)
        {:noreply, backfill_pending(st)}
    end
  end

  defp on_backfill_down(why, st) do
    Logger.warning("search backfill crashed: #{inspect(why)}")
    Process.send_after(self(), :backfill, 5_000)
    {:noreply, backfill_pending(st)}
  end

  defp backfill_pending(st), do: %{st | task: nil, backfill: if(st.backfill == :done, do: :done, else: :pending)}

  defp on_transcripts_done(st) do
    if st.transcript_ms, do: Process.send_after(self(), :transcripts, st.transcript_ms)
    {:noreply, %{st | ttask: nil}}
  end

  defp on_warm_wait({msg, every, max, t0}, st) do
    Polianka.Topic.Warmer.after_warmup(msg, every, max, t0)
    {:noreply, st}
  end

  @impl true
  def terminate(_, st), do: Sqlite3.close(st.db)

  # ------------------------------------------------------------------ backfill (in a Task)

  @cols Enum.join(Sql.event_cols(), ", ")

  @doc false
  def backfill(server, store, after_rowid) do
    sql = "SELECT #{@cols} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2"

    case Reader.q(store, sql, [after_rowid, @page], 30_000) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        ops = Enum.flat_map(rows, fn r -> r |> safe_decode() |> Indexer.event() end)
        last = rows |> List.last() |> hd()

        with :ok <- GenServer.call(server, {:page, ops, "backfill_rowid", last}, 60_000) do
          if length(rows) < @page, do: :ok, else: backfill(server, store, last)
        end

      e ->
        e
    end
  end

  defp safe_decode(row) do
    Reader.decode(row)
  rescue
    _ -> %{}
  end

  @doc false
  def transcripts(server, store, after_rowid) do
    # `+kind`: walk the rowid range (primary key) from the cursor. With the (kind, topic)
    # index SQLite instead read every transcript entry (data included) into a temp
    # b-tree to sort by rowid on every page: 1-2 s holding the store writer at boot.
    sql =
      "SELECT rowid, topic, data FROM entities WHERE +kind = 'transcript_entry' AND rowid > ?1 ORDER BY rowid LIMIT ?2"

    case Reader.q(store, sql, [after_rowid, @tpage], 30_000) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        ops =
          Enum.flat_map(rows, fn [_, topic, d] ->
            case JSON.decode(d) do
              {:ok, m} when is_map(m) -> Indexer.transcript(Map.put_new(m, "topic", topic_of(topic, m)))
              _ -> []
            end
          end)

        last = rows |> List.last() |> hd()

        with :ok <- GenServer.call(server, {:page, ops, "transcript_rowid", last}, 60_000) do
          if length(rows) < @tpage, do: :ok, else: transcripts(server, store, last)
        end

      e ->
        e
    end
  end

  # the importer stores the node in the entity topic column; only a real topic id counts
  defp topic_of(topic, m), do: if(topic != m["node"], do: topic)

  # ------------------------------------------------------------------ writes

  defp apply_ops(db, ops), do: apply_ops(db, ops, [])

  defp apply_ops(_db, [], []), do: :ok

  defp apply_ops(db, ops, metas) do
    Sql.exec!(db, "BEGIN IMMEDIATE")

    try do
      Enum.each(ops, &safe_op(db, &1))
      Enum.each(metas, fn {k, v} -> meta_put(db, k, v) end)
      Sql.exec!(db, "COMMIT")
      :ok
    rescue
      e ->
        Sqlite3.execute(db, "ROLLBACK")
        Logger.warning("search index: #{Exception.message(e)}")
        {:error, Exception.message(e)}
    end
  end

  # one document that cannot be indexed (odd field type, SQLite error) is logged and skipped so the
  # page still commits and the cursor moves on instead of retrying the same page forever
  @doc false
  def safe_op(db, o) do
    op(db, o)
  rescue
    e -> Logger.warning("search index: skipped one document (#{Exception.message(e)})")
  end

  defp op(db, {:put, d}) do
    Sql.all(
      db,
      """
      INSERT INTO docs(doc_id, kind, topic, node, author, ts, title, body, status) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
      ON CONFLICT(doc_id) DO UPDATE SET title = excluded.title, body = excluded.body, ts = excluded.ts,
        topic = coalesce(excluded.topic, docs.topic), node = coalesce(excluded.node, docs.node),
        status = coalesce(docs.status, excluded.status)
      """,
      [d.id, d.kind, str(d.topic), str(d.node), d.author, to_string(d.ts), d.title, d.body, d.status]
    )
    |> ok!()
  end

  defp op(db, {:status, id, status}) when is_binary(status),
    do: Sql.all(db, "UPDATE docs SET status = ?1 WHERE doc_id = ?2", [status, id]) |> ok!()

  defp op(db, {:append, id, text, status}),
    do:
      Sql.all(db, "UPDATE docs SET body = body || ?1, status = ?2 WHERE doc_id = ?3", [Indexer.norm(text), status, id])
      |> ok!()

  defp op(_, _), do: :ok

  defp ok!({:ok, _}), do: :ok
  defp ok!({:error, e}), do: raise(to_string(e))

  defp str(nil), do: nil
  defp str(""), do: nil
  defp str(v), do: to_string(v)

  # ------------------------------------------------------------------ query

  defp do_search(db, q, opts) do
    p = Query.parse(q)
    limit = opts[:limit] |> int(20) |> min(100) |> max(1)
    offset = opts[:offset] |> int(0) |> max(0)

    if p.terms == [] do
      %{hits: [], total: 0, query: p}
    else
      {where, args} = where_clauses(p, opts)
      w = if where == [], do: "", else: " AND " <> Enum.join(Enum.reverse(where), " AND ")
      hits = run(db, "fts", "bm25(fts, 5.0, 1.0)", Query.fts_expr(p.terms, p.neg), w, args, %{})
      hits = trigram_hits(db, p, {w, args}, hits, limit + offset)
      out = rank_hits(hits)
      %{hits: Enum.slice(out, offset, limit), total: length(out), query: p}
    end
  end

  # Filter clauses (reversed) and their bound args for a parsed query.
  defp where_clauses(p, opts) do
    kinds = List.wrap(opts[:kinds]) ++ p.kinds
    author = opts[:author] || p.author

    {where, args} =
      [
        {opts[:topic], "d.topic = ?"},
        {opts[:node], "d.node = ?"},
        {author, "d.author = ?"},
        {p.after, "d.ts >= ?"},
        {p.before, "d.ts < ?"},
        {p.status, "d.status = ?"},
        {p.in, "(d.topic = ? OR d.node = ?)"}
      ]
      |> Enum.reduce({[], []}, fn
        {v, _}, acc when v in [nil, ""] -> acc
        {v, "(d.topic = ? OR d.node = ?)" = c}, {w, a} -> {[c | w], a ++ [v, v]}
        {v, c}, {w, a} -> {[c | w], a ++ [v]}
      end)

    {where, args} =
      if kinds != [],
        do: {["d.kind IN (#{Enum.map_join(kinds, ",", fn _ -> "?" end)})" | where], args ++ kinds},
        else: {where, args}

    where =
      if p.status in [nil, ""] and not truthy?(opts[:include_inactive]),
        do: ["coalesce(d.status, '') NOT IN (#{Enum.map_join(@inactive, ",", &"'#{&1}'")})" | where],
        else: where

    {where, args}
  end

  defp trigram_hits(db, p, {w, args}, hits, want) do
    with true <- map_size(hits) < want or Query.idish?(p.terms),
         tri when tri != [] <- Query.tri_terms(p.terms) do
      run(db, "tri", "bm25(tri)", Query.fts_expr(tri, p.neg, false), w, args, hits)
    else
      _ -> hits
    end
  end

  defp rank_hits(hits) do
    now = System.os_time(:second)

    hits
    |> Map.values()
    |> Enum.map(fn h ->
      age = max(0.0, (now - ts_sec(h.ts, now)) / 86_400)
      rank = -h.score * Map.get(@kind_weight, h.kind, 1.0) * (1 + 0.5 * :math.exp(-age / 30))
      h |> Map.delete(:score) |> Map.put(:rank, rank) |> then(&Map.put(&1, :link, link_for(&1)))
    end)
    |> Enum.sort_by(& &1.rank, :desc)
  end

  defp run(db, table, score, expr, w, args, acc) do
    sql = """
    SELECT d.rowid, d.doc_id, d.kind, d.topic, d.node, d.author, d.ts, d.title, d.status, #{score} AS score,
      snippet(#{table}, 1, '⟦', '⟧', '…', 16)
    FROM #{table} JOIN docs d ON d.rowid = #{table}.rowid WHERE #{table} MATCH ?#{w} ORDER BY score LIMIT 500
    """

    case Sql.all(db, sql, [expr | args]) do
      {:ok, rows} ->
        Enum.reduce(rows, acc, fn [rid, id, k, t, n, a, ts, ti, s, sc, sn], acc ->
          Map.put_new(acc, rid, %{
            doc_id: id,
            kind: k,
            topic: t,
            node: n,
            author: a,
            ts: ts,
            title: ti,
            status: s,
            score: sc,
            snippet: sn
          })
        end)

      _ ->
        acc
    end
  end

  defp ts_sec(ts, default) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt)
      _ -> default
    end
  end

  defp ts_sec(ts, _) when is_integer(ts), do: if(ts > 10_000_000_000, do: div(ts, 1000), else: ts)
  defp ts_sec(_, d), do: d

  defp int(nil, d), do: d
  defp int(v, _) when is_integer(v), do: v

  defp int(v, d) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      _ -> d
    end
  end

  defp int(_, d), do: d

  defp truthy?(v), do: v in [true, "1", 1, "true"]
end
