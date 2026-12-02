defmodule Polianka.Worktrees do
  @moduledoc """
  Worktrees for sessions (§7.1): a spare pool per repo so a spawn takes ~0.3 s on NFS.

  One `Polianka.Worktrees.Repo` process per repository serializes ref and worktree changes
  (§13a); reads (`Polianka.Worktrees.Dirty`) never wait on it. Long work runs in tasks under
  `Polianka.Worktrees.Tasks`, so every call here returns within its timeout.

  Children for Edge.Supervisor: `Polianka.Worktrees` (this supervisor).
  """
  use Supervisor

  alias Polianka.Worktrees.Repo

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(_opts) do
    children = [
      # first, so it stops last: its terminate waits for in-flight git writes and recovers
      Polianka.GitLock,
      {Registry, keys: :unique, name: Polianka.Worktrees.Registry},
      # the per-repo worktree snapshots (trees, owners, merged branches) that hub ops read from memory
      Polianka.Worktrees.Snapshot,
      # the last good sandbox scope per session, reused by a land check whose scope read times out
      Polianka.Worktrees.ScopeMemory,
      {Task.Supervisor, name: Polianka.Worktrees.Tasks},
      {DynamicSupervisor, name: Polianka.Worktrees.Repos, strategy: :one_for_one, max_restarts: 20, max_seconds: 60},
      Polianka.Worktrees.Dirty,
      # the periodic prune of merged, clean, idle polianka worktrees (dry run unless worktree_prune_apply)
      Polianka.Worktrees.Prune
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Start (or find) the pool process for `repo` (path of its main checkout). Options:
  `main` (branch, default detected: main or master), `pool_dir` (same filesystem as the
  destination dirs; default `<repo>/../.polianka-spares/<name>`), `spares` (target count, 4;
  app env `:worktree_spares`), `cap` (max spares incl. taken/recycled, 8; `:worktree_spares_cap`), `poll_ms` (main tip poll, 30 s; 0 = off),
  `git_timeout` (ms, 120 s for checkouts).
  """
  def ensure_repo(repo, opts \\ []) do
    repo = Path.expand(repo)

    case Registry.lookup(Polianka.Worktrees.Registry, repo) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(Polianka.Worktrees.Repos, {Repo, Keyword.put(opts, :repo, repo)}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          e -> e
        end
    end
  end

  @doc """
  New worktree at `dest` on new branch `branch`. Options: `base` (commit-ish; default the
  main tip), `owner` (pid holding the lease; default caller), `timeout`.

  Returns `{:ok, info}` when a spare at `base` was taken (no file writes), or
  `{:pending, handle}` when the tree is being built in the background; `await/3` it before
  the first file tool. `info = %{path, branch, commit, from_spare}`.
  """
  def spawn(repo, dest, branch, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, Polianka.Config.get(:singleton_call_ms))

    with {:ok, pid} <- ensure_repo(repo),
         {:ok, base} <- resolve_base(repo, Keyword.get(opts, :base)) do
      owner = Keyword.get(opts, :owner, self())
      call(pid, {:spawn, Path.expand(dest), branch, base, owner}, timeout)
    end
  end

  @doc "Wait for a pending spawn (or any handle from `commit/3`, `land/3`, `recycle/3`)."
  def await(repo, handle, timeout \\ Polianka.Config.get(:singleton_call_ms)) do
    with {:ok, pid} <- ensure_repo(repo), do: call(pid, {:await, handle}, timeout)
  end

  @doc "Re-take the lease on an existing worktree (e.g. a restarted session)."
  def adopt(repo, path, owner \\ self()) do
    with {:ok, pid} <- ensure_repo(repo),
         do: call(pid, {:adopt, Path.expand(path), owner}, Polianka.Config.get(:singleton_call_ms))
  end

  @doc "Return a finished (landed) worktree to the pool with its `target/`. Background; returns a handle."
  def recycle(repo, path, opts \\ []) do
    with {:ok, pid} <- ensure_repo(repo),
         do:
           call(
             pid,
             {:recycle, Path.expand(path), Keyword.get(opts, :delete_branch, true)},
             Polianka.Config.get(:singleton_call_ms)
           )
  end

  @doc "Commit everything tracked + `paths` in `path`. Background task; returns `{:ok, handle}`."
  def commit(repo, path, message, opts \\ []) do
    with {:ok, pid} <- ensure_repo(repo),
         do:
           call(
             pid,
             {:commit, Path.expand(path), message, Keyword.get(opts, :paths, [])},
             Polianka.Config.get(:singleton_call_ms)
           )
  end

  @doc "Fast-forward main to `branch` (serialized). Background; returns `{:ok, handle}`."
  def land(repo, branch) do
    with {:ok, pid} <- ensure_repo(repo), do: call(pid, {:land, branch}, Polianka.Config.get(:singleton_call_ms))
  end

  @doc "Main moved (after a land elsewhere): re-read the tip and move spares forward."
  def main_moved(repo) do
    with {:ok, pid} <- ensure_repo(repo) do
      send(pid, :poll)
      :ok
    end
  end

  def status(repo) do
    with {:ok, pid} <- ensure_repo(repo), do: call(pid, :status, Polianka.Config.get(:singleton_call_ms))
  end

  @doc """
  The cached `git worktree list` of a repo (parsed maps), or nil when no Repo process runs for it or it has not
  read the list yet. Never starts a pool: the caller then reads git itself.
  """
  def cached_trees(repo) do
    case Registry.lookup(Polianka.Worktrees.Registry, Path.expand(repo)) do
      [{pid, _}] ->
        case call(pid, :trees, 2_000) do
          list when is_list(list) -> list
          _ -> nil
        end

      [] ->
        nil
    end
  end

  @doc """
  Re-read a repo after a create, land or remove: the snapshot is dropped (so a read still running from before the
  change is not joined or stored), then the trees, owner files and merged branches are stored again before this
  returns, so the next hub read sees the change. The running Repo, if any, gets the new trees too. A failed git read
  keeps the previous stored snapshot (it is put back), so the trees stay visible until a later read succeeds.
  """
  def refresh_trees(repo) do
    repo = Path.expand(repo)
    prev = Polianka.Worktrees.Snapshot.get(repo)
    Polianka.Worktrees.Snapshot.drop(repo)

    case Polianka.Tools.Worktree.Trees.rebuild(repo) do
      {:ok, %{trees: trees}} ->
        set_repo_trees(repo, trees)

      :error ->
        if prev, do: Polianka.Worktrees.Snapshot.put(repo, prev)
        :ok
    end
  end

  @doc """
  After one linked tree was removed (its folder moved away and `git worktree prune` ran), store the stored snapshot
  without that tree instead of reading git again. The other trees, their owner files, the real paths and the merged
  branches do not change with it, so they stand. The new snapshot is stamped now, so a read that began before this
  removal cannot replace it. Without a stored snapshot this is `refresh_trees/1`.
  """
  def forget_tree(repo, path, branch_deleted) do
    repo = Path.expand(repo)

    case Polianka.Worktrees.Snapshot.get(repo) do
      nil ->
        refresh_trees(repo)

      snap ->
        now = System.monotonic_time(:millisecond)
        real = Map.get(snap.real, path)

        patched = %{
          snap
          | trees: Enum.reject(snap.trees, &(&1.path == path)),
            owners: if(real, do: Map.delete(snap.owners, real), else: snap.owners),
            merged: forget_merged(snap.merged, branch_deleted),
            legacy: Map.delete(snap.legacy, path),
            real: Map.delete(snap.real, path),
            at: now,
            # freshness is kept: a stale snapshot stays stale and is re-read in the background
            fresh_at: Map.get(snap, :fresh_at, snap.at)
        }

        Polianka.Worktrees.Snapshot.put(repo, patched)
        set_repo_trees(repo, patched.trees)
    end
  end

  defp forget_merged(merged, nil), do: merged

  defp forget_merged(merged, branch) do
    merged |> Enum.reject(fn {name, _sha} -> name == branch end) |> MapSet.new()
  end

  defp set_repo_trees(repo, trees) do
    case Registry.lookup(Polianka.Worktrees.Registry, repo) do
      [{pid, _}] -> call(pid, {:set_trees, trees}, 5_000)
      [] -> :ok
    end
  end

  @doc false
  def call(pid, msg, timeout) do
    GenServer.call(pid, msg, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {reason, _} -> {:error, {:down, reason}}
  end

  defp resolve_base(_repo, nil), do: {:ok, nil}

  defp resolve_base(repo, ref) do
    case Polianka.Worktrees.Git.rev(repo, ref, timeout: 5_000) do
      {:ok, sha} -> {:ok, sha}
      {:error, _} -> {:error, {:bad_base, ref}}
    end
  end
end
