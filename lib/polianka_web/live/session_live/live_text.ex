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

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    # watchers: pid => {tid, nid, ref}; subs: "node:x" / "stream:t" => count; buf: nid => [iodata reversed]
    defstruct watchers: %{}, subs: %{}, buf: %{}, timer: nil
  end

  @table :polianka_live_text
  @flush_ms 60
  @grace_ms 60_000

  # ------------------------------------------------------------------ API

  @doc "Follow `nid` (topic `tid`) for the page process `pid` (replaces what `pid` followed before)."
  def watch(tid, nid, pid \\ self()) when is_binary(nid) do
    case ensure() do
      nil -> :ok
      srv -> GenServer.cast(srv, {:watch, pid, tid, nid})
    end
  end

  @doc "`{text, :on}` while a message streams for `nid`, else nil."
  def get(nid) do
    case :ets.lookup(@table, nid) do
      [{_, t, :on, _}] when t != "" -> {t, :on}
      _ -> nil
    end
  rescue
    ArgumentError -> nil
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
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %State{}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, if(is_struct(st, State), do: st, else: struct(State, st))}

  @impl true
  def handle_cast({:watch, pid, tid, nid}, st) do
    st = drop_watcher(st, pid)
    ref = Process.monitor(pid)
    st = %{st | watchers: Map.put(st.watchers, pid, {tid, nid, ref})}
    st = sub(st, "node:" <> nid)
    st = if is_binary(tid), do: sub(st, "stream:" <> tid), else: st
    {:noreply, st}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, st), do: {:noreply, drop_watcher(st, pid)}

  def handle_info({:ext_stream, _tid, %{"node" => n, "ev" => %{} = ev}}, st) when is_binary(n) do
    {:noreply,
     case ev do
       %{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => d}} when is_binary(d) ->
         add(st, n, d)

       %{"type" => "message_start", "role" => "assistant"} ->
         reset(st, n)

       %{"type" => t} when t in ["message_end", "agent_end"] ->
         done(st, n)

       _ ->
         st
     end}
  end

  def handle_info({:stream, n, %{} = ev}, st) when is_binary(n) do
    {:noreply,
     case ev["ev"] || ev[:ev] || ev["kind"] || ev[:kind] do
       "text_delta" -> add(st, n, to_string(ev["text"] || ev[:text] || ""))
       k when k in ["text_done", "turn_done", "turn_stopped", "turn_failed", "end", "done", :end, :done] -> done(st, n)
       _ -> st
     end}
  end

  def handle_info(:flush, st), do: {:noreply, flush(%{st | timer: nil})}

  def handle_info({:unsub, key}, st), do: {:noreply, drop_sub(st, key)}

  def handle_info(_, st), do: {:noreply, st}

  # the last watcher of a key left: drop the subscription (and the node's cached text)
  defp drop_sub(st, key) do
    if Map.get(st.subs, key, 0) <= 0 do
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, key)
      with "node:" <> nid <- key, do: :ets.delete(@table, nid)
      %{st | subs: Map.delete(st.subs, key)}
    else
      st
    end
  end

  # ------------------------------------------------------------------ text

  defp add(st, _n, ""), do: st

  defp add(st, n, d) do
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
    st = flush_one(st, n)
    :ets.delete(@table, n)
    pub(n, :reset)
    st
  end

  defp done(st, n) do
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

  defp pub(n, {:chunk, t}), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic(n), {:live, n, :chunk, t})
  defp pub(n, {:chunk, o, t}), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic(n), {:live, n, :chunk, o, t})
  defp pub(n, op), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic(n), {:live, n, op})

  # ------------------------------------------------------------------ subscriptions

  defp sub(st, key) do
    if Map.get(st.subs, key, 0) <= 0 and not Map.has_key?(st.subs, key),
      do: Phoenix.PubSub.subscribe(Polianka.PubSub, key)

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
