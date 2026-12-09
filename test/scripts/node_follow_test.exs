defmodule Polianka.Scripts.NodeFollowTest do
  # scripts/node-follow.sh and the pending mark in scripts/node-hot-load.sh, against fake topic nodes. A copy of socat in a
  # fake release (erts-1/bin/beam.smp) serves cli.sock with a bash handler (ping, status, attach, stop), so the follower
  # reads a real process that runs a release dir. A fake bin/polianka-node starts the node of the release it is given,
  # or fails for the release named in fake.fail. Nothing here touches the hub's topics or nodes.
  use ExUnit.Case, async: false

  @follow Path.expand("scripts/node-follow.sh")
  @hot Path.expand("scripts/node-hot-load.sh")

  @handler ~S"""
  #!/usr/bin/env bash
  # fake node request handler: one JSON request on stdin, one reply line on stdout; PPID is the fake node's process
  read -r req
  dir=$FAKE_DIR
  node=$(cat "$dir/fake.pid")
  verb=$(jq -r '.verb // empty' <<< "$req")
  echo "$verb" >> "$dir/fake.requests"
  case "$verb" in
    ping) echo '{"ok":true,"pong":true}' ;;
    status)
      live=$(cat "$dir/fake.live" 2>/dev/null || echo 0)
      holders='{}'
      if [ -s "$dir/fake.attached" ]; then
        holders=$(awk 'BEGIN{printf "{"} {printf "%s\"%s\":{\"kind\":\"%s\"}", (NR>1?",":""), $1, $2} END{printf "}"}' "$dir/fake.attached")
      fi
      echo "{\"ok\":true,\"os_pid\":$node,\"live\":$live,\"holders\":$holders,\"closing\":false,\"release\":null}" ;;
    attach) jq -r '"\(.pid) \(.kind)"' <<< "$req" >> "$dir/fake.attached"; echo '{"ok":true,"holders":1}' ;;
    stop) echo '{"ok":true,"stopping":true}'; kill -TERM "$node" ;;
    hot_load) cat "$dir/fake.hot" 2>/dev/null || echo '{"ok":false,"error":"unknown verb"}' ;;
    *) echo '{"ok":false,"error":"unknown verb"}' ;;
  esac
  """

  @launcher ~S"""
  #!/usr/bin/env bash
  # fake bin/polianka-node start <id>: starts the node of POLIANKA_RELEASE, or fails when fake.fail names its release
  dir=$FAKE_TOPICS/$2
  rel=$(dirname "$(dirname "$POLIANKA_RELEASE")")
  echo "start $rel" >> "$dir/fake-launch.log"
  if [ -f "$FAKE_TOPICS/fake.fail" ] && [ "$(cat "$FAKE_TOPICS/fake.fail")" = "$(basename "$rel")" ]; then exit 1; fi
  FAKE_DIR="$dir" FAKE_REL="$rel" nohup "$rel/erts-1/bin/beam.smp" UNIX-LISTEN:"$dir/cli.sock",fork,unlink-early EXEC:"$FAKE_HANDLER" >/dev/null 2>&1 </dev/null &
  echo $! > "$dir/fake.pid"
  for _ in $(seq 100); do [ -S "$dir/cli.sock" ] && exit 0; sleep 0.1; done
  exit 1
  """

  setup do
    socat = System.find_executable("socat") || flunk("socat is needed for the fake topic node")
    base = Path.join(System.tmp_dir!(), "pe-nf-#{System.unique_integer([:positive])}")
    topic = Path.join(base, "t1")
    File.mkdir_p!(topic)
    handler = Path.join(base, "handler.sh")
    launcher = Path.join(base, "launcher.sh")
    File.write!(handler, @handler)
    File.write!(launcher, @launcher)
    File.chmod!(handler, 0o755)
    File.chmod!(launcher, 0o755)

    on_exit(fn ->
      stop_fakes(topic)
      File.rm_rf(base)
    end)

    {:ok, base: base, topic: topic, socat: socat, handler: handler, launcher: launcher}
  end

  defp stop_fakes(topic) do
    for f <- ~w(fake.pid fake.holder), do: kill_file(Path.join(topic, f))
  end

  defp kill_file(path) do
    case File.read(path) do
      {:ok, pid} -> System.cmd("kill", ["-9", String.trim(pid)], stderr_to_stdout: true, env: [])
      _ -> :ok
    end
  end

  defp release(base, name, socat) do
    dir = Path.join(base, name)
    File.mkdir_p!(Path.join(dir, "erts-1/bin"))
    File.mkdir_p!(Path.join(dir, "releases/1"))
    File.mkdir_p!(Path.join(dir, "lib/polianka-1/ebin"))
    File.cp!(socat, Path.join(dir, "erts-1/bin/beam.smp"))
    File.chmod!(Path.join(dir, "erts-1/bin/beam.smp"), 0o755)
    File.write!(Path.join(dir, ".commit"), name <> "0000000")
    File.write!(Path.join(dir, "lib/polianka-1/ebin/Elixir.A.beam"), "same")
    for f <- ~w(sys.config runtime.exs vm.args env.sh), do: File.write!(Path.join(dir, "releases/1/" <> f), "same")
    File.write!(Path.join(dir, "bin"), "")
    {real, 0} = System.cmd("readlink", ["-f", dir], env: [])
    String.trim(real)
  end

  # a live process to stand in for an attached holder (a TUI pid): its pid is written to fake.holder
  defp holder(topic) do
    {out, 0} = System.cmd("sh", ["-c", "sleep 600 >/dev/null 2>&1 </dev/null & echo $!"], env: [])
    pid = String.trim(out)
    File.write!(Path.join(topic, "fake.holder"), pid)
    pid
  end

  # the fake node on `rel` (a release dir), serving cli.sock; holder: pid attached at start, or nil
  defp start_node(ctx, rel, opts \\ []) do
    if opts[:holder], do: File.write!(Path.join(ctx.topic, "fake.attached"), "#{opts[:holder]} headless\n")
    if opts[:live], do: File.write!(Path.join(ctx.topic, "fake.live"), "#{opts[:live]}")
    env = [{"FAKE_DIR", ctx.topic}, {"FAKE_REL", rel}]

    {pid_out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~S(nohup "$1" UNIX-LISTEN:"$2/cli.sock",fork,unlink-early EXEC:"$3" >/dev/null 2>&1 </dev/null & echo $!),
          "sh",
          Path.join(rel, "erts-1/bin/beam.smp"),
          ctx.topic,
          ctx.handler
        ],
        env: env
      )

    File.write!(Path.join(ctx.topic, "fake.pid"), String.trim(pid_out))
    wait_socket(Path.join(ctx.topic, "cli.sock"))
  end

  defp wait_socket(path, n \\ 50) do
    cond do
      File.exists?(path) -> :ok
      n == 0 -> flunk("fake node did not open #{path}")
      true -> Process.sleep(100) && wait_socket(path, n - 1)
    end
  end

  defp env(ctx, extra) do
    base = [
      {"POLIANKA_TOPICS_DIR", ctx.base},
      {"HOT_RELOAD_LOG", Path.join(ctx.base, "hr.log")},
      {"POLIANKA_FOLLOW_LAUNCHER", ctx.launcher},
      {"POLIANKA_FOLLOW_POLL", "0.2"},
      {"POLIANKA_FOLLOW_STOP_WAIT", "5"},
      {"POLIANKA_FOLLOW_BOOT_WAIT", "5"},
      {"CALL_T", "5"},
      {"FAKE_TOPICS", ctx.base},
      {"FAKE_HANDLER", ctx.handler},
      {"POLIANKA_FOLLOW_ONCE", "1"},
      {"POLIANKA_FOLLOW_GRACE", "600"},
      {"POLIANKA_FOLLOW_RETRIES", "1"},
      {"POLIANKA_FOLLOW_RETRY_WAIT", "0"}
    ]

    # extra comes first: its value wins over the default for the same name
    Enum.uniq_by(extra ++ base, fn {k, _} -> k end)
  end

  # a follower run, killed by `timeout` if it hangs (60 s)
  defp run_follow(ctx, extra \\ []) do
    {out, code} = System.cmd("timeout", ["60", "bash", @follow, "t1"], env: env(ctx, extra), stderr_to_stdout: true)
    {code, out}
  end

  defp run_hot(ctx, args) do
    {out, code} =
      System.cmd("bash", [@hot | args],
        env: env(ctx, [{"POLIANKA_FOLLOW_SPAWN", "0"}, {"CALL_T", "30"}]),
        stderr_to_stdout: true
      )

    {code, out}
  end

  defp write_marker(ctx, rel), do: File.write!(Path.join(ctx.topic, "release"), rel)

  defp write_follow(ctx, to) do
    File.write!(
      Path.join(ctx.topic, "follow.json"),
      Jason.encode!(%{"to" => to, "state" => "pending", "reason" => "test"})
    )
  end

  defp follow(ctx), do: ctx.topic |> Path.join("follow.json") |> File.read!() |> Jason.decode!()
  defp read(ctx, f), do: File.read!(Path.join(ctx.topic, f))

  defp requests(ctx),
    do: if(File.exists?(Path.join(ctx.topic, "fake.requests")), do: read(ctx, "fake.requests"), else: "")

  test "a reload the node cannot take in place marks it pending and sends it no hot_load", ctx do
    old = release(ctx.base, "old", ctx.socat)
    write_marker(ctx, old)
    start_node(ctx, old)
    new = release(ctx.base, "new", ctx.socat)
    File.write!(Path.join(new, "releases/1/runtime.exs"), "changed")

    assert {0, out} = run_hot(ctx, [new])
    assert out =~ "node t1: needs a restart (releases/runtime.exs changed): not loaded, it follows"
    assert %{"state" => "pending", "to" => ^new, "from" => ^old} = follow(ctx)
    assert read(ctx, "node.log") =~ "pending on #{new}"
    refute requests(ctx) =~ "hot_load"
    assert read(ctx, "release") == old
  end

  test "an idle node is stopped, started on the new release and gets its holder back", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    holder_pid = holder(ctx.topic)
    start_node(ctx, old, holder: holder_pid)
    write_follow(ctx, new)

    assert {0, _} = run_follow(ctx)
    assert read(ctx, "release") == new
    refute File.exists?(Path.join(ctx.topic, "follow.json"))
    assert read(ctx, "fake-launch.log") =~ "start #{new}"
    assert requests(ctx) =~ "stop"
    assert requests(ctx) =~ "attach"
    assert read(ctx, "fake.attached") =~ holder_pid
    assert read(ctx, "node.log") =~ "node now on #{new} (new00000), 1 holder(s) re-attached: done"
  end

  test "a node with a live session is not stopped until it is idle", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    start_node(ctx, old, holder: holder(ctx.topic), live: 1)
    write_follow(ctx, new)

    assert {0, _} = run_follow(ctx)
    assert %{"state" => "pending", "reason" => reason} = follow(ctx)
    assert reason =~ "waiting up to 600s for 1 live session(s) to finish, then restarts mid-turn"
    refute requests(ctx) =~ "stop"
    assert read(ctx, "release") == old
  end

  test "a live session that ends within the grace is stopped as idle, not mid-turn", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    holder_pid = holder(ctx.topic)
    start_node(ctx, old, holder: holder_pid, live: 1)
    write_follow(ctx, new)
    fast = [{"POLIANKA_FOLLOW_GRACE", "10"}, {"POLIANKA_FOLLOW_GRACE_POLL", "0.2"}, {"POLIANKA_FOLLOW_ONCE", ""}]
    task = Task.async(fn -> run_follow(ctx, fast) end)
    Process.sleep(800)
    File.write!(Path.join(ctx.topic, "fake.live"), "0")

    assert {0, _} = Task.await(task, 90_000)
    assert read(ctx, "release") == new
    assert read(ctx, "node.log") =~ "idle: stopping the node on"
    refute read(ctx, "node.log") =~ "mid-turn: "
  end

  test "a live session still running after the grace is stopped mid-turn and gets its holder back", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    holder_pid = holder(ctx.topic)
    start_node(ctx, old, holder: holder_pid, live: 1)
    write_follow(ctx, new)
    fast = [{"POLIANKA_FOLLOW_GRACE", "2"}, {"POLIANKA_FOLLOW_GRACE_POLL", "0.5"}, {"POLIANKA_FOLLOW_ONCE", ""}]

    assert {0, _} = run_follow(ctx, fast)
    assert read(ctx, "release") == new
    assert read(ctx, "fake-launch.log") == "start #{new}\n"
    assert read(ctx, "node.log") =~ "mid-turn: 1 live session(s) after"
    assert read(ctx, "node.log") =~ "node now on #{new} (new00000), 1 holder(s) re-attached: done"
    assert requests(ctx) =~ "stop"
    assert requests(ctx) =~ "attach"
    refute File.exists?(Path.join(ctx.topic, "follow.json"))
  end

  test "a node with no holder attached waits and is not stopped", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    start_node(ctx, old)
    write_follow(ctx, new)

    assert {0, _} = run_follow(ctx)
    assert %{"state" => "pending", "reason" => reason} = follow(ctx)
    assert reason =~ "waiting: no holder attached"
    refute requests(ctx) =~ "stop"
  end

  test "a start that fails rolls back to the release the node ran before", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    h = holder(ctx.topic)
    start_node(ctx, old, holder: h)
    File.write!(Path.join(ctx.base, "fake.fail"), "new")
    write_follow(ctx, new)

    assert {1, _} = run_follow(ctx)
    assert read(ctx, "fake-launch.log") == "start #{new}\nstart #{old}\n"
    assert %{"state" => "rolled_back"} = follow(ctx)
    assert read(ctx, "release") == old
    assert read(ctx, "fake.attached") =~ h
    assert requests(ctx) =~ "attach"
  end

  test "a node that is down is never started by the follower", ctx do
    new = release(ctx.base, "new", ctx.socat)
    write_follow(ctx, new)

    assert {0, _} = run_follow(ctx)
    assert %{"state" => "node_down"} = follow(ctx)
    refute File.exists?(Path.join(ctx.topic, "fake-launch.log"))
  end

  test "a failed hot load marks the node pending with its error and sends no restart in place", ctx do
    old = release(ctx.base, "old", ctx.socat)
    write_marker(ctx, old)
    start_node(ctx, old)
    new = release(ctx.base, "new", ctx.socat)
    File.write!(Path.join(new, "lib/polianka-1/ebin/Elixir.A.beam"), "changed")

    File.write!(
      Path.join(ctx.topic, "fake.hot"),
      ~s({"ok":false,"error":"no function clause matching in Enum.take_list/2"})
    )

    assert {0, out} = run_hot(ctx, [new])
    assert out =~ "hot load failed: no function clause matching in Enum.take_list/2: not loaded, it follows"
    assert %{"state" => "pending", "to" => ^new, "from" => ^old, "reasons" => reasons} = follow(ctx)
    assert reasons == "hot load failed: no function clause matching in Enum.take_list/2"
    assert requests(ctx) =~ "hot_load"
    assert read(ctx, "release") == old
  end

  test "a failed start is tried again, then given up with the reason kept in follow.json", ctx do
    old = release(ctx.base, "old", ctx.socat)
    new = release(ctx.base, "new", ctx.socat)
    write_marker(ctx, old)
    h = holder(ctx.topic)
    start_node(ctx, old, holder: h)
    File.write!(Path.join(ctx.base, "fake.fail"), "new")
    write_follow(ctx, new)

    assert {1, _} = run_follow(ctx, [{"POLIANKA_FOLLOW_RETRIES", "2"}])
    assert read(ctx, "fake-launch.log") == "start #{new}\nstart #{old}\nstart #{new}\nstart #{old}\n"
    assert %{"state" => "rolled_back", "reason" => reason} = follow(ctx)
    assert reason =~ "gave up after 2 attempt(s)"
    assert read(ctx, "node.log") =~ "attempt 1 of 2 failed"
    assert read(ctx, "release") == old
  end
end
