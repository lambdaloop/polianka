defmodule Polianka.EventStore.Ticks do
  @moduledoc """
  The timer and task-result messages of `Polianka.EventStore` (heartbeat, segment export, disk check, backup,
  read-pool exit): pure functions over the writer's state map that return GenServer callback results.
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Backup, Bounded, Commit, Disk, Segments, Sql}

  @doc "`:flush` message: commit the queue and time it."
  def flush(st) do
    t0 = System.monotonic_time(:microsecond)
    r = Commit.flushed(Commit.flush(%{st | flush: false}))
    Bounded.timed({:flush, st.qn}, t0)
    r
  end

  @doc "`:heartbeat` message: flush, renew our lease row, fence when it is gone, probe a full disk."
  def heartbeat(st) do
    Process.send_after(self(), :heartbeat, st.heartbeat_ms)
    st = Commit.flush(st)

    if st.fenced do
      Commit.flushed(st)
    else
      case Sql.run(st.db, st.stmts.hb, [EventStore.now_ms(), st.boot, st.host, System.pid()]) do
        :ok -> lease_renewed(st)
        {:error, why} -> heartbeat_failed(st, why)
      end
    end
  end

  defp lease_renewed(st) do
    if Sqlite3.changes(st.db) == {:ok, 1}, do: {:noreply, probe(st)}, else: Commit.flushed(Commit.fence(st))
  end

  defp heartbeat_failed(st, why) do
    kind = Commit.classify(why)
    if kind && st.mode != :full, do: {:noreply, Commit.go_full(st, kind, why)}, else: {:noreply, st}
  end

  @doc "`:segment` message: export segments, rescheduling the tick."
  def segment(st) do
    Process.send_after(self(), :segment, st.seg.ms)
    segment_retry(st)
  end

  @doc "`:segment_retry` message."
  def segment_retry(st), do: {:noreply, if(st.seg.task, do: st, else: Segments.start(st))}

  @doc "`:disk` message: check free space, rescheduling the tick."
  def disk(st) do
    Process.send_after(self(), :disk, st.disk.ms)
    {:noreply, if(st.disk.task, do: st, else: Disk.start(st, nil))}
  end

  @doc "`:backup_tick` message: start the nightly backup in its UTC hour slot."
  def backup_tick(st) do
    Process.send_after(self(), :backup_tick, 60_000)
    today = Date.utc_today()

    hour = DateTime.utc_now().hour
    slot = {today, hour}

    if st.backup == nil and st.backups.day != slot and hour in EventStore.backup_hours(st),
      do: {:noreply, Backup.start(%{st | backups: %{st.backups | day: slot, retry: 0}}, nil)},
      else: {:noreply, st}
  end

  @doc "`:backup_retry` message."
  def backup_retry(st), do: {:noreply, if(st.backup, do: st, else: Backup.start(st, nil))}

  @doc "A task replied `{ref, msg}` (segment export, disk check or backup verification)."
  def task_result(st, ref, msg) do
    Process.demonitor(ref, [:flush])
    task_done(st, ref, msg)
  end

  @doc "A task process went down (`:DOWN`)."
  def task_down(st, ref, why), do: task_done(st, ref, {:error, why})

  defp task_done(st, ref, msg) do
    cond do
      st.seg.task && st.seg.task.ref == ref -> {:noreply, Segments.done(st, msg)}
      st.disk.task && st.disk.task.ref == ref -> {:noreply, Disk.done(st, msg)}
      st.backup && st.backup[:task] && st.backup.task.ref == ref -> {:noreply, Backup.verified(st, msg)}
      true -> {:noreply, st}
    end
  end

  @doc "The read pool exited: start a new one."
  def pool_exit(st, why) do
    Logger.error("event store read pool exited: #{inspect(why)}; restarting")
    EventStore.put_term(st, :pool, nil)
    {:noreply, EventStore.start_pool(%{st | pool: nil})}
  end

  # In :full mode, try a rolled-back 64 KiB write; clear the mode when it fits and
  # the disk is not below 1 %.
  defp probe(%{mode: :full} = st) do
    if space_probe_fits?(st) and st.disk.mode != :low do
      Logger.warning("event store: writes resumed after FULL/IOERR")
      EventStore.put_term(st, :banner, EventStore.disk_banner(st.disk.mode, st.disk.free_pct))
      %{st | mode: :ok}
    else
      st
    end
  end

  defp probe(st), do: st

  defp space_probe_fits?(st) do
    case Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
      :ok ->
        r = Sqlite3.execute(st.db, "INSERT OR REPLACE INTO meta (k, v) VALUES ('space_probe', zeroblob(65536))")
        Sqlite3.execute(st.db, "ROLLBACK")
        r == :ok

      _ ->
        false
    end
  end
end
