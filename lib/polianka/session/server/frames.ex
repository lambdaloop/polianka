defmodule Polianka.Session.Server.Frames do
  @moduledoc "Frame handling for a session: jcode frames in, state changes out."

  require Logger
  alias Polianka.Guard
  alias Polianka.Harness.H
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Metrics
  alias Polianka.Session.Server.{Delivery, Fanout, Gate, History, Msg, Persist, ToolSetup, ToolTrack, Turns}

  @adopt_resume "[polianka] Your session moved to the Elixir hub. Your last turn ended without a reply (it failed or was cut off); continue where you left off."
  @ask_tools ~w(polianka_ask ask_user)
  @hold_gate "On hold, waiting for your manager or Lili to resume this session. This call did not run. Continue other work. The outcome arrives as a message."
  @hold_tool "On hold. Wait for the manager to resume this session."
  @studio_edit_tools ~w(bash write edit multiedit apply_patch patch ipython)
  # a too-big jcode history is not read again for this long
  @hist_big_ms 600_000
  # the tools whose gate reads Lili's latest words (last_human): run after a history read
  @human_gated ~w(hub_session hub_delegate)

  def frame_in(d, ev, st) do
    d =
      ToolTrack.note_tool(%{d | events: d.events + 1}, ev)
      |> History.foreign_activity(ev, st)
      |> Delivery.demote_steers(ev)
      |> Turns.turn_notes(ev)
      |> Turns.track_turn_end(ev, st)
      |> Acks.seq(ev)

    if Map.get(d, :stalled), do: d |> Map.put(:stalled, false) |> Fanout.fanout(%{"ev" => "stream_resumed"}), else: d
  end

  def frame_out({:keep_state, d2}, ev, st),
    do: {:keep_state, d2, Turns.continue_timer(d2, ev) ++ Turns.stall_timer(st) ++ Delivery.steer_timer(d2, ev)}

  def frame_out({:next_state, s2, d2}, ev, _st),
    do: {:next_state, s2, d2, Turns.continue_timer(d2, ev) ++ Turns.stall_timer(s2) ++ Delivery.steer_timer(d2, ev)}

  # one clause per event kind, falling back to `reply_frame/3` (replies to our own requests)
  def frame(%{"ev" => "tool_call"} = ev, st, d), do: tool_call(ev, st, d)
  def frame(%{"ev" => "soft_interrupt_injected"} = ev, st, d), do: soft_interrupt(ev, st, d)
  def frame(%{"ev" => "soft_interrupts_cancelled"} = ev, st, d), do: soft_interrupts_cancelled(ev, st, d)
  def frame(%{"ev" => "message_accepted"} = ev, st, d), do: message_accepted(ev, st, d)
  def frame(%{"ev" => "turn_done"} = ev, st, d), do: turn_done(ev, st, d)
  def frame(%{"ev" => "turn_stopped"} = ev, st, d), do: turn_stopped(ev, st, d)

  def frame(%{"ev" => "background_progress", "task_id" => tid} = ev, st, d) when is_binary(tid),
    do: background_progress(ev, tid, st, d)

  def frame(%{"ev" => "wake_requested"} = ev, st, d), do: wake_requested(ev, st, d)
  def frame(%{"ev" => "wake_fallback"} = ev, st, d), do: wake_fallback(ev, st, d)
  def frame(%{"ev" => "session_status"} = ev, st, d), do: session_status(ev, st, d)
  def frame(%{"ev" => "text_delta"} = ev, st, d), do: text_delta(ev, st, d)
  def frame(%{"ev" => "text_replace"} = ev, st, d), do: text_replace(ev, st, d)
  def frame(%{"ev" => "text_done"} = ev, st, d), do: text_done(ev, st, d)
  def frame(%{"ev" => "tool_done", "call_id" => _} = ev, st, d), do: tool_done(ev, st, d)
  def frame(ev, st, d), do: reply_frame(ev, st, d)

  # ------------------------------------------------------------ tool calls

  defp tool_call(%{"ev" => "tool_call", "name" => "jcode_tool_gate", "call_id" => _} = ev, st, %{on_hold: true} = d),
    do: hold_gate(ev, st, d)

  defp tool_call(%{"ev" => "tool_call", "call_id" => _, "name" => name} = ev, st, %{on_hold: true} = d)
       when name not in @ask_tools, do: hold_tool(ev, st, d)

  defp tool_call(%{"ev" => "tool_call", "name" => "jcode_tool_gate", "call_id" => _, "input" => _} = ev, st, d),
    do: gate_call(ev, st, d)

  defp tool_call(%{"ev" => "tool_call", "name" => name, "call_id" => _} = ev, st, d) when name in @ask_tools,
    do: ask_call(ev, st, d)

  defp tool_call(%{"ev" => "tool_call", "call_id" => _, "name" => _} = ev, st, d), do: custom_call(ev, st, d)
  defp tool_call(ev, st, d), do: reply_frame(ev, st, d)

  # J36 (TS jcode-host held): on hold, the gate and custom tools refuse so the turn ends
  defp hold_gate(%{"call_id" => cid} = ev, _st, d) do
    gi = Map.put(Gate.gate_info(ev["input"]), "check", "hold")
    {:keep_state, Gate.gate_reply(d, cid, System.monotonic_time(:microsecond), {:block, @hold_gate}, :plain, gi)}
  end

  defp hold_tool(%{"call_id" => cid}, _st, d) do
    H.tool_result(d, cid, "", @hold_tool)
    {:keep_state, d}
  end

  defp gate_call(%{"call_id" => cid, "input" => inp}, _st, d) do
    t0 = System.monotonic_time(:microsecond)
    {policy, cwd} = {d.policy, d.cwd}
    studio? = inp["tool"] in @studio_edit_tools and Process.whereis(Polianka.Edge.Runtime) != nil

    case Gate.safe_decide(fn -> Guard.decide(policy, inp["tool"], inp["input"] || %{}, inp["cwd"] || cwd) end, true) do
      {:block, _} = dec ->
        {:keep_state, Gate.gate_reply(d, cid, t0, dec, :plain, Gate.gate_info(inp))}

      dec when dec == :allow and not studio? ->
        {:keep_state, Gate.gate_reply(d, cid, t0, dec, :plain, Gate.gate_info(inp))}

      dec ->
        me = self()
        {git, id} = {d.git, d.id}

        Task.Supervisor.start_child(Polianka.Tasks, fn ->
          dec =
            case dec do
              {:check_tracked, path} ->
                Gate.safe_decide(fn -> Guard.decide_tracked(policy, path, Gate.git_tracked(git, path)) end)

              x ->
                x
            end

          if dec == :allow and studio?, do: Gate.bounded_checkpoint(id)
          send(me, {:gate_done, cid, t0, dec, Gate.gate_info(inp)})
        end)

        {:keep_state, d}
    end
  end

  # a second question while one is open would overwrite it: its card could then never be answered
  # only while the session is in waiting_ask: a stale d.ask left by an interrupted turn must not block later asks
  defp ask_call(%{"call_id" => cid}, :waiting_ask, %{ask: open} = d) when is_binary(open) and open != cid do
    H.tool_result(d, cid, "", "another question is still open: wait for its answer before asking again")
    {:keep_state, d}
  end

  defp ask_call(%{"call_id" => cid} = ev, _st, d) do
    d = Fanout.fanout(%{d | ask: cid}, ev)
    Fanout.emit_ask_card(d, cid, ev)
    {:next_state, :waiting_ask, d}
  end

  defp custom_call(%{"call_id" => cid, "name" => name} = ev, _st, d) do
    cond do
      Polianka.Tools.Defs.get(name) == nil ->
        Gate.unknown_tool(d, cid, name)

      # gates on Lili's latest words: read the history first, a TUI prompt typed mid-turn counts (TS ensureHuman)
      name in @human_gated ->
        d2 = if Map.get(d, :hist_req) == nil, do: History.request_history(d), else: d

        if Map.get(d2, :hist_req) != nil,
          do: {:keep_state, Map.update(d2, :gated, [{cid, name, ev["input"]}], &(&1 ++ [{cid, name, ev["input"]}]))},
          else: {:keep_state, Gate.run_custom(d2, cid, name, ev["input"])}

      true ->
        {:keep_state, Gate.run_custom(d, cid, name, ev["input"])}
    end
  end

  # ------------------------------------------------------------ turn frames

  # J2: jcode injected queued steers into the turn: now they are user rows
  defp soft_interrupt(ev, st, d) do
    ids = List.wrap(ev["client_ids"])
    {hit, rest} = Enum.split_with(Map.get(d, :steers, []), fn {cid, _} -> cid in ids end)

    d =
      Enum.reduce(hit, Map.put(d, :steers, rest), fn {_, m}, acc ->
        acc |> Delivery.dlog("injected", m) |> Msg.inflight_ack(m) |> Msg.user_event(m)
      end)

    if hit != [], do: Persist.write_state(d, st)
    Delivery.release_hold_if_settled(if(hit == [], do: d, else: Delivery.queue_update(d)), st)
  end

  # jcode dropped queued steers before injecting them (a cancel we asked for, or one from another client): the ones we
  # still list as steering go back to the front of the follow-ups, as at a turn end. Ids already demoted are not ours.
  defp soft_interrupts_cancelled(ev, st, d) do
    ids = List.wrap(ev["cancelled"])
    {hit, rest} = Enum.split_with(Map.get(d, :steers, []), fn {cid, _} -> cid in ids end)

    if hit == [] do
      Delivery.release_hold_if_settled(d, st)
    else
      q = Enum.reduce(Enum.reverse(hit), d.follow_ups, fn {_, m}, q -> :queue.in_r(Acks.resend(d, m), q) end)
      d = Delivery.queue_update(%{Map.put(d, :steers, rest) | follow_ups: q})
      Persist.write_state(d, st)

      cond do
        Delivery.steer_hold?(d) -> Delivery.release_hold_if_settled(d, st)
        st == :idle -> Delivery.kick_follow_up(d)
        true -> {:keep_state, d}
      end
    end
  end

  defp message_accepted(ev, st, d) do
    d =
      case :queue.out(d.accept_q) do
        {{:value, from}, q} ->
          :gen_statem.reply(from, :ok)
          %{d | accept_q: q}

        {:empty, _} ->
          d
      end

    before = Map.get(d, :inflight, [])
    d = d |> Delivery.ack_result(ev) |> Delivery.accepted_ack()
    # the daemon's hold on the input is written down at once: a restart right after must not send it again
    if Map.get(d, :inflight, []) != before, do: Persist.write_state(d, st)
    {:keep_state, Fanout.fanout(d, Map.put_new(ev, "id", "#{d.jsid}:accepted:#{d.turns}:#{ev["message_id"] || ""}"))}
  end

  defp turn_done(ev, _st, d) do
    d = Fanout.fanout(%{d | turns: d.turns + 1}, Map.put_new(ev, "id", "#{d.jsid}:turn_done:#{d.turns + 1}"))
    # messages typed in a TUI during a foreign turn
    d = if Map.get(d, :foreign_turn), do: d |> Map.put(:foreign_turn, false) |> History.request_history(), else: d

    d =
      case d.pending_tools do
        nil ->
          d

        tools ->
          # persisted only once jcode accepted it (the reply, below): a refused config is retried
          case History.safe_request(fn -> H.configure_tools(d, tools) end) do
            {:ok, rid} ->
              %{d | pending_tools: nil} |> Map.put(:tools_req_id, rid) |> Map.put(:tools_req_cfg, tools)

            err ->
              Logger.warning(
                "session #{d.id}: configure_tools after the turn not sent (#{inspect(err)}); retried after the next turn"
              )

              d
          end
      end

    Delivery.after_turn(d)
  end

  # a cut turn (Turns.cut_settle/4) queued its one poke: it goes out now that the daemon has ended the turn
  defp turn_stopped(ev, st, d) do
    case reply_frame(ev, st, d) do
      {:keep_state, d} ->
        if Map.get(d, :cut_poke) == true,
          do: Delivery.after_turn(Map.put(d, :cut_poke, false)),
          else: {:keep_state, d}

      other ->
        other
    end
  end

  defp background_progress(ev, tid, st, d) do
    bg = if ev["done"] == true, do: MapSet.delete(d.bg, tid), else: MapSet.put(d.bg, tid)
    changed = bg != d.bg
    name = ev["display_name"] || ev["name"] || ev["label"]
    names = Map.get(d, :bg_names, %{})

    names =
      if ev["done"] == true or not is_binary(name),
        do: Map.take(names, MapSet.to_list(bg)),
        else: Map.put(names, tid, name)

    d = Fanout.fanout(Map.put(%{d | bg: bg}, :bg_names, names), ev)
    if changed, do: Persist.write_state(d, st)
    {:keep_state, d}
  end

  defp wake_requested(ev, st, d) do
    Metrics.event(d.id, :wake_requested, %{reason: ev["reason"]})
    # the wake carries the finished task's notification, which names its id
    note = ev["notification"] || ""
    d = Fanout.fanout(%{d | bg: MapSet.reject(d.bg, &String.contains?(note, &1))}, ev)
    d = if Acks.wake_queued?(d, ev), do: d, else: %{d | follow_ups: :queue.in(Acks.wake_msg(d, ev), d.follow_ups)}

    if st == :idle,
      do: Delivery.kick_follow_up(d),
      else:
        (
          Persist.write_state(d, st)
          {:keep_state, d}
        )
  end

  # jcode woke the session itself because its wake was not acked in time (Acks.wake_fallback): recorded either way,
  # and a wake it never injected goes out again as a queued message
  defp wake_fallback(ev, st, d) do
    {d, outcome} = Acks.wake_fallback(d, ev)
    d = Fanout.fanout(d, Acks.fallback_event(d, ev, outcome))

    if outcome == :requeued and st == :idle,
      do: Delivery.kick_follow_up(d),
      else:
        (
          Persist.write_state(d, st)
          {:keep_state, d}
        )
  end

  # A turn we did not start (a TUI attached to the same daemon): fetch the history so the
  # prompt reaches the hub transcript too.
  defp session_status(%{"status" => "running"} = ev, :idle, d), do: {:next_state, :working, Fanout.fanout(d, ev)}

  # jcode says the session is idle: a foreign turn that never sent turn_done is over, queued messages go
  defp session_status(%{"status" => "idle"} = ev, :idle, d) when :erlang.map_get(:foreign_turn, d) == true do
    Delivery.kick_follow_up(
      d
      |> Map.put(:foreign_turn, false)
      |> History.request_history()
      |> Fanout.emit_idle()
      |> Fanout.fanout(ev)
    )
  end

  defp session_status(ev, st, d), do: reply_frame(ev, st, d)

  # ------------------------------------------------------------ text and tool results

  defp text_delta(ev, _st, d) do
    raw = ev["text"] || ""
    {safe, held} = Polianka.ContextRef.push(Map.get(d, :ctx_held, ""), raw)
    d = Map.put(%{d | text: [d.text | [raw]]}, :ctx_held, held)
    {:keep_state, if(safe == "", do: d, else: Fanout.fanout(d, Map.put(ev, "text", safe)))}
  end

  # J17: jcode replaced the step's streamed text: restart the buffer (and the live copy) with it
  defp text_replace(ev, _st, d) do
    raw = ev["text"] || ""
    d = d |> Map.put(:text, [raw]) |> Map.put(:ctx_held, "")
    {:keep_state, Fanout.fanout(d, Map.put(ev, "text", Polianka.ContextRef.strip(raw)))}
  end

  defp text_done(ev, _st, d) do
    text = Polianka.ContextRef.strip(ev["text"] || IO.iodata_to_binary(d.text))
    d = Map.put(d, :ctx_held, "")

    h =
      :crypto.hash(:sha256, [d.jsid || "", to_string(d.turns), text])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    {:keep_state,
     Fanout.fanout(%{d | text: []}, ev |> Map.put("text", text) |> Map.put_new("id", "#{d.jsid}:text:#{h}"))}
  end

  defp tool_done(%{"call_id" => cid} = ev, _st, d) do
    # the durable event carries the call's name and input so core can render the tool call
    {t, tin} = Map.pop(d.tool_in, cid)
    tin = ToolTrack.drop_sdk(tin, t)
    ev = ev |> Map.put_new("id", "#{d.jsid}:tool_done:#{cid}") |> ToolTrack.put_tool(t)
    ev = if is_binary(ev["output"]), do: Map.update!(ev, "output", &Polianka.ContextRef.strip/1), else: ev
    if ToolTrack.commit_call?(ev), do: ToolTrack.note_commit(d)
    ToolTrack.spec_write_hook(d, ev)
    Polianka.Session.AccessAlert.check(d, ev)
    {:keep_state, Fanout.fanout(%{d | tool_in: tin}, ev)}
  end

  # ------------------------------------------------------------ replies to our own requests

  defp reply_frame(%{"reply_to" => _} = ev, st, d), do: replied(ev, st, d)
  defp reply_frame(%{"ev" => "frame_dropped"} = ev, _st, d), do: dropped(ev, d)

  defp reply_frame(ev, _st, d),
    do:
      {:keep_state,
       if(Acks.quiet?(ev), do: d, else: d |> Delivery.ack_result(ev) |> Acks.track(ev) |> Fanout.fanout(ev))}

  defp replied(%{"reply_to" => r} = ev, _st, d) when r != nil and r == :erlang.map_get(:tools_req_id, d),
    do: tools_reply(ev, d)

  defp replied(%{"ev" => e, "reply_to" => r} = ev, _st, d)
       when e in ["error", "frame_dropped"] and r != nil and r == :erlang.map_get(:hist_req, d),
       do: hist_failed(e, ev, d)

  defp replied(%{"reply_to" => r} = ev, _st, d) when r != nil and r == :erlang.map_get(:save_req, d),
    do: save_reply(ev, d)

  defp replied(%{"ev" => n, "reply_to" => r} = ev, st, d)
       when r != nil and n in ["history", "error", "frame_dropped"] and r == :erlang.map_get(:adopt_req, d),
       do: adopt_reply(n, ev, st, d)

  defp replied(%{"ev" => "frame_dropped", "reply_to" => r}, _st, d) when r != nil, do: hist_dropped(r, d)
  defp replied(%{"ev" => "frame_dropped"} = ev, _st, d), do: dropped(ev, d)
  defp replied(%{"ev" => "error"} = ev, :working, d), do: working_reply(ev, d)
  defp replied(%{"ev" => "history", "reply_to" => r} = ev, _st, d) when r != nil, do: history_reply(r, ev, d)
  defp replied(_ev, _st, d), do: {:keep_state, d}

  # configure_tools sent at turn_done: persist only an accepted config, else retry after the next turn
  defp tools_reply(ev, d) do
    {tools, d} = {d.tools_req_cfg, %{d | tools_req_id: nil, tools_req_cfg: nil}}

    if ev["ev"] == "ok" do
      ToolSetup.write_tools(d.home, d.id, tools)
      Metrics.event(d.id, :tools_reconfigured, %{})
      {:keep_state, d}
    else
      Logger.warning(
        "session #{d.id}: configure_tools refused (#{inspect(ev["message"] || ev["ev"])}); retried after the next turn"
      )

      Metrics.event(d.id, :tools_reconfigure_failed, %{})
      {:keep_state, %{d | pending_tools: d.pending_tools || tools}}
    end
  end

  # the history read for human-gated calls failed or was too big: run them without it. A too-big
  # history is not read again for gated calls for a while (it was re-downloaded on every call).
  defp hist_failed(e, ev, d) do
    d =
      if e == "frame_dropped" do
        Logger.warning(
          "session #{d.id}: jcode history over the frame cap (#{ev["bytes"]} bytes); gated tools run without it for #{div(@hist_big_ms, 60_000)} min"
        )

        Map.put(d, :hist_too_big, System.monotonic_time(:millisecond))
      else
        Logger.warning("session #{d.id}: get_history failed (#{inspect(ev["message"])}); gated tools run without it")
        d
      end

    {:keep_state, d |> Map.put(:hist_req, nil) |> Gate.run_gated()}
  end

  # J47: set_session_saved reply; jcode refuses while a turn runs, retried when it ends
  defp save_reply(ev, d) do
    d = Map.put(d, :save_req, nil)

    cond do
      ev["ev"] != "error" ->
        {:keep_state, d |> Map.put(:saved_jsid, d.jsid) |> Map.put(:save_pending, nil)}

      Regex.match?(~r/busy/i, to_string(ev["message"])) ->
        {:keep_state, Map.put(d, :save_pending, true)}

      true ->
        Logger.warning("session #{d.id}: set_session_saved failed: #{ev["message"]}")
        {:keep_state, Map.put(d, :save_pending, nil)}
    end
  end

  # the reply was too big to read (Conn dropped it): treat a dropped recovery
  # history as an error and forget a dropped foreign-prompt history request
  # an adopted session's first history: resume a last turn that failed under the TS host
  defp adopt_reply(ev_name, ev, st, d) do
    d = d |> Map.put(:adopt_req, nil) |> Map.put(:adopt_checked, true)

    d =
      if ev_name == "history" and History.unanswered?(ev["messages"] || []),
        do: %{
          d
          | follow_ups: :queue.in(%{"text" => @adopt_resume, "actor" => "system", "resume" => true}, d.follow_ups)
        },
        else: d

    if st == :idle,
      do: Delivery.kick_follow_up(d),
      else:
        (
          Persist.write_state(d, st)
          {:keep_state, d}
        )
  end

  defp hist_dropped(r, d) do
    cond do
      r == Map.get(d, :hist_req) -> {:keep_state, d |> Map.put(:hist_req, nil) |> Gate.run_gated()}
      true -> {:keep_state, d}
    end
  end

  # a tool_call too big to read: jcode waits for its result, so answer it with an error
  defp dropped(%{"orig_ev" => "tool_call", "call_id" => cid} = ev, d) when is_binary(cid) do
    Logger.warning("session #{d.id}: tool_call #{cid} over the frame cap (#{ev["bytes"]} bytes) answered with an error")

    H.tool_result(
      d,
      cid,
      "",
      "tool input too large (#{ev["bytes"]} bytes, the cap is 16 MiB): split it into smaller calls"
    )

    {:keep_state, d}
  end

  defp dropped(_ev, d), do: {:keep_state, d}

  # error reply to our send_message: release the caller
  defp working_reply(ev, d) do
    if Polianka.EdgeLink.Native.Turn.request_error?(ev) and ev["message"] != "Already processing a message" do
      Logger.warning("session #{d.id}: daemon refused a tool result: #{ev["message"]}")
      {:keep_state, d}
    else
      Turns.working_error(ev, d)
    end
  end

  defp history_reply(r, ev, d) do
    if r == Map.get(d, :hist_req),
      do: {:keep_state, History.foreign_users(Map.put(d, :hist_req, nil), ev["messages"] || []) |> Gate.run_gated()},
      else: {:keep_state, d}
  end
end
