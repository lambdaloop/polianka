defmodule Polianka.Budget do
  @moduledoc """
  Per-session restart budget (§3.2): more than #{5} starts in #{60} s marks the
  session errored instead of crashing upward. Kept in a public ETS table so
  it survives the session process itself; never escalates to the supervisor.
  """
  @max 5
  @window_ms 60_000
  def max, do: @max
  def window_s, do: div(@window_ms, 1000)

  def init, do: :ets.new(:pe_budget, [:named_table, :public, :set])

  def restart(id) do
    now = System.monotonic_time(:millisecond)
    recent = case :ets.lookup(:pe_budget, id) do
      [{_, ts}] -> Enum.filter(ts, &(now - &1 < @window_ms))
      [] -> []
    end
    ts = [now | recent]
    :ets.insert(:pe_budget, {id, ts})
    if length(ts) > @max + 1, do: :exhausted, else: :ok
  end

  def reset(id), do: :ets.delete(:pe_budget, id)
end
