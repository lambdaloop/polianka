defmodule Polianka.Events.Shadow do
  @moduledoc """
  Shadow mode of the direct event path (flag `direct_events_shadow`, step 21): the edge link stays
  authoritative, `Session.Emit` also tells this process which rows the direct path would have written
  (the same stamping as `Topic.Writer`). After `@settle_ms` the rows of core.db are read and compared:
  ids, order and payload. One JSON line per comparison goes to `var/parity/events.jsonl`
  (`PARITY_EVENTS_OUT` overrides); `mismatches` is the number the flag removal waits on.
  """
  use GenServer
  require Logger
  alias Polianka.EventStore.Reader
  alias Polianka.Topic

  @vsn 1
  @settle_ms 3_000
  @tick_ms 1_000
  @cap 5_000
  # the cast can arrive after the commit: read from a little before the topic's last seq
  @slack 1_000
  @page 1_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The row the direct path would write for `ev` of session `sid` on edge `edge`."
  def expected(ev, sid, edge) do
    ev = Map.put_new(ev, "node", edge)
    if is_map(ev["payload"]), do: update_in(ev["payload"], &Map.put_new(&1, "sid", sid)), else: ev
  end

  @doc "Record that `ev` (with its id) was handed to the edge link."
  def expect(topic, sid, edge, ev, server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:expect, topic, expected(ev, sid, edge), System.monotonic_time(:millisecond), Topic.store_name()})
    end
  end

  @doc "Compare everything recorded so far now (tests)."
  def settle(server \\ __MODULE__, timeout \\ 10_000), do: GenServer.call(server, :settle, timeout)

  @impl true
  def init(opts) do
    out = Keyword.get(opts, :out) || System.get_env("PARITY_EVENTS_OUT") || Path.expand("var/parity/events.jsonl")
    if Keyword.get(opts, :tick, true), do: Process.send_after(self(), :tick, @tick_ms)
    {:ok, %{vsn: @vsn, out: out, topics: %{}}}
  end

  @impl true
  def handle_cast({:expect, topic, ev, at, store}, st) do
    t = Map.get_lazy(st.topics, topic, fn -> %{since: max(safe_last(store, topic) - @slack, 0), store: store, evs: [], n: 0, at: at} end)
    t = if t.n >= @cap, do: t, else: %{t | evs: [ev | t.evs], n: t.n + 1}
    {:noreply, put_in(st.topics[topic], t)}
  end

  @impl true
  def handle_call(:settle, _from, st), do: {:reply, :ok, compare(st, :all)}

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, compare(st, System.monotonic_time(:millisecond) - @settle_ms)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp compare(st, limit) do
    {due, keep} = Enum.split_with(st.topics, fn {_, t} -> limit == :all or t.at <= limit end)
    Enum.each(due, fn {topic, t} -> report(st.out, topic, t) end)
    %{st | topics: Map.new(keep)}
  end

  defp report(out, topic, t) do
    exp = Enum.reverse(t.evs)
    got = rows(t, topic, MapSet.new(exp, & &1["id"]))
    line = diff(exp, got) |> Map.merge(%{at: System.os_time(:millisecond), topic: topic, expected: length(exp), found: length(got)})
    File.mkdir_p(Path.dirname(out))
    File.write(out, Jason.encode!(line) <> "\n", [:append])
    if line.mismatches > 0, do: Logger.warning("direct events shadow: #{line.mismatches} mismatches on #{topic}")
  rescue
    e -> Logger.warning("direct events shadow: compare of #{topic} failed: #{Exception.message(e)}")
  end

  defp rows(t, topic, ids) do
    page(t.store, topic, t.since, ids, [], 50)
  catch
    :exit, _ -> []
  end

  defp page(_store, _topic, _after, _ids, acc, 0), do: Enum.reverse(acc)

  defp page(store, topic, after_seq, ids, acc, left) do
    case Reader.read(store, topic, after_seq, @page) do
      {:ok, []} -> Enum.reverse(acc)
      {:ok, rows} ->
        acc = Enum.reduce(rows, acc, fn r, a -> if r["id"] in ids, do: [r | a], else: a end)
        if length(rows) < @page, do: Enum.reverse(acc), else: page(store, topic, List.last(rows)["seq"], ids, acc, left - 1)
      _ -> Enum.reverse(acc)
    end
  end

  defp safe_last(store, topic) do
    Reader.last_seq(store, topic) || 0
  catch
    :exit, _ -> 0
  end

  @doc false
  def diff(exp, got) do
    by_id = Map.new(got, &{&1["id"], &1})
    missing = for e <- exp, not is_map_key(by_id, e["id"]), do: e["id"]

    bad =
      for e <- exp, r = by_id[e["id"]], r != nil, not same?(e, r), do: e["id"]

    order_ok = Enum.map(got, & &1["id"]) == for(e <- exp, is_map_key(by_id, e["id"]), do: e["id"])
    mism = length(missing) + length(bad) + if(order_ok, do: 0, else: 1)
    matched = length(exp) - length(missing) - length(bad)
    %{matched: matched, missing: missing, payload_diff: bad, order_ok: order_ok, mismatches: mism}
  end

  defp same?(e, r) do
    e["type"] == r["type"] and e["node"] == r["node"] and norm(e["payload"]) == norm(r["payload"])
  end

  defp norm(p) when is_map(p), do: p |> Jason.encode!() |> Jason.decode!()
  defp norm(p), do: p
end
