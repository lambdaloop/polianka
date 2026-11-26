defmodule PoliankaWeb.PageCache do
  @moduledoc """
  The short-lived memo behind the page reads (session cards, topic header, report, first-paint snapshot).

  A cached value is never served once it can be out of date:

    * entries are keyed by the code version (`code_vsn/0`, a hash of every loaded module of the app), so a
      hot-reload or a deploy makes every earlier entry unreachable at once;
    * an entry carries the topic it was read from (`scope`); the topic server announces every fold on
      the `"topic_folds"` channel and this process drops that topic's entries (and discards a read that
      was still in flight while the fold happened, see `inv_at/1`);
    * a hard age limit (`ttl`) covers data that no fold announces (job badges).

  After a code change the busiest pages are filled again (`PoliankaWeb.PageWarmer.run/0`), after a fold
  the dropped pages of that topic are, a few seconds later (debounced).
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    # vsn: code version last seen (nil until the first check); dirty: topic id => cache keys to read again
    defstruct vsn: nil, dirty: %{}
  end

  @cache :polianka_web_page_cache
  @channel "topic_folds"
  @ttl 300_000
  @refresh 30_000
  @rewarm_ms 3_000
  # monotonic time can be negative
  @never -9_223_372_036_854_775_808

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # ------------------------------------------------------------------ code version

  @doc "Hash of the loaded code of this app: changes whenever any module is (hot-)loaded."
  def code_vsn do
    mods =
      case :persistent_term.get({__MODULE__, :mods}, nil) do
        nil ->
          m =
            case :application.get_key(:polianka, :modules) do
              {:ok, l} -> l
              _ -> []
            end

          # all loaded up front, so that lazy loading (dev/test) does not look like a code change
          Enum.each(m, &Code.ensure_loaded/1)
          :persistent_term.put({__MODULE__, :mods}, m)
          m

        m ->
          m
      end

    mods |> Enum.map(&md5/1) |> :erlang.phash2()
  end

  defp md5(m) do
    case :code.is_loaded(m) do
      false -> 0
      _ -> m.module_info(:md5)
    end
  rescue
    _ -> 0
  end

  # ------------------------------------------------------------------ memo

  @doc """
  `f.()` memoized under `key` for the current code version.

  opts: `scope:` the topic id the value belongs to, or a function of the value returning it (a fold of that
  topic drops the entry); `ttl:` hard age limit in ms; `refresh:` age after which a read also refreshes the
  entry in the background.
  """
  def memo(key, f, opts \\ []) do
    vsn = code_vsn()
    ck = {:memo, vsn, key}
    now = System.monotonic_time(:millisecond)
    ttl = Keyword.get(opts, :ttl, @ttl)

    case :ets.lookup(@cache, ck) do
      [{_, at, v, _}] when now - at < ttl ->
        refresh = Keyword.get(opts, :refresh, @refresh)

        if now - at > refresh and :ets.insert_new(@cache, {{:memo_busy, vsn, key}, now}) do
          Task.start(fn ->
            try do
              compute(ck, f, opts)
            after
              :ets.delete(@cache, {:memo_busy, vsn, key})
            end
          end)
        end

        v

      _ ->
        compute(ck, f, opts)
    end
  rescue
    ArgumentError -> f.()
  end

  defp compute(ck, f, opts) do
    t0 = :erlang.monotonic_time(:microsecond)
    v = f.()
    scope = scope(Keyword.get(opts, :scope), v)

    # a fold of the topic while the read ran: the value may predate it, so it is not kept
    unless scope == nil or match?({:error, _}, v) or inv_at(scope) >= t0 do
      :ets.insert(@cache, {ck, System.monotonic_time(:millisecond), v, scope})
    end

    v
  end

  defp scope(f, v) when is_function(f, 1) do
    f.(v)
  rescue
    _ -> nil
  end

  defp scope(s, _) when is_binary(s), do: s
  defp scope(_, _), do: nil

  @doc "When (monotonic µs) the entries of `tid` were last dropped."
  def inv_at(tid) do
    case :ets.lookup(@cache, {:memo_inv, tid}) do
      [{_, t}] -> t
      _ -> @never
    end
  rescue
    ArgumentError -> @never
  end

  # ------------------------------------------------------------------ first-paint snapshot (dead render -> connected mount)

  @doc false
  def put_snap(nid, tid, snap),
    do: :ets.insert(@cache, {{:sess, code_vsn(), nid}, System.monotonic_time(:millisecond), snap, tid})

  @doc false
  def take_snap(nid, max_age) do
    case :ets.lookup(@cache, {:sess, code_vsn(), nid}) do
      [{_, at, snap, _}] -> if System.monotonic_time(:millisecond) - at < max_age, do: snap
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # ------------------------------------------------------------------ invalidation

  @doc "Drops every entry of the topic; returns the keys of the dropped memo entries."
  def invalidate(tid) when is_binary(tid) do
    :ets.insert(@cache, {{:memo_inv, tid}, :erlang.monotonic_time(:microsecond)})
    keys = :ets.select(@cache, [{{{:memo, :_, :"$1"}, :_, :_, tid}, [], [:"$1"]}])
    :ets.select_delete(@cache, [{{{:memo, :_, :_}, :_, :_, tid}, [], [true]}])
    :ets.select_delete(@cache, [{{{:sess, :_, :_}, :_, :_, tid}, [], [true]}])
    keys
  rescue
    ArgumentError -> []
  end

  @doc """
  Whether a batch of these event types can change a projection table. Only event types with a projection
  reducer do; the others (tool calls, text, thinking, ...) only add transcript entries. Unknown -> true.
  """
  def projection_change?(kinds) when is_list(kinds) do
    types = MapSet.new(Polianka.Topic.projection().reducer_types())
    Enum.any?(kinds, &(not is_binary(&1) or MapSet.member?(types, &1)))
  rescue
    _ -> true
  end

  def projection_change?(_), do: true

  @doc """
  After a batch that left the projection as it was: drops the entries that also hold transcript reads of
  the topic (first-paint snapshots, reports: last chat lines and test runs) and keeps the others (session
  cards, topic header, job badge: projection tables and session.* / post / result events only).
  """
  def invalidate_transcript(tid) when is_binary(tid) do
    :ets.insert(@cache, {{:memo_inv, tid}, :erlang.monotonic_time(:microsecond)})

    keys =
      :ets.select(@cache, [{{{:memo, :_, :"$1"}, :_, :_, tid}, [], [:"$1"]}]) |> Enum.reject(&keep_on_transcript?/1)

    Enum.each(keys, fn k -> :ets.select_delete(@cache, [{{{:memo, :_, k}, :_, :_, tid}, [], [true]}]) end)
    :ets.select_delete(@cache, [{{{:sess, :_, :_}, :_, :_, tid}, [], [true]}])
    keys
  rescue
    ArgumentError -> []
  end

  defp keep_on_transcript?({k, _}) when k == :cards, do: true
  defp keep_on_transcript?(_), do: false

  @doc "Drops every entry that belongs to another code version."
  def drop_old(vsn) do
    :ets.select_delete(@cache, [{{{:memo, :"$1", :_}, :_, :_, :_}, [{:"/=", :"$1", vsn}], [true]}])
    :ets.select_delete(@cache, [{{{:sess, :"$1", :_}, :_, :_, :_}, [{:"/=", :"$1", vsn}], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  # ------------------------------------------------------------------ process

  @impl true
  def init(_) do
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.subscribe(Polianka.PubSub, @channel)
    {:ok, %State{}, {:continue, :vsn}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, if(is_struct(st, State), do: st, else: struct(State, st))}

  # not in init/1: asking the application controller for the module list there would wait for this very
  # application to finish starting
  @impl true
  def handle_continue(:vsn, st) do
    Process.send_after(self(), :vsn, 1_000)
    {:noreply, %{st | vsn: code_vsn()}}
  end

  @impl true
  def handle_info({:folded, tid}, st) when is_binary(tid) do
    keys = invalidate(tid)
    {:noreply, if(keys == [], do: st, else: rewarm_later(st, tid, keys))}
  end

  def handle_info({:folded, tid, kinds}, st) when is_binary(tid) do
    keys = if projection_change?(kinds), do: invalidate(tid), else: invalidate_transcript(tid)
    {:noreply, if(keys == [], do: st, else: rewarm_later(st, tid, keys))}
  end

  # code was (hot-)loaded: old entries are unreachable already, drop them and fill the busiest pages again
  def handle_info(:vsn, st) do
    Process.send_after(self(), :vsn, 1_000)
    v = code_vsn()

    if v != st.vsn do
      drop_old(v)
      Task.Supervisor.start_child(Polianka.Tasks, fn -> PoliankaWeb.PageWarmer.run() end)
      {:noreply, %{st | vsn: v}}
    else
      {:noreply, st}
    end
  end

  def handle_info({:rewarm, tid}, st) do
    {keys, dirty} = Map.pop(st.dirty, tid, MapSet.new())
    warm_async(keys)
    {:noreply, %{st | dirty: dirty}}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp warm_async(keys) do
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      keys
      |> Enum.flat_map(fn
        {:report, nid} when is_binary(nid) -> [{:report, nid}]
        {:cards, nid} when is_binary(nid) -> [{:session, nid}]
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.each(fn {kind, nid} -> PoliankaWeb.PageWarmer.warm(kind, nid) end)
    end)
  end

  # the pages that were cached are read again a few seconds after the last fold (one timer per topic)
  defp rewarm_later(st, tid, keys) do
    case st.dirty do
      %{^tid => have} ->
        %{st | dirty: Map.put(st.dirty, tid, MapSet.union(have, MapSet.new(keys)))}

      _ ->
        Process.send_after(self(), {:rewarm, tid}, @rewarm_ms)
        %{st | dirty: Map.put(st.dirty, tid, MapSet.new(keys))}
    end
  end
end
