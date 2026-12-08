defmodule Polianka.Actions.Runs do
  @moduledoc false
  # Run lifecycle of the actions runtime: queue, start, finish, abort and the restart handoff.
  import Polianka.Actions.Ctx
  alias Polianka.Actions.{Decl, HubRelease, Liveness, Mirror, Runner}

  # QueuedRec.behind of a run held for the root's restart (TS HOLD_ID)
  @hold_id "root-restart"
  @hold %{"id" => @hold_id, "summary" => "the root restart", "session_name" => "polianka"}

  def hold, do: @hold
  def hold_id, do: @hold_id

  def enqueue(st, sid, w, decl, values, summary, how, ask, behind, hash) do
    q = %{
      "id" => new_id("actq"),
      "name" => decl.name,
      "args" => values,
      "summary" => summary,
      "session" => sid,
      "session_name" => w.name,
      "mode" => w.mode,
      "how" => how,
      "ask" => ask,
      "decl_hash" => hash || Decl.decl_hash(decl),
      "queued_at" => iso(st),
      "behind" => behind["id"],
      "requesters" => [%{"sid" => sid, "name" => w.name, "ask" => ask}]
    }

    st = %{st | queued: st.queued ++ [q]} |> save()
    held? = behind["id"] == @hold_id

    note(
      st,
      sid,
      "[polianka action] #{if ask, do: "Lili approved", else: "Accepted"} #{summary}, but #{if held?, do: "the root is restarting right now. It is queued and starts right after the restart", else: "#{behind["summary"]} is still running (for #{behind["session_name"]}). It is queued and starts when that ends"}; the approval stays valid. You'll get a message at its start and its end.",
      false
    )

    unless held?,
      do: manager_line(st, sid, "[polianka action] #{summary} for #{w.name} is queued behind #{behind["summary"]}.")

    {q, st}
  end

  def not_run(st, reqs, summary, cause, session) do
    text = "[polianka action] Approved, but #{summary} was NOT run: #{cause}. Request it again if it is still needed."
    names = Enum.map_join(reqs, ", ", & &1["name"])

    post =
      call(st, :post, [
        %{
          "takeaway" => trunc("#{summary} ✗ approved but not run: #{cause}", 200),
          "level" => "milestone",
          "text" => "requested by #{names}"
        },
        session
      ])

    for r <- reqs, do: note(st, r["sid"], if(post, do: "#{text} (post #{post})", else: text))
    manager_line(st, session, "[polianka action] #{summary} for #{names} was approved but not run: #{cause}.")
    st
  end

  def drain(st, name) do
    case next_queued(st, name) do
      nil -> st
      q -> run_queued(%{st | queued: List.delete(st.queued, q)} |> save(), q)
    end
  end

  defp next_queued(st, name) do
    if live_run(st, name),
      do: nil,
      else: Enum.find(st.queued, &(&1["name"] == name and not (st.held and &1["behind"] == @hold_id)))
  end

  defp run_queued(st, q) do
    fail = fn cause -> not_run(st, q["requesters"], q["summary"], cause, q["session"]) end
    decl = read(st).actions[q["name"]]
    w = who(st, q["session"])

    cond do
      decl == nil ->
        fail.("the declaration is gone or invalid in .pi/hub.json")

      Decl.decl_hash(decl) != q["decl_hash"] ->
        fail.("its declaration changed after it was approved")

      w == nil and q["session"] != st.root_sid ->
        fail.("its requester is gone")

      not Decl.mode_allowed?(decl, (w || %{mode: q["mode"]}).mode) ->
        fail.("it is not available to #{(w && w.mode) || "this session"} any more")

      true ->
        start_queued(st, q, decl, fail)
    end
  end

  defp start_queued(st, q, decl, fail) do
    case Decl.validate_args(decl, q["args"]) do
      {:error, es} ->
        fail.(Enum.join(es, "; "))

      {:ok, values} ->
        tag = Map.take(q, ["request"])
        {run, st} = start(st, q["session"], decl, values, "#{q["how"]}, queued", q["ask"], q["requesters"], tag)
        rs = run["requesters"]
        who_all = Enum.map_join(rs, ", ", & &1["name"])

        for r <- rs,
            do:
              note(
                st,
                r["sid"],
                "[polianka action] #{run["summary"]} started (#{run["id"]}#{if length(rs) > 1, do: "; requested by #{who_all}"}). You'll get one message when it ends.",
                false
              )

        st
    end
  end

  # `tag`: extra keys of the run (`"request"`: the id of the request record it runs, `Polianka.Actions.Adhoc`)
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def start(st, sid, decl, values, how, ask, reqs, tag \\ %{}) do
    w = who(st, sid) || %{name: sid, mode: nil}
    id = new_id("act")
    log = Path.join([st.dev_dir, "actions", "#{id}.log"])
    run = st |> new_run({id, log}, {sid, w, decl, values}, {ask, how, reqs}) |> Map.merge(tag)
    intent = record_intent(st, run, decl, values)

    run = Map.put(run, "intent", intent)
    st = %{st | runs: st.runs ++ [run], live: Map.put(st.live, decl.name, id)} |> trim_runs() |> save_sync()
    Mirror.started(st, run)

    pid = spawn_job(st, run, decl, values)
    mref = Process.monitor(pid)

    {run, %{st | tasks: Map.put(st.tasks, mref, {id, pid, decl})}}
  end

  defp new_run(st, {id, log}, {sid, w, decl, values}, {ask, how, reqs}) do
    %{
      "id" => id,
      "name" => decl.name,
      "args" => values,
      "summary" => Decl.summary_of(decl, values),
      "session" => sid,
      "session_name" => w.name,
      "mode" => w.mode,
      "ask" => ask,
      "how" => how,
      "state" => "running",
      "started_at" => iso(st),
      "ended_at" => nil,
      "outcome" => nil,
      "line" => nil,
      "log" => log,
      "intent" => nil,
      "post" => nil,
      # the VM that owns the child (its runner is linked here): a restart that finds it gone fails the run
      "host" => Liveness.ident(),
      "requesters" => reqs || [%{"sid" => sid, "name" => w.name, "ask" => ask}]
    }
  end

  # intent first, then the persisted "running" record: a restart from here on reports instead of re-running
  defp record_intent(st, run, decl, values) do
    id = run["id"]
    sid = run["session"]
    cmd = Enum.join(Decl.build_argv(decl.run, values), " ")
    intent = "int_" <> id

    details = %{
      "summary" => "action #{run["summary"]}",
      "cmd" => cmd,
      "expected_effect" => decl.description || "action #{decl.name}",
      "outputs" => [run["log"]],
      "action" => decl.name,
      "args" => values,
      "ask" => run["ask"],
      "cmd_hash" => cmd_hash(cmd)
    }

    emit(
      st,
      "intent.recorded",
      sid,
      %{"id" => intent, "node" => sid, "ts" => iso(st), "action" => "custom", "auto" => false, "details" => details},
      "action #{run["summary"]}"
    )

    intent
  end

  defp spawn_job(st, run, decl, values) do
    log = run["log"]

    header =
      "# #{run["summary"]} · requested by #{run["session_name"]} (#{run["mode"]}) · approved: #{run["how"]} · #{run["started_at"]}"

    me = self()
    d = st.deps
    cwd = Path.expand(decl.cwd, st.repo)

    spawn_link(Polianka.Actions.Job, :run, [
      me,
      run["id"],
      decl,
      values,
      %{
        log: log,
        header: header,
        cwd: cwd,
        env: d.env.() ++ [{"POLIANKA_ACTION_RESULT", result_path(log)}],
        exec: d.exec,
        sleep: d.sleep,
        now: d.now_ms,
        hub_req: Map.get(d, :hub_req),
        # a forwarded hub release filed while the link is down wakes the requester if core refuses it
        manager: run["session"],
        topic: st.topic
      }
    ])
  end

  def abort_run(st, r, line) do
    r = Map.merge(r, %{"state" => "aborted", "ended_at" => iso(st), "outcome" => "aborted", "line" => line})
    append_log(r["log"], "# #{line}")
    if r["intent"], do: emit(st, "intent.completed", r["session"], intent_end(r["intent"], "failed"), line)
    att = if File.exists?(r["log"] || ""), do: [%{"path" => r["log"], "caption" => "log #{r["id"]}"}], else: []
    call(st, :post, [%{"takeaway" => trunc(line, 200), "level" => "milestone", "attachments" => att}, r["session"]])

    for q <- requesters(r),
        do:
          note(
            st,
            q["sid"],
            "[polianka action] #{line}. Check the state by hand (log: #{rel(st, r["log"])}) before re-running."
          )

    Mirror.ended(st, r)
    put_run(st, r)
  end

  @doc """
  The final verdict of a run whose child is gone (its host restarted, or core lost it): state `done`, outcome
  `failed`, `reason` `"child gone (...)"`, reported once, and the next queued run of the same name starts. A run
  that already has a verdict is left alone (one verdict per run, whoever calls this twice).
  """
  def fail_gone(st, r, cause, drain? \\ true) do
    case r && run_by_id(st, r["id"]) do
      %{"state" => "running"} = r ->
        reason = "child gone (#{cause})"
        line = "#{r["summary"]} ✗ failed: #{reason}"
        append_log(r["log"], "# #{line}")
        if r["intent"], do: emit(st, "intent.completed", r["session"], intent_end(r["intent"], "failed"), line)
        att = if File.exists?(r["log"] || ""), do: [%{"path" => r["log"], "caption" => "log #{r["id"]}"}], else: []

        post =
          call(st, :post, [
            %{"takeaway" => trunc(line, 200), "level" => "milestone", "attachments" => att},
            r["session"]
          ])

        r =
          Map.merge(r, %{
            "state" => "done",
            "ended_at" => iso(st),
            "outcome" => "failed",
            "reason" => reason,
            "line" => line,
            "post" => post
          })

        note_gone(st, r, line, post)
        live = if st.live[r["name"]] == r["id"], do: Map.delete(st.live, r["name"]), else: st.live
        st = %{put_run(st, r) | live: live} |> save()
        Mirror.ended(st, r)
        if drain?, do: drain(st, r["name"]), else: st

      _ ->
        st
    end
  end

  defp note_gone(st, r, line, post) do
    msg =
      "[polianka action] #{line}#{if post, do: " (post #{post})"}. It did not finish; read the log (#{rel(st, r["log"])}) before re-running it."

    for q <- requesters(r), do: note(st, q["sid"], msg)
  end

  @orphan_window_ms 7 * 86_400_000

  @doc """
  Run logs with no run record and no closing verdict line (`# ...`), written within the last week: a run whose
  record was lost with its host (the log was opened before the record reached the state store). Each gets one
  closing line, `# <id> ✗ failed: child gone (no run record survived the restart)`, so its log says how it ended.
  Returns the ids closed.
  """
  def close_orphan_logs(st) do
    known = MapSet.new(st.runs, & &1["id"])
    now = System.os_time(:millisecond)

    for log <- Path.wildcard(Path.join([st.dev_dir, "actions", "*.log"])),
        id = Path.basename(log, ".log"),
        not MapSet.member?(known, id),
        recent?(log, now),
        not closed?(log) do
      append_log(log, "# #{id} ✗ failed: child gone (no run record survived the restart)")
      id
    end
  end

  defp recent?(log, now) do
    case File.stat(log, time: :posix) do
      {:ok, %{mtime: m}} -> now - m * 1000 < @orphan_window_ms
      _ -> false
    end
  end

  # a finished run's log ends with its verdict line ("# <line>")
  defp closed?(log) do
    case File.read(log) do
      {:ok, bin} -> bin |> String.trim_trailing() |> String.split("\n") |> List.last() |> String.starts_with?("# ")
      _ -> true
    end
  end

  @doc "Why a run found open at a restart has no child any more (its runner was linked to the old server or VM)."
  def gone_why(%{"host" => %{} = host}) do
    me = Liveness.ident()

    cond do
      host["boot_id"] && host["boot_id"] != me["boot_id"] -> "the machine rebooted under it"
      host["os_pid"] != me["os_pid"] -> "its node (os pid #{host["os_pid"]}) stopped; the runner went with it"
      true -> "the actions server restarted; its linked runner stopped with it"
    end
  end

  def gone_why(_), do: "the node restarted mid-run; its runner went with it"

  def release_held(%{held: true} = st), do: st

  def release_held(st) do
    st.queued
    |> Enum.filter(&(&1["behind"] == @hold_id))
    |> Enum.map(& &1["name"])
    |> Enum.uniq()
    |> Enum.reduce(st, &drain(&2, &1))
  end

  def finish(st, id, decl, res) do
    run = run_by_id(st, id)
    line = Runner.outcome_line(run["summary"], res, decl.health != nil)
    append_log(run["log"], "# #{line}")
    restart_note(run, decl, res)
    emit(st, "intent.completed", run["session"], intent_end(run["intent"], if(res.ok, do: "ok", else: "failed")), line)

    post =
      call(st, :post, [
        %{
          "takeaway" => trunc(line, 200),
          "level" => "milestone",
          "text" => "#{steps_text(res)}\n\nrequested by #{run["session_name"]}",
          "attachments" => [%{"path" => run["log"], "caption" => "log #{id}"}]
        },
        run["session"]
      ])

    run =
      Map.merge(run, %{
        "state" => "done",
        "ended_at" => iso(st),
        "outcome" => res.outcome,
        "line" => line,
        "post" => post
      })

    st = %{put_run(st, run) | live: Map.delete(st.live, decl.name)} |> save()
    Mirror.ended(st, run)
    report(st, run, line, post, res)

    st = drain(st, decl.name)
    # last, so the messages that report this deploy are already queued ahead of the relaunch
    if res.ok and decl.restart_root, do: call(st, :restart_root, [run["session"], "action #{decl.name}"])
    st
  end

  # B63: one restart per deploy: the manager relaunches once (last); session daemons
  # hot-swap to a changed binary on their own when idle (no bg task), never a second restart
  defp restart_note(run, decl, res) do
    cond do
      res.ok and decl.restart_root and decl.restart_hosts != "none" ->
        append_log(run["log"], "# session hosts restart once, with the root relaunch (each daemon swaps when idle)")

      res.ok and decl.restart_hosts != "none" ->
        append_log(
          run["log"],
          "# restart_hosts=#{decl.restart_hosts}: session daemons swap to the new binary when idle"
        )

      true ->
        :ok
    end
  end

  defp steps_text(res) do
    Enum.map_join(res.steps, " · ", fn s ->
      "#{if s.ok, do: "✓", else: "✗"} #{s.step} (#{:erlang.float_to_binary(s.ms / 1000, decimals: 1)}s#{if s[:note], do: ", #{s.note}"})"
    end)
  end

  defp log_tail(run, res) do
    with false <- res.ok, {:ok, t} <- File.read(run["log"]) do
      "\n\nLast log lines:\n" <> (t |> String.trim() |> String.split("\n") |> Enum.take(-12) |> Enum.join("\n"))
    else
      _ -> ""
    end
  end

  # tells every requester (and the manager) how the run ended
  defp report(st, run, line, post, res) do
    text =
      "[polianka action] #{line}#{if post, do: " (post #{post})"}. Log: #{rel(st, run["log"])}.#{if !res.ok, do: " Don't re-run it blindly: read the log and decide, or tell Lili."}#{log_tail(run, res)}"

    reqs = requesters(run)
    for r <- reqs, do: note(st, r["sid"], text)

    unless Enum.any?(reqs, &(&1["sid"] == st.root_sid)),
      do:
        manager_line(
          st,
          run["session"],
          "[polianka action] #{line} (requested by #{Enum.map_join(reqs, ", ", & &1["name"])}#{if post, do: "; post #{post}"})."
        )
  end

  # ------------------------------------------------------------------ handle_info bodies

  def run_done(st, id, res) do
    {mref, {_, _, decl}} = Enum.find(st.tasks, fn {_, {i, _, _}} -> i == id end)
    Process.demonitor(mref, [:flush])
    finish(%{st | tasks: Map.delete(st.tasks, mref)}, id, decl, res)
  end

  def down(st, mref, reason) do
    case st.tasks[mref] do
      {id, _, decl} ->
        r = run_by_id(st, id)
        append_log(r["log"], "runner process died: #{inspect(reason)}")
        st = %{st | tasks: Map.delete(st.tasks, mref)}
        st = abort_run(st, r, "#{r["summary"]} ✗ aborted (the runner died mid-run; state unknown)")
        drain(%{st | live: Map.delete(st.live, decl.name)} |> save(), decl.name)

      _ ->
        st
    end
  end

  def poll_result(st, id, deadline) do
    r = run_by_id(st, id)

    if r == nil or r["state"] != "running" do
      st
    else
      case read_result(r) do
        {:done, res} ->
          decl =
            read(st).actions[r["name"]] || %{name: r["name"], health: nil, restart_root: false, restart_hosts: "none"}

          append_out(r)
          # the run was started before the root restarted: its restart already happened, do not ask for another
          finish(st, id, %{decl | restart_root: false}, res)

        _ ->
          poll_again(st, r, id, deadline)
      end
    end
  end

  defp poll_again(st, r, id, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      Process.send_after(self(), {:poll_result, id, deadline}, st.handoff_poll_ms)
      st
    else
      st = abort_run(st, r, "#{r["summary"]} ✗ aborted (the restart it started never reported back; state unknown)")
      drain(%{st | live: Map.delete(st.live, r["name"])} |> save(), r["name"])
    end
  end

  # A forwarded hub release run (this node is a topic sandbox and restarted under it): its verdict is on core. It is
  # asked for until the deadline, then the run is reported as aborted (state unknown).
  def poll_forwarded(st, id, deadline) do
    r = run_by_id(st, id)

    if r == nil or r["state"] != "running" do
      st
    else
      case HubRelease.status(HubRelease.request_id(id), st.deps[:hub_req]) do
        {:done, d} ->
          append_out(r)
          forwarded_done(st, r, d)

        # a start sent just before this node stopped may still be on its way to core: ask again for a moment
        {:gone, cause} ->
          if age_ms(st, r) < Map.get(st, :gone_grace_ms, 30_000),
            do: repoll_forwarded(st, id, deadline),
            else: fail_gone(st, r, cause)

        :pending ->
          if System.monotonic_time(:millisecond) < deadline do
            repoll_forwarded(st, id, deadline)
          else
            st =
              abort_run(
                st,
                r,
                "#{r["summary"]} ✗ aborted (core did not report back before the deadline; state unknown)"
              )

            drain(%{st | live: Map.delete(st.live, r["name"])} |> save(), r["name"])
          end
      end
    end
  end

  defp forwarded_done(st, r, %{"gone" => true} = d),
    do: fail_gone(st, r, d["why"] || d["line"] || "core found its child gone")

  defp forwarded_done(st, r, d) do
    decl = read(st).actions[r["name"]] || %{name: r["name"], health: nil, restart_root: false, restart_hosts: "none"}
    finish(st, r["id"], %{decl | restart_root: false}, HubRelease.verdict(d))
  end

  defp repoll_forwarded(st, id, deadline) do
    Process.send_after(self(), {:poll_forwarded, id, deadline}, st.handoff_poll_ms)
    st
  end

  # ms since the run started (by the runtime's clock); a run without a parseable start counts as old
  defp age_ms(st, r) do
    case DateTime.from_iso8601(r["started_at"] || "") do
      {:ok, t, _} -> now(st) - DateTime.to_unix(t, :millisecond)
      _ -> Map.get(st, :gone_grace_ms, 30_000)
    end
  end

  # ------------------------------------------------------------------ handed-over outcomes (restart path)

  @doc false
  def result_path(log), do: String.replace_suffix(log, ".log", ".result.json")

  # nil: no handover; :pending: the outcome comes later; {:done, res}: the finisher's verdict as a runner result
  @doc false
  def read_result(%{"log" => log}) when is_binary(log) do
    with {:ok, bin} <- File.read(result_path(log)),
         {:ok, %{} = m} <- JSON.decode(bin) do
      case m do
        %{"state" => "done"} ->
          ok = m["ok"] == true
          ms = if is_integer(m["ms"]), do: m["ms"], else: 0
          step = %{step: "restart", ok: ok, ms: ms, note: m["line"] || "finished after the node restart"}

          {:done,
           %{
             ok: ok,
             outcome: if(ok, do: "ok", else: "failed"),
             failed_at: if(ok, do: nil, else: "run"),
             steps: [step],
             previous_ref: nil,
             ms: ms
           }}

        %{"state" => _} ->
          :pending

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  def read_result(_), do: nil

  defp append_out(%{"log" => log}) do
    case File.read(result_path(log) <> ".out") do
      {:ok, out} -> append_log(log, String.trim_trailing(out))
      _ -> :ok
    end
  end
end
