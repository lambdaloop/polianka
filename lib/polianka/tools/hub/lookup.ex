defmodule Polianka.Tools.Hub.Lookup do
  @moduledoc """
  Reads of rows that may belong to another topic than the one a tool runs in.

  A tool runs inside its topic's server, so `ctx.proj` is only that topic. A miss there looks the id
  up in `Polianka.Core.Indexes` and reads the row from the owning topic's ETS tables
  (`Polianka.Topic.Tables`). Never a call into another topic's server: two topics reading each other
  at the same time must not wait on each other's mailbox. When the owner's tables are not ready
  (still restoring, or not running: it is started) the read polls the table readiness for at most
  `@wait_ms`. A row that stays unreadable is counted (`:lookup_miss`) and answers nil, as an unknown
  id does.
  """
  alias Polianka.Core.Indexes
  alias Polianka.Projection.Db
  alias Polianka.Topic
  alias Polianka.Topic.Tables

  # how long a read waits for the owner's tables to become ready
  @wait_ms 5_000
  @poll_ms 10

  @spec get(map, String.t(), term) :: map | nil
  def get(ctx, table, id) do
    Db.get(ctx.proj, table, id) || remote(ctx, table, id)
  end

  defp remote(%{topic: here}, table, id) when is_binary(id) do
    owner = if table in ["sessions", "reports"], do: Indexes.session_topic(id), else: Indexes.id_topic(table, id)

    cond do
      owner == nil -> nil
      owner == here -> nil
      true -> row(owner, table, id)
    end
  end

  defp remote(_, _, _), do: nil

  @doc "Rows of `table` in the topic that owns session `sid` (nil when the session is unknown or ours)."
  @spec rows_of_session(map, String.t(), term) :: [map] | nil
  def rows_of_session(%{topic: here}, table, sid) do
    case Indexes.session_topic(sid) do
      nil -> nil
      ^here -> nil
      owner -> rows(owner, table)
    end
  end

  def rows_of_session(_, _, _), do: nil

  @doc """
  Active ledger entries of every topic (the ledger is global: duplicates are found across topics):
  the running topic's rows plus the other running topics' rows (ETS-cached by each topic server).
  """
  @spec active_ledger(map) :: [map]
  def active_ledger(%{topic: here} = ctx) do
    mine = Db.where(ctx.proj, "ledger_entries", &(&1["status"] == "active"))

    others =
      Polianka.Registry
      |> Registry.select([{{{:topic, :"$1"}, :_, :_}, [], [:"$1"]}])
      |> Enum.reject(&(&1 == here))
      |> Enum.flat_map(fn t ->
        case Tables.rows(t, "ledger_entries") do
          {:ok, rs} -> rs
          :miss -> []
        end
      end)
      |> Enum.filter(&(&1["status"] == "active"))

    mine ++ others
  end

  def active_ledger(ctx), do: Db.where(ctx.proj, "ledger_entries", &(&1["status"] == "active"))

  defp row(topic, table, id) do
    case read(topic, fn -> Tables.row(topic, table, id) end) do
      {:ok, r} when is_map(r) ->
        r

      _ ->
        Polianka.Counters.fallback(:lookup_miss, table)
        nil
    end
  end

  defp rows(topic, table) do
    case read(topic, fn -> Tables.rows(topic, table) end) do
      {:ok, rs} when is_list(rs) -> rs
      _ -> []
    end
  end

  # ETS first. On a miss the owner's tables are not ready: start the owner when it is not running, then poll
  # for readiness (bounded). Nothing here calls a topic server.
  defp read(topic, fun) do
    case fun.() do
      :miss -> await(topic, fun, System.monotonic_time(:millisecond) + @wait_ms, false)
      hit -> hit
    end
  end

  defp await(topic, fun, deadline, started?) do
    cond do
      Tables.ready?(topic) ->
        fun.()

      System.monotonic_time(:millisecond) >= deadline ->
        :miss

      Topic.whereis(topic) == nil and not started? ->
        case Topic.ensure_started(topic) do
          {:ok, _} -> await(topic, fun, deadline, true)
          _ -> :miss
        end

      true ->
        Process.sleep(@poll_ms)
        await(topic, fun, deadline, started?)
    end
  end

  @doc "Rows of `table` of session `sid` matching `fun`: from the topic that owns the session, else from this topic."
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
