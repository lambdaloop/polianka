defmodule Polianka.Tools.Worktree.ListSnapshots do
  @moduledoc """
  The snapshots behind hub_worktree list, read within a time budget.

  A repo with a stored snapshot answers from memory (a stale one refreshes in the background). A repo with none has its
  read started at once in the background, and the list waits for it only until the budget ends: source "read" when the
  read finished in time, "pending" when it did not (shown with no trees), "failed" when git failed (nothing stored).
  """

  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees.Snapshot

  # ms from the start of the list's scan
  @budget_ms 6_000

  @doc """
  Per repo `{repo, source, snapshot, ms}`, in the order of `repos`. `started` is the monotonic ms the scan began.
  """
  def snapshots(repos, started) do
    stored = Map.new(repos, fn repo -> {repo, Snapshot.get(repo)} end)
    reads = for {repo, nil} <- stored, do: {repo, now(), start_read(repo)}
    deadline = started + @budget_ms
    done = Map.new(reads, fn {repo, t0, t} -> {repo, {await(t, deadline), now() - t0}} end)
    Enum.map(repos, &one(&1, stored[&1], done[&1]))
  end

  defp one(repo, nil, {{:ok, snap}, ms}), do: {repo, "read", snap, ms}
  defp one(repo, nil, {:pending, ms}), do: {repo, "pending", Trees.empty(), ms}
  defp one(repo, nil, {_error, ms}), do: {repo, "failed", Trees.empty(), ms}

  defp one(repo, snap, nil) do
    Trees.refresh_if_stale(repo, snap)
    {repo, "stored", snap, 0}
  end

  # a read of the repo in the background; Snapshot.fetch joins a read already running for it
  defp start_read(repo) do
    Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fn ->
      Snapshot.fetch(repo, fn -> Trees.read_snapshot(repo) end)
    end)
  end

  # the result of a read that ends by the deadline; a read still running then is left to finish (it stores its snapshot)
  defp await(t, deadline) do
    case Task.yield(t, max(deadline - now(), 0)) || Task.shutdown(t, :brutal_kill) do
      {:ok, {:ok, snap}} -> {:ok, snap}
      {:ok, _} -> :error
      {:exit, _} -> :error
      nil -> :pending
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
