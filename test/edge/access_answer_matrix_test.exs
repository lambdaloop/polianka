defmodule Polianka.Edge.AccessAnswerMatrixTest do
  # Every way an access card can be answered (Lili on the web, the manager by delegation, a human through the CLI)
  # against every state the session and its topic root can be in. In each cell the answer is written down once,
  # reaches the root's handler (never the session as plain text) or is refused with a reason, and is never lost:
  # a held answer is applied when a root attaches, and an answer whose session is gone is settled failed.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.{AccessIntents, Answers}
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore
  alias Polianka.TestWait

  defmodule RecSession do
    @moduledoc false
    # the session host stand-in: answering exits (session not reachable) and plain text is reported to the test
    def answer(_sid, _text, _ref), do: exit(:noproc)

    def send_message(sid, text) do
      if pid = Process.whereis(:access_matrix_test), do: send(pid, {:plain_text, sid, text})
      :ok
    end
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

  # a topic root stand-in: takes every answer, tells the test, replies with `reply`
  defp fake_root(test, reply) do
    spawn(fn -> root_loop(test, reply) end)
  end

  defp root_loop(test, reply) do
    receive do
      {:"$gen_call", from, {:answer, ask, _text, ans, _ctx}} ->
        send(test, {:root_got, ask["id"], ans["option"]})
        GenServer.reply(from, reply)
        root_loop(test, reply)
    end
  end

  # answer routes: who answers and how the answer arrives
  @routes [
    web: {%{"actor" => "lili"}, %{"actor" => "lili", "via" => "web"}},
    cli: {%{"actor" => "human"}, %{"actor" => "human", "via" => "cli"}},
    manager: {%{"actor" => "manager"}, %{"actor" => "manager", "via" => "delegation"}}
  ]

  setup do
    dir = Path.join(System.tmp_dir!(), "amatrix_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    on_exit(fn -> File.rm_rf(dir) end)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"amatrix_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)
    topic = "t_matrix_#{System.unique_integer([:positive])}"
    id = "a_matrix_#{System.unique_integer([:positive])}"

    ask = %{
      "id" => id,
      "irreversible_class" => "access",
      "access" => %{"session" => "s1", "add" => %{"write" => ["/c"]}}
    }

    me = self()
    on_exit(fn -> :global.unregister_name({AccessIntents, id}) end)
    {:ok, tab: tab, table: pid, topic: topic, ask: ask, id: id, me: me}
  end

  defp put_session(c, status),
    do: :ok = SessionTable.put(c.table, %{"id" => "s1", "topic" => c.topic, "status" => status, "role" => "thread"})

  defp st(c, root, edge),
    do: %{
      stab: c.tab,
      topic: c.topic,
      roots: if(root, do: %{c.topic => root}, else: %{}),
      io: %{},
      hosts: %{},
      o: [session: RecSession],
      server: edge
    }

  defp answer(c, route, st) do
    {call, args} = Keyword.fetch!(@routes, route)
    a = Map.merge(args, %{"ask" => c.id, "option" => "allow", "ask_record" => c.ask})
    Answers.answer_ask(Map.merge(call, %{"session" => "s1"}), a, st)
  end

  defp kill_on_exit(pids), do: on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

  for route <- [:web, :cli, :manager] do
    describe "answered by #{route}" do
      test "live root: the root gets the answer and the intent is delivered", c do
        Process.register(c.me, :access_matrix_test)
        put_session(c, "live")
        root = fake_root(c.me, :ok)
        kill_on_exit([root])

        {reply, _} = answer(c, unquote(route), st(c, root, nil))
        assert reply["accepted"] == true
        assert_receive {:root_got, id, "allow"}, 5_000
        assert id == c.id
        TestWait.until(fn -> AccessIntents.state(c.id) == "delivered" end)
        refute_received {:plain_text, _, _}
      end

      test "starting session: same as live", c do
        Process.register(c.me, :access_matrix_test)
        put_session(c, "starting")
        root = fake_root(c.me, :ok)
        kill_on_exit([root])

        {reply, _} = answer(c, unquote(route), st(c, root, nil))
        assert reply["accepted"] == true
        assert_receive {:root_got, _, "allow"}, 5_000
        TestWait.until(fn -> AccessIntents.state(c.id) == "delivered" end)
      end

      test "no root in the table but the edge can start one: the answer reaches it", c do
        Process.register(c.me, :access_matrix_test)
        put_session(c, "live")
        root = fake_root(c.me, :ok)
        edge = spawn(fn -> FakeEdge.loop(root) end)
        kill_on_exit([root, edge])

        {reply, _} = answer(c, unquote(route), st(c, nil, edge))
        assert reply["accepted"] == true
        assert_receive {:root_got, _, "allow"}, 5_000
        TestWait.until(fn -> AccessIntents.state(c.id) == "delivered" end)
        refute_received {:plain_text, _, _}
      end

      test "no root can start: the answer is kept, not sent as text, and a later attach applies it", c do
        Process.register(c.me, :access_matrix_test)
        put_session(c, "live")
        no_root = spawn(fn -> FakeEdge.loop(nil) end)

        {reply, _} = answer(c, unquote(route), st(c, nil, no_root))
        assert reply["accepted"] == true
        TestWait.until(fn -> match?([_], AccessIntents.pending(c.topic)) end)
        assert AccessIntents.state(c.id) == "pending"
        refute_received {:plain_text, _, _}
        refute_received {:root_got, _, _}

        TestWait.until(fn -> is_pid(:global.whereis_name({AccessIntents, c.id})) end)
        :global.unregister_name({AccessIntents, c.id})
        root = fake_root(c.me, :ok)
        live_edge = spawn(fn -> FakeEdge.loop(root) end)
        kill_on_exit([no_root, root, live_edge])

        assert Answers.replay_intents(st(c, nil, live_edge)) == 1
        assert_receive {:root_got, _, "allow"}, 5_000
        TestWait.until(fn -> AccessIntents.state(c.id) == "delivered" end)
      end

      test "root refuses the answer: the intent stays pending and is not marked delivered", c do
        Process.register(c.me, :access_matrix_test)
        put_session(c, "live")
        root = fake_root(c.me, {:error, :refused})
        kill_on_exit([root])

        {reply, _} = answer(c, unquote(route), st(c, root, nil))
        assert reply["accepted"] == true
        assert_receive {:root_got, _, "allow"}, 5_000
        assert AccessIntents.state(c.id) == "pending"
        refute_received {:plain_text, _, _}
      end

      test "stopped session: refused with a reason, nothing is written down", c do
        put_session(c, "stopped")
        {reply, _} = answer(c, unquote(route), st(c, nil, nil))
        assert reply["accepted"] != true
        assert inspect(reply) =~ "stopped"
        assert AccessIntents.state(c.id) == nil
      end

      test "unknown session: refused with a reason, nothing is written down", c do
        {reply, _} = answer(c, unquote(route), st(c, nil, nil))
        assert reply["accepted"] != true
        assert inspect(reply) =~ "unknown session"
        assert AccessIntents.state(c.id) == nil
      end

      test "session gone after the answer: the replay settles the intent failed with the reason", c do
        :ok =
          AccessIntents.record(%{
            "ask" => c.ask,
            "text" => "allowed",
            "a" => %{"option" => "allow"},
            "topic" => c.topic,
            "session" => "gone"
          })

        assert Answers.replay_intents(st(c, nil, nil)) == 0
        assert AccessIntents.state(c.id) == "failed"
        assert AccessIntents.get(c.id)["error"] == "session gone"
      end
    end
  end
end
