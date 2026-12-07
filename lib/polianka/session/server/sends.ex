defmodule Polianka.Session.Server.Sends do
  @moduledoc "Calls that put a message into a session: send_message, steer, send_now and clear_queue."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Harness.H
  alias Polianka.Metrics
  alias Polianka.Session.Server.{Data, Delivery, History, Msg, Persist, Retry, Turns}

  # H16: hub command ids already taken (a retried delivery is acked, not sent again); persisted (same cap, `Data`)
  @seen_cmds_max Data.seen_cmds_max()

  # an errored session reconnects on a message at most this often (see errored_send/3)
  @wake_every_ms 60_000

  # a hub command id not claimed yet (the v2 harness branch dedups on its own)
  defguardp claimable(c, msg, d)
            when is_binary(c) and not is_map_key(msg, "claimed") and
                   not (:erlang.map_get(:harness_branch, d) == :v2)

  # ------------------------------------------------------------ send_message

  def send_message(from, %{"cmd_id" => c} = msg, st, d) when claimable(c, msg, d), do: claim_send(from, c, msg, st, d)
  def send_message(from, text, :errored, d), do: errored_send(from, text, d)

  def send_message(from, text, st, d) when st in [:connecting, :working, :waiting_ask],
    do: queue_send(from, text, st, d)

  # E2: while jcode has not settled the steers of the last turn, a new message waits behind the queue
  def send_message(from, text, :idle, d) when is_map_key(d, :steer_hold) and :erlang.map_get(:steer_hold, d) == true,
    do: queue_send(from, text, :idle, d)

  # after a connect, until the edge has set the row's model and effort (Delivery.model_hold?/1)
  def send_message(from, text, :idle, d) when is_map_key(d, :model_hold) and :erlang.map_get(:model_hold, d) != nil,
    do: queue_send(from, text, :idle, d)

  # records mode new: a model / effort pick not yet confirmed holds the prompt too (Delivery.model_hold?/1)
  def send_message(from, text, :idle, d) do
    if Delivery.model_hold?(d), do: queue_send(from, text, :idle, d), else: idle_route(from, text, d)
  end

  defp idle_route(from, text, d) when :erlang.map_get(:foreign_turn, d) == true, do: foreign_send(from, text, d)
  defp idle_route(from, msg, d) when d.follow_ups != {[], []}, do: flush_send(from, msg, d)
  defp idle_route(from, msg, d), do: idle_send(from, msg, d)

  # J6 (TS JcodeQueue.claim): a hub command id is taken once; a re-sent command (its host died
  # before answering) is acknowledged and not sent again. The ids survive restarts (state file).
  defp claim_send(from, c, msg, st, d) do
    seen = Map.get(d, :seen_cmds, [])

    if c in seen do
      Logger.info("session #{d.id}: duplicate send #{c}: already taken")
      {:keep_state_and_data, [{:reply, from, :ok}]}
    else
      d = Map.put(d, :seen_cmds, Enum.take(seen ++ [c], -@seen_cmds_max))
      d = Delivery.dlog(d, "received", msg, "state=#{st}")
      send_message(from, Map.put(msg, "claimed", true), st, d)
    end
  end

  # errored (daemon down, attach failed): the message waits in the persisted queue and goes out when
  # the errored_retry or a resume reconnects; refusing it lost accepted messages
  # H2: a message from a person (or another session) is a reason to try now, not after the retry timer
  # (30 s up to 30 min): the daemon is relaunched at once with a fresh budget. A permanent cause
  # (missing binary, bad cwd, lost adopted session) stays parked; system notices wait for the timer.
  # A wake retries at most once per @wake_every_ms and does not reset the backoff: a daemon the person stopped
  # was otherwise reconnected every few seconds forever by the topic's own outbox retries.
  defp errored_send(from, text, d) do
    d = %{d | follow_ups: :queue.in(text, d.follow_ups)}
    now = System.monotonic_time(:millisecond)
    # a person's message always tries (they may have just started jcode again); automatic sends are rate limited
    last = Map.get(d, :last_wake_at)
    recent? = not human?(text) and is_integer(last) and now - last < @wake_every_ms

    if History.system_msg?(text) or recent? or match?({:stop, _}, Retry.retry_plan(d)) do
      Persist.write_state(d, :errored)
      {:keep_state, Delivery.queue_update(d), [{:reply, from, :ok}]}
    else
      Logger.info("session #{d.id}: message while errored (#{Retry.short_reason(d.why)}): reconnecting now")
      Metrics.event(d.id, :errored_wake, %{})
      d = d |> Map.put(:last_wake_at, now) |> Map.put(:daemon_fails, 0)
      Persist.write_state(d, :connecting)
      {:next_state, :connecting, Delivery.queue_update(d), [{:reply, from, :ok}, {{:timeout, :errored_retry}, :cancel}]}
    end
  end

  defp human?(%{"actor" => "human"}), do: true
  defp human?(_), do: false

  defp queue_send(from, text, st, d) do
    d = %{d | follow_ups: :queue.in(text, d.follow_ups)}
    Persist.write_state(d, st)
    d = if st == :idle, do: Polianka.Records.PickHold.arm(d), else: d
    {:keep_state, d |> Delivery.queue_update() |> Delivery.mark_queued(st), [{:reply, from, :ok}]}
  end

  # a turn jcode started itself (TUI prompt, swarm/background wake) is running: queue, never collide.
  # A foreign turn that went quiet (no turn_done after a background swarm wait, say) holds nothing:
  # the message goes out and starts a turn.
  defp foreign_send(from, text, d) do
    cond do
      History.foreign_stale?(d) ->
        Logger.info("session #{d.id}: foreign turn quiet for #{History.foreign_stale_ms()} ms, sending")
        send_message(from, text, :idle, Map.put(d, :foreign_turn, false))

      # a background notice, or a message the person chose for After turn, waits for the foreign turn to end
      not H.steer_urgent?(text) or Delivery.after_turn?(text) ->
        d =
          Delivery.dlog(%{d | follow_ups: :queue.in(text, d.follow_ups)}, "queued", text, "reason=foreign turn running")

        Persist.write_state(d, :idle)
        # nothing else wakes the queue if the foreign turn ends without a turn_done: re-check when it goes stale
        {:keep_state, d |> Delivery.queue_update() |> Delivery.mark_queued(:idle),
         [{:reply, from, :ok}, History.foreign_check(d)]}

      # jcode printed output in the last few seconds: it is running a turn we did not start, so a
      # person's message joins it as a steer (urgent: next tool boundary), not a turn of its own
      Delivery.foreign_live?(d) ->
        d = Delivery.dlog(d, "steered", text, "reason=foreign turn running")

        {:keep_state, d |> Delivery.steer_out(:idle, text) |> Delivery.queue_update(),
         [{:reply, from, :ok}, History.foreign_check(d)]}

      # the foreign turn went quiet without turn_done: a person's message does not wait for the stale
      # timer. It is sent now: jcode starts a turn, or refuses while busy and the hub retries it
      true ->
        send_message(from, text, :idle, Map.put(d, :foreign_turn, false))
    end
  end

  # J10: follow-ups held after a Stop go first, this message joins them (TS send: flush, then send)
  defp flush_send(from, msg, d) do
    d = %{d | follow_ups: :queue.in(msg, d.follow_ups), held: nil}
    {:next_state, ns, d} = Delivery.kick_follow_up(d)
    {:next_state, ns, d, [{:reply, from, :ok}]}
  end

  defp idle_send(from, msg, d) do
    msg = Msg.ensure_cmd_id(d, msg)
    # R8: persisted as in flight before it leaves; recovery dedups it against the jcode history
    d1 = Msg.inflight_add(d, [msg])
    Persist.write_state(d1, :working)

    case H.send(d, msg) do
      {:ok, id} ->
        d = Msg.user_event(%{Delivery.note_send(d1, id, msg) | accept_q: :queue.in(from, d1.accept_q)}, msg)
        d = Delivery.dlog(d, "sent", msg, "reason=idle, turn starts")
        {:next_state, :working, d, Turns.stall_timer(:working)}

      {:error, e} ->
        Persist.write_state(d, :idle)
        {:keep_state_and_data, [{:reply, from, {:error, e}}]}
    end
  end

  # ------------------------------------------------------------ steer

  # a steer carrying a hub command id is taken once, like a send (a retried delivery is not doubled)
  def steer(from, %{"cmd_id" => c} = msg, st, d) when claimable(c, msg, d), do: claim_steer(from, c, msg, st, d)
  def steer(from, msg, st, d) when st in [:working, :waiting_ask], do: steer_running(from, msg, st, d)
  # connecting (reconnect after a relaunch): queued, marked, so a turn found running gets it as a steer
  def steer(from, msg, :connecting, d), do: send_message(from, Delivery.mark_steer(msg), :connecting, d)
  def steer(from, msg, st, d), do: send_message(from, msg, st, d)

  defp claim_steer(from, c, msg, st, d) do
    seen = Map.get(d, :seen_cmds, [])

    if c in seen do
      Logger.info("session #{d.id}: duplicate steer #{c}: already taken")
      {:keep_state_and_data, [{:reply, from, :ok}]}
    else
      steer(from, Map.put(msg, "claimed", true), st, Map.put(d, :seen_cmds, Enum.take(seen ++ [c], -@seen_cmds_max)))
    end
  end

  defp steer_running(from, msg, st, d) do
    d = Delivery.dlog(d, "steered", msg, "state=#{st}")
    d = Delivery.steer_out(d, st, msg)
    {:keep_state, Delivery.queue_update(d), [{:reply, from, :ok}]}
  end

  # ------------------------------------------------------------ send_now / clear_queue

  def send_now(from, st, d) when st in [:working, :waiting_ask, :idle], do: send_queued(from, st, d)
  def send_now(from, st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, {:not_connected, st}}}]}

  defp send_queued(from, st, d) do
    msgs = :queue.to_list(d.follow_ups)
    n = length(msgs)

    cond do
      n == 0 ->
        {:keep_state_and_data, [{:reply, from, {:ok, %{sent: false, count: 0, reason: "nothing queued"}}}]}

      Delivery.steer_hold?(d) ->
        {:keep_state_and_data, [{:reply, from, {:ok, %{sent: false, count: n, reason: "steers pending"}}}]}

      Delivery.model_hold?(d) ->
        {:keep_state_and_data, [{:reply, from, {:ok, %{sent: false, count: n, reason: "model being set"}}}]}

      st == :idle ->
        {:next_state, ns, d2} = Delivery.kick_follow_up(d)
        {:next_state, ns, d2, [{:reply, from, {:ok, %{sent: true, count: n}}}]}

      true ->
        steer_all(from, st, d, msgs, n)
    end
  end

  # persisted as in flight before sending: recovery dedups against the jcode history
  defp steer_all(from, st, d, msgs, n) do
    msgs = Enum.map(msgs, &Msg.ensure_cmd_id(d, &1))
    d = Msg.inflight_add(%{d | follow_ups: :queue.new()}, msgs)
    Persist.write_state(d, st)

    d =
      Enum.reduce(msgs, d, fn m, acc ->
        H.steer(acc, m, %{urgent: true})
        Msg.user_event(acc, m)
      end)

    H.background_tool(d)
    d = d |> Map.put(:send_now_at, now()) |> Delivery.queue_update()
    {:keep_state, d, [{:reply, from, {:ok, %{sent: true, count: n}}}]}
  end

  def clear_queue(from, st, d) do
    n = :queue.len(d.follow_ups)
    d = %{d | follow_ups: :queue.new()}
    if n > 0, do: Persist.write_state(d, st)
    {:keep_state, if(n > 0, do: Delivery.queue_update(d), else: d), [{:reply, from, {:ok, n}}]}
  end
end
