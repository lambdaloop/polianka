Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.ServerTest do
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Session.Server.Data
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness
  alias Polianka.TopicNode.HubSessions

  setup do
    id = "st-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-l2a-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, id: id, home: home, run: run, h: h, opts: [id: id, home: home, run: run, cwd: base, policy: %{}]}
  end

  defp frame(m) do
    {:ok, f} = Polianka.Boundary.JcodeFrame.parse(m)
    f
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

  defp server_pid(id), do: GenServer.whereis(Server.via(id))
  # the session's own state file (polianka-session.<id>.json), else the per-home legacy file
  defp state(home) do
    f = Enum.find(Polianka.Persist.list(:session_state, home), Path.join(home, "polianka-session.json"), & &1)
    Polianka.Persist.get(:session_state, f)
  end

  test "connects, runs a turn, queues follow-ups while working", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    :ok = Server.subscribe(id)
    assert :ok = Server.send_message(id, "hold on")
    assert status(id) == :working
    # follow-up while working: queued, not sent
    assert :ok = Server.send_message(id, "second")
    assert Server.info(id).follow_ups == 1
    :ok = FakeHarness.release(h)
    wait(fn -> Server.info(id).turns == 2 end)
    assert status(id) == :idle
    sends = for %{"req" => "send_message", "content" => c} <- FakeHarness.frames(h), do: c
    assert sends == ["hold on", "second"]
    assert_received {:session_event, ^id, %{"ev" => "turn_done", "id" => "fake-1:turn_done:1"}}
  end

  test "stopping a connecting server stops its connect task (no orphan holding the daemon lock)", %{
    id: id,
    run: run,
    opts: opts
  } do
    # another caller holds this run dir's Daemon.ensure lock, so the connect task is parked on it
    true = :global.set_lock({{Daemon, run}, :holder}, [node()], 0)
    before = Task.Supervisor.children(Polianka.Tasks)
    {:ok, _} = Supervisor.start(opts)
    task = wait(fn -> (Task.Supervisor.children(Polianka.Tasks) -- before) |> List.first() end)
    ref = Process.monitor(task)
    assert status(id) == :connecting
    Supervisor.stop(id)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 2_000
    :global.del_lock({{Daemon, run}, :holder}, [node()])
  end

  test "send now injects queued follow-ups into the running turn, never cancels it", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    assert {:ok, %{sent: false, reason: "nothing queued"}} = Server.send_now(id)
    assert :ok = Server.send_message(id, "hold on")
    assert :ok = Server.send_message(id, "now please")
    assert {:ok, %{sent: true, count: 1}} = Server.send_now(id)
    assert Server.info(id).follow_ups == 0
    assert status(id) == :working
    wait(fn -> Enum.any?(FakeHarness.frames(h), &(&1["req"] == "background_tool")) end)
    frames = FakeHarness.frames(h)
    assert [%{"content" => "now please", "urgent" => true}] = for(%{"req" => "soft_interrupt"} = f <- frames, do: f)
    refute Enum.any?(frames, &(&1["req"] == "cancel"))
    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)
    # nothing was sent twice as a later follow-up
    assert for(%{"req" => "send_message", "content" => c} <- FakeHarness.frames(h), do: c) == ["hold on"]
  end

  test "a steer while working goes into the turn and shows in the transcript", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    :ok = Server.subscribe(id)
    assert :ok = Server.send_message(id, "hold on")
    assert :ok = Server.steer(id, "go left")
    wait(fn -> Enum.any?(FakeHarness.frames(h), &(&1["req"] == "soft_interrupt")) end)

    assert [%{"content" => "go left", "urgent" => false, "client_id" => cid}] =
             for(%{"req" => "soft_interrupt"} = f <- FakeHarness.frames(h), do: f)

    # J2: the transcript row comes with jcode's injection ack
    :ok = FakeHarness.push(h, %{"ev" => "soft_interrupt_injected", "client_ids" => [cid], "session_id" => "fake-1"})
    assert_receive {:session_event, ^id, %{"ev" => "user", "text" => "go left"}}, 2_000
    assert Server.info(id).follow_ups == 0
    :ok = FakeHarness.release(h)
  end

  test "H1: a human steer is urgent (next tool boundary), a system steer is not", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    assert :ok = Server.send_message(id, "hold on")
    assert :ok = Server.steer(id, "from lili", cmd_id: "h1-a", actor: "human")
    assert :ok = Server.steer(id, "a notice", cmd_id: "h1-b", actor: "system")
    wait(fn -> length(for(%{"req" => "soft_interrupt"} = f <- FakeHarness.frames(h), do: f)) == 2 end)

    assert [%{"urgent" => true}, %{"urgent" => false}] =
             for(%{"req" => "soft_interrupt"} = f <- FakeHarness.frames(h), do: f)

    :ok = FakeHarness.release(h)
  end

  test "a web send to a busy session steers it (soft_interrupt), idle it is a plain send", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    # idle: the steer path falls back to a plain send
    [{:steer, "hold on"}] =
      Polianka.Edge.Runtime.rpc_requests(%{"type" => "prompt", "message" => "hold on", "streamingBehavior" => "steer"})

    assert :ok = Server.steer(id, "hold on", cmd_id: "c-1", actor: "human")
    wait(fn -> status(id) == :working end)
    assert [_] = for(%{"req" => "send_message"} = f <- FakeHarness.frames(h), do: f)
    # the composer reads the live server state, not the (lagging) row status
    assert PoliankaWeb.SessionLive.Components.live_status(id) == "working"
    require Phoenix.LiveViewTest

    html =
      Phoenix.LiveViewTest.render_component(&PoliankaWeb.SessionLive.Components.composer_mode/1,
        s: %{"id" => id, "status" => "idle"}
      )

    assert html =~ ~s(value="steer")
    # busy: it goes into the turn, nothing is queued as a follow-up
    assert :ok = Server.steer(id, "go left", cmd_id: "c-2", actor: "human")
    wait(fn -> Enum.any?(FakeHarness.frames(h), &(&1["req"] == "soft_interrupt")) end)

    assert [%{"content" => "[Lili · " <> _ = c, "urgent" => true}] =
             for(%{"req" => "soft_interrupt"} = f <- FakeHarness.frames(h), do: f)

    assert String.ends_with?(c, "\ngo left")
    assert Server.info(id).follow_ups == 0
    # After turn is the only send that waits: the session server holds it until the turn ends
    assert [{:follow_up, "later"}] = Polianka.Edge.Runtime.rpc_requests(%{"type" => "follow_up", "message" => "later"})
    assert [{:send, "now"}] = Polianka.Edge.Runtime.rpc_requests(%{"type" => "prompt", "message" => "now"})
    :ok = FakeHarness.release(h)
  end

  test "a turn end carries its summary for turn.ended", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    :ok = Server.subscribe(id)
    assert :ok = Server.send_message(id, "hold on")
    :ok = FakeHarness.release(h)

    assert_receive {:session_event, ^id, %{"ev" => "turn_done", "turn" => %{"outcome" => "done", "tools_used" => tu}}},
                   3_000

    assert is_list(tu)
  end

  test "owner token: 32 chars, persisted, sent with grace when the daemon supports it", %{
    id: id,
    h: h,
    home: home,
    opts: opts
  } do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    [ct] = for %{"req" => "configure_tools"} = f <- FakeHarness.frames(h), do: f
    tok = ct["tools"]["owner_token"]
    assert byte_size(tok) == 32
    assert ct["tools"]["owner_grace_ms"] == 600_000
    assert tok == Server.owner_token(home)
    [hello | _] = for %{"req" => "hello"} = f <- FakeHarness.frames(h), do: f
    assert hello["continue_on_disconnect"] == true
  end

  test "daemon without owner token: one hello under our own name, no owner fields", ctx do
    FakeHarness.stop(ctx.h)
    {:ok, h} = FakeHarness.start(Daemon.paths(ctx.run).api, caps: [])
    {:ok, _} = Supervisor.start(ctx.opts)
    wait(fn -> status(ctx.id) == :idle end)
    frames = FakeHarness.frames(h)
    clients = for %{"req" => "hello", "client" => c} <- frames, do: c
    assert clients != [] and Enum.all?(clients, &(&1 =~ "polianka-elixir"))
    [ct] = for %{"req" => "configure_tools"} = f <- frames, do: f
    refute Map.has_key?(ct["tools"], "owner_token")
    FakeHarness.stop(h)
  end

  test "socket loss restarts Conn+Server and reattaches the same jcode session", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    pid = server_pid(id)
    jsid = Server.info(id).jsid
    :ok = FakeHarness.drop_clients(h)
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :idle end)
    assert Server.info(id).jsid == jsid
    assert Enum.any?(FakeHarness.frames(h), &match?(%{"req" => "attach_session", "session_id" => ^jsid}, &1))
  end

  test "restart budget: errored after 5 restarts in 60 s, never escalates, resume leaves errored", %{id: id, opts: opts} do
    {:ok, sup} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)

    kills =
      for _ <- 1..7, reduce: 0 do
        n ->
          wait(fn -> status(id) in [:idle, :errored] end)

          if status(id) == :idle do
            pid = server_pid(id)
            Process.exit(pid, :kill)
            wait(fn -> server_pid(id) not in [nil, pid] and status(id) != nil end)
            n + 1
          else
            n
          end
      end

    # exactly 5 failures in 60 s: the 6th start parks errored (the old global budget tripped at the 7th)
    assert kills == 5
    wait(fn -> status(id) == :errored end)
    assert length(Polianka.Session.Budget.failures(id)) == 5
    assert Process.alive?(sup)
    # an errored session keeps the message queued (delivered on resume) instead of dropping it
    assert Server.send_message(id, "x") == :ok
    assert :ok = Server.resume(id)
    wait(fn -> status(id) == :idle end)
  end

  test "crash continuity: Server killed mid-turn, durable events go to the edge link once", %{
    id: id,
    h: h,
    home: home,
    opts: opts
  } do
    link = :"link_#{id}"
    # EdgeLink.Client.publish/4 is a durable call for non-delta events: answer it, forward as before
    me = self()
    Process.register(spawn_link(fn -> relay(me) end), link)
    {:ok, _} = Supervisor.start(Keyword.merge(opts, link: link, topic: "t-#{id}"))
    wait(fn -> status(id) == :idle end)
    :ok = Server.send_message(id, "hold please")
    pid = server_pid(id)
    Process.exit(pid, :kill)
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :working end)
    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle and Server.info(id).turns >= 1 end)
    topic = "t-#{id}"
    evs = collect(id, topic)
    ids = for e <- evs, e["type"] != "text_delta", do: e["id"]
    assert ids == Enum.uniq(ids)

    kinds =
      evs |> Enum.map(& &1["type"]) |> Enum.reject(&(&1 in ["message_accepted", "text_delta", "status"])) |> Enum.sort()

    assert kinds == ~w(text_done turn_done user)
    # C37: the run status went working then idle; the connect's starting and idle come first
    statuses = for(%{"type" => "status", "payload" => p} <- evs, do: p["status"])
    assert ["working" | _] = Enum.drop_while(statuses, &(&1 in ["starting", "idle"]))
    assert "idle" == List.last(statuses)
    # the status that opens the turn says so (it clears a declared-done flag); the closing one does not
    stat =
      evs
      |> Enum.filter(&(&1["type"] == "status"))
      |> Enum.drop_while(&(&1["payload"]["status"] in ["starting", "idle"]))

    assert hd(stat)["payload"]["turn_start"] == true
    refute List.last(stat)["payload"]["turn_start"]
    # the prompt is recorded durably (message_accepted carries no content)
    assert [%{"payload" => %{"text" => "hold please"}}] = Enum.filter(evs, &(&1["type"] == "user"))
    assert Enum.all?(evs, &(is_map(&1["payload"]) and not Map.has_key?(&1["payload"], "ev")))
    # the state file carries no outbox or seq, only the session's resumable state
    assert state(home) |> Map.keys() |> Enum.sort() ==
             ~w(adopt_checked bg bg_names clean cost dirty_resumed errored_attempts follow_ups harness id inflight interrupted jsid relaunch seen_cmds turns working)
  end

  test "tool_exec with input is published to the link, without input it is not; tool_done keeps the input", %{
    id: id,
    opts: opts
  } do
    link = :"link_#{id}"
    me = self()
    Process.register(spawn_link(fn -> relay(me) end), link)
    {:ok, _} = Supervisor.start(Keyword.merge(opts, link: link, topic: "t-#{id}"))
    wait(fn -> status(id) == :idle end)
    pid = server_pid(id)
    :sys.replace_state(pid, fn {_, d} -> {:working, d} end)
    send(pid, {:jcode, nil, frame(%{"ev" => "tool_start", "call_id" => "x1", "name" => "bash"})})
    send(pid, {:jcode, nil, frame(%{"ev" => "tool_exec", "call_id" => "x1", "name" => "bash"})})

    send(
      pid,
      {:jcode, nil,
       frame(%{
         "ev" => "tool_exec",
         "call_id" => "x1",
         "name" => "bash",
         "input" => %{"command" => "ls", "intent" => "list"}
       })}
    )

    send(pid, {:jcode, nil, frame(%{"ev" => "tool_done", "call_id" => "x1", "output" => "ok"})})
    evs = collect(id, "t-#{id}")
    assert [%{"payload" => %{"input" => %{"intent" => "list"}}}] = Enum.filter(evs, &(&1["type"] == "tool_exec"))
    assert [%{"payload" => %{"input" => %{"command" => "ls"}}}] = Enum.filter(evs, &(&1["type"] == "tool_done"))
  end

  test "connecting publishes starting first, and the connect settles it to idle", %{id: id, opts: opts} do
    link = :"link_#{id}"
    me = self()
    Process.register(spawn_link(fn -> relay(me) end), link)
    {:ok, _} = Supervisor.start(Keyword.merge(opts, link: link, topic: "t-#{id}"))
    wait(fn -> status(id) == :idle end)
    statuses = for %{"type" => "status", "payload" => p} <- collect(id, "t-#{id}"), do: p["status"]
    assert ["starting" | _] = statuses
    assert List.last(statuses) == "idle"
  end

  defp relay(to) do
    receive do
      {:"$gen_call", from, {:pub, _, _, ev} = m} ->
        GenServer.reply(from, {:ok, ev["id"]})
        send(to, {:"$gen_cast", m})

      m ->
        send(to, m)
    end

    relay(to)
  end

  defp collect(id, topic, acc \\ []) do
    receive do
      {:"$gen_cast", {:pub, ^id, ^topic, ev}} -> collect(id, topic, [ev | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  test "no edge link client: events are dropped, never accumulated", %{id: id, h: h, opts: opts} do
    {:ok, _} = Supervisor.start(Keyword.put(opts, :link, :"no_such_link_#{id}"))
    wait(fn -> status(id) == :idle end)
    :ok = Server.send_message(id, "hold")
    :ok = FakeHarness.release(h)
    wait(fn -> Server.info(id).turns == 1 end)
    i = Server.info(id)
    assert i.published == 0 and i.dropped >= 2
  end

  test "dead subscribers are pruned", %{id: id, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)

    sub =
      spawn(fn ->
        :ok = Server.subscribe(id)

        receive do
          :stop -> :ok
        end
      end)

    wait(fn -> map_size(:sys.get_state(server_pid(id)) |> elem(1) |> Map.get(:subs)) == 1 end)
    send(sub, :stop)
    wait(fn -> map_size(:sys.get_state(server_pid(id)) |> elem(1) |> Map.get(:subs)) == 0 end)
  end

  test "guard fails closed: raises and unknown results block" do
    assert Server.safe_decide(fn -> :allow end) == :allow
    assert Server.safe_decide(fn -> {:block, "no"} end) == {:block, "no"}
    assert Server.safe_decide(fn -> raise "boom" end) == {:block, "guard error"}
    assert Server.safe_decide(fn -> exit(:x) end) == {:block, "guard error"}
    assert Server.safe_decide(fn -> :maybe end) == {:block, "guard error"}
    assert Server.safe_decide(fn -> {:check_tracked, "/a"} end) == {:block, "guard error"}
    assert Server.safe_decide(fn -> {:check_tracked, "/a"} end, true) == {:check_tracked, "/a"}
  end

  test "link events have the EventStore shape" do
    assert %{
             "type" => "turn_done",
             "id" => "j:turn_done:1",
             "payload" => %{"id" => "j:turn_done:1", "x" => 1, "ts" => ts}
           } =
             Server.link_event(%{"ev" => "turn_done", "id" => "j:turn_done:1", "x" => 1})

    assert {:ok, _, 0} = DateTime.from_iso8601(ts)
    # an event that already carries its time keeps it
    assert %{"payload" => %{"ts" => "2026-01-01T00:00:00Z"}} =
             Server.link_event(%{"ev" => "user", "id" => "u", "ts" => "2026-01-01T00:00:00Z"})
  end

  test "a clean stop is not counted; a Conn crash takes the pair down once", %{id: id, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    conn = GenServer.whereis(Server.conn_name(id))
    pid = server_pid(id)
    Process.exit(conn, :boom)
    wait(fn -> server_pid(id) not in [nil, pid] and status(id) == :idle end)
    assert length(Polianka.Session.Budget.failures(id)) == 1, "Conn crash + Server shutdown = one failure"
    :ok = Supervisor.stop(id)
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    assert Polianka.Session.Budget.failures(id) == [], "a fresh session starts with a fresh budget"
  end

  # known pre-existing failure: configure_tools list lacks hub_post (fails alone)
  test "custom Polianka tools: advertised in configure_tools, tool_call answered by tool_result", %{
    id: id,
    h: h,
    opts: opts
  } do
    me = self()

    ctx = %{
      session_id: id,
      topic: "t1",
      cwd: "/w",
      outbox: fn f ->
        send(me, {:outbox, f})
        :ok
      end
    }

    {:ok, _} = Supervisor.start(opts ++ [tool_ctx: ctx, role: "worker"])
    wait(fn -> status(id) == :idle end)
    [ct] = for %{"req" => "configure_tools"} = f <- FakeHarness.frames(h), do: f
    names = for t <- ct["tools"]["custom"] || [], do: t["name"]
    # agents see hub_note / hub_claim; Polianka.Tools.canonical maps them to the stored hub_post
    assert "hub_note" in names
    assert Enum.all?(ct["tools"]["custom"], &(is_map(&1["parameters"]) and is_binary(&1["description"])))
    pid = server_pid(id)

    send(
      pid,
      {:jcode, nil,
       frame(%{"ev" => "tool_call", "call_id" => "c1", "name" => "hub_note", "input" => %{"text" => "hello"}})}
    )

    send(pid, {:jcode, nil, frame(%{"ev" => "tool_call", "call_id" => "c2", "name" => "no_such_tool", "input" => %{}})})
    assert_receive {:outbox, %{"tool" => "hub_post", "args" => %{"takeaway" => "hello"}}}, 5_000
    res = fn cid -> Enum.find(FakeHarness.frames(h), &match?(%{"req" => "tool_result", "call_id" => ^cid}, &1)) end
    r1 = wait(fn -> res.("c1") end)
    refute r1["error"]
    assert r1["output"] =~ "queued"
    r2 = wait(fn -> res.("c2") end)
    assert r2["error"] =~ "unknown custom tool"
    assert status(id) == :idle
  end

  test "a Polianka tool that hangs is answered with an error before jcode's callback timeout", %{
    id: id,
    h: h,
    opts: opts
  } do
    Application.put_env(:polianka, :tool_deadline_ms, 200)
    on_exit(fn -> Application.delete_env(:polianka, :tool_deadline_ms) end)

    ctx = %{
      session_id: id,
      topic: "t1",
      cwd: "/w",
      outbox: fn _ ->
        Process.sleep(30_000)
        :ok
      end
    }

    {:ok, _} = Supervisor.start(opts ++ [tool_ctx: ctx, role: "worker"])
    wait(fn -> status(id) == :idle end)

    send(
      server_pid(id),
      {:jcode, nil,
       frame(%{"ev" => "tool_call", "call_id" => "slow1", "name" => "hub_post", "input" => %{"takeaway" => "x"}})}
    )

    r = wait(fn -> Enum.find(FakeHarness.frames(h), &match?(%{"req" => "tool_result", "call_id" => "slow1"}, &1)) end)
    assert r["error"] =~ "took longer than"
    assert status(id) == :idle
  end

  test "an SDK callback mid-turn leaves no entry in flight once its tool returns", %{id: id, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    pid = server_pid(id)
    :sys.replace_state(pid, fn {_, d} -> {:working, d} end)
    send(pid, {:jcode, nil, frame(%{"ev" => "tool_start", "call_id" => "toolu_1", "name" => "hub_access_request"})})

    send(
      pid,
      {:jcode, nil, frame(%{"ev" => "tool_call", "call_id" => "sdk-1", "name" => "hub_access_request", "input" => %{}})}
    )

    send(pid, {:jcode, nil, frame(%{"ev" => "tool_done", "call_id" => "toolu_1", "output" => "ok"})})
    wait(fn -> elem(:sys.get_state(pid), 1).tool_in == %{} end)
  end

  test "per-role heap caps" do
    assert Server.max_heap_words(:manager) > Server.max_heap_words(nil)
    assert Server.max_heap_words("worker") < Server.max_heap_words(nil)
  end

  test "an adopted session whose saved jcode session is gone stops, never starts a fresh one", %{
    id: id,
    home: home,
    opts: opts
  } do
    File.write!(Path.join(home, "polianka-session.json"), JSON.encode!(%{"jsid" => "session_gone_1"}))
    {:ok, _} = Supervisor.start(Keyword.put(opts, :adopted, true))
    wait(fn -> status(id) == :errored end)
    assert Server.info(id).errored =~ "attach_failed" and Server.info(id).adopted
    assert state(home)["jsid"] == "session_gone_1"
  end

  test "a non-adopted session whose jcode session is gone starts over", %{id: id, home: home, opts: opts} do
    File.write!(Path.join(home, "polianka-session.json"), JSON.encode!(%{"id" => id, "jsid" => "session_gone_2"}))
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    refute state(home)["jsid"] == "session_gone_2"
  end

  # a topic node's first boot: no row of its own, the hub-era one is in the hub's edge_state.db (universal-fish, 12-04)
  defp hub_era(dir, id, jsid) do
    hub = Path.join(dir, "hub")
    File.mkdir_p!(hub)
    key = Path.join(hub, "home/polianka-session.#{id}.json")
    row = %{key: key, v: 1, body: JSON.encode!(%{"id" => id, "jsid" => jsid, "turns" => 7}), updated_ms: 1}
    {:ok, 1} = HubSessions.seed([row], hub)
    db = Path.join(hub, "edge_state.db")
    :ok = Polianka.Config.put_runtime(:test_hub_state_db, db)
    on_exit(fn -> Application.delete_env(:polianka, :test_hub_state_db) end)
  end

  test "a node session with no row of its own attaches the hub-era jcode session", %{
    id: id,
    h: h,
    home: home,
    opts: opts
  } do
    hub_era(Path.dirname(home), id, "session_hub_ok")
    # the node's jcode home holds the hub-era session file (same home path as on the hub)
    File.mkdir_p!(Path.join(home, "sessions"))
    File.write!(Path.join(home, "sessions/session_hub_ok.json"), "{}")
    :sys.replace_state(h, &put_in(&1.sessions["session_hub_ok"], %{status: "idle", turn: 0}))
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    assert %{"jsid" => "session_hub_ok"} = state(home)
    refute Enum.any?(FakeHarness.frames(h), &(&1["req"] == "create_session"))
  end

  test "a hub-era jcode session the node's jcode lacks parks the session, never a fresh one", %{
    id: id,
    h: h,
    home: home,
    opts: opts
  } do
    hub_era(Path.dirname(home), id, "session_hub_gone")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, _} = Supervisor.start(opts)
        wait(fn -> status(id) == :errored end)
      end)

    assert Server.info(id).errored =~ "attach_failed"
    assert state(home)["jsid"] == "session_hub_gone"
    assert log =~ "session_hub_gone" and log =~ "no fresh session"
    refute Enum.any?(FakeHarness.frames(h), &(&1["req"] == "create_session"))
  end

  test "a session never takes another session's jcode session from a shared home", %{id: id, home: home, opts: opts} do
    # the manager's state, as a worker sharing its home sees it
    File.write!(Path.join(home, "polianka-session.json"), JSON.encode!(%{"jsid" => "session_of_the_manager"}))

    File.write!(
      Path.join(home, "polianka-session.manager-x.json"),
      JSON.encode!(%{"id" => "manager-x", "jsid" => "session_of_the_manager"})
    )

    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    mine = Polianka.Persist.get(:session_state, Path.join(home, "polianka-session.#{id}.json"))
    assert mine["id"] == id
    refute mine["jsid"] in [nil, "session_of_the_manager"]
  end

  test "reconnect backoff grows and is capped" do
    assert Server.backoff(0) == 0
    assert Server.backoff(1, 250) == 250
    assert Server.backoff(3, 250) == 1_000
    assert Server.backoff(10, 250) == 5_000
  end

  test "code_change upgrades the v1 map state" do
    {:ok, :idle, %Data{id: "x", turns: 3, vsn: 8, subs: %{}}} =
      Server.code_change(1, :idle, %{id: "x", turns: 3, sock: nil}, [])

    # v2: struct-like map with an outbox and a subs list
    {:ok, :working, %Data{vsn: 8, topic: "y", subs: subs}} =
      Server.code_change(2, :working, %{id: "y", outbox: %{1 => "b"}, seq: 1, subs: [self()]}, [])

    assert Map.values(subs) == [self()]
    # v3: a struct value without bg/swaps/bin_check_ms keeps its monitored subs
    ref = make_ref()
    v3 = %Data{id: "z", turns: 2, subs: %{ref => self()}} |> Map.drop([:bg, :swaps, :bin_check_ms]) |> Map.put(:vsn, 3)

    {:ok, :idle, %Data{vsn: 8, id: "z", turns: 2, subs: %{^ref => _}, swaps: 0} = d} =
      Server.code_change(3, :idle, v3, [])

    assert d.bg == MapSet.new()
    # v4: no adopted flag
    v4 = d |> Map.drop([:adopted]) |> Map.put(:vsn, 4)
    {:ok, :idle, %Data{vsn: 8, adopted: false, id: "z"}} = Server.code_change(4, :idle, v4, [])
    # current state passes through
    {:ok, :idle, ^d} = Server.code_change(4, :idle, d, [])
  end

  test "call/3 waits for jcode's reply: live catalog with refresh, refusals as errors", %{id: id, h: h, opts: opts} do
    :ok =
      FakeHarness.set_catalog(h, %{
        models: ["claude-opus-4-7"],
        routes: [%{provider: "Claude", model: "claude-opus-4-7", available: true}],
        refreshed: %{models: ["claude-opus-4-7", "claude-future-9"], routes: []},
        refuse_efforts: ["xhigh"]
      })

    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    req = fn body -> Server.call(id, body, 1_000) end
    assert {:ok, %{"ev" => "models", "models" => ["claude-opus-4-7"]}} = req.(%{req: "list_models"})
    assert [%{"provider" => "anthropic", "id" => "claude-opus-4-7"}] = Polianka.Jcode.Catalog.live(req)
    rows = Polianka.Jcode.Catalog.live(req, refresh: true, wait_ms: 2_000, poll_ms: 20)
    assert Enum.map(rows, & &1["id"]) == ["claude-opus-4-7", "claude-future-9"]
    assert {:error, "invalid_request: effort xhigh" <> _} = req.(%{req: "set_reasoning_effort", effort: "xhigh"})
    assert {:ok, "off"} = Polianka.Jcode.Catalog.apply_thinking(req, "off")

    assert Enum.any?(
             FakeHarness.frames(h),
             &(&1["req"] == "set_reasoning_effort" and &1["effort"] == "none" and &1["session_id"] == "fake-1")
           )

    # notify_auth_changed carries no session id
    assert {:ok, _} = req.(%{req: "notify_auth_changed", provider: "claude", session_id: nil})
    assert [f] = for(%{"req" => "notify_auth_changed"} = f <- FakeHarness.frames(h), do: f)
    refute Map.has_key?(f, "session_id")
    # no reply: a timeout, and the session keeps working
    :ok = FakeHarness.set_catalog(h, %{silent: ["set_model"]})
    assert {:error, :timeout} = Server.call(id, %{req: "set_model", model: "x"}, 100)
    assert status(id) == :idle
  end

  test "cost and served model persist in the state file and are seeded on restart", %{id: id, home: home, opts: opts} do
    cost = %{
      "total" => 1.25,
      "by_model" => %{"anthropic/claude-opus-4-6" => 1.25},
      "unpriced" => %{},
      "tokens" => 4200,
      "model" => "claude-opus-4-6",
      "provider" => "anthropic"
    }

    File.write!(
      Path.join(home, "polianka-session.#{id}.json"),
      JSON.encode!(%{"id" => id, "turns" => 3, "cost" => cost})
    )

    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
    i = Server.info(id)
    assert i.model == "claude-opus-4-6"
    assert i.cost["cost_usd"] == 1.25 and i.cost["tokens"] == 4200
    # written back on the next state write, not reset to $0
    assert %{"total" => 1.25, "tokens" => 4200, "model" => "claude-opus-4-6"} = state(home)["cost"]
  end

  describe "recovery helpers" do
    test "errored retry delay grows, is jittered and capped" do
      for _ <- 1..50 do
        assert Server.errored_delay(0, 1000, 60_000) in 800..1200
        assert Server.errored_delay(3, 1000, 60_000) in 6400..9600
        assert Server.errored_delay(30, 1000, 60_000) <= 60_000
      end
    end

    test "resume note names the tool that was cut off" do
      n = Server.resume_note(true, [], %{"tool" => "bash"}, [])
      assert n =~ "`bash`"
      refute Server.resume_note(true, [], nil, []) =~ "call whose result"
      assert Server.resume_note(false, [], nil, []) == nil
    end
  end

  test "an explicit resume of an errored session resets the budget and waits for its start", %{id: id, opts: opts} do
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)

    for _ <- 1..5 do
      wait(fn -> status(id) == :idle end)
      pid = server_pid(id)
      Process.exit(pid, :kill)
      wait(fn -> server_pid(id) not in [nil, pid] and status(id) != nil end)
    end

    wait(fn -> status(id) == :errored end)
    assert {"errored", _} = :sys.get_state(Server.via(id)) |> elem(1) |> Map.get(:last_status)
    assert :ok = Server.resume_wait(id, 5_000)
    assert status(id) == :idle
    assert Polianka.Session.Budget.failures(id) == []
    assert {"idle", "resumed"} = :sys.get_state(Server.via(id)) |> elem(1) |> Map.get(:last_status)
  end

  test "an explicit resume whose start fails returns the failure", %{id: id, home: home, opts: opts} do
    File.write!(Path.join(home, "polianka-session.json"), JSON.encode!(%{"jsid" => "session_gone_3"}))
    {:ok, _} = Supervisor.start(Keyword.put(opts, :adopted, true))
    wait(fn -> status(id) == :errored end)
    assert {"errored", why} = :sys.get_state(Server.via(id)) |> elem(1) |> Map.get(:last_status)
    assert why =~ "attach_failed"
    assert {:error, e} = Server.resume_wait(id, 5_000)
    assert e =~ "attach_failed"
    assert status(id) == :errored
    assert Server.resume_wait("st-none-#{id}", 100) == {:error, "session not running"}
  end

  test "short_reason: the refusal text, not the nested tuple" do
    why =
      {:daemon_start,
       {:error, {:ensure_failed, "refusing writable bind /p (write /p/**): live state (Polianka.Sandbox.Blocklist)"}}}

    assert Server.short_reason(why) ==
             "refusing writable bind /p (write /p/**): live state (Polianka.Sandbox.Blocklist)"

    assert Server.short_reason({:attach_failed, "gone"}) == "attach_failed: gone"
    assert String.length(Server.short_reason(String.duplicate("x", 500))) == 200
  end
end
