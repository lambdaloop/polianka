defmodule JcodeSupervisor.Records.ScheduleReconciler do
  @moduledoc """
  Arms `schedule` timers from the records (`new` mode, lane F). For each wanted row the supervisor owns and has
  not seen at its version:

    * `active`: the row is checked (`JcodeSupervisor.Records.check_row/2`); an invalid one is seen `error` with
      the reason. A valid one is armed through `JcodeSupervisor.Schedules.create/2` (idempotent by id and spec) and
      seen `armed`, or `error` with the create error. The fire writes seen `fired` and the wake in one
      transaction (`JcodeSupervisor.Records.schedule_fired/2`).
    * `ending`: the timer is cancelled and the row seen `gone` (the decider may then forget it).

  A crash while reconciling one row is seen `error` with the reason (not retried until the wanted row changes,
  a quarantine) and the pull goes on.
  """

  require Logger

  alias JcodeSupervisor.{Records, Schedules}
  alias Polianka.Records.Record

  @doc "Reconciles one `schedule` wanted row against the live `Schedules` server."
  def reconcile(rec, schedules, %Record{kind: "schedule", half: "wanted"} = w) do
    cond do
      w.owner != Records.me() -> :skip
      seen?(rec, w) -> :unchanged
      true -> run(rec, schedules, w)
    end
  catch
    kind, why ->
      reason = "crashed: #{Exception.format_banner(kind, why)}" |> String.slice(0, 500)
      Logger.warning("jcode-supervisor: schedule #{w.id} reconcile #{reason}")
      Records.see(rec, w, "error", reason)
      :crashed
  end

  def reconcile(_rec, _schedules, _row), do: :skip

  defp seen?(rec, w) do
    case Records.get(rec, "schedule", w.id, "seen") do
      %Record{seen_version: v} -> v >= w.version
      nil -> false
    end
  end

  defp run(rec, schedules, %Record{state: "active"} = w) do
    with :ok <- Records.check_row(rec, w),
         {:ok, reply} <- Schedules.create(schedules, w.data) do
      # jcode Rust reads `next_fire_at` back as its `schedule.create` answer.
      settled(Records.see(rec, w, "armed", "timer armed", Map.take(reply, ["next_fire_at"])), :armed)
    else
      {:error, code, message} -> settled(Records.see(rec, w, "error", "#{code}: #{message}"), :error)
      {:error, why} -> settled(Records.see(rec, w, "error", "invalid: #{inspect(why)}"), :invalid)
    end
  end

  defp run(rec, schedules, %Record{state: "ending"} = w) do
    :ok = Schedules.cancel(schedules, w.id)
    settled(Records.see(rec, w, "gone", w.reason || "ending"), :gone)
  end

  defp settled({:ok, _}, tag), do: tag
  defp settled(_, _tag), do: :write_failed
end
