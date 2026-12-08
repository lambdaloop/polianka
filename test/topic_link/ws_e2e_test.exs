defmodule Polianka.TopicLink.WsE2eTest do
  # the whole wire: the node's Link with its real websocket transport, a real Bandit server with the
  # /ws/topic plug, the real Hub. The topic is unknown to the hub (a topic created on a node).
  use ExUnit.Case, async: false

  alias Polianka.EventStore
  alias Polianka.TestWait
  alias Polianka.Topic.HostAuth
  alias Polianka.TopicLink.{Catalog, CopyCheck, Hub, Replica}
  alias Polianka.TopicNode.Link

  @moduletag :tmp_dir
  @topic "ws-e2e"

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "host1"})
    Polianka.Config.put_test(:topic_link_enabled, true)
    HostAuth.reload()

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      Polianka.Config.delete_test(:topic_link_enabled)
      HostAuth.reload()
    end)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    node = :"wse_node_#{System.unique_integer([:positive])}"
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hubstore = :"wse_hub_#{System.unique_integer([:positive])}"

    for {name, file} <- [{node, "topic.db"}, {hubstore, "hub.db"}] do
      start_supervised!(
        {EventStore, path: Path.join(dir, file), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )
    end

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"wse_hubproc_#{System.unique_integer([:positive])}"
    start_supervised!({Hub, name: hub, store: hubstore}, id: hub)

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.TopicSocket, [hub: hub, hello_timeout_ms: 2_000, idle_ms: 20_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    {:ok, node: node, hubstore: hubstore, hub: hub, port: port}
  end

  defp seed(store, n) do
    evs =
      for i <- 1..n,
          do: %{
            "id" => "e#{i}",
            "topic" => @topic,
            "ts" => "2026-12-01T10:00:00Z",
            "node" => "n",
            "type" => "post.created",
            "payload" => %{"i" => i}
          }

    {:ok, _} = EventStore.append(store, @topic, evs, 30_000)
  end

  defp start_link!(c, token) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"wse_link_#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      topic: @topic,
      home: "host1",
      store: c.node,
      transport_opts: [url: "ws://127.0.0.1:#{c.port}/ws/topic"],
      token: token,
      release: "r1",
      window_epoch: 0,
      backoff: {50, 200},
      pump_ms: 50
    ]

    start_supervised!({Link, opts}, id: name)
    name
  end

  test "a topic the hub never saw is adopted over a real websocket and its events replicate", c do
    seed(c.node, 300)
    link = start_link!(c, "tok1")
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 300 end, 20_000)

    assert %{"owner" => "topic_node", "home" => "host1"} = Catalog.get(c.hubstore, @topic)
    assert Hub.link(c.hub, @topic).up
    assert Link.state(link).phase == :synced
  end

  test "lane G over the real wire: the hub checks its copy against the node, the node reads its records", c do
    seed(c.node, 300)
    link = start_link!(c, "tok1")
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 300 end, 20_000)
    TestWait.until(fn -> Link.state(link).phase == :synced end, 5_000)

    env = %{
      store: c.hubstore,
      topic: @topic,
      ask: fn q, args -> Hub.ask(c.hub, @topic, q, args, 5_000) end,
      heal: fn seq -> Hub.heal_from(c.hub, @topic, seq) end
    }

    assert {:ok, %{"state" => "same", "count" => 300, "home_seq" => 300}} = Polianka.TopicLink.CopyCheck.check(env)
    # the hub's take wrote the topic's home record, the node reads it back
    assert {:ok, {[%{kind: "topic_home", id: @topic}], _cursor}} = Polianka.TopicLink.RecordsLink.since(link, @topic, 0)
  end

  # records-build STATE 7.1: the hub copy misses rows of the node (one of them an echo whose id the hub holds in
  # another topic); the check pulls the missing seqs over the link and the hub's copy owner fills them
  test "holes in the hub copy are pulled from the node over the wire and filled by the hub", c do
    seed(c.node, 300)
    {:ok, node_evs} = EventStore.read(c.node, @topic, 0, 300)
    node_evs = Enum.map(node_evs, &Map.drop(&1, ["rowid", "enc"]))
    holes = [50, 120, 121, 260]
    # the hub copy stops at 290 (the link sends the rest) and lacks the holes and 200; the topic lives on host1
    :ok = Catalog.put(c.hubstore, @topic, Catalog.moved_row("host1", 0, nil, nil))

    {:ok, _} =
      EventStore.append_raw(c.hubstore, Enum.reject(node_evs, &(&1["seq"] in [200 | holes] or &1["seq"] > 290)))

    echo = node_evs |> Enum.find(&(&1["seq"] == 200)) |> Map.merge(%{"topic" => "_cmd:" <> @topic, "seq" => 1})
    {:ok, _} = EventStore.append_raw(c.hubstore, [echo])

    link = start_link!(c, "tok1")
    TestWait.until(fn -> Replica.position(c.hubstore, @topic) == 300 end, 20_000)
    TestWait.until(fn -> Link.state(link).phase == :synced end, 5_000)

    env = %{
      store: c.hubstore,
      topic: @topic,
      ask: fn q, args -> Hub.ask(c.hub, @topic, q, args, 5_000) end,
      heal: fn seq -> flunk("no heal expected, got #{seq}") end,
      put: fn evs -> Hub.fill(c.hub, @topic, evs, 5_000) end
    }

    assert {:ok, %{"state" => "filled", "seqs" => ^holes}} = CopyCheck.check(env)
    assert {:ok, %{"state" => "explained", "held" => 1} = r} = CopyCheck.check(env)
    env = Map.put(env, :explained, r["explained"])
    assert {:ok, %{"state" => "same", "count" => 299, "held" => 1, "home_seq" => 300}} = CopyCheck.check(env)
    # a repeated fill is a no-op by seq
    assert {:ok, [], []} = Hub.fill(c.hub, @topic, Enum.filter(node_evs, &(&1["seq"] in holes)), 5_000)
    assert {:ok, evs} = EventStore.read(c.hubstore, @topic, 0, 400)
    assert Enum.map(evs, & &1["seq"]) == Enum.to_list(1..300) -- [200]
  end
end
