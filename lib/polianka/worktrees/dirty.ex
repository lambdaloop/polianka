defmodule Polianka.Worktrees.Dirty do
  @moduledoc """
  Dirty state without waiting on the repo serializer (§7.1).

  - `tracked_dirty?/2`: `git diff-index --quiet HEAD --` (0.08-0.12 s on NFS), 2.5 s cap so
    a gate stays under jcode's 3 s auto-background (spike finding 4). Timeout = `{:error, :timeout}`,
    callers fail closed.
  - `untracked/2`: answered from an ETS cache with its age; a stale or missing entry triggers
    one background `git ls-files --others --exclude-standard` (0.5-2.4 s on NFS).
  - Scans run at most `:dirty_scan_max` (app env, default 6) at a time across all trees: the rest
    wait in a queue (a path is queued or running once). A scan that fails (timeout, git error) is
    not retried by every read: the path backs off 2x per failure from `:dirty_backoff_ms` (default
    5 s) up to 5 min, and the cached answer (if any) keeps being served.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  # vsn 2: waiting (scans queued behind the concurrency cap) and failed (path => {failures, retry_at})
  @vsn 2

  defmodule State do
    @moduledoc false
    defstruct running: %{}, waiting: [], failed: %{}
  end

  require Logger

  alias Polianka.Worktrees.Git

  @backoff_max_ms 300_000

  @table __MODULE__
  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  def tracked_dirty?(path, timeout \\ 2_500) do
    case Git.code(path, ["diff-index", "--quiet", "HEAD", "--"], timeout: timeout) do
      {:ok, 0, _} -> {:ok, false}
      {:ok, 1, _} -> {:ok, true}
      {:ok, c, out} -> {:error, {:exit, c, out}}
      e -> e
    end
  end

  @doc """
  Cached untracked files: `{:ok, files, age_ms}` or `{:ok, :unknown, nil}` while the first scan
  runs. Options: `max_age` (ms, 30 s) beyond which a refresh is started (answer still returned).
  """
  def untracked(path, opts \\ []) do
    path = Path.expand(path)
    max_age = Keyword.get(opts, :max_age, Polianka.Config.get(:dirty_stale_ms))
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, path) do
      [{^path, at, files}] ->
        if now - at > max_age, do: refresh(path)
        {:ok, files, now - at}

      [] ->
        refresh(path)
        {:ok, :unknown, nil}
    end
  end

  @doc "Start a background scan (deduplicated per path)."
  def refresh(path), do: GenServer.cast(__MODULE__, {:refresh, Path.expand(path)})

  @doc "Drop the cache entry (worktree recycled or removed)."
  def forget(path) do
    path = Path.expand(path)
    :ets.delete(@table, path)
    # a scan of this path that is still running must not put its stale result back
    GenServer.cast(__MODULE__, {:forget, path})
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  # an older struct lacks the newer keys: rebuild it from its fields so the defaults fill in
  defp migrate(%State{} = st), do: struct(State, Map.from_struct(st))
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %State{}}
  end

  @impl true
  def handle_cast({:refresh, path}, st) do
    cond do
      path in Map.values(st.running) -> {:noreply, st}
      path in st.waiting -> {:noreply, st}
      backing_off?(st, path) -> {:noreply, st}
      map_size(st.running) >= scan_max() -> {:noreply, %{st | waiting: st.waiting ++ [path]}}
      true -> {:noreply, start_scan(st, path)}
    end
  end

  def handle_cast({:forget, path}, st) do
    {gone, keep} = Enum.split_with(st.running, fn {_, p} -> p == path end)
    for {ref, _} <- gone, do: Process.demonitor(ref, [:flush])

    {:noreply,
     %{st | running: Map.new(keep), waiting: List.delete(st.waiting, path), failed: Map.delete(st.failed, path)}
     |> start_waiting()}
  end

  @impl true
  def handle_info({ref, {path, res}}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    # a result whose scan was forgotten meanwhile (the tree was recycled) is dropped
    st =
      if Map.has_key?(st.running, ref) do
        st = %{st | running: Map.delete(st.running, ref)}
        scan_done(st, path, res)
      else
        st
      end

    {:noreply, start_waiting(st)}
  end

  def handle_info({:DOWN, ref, _, _, reason}, st) do
    case Map.pop(st.running, ref) do
      {nil, _} ->
        {:noreply, st}

      {path, running} ->
        {:noreply, %{st | running: running} |> scan_done(path, {:error, {:crashed, reason}}) |> start_waiting()}
    end
  end

  defp scan_max, do: max(1, Polianka.Config.get(:dirty_scan_max))

  defp start_scan(st, path) do
    t =
      Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fn ->
        {path, Git.run(path, ["ls-files", "-z", "--others", "--exclude-standard"], timeout: 60_000)}
      end)

    put_in(st.running[t.ref], path)
  end

  # fills the free slots from the queue, oldest first, skipping a path that is backing off meanwhile
  defp start_waiting(%{waiting: [path | rest]} = st) do
    if map_size(st.running) < scan_max() do
      st = %{st | waiting: rest}
      if backing_off?(st, path), do: start_waiting(st), else: st |> start_scan(path) |> start_waiting()
    else
      st
    end
  end

  defp start_waiting(st), do: st

  defp scan_done(st, path, {:ok, out}) do
    store(path, {:ok, out})
    %{st | failed: Map.delete(st.failed, path)}
  end

  defp scan_done(st, path, res) do
    fails = elem(Map.get(st.failed, path, {0, 0}), 0) + 1
    wait = backoff(fails)
    Logger.warning("dirty: ls-files in #{path} failed (#{fails} in a row, next try in #{wait} ms): #{inspect(res)}")
    %{st | failed: Map.put(st.failed, path, {fails, System.monotonic_time(:millisecond) + wait})}
  end

  defp backing_off?(st, path) do
    case Map.fetch(st.failed, path) do
      {:ok, {_, retry_at}} -> System.monotonic_time(:millisecond) < retry_at
      :error -> false
    end
  end

  @doc false
  def backoff(fails) when fails >= 1 do
    base = Polianka.Config.get(:dirty_backoff_ms)
    min(base * Integer.pow(2, min(fails - 1, 20)), @backoff_max_ms)
  end

  defp store(path, {:ok, out}) do
    files = out |> String.split(<<0>>, trim: true)
    :ets.insert(@table, {path, System.monotonic_time(:millisecond), files})
  end
end
