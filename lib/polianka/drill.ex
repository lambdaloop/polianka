defmodule Polianka.Drill do
  @moduledoc """
  Restore drill (spec 22): proves the backups can bring the store back. `run/1` works on a scratch dir
  and never touches the live files:

    1. take the newest copy that decompresses (a bad one is reported and skipped),
    2. `PRAGMA quick_check`, count its events,
    3. replay the segment rows after the copy's max rowid into the scratch db,
    4. parity on up to 3 topics (the busiest in the copy) and over the whole store: event count and last seq
       (whole store: also the sum of rowids and seqs) up to the restored max rowid equal the live store's
       (`live` is `fn sql, params -> {:ok, rows} | {:error, e} end`). Types in `Protocol.Supersedes` are left
       out of both sides: storage compaction deletes old rows of those from the live store, an older copy still
       has them. The restored copy must hold at least as many of them as live,
    5. every blob the restored `blobs` table names exists in the mirror (`<mirror>/<ab>/<rest>`).

  The result is a map with `ok`, the figures and `problems`. The server runs it weekly and records
  it with `Polianka.BackupStatus.drill/2`.
  """
  alias Polianka.Persist.Raw

  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:o]
    defstruct [:o, task: nil]
  end

  alias Exqlite.Sqlite3
  alias Polianka.EventStore.{Backup, Segments, Sql}
  alias Polianka.Protocol.Supersedes
  require Logger

  @week 7 * 86_400_000

  @doc """
  Options: `backups_dir`, `segments_dir`, `mirror_dir` (nil skips blobs), `scratch` (made, removed after),
  `live` (nil skips parity).
  """
  def run(o) do
    scratch = o[:scratch] || Path.join(System.tmp_dir!(), "drill-#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    t0 = System.monotonic_time(:millisecond)

    res =
      try do
        do_run(o, scratch)
      rescue
        e -> %{ok: false, problems: ["drill crashed: " <> Exception.message(e)]}
      after
        File.rm_rf(scratch)
      end

    res
    |> Map.put(:at_ms, System.system_time(:millisecond))
    |> Map.put(:took_ms, System.monotonic_time(:millisecond) - t0)
  end

  defp do_run(o, scratch) do
    db_file = Path.join(scratch, "restore.db")

    case pick(o.backups_dir, db_file, []) do
      {:error, bad} ->
        %{ok: false, copy: nil, problems: ["no usable copy" | bad]}

      {:ok, copy, skipped} ->
        {:ok, db} = Sqlite3.open(db_file)

        try do
          verify(db, o, copy, skipped)
        after
          Sqlite3.close(db)
        end
    end
  end

  # the restored copy: integrity, segment replay, live parity and the blob mirror
  defp verify(db, o, copy, skipped) do
    problems = Enum.map(skipped, &"skipped bad copy #{&1}")
    {:ok, qc} = Sql.one(db, "PRAGMA quick_check")
    {:ok, n} = Sql.one(db, "SELECT count(*) FROM events")
    {:ok, max} = Sql.one(db, "SELECT coalesce(max(rowid), 0) FROM events")
    {replayed, problems} = replay(db, o[:segments_dir], max, problems)
    {:ok, top} = Sql.one(db, "SELECT coalesce(max(rowid), 0) FROM events")
    {parity, problems} = parity(db, o[:live], top, problems)
    {missing, checked} = blobs(db, o[:mirror_dir])
    problems = if qc == "ok", do: problems, else: ["quick_check: #{qc}" | problems]

    problems =
      if missing == [], do: problems, else: ["#{length(missing)} blobs missing from the mirror" | problems]

    %{
      ok: problems == [],
      copy: copy,
      events: n,
      max_rowid: max,
      replayed: replayed,
      restored_rowid: top,
      parity: parity,
      blobs_checked: checked,
      blobs_missing: Enum.take(missing, 20),
      problems: problems
    }
  end

  defp pick(dir, dest, bad) do
    case Backup.copies(dir) |> Enum.find(&(&1.file not in bad)) do
      nil ->
        {:error, Enum.map(bad, &"unreadable #{&1}")}

      c ->
        path = Path.join(dir, c.file)

        ok =
          if c.zst, do: Backup.extract(path, dest), else: Raw.copy(:eventlog, path, dest)

        case ok do
          :ok ->
            {:ok, c.file, bad}

          _ ->
            File.rm(dest)
            pick(dir, dest, [c.file | bad])
        end
    end
  end

  defp replay(_db, nil, _max, p), do: {0, p}

  defp replay(db, dir, max, p) do
    if File.dir?(dir), do: replay_dir(db, dir, max, p), else: {0, ["no segments dir" | p]}
  end

  defp replay_dir(db, dir, max, p) do
    cols = Sql.event_cols()

    sql =
      "INSERT OR IGNORE INTO events(#{Enum.join(cols, ",")}) VALUES (#{Enum.map_join(1..length(cols), ",", &"?#{&1}")})"

    segs = Segments.infos(dir) |> Enum.filter(&(&1.last > max))
    gap? = segs != [] and hd(segs).first > max + 1

    n =
      Enum.reduce(segs, 0, fn i, acc ->
        rows = Segments.read_file(Path.join(dir, i.path)) |> Enum.filter(&(&1["rowid"] > max))
        Sql.exec!(db, "BEGIN")
        Enum.each(rows, fn r -> {:ok, _} = Sql.all(db, sql, Enum.map(cols, &r[&1])) end)
        Sql.exec!(db, "COMMIT")
        acc + length(rows)
      end)

    {n, if(gap?, do: ["segments leave a gap after rowid #{max}" | p], else: p)}
  end

  defp parity(_db, nil, _top, p), do: {[], p}

  defp parity(db, live, top, p) do
    {:ok, rows} = Sql.all(db, "SELECT topic FROM events GROUP BY topic ORDER BY count(*) DESC LIMIT 3")
    keep = "type NOT IN (#{Enum.map_join(Supersedes.types(), ",", &"'#{&1}'")})"
    q = "SELECT count(*), coalesce(max(seq), 0) FROM events WHERE topic = ?1 AND rowid <= ?2 AND #{keep}"

    {per_topic, p} =
      Enum.map_reduce(rows, p, fn [t], p ->
        {:ok, [[c, s]] = mine} = Sql.all(db, q, [t, top])

        case live.(q, [t, top]) do
          {:ok, ^mine} ->
            {%{topic: t, events: c, last_seq: s, match: true}, p}

          other ->
            {%{topic: t, events: c, last_seq: s, match: false},
             ["parity differs on #{t}: restored #{c}/#{s}, live #{inspect(other)}" | p]}
        end
      end)

    {all, p} = digest(db, live, keep, top, p)
    {per_topic ++ all, p}
  end

  defp digest(db, live, keep, top, p) do
    q = "SELECT count(*), coalesce(sum(rowid), 0), coalesce(sum(seq), 0) FROM events WHERE rowid <= ?1 AND #{keep}"
    sup = "SELECT count(*) FROM events WHERE rowid <= ?1 AND NOT (#{keep})"
    {:ok, [[c, r, s]] = mine} = Sql.all(db, q, [top])
    {:ok, [[sc]]} = Sql.all(db, sup, [top])

    {match, p} =
      case live.(q, [top]) do
        {:ok, ^mine} -> {true, p}
        other -> {false, ["digest differs: restored #{c}/#{r}/#{s}, live #{inspect(other)}" | p]}
      end

    {sup_ok, p} =
      case live.(sup, [top]) do
        {:ok, [[n]]} when n <= sc -> {true, p}
        other -> {false, ["live holds more superseded rows than the restore (#{sc}): #{inspect(other)}" | p]}
      end

    {[%{topic: "*", events: c, rowid_sum: r, seq_sum: s, superseded: sc, match: match and sup_ok}], p}
  end

  defp blobs(_db, nil), do: {[], 0}

  defp blobs(db, mirror) do
    {:ok, rows} = Sql.all(db, "SELECT sha256 FROM blobs")
    shas = Enum.map(rows, &hd/1)
    missing = Enum.reject(shas, fn <<a::binary-2, rest::binary>> -> File.exists?(Path.join([mirror, a, rest])) end)
    {missing, length(shas)}
  end

  @doc "Health warnings from a `BackupStatus.report`: the last drill failed, or none ran for 10 days."
  def warnings(%{drill: %{ok: false} = d}),
    do: [%{topic: nil, warning: "Last restore drill failed: #{Enum.join(d.problems, "; ")}"}]

  def warnings(%{drill: %{age_days: a}}) when a > 10, do: [%{topic: nil, warning: "No restore drill for #{a} days."}]
  def warnings(_), do: []

  # --- weekly server ---
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    Process.send_after(self(), :tick, Keyword.get(opts, :first_ms, 600_000))
    {:ok, %State{o: opts}}
  end

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, 3_600_000)

    last = Polianka.BackupStatus.last_drill(st.o[:store] || Polianka.EventStore)
    due? = st.task == nil and (last == nil or System.system_time(:millisecond) - last["at_ms"] >= @week)
    {:noreply, if(due?, do: start(st), else: st)}
  end

  def handle_info({ref, res}, %{task: {_, ref}} = st) do
    Process.demonitor(ref, [:flush])
    store = st.o[:store] || Polianka.EventStore
    Polianka.BackupStatus.drill(store, res)
    if res.ok, do: Logger.info("restore drill ok"), else: Logger.warning("restore drill: #{inspect(res.problems)}")
    {:noreply, %{st | task: nil}}
  end

  def handle_info({:DOWN, _, _, _, _}, st), do: {:noreply, %{st | task: nil}}
  def handle_info(_, st), do: {:noreply, st}

  defp start(st) do
    cfg = Polianka.Config
    store = st.o[:store] || Polianka.EventStore
    var = st.o[:var] || Path.expand("var")
    backups = cfg.get(:backup_dir)

    opts = %{
      backups_dir: backups,
      segments_dir: cfg.get(:segments_dir),
      mirror_dir: cfg.get(:blob_mirror_dir),
      scratch: Polianka.Janitor.tmp_path(var, "drill") |> Path.join("run-#{System.unique_integer([:positive])}"),
      live: fn sql, params -> Polianka.EventStore.pool_read(store, sql, params, 60_000) end
    }

    t = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> run(opts) end)
    %{st | task: {t.pid, t.ref}}
  end
end
