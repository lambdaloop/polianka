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

  @doc "True when the daemon granted `call_ids_v2` (call ids unique across daemon restarts)."
  def call_ids_v2?(d), do: "call_ids_v2" in Map.get(d, :harness_granted, [])

  @doc "Remember the newest `event_seq` seen (v2 only), the `resume_after` of the next attach."
  def seq(d, %{"seq" => s}) when is_integer(s) do
    if v2?(d) and s > Map.get(d, :jcode_seq, 0), do: Map.put(d, :jcode_seq, s), else: d
  end
  def seq(d, _), do: d

  @doc "The `wake_ack` frame for a `wake_requested` frame, when the daemon gave it a wake id and v2 is on."
  def wake_ack(d, %{"wake_id" => w}) when is_binary(w) do
    if v2?(d), do: %{req: "wake_ack", session_id: d.jsid, wake_id: w}
  end
  def wake_ack(_d, _f), do: nil
end
