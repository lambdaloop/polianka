defmodule Polianka.Lifecycle do
  @moduledoc """
  Lifecycle of finished work (§6.5). Every step is a job run from a background task, never at
  boot, and every destructive step first writes and verifies the compressed copy.

  | Step | Function |
  |---|---|
  | done: transcript as one zstd blob | `transcript_blob/3` |
  | done and landed: scratch removed once posted files are in blobs | `remove_scratch/3` |
  | done + 7 days: stream deltas and status events folded into a blob | `fold/2` |
  | archived: one zstd segment per topic | `archive_topic/3` |
  | jcode homes keep the last N sessions | `prune_jcode_home/2` |

  `fold/2` and `archive_topic/3` work on a database file opened here, so they run on a copy
  (tests) or while the store is stopped (maintenance). Running them against the live store
  needs a hook in `Polianka.EventStore` that hands this code its connection (lead / L1a).

  Not wired up: nothing in `lib/` calls this module (only its test does). Before it is, two
  things must change: `fold/2` folds every topic older than `cutoff`, not only finished ones
  (pass `topics:` of finished topics), and a blob written by `write_blob/2` or
  `transcript_blob/3` stays invisible to `Polianka.Blobs.GC` until a row that names its sha
  (the `fold:<topic>` meta row, a result or an attachment) is committed in the same step.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Exqlite.Sqlite3
  alias Polianka.Persist.Raw

  @fold_classes ~w(delta stream status)

  # ------------------------------------------------------------------ transcript

  @doc """
  Write the events of `topic` matching `match` (fun on the decoded event; default all) as one
  JSONL blob via `Polianka.Blobs` (zstd on disk). Returns `{:ok, sha, count}`.
  Options: `store`, `match`, `mime`.
  """
  def transcript_blob(store, topic, opts \\ []) do
    match = Keyword.get(opts, :match, fn _ -> true end)
    {:ok, acc} = collect(store, topic, match)
    bytes = Enum.map_join(Enum.reverse(acc), &(JSON.encode!(&1) <> "\n"))

    case Polianka.Blobs.put(bytes,
           store: store,
           mime: Keyword.get(opts, :mime, "application/x-ndjson"),
           origin: "lifecycle"
         ) do
      {:ok, sha} -> {:ok, sha, length(acc)}
      e -> e
    end
  end

  defp collect(store, topic, match) do
    acc = :ets.new(:lc_acc, [:private])
    :ets.insert(acc, {:l, []})

    Reader.stream(store, topic, fn ev ->
      if match.(ev), do: :ets.insert(acc, {:l, [ev | :ets.lookup_element(acc, :l, 2)]})
    end)

    l = :ets.lookup_element(acc, :l, 2)
    :ets.delete(acc)
    {:ok, l}
  end

  # ------------------------------------------------------------------ scratch

  @doc """
  Remove a session scratch dir once every posted file in it is in blobs. `posted` is a list of
  `{relative_path, sha256}`; each sha must exist and match the file on disk (if still there).
  Returns `:ok` or `{:error, {:not_in_blobs, paths}}` (nothing removed).
  """
  def remove_scratch(dir, posted, opts \\ []) do
    missing =
      for {rel, sha} <- posted,
          not Polianka.Blobs.exists?(sha, opts) or not same_content?(Path.join(dir, rel), sha),
          do: rel

    if missing == [] do
      File.rm_rf!(dir)
      :ok
    else
      {:error, {:not_in_blobs, missing}}
    end
  end

  defp same_content?(path, sha) do
    case File.read(path) do
      {:ok, b} -> Base.encode16(:crypto.hash(:sha256, b), case: :lower) == sha
      _ -> true
    end
  end

  # ------------------------------------------------------------------ fold

  @doc """
  Fold stream deltas and status events older than `cutoff` (ISO8601, default now - 7 days) of
  finished topics into one zstd JSONL blob per topic, then delete those rows. Content stays
  in the blob (only token timing in the hot table is lost, §13). Options: `blobs_dir`
  (required), `topics` (list; default all topics), `fold?` (fun on `{type, class}`).

  Returns `{:ok, [%{topic, sha, count, max_seq}]}`. Idempotent: rerunning folds nothing new.
  """
  def fold(db_path, opts) do
    cutoff = Keyword.get(opts, :cutoff, DateTime.utc_now() |> DateTime.add(-7 * 86_400) |> DateTime.to_iso8601())
    fold? = Keyword.get(opts, :fold?, &default_fold?/1)
    blobs_dir = Keyword.fetch!(opts, :blobs_dir)

    with_db(db_path, fn db ->
      topics =
        Keyword.get_lazy(opts, :topics, fn -> Enum.map(all!(db, "SELECT DISTINCT topic FROM events", []), &hd/1) end)

      res =
        for topic <- topics,
            rows = fold_rows(db, topic, cutoff, fold?),
            rows != [] do
          events = Enum.map(rows, &Reader.decode/1)
          bytes = Enum.map_join(events, &(JSON.encode!(&1) <> "\n"))
          {:ok, sha, stored} = write_blob(blobs_dir, bytes)
          max_seq = events |> Enum.map(& &1["seq"]) |> Enum.max()
          ids = Enum.map(rows, &hd/1)

          tx(db, fn ->
            blob_row(db, sha, byte_size(bytes), stored, "application/x-ndjson")

            Enum.chunk_every(ids, 500)
            |> Enum.each(fn chunk ->
              q = Enum.map_join(1..length(chunk), ",", &"?#{&1}")
              :ok = exec(db, "DELETE FROM events WHERE rowid IN (#{q})", chunk)
            end)

            meta_append(db, "fold:" <> topic, %{sha: sha, count: length(ids), max_seq: max_seq, cutoff: cutoff})
          end)

          %{topic: topic, sha: sha, count: length(ids), max_seq: max_seq}
        end

      {:ok, res}
    end)
  end

  defp default_fold?({type, class}),
    do: class in @fold_classes or String.ends_with?(type, [".delta", ".status", "_delta"])

  defp fold_rows(db, topic, cutoff, fold?) do
    cols = Enum.join(Sql.event_cols(), ", ")

    all!(db, "SELECT #{cols} FROM events WHERE topic = ?1 AND ts < ?2 ORDER BY seq", [topic, cutoff])
    |> Enum.filter(fn row ->
      [_rowid, _id, _topic, _seq, _node, _gen, _ts, _rat, type, class | _] = row
      fold?.({type, class})
    end)
  end

  # ------------------------------------------------------------------ archive

  @doc """
  Archive a topic: all its events as one zstd JSONL segment `<out_dir>/<topic>.jsonl.zst`,
  verified by reading it back, then (option `delete`, default true) its rows removed and
  `archived:<topic>` recorded in meta. Returns `{:ok, %{path, count, sha256}}`.
  """
  def archive_topic(db_path, topic, out_dir, opts \\ []) do
    with_db(db_path, fn db ->
      cols = Enum.join(Sql.event_cols(), ", ")

      events =
        all!(db, "SELECT #{cols} FROM events WHERE topic = ?1 ORDER BY seq", [topic]) |> Enum.map(&Reader.decode/1)

      bytes = Enum.map_join(events, &(JSON.encode!(&1) <> "\n"))
      sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      File.mkdir_p!(out_dir)
      path = Path.join(out_dir, safe(topic) <> ".jsonl.zst")
      tmp = path <> ".tmp"
      Raw.write!(:archive, tmp, EventStore.zstd(bytes))
      ^bytes = tmp |> File.read!() |> EventStore.unzstd()
      Raw.rename!(:archive, tmp, path)

      if Keyword.get(opts, :delete, true) do
        tx(db, fn ->
          :ok = exec(db, "DELETE FROM events WHERE topic = ?1", [topic])
          meta_append(db, "archived:" <> topic, %{path: path, count: length(events), sha256: sha})
        end)
      end

      {:ok, %{path: path, count: length(events), sha256: sha}}
    end)
  end

  @doc "Read an archived segment back as events."
  def read_archive(path) do
    path |> File.read!() |> EventStore.unzstd() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  # ------------------------------------------------------------------ jcode homes

  @doc """
  Keep the newest `keep` sessions (by mtime of `<id>.json`) in `<home>/sessions`; older ones
  are written as `<archive_dir>/<id>.<ext>.zst` (verified) and removed. Returns
  `{:ok, archived_ids}`. Options: `archive_dir` (default `<home>/sessions-archive`).
  """
  def prune_jcode_home(home, keep, opts \\ []) do
    dir = Path.join(home, "sessions")
    archive = Keyword.get(opts, :archive_dir, Path.join(home, "sessions-archive"))

    case File.ls(dir) do
      {:ok, names} ->
        ids =
          names
          |> Enum.filter(&String.ends_with?(&1, ".json"))
          |> Enum.map(fn n -> {Path.rootname(n), mtime(Path.join(dir, n))} end)
          |> Enum.sort_by(&elem(&1, 1), :desc)
          |> Enum.drop(keep)
          |> Enum.map(&elem(&1, 0))

        File.mkdir_p!(archive)

        for id <- ids do
          for n <- names, String.starts_with?(n, id <> ".") do
            src = Path.join(dir, n)
            data = File.read!(src)
            dst = Path.join(archive, n <> ".zst")
            Raw.write!(:archive, dst <> ".tmp", EventStore.zstd(data))
            ^data = EventStore.unzstd(File.read!(dst <> ".tmp"))
            Raw.rename!(:archive, dst <> ".tmp", dst)
            File.rm!(src)
          end
        end

        {:ok, ids}

      {:error, :enoent} ->
        {:ok, []}

      e ->
        e
    end
  end

  defp mtime(p) do
    case File.stat(p, time: :posix) do
      {:ok, %{mtime: t}} -> t
      _ -> 0
    end
  end

  # ------------------------------------------------------------------ db helpers

  defp all!(db, sql, params) do
    {:ok, rows} = Sql.all(db, sql, params)
    rows
  end

  defp with_db(path, fun) do
    {:ok, db} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
      fun.(db)
    after
      Sqlite3.close(db)
    end
  end

  defp tx(db, fun) do
    :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")

    try do
      r = fun.()
      :ok = Sqlite3.execute(db, "COMMIT")
      r
    rescue
      e ->
        Sqlite3.execute(db, "ROLLBACK")
        reraise e, __STACKTRACE__
    end
  end

  defp exec(db, sql, params) do
    {:ok, st} = Sqlite3.prepare(db, sql)

    try do
      :ok = Sqlite3.bind(st, params)
      :done = Sqlite3.step(db, st)
      :ok
    after
      Sqlite3.release(db, st)
    end
  end

  defp meta_append(db, k, map) do
    prev =
      case Sql.one(db, "SELECT v FROM meta WHERE k = ?1", [k]) do
        {:ok, nil} -> []
        {:ok, v} -> JSON.decode!(v)
      end

    :ok = exec(db, "INSERT OR REPLACE INTO meta (k, v) VALUES (?1, ?2)", [k, JSON.encode!(prev ++ [map])])
  end

  defp blob_row(db, sha, bytes, stored, mime) do
    :ok =
      exec(
        db,
        "INSERT OR IGNORE INTO blobs (sha256, bytes, stored_bytes, mime, origin, created_at) VALUES (?1, ?2, ?3, ?4, 'lifecycle', ?5)",
        [sha, bytes, stored, mime, DateTime.utc_now() |> DateTime.to_iso8601()]
      )
  end

  defp write_blob(dir, bytes) do
    sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    path = Polianka.Blobs.path(dir, sha)
    z = EventStore.zstd(bytes)
    File.mkdir_p!(Path.dirname(path))
    Raw.write!(:archive, path <> ".tmp", z)
    ^bytes = EventStore.unzstd(File.read!(path <> ".tmp"))
    Raw.rename!(:archive, path <> ".tmp", path)
    {:ok, sha, byte_size(z)}
  end

  defp safe(topic), do: String.replace(topic, ~r/[^A-Za-z0-9._-]/, "_")
end
