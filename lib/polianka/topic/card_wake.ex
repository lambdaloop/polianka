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
  alias Polianka.Tools.Hub
  alias Polianka.Tools.Hub.CardEscalation
  alias Polianka.Topic
  alias Polianka.Topic.Write

  @attempts 4
  @receipt_scan 250

  @doc """
  Runs the wake loop for `ask` on `topic`; `proj` is the projection the wake reads. Options stub the effects in
  tests: `:attempt` (fn n -> {:ok, cmd_id} | {:error, term}), `:sleep` (fn ms -> any), `:head` (fn -> seq before
  the attempt), `:receipt` (fn cmd_id, after_seq -> boolean), `:open` (fn -> boolean), `:record` (fn type, payload),
  `:escalate` (fn queue_item), `:handover` (fn attempts_done, after_seq -> boolean: true when the records path took
  the wake over, records build lane D2; it is always false while the `wake` switch is not `"new"`).
  """
  def run(proj, topic, ask, now, opts \\ []) do
    id = to_string(ask["id"])
    key = card_key(id)

    c = %{
      topic: topic,
      key: key,
      cmd: "msg:" <> key,
      window_ms: Polianka.Config.get(:card_wake_receipt_s) * 1000,
      attempt: opts[:attempt] || fn _n -> Hub.wake_for_delegated_card(proj, topic, ask, now) end,
      sleep: opts[:sleep] || (&Process.sleep/1),
      head: opts[:head] || fn -> head_seq(topic) end,
      receipt: opts[:receipt] || fn cid, after_seq -> receipt?(topic, cid, after_seq) end,
      open: opts[:open] || fn -> open?(topic, id) end,
      record: opts[:record] || fn type, payload -> record(topic, type, payload) end,
      escalate: opts[:escalate] || fn item -> escalate(topic, item) end,
      handover: opts[:handover] || fn n, after_seq -> Polianka.Records.D2.handover(topic, ask, n, after_seq) end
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
      c.sleep.(wait_ms(c.window_ms, n))

      cond do
        c.receipt.(c.cmd, after_seq) -> :received
        not c.open.() -> :closed
        n < @attempts and c.handover.(n, after_seq) -> :handed_over
        n < @attempts -> loop(c, n + 1)
        true -> fail(c, n)
      end
    end
  end

  @doc "Wait after attempt `n`: 30 s, 60 s, 120 s (receipt window doubled); the last attempt waits one window."
  def wait_ms(window_ms, n) when n < @attempts, do: window_ms * Integer.pow(2, n - 1)
  def wait_ms(window_ms, _n), do: window_ms

  defp fail(c, n) do
    c.record.("wake.failed", %{"key" => c.key, "attempts" => n})
    c.escalate.(escalation(c.key, n))
    :failed
  end

  @doc "The \"now\" item queued for the manager when card wake `key` was not taken after `n` tries."
  def escalation(key, n) do
    %{
      "key" => "card_wake:" <> key,
      "kind" => "now",
      "needs" => true,
      "line" =>
        "[polianka.card_wake] A delegated card did not wake the manager after #{n} tries. Open its session and check it."
    }
  end

  @doc "The `result` label of a `wake.sent` event."
  def label({:ok, _}), do: "ok"
  def label({:error, e}), do: "error: " <> inspect(e, limit: 5)
  def label(other), do: inspect(other, limit: 5)

  @doc """
  One wake attempt for ask `aid` on `topic`, reading the projection and the ask row now (the records path:
  `Polianka.Records.D2.WakeReconciler`). `{:error, :not_wakeable}` when the ask is gone.
  """
  def attempt(topic, aid) do
    with {:ok, proj} <- Topic.projection_state(topic),
         {:ok, rows} <- Topic.rows(topic, "asks"),
         %{} = ask <- Enum.find(rows, &(to_string(&1["id"]) == aid)) do
      Hub.wake_for_delegated_card(proj, topic, ask, Write.now_iso())
    else
      nil -> {:error, :not_wakeable}
      {:error, _} = e -> e
      other -> {:error, other}
    end
  end

  @doc """
  What the old loop did for ask `aid`, read from the topic's events (shadow compare, records build lane D2):
  `:failed` (a `wake.failed`), `:not_wakeable`, `:ended` (taken or the card closed), or `:running`.
  """
  def old_outcome(topic, aid) do
    key = card_key(aid)
    mine = fn type -> Enum.filter(events(topic, type), &(get_in(&1, ["payload", "key"]) == key)) end
    not_wakeable = label({:error, :not_wakeable})

    cond do
      mine.("wake.failed") != [] -> :failed
      Enum.any?(mine.("wake.sent"), &(get_in(&1, ["payload", "result"]) == not_wakeable)) -> :not_wakeable
      receipt?(topic, "msg:" <> key, 0) or not open?(topic, aid) -> :ended
      true -> :running
    end
  end

  defp events(topic, type) do
    case Reader.of_type(Topic.store_name(), topic, type, 500) do
      {:ok, evs} when is_list(evs) -> evs
      evs when is_list(evs) -> evs
      _ -> []
    end
  end

  @doc "The topic's last event seq (0 when unknown)."
  def head_seq(topic) do
    case Reader.last_seq(Topic.store_name(), topic) do
      seq when is_integer(seq) -> seq
      _ -> 0
    end
  end

  @doc "Did the manager's session take cmd `cid` after `after_seq` (a `turn.started` or `user` event)?"
  def receipt?(topic, cid, after_seq) do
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

  @doc "Is ask `id` still unanswered (a read error counts as open)?"
  def open?(topic, id), do: ask_open?(Topic.rows(topic, "asks"), id)

  @doc false
  # Topic.rows returns {:ok, rows} or {:error, reason}. A failed read counts as open, so the wake keeps its retries.
  def ask_open?({:ok, rows}, id) when is_list(rows),
    do: Enum.any?(rows, &(&1["id"] == id and is_nil(&1["answer"])))

  def ask_open?(_read_error, _id), do: true

  @doc false
  def record(topic, type, payload), do: Topic.append(topic, [%{"type" => type, "payload" => payload}])

  @doc false
  def escalate(topic, item), do: CardEscalation.enqueue(topic, item)
end
