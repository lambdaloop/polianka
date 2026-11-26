defmodule Polianka.Session.Server.Delivery do
  @moduledoc "Message delivery for a session: steers, follow-ups, busy retries and waiters."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Harness.H
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Metrics
  alias Polianka.Session.Server.{Fanout, Msg, Persist, Resume, Retry}

  # R8: persisted before the ack and before it goes to the daemon.
  # J2: the transcript row comes with jcode's injection ack (soft_interrupt_injected), not now
  def steer_out(d, st, msg) do
    msg = unmark_steer(msg)
    msg = Msg.ensure_cmd_id(d, msg)
    d = Msg.inflight_add(d, [msg])
    Persist.write_state(d, st)
    cid = "steer-#{System.unique_integer([:positive])}"
    H.cast(d.conn, steer_req(d, msg, %{client_id: cid}))
    Map.put(d, :steers, Map.get(d, :steers, []) ++ [{cid, msg}])
  end

  # v2: jcode's accepted / injected / discarded acks are the command's result (Harness.Jcode.Acks)
  def ack_result(d, ev),
    do:
      (
        Acks.wake_ack(d, ev)
        d |> Acks.settle(ev) |> Fanout.publish(Acks.result(d, ev) || %{})
      )

  def send_req(d, msg),
    do:
      %{req: "send_message", session_id: d.jsid, content: Msg.wire_text(msg)}
      |> Msg.with_images(msg)
      |> Msg.with_reminder(msg)
      |> Msg.with_display()
      |> Acks.tag(msg, d)

  def steer_req(d, m, extra),
    do:
      Map.merge(
        %{req: "soft_interrupt", session_id: d.jsid, content: Msg.wire_text(m), urgent: steer_urgent?(m)},
        extra
      )
      |> Msg.with_images(m)
      |> Acks.tag(m, d)

  # H1: a human steer must not wait for the whole tool round: urgent makes jcode take it at the next
  # tool boundary (remaining tools of the round are skipped, the turn is not cancelled). System
  # notices (bg-task, resume) stay polite and join after the round.
  @doc false
  def steer_urgent?(%{"actor" => a}) when a in ["human", "lili"], do: true

  def steer_urgent?(_), do: false

  # After turn: the message waits for the running turn to end (the edge sends it with this marker)
  def after_turn?(%{"after_turn" => true}), do: true

  def after_turn?(_), do: false

  # jcode output seen within the live window: the foreign turn is still running now
  def foreign_live?(d), do: now() - (Map.get(d, :foreign_last) || 0) < foreign_live_ms()

  def foreign_live_ms, do: Polianka.Config.get(:test_session_foreign_live_ms)

  # Delivery trail of a person's message: one timestamped line per step (received, steered, queued,
  # sent, released, injected) so a slow delivery can be read from the log. Plain text is not traced.
  def dlog(d, event, msg, detail \\ "") do
    if traced?(msg) do
      extra = if detail == "", do: "", else: " " <> detail

      Logger.info(
        "delivery #{d.id} cmd=#{cmd_of(msg)} #{event}#{extra} at=#{DateTime.utc_now() |> DateTime.to_iso8601()}"
      )
    end

    d
  end

  def traced?(%{"actor" => a}) when a in ["human", "lili"], do: true
  def traced?(%{"cmd_id" => c}) when is_binary(c), do: true
  def traced?(_), do: false

  def cmd_of(%{"cmd_id" => c}) when is_binary(c), do: c
  def cmd_of(_), do: "-"

  def mark_steer(msg) when is_binary(msg), do: %{"text" => msg, "steer" => true}
  def mark_steer(msg) when is_map(msg), do: Map.put(msg, "steer", true)

  def unmark_steer(%{"steer" => true} = m),
    do:
      (
        m = Map.delete(m, "steer")
        if(map_size(m) == 1 and is_binary(m["text"]), do: m["text"], else: m)
      )

  def unmark_steer(m), do: m

  # reconnected onto a running turn: steers queued while connecting go into it now
  def flush_steers(d) do
    {steers, rest} = Enum.split_with(:queue.to_list(d.follow_ups), &match?(%{"steer" => true}, &1))

    if steers == [] do
      d
    else
      d = %{d | follow_ups: :queue.from_list(rest)}
      Enum.reduce(steers, d, &steer_out(&2, :working, &1)) |> queue_update()
    end
  end

  # D1/F2: jcode accepted the newest message we sent (sends are one at a time): it is delivered
  def accepted_ack(d) do
    case Map.get(d, :sent_reqs, %{}) do
      reqs when map_size(reqs) > 0 ->
        rid = reqs |> Map.keys() |> Enum.max()
        {msg, reqs} = Map.pop(reqs, rid)
        d |> Map.put(:sent_reqs, reqs) |> Msg.inflight_ack(msg)

      _ ->
        d
    end
  end

  def note_send(d, id, msg),
    do:
      Map.put(
        d,
        :sent_reqs,
        Map.put(Map.get(d, :sent_reqs, %{}), id, msg)
        |> Map.take(Enum.take(Enum.sort([id | Map.keys(Map.get(d, :sent_reqs, %{}))], :desc), 20))
      )

  def busy_rejected(rid, st, d) do
    {msg, reqs} = Map.pop(Map.get(d, :sent_reqs, %{}), rid)

    if msg == nil do
      :keep_state_and_data
    else
      Logger.info("session #{d.id}: jcode busy, message re-queued")
      Metrics.event(d.id, :send_busy_requeued, %{})

      d =
        case :queue.out(d.accept_q) do
          {{:value, from}, q} ->
            :gen_statem.reply(from, :ok)
            %{d | accept_q: q}

          {:empty, _} ->
            d
        end

      inflight = Map.get(d, :inflight, [])
      i = Enum.find_index(inflight, &(&1 == msg))
      d = if i, do: Map.put(d, :inflight, List.delete_at(inflight, i)), else: d
      # its transcript row is already written: the re-send must not add another
      again = if is_map(msg), do: Map.put(msg, "recovered", true), else: %{"text" => msg, "recovered" => true}
      d = %{d | follow_ups: :queue.in_r(again, d.follow_ups)} |> Map.put(:sent_reqs, reqs)

      unless Map.get(d, :busy_wait),
        do: Process.send_after(self(), :busy_retry, Polianka.Config.get(:session_busy_retry_ms))

      d = Map.put(d, :busy_wait, true)
      st = if st == :idle, do: :working, else: st
      Persist.write_state(d, st)
      {:next_state, st, d |> queue_update() |> mark_queued(st)}
    end
  end

  def send_steers(d, rest),
    do:
      for(
        m <- rest,
        cid = "steer-#{System.unique_integer([:positive])}",
        do:
          (
            H.cast(d.conn, steer_req(d, m, %{client_id: cid}))
            {cid, m}
          )
      )

  def kick_follow_up(d) do
    case :queue.out(dedup_follow_ups(d.follow_ups)) do
      {{:value, msg}, q} ->
        # persisted as in flight before sending: recovery dedups against the jcode history
        msg = Msg.ensure_cmd_id(d, msg)
        rest = Enum.map(:queue.to_list(q), &Msg.ensure_cmd_id(d, &1))
        d = dlog(%{d | follow_ups: :queue.new()}, "released", msg, "reason=queue released to jcode")
        d = Msg.inflight_add(d, [msg | rest])
        Persist.write_state(d, :working)

        d =
          case H.request(d.conn, send_req(d, msg)) do
            {:ok, id} -> note_send(d, id, msg)
            _ -> d
          end

        # J3 (TS flush): the first follow-up starts the turn, the rest join it as steers (their
        # transcript rows come with jcode's injection ack)
        st = send_steers(d, rest)
        d = Map.put(d, :held, nil)
        d = if st == [], do: d, else: queue_update(Map.put(d, :steers, Map.get(d, :steers, []) ++ st))
        # a re-sent recovered input already has its transcript row
        d =
          if is_map(msg) and msg["recovered"],
            do:
              d
              |> Map.put(
                :own_sent,
                Enum.take([Polianka.ContextRef.strip(Msg.msg_text(msg)) | Map.get(d, :own_sent, [])], 20)
              )
              |> Msg.bump_seq(),
            else: Msg.user_event(d, msg)

        {:next_state, :working, d}

      {:empty, _} ->
        Persist.write_state(d, :idle)
        {:next_state, :idle, d}
    end
  end

  # J10/B27: after a stopped turn the queue is held (listed, Send now or her next message sends it)
  # unless she sent something after the Stop
  def after_turn(d) do
    d = Map.put(d, :busy_wait, nil)
    d = if Map.get(d, :save_pending), do: Resume.mark_saved(d), else: d
    mark = d.stop_mark
    d = %{d | stop_mark: nil}

    case mark do
      nil ->
        kick_follow_up(d)

      mark ->
        n = :queue.len(d.follow_ups)

        if n > mark or n == 0 do
          kick_follow_up(Map.put(d, :held, nil))
        else
          d = Map.put(d, :held, "stopped")
          Persist.write_state(d, :idle)
          {:next_state, :idle, queue_update(d)}
        end
    end
  end

  # J2: steers jcode did not inject before the turn ended are cancelled there and become the next
  # follow-ups (TS JcodeSender.onTurnEnd)
  def demote_steers(d, %{"ev" => k}) when k in ~w(turn_done turn_failed turn_stopped) do
    case Map.get(d, :steers, []) do
      [] ->
        d

      st ->
        H.cast(d.conn, %{req: "cancel_soft_interrupts", session_id: d.jsid, client_ids: Enum.map(st, &elem(&1, 0))})
        q = Enum.reduce(Enum.reverse(st), d.follow_ups, fn {_, m}, q -> :queue.in_r(Acks.resend(d, m), q) end)
        queue_update(%{Map.put(d, :steers, []) | follow_ups: q})
    end
  end

  def demote_steers(d, _), do: d

  @doc false
  # The same input queued twice (a resent batch, a recovered input and its original, a steer demoted back) goes out
  # once: without this, a manager whose turns kept failing got one message holding dozens of copies of one batch.
  def dedup_follow_ups(q) do
    q
    |> :queue.to_list()
    |> Enum.uniq_by(&follow_up_key/1)
    |> :queue.from_list()
  end

  defp follow_up_key(m) do
    t = Msg.msg_text(m)

    # a manager batch is the same batch under any command id (`[mq_batch <id>]` closes its text)
    case is_binary(t) && Regex.run(~r/\[mq_batch ([^\]]+)\]\s*\z/, t) do
      [_, id] -> {:batch, id}
      _ -> cmd_or_text(m, t)
    end
  end

  defp cmd_or_text(%{"cmd_id" => c}, _t) when is_binary(c) and c != "", do: {:cmd, String.replace(c, ~r/~\d+$/, "")}
  defp cmd_or_text(_m, t), do: {:text, t}

  # J9: steering (awaiting injection) and follow-up (queued for the next turn) inputs
  def queue_update(d) do
    Fanout.fanout(
      d,
      %{
        "ev" => "queue_update",
        "id" => "#{d.jsid}:queue:#{System.unique_integer([:positive])}",
        "steering" => Enum.map(Map.get(d, :steers, []), fn {_, m} -> Msg.msg_text(m) end),
        "follow_up" => Enum.map(:queue.to_list(d.follow_ups), &Msg.msg_text/1)
      }
      |> then(&if(h = Map.get(d, :held), do: Map.put(&1, "held", h), else: &1))
    )
  end

  @doc false
  # why a message sent now would wait instead of starting a turn (nil: it starts one)
  def busy_why(st, d) do
    cond do
      Map.get(d, :busy_wait) ->
        "jcode reports the agent busy, e.g. a background swarm wait; retrying every #{div(Polianka.Config.get(:session_busy_retry_ms), 1000)} s"

      st == :idle and Map.get(d, :foreign_turn) == true ->
        "a turn jcode started itself is running (TUI prompt, swarm or background wake)"

      st == :idle ->
        nil

      st == :working ->
        "a turn is running; it gets the message when the turn ends"

      st == :waiting_ask ->
        "waiting for an answer to its question"

      st == :connecting ->
        "starting"

      st == :errored ->
        "errored: " <> Retry.short_reason(d.why)

      true ->
        to_string(st)
    end
  end

  # the session row says a message is waiting, and why
  def mark_queued(d, st) do
    case busy_why(st, d) do
      nil ->
        d

      why ->
        cur =
          case Map.get(d, :last_status) do
            {s, _} when is_binary(s) -> s
            _ -> if(st == :idle, do: "idle", else: "working")
          end

        sd = {cur, "queued: busy (#{why})"}
        if sd == Map.get(d, :last_status), do: d, else: Fanout.put_status(d, sd)
    end
  end

  def add_waiter(d, from), do: Map.update(d, :resume_waiters, [from], &[from | &1])

  def reply_waiters(d, r) do
    for w <- Map.get(d, :resume_waiters, []), do: :gen_statem.reply(w, r)
    Map.put(d, :resume_waiters, [])
  end
end
