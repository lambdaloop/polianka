defmodule Mix.Tasks.Polianka.Vacuum do
  @shortdoc "Switch a core.db COPY to auto_vacuum=INCREMENTAL (VACUUM) and time it"
  @moduledoc """
  Usage: `mix polianka.vacuum PATH [--yes-this-is-a-copy]`

  `auto_vacuum=INCREMENTAL` only takes effect after a full `VACUUM`, which rewrites the file and needs
  free disk of about its size. Run it first on a copy to learn the time, then in a maintenance restart
  with the server stopped. Without `--yes-this-is-a-copy` it only reports the current mode and size.
  """
  use Mix.Task
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql

  @impl true
  def run(args) do
    {opts, [path], _} = OptionParser.parse(args, strict: [yes_this_is_a_copy: :boolean])
    # :readwrite never creates the file: a mistyped path must not leave an empty sqlite file behind
    db =
      case Sqlite3.open(path, mode: :readwrite) do
        {:ok, db} -> db
        {:error, e} -> Mix.raise("cannot open #{path}: #{inspect(e)}")
      end

    {:ok, mode} = Sql.one(db, "PRAGMA auto_vacuum")
    {:ok, pages} = Sql.one(db, "PRAGMA page_count")
    {:ok, free} = Sql.one(db, "PRAGMA freelist_count")
    Mix.shell().info("auto_vacuum=#{mode} (2 = incremental) pages=#{pages} free=#{free}")

    if opts[:yes_this_is_a_copy] do
      t0 = System.monotonic_time(:millisecond)
      Sql.exec!(db, "PRAGMA auto_vacuum = INCREMENTAL")
      Sql.exec!(db, "VACUUM")
      {:ok, now} = Sql.one(db, "PRAGMA auto_vacuum")
      Mix.shell().info("VACUUM took #{System.monotonic_time(:millisecond) - t0} ms, auto_vacuum=#{now}")
    end

    Sqlite3.close(db)
  end
end
