defmodule PoliankaWeb.Read.HomeTopic do
  @moduledoc """
  The topic page reads a topic's home serves from its own tables and store (spec c15, NODE_PAGES): the reads of
  `PoliankaWeb.TopicLive` (`funs/0`), with the hub reader's arguments and result shapes (`PoliankaWeb.Read.Topics`,
  `Read.Nodes.feed/2`, `Read.Reports.overview/2`, `Read.table/3`).

  Run in the topic's node (the machine pages endpoint asks over its `cli.sock`, `Polianka.Machine.Pages.Node`, op
  `{:topic, fun, args}`): rows from the node's ETS tables (`Polianka.Topic.Tables`), the two event queries on the
  store's read pool (`Polianka.Pages.Views.q/4`). Like `PoliankaWeb.Read.Home`, no read here calls a process or
  falls back to the old reader (`test/pages/read_no_link_test.exs`); tables not ready is `{:error, :not_ready}`.
  """
  alias Polianka.Pages.Views
  alias Polianka.Topic.Tables
  alias PoliankaWeb.Read.Fields
  alias PoliankaWeb.Read.Nodes

  @funs [:topic, :manager, :feed, :table, :overview]

  @doc "The reads this module serves (first argument the topic id, last the options)."
  def funs, do: @funs

  @doc """
  `%{topic: row, sessions: [row with last_update], manager: root nid | nil}` (as `Read.Topics.topic/2`).
  `sessions: false` returns the topic row with no session rows (and no `last_updates` query).
  """
  def topic(tid, opts \\ []) do
    with {:ok, row} <- topic_row(tid), {:ok, sessions} <- session_rows(tid, opts) do
      {:ok, %{topic: row, sessions: sessions, manager: row["root_session"]}}
    end
  end

  defp session_rows(tid, opts) do
    if Keyword.get(opts, :sessions, true) == false do
      {:ok, []}
    else
      with {:ok, ss} <- session_table(tid, opts) do
        upd = last_updates(tid, opts)

        {:ok,
         for s <- ss, s["topic"] == tid do
           case upd[s["id"]] do
             nil -> s
             {take, ts} -> Map.merge(s, %{"last_update" => take, "last_update_at" => ts})
           end
         end}
      end
    end
  end

  @doc "`%{manager: root nid | nil}` from the topic row only."
  def manager(tid, _opts \\ []), do: with({:ok, row} <- topic_row(tid), do: {:ok, %{manager: row["root_session"]}})

  @doc "The topic feed, newest first, paged by `before:`/`limit:` (as `Read.Nodes.feed/2`)."
  def feed(tid, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    before = Keyword.get(opts, :before)

    with {:ok, posts} <- rows(tid, "posts"), {:ok, results} <- rows(tid, "results") do
      by_id = Map.new(results, &{&1["id"], &1})

      items =
        posts
        |> Enum.filter(&(&1["topic"] == tid and Nodes.before_cursor?(&1, before)))
        |> Enum.sort_by(&{&1["created_at"] || "", &1["event_rowid"] || 0}, :desc)

      page =
        for p <- Enum.take(items, limit) do
          r = by_id[p["result_id"]]
          Map.merge(p, %{"result" => r, "kind" => if(r, do: "result", else: "post"), "claim" => r && r["claim"]})
        end

      {:ok, %{items: page, cursor: if(length(items) > limit, do: Nodes.cursor_of(List.last(page)))}}
    end
  end

  @doc "The rows of one of the topic's tables (as `PoliankaWeb.Read.table/3`), projected to `fields:` when given."
  def table(tid, table, opts \\ []) do
    with {:ok, l} <- table_rows(tid, table, opts),
         do: {:ok, l |> Enum.filter(&(&1["topic"] in [tid, nil])) |> Fields.take(opts)}
  end

  @doc "The Overview's raw data (as `Read.Reports.overview/2`)."
  def overview(tid, opts \\ []) do
    with {:ok, %{sessions: ss}} <- topic(tid, opts) do
      t = &table_or_none(tid, &1)
      ledger = t.("ledger_entries")

      {:ok,
       %{
         sessions: ss,
         results: t.("results"),
         posts: t.("posts"),
         attachments: t.("attachments"),
         worktrees: t.("worktrees"),
         reports: t.("reports"),
         blocks: Enum.filter(t.("report_blocks"), &(&1["kind"] == "now")),
         ledger: Enum.filter(ledger, &(&1["type"] in ~w(agreement assumption))),
         themes: Enum.filter(ledger, &(&1["type"] == "thread")),
         spawns: spawns(tid, opts)
       }}
    end
  end

  defp topic_row(tid) do
    case Tables.row(tid, "topics", tid) do
      {:ok, %{} = row} -> {:ok, row}
      {:ok, nil} -> {:error, :not_found}
      :miss -> {:error, :not_ready}
    end
  end

  defp rows(tid, table) do
    case Tables.rows(tid, table) do
      {:ok, l} -> {:ok, l}
      :miss -> {:error, :not_ready}
    end
  end

  defp table_or_none(tid, table) do
    case table(tid, table) do
      {:ok, l} -> l
      _ -> []
    end
  end

  # latest post/result/stop takeaway per session (indexed: events_topic_update); a slow store leaves them out
  defp last_updates(tid, opts) do
    sql =
      "SELECT e.node, e.takeaway, e.ts FROM events e JOIN (SELECT node, MAX(rowid) AS m FROM events " <>
        "WHERE topic = ?1 AND type IN ('post.created','result.created','session.stopped') " <>
        "AND takeaway IS NOT NULL AND node IS NOT NULL GROUP BY node) x ON e.rowid = x.m"

    case q(opts, sql, [tid]) do
      {:ok, rows} -> Map.new(rows, fn [node, take, ts] -> {node, {take, ts}} end)
      _ -> %{}
    end
  end

  defp spawns(tid, opts) do
    sql =
      "SELECT json_extract(payload, '$.session.id'), json_extract(payload, '$.spawn.task'), " <>
        "json_extract(payload, '$.spawn.thread') FROM events WHERE type = 'session.spawned' AND topic = ?1"

    case q(opts, sql, [tid]) do
      {:ok, rows} -> for [id, task, th] <- rows, is_binary(id), into: %{}, do: {id, %{"task" => task, "thread" => th}}
      _ -> %{}
    end
  end

  defp q(opts, sql, params) do
    case Keyword.get(opts, :store) do
      nil -> {:error, :no_store}
      st -> Views.q(st, sql, params, timeout: min(Keyword.get(opts, :timeout, 1_000), 1_000))
    end
  end

  # a `where:` slice is cut inside the ETS select (the rows that do not match are never copied out of the table)
  defp table_rows(tid, table, opts) do
    case Fields.guards(opts) do
      [] ->
        rows(tid, table)

      guards ->
        case Tables.select(tid, table, guards) do
          {:ok, l} -> {:ok, l}
          :miss -> {:error, :not_ready}
        end
    end
  end

  # `slim: true` serves the slim rows (the sidebar and the badges need no prompt or access columns: about 1 ms
  # instead of copying every session's full row)
  defp session_table(tid, opts) do
    if Keyword.get(opts, :slim, false) do
      case Tables.slim_rows(tid, "sessions") do
        {:ok, l} -> {:ok, l}
        :miss -> {:error, :not_ready}
      end
    else
      rows(tid, "sessions")
    end
  end
end
