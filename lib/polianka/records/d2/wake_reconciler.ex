defmodule Polianka.Records.D2.WakeReconciler do
  @moduledoc """
  Owner of `wake` requests on the topic node (lane D2, props ManagerSeesOutcome, issue #7).

  A card wake (`"card:<ask>"`) keeps the old loop's rules (`Polianka.Topic.CardWake`): it is done once the
  manager's session took it (a `turn.started` or `user` event with cmd id `msg:card<ask>` after the card) or the
  card was answered; otherwise it is sent again after 30 s, 60 s and 120 s, and after the 4th try (or past its
  deadline) it fails with a `wake.failed` event and one "now" item for the manager. The attempt count and the
  next due time live in the record, so a node restart resumes the same wake instead of losing it.

  Every other wake id is an outcome for the manager to read by cursor (`Polianka.Records.D2.WakeFeed`); it is done
  once the manager's cursor passed it.

  The old and shadow modes are retired: the record always runs the wake, whatever wrote it (`data.born`).
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{D2, Record}
  alias Polianka.Records.D2.WakeFeed
  alias Polianka.Topic.CardWake

  @attempts 4

  @impl true
  def fetch(_key, _state), do: {:ok, :read_in_reconcile}

  @impl true
  def reconcile(%Record{half: "request", id: "card:" <> aid} = r, _actual, state), do: card(r, aid, D2.fx(state))

  def reconcile(%Record{half: "request"} = r, _actual, state) do
    if WakeFeed.taken?(D2.fx(state).store, r), do: {:advance, "done", "taken by manager"}, else: :unchanged
  end

  def reconcile(_pair, _actual, _state), do: :unchanged

  defp card(r, aid, fx) do
    d = r.data || %{}
    n = d["attempts"] || 0
    now = fx.now_ms.()

    cond do
      fx.receipt.(r.topic, "msg:" <> CardWake.card_key(aid), d["head"] || 0) -> {:advance, "done", "delivered"}
      not fx.open.(r.topic, aid) -> {:advance, "done", "ask closed"}
      is_integer(r.deadline_ms) and now > r.deadline_ms -> give_up(r, aid, n, fx)
      now < (d["next_ms"] || 0) -> :unchanged
      n >= @attempts -> give_up(r, aid, n, fx)
      true -> attempt(r, aid, n + 1, now, fx)
    end
  end

  # like the old loop, the receipt of this attempt is looked for after the head read just before it
  defp attempt(r, aid, n, now, fx) do
    key = CardWake.card_key(aid)
    head = fx.head.(r.topic)
    res = fx.attempt.(r.topic, aid)
    fx.record.(r.topic, "wake.sent", %{"key" => key, "attempt" => n, "result" => CardWake.label(res)})

    case res do
      {:error, :not_wakeable} ->
        {:advance, "done", "not wakeable"}

      _ ->
        next = now + CardWake.wait_ms(fx.window_ms, n)
        data = %{"attempts" => n, "next_ms" => next, "head" => head}
        {:advance, "running", "attempt #{n}: #{CardWake.label(res)}", data}
    end
  end

  # the escalation is queued before the record ends: a pass that crashes in between queues it again, and the
  # queue keeps one item per key ("card_wake:<key>"), so the manager still sees it once
  defp give_up(r, aid, n, fx) do
    key = CardWake.card_key(aid)

    fx.record.(r.topic, "wake.failed", %{"key" => key, "attempts" => n})
    fx.escalate.(r.topic, CardWake.escalation(key, n))

    {:advance, "failed", "not taken after #{n} tries"}
  end
end
