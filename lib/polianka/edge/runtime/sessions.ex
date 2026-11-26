defmodule Polianka.Edge.Runtime.Sessions do
  @moduledoc false
  # Moved verbatim from Runtime (step 03): the checks below are disabled for the moved code, split planned in step 16.
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Jcode.Daemon
  require Logger
  alias Polianka.Access.Apply, as: AccessApply
  alias Polianka.Edge.Commands.Autonomy
  alias Polianka.Edge.Runtime.Confirm
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.EdgeStore
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Cmd
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Mirror
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Rpc
  alias Polianka.Edge.Runtime.Stale
  @call_ms 5_000
  @live ~w(starting live)
  # TS root.ts:1166-1171 + traceToManager (root.ts:4542): Lili's direct message to a child also reaches the
  # topic manager as a muted, passive line `trace: Lili → <name> "<text>" [<ref>]`. It never wakes the
  # manager: the line is a next-turn note (add_note) and a transcript row (custom, custom_type polianka.trace
  # on the manager). Once per command: a replay with the same command id adds nothing.
  @trace_chars 200
  # access changed on a live session: restart its daemon (new sandbox) without cutting running work.
  # A relaunch kills the daemon's kernel and background tasks, so (access-v2-fix shape 2):
  #   * a session that asked (access_boundary, an answered request) relaunches at its next tool-call
  #     boundary, and only once no background task runs;
  #   * every other change (a grant it did not ask for, a stale sandbox found by the root watch, a
  #     shared-daemon move) waits until no turn and no background task runs;
  #   * no deadline or cap ever relaunches a session that is still busy: it keeps waiting.
  # access_now without the boundary API (test doubles only) applies at once.
  # restart reasons that move a session onto the current jcode build: a stale-build relaunch waits for a quiet
  # run, a topic restart (its manager restarted or reopened) waits only for the turns on the run
  @stale_reasons ["stale_build", "topic_restart", "manager_close"]

  @doc false
  def set_session_autonomy(st, c, node, lv) do
    s = st.sessions[node]
    st = Runtime.update(st, node, %{"autonomy" => lv})
    eff = effective_autonomy(st, st.sessions[node])
    Mirror.safe_held(node, eff == "hold")
    for {t, p} <- Autonomy.session_events(c, node, s["autonomy"], lv, eff), do: Runtime.publish(st, s, t, p)
    {ok(%{"session" => node, "level" => lv, "effective" => eff}), flush_held(st, node)}
  end

  @doc false
  def publish_topic_autonomy(st, topic) do
    for s <- Map.values(st.sessions), s["topic"] == topic do
      eff = effective_autonomy(st, s)
      Mirror.safe_held(s["id"], eff == "hold")
      Runtime.publish(st, s, "session.status", %{"autonomy_effective" => eff})
    end
  end

  @doc false
  def wait_up(m, sid, every, deadline) do
    cond do
      Answers.safe_info(m, sid) != nil -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(every); wait_up(m, sid, every, deadline)
    end
  end

  @doc false
  def set_access(st, sid, s, acc, widened?, c) do
    acc = keep_cwd(acc, s["access"])
    ch = AccessApply.change(Map.put(s, "id", sid), acc, live: s["status"] in @live, widened: widened?,
           actor: c["actor"], via: c["via"], added_before: (st.sessions[sid] || %{})["access_added"] || [])
    st = Runtime.update(st, sid, ch.fields)
    Runtime.publish(st, s, "session.access_changed", ch.event)
    st = case ch.action do {:relaunch_when_idle, ^sid} -> restart_when_idle(st, sid); :next_start -> st end
    {ok(%{"session" => sid, "access" => acc, "widened" => widened?, "applies" => ch.event["applies"]}), st}
  end

  @doc false
  def access_added(from, to), do: AccessApply.added(from, to)

  @doc false
  def applied_notice([]), do: "access applied"
  def applied_notice(added), do: "access applied: " <> Enum.join(added, ", ")

  # B34 (TS ff35c45): an access edit without a cwd keeps the session's previous cwd
  @doc false
  def keep_cwd(%{} = acc, %{"cwd" => cwd}) when is_binary(cwd) and cwd != "" do
    if acc["cwd"] in [nil, ""], do: Map.put(acc, "cwd", cwd), else: acc
  end

  def keep_cwd(acc, _), do: acc

  @doc false
  # an explicit resume answers with its first start: the caller (Lili, the manager, the web UI) sees
  # "resume failed: <reason>" instead of an accepted resume whose start fails in the background
  def await_start(server, sid, reply, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    poll_start(server, sid, reply, deadline)
  end

  @doc false
  def poll_start(server, sid, reply, deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    {m, status} = GenServer.call(server, {:start_view, sid}, @call_ms)
    cond do
      not (Code.ensure_loaded?(m) and function_exported?(m, :resume_wait, 2)) -> reply
      status == "failed" -> err("resume failed: the session could not be started")
      left <= 0 -> Map.put(reply, "starting", true)
      true ->
        case m.resume_wait(sid, left) do
          :ok -> reply
          {:ok, :starting} -> Map.put(reply, "starting", true)
          {:error, "session not running"} -> Process.sleep(min(200, max(left, 1))); poll_start(server, sid, reply, deadline)
          {:error, why} -> err("resume failed: #{why}")
        end
    end
  end

  @doc false
  def do_resume(sid, s0, st, extra \\ []) do
    if st.sessions[sid]["stopping"] == true do
      # its stop still runs off the runtime (finalize_stop): resume once stop_done/2 says it is done
      held = st.sessions[sid]["resume_pending"] || []
      {ok(%{"session" => sid, "pending" => true}), Runtime.update(st, sid, %{"resume_pending" => held ++ extra})}
    else
      start_resume(sid, s0, st, extra)
    end
  end

  @doc false
  def start_resume(sid, s0, st, extra) do
    # H3: messages held by an earlier failed launch go first, once
    {held, s0} = take_held(s0)
    extra = held ++ extra
    st = if held != [], do: Runtime.update(st, sid, %{"pending_extra" => nil}), else: st

    case s0 do
      nil -> {err("resume: unknown session #{inspect(sid)}"), st}
      %{"cwd" => _} = s ->
        m = Runtime.mod(st)
        start = Runtime.start_fun(st.o)
        kick = kickoff?(s)
        Runtime.run(st, fn ->
          # session setup (child home, policy, sandbox) is file work: it runs in the task, not the runtime
          opts = Launch.session_opts(st, s)
          r =
            case start.(Launch.with_prompt(opts, st, s)) do
              {:error, {:already_started, _}} -> m.resume(sid)
              r -> r
            end
          # C17: never ran a turn (TS kickoffFromCard): its task card is the first message again
          if kick, do: m.send_message(sid, Prompts.task_card(s["name"], s["spawn"]))
          Enum.each(extra, &m.send_message(sid, &1))
          r
        end)
        st = Runtime.update(st, sid, %{"status" => "live"})
        Runtime.publish(st, s, "session.resumed", %{"reason" => "resumed"})
        Roots.attached(st, st.sessions[sid])
        # a reopened or restarted manager brings its topic's children onto the current jcode build
        st = if s["role"] in ["manager", "root"], do: st |> Stale.resume_closed(s["topic"]) |> Stale.queue_topic_stale(s["topic"]), else: st
        {ok(%{"session" => sid}), st}
      s ->
        {ok(%{"session" => sid}), Launch.launch(Runtime.update(st, sid, %{"status" => "starting"}), s, kickoff?(s), extra)}
    end
  end

  # H3: messages kept by a launch that failed
  @doc false
  def take_held(%{"pending_extra" => [_ | _] = held} = s), do: {held, Map.delete(s, "pending_extra")}
  def take_held(s), do: {[], s}

  # still starting (worktree, process, task card): hold the message until it is live, so the
  # task card stays the first prompt and nothing is sent to a process that is not there yet
  @doc false
  def starting_hold?(%{"status" => "starting"}, r) when is_map(r), do: r["type"] != "abort"
  def starting_hold?(_, _), do: false

  @doc false
  def hold_starting(st, r, c, cid) do
    note_human(st, sid(c), r, c)
    {rn, st1} = Notes.with_notes(st, sid(c), r)
    s0 = st1.sessions[sid(c)]
    q = (s0["pending_rpc"] || []) ++ [%{"r" => rn, "cid" => cid, "actor" => c["actor"]}]
    st2 = Runtime.update(st1, sid(c), %{"pending_rpc" => q})
    {ok(%{"session" => sid(c), "accepted" => true, "queued" => true}), human_control(input_events(st2, sid(c), r, c, cid, "starting"), sid(c), r, c)}
  end

  # TS children.ts:2694-2703: Lili's message to a hostless session whose host died (errored), that she
  # stopped (paused) or that finished before a restart (paused, settled) is the Retry: it starts the session and is its first message
  @doc false
  def send_live(st, r, c, cid) do
    note_human(st, sid(c), r, c)
    {rn, st1} = Notes.with_notes(st, sid(c), Launch.with_prompt_refresh(st, sid(c), r))
    case Answers.with_live(c, st1, fn s -> Answers.deliver(st1, sid(c), fn -> Rpc.rpc(st1, s, rn, cid, c["actor"]) end, on_fail: Runtime.delivery_failed(st1, s, c, cid)) end) do
      {%{"accepted" => true} = reply, st1} ->
        reply = busy_reply(reply, st1, sid(c))
        # a message to a busy session is shown queued, whether it steers at the next tool step or waits for
        # the turn to end: it is never silently "delivered" while it only sits in jcode's queue
        how = if reply["queued"], do: "queued"
        {reply, human_control(input_events(st1, sid(c), r, c, cid, how), sid(c), r, c)}
      {_, _} = res when st1 != st -> put_elem(res, 1, st)
      res -> res
    end
  end

  # the sender learns its message waits: "queued: <session> is busy (<why>)"
  @doc false
  def busy_reply(reply, st, sid) do
    m = Runtime.mod(st)
    # only a hint for the sender: never wait long on a busy session server inside the runtime call
    case Answers.quick_info(m, sid) do
      %{busy: why} when is_binary(why) ->
        name = get_in(st.sessions, [sid, "name"]) || sid
        Map.merge(reply, %{"queued" => true, "detail" => "queued: #{name} is busy (#{why})"})
      _ -> reply
    end
  end

  @doc false
  def message_starts?(st, sid, r, c) do
    s = st.sessions[sid]
    is_map(s) and is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"]) and
      ((s["status"] in ["failed", "paused"] and human_actor?(c)) or (s["status"] == "paused" and s["status_reason"] == "settled"))
  end

  @doc false
  def start_for_message(st, sid, r, c, cid) do
    s = st.sessions[sid]
    detail = cond do
      s["status"] == "failed" -> "its host had stopped: starting it now"
      s["status_reason"] == "settled" -> "session finished before a restart: starting it now"
      true -> "session was stopped: resuming it with this message"
    end
    note_human(st, sid, r, c)
    {_, st} = do_resume(sid, s, st, [r["message"]])
    st = input_events(st, sid, r, c, cid)
    {ok(%{"session" => sid, "queued" => true, "pending" => true, "detail" => detail}), st}
  end

  @doc "Outstanding-work snapshot for `sid` (C39): `rt` has `agents`, `jobs` (running names), optional `active`/`tools`."
  def work(server \\ Runtime, sid, rt) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:work, sid, rt})
    :ok
  end

  @doc "Turn-end signal from Session.Server (C29): closes an open studio turn."
  def turn_ended(server \\ Runtime, sid) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:turn_ended, sid})
    :ok
  end

  @doc """
  C29 (TS studiort.ts begin, children.ts tool_execution_start): before a studio session's first
  bash/write/edit of a turn. Returns `{:snap, cwd}` once per turn (the caller snapshots with
  `Polianka.Studio.Turns.begin/1` and reports it via `studio_opened/3` before the tool runs), else `:none`.
  """
  def studio_checkpoint(server \\ Runtime, sid) do
    if GenServer.whereis(server), do: GenServer.call(server, {:studio_checkpoint, sid}, 5_000), else: :none
  catch
    :exit, _ -> :none
  end

  @doc "The checkpoint snapshot taken for `studio_checkpoint/2`."
  def studio_opened(server \\ Runtime, sid, open) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:studio_opened, sid, open})
    :ok
  end

  @doc false
  def studio_cwd(st, sid) do
    case st.sessions[sid] do
      %{"cwd" => cwd, "role" => r} = s when is_binary(cwd) and r not in ["root", "manager"] ->
        if studio?(s) and s["studio_open"] == nil and st.o[:studio] != false, do: cwd
      _ -> nil
    end
  end

  @doc false
  def studio?(s), do: (s["mode"] || get_in(s, ["spawn", "mode"])) == "studio"

  @doc "Turn-start signal from Session.Server (C17): records `first_turn_at` once."
  def turn_started(server \\ Runtime, sid) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:turn_started, sid})
    :ok
  end

  @doc false
  # a session that never ran a turn gets its task card again on restart (TS children.ts retryStart / resume)
  def kickoff?(s), do: s["first_turn_at"] in [nil, ""] and (s["cost_usd"] || 0) == 0 and is_map(s["spawn"]) and s["spawn"]["task"] not in [nil, ""]

  # a session that does not answer within 250 ms counts as busy: its stop waits for the turn end (wait_idle)
  # instead of holding the runtime for the 5 s default
  @doc false
  def busy?(st, sid), do: busy_why(st, sid) != nil

  # why the session counts as busy (named in the stale-build rows), nil when it is idle
  @doc false
  def busy_why(st, sid) do
    case info_within(Runtime.mod(st), sid, 250) do
      :timeout -> "no answer within 250 ms"
      %{status: s} when s in [:working, :waiting_ask, :connecting] -> Atom.to_string(s)
      _ -> nil
    end
  end

  @doc false
  def info_within(m, id, ms) do
    if Code.ensure_loaded?(m) and function_exported?(m, :info, 2) do
      try do
        m.info(id, ms)
      catch
        :exit, {:timeout, _} -> :timeout
        _, _ -> nil
      end
    else
      Answers.safe_info(m, id)
    end
  end

  @doc false
  def descendants(st, sid) do
    kids = for {_, s} <- st.sessions, s["parent"] == sid, do: s
    Enum.flat_map(Enum.sort_by(kids, & &1["id"]), &[&1 | descendants(st, &1["id"])])
  end

  @doc false
  def complete_children(st, sid, when_, c) do
    Enum.reduce(descendants(st, sid), {[], st}, fn k, {done, st} ->
      if k["status"] in @live and not is_map(k["completing"]) do
        a = %{"when" => when_, "children" => "keep", "parent_completed" => sid}
        {r, st} = Cmd.apply_cmd("complete_session", Map.merge(c, %{"session" => k["id"], "node" => k["id"], "args" => a}), st)
        {if(r["pending"], do: done, else: done ++ [k["id"]]), st}
      else
        {done, st}
      end
    end)
  end

  # the stop + registry side of a kill or completion
  @doc false
  def finalize_stop(st, op, s, comp, reason) do
    sid = s["id"]
    {status, type, p} =
      if op == "kill",
        do: {"killed", "session.stopped", %{"reason" => reason || "killed"}},
        else: {"completed", "session.completed", Map.take(comp, ~w(outcome parent_completed))}
    st = Runtime.update(st, sid, %{"status" => status, "completing" => nil, "stopping" => true})
    # quiet: core already recorded the lifecycle event (hub_kill / hub_session on core)
    if comp["quiet"] != true, do: Runtime.publish(st, s, type, p)
    st = if op == "kill", do: st,
           else: Notes.session_delta(st, s, "✔ #{s["name"] || sid} complete" <> if(is_binary(comp["outcome"]) and comp["outcome"] != "", do: ": " <> String.slice(comp["outcome"], 0, 300), else: ""))
    # the session's watches end with it (unless registered with on_owner_end: keep)
    topic = s["topic"]
    Runtime.run(st, fn -> if hub = Hosts.watches(topic), do: Polianka.Watches.owner_ended(hub, sid, status) end)
    # the stop (terminate writes the session to disk) and the tmp cleanup run off this process; stop_done/2 follows
    me = self()
    stop = Runtime.stop_fun(st.o)
    Runtime.run(st, fn ->
      try do
        stop.(sid)
        Runtime.clean_tmp_after(st, s, op)
      after
        send(me, {:stop_done, sid})
      end
    end)
    {status, st}
  end

  # the stop of a killed or completed session is done: a resume (or reopen) that waited for it runs now
  @doc false
  def stop_done(st, sid) do
    case st.sessions[sid] do
      %{"resume_pending" => extra} when is_list(extra) ->
        st = Runtime.update(st, sid, %{"stopping" => nil, "resume_pending" => nil})
        {_, st} = do_resume(sid, st.sessions[sid], st, extra)
        st

      _ ->
        Runtime.update(st, sid, %{"stopping" => nil})
    end
  end

  @doc false
  def finalize_pending(st, sid) do
    case st.sessions[sid] do
      %{"completing" => %{} = comp, "status" => s0} = s when s0 in @live -> elem(finalize_stop(st, "complete_session", s, comp, nil), 1)
      _ -> st
    end
  end

  # ------------------------------------------------------------ pause / hold helpers

  # TS stopped_by: Lili's abort of a working session parks agent deliveries until she speaks again
  @doc false
  def human_control(st, sid, r, c) do
    human? = c["actor"] in [nil, "human", "lili"]
    s = st.sessions[sid]
    send_now? = r["send_now"] == true
    case r["type"] do
      "abort" when human? and not send_now? ->
        if match?(%{status: :working}, Answers.safe_info(Runtime.mod(st), sid)) do
          by = reject_nil(%{"by" => "lili", "via" => c["via"], "at" => System.os_time(:millisecond), "cmd" => c["cmd_id"] || c["id"]})
          Runtime.publish(st, s, "control.applied", %{"cmd" => by["cmd"], "op" => "abort", "node" => sid, "affected" => [sid], "initiator" => c["actor"], "stopped_by" => by})
          Runtime.update(st, sid, %{"stopped_by" => by})
        else
          st
        end
      t when human? and t in ["prompt", "follow_up", "steer", nil] ->
        if s["stopped_by"], do: flush_held(Runtime.update(st, sid, %{"stopped_by" => nil}), sid), else: st
      _ -> st
    end
  end

  # Lili's prompt reaches the session's human-input gates before the send (hub_session, hub_delegate)
  @doc false
  def note_human(st, sid, r, c) do
    m = Runtime.mod(st)
    if is_map(st.sessions[sid]) and is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"]) and
         c["actor"] in [nil, "human", "lili"] do
      # a cast when possible: a busy session server must not stall the runtime (and every send behind it)
      cond do
        function_exported?(m, :note_human_async, 2) -> m.note_human_async(sid, r["message"])
        function_exported?(m, :note_human, 2) -> try do m.note_human(sid, r["message"]) catch _, _ -> :error end
        true -> :ok
      end
    end
  end

  # R2/R3: Lili's prompt is recorded (input.received closes her open reports) and its hand-off
  # to the daemon confirmed (input.delivered)
  @doc false
  def input_events(st, sid, r, c, cid, how \\ nil) do
    case input_publish(st, sid, r, c, cid, how) do
      nil -> st
      s -> input_book(st, s, r, cid)
    end
  end

  # input.received then input.delivered for one of Lili's messages (publish is non-blocking); nil otherwise
  @doc false
  def input_publish(st, sid, r, c, cid, how) do
    s = st.sessions[sid]
    if s && r["type"] in ["prompt", "follow_up", "steer", nil] && is_binary(r["message"]) && c["actor"] in [nil, "human", "lili"] do
      base = reject_nil(%{"node" => sid, "cmd" => cid, "via" => c["via"]})
      received = Map.merge(base, %{"actor" => "human", "kind" => r["type"] || "prompt", "text" => r["message"]})
      delivered = Map.merge(base, %{"how" => how || if(held?(st, sid), do: "held", else: r["type"] || "prompt")})
      Runtime.publish(st, s, "input.received", received)
      Runtime.publish(st, s, "input.delivered", delivered)
      s
    else
      if p = Confirm.delivered(s, r, c, cid, how), do: Runtime.publish(st, s, "input.delivered", p)
      nil
    end
  end

  # runtime-side bookkeeping for a delivered message: a manager's named-children notes, then the trace line
  @doc false
  def input_book(st, s, r, cid) do
    if s["role"] in ["manager", "root"], do: note_named(st, s, r["message"])
    trace_to_topic(st, s, r, cid)
  end

  @doc false
  def trace_to_topic(st, s, r, cid) do
    root = Roots.topic_root(st, s["topic"])
    text = r["message"] |> String.replace(~r/\s+/u, " ") |> String.trim()
    key = if cid, do: to_string(cid)

    cond do
      root == nil or s["role"] in ["manager", "root"] -> st
      text == "" or trace_hidden?(text) -> st
      key != nil and key in (root["trace_seen"] || []) -> st
      true ->
        name = (s["name"] || s["id"]) |> to_string() |> String.replace(~r/\s+/u, "-")
        said = if String.length(text) > @trace_chars, do: String.slice(text, 0, @trace_chars) <> "…", else: text
        line = ~s(trace: Lili → #{name} "#{said}") <> if(key, do: " [#{key}]", else: "")
        at = DateTime.utc_now() |> DateTime.to_iso8601()
        row = %{"id" => "tr_" <> (key || Integer.to_string(System.unique_integer([:positive]))), "custom_type" => "polianka.trace", "text" => line, "ts" => at, "ref" => s["id"]}
        pub = fn -> Runtime.publish(st, root, "custom", row) end
        if is_function(st.o[:publish], 3) or st.o[:deliver] == :inline, do: pub.(), else: Runtime.background(pub)
        st = Notes.add_note(st, root["id"], "trace", line)
        if key, do: Runtime.update(st, root["id"], %{"trace_seen" => Enum.take((root["trace_seen"] || []) ++ [key], -200)}), else: st
    end
  end

  # the sender's own button and hub-written texts are not traced (TS isButtonPress); notes.ex hides the same prefixes
  @doc false
  def trace_hidden?(t), do: String.starts_with?(t, ["[polianka", "Resume your task.", "rejected \""])

  # R2 (root.ts noteNamedSessions): Lili naming a live child in a manager message gets that child a passive note
  @doc false
  def note_named(st, mgr, text) do
    gist = text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 140)
    for id <- named_children(st, mgr["topic"], mgr["id"], text),
        do: Runtime.host_note(st, Runtime.mod(st), id, ~s([polianka] Lili said to the manager, naming you: "#{gist}"), false)
  end

  @doc false
  def human_actor?(c), do: c["actor"] in ["human", "lili"]

  @doc false
  def delegated?(a), do: a["actor"] == "manager" and a["via"] == "delegation"

  @doc false
  def named_children(st, topic, mgr_id, text), do: Confirm.named_children(Map.values(st.sessions), topic, mgr_id, text, @live)

  @doc false
  def pause_one(st, sid, reason, c, extra) do
    s = st.sessions[sid]
    Runtime.stop_fun(st.o).(sid)
    st = Runtime.update(st, sid, Map.merge(%{"status" => "paused", "status_reason" => reason}, extra))
    Runtime.publish(st, s, "session.paused", %{"reason" => reason, "actor" => c["actor"], "via" => c["via"]})
    st
  end

  @doc false
  def set_topic_autonomy(st, topic, lv, c, why) do
    from = get_in(st.autonomy, ["topics", topic])
    st = %{st | autonomy: Map.update(st.autonomy, "topics", %{topic => lv}, &Map.put(&1, topic, lv))}
    save_autonomy(st)
    p = %{"node" => nil, "scope" => "topic", "topic" => topic, "from" => from, "to" => lv, "effective" => lv || "assume", "actor" => c["actor"], "via" => c["via"]}
    p = if why, do: Map.put(p, "why", %{"summary" => why, "by" => "human"}), else: p
    Runtime.publish(st, %{"id" => topic, "topic" => topic}, "autonomy.changed", p)
    st
  end

  # the legacy blob (rollback safe) plus one key per topic, so a topic's change rewrites only its own row on read
  @doc false
  def save_autonomy(st) do
    :ok = EdgeStore.kv_put(st.db, "autonomy", st.autonomy)
    topics = Autonomy.topics(st.autonomy)
    for t <- topics, do: :ok = EdgeStore.kv_put(st.db, Autonomy.key(t), Autonomy.slice(st.autonomy, t))
    :ok = EdgeStore.kv_put(st.db, "autonomy_topics", topics)
  end

  @doc false
  def load_autonomy(db) do
    slices = for t <- EdgeStore.kv_get(db, "autonomy_topics") || [], sl = EdgeStore.kv_get(db, Autonomy.key(t)), into: %{}, do: {t, sl}
    Autonomy.merge(EdgeStore.kv_get(db, "autonomy") || %{}, slices)
  end

  @doc false
  def effective_autonomy(st, s), do: s["autonomy"] || get_in(st.autonomy, ["topics", s["topic"] || ""]) || "assume"

  # agent deliveries wait while Lili stopped the session or it is on hold
  @doc false
  def held?(st, sid) do
    case st.sessions[sid] do
      nil -> false
      s -> is_map(s["stopped_by"]) or effective_autonomy(st, s) == "hold"
    end
  end

  @doc false
  def hold_input(st, sid, text, wake?),
    do: Runtime.update(st, sid, %{"held" => (st.sessions[sid]["held"] || []) ++ [%{"text" => text, "wake" => wake?}]})

  # the hold ended (or Lili spoke): held deliveries go out in order, one queued message each
  @doc false
  def flush_held(st, sid) do
    s = st.sessions[sid]
    case s && s["held"] do
      [_ | _] = held ->
        if held?(st, sid) or not Roots.live?(st, sid) do
          st
        else
          m = Runtime.mod(st)
          Enum.each(held, fn h -> flush_one(st, sid, m, h["text"]) end)
          Runtime.update(st, sid, %{"held" => []})
        end
      _ -> st
    end
  end

  # held / after-restart messages carry a command id and are confirmed (command log, G5)
  @doc false
  def flush_one(st, sid, m, text) do
    cid = Confirm.send_text(m, sid, text, &Answers.deliver(st, sid, &1))
    s = st.sessions[sid]
    if cid && s, do: Runtime.publish(st, s, "input.delivered", %{"node" => sid, "cmd_id" => cid, "how" => "sent"})
  end

  @doc false
  def flush_topic(st, topic),
    do: Enum.reduce(for(s <- Map.values(st.sessions), s["topic"] == topic, do: s["id"]), st, &flush_held(&2, &1))

  @doc false
  def restart_when_idle(st, sid) do
    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500
    s = st.sessions[sid]
    Logger.info("edge runtime: #{sid} access restart pending (now=#{inspect(s["access_now"])}, boundary=#{inspect(s["access_boundary"])}, api=#{boundary_api?(m)})")
    cond do
      # a stale-build relaunch waits until its run is quiet (run_quiet?/2), never on a tool boundary
      s["restart_reason"] in @stale_reasons ->
        build_every = st.o[:build_poll_ms] || 5_000
        wait = if s["restart_reason"] in ["topic_restart", "manager_close"], do: &Stale.wait_turns/3, else: &Stale.wait_quiet/3

        Runtime.run(st, fn ->
          wait.(st, sid, build_every)
          Logger.info("edge runtime: #{sid} is idle, relaunching onto the current jcode build")
          send(me, {:access_restart, sid})
        end)
      s["access_boundary"] == true and boundary_api?(m) ->
        cap = st.o[:boundary_wait_ms] || 30 * 60_000
        Runtime.run(st, fn ->
          r = try do m.at_tool_boundary(sid, {Polianka.Edge.Runtime.Sessions, :boundary_reached, [me, sid]}) catch k, e -> Logger.warning("edge runtime: #{sid} at_tool_boundary #{inspect(k)} #{inspect(e)}"); :now end
          Logger.info("edge runtime: #{sid} tool boundary: #{inspect(r)}")
          # a tool still running after the cap: fall back to waiting for idle, never cut it
          if r == :pending, do: Process.send_after(me, {:access_restart_idle, sid}, cap), else: send(me, {:access_boundary_hit, sid})
        end)
      s["access_now"] == true and not boundary_api?(m) ->
        Runtime.run(st, fn -> send(me, {:access_restart, sid}) end)
      true ->
        Runtime.run(st, fn -> wait_idle(m, sid, every, :infinity); send(me, {:access_restart, sid}) end)
    end
    if s["restart_reason"] in @stale_reasons, do: Map.update(st, :stale_waiters, MapSet.new([sid]), &MapSet.put(&1, sid)), else: st
  end

  @doc false
  def boundary_api?(m), do: Code.ensure_loaded?(m) and function_exported?(m, :at_tool_boundary, 2)

  @doc false
  # the session reached a tool-call boundary with an access restart pending (an MFA it holds)
  def boundary_reached(rt, sid), do: send(rt, {:access_boundary_hit, sid})

  # at a tool boundary: relaunch unless background tasks run in the daemon (they would die with it)
  @doc false
  def boundary_hit(st, sid) do
    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500
    if st.sessions[sid]["access_pending_restart"] == true do
      Runtime.run(st, fn -> wait_no_background(m, sid, every); send(me, {:access_restart, sid}) end)
    end
    st
  end

  @doc false
  def idle_fallback(st, sid) do
    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500
    if st.sessions[sid]["access_pending_restart"] == true do
      Runtime.run(st, fn -> wait_idle(m, sid, every, :infinity); send(me, {:access_restart, sid}) end)
    end
    st
  end

  @doc false
  # true while the session's daemon runs a turn, waits on an ask, connects, or runs background tasks
  def busy_info?(%{status: s} = i), do: s in [:working, :waiting_ask, :connecting] or background?(i)
  def busy_info?(_), do: false
  @doc false
  def background?(i), do: is_map_key(i, :background) and i.background not in [nil, []]

  @doc false
  def wait_no_background(m, sid, every) do
    case Answers.safe_info(m, sid) do
      %{} = i -> if background?(i), do: (Process.sleep(every); wait_no_background(m, sid, every)), else: :ok
      _ -> :ok
    end
  end

  @doc false
  def wait_idle(m, sid, every, deadline) do
    case Answers.safe_info(m, sid) do
      # B63: background tasks run inside the daemon: a session running some is busy
      %{} = i ->
        if busy_info?(i) and (deadline == :infinity or System.monotonic_time(:millisecond) < deadline),
          do: (Process.sleep(every); wait_idle(m, sid, every, deadline)), else: :ok
      _ -> :ok
    end
  end

  # A session whose launch task is still running (status "starting": worktree, session process, daemon
  # boot, model restore) must not be stopped under it: the launch would fail with :noproc, the session
  # would be marked errored, and the orphaned first connect would still hold the daemon lock the second
  # start waits on. Wait for :spawned (live or failed), at most :starting_wait_ms (default 5 min).
  @doc false
  def access_restart(st, sid, deadline \\ nil) do
    now = System.monotonic_time(:millisecond)
    deadline = deadline || now + (st.o[:starting_wait_ms] || 300_000)
    case st.sessions[sid] do
      %{"access_pending_restart" => true, "status" => "starting"} when now < deadline ->
        Process.send_after(self(), {:access_restart, sid, deadline}, st.o[:restart_poll_ms] || 500)
        st
      %{"access_pending_restart" => true, "restart_reason" => "manager_close", "status" => s0} when s0 in @live ->
        if Stale.turns_idle?(st, sid) do
          Stale.close_session(st, sid)
        else
          Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
          st
        end
      %{"access_pending_restart" => true, "restart_reason" => r, "status" => s0} = s when r in @stale_reasons and s0 in @live ->
        if Stale.relaunch_ready?(st, sid, r) do
          Stale.stale_restart(st, sid, s)
        else
          # a turn, ask, background task, child or swarm helper runs on the run: check again later
          Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
          st
        end
      %{"access_pending_restart" => true, "status" => s0} = s when s0 in @live ->
        # session_opts (home seeding, sandbox files) and the daemon reap touch the disk and processes: off the runtime
        job = fn -> access_relaunch_stop(st, sid, s) end
        Roots.io_then(st, s["topic"], {:access_restart, sid}, job, 120_000, {:access_relaunch, sid})
      # the relaunch did not happen (session gone meanwhile): release what was held for it
      s when is_map(s) ->
        Logger.info("edge runtime: #{sid} access restart skipped (pending #{inspect(s["access_pending_restart"])}, status #{inspect(s["status"])})")
        if s["role"] in ["manager", "root"], do: Stale.hold_actions(s["topic"], false)
        # never drop a grant notice: deliver what was held (the session queues it until it is up)
        texts = s["after_restart"] || []
        st = Runtime.update(st, sid, %{"access_pending_restart" => false, "after_restart" => [], "restart_reason" => nil})
        m = Runtime.mod(st)
        Enum.each(texts, &flush_one(st, sid, m, &1))
        st
      _ -> st
    end
  end

  # off the runtime: the new options, then the old daemon stopped (and reaped when it was its own)
  defp access_relaunch_stop(st, sid, s) do
    opts = Launch.session_opts(st, s)
    Logger.info("edge runtime: #{sid} relaunching for its access (own daemon: #{own_daemon?(st, s, opts)}, run #{opts[:run]})")
    m0 = Runtime.mod(st)
    if function_exported?(m0, :note_relaunch, 2), do: m0.note_relaunch(sid, "the access granted to you")
    Runtime.stop_fun(st.o).(sid)
    # the sandbox is fixed when the daemon starts: a session with its own daemon gets a new one
    if own_daemon?(st, s, opts) do
      Daemon.note_lost(opts[:run], "its access changed")
      (st.o[:reap] || (&Daemon.reap/1)).(opts[:run])
    else
      if s["role"] in ["manager", "root"], do: Stale.replace_stale_daemon(st, s, opts)
    end
    opts
  end

  @doc false
  # a continuation job finished (Roots.io_then/6): back on the runtime
  def io_cont(st, {:review_settled, sid, outcome}, res), do: Roots.review_report(st, sid, outcome, res)

  def io_cont(st, {:access_relaunch, sid}, {:error, e}) do
    Logger.warning("edge runtime: #{sid} access relaunch stop failed: #{inspect(e, limit: 5)}; retrying")
    Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
    st
  end

  def io_cont(st, {:access_relaunch, sid}, opts) do
    case st.sessions[sid] do
      %{"access_pending_restart" => true} -> access_relaunch_start(st, sid, opts)
      _ -> st
    end
  end

  defp access_relaunch_start(st, sid, opts) do
    st = Runtime.update(st, sid, %{"access_pending_restart" => false, "access_now" => nil, "access_boundary" => nil})
    s = st.sessions[sid]
    start = Runtime.start_fun(st.o)
    texts = s["after_restart"] || []
    st = Runtime.update(st, sid, %{"after_restart" => []})
    m = Runtime.mod(st)
    mgr? = s["role"] in ["manager", "root"]
    Runtime.run(st, fn ->
      start.(Launch.with_prompt(opts, st, s)); Enum.each(texts, &m.send_message(sid, &1))
      if mgr?, do: Stale.hold_actions(s["topic"], false)
    end)
    added = s["access_added"] || []
    st = Runtime.update(st, sid, %{"access_added" => []})
    Runtime.publish(st, s, "sandbox.changed", reject_nil(%{"node" => sid, "access" => s["access"], "reason" => "access_changed",
      "access_pending" => false, "notice" => applied_notice(added),
      "profile" => opts[:sandbox] && inspect(opts[:sandbox], limit: 20)}))
    st
  end

  # Children of an adopted topic started before 21bd113 still run inside the manager's daemon
  # (the manager's read-only sandbox: no write path, no grant applies). Each root_watch tick moves
  # them to their own home and daemon: restart now (a cut turn is resumed by the relaunch note).
  # The probe (quick_info per child, up to 250 ms each) and the candidate scan (shared_runs per child, which
  # calls default_run) run in a task: inline, booting children were asked one after another in the runtime
  # (fifty children: 4 to 8 s stalls every tick), and a run13 sample put 3 s of tick inside default_run. The
  # moves are applied when the looks come back (apply_rehome_looks/2); one probe at a time (:rehome_probing).
  @doc false
  def rehome_shared(st) do
    m = Runtime.mod(st)
    t = System.monotonic_time(:millisecond)
    if is_integer(st[:rehome_probing]) and t - st[:rehome_probing] < 30_000 do
      st
    else
      me = self()
      Runtime.run(st, fn ->
        cands =
          for s <- Map.values(st.sessions), s["status"] in @live and s["home"] == nil and s["role"] not in ["manager", "root"],
              s["access_pending_restart"] != true,
              do: {s["id"], shared_runs(st, s)}

        looks = probe_rehome(m, cands)
        send(me, {:rehome_looks, looks})
      end)
      Map.put(st, :rehome_probing, t)
    end
  end

  @doc false
  def probe_rehome(_m, []), do: []

  def probe_rehome(m, cands) do
    Task.async_stream(cands, fn {id, shared} -> {id, shared, Answers.quick_info(m, id)} end,
      max_concurrency: 16, timeout: :infinity, ordered: false)
    |> Enum.flat_map(fn {:ok, l} -> [l]; _ -> [] end)
  end

  @doc false
  def apply_rehome_looks(st, looks) do
    Enum.reduce(looks, Map.put(st, :rehome_probing, nil), fn {id, shared, info}, st ->
      s = st.sessions[id]
      with true <- is_map(s) and s["status"] in @live and s["home"] == nil and s["access_pending_restart"] != true,
           %{run: run} when is_binary(run) <- info,
           true <- Enum.any?(shared, &(Path.expand(run) == Path.expand(&1))) do
        Logger.warning("edge runtime: #{id} runs in a shared daemon (#{run}); moving it to its own home and sandbox")
        st = Runtime.update(st, id, %{"access_pending_restart" => true, "access_now" => nil, "access_boundary" => nil})
        restart_when_idle(st, id)
      else
        _ -> st
      end
    end)
  end

  # Each root_watch tick compares every live child's running sandbox (<run>/sandbox.json) with the spec
  # its current access builds (Daemon.stale_sandbox/1); a mismatch relaunches the daemon at the session's
  # next tool call. Covers grants that never triggered a restart and sandbox changes that arrive by hot
  # load. One relaunch per session per 10 minutes at most.
  # The spec is built inside the check task, not here: session_opts makes directories, seeds homes and
  # moves shared state on the NFS home. Built here, fifty children stalled the runtime 4 to 6 s every tick.
  # One check runs at a time (:respec_busy): a slow tick never stacks checks behind it.
  # credo:disable-for-next-line
  @doc false
  def respec_live(st) do
    me = self()
    stale = st.o[:stale_fun] || (&Daemon.stale_sandbox/1)
    build = st.o[:respec_opts] || (&Launch.session_opts(st, &1))
    now = System.monotonic_time(:millisecond)
    seen = st.respec.seen
    every = st.o[:respec_every_ms] || 600_000
    cands =
      # a session still being launched (worktree, daemon boot) has no sandbox.json yet: not stale, just not up
      for s <- Map.values(st.sessions), s["status"] == "live", s["role"] not in ["manager", "root"],
          s["access_pending_restart"] != true, (t = Map.get(seen, s["id"])) == nil or now - t > every,
          do: s
    ref = make_ref()
    st = if cands != [] and st.respec.busy == nil, do: put_in(st.respec.busy, ref), else: st
    if cands != [] and st.respec.busy == ref do
      Runtime.run(st, fn ->
        try do
          for s <- cands do
            opts = Polianka.Safe.run(:respec_build, fn -> build.(s) end, nil)
            if opts && own_daemon?(st, s, opts) do
              why = try do stale.(Keyword.put(opts, :respec, true)) catch _, _ -> nil end
              if why, do: send(me, {:respec_stale, s["id"], why})
            end
          end
        after
          send(me, {:respec_done, ref})
        end
      end)
    end
    ghost_sweep(st)
  end

  # A foreign process (e.g. a TUI-spawned "replacement" server) listening on a live session's main
  # socket steals its clients. Each tick (at most every :ghost_every_ms, default 60 s) one task scans
  # /proc/net/unix per distinct run dir and kills ghosts only when one is found.
  @doc false
  def ghost_sweep(st) do
    now = System.monotonic_time(:millisecond)
    last = st.ghost_swept
    every = st.o[:ghost_every_ms] || 60_000
    if st.o[:ghost_sweep] != false and (last == nil or now - last >= every) do
      st = %{st | ghost_swept: now}
      runs = for(s <- Map.values(st.sessions), s["status"] in @live, do: s["run"] || Launch.default_run(st)) |> Enum.uniq()
      if runs != [] do
        Runtime.run(st, fn ->
          for r <- runs, is_binary(r) do
            try do
              if Daemon.ghost?(r), do: Daemon.kill_ghosts(r)
            catch _, _ -> :ok
            end
          end
        end)
      end
      st
    else
      st
    end
  end

  @doc false
  def shared_run?(run, mgr), do: is_binary(mgr["run"]) and Path.expand(run) == Path.expand(mgr["run"])

  # run dirs a child must not share: the edge default daemon, and its adopted manager's
  @doc false
  def shared_runs(st, s) do
    case Launch.legacy_home_layout(st, s["topic"]) do
      %{"run" => r} -> [Launch.default_run(st), r]
      _ -> [Launch.default_run(st)]
    end
  end

  @doc false
  def hold_for_restart(st, sid, text) do
    s = st.sessions[sid]
    cond do
      not is_binary(text) or text == "" -> st
      s["access_pending_restart"] == true -> Runtime.update(st, sid, %{"after_restart" => (s["after_restart"] || []) ++ [text]})
      Roots.live?(st, sid) -> m = Runtime.mod(st); Answers.deliver(st, sid, fn -> m.send_message(sid, text) end); st
      true -> st
    end
  end

  # a child (adopted or native topic) runs its own daemon (child_home/2); managers share default_run
  # (a session with an explicit home and its own run dir owns it too: its grants need a new sandbox)
  @doc false
  def own_daemon?(st, s, opts) do
    s["role"] not in ["manager", "root"] and is_binary(opts[:run]) and
      Path.expand(opts[:run]) not in Enum.map(shared_runs(st, s), &Path.expand/1)
  end

  # Root.Server routes answers it does not deliver itself (actions/access/recovery/sandbox asks) here
  @doc false
  def root_handler(rt), do: {Polianka.Edge.Runtime.Sessions, :root_handler_send, [rt]}

  @doc false
  def root_handler_send(rt, {:handler, kind, ask, ans}), do: send(rt, {:root_handler, kind, ask, ans})

  @doc false
  def apply_root_handler(st, kind, ask, ans) do
    sid = ask["session"]
    opt = to_string(ans["option"] || "") |> String.downcase()
    yes? = opt in ~w(approve approved allow yes grant ok resume retry restart)
    c = %{"actor" => "human", "via" => ans["via"] || "web", "session" => sid}
    if kind == :access, do: Logger.info("edge runtime: access answer #{ask["id"]} for #{sid}: #{opt} (op #{inspect(get_in(ask, ["access", "op"]))})")
    cond do
      st.sessions[sid] == nil -> Logger.info("edge runtime: #{kind} answer for unknown session #{inspect(sid)}"); st
      # C31: an answer for a session whose host restart waits on its turn rides the restart
      kind == :hold -> hold_for_restart(st, sid, ans["text"])
      kind == :access and is_map(ask["access"]) and ask["access"]["op"] == "project_roots" ->
        roots_answered(st, sid, ask, ans, yes?)
      kind == :access and is_map(ask["access"]) and ask["access"]["op"] == "topic_grant" ->
        topic_grant_answered(st, sid, ask, ans, yes?)
      kind == :access and is_map(ask["access"]) and ask["access"]["op"] == "request" ->
        access_request_answered(st, sid, ask, ans, c)
      # G31/C41: start cards are core's (Tools.start_card_followups); never set_access the parent
      kind == :access and is_map(ask["access"]) and ask["access"]["op"] == "start" -> st
      kind == :access and yes? and is_map(ask["access"]) ->
        {_, st} = Cmd.apply_cmd("set_access", Map.merge(c, %{"internal" => true, "args" => %{"node" => sid, "access" => ask["access"]}}), st); st
      kind in [:recovery, :sandbox] and yes? and not Roots.live?(st, sid) ->
        {_, st} = Cmd.apply_cmd("resume", c, st); st
      Roots.live?(st, sid) ->
        m = Runtime.mod(st)
        text = Prompts.answer_text(Map.merge(ans, %{"ask" => ask["id"]}))
        Answers.deliver(st, sid, fn -> m.send_message(sid, text) end)
        st
      true -> st
    end
  end

  # Rule 3: Lili's first Start card of a topic carries the bounds it proposed; saved once as the
  # topic's project roots (as if she approved them in settings) while the topic has none
  @doc false
  def save_first_bounds(st, s, bounds) when is_list(bounds) and bounds != [] do
    topic = s["topic"]
    cur = List.wrap((Map.get(st, :topic_settings, %{})[topic] || %{})["project_roots"])
    cur = if cur == [], do: List.wrap(Polianka.ProjectRoots.load(Polianka.ProjectRoots.path())[topic]), else: cur
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    list = Enum.reduce(bounds, [], fn p, acc -> case Polianka.ProjectRoots.add(acc, p, at) do {:ok, l} -> l; _ -> acc end end)

    if is_binary(topic) and Polianka.ProjectRoots.paths(%{"project_roots" => cur}) == [] and list != [] do
      {_, st} = Cmd.apply_cmd("topic_settings", %{"topic" => topic, "actor" => "human", "via" => "start card",
                                              "args" => %{"patch" => %{"project_roots" => list}}}, st)
      st
    else
      st
    end
  end

  def save_first_bounds(st, _s, _bounds), do: st

  # hub_propose_roots card: Lili's Approve saves the proposed roots to the topic settings (the same
  # topic_settings command the settings page sends); Reject leaves them; the manager gets one line
  @doc false
  def roots_answered(st, sid, ask, ans, yes?) do
    topic = (st.sessions[sid] || %{})["topic"]
    paths = List.wrap(get_in(ask, ["access", "paths"]))
    human? = to_string(ans["actor"] || "human") in ["human", "lili"]
    cond do
      not is_binary(topic) -> Logger.warning("edge runtime: project roots answer without a topic (#{sid})"); st
      yes? and human? ->
        cur = List.wrap((Map.get(st, :topic_settings, %{})[topic] || %{})["project_roots"])
        cur = if cur == [], do: List.wrap(Polianka.ProjectRoots.load(Polianka.ProjectRoots.path())[topic]), else: cur
        at = DateTime.utc_now() |> DateTime.to_iso8601()
        list = Enum.reduce(paths, cur, fn p, acc -> case Polianka.ProjectRoots.add(acc, p, at) do {:ok, l} -> l; _ -> acc end end)
        {res, st} = Cmd.apply_cmd("topic_settings", %{"topic" => topic, "actor" => "human", "via" => ans["via"] || "web",
                                                  "args" => %{"patch" => %{"project_roots" => list}}}, st)
        line = if res["accepted"] == true,
                 do: "Lili approved project roots: #{Enum.join(paths, ", ")}.",
                 else: "Saving the approved project roots failed: #{inspect(res)}"
        Runtime.run(st, fn -> HostDeps.manager_line(sid, line) end)
        st
      yes? -> Logger.warning("edge runtime: project roots card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored"); st
      true ->
        Runtime.run(st, fn -> HostDeps.manager_line(sid, "Lili rejected the proposed project roots (#{Enum.join(paths, ", ")}); they stay as they were.") end)
        st
    end
  end

  # hub_request_topic_access card: Lili's Allow records ONE topic grant (class access, no expiry, in
  # the Access panel until she revokes it). It bounds what the MANAGER may approve (a session's
  # request or job inside it is routed to the manager, Tools.check_topic); sessions get nothing
  # from it automatically, and no session is restarted. Deny: one line to the manager. Only Lili's
  # own answer counts (the manager cannot approve its own card).
  @doc false
  def topic_grant_answered(st, sid, ask, ans, yes?) do
    topic = (st.sessions[sid] || %{})["topic"]
    proposed = get_in(ask, ["access", "proposed"]) || %{}
    lines = List.wrap(get_in(ask, ["access", "lines"]))
    human? = to_string(ans["actor"] || "human") in ["human", "lili"]
    cond do
      not is_binary(topic) -> Logger.warning("edge runtime: topic access answer without a topic (#{sid})"); st
      yes? and human? ->
        scope = %{"access" => proposed, "ask" => ask["id"], "topic" => topic}
        {res, st} = Cmd.apply_cmd("grant", %{"topic" => topic, "session" => sid, "actor" => "human",
                                         "args" => %{"op" => "create", "class" => Polianka.TopicAccess.class(), "scope" => scope,
                                                     "via" => ans["via"] || "web", "when" => "topic", "note" => Enum.join(lines, ", ")}}, st)
        ok? = is_binary(res["grant"])
        line =
          if ok?,
            do: "Lili allowed topic-wide access (#{Enum.join(lines, ", ")}). Your manager may now approve session requests inside it; sessions get nothing automatically. Upload, publish and data_delete still need one card per action.",
            else: "Saving the topic access grant failed: #{inspect(res)}"
        Runtime.run(st, fn -> HostDeps.manager_line(sid, line) end)
        st
      yes? -> Logger.warning("edge runtime: topic access card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored"); st
      true ->
        Runtime.run(st, fn -> HostDeps.manager_line(sid, "Lili denied the topic access request (#{Enum.join(lines, ", ")}); the topic stays as it was.") end)
        st
    end
  end

  # hub_access_request card (accessrt.ts onAnswer): allow applies the proposed (or edited) access,
  # restarts the session's sandbox at the turn boundary and tells it after the restart; deny tells
  # it now. The manager gets one line either way.
  @doc false
  def access_request_answered(st, sid, ask, ans, c) do
    m = Runtime.mod(st)
    case Polianka.Core.ToolHandler.Tools.access_answer(ask, ans) do
      {:allow, next, stext, mtext} when is_map(next) ->
        st = Runtime.update(st, sid, %{"after_restart" => (st.sessions[sid]["after_restart"] || []) ++ [stext], "access_now" => true, "access_boundary" => true})
        {_, st} = Cmd.apply_cmd("set_access", Map.merge(c, %{"internal" => true, "args" => %{"node" => sid, "access" => next}}), st)
        st = if st.sessions[sid]["access_pending_restart"] == true, do: st, else: deliver_after_restart(st, sid)
        Runtime.run(st, fn -> HostDeps.manager_line(sid, mtext) end)
        st
      {:allow, _, _, _} ->
        Logger.warning("edge runtime: access allow for #{sid} without a proposed access"); st
      {:deny, stext, mtext} ->
        if Roots.live?(st, sid), do: Answers.deliver(st, sid, fn -> m.send_message(sid, stext) end)
        Runtime.run(st, fn -> HostDeps.manager_line(sid, mtext) end)
        st
    end
  end

  @doc false
  def deliver_after_restart(st, sid) do
    case st.sessions[sid] && st.sessions[sid]["after_restart"] do
      [_ | _] = texts ->
        m = Runtime.mod(st)
        Enum.each(texts, &flush_one(st, sid, m, &1))
        Runtime.update(st, sid, %{"after_restart" => []})
      _ -> st
    end
  end

  @doc false
  def flush_pending_rpc(st, %{"pending_rpc" => [_ | _] = q} = s) do
    st = Runtime.update(st, s["id"], %{"pending_rpc" => nil})
    s = st.sessions[s["id"]]
    Enum.each(q, fn p -> Answers.deliver(st, s["id"], fn -> Rpc.rpc(st, s, p["r"], p["cid"], p["actor"]) end, on_fail: Runtime.delivery_failed(st, s, %{}, p["cid"])) end)
    st
  end

  def flush_pending_rpc(st, _), do: st

  # ------------------------------------------------------------ spawn
end
