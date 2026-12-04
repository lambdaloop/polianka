defmodule Polianka.Edge.Runtime.TmpCleanup do
  @moduledoc """
  Deletes a finished session's private sandbox tmp (`<run>/tmp`, mounted at /tmp inside the
  sandbox) once nothing uses it any more.

  The private tmp belongs to the daemon run dir, and sessions can share one (workers of an
  adopted topic use the manager's daemon), so a run's tmp goes only when every session on it
  is completed or killed: on `complete_session`/`kill` after the daemon is reaped, and at boot
  for runs that were already finished. dev/sessions/<name> and worktrees are never touched.

  Safety: the realpath of the tmp dir must be exactly `<realpath of run>/tmp`, a real
  directory (not a symlink), and the run dir must not be `/`, the home dir or a top-level dir.
  Pure helpers plus `clean/1`; callers run it in a task, never in the runtime process.
  """
  require Logger

  @done ~w(completed killed)

  @doc "Run dir of a session row (`default` when the row has none)."
  def run_of(s, default), do: s["run"] || default

  @doc "Run dirs whose sessions are all completed or killed (given the session rows)."
  def idle_runs(sessions, default) do
    sessions
    |> Enum.group_by(&run_of(&1, default))
    |> Enum.filter(fn {run, ss} -> is_binary(run) and Enum.all?(ss, &(&1["status"] in @done)) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc "True when no session other than the finished ones still uses `run`."
  def run_idle?(sessions, run, default),
    do: Enum.all?(sessions, fn s -> run_of(s, default) != run or s["status"] in @done end)

  @doc """
  The task body of a session's tmp cleanup: the idle check is made again here, because the one that
  started the task is stale by now (a manager may have been spawned on the same run meanwhile), and once
  more after the daemon is reaped, so a late spawn keeps its tmp. `rows` is a fun returning the session rows.
  """
  def reap_and_clean(run, cause, default, rows, reap) do
    if run_idle?(rows.(), run, default) do
      reap.(run)
      if run_idle?(rows.(), run, default), do: clean_all([run], cause), else: :busy
    else
      :busy
    end
  end

  @doc "Delete `<run>/tmp` after the realpath checks: `{:ok, path}`, `:absent` or `{:skip, why}`."
  def clean(run) when is_binary(run) do
    with {:ok, run_real} <- realpath(run),
         :ok <- sane_run(run_real),
         tmp = Path.join(run, "tmp"),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(tmp),
         {:ok, tmp_real} <- realpath(tmp),
         true <- tmp_real == Path.join(run_real, "tmp") || {:skip, :outside_run} do
      case rm_rf(tmp_real) do
        {:ok, _} -> {:ok, tmp_real}
        {:error, why, f} -> {:skip, {:rm_failed, why, f}}
      end
    else
      {:error, :enoent} -> :absent
      {:ok, %File.Stat{type: t}} -> {:skip, {:not_a_dir, t}}
      {:skip, _} = s -> s
      e -> {:skip, e}
    end
  end

  def clean(_), do: {:skip, :no_run}

  # a read-only dir inside (a killed test's chmod 0555, a tool's cache) makes rm_rf fail with
  # :eexist; the tree is ours, so give its dirs back owner write and try once more
  defp rm_rf(tmp) do
    with {:error, _, _} <- File.rm_rf(tmp) do
      writable_dirs(tmp)
      File.rm_rf(tmp)
    end
  end

  defp writable_dirs(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        _ = File.chmod(dir, Bitwise.bor(Bitwise.band(mode, 0o7777), 0o700))
        for f <- File.ls!(dir), do: writable_dirs(Path.join(dir, f))

      _ ->
        :ok
    end
  rescue
    File.Error -> :ok
  end

  defp sane_run(run_real) do
    home = System.user_home() && Path.expand(System.user_home())

    cond do
      length(Path.split(run_real)) < 3 -> {:skip, :run_too_shallow}
      run_real == home -> {:skip, :run_is_home}
      true -> :ok
    end
  end

  defp realpath(p) do
    case System.cmd("realpath", ["-e", "--", p], stderr_to_stdout: true, env: []) do
      {out, 0} -> {:ok, String.trim(out)}
      _ -> if File.exists?(p), do: {:skip, :realpath_failed}, else: {:error, :enoent}
    end
  rescue
    _ -> {:skip, :realpath_failed}
  end

  @doc "Clean each run, logging what happened; returns the deleted paths."
  def clean_all(runs, why) do
    for run <- runs, reduce: [] do
      acc ->
        case clean(run) do
          {:ok, p} ->
            Logger.info("session tmp deleted (#{why}): #{p}")
            [p | acc]

          :absent ->
            acc

          {:skip, r} ->
            Logger.warning("session tmp kept (#{why}) #{run}: #{inspect(r)}")
            acc
        end
    end
  end
end
