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

  alias Polianka.{Counters, PubSubSafe}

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
  # a background refresh that holds its claim this long was killed before it released it: the claim is taken over
  @busy_ms 60_000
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

  # ------------------------------------------------------------------ table

  @doc """
  Creates the cache table when it is missing. PageCache owns it: it creates the table in `init/1` and checks
  again on its one-second tick, so a table lost with its owner is back within a second (`ets_missing:page_cache`
  counts the losses and the reads that found no table).
  """
  def ensure_table do
    if :ets.whereis(@cache) == :undefined do
      :ets.new(@cache, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
      :created
    else
      :ok
    end
  rescue
    # created by another process in the meantime
    ArgumentError -> :ok
  end

  # a missing table reads as a miss (the value is computed, nothing is stored), and it is counted
  defp lookup(ck) do
    :ets.lookup(@cache, ck)
  rescue
    ArgumentError ->
      ets_missing(:lookup)
      []
  end

  defp ets_missing(op) do
    Counters.fallback("ets_missing:page_cache", op)
    :ok
  end

  # ------------------------------------------------------------------ memo

  @doc """
  `f.()` memoized under `key` for the current code version.

  opts: `scope:` the topic id the value belongs to, or a function of the value returning it (a fold of that
  topic drops the entry); `ttl:` hard age limit in ms; `refresh:` age after which a read also refreshes the
  entry in the background. A failed background refresh drops the entry (counted as `memo:refresh`): the next
  read computes it again instead of serving the old value up to the ttl.
  """
  def memo(key, f, opts \\ []) do
    vsn = code_vsn()
    ck = {:memo, vsn, key}
    now = System.monotonic_time(:millisecond)
    ttl = Keyword.get(opts, :ttl, @ttl)

    case lookup(ck) do
      [{_, at, v, _}] when now - at < ttl ->
        refresh = Keyword.get(opts, :refresh, @refresh)

        if now - at > refresh and claim_busy(vsn, key, now) do
          Task.start(fn -> refresh_entry(ck, f, opts, vsn, key) end)
        end

        v

      _ ->
        compute(ck, f, opts)
    end
  end

  # one background refresh per key at a time; a claim older than @busy_ms belongs to a task that was killed
  defp claim_busy(vsn, key, now) do
    bk = {:memo_busy, vsn, key}

    if :ets.insert_new(@cache, {bk, now}) do
      true
    else
      case :ets.lookup(@cache, bk) do
        [{_, t}] when now - t > @busy_ms -> :ets.insert(@cache, {bk, now})
        _ -> false
      end
    end
  rescue
    ArgumentError ->
      ets_missing(:claim)
      false
  end

  defp refresh_entry(ck, f, opts, vsn, key) do
    compute(ck, f, opts)
  catch
    kind, reason ->
      Counters.crash("memo:refresh", {kind, reason})
      delete(ck)
  after
    release_busy(vsn, key)
  end

  defp release_busy(vsn, key) do
    :ets.delete(@cache, {:memo_busy, vsn, key})
  rescue
    ArgumentError -> ets_missing(:release)
  end

  defp delete(ck) do
    :ets.delete(@cache, ck)
  rescue
    ArgumentError -> ets_missing(:delete)
  end

  defp compute(ck, f, opts) do
    t0 = :erlang.monotonic_time(:microsecond)
    v = f.()
    scope = scope(Keyword.get(opts, :scope), v)

    # a fold of the topic (or a lost fold, see drop_all/0) while the read ran: the value may predate
    # it, so it is not kept
    unless scope == nil or match?({:error, _}, v) or inv_at(scope) >= t0 or inv_at(:all) >= t0 do
      put(ck, v, scope)
    end

    v
  end

  defp put(ck, v, scope) do
    :ets.insert(@cache, {ck, System.monotonic_time(:millisecond), v, scope})
  rescue
    ArgumentError -> ets_missing(:insert)
  end

  defp scope(f, v) when is_function(f, 1) do
    f.(v)
  rescue
    _ -> nil
  end

  defp scope(s, _) when is_binary(s), do: s
  defp scope(_, _), do: nil

  @doc "When (monotonic µs) the entries of `tid` were last dropped (`:all`: every entry was)."
  def inv_at(tid) do
    case lookup({:memo_inv, tid}) do
      [{_, t}] -> t
      _ -> @never
    end
  end

  # ------------------------------------------------------------------ first-paint snapshot (dead render -> connected mount)

  @doc false
  def put_snap(nid, tid, snap) do
    :ets.insert(@cache, {{:sess, code_vsn(), nid}, System.monotonic_time(:millisecond), snap, tid})
  rescue
    ArgumentError -> ets_missing(:put_snap)
  end

  @doc false
  def take_snap(nid, max_age) do
    case lookup({:sess, code_vsn(), nid}) do
      [{_, at, snap, _}] -> if System.monotonic_time(:millisecond) - at < max_age, do: snap
      _ -> nil
    end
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
    ArgumentError ->
      ets_missing(:invalidate)
      []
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
  the topic (reports: last chat lines and test runs) and keeps the others (first-paint snapshots, which
  the connected mount resyncs; session cards, topic header, job badge: projection tables and session.* events).
  """
  def invalidate_transcript(tid) when is_binary(tid) do
    :ets.insert(@cache, {{:memo_inv, tid}, :erlang.monotonic_time(:microsecond)})

    keys =
      :ets.select(@cache, [{{{:memo, :_, :"$1"}, :_, :_, tid}, [], [:"$1"]}]) |> Enum.reject(&keep_on_transcript?/1)

    Enum.each(keys, fn k -> :ets.select_delete(@cache, [{{{:memo, :_, k}, :_, :_, tid}, [], [true]}]) end)
    # first-paint snapshots stay: the connected mount's :resync reads the rows stored since (ord > top)
    keys
  rescue
    ArgumentError ->
      ets_missing(:invalidate_transcript)
      []
  end

  defp keep_on_transcript?({k, _}) when k == :cards, do: true
  defp keep_on_transcript?(_), do: false

  # a fold announcement was lost (PubSub restarted): everything read so far may predate it. The :all mark stops
  # reads that were still running from storing their value.
  defp drop_all do
    :ets.insert(@cache, {{:memo_inv, :all}, :erlang.monotonic_time(:microsecond)})
    :ets.select_delete(@cache, [{{{:memo, :_, :_}, :_, :_, :_}, [], [true]}])
    :ets.select_delete(@cache, [{{{:sess, :_, :_}, :_, :_, :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> ets_missing(:drop_all)
  end

  @doc "Drops every entry that belongs to another code version."
  def drop_old(vsn) do
    :ets.select_delete(@cache, [{{{:memo, :"$1", :_}, :_, :_, :_}, [{:"/=", :"$1", vsn}], [true]}])
    :ets.select_delete(@cache, [{{{:sess, :"$1", :_}, :_, :_, :_}, [{:"/=", :"$1", vsn}], [true]}])
    :ok
  rescue
    ArgumentError -> ets_missing(:drop_old)
  end

  # ------------------------------------------------------------------ process

  @impl true
  def init(_) do
    # PubSub links each subscriber to its registry partition: a PubSub restart sends an exit signal
    # here. Trap it, so the process survives and the monitor on PubSub (see watch_folds/0) drives the
    # resubscribe; a restart would lose the drop.
    Process.flag(:trap_exit, true)
    ensure_table()
    # subscribe now, not after handle_continue: code_vsn there loads every module and can take seconds on a cold start
    if watch_folds() != :ok, do: send(self(), {:resub, false})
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

  # the fold channel is a subscription in the PubSub process: a PubSub restart ends it. PageCache monitors
  # PubSub (see watch_folds/0) and subscribes again once it is back.
  def handle_info({:DOWN, _ref, :process, _pid, _why}, st) do
    send(self(), {:resub, true})
    {:noreply, st}
  end

  def handle_info({:resub, lost?}, st), do: {:noreply, resub(st, lost?)}

  # the tick also checks the table: a table lost with its owner is created again here
  def handle_info(:vsn, st), do: {:noreply, vsn_tick(st)}

  def handle_info({:rewarm, tid}, st) do
    {keys, dirty} = Map.pop(st.dirty, tid, MapSet.new())
    warm_async(keys)
    {:noreply, %{st | dirty: dirty}}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp resub(st, lost?) do
    ensure_table()

    case watch_folds() do
      :ok ->
        if lost? do
          drop_all()
          Counters.fallback("pubsub:resubscribe", @channel)
        end

        st

      :error ->
        Process.send_after(self(), {:resub, lost?}, PubSubSafe.retry_ms())
        st
    end
  end

  # code was (hot-)loaded: old entries are unreachable already, drop them and fill the busiest pages again
  defp vsn_tick(st) do
    Process.send_after(self(), :vsn, 1_000)
    if ensure_table() == :created, do: Counters.fallback("ets_missing:page_cache", :recreated)
    v = code_vsn()

    if v != st.vsn do
      drop_old(v)
      Task.Supervisor.start_child(Polianka.Tasks, fn -> PoliankaWeb.PageWarmer.run() end)
      %{st | vsn: v}
    else
      st
    end
  end

  defp watch_folds do
    with pid when is_pid(pid) <- Process.whereis(Polianka.PubSub),
         :ok <- PubSubSafe.subscribe(@channel) do
      Process.monitor(pid)
      :ok
    else
      _ -> :error
    end
  end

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

  @doc """
  `f.()` kept under `key` for one input `hash` and the current code version: the same hash gives the stored value, a
  new hash computes and replaces it (one entry per key). A fold does not drop it: the hash of the inputs decides.
  """
  def content(key, hash, f) do
    ck = {:content, key}
    want = {code_vsn(), hash}

    case :ets.lookup(@cache, ck) do
      [{_, _, {^want, v}, _}] ->
        v

      _ ->
        v = f.()
        :ets.insert(@cache, {ck, System.monotonic_time(:millisecond), {want, v}, :content})
        v
    end
  rescue
    ArgumentError -> f.()
  end

  @doc """
  A value kept past a fold (`PoliankaWeb.RootCards`): served as it is and replaced by a background build, so a fold
  never leaves a reader waiting for a rebuild. `keep_get/1` is `[{ck, at_ms, value, :keep}]` or `[]`; the claim
  allows one rebuild of a key at a time.
  """
  def keep_get(key), do: lookup({:keep, key})

  @doc false
  def keep_put(key, v) do
    :ets.insert(@cache, {{:keep, key}, System.monotonic_time(:millisecond), v, :keep})
  rescue
    ArgumentError -> ets_missing(:keep_put)
  end

  @doc false
  def keep_claim(key), do: claim_busy(:keep, key, System.monotonic_time(:millisecond))

  @doc false
  def keep_release(key), do: release_busy(:keep, key)

  @doc "One prefetch fetch of a session's first page at a time (`Load.warm/1`); `warming?/1` lets a click wait for it."
  def warm_claim(nid), do: claim_busy(:warm, nid, System.monotonic_time(:millisecond))

  @doc false
  def warm_release(nid), do: release_busy(:warm, nid)

  @doc false
  def warming?(nid) do
    :ets.member(@cache, {:memo_busy, :warm, nid})
  rescue
    ArgumentError -> false
  end
end
