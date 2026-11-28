defmodule Polianka.Worktrees.TreeCacheTest do
  use ExUnit.Case, async: false

  alias Polianka.Worktrees.TreeCache

  setup do
    start_supervised!(Polianka.Worktrees)
    repo = Path.join(System.tmp_dir!(), "tree-cache-#{System.unique_integer([:positive])}")
    on_exit(fn -> TreeCache.invalidate(repo) end)
    %{repo: repo, calls: :counters.new(1, [])}
  end

  # a read that takes `ms`, counts itself and returns `value`
  defp read(calls, ms, value) do
    fn ->
      :counters.add(calls, 1, 1)

      receive do
      after
        ms -> value
      end
    end
  end

  test "callers that ask during one read share it", %{repo: repo, calls: calls} do
    fun = read(calls, 300, {:ok, [:a]})

    results =
      1..6 |> Enum.map(fn _ -> Task.async(fn -> TreeCache.fetch(repo, fun, 10_000) end) end) |> Task.await_many(5_000)

    assert Enum.all?(results, &(&1 == {:ok, [:a]}))
    assert :counters.get(calls, 1) == 1
  end

  test "a fresh answer is served without a new read, an invalidated one is read again", %{repo: repo, calls: calls} do
    fun = read(calls, 0, {:ok, [:a]})

    assert {:ok, [:a]} = TreeCache.fetch(repo, fun, 10_000)
    assert {:ok, [:a]} = TreeCache.fetch(repo, fun, 10_000)
    assert :counters.get(calls, 1) == 1

    TreeCache.invalidate(repo)
    assert {:ok, [:a]} = TreeCache.fetch(repo, fun, 10_000)
    assert :counters.get(calls, 1) == 2
  end

  test "an expired answer is read again", %{repo: repo, calls: calls} do
    fun = read(calls, 0, {:ok, [:a]})

    assert {:ok, _} = TreeCache.fetch(repo, fun, 0)
    assert {:ok, _} = TreeCache.fetch(repo, fun, 0)
    assert :counters.get(calls, 1) == 2
  end

  test "a failed read is not cached", %{repo: repo, calls: calls} do
    assert :error = TreeCache.fetch(repo, read(calls, 0, :error), 10_000)
    assert {:ok, [:b]} = TreeCache.fetch(repo, read(calls, 0, {:ok, [:b]}), 10_000)
    assert :counters.get(calls, 1) == 2
  end

  test "a read that an invalidation overtook is not cached", %{repo: repo, calls: calls} do
    slow = Task.async(fn -> TreeCache.fetch(repo, read(calls, 400, {:ok, [:old]}), 10_000) end)
    Polianka.TestWait.until(fn -> :counters.get(calls, 1) == 1 end)
    TreeCache.invalidate(repo)

    assert {:ok, [:new]} = TreeCache.fetch(repo, read(calls, 0, {:ok, [:new]}), 10_000)
    assert {:ok, [:old]} = Task.await(slow, 5_000)
    assert {:ok, [:new]} = TreeCache.fetch(repo, read(calls, 0, {:ok, [:later]}), 10_000)
  end

  test "starts itself when the supervisor already runs without it (after a hot reload)", %{repo: repo, calls: calls} do
    :ok = Supervisor.terminate_child(Polianka.Worktrees, TreeCache)
    :ok = Supervisor.delete_child(Polianka.Worktrees, TreeCache)
    refute Process.whereis(TreeCache)

    assert {:ok, [:a]} = TreeCache.fetch(repo, read(calls, 0, {:ok, [:a]}), 10_000)
    assert Process.whereis(TreeCache)
  end

  test "runs the read in the caller when there is no supervisor at all", %{repo: repo, calls: calls} do
    stop_supervised!(Polianka.Worktrees)
    assert {:ok, [:a]} = TreeCache.fetch(repo, read(calls, 0, {:ok, [:a]}), 10_000)
    assert :counters.get(calls, 1) == 1
  end

  test "a crashed read answers an error and the next caller reads again", %{repo: repo, calls: calls} do
    assert :error = TreeCache.fetch(repo, fn -> raise "boom" end, 10_000)
    assert {:ok, [:a]} = TreeCache.fetch(repo, read(calls, 0, {:ok, [:a]}), 10_000)
  end
end
