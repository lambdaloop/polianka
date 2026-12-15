defmodule Polianka.EdgeLink.HubRunTest do
  use ExUnit.Case, async: false
  alias Polianka.Actions.Liveness
  alias Polianka.EdgeLink.{Core, HubRun}
  alias Polianka.Records.ReconcilerKit

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Polianka.Config.put_test(:remote_edges, true)

    for rel <- [
          "scripts/hot-reload.sh",
          "scripts/restart.sh",
          "scripts/deploy-jcode.sh",
          "scripts/relaunch-stale.sh",
          "scripts/live-probe.sh"
        ] do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "exit 0\n")
    end

    File.mkdir_p!(Path.join(dir, "jcode"))
    test = self()

    exec = fn argv, opts ->
      send(test, {:exec, argv, opts})
      %{code: 0, signal: nil, stdout: "reloaded\n", stderr: "", timed_out: false, error: nil}
    end

    %{dir: dir, exec: exec, edges: %{"ws1" => %{up: true, since: 0}, "down" => %{up: false, since: 0}}}
  end

  defp frame(args, id),
    do: %{"t" => "tool_req", "req_id" => id, "tool" => "_hub_run", "args" => args}

  # opts: :id (the request id, default hub-run-1) and any HubRun opts (exec, checkout, edges)
  defp run(ctx, edge, args, extra \\ []) do
    {id, extra} = Keyword.pop(extra, :id, "hub-run-1")
    defaults = [checkout: ctx.dir, exec: ctx.exec, edges: ctx.edges]
    HubRun.res(edge, frame(args, id), Keyword.merge(defaults, extra))
  end

  defp status(ctx, rid) do
    HubRun.res(
      "ws1",
      %{"t" => "tool_req", "req_id" => "hub-status-1", "tool" => "_hub_run_status", "args" => %{"req_id" => rid}},
      checkout: ctx.dir,
      edges: ctx.edges
    )
  end

  test "hot reload runs its fixed script in a systemd scope in the checkout", ctx do
    res = run(ctx, "ws1", %{"action" => "hot-reload-polianka-elixir"})

    assert %{"t" => "tool_res", "req_id" => "hub-run-1", "ok" => true, "details" => d} = res
    assert d["state"] == "done" and d["ok"] == true
    assert d["exit"] == 0 and d["action"] == "hot-reload-polianka-elixir" and d["output"] == "reloaded\n"

    assert_received {:exec, argv, opts}

    assert argv == [
             "systemd-run",
             "--user",
             "--scope",
             "--quiet",
             "--unit=polianka-hub-run-1.scope",
             "--",
             "bash",
             Path.join(ctx.dir, "scripts/hot-reload.sh")
           ]

    assert opts.cwd == ctx.dir and opts.timeout_ms == 900_000
  end

  test "a topic node's request over its topic link runs without a paired edge, and its status reads the file", ctx do
    Polianka.Config.put_test(:remote_edges, false)
    opts = [checkout: ctx.dir, exec: ctx.exec, edges: %{}]
    req = frame(%{"action" => "hot-reload-polianka-elixir"}, "hub-run-topic")

    assert %{"ok" => true, "details" => %{"state" => "done", "exit" => 0}} = HubRun.topic_res("t_a", req, opts)
    assert_received {:exec, _, _}
    assert File.exists?(Path.join(ctx.dir, "var/hub-run/hub-run-topic.json"))

    st = %{
      "t" => "tool_req",
      "req_id" => "hub-status-t",
      "tool" => "_hub_run_status",
      "args" => %{"req_id" => "hub-run-topic"}
    }

    assert %{"ok" => true, "details" => %{"state" => "done"}} = HubRun.topic_res("t_a", st, opts)
    assert %{"ok" => false, "text" => "_hub_run refused: bad request"} = HubRun.topic_res("", req, opts)
  end

  test "the script gets the run's verdict file as POLIANKA_ACTION_RESULT", ctx do
    run(ctx, "ws1", %{"action" => "hot-reload-polianka-elixir"}, id: "hub-run-file")
    assert_received {:exec, _, opts}
    assert {"POLIANKA_ACTION_RESULT", file} = List.keyfind(opts.env, "POLIANKA_ACTION_RESULT", 0)
    assert file == Path.join(ctx.dir, "var/hub-run/hub-run-file.json")
  end

  test "restart runs restart.sh with its own timeout", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"})
    assert_received {:exec, argv, opts}
    assert List.last(argv) == Path.join(ctx.dir, "scripts/restart.sh")
    assert opts.timeout_ms == 300_000
  end

  test "deploy takes the jcode checkout and the commit sha, nothing else, with its own timeout", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "deploy", "sha" => "4d8572b6"})

    assert_received {:exec, argv, opts}

    assert Enum.take(argv, -4) == [
             "bash",
             Path.join(ctx.dir, "scripts/deploy-jcode.sh"),
             Path.join(ctx.dir, "jcode"),
             "4d8572b6"
           ]

    assert opts.timeout_ms == 1_800_000
  end

  test "relaunch-stale-sessions runs its script with dry_run in the checkout, with its own timeout", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "relaunch-stale-sessions", "dry_run" => "false"})

    assert_received {:exec, argv, opts}
    assert Enum.take(argv, -3) == ["bash", Path.join(ctx.dir, "scripts/relaunch-stale.sh"), "false"]
    assert opts.timeout_ms == 240_000
  end

  test "relaunch-stale-sessions is a dry run unless dry_run is literally false, and refuses any other value", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "relaunch-stale-sessions"})
    assert_received {:exec, argv, _}
    assert List.last(argv) == "true"

    assert %{"ok" => true} =
             run(ctx, "ws1", %{"action" => "relaunch-stale-sessions", "dry_run" => false}, id: "hub-run-2")

    assert_received {:exec, argv, _}
    assert List.last(argv) == "false"

    for bad <- ["maybe", "false; rm -rf /", 0] do
      assert %{"ok" => false, "text" => text} =
               run(ctx, "ws1", %{"action" => "relaunch-stale-sessions", "dry_run" => bad},
                 id: "hub-run-bad-#{:erlang.phash2(bad)}"
               )

      assert text =~ "dry_run must be true or false"
    end

    refute_received {:exec, _, _}
  end

  @topic "t_01M7RSD40DESBM5PFYE2XH9JFC"
  @session "s_01M7RSK71ZP0EJNDVY621WQXJ4"

  test "live-probe runs its script with the topic and session ids in the checkout, with its own timeout", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "live-probe", "topic" => @topic, "session" => @session})

    assert_received {:exec, argv, opts}
    assert Enum.take(argv, -4) == ["bash", Path.join(ctx.dir, "scripts/live-probe.sh"), @topic, @session]
    assert opts.timeout_ms == 120_000
  end

  test "live-probe refuses an id that is not a topic id or a session id, before anything runs", ctx do
    bad = [
      {"t_x;rm -rf /", @session},
      {@topic, "x_01"},
      {@topic, "s_a b"},
      {@topic, "s_a\"b"},
      {@topic, nil},
      {nil, @session}
    ]

    for {topic, session} <- bad do
      assert %{"ok" => false, "text" => text} =
               run(ctx, "ws1", %{"action" => "live-probe", "topic" => topic, "session" => session},
                 id: "hub-run-probe-#{:erlang.phash2({topic, session})}"
               )

      assert text =~ "live-probe needs a topic id and a session id"
    end

    refute_received {:exec, _, _}
  end

  test "a failed run is a done verdict with ok false, and the text says failed", ctx do
    failing = fn argv, opts ->
      send(self(), {:exec, argv, opts})
      %{code: 3, signal: nil, stdout: "no restart\n", stderr: "", timed_out: false, error: nil}
    end

    res = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: failing, id: "hub-run-fail")
    assert %{"ok" => true, "text" => text, "details" => %{"state" => "done", "ok" => false, "exit" => 3}} = res
    assert text =~ "failed (exit 3)"

    # the verdict stays on core: a restarted topic asks for it by the request id
    assert %{"ok" => true, "details" => %{"state" => "done", "ok" => false, "exit" => 3}} =
             status(ctx, "hub-run-fail")
  end

  test "the script's own verdict keeps its ok and its line: a rollback is reported as one", ctx do
    rolled = fn argv, opts ->
      send(self(), {:exec, argv, opts})
      {_, file} = List.keyfind(opts.env, "POLIANKA_ACTION_RESULT", 0)

      File.write!(
        file,
        ~s|{"state":"done","ok":false,"ms":5,"line":"restart-polianka-elixir exit 1 (rolled back to /r/prev)"}\n|
      )

      %{code: 1, signal: nil, stdout: "", stderr: "", timed_out: false, error: nil}
    end

    res = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: rolled, id: "hub-run-rb")
    assert %{"ok" => true, "text" => text, "details" => %{"ok" => false, "line" => line}} = res
    assert line =~ "rolled back to /r/prev"
    assert text == line
  end

  test "a repeat request answers from the record and runs nothing again", ctx do
    assert %{"ok" => true, "details" => %{"ok" => true}} =
             run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, id: "hub-run-keep")

    assert_received {:exec, _, _}

    assert %{"ok" => true, "details" => %{"state" => "done", "ok" => true}} =
             run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, id: "hub-run-keep")

    refute_received {:exec, _, _}
  end

  test "status for a request core has no record of is refused", ctx do
    assert %{"ok" => false, "text" => text} = status(ctx, "hub-run-nope")
    assert text =~ "no record"
  end

  test "a request id that is not hub-run-shaped is refused, nothing runs", ctx do
    assert %{"ok" => false, "text" => text} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, id: "../x")
    assert text =~ "bad request id"
    refute_received {:exec, _, _}
  end

  test "unknown names are refused without running anything", ctx do
    res = run(ctx, "ws1", %{"action" => "rm -rf /"})
    assert %{"ok" => false, "text" => text} = res
    assert text =~ "not a hub release action"
    refute_received {:exec, _, _}
  end

  test "deploy without a sha, or with a shell-like one, is refused", ctx do
    for args <- [%{"action" => "deploy"}, %{"action" => "deploy", "sha" => "x; rm -rf /"}] do
      assert %{"ok" => false, "text" => text} = run(ctx, "ws1", args)
      assert text =~ "needs a commit sha"
    end

    refute_received {:exec, _, _}
  end

  test "an edge that is not paired and up is refused", ctx do
    assert %{"ok" => false, "text" => text} = run(ctx, "down", %{"action" => "deploy", "sha" => "4d8572b6"})
    assert text =~ "not paired and up"
    assert %{"ok" => false} = run(ctx, "nobody", %{"action" => "restart-polianka-elixir"})
    refute_received {:exec, _, _}
  end

  test "a core without remote edges refuses", ctx do
    Polianka.Config.put_test(:remote_edges, false)
    assert %{"ok" => false, "text" => text} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"})
    assert text =~ "does not accept remote edges"
    refute_received {:exec, _, _}
  end

  test "a missing script is refused", ctx do
    File.rm!(Path.join(ctx.dir, "scripts/restart.sh"))
    assert %{"ok" => false, "text" => text} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"})
    assert text =~ "scripts/restart.sh is missing"
    refute_received {:exec, _, _}
  end

  test "one run per action at a time; the name is free again after it ends", ctx do
    test = self()

    gated = fn argv, opts ->
      send(test, {:started, self()})

      receive do
        :go -> :ok
      end

      ctx.exec.(argv, opts)
    end

    task =
      Task.async(fn ->
        run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: gated, id: "hub-run-first")
      end)

    assert_receive {:started, runner}, 5_000

    busy = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: ctx.exec, id: "hub-run-busy")
    assert %{"ok" => false, "text" => text} = busy
    assert text =~ "already running"

    # another action is not blocked by it
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "hot-reload-polianka-elixir"}, id: "hub-run-other")

    send(runner, :go)
    assert %{"ok" => true} = Task.await(task)
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, id: "hub-run-after")
  end

  test "core routes _hub_run to the runner and pushes the answer to the edge socket", ctx do
    assert :ok =
             Core.tool_req("ws1", frame(%{"action" => "hot-reload-polianka-elixir"}, "hub-run-9"), self(),
               checkout: ctx.dir,
               exec: ctx.exec,
               edges: ctx.edges
             )

    assert_receive {:edge_push, %{"req_id" => "hub-run-9", "ok" => true}}, 5_000
    assert_received {:exec, _, _}
  end

  # a running record another core wrote (core restarted mid-run): the run is gone unless its scope still runs
  defp ghost(ctx, id, extra) do
    file = Path.join(ctx.dir, "var/hub-run/#{id}.json")
    File.mkdir_p!(Path.dirname(file))

    base = %{"state" => "running", "action" => "deploy", "req_id" => id, "started_ms" => System.os_time(:millisecond)}
    File.write!(file, JSON.encode!(Map.merge(base, extra)))
    file
  end

  defp status(ctx, rid, extra) do
    HubRun.res(
      "ws1",
      %{"t" => "tool_req", "req_id" => "hub-status-1", "tool" => "_hub_run_status", "args" => %{"req_id" => rid}},
      Keyword.merge([checkout: ctx.dir, edges: ctx.edges], extra)
    )
  end

  test "core restart: a running record whose scope is not active is settled failed, child gone, once", ctx do
    owner = %{"core_pid" => "1", "boot_id" => Liveness.boot_id(), "unit" => "polianka-hub-run-g.scope"}
    file = ghost(ctx, "hub-run-g", owner)

    res = status(ctx, "hub-run-g", unit_active?: fn "polianka-hub-run-g.scope" -> false end)
    assert %{"ok" => true, "text" => text, "details" => d} = res
    assert d["state"] == "done" and d["ok"] == false and d["gone"] == true
    assert text =~ "deploy failed: child gone" and d["why"] =~ "not active"

    # durable and idempotent: a later ask (or a repeated _hub_run) answers the same verdict and runs nothing
    assert JSON.decode!(File.read!(file))["state"] == "done"
    assert %{"details" => ^d} = status(ctx, "hub-run-g", unit_active?: fn _ -> raise "not asked again" end)
    assert %{"details" => ^d} = run(ctx, "ws1", %{"action" => "deploy", "sha" => "4d8572b6"}, id: "hub-run-g")
    refute_received {:exec, _, _}
  end

  test "core restart: a running record whose scope is still active stays running", ctx do
    ghost(ctx, "hub-run-live", %{"core_pid" => "1", "unit" => "polianka-hub-run-live.scope"})
    res = status(ctx, "hub-run-live", unit_active?: fn _ -> true end)
    assert %{"details" => %{"state" => "running"}} = res
  end

  test "core restart: a legacy running record without an owner is gone", ctx do
    ghost(ctx, "hub-run-old", %{})
    assert %{"details" => d} = status(ctx, "hub-run-old", unit_active?: fn _ -> true end)
    assert d["state"] == "done" and d["gone"] == true and d["why"] =~ "no owner"
  end

  test "a running record of this core whose run is no longer registered is gone; a registered one is alive", ctx do
    ghost(ctx, "hub-run-mine", %{"core_pid" => System.pid(), "unit" => "polianka-hub-run-mine.scope"})
    {:ok, _} = Registry.register(Polianka.Registry, {:hub_run, "deploy"}, "hub-run-mine")
    assert %{"details" => %{"state" => "running"}} = status(ctx, "hub-run-mine", [])
    Registry.unregister(Polianka.Registry, {:hub_run, "deploy"})
    assert %{"details" => %{"state" => "done", "gone" => true}} = status(ctx, "hub-run-mine", [])
  end

  test "a fresh run records its owner: core os pid, boot id and its scope unit", ctx do
    test = self()

    peek = fn argv, opts ->
      send(test, {:file, JSON.decode!(File.read!(Path.join(ctx.dir, "var/hub-run/hub-run-own.json")))})
      ctx.exec.(argv, opts)
    end

    run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: peek, id: "hub-run-own")
    assert_received {:file, m}
    assert m["state"] == "running" and m["core_pid"] == System.pid() and m["unit"] == "polianka-hub-run-own.scope"
    assert m["boot_id"] == Liveness.boot_id()
  end

  describe "records: _hub_run as a reload request (switch reload new)" do
    alias Polianka.Records.{Requests, Runner, Store}

    setup ctx, do: records(ctx, ctx.exec)

    # a store and the hub's reload runner on it (its runs use `exec`), as core/supervisor.ex starts it
    defp records(ctx, exec, store \\ ReconcilerKit.start_store(:event_store)) do
      runner =
        start_supervised!(
          {Runner,
           store: store,
           reconciler: Requests.Reload,
           owner: "hub",
           kinds: ["reload"],
           sweep_ms: 200,
           state: %{store: store, hub_run: [checkout: ctx.dir, exec: exec]}},
          id: {:reload_runner, make_ref()}
        )

      Map.merge(ctx, %{store: store, runner: runner})
    end

    defp topic_opts(ctx, extra \\ []),
      do:
        Keyword.merge(
          [checkout: ctx.dir, exec: ctx.exec, edges: %{}, records_store: ctx.store, runner: ctx.runner],
          extra
        )

    defp st_frame(rid),
      do: %{"t" => "tool_req", "req_id" => "hub-status-r", "tool" => "_hub_run_status", "args" => %{"req_id" => rid}}

    test "new: the run is a reload request owned by hub, ended done with the verdict", ctx do
      req = frame(%{"action" => "hot-reload-polianka-elixir"}, "hub-run-rec")

      assert %{"ok" => true, "details" => %{"state" => "done"}} = HubRun.topic_res("t_a", req, topic_opts(ctx))
      r = Requests.get(ctx.store, "reload", "hub-run-rec")
      assert r.state == "done" and r.owner == "hub" and r.topic == "t_a"
      assert r.data["action"] == "hot-reload-polianka-elixir"
      assert r.data["result"]["ok"] == true and r.data["result"]["exit"] == 0

      # status reads the record, also when the verdict file is gone
      File.rm!(Path.join(ctx.dir, "var/hub-run/hub-run-rec.json"))

      assert %{"ok" => true, "details" => %{"state" => "done", "ok" => true}} =
               HubRun.topic_res("t_a", st_frame("hub-run-rec"), topic_opts(ctx))

      # a repeated _hub_run for the same id runs nothing and answers from the record
      assert_received {:exec, _, _}
      assert %{"details" => %{"state" => "done"}} = HubRun.topic_res("t_a", req, topic_opts(ctx))
      refute_received {:exec, _, _}
    end

    test "new: a failed run ends the request failed with its reason", ctx do
      bad = fn _argv, _opts -> %{code: 3, stdout: "nope", timed_out: false, error: nil} end
      req = frame(%{"action" => "restart-polianka-elixir"}, "hub-run-bad")
      ctx = records(ctx, bad)

      assert %{"details" => %{"ok" => false}} = HubRun.topic_res("t_a", req, topic_opts(ctx, exec: bad))
      r = Requests.get(ctx.store, "reload", "hub-run-bad")
      assert r.state == "failed" and r.reason =~ "failed (exit 3)"
    end

    test "new: a refused plan ends the request failed", ctx do
      req = frame(%{"action" => "rm-rf"}, "hub-run-no")
      assert %{"ok" => false} = HubRun.topic_res("t_a", req, topic_opts(ctx))
      assert %{state: "failed", reason: "_hub_run refused: " <> _} = Requests.get(ctx.store, "reload", "hub-run-no")
    end

    test "new: a running request whose file says done is settled from the file on status", ctx do
      {:ok, _} = Requests.Reload.submit(ctx.store, "hub", "hub", "hub-run-late", %{"action" => "deploy"}, topic: "t_a")
      {:ok, _} = Store.advance(ctx.store, "hub", "reload", "hub-run-late", "running")
      file = Path.join(ctx.dir, "var/hub-run/hub-run-late.json")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, JSON.encode!(%{"state" => "done", "ok" => true, "action" => "deploy", "line" => "deploy ok"}))

      assert %{"details" => %{"state" => "done"}} = HubRun.topic_res("t_a", st_frame("hub-run-late"), topic_opts(ctx))
      # the status asks the runner for a pass; the runner ends the request from the file, nothing runs
      assert Polianka.TestWait.until(fn ->
               match?(%{state: "done"}, Requests.get(ctx.store, "reload", "hub-run-late"))
             end)

      refute_received {:exec, _, _}
    end

    test "new: an edge request switches on the edge's command topic", ctx do
      assert %{"ok" => true} =
               run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, records_store: ctx.store, runner: ctx.runner)

      assert %{state: "done", topic: "_cmd:ws1"} = Requests.get(ctx.store, "reload", "hub-run-1")
    end

    test "new: a record write that fails logs and runs the old path", ctx do
      req = frame(%{"action" => "hot-reload-polianka-elixir"}, "hub-run-fb")
      broken = fn _store, _writer, _kind, _id, _fields -> {:error, :disk_full} end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{"ok" => true, "details" => %{"state" => "done"}} =
                   HubRun.topic_res("t_a", req, topic_opts(ctx, submit: broken))
        end)

      assert log =~ "hub-run-fb" and log =~ "disk_full"
      assert_received {:exec, _, _}
      assert Requests.get(ctx.store, "reload", "hub-run-fb") == nil
    end

    test "new: the runner starts a request id once, also when it is asked again while it runs", ctx do
      test = self()
      gate = make_ref()

      slow = fn argv, opts ->
        send(test, {:exec, argv, opts})
        receive do: (^gate -> :ok)
        %{code: 0, signal: nil, stdout: "ok\n", stderr: "", timed_out: false, error: nil}
      end

      ctx = records(ctx, slow)
      req = frame(%{"action" => "hot-reload-polianka-elixir"}, "hub-run-once")
      caller = Task.async(fn -> HubRun.topic_res("t_a", req, topic_opts(ctx)) end)
      assert_receive {:exec, _, _}, 5_000

      # the run is the registered child: more passes and a repeated _hub_run start nothing
      [{child, "hub-run-once"}] = Registry.lookup(Polianka.Registry, {:hub_run, "hot-reload-polianka-elixir"})
      on_exit(fn -> send(child, gate) end)

      assert Polianka.TestWait.until(fn ->
               match?(%{state: "running"}, Requests.get(ctx.store, "reload", "hub-run-once"))
             end)

      for _ <- 1..3, do: Runner.pull(ctx.runner)
      send(child, gate)

      assert %{"ok" => true, "details" => %{"state" => "done"}} = Task.await(caller, 10_000)
      assert %{"details" => %{"state" => "done"}} = HubRun.topic_res("t_a", req, topic_opts(ctx))
      refute_received {:exec, _, _}
      assert %{state: "done"} = Requests.get(ctx.store, "reload", "hub-run-once")
    end

    test "new: a written request with no runner up runs in the asking process and the record follows later", ctx do
      req = frame(%{"action" => "hot-reload-polianka-elixir"}, "hub-run-solo")
      store = ReconcilerKit.start_store(:event_store)
      opts = topic_opts(%{ctx | store: store}, runner: :no_such_reload_runner)

      assert %{"ok" => true, "details" => %{"state" => "done"}} = HubRun.topic_res("t_a", req, opts)
      assert_received {:exec, _, _}
      # the record is still open: the hub runner ends it from the file once it is up
      assert %{state: "new"} = Requests.get(store, "reload", "hub-run-solo")
      ctx = records(ctx, ctx.exec, store)

      assert Polianka.TestWait.until(fn ->
               match?(%{state: "done"}, Requests.get(ctx.store, "reload", "hub-run-solo"))
             end)

      refute_received {:exec, _, _}
    end
  end
end
