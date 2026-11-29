defmodule Polianka.Root.OblTest do
  use ExUnit.Case, async: false
  alias Polianka.Root.{AuditScan, Obligations, PromptsRt, Server, Sweep, Text}

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    dir = Path.join(System.tmp_dir!(), "root-obl-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp start(dir, extra) do
    {:ok, pid} =
      Server.start_link(
        Keyword.merge(
          [
            topic: "t",
            root_sid: "mgr",
            dir: dir,
            sweep_ms: 3_600_000,
            group_wait_ms: 0,
            deliver: {Server, :no_deliver, []}
          ],
          extra
        )
      )

    Process.unlink(pid)
    pid
  end

  defp saved(dir) do
    if pid = Server.whereis("t"), do: Server.persist(pid)

    case Polianka.Persist.get(:root_state, Path.join(dir, "root.json")) do
      m when m == %{} -> %{"pending" => [], "obligations" => %{}}
      m -> m
    end
  end

  # the audit scan runs git under a repo lock: 5 s budget (TestWait) instead of 2 s, which flaked under load
  defp eventually(f), do: Polianka.TestWait.until(f)

  # ------------------------------------------------------------ obligations store

  describe "obligations writers" do
    test "waiting, satisfy, needs, ack, messages, forget" do
      t0 = 1_700_000_000_000
      st = Obligations.new() |> Obligations.declare_waiting("a", ["b", "c", "a"], t0)
      assert Obligations.waiting_on(st, "a") == ["b", "c"]
      assert Obligations.dependents(st, "b") == ["a"]
      {who, st} = Obligations.satisfy(st, "b")
      assert who == ["a"] and Obligations.waiting_on(st, "a") == ["c"]

      st = Obligations.note_needs(st, %{"session" => "k", "reason" => "blocked", "takeaway" => "need key"}, t0)
      assert st["needs"]["k"]["acked_at"] == nil
      st = Obligations.ack_manager(st, t0 + 1000)
      assert st["needs"]["k"]["acked_at"] == Text.iso(t0 + 1000)

      st = Obligations.note_message(st, "k", "hi   there", t0) |> Obligations.note_message("k", "again", t0)
      assert [%{"from" => "k", "text" => "again"}] = st["msgs"]
      st = Obligations.answered(st, "k")
      assert st["msgs"] == [] and st["needs"] == %{}

      st = Obligations.forget(st, "c")
      assert Obligations.waiting_on(st, "a") == []
    end
  end

  test "reports write needs; done satisfies waiters; root turn acks; view and manager card show it", %{dir: dir} do
    s = start(dir, [])
    :ok = Server.declare_waiting(s, "x", ["k"])
    :ok = Server.report(s, %{"session" => "k", "name" => "kid", "reason" => "blocked", "takeaway" => "need a token"})
    obl = saved(dir)["obligations"]
    assert obl["needs"]["k"]["reason"] == "blocked"

    :ok =
      Server.put_obligation_children(s, [
        %{"id" => "k", "name" => "kid", "status" => "idle"},
        %{"id" => "x", "name" => "ex", "status" => "idle"}
      ])

    v = Server.root_view(s, [])
    assert Enum.any?(v["obligations"], &(&1["owner"] == "k" and &1["owed_by"] == "mgr"))
    assert ["Who waits on whom:" | _] = v["obligation_lines"]
    assert PromptsRt.with_obligations(v, "mgr", "CARD") =~ "Who waits on whom:"
    assert PromptsRt.with_obligations(v, "k", "CARD") == "CARD"

    :ok = Server.turn_started(s, "mgr")
    assert saved(dir)["obligations"]["needs"]["k"]["acked_at"]

    :ok = Server.report(s, %{"session" => "k", "name" => "kid", "reason" => "done", "takeaway" => "ok"})
    obl = saved(dir)["obligations"]
    assert obl["needs"] == %{} and obl["waits"] == %{}

    :ok = Server.note_message(s, "x", "question?")
    assert [%{"from" => "x"}] = saved(dir)["obligations"]["msgs"]
    :ok = Server.answered(s, "x")
    assert saved(dir)["obligations"]["msgs"] == []
    GenServer.stop(s)
  end

  test "a child's failed-for-good turn records a need", %{dir: dir} do
    s = start(dir, [])
    Server.turn_ended(s, "k", %{"outcome" => "aborted", "name" => "kid", "last_text" => "gave up"})
    assert saved(dir)["obligations"]["needs"]["k"]["reason"] == "aborted"
    GenServer.stop(s)
  end

  # ------------------------------------------------------------ stuck proposals

  describe "stuck proposal sweep" do
    @now 1_700_000_000_000
    defp iso(ms_ago), do: Text.iso(@now - ms_ago)

    test "plan: cancelled card resolves, answered-but-not-started and old open resurface, fresh untouched" do
      props = [
        %{"id" => "p1", "state" => "open", "ask" => "a1", "node" => "mgr", "name" => "one", "created_at" => iso(1000)},
        %{"id" => "p2", "state" => "open", "ask" => "a2", "node" => "mgr", "name" => "two", "created_at" => iso(1000)},
        %{
          "id" => "p3",
          "state" => "open",
          "node" => "mgr",
          "name" => "three",
          "created_at" => iso(Sweep.open_stuck_ms() + 1)
        },
        %{"id" => "p4", "state" => "open", "node" => "mgr", "name" => "four", "created_at" => iso(1000)},
        %{"id" => "p5", "state" => "resolved", "ask" => "a1", "node" => "mgr", "created_at" => iso(10 * 86_400_000)}
      ]

      asks = [
        %{"id" => "a1", "status" => "cancelled"},
        %{"id" => "a2", "status" => "answered", "closed_at" => iso(Sweep.start_stuck_ms() + 1)}
      ]

      plan = Sweep.plan(props, asks, @now)

      assert [
               {:resolve, %{"id" => "p1"}, %{"outcome" => "cancelled", "by" => "system", "ask" => "a1"}},
               {:reopen, %{"id" => "p2"}, %{"id" => "a2"}},
               {:resurface, %{"id" => "p2"}, "proposal:p2:start", l2},
               {:resurface, %{"id" => "p3"}, "proposal:p3:open", _}
             ] = plan

      assert l2 =~ "Proposal two is stuck"
      assert l2 =~ "fresh Start card"
      assert [{:resolve, _, _}] = Sweep.plan(props, asks, @now, ["proposal:p2:start", "proposal:p3:open"])
    end

    test "plan: open build suggestions and other non-session proposals never nudge the manager" do
      old = iso(Sweep.open_stuck_ms() + 1)

      props = [
        %{"id" => "pr1", "kind" => "build_suggestion", "state" => "open", "node" => "s1", "created_at" => old},
        %{"id" => "pr2", "kind" => "rule", "state" => "open", "node" => "s1", "created_at" => old},
        %{"id" => "p9", "kind" => "session", "state" => "open", "node" => "mgr", "name" => "nine", "created_at" => old}
      ]

      assert [{:resurface, %{"id" => "p9"}, "proposal:p9:open", _}] = Sweep.plan(props, [], @now)
    end

    test "reopen copies the used-up Start card as a fresh open card linked to the proposal" do
      p = %{
        "id" => "p2",
        "node" => "mgr",
        "name" => "two",
        "version" => 3,
        "current_sha" => "abc",
        "body" => %{"task_md" => "x"}
      }

      old = %{
        "id" => "a2",
        "status" => "answered",
        "kind" => "question",
        "takeaway" => "Start two?",
        "irreversible_class" => "access",
        "access" => %{"op" => "start"},
        "options" => [%{"id" => "start"}, %{"id" => "cancel"}],
        "answer" => %{"option" => "start"},
        "closed_at" => "2020-01-01T00:00:00Z",
        "session" => "mgr"
      }

      {card, rev} = Sweep.reopen_events(p, old, "a_new", "2026-01-01T00:00:00Z")

      assert %{
               "id" => "a_new",
               "status" => "open",
               "reopened_from" => "a2",
               "proposal" => "p2",
               "irreversible_class" => "access",
               "access" => %{"op" => "start"},
               "takeaway" => "Start two?"
             } = card

      refute Map.has_key?(card, "answer")
      refute Map.has_key?(card, "closed_at")
      assert %{"proposal" => "p2", "version" => 3, "sha" => "abc", "ask" => "a_new"} = rev
    end

    test "reopened card becomes the proposal's ask in the projection" do
      evs = fn type, payload ->
        %{
          "id" => "e" <> Integer.to_string(System.unique_integer([:positive])),
          "type" => type,
          "topic" => "t",
          "node" => "mgr",
          "ts" => "2026-01-01T00:00:00Z",
          "received_at" => "2026-01-01T00:00:00Z",
          "payload" => payload
        }
      end

      p0 = %{
        "proposal" => "p2",
        "parent" => "mgr",
        "version" => 1,
        "sha" => "s1",
        "ask" => "a2",
        "name" => "two",
        "body" => %{}
      }

      st = Polianka.Projection.new() |> Polianka.Projection.apply(evs.("session.proposed", p0))
      p = Enum.find(Polianka.Projection.rows(st, "proposals"), &(&1["id"] == "p2"))

      {card, rev} =
        Sweep.reopen_events(
          p,
          %{"id" => "a2", "status" => "answered", "takeaway" => "Start two?"},
          "a_new",
          "2026-01-01T00:00:00Z"
        )

      st =
        st
        |> Polianka.Projection.apply(evs.("ask.created", card))
        |> Polianka.Projection.apply(evs.("session.proposal_revised", rev))

      p = Enum.find(Polianka.Projection.rows(st, "proposals"), &(&1["id"] == "p2"))
      assert p["ask"] == "a_new"
      assert p["version"] == 1
      assert Enum.find(Polianka.Projection.rows(st, "asks"), &(&1["id"] == "a_new"))["status"] == "open"
    end

    def proj_read(agent, table), do: Polianka.Projection.rows(Agent.get(agent, & &1.st), table)

    # applies the event to the projection; raises once (on the first session.proposal_revised) when asked
    def proj_emit(agent, type, node, payload) do
      Agent.update(agent, fn a -> %{a | emitted: a.emitted ++ [{type, payload}]} end)

      if type == "session.proposal_revised" and Agent.get_and_update(agent, &{&1.crash, %{&1 | crash: false}}),
        do: raise("crash between emits")

      ev = %{
        "id" => "e#{System.unique_integer([:positive])}",
        "type" => type,
        "topic" => "t",
        "node" => node,
        "ts" => "2026-01-01T00:00:00Z",
        "received_at" => "2026-01-01T00:00:00Z",
        "payload" => payload
      }

      Agent.update(agent, fn a -> %{a | st: Polianka.Projection.apply(a.st, ev)} end)
    end

    test "a crash between the reopen's two emits does not open a second Start card on the next sweep" do
      ev = fn type, payload ->
        %{
          "id" => "e#{System.unique_integer([:positive])}",
          "type" => type,
          "topic" => "t",
          "node" => "mgr",
          "ts" => "2020-01-01T00:00:00Z",
          "received_at" => "2020-01-01T00:00:00Z",
          "payload" => payload
        }
      end

      st =
        Polianka.Projection.new()
        |> Polianka.Projection.apply(
          ev.("ask.created", %{"id" => "a2", "node" => "mgr", "session" => "mgr", "takeaway" => "Start two?"})
        )
        |> Polianka.Projection.apply(
          ev.("session.proposed", %{
            "proposal" => "p2",
            "parent" => "mgr",
            "version" => 1,
            "sha" => "s1",
            "ask" => "a2",
            "name" => "two",
            "body" => %{}
          })
        )
        |> Polianka.Projection.apply(
          ev.("ask.answered", %{"ask" => "a2", "answer" => %{"option" => "start", "actor" => "human"}})
        )

      {:ok, agent} = Agent.start_link(fn -> %{st: st, emitted: [], crash: true} end)

      o = %{
        read: {__MODULE__, :proj_read, [agent]},
        emit: {__MODULE__, :proj_emit, [agent]},
        now: System.os_time(:millisecond)
      }

      assert_raise RuntimeError, fn -> Sweep.run(o, []) end
      Sweep.run(o, [])
      st = Agent.get(agent, & &1.st)
      open = for a <- Polianka.Projection.rows(st, "asks"), a["status"] == "open", do: a["id"]
      assert [card] = open
      assert card == Sweep.reopen_id(%{"id" => "p2"}, %{"id" => "a2"})
      assert Enum.find(Polianka.Projection.rows(st, "proposals"), &(&1["id"] == "p2"))["ask"] == card
      assert 1 == Enum.count(Agent.get(agent, & &1.emitted), &match?({"ask.created", _}, &1))
    end

    def read_rows(table),
      do:
        if(table == "proposals",
          do: [
            %{
              "id" => "p1",
              "state" => "open",
              "ask" => "a1",
              "node" => "mgr",
              "name" => "one",
              "created_at" => "2020-01-01T00:00:00.000Z"
            }
          ],
          else: [%{"id" => "a1", "status" => "answered", "closed_at" => "2020-01-01T00:00:00.000Z"}]
        )

    def emit(pid, type, node, payload), do: send(pid, {:emitted, type, node, payload})

    test "the :sweep timer surfaces a stuck proposal to the manager once", %{dir: dir} do
      s =
        start(dir,
          retry_ms: 3_600_000,
          ready: fn -> false end,
          proposals: %{read: {__MODULE__, :read_rows, []}, emit: {__MODULE__, :emit, [self()]}}
        )

      send(s, :sweep)
      eventually(fn -> Enum.any?(saved(dir)["pending"], &(&1["key"] == "proposal:p1:start")) end)
      send(s, :sweep)
      Process.sleep(100)
      assert saved(dir)["obligations"]["surfaced"]["proposal:p1:start"]
      assert Enum.count(saved(dir)["pending"], &(&1["key"] == "proposal:p1:start")) == 1
      assert_received {:emitted, "ask.created", "mgr", %{"reopened_from" => "a1", "status" => "open"}}
      assert_received {:emitted, "session.proposal_revised", "mgr", %{"proposal" => "p1"}}
      refute_received {:emitted, "ask.created", _, _}
      GenServer.stop(s)
    end
  end

  # ------------------------------------------------------------ audit card

  describe "tracked-code audit" do
    test "pure parts" do
      out = Enum.join([" M lib/a.ex", "?? new.txt", "R  b2.ex", "b.ex", " M dev/x.md", " M .pi/y"], <<0>>) <> <<0>>
      assert AuditScan.parse_status(out) == ["lib/a.ex", "new.txt", "b2.ex"]
      assert AuditScan.fresh(nil, ["a"]) == []
      assert AuditScan.fresh(["a"], ["a", "b"]) == ["b"]

      assert AuditScan.unauthorized(["lib/a.ex", "src/b.ex", "x.md"], [%{"write" => ["lib/"]}, %{"write" => ["*.md"]}]) ==
               ["src/b.ex"]

      a = AuditScan.ask(["src/b.ex"], [%{"id" => "k", "name" => "kid"}], "dev/guards/p.patch", "mgr", 1_700_000_000_000)
      assert a["session"] == "k" and a["kind"] == "review"
      assert Enum.map(a["options"], & &1["id"]) == ["keep", "revert", "worktree"]
      assert hd(a["options"])["label"] == "It's fine"
      assert AuditScan.ask(["x"], [], "p", "mgr", 1)["session"] == "mgr"
    end

    def sessions, do: [%{"id" => "k", "name" => "kid", "write" => ["allowed/"]}]

    test "a turn end opens the card for an out-of-access change in a git checkout", %{dir: dir} do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(repo, "allowed"))
      git = fn args -> {_, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) end
      {_, 0} = System.cmd("git", ["init", "-q", repo])
      git.(["config", "user.email", "t@t"])
      git.(["config", "user.name", "t"])
      File.write!(Path.join(repo, "code.ex"), "a\n")
      File.write!(Path.join(repo, "allowed/x.ex"), "a\n")
      git.(["add", "."])
      git.(["commit", "-qm", "init"])

      clock = :counters.new(1, [])
      :counters.put(clock, 1, 1_700_000_000_000)

      s =
        start(Path.join(dir, "st"),
          now: fn -> :counters.get(clock, 1) end,
          audit: %{repo: repo, sessions: {__MODULE__, :sessions, []}, emit: {__MODULE__, :emit, [self()]}}
        )

      # first scan only takes the snapshot
      Server.turn_ended(s, "k", %{"outcome" => "done"})
      eventually(fn -> Map.has_key?(saved(Path.join(dir, "st"))["obligations"], "audit_snapshot") end)
      refute_received {:emitted, _, _, _}

      File.write!(Path.join(repo, "code.ex"), "b\n")
      File.write!(Path.join(repo, "allowed/x.ex"), "b\n")
      :counters.add(clock, 1, 11_000)
      Server.turn_ended(s, "k", %{"outcome" => "done"})
      assert_receive {:emitted, "ask.created", "k", ask}, 5_000
      assert ask["audit"]["paths"] == ["code.ex"]
      assert File.read!(Path.join(repo, ask["audit"]["patch"])) =~ "+b"

      # throttled: a turn end within 10 s does not scan
      Server.turn_ended(s, "k", %{"outcome" => "done"})
      refute_receive {:emitted, _, _, _}, 300
      GenServer.stop(s)
    end

    test "a .pi/ edit in the main checkout opens no card, a real code edit still does", %{dir: dir} do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(repo, ".pi"))
      git = fn args -> {_, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) end
      {_, 0} = System.cmd("git", ["init", "-q", repo])
      git.(["config", "user.email", "t@t"])
      git.(["config", "user.name", "t"])
      File.write!(Path.join(repo, "code.ex"), "a\n")
      File.write!(Path.join(repo, ".pi/hub.json"), "{}\n")
      git.(["add", "."])
      git.(["commit", "-qm", "init"])

      clock = :counters.new(1, [])
      :counters.put(clock, 1, 1_700_000_000_000)

      s =
        start(Path.join(dir, "st"),
          now: fn -> :counters.get(clock, 1) end,
          audit: %{repo: repo, sessions: {__MODULE__, :sessions, []}, emit: {__MODULE__, :emit, [self()]}}
        )

      Server.turn_ended(s, "k", %{"outcome" => "done"})
      eventually(fn -> Map.has_key?(saved(Path.join(dir, "st"))["obligations"], "audit_snapshot") end)

      # tracked edit + new untracked file under .pi/: nothing to flag
      File.write!(Path.join(repo, ".pi/hub.json"), "{\"a\": 1}\n")
      File.mkdir_p!(Path.join(repo, ".pi/rt"))
      File.write!(Path.join(repo, ".pi/rt/state.json"), "{}\n")
      :counters.add(clock, 1, 11_000)
      Server.turn_ended(s, "k", %{"outcome" => "done"})
      refute_receive {:emitted, _, _, _}, 1_000
      assert git_status(repo) =~ ".pi/"

      # a real change next to it is still flagged, without any .pi path in the card
      File.write!(Path.join(repo, "code.ex"), "b\n")
      :counters.add(clock, 1, 11_000)
      Server.turn_ended(s, "k", %{"outcome" => "done"})
      assert_receive {:emitted, "ask.created", "k", ask}, 5_000
      assert ask["audit"]["paths"] == ["code.ex"]
      refute File.read!(Path.join(repo, ask["audit"]["patch"])) =~ ".pi/"
      GenServer.stop(s)
    end

    defp git_status(repo), do: elem(System.cmd("git", ["-C", repo, "status", "--porcelain"], stderr_to_stdout: true), 0)
  end

  describe "late conversion while away" do
    def away_asks(agent, "asks"), do: Agent.get(agent, & &1)
    def away_asks(_agent, _table), do: []
    def emit_to(pid, type, node, payload), do: send(pid, {:emitted, type, node, payload})

    defp ask(id, created_ms),
      do: %{
        "id" => id,
        "session" => "mgr",
        "status" => "open",
        "takeaway" => "q #{id}",
        "recommended" => "a",
        "options" => [%{"id" => "a", "label" => "A"}],
        "created_at" => DateTime.to_iso8601(DateTime.from_unix!(created_ms, :millisecond))
      }

    # the conversion task of the sweep before has reported back (one runs at a time)
    defp late_idle(s) do
      Polianka.TestWait.until(fn ->
        {:dictionary, d} = Process.info(s, :dictionary)
        not Keyword.has_key?(d, :late_running)
      end)
    end

    test "R13: an ask converts on a later sweep once 10 min old, exactly once, present or not", %{dir: dir} do
      t0 = 1_800_000_000_000
      clock = :atomics.new(1, [])
      :atomics.put(clock, 1, t0)
      {:ok, agent} = Agent.start_link(fn -> [] end)

      s =
        start(dir,
          now: fn -> :atomics.get(clock, 1) end,
          proposals: %{read: {__MODULE__, :away_asks, [agent]}, emit: {__MODULE__, :emit_to, [self()]}}
        )

      Server.put_view(s, %{"presence" => %{"present" => true}})
      Server.put_view(s, %{"presence" => %{"present" => false}})
      # created after the away transition
      Agent.update(agent, fn _ -> [ask("q1", t0 + 1_000)] end)
      send(s, :sweep)
      # the sweep reads the clock when it runs: wait for it before the clock moves
      _ = :sys.get_state(s)
      late_idle(s)
      refute_received {:emitted, "ask.answered", _, _}

      :atomics.put(clock, 1, t0 + 1_000 + 600_000)
      send(s, :sweep)
      assert_receive {:emitted, "ask.answered", "mgr", %{"ask" => "q1"}}, 2_000
      assert Process.alive?(s)
      # the read still shows it open (events not applied here): no second conversion
      late_idle(s)
      send(s, :sweep)
      Process.sleep(100)
      refute_received {:emitted, "ask.answered", _, _}
      late_idle(s)

      # R13: presence plays no part: present, an old ask still goes ahead
      Server.put_view(s, %{"presence" => %{"present" => true}})
      Agent.update(agent, fn _ -> [ask("q2", t0)] end)
      send(s, :sweep)
      assert_receive {:emitted, "ask.answered", "mgr", %{"ask" => "q2"}}, 2_000
      GenServer.stop(s)
    end
  end
end
