Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.HarnessV2Test do
  @moduledoc """
  Step 19 delivery guarantees on the v2 harness path (client_msg_id, wake_ack, tool_progress),
  against `FakeHarness` playing a daemon that grants the v2 caps.
  """
  use ExUnit.Case, async: false
  alias Polianka.Jcode.Daemon
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Session.Server.Connect
  alias Polianka.Session.Server.Msg
  alias Polianka.Test.FakeHarness

  setup do
    id = "hv-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-hv-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, v2: true)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, id: id, h: h, opts: [id: id, home: home, run: run, cwd: base, policy: %{}]}
  end

  defp wait(f, ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    _ =
      Stream.repeatedly(fn -> f.() end)
      |> Enum.find(fn v ->
        v ||
          (
            Process.sleep(20)
            System.monotonic_time(:millisecond) > deadline
          )
      end)

    f.() || flunk("timed out")
  end

  defp status(id) do
    Server.info(id).status
  catch
    _, _ -> nil
  end

  defp server_pid(id), do: GenServer.whereis(Server.via(id))
  defp sdata(id), do: :sys.get_state(Server.via(id)) |> elem(1)
  defp sends(h), do: reqs(h, "send_message")
  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)
  defp ids(h, r), do: reqs(h, r) |> Enum.map(& &1["client_msg_id"])

  defp boot(%{id: id, opts: opts}) do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
  end

  defp kill_and_wait(id) do
    pid = server_pid(id)
    Process.exit(pid, :kill)
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :idle end)
  end

  test "restart between accepted and injected: the daemon holds the input, it is not sent again and its injection settles it",
       %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "only once", cmd_id: "r1")
    wait(fn -> ids(h, "send_message") == ["r1"] end)
    wait(fn -> Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "r1" and is_integer(&1["accepted"]))) end)
    kill_and_wait(id)
    # the same daemon still has it: a reattach must not hand it over a second time (the replay seen at node restarts)
    Process.sleep(400)
    assert ids(h, "send_message") == ["r1"]
    assert Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "r1"))
    :ok = FakeHarness.push(h, %{"ev" => "message_injected", "client_msg_id" => "r1", "session_id" => "fake-1"})
    wait(fn -> sdata(id).inflight == [] end)
    assert ids(h, "send_message") == ["r1"]
  end

  test "a steer is acked under its command id: it settles and a reattach does not send it again", %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> length(reqs(h, "soft_interrupt")) == 1 end)
    assert [%{"client_id" => "st1", "client_msg_id" => "st1"}] = reqs(h, "soft_interrupt")
    wait(fn -> not Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "st1")) end)
    :ok = FakeHarness.drop_clients(h)
    Process.sleep(500)
    wait(fn -> status(id) in [:working, :idle] end)
    assert length(reqs(h, "soft_interrupt")) == 1
    refute Enum.any?(sends(h), &(&1["content"] =~ "go left"))
  end

  test "a steer jcode cancelled before injecting it goes back to the follow-ups and is sent once",
       %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    FakeHarness.no_inject(h, true)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> Enum.any?(sdata(id).steers, &(elem(&1, 0) == "st1")) end)

    cancelled = %{
      "ev" => "soft_interrupts_cancelled",
      "cancelled" => ["st1"],
      "not_queued" => [],
      "session_id" => "fake-1"
    }

    send(server_pid(id), {:jcode, nil, frame(cancelled)})
    wait(fn -> sdata(id).steers == [] end)
    assert [%{"text" => "go left"}] = :queue.to_list(sdata(id).follow_ups)
    # a second reply for the same id (one per client that asked) finds nothing: the input stays queued once
    send(server_pid(id), {:jcode, nil, frame(cancelled)})
    assert [_] = :queue.to_list(sdata(id).follow_ups)

    FakeHarness.no_inject(h, false)
    send(server_pid(id), {:jcode, nil, frame(%{"ev" => "turn_done", "session_id" => "fake-1"})})
    wait(fn -> Enum.any?(sends(h), &(&1["content"] =~ "go left")) end)
    Process.sleep(200)
    assert Enum.count(sends(h), &(&1["content"] =~ "go left")) == 1
  end

  test "a steer jcode injects just before the turn ends is not sent again as a follow-up", %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    FakeHarness.no_inject(h, true)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> Enum.any?(sdata(id).steers, &(elem(&1, 0) == "st1")) end)

    send(server_pid(id), {:jcode, nil, frame(%{"ev" => "turn_done", "session_id" => "fake-1"})})
    wait(fn -> status(id) == :idle end)
    # the steer stays listed until jcode answers: nothing is sent or queued behind it meanwhile
    assert [{"st1", _}] = sdata(id).steers
    assert sdata(id).steer_hold == true
    assert :queue.is_empty(sdata(id).follow_ups)

    send(
      server_pid(id),
      {:jcode, nil, frame(%{"ev" => "soft_interrupt_injected", "client_ids" => ["st1"], "session_id" => "fake-1"})}
    )

    wait(fn -> sdata(id).steers == [] end)
    refute sdata(id).steer_hold == true
    assert :queue.is_empty(sdata(id).follow_ups)
    refute Enum.any?(sends(h), &(&1["content"] =~ "go left"))
    assert length(reqs(h, "soft_interrupt")) == 1
  end

  test "a steer still queued at turn end holds new messages until jcode answers the cancel", %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    FakeHarness.no_inject(h, true)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> Enum.any?(sdata(id).steers, &(elem(&1, 0) == "st1")) end)

    send(server_pid(id), {:jcode, nil, frame(%{"ev" => "turn_done", "session_id" => "fake-1"})})
    wait(fn -> status(id) == :idle end)
    :ok = Server.send_message(id, "later", cmd_id: "st2", actor: "human")
    assert [%{"text" => "later"}] = :queue.to_list(sdata(id).follow_ups)
    refute Enum.any?(sends(h), &(&1["content"] =~ "later"))

    send(
      server_pid(id),
      {:jcode, nil,
       frame(%{
         "ev" => "soft_interrupts_cancelled",
         "cancelled" => ["st1"],
         "not_queued" => [],
         "session_id" => "fake-1"
       })}
    )

    wait(fn -> Enum.any?(sends(h), &(&1["content"] =~ "go left")) end)
    assert Enum.count(sends(h), &(&1["content"] =~ "go left")) == 1
    assert [{_, %{"text" => "later"}}] = sdata(id).steers
    refute Enum.any?(sends(h), &(&1["content"] =~ "later"))
  end

  test "when jcode never answers the steer cancel, the settle timer sends the queue and keeps the steer listed",
       %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    FakeHarness.no_inject(h, true)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> Enum.any?(sdata(id).steers, &(elem(&1, 0) == "st1")) end)

    send(server_pid(id), {:jcode, nil, frame(%{"ev" => "turn_done", "session_id" => "fake-1"})})
    wait(fn -> status(id) == :idle end)
    d = sdata(id)
    assert d.steer_hold == true

    assert {:next_state, :idle, d2} = Polianka.Session.Server.Timers.timeout(:steer_settle, :check, :idle, d)
    refute d2.steer_hold == true
    assert d2.steers == d.steers
    assert :queue.is_empty(d2.follow_ups)
  end

  test "a relaunched daemon holds no steers: the list is cleared, a reattach to the same daemon keeps it",
       %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> Enum.any?(sdata(id).steers, &(elem(&1, 0) == "st1")) end)
    d = sdata(id)
    assert [{"st1", _}] = d.steers
    # `how == :launched` is a fresh daemon: what was in flight is requeued (Connect.recover), so it is not a steer too
    assert Connect.settle_steers(d, :launched).steers == []
    assert Connect.settle_steers(d, :reused).steers == d.steers
  end

  test "a bare clear of the queue also takes the steers it cancelled out of the unacked list", %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hold on", cmd_id: "st0", actor: "human")
    wait(fn -> status(id) == :working end)
    FakeHarness.no_inject(h, true)
    :ok = Server.steer(id, "go left", cmd_id: "st1", actor: "human")
    wait(fn -> Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "st1")) end)
    :ok = Server.request(id, %{req: "cancel_soft_interrupts"})
    wait(fn -> sdata(id).steers == [] end)
    refute Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "st1"))
  end

  test "a session_closed discard sends the input again under a fresh id (jcode drops a repeated id as a duplicate)",
       %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "lost otherwise", cmd_id: "sc1")
    wait(fn -> Enum.any?(sdata(id).inflight, &is_integer(&1["accepted"])) end)

    :ok =
      FakeHarness.push(h, %{
        "ev" => "message_discarded",
        "client_msg_id" => "sc1",
        "reason" => "session_closed",
        "session_id" => "fake-1"
      })

    wait(fn -> not Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "sc1")) end)
    FakeHarness.no_inject(h, false)
    send(server_pid(id), {:jcode, nil, frame(%{"ev" => "turn_done", "session_id" => "fake-1"})})
    wait(fn -> "sc1~1" in ids(h, "send_message") end)
    wait(fn -> FakeHarness.injected(h) == ["sc1~1"] end)
  end

  test "an accepted input keeps its wire id when its daemon was relaunched", %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "old daemon held it", cmd_id: "rl1")
    wait(fn -> Enum.any?(sdata(id).inflight, &is_integer(&1["accepted"])) end)
    d = sdata(id)
    # what Connect.recover does after a daemon relaunch (`how == :launched`): the new daemon either remembers the id
    # (answers duplicate) or accepts it once, so the id stays and no resend counter moves
    d2 = Msg.requeue_inputs(d, :launched)
    assert [%{"cmd_id" => "rl1", "recovered" => true} = m] = :queue.to_list(d2.follow_ups)
    refute Map.has_key?(m, "resend")
    refute Map.has_key?(m, "accepted")
    assert d2.inflight == []
  end

  test "after a daemon relaunch an input accepted long ago is not sent again", %{id: id} = c do
    boot(c)
    now = System.system_time(:millisecond)
    old = %{"cmd_id" => "old1", "text" => "from an hour ago", "accepted" => 1, "accepted_at" => now - 3_600_000}
    new = %{"cmd_id" => "new1", "text" => "just accepted", "accepted" => 1, "accepted_at" => now}
    d = %{sdata(id) | inflight: [old, new]}

    relaunched = Msg.requeue_inputs(d, :launched)
    assert ["new1"] = for(%{"cmd_id" => cid} <- :queue.to_list(relaunched.follow_ups), do: cid)
    assert relaunched.inflight == []
  end

  test "after a daemon relaunch an input the old daemon injected is not sent again", %{id: id} = c do
    boot(c)

    d = %{
      sdata(id)
      | inflight: [%{"cmd_id" => "inj1", "text" => "injected"}, %{"cmd_id" => "nyi1", "text" => "not yet"}]
    }

    relaunched = Msg.requeue_inputs(d, :launched, false, MapSet.new(["inj1"]))
    assert [%{"cmd_id" => "nyi1", "resend" => 1}] = :queue.to_list(relaunched.follow_ups)
    assert relaunched.inflight == []
    # a reattach to the same daemon keeps both inputs: the delivered set is only read on a relaunch
    reattached = Msg.requeue_inputs(d, :reattached, false, MapSet.new(["inj1"]))
    assert ["inj1", "nyi1"] = for(%{"cmd_id" => c} <- :queue.to_list(reattached.follow_ups), do: c)
  end

  test "the connect read finds the in-flight inputs the event store marks injected", %{id: id} = c do
    boot(c)
    dir = Path.join(System.tmp_dir!(), "pe-rd-#{id}")
    File.mkdir_p!(dir)
    store = :hv_read_store

    start_supervised!(
      {Polianka.EventStore,
       [path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off]}
    )

    prev = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(prev || [], :store_name, store))

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)

      File.rm_rf(dir)
    end)

    topic = "rd-#{System.unique_integer([:positive])}"
    at = "2026-11-28T00:00:00Z"

    ev = fn cid, how ->
      %{
        "node" => id,
        "ts" => at,
        "type" => "input.delivered",
        "id" => "input.delivered:#{how}:#{cid}",
        "payload" => %{"node" => id, "cmd_id" => cid, "how" => how, "at" => at}
      }
    end

    {:ok, _} = Polianka.EventStore.append(store, topic, [ev.("inj1", "injected"), ev.("q1", "queued")])
    assert Connect.delivered_cmds(%{topic: topic, inflight_cmds: ["inj1", "q1", "other"]}) == MapSet.new(["inj1"])
    assert Connect.delivered_cmds(%{topic: topic, inflight_cmds: []}) == MapSet.new()
  end

  test "after a daemon relaunch an input the old daemon may have seen but we never saw accepted gets a fresh id",
       %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "maybe seen", cmd_id: "ul1")
    wait(fn -> Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "ul1")) or FakeHarness.injected(h) != [] end)
    d = %{sdata(id) | inflight: [%{"cmd_id" => "ul1", "text" => "maybe seen"}]}
    relaunched = Msg.requeue_inputs(d, :launched)
    assert [%{"cmd_id" => "ul1", "resend" => 1}] = :queue.to_list(relaunched.follow_ups)
    # a reattach to the same daemon keeps the id: the daemon dedupes it
    reattached = Msg.requeue_inputs(d, :reattached)
    assert [%{"cmd_id" => "ul1"} = m] = :queue.to_list(reattached.follow_ups)
    refute Map.has_key?(m, "resend")
  end

  test "after a daemon relaunch an input accepted long ago is not delivered again, a recent one is",
       %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "just now", cmd_id: "age1")
    wait(fn -> Enum.any?(sdata(id).inflight, &is_integer(&1["accepted_at"])) end)
    d = sdata(id)
    now = System.system_time(:millisecond)

    old = %{"cmd_id" => "age-old", "text" => "day old news", "accepted" => 0, "accepted_at" => now - 26 * 3_600_000}
    legacy = %{"cmd_id" => "age-legacy", "text" => "marked before timestamps", "accepted" => 0}
    d = %{d | inflight: [old, legacy | Enum.filter(d.inflight, &(&1["cmd_id"] == "age1"))]}

    relaunched = Msg.requeue_inputs(d, :launched)
    assert [%{"cmd_id" => "age1"} = m] = :queue.to_list(relaunched.follow_ups)
    refute Map.has_key?(m, "resend")
    assert relaunched.inflight == []
  end

  test "a daemon that went away mid-turn: an input it accepted long ago (a long turn) is sent again", %{id: id} = c do
    boot(c)
    d = sdata(id)
    now = System.system_time(:millisecond)

    queued = %{
      "cmd_id" => "long1",
      "text" => "queued during a 15 minute turn",
      "accepted" => 3,
      "accepted_at" => now - 15 * 60_000
    }

    legacy = %{"cmd_id" => "long2", "text" => "marked before timestamps", "accepted" => 3}
    d = %{d | inflight: [queued, legacy]}

    working = Msg.requeue_inputs(d, :launched, true)
    assert ["long1", "long2"] = for(%{"cmd_id" => c} <- :queue.to_list(working.follow_ups), do: c)
    assert Enum.all?(:queue.to_list(working.follow_ups), &(not Map.has_key?(&1, "resend")))

    # the same inputs after an idle period: dropped
    idle = Msg.requeue_inputs(d, :launched, false)
    assert :queue.to_list(idle.follow_ups) == []
  end

  test "an idle session with an accepted input from long ago sends nothing after a relaunch", %{id: id} = c do
    boot(c)
    d = sdata(id)
    legacy = %{"cmd_id" => "idle-old", "text" => "You started a cluster job", "accepted" => 0}
    relaunched = Msg.requeue_inputs(%{d | inflight: [legacy]}, :launched)
    assert :queue.to_list(relaunched.follow_ups) == []
    assert relaunched.inflight == []
  end

  test "an accepted input leaves the unacked list at the end of the turn after its own", %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "queued behind", cmd_id: "q1")
    wait(fn -> Enum.any?(sdata(id).inflight, &is_integer(&1["accepted"])) end)
    done = %{"ev" => "turn_done", "session_id" => "fake-1"}
    send(server_pid(id), {:jcode, nil, frame(done)})
    wait(fn -> status(id) == :idle end)
    # taken during that turn: waits for the next
    assert Enum.any?(sdata(id).inflight, &(&1["cmd_id"] == "q1"))
    send(server_pid(id), {:jcode, nil, frame(%{done | "ev" => "turn_failed"})})
    Process.sleep(100)
    send(server_pid(id), {:jcode, nil, frame(done)})
    wait(fn -> sdata(id).inflight == [] end)
  end

  test "an input without a command id leaves the unacked list at turn end and is not resent after a restart",
       %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "a plain note, no command id")
    wait(fn -> length(reqs(h, "send_message")) == 1 end)
    # the turn the note started ends: v2 has no id to settle it by, so the turn end must clear it
    Process.sleep(500)
    wait(fn -> status(id) == :idle end)
    kill_and_wait(id)
    Process.sleep(500)
    assert length(reqs(h, "send_message")) == 1
  end

  test "the same command resent after a core restart is a duplicate and delivered once", %{id: id, h: h} = c do
    boot(c)
    :ok = Server.send_message(id, "hello", cmd_id: "r2")
    wait(fn -> FakeHarness.injected(h) == ["r2"] and status(id) == :idle end)
    kill_and_wait(id)
    _ = Server.send_message(id, "hello", cmd_id: "r2")
    wait(fn -> ids(h, "send_message") |> Enum.count(&(&1 == "r2")) >= 2 end)
    Process.sleep(200)
    assert FakeHarness.injected(h) == ["r2"]
  end

  test "downgrade v2 to an old daemon keeps the pending command and sends it again", %{id: id, h: h} = c do
    boot(c)
    FakeHarness.no_inject(h, true)
    :ok = Server.send_message(id, "pending", cmd_id: "d1")
    wait(fn -> ids(h, "send_message") == ["d1"] end)
    FakeHarness.no_inject(h, false)
    FakeHarness.v2(h, false)
    :ok = FakeHarness.drop_clients(h)
    wait(fn -> length(reqs(h, "send_message")) == 2 end)
    assert [%{"client_msg_id" => "d1"}, second] = reqs(h, "send_message")
    refute Map.has_key?(second, "client_msg_id")
    assert second["content"] =~ "pending"
    wait(fn -> status(id) == :idle end)
  end

  test "a wake is acked after delivery and a repeated wake_requested never delivers twice", %{id: id, h: h} = c do
    boot(c)

    ev = %{
      "ev" => "wake_requested",
      "session_id" => "fake-1",
      "wake_id" => "w1",
      "notification" => "wake up",
      "reason" => "test"
    }

    send(server_pid(id), {:jcode, nil, frame(ev)})
    wait(fn -> reqs(h, "wake_ack") |> Enum.any?(&(&1["wake_id"] == "w1")) end)
    assert FakeHarness.injected(h) == ["wake:w1"]
    # the core dies and jcode repeats the wake it never saw acked
    kill_and_wait(id)
    send(server_pid(id), {:jcode, nil, frame(ev)})
    wait(fn -> ids(h, "send_message") |> Enum.count(&(&1 == "wake:w1")) >= 2 end)
    Process.sleep(200)
    assert FakeHarness.injected(h) == ["wake:w1"]
  end

  test "a socket dropped mid turn leaves no gap and no duplicate rows", %{id: id, h: h} = c do
    boot(c)
    :ok = Server.subscribe(id)
    :ok = Server.send_message(id, "hold on", cmd_id: "m1")
    wait(fn -> status(id) == :working end)
    pid = server_pid(id)
    :ok = FakeHarness.drop_clients(h)
    # socket loss restarts Conn and Server: subscribe again on the new process
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :working end)
    :ok = Server.subscribe(id)
    assert FakeHarness.release(h) == :ok
    wait(fn -> status(id) == :idle end)
    evs = drain(id, [])
    ids = for %{"id" => i} <- evs, do: i
    assert ids == Enum.uniq(ids)
    assert Enum.count(evs, &(&1["ev"] == "turn_done")) == 1
    assert Enum.count(evs, &(&1["ev"] == "user" and &1["text"] =~ "hold on")) <= 1
    assert FakeHarness.injected(h) == ["m1"]
  end

  defp frame(m) do
    {:ok, f} = Polianka.Boundary.JcodeFrame.parse(m)
    f
  end

  defp drain(id, acc) do
    receive do
      {:session_event, ^id, ev} -> drain(id, [ev | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "a parked tool task sends tool_progress while it runs and its result still arrives", %{id: id, h: h, opts: opts} do
    Application.put_env(:polianka, :tool_progress_ms, 50)
    Application.put_env(:polianka, :tool_deadline_ms, 200)

    on_exit(fn ->
      Application.delete_env(:polianka, :tool_progress_ms)
      Application.delete_env(:polianka, :tool_deadline_ms)
    end)

    # scaled 1:1000 from five minutes of tool with a beat every 60 s
    ctx = %{
      session_id: id,
      topic: "t1",
      cwd: "/w",
      outbox: fn _ ->
        Process.sleep(320)
        :ok
      end
    }

    {:ok, _} = Supervisor.start(opts ++ [tool_ctx: ctx, role: "worker"])
    wait(fn -> status(id) == :idle end)

    send(
      server_pid(id),
      {:jcode, nil,
       frame(%{"ev" => "tool_call", "call_id" => "p1", "name" => "hub_post", "input" => %{"takeaway" => "x"}})}
    )

    r = wait(fn -> Enum.find(reqs(h, "tool_result"), &(&1["call_id"] == "p1")) end)
    refute r["error"]
    beats = reqs(h, "tool_progress") |> Enum.filter(&(&1["call_id"] == "p1"))
    assert length(beats) >= 4
  end
end
