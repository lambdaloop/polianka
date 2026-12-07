defmodule Polianka.TopicLink.CopyCheckerTest do
  # lane G: the hub's copy_check reconciler (switch old / shadow / new), driven through a fake hub that answers
  # `Hub.links/1`, `Hub.ask/5` (from the node store), `Hub.heal_from/3` and `Hub.fill/4`
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.Records.{Runner, Shadow, Store, Switch}
  alias Polianka.TopicLink.{CopyCheck, CopyChecker, RecordsCopy}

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
    Shadow.reset("copy_check", "t")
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
      {:ok, mode} = CopyChecker.fetch(key, st)
      {topic, CopyChecker.reconcile(Store.pair(st.store, "copy_check", topic), mode, st)}
    end
  end

  test "an old node without the ask cap is recorded, not a crash (shadow and new)", %{
    hub: h,
    node: n,
    st: st,
    tmp_dir: _
  } do
    old = start_supervised!({FakeHub, node: n, hub: h, test: self(), no_cap: true}, id: :old_node)
    st = %{st | hub: old}
    put(n, Enum.map(1..3, &ev/1))
    put(h, Enum.map(1..3, &ev/1))

    for mode <- ~w(shadow new) do
      {:ok, _} = Switch.set(h, "hub", "copy_check", "t", mode)
      assert %{"t" => {:error, "the node cannot answer copy checks (no ask cap)"}} = pass(st)
    end

    assert {:error, :no_cap} = RecordsCopy.sync(%{store: h, topic: "t", ask: fn _, _ -> :no_cap end})
  end

  test "switch old: nothing is planted or checked", %{st: st} do
    assert CopyChecker.keys(st) == []
    assert Store.get(st.store, "copy_check", "t", "wanted") == nil
  end

  test "switch new: plants one record per linked topic and reports a prefix", %{hub: h, node: n, st: st} do
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "new")
    {:ok, _} = Switch.set(h, "hub", "copy_check", "gone", "new")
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

  test "switch new: a diverged copy is healed and a hole filled, then confirmed", %{hub: h, node: n, st: st} do
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "new")
    put(n, Enum.map(1..6, &ev/1))
    put(h, Enum.map([1, 2, 4, 5, 6], &ev/1))

    assert %{"t" => {:pending, "filled [3]", %{"seqs" => [3]}}} = pass(st)
    assert %{"t" => {:ok, "prefix", %{"count" => 6}}} = pass(st)

    put(h, [ev(7, "wrong")])
    put(n, [ev(7)])
    assert %{"t" => {:pending, "healed 7", _}} = pass(st)
    assert_received {:heal, "t", 7}
  end

  test "switch shadow: reports holes and divergence, writes nothing, and logs a shadow diff", %{
    hub: h,
    node: n,
    st: st
  } do
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "shadow")
    put(n, Enum.map(1..4, &ev/1))
    put(h, Enum.map([1, 2, 4], &ev/1))

    assert %{"t" => {:seen, "degraded", "holes", %{"seqs" => [3], "mode" => "shadow"}}} = pass(st)
    refute_received {:fill, _, _}
    assert {:ok, evs} = EventStore.read(h, "t", 0, 10)
    assert Enum.map(evs, & &1["seq"]) == [1, 2, 4]
    # the old path never checks, so a found hole is explained, not an unexplained diff
    assert %{differ: 0, explained: 1, same: 0} = Shadow.report("copy_check", "t")

    assert [%{explained: "the old path never checks the copy; the check found holes"}] =
             Shadow.report("copy_check", "t").last_diffs

    {:ok, [3], []} = Polianka.TopicLink.Replica.fill(h, "t", [ev(3)])
    put(h, [ev(5, "wrong")])
    put(n, [ev(5)])
    assert %{"t" => {:seen, "degraded", "diverged", _}} = pass(st)
    refute_received {:heal, _, _}
  end

  test "holes seen in shadow wait every_ms there, and are filled on the next pass in new", %{hub: h, node: n, st: st} do
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "shadow")
    put(n, Enum.map(1..4, &ev/1))
    put(h, Enum.map([1, 2, 4], &ev/1))
    pair = fn -> Store.pair(h, "copy_check", "t") end
    CopyChecker.keys(st)

    {:seen, "degraded", "holes", data} = CopyChecker.reconcile(pair.(), "shadow", st)
    {:ok, _} = Store.see(h, "hub", "copy_check", "t", seen_version: 1, state: "degraded", reason: "holes", data: data)
    # shadow: a recent holes result is not checked again (no copy_sum every runner pass)
    assert :unchanged = CopyChecker.reconcile(pair.(), "shadow", st)
    # new: the holes are filled now
    assert {:pending, "filled [3]", _} = CopyChecker.reconcile(pair.(), "new", st)
    assert_received {:fill, "t", [3]}
  end

  test "a hole whose id the hub holds in another topic is explained and kept across passes", %{
    hub: h,
    node: n,
    st: st
  } do
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "shadow")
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
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "new")
    put(n, [ev(1)])
    put(h, [ev(1)])
    [key] = CopyChecker.keys(st)
    pair = Store.pair(h, "copy_check", "t")
    {:ok, "prefix", data} = CopyChecker.reconcile(pair, "new", st)
    {:ok, _} = Store.see(h, "hub", "copy_check", "t", seen_version: 1, state: "ok", reason: "prefix", data: data)
    assert {:ok, "new"} = CopyChecker.fetch(key, st)
    assert :unchanged = CopyChecker.reconcile(Store.pair(h, "copy_check", "t"), "new", st)
  end

  test "a runner writes the seen copy_check record", %{hub: h, node: n, st: st} do
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "new")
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

    seen = wait(fn -> ok_seen(Store.get(h, "copy_check", "t", "seen")) end)
    assert %{state: "ok", seen_version: 1, data: %{"count" => 3, "home_seq" => 3, "hash" => "" <> _}} = seen
    # the records copy digest rides along (no topic-home records here)
    assert %{"state" => "same", "count" => 0} = seen.data["records"]
  end

  defp ok_seen(%{state: "ok"} = r), do: r
  defp ok_seen(_), do: nil

  defp wait(fun, n \\ 100) do
    case fun.() do
      nil when n > 0 ->
        Process.sleep(20)
        wait(fun, n - 1)

      v ->
        v
    end
  end

  test "shadow, flip to new, roll back to old, roll back off: only new repairs", %{hub: h, node: n, st: st} do
    on_exit(fn -> Polianka.Config.put_test(:records_rollback, false) end)
    put(n, Enum.map(1..6, &ev/1))
    put(h, Enum.map([1, 2, 4, 5, 6], &ev/1))

    # shadow: checks and logs the diff, repairs nothing
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "shadow")
    assert %{"t" => {:seen, "degraded", "holes", _}} = pass(st)
    # a found hole is explained: the window is clean once it has run its length
    assert Shadow.clean_for?("copy_check", "t", 60_000, System.system_time(:millisecond) + 60_000)
    {:ok, rows} = EventStore.read(h, "t", 0, 10)
    assert Enum.map(rows, & &1["seq"]) == [1, 2, 4, 5, 6]

    # new: repairs the hole
    {:ok, _} = Switch.set(h, "hub", "copy_check", "t", "new")
    assert %{"t" => {:pending, "filled [3]", _}} = pass(st)

    # rollback: every kind reads old; the checker plants nothing and leaves the copy alone
    Polianka.Config.put_test(:records_rollback, true)
    assert Switch.mode(h, "copy_check", "t") == "old"
    put(h, [ev(8)])
    assert CopyChecker.keys(st) == []
    assert CopyChecker.reconcile(Store.pair(h, "copy_check", "t"), {:ok, "old"}, st) == :unchanged
    refute_received {:heal, _, _}

    # rollback off: the stored mode (new) holds again and the extra row heals
    Polianka.Config.put_test(:records_rollback, false)
    assert Switch.mode(h, "copy_check", "t") == "new"
    assert %{"t" => {:pending, "healed 8", _}} = pass(st)
    assert_received {:heal, "t", 8}
  end
end
