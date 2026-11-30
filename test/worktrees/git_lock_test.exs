defmodule Polianka.Worktrees.GitLockTest do
  # index-lock audit: stale lock cleanup, per-repo write serialization, clean kills, optional locks
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.GitLock
  alias Polianka.Worktrees.Git

  @real_git System.find_executable("git")

  setup do
    prev = for k <- [:git_kill_grace_ms, :git_stale_lock_s], do: {k, Application.get_env(:polianka, k)}
    Application.put_env(:polianka, :git_kill_grace_ms, 300)
    Application.put_env(:polianka, :git_stale_lock_s, 60)
    unless Process.whereis(GitLock), do: start_supervised!(GitLock)
    tmp = Path.join(System.tmp_dir!(), "pk-gitlock-#{System.unique_integer([:positive])}")
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)
    g = fn args -> {_, 0} = System.cmd(@real_git, ["-C", repo | args], stderr_to_stdout: true) end
    g.(["init", "-q", "-b", "main"])
    g.(["config", "user.email", "t@t"])
    g.(["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "a\n")
    g.(["add", "."])
    g.(["commit", "-qm", "a"])

    on_exit(fn ->
      System.delete_env("PE_GIT_BIN")

      for {k, v} <- prev,
          do: if(v == nil, do: Application.delete_env(:polianka, k), else: Application.put_env(:polianka, k, v))

      File.rm_rf(tmp)
    end)

    %{repo: repo, tmp: tmp, g: g, lock: Path.join([repo, ".git", "index.lock"])}
  end

  defp age!(path, s), do: File.touch!(path, System.os_time(:second) - s)

  defp eventually(f, ms) do
    cond do
      f.() ->
        true

      ms <= 0 ->
        false

      true ->
        Process.sleep(25)
        eventually(f, ms - 25)
    end
  end

  defp fake_git(tmp, body) do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    path = Path.join(bin, "git")
    File.write!(path, "#!/bin/sh\nREAL=#{@real_git}\n" <> body)
    File.chmod!(path, 0o755)
    System.put_env("PE_GIT_BIN", path)
    path
  end

  test "stale lock: cleared when old and unheld, kept when fresh", %{repo: repo, lock: lock} do
    File.write!(lock, "")
    assert GitLock.clear_stale(repo) == {:kept, :fresh}
    assert File.exists?(lock)
    age!(lock, 120)
    assert GitLock.clear_stale(repo) == :cleared
    refute File.exists?(lock)
    assert GitLock.clear_stale(repo) == :none
  end

  test "stale lock: kept while a live process holds it open", %{repo: repo, lock: lock} do
    File.write!(lock, "")
    age!(lock, 120)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", "exec 3<\"$0\"; echo ok; exec sleep 5", lock]])

    assert_receive {^port, {:data, "ok\n"}}, 2_000
    assert eventually(fn -> GitLock.held?(lock, repo) end, 1_000)
    assert GitLock.clear_stale(repo) == {:kept, :held}
    assert File.exists?(lock)
    {:os_pid, pid} = Port.info(port, :os_pid)
    System.cmd("kill", ["-9", to_string(pid)])
    assert eventually(fn -> GitLock.clear_stale(repo) == :cleared end, 2_000)
  end

  test "a write clears a stale lock first", %{repo: repo, lock: lock} do
    File.write!(Path.join(repo, "b.txt"), "b\n")
    File.write!(lock, "")
    age!(lock, 120)
    assert {:ok, _} = Git.run(repo, ["add", "b.txt"])
    refute File.exists?(lock)
  end

  test "two concurrent writes on one repo serialize (also through a symlinked path)", %{repo: repo, tmp: tmp} do
    alias_path = Path.join(tmp, "link")
    File.ln_s!(repo, alias_path)
    me = self()

    work = fn dir, tag ->
      GitLock.with_lock(dir, fn ->
        send(me, {:in, tag, System.monotonic_time(:millisecond)})
        Process.sleep(150)
        send(me, {:out, tag, System.monotonic_time(:millisecond)})
      end)
    end

    t1 = Task.async(fn -> work.(repo, 1) end)
    t2 = Task.async(fn -> work.(alias_path, 2) end)
    Task.await_many([t1, t2])
    ev = for _ <- 1..4, do: receive(do: (m -> m))
    # in, out, in, out: never two inside at once
    assert [{:in, a, _}, {:out, a, o1}, {:in, b, i2}, {:out, b, _}] = ev
    assert a != b and i2 >= o1
    # a waiter times out instead of blocking forever
    holder =
      Task.async(fn ->
        GitLock.with_lock(repo, fn ->
          send(me, :holding)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :holding
    assert GitLock.with_lock(repo, fn -> :ran end, 100) == {:error, :lock_timeout}
    send(holder.pid, :release)
    Task.await(holder)
  end

  test "read-only calls carry GIT_OPTIONAL_LOCKS=0, writes do not", %{repo: repo, tmp: tmp} do
    fake_git(tmp, "echo \"locks=$GIT_OPTIONAL_LOCKS\"\n")
    assert {:ok, "locks=0\n"} = Git.run(repo, ["status", "--porcelain"])
    assert {:ok, "locks=0\n"} = Git.run(repo, ["rev-parse", "HEAD"])
    assert {:ok, "locks=0\n"} = Git.run(repo, ["worktree", "list", "--porcelain"])
    assert {:ok, "locks=\n"} = Git.run(repo, ["commit", "-m", "x"])
    assert {:ok, "locks=\n"} = Git.run(repo, ["worktree", "add", "x"])
    assert {"locks=0\n", 0} = Polianka.Actions.Defaults.git(repo, ["merge-base", "--is-ancestor", "a", "b"])
    assert Git.read_only?(["-c", "x=y", "diff"]) and not Git.read_only?(["-c", "x=y", "merge", "--ff-only"])
  end

  # A merge that writes MERGE_HEAD + index, then hangs ignoring SIGTERM (worst case: SIGKILL
  # after the grace, so git cannot clean up itself).
  defp slow_merge(tmp, g) do
    g.(["checkout", "-qb", "feat"])
    File.write!(Path.join(tmp, "repo/f.txt"), "f\n")
    g.(["add", "f.txt"])
    g.(["commit", "-qm", "f"])
    g.(["checkout", "-q", "main"])
    File.write!(Path.join(tmp, "repo/m.txt"), "m\n")
    g.(["add", "m.txt"])
    g.(["commit", "-qm", "m"])

    fake_git(tmp, """
    if [ "$3" = merge ] && [ "$4" = slow ]; then
      "$REAL" -C "$2" merge -q --no-commit --no-ff feat >/dev/null 2>&1
      : > "$2/.git/index.lock"
      trap '' TERM
      sleep 30
    fi
    exec "$REAL" "$@"
    """)
  end

  defp consistent?(repo, lock) do
    not File.exists?(lock) and not File.exists?(Path.join(repo, ".git/MERGE_HEAD")) and
      match?({"", 0}, System.cmd(@real_git, ["-C", repo, "status", "--porcelain"]))
  end

  test "a killed land leaves no index.lock and a clean tree", %{repo: repo, tmp: tmp, g: g, lock: lock} do
    slow_merge(tmp, g)
    {:ok, task} = Task.start(fn -> Git.run(repo, ["merge", "slow"], timeout: 30_000) end)
    # the real merge under 8-BEAM load can take longer than the 3 s default
    assert eventually(fn -> File.exists?(Path.join(repo, ".git/MERGE_HEAD")) and File.exists?(lock) end, 30_000)
    Process.exit(task, :kill)

    assert eventually(fn -> consistent?(repo, lock) end, 30_000),
           inspect(System.cmd(@real_git, ["-C", repo, "status", "--porcelain"]))
  end

  test "a timed-out write recovers the checkout before returning", %{repo: repo, tmp: tmp, g: g, lock: lock} do
    slow_merge(tmp, g)
    assert {:error, :timeout} = Git.run(repo, ["merge", "slow"], timeout: 400)
    assert consistent?(repo, lock)
  end
end
