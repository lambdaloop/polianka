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
  alias Polianka.Edge.Commands.Lifecycle
  alias Polianka.Edge.Handoff
  alias Polianka.Edge.Runtime.Defer
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Edge.Runtime.Restarts
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Rpc
  alias Polianka.Edge.Runtime.Sessions
  alias Polianka.Edge.Runtime.Stale
  alias Polianka.Harness.H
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
      "reopen_session",
      "handoff",
      "handoff_note",
      "release",
      "delegate",
      "relaunch_root",
      "relaunch_stale"
    ]

  @doc "Run `op` against the runtime state: `{reply, state}`."
  @spec run(String.t(), map, map) :: {map, map}
  def run("handoff", c, st), do: do_handoff("handoff", c, st)
  def run("handoff_note", c, st), do: do_handoff_note("handoff_note", c, st)
  def run("release", c, st), do: do_release("release", c, st)
  def run("spawn", c, st), do: do_spawn("spawn", c, st)
  def run(op, c, st) when op in ["complete_session", "kill"], do: do_complete_session(op, c, st)
  def run("resume", c, st), do: do_resume("resume", c, st)
  def run("pause", c, st), do: do_pause("pause", c, st)
  def run("close_topic", c, st), do: do_close_topic("close_topic", c, st)
  def run("delegate", c, st), do: do_delegate("delegate", c, st)
  def run("relaunch_root", c, st), do: do_relaunch_root("relaunch_root", c, st)
  def run("relaunch_stale", c, st), do: do_relaunch_stale("relaunch_stale", c, st)
  def run("reopen_session", c, st), do: do_reopen_session("reopen_session", c, st)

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
        # an explicit effort is a pick (thinking, or the spawn's effort); without one the planned level runs
        pick = blank_nil(c["thinking"]) || blank_nil(Models.spawn_effort_arg(c))

        s =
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
            # a folder topic's manager (Topic.Create via `polianka topic open`): its folder and slug
            "cwd" => if(c["role"] in ["manager", "root"], do: c["cwd"]),
            "slug" => if(c["role"] in ["manager", "root"], do: c["slug"]),
            "status" => "starting",
            "at" => now()
          }
          |> reject_nil()

        # a spawn without a model or thinking runs the planned ones (parent's, else Lili's ~/.jcode/config.toml,
        # else the home's), and they are SENT at start: before, the row showed the plan while jcode ran its
        # seeded home default (opus, effort low)
        s = Models.put_new_blank(s, "model", Models.planned_model(st, s))

        case Models.spawn_effort(s, pick) do
          {:error, e} ->
            {err(e), st}

          {:ok, s} ->
            st = st |> Runtime.put(s) |> Roots.ensure_root(s) |> Restarts.save_first_bounds(s, c["bounds"])

            if s["model"],
              do:
                Runtime.publish(
                  st,
                  s,
                  "session.status",
                  reject_nil(%{"model" => s["model"], "thinking" => s["thinking"]})
                )

            {ok(%{"session" => sid}), Launch.launch(st, s, true)}
        end
    end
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

        comp =
          reject_nil(%{
            "outcome" => a["outcome"] || c["outcome"],
            "parent_completed" => a["parent_completed"],
            "quiet" => c["quiet"],
            "actor" => c["actor"],
            "via" => c["via"],
            "at" => now()
          })

        if op == "complete_session" and when_ == "after_turn" and s["status"] in @live do
          # the busy probe asks the session (up to 250 ms): off the topic edge, the command answers from its job
          m = Runtime.mod(st)

          Defer.run(
            c,
            st,
            fn -> {:done, Sessions.busy_in?(m, sid)} end,
            {__MODULE__, :complete_probed, [op, c, sid, comp, done]},
            5_000
          )
        else
          complete_apply(st, op, c, s, comp, done, false)
        end
    end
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
        Runtime.publish(st, s, "session.status", %{
          "status" => "working",
          "status_detail" => "completing after this turn"
        })

    me = self()
    m = Runtime.mod(st)
    every = st.o[:restart_poll_ms] || 500
    deadline = System.monotonic_time(:millisecond) + (st.o[:restart_wait_ms] || 6 * 3_600_000)

    Runtime.run(st, fn ->
      Sessions.wait_idle(m, sid, every, deadline)
      send(me, {:finalize_complete, sid})
    end)

    {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "completed" => done}), st}
  end

  defp complete_apply(st, op, c, s, comp, done, false) do
    {status, st} = Sessions.finalize_stop(st, op, s, comp, c["reason"])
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
        Runtime.publish(st, row(st, sid), "control.applied", Lifecycle.control_applied(c, "pause", sid, [sid]))
        {ok(%{"session" => sid, "status" => "paused"}), st}
    end
  end

  # close_topic: the topic's manager is closed on purpose (never inferred from a TUI disconnect). Every live session
  # of the topic, children and manager, is queued to stop once its own turn, ask and connecting state have ended
  # (a turn is never cut). A child stops with its daemon reaped (what runs inside it dies: Lili's answer), is marked
  # paused with status_reason "manager_close" and gets a resume note. Reopening the manager resumes these children on
  # the current jcode build (start_resume/4). Watches stay armed: only complete and kill end them.
  defp do_close_topic("close_topic", c, st) do
    topic = Lifecycle.topic(c, rows(st), sid(c))
    now? = Lifecycle.flag?(c, "now")

    if is_binary(topic) and now? do
      # the TUI was closed: nothing waits. Turns are interrupted, sessions stop, every run's processes are killed.
      ids = Lifecycle.live_ids(rows(st), topic, @live)
      {st, shared} = Stale.close_now(st, ids)
      left = Enum.reduce(ids, 0, fn id, n -> n + length(H.procs(Launch.run_of(st, row(st, id)))) end)
      {ok(%{"topic" => topic, "closed" => ids, "shared_runs" => shared, "left_procs" => left}), st}
    else
      if is_binary(topic) do
        ids = Lifecycle.live_ids(rows(st), topic, @live)
        st = Enum.reduce(ids, st, &Stale.queue_close(&2, &1))
        {ok(%{"topic" => topic, "queued" => ids}), st}
      else
        {err("close_topic: topic required"), st}
      end
    end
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
        Runtime.publish(
          st,
          s,
          "session.reopened",
          reject_nil(%{
            "actor" => c["actor"] || "human",
            "via" => c["via"],
            "prev_status" => s0,
            "with_message" => text != nil
          })
        )

        if text, do: Runtime.mod(st).send_message(sid, text)
        {ok(%{"session" => sid, "status" => s0, "dup" => true}), st}

      s ->
        st = Runtime.update(st, sid, %{"completing" => nil, "stopped_by" => nil})

        Runtime.publish(
          st,
          s,
          "session.reopened",
          reject_nil(%{
            "actor" => c["actor"] || "human",
            "via" => c["via"],
            "prev_status" => s["status"],
            "with_message" => text != nil
          })
        )

        st = Notes.session_delta(st, s, "↺ #{s["name"] || sid} reopened")
        # a stop still running off the runtime: the message goes out with the resume (stop_done/2)
        stopping = row(st, sid)["stopping"] == true
        {r, st} = Sessions.do_resume(sid, row(st, sid), st, if(stopping, do: List.wrap(text), else: []))

        if text != nil and not stopping do
          m = Runtime.mod(st)
          deadline = System.monotonic_time(:millisecond) + (st.o[:reopen_wait_ms] || 120_000)

          Runtime.run(st, fn ->
            Sessions.wait_up(m, sid, st.o[:restart_poll_ms] || 200, deadline) && m.send_message(sid, text)
          end)
        end

        {Map.put(r, "reopened", true), st}
    end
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

      true ->
        st = Answers.handoff_step(st, node, &Handoff.decide(&1, a["when"]))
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

        case Runtime.release_fun(st.o).(sid, run) do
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
    mode = blank_nil(a["mode"]) || "research"
    name = blank_nil(a["name"])

    cond do
      task == "" ->
        {err("delegate: task required"), st}

      mode not in ~w(research ops build studio) ->
        {err("delegate: unknown mode #{inspect(mode)}"), st}

      name && not Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) ->
        {err("delegate: name must be a slug [a-z0-9-]{1,40}"), st}

      mgr == nil ->
        {err("delegate: topic #{inspect(topic)} has no manager on this edge"), st}

      sid(c) not in [nil, mgr["id"]] ->
        {err("delegate goes to the topic manager"), st}

      mgr["status"] not in @live ->
        {err("delegate: manager #{mgr["id"]} is #{mgr["status"]}"), st}

      true ->
        text =
          Prompts.delegate_text(%{
            task: task,
            mode: mode,
            name: name,
            model: blank_nil(a["model"]),
            thinking: blank_nil(a["thinking"]),
            via: c["via"]
          })

        cid = c["cmd_id"] || c["id"]

        Runtime.publish(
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
        Answers.deliver(st, mgr["id"], fn -> Rpc.rpc(st, mgr, r, cid, c["actor"] || "human") end)
        {ok(%{"session" => mgr["id"], "mode" => mode}), st}
    end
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
        {st, out} =
          Enum.reduce(rows, {st, []}, fn row, {acc_st, acc} ->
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
          end)

        {ok(%{
           "dry_run" => false,
           "probed" => true,
           "current" => cur,
           "as_of" => st.builds_at,
           "sessions" => Enum.reverse(out)
         }), st}
    end
  end
end
