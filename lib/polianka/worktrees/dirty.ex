defmodule Polianka.Worktrees.Dirty do
  @moduledoc """
  Dirty state without waiting on the repo serializer (§7.1).

  - `tracked_dirty?/2`: `git diff-index --quiet HEAD --` (0.08-0.12 s on NFS), 2.5 s cap so
    a gate stays under jcode's 3 s auto-background (spike finding 4). Timeout = `{:error, :timeout}`,
    callers fail closed.
  - `untracked/2`: answered from an ETS cache with its age; a stale or missing entry triggers
    one background `git ls-files --others --exclude-standard` (0.5-2.4 s on NFS).
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    defstruct running: %{}
  end

  alias Polianka.Worktrees.Git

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

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %State{}}
  end

  @impl true
  def handle_cast({:refresh, path}, st) do
    if Enum.any?(st.running, fn {_, p} -> p == path end) do
      {:noreply, st}
    else
      t =
        Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fn ->
          {path, Git.run(path, ["ls-files", "-z", "--others", "--exclude-standard"], timeout: 60_000)}
        end)

      {:noreply, put_in(st.running[t.ref], path)}
    end
  end

  def handle_cast({:forget, path}, st) do
    {gone, keep} = Enum.split_with(st.running, fn {_, p} -> p == path end)
    for {ref, _} <- gone, do: Process.demonitor(ref, [:flush])
    {:noreply, %{st | running: Map.new(keep)}}
  end

  @impl true
  def handle_info({ref, {path, res}}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    # a result whose scan was forgotten meanwhile (the tree was recycled) is dropped
    if Map.has_key?(st.running, ref), do: store(path, res)

    {:noreply, %{st | running: Map.delete(st.running, ref)}}
  end

  def handle_info({:DOWN, ref, _, _, _}, st), do: {:noreply, %{st | running: Map.delete(st.running, ref)}}

  defp store(path, {:ok, out}) do
    files = out |> String.split(<<0>>, trim: true)
    :ets.insert(@table, {path, System.monotonic_time(:millisecond), files})
  end

  defp store(_path, _res), do: :ok
end
