defmodule Polianka.Scripts.PoliankaNodeTest do
  # bin/polianka-node against a fake release: it binds cli.sock like a topic node and answers the verbs.
  # No BEAM is started. Covers start-or-attach, the racing second caller, stop, and the wrong-machine stop (S5).
  use ExUnit.Case, async: true

  @node Path.expand("bin/polianka-node")

  # `start` binds cli.sock with socat after a short delay; each connection runs respond.sh: ping -> pong,
  # attach -> holders, stop -> stopping (and removes the socket).
  @fake ~S"""
  #!/usr/bin/env bash
  echo "$POLIANKA_ROLE|$POLIANKA_TOPIC_ID|$POLIANKA_TOPICS_DIR|${POLIANKA_COOKIE_LEAK:-}" >>"$FAKE_LOG"
  echo "${POLIANKA_HUB_URL:-}|${POLIANKA_HUB_TOKEN:-}|${POLIANKA_NODE_HOST:-}|${POLIANKA_JCODE_HOME:-}|${POLIANKA_EVIL:-}|$PWD" >>"$FAKE_LOG.env"
  [[ $1 == start ]] || exit 2
  d="$POLIANKA_TOPICS_DIR/$POLIANKA_TOPIC_ID"
  if [[ $POLIANKA_TOPIC_ID == locked* ]]; then
    echo "[warning] event store $d/topic.db: store locked by pid 77 (sqlite3 topic.db, up 5s): a sqlite3 shell; stop it with: kill 77 (database is locked); retrying"
    exit 1
  fi
  sleep 0.3
  rm -f "$d/cli.sock"
  exec socat "UNIX-LISTEN:$d/cli.sock,fork,mode=600" "EXEC:$(dirname "$0")/respond.sh"
  """

  @respond ~S"""
  #!/usr/bin/env bash
  read -r l
  case "$l" in
    *ping*) echo '{"ok":true,"pong":true}' ;;
    *'"slug":"fail"'*) echo '{"ok":false,"error":"nope"}' ;;
    # tables still loading: the first open answers retry, the next one the argv
    *'"slug":"loading"'*)
      if [[ -f "$FAKE_LOG.loaded" ]]; then echo '{"ok":true,"exec":["jcode"]}'
      else : >"$FAKE_LOG.loaded"; echo '{"ok":false,"retry":true,"error":"polianka: still loading"}'; fi ;;
    *'"slug":"busy"'*) echo '{"ok":false,"retry":true,"error":"polianka: still loading"}' ;;
    # a node closing its topic: its first attach answers closing and the node goes away
    *attach*) if [[ -n "${FAKE_CLOSING:-}" && ! -f "$FAKE_LOG.closed" ]]; then
        : >"$FAKE_LOG.closed"
        echo '{"ok":false,"retry":true,"closing":true,"error":"polianka: the topic node is closing; try again"}'
        (sleep 0.2; rm -f "$PWD/cli.sock"; pkill -f "UNIX-LISTEN:$PWD/cli.sock") >/dev/null 2>&1 &
      else echo '{"ok":true,"holders":1}'; fi ;;
    *'"verb":"open"'*) echo '{"ok":true,"exec":["env","JCODE_HOME=/h","jcode"]}' ;;
    *'"verb":"close"'*) echo '{"ok":true,"closing":true}' ;;
    *status*) echo '{"ok":true,"topic":"t"}' ;;
    *stop*) echo '{"ok":true,"stopping":true}' ;;
    *) echo '{"ok":false}' ;;
  esac
  """

  setup do
    base = Path.join(System.tmp_dir!(), "pe-pn-#{System.unique_integer([:positive])}")
    topics = Path.join(base, "topics")
    File.mkdir_p!(topics)
    rel = Path.join(base, "rel")
    File.write!(rel, @fake)
    File.chmod!(rel, 0o755)
    File.write!(Path.join(base, "respond.sh"), @respond)
    File.chmod!(Path.join(base, "respond.sh"), 0o755)
    log = Path.join(base, "calls.log")
    File.write!(log, "")

    on_exit(fn ->
      # the dir goes first: a fake node still in its startup sleep then cannot bind and exits; the one already
      # listening (a socat child) is stopped by name
      File.rm_rf(base)
      System.cmd("pkill", ["-f", "UNIX-LISTEN:" <> topics], env: [{"RELEASE_COOKIE", nil}])
    end)

    env = [
      {"POLIANKA_TOPICS_DIR", topics},
      {"POLIANKA_RELEASE", rel},
      {"POLIANKA_NODE_HOST", "ws1"},
      {"POLIANKA_NODE_WAIT", "10"},
      # no user scope per fake node: the test kills its fakes itself
      {"POLIANKA_NODE_NO_SCOPE", "1"},
      {"FAKE_LOG", log},
      {"POLIANKA_COOKIE_LEAK", "must-not-reach-the-node"},
      {"POLIANKA_DATA", "/live/data"}
    ]

    {:ok, topics: topics, log: log, env: env}
  end

  defp run(env, args), do: System.cmd(@node, args, env: env, stderr_to_stdout: true)

  test "usage errors exit 2", %{env: env} do
    assert {_, 2} = run(env, [])
    assert {_, 2} = run(env, ["ensure"])
    assert {out, 2} = run(env, ["status", "../x"])
    assert out =~ "bad topic id"
    assert {_, 2} = run(env, ["frobnicate", "t1"])
  end

  test "start launches the node detached with the topic role and only the node's own environment", ctx do
    assert {"up\n", 0} = run(ctx.env, ["start", "t1"])
    assert File.stat!(Path.join(ctx.topics, "t1")).mode |> Bitwise.band(0o777) == 0o700
    [line] = ctx.log |> File.read!() |> String.split("\n", trim: true)
    assert line == "topic|t1|#{ctx.topics}|"
  end

  describe "node.env" do
    defp env_line(ctx), do: ctx.log |> Kernel.<>(".env") |> File.read!() |> String.trim() |> String.split("|")

    test "its settings reach the node, it starts in its own folder, the machine name is exported", ctx do
      File.write!(
        Path.join(ctx.topics, "node.env"),
        "POLIANKA_HUB_URL=ws://hub/ws/topic\nPOLIANKA_HUB_TOKEN=tok\nPOLIANKA_JCODE_HOME=/jh\nPOLIANKA_EVIL=x\n$(touch #{ctx.topics}/pwned)\n"
      )

      assert {"up\n", 0} = run(ctx.env, ["start", "t1"])
      # POLIANKA_EVIL is not on the list, the command text is data and never run
      assert [url, token, host, home, evil, pwd] = env_line(ctx)
      assert {url, token, host, home, evil} == {"ws://hub/ws/topic", "tok", "ws1", "/jh", ""}
      assert pwd == Path.join(ctx.topics, "t1")
      refute File.exists?(Path.join(ctx.topics, "pwned"))
    end

    test "the caller's environment wins over the file", ctx do
      File.write!(Path.join(ctx.topics, "node.env"), "POLIANKA_HUB_URL=ws://file/ws/topic\nPOLIANKA_JCODE_HOME=/file\n")
      env = [{"POLIANKA_JCODE_HOME", "/caller"} | ctx.env]
      assert {"up\n", 0} = run(env, ["start", "t1"])
      assert [url, _, _, home, _, _] = env_line(ctx)
      assert {url, home} == {"ws://file/ws/topic", "/caller"}
    end
  end

  test "a node that cannot open its topic.db: the error names the lock holder of this boot", ctx do
    dir = Path.join(ctx.topics, "locked1")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "node.log"), "[warning] event store x/topic.db: store locked by pid 1 (old boot)\n")
    env = List.keystore(ctx.env, "POLIANKA_NODE_WAIT", 0, {"POLIANKA_NODE_WAIT", "1"})

    assert {out, code} = run(env, ["start", "locked1"])
    assert code != 0
    assert out =~ "node did not come up"
    assert out =~ "store locked by pid 77 (sqlite3 topic.db, up 5s): a sqlite3 shell; stop it with: kill 77"
    refute out =~ "pid 1 (old boot)"
  end

  test "ensure starts the node when it is down and registers the holder", ctx do
    assert {out, 0} = run(ctx.env, ["ensure", "t1", "--pid", "4242", "--kind", "tui"])
    assert JSON.decode!(String.trim(out)) == %{"ok" => true, "holders" => 1}
  end

  test "a second caller attaches to the running node and does not start another", ctx do
    assert {_, 0} = run(ctx.env, ["start", "t1"])
    assert {_, 0} = run(ctx.env, ["ensure", "t1", "--pid", "7"])
    assert {_, 0} = run(ctx.env, ["start", "t1"])
    assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 1
  end

  test "two racing callers start one node", ctx do
    tasks = for _ <- 1..4, do: Task.async(fn -> run(ctx.env, ["start", "t1"]) end)
    assert Enum.all?(Task.await_many(tasks, 30_000), &match?({"up\n", 0}, &1))
    assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 1
  end

  test "status prints the node's answer, or down with exit 1", ctx do
    assert {"down\n", 1} = run(ctx.env, ["status", "t1"])
    assert {_, 0} = run(ctx.env, ["start", "t1"])
    assert {out, 0} = run(ctx.env, ["status", "t1"])
    assert JSON.decode!(String.trim(out)) == %{"ok" => true, "topic" => "t"}
  end

  test "stop asks the node to stop and is fine when it is down", ctx do
    assert {"down\n", 0} = run(ctx.env, ["stop", "t1"])
    assert {_, 0} = run(ctx.env, ["start", "t1"])
    assert {out, 0} = run(ctx.env, ["stop", "t1"])
    assert out =~ "stopping"
  end

  test "open starts or attaches, then answers the manager's TUI argv in polianka's reply format", ctx do
    assert {"exec\nenv\nJCODE_HOME=/h\njcode\n", 0} = run(ctx.env, ["open", "t1", "proj", "--pid", "77", "--cwd", "/w"])
    assert {"exec\n" <> _, 0} = run(ctx.env, ["open", "t1", "proj", "--pid", "78", "--cwd", "/w"])
    assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 1
    assert {"error 1\nnope\n", 0} = run(ctx.env, ["open", "t1", "fail", "--pid", "79", "--cwd", "/w"])
  end

  describe "open racing a node's states (topic_open.qnt LAUNCHER_RETRY)" do
    setup ctx do
      env = [{"POLIANKA_NODE_RETRY_PAUSE", "0.1"}, {"POLIANKA_NODE_GONE_WAIT", "5"} | ctx.env]
      {:ok, env: env}
    end

    test "node loading tables: a retry answer is asked again and then attaches", ctx do
      assert {"exec\njcode\n", 0} = run(ctx.env, ["open", "t1", "loading", "--pid", "77", "--cwd", "/w"])
    end

    test "node still loading after every try: a try-again answer (75), never a refusal", ctx do
      env = [{"POLIANKA_NODE_OPEN_TRIES", "3"} | ctx.env]
      assert {"error 75\npolianka: still loading\n", 0} = run(env, ["open", "t1", "busy", "--pid", "77", "--cwd", "/w"])
    end

    test "node closing: the launcher waits it out and opens on a fresh node", ctx do
      env = [{"FAKE_CLOSING", "1"} | ctx.env]
      assert {"exec\nenv\nJCODE_HOME=/h\njcode\n", 0} = run(env, ["open", "t1", "proj", "--pid", "77", "--cwd", "/w"])
      # two boots: the closing node, then the fresh one
      assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 2
    end

    test "node that does not come up: asked again, then the start error stands", ctx do
      env = [
        {"POLIANKA_NODE_OPEN_TRIES", "2"} | List.keystore(ctx.env, "POLIANKA_NODE_WAIT", 0, {"POLIANKA_NODE_WAIT", "1"})
      ]

      assert {out, 1} = run(env, ["open", "locked1", "proj", "--cwd", "/w"])
      assert out =~ "node did not come up"
      assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 2
    end
  end

  test "heartbeat and leave never start a node", ctx do
    assert {"print\ntopic proj has no running node\n", 0} = run(ctx.env, ["heartbeat", "t1", "proj", "5"])
    assert {"print\ntopic proj has no running node\n", 0} = run(ctx.env, ["leave", "t1", "proj"])
    assert File.read!(ctx.log) == ""
    assert {_, 0} = run(ctx.env, ["start", "t1"])
    assert {"print\nattached topic proj\n", 0} = run(ctx.env, ["heartbeat", "t1", "proj", "5"])
    assert {"print\nclosing topic proj" <> _, 0} = run(ctx.env, ["leave", "t1", "proj"])
  end

  test "open on the wrong machine stops with exit 3", ctx do
    File.write!(Path.join(ctx.topics, "index.json"), ~s({"t1":{"slug":"x","home":"ws9","cwd":"/w"}}))
    assert {out, 3} = run(ctx.env, ["open", "t1", "x", "--cwd", "/w"])
    assert out =~ "ssh there"
  end

  test "a topic whose home is another machine stops early and starts nothing (S5)", ctx do
    File.write!(Path.join(ctx.topics, "index.json"), ~s({"t1":{"slug":"x","home":"ws9","cwd":"/w"}}))
    assert {out, 3} = run(ctx.env, ["ensure", "t1"])
    assert out =~ "this topic lives on ws9: ssh there"
    assert {_, 3} = run(ctx.env, ["start", "t1"])
    assert File.read!(ctx.log) == ""
    refute File.exists?(Path.join(ctx.topics, "t1"))
  end

  test "a topic homed on this machine, or absent from the index, starts", ctx do
    File.write!(Path.join(ctx.topics, "index.json"), ~s({"t1":{"slug":"x","home":"ws1","cwd":"/w"}}))
    assert {"up\n", 0} = run(ctx.env, ["start", "t1"])
    assert {"up\n", 0} = run(ctx.env, ["start", "t2"])
  end

  describe "smoke" do
    setup ctx do
      base = Path.dirname(ctx.topics)
      rel = Path.join(base, "rel-smoke")

      File.write!(rel, """
      #!/usr/bin/env bash
      echo "$POLIANKA_ROLE|$POLIANKA_TOPIC_MODE|${POLIANKA_COOKIE_LEAK:-}" >>"$FAKE_LOG"
      [[ -n "${FAKE_FAIL:-}" ]] && exit 1
      d="$POLIANKA_TOPICS_DIR/$POLIANKA_TOPIC_ID"
      mkdir -p "$d/smoke"
      echo '{"head_seq":3,"schema_version":1}' >"$d/smoke/result.json"
      """)

      File.chmod!(rel, 0o755)
      File.mkdir_p!(Path.join(ctx.topics, "t1"))
      File.write!(Path.join([ctx.topics, "t1", "topic.db"]), "x")
      {:ok, smoke_env: List.keystore(ctx.env, "POLIANKA_RELEASE", 0, {"POLIANKA_RELEASE", rel})}
    end

    test "a topic with no topic.db is refused", ctx do
      File.rm!(Path.join([ctx.topics, "t1", "topic.db"]))
      assert {out, 1} = run(ctx.smoke_env, ["smoke", "t1"])
      assert out =~ "no topic.db"
    end

    test "boots once in smoke mode with the node's environment and prints the result", ctx do
      assert {out, 0} = run(ctx.smoke_env, ["smoke", "t1"])
      assert JSON.decode!(String.trim(out)) == %{"head_seq" => 3, "schema_version" => 1}
      assert [line] = ctx.log |> File.read!() |> String.split("\n", trim: true)
      assert line == "topic|smoke|"
    end

    test "a failing boot is an error", ctx do
      assert {out, 1} = run([{"FAKE_FAIL", "1"} | ctx.smoke_env], ["smoke", "t1"])
      assert out =~ "smoke boot of t1 failed"
    end

    test "it never boots over a running node", ctx do
      assert {_, 0} = run(ctx.env, ["start", "t1"])
      assert {out, 1} = run(ctx.smoke_env, ["smoke", "t1"])
      assert out =~ "a node of t1 is running"
    end
  end

  describe "create (a new topic on a node)" do
    defp registry(ctx), do: ctx.topics |> Path.join("index.json") |> File.read!() |> JSON.decode!()

    test "mints an id, registers slug, home and folder, starts that node and opens the topic", ctx do
      assert {"exec\nenv\nJCODE_HOME=/h\njcode\n", 0} = run(ctx.env, ["create", "proj", "--pid", "77", "--cwd", "/w"])
      assert [{id, %{"slug" => "proj", "home" => "ws1", "cwd" => "/w"}}] = Map.to_list(registry(ctx))
      assert id =~ ~r/^proj-[0-9a-f]{6}$/
      assert [line] = ctx.log |> File.read!() |> String.split("\n", trim: true)
      assert line == "topic|#{id}|#{ctx.topics}|"
    end

    test "the same folder and name twice is one topic and one node", ctx do
      assert {_, 0} = run(ctx.env, ["create", "proj", "--cwd", "/w"])
      assert {_, 0} = run(ctx.env, ["create", "proj", "--cwd", "/w"])
      assert [_] = Map.keys(registry(ctx))
      assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 1
      assert {_, 0} = run(ctx.env, ["create", "proj", "--cwd", "/other"])
      assert [_, _] = Map.keys(registry(ctx))
    end

    test "parallel creates of one folder and name make one registry entry", ctx do
      tasks = for _ <- 1..4, do: Task.async(fn -> run(ctx.env, ["create", "proj", "--cwd", "/w"]) end)
      assert Enum.all?(Task.await_many(tasks, 30_000), &match?({"exec\n" <> _, 0}, &1))
      assert [_] = Map.keys(registry(ctx))
      assert ctx.log |> File.read!() |> String.split("\n", trim: true) |> length() == 1
    end

    test "an open that fails before the topic exists takes its registry entry out again", ctx do
      File.write!(Path.join(ctx.topics, "index.json"), ~s({"t9":{"slug":"x","home":"ws1","cwd":"/w"}}))
      assert {"error 1\nnope\n", 0} = run(ctx.env, ["create", "fail", "--cwd", "/w"])
      assert Map.keys(registry(ctx)) == ["t9"]
    end

    test "the only entry going away removes the registry, so the live node serves everything again", ctx do
      assert {"error 1\nnope\n", 0} = run(ctx.env, ["create", "fail", "--cwd", "/w"])
      refute File.exists?(Path.join(ctx.topics, "index.json"))
    end
  end

  # a topics dir on a network filesystem is refused: two machines would share topic databases

  # a stub `stat` that reports `fs` as the filesystem type, ahead of the real PATH
  defp stub_stat(dir, fs) do
    bin = Path.join(dir, "stub")
    File.mkdir_p!(bin)
    f = Path.join(bin, "stat")
    File.write!(f, "#!/bin/sh\necho #{fs}\n")
    File.chmod!(f, 0o755)
    bin <> ":" <> System.get_env("PATH")
  end

  defp node_start(dir, fs, extra \\ []) do
    env =
      [
        {"PATH", stub_stat(dir, fs)},
        {"POLIANKA_TOPICS_DIR", Path.join(dir, "topics")},
        {"POLIANKA_RELEASE", Path.join(dir, "no-release/bin/polianka")},
        {"POLIANKA_ALLOW_NETWORK_TOPICS", nil},
        {"POLIANKA_NODE_NO_SCOPE", "1"}
      ] ++ extra

    System.cmd(System.find_executable("bash"), [@node, "start", "t_test"], env: env, stderr_to_stdout: true)
  end

  @tag :tmp_dir
  test "start on an nfs topics dir exits 2 and says how to fix it", %{tmp_dir: dir} do
    {out, 2} = node_start(dir, "nfs")
    assert out =~ "on nfs (a network filesystem)"
    assert out =~ "POLIANKA_ALLOW_NETWORK_TOPICS=1"
    refute File.exists?(Path.join(dir, "topics/t_test"))
  end

  @tag :tmp_dir
  test "POLIANKA_ALLOW_NETWORK_TOPICS=1 passes the guard (and stops later, at the missing release)", %{tmp_dir: dir} do
    {out, code} = node_start(dir, "nfs", [{"POLIANKA_ALLOW_NETWORK_TOPICS", "1"}])
    assert code != 0
    refute out =~ "network filesystem"
    assert out =~ "no release at"
  end

  @tag :tmp_dir
  test "a local filesystem passes the guard", %{tmp_dir: dir} do
    {out, code} = node_start(dir, "ext2/ext3")
    assert code != 0
    refute out =~ "network filesystem"
    assert out =~ "no release at"
  end
end
