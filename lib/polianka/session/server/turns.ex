defmodule Polianka.Session.Server.Turns do
  @moduledoc "Turn tracking for a session: turn accumulator, stall and continue timers, compaction."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.EdgeLink.Native.Turn
  alias Polianka.Harness.H
  alias Polianka.Jcode.Effort
  alias Polianka.Session.Server.{Fanout, Persist, Resume, ToolSetup}

  # per-turn notes for turn.ended (kept outside the Data struct): J16 reasoning closed into a
  # thinking row at the step's text / tool / turn end, C24 retries and an agent-declared quiet turn
  @step_ends ~w(text_done tool_start tool_call turn_done turn_failed turn_stopped)
  @turn_end_evs ~w(turn_done turn_failed turn_stopped)
  @compactions ~w(compaction compaction_start compaction_end compacted)
  @turn_ends ~w(turn_done turn_failed turn_stopped)
  # a turn a reload cut (the hub reattached or relaunched during it) that the daemon ended with a failure or a crash is
  # resumed with one poke; a stop the user asked for, or a cut that repeats @max_cut_streak times, is reported as before
  @cut_reasons ~w(failure crash)
  @max_cut_streak 3
  @compact_window_ms 180_000

  def turn_notes(d, %{"ev" => "reasoning_delta", "text" => x}) when is_binary(x),
    do: Map.put(d, :thinking, [Map.get(d, :thinking, []) | [x]])

  def turn_notes(d, %{"ev" => k} = ev) when k in @step_ends, do: quiet_note(close_thinking(d), ev)
  def turn_notes(d, %{"ev" => "connection_phase", "phase" => "retrying" <> _} = ev), do: retry_note(d, ev)

  def turn_notes(d, %{"ev" => "tool_done", "call_id" => c} = ev),
    do:
      quiet_note(
        d,
        Map.put(ev, "input", ev["input"] || (d.tool_in[c] && d.tool_in[c].input))
        |> Map.put_new("name", d.tool_in[c] && d.tool_in[c].name)
      )

  # J62 (TS jcode-root.ts:383): jcode pushed its discovered catalog: the picker re-reads it (bounded, 5 s)
  def turn_notes(d, %{"ev" => "runtime_info"}) do
    PoliankaWeb.Read.models_stale(d.id)
    d
  end

  def turn_notes(d, %{"ev" => "model_info"} = ev), do: model_note(d, ev)

  # J20 (TS jcode-map "compacted"): a compaction row in the transcript, counted for get_session_stats (compacted_note/2)
  def turn_notes(d, %{"ev" => "compacted"} = ev), do: compacted_note(d, ev)

  def turn_notes(d, _), do: d

  defp close_thinking(d) do
    case IO.iodata_to_binary(Map.get(d, :thinking, [])) do
      "" ->
        d

      t ->
        n = Map.get(d, :thinking_n, 0) + 1

        d
        |> Map.put(:thinking, [])
        |> Map.put(:thinking_n, n)
        |> Fanout.fanout(%{"ev" => "thinking", "text" => t, "id" => "#{d.jsid}:thinking:#{d.turns}:#{n}"})
    end
  end

  defp retry_note(d, ev) do
    r = Map.get(d, :retried) || %{"count" => 0}
    d = Map.put(d, :retried, Map.merge(r, %{"count" => r["count"] + 1, "label" => ev["phase"]}))
    # jcode-map.ts:461: a provider fallback is a model change divider
    case ev["phase"] do
      "retrying on " <> to ->
        Fanout.fanout(d, %{
          "ev" => "model_change",
          "text" => "Serving #{to}",
          "id" => "#{d.jsid}:serving:#{d.turns}:#{r["count"]}"
        })

      _ ->
        d
    end
  end

  defp model_note(d, ev) do
    Logger.info("session #{d.id}: request runs model #{ev["model"]} effort #{ev["reasoning_effort"]}")
    now = {ev["model"], ev["reasoning_effort"]}

    case Map.get(d, :model_seen) do
      nil -> first_model(d, ev, now)
      ^now -> same_model(d, ev, now)
      {m0, e0} -> changed_model(d, ev, now, m0, e0)
    end
  end

  # the first served model reaches the session row (no transcript divider): a spawn without a model
  # showed nothing (or only the planned default) until a switch
  defp first_model(d, ev, now) do
    d = Map.put(d, :model_seen, now)
    {m, e} = now

    if is_binary(m) or is_binary(e),
      do:
        Fanout.fanout(d, %{
          "ev" => "model_change",
          "silent" => true,
          "model" => (is_binary(m) && ToolSetup.model_spec(ev["provider"], m)) || nil,
          "level" => e,
          "id" => "#{d.jsid}:model:#{System.unique_integer([:positive])}"
        }),
      else: d
  end

  # the same model and effort again: no divider, but the node row is re-set to the level jcode runs (a planned,
  # recorded or adopted value may have overwritten it since the last change); a silent "applied" event, not a transcript row
  defp same_model(d, ev, {m, e}) do
    if is_binary(e),
      do:
        Fanout.fanout(d, %{
          "ev" => "applied",
          "model" => (is_binary(m) && ToolSetup.model_spec(ev["provider"], m)) || nil,
          "level" => e,
          "id" => "#{d.jsid}:applied:#{System.unique_integer([:positive])}"
        }),
      else: d
  end

  defp changed_model(d, ev, {m, e} = now, m0, e0) do
    d = Map.put(d, :model_seen, now)
    spec = ToolSetup.model_spec(ev["provider"], m)
    id = "#{d.jsid}:model:#{System.unique_integer([:positive])}"

    cond do
      m != m0 and is_binary(m) ->
        Fanout.fanout(d, %{
          "ev" => "model_change",
          "text" => spec,
          "model" => spec,
          "level" => Effort.from_wire(e),
          "id" => id
        })

      e != e0 and is_binary(e) ->
        Fanout.fanout(d, %{
          "ev" => "model_change",
          "text" => "thinking: #{Effort.from_wire(e)}",
          "level" => Effort.from_wire(e),
          "id" => id
        })

      true ->
        d
    end
  end

  defp compacted_note(d, ev) do
    d =
      if Map.get(d, :compact_state),
        do:
          Map.put(
            d,
            :compact_state,
            Polianka.Root.Compact.done(d.compact_state, ev["tokens_after"] || ev["estimated_tokens_after"])
          ),
        else: d

    n = Map.get(d, :compactions, 0) + 1
    msg = if is_binary(ev["message"]) and ev["message"] != "", do: ev["message"], else: "compacted"

    d
    |> Map.put(:compactions, n)
    |> Fanout.fanout(%{"ev" => "compaction", "text" => msg, "id" => "#{d.jsid}:compaction:#{d.turns}:#{n}"})
  end

  def quiet_note(d, %{"name" => name, "input" => input}) when name in ["hub_status", "contact_parent"] do
    a =
      case input do
        m when is_map(m) ->
          m

        x when is_binary(x) or is_list(x) ->
          case JSON.decode(IO.iodata_to_binary(x)) do
            {:ok, m} when is_map(m) -> m
            _ -> %{}
          end

        _ ->
          %{}
      end

    if a["quiet"] == true or a["turn_kind"] == "housekeeping", do: Map.put(d, :quiet, true), else: d
  end

  def quiet_note(d, _), do: d

  # a turn end settles everything sent into it (in flight inputs are in the jcode history now)
  # v2 settles an input by its command id (message_injected), so entries with an id stay until the daemon says so;
  # an input without one (a note, a digest, plain text) has nothing to settle it by and would be resent on every
  # reconnect for good: it is in the jcode history once the turn ended, so it leaves the list here
  def track_turn_end(d, %{"ev" => k}, _st) when k in @turn_end_evs and :erlang.map_get(:harness_branch, d) == :v2,
    do:
      d
      |> Map.update(:inflight, [], &Enum.filter(&1, fn m -> is_map(m) and is_binary(m["cmd_id"]) end))
      |> drop_taken_inputs()
      |> Map.put(:last_outcome, k)

  def track_turn_end(d, %{"ev" => k}, _st) when k in @turn_end_evs,
    do: d |> Map.put(:inflight, []) |> Map.put(:last_outcome, k)

  def track_turn_end(d, %{"ev" => k}, st) when k in @compactions and st in [:working, :waiting_ask],
    do: Map.put(d, :compaction_seq, Map.get(d, :turn_seq, 0))

  def track_turn_end(d, _ev, _st), do: d

  # an input the daemon accepted during an earlier turn has been through a whole turn since: it is in the jcode
  # history (or was discarded with a frame), so it leaves the list. One accepted during this turn waits for the next.
  defp drop_taken_inputs(d) do
    done = Map.get(d, :turns, 0)
    Map.update(d, :inflight, [], &Enum.reject(&1, fn m -> is_integer(m["accepted"]) and m["accepted"] < done end))
  end

  def continue_timer(d, %{"ev" => "turn_failed"}) do
    seq = Map.get(d, :turn_seq, 0)

    if Map.get(d, :compaction_seq) == seq,
      do: [{{:timeout, :continue}, Polianka.Config.get(:test_session_continue_ms), seq}],
      else: []
  end

  def continue_timer(_d, _ev), do: []

  def stall_ms, do: Polianka.Config.get(:test_session_stall_ms)

  def stall_timer(:working), do: [{{:timeout, :stall}, stall_ms(), nil}]
  def stall_timer(_), do: [{{:timeout, :stall}, :infinity, nil}]

  # turn accumulator (tools used, duration, cost) kept outside the Data struct so hot loads keep
  # working; a turn end carries its summary as "turn" (EdgeLink.Native emits turn.ended from it)
  # R15: frames of a compaction we asked for (H.cast "compact" at turn_done) are not a turn: a
  # failed compaction (e.g. the backend's summary request over the model's limit) is logged and
  # noted, never reported as "turn failed"; the next prompt ends the window
  def turn_track(d, %{"ev" => kind} = ev) when kind != "user" and :erlang.map_get(:compacting, d) != nil do
    t = Map.get(d, :turn)

    if not compacting?(d) or ((t && t.active) and not Map.get(d, :compact_turn, false)) do
      turn_track(Map.put(d, :compacting, nil), ev)
    else
      compaction_frame(Map.put(d, :compact_turn, true), kind, ev)
    end
  end

  def turn_track(d, %{"ev" => kind} = ev) do
    d = if kind == "user", do: Map.merge(d, %{compacting: nil, compact_turn: nil}), else: d
    t = Map.get(d, :turn) || Turn.new()
    ev = new_turn_mark(ev, t)
    t = if kind == "model_info" and is_binary(ev["model"]), do: Turn.set_model(t, ev["model"], ev["provider"]), else: t
    t = Turn.observe(t, ev)

    {t, ev} =
      if kind == "text_done",
        do:
          (case Turn.take_usage(t) do
             {nil, t} -> {t, ev}
             {u, t} -> {t, Map.put(ev, "usage", u)}
           end),
        else: {t, ev}

    ev = if kind == "turn_stopped", do: Map.put_new(ev, "id", "#{d.jsid}:turn_stopped:#{d.turns}"), else: ev
    if kind == "user", do: root_wake(d, &Polianka.Root.Server.turn_started(&1, d.id))
    # C17: the edge registry records first_turn_at (kickoff-on-restart only for sessions that never ran a turn)
    if kind == "user", do: Polianka.Edge.Runtime.turn_started(d.id)
    # C29: the edge registry closes an open studio turn (record + changed-files chip)
    if kind in @turn_ends, do: Polianka.Edge.Runtime.turn_ended(d.id)

    if kind in @turn_ends and not Map.has_key?(ev, "turn"),
      do: finish_turn(d, t, ev, kind),
      else: {Map.put(d, :turn, t), ev}
  end

  def turn_track(d, ev), do: {d, ev}

  # a user row that carries a command id: whether it opens the turn (`new_turn`) or is injected into a running
  # one (a steer); EdgeLink.Native turns it into `turn.started` for the message's `read` state
  defp new_turn_mark(%{"ev" => "user", "cmd_id" => c} = ev, %Turn{active: a}) when is_binary(c),
    do: Map.put(ev, "new_turn", not a)

  defp new_turn_mark(ev, _t), do: ev

  defp finish_turn(d, t, ev, kind) do
    started_wall = started_wall(t)

    # a cut turn is resumed, not reported: its one poke names the tool in flight (cut_settle/4)
    cut = cut_turn?(d, ev, kind)
    tool = if cut, do: in_flight_tool(d)
    {s, t} = Turn.finish(t, ev)
    s = if cut, do: Map.put(s, "outcome", "resumed"), else: s
    d = cut_settle(d, cut, kind, tool)
    # failed-turn auto-resume + manager wake (Root.Server.turn_ended/3): the plan rides on the
    # turn summary so EdgeLink.Native emits turn.ended.auto_resume / a notify-gated turn.error
    te = turn_end_summary(d, s, ev, kind)
    s = put_turn_fields(s, d, te, kind, started_wall)

    d = Map.merge(d, %{stop_by: nil, send_now_at: nil, retried: nil, quiet: nil, reload_turn: nil})

    s =
      case root_wake(d, &Polianka.Root.Server.turn_ended(&1, d.id, te)) do
        plan when is_map(plan) -> Map.put(s, "auto_resume", plan)
        _ -> s
      end

    d = d |> Map.put(:last_settled_at, System.system_time(:millisecond)) |> Map.put(:turn_actor, nil)
    {Map.put(d, :turn, t), Map.put(ev, "turn", s)}
  end

  defp started_wall(t) do
    t.started_ms && System.system_time(:millisecond) - (System.monotonic_time(:millisecond) - t.started_ms)
  end

  defp turn_end_summary(d, s, ev, kind) do
    %{
      "outcome" => s["outcome"] || %{"turn_failed" => "errored", "turn_stopped" => "aborted"}[kind] || "done",
      "error" => s["error"] || ev["reason"] || ev["error"],
      "name" => Map.get(d, :name),
      "last_text" => s["last_text"],
      "stopped_by" => ev["stopped_by"] || ((kind == "turn_stopped" and d.send_now_at == nil) && d.stop_by) || nil,
      # C30: an unsandboxed session's turn is audited at once (no throttle)
      "unsandboxed" => Map.get(d, :sandbox) == nil
    }
  end

  defp put_turn_fields(s, d, te, kind, started_wall) do
    s
    |> put_some("stopped_by", te["stopped_by"])
    |> put_some("interrupted_by", kind == "turn_stopped" && Map.get(d, :send_now_at) && "send_now")
    |> put_some("retried", Map.get(d, :retried))
    |> put_some("quiet", Map.get(d, :quiet))
    |> put_some("name", Map.get(d, :name))
    |> put_some("role", d.role && to_string(d.role))
    |> put_some("settle", settle_signals(d, started_wall))
  end

  # the daemon ended the turn with a failure or crash that nobody asked for, during a turn a reload spanned
  # (reload_turn, set by Connect.relaunch_notes/4)
  defp cut_turn?(d, ev, "turn_stopped") do
    ev["reason"] in @cut_reasons and ev["stopped_by"] == nil and d.stop_by == nil and d.send_now_at == nil and
      Map.get(d, :reload_turn) == true and Map.get(d, :cut_streak, 0) < @max_cut_streak
  end

  defp cut_turn?(_d, _ev, _kind), do: false

  # the tool still in flight at the cut (tool_done removes a finished call from tool_in)
  defp in_flight_tool(d) do
    case Enum.at(Map.to_list(Map.get(d, :tool_in, %{})), -1) do
      {_cid, %{name: n}} when is_binary(n) -> n
      _ -> nil
    end
  end

  # the one poke replaces older resume notes (Resume.queue_cut/2)
  # the streak counts cuts in a row; any other turn end resets it
  defp cut_settle(d, true, _kind, tool) do
    d
    |> Resume.queue_cut(tool)
    |> Map.put(:cut_poke, true)
    |> Map.update(:cut_streak, 1, &(&1 + 1))
  end

  defp cut_settle(d, false, _kind, _tool), do: Map.put(d, :cut_streak, 0)

  # D65 (TS children.ts waitingWhy): this run's settle signals; a report.json written this run makes
  # the settle final, armed watches owned by the session make it an interim `waiting`.
  # The signals read the file system and the watch list: they run in a task with a deadline, so a
  # stalled disk costs the turn end at most @settle_io_ms (no final report, no watches) and never
  # freezes the session process.
  @settle_io_ms 1_500

  @doc false
  def settle_signals(d, started_wall) do
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> read_settle_signals(d, started_wall) end)

    case Task.yield(task, @settle_io_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, signals} ->
        signals

      other ->
        Logger.warning("session #{d.id}: settle signals not read within #{@settle_io_ms} ms (#{inspect(other)})")
        %{"final_report" => false, "watches" => 0}
    end
  end

  defp read_settle_signals(d, started_wall) do
    name = Map.get(d, :name) || d.id

    final? =
      with cwd when is_binary(cwd) <- d.cwd,
           folder when is_binary(folder) <- ToolSetup.topic_folder(cwd) || cwd,
           {:ok, %File.Stat{mtime: mt}} <-
             File.stat(Path.join([folder, "dev", "sessions", to_string(name), "report.json"]), time: :posix) do
        mt * 1000 >= (started_wall || 0) - 1000
      else
        _ -> false
      end

    watches =
      try do
        case Polianka.Edge.Runtime.Hosts.watches(d.topic || d.id) do
          nil -> 0
          hub -> hub |> Polianka.Watches.list() |> Enum.count(&(&1["owner"] == d.id and &1["state"] in [nil, "armed"]))
        end
      catch
        _, _ -> 0
      end

    %{"final_report" => final?, "watches" => watches}
  end

  # R15 dropped (Lili, 2026-11-23): jcode sessions manage their own context (billion-context compress
  # nudges and auto-fold); the hub never asks a jcode session to compact. Kept as a no-op so state
  # and callers from before a hot load stay valid.
  @doc false
  def maybe_compact(d, _t), do: d

  # J22/B89: pi's getContextUsage shape (get_session_stats contextUsage), nil before any usage
  def context_usage(%Turn{} = t) do
    case Turn.context(t) do
      nil -> nil
      c -> %{"tokens" => c["tokens"], "contextWindow" => c["context_window"], "percent" => c["percent"]}
    end
  end

  def context_usage(_), do: nil

  # best effort: never let the root (or its absence) break the session loop
  def root_wake(d, f) do
    with topic when is_binary(topic) <- Map.get(d, :topic),
         pid when is_pid(pid) <- Polianka.Locality.root_server(topic) do
      try do
        f.(pid)
      catch
        _, _ -> nil
      end
    else
      _ -> nil
    end
  end

  def usage_info(nil), do: %{model: nil, provider: nil, cost: nil}
  def usage_info(t), do: %{model: t.model, provider: t.provider, cost: Polianka.EdgeLink.Native.Cost.stats(t.cost)}

  def working_error(ev, d) do
    case :queue.out(d.accept_q) do
      {{:value, from}, q} ->
        :gen_statem.reply(from, {:error, ev["message"]})
        d = %{d | accept_q: q}
        Persist.write_state(d, :idle)
        {:next_state, :idle, d}

      {:empty, _} ->
        {:keep_state, Fanout.fanout(d, ev)}
    end
  end

  @doc false
  # a compaction we asked for is still running (its frames are not a turn); 3 min at most
  def compacting?(d) do
    case Map.get(d, :compacting) do
      at when is_integer(at) -> System.monotonic_time(:millisecond) - at < @compact_window_ms
      _ -> false
    end
  end

  @doc false
  # one frame inside a compaction window: errors and turn ends close it without a turn summary
  def compaction_frame(d, kind, ev) do
    cond do
      kind == "error" or kind == "turn_failed" ->
        why = Turn.reason_text(ev, "compaction #{kind}")
        Logger.warning("session #{d.id}: compaction failed: #{why}")

        {Map.merge(d, %{compacting: nil, compact_turn: nil}) |> Map.put(:compact_failed, why),
         Map.put(ev, "compaction", true)}

      kind in ~w(turn_done turn_stopped compacted compact_result) ->
        {Map.merge(d, %{compacting: nil, compact_turn: nil}), Map.put(ev, "compaction", true)}

      true ->
        {d, ev}
    end
  end

  # One line, folded into a queued resume note when there is one, else queued on its own.
  @doc false
  def lost_notice(d, note) do
    case H.lost_text(note) do
      nil ->
        d

      line ->
        Logger.info("session #{d.id}: #{line}")

        case :queue.out(d.follow_ups) do
          {{:value, %{"resume" => true} = f}, rest} ->
            %{d | follow_ups: :queue.in_r(Map.update!(f, "text", &(line <> "\n" <> &1)), rest)}

          _ ->
            %{d | follow_ups: :queue.in(%{"text" => line, "actor" => "system"}, d.follow_ups)}
        end
    end
  end
end
