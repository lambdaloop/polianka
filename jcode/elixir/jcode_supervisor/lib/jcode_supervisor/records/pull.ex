defmodule JcodeSupervisor.Records.Pull do
  @moduledoc """
  Pulls changed rows from the records store and hands them to the reconcilers (`new` mode, lane F). The pull
  runs on a `records.hint` frame from jcode Rust and every 5 s.

  The cursor is opaque (`nil` or `{seq, sweep_at_ms}`). A sweep (cursor `nil`, and every 60 s) scans every
  unfinished row (open task requests, `active` and `ending` wanted schedules); other pulls read `since(seq)`.
  A row the reconciler could not settle (`:pending`, `:write_failed`) holds the cursor just before it, so the
  next pull reads it again; the sweep is the backstop for anything else a pull missed.
  """

  alias JcodeSupervisor.Records
  alias JcodeSupervisor.Records.{ScheduleReconciler, TaskReconciler}

  @every_ms 5_000
  @sweep_ms 60_000
  @batch 500
  @unsettled [:pending, :write_failed]

  def every_ms, do: @every_ms
  def sweep_ms, do: @sweep_ms

  @doc "Runs one pull; returns `{next_cursor, results}` (`results` are `{kind, id, tag}`)."
  def run(rec, cursor, servers, now \\ System.monotonic_time(:millisecond)) do
    if Records.any_new?(rec) do
      {rows, seq, sweep_at} = rows(rec, cursor, now)
      results = for r <- rows, (t = reconcile(rec, servers, r)) != :skip, do: {r, t}
      held = for {r, t} <- results, t in @unsettled, do: r.seq - 1
      {{Enum.min([seq | held]), sweep_at}, for({r, t} <- results, do: {r.kind, r.id, t})}
    else
      {cursor, []}
    end
  end

  defp rows(rec, {seq, sweep_at}, now) when is_integer(seq) and now < sweep_at do
    {rows, next} = drain(rec, seq, [])
    {rows, next, sweep_at}
  end

  defp rows(rec, _cursor, now) do
    # Taken before the scan: a row written during the scan is read again by the next pull.
    seq = Records.last_seq(rec)

    rows =
      Records.list(rec, kind: "task", half: "request", states: ~w(new accepted running)) ++
        Records.list(rec, kind: "schedule", half: "wanted", states: ~w(active ending))

    {Enum.sort_by(rows, & &1.seq), seq, now + @sweep_ms}
  end

  defp drain(rec, cursor, acc) do
    case Records.since(rec, cursor, [kinds: ~w(task schedule)], @batch) do
      {[], _} -> {Enum.concat(Enum.reverse(acc)), cursor}
      {rows, next} -> drain(rec, next, [rows | acc])
    end
  end

  defp reconcile(rec, %{tasks: tasks}, %{kind: "task", half: "request"} = r) do
    if Records.new?(rec, "task"), do: TaskReconciler.reconcile(rec, tasks, r), else: :skip
  end

  defp reconcile(rec, %{schedules: schedules}, %{kind: "schedule", half: "wanted"} = w) do
    if Records.new?(rec, "schedule"), do: ScheduleReconciler.reconcile(rec, schedules, w), else: :skip
  end

  defp reconcile(_rec, _servers, _row), do: :skip
end
