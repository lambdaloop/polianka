defmodule PoliankaWeb.SessionLive.LiveText do
  @moduledoc """
  The in-flight assistant text of watched sessions, one process for the whole node (robustness 8, H3).

  A session page `watch/3`es its session: this process subscribes to the session's sources (`"node:<nid>"`
  `{:stream, nid, jcode_event}` from a native Session.Server, `"stream:<tid>"` `{:ext_stream, ...}` frames
  relayed from a TS root), keeps the text so far in an ETS row (`get/1`: a reconnecting or newly opened
  page replays it), and every #{60} ms broadcasts only what was appended, on `"live:<nid>"`:

    * `{:live, nid, :chunk, offset, text}`: appended text (coalesced deltas) starting at byte `offset`
    * `{:live, nid, :reset}`: a new assistant message starts, drop the shown text
    * `{:live, nid, :done}`: the message ended; the page keeps it until the committed entry arrives (H29)

  So a page gets its own session's deltas only, O(appended bytes) per flush instead of the whole partial
  on every delta. Subscriptions stay ~60 s after the last page leaves (covers a reconnect). State holds
  plain data only (no closures), so a hot load keeps working.
  """
  use GenServer

  alias Polianka.{Counters, PubSubSafe}

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    # watchers: pid => {tid, nid, ref}; subs: "node:x" / "stream:t" => count; buf: nid => [iodata reversed]
    defstruct watchers: %{}, subs: %{}, buf: %{}, timer: nil
  end

  @table :polianka_live_text
  @pubsub_pid_key {__MODULE__, :pubsub_pid}
  @flush_ms 60
  @grace_ms 60_000

  # ------------------------------------------------------------------ API

  @doc "Follow `nid` (topic `tid`) for the page process `pid` (replaces what `pid` followed before)."
  def watch(tid, nid, pid \\ self()) when is_binary(nid) do
    case ensure() do
      nil -> :ok
      srv -> call_watch(srv, tid, pid, nid)
    end
  end

  # A call, not a cast: join returns only once LiveText subscribes to the node,
  # so no delta sent right after join is lost.
  defp call_watch(srv, tid, pid, nid) do
    GenServer.call(srv, {:watch, pid, tid, nid}, 5_000)
  catch
    :exit, _ ->
      Counters.fallback("live_text:watch_lost", nid)
      :ok
  end

  @doc "`{text, :on}` while a message streams for `nid`, else nil."
  def get(nid) do
    case :ets.lookup(@table, nid) do
      [{_, t, :on, _}] when t != "" -> {t, :on}
      _ -> nil
    end
  rescue
    ArgumentError ->
      Counters.fallback("ets_missing:live_text", :get)
      nil
  end

  def topic(nid), do: "live:" <> nid

  def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)
  def child_spec(a), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [a]}}

  # started by the supervisor when wired in; otherwise on first use (unlinked, so a page crash never takes it down)
  defp ensure do
    case Process.whereis(__MODULE__) do
      nil ->
        case GenServer.start(__MODULE__, [], name: __MODULE__) do
          {:ok, p} -> p
          {:error, {:already_started, p}} -> p
          _ -> nil
        end

      p ->
        p
    end
  end

  # ------------------------------------------------------------------ server

  @impl true
  def init(_) do
    # PubSub links each subscriber to its registry partition: a PubSub restart sends them an exit
    # signal. Trap it, so the process lives on and the monitor on PubSub drives the resubscribe (an
    # unlinked singleton would die silently)
    Process.flag(:trap_exit, true)
    if :ets.whereis(@table) == :undefined, do: new_table()
    send(self(), :resub)
    {:ok, %State{}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, if(is_struct(st, State), do: st, else: struct(State, st))}

  @impl true
  def handle_call({:watch, pid, tid, nid}, _from, st) do
    st = drop_watcher(st, pid)
    ref = Process.monitor(pid)
    st = %{st | watchers: Map.put(st.watchers, pid, {tid, nid, ref})}
    st = sub(st, "node:" <> nid)
    st = if is_binary(tid), do: sub(st, "stream:" <> tid), else: st
    {:reply, :ok, st}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, st) do
    cond do
      Map.has_key?(st.watchers, pid) ->
        {:noreply, drop_watcher(st, pid)}

      # only PubSub's own monitor means its subscriptions died with it (a stale watcher monitor is ignored)
      match?({_, ^ref}, Process.get(@pubsub_pid_key)) ->
        Process.delete(@pubsub_pid_key)
        # resubscribe now: a message queued here would run after a watch that is already in the mailbox
        {:noreply, resub_or_retry(st)}

      true ->
        {:noreply, st}
    end
  end

  def handle_info(:resub, st) do
    {:noreply, resub_or_retry(st)}
  end

  def handle_info({:ext_stream, _tid, %{"node" => n, "ev" => %{} = ev}}, st) when is_binary(n) do
    {:noreply, ext_event(st, n, ev)}
  end

  def handle_info({:stream, n, %{} = ev}, st) when is_binary(n), do: {:noreply, stream_event(st, n, ev)}

  def handle_info(:flush, st), do: {:noreply, flush(%{st | timer: nil})}

  def handle_info({:unsub, key}, st), do: {:noreply, drop_sub(st, key)}

  def handle_info(_, st), do: {:noreply, st}

  defp ext_event(st, n, ev) do
    case ev do
      %{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => d}} when is_binary(d) ->
        add(st, n, d)

      %{"type" => "message_start", "role" => "assistant"} ->
        reset(st, n)

      %{"type" => t} when t in ["message_end", "agent_end"] ->
        done(st, n)

      _ ->
        st
    end
  end

  defp stream_event(st, n, ev) do
    case ev["ev"] || ev[:ev] || ev["kind"] || ev[:kind] do
      "text_delta" -> add(st, n, to_string(ev["text"] || ev[:text] || ""))
      k when k in ["text_done", "turn_done", "turn_stopped", "turn_failed", "end", "done", :end, :done] -> done(st, n)
      _ -> st
    end
  end

  # the last watcher of a key left: drop the subscription (and the node's cached text)
  defp drop_sub(st, key) do
    if Map.get(st.subs, key, 0) <= 0 do
      PubSubSafe.unsubscribe(key)
      with "node:" <> nid <- key, do: :ets.delete(@table, nid)
      %{st | subs: Map.delete(st.subs, key)}
    else
      st
    end
  end

  # ------------------------------------------------------------------ recovery

  defp new_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  # the table is owned by this process; a missing one (deleted by hand) is recreated, and counted
  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      Counters.fallback("ets_missing:live_text", :recreated)
      new_table()
    end

    :ok
  end

  # monitor PubSub's current pid once (a new pid is a restart: its old subscriptions are gone)
  defp watch_pubsub do
    case Process.whereis(Polianka.PubSub) do
      nil ->
        :error

      pid ->
        case Process.get(@pubsub_pid_key) do
          {^pid, _ref} ->
            :ok

          _ ->
            Process.put(@pubsub_pid_key, {pid, Process.monitor(pid)})
            :ok
        end
    end
  end

  defp resub_or_retry(st) do
    case resubscribe(st) do
      {:ok, st} ->
        st

      :error ->
        Process.send_after(self(), :resub, PubSubSafe.retry_ms())
        st
    end
  end

  # subscribe every key this process holds again; then each streaming row's full text goes out once from offset 0
  # (a page skips what it already has), so a page that missed chunks while PubSub was down has no hole
  defp resubscribe(st) do
    with :ok <- watch_pubsub(),
         true <- Enum.all?(Map.keys(st.subs), &resubscribe_key/1) do
      if map_size(st.subs) > 0, do: Counters.fallback("pubsub:resubscribe", "live_text")
      {:ok, republish(%{st | buf: %{}})}
    else
      _ -> :error
    end
  end

  # unsubscribe first: a key already held (a repeated :resub) must not get a second registration,
  # or each delta arrives twice
  defp resubscribe_key(key) do
    PubSubSafe.unsubscribe(key)
    PubSubSafe.subscribe(key) == :ok
  end

  defp republish(st) do
    ensure_table()
    for {n, t, :on, _} <- :ets.tab2list(@table), t != "", do: pub(n, {:chunk, 0, t})
    st
  end

  # ------------------------------------------------------------------ text

  defp add(st, _n, ""), do: st

  defp add(st, n, d) do
    ensure_table()

    {text, state} =
      case :ets.lookup(@table, n) do
        [{_, t, :on, _}] -> {t, :on}
        _ -> {"", :new}
      end

    # text after a finished message is a new one: the pages drop the old copy first
    st =
      if state == :new,
        do:
          (
            pub(n, :reset)
            st
          ),
        else: st

    :ets.insert(@table, {n, text <> d, :on, now()})
    # each chunk carries the byte offset it starts at: a page that replayed `get/1` skips what it already has
    st = %{st | buf: Map.update(st.buf, n, {byte_size(text), [d]}, fn {o, l} -> {o, [d | l]} end)}
    if st.timer, do: st, else: %{st | timer: Process.send_after(self(), :flush, @flush_ms)}
  end

  defp reset(st, n) do
    ensure_table()
    st = flush_one(st, n)
    :ets.delete(@table, n)
    pub(n, :reset)
    st
  end

  defp done(st, n) do
    ensure_table()
    st = flush_one(st, n)

    case :ets.lookup(@table, n) do
      [{_, _, :on, _}] ->
        :ets.delete(@table, n)
        pub(n, :done)

      _ ->
        pub(n, :done)
    end

    st
  end

  defp flush(st), do: Enum.reduce(Map.keys(st.buf), st, &flush_one(&2, &1))

  defp flush_one(st, n) do
    case Map.pop(st.buf, n) do
      {nil, _} ->
        st

      {{o, b}, rest} ->
        pub(n, {:chunk, o, IO.iodata_to_binary(Enum.reverse(b))})
        %{st | buf: rest}

      {b, rest} when is_list(b) ->
        pub(n, {:chunk, IO.iodata_to_binary(Enum.reverse(b))})
        %{st | buf: rest}
    end
  end

  defp pub(n, {:chunk, t}), do: PubSubSafe.broadcast(topic(n), {:live, n, :chunk, t})
  defp pub(n, {:chunk, o, t}), do: PubSubSafe.broadcast(topic(n), {:live, n, :chunk, o, t})
  defp pub(n, op), do: PubSubSafe.broadcast(topic(n), {:live, n, op})

  # ------------------------------------------------------------------ subscriptions

  defp sub(st, key) do
    # a key whose subscribe failed while PubSub was down is subscribed again by :resub (it stays in st.subs)
    if not Map.has_key?(st.subs, key) and PubSubSafe.subscribe(key) != :ok, do: send(self(), :resub)

    %{st | subs: Map.update(st.subs, key, 1, &(max(&1, 0) + 1))}
  end

  defp unsub(st, key) do
    c = Map.get(st.subs, key, 0) - 1
    if c <= 0, do: Process.send_after(self(), {:unsub, key}, grace())
    %{st | subs: Map.put(st.subs, key, max(c, 0))}
  end

  defp drop_watcher(st, pid) do
    case Map.pop(st.watchers, pid) do
      {nil, _} ->
        st

      {{tid, nid, ref}, rest} ->
        Process.demonitor(ref, [:flush])
        st = unsub(%{st | watchers: rest}, "node:" <> nid)
        if is_binary(tid), do: unsub(st, "stream:" <> tid), else: st
    end
  end

  defp grace, do: Polianka.Config.get(:live_text_grace_ms) || @grace_ms
  defp now, do: System.monotonic_time(:millisecond)
end
