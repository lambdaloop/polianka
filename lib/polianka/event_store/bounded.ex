defmodule Polianka.EventStore.Bounded do
  @moduledoc """
  Bounded reads and request telemetry of `Polianka.EventStore`. A read may use at most what is left of its
  caller's deadline (capped at 15 s): past that, `sqlite3_interrupt` stops it, so one slow query can't hold
  every writer and reader behind it.
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql

  @read_budget_ms 15_000

  @doc "Telemetry `[:polianka, :store, :expired]`: a request whose deadline had passed before it ran."
  def expired(msg) do
    :telemetry.execute([:polianka, :store, :expired], %{count: 1}, %{req: req_kind(msg)})
  end

  # Telemetry `[:polianka, :store, :request]`: `%{us: duration}` of one writer request
  # (reads, enqueues, flushes) with `%{req: kind, sql: first 80 chars or nil}`.
  @doc false
  def timed(msg, t0) do
    us = System.monotonic_time(:microsecond) - t0

    sql =
      case msg do
        {:q, sql, _} -> String.slice(sql, 0, 80)
        _ -> nil
      end

    :telemetry.execute([:polianka, :store, :request], %{us: us}, %{req: req_kind(msg), sql: sql})
  end

  defp req_kind(msg) when is_tuple(msg), do: elem(msg, 0)
  defp req_kind(msg), do: msg

  # Reads (pool workers, or the writer when no pool): the budget is what is left of the caller's deadline.
  @doc false
  def bounded_read(db, sql, params), do: bounded_read(db, sql, params, Process.get(:pe_deadline))

  @doc false
  # `dl`: caller's monotonic deadline in ms (nil: none); `cap`: max budget in ms.
  def bounded_read(db, sql, params, dl, cap \\ @read_budget_ms) do
    budget =
      case dl do
        nil -> cap
        dl -> dl - System.monotonic_time(:millisecond)
      end
      |> min(cap)
      |> max(1)

    me = self()
    ref = make_ref()
    killer = spawn(fn -> interrupt_after(db, me, ref, budget) end)

    try do
      Sql.all(db, sql, params) |> interrupted(sql, budget)
    after
      stop_killer(killer, ref)
    end
  end

  # The killer is stopped with an acknowledgement: when this read returns the killer has either never fired or has
  # already fired (while this read's statement was still the one running). Without the wait, a killer that woke at the
  # same instant could call interrupt after the worker had begun its next request and cancel that one instead.
  defp stop_killer(killer, ref) do
    mon = Process.monitor(killer)
    send(killer, {ref, :done})

    receive do
      {^ref, :ack} -> :ok
      {:DOWN, ^mon, _, _, _} -> :ok
    after
      5_000 -> :ok
    end

    Process.demonitor(mon, [:flush])
  end

  defp interrupt_after(db, me, ref, budget) do
    mon = Process.monitor(me)

    receive do
      {^ref, :done} ->
        send(me, {ref, :ack})

      {:DOWN, ^mon, _, _, _} ->
        :ok
    after
      budget ->
        Sqlite3.interrupt(db)

        receive do
          {^ref, :done} -> send(me, {ref, :ack})
          {:DOWN, ^mon, _, _, _} -> :ok
        end
    end
  end

  defp interrupted({:error, e} = err, sql, budget) do
    if is_binary(e) and String.contains?(e, "interrupt") do
      :telemetry.execute([:polianka, :store, :read_interrupted], %{budget_ms: budget}, %{sql: String.slice(sql, 0, 120)})

      Logger.warning("store read interrupted after #{budget} ms: #{String.slice(sql, 0, 120)}")
      {:error, :timeout}
    else
      err
    end
  end

  defp interrupted(ok, _sql, _budget), do: ok
end
