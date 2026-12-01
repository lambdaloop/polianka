defmodule Polianka.Worktrees.Snapshot do
  @moduledoc """
  The one list cache of each repo's worktree state: the last read is kept in an ETS table, so the hot path
  (hub_worktree list, commit, land) reads memory instead of running git.

  A snapshot is `%{trees, owners, merged, at}`: the `git worktree list` rows, the owner files by tree path, the
  polianka/wt branches merged into main as `{branch, tip}` pairs, and the monotonic time (ms) when the read started
  (monotonic time can be negative, so there is no zero marker).

    * `fetch/3` returns the stored snapshot while it is under `worktree_snapshot_ms` old (counted from when its read
      finished); otherwise it runs the read
      once, however many callers ask at the same time. Only a successful read is stored, and a read that `drop/1`
      overtook is answered to its callers but not stored.
    * `put/2` stores a snapshot read in the caller (the synchronous rebuild after a land). A write older than the
      stored snapshot never replaces it, so a background read that started before a land cannot undo the rebuild.
    * `drop/1` forgets a repo: the next read rebuilds it in full before it returns.

  `Polianka.Tools.Worktree.Trees.snapshot/1` serves a stale snapshot at once and refreshes it in the background.
  The table lives as long as this process (the Worktrees supervisor starts it first). A hot reload starts it on
  first use, and without the supervisor the read runs in the caller.
  """
  use GenServer

  @vsn 1

  defmodule State do
    @moduledoc false
    # running: read ref => {repo, waiting callers}; current: repo => ref of the read that new callers may join
    defstruct running: %{}, current: %{}
  end

  @table :polianka_worktree_snapshot
  # a caller waits for the read it joined: the git calls inside are capped at 60 s
  @wait_ms 70_000

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %State{}}
  end

  # a hot load keeps the reads and the waiting callers; a state from another shape starts empty
  @impl true
  def code_change(_old_vsn, %State{} = st, _extra), do: {:ok, st}
  def code_change(_old_vsn, _old_state, _extra), do: {:ok, %State{}}

  @doc "The stored snapshot of a repo, or nil (also nil when the table is not running)."
  def get(repo) do
    case :ets.lookup(@table, Path.expand(repo)) do
      [{_, snap}] -> snap
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  The snapshot of `repo`: the stored one while it is under `ttl_ms` old, else the result of `fun` (`{:ok, snap}` or
  `:error`), run once however many callers ask at the same time. Without this process `fun` runs in the caller.
  """
  def fetch(repo, fun, ttl_ms \\ Polianka.Config.get(:worktree_snapshot_ms)) do
    repo = Path.expand(repo)
    snap = get(repo)

    if snap && System.monotonic_time(:millisecond) - Map.get(snap, :fresh_at, snap.at) < ttl_ms,
      do: {:ok, snap},
      else: join(repo, fun)
  end

  @doc """
  Store a snapshot of a repo, unless a newer one (by `at`) is already stored. Returns the snapshot that is stored.
  """
  def put(repo, snap) do
    GenServer.call(__MODULE__, {:put, Path.expand(repo), snap}, 5_000)
  catch
    :exit, _ -> snap
  end

  @doc "Forget a repo: its stored snapshot goes, and a read running now is answered to its callers but not stored."
  def drop(repo) do
    repo = Path.expand(repo)
    :ets.delete(@table, repo)
    GenServer.cast(__MODULE__, {:drop, repo})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # a hot reload adds this child to a supervisor that is already running: start it on first use
  defp join(repo, fun) do
    call(repo, fun)
  catch
    :exit, {:noproc, _} -> join_after_start(repo, fun)
    :exit, _ -> :error
  end

  defp call(repo, fun), do: GenServer.call(__MODULE__, {:fetch, repo, fun}, @wait_ms)

  defp join_after_start(repo, fun) do
    case Supervisor.start_child(Polianka.Worktrees, __MODULE__) do
      {:ok, _} -> call(repo, fun)
      {:error, {:already_started, _}} -> call(repo, fun)
      _ -> fun.()
    end
  catch
    :exit, {:noproc, _} -> fun.()
    :exit, _ -> :error
  end

  @impl true
  def handle_call({:fetch, repo, fun}, from, st) do
    case st.current do
      %{^repo => ref} ->
        {:noreply, update_in(st.running[ref], fn {r, waiters} -> {r, [from | waiters]} end)}

      _ ->
        t = Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fn -> {repo, fun.()} end)
        st = put_in(st.running[t.ref], {repo, [from]})
        {:noreply, put_in(st.current[repo], t.ref)}
    end
  end

  def handle_call({:put, repo, snap}, _from, st), do: {:reply, store(repo, snap), st}

  @impl true
  def handle_cast({:drop, repo}, st), do: {:noreply, %{st | current: Map.delete(st.current, repo)}}

  @impl true
  def handle_info({ref, {repo, res}}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    if st.current[repo] == ref do
      case res do
        {:ok, snap} -> store(repo, snap)
        _ -> :ok
      end
    end

    {:noreply, finish(st, ref, res)}
  end

  def handle_info({:DOWN, ref, _, _, _}, st), do: {:noreply, finish(st, ref, :error)}

  defp store(repo, snap) do
    snap_at = snap.at

    case :ets.lookup(@table, repo) do
      [{^repo, %{at: at} = old}] when at > snap_at ->
        old

      _ ->
        :ets.insert(@table, {repo, snap})
        snap
    end
  end

  defp finish(st, ref, res) do
    case Map.pop(st.running, ref) do
      {{repo, waiters}, running} ->
        Enum.each(waiters, &GenServer.reply(&1, res))
        current = if st.current[repo] == ref, do: Map.delete(st.current, repo), else: st.current
        %{st | running: running, current: current}

      {nil, _} ->
        st
    end
  end
end
