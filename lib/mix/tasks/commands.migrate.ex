defmodule Mix.Tasks.Commands.Migrate do
  @shortdoc "Dry run: list the command.created events for unfinished hub_command/edge_cmd rows of a core.db COPY"
  @moduledoc """
  Usage: `mix commands.migrate PATH`

  Opens PATH read-only (use a copy, never the live core.db) and prints how many unfinished
  `hub_command` and `edge_cmd` rows would become `command.created` events.
  """
  use Mix.Task
  alias Exqlite.Sqlite3
  alias Polianka.Commands.Migrate

  @impl true
  def run([path]) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    {:ok, st} =
      Sqlite3.prepare(db, "SELECT kind, id, topic, data FROM entities WHERE kind IN ('hub_command','edge_cmd')")

    {:ok, rows} = Sqlite3.fetch_all(db, st)
    Sqlite3.release(db, st)
    Sqlite3.close(db)
    plan = rows |> Enum.map(fn [k, i, t, d] -> {k, i, t, JSON.decode!(d)} end) |> Migrate.plan()
    Mix.shell().info("rows=#{length(rows)} would_create=#{length(plan.events)} finished_skipped=#{plan.skipped}")
  end

  def run(_), do: Mix.raise("usage: mix commands.migrate PATH")
end
