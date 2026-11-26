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
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  require Logger
  alias Polianka.Access.Apply, as: AccessApply
  alias Polianka.Edge.Commands
  alias Polianka.Edge.Commands.Autonomy
  alias Polianka.Edge.Node.Env
  alias Polianka.Edge.Router
  alias Polianka.Edge.Runtime.Confirm
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.EdgeStore
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Mirror
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Parked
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
    s = row(st, node)
    st = Runtime.update(st, node, %{"autonomy" => lv})
    eff = effective_autonomy(st, row(st, node))
    Mirror.safe_held(node, eff == "hold")
    for {t, p} <- Autonomy.session_events(c, node, s["autonomy"], lv, eff), do: Runtime.publish(st, s, t, p)
    {ok(%{"session" => node, "level" => lv, "effective" => eff}), flush_held(st, node)}
  end

  @doc false
  def publish_topic_autonomy(st, topic) do
    for s <- Map.values(rows(st)), s["topic"] == topic do
      eff = effective_autonomy(st, s)
      Mirror.safe_held(s["id"], eff == "hold")
      Runtime.publish(st, s, "session.status", %{"autonomy_effective" => eff})
    end
  end

  @doc false
  def wait_up(m, sid, every, deadline) do
    cond do
      Answers.safe_info(m, sid) != nil ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(every)
        wait_up(m, sid, every, deadline)
    end
  end

  @doc false
  def set_access(st, sid, s, acc, widened?, c) do
    acc = keep_cwd(acc, s["access"])

    ch =
      AccessApply.change(Map.put(s, "id", sid), acc,
        live: s["status"] in @live,
        widened: widened?,
        actor: c["actor"],
        via: c["via"],
        added_before: (row(st, sid) || %{})["access_added"] || []
      )

    st = Runtime.update(st, sid, ch.fields)
    Runtime.publish(st, s, "session.access_changed", ch.event)

    st =
      case ch.action do
        {:relaunch_when_idle, ^sid} -> restart_when_idle(st, sid)
        :next_start -> st
      end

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
    {m, status} = Router.call(server, {:sid, sid}, {:start_view, sid}, @call_ms)

    cond do
      not (Code.ensure_loaded?(m) and function_exported?(m, :resume_wait, 2)) ->
        reply

      status == "failed" ->
        err("resume failed: the session could not be started")

      left <= 0 ->
        Map.put(reply, "starting", true)

      true ->
        case m.resume_wait(sid, left) do
          :ok ->
            reply

          {:ok, :starting} ->
            Map.put(reply, "starting", true)

          {:error, "session not running"} ->
            Process.sleep(min(200, max(left, 1)))
            poll_start(server, sid, reply, deadline)

          {:error, why} ->
            err("resume failed: #{why}")
        end
    end
  end

  @doc false
  def do_resume(sid, s0, st, extra \\ []) do
    if row(st, sid)["stopping"] == true do
      # its stop still runs off the runtime (finalize_stop): resume once stop_done/2 says it is done
      held = row(st, sid)["resume_pending"] || []
      {ok(%{"session" => sid, "pending" => true}), Runtime.update(st, sid, %{"resume_pending" => held ++ extra})}
    else
      start_resume(sid, s0, st, extra)
    end
  end

  @doc false
  def start_resume(sid, s0, st, extra) do
    # H3: messages parked by an earlier failed launch are still in the session's queue and go first (released below)
    case s0 do
      nil ->
        {err("resume: unknown session #{inspect(sid)}"), st}

      %{"cwd" => _} = s ->
        m = Runtime.mod(st)
        start = Runtime.start_fun(st.o)
        kick = kickoff?(s)
        st = Enum.reduce(extra, st, &Parked.park(&2, sid, &1))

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
          Parked.release(sid)
          r
        end)

        st = Runtime.update(st, sid, %{"status" => "live"})
        Runtime.publish(st, s, "session.resumed", %{"reason" => "resumed"})
        Roots.attached(st, row(st, sid))
        # a reopened or restarted manager brings its topic's children onto the current jcode build
        st =
          if s["role"] in ["manager", "root"],
            do: st |> Stale.resume_closed(s["topic"]) |> Stale.queue_topic_stale(s["topic"]),
            else: st

        {ok(%{"session" => sid}), st}

      s ->
        {ok(%{"session" => sid}),
         Launch.launch(Runtime.update(st, sid, %{"status" => "starting"}), s, kickoff?(s), extra)}
    end
  end

  # still starting (worktree, process, task card): hold the message until it is live, so the
  # task card stays the first prompt and nothing is sent to a process that is not there yet
  @doc false
  def starting_hold?(%{"status" => "starting"}, r) when is_map(r), do: r["type"] != "abort"
  def starting_hold?(_, _), do: false

  @doc false
  def hold_starting(st, r, c, cid) do
    note_human(st, sid(c), r, c)
    {rn, st1} = Notes.with_notes(st, sid(c), r)
    s0 = row(st1, sid(c))
    # the row is read by instance, not through this edge's pid: the wait outlives a restart of the edge
    inst = st1.inst
    # the command waits in the session's queue (ordered with every later message) until the launch is over
    send_live = fn s -> Rpc.rpc(st1, s, rn, cid, c["actor"]) end

    Answers.deliver(
      st1,
      sid(c),
      fn -> Polianka.Edge.LaunchWait.run(fn -> Runtime.session_row(inst, s0["id"]) end, send_live) end,
      on_fail: Runtime.delivery_failed(st1, s0, c, cid)
    )

    {ok(%{"session" => sid(c), "accepted" => true, "queued" => true}),
     human_control(input_events(st1, sid(c), r, c, cid, "starting"), sid(c), r, c)}
  end

  # TS children.ts:2694-2703: Lili's message to a hostless session whose host died (errored), that she
  # stopped (paused) or that finished before a restart (paused, settled) is the Retry: it starts the session and is its first message
  @doc false
  def send_live(st, r, c, cid) do
    note_human(st, sid(c), r, c)
    {rn, st1} = Notes.with_notes(st, sid(c), Launch.with_prompt_refresh(st, sid(c), r))

    case Answers.with_live(c, st1, fn s ->
           Answers.deliver(st1, sid(c), fn -> Rpc.rpc(st1, s, rn, cid, c["actor"]) end,
             on_fail: Runtime.delivery_failed(st1, s, c, cid)
           )
         end) do
      {%{"accepted" => true} = reply, st1} ->
        reply = busy_reply(reply, st1, sid(c))
        # a message to a busy session is shown queued, whether it steers at the next tool step or waits for
        # the turn to end: it is never silently "delivered" while it only sits in jcode's queue
        how = if reply["queued"], do: "queued"
        {reply, human_control(input_events(st1, sid(c), r, c, cid, how), sid(c), r, c)}

      {_, _} = res when st1 != st ->
        put_elem(res, 1, st)

      res ->
        res
    end
  end

  # the sender learns its message waits: "queued: <session> is busy (<why>)"
  @doc false
  def busy_reply(reply, st, sid) do
    m = Runtime.mod(st)
    # only a hint for the sender: never wait long on a busy session server inside the runtime call
    case Answers.quick_info(m, sid) do
      %{busy: why} when is_binary(why) ->
        name = get_in(row(st, sid), ["name"]) || sid
        Map.merge(reply, %{"queued" => true, "detail" => "queued: #{name} is busy (#{why})"})

      _ ->
        reply
    end
  end

  @doc false
  def message_starts?(st, sid, r, c) do
    s = row(st, sid)

    is_map(s) and is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"]) and
      ((s["status"] in ["failed", "paused"] and human_actor?(c)) or
         (s["status"] == "paused" and s["status_reason"] == "settled"))
  end

  @doc false
  def start_for_message(st, sid, r, c, cid) do
    s = row(st, sid)

    detail =
      cond do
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
    Router.cast(server, {:sid, sid}, {:work, sid, rt})
  end

  @doc "Turn-end signal from Session.Server (C29): closes an open studio turn."
  def turn_ended(server \\ Runtime, sid) do
    Router.cast(server, {:sid, sid}, {:turn_ended, sid})
  end

  @doc """
  C29 (TS studiort.ts begin, children.ts tool_execution_start): before a studio session's first
  bash/write/edit of a turn. Returns `{:snap, cwd}` once per turn (the caller snapshots with
  `Polianka.Studio.Turns.begin/1` and reports it via `studio_opened/3` before the tool runs), else `:none`.
  """
  def studio_checkpoint(server \\ Runtime, sid) do
    Router.call(server, {:sid, sid}, {:studio_checkpoint, sid}, 5_000)
  catch
    :exit, _ -> :none
  end

  @doc "The checkpoint snapshot taken for `studio_checkpoint/2`."
  def studio_opened(server \\ Runtime, sid, open) do
    Router.cast(server, {:sid, sid}, {:studio_opened, sid, open})
  end

  @doc false
  def studio_cwd(st, sid) do
    case row(st, sid) do
      %{"cwd" => cwd, "role" => r} = s when is_binary(cwd) and r not in ["root", "manager"] ->
        if studio?(s) and s["studio_open"] == nil and st.o[:studio] != false, do: cwd

      _ ->
        nil
    end
  end

  @doc false
  def studio?(s), do: (s["mode"] || get_in(s, ["spawn", "mode"])) == "studio"

  @doc "Turn-start signal from Session.Server (C17): records `first_turn_at` once."
  def turn_started(server \\ Runtime, sid) do
    Router.cast(server, {:sid, sid}, {:turn_started, sid})
  end

  @doc false
  # a session that never ran a turn gets its task card again on restart (TS children.ts retryStart / resume)
  def kickoff?(s),
    do:
      s["first_turn_at"] in [nil, ""] and (s["cost_usd"] || 0) == 0 and is_map(s["spawn"]) and
        s["spawn"]["task"] not in [nil, ""]

  # a session that does not answer within 250 ms counts as busy: its stop waits for the turn end (wait_idle)
  # instead of holding the runtime for the 5 s default
  @doc false
  def busy?(st, sid), do: busy_why(st, sid) != nil

  # `busy?/2` from a job: it needs only the session module, not the runtime state
  @doc false
  def busy_in?(m, sid), do: busy_in_why(m, sid) != nil

  # why the session counts as busy (named in the stale-build rows), nil when it is idle
  @doc false
  def busy_why(st, sid), do: busy_in_why(Runtime.mod(st), sid)

  defp busy_in_why(m, sid) do
    case info_within(m, sid, 250) do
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
    kids = for {_, s} <- rows(st), s["parent"] == sid, do: s
    Enum.flat_map(Enum.sort_by(kids, & &1["id"]), &[&1 | descendants(st, &1["id"])])
  end

  @doc false
  def complete_children(st, sid, when_, c) do
    Enum.reduce(descendants(st, sid), {[], st}, fn k, {done, st} ->
      if k["status"] in @live and not is_map(k["completing"]) do
        a = %{"when" => when_, "children" => "keep", "parent_completed" => sid}

        {r, st} =
          Commands.run(
            "complete_session",
            Map.merge(Map.delete(c, "_defer"), %{"session" => k["id"], "node" => k["id"], "args" => a}),
            st
          )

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

    st =
      if op == "kill",
        do: st,
        else:
          Notes.session_delta(
            st,
            s,
            "✔ #{s["name"] || sid} complete" <>
              if(is_binary(comp["outcome"]) and comp["outcome"] != "",
                do: ": " <> String.slice(comp["outcome"], 0, 300),
                else: ""
              )
          )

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
    case row(st, sid) do
      %{"resume_pending" => extra} when is_list(extra) ->
        st = Runtime.update(st, sid, %{"stopping" => nil, "resume_pending" => nil})
        {_, st} = do_resume(sid, row(st, sid), st, extra)
        st

      _ ->
        Runtime.update(st, sid, %{"stopping" => nil})
    end
  end

  @doc false
  def finalize_pending(st, sid) do
    case row(st, sid) do
      %{"completing" => %{} = comp, "status" => s0} = s when s0 in @live ->
        elem(finalize_stop(st, "complete_session", s, comp, nil), 1)

      _ ->
        st
    end
  end

  # ------------------------------------------------------------ pause / hold helpers

  # TS stopped_by: Lili's abort of a working session parks agent deliveries until she speaks again
  @doc false
  def human_control(st, sid, r, c) do
    human? = c["actor"] in [nil, "human", "lili"]
    s = row(st, sid)
    send_now? = r["send_now"] == true

    case r["type"] do
      "abort" when human? and not send_now? ->
        if match?(%{status: :working}, Answers.safe_info(Runtime.mod(st), sid)) do
          by =
            reject_nil(%{
              "by" => "lili",
              "via" => c["via"],
              "at" => System.os_time(:millisecond),
              "cmd" => c["cmd_id"] || c["id"]
            })

          Runtime.publish(st, s, "control.applied", %{
            "cmd" => by["cmd"],
            "op" => "abort",
            "node" => sid,
            "affected" => [sid],
            "initiator" => c["actor"],
            "stopped_by" => by
          })

          Runtime.update(st, sid, %{"stopped_by" => by})
        else
          st
        end

      t when human? and t in ["prompt", "follow_up", "steer", nil] ->
        if s["stopped_by"], do: flush_held(Runtime.update(st, sid, %{"stopped_by" => nil}), sid), else: st

      _ ->
        st
    end
  end

  # Lili's prompt reaches the session's human-input gates before the send (hub_session, hub_delegate)
  @doc false
  def note_human(st, sid, r, c) do
    m = Runtime.mod(st)

    if is_map(row(st, sid)) and is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and
         is_binary(r["message"]) and
         c["actor"] in [nil, "human", "lili"] do
      # a cast when possible: a busy session server must not stall the runtime (and every send behind it)
      cond do
        function_exported?(m, :note_human_async, 2) ->
          m.note_human_async(sid, r["message"])

        function_exported?(m, :note_human, 2) ->
          try do
            m.note_human(sid, r["message"])
          catch
            _, _ -> :error
          end

        true ->
          :ok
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
    s = row(st, sid)

    if s && r["type"] in ["prompt", "follow_up", "steer", nil] && is_binary(r["message"]) &&
         c["actor"] in [nil, "human", "lili"] do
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
      root == nil or s["role"] in ["manager", "root"] ->
        st

      text == "" or trace_hidden?(text) ->
        st

      key != nil and key in (root["trace_seen"] || []) ->
        st

      true ->
        name = (s["name"] || s["id"]) |> to_string() |> String.replace(~r/\s+/u, "-")
        said = if String.length(text) > @trace_chars, do: String.slice(text, 0, @trace_chars) <> "…", else: text
        line = ~s(trace: Lili → #{name} "#{said}") <> if(key, do: " [#{key}]", else: "")
        at = DateTime.utc_now() |> DateTime.to_iso8601()

        row = %{
          "id" => "tr_" <> (key || Integer.to_string(System.unique_integer([:positive]))),
          "custom_type" => "polianka.trace",
          "text" => line,
          "ts" => at,
          "ref" => s["id"]
        }

        pub = fn -> Runtime.publish(st, root, "custom", row) end
        if is_function(st.o[:publish], 3) or st.o[:deliver] == :inline, do: pub.(), else: Runtime.background(pub)
        st = Notes.add_note(st, root["id"], "trace", line)

        if key,
          do: Runtime.update(st, root["id"], %{"trace_seen" => Enum.take((root["trace_seen"] || []) ++ [key], -200)}),
          else: st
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
        do:
          Runtime.host_note(
            st,
            Runtime.mod(st),
            id,
            ~s([polianka] Lili said to the manager, naming you: "#{gist}"),
            false
          )
  end

  @doc false
  def human_actor?(c), do: c["actor"] in ["human", "lili"]

  @doc false
  def delegated?(a), do: a["actor"] == "manager" and a["via"] == "delegation"

  @doc false
  def named_children(st, topic, mgr_id, text),
    do: Confirm.named_children(Map.values(rows(st)), topic, mgr_id, text, @live)

  @doc false
  def pause_one(st, sid, reason, c, extra) do
    s = row(st, sid)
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

    p = %{
      "node" => nil,
      "scope" => "topic",
      "topic" => topic,
      "from" => from,
      "to" => lv,
      "effective" => lv || "assume",
      "actor" => c["actor"],
      "via" => c["via"]
    }

    p = if why, do: Map.put(p, "why", %{"summary" => why, "by" => "human"}), else: p
    Runtime.publish(st, %{"id" => topic, "topic" => topic}, "autonomy.changed", p)
    st
  end

  # the legacy blob (rollback safe) plus one key per topic, so a topic's change rewrites only its own row on read
  @doc false
  def save_autonomy(st) do
    # the topic edge holds only its own topic's slice; the Env process merges it into the node's blob and index
    for t <- Enum.uniq([st.topic | Autonomy.topics(st.autonomy)]),
        do: :ok = Env.put_autonomy(st.inst, t, Autonomy.slice(st.autonomy, t))

    :ok
  end

  @doc false
  def load_autonomy(db) do
    slices =
      for t <- EdgeStore.kv_get(db, "autonomy_topics") || [],
          sl = EdgeStore.kv_get(db, Autonomy.key(t)),
          into: %{},
          do: {t, sl}

    Autonomy.merge(EdgeStore.kv_get(db, "autonomy") || %{}, slices)
  end

  @doc false
  def effective_autonomy(st, s), do: s["autonomy"] || get_in(st.autonomy, ["topics", s["topic"] || ""]) || "assume"

  # agent deliveries wait while Lili stopped the session or it is on hold
  @doc false
  def held?(st, sid) do
    case row(st, sid) do
      nil -> false
      s -> is_map(s["stopped_by"]) or effective_autonomy(st, s) == "hold"
    end
  end

  @doc false
  def hold_input(st, sid, text, _wake?), do: Parked.park(st, sid, text)

  # the hold ended (or Lili spoke): parked deliveries go out in order, one queued message each
  @doc false
  def flush_held(st, sid), do: Parked.release_ready(st, sid)

  # held / after-restart messages carry a command id and are confirmed (command log, G5)
  @doc false
  def flush_one(st, sid, m, text) do
    cid = Confirm.send_text(m, sid, text, &Answers.deliver(st, sid, &1))
    s = row(st, sid)
    if cid && s, do: Runtime.publish(st, s, "input.delivered", %{"node" => sid, "cmd_id" => cid, "how" => "sent"})
  end

  @doc false
  def flush_topic(st, topic),
    do: Enum.reduce(for(s <- Map.values(rows(st)), s["topic"] == topic, do: s["id"]), st, &flush_held(&2, &1))

  @doc false
  def restart_when_idle(st, sid) do
    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500
    s = row(st, sid)

    Logger.info(
      "edge runtime: #{sid} access restart pending (now=#{inspect(s["access_now"])}, boundary=#{inspect(s["access_boundary"])}, api=#{boundary_api?(m)})"
    )

    cond do
      # a stale-build relaunch waits until its run is quiet (run_quiet?/2), never on a tool boundary
      s["restart_reason"] in @stale_reasons ->
        build_every = st.o[:build_poll_ms] || 5_000

        wait =
          if s["restart_reason"] in ["topic_restart", "manager_close"],
            do: &Stale.wait_turns/3,
            else: &Stale.wait_quiet/3

        Runtime.run(st, fn ->
          wait.(st, sid, build_every)
          Logger.info("edge runtime: #{sid} is idle, relaunching onto the current jcode build")
          send(me, {:access_restart, sid})
        end)

      s["access_boundary"] == true and boundary_api?(m) ->
        cap = st.o[:boundary_wait_ms] || 30 * 60_000

        Runtime.run(st, fn ->
          r =
            try do
              m.at_tool_boundary(sid, {Polianka.Edge.Runtime.Sessions, :boundary_reached, [me, sid]})
            catch
              k, e ->
                Logger.warning("edge runtime: #{sid} at_tool_boundary #{inspect(k)} #{inspect(e)}")
                :now
            end

          Logger.info("edge runtime: #{sid} tool boundary: #{inspect(r)}")
          # a tool still running after the cap: fall back to waiting for idle, never cut it
          if r == :pending,
            do: Process.send_after(me, {:access_restart_idle, sid}, cap),
            else: send(me, {:access_boundary_hit, sid})
        end)

      s["access_now"] == true and not boundary_api?(m) ->
        Runtime.run(st, fn -> send(me, {:access_restart, sid}) end)

      true ->
        Runtime.run(st, fn ->
          wait_idle(m, sid, every, :infinity)
          send(me, {:access_restart, sid})
        end)
    end

    if s["restart_reason"] in @stale_reasons,
      do: Map.update(st, :stale_waiters, MapSet.new([sid]), &MapSet.put(&1, sid)),
      else: st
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

    if row(st, sid)["access_pending_restart"] == true do
      Runtime.run(st, fn ->
        wait_no_background(m, sid, every)
        send(me, {:access_restart, sid})
      end)
    end

    st
  end

  @doc false
  def idle_fallback(st, sid) do
    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500

    if row(st, sid)["access_pending_restart"] == true do
      Runtime.run(st, fn ->
        wait_idle(m, sid, every, :infinity)
        send(me, {:access_restart, sid})
      end)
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
      %{} = i ->
        if background?(i),
          do:
            (
              Process.sleep(every)
              wait_no_background(m, sid, every)
            ),
          else: :ok

      _ ->
        :ok
    end
  end

  @doc false
  def wait_idle(m, sid, every, deadline) do
    case Answers.safe_info(m, sid) do
      # B63: background tasks run inside the daemon: a session running some is busy
      %{} = i ->
        if busy_info?(i) and (deadline == :infinity or System.monotonic_time(:millisecond) < deadline),
          do:
            (
              Process.sleep(every)
              wait_idle(m, sid, every, deadline)
            ),
          else: :ok

      _ ->
        :ok
    end
  end
end
