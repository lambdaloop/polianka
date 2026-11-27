defmodule Polianka.Backoff do
  @moduledoc """
  The retry schedule of a write that keeps failing (a full disk, a locked database): the delay doubles from `base`
  up to `cap` instead of hammering the same failure at a fixed rate forever. Pure, so the schedule is a table in a test.
  """

  @doc "Delay in ms before retry number `attempt` (1 = the first retry): `base`, `2 * base`, `4 * base` ... at most `cap`."
  @spec delay(pos_integer(), pos_integer(), pos_integer()) :: pos_integer()
  def delay(attempt, base, cap) when attempt >= 1 and base >= 1 and cap >= base do
    # the exponent is bounded: a long outage must not build a huge power
    min(base * Integer.pow(2, min(attempt - 1, 30)), cap)
  end

  @doc """
  `{delay, escalated?}` for retry number `attempt`. `escalated?` is true for the first failure and each time the delay
  grows, so a caller logs once per step instead of once per retry (and not again once the delay sits at `cap`).
  """
  @spec step(pos_integer(), pos_integer(), pos_integer()) :: {pos_integer(), boolean()}
  def step(1, base, cap), do: {delay(1, base, cap), true}

  def step(attempt, base, cap),
    do: {delay(attempt, base, cap), delay(attempt, base, cap) != delay(attempt - 1, base, cap)}
end
