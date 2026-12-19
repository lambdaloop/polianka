defmodule Polianka.Edge.Runtime.Stale do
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
  alias Polianka.Harness.H
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Jcode.Builds
  require Logger
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Cause
  alias Polianka.Edge.Runtime.Defer
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Lease
  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Parked
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Sessions
  alias Polianka.Edge.Runtime.Strict
  @live ~w(starting live)
  @async %{"_defer" => true}
  # ---- B29/B31/R11: a topic whose manager (its pi root) is gone or parked errored gets relaunched
  @mgr_backoff_ms [5_000, 30_000, 120_000, 600_000]
  @root_budget 5
  @root_window_ms 60_000

  @doc false
  def wait_quiet(st, sid, every) do
    if Launch.run_quiet?(st, sid),
      do: :ok,
      else:
        (
          Process.sleep(every)
          wait_quiet(st, sid, every)
        )
  end

  # queue one live session of a closing topic: it stops when its run's turns are over
  @doc false
  def queue_close(st, sid, cause \\ nil) do
    s = row(st, sid)
    pending = s["access_pending_restart"] == true

    st =
      Runtime.update(st, sid, %{
        "access_pending_restart" => true,
        "restart_reason" => "manager_close",
        "close_cause" => cause || Cause.new("queued_close"),
        "access_now" => nil,
        "access_boundary" => nil
      })

    # a waiter of an earlier stale-build queue is reused (access_restart looks at the reason when it fires)
    if pending and MapSet.member?(Map.get(st, :stale_waiters, MapSet.new()), sid),
      do: st,
      else: Sessions.restart_when_idle(st, sid)
  end

  # The turn is over: stop the session (and, for a child, the other sessions of this topic on its run) so a resume
  # starts it fresh. The run's daemon is reaped when every live session on it belongs to this closing set, so its
  # background tasks, swarm helpers and leftover processes end and the resume lands on the current jcode build. A run
  # shared with another topic's session, or with the manager, is only left (no reap, nobody else is cut).
  @doc false
  def close_session(st, sid) do
    s = row(st, sid)
    {mine, dir, peers, mgr?} = close_session_plan(st, sid)

    # the stops, the reap and the session options touch processes and disk: off the topic edge
    # (Roots.io_then, one job per session), the rows are paused when it reports (Restarts.io_cont)
    Roots.io_then(
      st,
      s["topic"],
      {:close_session, sid},
      fn -> close_group_io(st, mine, dir, peers, mgr?) end,
      120_000,
      {:close_session, sid, mine}
    )
  end

  @doc false
  def close_session_plan(st, sid) do
    s = row(st, sid)
    mgr? = s["role"] in ["manager", "root"]
    dir = Launch.run_of(st, s)
    peers = for {p, ps} <- rows(st), ps["status"] in @live, Launch.run_of(st, ps) == dir, do: p

    mine =
      if mgr?,
        do: [sid],
        else:
          Enum.filter(peers, &(row(st, &1)["topic"] == s["topic"] and row(st, &1)["role"] not in ["manager", "root"]))

    {Enum.uniq([sid | mine]), dir, peers, mgr?}
  end

  # TUI closed: every live session of the topic stops now (a running turn is interrupted: the session's terminate
  # leaves its interrupted note), grouped by run. A run is reaped when no session of another topic lives on it; a
  # run shared with another topic is only left and reported back. Three steps so the stops and reaps can run off the
  # topic edge: the plan (state only), `close_now_io/2` (processes and disk, any process) and
  # `closed_now/2` (the rows, back on the edge: {st, shared_run_dirs}).
  @doc false
  def close_now_plan(st, ids) do
    ids
    |> Enum.group_by(fn sid -> Launch.run_of(st, row(st, sid)) end)
    |> Enum.sort()
    |> Enum.map(fn {dir, mine} ->
      peers = for {p, ps} <- rows(st), ps["status"] in @live, Launch.run_of(st, ps) == dir, do: p
      {dir, mine, peers}
    end)
  end

  @doc false
  def close_now_io(st, groups),
    do: Enum.each(groups, fn {dir, mine, peers} -> close_group_io(st, mine, dir, peers, false) end)

  @doc false
  def closed_now(st, groups) do
    Enum.reduce(groups, {st, []}, fn {dir, mine, peers}, {acc, shared} ->
      {close_group_state(acc, mine), if(Enum.all?(peers, &(&1 in mine)), do: shared, else: [dir | shared])}
    end)
  end

  # The blocking part of a close: what runs in the daemon is noted, the sessions stop, the daemon is reaped.
  # Reads `st` only (a snapshot is enough), changes no row: `close_group_state/2` does that on the topic edge.
  @doc false
  def close_group_io(st, mine, dir, peers, stale_only_mgr?) do
    s = row(st, hd(mine))
    opts = Launch.session_opts(st, s)
    m = Runtime.mod(st)
    Logger.info("edge runtime: closing #{length(mine)} session(s) of topic #{s["topic"]} (run #{dir})")
    Enum.each(mine, fn p -> Cause.log(s["topic"], p, Cause.of_row(row(st, p))) end)

    # what runs in the daemon is written down first: the resume note names each process the reap ends
    if Enum.all?(peers, &(&1 in mine)), do: H.note_lost(dir, "its manager closed")

    Enum.each(mine, &stop_closed(st, m, &1))
    # cluster jobs (bsub) are not bkilled here: they run on the cluster past the close. Their broker records stay open,
    # so they still count against the topic caps (JobsCap), and only an explicit kill (JobKill.session_closed/2) ends them.

    cond do
      stale_only_mgr? ->
        # a manager closed on purpose (queued): like a manager relaunch, the daemon goes only when it runs an old build
        replace_stale_daemon(st, s, opts)

      Enum.all?(peers, &(&1 in mine)) ->
        (st.o[:reap] || (&reap_closed/1)).(dir)

      true ->
        :ok
    end

    :ok
  end

  # a closed topic's run is reaped with the reason :topic_closed
  @doc false
  def reap_closed(dir), do: H.reap(dir, :topic_closed)

  # the rows of the closed sessions (a row that is no longer live was changed meanwhile and is left alone)
  @doc false
  def close_group_state(st, mine),
    do: Enum.reduce(Enum.filter(mine, &(row(st, &1)["status"] in @live)), st, &pause_closed/2)

  @doc false
  def close_group(st, mine, dir, peers, stale_only_mgr?) do
    close_group_io(st, mine, dir, peers, stale_only_mgr?)
    close_group_state(st, mine)
  end

  defp stop_closed(st, m, p) do
    if function_exported?(m, :note_relaunch, 2), do: m.note_relaunch(p, "its manager closed")
    Runtime.stop_fun(st.o).(p)
  end

  # what was parked for it stays in its queue until it is resumed
  defp pause_closed(p, acc) do
    ps = row(acc, p)

    acc =
      Runtime.update(acc, p, %{
        "status" => "paused",
        "status_reason" => "manager_close",
        "close_cause" => nil,
        "access_pending_restart" => false,
        "restart_reason" => nil,
        "access_now" => nil,
        "access_boundary" => nil
      })

    Runtime.publish(acc, ps, "session.paused", %{
      "reason" => "manager_close",
      "actor" => "system",
      "via" => "close_topic",
      "cause" => Cause.of_row(ps)
    })

    acc
  end

  # The manager reopened: children paused by its close come back one after another (a gap apart, and the launch
  # gate caps the daemon boots), and children whose close was still waiting on a turn stay running.
  @doc false
  def resume_closed(st, topic) do
    gap = st.o[:close_resume_gap_ms] || 300

    st =
      Enum.reduce(
        for(
          s <- Map.values(rows(st)),
          s["topic"] == topic,
          s["status"] in @live,
          s["restart_reason"] == "manager_close",
          do: s["id"]
        ),
        st,
        fn sid, acc ->
          Runtime.update(acc, sid, %{"access_pending_restart" => false, "restart_reason" => nil})
        end
      )

    ids =
      for s <- Map.values(rows(st)),
          s["topic"] == topic,
          s["status"] == "paused",
          s["status_reason"] == "manager_close",
          do: s["id"]

    ids
    |> Enum.sort()
    |> Enum.with_index()
    |> Enum.each(fn {sid, i} ->
      if i == 0 and gap == 0,
        do: send(self(), {:resume_closed, sid}),
        else: Process.send_after(self(), {:resume_closed, sid}, i * gap)
    end)

    st
  end

  @doc false
  def relaunch_ready?(st, sid, r) when r in ["topic_restart", "manager_close"], do: turns_idle?(st, sid)
  def relaunch_ready?(st, sid, _), do: Launch.run_quiet?(st, sid)

  # no session on the run is mid-turn, asking or connecting. Background tasks, swarm helpers and leftover child
  # processes do not count: the relaunch stops the daemon they run in (a topic restart never waits on them).
  @doc false
  def turns_idle?(st, sid) do
    case row(st, sid) do
      %{} = s ->
        dir = Launch.run_of(st, s)
        peers = for {p, ps} <- rows(st), ps["status"] in @live, Launch.run_of(st, ps) == dir, do: p
        not Enum.any?(peers, &Sessions.busy?(st, &1))

      _ ->
        true
    end
  end

  @doc false
  def wait_turns(st, sid, every) do
    if turns_idle?(st, sid),
      do: :ok,
      else:
        (
          Process.sleep(every)
          wait_turns(st, sid, every)
        )
  end

  # The topic's manager restarted or was reopened: every child of the topic still on an old jcode build is queued
  # like relaunch_stale, with no force. It moves once its own turn, ask and connecting state have ended (a turn is
  # never cut), and the relaunch notes the loss for the model and keeps its queued messages (stale_start/5).
  # Before the first build probe the topic is remembered and queued when the probe arrives.
  @doc false
  def queue_topic_stale(st, topic) when is_binary(topic) do
    case st.builds do
      %{rows: rows} ->
        Enum.reduce(rows, st, &queue_stale_row(&1, &2, topic))

      _ ->
        st |> Map.update(:topic_stale, MapSet.new([topic]), &MapSet.put(&1, topic)) |> builds_watch()
    end
  end

  def queue_topic_stale(st, _), do: st

  defp queue_stale_row(row, acc, topic) do
    sid = row["session"]
    s = row(acc, sid)

    cond do
      row["state"] != "stale" ->
        acc

      s == nil or s["topic"] != topic or s["status"] not in @live ->
        acc

      s["role"] in ["manager", "root"] ->
        acc

      s["access_pending_restart"] == true ->
        acc

      true ->
        Logger.info("edge runtime: #{sid} queued for the current jcode build (its topic's manager restarted)")

        acc =
          Runtime.update(acc, sid, %{
            "access_pending_restart" => true,
            "restart_reason" => "topic_restart",
            "access_now" => nil,
            "access_boundary" => nil
          })

        Sessions.restart_when_idle(acc, sid)
    end
  end

  # the probe of every live session's build, in a task (one at a time, every 30 s): the snapshot keeps the
  # launched build of each session's run, its busy state and what blocks a relaunch (see Builds). The probe is
  # read-only (it starts and stops nothing), so the lease does not gate it; the restarts it feeds are gated.
  @doc false
  def builds_watch(st) do
    now = System.monotonic_time(:millisecond)

    if st.builds_probing == nil or now - st.builds_probing > 30_000 do
      me = self()
      bin = H.binary(st.o[:jcode_bin])
      cur = H.binary_id(bin)

      Runtime.run(st, fn ->
        probes =
          for {sid, s} <- rows(st), s["status"] in @live do
            dir = Launch.run_of(st, s)
            launched = H.launched_binary_id(dir)
            stale = Builds.classify(launched, cur) == :stale

            kids = if(stale, do: Builds.blocking_procs(dir), else: [])
            why = Sessions.busy_why(st, sid)

            %{
              id: sid,
              role: s["role"],
              run: dir,
              launched: launched,
              busy: why != nil,
              busy_why: why,
              kids: length(kids),
              kid_cmd: kids |> List.first() |> then(&(&1 && elem(&1, 1))),
              swarm: stale and Launch.swarm?(st, sid)
            }
          end

        send(me, {:builds_looks, Builds.snapshot(probes, bin, cur)})
      end)

      Map.put(st, :builds_probing, now)
    else
      st
    end
  end

  # Restart a session queued for a stale build once its run is quiet (run_quiet?/2). The reap kills everything
  # the run's daemon hosts, so every live session of the run is stopped first, the daemon is replaced once, and
  # each session starts again on the current build. A run that moved to the current build since the probe (up
  # to 30 s old) is not touched: only this session's flags are released.
  @doc false
  # an unattached topic stops and starts nothing: the queued relaunch is released, the next probe queues it again
  def stale_restart(st, sid, s) do
    cond do
      # strict_no_autostart: a stale build is a suggestion, never a relaunch nobody asked for
      Strict.on?(s["topic"]) ->
        st
        |> Strict.suggest(s, "stale_build", "runs on an older jcode build; restart it to update")
        |> stale_release(sid, s)

      Lease.attached?(st, s["topic"]) ->
        stale_restart_attached(st, sid, s)

      true ->
        stale_release(st, sid, s)
    end
  end

  # the options (disk), the binary check, the stops and the reap are blocking: they run off the topic edge
  # (Roots.io_then, one job per run dir so peers of one run share it) and the rows are changed when it reports
  # (Restarts.io_cont {:stale_restart, sid, dir})
  defp stale_restart_attached(st, sid, s) do
    dir = Launch.run_of(st, s)

    Roots.io_then(
      st,
      s["topic"],
      {:stale_restart, dir},
      fn -> stale_relaunch_io(st, sid, s) end,
      120_000,
      {:stale_restart, sid, dir}
    )
  end

  # off the topic edge: `{:fresh, peers}` when the run already moved to the current build, else the run's sessions
  # stopped and its daemon reaped: `{:stale, dir, from, to, [{peer, session options}]}`
  @doc false
  def stale_relaunch_io(st, sid, s) do
    opts = Launch.session_opts(st, s)
    dir = opts[:run]
    bin = H.binary(opts[:jcode_bin])
    peers = for {p, ps} <- rows(st), ps["status"] in @live, Launch.run_of(st, ps) == dir, do: p

    if (st.o[:stale_bin?] || (&H.stale_binary?/2)).(dir, bin) do
      from = Builds.old_label(H.launched_binary_id(dir), bin)
      to = Builds.label(bin)
      Logger.info("edge runtime: #{length(peers)} session(s) relaunching onto jcode #{to} (was #{from}, run #{dir})")
      m = Runtime.mod(st)

      Enum.each(peers, fn p ->
        if function_exported?(m, :note_relaunch, 2), do: m.note_relaunch(p, "jcode was updated")
        Runtime.stop_fun(st.o).(p)
      end)

      H.note_lost(dir, "jcode was updated")
      (st.o[:reap] || (&H.reap/1)).(dir)
      {:stale, dir, from, to, Enum.map(peers, &{&1, Launch.session_opts(st, row(st, &1))})}
    else
      {:fresh, sid, peers}
    end
  end

  # back on the topic edge: the old run is gone, every session of it starts again (or, for a run already on the
  # current build, only the flags queued for the relaunch are released)
  @doc false
  def stale_relaunched(st, sid, _dir, {:error, e}) do
    Logger.warning("edge runtime: #{sid} stale relaunch failed: #{inspect(e, limit: 5)}; retrying")
    Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
    st
  end

  def stale_relaunched(st, _sid, _dir, {:stale, dir, from, to, started}) do
    Enum.reduce(started, st, fn {p, opts}, acc -> stale_start(acc, p, dir, from, to, opts) end)
  end

  def stale_relaunched(st, _sid, _dir, {:fresh, sid, peers}) do
    st = if is_map(row(st, sid)), do: stale_release(st, sid, row(st, sid)), else: st

    Enum.reduce(peers -- [sid], st, fn p, acc ->
      case row(acc, p) do
        %{"access_pending_restart" => true, "restart_reason" => r} = ps when r in ["stale_build", "topic_restart"] ->
          stale_release(acc, p, ps)

        _ ->
          acc
      end
    end)
  end

  @doc false
  def stale_start(st, p, dir, from, to), do: stale_start(st, p, dir, from, to, Launch.session_opts(st, row(st, p)))

  @doc false
  def stale_start(st, p, dir, from, to, opts) do
    st =
      Runtime.update(st, p, %{
        "access_pending_restart" => false,
        "restart_reason" => nil,
        "access_now" => nil,
        "access_boundary" => nil
      })

    s = row(st, p)
    start = Runtime.start_fun(st.o)
    mgr? = s["role"] in ["manager", "root"]

    Runtime.run(st, fn ->
      start.(Launch.with_prompt(opts, st, s))
      Parked.release(p)
      if mgr?, do: hold_actions(s["topic"], false)
    end)

    Runtime.publish(
      st,
      s,
      "build.changed",
      reject_nil(%{"node" => p, "from" => from, "to" => to, "run" => dir, "reason" => "stale_build"})
    )

    st
  end

  @doc false
  def stale_release(st, sid, s) do
    st =
      Runtime.update(st, sid, %{
        "access_pending_restart" => false,
        "restart_reason" => nil,
        "access_now" => nil,
        "access_boundary" => nil
      })

    if s["role"] in ["manager", "root"], do: hold_actions(s["topic"], false)
    Parked.release_ready(st, sid)
  end

  @doc false
  def auto_relaunch(st, s, now, why) do
    topic = s["topic"]
    rel = Map.get(st, :mgr_relaunch, %{})
    a = rel[topic] || %{"n" => 0, "at" => nil}
    backoff = st.o[:mgr_backoff_ms] || @mgr_backoff_ms

    cond do
      not Lease.attached?(st, topic) ->
        st

      a["gave_up"] ->
        st

      a["n"] >= length(backoff) + 1 ->
        Logger.error("edge runtime: manager #{s["id"]} of #{topic} still #{why} after #{a["n"]} relaunches; gave up")

        Runtime.publish(st, s, "session.status", %{
          "status" => "errored",
          "status_detail" => "root relaunch gave up (#{why}); use Relaunch"
        })

        Map.put(st, :mgr_relaunch, Map.put(rel, topic, Map.put(a, "gave_up", true)))

      a["at"] && now < a["at"] + Enum.at(backoff, a["n"] - 1) ->
        st

      true ->
        Logger.warning("edge runtime: manager #{s["id"]} of #{topic} is #{why}; relaunch #{a["n"] + 1}")

        Cause.log(
          topic,
          s["id"],
          Cause.new("watchdog_relaunch", %{"detail" => why, "n" => a["n"] + 1, "lease" => true})
        )

        st = Map.put(st, :mgr_relaunch, Map.put(rel, topic, %{"n" => a["n"] + 1, "at" => now}))
        elem(relaunch_manager(st, s, "auto", why), 1)
    end
  end

  # stop + start the manager from its saved state (the daemon resumes its jcode session); a live,
  # working manager is restarted at its turn boundary (the after_restart path)
  @doc false
  def relaunch_manager(st, s, by, why \\ nil, c \\ @async) do
    if Lease.attached?(st, s["topic"]) do
      # the busy probes, the daemon stop and reap, and the launch options touch sessions, processes and disk: a job (Defer)
      Defer.run(c, st, fn -> {:done, relaunch_probe(st, s)} end, {__MODULE__, :relaunched, [s, by, why]}, 120_000)
    else
      {%{"accepted" => false, "error" => Lease.not_running()}, st}
    end
  end

  # off the runtime: is the manager working (then it restarts at its turn end), else stop it and replace a stale daemon
  defp relaunch_probe(st, s) do
    sid = s["id"]
    # B63: background tasks die with the daemon: a manager running some counts as working
    working =
      s["status"] in @live and
        (Sessions.busy?(st, sid) or match?(%{background: [_ | _]}, Answers.safe_info(Runtime.mod(st), sid)))

    if working do
      :working
    else
      if s["status"] in @live, do: Runtime.stop_fun(st.o).(sid)
      replace_stale_daemon(st, s, Launch.session_opts(st, s))
      :stopped
    end
  end

  # the probe of relaunch_manager/5 answered: restart at the turn end, or resume now; the reply names which
  @doc false
  def relaunched(st, {:done, how}, s, by, why) do
    sid = s["id"]
    s = row(st, sid) || s

    {applies, st} =
      if how == :working do
        # B68: a deploy approved while the relaunch is pending waits for it instead of dying with it
        hold_actions(s["topic"], true)
        {"after_turn", Sessions.restart_when_idle(Runtime.update(st, sid, %{"access_pending_restart" => true}), sid)}
      else
        {_, st} = Sessions.do_resume(sid, Map.put(s, "status", "stopped"), st)
        {"now", st}
      end

    st =
      if st.roots[s["topic"]] in [nil, :errored],
        do: Roots.ensure_root(%{st | roots: Map.delete(st.roots, s["topic"])}, row(st, sid)),
        else: st

    st = queue_topic_stale(st, s["topic"])

    Runtime.publish(
      st,
      row(st, sid) || s,
      "topic.relaunched",
      reject_nil(%{"topic" => s["topic"], "node" => sid, "by" => by, "why" => why, "applies" => applies})
    )

    {ok(%{"topic" => s["topic"], "session" => sid, "applies" => applies}), st}
  end

  def relaunched(st, failed, s, _by, _why) do
    Logger.warning("edge runtime: relaunch of #{s["id"]} failed: #{inspect(failed, limit: 5)}")
    {Defer.failure(failed), st}
  end

  # A manager relaunch resumes on its daemon (shared run): after a deploy repointed the jcode
  # binary that daemon still runs the old one, and every TUI attached to it with it. Replace a
  # daemon launched from another binary, or one whose home config.toml changed since it started
  # (jcode reads its config once: a provider profile Lili added shows only on a new daemon; the
  # jcode session resumes from its saved state), unless another live session on the run is busy
  # (its idle swap picks it up later). Injectable: :stale_bin? (run, bin), :stale_config? (run, home)
  # and :reap (run).
  @doc false
  def replace_stale_daemon(st, s, opts) do
    run = opts[:run]
    bin = H.binary(opts[:jcode_bin])
    stale? = st.o[:stale_bin?] || (&H.stale_binary?/2)
    # the providers of ~/.jcode/config.toml first, so the check sees what this launch will use
    if is_binary(opts[:home]), do: Models.prepare_home(opts[:home], s)
    old_bin = is_binary(run) and stale?.(run, bin) == true

    old_config =
      not old_bin and is_binary(run) and (st.o[:stale_config?] || (&H.stale_config?/2)).(run, opts[:home]) == true

    others_busy =
      Enum.any?(Map.values(rows(st)), fn o ->
        o["id"] != s["id"] and o["role"] in ["manager", "root"] and o["status"] in @live and
          is_binary(run) and Path.expand(o["run"] || Launch.default_run(st)) == Path.expand(run) and
          Sessions.busy?(st, o["id"])
      end)

    cond do
      not (old_bin or old_config) ->
        :fresh

      others_busy ->
        Logger.info("edge runtime: #{s["id"]} daemon at #{run} is stale but shared with a busy session; kept")
        :kept

      true ->
        why = if old_bin, do: "runs an old jcode binary", else: "started before its jcode config changed"
        Logger.info("edge runtime: #{s["id"]} daemon at #{run} #{why}; replacing it (#{bin})")
        H.note_lost(run, if(old_bin, do: "jcode was updated", else: "its jcode config changed"))
        (st.o[:reap] || (&H.reap/1)).(run)
        :replaced
    end
  rescue
    e ->
      Logger.warning("edge runtime: #{s["id"]} stale daemon check failed: #{inspect(e)}")
      :error
  end

  @doc false
  def hold_actions(topic, on?) do
    if is_binary(topic) and Hosts.actions(topic),
      do: Polianka.Actions.Server.hold(Hosts.actions_name(topic), on?)
  rescue
    _ -> :ok
  end

  # a dead root restarts after 2^(n-1) * :root_backoff_ms (default 500 ms, cap 30 s); the 5th death in
  # 60 s marks it errored and reports it (session.status errored on the manager) instead
  @doc false
  def root_died(st, topic, reason) do
    t = System.monotonic_time(:millisecond)
    fails = [t | Enum.filter(Map.get(st.root_fails, topic, []), &(t - &1 < @root_window_ms))]
    st = %{st | root_fails: Map.put(st.root_fails, topic, fails)}
    n = length(fails)

    if n >= (st.o[:root_budget] || @root_budget) do
      Logger.error("edge runtime: root #{topic} died #{n} times in 60 s (#{inspect(reason, limit: 5)}); errored")

      for s <- Map.values(rows(st)),
          s["topic"] == topic,
          s["role"] in ["manager", "root"],
          do:
            Runtime.publish(st, s, "session.status", %{
              "status" => "errored",
              "status_detail" => "topic root failed: #{inspect(reason, limit: 5)}"
            })

      %{st | roots: Map.put(st.roots, topic, :errored)}
    else
      ms = min(30_000, (st.o[:root_backoff_ms] || 500) * Integer.pow(2, n - 1))
      Logger.warning("edge runtime: root #{topic} exited (#{inspect(reason, limit: 5)}); restart in #{ms} ms")
      Process.send_after(self(), {:restart_root, topic}, ms)
      st
    end
  end

  # ------------------------------------------------------------ topic root (Polianka.Root.Server)
end
