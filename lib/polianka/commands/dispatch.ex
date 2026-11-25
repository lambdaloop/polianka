defmodule Polianka.Commands.Dispatch do
  @moduledoc """
  Delivers one command with the retry policy (flag `:command_log`, step 06).
  `run/3` calls `sender.()` until it answers, the error is not transient, five attempts failed or the deadline passed.
  A dead or expired command ends as a failed result with the reason; later commands are not blocked
  because each command is its own attempt loop. Returns `{:ok, reply, attempts}` or `{:error, kind, err, attempts}`.
  """
  alias Polianka.Commands.Retry

  def enabled?(topic), do: Polianka.Flags.on?(topic, :command_log)

  @doc "One native send: plain when the flag is off, retried by `run/3` when it is on."
  def attempt(topic, c, frame, send) do
    if enabled?(topic) do
      one = fn _n -> edge_answer(send.(), frame) end
      c |> run(one) |> result()
    else
      send.()
    end
  end

  # a message that timed out stays "queued at the edge" (it holds the command durably): not an error
  defp edge_answer({:error, "timeout"} = e, frame) do
    if Polianka.Edge.Runtime.message_cmd?(frame), do: {:ok, queued_reply()}, else: e
  end

  defp edge_answer(other, _frame), do: other

  defp queued_reply do
    %{"accepted" => true, "queued" => true, "detail" => "queued: the edge has not confirmed yet, it applies the message in order"}
  end

  defp result({:ok, r, _}), do: {:ok, r}
  defp result({:error, :dead, e, n}), do: {:error, "dead after #{n} attempts: #{text(e)}"}
  defp result({:error, :expired, e, _}), do: {:error, "expired: #{text(e)}"}

  defp text(e) when is_binary(e), do: e
  defp text(e) when is_atom(e), do: Atom.to_string(e)
  defp text(e), do: inspect(e)

  def run(cmd, sender, opts \\ []) do
    sleep = opts[:sleep] || (&Process.sleep/1)
    t0 = opts[:now] || System.monotonic_time(:millisecond)
    loop(cmd, sender, sleep, t0, opts[:clock] || (fn -> System.monotonic_time(:millisecond) end), 1)
  end

  defp loop(cmd, sender, sleep, t0, clock, n) do
    case sender.(n) do
      {:ok, reply} ->
        {:ok, reply, n}

      {:error, err} ->
        case Retry.decide(err, n, clock.() - t0, cmd["op"]) do
          {:retry, ms} -> sleep.(ms); loop(cmd, sender, sleep, t0, clock, n + 1)
          kind -> {:error, kind, err, n}
        end
    end
  end
end
