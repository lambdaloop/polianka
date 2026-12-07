defmodule Polianka.Topic.CardWake do
  @moduledoc """
  Wakes the manager for a delegated card until the wake is received (stage 1 wake reliability).

  Attempt n calls `Polianka.Tools.Hub.wake_for_delegated_card/4` and records a `wake.sent` event with its result.
  A wake is received when the store holds a `turn.started` or `user` event whose payload `cmd_id` is the wake's
  `msg:card<id>` after the attempt started. Without one, the next attempt follows after `card_wake_receipt_s`
  (30 s), then 60 s and 120 s. The 4th attempt waits one more receipt window, then records `wake.failed` and queues
  a "now" item for the manager. Every attempt uses the same delivery key, so a repeat is a duplicate at the edge.
  A card that is no longer wakeable, or that gets answered, ends the loop without a failure.

  Runs in a `Polianka.Bg` task. A restart loses pending retries; the attempts and the failure stay in the topic.
  """

  alias Polianka.EventStore.Reader
  alias Polianka.Tools.Hub.CardEscalation
  alias Polianka.Topic

  @attempts 4
  @receipt_scan 250

  @doc """
  Runs the wake loop for `ask` on `topic`; `proj` is the projection the wake reads. Options stub the effects in
  tests: `:attempt` (fn n -> {:ok, cmd_id} | {:error, term}), `:sleep` (fn ms -> any), `:head` (fn -> seq before
  the attempt), `:receipt` (fn cmd_id, after_seq -> boolean), `:open` (fn -> boolean), `:record` (fn type, payload),
  `:escalate` (fn queue_item).
  """
  def run(proj, topic, ask, now, opts \\ []) do
    id = to_string(ask["id"])
    key = card_key(id)

    c = %{
      topic: topic,
      key: key,
      cmd: "msg:" <> key,
      window_ms: Polianka.Config.get(:card_wake_receipt_s) * 1000,
      attempt: opts[:attempt] || fn _n -> Polianka.Tools.Hub.wake_for_delegated_card(proj, topic, ask, now) end,
      sleep: opts[:sleep] || (&Process.sleep/1),
      head: opts[:head] || fn -> head_seq(topic) end,
      receipt: opts[:receipt] || fn cid, after_seq -> receipt?(topic, cid, after_seq) end,
      open: opts[:open] || fn -> open?(topic, id) end,
      record: opts[:record] || fn type, payload -> record(topic, type, payload) end,
      escalate: opts[:escalate] || fn item -> escalate(topic, item) end
    }

    loop(c, 1)
  end

  defp loop(c, n) do
    after_seq = c.head.()
    result = c.attempt.(n)
    c.record.("wake.sent", %{"key" => c.key, "attempt" => n, "result" => label(result)})

    if match?({:error, :not_wakeable}, result) do
      :not_wakeable
    else
      c.sleep.(wait_ms(c, n))

      cond do
        c.receipt.(c.cmd, after_seq) -> :received
        not c.open.() -> :closed
        n < @attempts -> loop(c, n + 1)
        true -> fail(c, n)
      end
    end
  end

  # 30 s, 60 s, 120 s between attempts (receipt window doubled); the last attempt waits one receipt window
  defp wait_ms(c, n) when n < @attempts, do: c.window_ms * Integer.pow(2, n - 1)
  defp wait_ms(c, _n), do: c.window_ms

  defp fail(c, n) do
    c.record.("wake.failed", %{"key" => c.key, "attempts" => n})

    c.escalate.(%{
      "key" => "card_wake:" <> c.key,
      "kind" => "now",
      "needs" => true,
      "line" =>
        "[polianka.card_wake] A delegated card did not wake the manager after #{n} tries. Open its session and check it."
    })

    :failed
  end

  defp label({:ok, _}), do: "ok"
  defp label({:error, e}), do: "error: " <> inspect(e, limit: 5)
  defp label(other), do: inspect(other, limit: 5)

  defp head_seq(topic) do
    case Reader.last_seq(Topic.store_name(), topic) do
      seq when is_integer(seq) -> seq
      _ -> 0
    end
  end

  defp receipt?(topic, cid, after_seq) do
    case Reader.read(Topic.store_name(), topic, after_seq, @receipt_scan) do
      {:ok, evs} when is_list(evs) -> Enum.any?(evs, &receipt_event?(&1, cid))
      evs when is_list(evs) -> Enum.any?(evs, &receipt_event?(&1, cid))
      _ -> false
    end
  end

  defp receipt_event?(%{"type" => type, "payload" => %{"cmd_id" => cid}}, cid) when type in ["turn.started", "user"],
    do: true

  defp receipt_event?(_ev, _cid), do: false

  @doc "The delivery key of a card wake: `card` plus the ask id's letters and digits (the edge cmd id is `msg:` + this)."
  def card_key(id), do: "card" <> String.replace(to_string(id), ~r/[^A-Za-z0-9]/, "")

  defp open?(topic, id), do: ask_open?(Topic.rows(topic, "asks"), id)

  @doc false
  # Topic.rows returns {:ok, rows} or {:error, reason}. A failed read counts as open, so the wake keeps its retries.
  def ask_open?({:ok, rows}, id) when is_list(rows),
    do: Enum.any?(rows, &(&1["id"] == id and is_nil(&1["answer"])))

  def ask_open?(_read_error, _id), do: true

  defp record(topic, type, payload), do: Topic.append(topic, [%{"type" => type, "payload" => payload}])

  defp escalate(topic, item), do: CardEscalation.enqueue(topic, item)
end
