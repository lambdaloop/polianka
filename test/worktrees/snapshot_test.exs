defmodule Polianka.Worktrees.SnapshotTest do
  @moduledoc """
  The worktree snapshot: one list cache per repo. A repo is read by git once and later reads come from memory. A stored
  snapshot is served as it is while a background read rebuilds it, so a warm hub op does not wait on git. Concurrent
  callers share one read, a failed read is not stored, and a read that a drop overtook is answered but not stored.
  """
  use ExUnit.Case, async: false

  alias Polianka.TestWait
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.Snapshot

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  setup %{tmp_dir: tmp} do
    repo = Path.join(Trees.real(tmp), "polianka-elixir")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["config", "user.email", "t@example.test"])
    git!(repo, ["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-q", "-m", "init"])
    start_supervised!(Worktrees)
    {:ok, repo: repo, calls: :counters.new(1, [])}
  end

  test "a warm repo is read from memory: the second read is the same snapshot", c do
    first = Trees.snapshot(c.repo)
    second = Trees.snapshot(c.repo)

    assert second.at == first.at
    assert Enum.any?(first.trees, &(Trees.real(&1.path) == Trees.real(c.repo)))
  end

  test "a stored snapshot is served as it is while a background read rebuilds it", c do
    snap = Trees.snapshot(c.repo)
    Snapshot.drop(c.repo)
    # a read older than the stale window: served now, rebuilt in the background
    old_at = System.monotonic_time(:millisecond) - 60_000
    Snapshot.put(c.repo, %{snap | trees: [], at: old_at, fresh_at: old_at})

    # the stored (due) snapshot comes back at once, without git; the rebuild runs in the background
    assert Trees.snapshot(c.repo).trees == []
    TestWait.until(fn -> Trees.snapshot(c.repo).trees != [] end, 10_000)
  end

  test "a read that took longer than the window is fresh from when it finished", c do
    snap = Trees.snapshot(c.repo)
    Snapshot.drop(c.repo)
    now = System.monotonic_time(:millisecond)
    # started 60 s ago and finished just now: not due, so no read runs
    Snapshot.put(c.repo, %{snap | trees: [:stored], at: now - 60_000, fresh_at: now})

    assert {:ok, %{trees: [:stored]}} = Snapshot.fetch(c.repo, fn -> raise "no read expected" end)
    assert Trees.snapshot(c.repo).trees == [:stored]
  end

  test "a write from a read that started earlier does not replace a newer snapshot", c do
    snap = Trees.snapshot(c.repo)
    newer = %{snap | trees: [:newer], at: snap.at + 1_000}
    older = %{snap | trees: [:older], at: snap.at - 1_000}

    Snapshot.put(c.repo, newer)
    assert Snapshot.put(c.repo, older) == newer
    assert Snapshot.get(c.repo).trees == [:newer]
  end

  test "callers that ask during one read share it", c do
    fun = read(c.calls, 300, {:ok, [:a]})

    results =
      1..6
      |> Enum.map(fn _ -> Task.async(fn -> Snapshot.fetch(c.repo, fun, 10_000) end) end)
      |> Task.await_many(5_000)

    assert Enum.all?(results, &match?({:ok, %{trees: [:a]}}, &1))
    assert :counters.get(c.calls, 1) == 1
  end

  test "a fresh snapshot is served without a new read, a dropped one is read again", c do
    fun = read(c.calls, 0, {:ok, [:a]})

    assert {:ok, %{trees: [:a]}} = Snapshot.fetch(c.repo, fun, 10_000)
    assert {:ok, %{trees: [:a]}} = Snapshot.fetch(c.repo, fun, 10_000)
    assert :counters.get(c.calls, 1) == 1

    Snapshot.drop(c.repo)
    assert {:ok, %{trees: [:a]}} = Snapshot.fetch(c.repo, fun, 10_000)
    assert :counters.get(c.calls, 1) == 2
  end

  test "an expired snapshot is read again", c do
    fun = read(c.calls, 0, {:ok, [:a]})

    assert {:ok, _} = Snapshot.fetch(c.repo, fun, 0)
    assert {:ok, _} = Snapshot.fetch(c.repo, fun, 0)
    assert :counters.get(c.calls, 1) == 2
  end

  test "a failed read is not stored", c do
    assert :error = Snapshot.fetch(c.repo, read(c.calls, 0, :error), 10_000)
    assert {:ok, %{trees: [:b]}} = Snapshot.fetch(c.repo, read(c.calls, 0, {:ok, [:b]}), 10_000)
    assert :counters.get(c.calls, 1) == 2
  end

  test "a read that a drop overtook is answered to its callers but not stored", c do
    slow = Task.async(fn -> Snapshot.fetch(c.repo, read(c.calls, 400, {:ok, [:old]}), 10_000) end)
    TestWait.until(fn -> :counters.get(c.calls, 1) == 1 end)
    Snapshot.drop(c.repo)

    assert {:ok, %{trees: [:new]}} = Snapshot.fetch(c.repo, read(c.calls, 0, {:ok, [:new]}), 10_000)
    assert {:ok, %{trees: [:old]}} = Task.await(slow, 5_000)
    assert {:ok, %{trees: [:new]}} = Snapshot.fetch(c.repo, read(c.calls, 0, {:ok, [:later]}), 10_000)
  end

  test "starts itself when the supervisor already runs without it (after a hot reload)", c do
    :ok = Supervisor.terminate_child(Worktrees, Snapshot)
    :ok = Supervisor.delete_child(Worktrees, Snapshot)
    refute Process.whereis(Snapshot)

    assert {:ok, %{trees: [:a]}} = Snapshot.fetch(c.repo, read(c.calls, 0, {:ok, [:a]}), 10_000)
    assert Process.whereis(Snapshot)
  end

  test "runs the read in the caller when there is no supervisor at all", c do
    stop_supervised!(Worktrees)
    assert {:ok, %{trees: [:a]}} = Snapshot.fetch(c.repo, read(c.calls, 0, {:ok, [:a]}), 10_000)
    assert :counters.get(c.calls, 1) == 1
  end

  test "a crashed read answers an error and the next caller reads again", c do
    assert :error = Snapshot.fetch(c.repo, fn -> raise "boom" end, 10_000)
    assert {:ok, %{trees: [:a]}} = Snapshot.fetch(c.repo, read(c.calls, 0, {:ok, [:a]}), 10_000)
  end

  # a read that takes `ms`, counts itself and answers `result`: {:ok, trees} becomes a snapshot started now
  defp read(calls, ms, result) do
    fn ->
      :counters.add(calls, 1, 1)
      started = System.monotonic_time(:millisecond)

      receive do
      after
        ms -> :ok
      end

      case result do
        {:ok, trees} -> {:ok, %{trees: trees, owners: %{}, merged: MapSet.new(), at: started}}
        :error -> :error
      end
    end
  end

  defp git!(dir, args) do
    {:ok, out} = Git.run(dir, args, lock: false)
    out
  end
end
