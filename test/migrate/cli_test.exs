defmodule Polianka.Migrate.CLITest do
  use ExUnit.Case, async: false

  alias Polianka.Config
  alias Polianka.Migrate.{CLI, FakeLive}
  alias Polianka.Topic.Owner

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-cl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a"])
    FakeLive.start(%{"a" => [head: 3, sessions: [%{"id" => "m1", "status" => "live"}]]})

    on_exit(fn ->
      Owner.thaw_all()
      FakeLive.unflag()
      FakeLive.stop()
      File.rm_rf(dir)
    end)

    opts = [
      store: store,
      live: FakeLive,
      journal: [dir: Path.join(dir, "migration"), echo: nil],
      preflight: FakeLive.preflight_opts(dir),
      poll_ms: 10,
      stable_ms: 10,
      later_fun: fn _ -> :ok end
    ]

    %{opts: opts, dir: dir}
  end

  describe "refusal inside a topic" do
    for var <- ~w(POLIANKA_TOPIC POLIANKA_SESSION POLIANKA_JCODE_MANAGER_TOPIC JCODE_SESSION_ID) do
      test "#{var} in the environment refuses with exit 2", %{opts: opts} do
        assert {[text], 2} = CLI.run(["window", "--dry-run"], %{unquote(var) => "x"}, opts)
        assert text == "polianka migrate: refused, run it from a plain shell, not from a topic"
        assert {[_], 2} = CLI.run(["status"], %{unquote(var) => "x"}, opts)
      end
    end

    test "a jcode or polianka-node ancestor refuses, a plain chain does not", %{opts: opts, dir: dir} do
      proc = Path.join(dir, "proc")

      proc_entry = fn pid, ppid, cmd, env ->
        d = Path.join(proc, to_string(pid))
        File.mkdir_p!(d)
        File.write!(Path.join(d, "stat"), "#{pid} (x y) S #{ppid} 1 1 0")
        File.write!(Path.join(d, "cmdline"), cmd)
        if env, do: File.write!(Path.join(d, "environ"), env)
      end

      proc_entry.(300, 200, "bash\0", nil)
      proc_entry.(200, 100, "/home/u/.jcode/bin/jcode\0--resume\0", nil)
      proc_entry.(100, 1, "sshd\0", nil)
      proc_entry.(400, 150, "bash\0", nil)
      proc_entry.(150, 1, "sshd\0", "HOME=/h\0")
      proc_entry.(500, 450, "bash\0", nil)
      proc_entry.(450, 1, "tmux\0", "JCODE_SESSION_ID=abc\0")

      assert {[_], 2} = CLI.run(["status"], %{}, [pid: 300, proc_root: proc] ++ opts)
      assert {[_ | _], 0} = CLI.run(["status"], %{}, [pid: 400, proc_root: proc] ++ opts)
      assert {[_], 2} = CLI.run(["status"], %{}, [pid: 500, proc_root: proc] ++ opts)
    end
  end

  test "window and rollback refuse while the window is disabled, status and dry run work", %{opts: opts} do
    assert {["polianka migrate: migration window is disabled (config migration_window_enabled)"], 2} =
             CLI.run(["window"], %{}, opts)

    assert {[_], 2} = CLI.run(["rollback"], %{}, opts)
    assert {["no migration window has run"], 0} = CLI.run(["status"], %{}, opts)
    assert {[head | _], 0} = CLI.run(["window", "--dry-run"], %{}, opts)
    assert head =~ "dry run: 1 topic(s), 0 blocking item(s); nothing was changed"
    assert FakeLive.calls() == []
  end

  test "a dry run lists the blockers and exits 1", %{opts: opts} do
    FakeLive.update(&put_in(&1, [:topics, "a", :sessions], [%{"id" => "s9", "status" => "starting"}]))
    assert {[head, line], 1} = CLI.run(["window", "--dry-run"], %{}, opts)
    assert head =~ "1 blocking item(s)"
    assert line =~ "a: sessions starting"
  end

  test "window runs, status shows it, rollback closes it", %{opts: opts} do
    Config.put_test(:migration_window_enabled, true)
    assert {[line], 0} = CLI.run(["window", "--ignore-tuis"], %{}, opts)
    assert line =~ "window 1 draining: 1 topic(s) in "

    assert {[first | _], 0} = CLI.run(["status"], %{}, opts)
    assert first == "window 1: draining"
    assert {[json], 0} = CLI.run(["status", "--json"], %{}, opts)
    assert %{"window" => %{"state" => "draining"}} = JSON.decode!(json)

    assert {[text], 0} = CLI.run(["rollback"], %{}, opts)
    assert text =~ "rolled back"
    assert Owner.window() == nil
  end

  test "a window that aborts exits 1 and says why", %{opts: opts} do
    Config.put_test(:migration_window_enabled, true)
    FakeLive.update(&put_in(&1, [:topics, "a", :sessions], [%{"id" => "s9", "status" => "starting"}]))
    assert {["preflight failed:", line], 1} = CLI.run(["window"], %{}, opts)
    assert line =~ "sessions starting"
  end

  test "an open window is pointed at --resume and rollback", %{opts: opts} do
    Config.put_test(:migration_window_enabled, true)
    assert {_, 0} = CLI.run(["window"], %{}, opts)
    assert {[text], 1} = CLI.run(["window"], %{}, opts)
    assert text =~ "--resume"
  end

  test "durations" do
    assert CLI.duration_ms("90") == 90_000
    assert CLI.duration_ms("30s") == 30_000
    assert CLI.duration_ms("10m") == 600_000
    assert CLI.duration_ms("2h") == 7_200_000
    assert CLI.duration_ms("soon") == 0
  end

  test "main prints the lines and the exit marker" do
    b64 = %{"argv" => ["status"], "env" => %{}, "pid" => nil} |> JSON.encode!() |> Base.encode64()
    out = ExUnit.CaptureIO.capture_io(fn -> CLI.main(b64) end)
    assert out =~ "@@exit 0"
  end

  test "the release directory and pjcode path of the script reach the preflight options" do
    req = %{"release_dir" => "/rel", "pjcode" => "/co/bin/pjcode"}
    assert CLI.preflight_opts(req) == [release_dir: "/rel", pjcode: "/co/bin/pjcode"]
    assert CLI.preflight_opts(%{"release_dir" => "", "pjcode" => nil}) == []
  end

  test "the node launcher path of the script reaches the preflight options (the smoke boots run it)" do
    assert CLI.preflight_opts(%{"node_bin" => "/co/bin/polianka-node"}) == [node_bin: "/co/bin/polianka-node"]
  end

  test "node-setup --dry-run goes to NodeSetup and changes nothing", %{opts: opts, dir: dir} do
    setup = [
      topics_dir: Path.join(dir, "setup-topics"),
      host: "m1",
      url: "ws://127.0.0.1:1/ws/topic",
      runtime: [edge: "m1", home: "/h"],
      jcode_bin: "/bin/jcode",
      token_ok_fun: fn _, _ -> :error end,
      mint_fun: fn _, _ -> flunk("minted") end,
      enable_fun: fn -> flunk("enabled") end
    ]

    assert {[head | _], 0} = CLI.run(["node-setup", "--dry-run"], %{}, [node_setup: setup] ++ opts)
    assert head =~ "node-setup (dry run)"
    refute File.exists?(Path.join(dir, "setup-topics"))
  end

  test "an unknown command prints usage and exits 2", %{opts: opts} do
    assert {[text], 2} = CLI.run(["frobnicate"], %{}, opts)
    assert text =~ "usage: polianka migrate"
  end
end
