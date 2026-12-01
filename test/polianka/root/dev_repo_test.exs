defmodule Polianka.Root.DevRepoTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.DevRepo
  alias Polianka.TestWait

  setup do
    repo = Path.join(System.tmp_dir!(), "devrepo-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(repo, "dev"))
    on_exit(fn -> File.rm_rf(repo) end)
    {:ok, repo: repo}
  end

  test "init, managed gitignore, commit_now reports sha/files", %{repo: repo} do
    assert DevRepo.init_repo(repo) == nil
    assert File.read!(Path.join(repo, "dev/.gitignore")) =~ "polianka managed"
    assert DevRepo.commit_now(repo, "auto") == :clean
    File.write!(Path.join(repo, "dev/notes.md"), "hi")
    File.write!(Path.join(repo, "dev/x.png"), "img")
    assert {:ok, %{"sha" => sha, "files" => 1, "reason" => "auto"}} = DevRepo.commit_now(repo, "auto", ["n1"])
    assert sha =~ ~r/^[0-9a-f]{40}$/
  end

  test "numstat rows survive git warning lines mixed into the output" do
    out =
      "warning: in the working copy of 'a.md', LF will be replaced by CRLF the next time Git touches it\n" <>
        "1\t0\ta.md\n-\t-\timg.bin\n" <> "warning: something else\tabout\ta tab\n" <> "3\t2\tdir/with space.md\n"

    assert DevRepo.numstat_rows(out) == [["1", "0", "a.md"], ["-", "-", "img.bin"], ["3", "2", "dir/with space.md"]]
    assert DevRepo.numstat_rows("warning: only noise\n") == []
  end

  test "touch debounces into one commit and calls back", %{repo: repo} do
    me = self()
    DevRepo.init_repo(repo)
    File.write!(Path.join(repo, "dev/a.md"), "a")
    pid = DevRepo.touch(repo, "auto", "n1", fn r -> send(me, {:c, r}) end, debounce_ms: 50)
    DevRepo.touch(repo, "auto", "n2", fn r -> send(me, {:c, r}) end)
    assert_receive {:c, %{"nodes" => ["n1", "n2"], "sha" => _}}, 5_000
    refute_receive {:c, _}, 200
    assert DevRepo.flush(pid) == nil
    GenServer.stop(pid)
  end

  # a test callback as {m, f, a}: the result is appended to args
  def report(pid, res), do: send(pid, {:c, res})

  test "B073: the commit callback may be {m, f, a}, which survives a reload of the caller's module", %{repo: repo} do
    DevRepo.init_repo(repo)
    File.write!(Path.join(repo, "dev/a.md"), "a")
    pid = DevRepo.touch(repo, "auto", "n1", {__MODULE__, :report, [self()]}, debounce_ms: 50)
    assert_receive {:c, %{"nodes" => ["n1"], "sha" => _}}, 5_000
    GenServer.stop(pid)
  end

  test "a commit that fails on git is retried, not dropped", %{repo: repo} do
    me = self()
    DevRepo.init_repo(repo)
    File.write!(Path.join(repo, "dev/a.md"), "a")
    lock = Path.join(repo, "dev/.git/index.lock")
    File.write!(lock, "")
    pid = DevRepo.touch(repo, "auto", "n1", fn r -> send(me, {:c, r}) end, debounce_ms: 50, lock_backoff_ms: 100)
    refute_receive {:c, _}, 300
    File.rm!(lock)
    assert_receive {:c, %{"sha" => _}}, 5_000
    GenServer.stop(pid)
  end

  test "X10: turn ends and ledger writes trigger dev/ auto-commit" do
    assert Polianka.Topic.Server.dev_trigger([%{"type" => "turn.ended", "node" => "n1"}]) == {"auto", "n1"}
    assert Polianka.Topic.Server.dev_trigger([%{"type" => "ledger.appended", "node" => "n1"}]) == {"ledger", nil}
    assert Polianka.Topic.Server.dev_trigger([%{"type" => "post.created"}]) == nil
  end

  describe "index.lock backoff" do
    setup %{repo: repo} do
      DevRepo.init_repo(repo)
      File.write!(Path.join(repo, "dev/a.md"), "a")
      lock = Path.join(repo, "dev/.git/index.lock")
      File.write!(lock, "")
      {:ok, lock: lock}
    end

    test "a lock that stays keeps the commit pending, the cooldown doubles, and it commits once the lock is gone",
         %{repo: repo, lock: lock} do
      me = self()
      cb = fn r -> send(me, {:c, r}) end
      pid = DevRepo.touch(repo, "auto", "n1", cb, debounce_ms: 20, lock_backoff_ms: 10_000)

      # the debounce fires once, finds the lock and backs off for lock_backoff_ms: no git runs, nothing is dropped
      TestWait.until(fn -> :sys.get_state(pid).fails == 1 end)
      st = :sys.get_state(pid)
      assert st.pending != nil
      assert (st.blocked_until - System.monotonic_time(:millisecond)) in 5_000..10_000

      # a new touch during the cooldown does not pull the flush forward
      DevRepo.touch(repo, "auto", "n2", cb)
      assert :sys.get_state(pid).blocked_until == st.blocked_until
      refute_receive {:c, _}, 200
      assert :sys.get_state(pid).fails == 1

      for _ <- 1..3, do: assert({:error, :index_locked} = DevRepo.flush(pid))
      st = :sys.get_state(pid)
      assert st.fails == 4
      assert st.pending.nodes == ["n1", "n2"]
      assert st.blocked_until - System.monotonic_time(:millisecond) > 70_000
      assert File.exists?(lock), "the lock must never be removed by the debouncer"

      File.rm!(lock)
      assert {:ok, %{"sha" => _, "nodes" => ["n1", "n2"]}} = DevRepo.flush(pid)
      assert_receive {:c, %{"nodes" => ["n1", "n2"]}}
      st = :sys.get_state(pid)
      assert %{pending: nil, fails: 0, blocked_until: nil, reported: nil} = st
      GenServer.stop(pid)
    end

    test "the debouncer retries by itself after the cooldown and commits when the lock went away",
         %{repo: repo, lock: lock} do
      me = self()
      pid = DevRepo.touch(repo, "auto", "n1", fn r -> send(me, {:c, r}) end, debounce_ms: 20, lock_backoff_ms: 60)
      TestWait.until(fn -> :sys.get_state(pid).fails >= 3 end)
      refute_received {:c, _}
      File.rm!(lock)
      assert_receive {:c, %{"sha" => _}}, 5_000
      TestWait.until(fn -> :sys.get_state(pid).fails == 0 end)
      GenServer.stop(pid)
    end
  end

  test "code_change from vsn 2 adds the backoff fields" do
    old = %{
      __struct__: DevRepo.State,
      repo: "/tmp/r",
      debounce: 1000,
      max_delay: 5000,
      pending: nil,
      timer: nil,
      vsn: 2
    }

    assert {:ok, %DevRepo.State{vsn: 3, fails: 0, blocked_until: nil, lock_backoff: 30_000, repo: "/tmp/r"}} =
             DevRepo.code_change(2, old, [])
  end
end
