defmodule Polianka.Commands.Retry do
  @moduledoc """
  Retry policy of the command log (step 06): which errors are transient, how long to wait, when a command is dead or expired.
  Pure functions, no process.
  """
  @transient ~w(noproc not_running closed timeout disconnected busy errored)
  @max_attempts 5
  @base_ms 100
  @cap_ms 5_000
  @message_deadline_ms 24 * 3_600_000
  @control_deadline_ms 60_000
  @message_ops ~w(rpc send message prompt follow_up steer)

  @doc "Is `err` worth another attempt? Atoms, strings and `{reason, _}` tuples are matched by name."
  def transient?(err) when is_atom(err), do: Atom.to_string(err) in @transient
  def transient?(err) when is_binary(err), do: Enum.any?(@transient, &String.contains?(err, &1))
  # a wrapped error (`{:error, {:down, :noproc}}` from a link call that found no process) is judged by what it wraps
  def transient?({wrap, inner}) when wrap in [:error, :down, :exit], do: transient?(wrap) or transient?(inner)
  def transient?({reason, _}), do: transient?(reason)
  def transient?(_), do: false

  @doc "Wait before attempt `n` (1-based count of failures so far): 0.1 s doubling to 5 s."
  def backoff_ms(n) when n >= 1, do: min(@cap_ms, @base_ms * Integer.pow(2, min(n - 1, 10)))

  def max_attempts, do: @max_attempts

  @doc "Deadline in ms from creation: messages 24 h, control commands 60 s."
  def deadline_ms(op), do: if(to_string(op) in @message_ops, do: @message_deadline_ms, else: @control_deadline_ms)

  @doc "What to do after a failed attempt: `:retry` (with wait), `:dead` or `:expired`."
  def decide(err, attempts, age_ms, op, deadline \\ nil) do
    cond do
      age_ms >= (deadline || deadline_ms(op)) -> :expired
      not transient?(err) -> :dead
      attempts >= @max_attempts -> :dead
      true -> {:retry, backoff_ms(attempts)}
    end
  end

  @doc "Queue order: steer overtakes follow_up (stable otherwise)."
  def order(cmds), do: Enum.sort_by(cmds, &rank/1)
  @doc "Like `order/1` for items that carry the command under `fun`."
  def order_by(items, fun), do: Enum.sort_by(items, &rank(fun.(&1)))
  defp rank(%{"rpc" => %{"type" => "steer"}}), do: 0
  defp rank(%{"args" => %{"rpc" => %{"type" => "steer"}}}), do: 0
  defp rank(_), do: 1
end
