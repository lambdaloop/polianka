defmodule Polianka.EdgeLink.HubRunTest do
  use ExUnit.Case, async: false
  alias Polianka.Actions.Liveness
  alias Polianka.EdgeLink.{Core, HubRun}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Polianka.Config.put_test(:remote_edges, true)

    for rel <- ["scripts/hot-reload.sh", "scripts/restart.sh", "scripts/deploy-jcode.sh"] do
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
end
