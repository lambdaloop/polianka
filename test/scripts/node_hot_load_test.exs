defmodule Polianka.Scripts.NodeHotLoadTest do
  # scripts/node-hot-load.sh against a real cli.sock (CliSocket in this VM) and fake release dirs: it asks a node
  # whose release differs only in modules to load (here --check: the real scripts/hot_load.exs runs, loads nothing),
  # and marks a node that needs a restart (ERTS changed) pending without loading it (no follower is spawned here: see
  # node_follow_test.exs). Never `apply`: that would repoint this VM's code path.
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime
  alias Polianka.TopicNode.{Boot, CliSocket}

  @script Path.expand("scripts/node-hot-load.sh")

  setup do
    base = Path.join(System.tmp_dir!(), "pe-nhl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "t1"))
    File.chmod!(Path.join(base, "t1"), 0o700)
    on_exit(fn -> File.rm_rf(base) end)
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    rt = :"nhl_rt_#{System.unique_integer([:positive])}"
    ropts = [name: rt, root: Path.join(base, "t1"), edge: "e1", boot: false, hosts: false, watch_rows: false]
    start_supervised!({Runtime, [root_watch_ms: 0] ++ ropts}, id: rt)
    cfg = Boot.config(id: "t1", topics_dir: base, halt: false, release_sha: "abc", stop_fun: fn _ -> :ok end)
    start_supervised!({CliSocket, [name: :nhl_cli, cfg: cfg, runtime: rt]}, id: :nhl_cli)
    {:ok, base: base}
  end

  defp release(base, name, erts) do
    dir = Path.join(base, name)
    File.mkdir_p!(Path.join(dir, "lib/polianka-1/ebin"))
    File.mkdir_p!(Path.join(dir, "releases/1"))
    File.mkdir_p!(Path.join(dir, erts))
    File.write!(Path.join(dir, "lib/polianka-1/ebin/Elixir.A.beam"), "same")
    for f <- ~w(sys.config runtime.exs vm.args env.sh), do: File.write!(Path.join(dir, "releases/1/" <> f), "same")
    dir
  end

  defp run(base, args) do
    log = Path.join(base, "hr.log")
    env = [{"POLIANKA_TOPICS_DIR", base}, {"HOT_RELOAD_LOG", log}, {"CALL_T", "30"}, {"POLIANKA_FOLLOW_SPAWN", "0"}]
    {_out, code} = System.cmd("bash", [@script | args], env: env, stderr_to_stdout: true)
    {code, File.read!(log)}
  end

  test "a node whose release differs only in modules is asked to load; one with another ERTS is left alone", %{
    base: base
  } do
    old = release(base, "old", "erts-1")
    File.write!(Path.join([base, "t1", "release"]), old)

    new = release(base, "new", "erts-1")
    assert {0, log} = run(base, ["--check", new])
    assert log =~ "node t1: check only: 0 module(s) would load live"
    assert log =~ "topic nodes: 1 answering"
    assert File.read!(Path.join([base, "t1", "release"])) == old

    other = release(base, "other", "erts-2")
    assert {0, log} = run(base, [other])
    assert log =~ "node t1: needs a restart (ERTS changed)"
    assert File.read!(Path.join([base, "t1", "release"])) == old
  end
end
