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

  Who runs a card wake depends on the switch and on `data.born` (the mode that wrote the record):

    * `"new"`: the record (born `"new"`, or `"handover"` from an old loop that saw the flip, spec c13 backfill);
    * `"shadow"`: the old loop. A record born in shadow follows it without sending, recording or escalating, and
      its outcome is compared with the old loop's events (`Polianka.Records.Shadow`) when it ends;
    * `"old"` (or the rollback flag): the old loop. An open record is cancelled; when the old loop does not run
      it (born `"new"` or `"handover"`), the old loop is started for it first (rollback hand-back, spec c13).
      In shadow mode such a record is handed back the same way.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{D2, Record, Switch}
  alias Polianka.Records.D2.WakeFeed
  alias Polianka.Topic.CardWake

  @attempts 4

  @impl true
  def fetch(_key, _state), do: {:ok, :read_in_reconcile}

  @impl true
  def reconcile(%Record{half: "request"} = r, _actual, state) do
    fx = D2.fx(state)
    mode = Switch.mode(fx.store, "wake", r.topic)

    case {r.id, mode, born(r)} do
      {"card:" <> _, "new", _} -> step(r, fx, false)
      {"card:" <> _, "shadow", "shadow"} -> step(r, fx, true)
      {"card:" <> _, "old", "shadow"} -> {:advance, "cancelled", "rollback: the old loop runs this wake"}
      {"card:" <> aid, _old_or_shadow, _born} -> hand_back(r, aid, fx)
      {_id, "old", _} -> :unchanged
      {_id, _mode, _} -> step(r, fx, mode == "shadow")
    end
  end

  def reconcile(_pair, _actual, _state), do: :unchanged

  defp born(r), do: (r.data || %{})["born"] || "new"

  defp hand_back(r, aid, fx) do
    _ = fx.start_old.(r.topic, aid)
    {:advance, "cancelled", "rollback: handed back to the old loop"}
  end

  defp step(%Record{id: "card:" <> aid} = r, fx, true), do: r |> card(aid, fx, true) |> compare(r, aid, fx)
  defp step(%Record{id: "card:" <> aid} = r, fx, false), do: card(r, aid, fx, false)

  defp step(r, fx, _dry),
    do: if(WakeFeed.taken?(fx.store, r), do: {:advance, "done", "taken by manager"}, else: :unchanged)

  # shadow: once the record ends, its outcome is compared with what the old loop wrote (taken or closed = :ended)
  defp compare({:advance, final, reason} = res, r, aid, fx) when final in ["done", "failed"] do
    new = norm(outcome(%{r | state: final, reason: reason}))
    old = fx.old_outcome.(r.topic, aid)

    Polianka.Records.Shadow.run("wake", r.topic, old, fn -> new end,
      explain: fn _diffs -> if old == :running, do: "old loop still running" end
    )

    res
  end

  defp compare(res, _r, _aid, _fx), do: res

  defp norm(o) when o in [:received, :closed], do: :ended
  defp norm(o), do: o

  defp card(r, aid, fx, dry) do
    d = r.data || %{}
    n = d["attempts"] || 0
    now = fx.now_ms.()

    cond do
      fx.receipt.(r.topic, "msg:" <> CardWake.card_key(aid), d["head"] || 0) -> {:advance, "done", "delivered"}
      not fx.open.(r.topic, aid) -> {:advance, "done", "ask closed"}
      is_integer(r.deadline_ms) and now > r.deadline_ms -> give_up(r, aid, n, fx, dry)
      now < (d["next_ms"] || 0) -> :unchanged
      n >= @attempts -> give_up(r, aid, n, fx, dry)
      true -> attempt(r, aid, n + 1, now, fx, dry)
    end
  end

  # like the old loop, the receipt of this attempt is looked for after the head read just before it
  defp attempt(r, aid, n, now, fx, dry) do
    key = CardWake.card_key(aid)
    head = fx.head.(r.topic)
    res = if dry, do: {:ok, :dry}, else: fx.attempt.(r.topic, aid)
    unless dry, do: fx.record.(r.topic, "wake.sent", %{"key" => key, "attempt" => n, "result" => CardWake.label(res)})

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
  defp give_up(r, aid, n, fx, dry) do
    key = CardWake.card_key(aid)

    unless dry do
      fx.record.(r.topic, "wake.failed", %{"key" => key, "attempts" => n})
      fx.escalate.(r.topic, CardWake.escalation(key, n))
    end

    {:advance, "failed", "not taken after #{n} tries"}
  end

  @doc """
  The record side of a card wake as the old loop's result (`:received`, `:closed`, `:not_wakeable`, `:failed`), or
  `:open` while the record is not final. Used by the shadow compare.
  """
  def outcome(nil), do: :missing
  def outcome(%Record{state: "done", reason: "delivered"}), do: :received
  def outcome(%Record{state: "done", reason: "ask closed"}), do: :closed
  def outcome(%Record{state: "done", reason: "not wakeable"}), do: :not_wakeable
  def outcome(%Record{state: "failed"}), do: :failed
  def outcome(%Record{state: "cancelled"}), do: :cancelled
  def outcome(%Record{}), do: :open
end
