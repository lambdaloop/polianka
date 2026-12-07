defmodule Polianka.Records.D2.AskAnswerReconciler do
  @moduledoc """
  Owner of `ask_answer` requests on the topic node (lane D2, prop CardResolves: after an answer the card's flow
  goes on).

  The answer itself is recorded by the node when it takes the `answer_ask` command (`ask.answered`); the record
  carries that command's id. This reconciler follows the command until the edge took the answer:

    * command `ok` -> `done` (the manager wake `"answer:<ask>"` is not written yet, see `Polianka.Records.D2`);
    * command `failed`, `dead` or `expired` -> in `"new"` mode it is sent again under the same id, up to
      3 times, then the answer `failed`. In `"shadow"` mode the record only mirrors the command and ends
      `failed` with reason `"shadow mirror: command <status>"`: the old path owns retries there;
    * command still queued or sent -> `running`; command unknown past the deadline -> `failed`.

  In `"old"` mode nothing happens.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{D2, Record, Switch}

  @retries 3
  @dead ["failed", "dead", "expired"]

  @impl true
  def fetch(_key, _state), do: {:ok, :read_in_reconcile}

  @impl true
  def reconcile(%Record{half: "request"} = r, _actual, state) do
    fx = D2.fx(state)

    case Switch.mode(fx.store, "ask_answer", r.topic) do
      "old" -> :unchanged
      mode -> step(r, fx, mode == "new")
    end
  end

  def reconcile(_pair, _actual, _state), do: :unchanged

  defp step(r, fx, live) do
    d = r.data || %{}

    case fx.command.(r.topic, d["cmd"]) do
      {:ok, %{"status" => "ok"}} -> {:advance, "done", "delivered"}
      {:ok, %{"status" => s}} when s in @dead -> dead(r, d, s, fx, live)
      {:ok, %{"status" => s}} -> pending(r, fx, "command " <> to_string(s))
      {:error, :not_found} -> pending(r, fx, "command not found")
      # topic not up or busy: the next sweep reads again (an error result would fail the answer)
      {:error, _transient} -> :unchanged
    end
  end

  defp dead(r, d, s, fx, live) do
    n = d["retries"] || 0

    cond do
      not live ->
        {:advance, "failed", "shadow mirror: command " <> s}

      n >= @retries ->
        {:advance, "failed", "command #{s} after #{n} retries"}

      true ->
        case fx.retry.(r.topic, d["cmd"]) do
          {:ok, _} -> {:advance, "running", "retry #{n + 1}", %{"retries" => n + 1}}
          {:error, why} -> {:advance, "failed", "retry refused: " <> inspect(why, limit: 5)}
        end
    end
  end

  defp pending(r, fx, why) do
    cond do
      is_integer(r.deadline_ms) and fx.now_ms.() > r.deadline_ms -> {:advance, "failed", "deadline: " <> why}
      r.state == "running" and r.reason == why -> :unchanged
      true -> {:advance, "running", why}
    end
  end
end
