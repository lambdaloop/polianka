defmodule Polianka.Broker.JobKill do
  @moduledoc """
  Cluster jobs a session submitted through the broker (class `jobs`, `bsub` under the `lsf` scheduler,
  `Polianka.Scheduler`): their ids are read from
  the output (`Job <123> is submitted ...`) and kept on the request record, so they can be listed per
  session and counted against the per-topic caps (`Polianka.Broker.JobsCap`). A session's close does not
  kill them: they run on the cluster past it. Only `session_closed/2` (an explicit kill) runs `bkill`.

  A runner is `fn argv -> {output, exit_code} end` (default: run the program, 20 s limit); tests pass
  a fake. A job submitted over `ssh <host> bsub ...` is killed with `ssh <host> bkill ...`.
  """
  alias Polianka.Broker

  alias Polianka.Scheduler

  @doc "Job ids in a submit's output (`bsub`: `Job <123> is submitted`); none without a scheduler."
  def job_ids(output), do: Scheduler.job_ids(output)

  @doc "The host a jobs command runs on (`ssh <host> ...`), nil for a local command."
  def host(["ssh" | rest]), do: Enum.find(rest, &(not String.starts_with?(&1, "-")))
  def host(_), do: nil

  @doc "Does this argv submit a job (the scheduler's submit program, locally or after `ssh <host>`)?"
  def submit?(argv), do: Scheduler.submit?(argv)

  @doc "The command killing `ids` for a request submitted with `argv` (nil without a scheduler)."
  def kill_argv(argv, ids), do: remote(host(argv), Scheduler.kill_cmd(ids))

  @doc "The command listing the state of `ids`, one `id state` line each (nil without a scheduler)."
  def status_argv(argv, ids), do: remote(host(argv), Scheduler.status_cmd(ids))

  @doc "Run `cmd` with `runner`; a nil command (no scheduler) does not run and fails."
  def run_with(_runner, nil), do: {Scheduler.none_message(), 1}
  def run_with(runner, cmd), do: runner.(cmd)

  defp remote(_host, nil), do: nil
  defp remote(nil, cmd), do: cmd
  defp remote(host, cmd), do: ["ssh", host | cmd]

  @doc """
  Explicit kill of the open jobs of `session`. A session close does not call this. Returns the killed ids.
  `opts`: `:broker` (server) and `:runner`. A failing `bkill` leaves the ids open (a later kill tries again).
  """
  def session_closed(session, opts \\ []) do
    server = opts[:broker] || Broker
    runner = opts[:runner] || (&run/1)

    open = Enum.reject(Broker.jobs(server, {:session, session}), & &1["jobs_ended"])

    for %{"id" => id, "argv" => argv, "job_ids" => ids} <- open, reduce: [] do
      acc ->
        case run_with(runner, kill_argv(argv, ids)) do
          {_, 0} ->
            Broker.jobs_ended(server, id)
            acc ++ ids

          _ ->
            acc
        end
    end
  catch
    :exit, _ -> []
  end

  @doc "Run a command, `{output, code}`; a command that cannot start or hangs is `{reason, 1}`."
  def run([prog | args]) do
    task = Task.async(fn -> start(prog, args) end)

    case Task.yield(task, 20_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, res} -> res
      _ -> {"timed out", 1}
    end
  end

  defp start(prog, args) do
    System.cmd(prog, args, env: [], stderr_to_stdout: true)
  rescue
    e in ErlangError -> {Exception.message(e), 1}
  end
end
