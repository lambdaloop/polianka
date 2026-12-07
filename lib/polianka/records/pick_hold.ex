defmodule Polianka.Records.PickHold do
  @moduledoc """
  Lane B follow-up: a prompt held for an unconfirmed model or effort pick (records mode new,
  `Polianka.Records.Settings` gate) waits at most `pick_hold_ms` from the gate. A pick the harness keeps refusing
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
  Prompts are queued while idle: when the pick gate holds them (no connect model hold), send `:pick_hold_check` to
  the session server for when `pick_hold_ms` from the gate is up. Checks are idempotent. Returns `d`.
  """
  def arm(d) do
    with nil <- Map.get(d, :model_hold),
         false <- :queue.is_empty(d.follow_ups),
         age when is_integer(age) <- Settings.gate_age(d.id) do
      Process.send_after(self(), :pick_hold_check, max(Polianka.Config.get(:pick_hold_ms) - age, 0))
    end

    d
  end

  @doc "`:pick_hold_check` while idle: if the hold ran out and the pick is still gated, the held prompts fail."
  def expired(d) do
    hold = Polianka.Config.get(:pick_hold_ms)
    age = Settings.gate_age(d.id)

    if is_integer(age) and age >= hold and Map.get(d, :model_hold) == nil and not :queue.is_empty(d.follow_ups) and
         Settings.gated?(d.id),
       do: fail_held(d, "model or effort pick not confirmed in " <> span(hold)),
       else: :keep_state_and_data
  end

  defp span(ms) when rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp span(ms), do: "#{ms} ms"

  defp fail_held(d, why) do
    msgs = :queue.to_list(d.follow_ups)
    Logger.warning("session #{d.id}: #{length(msgs)} held prompts not sent: #{why}")
    Metrics.event(d.id, :pick_hold_expired, %{n: length(msgs)})
    d = %{d | follow_ups: :queue.new()}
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
