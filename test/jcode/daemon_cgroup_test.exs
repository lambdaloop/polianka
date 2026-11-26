defmodule Polianka.Jcode.DaemonCgroupTest do
  use ExUnit.Case, async: false
  alias Polianka.Jcode.Daemon

  @node_cg "0::/user.slice/user-67621.slice/user@67621.service/app.slice/polianka-elixir.service\n"

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-dcg-#{System.unique_integer([:positive])}")
    run = Path.join(dir, "run")
    File.mkdir_p!(run)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, run: run}
  end

  # A stand-in jcode: records its own pid, so the test can compare it with the
  # pid the launching shell moved into the cgroup.
  defp fake_bin(dir, marker) do
    bin = Path.join(dir, "fake-jcode")
    File.write!(bin, "#!/bin/sh\necho $$ > #{marker}\n")
    File.chmod!(bin, 0o755)
    bin
  end

  defp wait_for(path, tries \\ 50) do
    cond do
      File.exists?(path) and File.read!(path) != "" ->
        :ok

      tries == 0 ->
        flunk("#{path} never appeared")

      true ->
        Process.sleep(100)
        wait_for(path, tries - 1)
    end
  end

  test "the user manager cgroup comes from the node's own path, whatever the uid" do
    assert {:ok, "user.slice/user-67621.slice/user@67621.service"} = Daemon.user_manager_cgroup(@node_cg)

    assert {:ok, "user.slice/user-1000.slice/user@1000.service"} =
             Daemon.user_manager_cgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/x.service\n")
  end

  test "no user manager, or cgroup v1, gives no target" do
    assert :error = Daemon.user_manager_cgroup("0::/system.slice/polianka.service\n")
    assert :error = Daemon.user_manager_cgroup("12:memory:/user.slice/user@67621.service/x\n")
    assert :error = Daemon.user_manager_cgroup("")
  end

  test "the target is a leaf beside the node's unit, one per run dir", %{dir: dir} do
    root = Path.join(dir, "cgroot")
    File.mkdir_p!(Path.join(root, "user.slice/user-67621.slice/user@67621.service"))
    t = Daemon.cgroup_target("/r/a", @node_cg, root)

    assert String.starts_with?(
             t,
             Path.join(root, "user.slice/user-67621.slice/user@67621.service/polianka-jcode/jcode-")
           )

    assert t == Daemon.cgroup_target("/r/a", @node_cg, root)
    refute t == Daemon.cgroup_target("/r/b", @node_cg, root)
    assert nil == Daemon.cgroup_target("/r/a", "0::/system.slice/x.service\n", root)
    assert nil == Daemon.cgroup_target("/r/a", @node_cg, Path.join(dir, "missing"))
  end

  test "launch_cmd moves the launching shell into the leaf before exec", %{run: run} do
    cmd = Daemon.launch_cmd([run: run, cgroup: "/sys/fs/cgroup/x/jcode-1"], "/bin/jc", Daemon.paths(run), "A=1", "")
    {move, _} = :binary.match(cmd, "mkdir -p")
    {exec, _} = :binary.match(cmd, "exec ")
    assert move < exec
    assert cmd =~ "cgroup.procs"
    assert cmd =~ "cannot move into /sys/fs/cgroup/x/jcode-1"
  end

  test "without a cgroup the command is unchanged", %{run: run} do
    cmd = Daemon.launch_cmd([run: run], "/bin/jc", Daemon.paths(run), "A=1", "")
    refute cmd =~ "cgroup"
    refute cmd =~ "mkdir"
  end

  test "the daemon's shell and its exec'd process share the leaf", %{dir: dir, run: run} do
    marker = Path.join(dir, "marker")
    bin = fake_bin(dir, marker)
    p = Daemon.paths(run)
    target = Path.join(dir, "cg/polianka-jcode/jcode-1")
    cmd = Daemon.launch_cmd([run: run, cgroup: target], bin, p, "", "")

    assert {_, 0} = System.cmd("sh", ["-c", cmd], stderr_to_stdout: true)
    wait_for(marker)
    wait_for(Path.join(target, "cgroup.procs"))

    pid = String.trim(File.read!(marker))
    assert String.trim(File.read!(Path.join(target, "cgroup.procs"))) == pid
    assert String.trim(File.read!(p.pid)) == pid
  end

  test "a refused move keeps the daemon running and logs why", %{dir: dir, run: run} do
    marker = Path.join(dir, "marker")
    bin = fake_bin(dir, marker)
    p = Daemon.paths(run)
    blocker = Path.join(dir, "blocker")
    File.write!(blocker, "")
    target = Path.join(blocker, "jcode-1")
    cmd = Daemon.launch_cmd([run: run, cgroup: target], bin, p, "", "")

    assert {_, 0} = System.cmd("sh", ["-c", cmd], stderr_to_stdout: true)
    wait_for(marker)
    wait_for(p.log)

    assert File.read!(marker) != ""
    assert File.read!(p.log) =~ "polianka: daemon stays in the node's cgroup, cannot move into #{target}"
    refute File.exists?(Path.join(target, "cgroup.procs"))
  end
end
