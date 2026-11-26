defmodule Polianka.Commands.Dispatch do
  @moduledoc """
  Delivers one command with the retry policy (step 06).
  `run/3` calls `sender.()` until it answers, the error is not transient, five attempts failed or the deadline passed.
  A dead or expired command ends as a failed result with the reason; later commands are not blocked
  because each command is its own attempt loop. Returns `{:ok, reply, attempts}` or `{:error, kind, err, attempts}`.
  """
  alias Polianka.Commands.Retry

  # a message that timed out stays "queued at the edge" (it holds the command durably): not an error
  def edge_answer({:error, "timeout"} = e, frame) do
    if Polianka.Edge.Runtime.message_cmd?(frame), do: {:ok, queued_reply()}, else: e
  end

  def edge_answer(other, _frame), do: other

  defp queued_reply do
    %{
      "accepted" => true,
      "queued" => true,
      "detail" => "queued: the edge has not confirmed yet, it applies the message in order"
    }
  end

  @doc "The `:cmd_result` frame the topic server expects for an attempt outcome."
  def to_result(_, {:ok, r}) when is_map(r), do: %{"ok" => r["accepted"] != false, "error" => r["error"], "data" => r}
  def to_result(_, {:ok, r}), do: %{"ok" => true, "data" => r}

  def to_result(frame, {:error, "timeout"} = e) do
    case edge_answer(e, frame) do
      {:ok, r} -> to_result(frame, {:ok, r})
      other -> to_result(nil, other)
    end
  end

  # a command the queue gave up on says so in "final" ("dead" or "expired"): the log keeps it apart from a refusal
  def to_result(_, {:error, kind, e, n}),
    do: Map.put(to_result(nil, {:error, result({:error, kind, e, n})}), "final", Atom.to_string(kind))

  def to_result(_, {:error, e}), do: %{"ok" => false, "error" => text(e)}

  defp result({:error, :dead, e, n}), do: "dead after #{n} attempts: #{text(e)}"
  defp result({:error, :expired, e, _}), do: "expired: #{text(e)}"

  defp text(e) when is_binary(e), do: e
  defp text(e) when is_atom(e), do: Atom.to_string(e)
  defp text(e), do: inspect(e)

  def run(cmd, sender, opts \\ []) do
    sleep = opts[:sleep] || (&Process.sleep/1)
    t0 = opts[:now] || System.monotonic_time(:millisecond)
    loop(cmd, sender, sleep, t0, opts[:clock] || fn -> System.monotonic_time(:millisecond) end, 1)
  end

  defp loop(cmd, sender, sleep, t0, clock, n) do
    case sender.(n) do
      {:ok, reply} ->
        {:ok, reply, n}

      {:error, err} ->
        case Retry.decide(err, n, clock.() - t0, cmd["op"]) do
          {:retry, ms} ->
            sleep.(ms)
            loop(cmd, sender, sleep, t0, clock, n + 1)

          kind ->
            {:error, kind, err, n}
        end
    end
  end
end
