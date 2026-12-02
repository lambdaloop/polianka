defmodule Polianka.Edge.AccessIntentsTest do
  # An answered access card is written down before it is delivered and replayed when the topic's edge starts or its
  # jcode attaches: an answer given while the topic was detached (or cut off by an edge restart) is never lost.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.{AccessIntents, AccessWake, Answers}
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore
  alias Polianka.TestWait

  defmodule RecSession do
    @moduledoc false
    def answer(_sid, _text, _ref), do: exit(:noproc)
    def send_message(sid, text), do: send(Process.whereis(:access_intents_test), {:text, sid, text})
  end

  defmodule FakeEdge do
    @moduledoc false
    def loop(root) do
      receive do
        {:"$gen_call", from, {:root_for_answer, _topic}} ->
          GenServer.reply(from, root)
          loop(root)
      end
    end
  end

  # a root stand-in: takes the answer message and tells the test
  defp fake_root(test) do
    spawn(fn ->
      receive do
        {:"$gen_call", from, {:answer, ask, _text, ans, _ctx}} ->
          send(test, {:root_got, ask["id"], ans["option"]})
          GenServer.reply(from, :ok)
      end
    end)
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "aint_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    on_exit(fn -> File.rm_rf(dir) end)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"aint_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)
    topic = "t_intents_#{System.unique_integer([:positive])}"
    id = "a_intent_#{System.unique_integer([:positive])}"
    :ok = SessionTable.put(pid, %{"id" => "s1", "topic" => topic, "status" => "live", "role" => "thread"})

    ask = %{
      "id" => id,
      "irreversible_class" => "access",
      "access" => %{"session" => "s1", "add" => %{"write" => ["/c"]}}
    }

    {:ok, tab: tab, topic: topic, ask: ask, id: id}
  end

  defp st(c, edge),
    do: %{stab: c.tab, topic: c.topic, roots: %{}, io: %{}, hosts: %{}, o: [session: RecSession], server: edge}

  test "an intent walks pending, delivered, then one final state and the first final state wins", c do
    intent = %{
      "ask" => c.ask,
      "text" => "allowed",
      "a" => %{"option" => "allow"},
      "topic" => c.topic,
      "session" => "s1"
    }

    assert :ok = AccessIntents.record(intent)
    assert [%{"ask" => %{"id" => id}, "at" => at}] = AccessIntents.pending(c.topic)
    assert id == c.id and is_integer(at)
    assert AccessIntents.pending("another topic") == []
    assert AccessIntents.state(c.id) == "pending"
    assert :ok = AccessIntents.delivered(c.id)
    assert AccessIntents.state(c.id) == "delivered"
    assert [_] = AccessIntents.pending(c.topic)

    assert :ok = AccessIntents.settle(c.id, {:failed, "no such session"})
    assert AccessIntents.state(c.id) == "failed"
    assert %{"error" => "no such session", "settled_at" => at} = AccessIntents.get(c.id)
    assert is_integer(at)
    assert AccessIntents.pending(c.topic) == []

    # a late settle and a late delivered change nothing
    assert :ok = AccessIntents.settle(c.id, :applied)
    assert :ok = AccessIntents.delivered(c.id)
    assert AccessIntents.state(c.id) == "failed"
  end

  test "a settled intent older than a day is pruned on the next write", c do
    intent = %{"ask" => c.ask, "text" => "x", "a" => %{}, "topic" => c.topic, "session" => "s1"}
    :ok = AccessIntents.record(intent)
    :ok = AccessIntents.settle(c.id, :applied)
    assert AccessIntents.state(c.id) == "applied"

    old = Map.put(AccessIntents.get(c.id), "settled_at", System.os_time(:second) - 2 * 86_400)
    :ok = Polianka.Persist.put(:access_intents, AccessIntents.file(), %{c.id => old})
    :ok = AccessIntents.record(%{intent | "ask" => %{c.ask | "id" => c.id <> "_b"}})
    assert AccessIntents.state(c.id) == nil
    assert AccessIntents.state(c.id <> "_b") == "pending"
  end

  test "a stale intent wakes the session and manager once and is marked", c do
    me = self()
    hooks = %{note: fn sid, t -> send(me, {:note, sid, t}) end, manager: fn sid, t -> send(me, {:manager, sid, t}) end}
    :ok = AccessIntents.record(%{"ask" => c.ask, "text" => "x", "a" => %{}, "topic" => c.topic, "session" => "s1"})
    [%{"at" => at}] = AccessIntents.pending(c.topic)

    assert AccessWake.sweep(c.topic, Map.merge(hooks, %{now: at + 10, bound: 60})) == []
    assert AccessWake.sweep(c.topic, Map.merge(hooks, %{now: at + 61, bound: 60})) == [c.id]
    assert_received {:note, "s1", text}
    assert text =~ "hub_access_request with repair: true"
    assert_received {:manager, "s1", _}
    assert [%{"woken_at" => _}] = AccessIntents.pending(c.topic)

    assert AccessWake.sweep(c.topic, Map.merge(hooks, %{now: at + 500, bound: 60})) == []
    refute_received {:note, _, _}
    :ok = AccessIntents.settle(c.id, :applied)
  end

  test "an answer with no live root stays on disk and is applied by the replay once a root is live", c do
    Process.register(self(), :access_intents_test)
    a = %{"ask" => c.id, "option" => "allow", "ask_record" => c.ask}

    # the edge is up but the topic has no live root and none can start: the answer is held and written down
    no_root = spawn(fn -> FakeEdge.loop(nil) end)

    {reply, _st} = Answers.answer_ask(%{"session" => "s1", "actor" => "lili"}, a, st(c, no_root))
    assert reply["accepted"] == true
    TestWait.until(fn -> match?([_], AccessIntents.pending(c.topic)) end)

    assert [%{"text" => text, "session" => "s1"}] = AccessIntents.pending(c.topic)
    assert is_binary(text)
    refute_received {:text, _, _}

    # the edge restarted (nothing of the hold survives): the replay finds the intent and hands it to the new root
    TestWait.until(fn -> is_pid(:global.whereis_name({AccessIntents, c.id})) end)
    :global.unregister_name({AccessIntents, c.id})
    root = fake_root(self())
    live_edge = spawn(fn -> FakeEdge.loop(root) end)
    on_exit(fn -> Enum.each([no_root, live_edge, root], &Process.exit(&1, :kill)) end)
    assert Answers.replay_intents(st(c, live_edge)) == 1
    assert_receive {:root_got, id, "allow"}, 5_000
    assert id == c.id
    # the root took it: it waits for the edge to apply the grant, which settles it
    TestWait.until(fn -> AccessIntents.state(c.id) == "delivered" end)
  end

  test "an intent whose session is gone is settled failed by the replay", c do
    :ok =
      AccessIntents.record(%{"ask" => c.ask, "text" => "x", "a" => %{}, "topic" => c.topic, "session" => "gone"})

    assert Answers.replay_intents(st(c, nil)) == 0
    assert AccessIntents.pending(c.topic) == []
    assert AccessIntents.state(c.id) == "failed"
    assert AccessIntents.get(c.id)["error"] == "session gone"
  end
end
