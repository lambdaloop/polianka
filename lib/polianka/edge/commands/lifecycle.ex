defmodule Polianka.Edge.Commands.Lifecycle do
  @moduledoc "Pure part of the pause / pause_all / close_topic family (step 10)."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  require Logger
  alias Polianka.Edge.Commands.Lifecycle
  alias Polianka.Edge.Effects
  alias Polianka.Edge.Handoff
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Edge.Runtime.Restarts
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Cause
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Lease
  alias Polianka.Edge.Commands.Message
  alias Polianka.Edge.TopicEdge.Boot
  alias Polianka.Edge.Runtime.{Models, NativeRoot}
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Sessions
  alias Polianka.Edge.Runtime.Stale
  alias Polianka.Edge.Runtime.Strict
  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.HomeRec
  @live ~w(starting live)

  @doc "The topic a command addresses: its own key, args, or the topic of its session."
  @spec topic(map, map, String.t() | nil) :: String.t() | nil
  def topic(c, sessions, sid), do: c["topic"] || get_in(c, ["args", "topic"]) || get_in(sessions, [sid || "", "topic"])

  @doc "Sorted ids of the topic's live sessions (managers and roots included)."
  @spec live_ids(map, String.t(), [String.t()]) :: [String.t()]
  def live_ids(sessions, topic, live),
    do: Enum.sort(for s <- Map.values(sessions), s["topic"] == topic, s["status"] in live, do: s["id"])

  @doc "The sessions pause_all stops: live ones that are not manager or root."
  @spec pause_all_set(map, String.t(), [String.t()]) :: [String.t()]
  def pause_all_set(sessions, topic, live),
    do:
      Enum.sort(
        for s <- Map.values(sessions),
            s["topic"] == topic,
            s["role"] not in ["manager", "root"],
            s["status"] in live,
            do: s["id"]
      )

  @doc "Whether a session can be paused: `:ok`, `:dup` or an error message."
  @spec pause_check(map | nil, String.t() | nil, [String.t()]) :: :ok | :dup | {:error, String.t()}
  def pause_check(nil, sid, _), do: {:error, "pause: unknown session #{inspect(sid)}"}
  def pause_check(%{"status" => "paused"}, _, _), do: :dup

  def pause_check(%{"status" => s}, sid, live),
    do: if(s in live, do: :ok, else: {:error, "pause: session #{sid} is #{s}"})

  @doc "Whether the close/pause_all command asks to resume / close immediately."
  @spec flag?(map, String.t()) :: boolean
  def flag?(c, key), do: get_in(c, ["args", key]) == true or c[key] == true

  @doc "Payload of the control.applied event."
  @spec control_applied(map, String.t(), String.t() | nil, [String.t()]) :: map
  def control_applied(c, op, node, affected),
    do: %{
      "cmd" => c["cmd_id"] || c["id"],
      "op" => op,
      "node" => node,
      "affected" => affected,
      "initiator" => c["actor"]
    }

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops,
    do: [
      "spawn",
      "complete_session",
      "kill",
      "resume",
      "pause",
      "close_topic",
      "topic_attach",
      "topic_watches",
      "reopen_session",
      "handoff",
      "handoff_note",
      "release",
      "delegate",
      "relaunch_root",
      "relaunch_stale"
    ]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => "handoff"} = c, st), do: do_handoff("handoff", c, st)
  def apply(%{"op" => "handoff_note"} = c, st), do: do_handoff_note("handoff_note", c, st)
  def apply(%{"op" => "release"} = c, st), do: do_release("release", c, st)
  def apply(%{"op" => "spawn"} = c, st), do: do_spawn("spawn", c, st)
  def apply(%{"op" => op} = c, st) when op in ["complete_session", "kill"], do: do_complete_session(op, c, st)
  def apply(%{"op" => "resume"} = c, st), do: do_resume("resume", c, st)
  def apply(%{"op" => "pause"} = c, st), do: do_pause("pause", c, st)
  def apply(%{"op" => "close_topic"} = c, st), do: do_close_topic("close_topic", c, st)
  def apply(%{"op" => "topic_attach"} = c, st), do: do_topic_attach(c, st)
  def apply(%{"op" => "topic_watches"} = c, st), do: do_topic_watches(c, st)
  def apply(%{"op" => "delegate"} = c, st), do: do_delegate("delegate", c, st)
  def apply(%{"op" => "relaunch_root"} = c, st), do: do_relaunch_root("relaunch_root", c, st)
  def apply(%{"op" => "relaunch_stale"} = c, st), do: do_relaunch_stale("relaunch_stale", c, st)
  def apply(%{"op" => "reopen_session"} = c, st), do: do_reopen_session("reopen_session", c, st)

  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  defp do_spawn("spawn", c, st) do
    sid = c["session"]

    cond do
      not is_binary(sid) or sid == "" ->
        {err("spawn: session required"), st}

      match?(%{"status" => s} when s in @live, row(st, sid)) ->
        {ok(%{"session" => sid, "dup" => true}), st}

      true ->
        spawn_session(c, st, sid)
    end
  end

  # a session starts only while the topic's jcode is attached (Lease): a spawn without it is kept, not started.
  # An explicit spawn is `polianka topic open` at Lili's terminal: it attaches the lease, then starts the manager.
  defp spawn_session(c, st, sid) do
    cond do
      Lease.attached?(st) -> spawn_attached(c, st, sid)
      c["explicit"] == true -> spawn_attached(c, elem(Lease.attach(st), 1), sid)
      true -> spawn_waiting(c, st, sid)
    end
  end

  # `polianka topic new` (or a child spawn while the root is gone) writes the row paused, topic_not_running, and runs
  # nothing: the next `polianka topic <slug>` attaches and resumes it, so no ghost "starting" row is left behind
  defp spawn_waiting(c, st, sid) do
    s = c |> spawn_row(sid) |> Map.merge(%{"status" => "paused", "status_reason" => "topic_not_running"})
    st = Runtime.put(st, s)

    Effects.publish(st, s, "session.paused", %{"reason" => "topic_not_running", "actor" => "system", "via" => "spawn"})

    {ok(%{"session" => sid, "queued" => true, "reason" => "topic_not_running", "detail" => Lease.not_running()}), st}
  end

  defp spawn_attached(c, st, sid) do
    # an explicit effort is a pick (thinking, or the spawn's effort); without one the planned level runs
    pick = blank_nil(c["thinking"]) || blank_nil(Models.spawn_effort_arg(c))
    s = spawn_row(c, sid)

    # a spawn without a model or thinking runs the planned ones (parent's, else Lili's ~/.jcode/config.toml,
    # else the home's), and they are SENT at start: before, the row showed the plan while jcode ran its
    # seeded home default (opus, effort low)
    s = Models.put_new_blank(s, "model", Models.planned_model(st, s))

    case Models.spawn_effort(s, pick) do
      {:error, e} ->
        {err(e), st}

      {:ok, s} ->
        st =
          st
          |> Runtime.put(s)
          |> Roots.ensure_root(s)
          |> NativeRoot.register(c)
          |> Restarts.save_first_bounds(s, c["bounds"])

        if s["model"],
          do:
            Effects.publish(
              st,
              s,
              "session.status",
              reject_nil(%{"model" => s["model"], "thinking" => s["thinking"]})
            )

        {ok(%{"session" => sid}), Launch.launch(st, s, true)}
    end
  end

  defp spawn_row(c, sid) do
    %{
      "id" => sid,
      "topic" => c["topic"] || sid,
      "role" => c["role"] || Runtime.child_role(c),
      "name" => c["name"] || sid,
      "parent" => c["parent"],
      "spawn" => c["spawn"],
      "model" => c["model"],
      # the planned access (core SpawnPlan) shapes the child's sandbox; without it the child got code_rw only
      "access" => c["access"],
      "mode" => c["mode"],
      "settings" => c["settings"],
      # a folder topic's manager (Topic.Create via `polianka topic open`): its folder and slug
      "cwd" => if(c["role"] in ["manager", "root"], do: c["cwd"]),
      "slug" => if(c["role"] in ["manager", "root"], do: c["slug"]),
      "status" => "starting",
      "at" => now()
    }
    |> reject_nil()
  end

  # complete_session (TS children.ts complete, D53): `when` "after_turn" on a working session marks it
  # `completing` (persisted) and stops at the turn end; "now" or idle stops at once. `children`
  # "complete" completes its live descendants first (parent_completed = this id).
  defp do_complete_session(op, c, st) when op in ["complete_session", "kill"] do
    sid = sid(c)
    a = c["args"] || %{}

    case row(st, sid) do
      nil ->
        {err("#{op}: unknown session #{inspect(sid)}"), st}

      %{"completing" => %{}} = s when op == "complete_session" ->
        {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "dup" => true}), st}

      s ->
        when_ = a["when"] || c["when"]

        {done, st} =
          if op == "complete_session" and (a["children"] || c["children"]) == "complete",
            do: Sessions.complete_children(st, sid, when_, c),
            else: {[], st}

        comp = completion_record(c, a)

        if op == "complete_session" and when_ == "after_turn" and s["status"] in @live do
          # the busy probe asks the session (up to 250 ms): off the topic edge, the command answers from its job
          Effects.defer(c, st, {:busy_in, sid}, {__MODULE__, :complete_probed, [op, c, sid, comp, done]}, 5_000)
        else
          complete_apply(st, op, c, s, comp, done, false)
        end
    end
  end

  defp completion_record(c, a) do
    reject_nil(%{
      "outcome" => a["outcome"] || c["outcome"],
      "parent_completed" => a["parent_completed"],
      "quiet" => c["quiet"],
      "actor" => c["actor"],
      "via" => c["via"],
      "at" => now()
    })
  end

  # the busy probe of complete_session answered (Defer): a probe that failed counts as busy, like one that timed out
  @doc false
  def complete_probed(st, res, op, c, sid, comp, done) do
    case row(st, sid) do
      nil ->
        {err("#{op}: unknown session #{inspect(sid)}"), st}

      %{"completing" => %{}} = s ->
        {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "dup" => true}), st}

      s ->
        complete_apply(st, op, c, s, comp, done, res != {:done, false})
    end
  end

  defp complete_apply(st, _op, c, s, comp, done, true) do
    sid = s["id"]
    st = Runtime.update(st, sid, %{"completing" => comp})

    if c["quiet"] != true,
      do:
        Effects.publish(st, s, "session.status", %{
          "status" => "working",
          "status_detail" => "completing after this turn"
        })

    Effects.finalize_when_idle(st, sid)

    {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "completed" => done}), st}
  end

  defp complete_apply(st, op, c, s, comp, done, false) do
    {status, st} = Sessions.finalize_stop(st, op, s, comp, c["reason"], c)
    {ok(%{"session" => s["id"], "status" => status, "completed" => done ++ [s["id"]]}), st}
  end

  defp do_resume("resume", c, st) do
    sid = sid(c)
    Sessions.do_resume(sid, row(st, sid), st)
  end

  # ---- pause / autonomy / delegate / presence (TS children.ts pause, root.ts cmdSetAutonomy, cmdPauseAll, cmdDelegate)

  # pause: the daemon stops (resume restarts it from its saved state); deliveries to it wait (host_wake
  # answers pending_resume while it is not live)
  defp do_pause("pause", c, st) do
    sid = sid(c) || get_in(c, ["args", "node"])

    case Lifecycle.pause_check(row(st, sid), sid, @live) do
      {:error, msg} ->
        {err(msg), st}

      :dup ->
        {ok(%{"session" => sid, "status" => "paused", "dup" => true}), st}

      :ok ->
        st = Sessions.pause_one(st, sid, c["reason"] || get_in(c, ["args", "reason"]) || "manual", c, %{})
        Effects.publish(st, row(st, sid), "control.applied", Lifecycle.control_applied(c, "pause", sid, [sid]))
        {ok(%{"session" => sid, "status" => "paused"}), st}
    end
  end

  # close_topic: the topic's manager is closed on purpose (never inferred from a TUI disconnect). Every live session
  # of the topic, children and manager, is queued to stop once its own turn, ask and connecting state have ended
  # (a turn is never cut). A child stops with its daemon reaped (what runs inside it dies: Lili's answer), is marked
  # paused with status_reason "manager_close" and gets a resume note. Reopening the manager resumes these children on
  # the current jcode build (start_resume/4). The topic's watches pause (paused_by topic_close) and resume at the next attach.
  defp do_close_topic("close_topic", c, st) do
    topic = Lifecycle.topic(c, rows(st), sid(c))
    now? = Lifecycle.flag?(c, "now")

    if is_binary(topic) do
      # the close ends the topic's root lease (no start until a jcode attaches) and pauses its watches for the close
      ids = Lifecycle.live_ids(rows(st), topic, @live)
      # records (topic_home switched new): the home node also stops it and refuses starts until the next attach
      home_record("close", topic, HomeRec.close(Polianka.EventStore, "hub", topic))
      st = Lease.close(st)
      Hosts.pause_watches(st, topic, true, "topic_close")
      # who asked is written on each row (and logged when the stop runs): the stop may run in another tick or process
      cause = Cause.from_command("close_topic", c, %{"now" => now?})

      if now? do
        # the TUI was closed: nothing waits. Turns are interrupted, sessions stop, every run's processes are killed,
        # and the topic's root process stops (the next attach starts it again).
        # The stops, reaps and the process count touch processes and disk: they run off the topic edge (Defer),
        # which keeps answering meanwhile. The rows are paused and the root stopped when the job reports.
        if closing_now?(st, topic) do
          # the stops are already running: a second close does not run them again (rows stay live until that job reports)
          {ok(%{"topic" => topic, "closed" => ids, "shared_runs" => [], "left_procs" => 0, "dup" => true}), st}
        else
          groups = Stale.close_now_plan(st, ids)
          st = Enum.reduce(ids, st, &Runtime.update(&2, &1, %{"close_cause" => cause}))

          Effects.defer(c, st, {:close_now, groups, ids}, {__MODULE__, :closed_now, [topic, ids, groups]}, 120_000)
        end
      else
        st = Enum.reduce(ids, st, &Stale.queue_close(&2, &1, cause))
        {ok(%{"topic" => topic, "queued" => ids}), st}
      end
    else
      {err("close_topic: topic required"), st}
    end
  end

  defp closing_now?(st, topic),
    do: Enum.any?(Map.values(st.io), &match?(%{ctx: {__MODULE__, :closed_now, [^topic | _]}}, &1))

  @doc false
  # the close-now job finished: pause the rows, stop the root, answer. A job that failed or timed out still pauses
  # the rows (the sessions were told to stop) and answers the failure.
  def closed_now(st, res, topic, ids, groups) do
    {st, shared} = Stale.closed_now(st, groups)
    st = Roots.stop_root(st, topic)

    case res do
      {:done, left} ->
        {ok(%{"topic" => topic, "closed" => ids, "shared_runs" => shared, "left_procs" => left}), st}

      failed ->
        Logger.warning("edge runtime: close_topic #{topic} now did not finish cleanly: #{inspect(failed, limit: 5)}")
        {err(inspect(failed, limit: 5)), st}
    end
  end

  # topic_attach: the topic's jcode TUI renews the root lease (bin/polianka-leave, every 5 s). The first attach after a
  # lapse (or a hub restart) starts what waited for it: the boot, the watches paused by the close, and the messages
  # refused as "topic not running", in arrival order.
  defp do_topic_attach(c, st) do
    topic = Lifecycle.topic(c, rows(st), sid(c))

    pid = get_in(c, ["args", "pid"])

    cond do
      not is_binary(topic) ->
        {err("topic_attach: topic required"), st}

      not Owner.local?(topic) ->
        {err(Owner.not_local_text()), st}

      # strict_no_autostart: a heartbeat from the TUI that was closed (its exit closed the topic) does not reopen it
      Lease.closed_pid?(st, pid) ->
        {ok(%{"topic" => topic, "attached" => false, "closed" => true, "was_attached" => false}), st}

      true ->
        {was?, st} = Lease.attach(st)
        Lease.note_pid(st, pid)
        {ok(%{"topic" => topic, "attached" => true, "was_attached" => was?}), attached_start(st, topic, was?)}
    end
  end

  # the first attach after a lapse starts what waited for it
  defp attached_start(st, _topic, true), do: st

  defp attached_start(st, topic, false) do
    home_record("open", topic, HomeRec.open(Polianka.EventStore, "hub", topic))
    Hosts.pause_watches(st, topic, false, "topic_close")
    st |> Boot.attached() |> Message.replay_refused() |> Strict.resume_lost()
  end

  # the topic_home record could not be written: today's close/open still runs, the home keeps the previous version
  defp home_record(_what, _topic, :ok), do: :ok

  defp home_record(what, topic, {:error, why}),
    do: Logger.warning("edge runtime: topic_home #{what} of #{topic} failed: #{inspect(why, limit: 5)}")

  # topic_watches: archive pauses the topic's armed watches (records kept) and holds their wakes; unarchive resumes
  # both. A topic with no watch hub running has nothing to pause: its restored records carry paused_by.
  defp do_topic_watches(c, st) do
    topic = Lifecycle.topic(c, rows(st), sid(c))
    on? = get_in(c, ["args", "paused"]) in [true, "true"]
    why = get_in(c, ["args", "why"]) || "topic_archived"

    cond do
      not is_binary(topic) ->
        {err("topic_watches: topic required"), st}

      # shared-edits J: an archive pause is a topic_settings record (watches_paused) the settings runner applies;
      # any other reason (topic_close) keeps the direct path, since the record carries no reason and a resume lifts
      # only what its own reason paused
      why == "topic_archived" ->
        case record_pause(c, topic, on?) do
          {:ok, w} ->
            {ok(%{"topic" => topic, "paused" => on?, "recorded" => true, "record_version" => w.version}), st}

          other ->
            Logger.warning(
              "edge runtime: topic_watches #{topic} record not written (#{inspect(other, limit: 5)}), paused by the old path"
            )

            Hosts.pause_watches(st, topic, on?, why)
            {ok(%{"topic" => topic, "paused" => on?}), st}
        end

      true ->
        Hosts.pause_watches(st, topic, on?, why)
        {ok(%{"topic" => topic, "paused" => on?}), st}
    end
  end

  defp record_pause(c, topic, on?) do
    Polianka.Records.Settings.pause_watches(topic, Polianka.Records.Settings.writer(c), on?)
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  # R40 (TS children.ts reopen): a completed/killed session restarts from its saved state; the
  # optional text reaches it as its next prompt once the daemon is up. A live session just gets the text.
  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  defp do_reopen_session("reopen_session", c, st) do
    sid = sid(c)
    a = c["args"] || %{}
    text = a["text"] || c["text"]
    text = if is_binary(text) and String.trim(text) != "", do: text

    case row(st, sid) do
      nil ->
        {err("reopen_session: unknown session #{inspect(sid)}"), st}

      %{"status" => s0} = s when s0 in @live ->
        # still running yet ✔ in the core: record the reopen so the core clears complete
        publish_reopened(st, s, c, s0, text)

        if text, do: Effects.send_message(st, sid, text)
        {ok(%{"session" => sid, "status" => s0, "dup" => true}), st}

      s ->
        reopen_stopped(st, s, c, sid, text)
    end
  end

  defp publish_reopened(st, s, c, prev_status, text) do
    Effects.publish(
      st,
      s,
      "session.reopened",
      reject_nil(%{
        "actor" => c["actor"] || "human",
        "via" => c["via"],
        "prev_status" => prev_status,
        "with_message" => text != nil
      })
    )
  end

  defp reopen_stopped(st, s, c, sid, text) do
    st = Runtime.update(st, sid, %{"completing" => nil, "stopped_by" => nil})
    publish_reopened(st, s, c, s["status"], text)

    st = Notes.session_delta(st, s, "↺ #{s["name"] || sid} reopened")
    # a stop still running off the runtime: the message goes out with the resume (stop_done/2)
    stopping = row(st, sid)["stopping"] == true
    {r, st} = Sessions.do_resume(sid, row(st, sid), st, if(stopping, do: List.wrap(text), else: []))

    if text != nil and not stopping do
      Effects.send_when_up(st, sid, text)
    end

    {Map.put(r, "reopened", true), st}
  end

  # C51 (TS handoff.ts): Lili's handoff choice (web op handoff) and the session's hub_handoff note
  defp do_handoff("handoff", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(node when)))
    node = a["node"] || sid(c)

    cond do
      not is_map(row(st, node)) ->
        {err("handoff: unknown session #{inspect(node)}"), st}

      a["when"] not in ~w(now after_task never) ->
        {err("handoff: when must be now, after_task or never"), st}

      # a records request applied again (its pass crashed after this op) is answered, not handed off twice
      is_binary(key = c["records_request"]) and row(st, node)["handoff_request"] == key ->
        {ok(%{"session" => node, "handoff" => Handoff.get(row(st, node))["state"], "repeat" => true}), st}

      true ->
        st = Answers.handoff_step(st, node, &Handoff.decide(&1, a["when"]))

        st =
          if is_binary(c["records_request"]),
            do: Runtime.update(st, node, %{"handoff_request" => c["records_request"]}),
            else: st

        {ok(%{"session" => node, "handoff" => Handoff.get(row(st, node))["state"]}), st}
    end
  end

  defp do_handoff_note("handoff_note", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(node note)))
    node = a["node"] || sid(c)
    note = a["note"]

    cond do
      not is_map(row(st, node)) ->
        {err("handoff_note: unknown session #{inspect(node)}"), st}

      not is_binary(note) or not Handoff.valid_note?(note) ->
        {err("handoff_note: note is missing #{Enum.join(Handoff.missing(note), ", ")}"), st}

      true ->
        st = Answers.handoff_step(st, node, &Handoff.note(&1, note))
        {ok(%{"session" => node, "handoff" => Handoff.get(row(st, node))["state"]}), st}
    end
  end

  defp do_release("release", c, st) do
    sid = sid(c)

    case row(st, sid) do
      nil ->
        {err("release: unknown session #{inspect(sid)}"), st}

      s ->
        run = s["run"] || Launch.default_run(st)

        case Effects.release(st, sid, run) do
          r when r in [:ok, {:error, :not_found}] ->
            {ok(%{"session" => sid, "status" => "released", "run" => run}),
             Runtime.update(st, sid, %{"status" => "released"})}

          other ->
            {err("release: #{inspect(other)}"), st}
        end
    end
  end

  # Lili's task for the topic manager (web "Ask manager"): a polianka delegate message that starts a turn
  defp do_delegate("delegate", c, st) do
    a = c["args"] || %{}
    task = String.trim(to_string(a["task"] || c["task"] || ""))
    topic = c["topic"] || get_in(row(st, sid(c) || ""), ["topic"])
    mgr = Enum.find(Map.values(rows(st)), &(&1["topic"] == topic and &1["role"] in ["manager", "root"]))
    # a preset (`preset`, or the older `mode`) is a shortcut for access, pace and plan, which may also be given singly
    preset = blank_nil(a["preset"]) || blank_nil(a["mode"]) || "research"
    name = blank_nil(a["name"])
    given = for k <- ~w(access pace plan), blank_nil(a[k]) != nil, into: %{}, do: {k, a[k]}
    settings = Polianka.Settings.normalize(given, Polianka.Settings.preset(preset) || %{})
    mode = Polianka.Settings.mode_of(settings)

    cond do
      task == "" ->
        {err("delegate: task required"), st}

      Polianka.Settings.preset(preset) == nil ->
        {err("delegate: unknown preset #{inspect(preset)}"), st}

      name && not Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) ->
        {err("delegate: name must be a slug [a-z0-9-]{1,40}"), st}

      mgr == nil ->
        {err("delegate: topic #{inspect(topic)} has no manager on this edge"), st}

      sid(c) not in [nil, mgr["id"]] ->
        {err("delegate goes to the topic manager"), st}

      mgr["status"] not in @live ->
        {err("delegate: manager #{mgr["id"]} is #{mgr["status"]}"), st}

      true ->
        send_delegate(st, c, a, mgr, task, {mode, settings}, name)
    end
  end

  defp send_delegate(st, c, a, mgr, task, {mode, settings}, name) do
    text =
      Prompts.delegate_text(%{
        task: task,
        mode: mode,
        settings: settings,
        name: name,
        model: blank_nil(a["model"]),
        thinking: blank_nil(a["thinking"]),
        via: c["via"]
      })

    cid = c["cmd_id"] || c["id"]

    Effects.publish(
      st,
      mgr,
      "input.received",
      reject_nil(%{
        "node" => mgr["id"],
        "kind" => "delegate",
        "actor" => c["actor"],
        "via" => c["via"],
        "text_excerpt" => String.slice(task, 0, 2048),
        "chars" => String.length(task),
        "cmd_id" => cid,
        "mode" => mode
      })
    )

    {r, st} = Notes.with_notes(st, mgr["id"], %{"type" => "prompt", "message" => text})
    Effects.deliver_rpc(st, mgr, r, cid, c["actor"] || "human")
    {ok(%{"session" => mgr["id"], "mode" => mode}), st}
  end

  # R39 (TS relaunch_root): Lili's Relaunch button. The manager restarts once its turn ends (or now
  # when idle or dead), an errored topic root is started again; the auto budget starts over.
  defp do_relaunch_root("relaunch_root", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"])

    case topic && Roots.manager_of(st, topic) do
      nil ->
        {err("relaunch_root: no manager session for topic #{inspect(topic)}"), st}

      s ->
        st = %{
          st
          | root_fails: Map.delete(st.root_fails, topic),
            roots: if(st.roots[topic] == :errored, do: Map.delete(st.roots, topic), else: st.roots)
        }

        st = Map.put(st, :mgr_relaunch, Map.delete(Map.get(st, :mgr_relaunch, %{}), topic))
        Stale.relaunch_manager(st, s, "button", nil, c)
    end
  end

  # relaunch_stale: sessions still on an old jcode build move to the current one once their run is quiet.
  # dry_run (default true) lists the plan of the last probe and changes nothing. The real run queues each
  # stale session (restart_when_idle/2 waits; access_restart/3 relaunches it and publishes build.changed).
  defp do_relaunch_stale("relaunch_stale", c, st) do
    dry = get_in(c, ["args", "dry_run"]) != false and c["dry_run"] != false

    case st.builds do
      nil ->
        # no snapshot yet (just after a reload or start): probe now instead of waiting for the next tick
        {ok(%{
           "dry_run" => dry,
           "probed" => false,
           "sessions" => [],
           "note" => "no build probe yet, probing now; ask again in a few seconds"
         }), Stale.builds_watch(st)}

      %{current: cur, rows: rows} when dry ->
        {ok(%{"dry_run" => true, "probed" => true, "current" => cur, "as_of" => st.builds_at, "sessions" => rows}), st}

      %{current: cur, rows: rows} ->
        {st, out} = Enum.reduce(rows, {st, []}, &queue_stale_row/2)

        {ok(%{
           "dry_run" => false,
           "probed" => true,
           "current" => cur,
           "as_of" => st.builds_at,
           "sessions" => Enum.reverse(out)
         }), st}
    end
  end

  defp queue_stale_row(row, {acc_st, acc}) do
    sid = row["session"]
    s = row(acc_st, sid)

    cond do
      row["state"] != "stale" ->
        {acc_st, [row | acc]}

      s == nil or s["status"] not in @live ->
        {acc_st, [Map.put(row, "action", "skipped: session not live") | acc]}

      s["access_pending_restart"] == true and s["restart_reason"] == "stale_build" ->
        # queued before, possibly by a runtime that has since restarted: make sure a waiter exists
        waiting = MapSet.member?(Map.get(acc_st, :stale_waiters, MapSet.new()), sid)
        acc_st = if waiting, do: acc_st, else: Sessions.restart_when_idle(acc_st, sid)
        {acc_st, [Map.put(row, "action", "queued") | acc]}

      s["access_pending_restart"] == true ->
        {acc_st, [Map.put(row, "action", "skipped: restart already pending") | acc]}

      true ->
        acc_st =
          Runtime.update(acc_st, sid, %{
            "access_pending_restart" => true,
            "restart_reason" => "stale_build",
            "access_now" => nil,
            "access_boundary" => nil
          })

        {Sessions.restart_when_idle(acc_st, sid), [Map.put(row, "action", "queued") | acc]}
    end
  end
end
