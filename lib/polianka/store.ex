defmodule Polianka.Store do
  @moduledoc """
  Spike event store: one writer process per database (§6.3). WAL with
  locking_mode=EXCLUSIVE (set before WAL) and synchronous=FULL; group commit
  every #{20} ms. Sessions never wait on it: they cast events with a
  per-session seq and keep them in an outbox until the store acks the seq.
  Inserts are idempotent on (sid, inc, seq): `inc` is the session process
  incarnation, so a restarted session never collides with its earlier rows,
  and a resend after a hang is safe. Acks list the exact seqs stored (never a
  cumulative "everything up to n"), so a seq lost in a store crash stays in
  the sender's outbox.
  SQLITE_FULL keeps the batch, raises a banner and retries every second.
  """
  use GenServer
  require Logger
  alias Exqlite.Sqlite3

  @commit_ms 20
  @retry_ms 1_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def append(sid, inc, seq, body, from \\ self()), do: GenServer.cast(__MODULE__, {:append, from, sid, inc, seq, body})
  def count(sid), do: GenServer.call(__MODULE__, {:count, sid}, 10_000)
  def banner, do: :persistent_term.get({__MODULE__, :banner}, nil)
  def set_max_pages(n), do: GenServer.call(__MODULE__, {:max_pages, n}, 10_000)

  @impl true
  def init(opts) do
    path = opts[:path] || Path.expand("var/data/spike-events.db")
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)
    for p <- ["PRAGMA locking_mode=EXCLUSIVE", "PRAGMA journal_mode=WAL", "PRAGMA synchronous=FULL",
              "CREATE TABLE IF NOT EXISTS events (sid TEXT NOT NULL, inc TEXT NOT NULL, seq INTEGER NOT NULL, v INTEGER NOT NULL DEFAULT 1, body TEXT NOT NULL, PRIMARY KEY (sid, inc, seq))"],
        do: :ok = Sqlite3.execute(db, p)
    {:ok, ins} = Sqlite3.prepare(db, "INSERT OR IGNORE INTO events (sid, inc, seq, body) VALUES (?1, ?2, ?3, ?4)")
    :persistent_term.put({__MODULE__, :banner}, nil)
    {:ok, %{db: db, ins: ins, batch: [], timer: nil}}
  end

  @impl true
  def handle_cast({:append, from, sid, inc, seq, body}, st) do
    st = %{st | batch: [{from, sid, inc, seq, body} | st.batch]}
    {:noreply, if(st.timer, do: st, else: %{st | timer: Process.send_after(self(), :commit, @commit_ms)})}
  end

  @impl true
  def handle_call({:count, sid}, _from, st) do
    {:ok, q} = Sqlite3.prepare(st.db, "SELECT count(*) FROM events WHERE sid = ?1")
    :ok = Sqlite3.bind(q, [sid])
    {:row, [n]} = Sqlite3.step(st.db, q)
    Sqlite3.release(st.db, q)
    {:reply, n, st}
  end

  def handle_call({:max_pages, n}, _from, st) do
    {:ok, q} = Sqlite3.prepare(st.db, "PRAGMA max_page_count = #{n}")
    res = Sqlite3.step(st.db, q)
    Sqlite3.release(st.db, q)
    {:reply, res, st}
  end

  @impl true
  def handle_info(:commit, %{batch: []} = st), do: {:noreply, %{st | timer: nil}}

  def handle_info(:commit, st) do
    batch = Enum.reverse(st.batch)
    case write(st, batch) do
      :ok ->
        if banner(), do: (Logger.warning("store: writes resumed"); :persistent_term.put({__MODULE__, :banner}, nil))
        acks = Enum.group_by(batch, fn {from, sid, inc, _, _} -> {from, sid, inc} end, fn {_, _, _, seq, _} -> seq end)
        for {{from, sid, inc}, seqs} <- acks, do: send(from, {:stored, sid, inc, seqs})
        {:noreply, %{st | batch: [], timer: nil}}

      {:error, why} ->
        unless banner(), do: Logger.error("store: write failed (#{inspect(why)}); buffering")
        :persistent_term.put({__MODULE__, :banner}, {:store_write_failed, why})
        Polianka.Metrics.event("store", :write_failed, why)
        {:noreply, %{st | timer: Process.send_after(self(), :commit, @retry_ms)}}
    end
  end

  defp write(st, batch) do
    with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
      write_rows(st, batch)
    end
  end

  defp write_rows(st, batch) do
    res = Enum.reduce_while(batch, :ok, fn {_, sid, inc, seq, body}, :ok ->
      :ok = Sqlite3.bind(st.ins, [sid, inc, seq, body])
      case Sqlite3.step(st.db, st.ins) do
        :done -> Sqlite3.reset(st.ins); {:cont, :ok}
        {:error, why} -> Sqlite3.reset(st.ins); {:halt, {:error, why}}
      end
    end)
    case res do
      :ok ->
        case Sqlite3.execute(st.db, "COMMIT") do
          :ok -> :ok
          err -> Sqlite3.execute(st.db, "ROLLBACK"); err
        end
      err -> Sqlite3.execute(st.db, "ROLLBACK"); err
    end
  end
end
