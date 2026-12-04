defmodule Polianka.Broker.JobKill do
  @moduledoc """
  Cluster jobs a session submitted through the broker (class `jobs`, `bsub`): their ids are read from
  the output (`Job <123> is submitted ...`) and kept on the request record, so they can be listed per
  session and counted against the per-topic caps (`Polianka.Broker.JobsCap`). A session's close does not
  kill them: they run on the cluster past it. Only `session_closed/2` (an explicit kill) runs `bkill`.

  A runner is `fn argv -> {output, exit_code} end` (default: run the program, 20 s limit); tests pass
  a fake. A job submitted over `ssh <host> bsub ...` is killed with `ssh <host> bkill ...`.
  """
  alias Polianka.Broker

  @doc "Job ids in a `bsub` output."
  def job_ids(output) when is_binary(output),
    do: ~r/Job <(\d+)> is submitted/ |> Regex.scan(output) |> Enum.map(&List.last/1)

  def job_ids(_), do: []

  @doc "The host a jobs command runs on (`ssh <host> ...`), nil for a local command."
  def host(["ssh" | rest]), do: Enum.find(rest, &(not String.starts_with?(&1, "-")))
  def host(_), do: nil

  @doc "Does this argv submit a job (a program `bsub`, locally or after `ssh <host>`)?"
  def submit?(argv), do: Enum.any?(List.wrap(argv), &(Path.basename(to_string(&1)) == "bsub"))

  @doc "The command killing `ids` for a request submitted with `argv`."
  def kill_argv(argv, ids), do: remote(host(argv), ["bkill" | ids])

  @doc "The command listing the state of `ids` (one `id state` line each)."
  def status_argv(argv, ids), do: remote(host(argv), ["bjobs", "-noheader", "-o", "jobid stat"] ++ ids)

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
        case runner.(kill_argv(argv, ids)) do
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
