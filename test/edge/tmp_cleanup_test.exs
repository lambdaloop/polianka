defmodule Polianka.Edge.TmpCleanupTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.TmpCleanup

  setup do
    root = Path.join(System.tmp_dir!(), "pe-tmpclean-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  test "a finished run's private tmp is deleted, the run dir and its siblings stay", %{root: root} do
    run = Path.join(root, "run")
    File.mkdir_p!(Path.join([run, "tmp", "deep"]))
    File.write!(Path.join([run, "tmp", "deep", "f"]), "x")
    File.write!(Path.join(run, "bridge.log"), "keep")
    File.mkdir_p!(Path.join(root, "dev/sessions/w1"))

    assert {:ok, _} = TmpCleanup.clean(run)
    refute File.exists?(Path.join(run, "tmp"))
    assert File.exists?(Path.join(run, "bridge.log"))
    assert File.dir?(Path.join(root, "dev/sessions/w1"))
    assert TmpCleanup.clean(run) == :absent
  end

  test "a read-only dir inside the tmp (a killed test's chmod 0555) does not keep the tmp", %{root: root} do
    if System.get_env("USER") == "root", do: flunk("root ignores modes")
    nd = Path.join([root, "run", "tmp", "pe-beam-1", "nodel"])
    File.mkdir_p!(nd)
    File.write!(Path.join(nd, ".probe"), "")
    File.chmod!(nd, 0o555)
    on_exit(fn -> File.chmod(nd, 0o755) end)

    assert {:ok, _} = TmpCleanup.clean(Path.join(root, "run"))
    refute File.exists?(Path.join([root, "run", "tmp"]))
  end

  test "a tmp that is a symlink out of the run dir is never followed", %{root: root} do
    run = Path.join(root, "run")
    victim = Path.join(root, "victim")
    File.mkdir_p!(run)
    File.mkdir_p!(victim)
    File.write!(Path.join(victim, "precious"), "x")
    File.ln_s!(victim, Path.join(run, "tmp"))

    assert {:skip, {:not_a_dir, :symlink}} = TmpCleanup.clean(run)
    assert File.exists?(Path.join(victim, "precious"))
  end

  test "a run reached through a symlink still resolves inside its own realpath", %{root: root} do
    real = Path.join(root, "real")
    File.mkdir_p!(Path.join(real, "tmp"))
    File.ln_s!(real, Path.join(root, "link"))
    assert {:ok, p} = TmpCleanup.clean(Path.join(root, "link"))
    assert p == Path.join(real, "tmp") |> then(&elem(System.cmd("realpath", ["-m", &1]), 0)) |> String.trim()
  end

  test "shallow run dirs are refused" do
    assert {:skip, :run_too_shallow} = TmpCleanup.clean("/")
    assert {:skip, :run_too_shallow} = TmpCleanup.clean("/tmp")
  end

  test "B184: a session that started on the run after the check keeps its tmp", %{root: root} do
    run = Path.join(root, "run")
    File.mkdir_p!(Path.join(run, "tmp"))
    done = [%{"id" => "w1", "status" => "completed", "run" => run}]
    live = [%{"id" => "m2", "status" => "live", "run" => run} | done]
    me = self()

    # the new manager appears before the task starts
    assert :busy = TmpCleanup.reap_and_clean(run, "t", "/d", fn -> live end, fn _ -> send(me, :reaped) end)
    refute_received :reaped
    assert File.dir?(Path.join(run, "tmp"))

    # the new manager appears while the daemon is being reaped
    {:ok, agent} = Agent.start_link(fn -> done end)

    assert :busy =
             TmpCleanup.reap_and_clean(run, "t", "/d", fn -> Agent.get(agent, & &1) end, fn _ ->
               Agent.update(agent, fn _ -> live end)
             end)

    assert File.dir?(Path.join(run, "tmp"))
    assert [_] = TmpCleanup.reap_and_clean(run, "t", "/d", fn -> done end, fn _ -> :ok end)
    refute File.exists?(Path.join(run, "tmp"))
  end

  test "a shared run is idle only when every session on it finished" do
    ss = [
      %{"id" => "m", "status" => "live", "run" => "/r/a"},
      %{"id" => "w1", "status" => "completed", "run" => "/r/a"},
      %{"id" => "w2", "status" => "killed"},
      %{"id" => "w3", "status" => "completed"}
    ]

    refute TmpCleanup.run_idle?(ss, "/r/a", "/r/default")
    assert TmpCleanup.run_idle?(ss, "/r/default", "/r/default")
    assert TmpCleanup.idle_runs(ss, "/r/default") == ["/r/default"]
    done = Enum.map(ss, &Map.put(&1, "status", "completed"))
    assert TmpCleanup.idle_runs(done, "/r/default") == ["/r/a", "/r/default"]
  end
end
