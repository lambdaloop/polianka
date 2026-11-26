defmodule Polianka.GitLock do
  @moduledoc """
  Per-repo serialization and crash recovery for git writes (index-lock audit, fixes 1 and 2).

  * `with_lock/3`: one writer per checkout (key = realpath of the dir). The wait happens in
    the caller (a `:global` lock local to this node), never in a shared process loop. Before
    the write, a provably stale `index.lock` is removed (`clear_stale/2`).
  * Ops in flight are registered with this GenServer. If the owner dies mid-write (task
    killed, timeout, shutdown), a recovery runs: wait for the git group to exit (the runner
    sends SIGTERM, then SIGKILL after the grace), remove the dead lock, `merge --abort` /
    `rebase --abort` a half-done merge or rebase. On shutdown, `terminate/2` waits up to the
    grace for running writes, then kills their owners and recovers, so the repo is left
    consistent before the node stops.

  Config (`:polianka` app env): `git_stale_lock_s` (60), `git_kill_grace_ms` (5000).
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    defstruct ops: %{}, mons: %{}, recovering: %{}
  end

  require Logger

  def stale_s, do: Polianka.Config.get(:git_stale_lock_s)
  def grace_ms, do: Polianka.Config.get(:git_kill_grace_ms)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: 3 * grace_ms() + 5_000}

  # ------------------------------------------------------------------ public API

  @doc "Run `fun` holding the per-repo write lock of `dir`. `{:error, :lock_timeout}` if not acquired in `timeout` ms."
  def with_lock(dir, fun, timeout \\ 60_000) do
    real = realpath(dir)
    if Process.get({__MODULE__, real}), do: fun.(), else: locked(dir, real, fun, timeout)
  end

  defp locked(dir, real, fun, timeout) do
    id = {{__MODULE__, real}, self()}
    deadline = System.monotonic_time(:millisecond) + timeout

    if acquire(id, deadline) do
      try do
        clear_stale(dir)
        token = begin_op(real)
        Process.put({__MODULE__, real}, true)

        try do
          fun.()
        after
          Process.delete({__MODULE__, real})
          end_op(token)
        end
      after
        :global.del_lock(id, [node()])
      end
    else
      {:error, :lock_timeout}
    end
  end

  defp acquire(id, deadline) do
    cond do
      :global.set_lock(id, [node()], 0) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(20)
        acquire(id, deadline)
    end
  end

  @doc "`<gitdir>/index.lock` for a checkout (main or linked worktree), or nil."
  def index_lock(dir) do
    case git_dir(dir),
      do: (
        nil -> nil
        gd -> Path.join(gd, "index.lock")
      )
  end

  @doc "The git dir of a checkout: `<dir>/.git` or the `gitdir:` target of a linked worktree."
  def git_dir(dir) do
    dot = Path.join(dir, ".git")

    cond do
      File.dir?(dot) ->
        dot

      File.regular?(dot) ->
        with {:ok, "gitdir: " <> p} <- File.read(dot), do: Path.expand(String.trim(p), dir), else: (_ -> nil)

      File.exists?(Path.join(dir, "HEAD")) and File.dir?(Path.join(dir, "objects")) ->
        dir

      true ->
        nil
    end
  end

  @doc """
  Remove `index.lock` of `dir` if it is at least `stale_s` old (option `:min_age_s`) and no
  live process holds it. Returns `:none | :cleared | {:kept, :fresh | :held}`.
  """
  def clear_stale(dir, opts \\ []) do
    min_age = Keyword.get(opts, :min_age_s, stale_s())

    with lock when is_binary(lock) <- index_lock(dir),
         {:ok, st} <- File.stat(lock, time: :posix) do
      age = System.os_time(:second) - st.mtime

      cond do
        age < min_age -> {:kept, :fresh}
        held?(lock, dir) -> {:kept, :held}
        true -> remove_lock(lock, age, st.size, Keyword.get(opts, :why, :stale))
      end
    else
      _ -> :none
    end
  end

  @doc """
  True if a live process holds `lock` open, or a live git process runs in `dir`
  (cwd or `-C dir`). Scans `/proc`; false where `/proc` is missing.
  """
  def held?(lock, dir) do
    real_lock = realpath(lock)
    real_dir = realpath(dir)
    me = System.pid()

    case File.ls("/proc") do
      {:ok, ents} ->
        Enum.any?(ents, fn pid ->
          pid != me and Regex.match?(~r/^\d+$/, pid) and proc_holds?(pid, real_lock, real_dir)
        end)

      _ ->
        false
    end
  end

  defp proc_holds?(pid, lock, dir) do
    base = "/proc/" <> pid

    fd? =
      case File.ls(base <> "/fd") do
        {:ok, fds} -> Enum.any?(fds, fn fd -> match?({:ok, ^lock}, read_link(base <> "/fd/" <> fd)) end)
        _ -> false
      end

    fd? or
      case File.read(base <> "/cmdline") do
        {:ok, cl} ->
          argv = String.split(cl, <<0>>, trim: true)

          if Enum.any?(Enum.take(argv, 2), &(Path.basename(&1) == "git")) do
            match?({:ok, ^dir}, read_link(base <> "/cwd")) or c_dir(argv) == dir
          else
            false
          end

        _ ->
          false
      end
  end

  defp c_dir(argv) do
    case Enum.drop_while(argv, &(&1 != "-C")) do
      ["-C", d | _] -> realpath(d)
      _ -> nil
    end
  end

  defp read_link(p) do
    case :file.read_link_all(String.to_charlist(p)) do
      {:ok, t} -> {:ok, List.to_string(t)}
      e -> e
    end
  end

  defp remove_lock(lock, age, size, why) do
    case File.rm(lock) do
      :ok ->
        Logger.warning("git: removed #{why} #{lock} (age #{age} s, #{size} bytes, no live holder)")
        :telemetry.execute([:polianka, :git, :index_lock_cleared], %{age_s: age, bytes: size}, %{lock: lock, why: why})
        :cleared

      {:error, :enoent} ->
        :none

      {:error, e} ->
        Logger.warning("git: could not remove #{why} #{lock}: #{inspect(e)}")
        {:kept, e}
    end
  end

  @doc """
  Leave `dir` consistent after a git writer died: wait (up to the grace) for holders to exit,
  remove the dead `index.lock`, abort a half-done merge or rebase.
  """
  def recover(dir) do
    lock = index_lock(dir)
    deadline = System.monotonic_time(:millisecond) + grace_ms() + 1_000
    wait_unheld(lock, dir, deadline)
    if lock, do: clear_stale(dir, min_age_s: 0, why: :dead)

    gd = git_dir(dir)

    if gd do
      if File.exists?(Path.join(gd, "rebase-merge")) or File.exists?(Path.join(gd, "rebase-apply")) do
        Logger.warning("git: aborting a rebase left by a killed writer in #{dir}")
        Polianka.Worktrees.Git.code(dir, ["rebase", "--abort"], lock: false)
      end

      if File.exists?(Path.join(gd, "MERGE_HEAD")) do
        Logger.warning("git: aborting a merge left by a killed writer in #{dir}")
        Polianka.Worktrees.Git.code(dir, ["merge", "--abort"], lock: false)
      end
    end

    :ok
  end

  defp wait_unheld(nil, _dir, _deadline), do: :ok

  defp wait_unheld(lock, dir, deadline) do
    if File.exists?(lock) and held?(lock, dir) and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(50)
      wait_unheld(lock, dir, deadline)
    else
      :ok
    end
  end

  @doc "Resolve symlinks in every component (missing tail components are kept as is)."
  def realpath(p), do: resolve(Path.split(Path.expand(p)), "/", 0)

  defp resolve(_, acc, n) when n > 40, do: acc
  defp resolve([], acc, _), do: acc
  defp resolve(["/" | rest], _acc, n), do: resolve(rest, "/", n)

  defp resolve([c | rest], acc, n) do
    p = Path.join(acc, c)

    case :file.read_link_all(String.to_charlist(p)) do
      {:ok, t} -> resolve(Path.split(Path.expand(List.to_string(t), acc)) ++ rest, "/", n + 1)
      _ -> resolve(rest, p, n)
    end
  end

  # ------------------------------------------------------------------ op registry

  defp begin_op(real) do
    case Process.whereis(__MODULE__) do
      nil -> nil
      pid -> GenServer.call(pid, {:begin, self(), real}, 5_000) && {pid, self(), real}
    end
  catch
    :exit, _ -> nil
  end

  defp end_op(nil), do: :ok
  defp end_op({pid, owner, real}), do: GenServer.cast(pid, {:end, owner, real})

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, %State{}}
  end

  @impl true
  def handle_call({:begin, owner, real}, _from, st) do
    st =
      if Map.has_key?(st.mons, owner),
        do: st,
        else: %{st | mons: Map.put(st.mons, owner, Process.monitor(owner))}

    {:reply, true, %{st | ops: Map.update(st.ops, {owner, real}, 1, &(&1 + 1))}}
  end

  @impl true
  def handle_cast({:end, owner, real}, st) do
    ops =
      case Map.get(st.ops, {owner, real}) do
        n when is_integer(n) and n > 1 -> Map.put(st.ops, {owner, real}, n - 1)
        _ -> Map.delete(st.ops, {owner, real})
      end

    st = %{st | ops: ops}

    st =
      if Enum.any?(Map.keys(ops), fn {o, _} -> o == owner end) do
        st
      else
        {ref, mons} = Map.pop(st.mons, owner)
        if ref, do: Process.demonitor(ref, [:flush])
        %{st | mons: mons}
      end

    {:noreply, st}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, owner, reason}, st) do
    {dead, ops} = Enum.split_with(st.ops, fn {{o, _}, _} -> o == owner end)
    st = %{st | ops: Map.new(ops), mons: Map.delete(st.mons, owner)}

    st =
      Enum.reduce(dead, st, fn {{_, real}, _}, st ->
        Logger.warning("git: writer #{inspect(owner)} died (#{inspect(reason)}) mid-write in #{real}; recovering")
        :telemetry.execute([:polianka, :git, :writer_died], %{}, %{dir: real})
        pid = spawn_link(fn -> with_lock(real, fn -> recover(real) end, 3 * grace_ms()) end)
        %{st | recovering: Map.put(st.recovering, pid, real)}
      end)

    {:noreply, st}
  end

  def handle_info({:EXIT, pid, _}, st), do: {:noreply, %{st | recovering: Map.delete(st.recovering, pid)}}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    g = grace_ms()
    deadline = System.monotonic_time(:millisecond) + g
    owners = st.ops |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    # 1. let running writes finish within the grace
    wait_until(fn -> not Enum.any?(owners, &Process.alive?/1) end, deadline)

    # 2. still running: kill the owner (its port closes, the git group gets SIGTERM, then
    #    SIGKILL after the grace) and recover the repo ourselves
    #    (ops whose owner died during the wait without ending are recovered too)
    ops = drain_ends(st.ops)
    stuck = for {{o, real}, _} <- ops, do: {o, real}
    Enum.each(stuck, fn {o, _} -> if Process.alive?(o), do: Process.exit(o, :kill) end)
    Enum.each(stuck |> Enum.map(&elem(&1, 1)) |> Enum.uniq(), &recover/1)

    # 3. recoveries already running
    wait_until(
      fn -> not Enum.any?(Map.keys(st.recovering), &Process.alive?/1) end,
      System.monotonic_time(:millisecond) + g + 1_000
    )

    :ok
  end

  defp drain_ends(ops) do
    receive do
      {:"$gen_cast", {:end, o, r}} -> drain_ends(Map.delete(ops, {o, r}))
    after
      0 -> ops
    end
  end

  defp wait_until(f, deadline) do
    cond do
      f.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        Process.sleep(50)
        wait_until(f, deadline)
    end
  end
end
