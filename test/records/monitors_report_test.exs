defmodule Polianka.Records.MonitorsReportTest do
  @moduledoc "Lane I: a topic node's monitor counts reach the hub's monitors through the records link."
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Polianka.Records.{Link, Monitors, ReconcilerKit, Store}
  alias Polianka.Records.Monitors.Server
  alias Polianka.TopicLink.RecordsLink

  defmodule FakeLink do
    # stands in for Polianka.TopicNode.Link: answers asks as the hub would, through JSON like the wire
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, Map.new(opts)}

    def handle_call({:ask, q, args, _t}, _from, st) do
      args = args |> JSON.encode!() |> JSON.decode!()

      reply =
        case RecordsLink.serve(st.hub, st.topic, q, args) do
          {:ok, m} -> {:ok, m |> JSON.encode!() |> JSON.decode!()}
          e -> e
        end

      {:reply, reply, st}
    end
  end

  setup do
    Monitors.unwatch_all()
    hub = ReconcilerKit.start_store(:event_store)
    node = ReconcilerKit.start_store(:event_store)
    link = start_supervised!({FakeLink, hub: hub, topic: "t1"})
    rl = start_supervised!({Link, store: node, topic: "t1", link: link, every_ms: 3_600_000, name: nil})
    {:ok, hub: hub, node: node, rl: rl}
  end

  defp server(opts) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = Module.concat(__MODULE__, "S#{System.unique_integer([:positive])}")
    opts = Keyword.merge([name: name, log: false, first_ms: 3_600_000, slow_dir: nil], opts)
    start_supervised!({Server, opts}, id: name)
    name
  end

  defp row(r, prop), do: Enum.find(r.rows, &(&1.prop == prop))

  test "a violation on the node shows on the hub's row, and an unchanged pass pushes nothing", c do
    hub_srv = server(stores: [c.hub], report_store: c.hub, report_nodes: fn -> ["t1"] end)
    node_srv = server(stores: [c.node], home: :topic, report: "node:t1")

    # the node's own violation: a message the model got twice
    data = %{"effect_key" => "e1", "model_got" => 2}
    {:ok, _} = Store.request(c.node, "hub", "message", "m1", topic: "t1", owner: "node:t1", data: data)

    # hub pass: wants monitor:node:t1, the node has not reported yet
    r = Server.run_now(hub_srv)
    assert r.machines == []
    assert %{owner: "node:t1"} = Store.get(c.hub, "monitor", "node:t1", "wanted")

    assert %{pulled: 1} = Link.sync(c.rl)
    assert %{prop: "AtMostOnceToModel", count: 1} = row(Server.run_now(node_srv), "AtMostOnceToModel")

    assert %{state: "nonzero", data: %{"counts" => %{"AtMostOnceToModel" => 1}}} =
             Store.get(c.node, "monitor", "node:t1", "seen")

    assert %{pushed: 1} = Link.sync(c.rl)
    r = Server.run_now(hub_srv)
    assert [%{owner: "node:t1", counts: %{"AtMostOnceToModel" => 1}}] = r.machines
    assert "AtMostOnceToModel" in Monitors.nonzero(r)

    # the hub's own store holds no message: the count came from the node only, and only once
    assert row(r, "AtMostOnceToModel").count == 1

    # a second node pass with the same counts writes nothing new
    Server.run_now(node_srv)
    assert %{pulled: 0, pushed: 0} = Link.sync(c.rl)
  end

  test "a node checks only the kinds it is the home of", c do
    # a hub-home kind on the node is the hub's to check (no double count)
    {:ok, _} = Store.want(c.node, "hub", "release", "r1", owner: "machine:m1", data: %{"version" => "v2"})
    seen = %{seen_version: 1, state: "ok", reason: "installed", data: %{"installs" => %{"v2" => 2}}}
    {:ok, _} = Store.see(c.node, "machine:m1", "release", "r1", seen)
    assert %{count: 1} = row(Monitors.run(stores: [c.node]), "OneInstallEach")
    assert %{count: 0} = row(Monitors.run(stores: [c.node], home: :topic), "OneInstallEach")
  end
end
