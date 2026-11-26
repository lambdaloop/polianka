defmodule Polianka.Harness.Jcode.Acks do
  @moduledoc """
  The v2 delivery branch (`msg_ids`): the command id is the `client_msg_id` jcode dedupes on, and jcode's
  `message_accepted` / `message_injected` / `message_discarded` frames become `command.result` events.

  | jcode frame | command.result state |
  |---|---|
  | `message_accepted{client_msg_id, disposition}` | `accepted` (reason = disposition) |
  | `message_accepted{.., duplicate: true}` | none (idempotent) |
  | `message_injected{client_msg_id, turn_id}` | `delivered` |
  | `message_discarded{client_msg_id, reason}` | `failed` with reason, `retryable` only for `session_closed` |

  A frame without a `client_msg_id`, or a connection on the legacy branch, produces nothing.
  """

  @doc "True when the connection runs the v2 delivery branch (`d` is the session state map)."
  def v2?(d), do: Map.get(d, :harness_branch) == :v2

  @doc "Add `client_msg_id` (the command id) to a send_message / soft_interrupt request on the v2 branch."
  def tag(req, %{"cmd_id" => c}, d) when is_binary(c) and c != "" do
    if v2?(d), do: Map.put(req, :client_msg_id, c), else: req
  end
  def tag(req, _msg, _d), do: req

  @doc "The `command.result` event (a map for `publish/2`) for a jcode frame, or nil."
  def result(d, %{"ev" => "message_accepted", "client_msg_id" => c} = f) when is_binary(c) do
    if v2?(d) and f["duplicate"] != true, do: event(d, c, "accepted", f["disposition"], %{"disposition" => f["disposition"]})
  end
  def result(d, %{"ev" => "message_injected", "client_msg_id" => c} = f) when is_binary(c) do
    if v2?(d), do: event(d, c, "delivered", nil, %{"turn_id" => f["turn_id"]})
  end
  def result(d, %{"ev" => "message_discarded", "client_msg_id" => c} = f) when is_binary(c) do
    if v2?(d), do: event(d, c, "failed", f["reason"], %{"retryable" => f["reason"] == "session_closed"})
  end
  def result(_d, _f), do: nil

  defp event(d, cmd, state, reason, extra) do
    p = Map.merge(%{"cmd_id" => cmd, "state" => state, "reason" => reason, "node" => d.id}, extra)
    Map.merge(p, %{"ev" => "command.result", "id" => "#{cmd}:result:#{state}"})
  end

  @doc "Record the branch a handshake `info` selects (`:legacy` when it carries none); re-read on every connect."
  def connected(d, info) do
    d |> Map.put(:harness_branch, Map.get(info, :branch, :legacy)) |> Map.put(:harness_granted, Map.get(info, :granted, []))
  end

  @doc """
  On v2 the unacked list (`inflight`) is settled by id: `message_injected` or `message_discarded` drops the command;
  a `session_closed` discard puts it back first in the queue (resent with the same id). No history matching.
  """
  def settle(d, %{"ev" => e, "client_msg_id" => c} = f) when e in ["message_injected", "message_discarded"] and is_binary(c) do
    case v2?(d) && Enum.split_with(Map.get(d, :inflight, []), &(not match?(%{"cmd_id" => ^c}, &1))) do
      {keep, [m | _]} ->
        d = Map.put(d, :inflight, keep)
        if f["reason"] == "session_closed", do: %{d | follow_ups: :queue.in_r(m, d.follow_ups)}, else: d
      _ -> d
    end
  end
  def settle(d, _f), do: d

  @doc "True when the daemon granted `call_ids_v2` (call ids unique across daemon restarts)."
  def call_ids_v2?(d), do: "call_ids_v2" in Map.get(d, :harness_granted, [])

  @doc "Remember the newest `event_seq` seen (v2 only), the `resume_after` of the next attach."
  def seq(d, %{"seq" => s}) when is_integer(s) do
    if v2?(d) and s > Map.get(d, :jcode_seq, 0), do: Map.put(d, :jcode_seq, s), else: d
  end
  def seq(d, _), do: d

  @doc "Call-key epoch: none needed once `call_ids_v2` is granted (ids are unique across daemon restarts)."
  def epoch(d), do: if(call_ids_v2?(d), do: "v2")

  @doc "Frames that only prove liveness (`tool_progress`) and are not fanned out."
  def quiet?(%{"ev" => "tool_progress"}), do: true
  def quiet?(_), do: false

  @doc "Track a passing frame: newest `event_seq`; `resync_required` drops the cursor (next attach is full)."
  def track(d, %{"ev" => "resync_required"} = f) do
    require Logger
    Logger.warning("session #{d.id}: jcode needs a resync (latest_seq=#{inspect(f["latest_seq"])}); full history on the next attach")
    Map.delete(d, :jcode_seq)
  end
  def track(d, %{"ev" => "ready", "daemon_epoch" => e}) when is_binary(e), do: Map.put(d, :daemon_epoch, e)
  def track(d, f), do: seq(d, f)

  @doc """
  The follow-up a `wake_requested` frame queues. On v2 with a `wake_id` it is the wake command with idem
  `wake:<wake_id>` (sent as that `client_msg_id`); otherwise the bare notification text.
  """
  def wake_msg(d, %{"wake_id" => w} = f) when is_binary(w) do
    if v2?(d), do: %{"text" => f["notification"] || "", "actor" => "system", "cmd_id" => "wake:" <> w}, else: f["notification"] || ""
  end
  def wake_msg(_d, f), do: f["notification"] || ""

  @doc "True when this wake's command is already queued (a repeated `wake_requested`)."
  def wake_queued?(d, %{"wake_id" => w}) when is_binary(w), do: Enum.any?(:queue.to_list(d.follow_ups), &match?(%{"cmd_id" => "wake:" <> ^w}, &1))
  def wake_queued?(_d, _f), do: false

  @doc "The `wake_ack` frame once the wake command is delivered (injected, or a duplicate jcode already delivered)."
  def wake_frame(d, %{"client_msg_id" => "wake:" <> w} = f) when w != "" do
    if v2?(d) and (f["ev"] == "message_injected" or f["duplicate"] == true), do: %{req: "wake_ack", session_id: d.jsid, wake_id: w}
  end
  def wake_frame(_d, _f), do: nil

  @doc "Send the `wake_ack` (if the frame delivered a wake command) on the session's connection."
  def wake_ack(d, f) do
    if frame = wake_frame(d, f), do: Polianka.Jcode.Conn.cast(d.conn, frame)
    :ok
  end
end
