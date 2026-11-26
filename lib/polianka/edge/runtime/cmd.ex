defmodule Polianka.Edge.Runtime.Cmd do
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
  alias Polianka.Edge.Handoff
  alias Polianka.Edge.Runtime.Restarts
  alias Polianka.Root.Server
  require Logger
  alias Polianka.Access.Envelope, as: AccessEnvelope
  alias Polianka.Broker.Glue, as: BrokerGlue
  alias Polianka.Edge.Commands.Access
  alias Polianka.Edge.Commands.Asks
  alias Polianka.Edge.Commands.Autonomy
  alias Polianka.Edge.Commands.Docs
  alias Polianka.Edge.Commands.Lifecycle
  alias Polianka.Edge.Commands.Message
  alias Polianka.Edge.Commands.Model
  alias Polianka.Edge.Commands.Review
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Root.Text, as: RootText
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Rpc
  alias Polianka.Edge.Runtime.Sessions
  alias Polianka.Edge.Runtime.Stale
  # a runtime call (or a caller's wait for one) slower than this is logged with its name and caller
  @slow_ms 1_000
  @live ~w(starting live)
  # R38: web topic_settings (llm_ranking, auto_approve_starts, auto_relaunch); `from` makes it undoable
  # project_roots (option C): Lili's approved roots, validated here again and mirrored to the edge
  # projection Polianka.ProjectRoots.for_topic/1 reads (hub_worktree in a sibling repo)
  @topic_keys ~w(llm_ranking auto_approve_starts auto_relaunch project_roots)

  # C51 (TS handoff.ts): Lili's handoff choice (web op handoff) and the session's hub_handoff note
  @doc false
  def do_handoff("handoff", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(node when)))
    node = a["node"] || sid(c)
    cond do
      not is_map(st.sessions[node]) -> {err("handoff: unknown session #{inspect(node)}"), st}
      a["when"] not in ~w(now after_task never) -> {err("handoff: when must be now, after_task or never"), st}
      true ->
        st = Answers.handoff_step(st, node, &Handoff.decide(&1, a["when"]))
        {ok(%{"session" => node, "handoff" => Handoff.get(st.sessions[node])["state"]}), st}
    end
  end

  @doc false
  def do_handoff_note("handoff_note", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(node note)))
    node = a["node"] || sid(c)
    note = a["note"]
    cond do
      not is_map(st.sessions[node]) -> {err("handoff_note: unknown session #{inspect(node)}"), st}
      not is_binary(note) or not Handoff.valid_note?(note) ->
        {err("handoff_note: note is missing #{Enum.join(Handoff.missing(note), ", ")}"), st}
      true ->
        st = Answers.handoff_step(st, node, &Handoff.note(&1, note))
        {ok(%{"session" => node, "handoff" => Handoff.get(st.sessions[node])["state"]}), st}
    end
  end

  @doc false
  def do_release("release", c, st) do
    sid = sid(c)
    case st.sessions[sid] do
      nil -> {err("release: unknown session #{inspect(sid)}"), st}
      s ->
        run = s["run"] || Launch.default_run(st)
        case Runtime.release_fun(st.o).(sid, run) do
          r when r in [:ok, {:error, :not_found}] ->
            {ok(%{"session" => sid, "status" => "released", "run" => run}), Runtime.update(st, sid, %{"status" => "released"})}
          other -> {err("release: #{inspect(other)}"), st}
        end
    end
  end

  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  @doc false
  def do_spawn("spawn", c, st) do
    sid = c["session"]
    cond do
      not is_binary(sid) or sid == "" -> {err("spawn: session required"), st}
      match?(%{"status" => s} when s in @live, st.sessions[sid]) -> {ok(%{"session" => sid, "dup" => true}), st}
      true ->
        # an explicit effort is a pick (thinking, or the spawn's effort); without one the planned level runs
        pick = blank_nil(c["thinking"]) || blank_nil(Models.spawn_effort_arg(c))
        s =
          %{"id" => sid, "topic" => c["topic"] || sid, "role" => c["role"] || Runtime.child_role(c), "name" => c["name"] || sid,
            "parent" => c["parent"], "spawn" => c["spawn"], "model" => c["model"],
            # the planned access (core SpawnPlan) shapes the child's sandbox; without it the child got code_rw only
            "access" => c["access"], "mode" => c["mode"],
            # a folder topic's manager (Topic.Create via `polianka topic open`): its folder and slug
            "cwd" => if(c["role"] in ["manager", "root"], do: c["cwd"]), "slug" => if(c["role"] in ["manager", "root"], do: c["slug"]),
            "status" => "starting", "at" => now()}
          |> reject_nil()
        # a spawn without a model or thinking runs the planned ones (parent's, else Lili's ~/.jcode/config.toml,
        # else the home's), and they are SENT at start: before, the row showed the plan while jcode ran its
        # seeded home default (opus, effort low)
        s = Models.put_new_blank(s, "model", Models.planned_model(st, s))
        case Models.spawn_effort(s, pick) do
          {:error, e} -> {err(e), st}
          {:ok, s} ->
            st = st |> Runtime.put(s) |> Roots.ensure_root(s) |> Restarts.save_first_bounds(s, c["bounds"])
            if s["model"],
              do: Runtime.publish(st, s, "session.status", reject_nil(%{"model" => s["model"], "thinking" => s["thinking"]}))
            {ok(%{"session" => sid}), Launch.launch(st, s, true)}
        end
    end
  end

  @doc false
  def do_rpc(op, c, st) when op in ["rpc", "send"] do
    {r, cid} = Message.normalize(c, System.os_time(:millisecond))
    cond do
      is_map(r) and r["type"] in ["set_model", "set_thinking_level"] -> Models.record_choice(st, c, r, &Sessions.send_live(&1, &2, c, cid))
      Sessions.message_starts?(st, sid(c), r, c) -> Sessions.start_for_message(st, sid(c), r, c, cid)
      Sessions.starting_hold?(st.sessions[sid(c)], r) -> Sessions.hold_starting(st, r, c, cid)
      true -> Sessions.send_live(st, r, c, cid)
    end
  end

  @doc false
  def do_set_model(op, c, st) when op in ["set_model", "set_thinking_level"] do
    r = Model.request(op, c)
    Models.record_choice(st, c, r, fn st, r2 -> Answers.with_live(c, st, fn s -> Runtime.run(st, fn -> Rpc.rpc(st, s, r2) end) end) end)
  end

  @doc false
  def do_answer_ask("answer_ask", c, st) do
    a = Asks.args(c)
    case Asks.decide(c, a, Answers.broker_card?(st, a["ask"])) do
      {:error, msg} -> {err(msg), st}
      :broker -> {ok(%{"ask" => a["ask"], "broker" => true}), st}
      :answer -> Answers.answer_ask(c, a, st)
    end
  end

  # a broker card answered on core (PoliankaWeb.Actions.answer_ask): approve/deny on this edge's
  # broker; the ask id is the broker's idempotency key, so a resent command never runs twice
  @doc false
  def do_broker_answer("broker_answer", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(ask option approver)))
    case BrokerGlue.answer(st.o[:broker] || Polianka.Broker, a["ask"], a["approver"] || "lili", a["option"]) do
      {:error, why} -> {err("broker_answer: #{inspect(why)}"), st}
      r -> {ok(%{"ask" => a["ask"], "result" => inspect(r)}), st}
    end
  end

  # complete_session (TS children.ts complete, D53): `when` "after_turn" on a working session marks it
  # `completing` (persisted) and stops at the turn end; "now" or idle stops at once. `children`
  # "complete" completes its live descendants first (parent_completed = this id).
  @doc false
  def do_complete_session(op, c, st) when op in ["complete_session", "kill"] do
    sid = sid(c)
    a = c["args"] || %{}
    case st.sessions[sid] do
      nil -> {err("#{op}: unknown session #{inspect(sid)}"), st}
      %{"completing" => %{}} = s when op == "complete_session" ->
        {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "dup" => true}), st}
      s ->
        when_ = a["when"] || c["when"]
        {done, st} = if op == "complete_session" and (a["children"] || c["children"]) == "complete", do: Sessions.complete_children(st, sid, when_, c), else: {[], st}
        comp = reject_nil(%{"outcome" => a["outcome"] || c["outcome"], "parent_completed" => a["parent_completed"], "quiet" => c["quiet"],
          "actor" => c["actor"], "via" => c["via"], "at" => now()})
        if op == "complete_session" and when_ == "after_turn" and s["status"] in @live and Sessions.busy?(st, sid) do
          st = Runtime.update(st, sid, %{"completing" => comp})
          if c["quiet"] != true, do: Runtime.publish(st, s, "session.status", %{"status" => "working", "status_detail" => "completing after this turn"})
          me = self()
          m = Runtime.mod(st)
          every = st.o[:restart_poll_ms] || 500
          deadline = System.monotonic_time(:millisecond) + (st.o[:restart_wait_ms] || 6 * 3_600_000)
          Runtime.run(st, fn -> Sessions.wait_idle(m, sid, every, deadline); send(me, {:finalize_complete, sid}) end)
          {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "completed" => done}), st}
        else
          {status, st} = Sessions.finalize_stop(st, op, s, comp, c["reason"])
          {ok(%{"session" => sid, "status" => status, "completed" => done ++ [sid]}), st}
        end
    end
  end

  # files a core tool wrote for this edge's checkout (hub_suggest: dev/suggestions/<id>.md);
  # relative paths only, kept under `root`
  @doc false
  def do_write_files("write_files", c, st) do
    root = c["root"]
    files = c["files"] || []
    bad = Enum.find(files, fn f -> not is_binary(f["path"]) or Path.type(f["path"]) != :relative or ".." in Path.split(f["path"]) or not is_binary(f["text"]) end)
    cond do
      not is_binary(root) or Path.type(root) != :absolute -> {err("write_files: root must be an absolute path"), st}
      bad != nil -> {err("write_files: bad file #{inspect(bad["path"])}"), st}
      true ->
        r =
          Enum.reduce_while(files, :ok, fn f, :ok ->
            dest = Path.join(root, f["path"])
            with :ok <- File.mkdir_p(Path.dirname(dest)), :ok <- Polianka.Persist.write_plain(dest, f["text"]),
                 do: {:cont, :ok}, else: (e -> {:halt, e})
          end)
        case r do
          :ok -> {ok(%{"written" => Enum.map(files, & &1["path"])}), st}
          {:error, e} -> {err("write_files: #{inspect(e)}"), st}
        end
    end
  end

  @doc false
  def do_resume("resume", c, st) do
    sid = sid(c)
    Sessions.do_resume(sid, st.sessions[sid], st)
  end

  # ---- pause / autonomy / delegate / presence (TS children.ts pause, root.ts cmdSetAutonomy, cmdPauseAll, cmdDelegate)

  # pause: the daemon stops (resume restarts it from its saved state); deliveries to it wait (host_wake
  # answers pending_resume while it is not live)
  @doc false
  def do_pause("pause", c, st) do
    sid = sid(c) || get_in(c, ["args", "node"])
    case Lifecycle.pause_check(st.sessions[sid], sid, @live) do
      {:error, msg} -> {err(msg), st}
      :dup -> {ok(%{"session" => sid, "status" => "paused", "dup" => true}), st}
      :ok ->
        st = Sessions.pause_one(st, sid, c["reason"] || get_in(c, ["args", "reason"]) || "manual", c, %{})
        Runtime.publish(st, st.sessions[sid], "control.applied", Lifecycle.control_applied(c, "pause", sid, [sid]))
        {ok(%{"session" => sid, "status" => "paused"}), st}
    end
  end

  # close_topic: the topic's manager is closed on purpose (never inferred from a TUI disconnect). Every live session
  # of the topic, children and manager, is queued to stop once its own turn, ask and connecting state have ended
  # (a turn is never cut). A child stops with its daemon reaped (what runs inside it dies: Lili's answer), is marked
  # paused with status_reason "manager_close" and gets a resume note. Reopening the manager resumes these children on
  # the current jcode build (start_resume/4). Watches stay armed: only complete and kill end them.
  @doc false
  def do_close_topic("close_topic", c, st) do
    topic = Lifecycle.topic(c, st.sessions, sid(c))
    now? = Lifecycle.flag?(c, "now")

    if is_binary(topic) and now? do
      # the TUI was closed: nothing waits. Turns are interrupted, sessions stop, every run's processes are killed.
      ids = Lifecycle.live_ids(st.sessions, topic, @live)
      {st, shared} = Stale.close_now(st, ids)
      left = Enum.reduce(ids, 0, fn id, n -> n + length(Polianka.Jcode.Daemon.procs(Launch.run_of(st, st.sessions[id]))) end)
      {ok(%{"topic" => topic, "closed" => ids, "shared_runs" => shared, "left_procs" => left}), st}
    else
      if is_binary(topic) do
        ids = Lifecycle.live_ids(st.sessions, topic, @live)
        st = Enum.reduce(ids, st, &Stale.queue_close(&2, &1))
        {ok(%{"topic" => topic, "queued" => ids}), st}
      else
        {err("close_topic: topic required"), st}
      end
    end
  end

  # credo:disable-for-next-line
  @doc false
  def do_pause_all("pause_all", c, st) do
    topic = Lifecycle.topic(c, st.sessions, sid(c))
    resume? = Lifecycle.flag?(c, "resume")
    pa = get_in(st.autonomy, ["pause_all", topic || ""])
    cond do
      not is_binary(topic) -> {err("pause_all: topic required"), st}
      resume? and pa == nil -> {err("pause_all: no pause_all in effect"), st}
      resume? ->
        st = Sessions.set_topic_autonomy(st, topic, pa["prev"], c, "pause all undone")
        st = %{st | autonomy: Map.update(st.autonomy, "pause_all", %{}, &Map.delete(&1, topic))}
        Sessions.save_autonomy(st)
        {st, resumed} =
          Enum.reduce(pa["set"] || [], {st, []}, fn sid, {st, acc} ->
            case st.sessions[sid] do
              %{"status" => "paused", "paused_by_pause_all" => true} = s ->
                {_, st} = Sessions.do_resume(sid, Map.delete(s, "paused_by_pause_all"), Runtime.update(st, sid, %{"paused_by_pause_all" => false}))
                {st, [sid | acc]}
              _ -> {st, acc}
            end
          end)
        {ok(%{"topic" => topic, "resumed" => Enum.reverse(resumed)}), st}
      true ->
        set = Lifecycle.pause_all_set(st.sessions, topic, @live)
        prev = get_in(st.autonomy, ["topics", topic])
        st = Enum.reduce(set, st, &Sessions.pause_one(&2, &1, "pause_all", c, %{"paused_by_pause_all" => true}))
        st = Sessions.set_topic_autonomy(st, topic, "hold", c, "pause all")
        st = %{st | autonomy: Map.update(st.autonomy, "pause_all", %{topic => %{"set" => set, "prev" => prev}}, &Map.put(&1, topic, %{"set" => set, "prev" => prev}))}
        Sessions.save_autonomy(st)
        Runtime.publish(st, %{"id" => topic, "topic" => topic}, "control.applied", Lifecycle.control_applied(c, "pause_all", nil, set))
        {ok(%{"topic" => topic, "affected" => set}), st}
    end
  end

  # autonomy hold | ask | assume | nil (inherit), per session (node) or per topic (node nil);
  # a held session's agent deliveries wait and go out when the hold ends
  @doc false
  def do_set_autonomy("set_autonomy", c, st) do
    case Autonomy.plan(c, sid(c)) do
      {:error, msg} -> {err(msg), st}
      {:topic, topic, lv} ->
        st = Sessions.set_topic_autonomy(st, topic, lv, c, nil)
        Sessions.publish_topic_autonomy(st, topic)
        {ok(%{"topic" => topic, "level" => lv, "effective" => lv || "assume"}), Sessions.flush_topic(st, topic)}
      {:session, node, lv} when is_map_key(st.sessions, node) -> Sessions.set_session_autonomy(st, c, node, lv)
      {:session, node, _} -> {err("set_autonomy: unknown session #{inspect(node)}"), st}
    end
  end

  # Lili's task for the topic manager (web "Ask manager"): a polianka delegate message that starts a turn
  @doc false
  def do_delegate("delegate", c, st) do
    a = c["args"] || %{}
    task = String.trim(to_string(a["task"] || c["task"] || ""))
    topic = c["topic"] || get_in(st.sessions, [sid(c) || "", "topic"])
    mgr = Enum.find(Map.values(st.sessions), &(&1["topic"] == topic and &1["role"] in ["manager", "root"]))
    mode = blank_nil(a["mode"]) || "research"
    name = blank_nil(a["name"])
    cond do
      task == "" -> {err("delegate: task required"), st}
      mode not in ~w(research ops build studio) -> {err("delegate: unknown mode #{inspect(mode)}"), st}
      name && not Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) -> {err("delegate: name must be a slug [a-z0-9-]{1,40}"), st}
      mgr == nil -> {err("delegate: topic #{inspect(topic)} has no manager on this edge"), st}
      sid(c) not in [nil, mgr["id"]] -> {err("delegate goes to the topic manager"), st}
      mgr["status"] not in @live -> {err("delegate: manager #{mgr["id"]} is #{mgr["status"]}"), st}
      true ->
        text = Prompts.delegate_text(%{task: task, mode: mode, name: name, model: blank_nil(a["model"]), thinking: blank_nil(a["thinking"]), via: c["via"]})
        cid = c["cmd_id"] || c["id"]
        Runtime.publish(st, mgr, "input.received", reject_nil(%{"node" => mgr["id"], "kind" => "delegate", "actor" => c["actor"], "via" => c["via"],
          "text_excerpt" => String.slice(task, 0, 2048), "chars" => String.length(task), "cmd_id" => cid, "mode" => mode}))
        {r, st} = Notes.with_notes(st, mgr["id"], %{"type" => "prompt", "message" => text})
        Answers.deliver(st, mgr["id"], fn -> Rpc.rpc(st, mgr, r, cid, c["actor"] || "human") end)
        {ok(%{"session" => mgr["id"], "mode" => mode}), st}
    end
  end

  # TS presence model (promptsrt.ts:89-104): a web ping marks Lili present for the topic's prompts
  # (prompts_rt presence_section reads presence_ping_at, fresh for 5 min)
  @doc false
  def do_presence_ping("presence_ping", c, st) do
    tid = c["topic"] || (c["args"] || %{})["topic"]
    with root when is_pid(root) <- st.roots[tid] do
      try do Server.put_view(root, %{"presence_ping_at" => System.os_time(:millisecond)}) catch :exit, _ -> :ok end
    end
    {ok(%{"state" => "present"}), st}
  end

  # TS /api/topics/{tid}/presence: forced present/away (until optional), auto clears; fed to the root prompt view
  @doc false
  def do_presence("presence", c, st) do
    a = c["args"] || %{}
    tid = c["topic"] || a["topic"]
    forced = if a["state"] in ~w(present away), do: %{"state" => a["state"], "until" => a["until"]}, else: nil

    with root when is_pid(root) <- st.roots[tid] do
      try do Server.put_view(root, %{"presence" => %{"forced" => forced, "present" => a["state"] == "present"}}) catch :exit, _ -> :ok end
    end

    # X7: root.ts onPresenceFlip emits presence.changed (hub presence reducer, topic head pill)
    state = if forced, do: a["state"], else: "present"
    node = Enum.find(Map.values(st.sessions), &(&1["topic"] == tid and &1["role"] in ["manager", "root"])) || %{"id" => nil, "topic" => tid}
    cause = if forced, do: "forced", else: "auto"
    Runtime.publish(st, node, "presence.changed", %{"node" => nil, "state" => state, "cause" => cause, "via" => c["via"] || "web", "forced" => forced,
      "why" => %{"by" => "rule", "rule" => "presence:#{cause}", "summary" => "#{state} (#{cause})", "evidence" => []}})

    {ok(%{"state" => a["state"] || "auto", "until" => a["until"]}), st}
  end

  # ---- access (TS accessrt.ts cmdSet): persist, rebuild the sandbox, restart at the next turn boundary
  @doc false
  def do_set_access("set_access", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    acc = a["access"] || c["access"]
    case st.sessions[sid] do
      nil -> {err("set_access: unknown session #{inspect(sid)}"), st}
      %{"role" => r} when r in ["manager", "root"] -> {err("set_access: the manager's access is fixed (read-only)"), st}
      _ when not is_map(acc) -> {err("set_access: access must be an Access object"), st}
      # TS accessrt.ts cmdSet: narrowing applies at once, widening needs confirm_widen
      s ->
        widens = PoliankaWeb.Actions.Access.widens(s["access"], acc)
        if widens != [] and (a["confirm_widen"] || c["confirm_widen"]) != true and c["internal"] != true,
          do: {Map.put(err("confirm_needed: this widens access (restarts the session at the end of its turn)"), "widens", widens), st},
          else: Sessions.set_access(st, sid, s, acc, widens != [], c)
    end
  end

  # G24 (accessrt.ts autoAdd, D56): polianka adds a path it created for the session to its writes,
  # visibly (a note on the path, session.access_changed via auto_add); nil text when already covered
  @doc false
  def do_auto_add("auto_add", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    entry = a["entry"]
    note = a["note"] || "added by polianka"
    case st.sessions[sid] do
      nil -> {err("auto_add: unknown session #{inspect(sid)}"), st}
      %{"role" => r} when r in ["manager", "root"] -> {ok(%{"text" => nil}), st}
      s ->
        cur = s["access"] || %{}
        next = Access.auto_add_next(cur, entry, note)
        if PoliankaWeb.Actions.Access.widens(cur, next) == [] do
          {ok(%{"text" => nil}), st}
        else
          {r, st} = Sessions.set_access(st, sid, s, next, true, Map.merge(c, %{"actor" => "polianka", "via" => "auto_add"}))
          restart = r["applies"] == "next_turn"
          {Map.put(r, "text", Access.auto_add_text(entry, note, restart)), st}
        end
    end
  end

  # standing grants (TS guard.grantCmd): create / revoke on this edge's broker grant projection
  @doc false
  def do_grant("grant", c, st) do
    path = st.o[:grants_path] || Polianka.Broker.Grants.path()
    case Access.grant_plan(c, sid(c)) do
      {:error, msg} -> {err(msg), st}
      {:create, attrs} -> {ok(%{"grant" => BrokerGlue.create_grant(attrs, path)}), st}
      {:revoke, gid} ->
        BrokerGlue.revoke_grant(gid, sid(c), c["topic"], path)
        {ok(%{"grant" => gid, "revoked" => true}), st}
    end
  end

  # R39 (TS relaunch_root): Lili's Relaunch button. The manager restarts once its turn ends (or now
  # when idle or dead), an errored topic root is started again; the auto budget starts over.
  @doc false
  def do_relaunch_root("relaunch_root", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"])
    case topic && Roots.manager_of(st, topic) do
      nil -> {err("relaunch_root: no manager session for topic #{inspect(topic)}"), st}
      s ->
        st = %{st | root_fails: Map.delete(st.root_fails, topic), roots: if(st.roots[topic] == :errored, do: Map.delete(st.roots, topic), else: st.roots)}
        st = Map.put(st, :mgr_relaunch, Map.delete(Map.get(st, :mgr_relaunch, %{}), topic))
        {applies, st} = Stale.relaunch_manager(st, s, "button")
        {ok(%{"topic" => topic, "session" => s["id"], "applies" => applies}), st}
    end
  end

  # relaunch_stale: sessions still on an old jcode build move to the current one once their run is quiet.
  # dry_run (default true) lists the plan of the last probe and changes nothing. The real run queues each
  # stale session (restart_when_idle/2 waits; access_restart/3 relaunches it and publishes build.changed).
  @doc false
  def do_relaunch_stale("relaunch_stale", c, st) do
    dry = get_in(c, ["args", "dry_run"]) != false and c["dry_run"] != false
    case st[:builds] do
      nil ->
        # no snapshot yet (just after a reload or start): probe now instead of waiting for the next tick
        {ok(%{"dry_run" => dry, "probed" => false, "sessions" => [], "note" => "no build probe yet, probing now; ask again in a few seconds"}), Stale.builds_watch(st)}

      %{current: cur, rows: rows} when dry ->
        {ok(%{"dry_run" => true, "probed" => true, "current" => cur, "as_of" => st[:builds_at], "sessions" => rows}), st}

      %{current: cur, rows: rows} ->
        {st, out} =
          Enum.reduce(rows, {st, []}, fn row, {acc_st, acc} ->
            sid = row["session"]
            s = acc_st.sessions[sid]

            cond do
              row["state"] != "stale" -> {acc_st, [row | acc]}
              s == nil or s["status"] not in @live -> {acc_st, [Map.put(row, "action", "skipped: session not live") | acc]}
              s["access_pending_restart"] == true and s["restart_reason"] == "stale_build" ->
                # queued before, possibly by a runtime that has since restarted: make sure a waiter exists
                waiting = MapSet.member?(Map.get(acc_st, :stale_waiters, MapSet.new()), sid)
                acc_st = if waiting, do: acc_st, else: Sessions.restart_when_idle(acc_st, sid)
                {acc_st, [Map.put(row, "action", "queued") | acc]}

              s["access_pending_restart"] == true -> {acc_st, [Map.put(row, "action", "skipped: restart already pending") | acc]}
              true ->
                acc_st = Runtime.update(acc_st, sid, %{"access_pending_restart" => true, "restart_reason" => "stale_build", "access_now" => nil, "access_boundary" => nil})
                {Sessions.restart_when_idle(acc_st, sid), [Map.put(row, "action", "queued") | acc]}
            end
          end)

        {ok(%{"dry_run" => false, "probed" => true, "current" => cur, "as_of" => st[:builds_at], "sessions" => Enum.reverse(out)}), st}
    end
  end

  @doc false
  def do_topic_settings("topic_settings", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || (st.sessions[sid(c)] || %{})["topic"]
    patch = Map.take(get_in(c, ["args", "patch"]) || c["patch"] || %{}, @topic_keys)
    case AccessEnvelope.check(topic, patch, @topic_keys) do
      {:error, msg} -> {err("topic_settings: " <> msg), st}
      :ok ->
        all = Map.get(st, :topic_settings, %{})
        cur = all[topic] || %{}
        from = Map.new(Map.keys(patch), &{&1, cur[&1]})
        all = Map.put(all, topic, Map.merge(cur, patch))
        st = Map.put(st, :topic_settings, all)
        :ok = AccessEnvelope.cache(st.db, topic, all, patch)
        Runtime.publish(st, %{"id" => topic, "topic" => topic}, "topic.settings_changed",
          reject_nil(%{"patch" => patch, "from" => from, "actor" => c["actor"] || "human", "via" => c["via"]}))
        {ok(%{"topic" => topic, "settings" => all[topic]}), st}
    end
  end

  # R20: a session's mode (build/ops/studio/thread...) switched from the web
  @doc false
  def do_set_mode("set_mode", c, st) do
    sid = sid(c)
    mode = get_in(c, ["args", "mode"]) || c["mode"]
    case st.sessions[sid] do
      nil -> {err("set_mode: unknown session #{inspect(sid)}"), st}
      _ when not is_binary(mode) or mode == "" -> {err("set_mode: mode required"), st}
      s ->
        st = Runtime.update(st, sid, %{"mode" => mode})
        Runtime.publish(st, s, "mode.changed", reject_nil(%{"node" => sid, "from" => s["mode"] || get_in(s, ["spawn", "mode"]), "to" => mode, "actor" => c["actor"], "via" => c["via"]}))
        from = s["mode"] || get_in(s, ["spawn", "mode"]) || "default"
        if Roots.live?(st, sid),
          do: Runtime.mod(st).send_message(sid, "[polianka.mode] Mode changed: #{from} → #{mode}. Your access is unchanged: modes change prompts and workflow, not permissions.")
        {ok(%{"session" => sid, "mode" => mode}), st}
    end
  end

  # R8: web ledger edits (append / supersede / revert) become ledger.appended on the topic
  @doc false
  def do_ledger("ledger", c, st) do
    a = c["args"] || %{}
    e = a["entry"] || %{}
    topic = c["topic"] || a["topic"] || (st.sessions[sid(c)] || %{})["topic"]
    by = reject_nil(%{"kind" => c["actor"] || "human", "via" => c["via"], "node" => c["node"]})
    ts = System.os_time(:millisecond)
    payload =
      case {a["op"], e} do
        {_, %{"kind" => "status"}} ->
          %{"kind" => "status", "status" => reject_nil(%{"target" => e["target"], "op" => e["op"], "by" => by, "note" => e["note"], "ts" => ts})}
        {"revert", %{"id" => id}} ->
          %{"kind" => "status", "status" => reject_nil(%{"target" => id, "op" => "revert", "by" => by, "note" => e["note"], "ts" => ts})}
        {op, %{"text" => t}} when op in ["append", "supersede", nil] and is_binary(t) ->
          id = e["id"] || "L" <> Integer.to_string(ts, 36) <> Integer.to_string(:rand.uniform(1295), 36)
          %{"kind" => "entry", "entry" => reject_nil(Map.merge(e, %{"id" => id, "type" => e["type"] || "note", "by" => by, "ts" => ts}))}
        _ -> nil
      end
    cond do
      not is_binary(topic) -> {err("ledger: topic required"), st}
      payload == nil -> {err("ledger: op #{inspect(a["op"])} needs an entry with text, id or kind status"), st}
      true ->
        Runtime.publish(st, %{"id" => c["node"] || topic, "topic" => topic}, "ledger.appended", payload)
        st = Notes.ledger_delta(st, topic, c["node"], payload)
        {ok(%{"topic" => topic, "ledger" => payload}), st}
    end
  end

  # G43: a reviewed result (Topic.Server result review) delivers the review text to the owner if live
  @doc false
  def do_review_result("review_result", c, st) do
    sent =
      case Review.delivery(c) do
        {owner, text} -> Roots.live?(st, owner) and (Runtime.mod(st).send_message(owner, text); true)
        nil -> false
      end
    {ok(Review.result_reply(c, sent)), st}
  end

  # R40 (TS children.ts reopen): a completed/killed session restarts from its saved state; the
  # optional text reaches it as its next prompt once the daemon is up. A live session just gets the text.
  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  @doc false
  def do_reopen_session("reopen_session", c, st) do
    sid = sid(c)
    a = c["args"] || %{}
    text = a["text"] || c["text"]
    text = if is_binary(text) and String.trim(text) != "", do: text
    case st.sessions[sid] do
      nil -> {err("reopen_session: unknown session #{inspect(sid)}"), st}
      %{"status" => s0} = s when s0 in @live ->
        # still running yet ✔ in the core: record the reopen so the core clears complete
        Runtime.publish(st, s, "session.reopened", reject_nil(%{"actor" => c["actor"] || "human", "via" => c["via"], "prev_status" => s0, "with_message" => text != nil}))
        if text, do: Runtime.mod(st).send_message(sid, text)
        {ok(%{"session" => sid, "status" => s0, "dup" => true}), st}
      s ->
        st = Runtime.update(st, sid, %{"completing" => nil, "stopped_by" => nil})
        Runtime.publish(st, s, "session.reopened", reject_nil(%{"actor" => c["actor"] || "human", "via" => c["via"], "prev_status" => s["status"], "with_message" => text != nil}))
        st = Notes.session_delta(st, s, "↺ #{s["name"] || sid} reopened")
        # a stop still running off the runtime: the message goes out with the resume (stop_done/2)
        stopping = st.sessions[sid]["stopping"] == true
        {r, st} = Sessions.do_resume(sid, st.sessions[sid], st, if(stopping, do: List.wrap(text), else: []))
        if text != nil and not stopping do
          m = Runtime.mod(st)
          deadline = System.monotonic_time(:millisecond) + (st.o[:reopen_wait_ms] || 120_000)
          Runtime.run(st, fn -> Sessions.wait_up(m, sid, st.o[:restart_poll_ms] || 200, deadline) && m.send_message(sid, text) end)
        end
        {Map.put(r, "reopened", true), st}
    end
  end

  # G45/C28 (TS resultsrt.ts requestReview): Lili asks a fresh reviewer session (another vendor's model
  # when possible) to check a result card; its report.json is handled when its turn ends (review_settled)
  # credo:disable-for-next-line
  @doc false
  def do_request_review("request_review", c, st) do
    a = c["args"] || %{}
    topic = c["topic"] || a["topic"] || get_in(st.sessions, [sid(c), "topic"])
    rows = Roots.results_of(st, topic)
    res = Review.find_result(rows, c)
    root = Roots.topic_root(st, topic)
    cond do
      not is_binary(topic) -> {err("request_review: topic required"), st}
      res == nil -> {err("unknown_result"), st}
      true ->
        prod = st.sessions[res["node"]] || root || %{}
        ctx = Review.context(a, res, prod, st.o[:review_models] || [], Roots.series_of(rows, res))
        case Polianka.Review.Reviewer.request(res, ctx) do
          {:error, e} -> {err(e), st}
          {:ok, plan} ->
            rsid = "rv_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
            sp = plan.spawn
            {rep, st} = apply_cmd("spawn", Review.spawn_cmd(rsid, topic, sp, root, plan.model), st)
            if rep["accepted"] do
              req_id = Review.request_id(c, rsid)
              st = Runtime.update(st, rsid, %{"review" => %{"result" => res["id"], "req" => req_id, "attempts" => 0, "node" => res["node"]}})
              reqs = Review.requests(res, plan.request, req_id, rsid, RootText.iso(now()))
              Runtime.publish(st, %{"id" => res["node"], "topic" => topic}, "result.updated",
                      %{"result" => res["id"], "patch" => %{"review_requests" => reqs}, "takeaway" => "review requested for #{res["id"]} (#{plan.model})"})
              {ok(%{"session" => rsid, "model" => plan.model, "same_vendor" => plan.same_vendor}), st}
            else
              {rep, st}
            end
        end
    end
  end

  # B28 (TS actions.ts watch_ctl): Lili clears a tripped/hard-stopped watch guard or forces a check from the web
  @doc false
  def do_watch_ctl("watch_ctl", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || get_in(st.sessions, [sid(c), "topic"])
    case is_binary(topic) && Hosts.watches(topic) do
      hub when hub not in [nil, false] ->
        case Polianka.Watches.ctl(hub, c["args"] || %{}, %{"kind" => "human", "via" => c["via"] || "web"}) do
          {:ok, r} -> {ok(%{"state" => if(is_map(r), do: r["state"], else: r)}), st}
          {:error, e} -> {err(e), st}
          other -> {ok(%{"state" => inspect(other)}), st}
        end
      _ -> {err("watch_ctl: no watches for this topic"), st}
    end
  end

  # R42 R44 R45 R49: edit_doc / doc_get, revert_commit, watch_ctl, intent_resolve, transcript_pull, subagent_pull
  @doc false
  def do_edit_doc(op, c, st) when op in ["edit_doc", "doc_get", "revert_commit", "watch_ctl", "intent_resolve", "transcript_pull", "subagent_pull", "request_review"] do
    sid = Docs.session_id(c, sid(c))
    s = st.sessions[sid]
    topic = Docs.topic(c, s)
    root_cwd = Docs.root_cwd(st.sessions, topic)
    m = Runtime.mod(st)
    ctx = %{
      session: s, repo: Docs.repo(st.o, root_cwd, s),
      publish: fn sess, type, payload -> Runtime.publish(st, sess, type, payload) end,
      send: fn id, text -> if Roots.live?(st, id), do: m.send_message(id, text) end,
      history: fn id ->
        if function_exported?(m, :call, 3),
          do: Docs.history_reply(m.call(id, %{req: "get_history"}, 2_000)),
          else: {:error, :unsupported}
      end,
      subagent_pull: fn id, sub, o -> Polianka.Edge.Runtime.JobsFeed.pull(id, sub, o) end,
      watches: topic && Polianka.Edge.Runtime.Hosts.watches_name(topic),
      git: st.o[:git]
    }
    case Polianka.Root.EdgeCmds.handle(op, c, ctx) do
      {:ok, r} -> {ok(r), st}
      {:error, e} -> {err(e), st}
    end
  end

  # C29 (TS root.ts studio_undo / studiort.ts undo): Lili undoes a studio session's last turn
  @doc false
  def do_studio_undo("studio_undo", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    case st.sessions[sid] do
      %{"cwd" => cwd} = s when is_binary(cwd) ->
        cond do
          not Sessions.studio?(s) -> {err("refused: not a studio session"), st}
          s["studio_open"] != nil -> {err("refused: busy: the session is mid-turn; undo once the turn ends"), st}
          true ->
            case (try do Polianka.Studio.Turns.undo(cwd, sid, force: a["force"] == true) rescue e -> {:error, "git_failed", Exception.message(e)} end) do
              {:error, code, msg} -> {err("#{if code == "not_found", do: "invalid_args", else: "refused"}: #{code}: #{msg}"), st}
              {:ok, r} ->
                by = c["actor"] || "human"
                name = s["name"] || sid
                nf = length(r["restored"])
                Runtime.publish(st, s, "studio.turn", %{"op" => "undone", "node" => sid, "n" => r["n"], "files" => r["files"], "restored" => r["restored"],
                  "commits_kept" => r["commits_kept"], "by" => by, "via" => c["via"], "takeaway" => "#{name}: turn #{r["n"]} undone (#{nf} file(s))"})
                msg = "[polianka.studio_undo] Lili undid your turn #{r["n"]}: #{Enum.join(r["restored"], ", ")} #{if nf == 1, do: "is", else: "are"} back to the text before it." <>
                  if(r["commits_kept"], do: " Your commit from that turn stays in history; the checkout now has the earlier text as uncommitted edits.", else: "") <> " Re-read before editing again."
                m = Runtime.mod(st)
                if Roots.live?(st, sid), do: Answers.deliver(st, sid, fn -> m.send_message(sid, msg) end)
                {ok(Map.take(r, ["n", "commits_kept", "notes"]) |> Map.put("files", r["restored"])), st}
            end
        end
      _ -> {err("studio_undo: unknown session #{inspect(sid)}"), st}
    end
  end

  def apply_cmd("handoff", c, st), do: do_handoff("handoff", c, st)
  def apply_cmd("handoff_note", c, st), do: do_handoff_note("handoff_note", c, st)
  def apply_cmd("release", c, st), do: do_release("release", c, st)
  def apply_cmd("spawn", c, st), do: do_spawn("spawn", c, st)
  def apply_cmd(op, c, st) when op in ["rpc", "send"], do: do_rpc(op, c, st)
  def apply_cmd(op, c, st) when op in ["set_model", "set_thinking_level"], do: do_set_model(op, c, st)
  def apply_cmd("answer_ask", c, st), do: do_answer_ask("answer_ask", c, st)
  def apply_cmd("broker_answer", c, st), do: do_broker_answer("broker_answer", c, st)
  def apply_cmd(op, c, st) when op in ["complete_session", "kill"], do: do_complete_session(op, c, st)
  def apply_cmd("write_files", c, st), do: do_write_files("write_files", c, st)
  def apply_cmd("resume", c, st), do: do_resume("resume", c, st)
  def apply_cmd("pause", c, st), do: do_pause("pause", c, st)
  def apply_cmd("close_topic", c, st), do: do_close_topic("close_topic", c, st)
  def apply_cmd("pause_all", c, st), do: do_pause_all("pause_all", c, st)
  def apply_cmd("set_autonomy", c, st), do: do_set_autonomy("set_autonomy", c, st)
  def apply_cmd("delegate", c, st), do: do_delegate("delegate", c, st)
  def apply_cmd("presence_ping", c, st), do: do_presence_ping("presence_ping", c, st)
  def apply_cmd("presence", c, st), do: do_presence("presence", c, st)
  def apply_cmd("set_access", c, st), do: do_set_access("set_access", c, st)
  def apply_cmd("auto_add", c, st), do: do_auto_add("auto_add", c, st)
  def apply_cmd("grant", c, st), do: do_grant("grant", c, st)
  def apply_cmd("relaunch_root", c, st), do: do_relaunch_root("relaunch_root", c, st)
  def apply_cmd("relaunch_stale", c, st), do: do_relaunch_stale("relaunch_stale", c, st)
  def apply_cmd("topic_settings", c, st), do: do_topic_settings("topic_settings", c, st)
  def apply_cmd("set_mode", c, st), do: do_set_mode("set_mode", c, st)
  def apply_cmd("ledger", c, st), do: do_ledger("ledger", c, st)
  def apply_cmd("review_result", c, st), do: do_review_result("review_result", c, st)
  def apply_cmd("reopen_session", c, st), do: do_reopen_session("reopen_session", c, st)
  def apply_cmd("request_review", c, st), do: do_request_review("request_review", c, st)
  def apply_cmd("watch_ctl", c, st), do: do_watch_ctl("watch_ctl", c, st)
  def apply_cmd(op, c, st) when op in ["edit_doc", "doc_get", "revert_commit", "watch_ctl", "intent_resolve", "transcript_pull", "subagent_pull", "request_review"], do: do_edit_doc(op, c, st)
  def apply_cmd("studio_undo", c, st), do: do_studio_undo("studio_undo", c, st)
  def apply_cmd(op, _c, st), do: {err("unknown op #{inspect(op)}"), st}

  @doc false
  def call_cmd(server, cmd) do
    inflight(mirror_for(server), cmd, :inc)
    timed(cmd_label(cmd), cmd_caller(cmd), fn -> GenServer.call(server, {:cmd, cmd}, Runtime.call_ms()) end)
  end

  @doc false
  def cmd_label(c) when is_map(c) do
    r = c["rpc"] || c["args"] || c
    t = if is_map(r), do: r["type"]
    if t, do: "#{c["op"]}/#{t}", else: "#{c["op"]}"
  rescue
    _ -> "cmd"
  end

  def cmd_label(_), do: "cmd"

  @doc false
  def cmd_caller(c) when is_map(c), do: "via #{inspect(c["via"])} actor #{inspect(c["actor"])}"
  def cmd_caller(_), do: "?"

  # a runtime call (or a caller's wait for one) slower than @slow_ms is logged with its name and caller
  @doc false
  def timed(label, caller, fun) do
    t0 = System.monotonic_time(:millisecond)
    try do
      fun.()
    after
      ms = System.monotonic_time(:millisecond) - t0
      if ms > @slow_ms, do: Logger.warning("edge runtime slow call: #{label} took #{ms} ms (caller #{caller})")
    end
  end

  @doc false
  def apply_guarded(cmd, st) do
    apply_cmd(cmd["op"], cmd, st)
  rescue
    e -> {err(Exception.message(e)), st}
  end
end
