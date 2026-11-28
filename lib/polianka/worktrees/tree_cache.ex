defmodule Polianka.Worktrees.TreeCache do
  @moduledoc """
  Short-lived cache of a repo's `git worktree list`, with one read in flight per repo.

  On a repo with hundreds of worktrees the list takes 8-17 s on NFS. Every `hub_worktree` list, commit and
  status call used to run it again, so overlapping calls piled up behind the git lock and answered late.
  Here a fresh answer (under `tree_cache_ms`) is served from ETS, and callers that arrive while a read
  runs share its result. Only a successful read is cached. `invalidate/1` drops the entry after a create,
  land or remove, and a read that was already running then is not cached and not joined by later callers.
  """
  use GenServer

  @vsn 1

  defmodule State do
    @moduledoc false
    # running: read ref => {repo, waiting callers}; current: repo => ref of the read new callers may join
    defstruct running: %{}, current: %{}
  end

  @table __MODULE__
  # a caller waits for the read it joined: the git call itself is capped at 60 s
  @wait_ms 70_000

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  The cached value for `repo`, else the result of `fun` (`{:ok, value}` or `:error`), run once however
  many callers ask at the same time. Without the cache process the function runs in the caller.
  """
  def fetch(repo, fun, ttl_ms \\ Polianka.Config.get(:tree_cache_ms)) do
    repo = Path.expand(repo)
    now = System.monotonic_time(:millisecond)

    case lookup(repo) do
      {at, value} when now - at < ttl_ms -> {:ok, value}
      _ -> join(repo, fun)
    end
  end

  @doc "Drop the entry of `repo` (a tree was created, landed or removed)."
  def invalidate(repo) do
    repo = Path.expand(repo)

    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, repo)
      GenServer.cast(__MODULE__, {:invalidate, repo})
    end

    :ok
  end

  defp lookup(repo) do
    with tab when tab != :undefined <- :ets.whereis(@table),
         [{^repo, at, value}] <- :ets.lookup(tab, repo) do
      {at, value}
    else
      _ -> nil
    end
  end

  # a hot reload adds this child to a supervisor that is already running: start it on first use
  defp join(repo, fun) do
    ask(repo, fun)
  catch
    :exit, {:noproc, _} -> join_after_start(repo, fun)
    :exit, _ -> :error
  end

  defp ask(repo, fun), do: GenServer.call(__MODULE__, {:fetch, repo, fun}, @wait_ms)

  defp join_after_start(repo, fun) do
    case Supervisor.start_child(Polianka.Worktrees, __MODULE__) do
      {:ok, _} -> ask(repo, fun)
      {:error, {:already_started, _}} -> ask(repo, fun)
      _ -> fun.()
    end
  catch
    :exit, {:noproc, _} -> fun.()
    :exit, _ -> :error
  end

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %State{}}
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

  @impl true
  def handle_cast({:invalidate, repo}, st), do: {:noreply, %{st | current: Map.delete(st.current, repo)}}

  @impl true
  def handle_info({ref, {repo, res}}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    with {:ok, value} <- res, true <- st.current[repo] == ref do
      :ets.insert(@table, {repo, System.monotonic_time(:millisecond), value})
    end

    {:noreply, finish(st, ref, res)}
  end

  def handle_info({:DOWN, ref, _, _, _}, st), do: {:noreply, finish(st, ref, :error)}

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
