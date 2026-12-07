defmodule Polianka.TopicLink.CopyCheckTest do
  # lane G: the hub copy of a topic is a prefix of the node's home store (recs.qnt CopyIsPrefix, CopyConverges)
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TopicLink.{CopyCheck, Replica}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    {:ok, hub: store(dir, "hub"), node: store(dir, "node")}
  end

  defp store(dir, tag) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"copy_#{tag}_#{System.unique_integer([:positive])}"
    opts = [path: Path.join(dir, tag <> ".db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts}, id: name)
    name
  end

  defp ev(seq, topic \\ "t", id \\ nil),
    do: %{
      "id" => id || "e#{seq}",
      "topic" => topic,
      "seq" => seq,
      "node" => "n1",
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"i" => seq}
    }

  defp put(store, evs), do: {:ok, _} = EventStore.append_raw(store, evs)

  defp env(hub, node) do
    me = self()

    %{
      store: hub,
      topic: "t",
      ask: fn q, args -> CopyCheck.answer(node, "t", q, args) end,
      heal: fn seq ->
        send(me, {:heal, seq})
        :ok
      end
    }
  end

  test "a prefix copy is the same, also when the node is ahead", %{hub: h, node: n} do
    put(n, Enum.map(1..12, &ev/1))
    put(h, Enum.map(1..10, &ev/1))
    assert {:ok, %{"state" => "same", "count" => 10, "upto" => 10, "home_seq" => 12}} = CopyCheck.check(env(h, n))
    assert CopyCheck.violations(n, h, "t") == []
  end

  test "an empty copy is the same", %{hub: h, node: n} do
    put(n, Enum.map(1..3, &ev/1))
    assert {:ok, %{"state" => "same", "count" => 0, "home_seq" => 3}} = CopyCheck.check(env(h, n))
    assert CopyCheck.violations(n, h, "t") == []
  end

  test "the monitor sees a hole and a wrong row", %{hub: h, node: n} do
    put(n, Enum.map(1..5, &ev/1))
    put(h, [ev(1), ev(2, "t", "bad2"), ev(4)])

    assert [%{"prop" => "CopyFromHome", "seq" => 2}, %{"prop" => "CopyIsPrefix", "seq" => 4, "want" => 3}] =
             CopyCheck.violations(n, h, "t")
  end

  test "a hole is filled from the node in place, then the copy is the same", %{hub: h, node: n} do
    put(n, Enum.map(1..10, &ev/1))
    put(h, Enum.map([1, 2, 3, 4, 6, 7, 9, 10], &ev/1))
    assert {:ok, %{"state" => "filled", "seqs" => [5, 8]}} = CopyCheck.check(env(h, n))
    assert {:ok, %{"state" => "same", "count" => 10}} = CopyCheck.check(env(h, n))
    assert CopyCheck.violations(n, h, "t") == []
    assert {:ok, evs} = EventStore.read(h, "t", 0, 20)
    assert Enum.map(evs, & &1["seq"]) == Enum.to_list(1..10)
    assert Enum.at(evs, 4)["payload"] == %{"i" => 5}
    # the writer's seq cache did not move back: the next event still lands after 10
    put(h, [ev(11)])
  end

  test "a wrong row heals from its seq", %{hub: h, node: n} do
    put(n, Enum.map(1..10, &ev/1))
    put(h, Enum.map(1..6, &ev/1) ++ [ev(7, "t", "other7")] ++ Enum.map(8..10, &ev/1))
    assert {:ok, %{"state" => "healed", "from_seq" => 7}} = CopyCheck.check(env(h, n))
    assert_received {:heal, 7}
  end

  test "hub rows past the node's head heal", %{hub: h, node: n} do
    put(n, Enum.map(1..5, &ev/1))
    put(h, Enum.map(1..5, &ev/1) ++ [ev(6, "t", "hub6")])
    assert {:ok, %{"state" => "healed", "from_seq" => 6}} = CopyCheck.check(env(h, n))
  end

  test "a hole whose id the hub holds elsewhere is degraded, not filled", %{hub: h, node: n} do
    put(n, Enum.map(1..4, &ev/1))
    put(h, [ev(1), ev(2), ev(4), ev(1, "elsewhere", "e3")])

    assert {:ok, %{"state" => "degraded", "seqs" => [], "dups" => [dup]}} = CopyCheck.check(env(h, n))
    assert dup == %{"seq" => 3, "id" => "e3", "held" => %{"topic" => "elsewhere", "seq" => 1}}
  end

  test "only differing blocks are compared, across block borders", %{hub: h, node: n} do
    last = CopyCheck.block() + 100
    put(n, Enum.map(1..last, &ev/1))
    put(h, Enum.map(Enum.to_list(1..last) -- [3, CopyCheck.block() + 50], &ev/1))
    assert {:ok, %{"state" => "filled", "seqs" => [3, s]}} = CopyCheck.check(env(h, n))
    assert s == CopyCheck.block() + 50
    assert {:ok, %{"state" => "same", "count" => ^last}} = CopyCheck.check(env(h, n))
    assert CopyCheck.violations(n, h, "t") == []
  end

  describe "issues" do
    # issues.md #3: the hub copy stopped with a gap while the link was up and nothing ever repaired it; a retried
    # command.result must not become a second row (CopyFromHome, CopyConverges, NoDupRows)
    test "#3 a gap in the copy with the link up is filled, a retried row adds nothing", %{hub: h, node: n} do
      put(n, Enum.map(1..20, &ev/1))
      put(h, Enum.map(Enum.to_list(1..20) -- [10], &ev/1))
      assert {:ok, %{"state" => "filled", "seqs" => [10]}} = CopyCheck.check(env(h, n))
      assert {:ok, %{"state" => "same", "count" => 20}} = CopyCheck.check(env(h, n))
      assert CopyCheck.violations(n, h, "t") == []
      # the sender retries rows the copy already holds: same ids, no new rows
      assert {:ok, _} = EventStore.append(h, "t", Enum.map(18..20, &Map.delete(ev(&1), "seq")), 10_000)
      put(n, [ev(21)])
      put(h, [ev(21)])
      assert {:ok, %{"state" => "same", "count" => 21}} = CopyCheck.check(env(h, n))
      assert CopyCheck.violations(n, h, "t") == []
      assert {:ok, evs} = EventStore.read(h, "t", 0, 50)
      assert length(evs) == length(Enum.uniq_by(evs, & &1["id"]))
    end

    # issues.md #7: claims landed in a hub-local table the home never had; the hub only copies, so a hub row the
    # home lacks is moved out of the copy and the home's row takes its place (CopyFromHome)
    test "#7 a hub-local row the home never had is moved out, then the copy is a prefix", %{hub: h, node: n} do
      put(n, Enum.map(1..6, &ev/1))
      put(h, Enum.map(1..3, &ev/1) ++ [ev(4, "t", "hub_claim")])
      env = %{env(h, n) | heal: fn seq -> Replica.heal(h, "t", seq) end}
      assert {:ok, %{"state" => "healed", "from_seq" => 4}} = CopyCheck.check(env)
      assert {:ok, %{"state" => "same", "count" => 3, "home_seq" => 6}} = CopyCheck.check(env)
      assert CopyCheck.violations(n, h, "t") == []
      assert {:ok, [%{"id" => "stray~hub_claim"}]} = EventStore.read(h, Replica.stray_topic("t"), 0, 10)
    end
  end

  test "a node that cannot answer is an error", %{hub: h, node: n} do
    put(h, [ev(1)])
    env = %{env(h, n) | ask: fn _, _ -> {:error, :node_down} end}
    assert {:error, :node_down} = CopyCheck.check(env)
  end

  test "repair: false reports holes and divergence and changes nothing", %{hub: h, node: n} do
    put(n, Enum.map(1..6, &ev/1))
    put(h, Enum.map([1, 2, 4], &ev/1))
    env = Map.put(env(h, n), :repair, false)
    assert {:ok, %{"state" => "holes", "seqs" => [3]}} = CopyCheck.check(env)
    put(h, [ev(5, "t", "other")])
    assert {:ok, %{"state" => "diverged", "from_seq" => 5}} = CopyCheck.check(env)
    refute_received {:heal, _}
    assert {:ok, evs} = EventStore.read(h, "t", 0, 10)
    assert Enum.map(evs, & &1["seq"]) == [1, 2, 4, 5]
  end

  test "a malformed node answer is an error", %{hub: h, node: n} do
    put(n, Enum.map(1..3, &ev/1))
    put(h, [ev(1), ev(3)])

    ask = fn
      "copy_sum", args -> CopyCheck.answer(n, "t", "copy_sum", args)
      _, _ -> {:ok, %{"what" => 1}}
    end

    assert {:error, "bad copy_ids answer" <> _} = CopyCheck.check(%{env(h, n) | ask: ask})
  end
end
