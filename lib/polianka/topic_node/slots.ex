defmodule Polianka.TopicNode.Slots do
  @moduledoc """
  Cross-node limits for several topic nodes on one machine (C3).

  A counting semaphore is N lock files under `$XDG_RUNTIME_DIR/polianka/<kind>/`:
  taking a slot means holding a `Polianka.TopicNode.Flock` on any free one.
  Everything here is a no-op unless the flag `topic_node_locks` is on for this
  node's topic, so hubs and edges behave exactly as before.
  """

  alias Polianka.Flags
  alias Polianka.TopicNode.{Boot, Flock}

  @poll_ms 100
  @repo_wait_ms 60_000

  @doc "True inside a topic node whose topic has the `topic_node_locks` flag on."
  @spec enabled?() :: boolean()
  def enabled? do
    case Boot.config()[:id] do
      id when is_binary(id) -> Flags.on?(id, :topic_node_locks)
      _ -> false
    end
  end

  @doc "Directory of the lock files for `kind`."
  @spec dir(atom() | String.t()) :: Path.t()
  def dir(kind) do
    base =
      System.get_env("POLIANKA_SLOT_DIR") ||
        Path.join(System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(), "polianka")

    Path.join(base, to_string(kind))
  end

  @doc """
  Take any free slot of `limit` for `kind`, polling until `wait_ms` runs out.
  Returns `{:ok, lock}` or `{:error, :busy}`. The caller owns the lock.
  """
  @spec take(atom() | String.t(), pos_integer(), non_neg_integer()) :: {:ok, Flock.ref()} | {:error, :busy}
  def take(kind, limit, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    take_until(dir(kind), max(limit, 1), deadline)
  end

  defp take_until(dir, limit, deadline) do
    case first_free(dir, limit) do
      {:ok, lock} ->
        {:ok, lock}

      :busy ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :busy}
        else
          receive do
          after
            @poll_ms -> take_until(dir, limit, deadline)
          end
        end
    end
  end

  defp first_free(dir, limit) do
    Enum.find_value(0..(limit - 1), :busy, fn i ->
      case Flock.take(Path.join(dir, "slot-#{i}")) do
        {:ok, lock} -> {:ok, lock}
        {:error, _} -> nil
      end
    end)
  end

  @doc """
  Run `fun` while holding a cross-node slot. Disabled: runs `fun` at once.
  No slot within `wait_ms`: `fun` does not run and `{:error, :gate_busy}` returns.
  """
  @spec with_slot(atom(), pos_integer(), non_neg_integer(), (-> any())) :: any()
  def with_slot(kind, limit, wait_ms, fun) when is_function(fun, 0) do
    if enabled?() do
      case take(kind, limit, wait_ms) do
        {:ok, lock} ->
          try do
            fun.()
          after
            Flock.release(lock)
          end

        {:error, :busy} ->
          {:error, :gate_busy}
      end
    else
      fun.()
    end
  end

  @doc "Run `fun` under the repo's `polianka-wt.lock` (in the git common dir) so worktree ref changes never overlap across nodes."
  @spec with_repo_lock(Path.t(), (-> any())) :: any()
  def with_repo_lock(repo, fun) when is_function(fun, 0) do
    with true <- enabled?(),
         {:ok, common} <- common_dir(repo),
         {:ok, lock} <- Flock.take(Path.join(common, "polianka-wt.lock"), wait_ms: @repo_wait_ms) do
      try do
        fun.()
      after
        Flock.release(lock)
      end
    else
      _ -> fun.()
    end
  end

  @doc """
  Hold the lock on `path` for as long as `owner` lives (or until `release_hold/1`).
  The lock sits in its own process so it outlives the caller's short-lived helpers.
  """
  @spec hold(Path.t(), pid()) :: {:ok, {pid(), reference()}} | {:error, :busy}
  def hold(path, owner) when is_pid(owner) do
    me = self()
    ref = make_ref()

    {:ok, holder} =
      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        case Flock.take(path) do
          {:ok, lock} ->
            mon = Process.monitor(owner)
            send(me, {ref, {:ok, self()}})

            receive do
              {:release, ^ref} -> :ok
              {:DOWN, ^mon, :process, _, _} -> :ok
            end

            Flock.release(lock)

          {:error, _} = err ->
            send(me, {ref, err})
        end
      end)

    receive do
      {^ref, {:ok, pid}} -> {:ok, hold_handle(pid, ref)}
      {^ref, _} -> {:error, :busy}
    after
      10_000 ->
        Process.exit(holder, :kill)
        {:error, :busy}
    end
  end

  defp hold_handle(pid, ref), do: {pid, ref}

  @doc "Drop a lock taken with `hold/2`."
  @spec release_hold({pid(), reference()} | nil) :: :ok
  def release_hold(nil), do: :ok

  def release_hold({pid, ref}) do
    mon = Process.monitor(pid)
    send(pid, {:release, ref})

    receive do
      {:DOWN, ^mon, :process, _, _} -> :ok
    after
      5_000 ->
        Process.demonitor(mon, [:flush])
        :ok
    end
  end

  defp common_dir(repo) do
    case System.cmd("git", ["-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir"],
           stderr_to_stdout: true,
           env: []
         ) do
      {out, 0} -> {:ok, String.trim(out)}
      _ -> :error
    end
  end
end
