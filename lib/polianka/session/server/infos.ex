defmodule Polianka.Session.Server.Infos do
  @moduledoc "Plain messages a session receives: jcode frames, task results, monitors and timers."

  require Logger
  alias Polianka.Boundary.JcodeFrame
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Session.{Delta, SinkHold}
  alias Polianka.Session.Server.{Delivery, Frames, Gate, History, Lifecycle, Persist}

  @busy_reply "Already processing a message"

  # A bare `{ref, result}` is a task reply: the connect task or a Polianka tool task.
  def info({ref, result}, st, d) when is_reference(ref), do: task_result(ref, result, st, d)
  def info({:jcode, _conn, %JcodeFrame{}} = msg, st, d), do: jcode(msg, st, d)
  def info({:DOWN, ref, :process, _, why}, st, d), do: down(ref, why, st, d)
  def info({:connect_step, step}, st, d), do: Lifecycle.connect_step(step, st, d)
  def info(:busy_retry, st, d), do: busy_retry(st, d)
  def info(:flush_delta, _st, d), do: {:keep_state, Delta.flush(d)}
  def info(:sink_retry, _st, d), do: {:keep_state, SinkHold.retry_async(d)}
  def info({:sink_flushed, ref, n, result}, _st, d), do: {:keep_state, SinkHold.flushed(d, ref, n, result)}
  def info({:hist_timeout, id}, _st, d), do: hist_timeout(id, d)
  def info({:gate_done, cid, t0, decision}, _st, d), do: gate_done(cid, t0, decision, %{}, d)
  def info({:gate_done, cid, t0, decision, gi}, _st, d), do: gate_done(cid, t0, decision, gi, d)
  def info({:tool_deadline, _, _, _} = msg, _st, d), do: tool_deadline(msg, d)
  def info({:model_hold_done, ref}, st, d), do: Delivery.release_model_hold(ref, st, d)

  def info(:records_gate_done, :idle, d),
    do: if(Delivery.model_hold?(d), do: :keep_state_and_data, else: Delivery.kick_follow_up(d))

  def info(:pick_hold_check, :idle, d), do: Polianka.Records.PickHold.expired(d)
  def info({:EXIT, _, reason}, _st, _d) when reason in [:normal], do: :keep_state_and_data
  def info({:EXIT, _, reason}, _st, _d), do: {:stop, reason}
  def info(_msg, _st, _d), do: :keep_state_and_data

  # ------------------------------------------------------------ task results

  defp task_result(ref, result, :connecting, %{task: %Task{ref: ref}} = d), do: Lifecycle.task_result(ref, result, d)

  # a Polianka tool finished (Task.Supervisor.async_nolink): answer jcode
  defp task_result(ref, result, _st, %{tool_tasks: %{} = tt} = d) when is_map_key(tt, ref) do
    Process.demonitor(ref, [:flush])
    {cid, tt} = Map.pop(tt, ref)
    Gate.custom_reply(d, cid, result)
    {:keep_state, %{d | tool_tasks: tt}}
  end

  defp task_result(_ref, _result, _st, _d), do: :keep_state_and_data

  defp down(ref, why, :connecting, %{task: %Task{ref: ref}} = d), do: Lifecycle.task_down(why, d)

  defp down(ref, why, _st, %{tool_tasks: %{} = tt} = d) when is_map_key(tt, ref) do
    {cid, tt} = Map.pop(tt, ref)
    Gate.custom_reply(d, cid, {:error, "tool crashed: #{inspect(why, limit: 10)}"})
    {:keep_state, %{d | tool_tasks: tt}}
  end

  defp down(ref, _why, _st, %{subs: %{} = subs} = d) when is_map_key(subs, ref),
    do: {:keep_state, %{d | subs: Map.delete(subs, ref)}}

  defp down(_ref, _why, _st, _d), do: :keep_state_and_data

  # a Polianka tool still running near jcode's callback timeout: answer with an error now
  defp tool_deadline({:tool_deadline, ref, pid, name}, %{tool_tasks: %{} = tt} = d) when is_map_key(tt, ref) do
    Process.demonitor(ref, [:flush])
    Process.exit(pid, :kill)
    {cid, tt} = Map.pop(tt, ref)

    Logger.warning(
      "session #{d.id}: tool #{name} still running after #{Gate.tool_deadline_ms()} ms; answered with a timeout"
    )

    Gate.custom_reply(
      d,
      cid,
      {:error,
       "#{name} took longer than #{div(Gate.tool_deadline_ms(), 1000)} s and was stopped; it may already have taken effect, check before retrying"}
    )

    {:keep_state, %{d | tool_tasks: tt}}
  end

  defp tool_deadline({:tool_deadline, kind, ref, _}, d),
    do:
      (
        if kind == :progress, do: Acks.progress(d, ref)
        :keep_state_and_data
      )

  # ------------------------------------------------------------ jcode frames

  defp jcode({:jcode, _conn, %JcodeFrame{extra: %{"reply_to" => rid}} = f}, _st, d)
       when is_map_key(:erlang.map_get(:jcalls, d), rid) do
    {{pid, ref}, rest} = Map.pop(d.jcalls, rid)
    send(pid, {:jcall_reply, ref, JcodeFrame.to_map(f)})
    {:keep_state, %{d | jcalls: rest}}
  end

  # jcode refused our send_message because it is mid-turn (a turn it started itself that we did
  # not see yet): the message goes back to the head of the queue, never fails the caller or the turn
  defp jcode({:jcode, _conn, %JcodeFrame{ev: "error", extra: %{"reply_to" => rid, "message" => @busy_reply}}}, st, d)
       when rid != nil do
    Delivery.busy_rejected(rid, st, d)
  end

  defp jcode({:jcode, _conn, %JcodeFrame{} = frame}, st, d) do
    ev = JcodeFrame.to_map(frame)

    ev
    |> Frames.frame(st, Frames.frame_in(d, ev, st))
    |> SinkHold.settle(Map.get(d, :jcode_seq), st, &Persist.write_state/2)
    |> Frames.frame_out(ev, st)
  end

  defp busy_retry(st, d) when st in [:idle, :working] do
    if Map.get(d, :busy_wait), do: Delivery.kick_follow_up(Map.put(d, :busy_wait, nil)), else: :keep_state_and_data
  end

  defp busy_retry(_st, _d), do: :keep_state_and_data

  # no history reply in time: gated tool calls run without it
  defp hist_timeout(id, d) do
    if Map.get(d, :hist_req) == id do
      Logger.warning(
        "session #{d.id}: no get_history reply in #{History.hist_timeout_ms()} ms; gated tools run without it"
      )

      {:keep_state, d |> Map.put(:hist_req, nil) |> Gate.run_gated()}
    else
      :keep_state_and_data
    end
  end

  defp gate_done(cid, t0, decision, gi, d), do: {:keep_state, Gate.gate_reply(d, cid, t0, decision, :tracked, gi)}
end
