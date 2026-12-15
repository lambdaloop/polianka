defmodule PoliankaWeb.Read.Topics do
  @moduledoc """
  Topic list, summaries and the per-topic server lifecycle behind `PoliankaWeb.Read`.
  """
  alias Polianka.EventStore.Reader
  alias Polianka.Topic
  alias PoliankaWeb.Read

  @timeout 2_000
  @node_cache :polianka_web_node_topic
  @node_cache_max 100_000
  # The topic id list changes rarely: serve it from a 30 s cache so page loads don't
  # queue on the store writer, and when the store is slow or wedged fall back to the
  # last good list plus the running topic servers instead of an empty page.
  @topics_ttl_ms 30_000

  # ------------------------------------------------------------------ topics

  @doc "All topics (home page), newest activity first. Topics whose server is still starting come back with `loading: true`."
  @spec topics(PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.topic_summary()])
  def topics(opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, tids} <- store_topics(t) do
      %{read: read, reuse: reuse, wait: wait} = plan_reads(tids)

      list =
        read
        |> Task.async_stream(fn tid -> {tid, topic_row(tid, t)} end,
          timeout: t + 500,
          on_timeout: :kill_task,
          max_concurrency: 16,
          ordered: true
        )
        |> Enum.zip(read)
        |> Enum.flat_map(fn
          {{:ok, {tid, {:ok, row}}}, _} -> [remember_summary(tid, Read.summary(tid, row))]
          {{:ok, {_tid, {:error, :not_found}}}, _} -> []
          {{:ok, {tid, {:error, _}}}, _} -> [stale_or_loading(tid)]
          {{:exit, _}, tid} -> [stale_or_loading(tid)]
        end)
        |> Kernel.++(Enum.map(reuse, &page_cache_get({:topic_summary, &1})))
        |> Kernel.++(Enum.map(wait, &stale_or_loading/1))
        |> Enum.sort_by(&(&1.updated_at || ""), :desc)

      {:ok, list}
    end
  end

  # One home page load must not replay every idle topic: a topic without a running server whose summary was read
  # less than @summary_ttl_ms ago is answered from that summary, and only @cold_per_load such topics are started
  # per load (the rest show their last summary or "loading" and get their turn on the next load).
  @summary_ttl_ms 300_000
  @cold_per_load 8

  @doc false
  def plan_reads(tids, running? \\ &running_server?/1, fresh? \\ &fresh_summary?/1, cap \\ @cold_per_load) do
    {live, idle} = Enum.split_with(tids, running?)
    {reuse, cold} = Enum.split_with(idle, fresh?)
    {start, wait} = Enum.split(cold, cap)
    %{read: live ++ start, reuse: reuse, wait: wait}
  end

  defp running_server?(tid), do: is_pid(Topic.whereis(tid))

  defp fresh_summary?(tid) do
    case page_cache_get({:topic_summary_at, tid}) do
      at when is_integer(at) ->
        System.monotonic_time(:millisecond) - at < @summary_ttl_ms and is_map(page_cache_get({:topic_summary, tid}))

      _ ->
        false
    end
  end

  @doc "One topic: `%{topic: row, sessions: [session row], manager: root nid | nil}`."
  @spec topic(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) ::
          PoliankaWeb.Read.result(%{
            topic: PoliankaWeb.Read.row(),
            sessions: [PoliankaWeb.Read.row()],
            manager: PoliankaWeb.Read.nid() | nil
          })
  def topic(tid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, row} <- topic_row(tid, t),
         {:ok, sessions} <- session_rows(tid, opts, t) do
      upd = last_updates(tid, t)

      sessions =
        sessions
        |> Enum.filter(&(&1["topic"] == tid))
        |> Enum.map(fn s ->
          case upd[s["id"]] do
            nil -> s
            {take, ts} -> Map.merge(s, %{"last_update" => take, "last_update_at" => ts})
          end
        end)

      Enum.each(sessions, &remember_node(&1["id"], tid))
      {:ok, %{topic: row, sessions: sessions, manager: row["root_session"]}}
    end
  end

  @doc "Just the manager (root session) id of a topic: reads the topic row only, no sessions table copy."
  @spec manager(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) ::
          PoliankaWeb.Read.result(%{manager: PoliankaWeb.Read.nid() | nil})
  def manager(tid, opts \\ []) do
    with {:ok, row} <- topic_row(tid, Read.timeout(opts)), do: {:ok, %{manager: row["root_session"]}}
  end

  @doc """
  Make sure the topic's server runs. Unknown topics (no events in the store) are `:not_found` and never
  get a server. A start slower than `t` continues in the background (`{:error, :timeout}`).
  """
  @spec ensure_topic(PoliankaWeb.Read.tid(), timeout) :: PoliankaWeb.Read.result(pid)
  def ensure_topic(tid, t \\ @timeout) when is_binary(tid) do
    case Topic.whereis(tid) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        cond do
          Process.whereis(Polianka.Topics) == nil -> {:error, :no_core}
          true -> start_topic(tid, t)
        end
    end
  end

  defp start_topic(tid, t) do
    parent = self()
    ref = make_ref()

    # unlinked: a slow replay keeps going after the caller gave up
    {pid, mref} =
      spawn_monitor(fn ->
        r =
          case Reader.last_seq(Topic.store_name(), tid) do
            n when is_integer(n) and n > 0 -> Topic.ensure_started(tid)
            0 -> {:error, :not_found}
            e -> {:error, {:store, e}}
          end

        send(parent, {ref, r})
      end)

    receive do
      {^ref, r} ->
        Process.demonitor(mref, [:flush])
        r

      {:DOWN, ^mref, :process, ^pid, why} ->
        {:error, {:start_failed, why}}
    after
      t ->
        Process.demonitor(mref, [:flush])
        {:error, :timeout}
    end
  end

  @doc "Topic id of a node (cached; on a miss, the topic that spawned it, else the topic of its first event)."
  @spec topic_of(PoliankaWeb.Read.nid(), timeout) :: PoliankaWeb.Read.result(PoliankaWeb.Read.tid())
  def topic_of(nid, t \\ @timeout) when is_binary(nid) do
    case cached_topic(nid) do
      nil -> resolve_topic(nid, t)
      tid -> {:ok, tid}
    end
  end

  # The spawn topic is the node's session.spawned event; a node with none falls back to its first event.
  defp resolve_topic(nid, t) do
    case Read.q("SELECT topic FROM events WHERE node = ?1 AND type = 'session.spawned' LIMIT 1", [nid], t) do
      {:ok, [[tid]]} -> found(nid, tid)
      {:ok, []} -> first_event_topic(nid, t)
      e -> e
    end
  end

  defp first_event_topic(nid, t) do
    case Read.q("SELECT topic FROM events WHERE node = ?1 LIMIT 1", [nid], t) do
      {:ok, [[tid]]} -> found(nid, tid)
      {:ok, []} -> {:error, :not_found}
      e -> e
    end
  end

  defp found(nid, tid) do
    remember_node(nid, tid)
    {:ok, tid}
  end

  @doc false
  def forget_node(nid) do
    :ets.delete(@node_cache, nid)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def remember_node(nil, _), do: :ok

  def remember_node(nid, tid) do
    # node -> topic cache in ETS (created by Polianka.Application); cleared when it grows past the cap
    if :ets.info(@node_cache, :size) > @node_cache_max, do: :ets.delete_all_objects(@node_cache)
    :ets.insert(@node_cache, {nid, tid})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def init_cache do
    if :ets.whereis(@node_cache) == :undefined,
      do: :ets.new(@node_cache, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])

    # page-level caches (sidebar model, session page snapshots): see PoliankaWeb.Sidebar / SessionLive
    if :ets.whereis(:polianka_web_page_cache) == :undefined,
      do:
        :ets.new(:polianka_web_page_cache, [
          :named_table,
          :public,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

    PoliankaWeb.Sidebar.restore()
    :ok
  end

  defp cached_topic(nid) do
    case :ets.lookup(@node_cache, nid) do
      [{_, tid}] -> tid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp topic_row(tid, t) do
    with {:ok, l} <- Read.rows(tid, "topics", t), do: Read.find(l, tid)
  end

  def topic_table(tid, table, opts) do
    with {:ok, l} <- Read.rows(tid, table, Read.timeout(opts)),
         do: {:ok, l |> Enum.filter(&(&1["topic"] in [tid, nil])) |> Read.Fields.take(opts)}
  end

  # Latest post/result/stop takeaway per session (the TS sidebar status line).
  # Best effort: a store error leaves the sessions without it.
  # Indexed (events_topic_update), so this is sub-millisecond; it gets at most 1 s and
  # on a slow store the last good map is reused, so a page never waits on it.
  defp last_updates(tid, t) do
    sql =
      "SELECT e.node, e.takeaway, e.ts FROM events e JOIN (SELECT node, MAX(rowid) AS m FROM events " <>
        "WHERE topic = ?1 AND type IN ('post.created','result.created','session.stopped') " <>
        "AND takeaway IS NOT NULL AND node IS NOT NULL GROUP BY node) x ON e.rowid = x.m"

    case Read.q(sql, [tid], min(t, 1_000)) do
      {:ok, rows} ->
        m = Map.new(rows, fn [node, take, ts] -> {node, {take, ts}} end)
        page_cache_put({:last_updates, tid}, m)
        m

      _ ->
        page_cache_get({:last_updates, tid}) || %{}
    end
  end

  defp store_topics(t) do
    now = System.monotonic_time(:millisecond)

    case page_cache_get(:topic_ids) do
      {tids, at} when now - at < @topics_ttl_ms ->
        {:ok, Enum.uniq(tids ++ running_topics())}

      cached ->
        case Read.q(Polianka.EventStore.Reader.topics_sql(), [], t) do
          {:ok, rows} ->
            tids = Enum.map(rows, &hd/1)
            page_cache_put(:topic_ids, {tids, now})
            {:ok, tids}

          e ->
            known = Enum.uniq(cached_ids(cached) ++ running_topics())
            if known == [], do: e, else: {:ok, known}
        end
    end
  end

  defp cached_ids({tids, _}), do: tids
  defp cached_ids(_), do: []

  defp running_topics do
    Registry.select(Polianka.Registry, [{{{:topic, :"$1"}, :_, :_}, [], [:"$1"]}])
  rescue
    _ -> []
  end

  defp remember_summary(tid, sum) do
    page_cache_put({:topic_summary, tid}, sum)
    page_cache_put({:topic_summary_at, tid}, System.monotonic_time(:millisecond))
    sum
  end

  defp stale_or_loading(tid) do
    case page_cache_get({:topic_summary, tid}) do
      %{} = sum -> Map.put(sum, :stale, true)
      _ -> Read.loading(tid)
    end
  end

  defp page_cache_get(k) do
    case :ets.lookup(:polianka_web_page_cache, {PoliankaWeb.Read, k}) do
      [{_, v}] -> v
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp page_cache_put(k, v) do
    :ets.insert(:polianka_web_page_cache, {{PoliankaWeb.Read, k}, v})
  rescue
    ArgumentError -> false
  end

  # sessions: false skips the sessions copy (the page header needs only the topic row)
  defp session_rows(tid, opts, t) do
    cond do
      Keyword.get(opts, :sessions, true) == false -> {:ok, []}
      opts[:slim] -> Read.slim_rows(tid, "sessions", t)
      true -> Read.rows(tid, "sessions", t)
    end
  end
end
