defmodule Polianka.Records.PickHold do
  @moduledoc """
  Lane B follow-up: a prompt held for an unconfirmed model or effort pick (records mode new,
  `Polianka.Records.Settings` gate, or a connect hold the records runner has not answered) waits at most `pick_hold_ms` from when it was first held
  (per prompt; a newer pick does not restart it). A pick the harness keeps refusing
  never confirms, so after that the held prompts fail as not sent: a `failed` `command.result` per prompt (the
  bubble shows not sent, with Resend), a `failed` delivery log line, and the reason on the session's status line.
  The gate itself stays: the reconciler keeps retrying the pick, and a later confirmed pick lets new prompts out.

  Runs inside the session server (`Polianka.Session.Server`) on its data `d`.
  """
  require Logger

  alias Polianka.Metrics
  alias Polianka.Records.Settings
  alias Polianka.Session.Server.{Delivery, Fanout, Persist}

  @doc """
  Prompts are queued while idle: when the pick gate holds them (no connect model hold), each held prompt gets its own
  deadline, `pick_hold_ms` from when it was first seen held (`d.pick_held`, prompt => monotonic ms; a newer pick does
  not move it), and a `:pick_hold_check` is armed for the earliest one. Checks are idempotent. Returns `d`.
  """
  def arm(d) do
    if held?(d), do: d |> track() |> rearm(), else: Map.put(d, :pick_held, %{})
  end

  @doc """
  `:pick_hold_check` while idle: held prompts past their deadline fail while the pick is still gated, and the check is
  armed again for the next held prompt, so a hold never goes unbounded however many picks come in between.
  """
  def expired(d) do
    if held?(d) do
      d = track(d)
      now = now()
      {due, keep} = Enum.split_with(:queue.to_list(d.follow_ups), &(Map.fetch!(d.pick_held, &1) <= now))

      case due do
        [] ->
          {:keep_state, rearm(d)}

        _ ->
          d = %{Map.put(d, :pick_held, Map.drop(d.pick_held, due)) | follow_ups: :queue.from_list(keep)}
          {:keep_state, d} = fail_held(d, due, "model or effort pick not confirmed in " <> span(hold()))
          {:keep_state, rearm(d)}
      end
    else
      {:keep_state, Map.put(d, :pick_held, %{})}
    end
  end

  # held by the pick gate, or by a connect hold the records runner has not answered (it holds even while the
  # runner is down, `Settings.keep_hold?/2`): both are bounded here
  defp held?(d) do
    hold = Map.get(d, :model_hold)

    not :queue.is_empty(d.follow_ups) and
      ((hold == nil and Settings.gated?(d.id)) or Settings.connect_held?(d.id, hold))
  end

  # a deadline for each queued prompt not yet tracked; prompts that left the queue are forgotten
  defp track(d) do
    now = now()
    known = Map.get(d, :pick_held) || %{}

    held =
      Enum.reduce(:queue.to_list(d.follow_ups), %{}, fn m, acc ->
        Map.put_new(acc, m, Map.get(known, m, now + hold()))
      end)

    Map.put(d, :pick_held, held)
  end

  defp rearm(%{pick_held: held} = d) when map_size(held) > 0 do
    Process.send_after(self(), :pick_hold_check, max(Enum.min(Map.values(held)) - now(), 0))
    d
  end

  defp rearm(d), do: d

  defp hold, do: Polianka.Config.get(:pick_hold_ms)
  defp now, do: System.monotonic_time(:millisecond)

  defp span(ms) when rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp span(ms), do: "#{ms} ms"

  defp fail_held(d, msgs, why) do
    Logger.warning("session #{d.id}: #{length(msgs)} held prompts not sent: #{why}")
    Metrics.event(d.id, :pick_hold_expired, %{n: length(msgs)})
    Persist.write_state(d, :idle)
    d = Enum.reduce(msgs, d, &fail_one(&1, &2, why))

    cur =
      case Map.get(d, :last_status) do
        {s, _} when is_binary(s) -> s
        _ -> "idle"
      end

    {:keep_state, d |> Delivery.queue_update() |> Fanout.put_status({cur, "not sent: " <> why})}
  end

  defp fail_one(m, d, why) do
    d = Delivery.dlog(d, "failed", m, why)

    case Delivery.cmd_of(m) do
      "-" -> d
      cmd -> Fanout.publish(d, failed_result(d, cmd, why))
    end
  end

  # the `command.result` shape of `Polianka.Harness.Jcode.Acks` (state failed)
  defp failed_result(d, cmd, why) do
    c = String.replace(cmd, ~r/~\d+$/, "")

    %{
      "ev" => "command.result",
      "id" => "#{c}:result:failed",
      "cmd_id" => c,
      "state" => "failed",
      "reason" => "pick_unconfirmed: " <> why,
      "retryable" => true,
      "node" => d.id
    }
  end
end
