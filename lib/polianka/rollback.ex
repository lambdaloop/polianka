defmodule Polianka.Rollback do
  @moduledoc """
  Rollback stream (spec §11): during the soak the core also keeps a hub.db-compatible
  `events` table, so the TS hub can take over again (`bin/cutover --back`: the Python
  hub runs its migrations on this file and rebuilds its projections from events).

  * One writer process, its own SQLite file (normal WAL locking, the Python hub opens it
    later). Nothing on the turn path waits for it.
  * Catch-up: copies raw core rows by rowid in pages of #{500}, remembering the last
    copied core rowid in `rollback_meta`; a restart resumes there. Rows are only ever
    copied by core rowid, so the copy keeps commit order and stored values: an
    announcement on `EventStore.events_channel/0` just triggers a catch-up, and a 10 s tick
    catches anything announced while unsubscribed. Inserts are idempotent by event id.
  * Columns and CHECKs match the hub's `events` table; an origin the hub does not know
    is written as "hub".
  """
  use GenServer
  require Logger
  alias Polianka.EventStore

  @vsn 2
  @page 500
  @cols ~w(id topic seq node gen ts received_at type class takeaway origin payload)

  @enforce_keys [:conn, :path, :store]
  defstruct [:conn, :path, :store, catching_up: true, last_rowid: 0, written: 0, queued: false]

  @type t :: %__MODULE__{
          conn: term(),
          path: Path.t(),
          store: GenServer.server(),
          catching_up: boolean(),
          last_rowid: non_neg_integer(),
          written: non_neg_integer(),
          queued: boolean()
        }

  @tick_ms 10_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "`%{path, last_rowid, written, catching_up}`"
  def info(server \\ __MODULE__), do: GenServer.call(server, :info, 5_000)

  @doc "Run one catch-up pass now and wait for it (tests)."
  def sync(server \\ __MODULE__, timeout \\ 60_000), do: GenServer.call(server, :sync, timeout)

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    File.mkdir_p!(Path.dirname(path))
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    for sql <- [
          "PRAGMA journal_mode=WAL",
          "PRAGMA synchronous=NORMAL",
          "PRAGMA busy_timeout=5000",
          """
          CREATE TABLE IF NOT EXISTS events (
            rowid INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, topic TEXT, seq INTEGER, node TEXT,
            gen TEXT, ts TEXT NOT NULL, received_at TEXT NOT NULL, type TEXT NOT NULL,
            class TEXT NOT NULL CHECK (class IN ('behavior','infra','control')), takeaway TEXT,
            origin TEXT NOT NULL DEFAULT 'ext' CHECK (origin IN ('ext','hub','snapshot')),
            payload TEXT NOT NULL CHECK (json_valid(payload)))
          """,
          "CREATE TABLE IF NOT EXISTS rollback_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(conn, sql)

    st = %__MODULE__{conn: conn, path: path, store: Keyword.get(opts, :store, EventStore), last_rowid: meta(conn)}
    if st.store == EventStore, do: subscribe()
    Process.send_after(self(), :tick, @tick_ms)
    # the bulk catch-up waits for topic warm-up (shared store writer); until then
    # announcements and ticks only mark it queued
    Polianka.Topic.Warmer.after_warmup(:warm)
    {:ok, %{st | queued: true}}
  end

  @impl true
  def handle_call(:info, _from, st),
    do: {:reply, %{path: st.path, last_rowid: st.last_rowid, written: st.written, catching_up: st.catching_up}, st}

  def handle_call(:sync, _from, st) do
    st = catch_up(st)
    {:reply, :ok, st}
  end

  @impl true
  def handle_info(:catch_up, st) do
    st = catch_up(%{st | queued: false})
    {:noreply, st}
  end

  # an announcement only says "there is more": copy by rowid (commit order, stored values)
  def handle_info({:appended, _topic, _evs}, st), do: {:noreply, queue(st)}

  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, queue(st)}
  end

  def handle_info(:resubscribe, st) do
    subscribe()
    {:noreply, queue(st)}
  end

  def handle_info(:warm, st), do: {:noreply, %{st | queued: false} |> queue()}

  def handle_info({Polianka.Topic.Warmer, :wait, msg, every, max, t0}, st) do
    Polianka.Topic.Warmer.after_warmup(msg, every, max, t0)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, %__MODULE__{} = st, _extra), do: {:ok, struct(__MODULE__, Map.from_struct(st))}
  def code_change(_old, st, _extra) when is_map(st), do: {:ok, struct(__MODULE__, Map.drop(st, [:__struct__]))}

  defp subscribe do
    if Polianka.PubSubSafe.subscribe(EventStore.events_channel()) != :ok,
      do: Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())
  end

  defp queue(%{queued: true} = st), do: st

  defp queue(st) do
    send(self(), :catch_up)
    %{st | queued: true}
  end

  @impl true
  def terminate(_why, st) do
    Exqlite.Sqlite3.close(st.conn)
    :ok
  end

  # one page per message, so live appends interleave with a long catch-up
  defp catch_up(st) do
    sql = "SELECT rowid, #{Enum.join(@cols, ", ")} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT #{@page}"

    case EventStore.Reader.q(st.store, sql, [st.last_rowid], 30_000) do
      {:ok, []} ->
        %{st | catching_up: false}

      {:ok, rows} ->
        last = rows |> List.last() |> hd()
        st = write(st, Enum.map(rows, &tl/1), last)
        queue(%{st | catching_up: true})

      other ->
        Logger.warning("rollback catch-up read failed: #{inspect(other)}; retry in 5 s")
        Process.send_after(self(), :catch_up, 5_000)
        st
    end
  catch
    :exit, why ->
      Logger.warning("rollback catch-up read failed: #{inspect(why)}; retry in 5 s")
      Process.send_after(self(), :catch_up, 5_000)
      st
  end

  defp write(st, rows, last_rowid) do
    c = st.conn
    :ok = Exqlite.Sqlite3.execute(c, "BEGIN IMMEDIATE")
    {:ok, ins} = Exqlite.Sqlite3.prepare(c, "INSERT OR IGNORE INTO events (#{Enum.join(@cols, ", ")}) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)")

    n =
      Enum.count(rows, fn row ->
        :ok = Exqlite.Sqlite3.bind(ins, fix(row))
        :done = Exqlite.Sqlite3.step(c, ins)
        Exqlite.Sqlite3.reset(ins)
        true
      end)

    Exqlite.Sqlite3.release(c, ins)

    if last_rowid do
      {:ok, m} = Exqlite.Sqlite3.prepare(c, "INSERT OR REPLACE INTO rollback_meta (k, v) VALUES ('core_rowid', ?1)")
      :ok = Exqlite.Sqlite3.bind(m, [Integer.to_string(last_rowid)])
      :done = Exqlite.Sqlite3.step(c, m)
      Exqlite.Sqlite3.release(c, m)
    end

    :ok = Exqlite.Sqlite3.execute(c, "COMMIT")
    %{st | written: st.written + n, last_rowid: last_rowid || st.last_rowid}
  rescue
    e ->
      Exqlite.Sqlite3.execute(st.conn, "ROLLBACK")
      Logger.warning("rollback write failed: #{Exception.message(e)}")
      # the rows are in the core store; the next catch-up from last_rowid copies them
      Process.send_after(self(), :catch_up, 5_000)
      st
  end

  # [id topic seq node gen ts received_at type class takeaway origin payload]
  defp fix([id, topic, seq, node, gen, ts, rec, type, class, take, origin, payload]) do
    class = if class in ~w(behavior infra control), do: class, else: "infra"
    origin = if origin in ~w(ext hub snapshot), do: origin, else: "hub"
    [id, topic, seq, node, gen, ts, rec || ts, type, class, take, origin, payload || "{}"]
  end

  defp meta(conn) do
    {:ok, s} = Exqlite.Sqlite3.prepare(conn, "SELECT v FROM rollback_meta WHERE k = 'core_rowid'")

    r =
      case Exqlite.Sqlite3.step(conn, s) do
        {:row, [v]} -> String.to_integer(v)
        _ -> 0
      end

    Exqlite.Sqlite3.release(conn, s)
    r
  end
end
