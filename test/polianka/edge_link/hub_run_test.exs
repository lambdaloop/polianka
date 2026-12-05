defmodule Polianka.EdgeLink.HubRunTest do
  use ExUnit.Case, async: false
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

  defp frame(args, id \\ "hub-run-1"),
    do: %{"t" => "tool_req", "req_id" => id, "tool" => "_hub_run", "args" => args}

  defp run(ctx, edge, args, extra \\ []) do
    defaults = [checkout: ctx.dir, exec: ctx.exec, edges: ctx.edges]
    HubRun.res(edge, frame(args), Keyword.merge(defaults, extra))
  end

  test "hot reload runs its fixed script in a systemd scope in the checkout", ctx do
    res = run(ctx, "ws1", %{"action" => "hot-reload-polianka-elixir"})

    assert %{"t" => "tool_res", "req_id" => "hub-run-1", "ok" => true, "details" => d} = res
    assert d["exit"] == 0 and d["action"] == "hot-reload-polianka-elixir" and d["output"] == "reloaded\n"

    assert_received {:exec, argv, opts}

    assert argv == [
             "systemd-run",
             "--user",
             "--scope",
             "--quiet",
             "--",
             "bash",
             Path.join(ctx.dir, "scripts/hot-reload.sh")
           ]

    assert opts.cwd == ctx.dir and opts.timeout_ms == 900_000
  end

  test "restart runs restart.sh with its own timeout", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"})
    assert_received {:exec, argv, opts}
    assert List.last(argv) == Path.join(ctx.dir, "scripts/restart.sh")
    assert opts.timeout_ms == 300_000
  end

  test "deploy takes the jcode checkout and the commit sha, nothing else", ctx do
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "deploy", "sha" => "4d8572b6"})

    assert_received {:exec, argv, _opts}

    assert Enum.take(argv, -4) == [
             "bash",
             Path.join(ctx.dir, "scripts/deploy-jcode.sh"),
             Path.join(ctx.dir, "jcode"),
             "4d8572b6"
           ]
  end

  test "a non-zero exit answers ok true with the exit code, and the text says failed", ctx do
    failing = fn argv, opts ->
      send(self(), {:exec, argv, opts})
      %{code: 3, signal: nil, stdout: "no restart\n", stderr: "", timed_out: false, error: nil}
    end

    res = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: failing)
    assert %{"ok" => true, "text" => text, "details" => %{"exit" => 3}} = res
    assert text =~ "failed (exit 3)"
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

    task = Task.async(fn -> run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: gated) end)
    assert_receive {:started, runner}, 5_000

    busy = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"}, exec: ctx.exec)
    assert %{"ok" => false, "text" => text} = busy
    assert text =~ "already running"

    # another action is not blocked by it
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "hot-reload-polianka-elixir"})

    send(runner, :go)
    assert %{"ok" => true} = Task.await(task)
    assert %{"ok" => true} = run(ctx, "ws1", %{"action" => "restart-polianka-elixir"})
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
end
