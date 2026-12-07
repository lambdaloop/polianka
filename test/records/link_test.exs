defmodule Polianka.Records.LinkTest do
  # lane G (G6b): a topic node copies the hub records addressed to it and sends back the seen halves it writes
  use ExUnit.Case, async: false
  alias Polianka.Records.{Link, ReconcilerKit, Record, Store, Switch}
  alias Polianka.TopicLink.RecordsLink

  defmodule FakeLink do
    # stands in for Polianka.TopicNode.Link: answers asks as the hub would, through JSON like the wire
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, Map.new(opts)}
    def handle_call(:down, _from, st), do: {:reply, :ok, Map.put(st, :down, true)}

    def handle_call({:ask, _q, _args, _t}, _from, %{down: true} = st), do: {:reply, {:error, :down}, st}
    def handle_call({:ask, _q, _args, _t}, _from, %{no_cap: true} = st), do: {:reply, :no_cap, st}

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
    hub = ReconcilerKit.start_store(:event_store)
    node = ReconcilerKit.start_store(:event_store)
    link = start_supervised!({FakeLink, hub: hub, topic: "t1"})
    rl = start_supervised!({Link, store: node, topic: "t1", link: link, every_ms: 3_600_000, name: nil})
    {:ok, _} = Switch.set(node, "lili", "message", "t1", "shadow")
    {:ok, hub: hub, node: node, link: link, rl: rl}
  end

  test "pulls owned and topic-scoped records, nothing for other nodes, pulls a change once", c do
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{"who" => "a"})
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g2", topic: "t2", owner: "node:t2", data: %{"who" => "b"})

    {:ok, _} =
      Store.write(c.hub, "lili", [{:request, "message", "m1", %{topic: "t1", owner: "session:s1", data: %{"x" => 1}}}])

    {:ok, _} =
      Store.write(c.hub, "lili", [{:request, "message", "m2", %{topic: "t2", owner: "session:s2", data: %{}}}])

    assert %{pulled: 2, pushed: 0} = Link.sync(c.rl)
    assert %{writer: "hub", version: 1, data: %{"who" => "a"}} = Store.get(c.node, "grant", "g1", "wanted")
    assert %{writer: "lili", owner: "session:s1", data: %{"x" => 1}} = Store.get(c.node, "message", "m1", "request")
    assert Store.get(c.node, "grant", "g2", "wanted") == nil
    assert Store.get(c.node, "message", "m2", "request") == nil

    assert %{pulled: 0} = Link.sync(c.rl)

    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{"who" => "z"})
    assert %{pulled: 1} = Link.sync(c.rl)
    assert %{version: 2, data: %{"who" => "z"}} = Store.get(c.node, "grant", "g1", "wanted")
  end

  test "pushes the seen halves the node writes, once, and the copies settle", c do
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    assert %{pulled: 1} = Link.sync(c.rl)

    {:ok, _} = Store.see(c.node, "node:t1", "grant", "g1", seen_version: 1, state: "ok", reason: "granted")
    assert %{pushed: 1} = Link.sync(c.rl)
    assert %{writer: "node:t1", state: "ok", seen_version: 1} = Store.get(c.hub, "grant", "g1", "seen")

    # the hub's copy of the seen half comes back as owner-addressed and writes nothing; nothing is pushed twice
    assert %{pulled: 0, pushed: 0} = Link.sync(c.rl)
    assert %{pulled: 0, pushed: 0} = Link.sync(c.rl)
  end

  test "pages past a full page of other topics' rows", c do
    for i <- 1..520,
        do: {:ok, _} = Store.want(c.hub, "hub", "grant", "x#{i}", topic: "t9", owner: "node:t9", data: %{})

    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    assert %{pulled: 1} = Link.sync(c.rl)
  end

  test "link down or rollback: nothing moves, the cursor stays", c do
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    :ok = GenServer.call(c.link, :down)
    assert {:error, :down} = Link.sync(c.rl)
    assert Store.cursor(c.node, "records_link", "hub") == 0

    Polianka.Config.put_test(:records_rollback, true)
    on_exit(fn -> Polianka.Config.put_test(:records_rollback, false) end)
    assert {:error, :rollback} = Link.sync(c.rl)
  end

  test "every kind of the topic old: the link idles", c do
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    {:ok, _} = Switch.set(c.node, "lili", "message", "t1", "old")
    assert {:error, :old} = Link.sync(c.rl)
    assert Store.get(c.node, "grant", "g1", "wanted") == nil

    {:ok, _} = Switch.set(c.node, "lili", "message", "t1", "new")
    assert %{pulled: 1} = Link.sync(c.rl)
  end

  test "every kind old: the hub's switch record still reaches the node, then the full pull starts", c do
    # a fresh node: no switch record of its own, the topic's switches are stored at the hub
    node = ReconcilerKit.start_store(:event_store)
    rl = start_supervised!({Link, store: node, topic: "t1", link: c.link, every_ms: 3_600_000, name: nil}, id: :rl3)
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    {:ok, _} = Switch.set(c.hub, "lili", "message", "t1", "old")
    assert {:error, :old} = Link.sync(rl)
    assert Switch.old?(node, "message", "t1")
    assert Store.get(node, "grant", "g1", "wanted") == nil

    {:ok, _} = Switch.set(c.hub, "lili", "message", "t1", "shadow")
    assert %{pulled: _} = Link.sync(rl)
    assert Switch.shadow?(node, "message", "t1")
    assert %{data: %{}} = Store.get(node, "grant", "g1", "wanted")
  end

  test "a request the node finished is not undone by the sender's later cancel at the hub", c do
    {:ok, _} =
      Store.write(c.hub, "lili", [{:request, "message", "m1", %{topic: "t1", owner: "node:t1", data: %{}}}])

    assert %{pulled: 1} = Link.sync(c.rl)
    {:ok, _} = Store.advance(c.node, "node:t1", "message", "m1", "done", %{reason: "delivered"})
    {:ok, _} = Store.write(c.hub, "lili", [{:advance, "message", "m1", "cancelled", %{}}])

    Link.sync(c.rl)
    assert %{state: "done"} = Store.get(c.node, "message", "m1", "request")
  end

  test "a hub without the ask cap: nothing moves, no crash", c do
    no_cap = start_supervised!({FakeLink, hub: c.hub, topic: "t1", no_cap: true}, id: :no_cap)
    rl = start_supervised!({Link, store: c.node, topic: "t1", link: no_cap, every_ms: 3_600_000, name: nil}, id: :rl2)
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    assert {:error, :no_cap} = Link.sync(rl)
    assert Store.cursor(c.node, "records_link", "hub") == 0
    assert Process.alive?(rl)
  end

  test "the hub checks a pushed record against its pair", c do
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g1", topic: "t1", owner: "node:t1", data: %{})
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g2", topic: "t1", owner: "node:t2", data: %{})
    w1 = Record.to_map(Store.get(c.hub, "grant", "g1", "wanted"))

    seen =
      Map.merge(w1, %{
        "half" => "seen",
        "writer" => "node:t1",
        "seen_version" => 1,
        "state" => "ok",
        "reason" => "granted"
      })

    push = fn maps ->
      {:ok, ans} = RecordsLink.serve(c.hub, "t1", "records_push", %{"records" => maps})
      Map.new(ans["refused"], &{&1["ref"], &1["error"]})
    end

    # no wanted half, a wanted half another node owns, a seen version past the wanted one
    refused =
      push.([
        %{seen | "id" => "nope"},
        %{seen | "id" => "g2"},
        %{seen | "seen_version" => 2}
      ])

    assert refused["grant:nope:seen"] =~ "no_wanted"
    assert refused["grant:g2:seen"] =~ "not_owner"
    assert refused["grant:g1:seen"] =~ "seen_ahead"
    assert Store.get(c.hub, "grant", "g1", "seen") == nil

    # a request the sender cancelled on the hub is not moved back by the node
    {:ok, _} =
      Store.write(c.hub, "lili", [{:request, "message", "m1", %{topic: "t1", owner: "node:t1", data: %{}}}])

    req = Record.to_map(Store.get(c.hub, "message", "m1", "request"))
    {:ok, _} = Store.write(c.hub, "lili", [{:advance, "message", "m1", "cancelled", %{}}])

    running =
      Map.merge(req, %{"writer" => "node:t1", "state" => "running", "version" => req["version"] + 5})

    assert push.([running])["message:m1:request"] =~ "final"
    assert %{state: "cancelled"} = Store.get(c.hub, "message", "m1", "request")

    # a request keeps its sender as writer: the node may move one the hub holds, never make one up for a sender
    forged = Map.merge(req, %{"id" => "m9", "state" => "done"})
    assert push.([forged])["message:m9:request"] =~ "no_request"
    assert Store.get(c.hub, "message", "m9", "request") == nil
  end

  test "the hub refuses a pushed record the node does not own", c do
    {:ok, _} = Store.want(c.hub, "hub", "grant", "g2", topic: "t2", owner: "node:t2", data: %{})
    [r] = Store.list(c.hub, kind: "grant")
    seen = %{Polianka.Records.Record.to_map(r) | "half" => "seen", "writer" => "node:t1"}

    assert {:ok, %{"acked" => [], "refused" => [%{"ref" => "grant:g2:seen"}]}} =
             RecordsLink.serve(c.hub, "t1", "records_push", %{"records" => [seen]})
  end
end
