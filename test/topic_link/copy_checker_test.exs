defmodule Polianka.TopicLink.CopyCheckerTest do
  # lane G: the hub's copy_check reconciler , driven through a fake hub that answers
  # `Hub.links/1`, `Hub.ask/5` (from the node store), `Hub.heal_from/3` and `Hub.fill/4`
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.Records.{Runner, Store}
  alias Polianka.TopicLink.{CopyCheck, CopyChecker, RecordsCopy, Replica}

  @moduletag :tmp_dir

  defmodule FakeHub do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, Map.new(opts)}

    def handle_call(:links, _from, st), do: {:reply, %{"t" => %{up: true}, "gone" => %{up: false}}, st}

    def handle_call({:ask, _topic, _q, _args, _timeout}, _from, %{no_cap: true} = st), do: {:reply, :no_cap, st}

    def handle_call({:ask, topic, q, args, _timeout}, _from, st),
      do: {:reply, CopyCheck.answer(st.node, topic, q, args), st}

    def handle_call({:heal_from, topic, seq}, _from, st) do
      send(st.test, {:heal, topic, seq})
      {:reply, :ok, st}
    end

    # the real hub fills through its copy owner; the fake fills its hub store the same way
    def handle_call({:fill, topic, evs, _timeout}, _from, st) do
      send(st.test, {:fill, topic, Enum.map(evs, & &1["seq"])})
      {:reply, Polianka.TopicLink.Replica.fill(st.hub, topic, evs), st}
    end
  end

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    {hub, node} = {store(dir, "hub"), store(dir, "node")}
    fake = start_supervised!({FakeHub, node: node, hub: hub, test: self()})
    {:ok, hub: hub, node: node, st: %{store: hub, hub: fake, every_ms: 600_000}}
  end

  defp store(dir, tag) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"checker_#{tag}_#{System.unique_integer([:positive])}"
    opts = [path: Path.join(dir, tag <> ".db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts}, id: name)
    name
  end

  defp ev(seq, id \\ nil),
    do: %{
      "id" => id || "e#{seq}",
      "topic" => "t",
      "seq" => seq,
      "node" => "n1",
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"i" => seq}
    }

  defp put(store, evs), do: {:ok, _} = EventStore.append_raw(store, evs)

  defp pass(st) do
    keys = CopyChecker.keys(st)

    for {_, topic} = key <- keys, into: %{} do
      {:ok, actual} = CopyChecker.fetch(key, st)
      {topic, CopyChecker.reconcile(Store.pair(st.store, "copy_check", topic), actual, st)}
    end
  end

  test "an old node without the ask cap is recorded, not a crash", %{
    hub: h,
    node: n,
    st: st,
    tmp_dir: _
  } do
    old = start_supervised!({FakeHub, node: n, hub: h, test: self(), no_cap: true}, id: :old_node)
    st = %{st | hub: old}
    put(n, Enum.map(1..3, &ev/1))
    put(h, Enum.map(1..3, &ev/1))

    assert %{"t" => {:error, "the node cannot answer copy checks (no ask cap)"}} = pass(st)

    assert {:error, :no_cap} = RecordsCopy.sync(%{store: h, topic: "t", ask: fn _, _ -> :no_cap end})
  end

  test "plants one record per linked topic and reports a prefix", %{hub: h, node: n, st: st} do
    put(n, Enum.map(1..5, &ev/1))
    put(h, Enum.map(1..4, &ev/1))

    assert %{"t" => {:ok, "prefix", %{"count" => 4, "home_seq" => 5, "mode" => "new"}}} = pass(st)
    assert %{owner: "hub", version: 1} = Store.get(h, "copy_check", "t", "wanted")
    # a topic that is not linked gets no record
    assert Store.get(h, "copy_check", "gone", "wanted") == nil
    # planting twice does not bump the version
    CopyChecker.keys(st)
    assert %{version: 1} = Store.get(h, "copy_check", "t", "wanted")
  end

  test "a diverged copy is healed and a hole filled, then confirmed", %{hub: h, node: n, st: st} do
    put(n, Enum.map(1..6, &ev/1))
    put(h, Enum.map([1, 2, 4, 5, 6], &ev/1))

    assert %{"t" => {:pending, "filled [3]", %{"seqs" => [3]}}} = pass(st)
    assert %{"t" => {:ok, "prefix", %{"count" => 6}}} = pass(st)

    put(h, [ev(7, "wrong")])
    put(n, [ev(7)])
    assert %{"t" => {:pending, "healed 7", _}} = pass(st)
    assert_received {:heal, "t", 7}
  end

  test "a recent holes result is filled on the next pass, not after every_ms", %{hub: h, node: n, st: st} do
    put(n, Enum.map(1..4, &ev/1))
    put(h, Enum.map([1, 2, 4], &ev/1))
    pair = fn -> Store.pair(h, "copy_check", "t") end
    CopyChecker.keys(st)

    data = %{"state" => "holes", "seqs" => [3], "checked_ms" => System.os_time(:millisecond), "mode" => "new"}
    {:ok, _} = Store.see(h, "hub", "copy_check", "t", seen_version: 1, state: "degraded", reason: "holes", data: data)
    assert {:pending, "filled [3]", _} = CopyChecker.reconcile(pair.(), nil, st)
    assert_received {:fill, "t", [3]}
  end

  test "a hole whose id the hub holds in another topic is explained and kept across passes", %{
    hub: h,
    node: n,
    st: st
  } do
    put(n, Enum.map(1..4, &ev/1))
    put(h, Enum.map([1, 2, 4], &ev/1))
    # the node's row 3 echoes a command the hub already holds (an id is unique per store)
    {:ok, _} = EventStore.append_raw(h, [%{ev(1, "e3") | "topic" => "_cmd:t"}])

    assert %{"t" => {:pending, "explained 1", %{"held" => 1, "explained" => [_] = ex}}} = pass(st)
    refute_received {:fill, _, _}
    seen(h, "pending", %{"explained" => ex})
    assert %{"t" => {:ok, "prefix, 1 held elsewhere", %{"held" => 1, "explained" => ^ex}}} = pass(st)
    # the same block, still the same: not compared again
    seen(h, "ok", %{"explained" => ex})
    assert %{"t" => {:ok, "prefix, 1 held elsewhere", _}} = pass(st)
    refute_received {:fill, _, _}
  end

  defp seen(h, state, data) do
    {:ok, _} = Store.see(h, "hub", "copy_check", "t", seen_version: 1, state: state, reason: "checked", data: data)
  end

  test "a recent result is not checked again", %{hub: h, node: n, st: st} do
    put(n, [ev(1)])
    put(h, [ev(1)])
    [key] = CopyChecker.keys(st)
    pair = Store.pair(h, "copy_check", "t")
    {:ok, "prefix", data} = CopyChecker.reconcile(pair, nil, st)
    {:ok, _} = Store.see(h, "hub", "copy_check", "t", seen_version: 1, state: "ok", reason: "prefix", data: data)
    assert {:ok, nil} = CopyChecker.fetch(key, st)
    assert :unchanged = CopyChecker.reconcile(Store.pair(h, "copy_check", "t"), nil, st)
  end

  test "a runner writes the seen copy_check record", %{hub: h, node: n, st: st} do
    put(n, Enum.map(1..3, &ev/1))
    put(h, Enum.map(1..3, &ev/1))

    start_supervised!(
      {Runner,
       store: h,
       owner: "hub",
       kinds: ["copy_check"],
       reconciler: CopyChecker,
       state: st,
       reader: "test:copy_check",
       pull_ms: 50,
       sweep_ms: 100}
    )

    Polianka.TestWait.until(fn -> ok_seen(Store.get(h, "copy_check", "t", "seen")) end)
    seen = Store.get(h, "copy_check", "t", "seen")
    assert %{state: "ok", seen_version: 1, data: %{"count" => 3, "home_seq" => 3, "hash" => "" <> _}} = seen
    # the records copy digest rides along (no topic-home records here)
    assert %{"state" => "same", "count" => 0} = seen.data["records"]
  end

  defp ok_seen(%{state: "ok"} = r), do: r
  defp ok_seen(_), do: nil

  # c14 s3 item 5: the CopyFromHome monitor must read nonzero when the hub copy holds rows the home lacks
  # (the fake hub's heal is a no-op, so the rows stay after it).
  test "a hub copy with rows the home lacks makes the CopyFromHome monitor nonzero", %{hub: h, node: n, st: st} do
    put(n, Enum.map(1..3, &ev/1))
    put(h, Enum.map(1..5, &ev/1))

    start_supervised!(
      {Runner,
       store: h,
       owner: "hub",
       kinds: ["copy_check"],
       reconciler: CopyChecker,
       state: st,
       reader: "test:copy_check_extra",
       pull_ms: 50,
       sweep_ms: 100}
    )

    Polianka.TestWait.until(fn -> Store.get(h, "copy_check", "t", "seen") end)
    assert CopyCheck.violations(n, h, "t") != []
    assert Polianka.Records.Monitors.check("CopyFromHome", Store.list(h)) != []
  end

  # CopyFromHome counts the rows after the heal, over the same copy_ids ask: a heal that set the hub rows aside
  # leaves 0 (the count before it is `set_aside`), a heal that did not take leaves them counted
  test "CopyFromHome is counted after the heal", %{hub: h, node: n} do
    put(n, Enum.map(1..3, &ev/1))
    put(h, Enum.map(1..3, &ev/1) ++ [ev(4, "x4"), ev(5, "x5")])
    ask = fn q, args -> CopyCheck.answer(n, "t", q, args) end
    real = fn seq -> Replica.heal(h, "t", seq) end
    noop = fn _seq -> :ok end

    assert {:ok, %{"state" => "healed", "from_seq" => 4, "extra" => 2, "set_aside" => 2}} =
             CopyCheck.check(%{store: h, topic: "t", ask: ask, heal: noop})

    assert {:ok, %{"state" => "healed", "from_seq" => 4, "extra" => 0, "set_aside" => 2}} =
             CopyCheck.check(%{store: h, topic: "t", ask: ask, heal: real})

    assert {:ok, [[1, "e1"], [2, "e2"], [3, "e3"]]} = CopyCheck.rows(h, "t", 0, 10)
  end
end
