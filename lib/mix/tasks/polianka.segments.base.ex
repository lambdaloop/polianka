defmodule Mix.Tasks.Polianka.Segments.Base do
  @shortdoc "Export the events older than the first segment into base segment files"
  @moduledoc """
  One-time export that closes the gap below the first minute segment:

      mix polianka.segments.base --db /path/to/core.db --out /path/to/segments [--upto ROWID] [--rows 20000]

  Opens the core.db read-only (the running node is not touched, no lease is taken) and writes
  `base-<first>-<last>.jsonl.zst` files (zstd, fsynced, re-read and verified) into `--out`. Resumable: a
  second run continues after the newest base file. Afterwards the set is checked against the db
  (`Segments.verify_coverage/2`) and the task fails when a row is not covered.

  Both `--db` and `--out` are required: the task never guesses a data dir.
  """
  use Mix.Task
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.{Segments, Sql}

  @impl true
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [db: :string, out: :string, upto: :integer, rows: :integer])
    db_path = opts[:db] || Mix.raise("--db is required")
    out = opts[:out] || Mix.raise("--out is required")
    {:ok, _} = Application.ensure_all_started(:exqlite)
    {:ok, db} = Sqlite3.open(db_path, mode: :readonly)

    try do
      read = fn sql, params -> Sql.all(db, sql, params) end

      case Segments.export_base(read, out, Keyword.take(opts, [:upto, :rows])) do
        {:ok, r} ->
          cov = Segments.verify_coverage(read, out)

          Mix.shell().info(
            "base export: #{r.files} file(s), #{r.rows} rows, up to rowid #{r.upto}; coverage #{inspect(cov)}"
          )

          if not cov.ok, do: Mix.raise("base export does not cover the db")

        {:error, e} ->
          Mix.raise("base export failed: #{inspect(e)}")
      end
    after
      Sqlite3.close(db)
    end
  end
end
