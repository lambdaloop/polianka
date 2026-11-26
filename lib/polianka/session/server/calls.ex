defmodule Polianka.Session.Server.Calls do
  @moduledoc "gen_statem call and cast events of a session, dispatched by message tag."

  alias Polianka.Guard
  alias Polianka.Harness.H
  alias Polianka.Session.Server
  alias Polianka.Session.Server.{Connect, Delivery, Persist, Retry, Sends, ToolSetup, ToolTrack, Turns}

  # ------------------------------------------------------------ calls

  def call(from, {:send_message, msg}, st, d), do: Sends.send_message(from, msg, st, d)
  def call(from, {:answer, text}, st, d), do: answer(from, text, st, d)
  def call(from, {:answer, text, ref}, st, d), do: answer(from, text, ref, st, d)
  def call(from, :resume, st, d), do: resume(from, st, d)
  def call(from, {:resume_wait, t}, st, d), do: resume_wait(from, t, st, d)
  def call(from, {:steer, msg}, st, d), do: Sends.steer(from, msg, st, d)
  def call(from, :send_now, st, d), do: Sends.send_now(from, st, d)
  def call(from, :clear_queue, st, d), do: Sends.clear_queue(from, st, d)
  def call(from, {:request, body}, st, d), do: request(from, body, st, d)
  def call(from, {:jcall, body, ref}, st, d), do: jcall(from, body, ref, st, d)
  def call(from, {:at_tool_boundary, mfa}, st, d), do: at_tool_boundary(from, mfa, st, d)
  def call(from, {:note_relaunch, why}, st, d), do: note_relaunch(from, why, st, d)
  def call(from, {:note_human, text}, _st, d), do: {:keep_state, note_human(d, text), [{:reply, from, :ok}]}
  def call(from, :info, st, d), do: info(from, st, d)
  def call(from, {:subscribe, pid}, _st, d), do: subscribe(from, pid, d)

  # ------------------------------------------------------------ casts

  def cast(:check_binary, :idle, d), do: Connect.maybe_swap(d, [])
  def cast(:check_binary, _st, _d), do: :keep_state_and_data
  def cast({:set_held, h}, _st, d), do: {:keep_state, Map.put(d, :on_hold, h)}
  def cast({:note_human, text}, _st, d), do: {:keep_state, note_human(d, text)}

  def cast({:jcall_drop, ref}, _st, d),
    do: {:keep_state, Map.put(d, :jcalls, Map.reject(Map.get(d, :jcalls, %{}), fn {_, {_, r}} -> r == ref end))}

  defp note_human(d, text) do
    h = %{
      "text" => Polianka.Tools.HumanInput.norm(Polianka.ContextRef.strip(text)),
      "at" => System.system_time(:millisecond)
    }

    Map.put(d, :last_human, h)
  end

  # ------------------------------------------------------------ answer

  defp answer(from, text, :waiting_ask, %{ask: cid} = d) do
    H.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: text})
    {:next_state, :working, %{d | ask: nil}, [{:reply, from, :ok}]}
  end

  defp answer(from, _text, _st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, :no_question}}]}

  defp answer(from, text, ref, :waiting_ask, %{ask: cid} = d) do
    key = ToolSetup.call_key(d, cid)

    if ref != nil and to_string(ref) in [cid, key, Server.ask_card_id(key)] do
      answer(from, text, :waiting_ask, d)
    else
      {:keep_state_and_data, [{:reply, from, {:error, :other_question}}]}
    end
  end

  defp answer(from, _text, _ref, _st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, :no_question}}]}

  # ------------------------------------------------------------ resume

  defp resume(from, :errored, d) do
    {:next_state, :connecting, Retry.explicit_reset(d), [{:reply, from, :ok}, {{:timeout, :errored_retry}, :cancel}]}
  end

  defp resume(from, _st, _d), do: {:keep_state_and_data, [{:reply, from, :ok}]}

  # an explicit resume: restart budget and backoff reset, the caller waits for the first start
  defp resume_wait(from, t, :errored, d) do
    d = d |> Retry.explicit_reset() |> Delivery.add_waiter(from)
    {:next_state, :connecting, d, [{{:timeout, :errored_retry}, :cancel}, {{:timeout, :resume_wait}, t, :expire}]}
  end

  defp resume_wait(from, t, :connecting, d),
    do: {:keep_state, Delivery.add_waiter(d, from), [{{:timeout, :resume_wait}, t, :expire}]}

  defp resume_wait(from, _t, _st, _d), do: {:keep_state_and_data, [{:reply, from, :ok}]}

  # ------------------------------------------------------------ requests

  # raw jcode session request (cancel, soft_interrupt, set_model, set_reasoning_effort): fire and forget
  defp request(from, body, st, d) when st not in [:connecting, :errored] and d.jsid != nil do
    # C24: a cancel may name who stopped the turn (turn.ended.stopped_by); jcode never sees it
    {by, body} = Map.pop(body, :stopped_by)
    H.cast(d.conn, Map.put(body, :session_id, d.jsid))
    d = if by, do: Map.put(d, :stop_by, by), else: d
    # J10/B27 (TS noteStop): what is queued when Lili stops the turn waits for her; what she sends
    # after the Stop goes out when the turn ends
    d =
      if body[:req] == "cancel",
        do: Map.put(d, :stop_mark, :queue.len(d.follow_ups) + length(Map.get(d, :steers, []))),
        else: d

    # a bare cancel_soft_interrupts (clear queue) drops the steers it cancels
    d =
      if body[:req] == "cancel_soft_interrupts" and not Map.has_key?(body, :client_ids) and
           Map.get(d, :steers, []) != [], do: Delivery.queue_update(Map.put(d, :steers, [])), else: d

    {:keep_state, d, [{:reply, from, :ok}]}
  end

  defp request(from, _body, st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, {:not_connected, st}}}]}

  # synchronous request (call/3): pending replies live outside the struct (hot loads keep working)
  defp jcall({pid, _} = from, body, ref, st, d) when st not in [:connecting, :errored] and d.jsid != nil do
    body =
      if Map.has_key?(body, :session_id),
        do: Map.reject(body, fn {k, v} -> k == :session_id and v == nil end),
        else: Map.put(body, :session_id, d.jsid)

    case H.request(d.conn, body) do
      {:ok, rid} ->
        {:keep_state, Map.put(d, :jcalls, Map.put(Map.get(d, :jcalls, %{}), rid, {pid, ref})), [{:reply, from, :ok}]}

      {:error, e} ->
        {:keep_state_and_data, [{:reply, from, {:error, e}}]}
    end
  end

  defp jcall(from, _body, _ref, st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, {:not_connected, st}}}]}

  defp at_tool_boundary(from, mfa, st, d) do
    if st in [:working, :waiting_ask] and ToolTrack.tools_in_flight(d) > 0,
      do: {:keep_state, Map.put(d, :boundary, mfa), [{:reply, from, :pending}]},
      else: {:keep_state_and_data, [{:reply, from, :now}]}
  end

  defp note_relaunch(from, why, st, d) do
    d = Map.put(d, :relaunch, why)
    Persist.write_state(d, st)
    {:keep_state, d, [{:reply, from, :ok}]}
  end

  # ------------------------------------------------------------ info / subscribe

  defp info(from, st, d) do
    i =
      Map.take(d, [:id, :jsid, :events, :turns, :run, :home, :cwd, :sandbox, :published, :dropped, :swaps, :adopted])
      |> Map.merge(%{
        status: st,
        guard: Guard.version(),
        reattach: d.info[:reattach] || false,
        follow_ups: :queue.len(d.follow_ups),
        errored: d.why && inspect(d.why),
        next_attempt_at: Map.get(d, :next_attempt_at),
        errored_attempts: Map.get(d, :errored_attempts, 0),
        inflight: length(Map.get(d, :inflight, [])),
        background: Enum.to_list(d.bg),
        daemon_bin: H.launched_binary_id(d.run),
        busy: Delivery.busy_why(st, d)
      })
      |> Map.merge(Turns.usage_info(Map.get(d, :turn)))
      |> Map.put(:context, Turns.context_usage(Map.get(d, :turn)))
      |> Map.put(:steering, length(Map.get(d, :steers, [])))
      |> Map.put(:compactions, Map.get(d, :compactions, 0))
      |> Map.put(:stalled, Map.get(d, :stalled, false))
      |> then(fn i ->
        case Map.get(d, :model_seen) do
          {m, e} -> i |> Map.put(:model, m) |> Map.put(:thinking, e)
          _ -> i
        end
      end)

    {:keep_state_and_data, [{:reply, from, i}]}
  end

  defp subscribe(from, pid, d) do
    subs = if Enum.any?(d.subs, fn {_, p} -> p == pid end), do: d.subs, else: Map.put(d.subs, Process.monitor(pid), pid)
    {:keep_state, %{d | subs: subs}, [{:reply, from, :ok}]}
  end
end
