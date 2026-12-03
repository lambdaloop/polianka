defmodule Polianka.Topic.Export.Commands do
  @moduledoc """
  Splits the hub's command log (`_cmd:<edge>` topics, `Polianka.EdgeLink.CmdLog`) by topic for an export
  (failure-audit W4): commands already applied go to the topic's `command_history` table, commands still
  pending go to `pending_cmds.json` so the hub can re-enqueue them in its inbox with their original ids.
  A command belongs to the topic named by `cmd["topic"]` or `cmd["args"]["topic"]`.
  """
  alias Polianka.EdgeLink.CmdLog
  alias Polianka.EventStore.{Reader, Sql}

  @page 2_000
  @sql "SELECT rowid, type, payload FROM events WHERE rowid > ?1 AND topic LIKE '\\_cmd:%' ESCAPE '\\' " <>
         "AND type IN ('command.created', 'command.result') ORDER BY rowid LIMIT #{@page}"

  @doc "All command records of the source db, `%{id => rec}` (pending until a result event; nothing pruned)."
  def load(db), do: page(db, 0, %{})

  defp page(db, after_rowid, acc) do
    case Sql.all(db, @sql, [after_rowid]) do
      {:ok, []} ->
        acc

      {:ok, rows} ->
        acc =
          Enum.reduce(rows, acc, fn [_, type, payload], a ->
            CmdLog.fold(a, %{"type" => type, "payload" => payload |> Reader.payload() |> JSON.decode!()})
          end)

        page(db, rows |> List.last() |> hd(), acc)

      {:error, e} ->
        throw({:cmd_log, e})
    end
  end

  @doc "The topic a command record is about, or nil."
  def topic(%{"cmd" => %{} = cmd}), do: cmd["topic"] || get_in(cmd, ["args", "topic"])
  def topic(_), do: nil

  @doc "`{applied, pending}` record lists for `topic`, each sorted by creation time then id."
  def split(recs, topic) do
    mine = for {_, r} <- recs, topic(r) == topic, do: r
    {pending, applied} = Enum.split_with(mine, &(&1["status"] == "pending"))
    {sort(applied), sort(pending)}
  end

  defp sort(l), do: Enum.sort_by(l, &{&1["created_ms"] || 0, &1["id"]})
end
