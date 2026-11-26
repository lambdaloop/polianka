defmodule Polianka.Jcode.SweepTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Daemon
  alias Polianka.Session.Boot

  setup do
    root = Path.join(System.tmp_dir!(), "pe-sw-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  # a detached `sleep` carrying the given env, like a jcode daemon would
  defp fake(env) do
    port =
      Port.open({:spawn_executable, "/bin/sleep"}, [
        :binary,
        args: ["60"],
        env: Enum.map(env, fn {k, v} -> {~c"#{k}", ~c"#{v}"} end)
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true) end)
    await_env(pid, Enum.map(env, fn {k, v} -> "#{k}=#{v}" end))
    to_string(pid)
  end

  # Port.open returns once the child is forked, not exec'd: until the exec, /proc/<pid>/environ still shows
  # this VM's env, and the sweep would not see the fake's env. Wait for the child's own env instead.
  defp await_env(pid, want, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    have =
      case File.read("/proc/#{pid}/environ") do
        {:ok, bytes} -> String.split(bytes, <<0>>)
        _ -> []
      end

    cond do
      Enum.all?(want, &(&1 in have)) -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("sleep #{pid} never exec'd with its env")
      true -> Process.sleep(1) && await_env(pid, want, deadline)
    end
  end

  defp await_dead(pid, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      not alive?(pid) -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("#{pid} still alive after the sweep")
      true -> Process.sleep(1) && await_dead(pid, deadline)
    end
  end

  defp alive?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, st} -> not String.contains?(st, ") Z ")
      _ -> false
    end
  end

  test "sweep kills only this edge's orphans under root", %{root: root} do
    edge = "edge-#{System.unique_integer([:positive])}"
    orphan = fake(POLIANKA_EDGE: edge, JCODE_RUNTIME_DIR: Path.join(root, "a"))
    kept = fake(POLIANKA_EDGE: edge, JCODE_RUNTIME_DIR: Path.join(root, "b"))
    other_edge = fake(POLIANKA_EDGE: "someone-else", JCODE_RUNTIME_DIR: Path.join(root, "c"))
    shared = fake(JCODE_RUNTIME_DIR: Path.join(root, "d"))
    outside = fake(POLIANKA_EDGE: edge, JCODE_RUNTIME_DIR: root <> "-sibling/x")
    assert Enum.map(Daemon.edge_procs(root, edge), &elem(&1, 0)) |> Enum.sort() == Enum.sort([orphan, kept])
    assert Daemon.sweep(root, [Path.join(root, "b")], edge: edge) == [orphan]
    await_dead(orphan)
    for p <- [kept, other_edge, shared, outside], do: assert(alive?(p), "spared #{p}")
  end

  test "a pid whose start time changed (reused) is never killed" do
    p = fake(POLIANKA_EDGE: "x", JCODE_RUNTIME_DIR: "/tmp/nowhere")
    {:ok, st} = Daemon.start_time(p)
    assert Daemon.kill_verified([{p, st <> "0"}], "KILL", fn _ -> true end) == []
    assert Daemon.kill_verified([{p, st}], "KILL", fn env -> "POLIANKA_EDGE=y" in env end) == []
    assert alive?(p)
    assert Daemon.kill_verified([{p, st}], "KILL", fn _ -> true end) == [p]
  end

  test "reap removes sockets and pid file", %{root: root} do
    run = Path.join(root, "r")
    File.mkdir_p!(run)
    p = Daemon.paths(run)
    for f <- [p.api, p.main, p.pid], do: File.write!(f, "")
    pid = fake(JCODE_RUNTIME_DIR: run)
    assert Daemon.reap(run) == [pid]
    for f <- [p.api, p.main, p.pid], do: refute(File.exists?(f))
  end

  test "boot reattach is staggered: at most 5 starts per 100 ms" do
    me = self()
    specs = for i <- 1..12, do: [id: "s#{i}", run: "/tmp/none-#{i}"]
    t0 = System.monotonic_time(:millisecond)

    res =
      Boot.reattach(specs,
        start: fn s ->
          send(me, {:at, System.monotonic_time(:millisecond) - t0})
          s[:id]
        end
      )

    assert length(res.started) == 12

    ts =
      for _ <- 1..12,
          do:
            (receive do
               {:at, t} -> t
             end)

    # any 100 ms window holds at most 5 starts
    for t <- ts, do: assert(Enum.count(ts, &(&1 >= t and &1 < t + 100)) <= 5)
    assert List.last(ts) >= 200
  end
end
