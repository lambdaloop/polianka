defmodule Polianka.Jcode.DaemonSandboxTest do
  use ExUnit.Case, async: false
  alias Polianka.Jcode.Daemon
  alias Polianka.Sandbox.Session, as: SbSession

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-dst-#{System.unique_integer([:positive])}")
    for d <- ~w(run repo/w home uhome), do: File.mkdir_p!(Path.join(dir, d))

    on_exit(fn ->
      Daemon.kill_procs(Path.join(dir, "run"), "KILL")
      File.rm_rf(dir)
    end)

    {:ok, dir: dir, run: Path.join(dir, "run")}
  end

  defp sb(dir, extra \\ %{}) do
    Map.merge(
      SbSession.input(
        id: "s1",
        access: %{"write" => ["w"]},
        repo: Path.join(dir, "repo"),
        cwd: Path.join(dir, "repo"),
        home: Path.join(dir, "home"),
        run: Path.join(dir, "run"),
        user_home: Path.join(dir, "uhome"),
        landlock: nil
      ),
      extra
    )
  end

  test "unsandboxed launch execs jcode directly and records the pid", %{run: run} do
    p = Daemon.paths(run)
    cmd = Daemon.launch_cmd([run: run], "/bin/jc", p, "A=1", "")
    assert cmd =~ "setsid -f sh -c"
    assert cmd =~ "echo $$ >"
    assert cmd =~ "exec '\\''/bin/jc'\\'' '\\''--no-update'\\'' '\\''api-bridge'\\''"
    refute cmd =~ "bwrap"
    refute File.exists?(Path.join(run, "sandbox.json"))
  end

  test "a sandbox with hundreds of read-only binds still launches: the script goes to a file", %{
    dir: dir,
    run: run
  } do
    # each worktree of a big repo adds binds; quoted twice inside `sh -c` the command passed
    # the kernel's 128 KiB per-argument cap and the launch exited 7 (E2BIG) without output
    ro =
      for i <- 1..600 do
        d = Path.join(dir, "repo/w/.git/worktrees/" <> String.duplicate("w", 150) <> "-#{i}")
        File.mkdir_p!(d)
        d
      end

    p = Daemon.paths(run)
    cmd = Daemon.launch_cmd([run: run, sandbox: sb(dir, %{extra_ro: ro})], "/bin/jc", p, "A=1", "")
    assert byte_size(cmd) < 16_384
    script = Path.join(run, "launch.sh")
    assert cmd =~ "setsid -f sh '#{script}'"
    body = File.read!(script)
    assert body =~ "echo $$ > '#{p.pid}'; exec 'bwrap'"
    assert body =~ List.last(ro)
    assert {_, 0} = System.cmd("sh", ["-n", script], env: [])
  end

  test "sandboxed launch execs bwrap around jcode, makes its dirs and records sandbox.json", %{
    dir: dir,
    run: run
  } do
    p = Daemon.paths(run)
    cmd = Daemon.launch_cmd([run: run, sandbox: sb(dir)], "/bin/jc", p, "A=1", "")
    assert cmd =~ "exec '\\''bwrap'\\''"

    assert cmd =~
             "'\\''--'\\'' '\\''/bin/jc'\\'' '\\''--no-update'\\'' '\\''api-bridge'\\'' '\\''--api-socket'\\'' '\\''#{p.api}'\\''"

    refute cmd =~ "die-with-parent"
    rec = JSON.decode!(File.read!(Path.join(run, "sandbox.json")))
    assert "sha256:" <> _ = rec["argv_sha"]
    assert rec["profile"] == "code_rw"
    assert rec["landlock"] == false
    assert List.last(rec["argv"]) == p.api
    assert Path.join(dir, "repo/w") in rec["rw"]
    refute Path.join(dir, "repo") in rec["rw"]
    # the access record (Polianka.Access) is stored with it, and is what the broker reads
    a = rec["access"]
    assert Polianka.Access.record?(a) and a["source"] == "sandbox" and a["session"] == "s1"
    assert Polianka.Access.covers?(a, Path.join(dir, "repo/w/f"), :write)
    refute Polianka.Access.covers?(a, "/usr/lib/f", :write)
    assert Polianka.Access.read(run) == a
    # private tmp from the mkdir list exists
    assert File.dir?(Path.join(run, "tmp"))
  end

  test "input: access maps to writes, network off leaves host net unless egress is on and available",
       %{dir: dir} do
    i = sb(dir)
    # the access record resolves a relative write entry against the session cwd
    assert i.access["write"] == [Path.join(dir, "repo/w")]
    assert Path.join(dir, "home") in i.host_rw and Path.join(dir, "run") in i.host_rw
    refute Map.has_key?(i, :net_args)

    unless Process.whereis(Polianka.Egress.Supervisor),
      do: start_supervised!(Polianka.Egress.Supervisor)

    off =
      SbSession.input(
        id: "s",
        access: %{"network" => false},
        cwd: dir,
        run: Path.join(dir, "run"),
        egress: true,
        landlock: nil
      )

    assert "--unshare-net" in off.net_args and off.net_env["HTTPS_PROXY"] =~ "127.0.0.1"
    assert off.access["write"] == [dir]

    assert SbSession.input(
             id: "s",
             access: %{"write" => false},
             cwd: dir,
             run: dir,
             landlock: nil
           ).access["write"] == []
  end

  test "the tool gate is off for a sandboxed session" do
    assert Polianka.Session.Server.tools(%{}, nil)["gate"] == true
    assert Polianka.Session.Server.tools(%{}, nil, true)["gate"] == false
    assert Polianka.Session.Server.sandbox_input(sandbox: false) == nil
    assert Polianka.Session.Server.sandbox_input([]) == nil
  end

  @tag timeout: 60_000
  @tag :bwrap
  test "a sandboxed fake daemon: pid file is bwrap, identity holds, reap kills it", %{
    dir: dir,
    run: run
  } do
    if Polianka.Sandbox.probe(dir).ok != true, do: flunk("bwrap unusable here (Polianka.TestSandbox probe passed)")
    bin = Path.join(dir, "home/fake-jcode")

    File.write!(bin, """
    #!/bin/sh
    touch "#{dir}/repo/escape" 2>/dev/null && echo escaped >> "#{run}/flags"
    exec python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' "$4"
    """)

    File.chmod!(bin, 0o755)
    s = sb(dir, %{access: %{"write" => ["w"]}})

    assert Daemon.ensure(run: run, home: Path.join(dir, "home"), jcode_bin: bin, sandbox: s) ==
             {:ok, :launched}

    [pid, _st] = String.split(File.read!(Daemon.paths(run).pid))

    assert File.read!("/proc/#{pid}/cmdline") |> String.split(<<0>>) |> hd() |> Path.basename() ==
             "bwrap"

    assert Daemon.bridge_running?(run)
    refute File.exists?(Path.join(run, "flags"))

    assert Daemon.ensure(run: run, home: Path.join(dir, "home"), jcode_bin: bin, sandbox: s) ==
             {:ok, :reused}

    Daemon.reap(run)
    Polianka.TestWait.until(fn -> not File.exists?("/proc/#{pid}") end)
    assert Daemon.procs(run) == []
  end
end
