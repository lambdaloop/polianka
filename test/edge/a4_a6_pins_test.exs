defmodule Polianka.Edge.A4A6PinsTest do
  # architecture B0: pins today's behaviour of the two paths that start work without a human asking. Each test says
  # what it pins; B1 flips them behind the flag `strict_no_autostart` (a dead daemon becomes `lost`, a close sticks).
  # These tests are the flag-OFF behaviour and must keep passing unchanged while the flag is off; the flag-on
  # counterparts are in strict_p1_test.exs.
  #
  #   A4  a session whose daemon died is relaunched by the session process itself (H.ensure), with no topic lease
  #   A5  a heartbeat `topic_attach` right after `close_topic` re-attaches the topic (the manager comes back in ~5 s)
  #   A6  the periodic timers (root_watch rehome and respec, stale-build restarts) start only with a lease, except
  #       the `manager_close` restart (restarts.ex:43), which fires without one
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Lease, Mirror, Restarts}

  @root Path.expand("../..", __DIR__)

  describe "A4 dead daemon" do
    test "PIN (flag off; strict_p1_test.exs has the flag-on side): connect calls H.ensure and never looks at the topic lease" do
      connect = File.read!(Path.join(@root, "lib/polianka/session/server/connect.ex"))
      assert connect =~ "DaemonGuard.ensure(", "the session process relaunches a dead daemon itself"
      refute connect =~ "Lease", "and its connect path has no lease check"

      # the guard (topic node daemon) only serialises the relaunch; without a guard it is H.ensure as before
      guard = File.read!(Path.join(@root, "lib/polianka/session/server/daemon_guard.ex"))
      assert guard =~ "&Polianka.Harness.H.ensure/1"
      refute guard =~ "Lease"

      daemon = File.read!(Path.join(@root, "lib/polianka/jcode/daemon.ex"))

      refute daemon =~ ~r/Edge\.Runtime\.Lease/,
             "Daemon.ensure never asks the topic lease (its with_lease is a run-dir lock)"
    end
  end

  describe "A5 heartbeat after close" do
    setup do
      me = self()
      root = Path.join(System.tmp_dir!(), "pe-a5-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      name = :"a5_rt#{System.unique_integer([:positive])}"

      opts = [
        name: name,
        root: root,
        edge: "e1",
        boot: false,
        hosts: false,
        watch_rows: false,
        root_watch_ms: 0,
        publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
      ]

      unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
      start_supervised!({Runtime, opts}, id: name)
      %{rt: name}
    end

    test "PIN (flag off; strict_p1_test.exs has the flag-on side): a close does not stick against the next heartbeat",
         %{rt: rt} do
      attach = fn -> Runtime.handle(rt, %{"op" => "topic_attach", "topic" => "t1", "pid" => 4242}) end

      assert %{"attached" => true, "was_attached" => false} = attach.()
      assert %{"was_attached" => true} = attach.()

      Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "now" => true, "actor" => "lili", "via" => "cli"})

      # the heartbeat of the TUI that was just closed (polianka-leave sends one every 5 s) attaches again, and
      # was_attached false is what makes the node boot the manager again
      assert %{"attached" => true, "was_attached" => false} = attach.()
    end
  end

  describe "A6 timers" do
    setup do
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      inst = :"a6_#{System.unique_integer([:positive])}"
      :ets.new(Mirror.mirror_table(inst), [:named_table, :public, :set])
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"a6_tab_#{System.unique_integer([:positive])}"

      rows = %{
        "m1" => %{
          "id" => "m1",
          "topic" => "t1",
          "role" => "manager",
          "status" => "starting",
          "access_pending_restart" => true,
          "restart_reason" => "manager_close"
        },
        "s1" => %{
          "id" => "s1",
          "topic" => "t1",
          "role" => "worker",
          "status" => "starting",
          "access_pending_restart" => true,
          "restart_reason" => "stale_build"
        }
      }

      start_supervised!({Polianka.Edge.SessionTable, table: tab, rows: rows})
      st = %{inst: inst, stab: tab, topic: "t1", o: [build_poll_ms: 10, restart_poll_ms: 10]}
      %{st: st}
    end

    test "PIN (flag off; strict_p1_test.exs has the flag-on side): a pending manager_close restart fires with no lease",
         %{st: st} do
      refute Lease.attached?(st, "t1")
      assert ^st = Restarts.access_restart(st, "m1")
      # not the lease-less recheck (a 2-tuple): the attached path ran, and a starting session is polled with a deadline
      assert_receive {:access_restart, "m1", _deadline}, 1_000
      refute_received {:access_restart, "m1"}
    end

    test "a pending stale_build restart waits for a lease (rechecks, starts nothing)", %{st: st} do
      refute Lease.attached?(st, "t1")
      assert ^st = Restarts.access_restart(st, "s1")
      assert_receive {:access_restart, "s1"}, 1_000
      refute_received {:access_restart, "s1", _}
    end

    test "root_watch rehome and respec do nothing for a topic with no lease", %{st: st} do
      assert ^st = Restarts.rehome_shared(st)
      assert ^st = Restarts.respec_live(st)
    end
  end
end
