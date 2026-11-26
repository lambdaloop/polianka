defmodule Polianka.Metrics do
  @moduledoc """
  Spike/test metrics: gate latencies and session events in a public ETS table.
  Off unless `config :polianka, spike_metrics: true` (dev/test); capped at
  #{200_000} rows so a long-running node never grows it without bound (S7).
  Production telemetry goes through :telemetry (phase 4), not this table.
  """
  @cap 200_000
  def init do
    :persistent_term.put({__MODULE__, :on}, Polianka.Config.get(:spike_metrics))
    :ets.new(:pe_metrics, [:named_table, :public, :duplicate_bag, write_concurrency: true])
  end

  def enable(on \\ true), do: :persistent_term.put({__MODULE__, :on}, on)

  defp put(row) do
    if :persistent_term.get({__MODULE__, :on}, false) and :ets.info(:pe_metrics, :size) < @cap,
      do: :ets.insert(:pe_metrics, row),
      else: :ok
  end

  # :telemetry events are always emitted (cheap; no handler = no cost beyond an ETS lookup);
  # Polianka.Telemetry turns them into LiveDashboard metrics. The ETS rows stay spike/test-only.
  def gate(sid, kind, us) do
    :telemetry.execute([:polianka, :guard, :gate], %{us: us}, %{kind: kind})
    put({{:gate, sid}, kind, us, System.os_time(:millisecond)})
  end

  def event(sid, what, data) do
    :telemetry.execute([:polianka, :session, :event], %{count: 1}, %{what: what})
    put({{:event, sid}, what, data, System.os_time(:millisecond)})
  end

  def stream(sid, %{"ev" => ev} = e) when ev in ["text_delta"],
    do: put({{:text, sid}, e["text"], 0, System.os_time(:millisecond)})

  def stream(sid, %{"ev" => ev} = e),
    do: put({{:ev, sid}, ev, Map.delete(e, "session_id"), System.os_time(:millisecond)})

  def stream(_, _), do: :ok
  def all(key), do: :ets.lookup(:pe_metrics, key)
  def gate_us(sid), do: for({_, _, us, _} <- all({:gate, sid}), do: us)
  def text(sid), do: all({:text, sid}) |> Enum.map_join(fn {_, t, _, _} -> t end)
  def evs(sid), do: for({_, ev, d, ts} <- all({:ev, sid}), do: {ev, d, ts})
  def reset, do: :ets.delete_all_objects(:pe_metrics)

  def pct(list, p) do
    s = Enum.sort(list)

    case s do
      [] -> nil
      _ -> Enum.at(s, min(length(s) - 1, trunc(Float.ceil(p / 100 * length(s))) - 1))
    end
  end
end
