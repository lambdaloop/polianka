defmodule Polianka.Latency.ProbeTest do
  @moduledoc """
  Streaming latency probe under load: LAT_SESSIONS sessions (default 30) each stream text and make one
  tool call a second for LAT_SECS seconds (default 4) through the real chain EdgeLink.Client -> websocket ->
  EdgeLink.Core -> EventStore -> Topic.Server -> PubSub. A subscriber stands in for the LiveView (the
  `:liveview` hop is marked by it, as TopicLive.handle_info does). p50 and p99 per hop go to
  var/parity/latency.jsonl (`LAT_OUT` overrides). Run longer with `LAT_SECS=60 mix test test/latency`.
  """
  use ExUnit.Case, async: false
  @moduletag :latency
  @moduletag timeout: 300_000

  alias Polianka.EdgeLink.{Client, Core}
  alias Polianka.EventStore
  alias Polianka.Latency
  alias Polianka.Topic.HostAuth
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    saved = Application.get_env(:polianka, Polianka.Topic)
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    :ok
  end

  test "per-hop latency of 30 streaming sessions stays bounded and is recorded" do
    n = String.to_integer(System.get_env("LAT_SESSIONS", "30"))
    secs = String.to_integer(System.get_env("LAT_SECS", "4"))
    dir = Fixtures.tmp_dir!("pe_lat")
    # Topic.Server only follows the default store channel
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

    cfg = Application.get_env(:polianka, Polianka.Topic) |> Keyword.put(:store_name, store)
    Application.put_env(:polianka, Polianka.Topic, cfg)
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "edge1"})
    HostAuth.reload()

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      HostAuth.reload()
    end)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    core = :"lat_core_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Core, name: core, store: store}, id: core)

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 30_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    cname = :"lat_cl_#{System.unique_integer([:positive])}"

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
    topics = for i <- 1..n, do: "lat-#{tag}-#{i}"

    for t <- topics do
      {:ok, _} = Polianka.Topic.ensure_started(t)
      Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)
    end

    Latency.reset()
    parent = self()
    stop_at = System.monotonic_time(:millisecond) + secs * 1_000

    pubs =
      for {t, i} <- Enum.with_index(topics) do
        Task.async(fn ->
          sid = "s#{i}"
          loop(cname, sid, t, stop_at, 0)
          send(parent, {:done, sid})
        end)
      end

    # the LiveView stand-in: marks :liveview for every event it is sent
    seen = drain(stop_at + 3_000, 0)
    Enum.each(pubs, &Task.await(&1, 60_000))
    rep = Latency.report()
    assert seen > 0

    out = System.get_env("LAT_OUT") || Path.expand("var/parity/latency.jsonl")
    Latency.dump(out, %{sessions: n, secs: secs, events_seen: seen})

    for hop <- [:client_pub, :core_recv, :commit, :fold, :pubsub, :liveview] do
      assert rep[hop].n > 0, "no samples for hop #{hop}: #{inspect(rep)}"
      assert rep[hop].p99_ms < 5_000, "hop #{hop} p99 #{rep[hop].p99_ms} ms: #{inspect(rep)}"
    end
  end

  test "per-hop latency of the direct path (Sink.Local, Topic.Writer) with the same load" do
    n = String.to_integer(System.get_env("LAT_SESSIONS", "30"))
    secs = String.to_integer(System.get_env("LAT_SECS", "4"))
    dir = Fixtures.tmp_dir!("pe_lat_direct")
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

    cfg = Application.get_env(:polianka, Polianka.Topic) |> Keyword.put(:store_name, store)
    Application.put_env(:polianka, Polianka.Topic, cfg)

    tag = System.unique_integer([:positive])
    topics = for i <- 1..n, do: "latd-#{tag}-#{i}"

    for t <- topics do
      {:ok, _} = Polianka.Topic.ensure_started(t)
      Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)
    end

    Latency.reset()
    parent = self()
    stop_at = System.monotonic_time(:millisecond) + secs * 1_000

    pubs =
      for {t, i} <- Enum.with_index(topics) do
        Task.async(fn ->
          direct_loop("s#{i}", t, stop_at, 0)
          send(parent, {:done, i})
        end)
      end

    seen = drain(stop_at + 3_000, 0)
    Enum.each(pubs, &Task.await(&1, 60_000))
    rep = Latency.report()
    assert seen > 0

    out = System.get_env("LAT_OUT") || Path.expand("var/parity/latency.jsonl")
    Latency.dump(out, %{path: "direct", sessions: n, secs: secs, events_seen: seen})

    for hop <- [:core_recv, :commit, :fold, :pubsub, :liveview] do
      assert rep[hop].n > 0, "no samples for hop #{hop}: #{inspect(rep)}"
      assert rep[hop].p99_ms < 5_000, "hop #{hop} p99 #{rep[hop].p99_ms} ms: #{inspect(rep)}"
    end
  end

  # the session's load: one durable event a second per session (text deltas go to PubSub, not the store)
  defp direct_loop(sid, topic, stop_at, k) do
    if System.monotonic_time(:millisecond) < stop_at do
      if rem(k, 20) == 0 do
        id = "#{sid}-#{k}-#{System.unique_integer([:positive])}"
        ev = %{"id" => id, "type" => "tool.call", "payload" => %{"name" => "bash", "n" => k}}
        {:ok, _} = Polianka.Events.Sink.Local.write(sid, topic, [ev])
      end

      Process.sleep(50)
      direct_loop(sid, topic, stop_at, k + 1)
    end
  end

  # one text delta every 50 ms, one tool call (a durable event) per second
  defp loop(c, sid, topic, stop_at, k) do
    if System.monotonic_time(:millisecond) < stop_at do
      Client.publish(c, sid, topic, %{"type" => "text_delta", "payload" => %{"text" => "tok#{k} "}})

      if rem(k, 20) == 0,
        do: Client.publish(c, sid, topic, %{"type" => "tool.call", "payload" => %{"name" => "bash", "n" => k}})

      Process.sleep(50)
      loop(c, sid, topic, stop_at, k + 1)
    end
  end

  defp drain(until_ms, n) do
    left = until_ms - System.monotonic_time(:millisecond)

    if left <= 0 do
      n
    else
      receive do
        {:events, evs} ->
          Latency.mark(:liveview, evs)
          drain(until_ms, n + length(evs))
      after
        min(left, 500) -> if(n > 0 and left < 2_500, do: n, else: drain(until_ms, n))
      end
    end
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
