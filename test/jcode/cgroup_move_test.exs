defmodule Polianka.Jcode.CgroupMoveTest do
  use ExUnit.Case, async: false
  alias Polianka.Jcode.{CgroupMove, Daemon}

  @self "0::/user.slice/user-1000.slice/user@1000.service/app.slice/polianka-elixir.service\n"
  @hub "/user.slice/user-1000.slice/user@1000.service/app.slice/polianka-elixir.service"

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-cgm-#{System.unique_integer([:positive])}")
    cg = Path.join(dir, "cg")
    a = Path.join(dir, "runs/a")
    b = Path.join(dir, "runs/b")
    File.mkdir_p!(Path.join(cg, @hub))
    File.mkdir_p!(a)
    File.mkdir_p!(b)
    on_exit(fn -> File.rm_rf(dir) end)
    opts = [self_cgroup: @self, cgroup_root: cg, edge: "edge-a", procs: procs(a, b)]
    {:ok, dir: dir, cg: cg, a: a, b: b, opts: opts, procs: procs(a, b)}
  end

  defp info(comm, ppid, cgroup, env, start),
    do: %{comm: comm, ppid: ppid, start: start, env: env, cgroup: cgroup}

  defp daemon_env(run, edge \\ "edge-a"),
    do: ["JCODE_RUNTIME_DIR=" <> run, "POLIANKA_EDGE=" <> edge, "HOME=/x"]

  # daemon A: sh 200, bwrap 201 (no marker, found through its parent), kernel 202 (in the sandbox)
  # daemon B: sh 300; beam 100 has no marker; 400 sits in another cgroup; 500 has the marker of another edge
  defp procs(a, b) do
    %{
      "100" => info("beam.smp", "1", @hub, [], "s100"),
      "200" => info("sh", "1", @hub, daemon_env(a), "s200"),
      "201" => info("bwrap", "200", @hub, [], "s201"),
      "202" => info("python", "201", @hub, [], "s202"),
      "300" => info("sh", "1", @hub, daemon_env(b), "s300"),
      "400" => info("sh", "1", "/other.slice", daemon_env(a), "s400"),
      "500" => info("sh", "1", @hub, daemon_env(a, "edge-b"), "s500")
    }
  end

  defp manifest(run), do: Path.join(run, "cgroup-move.json")

  defp state_of(run, pid) do
    with {:ok, bin} <- File.read(manifest(run)),
         {:ok, %{"entries" => es}} <- JSON.decode(bin),
         %{"state" => s} <- Enum.find(es, &(&1["pid"] == pid)) do
      s
    else
      _ -> nil
    end
  end

  test "plan assigns each member to its daemon and leaves the rest", %{opts: opts} do
    assert {:ok, %{entries: es, left: left}} = CgroupMove.plan(opts)
    assert Enum.map(es, & &1.pid) == ["200", "201", "202", "300"]
    assert Enum.map(left, & &1.pid) == ["100", "500"]
    assert Enum.find(es, &(&1.pid == "201")).kind == "bwrap"
  end

  test "plan carries the leaf a new launch would use", %{opts: opts, a: a, cg: cg} do
    {:ok, %{entries: es}} = CgroupMove.plan(opts)
    e = Enum.find(es, &(&1.pid == "200"))
    assert e.run == a
    assert e.from == Path.join(cg, @hub)
    assert e.to == Daemon.cgroup_target(a, @self, cg)
  end

  test "a canary run moves only its own processes", %{opts: opts, a: a, b: b} do
    assert {:ok, %{moved: 3, runs: runs}} = CgroupMove.move(opts ++ [run: a])
    assert Map.keys(runs) == [a]
    assert state_of(a, "200") == "moved"
    assert state_of(b, "300") == nil
    refute File.exists?(manifest(b))
  end

  test "the full move moves every planned process once and leaves the rest", %{opts: opts} do
    assert {:ok, %{moved: 4, gone: 0, refused: 0, skipped: 0, already: 0, left: left}} =
             CgroupMove.move(opts)

    assert Enum.map(left, & &1.pid) == ["100", "500"]
  end

  test "a second move moves nothing", %{opts: opts} do
    assert {:ok, %{moved: 4}} = CgroupMove.move(opts)
    assert {:ok, %{moved: 0, already: 4}} = CgroupMove.move(opts)
  end

  test "the plan is on disk before a pid is written", %{opts: opts, a: a} do
    me = self()

    lookup = fn pid ->
      send(me, {:state, pid, state_of(a, pid)})
      Map.get(opts[:procs], pid)
    end

    assert {:ok, _} = CgroupMove.move(opts ++ [lookup: lookup])
    assert_received {:state, "200", "planned"}
  end

  test "a reused pid is never moved", %{opts: opts, a: a, procs: procs} do
    lookup = fn
      "201" -> %{procs["201"] | start: "reused"}
      pid -> Map.get(procs, pid)
    end

    assert {:ok, %{moved: 2, skipped: 1}} = CgroupMove.move(opts ++ [lookup: lookup, run: a])
    assert state_of(a, "201") == "planned"
  end

  test "a pid that exited is counted as gone", %{opts: opts, a: a, procs: procs} do
    lookup = fn
      "202" -> nil
      pid -> Map.get(procs, pid)
    end

    assert {:ok, %{moved: 2, gone: 1}} = CgroupMove.move(opts ++ [lookup: lookup, run: a])
  end

  test "a leaf that cannot be created refuses its processes with a log line", %{
    opts: opts,
    cg: cg
  } do
    File.write!(
      Path.join([cg, "user.slice/user-1000.slice/user@1000.service", "polianka-jcode"]),
      "not a dir"
    )

    {{:ok, %{moved: 0, refused: 4}}, log} =
      ExUnit.CaptureLog.with_log(fn -> CgroupMove.move(opts) end)

    assert log =~ "stay in the node's cgroup"
  end

  test "rollback puts the processes back where they came from", %{
    opts: opts,
    a: a,
    cg: cg,
    procs: procs
  } do
    assert {:ok, %{moved: 4}} = CgroupMove.move(opts)
    leaf = Daemon.cgroup_target(a, @self, cg)
    in_leaf = "/" <> Path.relative_to(leaf, cg)

    lookup = fn pid ->
      case procs[pid] do
        nil -> nil
        i -> %{i | cgroup: in_leaf}
      end
    end

    assert {:ok, %{restored: 3, gone: 0, refused: 0}} =
             CgroupMove.rollback(a, cgroup_root: cg, lookup: lookup)

    refute File.exists?(manifest(a))
  end

  test "a refused rollback drops the processes it did put back from the manifest", %{
    opts: opts,
    a: a,
    cg: cg,
    procs: procs
  } do
    assert {:ok, %{moved: 4}} = CgroupMove.move(opts)
    leaf = Daemon.cgroup_target(a, @self, cg)
    in_leaf = "/" <> Path.relative_to(leaf, cg)
    lookup = fn pid -> with i when i != nil <- procs[pid], do: %{i | cgroup: in_leaf} end

    # pid 202 can no longer go back: its source has a directory where cgroup.procs belongs
    blocked = Path.join(cg, "blocked")
    File.mkdir_p!(Path.join(blocked, "cgroup.procs"))
    {:ok, bin} = File.read(manifest(a))
    {:ok, %{"entries" => es} = doc} = JSON.decode(bin)
    es = Enum.map(es, &if(&1["pid"] == "202", do: %{&1 | "from" => blocked}, else: &1))
    File.write!(manifest(a), JSON.encode!(%{doc | "entries" => es}))

    {{:ok, %{restored: 2, refused: 1}}, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        CgroupMove.rollback(a, cgroup_root: cg, lookup: lookup)
      end)

    assert state_of(a, "200") == nil
    assert state_of(a, "201") == nil
    assert state_of(a, "202") == "moved"
  end

  test "rollback counts a process that exited as gone", %{opts: opts, a: a, cg: cg} do
    assert {:ok, %{moved: 4}} = CgroupMove.move(opts)

    assert {:ok, %{restored: 0, gone: 3}} =
             CgroupMove.rollback(a, cgroup_root: cg, lookup: fn _ -> nil end)
  end

  test "a daemon's pid file roots a process whose env was cleared", %{
    opts: opts,
    a: a,
    procs: procs
  } do
    File.write!(Path.join(a, "bridge.pid"), "600\n")
    procs = Map.put(procs, "600", info("sh", "1", @hub, [], "s600"))
    assert {:ok, %{entries: es, left: left}} = CgroupMove.plan(Keyword.put(opts, :procs, procs))
    assert Enum.find(es, &(&1.pid == "600")).run == a
    refute Enum.any?(left, &(&1.pid == "600"))
  end

  test "no unified cgroup is an error" do
    assert {:error, :no_unified_cgroup} =
             CgroupMove.plan(self_cgroup: "1:name=systemd:/x\n", procs: %{})
  end

  test "plan reads this node's own /proc" do
    case CgroupMove.plan() do
      {:ok, %{entries: es, left: ls}} ->
        assert is_list(es) and is_list(ls)

      {:error, :no_unified_cgroup} ->
        :ok
    end
  end
end
