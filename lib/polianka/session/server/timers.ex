defmodule Polianka.Session.Server.Timers do
  @moduledoc "Named gen_statem timeouts of a session: binary check, connect stall, retries, stall and continue."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Metrics
  alias Polianka.Session.Budget
  alias Polianka.Session.Server.{Connect, Delivery, Fanout, History, Lifecycle, Persist, Turns}

  @continue_text "[polianka] Your context was compacted while you were working and your turn stopped with nothing to resume it. Continue your task from where you left off: re-read your report outline and the ledger refresh above; verify the current state before repeating any side effect."

  def state_timeout(:connect_deadline, :connecting, d), do: Lifecycle.connect_deadline(d)

  def timeout(:bin_check, :check, st, d), do: bin_check(st, d)
  def timeout(:connect_stall, :stall, :connecting, d), do: Lifecycle.connect_stall(d)
  def timeout(:connect_stall, :stall, _st, _d), do: :keep_state_and_data
  def timeout(:resume_wait, :expire, _st, d), do: {:keep_state, Delivery.reply_waiters(d, {:ok, :starting})}
  def timeout(:errored_retry, :retry, st, d), do: errored_retry(st, d)
  def timeout(:foreign_stale, :check, st, d), do: foreign_stale(st, d)
  def timeout(:steer_settle, :check, st, d), do: steer_settle(st, d)
  def timeout(:model_hold, ref, st, d), do: model_hold_expired(ref, st, d)
  def timeout(:stall, _, st, d), do: stall(st, d)
  def timeout(:continue, seq, st, d), do: continue(seq, st, d)

  # ------------------------------------------------------------ binary swap (§8)

  defp bin_check(:idle, d), do: Connect.maybe_swap(d, [{{:timeout, :bin_check}, d.bin_check_ms, :check}])
  defp bin_check(_st, _d), do: :keep_state_and_data

  defp errored_retry(:errored, d) do
    Budget.reset(d.id)
    d = d |> Map.put(:errored_attempts, Map.get(d, :errored_attempts, 0) + 1) |> Map.put(:next_attempt_at, nil)
    d = %{d | daemon_fails: 0, why: nil}
    Persist.write_state(d)
    Metrics.event(d.id, :errored_retry, %{attempt: d.errored_attempts})
    {:next_state, :connecting, d}
  end

  defp errored_retry(_st, _d), do: :keep_state_and_data

  defp foreign_stale(:idle, d) do
    cond do
      Map.get(d, :foreign_turn) != true or :queue.is_empty(d.follow_ups) ->
        :keep_state_and_data

      History.foreign_stale?(d) ->
        Logger.info("session #{d.id}: foreign turn quiet for #{History.foreign_stale_ms()} ms, sending the queue")
        Delivery.kick_follow_up(Map.put(d, :foreign_turn, false))

      true ->
        {:keep_state_and_data, [History.foreign_check(d)]}
    end
  end

  defp foreign_stale(_st, _d), do: :keep_state_and_data

  defp model_hold_expired(ref, st, d) do
    # records lane B (switch "new"): no turn before seen names the wanted settings for this connect
    if Map.get(d, :model_hold) == ref and Polianka.Records.Settings.keep_hold?(d.id, ref),
      do: {:keep_state_and_data, [{{:timeout, :model_hold}, Polianka.Config.get(:model_hold_ms), ref}]},
      else: old_model_hold_expired(ref, st, d)
  end

  defp old_model_hold_expired(ref, st, d) do
    if Map.get(d, :model_hold) == ref,
      do:
        Logger.warning(
          "session #{d.id}: model and effort not confirmed #{Polianka.Config.get(:model_hold_ms)} ms after the connect, sending the queue"
        )

    Delivery.release_model_hold(ref, st, d)
  end

  # E2: jcode answers a steer cancel at once, so this runs only when that answer never came (link lost, jcode stuck).
  # The queue goes on; the listed steers stay until jcode settles them, so none is sent twice.
  defp steer_settle(st, d) do
    if Delivery.steer_hold?(d) do
      n = length(Map.get(d, :steers, []))

      Logger.warning(
        "session #{d.id}: #{n} steer(s) not settled by jcode in #{Delivery.steer_settle_ms()} ms, sending the queue"
      )

      Delivery.resume_held(Map.put(d, :steer_hold, false), st)
    else
      :keep_state_and_data
    end
  end

  # No frame from jcode for the stall time (stall_ms/0) during a turn: the stream is flagged stalled
  # (live stream_stalled event, info stalled: true) until the next frame
  defp stall(:working, d) do
    Logger.warning("session #{d.id}: no frame from jcode for #{Turns.stall_ms()} ms during a turn")
    Metrics.event(d.id, :stream_stalled, %{})
    {:keep_state, d |> Map.put(:stalled, true) |> Fanout.fanout(%{"ev" => "stream_stalled", "ms" => Turns.stall_ms()})}
  end

  defp stall(_st, _d), do: :keep_state_and_data

  # B6/C16: a compaction during a turn, then the turn failed and nothing carried on (no new turn
  # within :test_session_continue_ms): queue one continue message, at most 3 per hour
  defp continue(seq, st, d) when st in [:idle, :working] do
    recent = for t <- Map.get(d, :continuations, []), now() - t < 3_600_000, do: t

    cond do
      Map.get(d, :turn_seq, 0) != seq or Map.get(d, :last_outcome) != "turn_failed" ->
        :keep_state_and_data

      not :queue.is_empty(d.follow_ups) or :queue.len(d.accept_q) > 0 ->
        :keep_state_and_data

      length(recent) >= 3 ->
        Logger.warning("session #{d.id}: stopped after compaction 3 times in an hour, not continuing again")
        :keep_state_and_data

      true ->
        queue_continue(d, recent)
    end
  end

  defp continue(_seq, _st, _d), do: :keep_state_and_data

  defp queue_continue(d, recent) do
    Logger.info("session #{d.id}: compaction interrupted the turn and nothing continued, queuing a continue")
    Metrics.event(d.id, :compaction_continue, %{})
    d = d |> Map.put(:continuations, [now() | recent]) |> Map.put(:compaction_seq, nil)
    msg = %{"text" => @continue_text, "actor" => "system", "kind" => "polianka.continue"}
    Delivery.kick_follow_up(%{d | follow_ups: :queue.in_r(msg, d.follow_ups)})
  end
end
