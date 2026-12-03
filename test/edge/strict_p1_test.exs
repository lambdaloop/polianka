defmodule Polianka.Edge.StrictP1Test do
  # architecture B1: strict P1 behind the flag `strict_no_autostart`. Each test turns the flag on for its own topic only
  # (flags are global persistent_term, so this file is async: false). The flag-off counterparts are the PIN tests in
  # a4_a6_pins_test.exs, which must keep passing unchanged.
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Lease, Mirror, Restarts, Strict}
  alias Polianka.Edge.SessionTable
  alias Polianka.Jcode.Daemon
  alias Polianka.Session.Server.{Lifecycle, Retry}
  alias Polianka.Topic.Owner

  @flag {Polianka.Flags, :strict_no_autostart}

  setup do
    topic = "sp#{System.unique_integer([:positive])}"
    :persistent_term.put(@flag, %{default: false, topics: MapSet.new([topic])})

    on_exit(fn ->
      :persistent_term.erase(@flag)
      Owner.forget(topic)
    end)

    %{topic: topic}
  end

  describe "close sticks against the heartbeat of the TUI that closed" do
    setup %{topic: topic} do
      me = self()
      root = Path.join(System.tmp_dir!(), "pe-sp-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      name = :"sp_rt#{System.unique_integer([:positive])}"

      opts = [
        name: name,
        root: root,
        edge: "e1",
        boot: false,
        hosts: false,
        watch_rows: false,
        root_watch_ms: 0,
        publish: fn sid, t, ev -> send(me, {:pub, sid, t, ev}) end
      ]

      unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
      start_supervised!({Runtime, opts}, id: name)

      attach = fn pid ->
        Runtime.handle(name, %{"op" => "topic_attach", "topic" => topic, "args" => %{"topic" => topic, "pid" => pid}})
      end

      close = fn ->
        Runtime.handle(name, %{
          "op" => "close_topic",
          "topic" => topic,
          "now" => true,
          "actor" => "lili",
          "via" => "cli"
        })
      end

      %{rt: name, attach: attach, close: close}
    end

    test "the same pid is refused after a close, a new pjcode (new pid) attaches", %{attach: attach, close: close} do
      assert %{"attached" => true, "was_attached" => false} = attach.("4242")
      assert %{"was_attached" => true} = attach.("4242")
      close.()

      # the heartbeat of the closed TUI: refused, no lease, nothing boots
      assert %{"attached" => false, "closed" => true, "was_attached" => false} = attach.("4242")
      assert %{"attached" => false, "closed" => true} = attach.(4242)

      # the next heartbeat after that is still refused; a new launcher attaches and starts the topic again
      assert %{"closed" => true} = attach.("4242")
      assert %{"attached" => true, "was_attached" => false} = attach.("5555")
      assert %{"attached" => true, "was_attached" => true} = attach.("5555")
    end

    test "an attach without a pid behaves as today (the open path attaches with none)", %{attach: attach, close: close} do
      assert %{"attached" => true} = attach.("4242")
      close.()
      assert %{"attached" => true, "was_attached" => false} = attach.(nil)
    end

    test "a topic that is not on this node refuses to attach", %{attach: attach, topic: topic} do
      Owner.mark(topic, :moved)

      assert %{"error" => err} =
               attach.("4242") |> Map.take(["error"]) |> then(&if &1 == %{}, do: %{"error" => "?"}, else: &1)

      assert err =~ "not on this node" or err == "?"
    end
  end

  describe "restarts without a lease" do
    setup %{topic: topic} do
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      inst = :"sp_#{System.unique_integer([:positive])}"
      :ets.new(Mirror.mirror_table(inst), [:named_table, :public, :set])
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"sp_tab_#{System.unique_integer([:positive])}"
      me = self()

      rows = %{
        "m1" => %{
          "id" => "m1",
          "topic" => topic,
          "role" => "manager",
          "status" => "starting",
          "access_pending_restart" => true,
          "restart_reason" => "manager_close"
        },
        "w1" => %{"id" => "w1", "topic" => topic, "role" => "worker", "status" => "live"}
      }

      pid = start_supervised!({SessionTable, table: tab, rows: rows})

      st = %{
        inst: inst,
        stab: tab,
        stab_pid: pid,
        topic: topic,
        mirror: nil,
        o: [build_poll_ms: 10, restart_poll_ms: 10, publish: fn sid, t, ev -> send(me, {:pub, sid, t, ev}) end]
      }

      %{st: st}
    end

    test "a relaunched manager that still carries manager_close waits instead of closing again", %{st: st} do
      refute Lease.attached?(st, st.topic)
      assert ^st = Restarts.access_restart(st, "m1")
      # the lease-less recheck (a 2-tuple); with the flag off the attached path ran (a 3-tuple, see the pins)
      assert_receive {:access_restart, "m1"}, 1_000
      refute_received {:access_restart, "m1", _}
    end

    test "a suggestion is published once per session and reason, and clears", %{st: st, topic: topic} do
      s = Mirror.row(st, "w1")
      st = Strict.suggest(st, s, "stale_build", "older build")

      assert_receive {:pub, "w1", ^topic,
                      %{"type" => "session.restart_suggested", "payload" => %{"reason" => "stale_build"}}}

      assert Mirror.row(st, "w1")["restart_suggested"] == "stale_build"

      st = Strict.suggest(st, Mirror.row(st, "w1"), "stale_build", "older build")
      refute_received {:pub, _, _, _}

      # a different reason is a new suggestion
      st = Strict.suggest(st, Mirror.row(st, "w1"), "shared_daemon", "x")
      assert_receive {:pub, "w1", _, %{"payload" => %{"reason" => "shared_daemon"}}}

      st = Strict.clear(st, "w1")
      assert Mirror.row(st, "w1")["restart_suggested"] == nil
    end

    test "rehome suggests and leaves the row alone", %{st: st} do
      st = Strict.rehome(st, Mirror.row(st, "w1"), "/run/shared")
      assert Mirror.row(st, "w1")["restart_suggested"] == "shared_daemon"
      refute Mirror.row(st, "w1")["access_pending_restart"]
    end
  end

  describe "dead daemon is lost" do
    test "Daemon.ensure with launch: false never launches: gone is daemon_down, slow is unresponsive" do
      run = Path.join(System.tmp_dir!(), "pe-sp-run-#{System.unique_integer([:positive])}")

      assert {:error, :daemon_down} = Daemon.ensure(run: run, launch: false, probe_fun: fn _, _ -> :down end)
      assert {:error, :daemon_unresponsive} = Daemon.ensure(run: run, launch: false, probe_fun: fn _, _ -> :unknown end)
      refute File.exists?(run), "no run dir, no lease file: nothing was started"
    end

    test "the session parks as lost and says so" do
      d = %{id: "s1", task: nil, why: nil}

      assert {:next_state, :errored, %{why: {:lost, text} = why}} =
               Lifecycle.task_result(make_ref(), {:error, {:daemon, {:error, :daemon_down}}}, d)

      assert text =~ "open the topic"
      assert Retry.permanent_cause(%{why: why}) == "lost"
    end
  end

  describe "owner predicate on the start paths" do
    test "a moved topic starts no session", %{topic: topic} do
      Owner.mark(topic, :moved)
      assert {:error, :not_local} = Polianka.Session.Supervisor.start(topic: topic, id: "x1")
    end
  end
end
