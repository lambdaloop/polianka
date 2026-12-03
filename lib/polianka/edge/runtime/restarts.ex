defmodule Polianka.Edge.Runtime.Restarts do
  @moduledoc false
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Commands
  alias Polianka.Harness.H
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1, trows: 1]
  alias Polianka.Edge.Runtime.AccessWake
  alias Polianka.Edge.Runtime.Cause
  alias Polianka.Edge.Runtime.HostDeps
  require Logger
  alias Polianka.Edge.Runtime.Prompts
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{AccessAudit, Answers}
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Lease
  alias Polianka.Edge.Runtime.Parked
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Stale
  alias Polianka.Tools.Hub, as: HubTools
  import Polianka.Edge.Runtime.Sessions
  @live ~w(starting live)
  @stale_reasons ["stale_build", "topic_restart", "manager_close"]

  # A session whose launch task is still running (status "starting": worktree, session process, daemon
  # boot, model restore) must not be stopped under it: the launch would fail with :noproc, the session
  # would be marked errored, and the orphaned first connect would still hold the daemon lock the second
  # start waits on. Wait for :spawned (live or failed), at most :starting_wait_ms (default 5 min).
  @doc false
  def access_restart(st, sid, deadline \\ nil) do
    # a pending access restart waits for its topic's jcode: no stop and no start while the lease is not held (a close still stops)
    case row(st, sid) do
      %{"access_pending_restart" => true} = s ->
        # a topic close is an explicit stop (it clears the lease first), so its stop still runs; no start does
        if Lease.attached?(st, s["topic"]) or s["restart_reason"] == "manager_close",
          do: access_restart_attached(st, sid, deadline),
          else: recheck_access_restart(st, sid)

      _ ->
        access_restart_attached(st, sid, deadline)
    end
  end

  defp access_restart_attached(st, sid, deadline) do
    now = System.monotonic_time(:millisecond)
    deadline = deadline || now + (st.o[:starting_wait_ms] || 300_000)

    case row(st, sid) do
      %{"access_pending_restart" => true, "status" => "starting"} when now < deadline ->
        Process.send_after(self(), {:access_restart, sid, deadline}, st.o[:restart_poll_ms] || 500)
        st

      %{"access_pending_restart" => true, "restart_reason" => "manager_close", "status" => s0} when s0 in @live ->
        if Stale.turns_idle?(st, sid) do
          log_manager_close_fired(st, sid)
          Stale.close_session(st, sid)
        else
          recheck_access_restart(st, sid)
        end

      %{"access_pending_restart" => true, "restart_reason" => r, "status" => s0} = s
      when r in @stale_reasons and s0 in @live ->
        if Stale.relaunch_ready?(st, sid, r) do
          Stale.stale_restart(st, sid, s)
        else
          # a turn, ask, background task, child or swarm helper runs on the run: check again later
          recheck_access_restart(st, sid)
        end

      %{"access_pending_restart" => true, "status" => s0} = s when s0 in @live ->
        # session_opts (home seeding, sandbox files) and the daemon reap touch the disk and processes: off the runtime
        job = fn -> access_relaunch_stop(st, sid, s) end
        Roots.io_then(st, s["topic"], {:access_restart, sid}, job, 120_000, {:access_relaunch, sid})

      # the relaunch did not happen (session gone meanwhile): release what was held for it
      s when is_map(s) ->
        access_restart_skipped(st, sid, s)

      _ ->
        st
    end
  end

  # F3: a queued manager_close fires with or without a lease; record which close queued it
  defp log_manager_close_fired(st, sid) do
    s = row(st, sid)
    attrs = %{"queued" => Cause.of_row(s), "lease" => Lease.attached?(st, s["topic"])}
    Cause.log(s["topic"], sid, Cause.new("manager_close_fired", attrs))
  end

  defp recheck_access_restart(st, sid) do
    Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
    st
  end

  defp access_restart_skipped(st, sid, s) do
    Logger.info(
      "edge runtime: #{sid} access restart skipped (pending #{inspect(s["access_pending_restart"])}, status #{inspect(s["status"])})"
    )

    # only when a relaunch was really pending and did not happen: a duplicate waiter's message arrives after the
    # first relaunch already cleared the flag (and released the hold itself once the new run is up), and releasing
    # held deploy actions then, while that run is still starting, would be too early
    if s["access_pending_restart"] == true and s["role"] in ["manager", "root"],
      do: (st.o[:hold_actions] || (&Stale.hold_actions/2)).(s["topic"], false)

    # never drop a grant notice: release what was parked (the session queues it until it is up)
    st = Runtime.update(st, sid, %{"access_pending_restart" => false, "restart_reason" => nil})
    Parked.release_ready(st, sid)
  end

  # off the runtime: the new options, then the old daemon stopped (and reaped when it was its own)
  defp access_relaunch_stop(st, sid, s) do
    t0 = now_ms()
    opts = Launch.session_opts(st, s)
    t1 = now_ms()
    m0 = Runtime.mod(st)
    if function_exported?(m0, :note_relaunch, 2), do: m0.note_relaunch(sid, "the access granted to you")

    case Polianka.Edge.Runtime.Ops.stop_bounded(st.o, sid) do
      :ok -> finish_relaunch_stop(st, sid, s, opts, t0, t1)
      {:error, _} = err -> err
    end
  end

  defp finish_relaunch_stop(st, sid, s, opts, t0, t1) do
    t2 = now_ms()
    own? = own_daemon?(st, s, opts)

    # the sandbox is fixed when the daemon starts: a session with its own daemon gets a new one
    if own? do
      H.note_lost(opts[:run], "its access changed")
      (st.o[:reap] || (&H.reap/1)).(opts[:run])
    else
      if s["role"] in ["manager", "root"], do: Stale.replace_stale_daemon(st, s, opts)
    end

    Logger.info(
      "edge runtime: #{sid} relaunching for its access (own daemon: #{own?}, run #{opts[:run]}): " <>
        "opts #{t1 - t0} ms, stop #{t2 - t1} ms, reap #{now_ms() - t2} ms"
    )

    opts
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc false
  # a continuation job finished (Roots.io_then/6): back on the runtime
  def io_cont(st, {:review_settled, sid, outcome}, res), do: Roots.review_report(st, sid, outcome, res)

  def io_cont(st, {:settings_flushed, topic}, res), do: Polianka.Edge.Runtime.SettingsCache.flushed(st, topic, res)

  # the stops and the reap of a queued close finished (Stale.close_session/2): the rows are paused either way, a
  # failed or late stop is logged (the session's own terminate and the next resume settle what is left)
  def io_cont(st, {:close_session, sid, mine}, res) do
    case res do
      {:error, e} -> Logger.warning("edge runtime: closing #{sid} did not finish cleanly: #{inspect(e, limit: 5)}")
      _ -> :ok
    end

    Stale.close_group_state(st, mine)
  end

  # the stops and the reap of a stale-build relaunch finished (Stale.stale_restart/3)
  def io_cont(st, {:stale_restart, sid, dir}, res), do: Stale.stale_relaunched(st, sid, dir, res)

  def io_cont(st, {:access_relaunch, sid}, {:error, e}) do
    Logger.warning("edge runtime: #{sid} access relaunch stop failed: #{inspect(e, limit: 5)}; retrying")
    Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
    st
  end

  def io_cont(st, {:access_relaunch, sid}, opts) do
    case row(st, sid) do
      %{"access_pending_restart" => true} -> access_relaunch_start(st, sid, opts)
      _ -> st
    end
  end

  defp access_relaunch_start(st, sid, opts) do
    st = Runtime.update(st, sid, %{"access_pending_restart" => false, "access_now" => nil, "access_boundary" => nil})
    s = row(st, sid)
    start = Runtime.start_fun(st.o)
    mgr? = s["role"] in ["manager", "root"]
    hold = st.o[:hold_actions] || (&Stale.hold_actions/2)

    Runtime.run(st, fn ->
      start.(Launch.with_prompt(opts, st, s))
      Parked.release(sid)
      if mgr?, do: hold.(s["topic"], false)
    end)

    added = s["access_added"] || []
    st = Runtime.update(st, sid, %{"access_added" => []})

    Runtime.publish(
      st,
      s,
      "sandbox.changed",
      reject_nil(%{
        "node" => sid,
        "access" => s["access"],
        "reason" => "access_changed",
        "access_pending" => false,
        "notice" => applied_notice(added),
        "profile" => opts[:sandbox] && inspect(opts[:sandbox], limit: 20)
      })
    )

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

    if not Lease.attached?(st) or (is_integer(st.rehome_probing) and t - st.rehome_probing < 30_000) do
      st
    else
      me = self()

      Runtime.run(st, fn ->
        cands =
          for s <- Map.values(trows(st)),
              s["status"] in @live and s["home"] == nil and s["role"] not in ["manager", "root"],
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
      max_concurrency: 16,
      timeout: :infinity,
      ordered: false
    )
    |> Enum.flat_map(fn
      {:ok, l} -> [l]
      _ -> []
    end)
  end

  @doc false
  def apply_rehome_looks(st, looks) do
    Enum.reduce(looks, Map.put(st, :rehome_probing, nil), fn {id, shared, info}, st ->
      s = row(st, id)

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
  # its current access builds (H.stale_sandbox/1); a mismatch relaunches the daemon at the session's
  # next tool call. Covers grants that never triggered a restart and sandbox changes that arrive by hot
  # load. One relaunch per session per 10 minutes at most.
  # The spec is built inside the check task, not here: session_opts makes directories, seeds homes and
  # moves shared state on the NFS home. Built here, fifty children stalled the runtime 4 to 6 s every tick.
  # One check runs at a time (:respec_busy): a slow tick never stacks checks behind it.
  # credo:disable-for-next-line
  @doc false
  def respec_live(st) do
    me = self()
    stale = st.o[:stale_fun] || (&H.stale_sandbox/1)
    build = st.o[:respec_opts] || (&Launch.session_opts(st, &1))
    cands = if Lease.attached?(st), do: respec_candidates(st), else: []

    ref = make_ref()
    st = if cands != [] and respec_free?(st), do: claim_respec(st, ref), else: st

    if cands != [] and st.respec.busy == ref do
      Runtime.run(st, fn ->
        try do
          for s <- cands, do: respec_check(st, s, build, stale, me)
        after
          send(me, {:respec_done, ref})
        end
      end)
    end

    st
  end

  # a check whose task was killed (hung NFS read, crash) never sends :respec_done: after a deadline its claim
  # is void, or respec would stay busy for good. busy_at is absent in a state made before this field existed.
  defp respec_free?(%{respec: %{busy: nil}}), do: true

  defp respec_free?(%{respec: %{busy_at: at}} = st) when is_integer(at) do
    System.monotonic_time(:millisecond) - at > (st.o[:respec_deadline_ms] || 900_000)
  end

  # a claim from before busy_at existed (hot reload while a check hung) is the stuck case: treat it as expired
  defp respec_free?(_st), do: true

  defp claim_respec(st, ref) do
    put_in(st.respec, Map.merge(st.respec, %{busy: ref, busy_at: System.monotonic_time(:millisecond)}))
  end

  # a session still being launched (worktree, daemon boot) has no sandbox.json yet: not stale, just not up
  defp respec_candidates(st) do
    now = System.monotonic_time(:millisecond)
    seen = st.respec.seen
    every = st.o[:respec_every_ms] || 600_000

    for s <- Map.values(trows(st)),
        s["status"] == "live",
        s["role"] not in ["manager", "root"],
        s["access_pending_restart"] != true,
        (t = Map.get(seen, s["id"])) == nil or now - t > every,
        do: s
  end

  defp respec_check(st, s, build, stale, me) do
    opts = Polianka.Safe.run(:respec_build, fn -> build.(s) end, nil)

    if opts && own_daemon?(st, s, opts) do
      why =
        try do
          stale.(Keyword.put(opts, :respec, true))
        catch
          _, _ -> nil
        end

      if why, do: send(me, {:respec_stale, s["id"], why})
    end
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
      runs = for(s <- Map.values(rows(st)), s["status"] in @live, do: s["run"] || Launch.default_run(st)) |> Enum.uniq()

      if runs != [] do
        Runtime.run(st, fn ->
          for r <- runs, is_binary(r) do
            try do
              if H.ghosts?(r), do: H.kill_ghosts(r)
            catch
              _, _ -> :ok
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
    s = row(st, sid)

    cond do
      not is_binary(text) or text == "" ->
        st

      s["access_pending_restart"] == true ->
        Parked.park(st, sid, text)

      Roots.live?(st, sid) ->
        m = Runtime.mod(st)
        Answers.deliver(st, sid, fn -> m.send_message(sid, text) end)
        st

      true ->
        st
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
  def root_handler(rt), do: {Polianka.Edge.Runtime.Restarts, :root_handler_send, [rt]}

  @doc false
  def root_handler_send(rt, {:handler, kind, ask, ans}), do: send(rt, {:root_handler, kind, ask, ans})

  @doc false
  def apply_root_handler(st, kind, ask, ans) do
    st = handle_root_answer(st, kind, ask, ans)
    if kind == :access, do: AccessAudit.applied(ask["id"])
    st
  end

  defp handle_root_answer(st, kind, ask, ans) do
    sid = ask["session"]
    opt = to_string(ans["option"] || "") |> String.downcase()
    yes? = opt in ~w(approve approved allow yes grant ok resume retry restart)
    c = %{"actor" => "human", "via" => ans["via"] || "web", "session" => sid}

    log_access_answer(kind, ask, sid, opt)

    cond do
      row(st, sid) == nil ->
        Logger.error("edge runtime: #{kind} answer #{ask["id"]} for unknown session #{inspect(sid)} dropped")
        AccessAudit.failed(sid, ask["id"], "unknown session")
        st

      # C31: an answer for a session whose host restart waits on its turn rides the restart
      kind == :hold ->
        hold_for_restart(st, sid, ans["text"])

      kind == :access and is_map(ask["access"]) and
          ask["access"]["op"] in ~w(project_roots topic_grant request start settings topic_move) ->
        access_op_answered(ask["access"]["op"], st, sid, ask, ans, c, yes?)

      kind == :access and yes? and is_map(ask["access"]) ->
        internal_set_access(st, c, sid, ask)

      kind in [:recovery, :sandbox] and yes? and not Roots.live?(st, sid) ->
        {_, st} = Commands.run("resume", c, st)
        st

      Roots.live?(st, sid) ->
        deliver_answer(st, sid, ask, ans)

      true ->
        st
    end
  end

  defp internal_set_access(st, c, sid, ask) do
    {res, st} =
      Commands.run(
        "set_access",
        Map.merge(c, %{"internal" => true, "args" => %{"node" => sid, "access" => ask["access"]}}),
        st
      )

    unless match?(%{"accepted" => true}, res), do: AccessAudit.failed(sid, ask["id"], failure_detail(res))
    st
  end

  defp failure_detail(res), do: if(is_map(res), do: inspect(res["error"] || res), else: inspect(res))

  defp deliver_answer(st, sid, ask, ans) do
    m = Runtime.mod(st)
    text = Prompts.answer_text(Map.merge(ans, %{"ask" => ask["id"]}))
    Answers.deliver(st, sid, fn -> m.send_message(sid, text) end)
    st
  end

  defp log_access_answer(:access, ask, sid, opt) do
    Logger.info(
      "edge runtime: access answer #{ask["id"]} for #{sid}: #{opt} (op #{inspect(get_in(ask, ["access", "op"]))})"
    )
  end

  defp log_access_answer(_kind, _ask, _sid, _opt), do: nil

  defp access_op_answered("project_roots", st, sid, ask, ans, _c, yes?), do: roots_answered(st, sid, ask, ans, yes?)
  defp access_op_answered("topic_grant", st, sid, ask, ans, _c, yes?), do: topic_grant_answered(st, sid, ask, ans, yes?)
  defp access_op_answered("request", st, sid, ask, ans, c, _yes?), do: access_request_answered(st, sid, ask, ans, c)

  # Pace / Plan change a session asked for: Allow runs set_settings (no restart), Deny tells the session
  defp access_op_answered("settings", st, sid, ask, _ans, c, yes?) do
    changes = (ask["access"] || %{})["changes"] || %{}

    if yes? do
      Enum.reduce(changes, st, fn {setting, value}, st ->
        args = %{"node" => sid, "setting" => setting, "value" => value}
        {_, st} = Commands.run("set_settings", Map.merge(c, %{"internal" => true, "args" => args}), st)
        st
      end)
    else
      m = Runtime.mod(st)
      lines = Enum.join((ask["access"] || %{})["lines"] || [], ", ")
      text = "[polianka settings] Lili denied your request (#{lines}). Carry on as you are; don't ask again."
      if Roots.live?(st, sid), do: Answers.deliver(st, sid, fn -> m.send_message(sid, text) end)
      st
    end
  end

  defp access_op_answered("topic_move", st, sid, ask, ans, _c, yes?), do: move_answered(st, sid, ask, ans, yes?)

  # G31/C41: start cards are core's (Tools.start_card_followups); never set_access the parent
  defp access_op_answered("start", st, _sid, _ask, _ans, _c, _yes?), do: st

  # Rule 3: Lili's first Start card of a topic carries the bounds it proposed; saved once as the
  # topic's project roots (as if she approved them in settings) while the topic has none
  @doc false
  def save_first_bounds(st, s, bounds) when is_list(bounds) and bounds != [] do
    topic = s["topic"]
    cur = List.wrap((Map.get(st, :topic_settings, %{})[topic] || %{})["project_roots"])
    at = DateTime.utc_now() |> DateTime.to_iso8601()

    list =
      Enum.reduce(bounds, [], fn p, acc ->
        case Polianka.ProjectRoots.add(acc, p, at) do
          {:ok, l} -> l
          _ -> acc
        end
      end)

    if is_binary(topic) and Polianka.ProjectRoots.paths(%{"project_roots" => cur}) == [] and list != [] do
      {_, st} =
        Commands.run(
          "topic_settings",
          %{
            "topic" => topic,
            "actor" => "human",
            "via" => "start card",
            "args" => %{"patch" => %{"project_roots" => list}}
          },
          st
        )

      st
    else
      st
    end
  end

  def save_first_bounds(st, _s, _bounds), do: st

  # Move-folder card (Move browser "Request access & move"): Allow runs the move it carries, re-checked
  # against its plan hash; Deny leaves the folder. Only Lili, or the manager on a card routed to it, moves.
  defp move_answered(st, sid, ask, ans, yes?) do
    acc = ask["access"] || %{}
    human? = to_string(ans["actor"] || "human") in ["human", "lili"]

    if yes? and not human? and acc["route"] != "manager" do
      Logger.warning("edge runtime: move card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored")
    else
      mover = st.o[:topic_move] || (&PoliankaWeb.Actions.topic_move/4)
      Runtime.run(st, fn -> HostDeps.manager_line(sid, move_line(mover, acc, ans, yes?)) end)
    end

    st
  end

  defp move_line(_mover, acc, _ans, false),
    do: "[polianka] The folder move to #{acc["to"]} was declined; nothing moved."

  defp move_line(mover, acc, ans, true) do
    opts = [actor: to_string(ans["actor"] || "human"), via: ans["via"] || "web"]

    case mover.(acc["topic"], acc["to"], acc["hash"], opts) do
      {:ok, _} -> "[polianka] Access approved: the topic folder moved to #{acc["to"]}."
      other -> "[polianka] Access approved, but the folder move did not run (#{inspect(other)}); nothing moved."
    end
  end

  # hub_propose_roots card: Lili's Approve saves the proposed roots to the topic settings (the same
  # topic_settings command the settings page sends); Reject leaves them; the manager gets one line
  @doc false
  def roots_answered(st, sid, ask, ans, yes?) do
    topic = (row(st, sid) || %{})["topic"]
    paths = List.wrap(get_in(ask, ["access", "paths"]))
    human? = to_string(ans["actor"] || "human") in ["human", "lili"]

    cond do
      not is_binary(topic) ->
        Logger.warning("edge runtime: project roots answer without a topic (#{sid})")
        st

      yes? and human? ->
        approve_roots(st, sid, topic, paths, ans)

      yes? ->
        Logger.warning("edge runtime: project roots card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored")
        st

      true ->
        Runtime.run(st, fn ->
          HostDeps.manager_line(
            sid,
            "Lili rejected the proposed project roots (#{Enum.join(paths, ", ")}); they stay as they were."
          )
        end)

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
    topic = (row(st, sid) || %{})["topic"]
    proposed = get_in(ask, ["access", "proposed"]) || %{}
    lines = List.wrap(get_in(ask, ["access", "lines"]))
    human? = to_string(ans["actor"] || "human") in ["human", "lili"]

    cond do
      not is_binary(topic) ->
        Logger.warning("edge runtime: topic access answer without a topic (#{sid})")
        st

      yes? and human? ->
        approve_topic_grant(st, sid, topic, ask, ans, proposed, lines)

      yes? ->
        Logger.warning("edge runtime: topic access card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored")
        st

      true ->
        Runtime.run(st, fn ->
          HostDeps.manager_line(
            sid,
            "Lili denied the topic access request (#{Enum.join(lines, ", ")}); the topic stays as it was."
          )
        end)

        st
    end
  end

  defp approve_roots(st, sid, topic, paths, ans) do
    cur = List.wrap((Map.get(st, :topic_settings, %{})[topic] || %{})["project_roots"])
    at = DateTime.utc_now() |> DateTime.to_iso8601()

    list =
      Enum.reduce(paths, cur, fn p, acc ->
        case Polianka.ProjectRoots.add(acc, p, at) do
          {:ok, l} -> l
          _ -> acc
        end
      end)

    {res, st} =
      Commands.run(
        "topic_settings",
        %{
          "topic" => topic,
          "actor" => "human",
          "via" => ans["via"] || "web",
          "args" => %{"patch" => %{"project_roots" => list}}
        },
        st
      )

    line =
      if res["accepted"] == true,
        do: "Lili approved project roots: #{Enum.join(paths, ", ")}.",
        else: "Saving the approved project roots failed: #{inspect(res)}"

    Runtime.run(st, fn -> HostDeps.manager_line(sid, line) end)
    st
  end

  defp approve_topic_grant(st, sid, topic, ask, ans, proposed, lines) do
    scope = %{"access" => proposed, "ask" => ask["id"], "topic" => topic}

    {res, st} =
      Commands.run(
        "grant",
        %{
          "topic" => topic,
          "session" => sid,
          "actor" => "human",
          "args" => %{
            "op" => "create",
            "class" => Polianka.TopicAccess.class(),
            "scope" => scope,
            "via" => ans["via"] || "web",
            "when" => "topic",
            "note" => Enum.join(lines, ", ")
          }
        },
        st
      )

    ok? = is_binary(res["grant"])

    line =
      if ok?,
        do:
          "Lili allowed topic-wide access (#{Enum.join(lines, ", ")}). Your manager may now approve session requests inside it; sessions get nothing automatically. Upload, publish and data_delete still need one card per action.",
        else: "Saving the topic access grant failed: #{inspect(res)}"

    Runtime.run(st, fn -> HostDeps.manager_line(sid, line) end)
    st
  end

  # hub_access_request card (accessrt.ts onAnswer): allow applies the proposed (or edited) access,
  # restarts the session's sandbox at once and tells it after the restart; deny tells
  # it now. The manager gets one line either way.
  @doc false
  def access_request_answered(st, sid, ask, ans, c) do
    m = Runtime.mod(st)

    case HubTools.access_answer(ask, ans) do
      {:allow, next, stext, mtext} when is_map(next) ->
        next = fresh_next(st, sid, ask, ans, next)
        st = Parked.park(Runtime.update(st, sid, %{"access_now" => true}), sid, stext)

        {res, st} =
          Commands.run(
            "set_access",
            Map.merge(c, %{"internal" => true, "args" => %{"node" => sid, "access" => next}}),
            st
          )

        st = Parked.release_ready(st, sid)

        # a grant that did not apply is an error and a failure line, never the success line
        if match?(%{"accepted" => true}, res) do
          Runtime.run(st, fn -> HostDeps.manager_line(sid, mtext) end)
        else
          detail = failure_detail(res)
          AccessAudit.failed(sid, ask["id"], detail)
          Logger.error("edge runtime: access grant for #{sid} (ask #{ask["id"]}) not applied: #{detail}")
          Runtime.run(st, fn -> AccessWake.not_applied(sid, ask["id"], detail) end)
        end

        st

      {:allow, _, _, _} ->
        Logger.warning("edge runtime: access allow for #{sid} without a proposed access")
        st

      {:deny, stext, mtext} ->
        if Roots.live?(st, sid), do: Answers.deliver(st, sid, fn -> m.send_message(sid, stext) end)
        Runtime.run(st, fn -> HostDeps.manager_line(sid, mtext) end)
        st
    end
  end

  # a plain "allow" adds what was asked to the access the session has NOW: the snapshot taken when the
  # card was made may be stale and would write back access that was narrowed or widened since (an edit
  # is Lili's own full access object and is kept as she wrote it)
  @doc false
  def fresh_next(st, sid, ask, ans, proposed) do
    add = get_in(ask, ["access", "add"])
    opt = ans["option"] || ans["choice"]
    cur = (row(st, sid) || %{})["access"]

    if opt == "allow" and is_map(add) and is_map(cur),
      do: HubTools.merge_access(cur, add),
      else: proposed
  end

  # ------------------------------------------------------------ spawn
end
