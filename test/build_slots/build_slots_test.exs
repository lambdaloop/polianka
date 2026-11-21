defmodule Polianka.BuildSlotsTest do
  use ExUnit.Case, async: false

  alias Polianka.BuildSlots
  alias Polianka.BuildSlots.TestCache

  setup do
    root = Path.join(System.tmp_dir!(), "bs_test_#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))

    shas =
      for i <- 1..3 do
        File.write!(Path.join(repo, "f"), "#{i}")
        git!(repo, ~w(add f))
        git!(repo, ["commit", "-q", "-m", "c#{i}"])
        git!(repo, ~w(rev-parse HEAD))
      end

    start_supervised!({BuildSlots, cache_dir: Path.join(root, "cache"), k: 2})
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, repo: repo, shas: shas, root: root}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  test "leases are exclusive and the nearest built slot wins", %{repo: repo, shas: [s1, s2, s3]} do
    {:ok, a} = BuildSlots.lease(repo, "stable", s1)
    {:ok, b} = BuildSlots.lease(repo, "stable", s1)
    assert a.dir != b.dir
    assert {"CARGO_TARGET_DIR", a.dir} in a.env
    assert {:error, _} = BuildSlots.lease(repo, "stable", s1, timeout: 0)

    :ok = BuildSlots.release(a, s1)
    :ok = BuildSlots.release(b, s3)

    {:ok, c} = BuildSlots.lease(repo, "stable", s3)
    assert c.dir == b.dir
    :ok = BuildSlots.release(c, s3)

    {:ok, d} = BuildSlots.lease(repo, "stable", s2)
    assert d.dir in [a.dir, b.dir]
    :ok = BuildSlots.release(d, s2)
  end

  test "a waiting lease gets the slot when the holder releases", %{repo: repo, shas: [s1 | _]} do
    {:ok, a} = BuildSlots.lease(repo, "x", s1, k: 1)
    t = Task.async(fn -> BuildSlots.lease(repo, "x", s1, timeout: 5_000) end)
    Process.sleep(100)
    :ok = BuildSlots.release(a, s1)
    assert {:ok, %{dir: dir}} = Task.await(t)
    assert dir == a.dir
  end

  test "owner death frees its lease", %{repo: repo, shas: [s1 | _]} do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, l} = BuildSlots.lease(repo, "y", s1, k: 1)
        send(parent, {:leased, l})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:leased, _}, 5_000
    assert {:error, _} = BuildSlots.lease(repo, "y", s1, timeout: 0)
    send(pid, :stop)
    assert {:ok, _} = BuildSlots.lease(repo, "y", s1, timeout: 2_000)
  end

  test "test cache round trip" do
    assert :miss = TestCache.get("abc", "cargo test", "stable")
    TestCache.put("abc", "cargo test", "stable", %{exit: 0})
    assert {:ok, %{exit: 0}} = TestCache.get("abc", "cargo test", "stable")
  end
end
