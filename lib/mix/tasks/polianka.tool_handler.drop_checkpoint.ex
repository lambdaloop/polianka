defmodule Mix.Tasks.Polianka.ToolHandler.DropCheckpoint do
  @shortdoc "Delete the retired global tool handler checkpoint rows of a core.db COPY"
  @moduledoc """
  Usage: `mix polianka.tool_handler.drop_checkpoint PATH [--yes-this-is-a-copy]`

  The global `Core.ToolHandler` is gone; the checkpoint rows it wrote (topic key
  `__core.tool_handler__`, one per handler name) are dead weight in the `checkpoints` table. Without
  `--yes-this-is-a-copy` the task only lists them (dry run). With it the rows are deleted.

  Run it on a COPY of core.db, or on the live file only with the node stopped: it opens the file
  directly, bypassing the store writer, and never touches events.
  """
  use Mix.Task
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql

  @prefix "__core.tool_handler__"

  @doc "Key prefix of the retired checkpoint rows."
  def prefix, do: @prefix

  @impl true
  def run(args) do
    {opts, [path], _} = OptionParser.parse(args, strict: [yes_this_is_a_copy: :boolean])
    # :readwrite never creates the file: a mistyped path must not leave an empty sqlite file behind
    db =
      case Sqlite3.open(path, mode: :readwrite) do
        {:ok, db} -> db
        {:error, e} -> Mix.raise("cannot open #{path}: #{inspect(e)}")
      end

    try do
      {:ok, rows} =
        Sql.all(db, "SELECT topic, seq, length(term) FROM checkpoints WHERE substr(topic, 1, ?1) = ?2", [
          byte_size(@prefix),
          @prefix
        ])

      for [topic, seq, bytes] <- rows, do: Mix.shell().info("#{topic} seq=#{seq} bytes=#{bytes}")
      Mix.shell().info("#{length(rows)} tool handler checkpoint row(s)")

      cond do
        rows == [] ->
          :ok

        opts[:yes_this_is_a_copy] ->
          {:ok, _} =
            Sql.all(db, "DELETE FROM checkpoints WHERE substr(topic, 1, ?1) = ?2", [byte_size(@prefix), @prefix])

          Mix.shell().info("deleted #{length(rows)} row(s)")

        true ->
          Mix.shell().info("dry run: pass --yes-this-is-a-copy to delete")
      end
    after
      Sqlite3.close(db)
    end
  end
end
