defmodule Polianka.Broker.JobsCap do
  @moduledoc """
  Per-topic caps on cluster jobs submitted through the broker: `:broker_jobs_max_running` pending or
  running at once and `:broker_jobs_max_total` in all (0 = no cap). Checked when a `bsub` request is
  made, in the check task: it asks the cluster (`bjobs`, injectable runner) which of the topic's
  recorded jobs are still open and marks the finished ones, so a refusal names real numbers.
  The check is not atomic: two requests made at the same moment may both pass.
  """
  alias Polianka.Broker
  alias Polianka.Broker.JobKill
  alias Polianka.Config

  @doc ":ok or `{:error, message}` for request `r` of a topic. `opts`: `:broker`, `:runner`, `:max_running`, `:max_total` (override the config)."
  def check(r, opts \\ [])

  def check(%{"class" => "jobs", "argv" => argv} = r, opts) do
    if JobKill.submit?(argv), do: within(r, opts), else: :ok
  end

  def check(_r, _opts), do: :ok

  defp within(r, opts) do
    server = opts[:broker] || Broker
    max_running = opts[:max_running] || Config.get(:broker_jobs_max_running)
    max_total = opts[:max_total] || Config.get(:broker_jobs_max_total)
    rows = Broker.jobs(server, {:topic, r["topic"]})
    total = rows |> Enum.map(&length(&1["job_ids"])) |> Enum.sum()

    cond do
      max_total > 0 and total >= max_total ->
        {:error, "refused: this topic already submitted #{total} jobs (limit #{max_total}, :broker_jobs_max_total)"}

      max_running > 0 and running(rows, server, opts) >= max_running ->
        {:error,
         "refused: this topic already has #{max_running} jobs pending or running (limit :broker_jobs_max_running)"}

      true ->
        :ok
    end
  end

  defp running(rows, server, opts) do
    runner = opts[:runner] || (&JobKill.run/1)
    open = Enum.reject(rows, & &1["jobs_ended"])

    Enum.reduce(open, 0, fn %{"id" => id, "argv" => argv, "job_ids" => ids}, n ->
      {out, code} = runner.(JobKill.status_argv(argv, ids))

      states =
        for line <- String.split(out, "\n", trim: true), [_, st] <- [Regex.run(~r/^\s*\d+\s+(\S+)/, line)], do: st

      cond do
        states != [] -> n + count_open(states, id, server)
        # jobs the cluster no longer lists are over
        code == 0 or out =~ "not found" -> ended(id, server, n)
        # the cluster did not answer: count them as open (the cap errs on the safe side)
        true -> n + length(ids)
      end
    end)
  end

  defp count_open(states, id, server) do
    open = Enum.count(states, &(&1 in ["PEND", "RUN", "PSUSP", "USUSP", "SSUSP", "WAIT"]))
    if open == 0, do: Broker.jobs_ended(server, id)
    open
  end

  defp ended(id, server, n) do
    Broker.jobs_ended(server, id)
    n
  end
end
