defmodule Polianka.Events.ParityTest do
  @moduledoc """
  Step 21 replay on real data: the events of a core.db copy (the scrubbed export of the copy) are written
  twice into one store, once over the link path (Client -> websocket -> Core -> EventStore: `direct_events`
  off) and once over the direct path (`Sink.Local` -> `Topic.Writer`: on). Per topic the rows must match in
  count, order, ids (modulo the run prefix), type and payload (modulo the sid stamp), and carry their edge as
  `node`. Zero mismatches is the gate. Never run on live data.

      PARITY_EVENTS=/path/events.scrubbed.jsonl PARITY_N=5000 \\
        mix test test/events/parity_test.exs --only real_copy

  The report line goes to var/parity/events.jsonl (`PARITY_EVENTS_OUT` overrides).
  """
  use ExUnit.Case, async: false
  @moduletag :real_copy
  @moduletag timeout: 600_000
  alias Polianka.EdgeLink.{Client, Core}
  alias Polianka.Events.Sink.Local
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.Topic.HostAuth
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  test "real events over the direct path write the same rows as over the link path" do
    src = System.get_env("PARITY_EVENTS") || flunk("PARITY_EVENTS: path of the scrubbed core.db copy export")
    n = String.to_integer(System.get_env("PARITY_N", "5000"))
    out = System.get_env("PARITY_EVENTS_OUT") || Path.expand("var/parity/events.jsonl")
    dir = Fixtures.tmp_dir!("pe_parity")
    store = Polianka.EventStore

    {:ok, _} =
      start_supervised(
        {EventStore,
         path: Path.join(dir, "core.db"),
         name: store,
         segment_ms: :off,
         disk_ms: :off,
         backup_hour: :off,
         lock_wait: 5_000},
        id: store
      )

    old = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old, :store_name, store))
    Application.put_env(:polianka, :ext_hosts, %{"tok1" => "edge1"})
    HostAuth.reload()

    on_exit(fn ->
      Application.put_env(:polianka, Polianka.Topic, old)
      Application.delete_env(:polianka, :ext_hosts)
      HostAuth.reload()
    end)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    core = :"par_core_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Core, name: core, store: store}, id: core)
    plug = {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 30_000]}
    {:ok, web} = Bandit.start_link(plug: plug, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    cname = :"par_cl_#{System.unique_integer([:positive])}"

    {:ok, cl} =
      Client.start_link(
        name: cname,
        url: "ws://127.0.0.1:#{port}/ws/edge",
        token: "tok1",
        edge: "edge1",
        db: Path.join(dir, "edge.db"),
        ping_ms: 1_000,
        dead_ms: 10_000
      )

    Process.unlink(cl)
    on_exit(fn -> if Process.alive?(cl), do: GenServer.stop(cl) end)
    until(fn -> Client.status(cname).up end)

    tag = System.unique_integer([:positive])
    events = src |> File.stream!() |> Stream.take(n) |> Enum.map(&Jason.decode!/1)

    for {row, i} <- Enum.with_index(events) do
      k = rem(i, 8)
      mk = fn p -> %{"id" => "#{p}-#{tag}-#{i}", "type" => row["type"], "payload" => row["payload"] || %{}} end
      {:ok, _} = Client.publish(cname, "off-s#{k}", "par-off-#{tag}-#{k}", mk.("off"))
      {:ok, _} = Local.write("on-s#{k}", "par-on-#{tag}-#{k}", [mk.("on")])
    end

    # Client.publish returns at the outbox ack: wait until core has committed everything
    until(fn -> committed(store, "off", tag) >= n end, 60_000)
    until(fn -> committed(store, "on", tag) >= n end, 60_000)

    edge = Polianka.Jcode.Daemon.edge_id()

    {mism, per_topic} =
      Enum.reduce(0..7, {0, []}, fn k, {m, acc} ->
        {d, line} = compare(store, tag, k, edge)
        {m + d, [line | acc]}
      end)

    File.mkdir_p!(Path.dirname(out))
    at = DateTime.to_iso8601(DateTime.utc_now())
    line = %{at: at, kind: "replay_on_off", events: n, mismatches: mism, topics: Enum.reverse(per_topic)}
    File.write!(out, Jason.encode!(line) <> "\n", [:append])
    IO.puts("replay of #{n} real events, direct_events off vs on: #{mism} mismatches over 8 topics")
    assert mism == 0
  end

  defp rows(store, mode, tag, k) do
    {:ok, rows} = Reader.read(store, "par-#{mode}-#{tag}-#{k}", 0, 100_000)
    rows
  end

  defp compare(store, tag, k, on_edge) do
    off = rows(store, "off", tag, k)
    on = rows(store, "on", tag, k)

    diffs =
      [{:count, length(off) != length(on)}] ++
        (off
         |> Enum.zip(on)
         |> Enum.flat_map(fn {a, b} ->
           [
             {:id, norm_id(a["id"]) != norm_id(b["id"])},
             {:type, a["type"] != b["type"]},
             {:payload, strip(a["payload"], "off-s#{k}") != strip(b["payload"], "on-s#{k}")},
             {:node, a["node"] != "edge1" or b["node"] != on_edge}
           ]
         end))

    bad = Enum.count(diffs, &elem(&1, 1))
    {bad, %{topic: k, off: length(off), on: length(on), mismatches: bad}}
  end

  defp norm_id(id), do: id |> String.replace(~r/^(off|on)-/, "")

  # the sid stamp is the one allowed difference, and it must be there
  defp strip(%{"sid" => sid} = p, sid), do: Map.delete(p, "sid")
  defp strip(p, _), do: Map.put(p, "sid", :missing_or_wrong)

  defp committed(store, mode, tag) do
    Enum.sum(for k <- 0..7, do: length(rows(store, mode, tag, k)))
  end

  defp until(f, ms \\ 10_000) do
    cond do
      f.() ->
        :ok

      ms <= 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        until(f, ms - 20)
    end
  end
end
