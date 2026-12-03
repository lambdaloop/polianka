defmodule Polianka.Scripts.PoliankaHostTest do
  # bin/polianka-host and the host routing of bin/polianka against a fake release script: it records every call
  # (argv, node, cookie, host node env) and plays the live node and the host node, so no BEAM is started.
  use ExUnit.Case, async: true

  @host Path.expand("bin/polianka-host")
  @polianka Path.expand("bin/polianka")

  # rpc: the live node answers always; the host node only after `daemon` (marker file), and its socket is a real
  # unix socket file bound by `daemon`. CLI rpcs are answered "print\n<LIVE|HOST> <argv>", `topic owner` with
  # $FAKE_OWNER, `topic list` with one row per node.
  @fake ~S"""
  #!/usr/bin/env bash
  node="${RELEASE_NODE:-polianka@127.0.0.1}"
  what="$2"
  if [[ $1 == rpc && $2 == Polianka.CLI.rpc* ]]; then
    b64=$(printf '%s' "$2" | sed -E 's/.*rpc\("(.*)"\)/\1/')
    what=$(printf '%s' "$b64" | base64 -d | python3 -c 'import json,sys;print(" ".join(json.load(sys.stdin)["argv"]))')
  fi
  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$1" "$node" "${RELEASE_COOKIE:-}" "${POLIANKA_HOST_NODE:-}" \
    "${POLIANKA_ROLE:-}" "${POLIANKA_EDGE:-}" "${POLIANKA_EDGE_TOKEN:-}" "${POLIANKA_DATA:-}" "$PWD" "$what" >>"$FAKE_LOG"
  case "$1" in
    daemon)
      sleep 0.5
      python3 -c 'import socket,sys;socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$XDG_RUNTIME_DIR/polianka-host.sock"
      : >"$FAKE_UP"
      exit 0 ;;
    rpc)
      if [[ $node == polianka-host-* ]]; then
        [[ -e $FAKE_UP ]] || exit 1
        me=HOST
      else
        me=LIVE
      fi
      case "$what" in
        System.stop*) rm -f "$FAKE_UP" "$XDG_RUNTIME_DIR/polianka-host.sock" ;;
        *Polianka.Host.list*) echo 2 ;;
        "topic owner"*) printf 'print\n%s\n' "$FAKE_OWNER" ;;
        "topic list") printf 'print\n%s-topic\tjcode\trunning\t2026\n' "$me" ;;
        topic*) printf 'print\n%s %s\n' "$me" "$what" ;;
      esac ;;
  esac
  """

  setup do
    # a unix socket path is limited to ~108 bytes: keep the whole tree short
    base = Path.join(System.tmp_dir!(), "pe-host-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(base) end)
    for d <- ~w(home config state run work), do: File.mkdir_p!(Path.join(base, d))
    File.chmod!(Path.join(base, "run"), 0o700)
    fake = Path.join(base, "rel")
    File.write!(fake, @fake)
    File.chmod!(fake, 0o755)
    File.write!(Path.join(base, "token"), "tok123\n")

    env = [
      {"HOME", Path.join(base, "home")},
      {"XDG_CONFIG_HOME", Path.join(base, "config")},
      {"XDG_STATE_HOME", Path.join(base, "state")},
      {"XDG_RUNTIME_DIR", Path.join(base, "run")},
      {"POLIANKA_RELEASE", fake},
      {"POLIANKA_HOST_WAIT", "10"},
      {"RELEASE_COOKIE", "livecookie"},
      {"FAKE_LOG", Path.join(base, "log")},
      {"FAKE_UP", Path.join(base, "up")},
      {"FAKE_OWNER", "none"}
    ]

    %{base: base, env: env, node: "polianka-host-#{uid()}@127.0.0.1"}
  end

  defp uid, do: System.cmd("id", ["-u"], env: []) |> elem(0) |> String.trim()

  defp enable(%{base: base}) do
    dir = Path.join(base, "config/polianka")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "host-node.env"), """
    # the hub
    POLIANKA_CORE_URL=ws://127.0.0.1:18452/ws/edge
    POLIANKA_EDGE_TOKEN_FILE="#{Path.join(base, "token")}"
    """)
  end

  defp run(script, args, c, extra \\ []),
    do: System.cmd(script, args, env: c.env ++ extra, cd: Path.join(c.base, "work"), stderr_to_stdout: true)

  defp calls(%{base: base}) do
    case File.read(Path.join(base, "log")) do
      {:ok, s} ->
        for l <- String.split(s, "\n", trim: true) do
          [cmd, node, cookie, host, role, edge, token, data, pwd, what] = String.split(l, "|")

          %{
            cmd: cmd,
            node: node,
            cookie: cookie,
            host: host,
            role: role,
            edge: edge,
            token: token,
            data: data,
            pwd: pwd,
            what: what
          }
        end

      _ ->
        []
    end
  end

  defp daemons(c), do: Enum.filter(calls(c), &(&1.cmd == "daemon"))

  test "ensure without the opt-in file exits 3 and starts nothing", c do
    {out, 3} = run(@host, ["ensure"], c)
    assert out =~ "polianka-host: host node not enabled (no #{c.base}/config/polianka/host-node.env)"
    assert calls(c) == []
  end

  test "ensure starts one daemon with the host node's own identity, and not again when it is up", c do
    enable(c)
    {out, 0} = run(@host, ["ensure"], c, [{"POLIANKA_REPO", "/live/repo"}])
    assert String.trim(out) == c.node
    cookie_file = Path.join(c.base, "state/polianka/host-node/cookie")
    cookie = File.read!(cookie_file) |> String.trim()
    assert byte_size(cookie) >= 20
    assert File.stat!(cookie_file).mode |> Bitwise.band(0o777) == 0o600

    assert [d] = daemons(c)
    data = Path.join(c.base, "state/polianka/host-node")

    assert %{node: node, cookie: ^cookie, host: "1", role: "edge", token: "tok123", data: ^data, pwd: ^data} = d
    assert node == c.node
    {host, 0} = System.cmd("hostname", ["-s"], env: [])
    assert d.edge == String.trim(host) <> "-host"

    {out, 0} = run(@host, ["ensure"], c)
    assert String.trim(out) == c.node
    assert length(daemons(c)) == 1
    # the caller's live cookie never reaches the host node
    refute Enum.any?(calls(c), &(&1.cookie == "livecookie"))
  end

  test "two concurrent ensures start one daemon", c do
    enable(c)
    tasks = for _ <- 1..2, do: Task.async(fn -> run(@host, ["ensure"], c) end)
    for t <- tasks, do: assert({_, 0} = Task.await(t, 30_000))
    assert length(daemons(c)) == 1
  end

  test "status and stop", c do
    {"down" <> _, 0} = run(@host, ["status"], c)
    {"down\n", 0} = run(@host, ["stop"], c)
    enable(c)
    {_, 0} = run(@host, ["ensure"], c)
    {"up 2 linked\n", 0} = run(@host, ["status"], c)
    {out, 0} = run(@host, ["stop"], c)
    assert out =~ "stopped #{c.node}"
    assert Enum.any?(calls(c), &(&1.node == c.node and &1.what == "System.stop(0)"))
    {"down" <> _, 0} = run(@host, ["status"], c)
  end

  test "without the opt-in file bin/polianka makes exactly one rpc, to the live node", c do
    {out, 0} = run(@polianka, ["topic", "open", "x"], c)
    assert out == "LIVE topic open x\n"
    assert [%{cmd: "rpc", node: "polianka@127.0.0.1", what: "topic open x", cookie: "livecookie"}] = calls(c)
  end

  test "with the file and no live owner: open, attach and close go to the host node", c do
    enable(c)

    started =
      for {args, what} <- [
            {["topic", "open", "--headless", "x"], "topic owner x"},
            {["topic", "attach", "x", "123"], "topic owner x"},
            {["topic", "close"], "topic owner"},
            {["topic", "y"], "topic owner y"}
          ] do
        File.rm(Path.join(c.base, "log"))
        {out, 0} = run(@polianka, args, c)
        assert out == "HOST #{Enum.join(args, " ")}\n"
        cs = calls(c)
        assert hd(cs) |> Map.take([:node, :what]) == %{node: "polianka@127.0.0.1", what: what}
        last = List.last(cs)
        assert last.node == c.node and last.what == Enum.join(args, " ")
        refute Enum.any?(cs, &(&1.node == "polianka@127.0.0.1" and &1.what == Enum.join(args, " ")))
        length(daemons(c))
      end

    # the first one started the host node, the others found it up
    assert started == [1, 0, 0, 0]
  end

  test "with the file and a live owner (or a live node failing) the command stays on the live node", c do
    enable(c)

    for owner <- ["live", "garbage"] do
      File.rm(Path.join(c.base, "log"))
      {out, 0} = run(@polianka, ["topic", "open", "x"], c, [{"FAKE_OWNER", owner}])
      assert out == "LIVE topic open x\n"

      assert Enum.map(calls(c), &{&1.node, &1.what}) == [
               {"polianka@127.0.0.1", "topic owner x"},
               {"polianka@127.0.0.1", "topic open x"}
             ]
    end

    # other commands are never routed: one rpc as before
    File.rm(Path.join(c.base, "log"))
    {_, 0} = run(@polianka, ["topic", "new", "x"], c)
    assert [%{node: "polianka@127.0.0.1", what: "topic new x"}] = calls(c)
  end

  test "topic list shows the host node's topics too, without starting it", c do
    enable(c)
    {out, 0} = run(@polianka, ["topic", "list"], c)
    assert out == "LIVE-topic\tjcode\trunning\t2026\n"
    assert daemons(c) == []
    {_, 0} = run(@host, ["ensure"], c)
    {out, 0} = run(@polianka, ["topic", "list"], c)
    assert out == "LIVE-topic\tjcode\trunning\t2026\nHOST-topic\tjcode\trunning\t2026\n"
  end
end
