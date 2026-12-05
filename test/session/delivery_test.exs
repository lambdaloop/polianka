Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.DeliveryTest do
  @moduledoc "Messages reach the session in every state: errored, connecting, foreign turn, re-sent steers."
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  defp boot(opts \\ []) do
    {id, opts} = Keyword.pop_lazy(opts, :id, fn -> "dl-#{System.unique_integer([:positive])}" end)
    base = Path.join(System.tmp_dir!(), "pe-dl-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, opts)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> status(id) == :idle end)
    {id, h}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms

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

  defp status(id),
    do:
      (try do
         Server.info(id).status
       catch
         _, _ -> nil
       end)

  defp sdata(id), do: :sys.get_state(Server.via(id)) |> elem(1)
  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)
  defp sends(h), do: reqs(h, "send_message")

  # An errored session reconnects only when a jcode binary is configured (retry_plan stops
  # with missing_binary otherwise), and jcode is not on every PATH. Pin an executable stub
  # for the test and restore the previous setting afterwards.
  defp stub_bin! do
    bin = Path.join(System.tmp_dir!(), "pe-dl-jcode-#{System.unique_integer([:positive])}")
    File.write!(bin, "#!/bin/sh\nexec sleep 30\n")
    File.chmod!(bin, 0o755)
    prev = Application.fetch_env(:polianka, :jcode_bin)
    Application.put_env(:polianka, :jcode_bin, bin)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:polianka, :jcode_bin, v)
        :error -> Application.delete_env(:polianka, :jcode_bin)
      end

      File.rm(bin)
    end)
  end

  test "a foreign turn that ends without turn_done or session_status: the queued message goes out by itself" do
    Application.put_env(:polianka, :test_session_foreign_stale_ms, 150)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_foreign_stale_ms) end)
    {id, h} = boot()
    jsid = Server.info(id).jsid
    :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "woken"})
    wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)
    :ok = Server.send_message(id, "hub message")
    Process.sleep(40)
    assert sends(h) == []
    # no further frame, no further send: only the stale timer can wake the queue
    wait(fn -> length(sends(h)) == 1 end, 2_000)
    assert [%{"content" => "hub message"}] = sends(h)
  end

  test "a steer re-sent with the same command id (retried delivery) goes in once" do
    {id, h} = boot()
    :ok = Server.send_message(id, "hold on")
    wait(fn -> status(id) == :working end)
    :ok = Server.steer(id, "go left", cmd_id: "c-1")
    :ok = Server.steer(id, "go left", cmd_id: "c-1")
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    Process.sleep(50)
    assert [%{"content" => "go left"}] = reqs(h, "soft_interrupt")
  end

  # known pre-existing failure: fails at 4305a7e and later in this sandbox (the reconnect send never arrives)
  test "H2: a human message to an errored session reconnects at once and goes out, without the retry timer" do
    stub_bin!()
    {id, h} = boot()
    :sys.replace_state(Server.via(id), fn {_, d} -> {:errored, %{d | why: {:daemon_start, :daemon_exited}}} end)
    assert :ok = Server.send_message(id, "while down", cmd_id: "c-2", actor: "human")
    wait(fn -> length(sends(h)) == 1 end)
    assert [%{"content" => "[Lili · " <> _ = c}] = sends(h)
    assert String.ends_with?(c, "\nwhile down")
    assert :queue.is_empty(sdata(id).follow_ups)
  end

  test "an automatic message wakes an errored session at most once a minute; a person's message always does" do
    stub_bin!()
    {id, _h} = boot()
    :sys.replace_state(Server.via(id), fn {_, d} -> {:errored, %{d | why: {:connect_failed, {:recv, :closed}}}} end)
    :ok = Server.send_message(id, "note 1", cmd_id: "w-1", actor: "agent")
    first = Map.get(sdata(id), :last_wake_at)
    assert is_integer(first)
    # the reconnect fails (no daemon): back to errored, the wake time kept
    :sys.replace_state(Server.via(id), fn {_, d} -> {:errored, d} end)
    :ok = Server.send_message(id, "note 2", cmd_id: "w-2", actor: "agent")
    # inside the minute: no reconnect, the message waits in the queue
    assert {:errored, d} = :sys.get_state(Server.via(id))
    assert d.last_wake_at == first
    :ok = Server.send_message(id, "from lili", cmd_id: "w-3", actor: "human")
    assert Map.get(sdata(id), :last_wake_at) >= first
  end

  test "the same input queued several times goes out once (batch id, command id or text)" do
    alias Polianka.Session.Server.Delivery
    b = "[polianka] 1 update for you\nstate table\n[mq_batch mq_1]"

    q =
      :queue.from_list([
        %{"text" => b, "cmd_id" => "mgr-1"},
        %{"text" => b, "cmd_id" => "mgr-1~2", "recovered" => true},
        %{"text" => b, "cmd_id" => "other"},
        %{"text" => "hi", "cmd_id" => "c-1"},
        %{"text" => "hi again", "cmd_id" => "c-1~1"},
        "plain",
        "plain",
        "other plain"
      ])

    texts = q |> Delivery.dedup_follow_ups() |> :queue.to_list() |> Enum.map(&Server.Msg.msg_text/1)
    assert texts == [b, "hi", "plain", "other plain"]
  end

  test "H2: a system notice to an errored session waits for the retry, a resume then sends it" do
    {id, h} = boot()
    :sys.replace_state(Server.via(id), fn {_, d} -> {:errored, d} end)
    assert :ok = Server.send_message(id, "while down", cmd_id: "c-3", actor: "system")
    assert :queue.len(sdata(id).follow_ups) == 1
    assert sends(h) == []
    :ok = Server.resume(id)
    wait(fn -> length(sends(h)) == 1 end)
    assert [%{"content" => "while down"}] = sends(h)
  end

  test "a steer queued while reconnecting goes into the running turn found on reconnect" do
    {id, h} = boot()
    :ok = Server.send_message(id, "hold on")
    wait(fn -> status(id) == :working end)
    :sys.replace_state(Server.via(id), fn {_, d} -> {:connecting, d} end)
    :ok = Server.steer(id, "mid relaunch")
    assert reqs(h, "soft_interrupt") == []
    :ok = FakeHarness.drop_clients(h)
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    assert [%{"content" => "mid relaunch"}] = reqs(h, "soft_interrupt")
    assert :queue.is_empty(sdata(id).follow_ups)
    assert length(sends(h)) == 1
  end

  describe "Lili's marker" do
    defp lili?(c), do: Regex.match?(~r/^\[Lili · \d{4}-\d\d-\d\d \d\d:\d\dZ\]\n/, c)

    test "idle send, queued send and steer while busy all carry it; agent and system text never" do
      {id0, h0} = boot()
      :ok = Server.send_message(id0, "hello", cmd_id: "c-0", actor: "human")
      wait(fn -> length(sends(h0)) == 1 end)
      [first] = sends(h0)
      assert lili?(first["content"]) and String.ends_with?(first["content"], "\nhello")
      {id, h} = boot()
      :ok = Server.send_message(id, "hold on")
      wait(fn -> status(id) == :working end)
      assert [%{"content" => "hold on"}] = sends(h)
      :ok = Server.steer(id, "go left", cmd_id: "c-b", actor: "human")
      :ok = Server.send_message(id, "[polianka] message from x:\nhi", actor: "agent")
      wait(fn -> reqs(h, "soft_interrupt") != [] end)
      [st] = reqs(h, "soft_interrupt")
      assert lili?(st["content"]) and String.ends_with?(st["content"], "\ngo left")
      [q] = :queue.to_list(sdata(id).follow_ups)
      assert q["text"] == "[polianka] message from x:\nhi"
      :ok = Server.send_message(id, "queued from lili", cmd_id: "c-c", actor: "human")
      [_, q2] = :queue.to_list(sdata(id).follow_ups)
      assert q2["actor"] == "human" and is_binary(q2["at"])
    end

    test "a queued send re-sent after an error or reconnect keeps it" do
      {id, h} = boot()
      :sys.replace_state(Server.via(id), fn {_, d} -> {:errored, d} end)
      :ok = Server.send_message(id, "while down", cmd_id: "c-d", actor: "human")
      :ok = Server.resume(id)
      wait(fn -> length(sends(h)) == 1 end)
      [s] = sends(h)
      assert lili?(s["content"]) and String.ends_with?(s["content"], "\nwhile down")
    end

    test "a steer held while reconnecting keeps it" do
      {id, h} = boot()
      :ok = Server.send_message(id, "hold on")
      wait(fn -> status(id) == :working end)
      assert [%{"content" => "hold on"}] = sends(h)
      :sys.replace_state(Server.via(id), fn {_, d} -> {:connecting, d} end)
      :ok = Server.steer(id, "mid relaunch", actor: "human")
      :ok = FakeHarness.drop_clients(h)
      wait(fn -> reqs(h, "soft_interrupt") != [] end)
      [s] = reqs(h, "soft_interrupt")
      assert lili?(s["content"])
    end

    test "the header is idempotent and uses the message time" do
      assert Server.lili_header("2026-11-23T21:49:07Z") == "[Lili · 2026-11-23 21:49Z]"
      once = Server.lili_mark("x", "2026-11-23T21:49:07Z")
      assert Server.lili_mark(once) == once
    end
  end

  # known pre-existing failure: fails at 4305a7e and later in this sandbox (the reconnect send never arrives)
  test "H7: a connect that times out backs off into errored (process alive), and a message reconnects it" do
    stub_bin!()
    id = "dl-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-dl-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)

    on_exit(fn ->
      Supervisor.stop(id)
      :global.del_lock({{Daemon, run}, :holder}, [node()])
      File.rm_rf(base)
    end)

    true = :global.set_lock({{Daemon, run}, :holder}, [node()], 0)
    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{}, connect_ms: 300)
    wait(fn -> status(id) == :errored end, 3_000)
    pid = GenServer.whereis(Server.via(id))
    assert is_pid(pid) and :sys.get_state(Server.via(id)) |> elem(1) |> Map.get(:why) == :connect_timeout
    # the daemon becomes reachable: a message (not the timer) reconnects it
    :global.del_lock({{Daemon, run}, :holder}, [node()])
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, [])
    on_exit(fn -> if Process.alive?(h), do: FakeHarness.stop(h) end)
    :ok = Server.send_message(id, "after timeout", cmd_id: "h7-a", actor: "human")
    wait(fn -> length(sends(h)) == 1 end, 8_000)
    assert GenServer.whereis(Server.via(id)) == pid
  end

  test "H11: a human message during a foreign turn steers into it at once, a system notice waits" do
    Application.put_env(:polianka, :test_session_foreign_stale_ms, 60_000)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_foreign_stale_ms) end)
    {id, h} = boot()
    jsid = Server.info(id).jsid
    :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "woken"})
    wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)
    :ok = Server.send_message(id, "[polianka] bg done", cmd_id: "h11-a", actor: "system")
    :ok = Server.send_message(id, "from lili", cmd_id: "h11-b", actor: "human")
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    assert [%{"content" => c, "urgent" => true}] = reqs(h, "soft_interrupt")
    assert String.ends_with?(c, "\nfrom lili")
    assert sends(h) == []
    assert [%{"text" => "[polianka] bg done"}] = :queue.to_list(sdata(id).follow_ups)
  end

  test "H10: the same text sent twice in one turn is two user rows, a re-emit of one command is not" do
    {id, h} = boot()
    :ok = Server.subscribe(id)
    :ok = Server.send_message(id, "hold on")
    wait(fn -> status(id) == :working end)
    :ok = Server.steer(id, "again", cmd_id: "h10-a", actor: "human")
    :ok = Server.steer(id, "again", cmd_id: "h10-b", actor: "human")
    wait(fn -> length(reqs(h, "soft_interrupt")) == 2 end)
    cids = for %{"client_id" => c} <- reqs(h, "soft_interrupt"), do: c
    :ok = FakeHarness.push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => cids, "session_id" => "fake-1"})
    assert_receive {:session_event, ^id, %{"ev" => "user", "text" => "again", "id" => id1, "cmd_id" => "h10-a"}}, 2_000
    assert_receive {:session_event, ^id, %{"ev" => "user", "text" => "again", "id" => id2, "cmd_id" => "h10-b"}}, 2_000
    assert id1 != id2
  end

  describe "D1 replays: acked messages are never sent twice" do
    test "an acked steer leaves inflight, so a relaunch recovery does not replay it" do
      {id, h} = boot()
      :ok = Server.send_message(id, "hold on")
      wait(fn -> status(id) == :working end)
      :ok = Server.steer(id, "go left", cmd_id: "d1-a", actor: "human")
      wait(fn -> reqs(h, "soft_interrupt") != [] end)
      assert Enum.any?(sdata(id).inflight, &(&1["text"] == "go left"))
      [%{"client_id" => cid}] = reqs(h, "soft_interrupt")
      :ok = FakeHarness.push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => [cid], "session_id" => "fake-1"})
      wait(fn -> not Enum.any?(sdata(id).inflight, &(&1["text"] == "go left")) end)
    end

    test "a message_accepted ack clears that send from inflight, not the whole turn's" do
      {id, h} = boot()
      :ok = Server.send_message(id, "first one", cmd_id: "d1-b", actor: "human")
      wait(fn -> length(sends(h)) == 1 end)
      wait(fn -> not Enum.any?(sdata(id).inflight, &(&1["text"] == "first one")) end)
    end

    test "replay after reconnect: an acked steer and an acked send are not delivered again" do
      {id, h} = boot()
      :ok = Server.send_message(id, "hold on", cmd_id: "d1-r1", actor: "human")
      wait(fn -> status(id) == :working end)
      :ok = Server.steer(id, "go left", cmd_id: "d1-r2", actor: "human")
      wait(fn -> reqs(h, "soft_interrupt") != [] end)
      [%{"client_id" => cid}] = reqs(h, "soft_interrupt")
      :ok = FakeHarness.push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => [cid], "session_id" => "fake-1"})
      wait(fn -> sdata(id).inflight == [] end)
      :ok = FakeHarness.drop_clients(h)
      Process.sleep(600)
      wait(fn -> status(id) in [:working, :idle] end)
      assert length(sends(h)) == 1
      assert length(reqs(h, "soft_interrupt")) == 1
    end

    test "system notices and resume notes are never put in inflight" do
      {id, h} = boot()
      :ok = Server.send_message(id, "hold work")
      wait(fn -> status(id) == :working end)
      :ok = Server.steer(id, "[polianka] bg task done", cmd_id: "d1-c", actor: "system")
      wait(fn -> reqs(h, "soft_interrupt") != [] end)
      refute Enum.any?(sdata(id).inflight, &(&1["text"] =~ "bg task done"))
      refute Server.replayable?(%{"text" => "x", "actor" => "system"})
      refute Server.replayable?(%{"text" => "x", "resume" => true})
      assert Server.replayable?(%{"text" => "x", "actor" => "human"})

      # a never-settled backlog of hub digests collapses: newest 3 notices, people's messages kept
      digests = for i <- 1..500, do: %{"text" => "[polianka] 1 update for you #{i}\n[mq_batch mq_#{i}]"}
      capped = Polianka.Session.Server.Msg.cap_inflight([%{"text" => "hi", "actor" => "human"}] ++ digests ++ digests)

      assert Enum.map(capped, & &1["text"]) == [
               "hi" | Enum.map(498..500, &"[polianka] 1 update for you #{&1}\n[mq_batch mq_#{&1}]")
             ]

      many = for i <- 1..80, do: "msg #{i}"
      assert Polianka.Session.Server.Msg.cap_inflight(many) == Enum.map(31..80, &"msg #{&1}")
    end
  end

  describe "v2 inputs are settled by their id" do
    # Regression (redelivered-messages-fix): on the v2 branch an input sent without a command id was never
    # acked by jcode, so it stayed in inflight and every relaunch re-queued it as a new turn.
    test "a send without a command id is sent with one and leaves inflight once jcode injects it" do
      {id, h} = boot(v2: true)
      :ok = Server.send_message(id, "[polianka task] hub-attention-talk")
      wait(fn -> length(sends(h)) == 1 end)
      assert [%{"client_msg_id" => "hub-" <> _}] = sends(h)
      wait(fn -> sdata(id).inflight == [] end)
    end

    test "a steer without a command id is sent with one and settled by its injection" do
      {id, h} = boot(v2: true)
      :ok = Server.send_message(id, "hold on", cmd_id: "v2-s1", actor: "human")
      wait(fn -> status(id) == :working end)
      :ok = Server.steer(id, "go left", actor: "human")
      wait(fn -> length(reqs(h, "soft_interrupt")) == 1 end)
      assert [%{"client_msg_id" => "hub-" <> _}] = reqs(h, "soft_interrupt")
      wait(fn -> not Enum.any?(sdata(id).inflight, &(&1["text"] == "go left")) end)
    end

    test "a queued send released after the turn is sent with an id and settled" do
      {id, h} = boot(v2: true)
      :ok = Server.send_message(id, "hold on", cmd_id: "v2-q1", actor: "human")
      wait(fn -> status(id) == :working end)
      :ok = Server.send_message(id, "queued one")
      :ok = FakeHarness.release(h)
      wait(fn -> length(sends(h)) == 2 end)
      assert [_, %{"client_msg_id" => "hub-" <> _}] = sends(h)
      wait(fn -> sdata(id).inflight == [] end)
    end

    test "a relaunch after jcode injected a plain send does not send it again" do
      {id, h} = boot(v2: true)
      :ok = Server.send_message(id, "hold on")
      wait(fn -> status(id) == :working end)
      wait(fn -> sdata(id).inflight == [] end)
      :ok = FakeHarness.drop_clients(h)
      Process.sleep(600)
      wait(fn -> status(id) in [:working, :idle] end)
      assert length(sends(h)) == 1
    end
  end

  defp info_logs do
    prev = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: prev) end)
  end

  describe "queue release: a person's message is handed to jcode at once" do
    test "during a quiet foreign turn a message goes out now, not after the stale timer" do
      Application.put_env(:polianka, :test_session_foreign_stale_ms, 60_000)
      Application.put_env(:polianka, :test_session_foreign_live_ms, 0)

      on_exit(fn ->
        Application.delete_env(:polianka, :test_session_foreign_stale_ms)
        Application.delete_env(:polianka, :test_session_foreign_live_ms)
      end)

      {id, h} = boot()
      jsid = Server.info(id).jsid
      :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "woken"})
      wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)
      t0 = System.monotonic_time(:millisecond)
      :ok = Server.send_message(id, "hub message", cmd_id: "q-1", actor: "human")
      wait(fn -> length(sends(h)) == 1 end, 2_000)
      assert System.monotonic_time(:millisecond) - t0 < 1_000
      assert reqs(h, "soft_interrupt") == []
      assert [%{"content" => c}] = sends(h)
      assert String.ends_with?(c, "\nhub message")
    end

    test "during a live foreign turn a message joins it as a steer, not as a new turn" do
      Application.put_env(:polianka, :test_session_foreign_stale_ms, 60_000)
      on_exit(fn -> Application.delete_env(:polianka, :test_session_foreign_stale_ms) end)
      {id, h} = boot()
      jsid = Server.info(id).jsid
      :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "busy"})
      wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)
      :ok = Server.send_message(id, "join it", cmd_id: "q-2", actor: "human")
      wait(fn -> reqs(h, "soft_interrupt") != [] end)
      assert [%{"content" => c}] = reqs(h, "soft_interrupt")
      assert String.ends_with?(c, "\njoin it")
      assert sends(h) == []
    end

    test "After turn from Lili waits for a quiet foreign turn to end, then goes out" do
      info_logs()
      Application.put_env(:polianka, :test_session_foreign_stale_ms, 150)
      Application.put_env(:polianka, :test_session_foreign_live_ms, 0)

      on_exit(fn ->
        Application.delete_env(:polianka, :test_session_foreign_stale_ms)
        Application.delete_env(:polianka, :test_session_foreign_live_ms)
      end)

      {id, h} = boot()
      jsid = Server.info(id).jsid
      :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "woken"})
      wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = Server.send_message(id, "after that", cmd_id: "q-3", actor: "human", after_turn: true)
          Process.sleep(40)
          assert sends(h) == []
          assert reqs(h, "soft_interrupt") == []
          wait(fn -> length(sends(h)) == 1 end, 2_000)
        end)

      assert [%{"content" => c}] = sends(h)
      assert String.ends_with?(c, "\nafter that")
      assert log =~ "delivery #{id} cmd=q-3 queued reason=foreign turn running"
      assert log =~ "delivery #{id} cmd=q-3 released reason=queue released to jcode"
    end

    test "a message sent twice with the same command id goes out once" do
      {id, h} = boot()
      :ok = Server.send_message(id, "once", cmd_id: "q-4", actor: "human")
      :ok = Server.send_message(id, "once", cmd_id: "q-4", actor: "human")
      wait(fn -> length(sends(h)) >= 1 end)
      Process.sleep(80)
      assert length(sends(h)) == 1
    end

    test "each step of a person's message is logged with its command id and time" do
      info_logs()
      {id, h} = boot()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = Server.send_message(id, "traced", cmd_id: "q-5", actor: "human")
          wait(fn -> length(sends(h)) == 1 end)
        end)

      assert log =~ "delivery #{id} cmd=q-5 received state=idle"
      assert log =~ "delivery #{id} cmd=q-5 sent reason=idle, turn starts at="
    end

    test "a steer during a running turn logs steered, then injected when jcode acks it" do
      info_logs()
      {id, h} = boot()
      :ok = Server.send_message(id, "hold on")
      wait(fn -> status(id) == :working end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = Server.steer(id, "go", cmd_id: "q-6", actor: "human")
          wait(fn -> reqs(h, "soft_interrupt") != [] end)
          [%{"client_id" => cid}] = reqs(h, "soft_interrupt")

          :ok =
            FakeHarness.push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => [cid], "session_id" => "fake-1"})

          wait(fn -> not Enum.any?(sdata(id).inflight, &(&1["text"] =~ "go")) end)
        end)

      assert log =~ "delivery #{id} cmd=q-6 steered state=working"
      assert log =~ "delivery #{id} cmd=q-6 injected"
    end
  end

  describe "model hold after a connect" do
    # the test process stands in for the edge runtime: it gets the connect report and answers when the model is set
    defp boot_held(opts \\ []) do
      id = "dl-#{System.unique_integer([:positive])}"
      {:ok, _} = Registry.register(Polianka.Registry, {:edge_rt_sid, id}, nil)
      {id, h} = boot(Keyword.put(opts, :id, id))
      assert_receive {:"$gen_cast", {:host_connected, ^id, _how, {pid, ref}}}, 5_000
      {id, h, pid, ref}
    end

    test "a prompt waits until the edge has set the row's model and effort, then goes" do
      {id, h, pid, ref} = boot_held()
      :ok = Server.send_message(id, "first prompt", cmd_id: "mh-1", actor: "human")
      Process.sleep(150)
      assert sends(h) == []
      send(pid, {:model_hold_done, ref})
      wait(fn -> length(sends(h)) == 1 end)
      assert [%{"content" => content}] = sends(h)
      assert content =~ "first prompt"
    end

    test "a release from an older connect does not open the hold" do
      {id, h, pid, ref} = boot_held()
      :ok = Server.send_message(id, "first prompt", cmd_id: "mh-2", actor: "human")
      send(pid, {:model_hold_done, make_ref()})
      Process.sleep(150)
      assert sends(h) == []
      send(pid, {:model_hold_done, ref})
      wait(fn -> length(sends(h)) == 1 end)
    end

    test "the queue goes when the edge never answers (model_hold_ms)" do
      Application.put_env(:polianka, :model_hold_ms, 200)
      on_exit(fn -> Application.delete_env(:polianka, :model_hold_ms) end)
      {id, h, _pid, _ref} = boot_held()
      :ok = Server.send_message(id, "first prompt", cmd_id: "mh-3", actor: "human")
      Process.sleep(50)
      assert sends(h) == []
      wait(fn -> length(sends(h)) == 1 end, 3_000)
      assert Map.get(sdata(id), :model_hold) == nil
    end

    test "a session with no edge runtime is not held" do
      {id, h} = boot()
      assert Map.get(sdata(id), :model_hold) == nil
      :ok = Server.send_message(id, "first prompt", cmd_id: "mh-4", actor: "human")
      wait(fn -> length(sends(h)) == 1 end)
    end
  end
end
