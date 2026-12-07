defmodule Polianka.Machine.Trial do
  @moduledoc """
  The trial boot of a release (spec c15, c13): `bin/polianka-release trial <v>` runs `<v>/bin/polianka eval
  'Polianka.Machine.Trial.main()'` with `POLIANKA_TRIAL=1` and `POLIANKA_MACHINE_STORE=<path>`. The new code opens
  the machine store read-only and reads the newest record of every kind; a release that cannot read the records
  the running one wrote (schema N-1 or N) fails the trial and is never committed. Nothing is started or written.
  """

  alias Polianka.Records.{Kinds, Record, Store}

  @doc "Entry point of the trial: prints one line and halts 0 (readable) or 1 (not)."
  def main do
    case check(System.get_env("POLIANKA_MACHINE_STORE")) do
      {:ok, n} ->
        IO.puts("trial ok: read #{n} kinds, schema #{Record.schema_v()}")
        System.halt(0)

      {:error, why} ->
        IO.puts(:stderr, "trial failed: #{why}")
        System.halt(1)
    end
  end

  @doc "Read the newest record of each kind from the store at `path` (nil or empty: nothing to read)."
  def check(path) when path in [nil, ""], do: {:ok, 0}

  def check(path) do
    if File.exists?(path), do: with_db(path, &read_all/1), else: {:ok, 0}
  end

  @doc "Read the newest record of each kind from an open store; `{:ok, kinds_read}` or `{:error, why}`."
  def read_all(store) do
    Enum.reduce_while(Kinds.names(), {:ok, 0}, fn kind, {:ok, n} ->
      case read_one(store, kind) do
        :none -> {:cont, {:ok, n}}
        :ok -> {:cont, {:ok, n + 1}}
        {:error, why} -> {:halt, {:error, "#{kind}: #{why}"}}
      end
    end)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp read_one(store, kind) do
    oldest = Record.schema_v() - 1

    case List.last(Store.list(store, kind: kind)) do
      nil ->
        :none

      %Record{schema_v: v} when is_integer(v) and v < oldest ->
        {:error, "schema #{v} is older than N-1"}

      r ->
        case Record.validate(r) do
          {:ok, _} -> :ok
          {:error, why} -> {:error, inspect(why)}
        end
    end
  end

  defp with_db(path, fun) do
    case Exqlite.Sqlite3.open(path, mode: :readonly) do
      {:ok, db} ->
        try do
          fun.({:conn, db})
        after
          Exqlite.Sqlite3.close(db)
        end

      {:error, why} ->
        {:error, "cannot open #{path}: #{inspect(why)}"}
    end
  end
end
