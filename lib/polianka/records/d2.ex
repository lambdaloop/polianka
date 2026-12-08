defmodule Polianka.Records.D2 do
  @moduledoc """
  Lane D2 (records build): the `wake` and `ask_answer` request kinds.

    * A card wake (a delegated card that must reach the manager) is a `wake` request `"card:<ask>"` owned by the
      topic node. `Polianka.Records.D2.WakeReconciler` sends it until the manager's session took it, so a restart
      or a crash no longer loses pending wakes (issue #7). Other wake ids (`"answer:<ask>"`, other lanes) are
      outcomes the manager reads by cursor (`Polianka.Records.D2.WakeFeed`); they are done once taken.
    * An answer to a card is an `ask_answer` request `<ask>` written by who answered (lili, manager or hub) and
      owned by the topic node. `Polianka.Records.D2.AskAnswerReconciler` follows the delivery command until the
      edge took it and retries a failed delivery. (The `"answer:<ask>"` wake for the manager is not written yet:
      it waits for the manager side of `Polianka.Records.D2.WakeFeed` with the wake budget.)

  The records path always acts: the old and shadow modes of both kinds are retired.
  """

  require Logger

  alias Polianka.Records.{Store, Switch}
  alias Polianka.Topic
  alias Polianka.Topic.CardWake

  @answer_deadline_ms 24 * 3_600_000
  @wake_deadline_ms 30 * 60_000
  @open ["new", "accepted", "running"]

  @doc "Request id of the card wake for ask `aid`."
  def card_wake_id(aid), do: "card:" <> to_string(aid)

  @doc "Request id of the manager wake that reports an answer to ask `aid`."
  def answer_wake_id(aid), do: "answer:" <> to_string(aid)

  @doc "Writer identity (spec G2) for the actor of an answer command."
  def answer_writer(cmd) do
    case cmd["actor"] do
      a when a in [nil, "human", "lili"] -> "lili"
      "manager" -> if is_binary(cmd["session"]), do: "manager:" <> cmd["session"], else: "manager"
      _ -> "hub"
    end
  end

  @doc """
  Write the card wake request for `ask` (sender and owner: the topic node). `head` is the topic's last event seq
  before the next attempt: a receipt is looked for after it. `born` says who wrote it (`"new"`, or `"handover"` from
  a running fallback loop); `attempts` the tries already made. A repeat for the same ask is a no-op.
  The parent is the card's answer (spec Q3); the reconciler also checks the card is still open.
  """
  def request_card_wake(store, topic, ask, head, opts \\ []) do
    aid = to_string(ask["id"])
    node = Switch.owner(topic)
    now_ms = Keyword.get(opts, :now_ms, now_ms())

    Store.request(store, node, "wake", card_wake_id(aid), %{
      topic: topic,
      owner: node,
      parent: "ask_answer:" <> aid,
      deadline_ms: now_ms + @wake_deadline_ms,
      data: %{
        "ask" => aid,
        "head" => head,
        "attempts" => Keyword.get(opts, :attempts, 0),
        "born" => Keyword.get(opts, :born, "new"),
        "effect_key" => "wake:" <> CardWake.card_key(aid)
      }
    })
  end

  @doc """
  A new delegated card on `topic` (called from the topic server, `Polianka.Topic.Effects.wake_delegated/2`).
  The wake is the record. `old_start` starts the Bg wake loop (`Polianka.Topic.CardWake.run/5`) only when the
  record write fails, so a card is never left without a wake; that loop hands over to a record once one is written.
  """
  def card_wake(store, topic, ask, old_start) do
    case request_card_wake(store, topic, ask, head(topic), born: "new") do
      {:ok, _} ->
        :ok

      e ->
        Logger.warning("card wake record for #{ask["id"]} on #{topic} not written (#{inspect(e)}): old loop")
        old_start.()
    end
  end

  @doc """
  Called by a running fallback wake loop after `n` tries: the loop hands its wake over as a record (same id,
  `attempts` = `n`, receipt looked for after `after_seq`) and stops. True only when an open record now carries the
  wake; a record that already ended leaves the loop running.
  """
  def handover(topic, ask, n, after_seq, store \\ Topic.store_name()) do
    match?({:ok, _}, request_card_wake(store, topic, ask, after_seq, attempts: n, born: "handover")) and
      match?(%{state: s} when s in @open, Store.get(store, "wake", card_wake_id(ask["id"]), "request"))
  catch
    kind, reason -> Polianka.Safe.fallback(:d2_handover, kind, reason, false)
  end

  # the receipt is looked for after this seq; an unreadable head means "from the start" (a later receipt still counts)
  @doc false
  def head(topic) do
    CardWake.head_seq(topic)
  catch
    kind, reason -> Polianka.Safe.fallback(:d2_head, kind, reason, 0)
  end

  @doc """
  Write the `ask_answer` request for a recorded answer (`ans` as in `ask.answered`) whose delivery is command
  `cmd`. Never fails the caller (a write error is logged).
  """
  def record_answer(store, topic, aid, ans, cmd, now_ms \\ now_ms()) do
    fields = %{
      topic: topic,
      owner: Switch.owner(topic),
      deadline_ms: now_ms + @answer_deadline_ms,
      data: %{
        "cmd" => cmd["id"],
        "option" => ans["option"],
        "text" => ans["text"],
        "via" => ans["via"],
        "by" => ans["actor"],
        "withdraw" => get_in(cmd, ["args", "withdraw"]) == true,
        "effect_key" => "ask_answer:" <> to_string(aid)
      }
    }

    case Store.request(store, answer_writer(cmd), "ask_answer", to_string(aid), fields) do
      {:ok, _} = ok ->
        ok

      {:error, why} = e ->
        Logger.warning("ask_answer record for #{aid} on #{topic} not written: #{inspect(why)}")
        e
    end
  rescue
    e ->
      Logger.warning("ask_answer record for #{aid} on #{topic} raised: #{Exception.message(e)}")
      {:error, :raised}
  end

  @doc "Write the manager wake that says ask `aid` was answered and delivered (sender and owner: the node)."
  def request_answer_wake(store, topic, aid, data) do
    node = Switch.owner(topic)

    Store.request(store, node, "wake", answer_wake_id(aid), %{
      topic: topic,
      owner: node,
      data: Map.merge(%{"ask" => to_string(aid), "effect_key" => "wake:answer:" <> to_string(aid)}, data)
    })
  end

  @doc """
  Live monitor checks for the D2 kinds (gate 5; to be called by the monitors page). Each count must read zero:
  `open_past_deadline` = an open `wake`/`ask_answer` request more than `grace_ms` past its deadline (its owner
  should have failed it), `ended_without_reason` = a failed or cancelled one with no reason.
  """
  def checks(store, now_ms \\ now_ms(), grace_ms \\ 60_000) do
    recs = Store.list(store, kinds: ["wake", "ask_answer"], half: "request")

    %{
      "open_past_deadline" =>
        Enum.count(recs, &(&1.state in @open and is_integer(&1.deadline_ms) and now_ms > &1.deadline_ms + grace_ms)),
      "ended_without_reason" => Enum.count(recs, &(&1.state in ["failed", "cancelled"] and &1.reason in [nil, ""]))
    }
  end

  @doc false
  def now_ms, do: System.system_time(:millisecond)

  @doc """
  The effects a D2 reconciler uses, from its runner `state`: a map may replace any of them (tests). Keys: `store`,
  `now_ms`, `window_ms`, `open` (topic, aid), `receipt` (topic, cmd_id, after_seq), `attempt` (topic, aid),
  `record` (topic, type, payload), `escalate` (topic, item), `head` (topic), `command` (topic, cmd_id), `retry` (topic, cmd_id).
  """
  def fx(state) do
    o = if is_map(state), do: state, else: %{}

    Map.merge(
      %{
        store: Topic.store_name(),
        now_ms: &now_ms/0,
        window_ms: Polianka.Config.get(:card_wake_receipt_s) * 1000,
        open: &CardWake.open?/2,
        receipt: &CardWake.receipt?/3,
        attempt: &CardWake.attempt/2,
        record: &CardWake.record/3,
        escalate: &CardWake.escalate/2,
        head: &head/1,
        command: &Topic.get_command/2,
        retry: &Topic.retry_command/2
      },
      o
    )
  end
end
