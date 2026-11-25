defmodule Polianka.Core.ToolHandler.Lookup do
  @moduledoc """
  Reads of rows that may belong to another topic than the one a tool runs in.

  With the global tool handler `ctx.proj` holds every topic, so `get/3` is a plain `Db.get`.
  With tools running per topic (`ctx.per_topic`) `ctx.proj` is only the running topic: a miss
  there looks the id up in `Polianka.Core.Indexes` and reads the row from the owning topic.
  A miss in the index is counted (`:lookup_miss`) and answers nil, as an unknown id does today.
  """
  alias Polianka.Core.Indexes
  alias Polianka.Projection.Db

  @spec get(map, String.t(), term) :: map | nil
  def get(ctx, table, id) do
    Db.get(ctx.proj, table, id) || remote(ctx, table, id)
  end

  defp remote(%{per_topic: true, topic: here}, table, id) when is_binary(id) do
    owner = if table in ["sessions", "reports"], do: Indexes.session_topic(id), else: Indexes.id_topic(table, id)

    cond do
      owner == nil -> nil
      owner == here -> nil
      true -> row(owner, table, id)
    end
  end

  defp remote(_, _, _), do: nil

  @doc "Rows of `table` in the topic that owns session `sid` (nil when the session is unknown)."
  @spec rows_of_session(map, String.t(), term) :: [map] | nil
  def rows_of_session(ctx, table, sid) do
    case ctx do
      %{per_topic: true, topic: here} ->
        case Indexes.session_topic(sid) do
          nil -> nil
          ^here -> nil
          owner -> rows(owner, table)
        end

      _ ->
        nil
    end
  end

  @doc """
  Active ledger entries of every topic (the ledger is global: duplicates are found across topics).
  With the global handler this is the one projection; per topic it is the running topic's rows
  plus the other running topics' rows (ETS-cached by the topic server).
  """
  @spec active_ledger(map) :: [map]
  def active_ledger(%{per_topic: true, topic: here} = ctx) do
    mine = Db.where(ctx.proj, "ledger_entries", &(&1["status"] == "active"))

    others =
      Polianka.Registry
      |> Registry.select([{{{:topic, :"$1"}, :_, :_}, [], [:"$1"]}])
      |> Enum.reject(&(&1 == here))
      |> Enum.flat_map(&rows(&1, "ledger_entries"))
      |> Enum.filter(&(&1["status"] == "active"))

    mine ++ others
  end

  def active_ledger(ctx), do: Db.where(ctx.proj, "ledger_entries", &(&1["status"] == "active"))

  defp row(topic, table, id) do
    case Polianka.Topic.row(topic, table, id, 5_000) do
      {:ok, r} when is_map(r) -> r
      _ ->
        Polianka.Counters.fallback(:lookup_miss, table)
        nil
    end
  end

  defp rows(topic, table) do
    case Polianka.Topic.rows(topic, table, 5_000) do
      {:ok, rs} when is_list(rs) -> rs
      _ -> []
    end
  end

  @doc "Rows of `table` of session `sid` matching `fun`: from the topic that owns the session when tools run per topic."
  def where_of_session(ctx, table, sid, fun) do
    case rows_of_session(ctx, table, sid) do
      rows when is_list(rows) -> Enum.filter(rows, fun)
      _ -> Db.where(ctx.proj, table, fun)
    end
  end

  @doc "The active ledger entry of result `result_id`, if any."
  def active_result_entry(ctx, result_id) do
    Enum.find(active_ledger(ctx), fn e ->
      e["type"] == "result" and (e["fields"] || %{})["result"] == result_id and e["status"] == "active"
    end)
  end
end
