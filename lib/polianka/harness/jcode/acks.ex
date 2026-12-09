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
  alias Polianka.Harness.Jcode.Hello
  alias Polianka.Jcode.Conn

  def v2?(d), do: Map.get(d, :harness_branch) == :v2

  @doc "Add `client_msg_id` (the command id) to a send_message / soft_interrupt request on the v2 branch."
  def tag(req, %{"cmd_id" => c} = msg, d) when is_binary(c) and c != "" do
    if v2?(d), do: Map.put(req, :client_msg_id, wire_id(c, msg)), else: req
  end

  def tag(req, _msg, _d), do: req

  # a steer jcode did not inject before its turn ended is resent as a message: the daemon remembers the steer's
  # id and would answer the resend as a duplicate that never starts a turn, so each resend goes out under its own
  # wire id (`<cmd>~<n>`), and the acks for it are read back as the command's
  defp wire_id(c, %{"resend" => n}) when is_integer(n) and n > 0, do: "#{c}~#{n}"
  defp wire_id(c, _msg), do: c

  @doc """
  The `client_id` of a steer. jcode registers, accepts and injects a steer under its `client_id` when it has one, so on
  v2 the command's wire id is used: the acks then carry the command id and settle it. Else a fresh `steer-N`.
  """
  def steer_id(d, %{"cmd_id" => c} = msg) when is_binary(c) and c != "" do
    if v2?(d), do: wire_id(c, msg), else: fresh_steer_id()
  end

  def steer_id(_d, _msg), do: fresh_steer_id()

  # random, not System.unique_integer: that counter restarts with the BEAM and the event ids are global
  defp fresh_steer_id, do: "steer-" <> Base.encode16(:crypto.strong_rand_bytes(9), case: :lower)

  @doc "Mark a message about to be sent again after its steer went uninjected: it gets a fresh wire id on v2."
  # (the daemon's `accepted` mark goes: the resend is a new message to it)
  def resend(d, %{"cmd_id" => c} = msg) when is_binary(c) and c != "",
    do: if(v2?(d), do: msg |> Map.drop(["accepted", "accepted_at"]) |> Map.update("resend", 1, &(&1 + 1)), else: msg)

  def resend(_d, msg), do: msg

  @doc """
  Mark a message the daemon accepted before a relaunch to be sent again under its own wire id (v2): the daemon answers
  a duplicate if it still remembers the id, and accepts the input once if it does not. No resend counter moves.
  """
  def redeliver(d, %{"cmd_id" => c} = msg) when is_binary(c) and c != "",
    do: if(v2?(d), do: Map.drop(msg, ["accepted", "accepted_at"]), else: msg)

  def redeliver(_d, msg), do: msg

  defp cmd_id(c), do: String.replace(c, ~r/~\d+$/, "")

  @doc "The `command.result` event (a map for `publish/2`) for a jcode frame, or nil."
  def result(d, %{"ev" => "message_accepted", "client_msg_id" => w} = f) when is_binary(w) do
    c = cmd_id(w)

    if v2?(d) and f["duplicate"] != true,
      do: event(d, c, "accepted", f["disposition"], %{"disposition" => f["disposition"]})
  end

  def result(d, %{"ev" => "message_injected", "client_msg_id" => w} = f) when is_binary(w) do
    c = cmd_id(w)
    if v2?(d), do: event(d, c, "delivered", nil, %{"turn_id" => f["turn_id"]})
  end

  def result(d, %{"ev" => "message_discarded", "client_msg_id" => w} = f) when is_binary(w) do
    c = cmd_id(w)
    if v2?(d), do: event(d, c, "failed", f["reason"], %{"retryable" => f["reason"] == "session_closed"})
  end

  def result(_d, _f), do: nil

  @doc "The `command.result` event (state `expired`) for an accepted input too old to send again after a relaunch: its bubble shows expired, with Resend."
  def expired(d, cmd) when is_binary(cmd) and cmd != "", do: event(d, cmd_id(cmd), "expired", "not_resent", %{})

  defp event(d, cmd, state, reason, extra) do
    p = Map.merge(%{"cmd_id" => cmd, "state" => state, "reason" => reason, "node" => d.id}, extra)
    Map.merge(p, %{"ev" => "command.result", "id" => "#{cmd}:result:#{state}"})
  end

  @doc "Record the branch a handshake `info` selects (`:legacy` when it carries none); re-read on every connect."
  def connected(d, info) do
    d
    |> Map.put(:harness_branch, Map.get(info, :branch, :legacy))
    |> Map.put(:harness_granted, Map.get(info, :granted, []))
  end

  @doc """
  On v2 the unacked list (`inflight`) is settled by id: `message_injected` or `message_discarded` drops the command;
  a `session_closed` discard puts it back first in the queue under a fresh wire id (`<cmd>~<n>`): the daemon keeps the
  ids it accepted, so the same id would be answered as a duplicate and the input lost. No history matching.
  """
  def settle(d, %{"ev" => e, "client_msg_id" => w} = f)
      when e in ["message_injected", "message_discarded"] and is_binary(w) do
    c = cmd_id(w)

    case v2?(d) && Enum.split_with(Map.get(d, :inflight, []), &(not match?(%{"cmd_id" => ^c}, &1))) do
      {keep, [m | _]} ->
        d = Map.put(d, :inflight, keep)
        if f["reason"] == "session_closed", do: %{d | follow_ups: :queue.in_r(resend(d, m), d.follow_ups)}, else: d

      _ ->
        d
    end
  end

  # the daemon took the message (a duplicate answer means it had it already): it owns it from here, so a reconnect
  # of the same daemon must not send it again (`Msg.requeue_inputs/2`), and the turn that follows its turn
  # (`Turns.track_turn_end/3`, one turn later) drops it. A `session_closed` discard still finds and requeues it.
  # A `duplicate: true` answer says the daemon held the id before this send (we never saw its first accepted frame):
  # it counts as accepted too, so a later `session_closed` discard still finds it; an entry already marked keeps
  # its first mark (and its age), and `Msg.requeue_inputs/3` lets an old one go after a relaunch.
  def settle(d, %{"ev" => "message_accepted", "client_msg_id" => w}) when is_binary(w),
    do: if(v2?(d), do: accepted(d, cmd_id(w)), else: d)

  def settle(d, _f), do: d

  defp accepted(d, c) do
    seq = Map.get(d, :turns, 0)
    at = System.system_time(:millisecond)

    mark = fn
      %{"cmd_id" => ^c} = m -> m |> Map.put_new("accepted", seq) |> Map.put_new("accepted_at", at)
      m -> m
    end

    Map.update(d, :inflight, [], fn l -> Enum.map(l, mark) end)
  end

  @doc "True when the daemon granted `call_ids_v2` (call ids unique across daemon restarts)."
  def call_ids_v2?(d), do: "call_ids_v2" in Map.get(d, :harness_granted, [])

  @doc "Remember the newest `event_seq` seen (v2 only), the `resume_after` of the next attach."
  def seq(d, %{"seq" => s}) when is_integer(s) do
    if v2?(d) and s > (Map.get(d, :jcode_seq) || 0), do: Map.put(d, :jcode_seq, s), else: d
  end

  def seq(d, _), do: d

  @doc "Call-key epoch: none needed once `call_ids_v2` is granted (ids are unique across daemon restarts)."
  def epoch(d), do: if(call_ids_v2?(d), do: "v2")

  @doc "What the state file keeps of the harness cursor: the newest `event_seq` and the daemon epoch."
  def persist(d), do: %{"seq" => Map.get(d, :jcode_seq), "epoch" => Map.get(d, :daemon_epoch)}

  @doc "Restore the persisted cursor (`resume_after` of the first attach after a core restart)."
  def restore(d, %{} = h) do
    d = if is_integer(h["seq"]), do: Map.put(d, :jcode_seq, h["seq"]), else: d
    if is_binary(h["epoch"]), do: Map.put(d, :daemon_epoch, h["epoch"]), else: d
  end

  def restore(d, _), do: d

  @doc "Mirror the cursor (`last_seq`, `daemon_epoch`) into the session row on the edge runtime."
  def cursor(d) do
    if v2?(d) and Map.get(d, :jcode_seq) != nil, do: cast_cursor(d)
    :ok
  end

  defp cast_cursor(d) do
    # Polianka.Edge.Runtime is a Supervisor: the cursor goes to the session's topic edge.
    # It is dropped when the session has no row: no edge is started for it.
    if Process.whereis(Polianka.Edge.Runtime) do
      msg = {:harness_cursor, d.id, d.jcode_seq, Map.get(d, :daemon_epoch)}
      Polianka.Edge.Router.cast(Polianka.Edge.Runtime, {:sid, d.id}, msg)
    end
  end

  @doc "True when per-tool timeouts were granted (a parked tool may outlive the legacy 100 s backstop)."
  def tool_timeouts?(d), do: v2?(d) and "tool_timeouts" in Map.get(d, :harness_granted, [])

  @doc "Backstop for a parked tool task: the tools table `timeout_ms` (minus 5 s) once granted, else `default`."
  def deadline_ms(d, name, default),
    do: if(tool_timeouts?(d), do: max(default, Hello.tool_timeout_ms(name) - 5_000), else: default)

  @doc "Start the `tool_progress` heartbeat of a parked tool task (no-op without granted `tool_timeouts`)."
  def arm_progress(d, ref) do
    every = Polianka.Config.get(:tool_progress_ms)
    if tool_timeouts?(d), do: Process.send_after(self(), {:tool_deadline, :progress, ref, nil}, every)
    :ok
  end

  @doc "One `tool_progress` beat for the parked call `cid`, then the next one is armed."
  def progress(d, ref) do
    if cid = Map.get(d, :tool_tasks, %{})[ref] do
      Conn.cast(d.conn, %{req: "tool_progress", session_id: d.jsid, call_id: cid, note: "running"})
      arm_progress(d, ref)
    end

    :ok
  end

  @doc "Frames that only prove liveness (`tool_progress`) and are not fanned out."
  def quiet?(%{"ev" => "tool_progress"}), do: true
  def quiet?(_), do: false

  @doc "Track a passing frame: newest `event_seq`; `resync_required` drops the cursor (next attach is full)."
  def track(d, %{"ev" => "resync_required"} = f) do
    require Logger

    Logger.warning(
      "session #{d.id}: jcode needs a resync (latest_seq=#{inspect(f["latest_seq"])}); full history on the next attach"
    )

    Map.put(d, :jcode_seq, nil)
  end

  def track(d, %{"ev" => "ready", "daemon_epoch" => e}) when is_binary(e), do: Map.put(d, :daemon_epoch, e)
  def track(d, f), do: seq(d, f)

  @doc """
  The follow-up a `wake_requested` frame queues. On v2 with a `wake_id` it is the wake command with idem_key
  `wake:<wake_id>` (sent as that `client_msg_id`); otherwise the bare notification text.
  """
  def wake_msg(d, %{"wake_id" => w} = f) when is_binary(w) do
    if v2?(d),
      do: %{"text" => f["notification"] || "", "actor" => "system", "cmd_id" => "wake:" <> w},
      else: f["notification"] || ""
  end

  def wake_msg(_d, f), do: f["notification"] || ""

  @doc "True when this wake's command is already queued (a repeated `wake_requested`)."
  def wake_queued?(d, %{"wake_id" => w}) when is_binary(w),
    do: Enum.any?(:queue.to_list(d.follow_ups), &match?(%{"cmd_id" => "wake:" <> ^w}, &1))

  def wake_queued?(_d, _f), do: false

  @doc "The `wake_ack` frame once the wake command is delivered (injected, or a duplicate jcode already delivered)."
  def wake_frame(d, %{"client_msg_id" => "wake:" <> w0} = f) when w0 != "" do
    # a wake resent after its steer was cancelled goes out as `wake:<id>~<n>`: the ack is for the wake `<id>`
    w = cmd_id(w0)

    if v2?(d) and (f["ev"] == "message_injected" or f["duplicate"] == true),
      do: %{req: "wake_ack", session_id: d.jsid, wake_id: w}
  end

  def wake_frame(_d, _f), do: nil

  @doc """
  Handle a `wake_fallback` frame: jcode's bridge woke the session itself because the wake went unacked past its
  deadline. A wake still in `inflight` was sent and never injected, so it goes out again as a queued message under its
  own id (jcode answers a duplicate if it had it). A wake still in the queue is already going out, and one that was
  injected is settled out of `inflight`: both are left alone. Returns `{d, :requeued | :ignored}`.
  """
  def wake_fallback(d, %{"wake_id" => w}) when is_binary(w) and w != "" do
    c = "wake:" <> w

    case v2?(d) && Enum.split_with(Map.get(d, :inflight, []), &(not match?(%{"cmd_id" => ^c}, &1))) do
      {keep, [m | _]} ->
        {%{d | inflight: keep, follow_ups: :queue.in_r(redeliver(d, m), d.follow_ups)}, :requeued}

      _ ->
        {d, :ignored}
    end
  end

  def wake_fallback(d, _f), do: {d, :ignored}

  @doc "The `wake.fallback` event (a map for `publish/2`): a wake jcode woke for itself, and what was done with it."
  def fallback_event(d, %{"wake_id" => w}, outcome),
    do: %{
      "ev" => "wake.fallback",
      "id" => "wake:#{w}:fallback",
      "node" => d.id,
      "wake_id" => w,
      "outcome" => to_string(outcome)
    }

  @doc "Send the `wake_ack` (if the frame delivered a wake command) on the session's connection."
  def wake_ack(d, f) do
    if frame = wake_frame(d, f), do: Conn.cast(d.conn, frame)
    :ok
  end
end
