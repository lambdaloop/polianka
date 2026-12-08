defmodule JcodeSupervisor.Records.TaskReconciler do
  @moduledoc """
  Runs `task` requests from the records (lane F). For each request the supervisor owns:

    * `new`: the row is checked (`JcodeSupervisor.Records.check_row/2`); an invalid one is `failed` with the
      reason, one whose parent was ending is `cancelled`. A valid one starts through `JcodeSupervisor.Tasks.start/2`
      (idempotent by id and body, so a replay or an older jcode peer sending the same start over the socket does not run it twice) and
      moves to `running`, or `failed` with the start error. A supervisor that is stopping its tasks leaves it `new`
      for the next pull (`:pending`). When the `running` write fails the task is killed at once (`:write_failed`):
      a task runs only while its record says so, and the next pull, finding it ended, fails the request.
    * `cancelled` (by its sender) while the task runs: the task is killed; it ends through the usual `task_done`.
    * anything else: nothing to do.

  A crash while reconciling one row fails that row with the reason (it is not retried, a quarantine) and the pull
  goes on with the next row.
  """

  require Logger

  alias JcodeSupervisor.{Records, Tasks}
  alias Polianka.Records.Record

  @body_keys ~w(session_id command timeout_ms notify wake files progress)

  @doc "Reconciles one `task` request row against the live `Tasks` server."
  def reconcile(rec, tasks, %Record{kind: "task", half: "request"} = r) do
    if r.owner == Records.me(), do: run(rec, tasks, r), else: :skip
  catch
    kind, why ->
      reason = "crashed: #{Exception.format_banner(kind, why)}" |> String.slice(0, 500)
      Logger.warning("jcode-supervisor: task #{r.id} reconcile #{reason}")
      Records.task_failed(rec, r.id, reason)
      :crashed
  end

  def reconcile(_rec, _tasks, _row), do: :skip

  defp run(rec, tasks, %Record{state: "new"} = r) do
    case Records.check_row(rec, r) do
      :ok -> start(rec, tasks, r)
      {:cancelled, reason} -> settled(Records.task_cancelled(rec, r.id, reason), :cancelled)
      {:error, why} -> settled(Records.task_failed(rec, r.id, "invalid: #{inspect(why)}"), :invalid)
    end
  end

  defp run(_rec, tasks, %Record{state: "cancelled"} = r) do
    case Tasks.list(tasks, %{"state" => "running"}) |> Enum.find(&(&1["task_id"] == r.id)) do
      nil -> :unchanged
      _ -> if Tasks.cancel(tasks, r.id, "term", :records) == :pending, do: :killing, else: :unchanged
    end
  end

  defp run(_rec, _tasks, _r), do: :unchanged

  defp start(rec, tasks, r) do
    case Tasks.list(tasks, %{}) |> Enum.find(&(&1["task_id"] == r.id)) do
      %{"state" => s} when s != "running" ->
        settled(Records.task_failed(rec, r.id, "ended (#{s}) before it was recorded running"), :failed)

      _ ->
        start_new(rec, tasks, r)
    end
  end

  defp start_new(rec, tasks, r) do
    body = r.data |> Map.take(@body_keys) |> Map.put("task_id", r.id)

    case Tasks.start(tasks, body) do
      {:ok, reply} ->
        case Records.task_started(rec, r.id, reply) do
          {:ok, _} ->
            :started

          _ ->
            Logger.warning("jcode-supervisor: task #{r.id} started but not recorded running, killing it")
            Tasks.cancel(tasks, r.id, "kill", :records)
            :write_failed
        end

      {:error, :shutting_down, _} ->
        :pending

      {:error, code, message} ->
        settled(Records.task_failed(rec, r.id, "#{code}: #{message}"), :failed)
    end
  end

  defp settled({:ok, _}, tag), do: tag
  defp settled(_, _tag), do: :write_failed
end
