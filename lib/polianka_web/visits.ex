defmodule PoliankaWeb.Visits do
  @moduledoc """
  Lili's visit history: one record per stretch of looking at one session, kept indefinitely.

  Built from the 30-second visible pings of the session page (`PresenceController`). A ping on the
  session that was last looked at, within `@gap` seconds of where the last visit ended, extends that
  visit (so consecutive pings, and a quick return to the same session, are one visit); any other ping
  starts a new visit. A visit is `[start_unix, seconds, node_id]`.

  Storage: the event store's meta table, one key per UTC day, `visits:YYYY-MM-DD`, holding a JSON list of
  visits. Days are mirrored in a public ETS table (owned by a process that never exits, like `Unread`)
  so a ping costs one store write and a page read costs one query. Nothing is ever deleted.
  """

  @tab :polianka_visits
  @window 30
  @gap 60
  @prefix "visits:"
  @cache_ms 5_000

  # ------------------------------------------------------------------ pure core

  @doc """
  Apply one ping at unix second `t` for `nid` to `last` (the newest visit or nil).
  `visible?` false closes the visit at `t`. Returns `{visit, new?}` where `visit` is the
  new or extended visit, or nil when nothing changed.
  """
  def step(last, nid, true, t) do
    case last do
      [s, secs, ^nid] when t - (s + secs) <= @gap and t >= s -> {[s, max(secs, t - s + @window), nid], false}
      _ -> {[t, @window, nid], true}
    end
  end

  def step([s, secs, nid], nid, false, t) when t >= s and t < s + secs, do: {[s, max(t - s, 1), nid], false}
  def step(_, _, false, _), do: {nil, false}

  @doc "Day key (`YYYY-MM-DD`, UTC) of a unix second."
  def day_of(t), do: t |> DateTime.from_unix!() |> DateTime.to_date() |> Date.to_iso8601()

  # ------------------------------------------------------------------ recording

  @doc "Record a visible ping (or `visible: false`) for a session at unix second `t` (now by default)."
  def record(nid, visible?, t \\ nil) do
    t = t || System.os_time(:second)
    nid = to_string(nid)

    Polianka.Safe.run(
      :visits_record,
      fn ->
        tab()
        :global.trans({{__MODULE__, :rec}, self()}, fn -> do_record(nid, visible?, t) end, [node()], 5)
      end,
      nil
    )

    :ok
  end

  defp do_record(nid, visible?, t) do
    last = last_visit()

    case step(last, nid, visible?, t) do
      {nil, _} ->
        :ok

      {v, true} ->
        :ets.insert(@tab, {:last, v})
        put_day(day_of(hd(v)), day(day_of(hd(v))) ++ [v])

      {v, false} ->
        :ets.insert(@tab, {:last, v})
        d = day_of(hd(v))
        put_day(d, replace_last(day(d), last, v))
    end
  end

  defp replace_last(list, last, v) do
    case Enum.split_while(list, &(&1 != last)) do
      {a, [_ | b]} -> a ++ [v | b]
      _ -> list ++ [v]
    end
  end

  defp last_visit do
    case :ets.lookup(@tab, :last) do
      [{_, v}] -> v
      _ -> nil
    end
  end

  @doc """
  Store back-filled visits: for every day they touch, replace what that day holds from before `before`
  (unix seconds) with them and keep everything from `before` on. Running it again gives the same result.
  """
  def put_before(visits, before) do
    tab()

    visits
    |> Enum.group_by(fn [s | _] -> day_of(s) end)
    |> Enum.each(fn {d, list} ->
      kept = Enum.reject(day(d), fn [s | _] -> s < before end)
      put_day(d, Enum.sort_by(list ++ kept, &hd/1))
    end)

    :ok
  end

  # ------------------------------------------------------------------ reading

  @doc """
  All visits as `[[start, seconds, nid]]`, oldest first, from the first recorded day on.
  `opts[:from]`/`opts[:to]` are unix seconds bounds on the start.
  """
  def all(opts \\ []) do
    from = opts[:from] || 0
    to = opts[:to] || 4_102_444_800

    days()
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.filter(fn [s | _] -> s >= from and s < to end)
  end

  @doc "Days (`YYYY-MM-DD`) that have any visit, oldest first."
  def day_keys, do: days() |> Enum.reject(&(elem(&1, 1) == [])) |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  @doc "Unix seconds each session was last visited: `%{nid => t}` (where its newest visit ended)."
  def last_visits(visits \\ nil) do
    Enum.reduce(visits || all(), %{}, fn [s, secs, nid], acc -> Map.update(acc, nid, s + secs, &max(&1, s + secs)) end)
  end

  @doc "Total seconds per session: `%{nid => seconds}`."
  def totals(visits \\ nil) do
    Enum.reduce(visits || all(), %{}, fn [_, secs, nid], acc -> Map.update(acc, nid, secs, &(&1 + secs)) end)
  end

  # every stored day merged with the days touched in this process (the newer copy wins)
  defp days do
    tab()
    base = stored()
    mine = for {{:day, d}, l} <- :ets.tab2list(@tab), do: {d, l}
    Map.merge(Map.new(base), Map.new(mine)) |> Enum.to_list()
  end

  defp stored do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@tab, :stored) do
      [{_, at, v}] when now - at < @cache_ms ->
        v

      _ ->
        v = query()
        :ets.insert(@tab, {:stored, now, v})
        v
    end
  end

  defp query do
    case PoliankaWeb.Read.q("SELECT k, v FROM meta WHERE k LIKE 'visits:%'", [], 5_000) do
      {:ok, rows} -> for [k, v] <- rows, l = decode(v), do: {String.replace_prefix(k, @prefix, ""), l}
      _ -> []
    end
  end

  defp decode(v) do
    case JSON.decode(v || "") do
      {:ok, l} when is_list(l) -> for [s, n, id] <- l, is_integer(s), is_integer(n), do: [s, n, to_string(id)]
      _ -> nil
    end
  end

  defp day(d) do
    case :ets.lookup(@tab, {:day, d}) do
      [{_, l}] -> l
      _ -> Map.get(Map.new(stored()), d, [])
    end
  end

  defp put_day(d, list) do
    :ets.insert(@tab, {{:day, d}, list})
    persist(@prefix <> d, JSON.encode!(list))
  end

  defp persist(k, v) do
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      Polianka.Safe.run(
        :visits_persist,
        fn -> Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), k, v) end,
        nil
      )
    end)

    :ok
  end

  defp tab, do: PoliankaWeb.Attention.Tables.ensure(@tab)
end
