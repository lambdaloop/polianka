defmodule Polianka.Migrate.RuntimeRows do
  @moduledoc """
  The runtime rows a topic takes with it: the live node's `runtime.db` (read from a `VACUUM INTO` snapshot, the
  live handle is exclusive) is split by topic and written as `<topic dir>/runtime.db` with the same `EdgeStore`
  functions the runtime reads it with.

  A topic gets its session rows (`s:<sid>` and `session_index`), its settings and autonomy slice, its applied
  commands, and the global rows (`policy`, `runtimes`, `autonomy`) whole. The edge-to-hub `outbox`, `acked` and
  `tool_outbox` stay behind (the drain proved the outbox empty). A session row with no topic cannot be assigned:
  `scan/2` lists those and the export phase fails instead of dropping them.
  """
  alias Exqlite.Sqlite3
  alias Polianka.EdgeStore
  alias Polianka.EventStore.Sql

  @globals ~w(policy runtimes autonomy)

  @doc """
  Read the snapshot at `path` once: `%{unassigned: [sid], topics: %{id => %{pairs: [{k, v}], applied: [{id, body}]}}}`.
  Rows of topics outside `topic_ids` stay behind.
  """
  def scan(path, topic_ids) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      rows = session_rows(db)
      loose = for {sid, r} <- rows, not is_binary(r["topic"]) or r["topic"] == "", do: sid
      topics = Map.new(topic_ids, &{&1, topic_rows(db, &1, rows)})
      %{unassigned: Enum.sort(loose), topics: topics}
    after
      Sqlite3.close(db)
    end
  end

  defp topic_rows(db, t, rows) do
    globals = for k <- @globals, v = EdgeStore.kv_get(db, k), do: {k, v}
    sids = for {sid, r} <- rows, r["topic"] == t, do: sid
    mine = for sid <- sids, do: {"s:" <> sid, rows[sid]}
    auto = EdgeStore.kv_get(db, "autonomy_topics") || []
    %{pairs: pairs(db, t, mine, sids, auto) ++ globals, applied: Map.get(applied(db), t, [])}
  end

  @doc "Write the rows of one topic into `<dir>/runtime.db`. `{:ok, %{sessions: n, applied: n}}`."
  def write(%{pairs: pairs, applied: applied}, dir) do
    db = EdgeStore.open(Path.join(dir, "runtime.db"))

    try do
      with :ok <- EdgeStore.kv_put_many(db, pairs),
           :ok <- Enum.find_value(applied, :ok, fn {id, body} -> unless_ok(EdgeStore.applied_put(db, id, body)) end) do
        {:ok, %{sessions: Enum.count(pairs, fn {k, _} -> String.starts_with?(k, "s:") end), applied: length(applied)}}
      end
    after
      EdgeStore.close(db)
    end
  end

  defp unless_ok(:ok), do: nil
  defp unless_ok(other), do: other

  defp pairs(db, t, mine, sids, auto) do
    index = if sids == [], do: [], else: [{"session_index", sids}]
    own = for k <- ["topic_settings:" <> t, "autonomy:" <> t], v = EdgeStore.kv_get(db, k), do: {k, v}
    legacy = for %{} = all <- [EdgeStore.kv_get(db, "topic_settings")], v = all[t], do: {"topic_settings:" <> t, v}
    listed = if t in auto, do: [{"autonomy_topics", [t]}], else: []
    mine ++ index ++ Enum.uniq_by(own ++ legacy, &elem(&1, 0)) ++ listed
  end

  defp session_rows(db) do
    case EdgeStore.kv_get(db, "session_index") do
      ids when is_list(ids) -> for id <- ids, is_map(r = EdgeStore.kv_get(db, "s:" <> id)), into: %{}, do: {id, r}
      _ -> EdgeStore.kv_get(db, "sessions") || %{}
    end
  end

  defp applied(db) do
    {:ok, rows} = Sql.all(db, "SELECT id, body FROM applied_cmds ORDER BY at, id")

    for [id, body] <- rows, rec = JSON.decode!(body), t = topic_of(rec), reduce: %{} do
      acc -> Map.update(acc, t, [{id, rec}], &(&1 ++ [{id, rec}]))
    end
  end

  defp topic_of(rec), do: rec["topic"] || get_in(rec, ["cmd", "topic"]) || get_in(rec, ["args", "topic"])
end
