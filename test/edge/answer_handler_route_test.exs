defmodule Polianka.Edge.AnswerHandlerRouteTest do
  # An answer to an access or action ask must reach its handler (the topic root) even when the root is not live.
  # Before the fix, such an answer with no root fell back to plain text into the session, so the grant never applied.
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Polianka.Edge.Commands
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Restarts
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore
  alias Polianka.Tools.Hub.AccessRequests, as: HubTools

  defmodule RecSession do
    @moduledoc false
    # a session host stand-in: the answer call exits (session not reachable),
    # so the plain-text path is the only one left
    def answer(_sid, _text, _ref), do: exit(:noproc)

    def send_message(sid, text) do
      Process.put(:rec_send, [{sid, text} | Process.get(:rec_send, [])])
      :ok
    end

    def sent, do: Enum.reverse(Process.get(:rec_send, []))
  end

  defmodule FakeEdge do
    @moduledoc false
    # stands in for the edge process: answers root_for_answer with nil for the first `misses` calls, then `root`
    def loop(root, misses) do
      receive do
        {:"$gen_call", from, {:root_for_answer, _topic}} ->
          GenServer.reply(from, if(misses > 0, do: nil, else: root))
          loop(root, max(misses - 1, 0))
      end
    end
  end

  @access_ask %{
    "id" => "a_01m8thggsazzpyhr7nebnx97f3",
    "irreversible_class" => "access",
    "access" => %{"session" => "motobs", "add" => %{"write" => ["/c"]}, "proposed" => %{"write" => ["/a", "/c"]}}
  }

  describe "deliver_answer with no live root" do
    test "an access answer is not sent to the session as text" do
      log =
        capture_log(fn ->
          assert {:error, :no_root} =
                   Answers.deliver_answer(
                     RecSession,
                     %{"id" => "s1"},
                     nil,
                     @access_ask,
                     "allowed",
                     %{"option" => "allow"},
                     %{}
                   )
        end)

      assert RecSession.sent() == []
      assert log =~ "not delivered"
      assert log =~ @access_ask["id"]
    end

    test "an action answer is not sent to the session as text" do
      action_ask = Map.put(@access_ask, "irreversible_class", "action")

      capture_log(fn ->
        assert {:error, :no_root} =
                 Answers.deliver_answer(RecSession, %{"id" => "s1"}, nil, action_ask, "yes", %{"option" => "yes"}, %{})
      end)

      assert RecSession.sent() == []
    end

    test "an ordinary ask still reaches the session as text when the root is not live" do
      ask = %{"id" => "q_1", "call_id" => "c_1"}
      assert :ok = Answers.deliver_answer(RecSession, %{"id" => "s1"}, nil, ask, "hello", %{}, %{})
      assert RecSession.sent() == [{"s1", "hello"}]
    end
  end

  describe "hold_answer: an access answer waits for its topic's root" do
    test "the answer is delivered once the root is live, and never sent to the session as text" do
      test = self()
      root = spawn(fn -> Process.sleep(:infinity) end)
      edge = spawn(fn -> FakeEdge.loop(root, 2) end)
      on_exit(fn -> Process.exit(edge, :kill) end)
      deliver = fn pid -> send(test, {:delivered, pid}) end

      assert :ok = Answers.hold_answer(edge, "t", @access_ask, deliver, poll_ms: 10, max_ms: 5_000)
      assert_receive {:delivered, ^root}, 2_000
      assert RecSession.sent() == []
    end

    test "the hold gives up after max_ms when no root comes up" do
      test = self()
      edge = spawn(fn -> FakeEdge.loop(nil, 0) end)
      on_exit(fn -> Process.exit(edge, :kill) end)

      capture_log(fn ->
        Answers.hold_answer(edge, "t", @access_ask, fn _ -> send(test, :delivered) end, poll_ms: 10, max_ms: 50)
        Process.sleep(300)
      end)

      refute_received :delivered
    end
  end

  describe "Roots.root_for_answer" do
    setup do
      dir = Path.join(System.tmp_dir!(), "rfa_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      db = EdgeStore.open(Path.join(dir, "runtime.db"))
      on_exit(fn -> File.rm_rf(dir) end)
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"rfa_#{System.unique_integer([:positive])}"
      {:ok, pid} = SessionTable.start_link(table: tab, db: db)
      {:ok, tab: tab, pid: pid}
    end

    test "a live root answers with its pid", c do
      st = %{stab: c.tab, topic: "t", roots: %{"t" => self()}, io: %{}, hosts: %{}}
      assert {:reply, pid, ^st} = Roots.root_for_answer(st, "t", {self(), make_ref()})
      assert pid == self()
    end

    test "no live root and no manager row to start one from answers nil", c do
      st = %{stab: c.tab, topic: "t", roots: %{}, io: %{}, hosts: %{}}
      assert {:reply, nil, ^st} = Roots.root_for_answer(st, "t", {self(), make_ref()})
    end

    test "a manager row with no attached lease starts no root, so the answer gets nil", c do
      :ok = SessionTable.put(c.pid, %{"id" => "mgr", "topic" => "t", "status" => "idle", "role" => "manager"})
      st = %{stab: c.tab, topic: "t", roots: %{}, io: %{}, hosts: %{}}
      assert {:reply, nil, st2} = Roots.root_for_answer(st, "t", {self(), make_ref()})
      refute Map.has_key?(st2.io, {:root, "t"})
    end
  end

  describe "approved access grant replay" do
    setup do
      dir = Path.join(System.tmp_dir!(), "aah_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      db = EdgeStore.open(Path.join(dir, "runtime.db"))
      on_exit(fn -> File.rm_rf(dir) end)
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"aah_#{System.unique_integer([:positive])}"
      {:ok, pid} = SessionTable.start_link(table: tab, db: db)
      {:ok, tab: tab, pid: pid}
    end

    test "the allowed request lands in the session's stored access", c do
      :ok =
        SessionTable.put(c.pid, %{
          "id" => "s1",
          "topic" => "t",
          "status" => "idle",
          "role" => "session",
          "access" => %{"write" => ["/a"], "network" => false}
        })

      st = %{
        stab: c.tab,
        stab_pid: c.pid,
        inst: :no_such_inst,
        mirror: nil,
        roots: %{},
        o: %{publish: fn _, _, _ -> :ok end}
      }

      ans = %{"option" => "allow"}

      {:allow, proposed, _stext, _mtext} = HubTools.access_answer(@access_ask, ans)
      next = Restarts.fresh_next(st, "s1", @access_ask, ans, proposed)

      {reply, _st} =
        Commands.run("set_access", %{"internal" => true, "args" => %{"node" => "s1", "access" => next}}, st)

      assert reply["accepted"] == true
      assert Enum.sort(SessionTable.get(c.tab, "s1")["access"]["write"]) == ["/a", "/c"]
    end
  end
end
