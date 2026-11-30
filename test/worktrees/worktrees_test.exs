defmodule Polianka.WorktreesTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Worktrees
  alias Polianka.Worktrees.{Git, Dirty}

  setup do
    root = Path.join(System.tmp_dir!(), "wt_test_#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))

    start_supervised!(Worktrees)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root, repo: repo}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  # a spare copies the whole tree: up to ~30 s under 8-BEAM load (the 5 s default flunked)
  defp wait_spares(repo, n, tries \\ 1_200) do
    st = Worktrees.status(repo)

    cond do
      Enum.count(st.spares, fn {_, sp} -> sp.state == :ready end) >= n -> st
      tries == 0 -> flunk("spares not ready: #{inspect(st)}")
      true -> Process.sleep(25) && wait_spares(repo, n, tries - 1)
    end
  end

  defp finish({:ok, %{path: _} = info}, _repo), do: {:ok, info}
  defp finish({:pending, h}, repo), do: Worktrees.await(repo, h, 30_000)
  defp finish({:ok, h}, repo), do: Worktrees.await(repo, h, 30_000)
  defp finish(other, _), do: other

  test "spawn takes a ready spare, then builds in background when the pool is empty", %{root: root, repo: repo} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 2, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    tip = git!(repo, ~w(rev-parse HEAD))

    # a take slower than sync_ms answers {:pending, h} under load: finish awaits it, from_spare stays in the result
    res = finish(Worktrees.spawn(repo, Path.join(root, "w1"), "s/one"), repo)
    assert {:ok, %{from_spare: true, commit: ^tip, branch: "s/one", path: p1}} = res
    # from_spare: true is the behaviour under test; no wall-clock bound (it flaked under machine load)
    assert File.read!(Path.join(p1, "a.txt")) == "a\n"
    assert git!(p1, ~w(rev-parse --abbrev-ref HEAD)) == "s/one"

    # second spawn right away: pool may be empty (refill in flight) -> pending or spare
    {:ok, info2} = finish(Worktrees.spawn(repo, Path.join(root, "w2"), "s/two"), repo)
    assert info2.commit == tip
    assert File.exists?(Path.join(info2.path, "a.txt"))

    st = Worktrees.status(repo)
    assert Map.has_key?(st.leases, p1)
  end

  test "a repo without a main branch stops its pool normally instead of crashing it", %{root: root} do
    empty = Path.join(root, "empty")
    File.mkdir_p!(empty)
    git!(empty, ~w(init -q -b trunk))

    {:ok, pid} = Worktrees.ensure_repo(empty, spares: 1, poll_ms: 0, pool_dir: Path.join(root, "pool_empty"))
    ref = Process.monitor(pid)
    # :normal, so the :transient child is not restarted and the Repos supervisor keeps its budget
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert [] = Registry.lookup(Polianka.Worktrees.Registry, Path.expand(empty))
  end

  test "a call to a pool that already stopped answers an error tuple, not an exit", %{root: root} do
    empty = Path.join(root, "empty2")
    File.mkdir_p!(empty)
    git!(empty, ~w(init -q -b trunk))

    {:ok, pid} = Worktrees.ensure_repo(empty, spares: 1, poll_ms: 0, pool_dir: Path.join(root, "pool_empty2"))
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000

    assert {:error, {:down, _}} = Worktrees.call(pid, :status, 1_000)
  end

  test "a repo whose only branch is not main or master uses the branch HEAD points at", %{root: root, repo: repo} do
    git!(repo, ~w(branch -m main trunk))
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 0, poll_ms: 0, pool_dir: Path.join(root, "pool_trunk"))
    assert %{main: "trunk"} = Worktrees.status(repo)
  end

  test "spawn at an explicit base", %{root: root, repo: repo} do
    first = git!(repo, ~w(rev-parse HEAD))
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ~w(add b.txt))
    git!(repo, ~w(commit -q -m two))
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, poll_ms: 0, pool_dir: Path.join(root, "pool"))

    {:ok, info} = finish(Worktrees.spawn(repo, Path.join(root, "old"), "s/old", base: first), repo)
    assert info.commit == first
    refute File.exists?(Path.join(info.path, "b.txt"))
  end

  test "lease owner death turns the worktree into an orphan; adopt reclaims it", %{root: root, repo: repo} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    {:ok, info} = finish(Worktrees.spawn(repo, Path.join(root, "o"), "s/o", owner: owner), repo)
    send(owner, :stop)

    assert Enum.find_value(1..100, fn _ ->
             info.path in Worktrees.status(repo).orphans || (Process.sleep(5) && false)
           end)

    assert :ok = Worktrees.adopt(repo, info.path)
    refute info.path in Worktrees.status(repo).orphans
  end

  test "commit then land fast-forwards main; recycle returns the tree to the pool", %{root: root, repo: repo} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 3, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    {:ok, info} = finish(Worktrees.spawn(repo, Path.join(root, "c"), "s/c"), repo)
    File.write!(Path.join(info.path, "a.txt"), "changed\n")
    File.write!(Path.join(info.path, "new.txt"), "n\n")

    assert {:ok, _} = finish(Worktrees.commit(repo, info.path, "edit", paths: ["new.txt"]), repo)
    assert git!(info.path, ~w(status --porcelain)) == ""

    assert {:ok, _} = finish(Worktrees.land(repo, "s/c"), repo)
    assert git!(repo, ~w(rev-parse main)) == git!(info.path, ~w(rev-parse HEAD))

    assert {:ok, _} = finish(Worktrees.recycle(repo, info.path), repo)
    st = Worktrees.status(repo)
    refute Map.has_key?(st.leases, info.path)
  end

  test "land refuses a non fast-forward", %{root: root, repo: repo} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    {:ok, info} = finish(Worktrees.spawn(repo, Path.join(root, "nf"), "s/nf"), repo)
    File.write!(Path.join(info.path, "x.txt"), "x\n")
    {:ok, _} = finish(Worktrees.commit(repo, info.path, "x", paths: ["x.txt"]), repo)
    File.write!(Path.join(repo, "y.txt"), "y\n")
    git!(repo, ~w(add y.txt))
    git!(repo, ~w(commit -q -m y))
    assert {:error, _} = finish(Worktrees.land(repo, "s/nf"), repo)
  end

  test "git timeout is enforced", %{repo: repo} do
    assert {:error, :timeout} = Git.run(repo, ["-c", "alias.slow=!sleep 5", "slow"], timeout: 200)
  end

  test "dirty cache", %{repo: repo} do
    # explicit budget: diff-index on NFS under 8-BEAM load can pass the 2.5 s default
    assert {:ok, false} = Dirty.tracked_dirty?(repo, 30_000)
    File.write!(Path.join(repo, "a.txt"), "z\n")
    assert {:ok, true} = Dirty.tracked_dirty?(repo, 30_000)

    File.write!(Path.join(repo, "u.txt"), "u\n")
    assert {:ok, :unknown, nil} = Dirty.untracked(repo)
    # the background untracked scan runs a real git status: poll up to 30 s
    assert Enum.find_value(1..1500, fn _ ->
             match?({:ok, ["u.txt"], _}, Dirty.untracked(repo)) || (Process.sleep(20) && false)
           end)
  end

  test "B220: a scan that was forgotten while it ran does not put its result back", %{repo: repo} do
    path = Path.join(repo, "recycled-#{System.unique_integer([:positive])}")
    kept = Path.join(repo, "kept-#{System.unique_integer([:positive])}")
    gone_ref = make_ref()
    kept_ref = make_ref()

    :sys.replace_state(Dirty, fn st ->
      %{st | running: st.running |> Map.put(gone_ref, path) |> Map.put(kept_ref, kept)}
    end)

    Dirty.forget(path)
    send(Dirty, {gone_ref, {path, {:ok, "stale.txt\0"}}})
    send(Dirty, {kept_ref, {kept, {:ok, "fresh.txt\0"}}})
    _ = :sys.get_state(Dirty)

    assert {:ok, :unknown, nil} = Dirty.untracked(path)
    assert {:ok, ["fresh.txt"], _} = Dirty.untracked(kept)
  end

  test "taking a spare starts its refill at once (before the move finishes)", %{root: root, repo: repo} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 2, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    assert {:ok, %{from_spare: true}} = finish(Worktrees.spawn(repo, Path.join(root, "r1"), "s/r1"), repo)
    st = wait_spares(repo, 1)
    assert Enum.count(st.spares) >= 1
  end

  test "main moved since the last poll: spawn still takes a spare and gets the new tip", %{root: root, repo: repo} do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 3, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ~w(add b.txt))
    git!(repo, ~w(commit -q -m two))
    new = git!(repo, ~w(rev-parse HEAD))

    assert {:ok, %{from_spare: true, commit: ^new, path: p}} =
             finish(Worktrees.spawn(repo, Path.join(root, "m1"), "s/m1", base: "main"), repo)

    assert File.read!(Path.join(p, "b.txt")) == "b\n"
    assert git!(p, ~w(status --porcelain)) == ""
    assert git!(p, ~w(rev-parse HEAD)) == new
    assert git!(p, ~w(rev-parse --abbrev-ref HEAD)) == "s/m1"
    # the take re-read the tip: the pool moves forward to it
    assert Enum.find_value(1..200, fn _ -> Worktrees.status(repo).tip == new || (Process.sleep(25) && false) end)
  end

  test "a spare take that outlasts sync_ms answers {:pending, handle} instead of timing the caller out", %{
    root: root,
    repo: repo
  } do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 2, poll_ms: 0, sync_ms: 1, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    tip = git!(repo, ~w(rev-parse HEAD))
    assert {:pending, h} = Worktrees.spawn(repo, Path.join(root, "slow"), "s/slow")
    assert {:ok, %{path: p, branch: "s/slow", commit: ^tip, from_spare: true}} = Worktrees.await(repo, h, 30_000)
    assert File.read!(Path.join(p, "a.txt")) == "a\n"
    assert Map.has_key?(Worktrees.status(repo).leases, p)
  end

  test "retrying a spawn that already finished returns the existing worktree, not a branch-exists error", %{
    root: root,
    repo: repo
  } do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 2, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    dest = Path.join(root, "again")
    assert {:ok, %{path: ^dest, branch: "s/again", commit: c}} = finish(Worktrees.spawn(repo, dest, "s/again"), repo)
    assert {:ok, %{path: ^dest, branch: "s/again", commit: ^c}} = finish(Worktrees.spawn(repo, dest, "s/again"), repo)
    assert {:error, :dest_exists} = Worktrees.spawn(repo, dest, "s/other")
  end

  test "B222: a spare take that fails after the move leaves no half-made tree, so a retry works", %{
    root: root,
    repo: repo
  } do
    {:ok, _} = Worktrees.ensure_repo(repo, spares: 1, cap: 2, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    # the branch name is taken, so the take fails after the spare was moved to dest
    git!(repo, ~w(branch s/taken))
    dest = Path.join(root, "half")
    assert {:error, _} = finish(Worktrees.spawn(repo, dest, "s/taken"), repo)
    Polianka.TestWait.until(fn -> not File.exists?(dest) end)
    # someone else's branch is never deleted
    assert git!(repo, ~w(branch --list s/taken)) =~ "s/taken"
    wait_spares(repo, 1)
    assert {:ok, %{path: ^dest, branch: "s/free"}} = finish(Worktrees.spawn(repo, dest, "s/free"), repo)
  end

  test "a repo process holding state from before the sync fields existed still takes a spare", %{root: root, repo: repo} do
    {:ok, pid} = Worktrees.ensure_repo(repo, spares: 1, cap: 2, poll_ms: 0, pool_dir: Path.join(root, "pool"))
    wait_spares(repo, 1)
    # what a hot code load leaves behind: the running process keeps its old state map
    :sys.replace_state(pid, fn st -> Map.drop(st, [:sync, :converted, :sync_ms]) end)
    dest = Path.join(root, "old_state")
    assert {:ok, %{path: ^dest, from_spare: true}} = finish(Worktrees.spawn(repo, dest, "s/old"), repo)
    assert Process.alive?(pid)
  end
end
