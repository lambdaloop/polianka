defmodule Polianka.TopicNode.CliSocketTest do
  # B3a: cli.sock verbs of the topic node, against a real unix socket and a one-topic runtime
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime
  alias Polianka.TopicNode.{Boot, CliSocket}

  # a unix socket path is limited to ~104 bytes: keep the tree short and local
  setup do
    base = Path.join(System.tmp_dir!(), "pe-cli-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "t1"))
    File.chmod!(Path.join(base, "t1"), 0o700)
    on_exit(fn -> File.rm_rf(base) end)
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    rt = :"cli_rt_#{System.unique_integer([:positive])}"
    ropts = [name: rt, root: Path.join(base, "t1"), edge: "e1", boot: false, hosts: false, watch_rows: false]
    start_supervised!({Runtime, [root_watch_ms: 0] ++ ropts}, id: rt)
    me = self()

    cfg =
      Boot.config(
        id: "t1",
        topics_dir: base,
        halt: false,
        release_sha: "abc123",
        close_wait_ms: 500,
        stop_fun: fn code -> send(me, {:stopped, code}) end
      )

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"cli_sock_#{System.unique_integer([:positive])}"
    pid = start_supervised!({CliSocket, [name: name, cfg: cfg, runtime: rt]}, id: name)
    {:ok, base: base, sock: Path.join([base, "t1", "cli.sock"]), srv: name, cfg: cfg, rt: rt, cli: pid}
  end

  defp call(sock, req) do
    {:ok, s} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :line], 2_000)
    :ok = :gen_tcp.send(s, JSON.encode!(req) <> "\n")
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
    :gen_tcp.close(s)
    JSON.decode!(line)
  end

  test "the socket is 0600 and answers ping", %{sock: sock} do
    assert File.stat!(sock).mode |> Bitwise.band(0o777) == 0o600
    assert %{"ok" => true, "pong" => true} = call(sock, %{"verb" => "ping"})
  end

  test "status names the topic, mode, release and holders", %{sock: sock} do
    assert %{"ok" => true, "topic" => "t1", "mode" => "normal", "release" => "abc123", "sessions" => 0} =
             st = call(sock, %{"verb" => "status"})

    assert st["os_pid"] == System.pid()
    assert st["holders"] == %{}
    assert st["closing"] == false
  end

  test "status carries the VM memory breakdown the C5 gate reads", %{sock: sock} do
    vm = call(sock, %{"verb" => "status"})["vm"]

    assert is_number(vm["memory_mb"]["total"])
    assert is_number(vm["memory_mb"]["code"])
    assert vm["processes"] > 0
    assert vm["modules_loaded"] > 0
    assert "kernel" in vm["apps"]
    assert is_list(vm["ets_top"])
  end

  test "a tui holder is not dropped while an open is in flight", %{cfg: cfg, rt: rt, srv: srv} do
    stop_supervised!(srv)
    start_supervised!({CliSocket, [name: :open_cli, cfg: cfg, runtime: rt]}, id: :open_cli)
    me = System.pid()
    assert 1 = GenServer.call(:open_cli, {:holder, :add, me, "tui"})
    assert 1 = GenServer.call(:open_cli, {:opening, 1})

    holders = [
      name: :open_holders,
      cfg: [id: "t1"],
      cli: :open_cli,
      holders_ms: 20,
      presence_dir: nil,
      presence_ttl_ms: 100
    ]

    start_supervised!({Polianka.TopicNode.Holders, holders})

    # many checks past the 100 ms grace: the holder stays while the open runs
    refute_receive {:stopped, _}, 600
    assert %{^me => _} = CliSocket.holders(:open_cli)

    # the open ended: the grace runs out, the holder check closes the topic
    assert 0 = GenServer.call(:open_cli, {:opening, -1})
    assert_receive {:stopped, _}, 5_000
  end

  test "attach registers a holder and the topic lease", %{sock: sock, srv: srv, rt: rt} do
    assert %{"ok" => true, "holders" => 1} = call(sock, %{"verb" => "attach", "pid" => 4242, "kind" => "tui"})
    assert %{"4242" => %{"kind" => "tui"}} = CliSocket.holders(srv)
    assert %{"ok" => true, "holders" => 2} = call(sock, %{"verb" => "attach", "pid" => 99, "kind" => "headless"})
    assert %{"99" => %{"kind" => "headless"}} = CliSocket.holders(srv)
    assert Polianka.Edge.Runtime.Lease.attached?(%{inst: rt, topic: "t1"})
  end

  test "detaching one of two holders keeps the node, the last one ends it (D2)", %{sock: sock} do
    call(sock, %{"verb" => "attach", "pid" => 1})
    call(sock, %{"verb" => "attach", "pid" => 2})
    assert %{"ok" => true, "holders" => 1, "closing" => false} = call(sock, %{"verb" => "detach", "pid" => 1})
    refute_receive {:stopped, _}, 300
    assert %{"ok" => true, "holders" => 0, "closing" => true} = call(sock, %{"verb" => "detach", "pid" => 2})
    assert_receive {:stopped, 0}, 5_000
  end

  test "close ends the node once no session is live", %{sock: sock} do
    assert %{"ok" => true, "closing" => true} = call(sock, %{"verb" => "close"})
    assert_receive {:stopped, 0}, 5_000
  end

  test "stop ends the node at once and answers first", %{sock: sock} do
    assert %{"ok" => true, "stopping" => true} = call(sock, %{"verb" => "stop"})
    assert_receive {:stopped, 0}, 5_000
  end

  test "op forces the node's topic onto the command", %{sock: sock} do
    reply =
      call(sock, %{"verb" => "op", "cmd" => %{"op" => "topic_attach", "topic" => "other", "args" => %{"pid" => "7"}}})

    assert reply["ok"] == true
    assert reply["topic"] == "t1"
  end

  defmodule Actions do
    def rename_topic(tid, name, opts),
      do: {:ok, %{"topic" => tid, "name" => name, "writer" => opts[:writer]}}
  end

  test "topic_op runs the rename ops of the node's own topic only", %{sock: sock} do
    old = Application.get_env(:polianka, :test_web_actions)
    Application.put_env(:polianka, :test_web_actions, Actions)

    on_exit(fn ->
      if old,
        do: Application.put_env(:polianka, :test_web_actions, old),
        else: Application.delete_env(:polianka, :test_web_actions)
    end)

    assert %{"ok" => true, "print" => p} = call(sock, %{"verb" => "topic_op", "args" => ["rename", "t1", "pi"]})
    assert %{"name" => "pi", "topic" => "t1", "writer" => "lili"} = JSON.decode!(p)

    # a manager's rename is credited to that manager in its topic_meta record, not to Lili
    m = %{"verb" => "topic_op", "args" => ["rename", "t1", "pi"], "actor" => "manager", "by" => "s9"}
    assert %{"ok" => true, "print" => p} = call(sock, m)
    assert %{"writer" => "manager:s9"} = JSON.decode!(p)

    assert %{"ok" => false, "error" => "topic_op: only rename ops of topic t1"} =
             call(sock, %{"verb" => "topic_op", "args" => ["rename", "t2", "pi"]})

    assert %{"ok" => false} = call(sock, %{"verb" => "topic_op", "args" => ["archive", "t1"]})
  end

  test "unknown verbs and bad json get an error line", %{sock: sock} do
    assert %{"ok" => false, "error" => "unknown verb" <> _} = call(sock, %{"verb" => "nope"})
    assert %{"ok" => false, "error" => "bad request"} = call(sock, %{"x" => 1})
    {:ok, s} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :line], 2_000)
    :gen_tcp.send(s, "not json\n")
    assert {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
    assert %{"ok" => false, "error" => "bad json"} = JSON.decode!(line)
  end

  test "a second node on a live socket does not start; a stale socket file is replaced", %{base: base, cfg: cfg, rt: rt} do
    assert :ignore = CliSocket.start_link(name: :cli_dup, cfg: cfg, runtime: rt)

    base2 = Path.join(base, "t2")
    File.mkdir_p!(base2)
    File.chmod!(base2, 0o700)
    stale = Path.join(base2, "cli.sock")
    {:ok, ls} = :gen_tcp.listen(0, ifaddr: {:local, stale})
    :gen_tcp.close(ls)
    assert File.exists?(stale)
    cfg2 = Keyword.put(cfg, :id, "t2")
    assert {:ok, pid} = CliSocket.start_link(name: :cli_stale, cfg: cfg2, runtime: rt)
    assert %{"ok" => true, "pong" => true} = call(stale, %{"verb" => "ping"})
    GenServer.stop(pid)
    refute File.exists?(stale)
  end

  describe "hot_load" do
    test "runs the hub's hot load script in the node and answers its result", %{sock: sock} do
      ebin = :code.lib_dir(:polianka) |> Path.join("ebin")
      script = Path.expand("scripts/hot_load.exs")
      req = %{"verb" => "hot_load", "script" => script, "new_ebin" => ebin, "mods" => [], "apply" => false}
      assert %{"ok" => true, "result" => "{:ok, []}", "pinned" => false} = call(sock, req)
    end

    test "probes many silent Polianka processes at once, so the call still answers inside the client's recv window", %{
      sock: sock
    } do
      # plain processes named like Polianka's never answer :sys calls; probed one by one they cost 500 ms each
      parent = self()

      pids =
        for _ <- 1..12 do
          spawn(fn ->
            Process.put(:"$initial_call", {Polianka.Probe, :loop, 0})
            send(parent, :ready)
            Process.sleep(:infinity)
          end)
        end

      on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)
      for _ <- pids, do: assert_receive(:ready)
      ebin = :code.lib_dir(:polianka) |> Path.join("ebin")
      script = Path.expand("scripts/hot_load.exs")
      req = %{"verb" => "hot_load", "script" => script, "new_ebin" => ebin, "mods" => [], "apply" => false}
      assert %{"ok" => true, "result" => "{:ok, []}"} = call(sock, req)
    end

    test "passes mods and struct keys to the script, and a load that went through pins the release", ctx do
      %{sock: sock, base: base, srv: srv, cfg: cfg, rt: rt} = ctx
      rel = Path.join(base, "rel2")
      File.mkdir_p!(rel)

      holders = [
        name: :hl_holders,
        cfg: [id: "t1", topics_dir: base],
        cli: :none,
        holders_ms: 60_000,
        presence_dir: nil
      ]

      start_supervised!({Polianka.TopicNode.Holders, holders})
      stop_supervised!(srv)
      cfg = Keyword.put(cfg, :holders, :hl_holders)
      start_supervised!({CliSocket, [name: :hl_cli, cfg: cfg, runtime: rt]}, id: :hl_cli)

      script = Path.join(base, "fake_load.exs")
      File.write!(script, "{:ok, {binding()[:mods], binding()[:new_structs], binding()[:watch_s]}}")
      structs = %{"Elixir.Polianka.TopicNode.Holders" => ["b", "a"]}

      req = %{
        "verb" => "hot_load",
        "script" => script,
        "new_ebin" => "/x",
        "mods" => ["M1"],
        "apply" => true,
        "new_structs" => structs,
        "release" => rel
      }

      assert %{"ok" => true, "pinned" => true, "result" => result} = call(sock, req)
      assert result == ~s|{:ok, {["M1"], %{Polianka.TopicNode.Holders => [:b, :a]}, 0}}|
      assert File.read!(Path.join([base, "t1", "release"])) == rel
      assert Polianka.TopicNode.Flock.held?(Path.join(rel, ".in-use"))
    end

    test "a script that raises answers an error, the node keeps serving", %{sock: sock, base: base} do
      script = Path.join(base, "bad.exs")
      File.write!(script, ~s|raise "boom"|)
      req = %{"verb" => "hot_load", "script" => script, "new_ebin" => "/x", "mods" => []}
      assert %{"ok" => false, "error" => "boom"} = call(sock, req)
      assert %{"ok" => true, "pong" => true} = call(sock, %{"verb" => "ping"})
    end

    test "an applied load that fails marks the node: later applied loads are refused, checks still run", ctx do
      %{sock: sock, base: base} = ctx
      on_exit(fn -> Polianka.TopicNode.HalfLoad.clear("t1") end)
      bad = Path.join(base, "half_bad.exs")
      ok = Path.join(base, "half_ok.exs")
      File.write!(bad, ~s|raise "boom"|)
      File.write!(ok, "{:ok, []}")
      applied = %{"verb" => "hot_load", "script" => ok, "new_ebin" => "/x", "mods" => [], "apply" => true}

      assert %{"ok" => false, "error" => "boom"} = call(sock, %{applied | "script" => bad})
      assert %{"ok" => false, "error" => "needs a restart: " <> _} = call(sock, applied)
      assert %{"ok" => true, "result" => "{:ok, []}"} = call(sock, %{applied | "apply" => false})
    end
  end

  describe "request lines of any length" do
    test "a long line is answered, however many reads it takes", %{sock: sock} do
      for size <- [10_000, 100_000, 1_000_000, 10_000_000] do
        assert %{"ok" => true, "pong" => true} = call(sock, %{"verb" => "ping", "pad" => String.duplicate("x", size)})
      end
    end

    test "a line sent in pieces with the newline last is one request", %{sock: sock} do
      {:ok, s} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :line], 2_000)
      pad = String.duplicate("\u00e9\"\\\n", 50_000)
      line = JSON.encode!(%{"verb" => "ping", "pad" => pad}) <> "\n"
      for part <- pieces(line, 40_000), do: :ok = :gen_tcp.send(s, part)
      {:ok, reply} = :gen_tcp.recv(s, 0, 5_000)
      :gen_tcp.close(s)
      assert %{"ok" => true, "pong" => true} = JSON.decode!(reply)
    end

    defp pieces(bin, n) when byte_size(bin) <= n, do: [bin]
    defp pieces(bin, n), do: [binary_part(bin, 0, n) | pieces(binary_part(bin, n, byte_size(bin) - n), n)]
  end
end
