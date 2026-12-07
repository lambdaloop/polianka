defmodule PoliankaWeb.Read.Home do
  @moduledoc """
  The page reads a topic's home serves from its own store (spec c15, lane L): the session row from the topic's
  ETS tables, the transcript from the store's view index (`Polianka.Pages.Views`) through the store's read pool.
  No read here calls a process (topic server, hub, link) or folds events: a row the home does not have (a session
  of another topic, tables not ready) is an error, never a fallback to `PoliankaWeb.Read`
  (`test/pages/read_no_link_test.exs` checks the compiled calls).

  Only the functions in `funs/0` have a home version; `PoliankaWeb.Read.Select` routes the rest to the old
  reader. Results have the old reader's shape (the equivalence test compares them).
  """
  alias Polianka.Pages.Views
  alias Polianka.Topic.Tables
  alias PoliankaWeb.Read.Nodes

  @funs [:node, :transcript, :open_asks]
  @pair_span 400

  @doc "The reads this module serves."
  def funs, do: @funs

  @doc "The topic this node is home of: `config :polianka, :page_topic`, else the topic node's id, else nil (hub)."
  def topic do
    Polianka.Config.get(:page_topic) ||
      if Code.ensure_loaded?(Polianka.TopicNode.Boot), do: safe(fn -> Polianka.TopicNode.Boot.config()[:id] end)
  end

  @doc "The store the home reads (`config :polianka, :page_store`, else the topic store)."
  def store(opts \\ []), do: Keyword.get(opts, :store) || Polianka.Pages.PageCursor.store()

  @doc "Session row of `nid` from the home topic's tables (old read when the home does not hold it)."
  def node(nid, opts \\ []) do
    with tid when is_binary(tid) <- Keyword.get(opts, :topic, topic()),
         {:ok, %{} = row} <- Tables.row(tid, "sessions", nid) do
      PoliankaWeb.Read.Topics.remember_node(nid, tid)
      {:ok, row}
    else
      nil -> {:error, :not_home}
      :miss -> {:error, :not_ready}
      {:ok, _} -> {:error, :not_found}
    end
  end

  @doc "Open asks addressed by `nid`, oldest first (same result as `PoliankaWeb.Read.open_asks/2`)."
  def open_asks(nid, opts \\ []) do
    with tid when is_binary(tid) <- Keyword.get(opts, :topic, topic()),
         {:ok, asks} <- Tables.select(tid, "asks", []) do
      {:ok,
       asks
       |> Enum.filter(&(&1["status"] == "open" and (&1["node"] == nid or &1["session"] == nid)))
       |> PoliankaWeb.Read.by_created()}
    else
      nil -> {:error, :not_home}
      _ -> {:error, :not_ready}
    end
  end

  @doc "A transcript page of `nid` (same arguments and result as `PoliankaWeb.Read.transcript/2`)."
  def transcript(nid, opts \\ []) do
    st = store(opts)
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(500)
    t = Keyword.get(opts, :timeout, 2_000)

    case Views.page(st, nid, Keyword.get(opts, :before), limit + 1, timeout: t) do
      {:ok, rows} ->
        more = length(rows) > limit
        entries = rows |> Enum.take(limit) |> Enum.map(&Nodes.clean_entry/1) |> Enum.reverse()
        cursor = if more and entries != [], do: hd(entries)["ord"], else: nil
        {ext_results, ext_calls} = outside_pairs(st, nid, entries, t)
        {:ok, %{entries: entries, cursor: cursor, ext_results: ext_results, ext_calls: ext_calls}}

      {:error, _} = e ->
        e
    end
  end

  @doc """
  `PoliankaWeb.Read.Nodes.outside_pairs/3` on the home store: the page's tool calls whose result lies after the
  page and the results whose call lies before it, looked up through the store's read pool.
  """
  def outside_pairs(_st, _nid, [], _t), do: {%{}, []}

  def outside_pairs(st, nid, entries, t) do
    lo = hd(entries)["ord"]
    hi = List.last(entries)["ord"]
    cid = fn e -> get_in(e, ["body", "tool", "call_id"]) end
    ids = fn k -> for e <- entries, e["kind"] == k, c = cid.(e), is_binary(c), into: MapSet.new(), do: c end
    calls = ids.("tool_call")
    results = ids.("tool_result")

    if is_number(lo) and is_number(hi) do
      ext_res =
        st
        |> look(nid, "tool_result", MapSet.difference(calls, results), {hi, hi + @pair_span, :after}, t)
        |> Map.new(&{cid.(&1), &1})

      ext_calls =
        st
        |> look(nid, "tool_call", MapSet.difference(results, calls), {lo - @pair_span, lo, :before}, t)
        |> Enum.map(cid)
        |> Enum.uniq()

      {ext_res, ext_calls}
    else
      {%{}, []}
    end
  end

  defp look(st, nid, kind, need, {a, b, cmp}, t) do
    need
    |> Enum.sort()
    |> Enum.chunk_every(200)
    |> Enum.flat_map(fn part ->
      ph = Enum.map_join(1..length(part), ",", &"?#{&1 + 4}")

      sql =
        "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = ?2 " <>
          "AND json_extract(data, '$.ord') #{cmp_sql(cmp)} AND json_extract(data, '$.body.tool.call_id') IN (#{ph}) " <>
          "ORDER BY json_extract(data, '$.ord')"

      case Views.q(st, sql, [nid, kind, a, b | part], timeout: t) do
        {:ok, rows} -> Enum.map(rows, fn [d] -> d |> JSON.decode!() |> Nodes.clean_entry() end)
        _ -> []
      end
    end)
  end

  defp cmp_sql(:after), do: "> ?3 AND json_extract(data, '$.ord') <= ?4"
  defp cmp_sql(:before), do: ">= ?3 AND json_extract(data, '$.ord') < ?4"

  defp safe(f) do
    f.()
  catch
    kind, reason -> Polianka.Safe.fallback(:home_safe, kind, reason, nil)
  end
end
