defmodule Polianka.Records.D2.WakeReconciler do
  @moduledoc """
  Owner of `wake` requests on the topic node (lane D2, props ManagerSeesOutcome, issue #7).

  A card wake (`"card:<ask>"`) keeps the old loop's rules (`Polianka.Topic.CardWake`): it is done once the
  manager's session took it (a `turn.started` or `user` event with cmd id `msg:card<ask>` after the card) or the
  card was answered; otherwise it is sent again after 30 s, 60 s and 120 s, and after the 4th try (or past its
  deadline) it fails with a `wake.failed` event and one "now" item for the manager. The attempt count and the
  next due time live in the record, so a node restart resumes the same wake instead of losing it.

  Every other wake id is an outcome for the manager to read by cursor (`Polianka.Records.D2.WakeFeed`); it is done
  once the manager's cursor passed it. A wake that names its `"session"` (watch end, land, prune, reload, spawn,
  session run) is also handed to that session as one `message` request, id `wake:<wake id>` (one identity end to
  end: a repeat writes nothing new), and follows that message: done when it was delivered, failed when it failed.

  The old and shadow modes are retired: the record always runs the wake, whatever wrote it (`data.born`).
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{D2, Message, Record, Requests, Store}
  alias Polianka.Records.D2.WakeFeed
  alias Polianka.Topic.CardWake

  @attempts 4

  @impl true
  def fetch(_key, _state), do: {:ok, :read_in_reconcile}

  @impl true
  def reconcile(%Record{half: "request", id: "card:" <> aid} = r, _actual, state), do: card(r, aid, D2.fx(state))

  def reconcile(%Record{half: "request"} = r, _actual, state) do
    store = D2.fx(state).store

    cond do
      WakeFeed.taken?(store, r) -> {:advance, "done", "taken by manager"}
      is_binary(sid = (r.data || %{})["session"]) and sid != "" -> hand(store, r, sid)
      true -> :unchanged
    end
  end

  def reconcile(_pair, _actual, _state), do: :unchanged

  # a wake for a request's end (`Requests.wake_when_final/5`) waits until the request is final
  defp hand(store, %Record{data: %{"request" => ref}} = r, sid) when is_binary(ref) do
    [kind, id] = String.split(ref, ":", parts: 2)

    case Requests.get(store, kind, id) do
      nil ->
        {:advance, "failed", "request #{ref} not found"}

      req ->
        if Record.final?(req),
          do: send_wake(store, %{r | data: Map.put(r.data, "line", end_line(req))}, sid),
          else: :unchanged
    end
  end

  defp hand(store, r, sid), do: send_wake(store, r, sid)

  defp end_line(%Record{} = req) do
    name = req.data["name"] || req.id

    "#{req.kind} #{name}: #{req.state}#{if req.reason, do: " (#{req.reason})", else: ""} (request #{req.kind}:#{req.id})"
  end

  # the wake's message: written once, then the wake follows its state
  defp send_wake(store, r, sid) do
    mid = message_id(r.id)

    case Store.get(store, Message.kind(), mid, "request") do
      nil ->
        case Message.send(store, r.owner, r.topic, mid, message_data(store, r, sid, mid)) do
          {:ok, _} -> {:advance, "running", "handed to #{sid} as message #{mid}"}
          # retried on the next pass
          {:error, _why} -> :unchanged
        end

      %Record{state: "done"} ->
        {:advance, "done", "delivered as message #{mid}"}

      %Record{state: s, reason: why} when s in ["failed", "cancelled"] ->
        {:advance, "failed", "message #{mid} #{s}: #{why}"}

      _open ->
        :unchanged
    end
  end

  @doc "Id of the `message` request that carries wake `id` to its session."
  def message_id(id), do: "wake:" <> id

  @doc """
  The `message` data of wake `r` for session `sid`: a follow-up whose text is the wake digest (c12, prompt rule K2),
  fixed shape: "Since your last turn" (this wake's line, digest and note), "Open" (the session's open requests in
  this store) and "Waiting on you" (its other wakes not yet handed or taken).
  """
  def message_data(store, %Record{} = r, sid, mid) do
    text = digest(r, open_lines(store, r, sid), waiting_lines(store, r, sid))

    cmd = %{
      "op" => "rpc",
      "session" => sid,
      "topic" => r.topic,
      "actor" => "agent",
      "cmd_id" => mid,
      "rpc" => %{"type" => "follow_up", "message" => text}
    }

    %{"cmd" => cmd, "sid" => sid, "op" => "follow_up"}
  end

  @doc "The wake digest text: the change since the last turn, then the open items and what waits on the session."
  def digest(%Record{} = r, open, waiting) do
    d = r.data || %{}
    change = [d["line"], d["text"], d["wake"]] |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.join("\n  ")
    change = if change == "", do: "wake #{r.id}", else: change

    Enum.join(
      ["Since your last turn:\n- " <> change, "Open:\n" <> bullets(open), "Waiting on you:\n" <> bullets(waiting)],
      "\n\n"
    )
  end

  defp bullets([]), do: "- nothing"
  defp bullets(lines), do: Enum.map_join(lines, "\n", &("- " <> &1))

  # the session's open requests in this store (land, prune, spawn, ...): what it still waits for
  defp open_lines(store, r, sid) do
    store
    |> Requests.open(topic: r.topic, kinds: Requests.kinds())
    |> Enum.filter(&((&1.data || %{})["session"] == sid))
    |> Enum.map(&"#{&1.kind} #{&1.data["name"] || &1.id}: #{&1.state}")
  end

  # the session's other open wakes: outcomes it has not acted on yet
  defp waiting_lines(store, r, sid) do
    store
    |> Requests.open(topic: r.topic, kinds: ["wake"])
    |> Enum.filter(&(&1.id != r.id and (&1.data || %{})["session"] == sid and (&1.data || %{})["request"] == nil))
    |> Enum.map(&((&1.data || %{})["line"] || "wake #{&1.id}"))
  end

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
