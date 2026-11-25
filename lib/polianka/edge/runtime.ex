defmodule Polianka.Edge.Runtime do
  @moduledoc """
  The edge's command handler (spec §3, §5, §7): applies core commands routed over
  the EdgeLink (`EdgeLink.Client` option `command_handler: Polianka.Edge.Runtime.handler()`)
  to this edge's jcode sessions, and keeps a durable registry of them.

  Ops (`cmd["op"]`):

    * `spawn` - `session`, `topic`, `role` (default worker), `name`, `parent`,
      `spawn` (task context done_when access), `model`, `thinking`. Takes a worktree
      from the `Polianka.Worktrees` spare pool (workers, when `:repo` is set),
      starts `Session.Supervisor.start/1` with the role prompt as
      `system_prompt_append`, then sends the task card as the first message.
    * `rpc` / `send` - `session` (or `node`), `rpc: %{type, message}` (or the fields at
      top level, or under `args`): `prompt`, `follow_up` (queued when busy), `steer`
      (jcode soft_interrupt when busy), `abort` (jcode cancel), `set_model`
      (`provider`/`modelId` or `model`, plus `level`), `set_thinking_level` (`level`).
    * `set_model` - as the rpc type of the same name.
    * `answer_ask` - `ask`, `option` | `text` | `answers`: answers a pending jcode
      question, else delivers `[polianka answer] ...` as a message (TS asks.ts).
    * `broker_answer` - `ask`, `option` (`once` | `topic24` | `deny`), `approver`: Lili's
      answer to a broker card, applied to this edge's `Polianka.Broker` (`Broker.Glue.answer/4`).
    * `complete_session` - stops the session, publishes `session.completed`.
    * `kill` - stops the session, publishes `session.stopped`.
    * `resume` - restarts a stopped session or resumes an errored one.
    * `set_runtime` - `topic`, `runtime` (`ts` | `elixir`): the per-topic runtime
      flag (kv `runtimes`, published as `topic.settings_changed` with
      `patch.runtime`). A `ts` topic belongs to the TS root: spawn/resume/adopt are
      refused and boot does not reattach its sessions.
    * `adopt` - takes over a session the TS host ran (`Polianka.Adopt`): `session`,
      `topic`, `home` (its JCODE_HOME), `run`, `cwd`, `access`, `model`, `thinking`,
      `role`, `name`, `parent`. Starts it with that home (Session.Server attaches
      the saved jcode session id), then applies model and thinking.
    * `release` - stops a session (daemon reaped) and marks it `released`, for the
      hand-back to the TS root.

  Topic.Server's native routing sends `%{"op", "node", "topic", "args"}`; `node`
  is the session id.

  `EdgeLink.Client` runs the handler synchronously in its loop, so `handle/2` only
  validates and records (a `GenServer.call`, at most #{5_000} ms) and returns
  `%{"accepted" => true}`; worktree, daemon start and message delivery run in
  tasks under `Polianka.Tasks`.

  Registry: `kv["sessions"]` in its own sqlite file (`:db`, default
  `<root>/runtime.db`; edge.db is held EXCLUSIVE by the link client). On start,
  live sessions are reattached with `Session.Boot.reattach/2` (staggered) from
  the registry only, never by scanning worktrees.

  Lifecycle events go to the core through `EdgeLink.Client.publish/4` (the path
  Session.Server's own events use): `session.status` (running) after a start,
  `session.resumed`, `session.stopped`, `session.completed`, and `session.status`
  `errored` when a spawn fails.
  """
  use GenServer
  require Logger
  @vsn 3

  alias Polianka.Edge.Runtime.TmpCleanup

  alias Polianka.{EdgeStore, Fs}
  alias Polianka.Jcode.Catalog
  alias Polianka.Jcode.Effort
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Edge.Runtime.{Hosts, JobsFeed}

  @call_ms 5_000
  # a manager's prompt refresh is only a hint: never let a slow root view hold this process (and every
  # command queued behind it) for the whole call; a refresh that timed out rides the next message
  @view_ms 750
  # the manager's prompt view is cached (prompt_view/2): an older view is refreshed in the background
  @view_ttl 1_000
  @view_refresh_ms 2_000
  # session rows reach runtime.db in batches at most this often (flush_sessions/1)
  @flush_ms 500
  # a runtime call (or a caller's wait for one) slower than this is logged with its name and caller
  @slow_ms 1_000

  defp call_ms, do: Application.get_env(:polianka, :runtime_call_ms, @call_ms)
  @live ~w(starting live)

  # ------------------------------------------------------------ API

  @doc """
  Options: `:name` (default `#{inspect(__MODULE__)}`), `:root` (state dir, required),
  `:db`, `:edge`, `:jcode_bin`, `:home` (jcode home, default `<root>/home`), `:run`
  (daemon run dir, default `<root>/run`), `:repo` (git checkout: workers get a
  worktree from its spare pool under `:worktrees_dir`), `:cwd` (cwd without a
  repo), `:prompts_dir`, `:policy` (merged into each session's policy),
  `:session_opts` (extra Session.Server opts), `:boot` (reattach at start, default
  true), `:boot_opts` (Session.Boot opts), and for tests `:start`, `:stop`,
  `:session` (module with `send_message/2 answer/2 request/2 resume/1 info/1`),
  `:publish` (fun sid, topic, ev), `:worktree` (fun repo, dest, branch -> {:ok, path}).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}, type: :worker}

  @doc "The `EdgeLink.Client` `:command_handler` fun for `server`."
  # an external capture for the default server survives hot code loads; a closure
  # would point at purged code after two reloads of this module (badfun)
  def handler(server \\ __MODULE__)
  def handler(__MODULE__), do: &__MODULE__.handle/1
  def handler(server), do: fn cmd -> handle(server, cmd) end

  @doc "G24: the files tools' `:auto_add` hook (sid, rel, note -> text | nil)."
  def auto_add(server \\ __MODULE__, sid, entry, note) do
    case handle(server, %{"op" => "auto_add", "session" => sid, "args" => %{"entry" => entry, "note" => note}}) do
      %{"text" => t} when is_binary(t) -> t
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  @doc "Apply one command. Returns quickly: `%{\"accepted\" => true, ...}` or `%{\"accepted\" => false, \"error\" => ...}`."
  def handle(server \\ __MODULE__, cmd) do
    case sync_rpc(cmd) do
      nil ->
        case fast_message(server, cmd) do
          {:ok, reply} -> reply
          :miss -> via_runtime(server, cmd)
        end
      r -> sync(server, cmd, r)
    end
  catch
    # The runtime process was busy for the whole call (it is one process serving every session). The call
    # stays in its mailbox and is applied when it gets to it, so a message is never "not sent": it is
    # queued, and the hub shows it queued until the session confirms it.
    :exit, {:timeout, _} -> timed_out(server, cmd)
    :exit, e -> %{"accepted" => false, "error" => "runtime unavailable: #{inspect(e, limit: 5)}"}
  end

  defp via_runtime(server, cmd) do
    r = call_cmd(server, cmd)
    if cmd["op"] == "resume" and cmd["wait"] != false and match?(%{"accepted" => true}, r),
      do: await_start(server, sid(cmd), r, Map.get(cmd, "wait_ms", 30_000)),
      else: r
  end

  @doc false
  def timed_out(server, cmd) do
    cond do
      message_cmd?(cmd) ->
        %{"accepted" => true, "queued" => true, "session" => sid(cmd), "detail" => "queued: the runtime is busy, delivering as soon as it is free"}

      match?(%{"type" => t} when t in ["set_model", "set_thinking_level"], sync_rpc(cmd)) ->
        # the choice is applied (and recorded for the next start) once the runtime is free
        inflight(mirror_for(server), cmd, :inc)
        GenServer.cast(server, {:cmd_async, cmd})
        %{"accepted" => true, "queued" => true, "session" => sid(cmd), "detail" => "queued: the runtime is busy, applying the switch as soon as it is free"}

      true ->
        %{"accepted" => false, "error" => "runtime busy: no answer in #{call_ms()} ms, try again"}
    end
  end

  @doc false
  # Lili's / an agent's text for a session (not a control rpc)
  def message_cmd?(%{"op" => op} = c) when op in ["rpc", "send"] do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"])
  end

  def message_cmd?(_), do: false

  @doc "Registry: session id -> spec map."
  def sessions(server \\ __MODULE__), do: GenServer.call(server, :sessions, @call_ms)

  # ------------------------------------------------------------ server

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :root)
    File.mkdir_p!(root)
    # trap exits so terminate/2 closes the sqlite handle (a restart would otherwise hit 'database is locked')
    Process.flag(:trap_exit, true)
    db = EdgeStore.open(opts[:db] || Path.join(root, "runtime.db"))
    {sessions, legacy?} = load_sessions(db)
    # before the runtime flag existed every topic here was Elixir-run: flag them so a
    # later default never hands them to anyone else
    runtimes =
      EdgeStore.kv_get(db, "runtimes") ||
        Map.new(Map.values(sessions), &{&1["topic"], "elixir"})

    locks = EdgeStore.kv_get(db, "locks") || %{}
    autonomy = EdgeStore.kv_get(db, "autonomy") || %{}

    tab = :ets.new(mirror_table(self()), [:named_table, :public, :set, read_concurrency: true])
    dirty = if legacy?, do: MapSet.new(Map.keys(sessions)), else: MapSet.new()
    st = %{o: opts, db: db, root: root, sessions: sessions, runtimes: runtimes, locks: locks, autonomy: autonomy, tasks: %{}, roots: %{}, root_fails: %{}, hosts: %{}, host_fails: %{},
           mirror: tab, server: self(), dirty: dirty, index_dirty: legacy?, flush_ref: nil, view_busy: MapSet.new()}
    mirror_all(st)
    Enum.each(Map.keys(sessions), &reg_sid/1)
    # a stop cut short by a restart leaves "stopping" set: finish it here so a held resume is not stuck
    for {sid, %{"stopping" => true}} <- sessions, do: send(self(), {:stop_done, sid})
    st = beat_locks(st)
    arm_root_watch(opts)
    st = if legacy?, do: schedule_flush(st), else: st
    if Keyword.get(opts, :boot, true), do: {:ok, st, {:continue, :boot}}, else: {:ok, st}
  end

  @impl true
  def handle_continue(:boot, st) do
    st = migrate_legacy_effort(st)
    st = Enum.reduce(for({id, %{"completing" => %{}}} <- st.sessions, do: id), st, &finalize_pending(&2, &1))
    live =
      st.sessions |> Map.values()
      |> Enum.filter(&(&1["status"] in @live and runtime_of(st, &1["topic"]) == "elixir"))
      |> Enum.sort_by(& &1["id"])
    {ready, half} = Enum.split_with(live, &is_binary(&1["cwd"]))
    once_off = off_once_ids(st)
    # roots first: reattached managers and children get the composed root prompt
    st = Enum.reduce(live, st, &ensure_root(&2, &1))
    o = st.o
    if ready != [] do
      boot = Keyword.merge([start: start_fun(o), edge: o[:edge]], o[:boot_opts] || [])
      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        # prompts (root view call + prompt files) are built here, off the runtime process
        specs = Enum.map(ready, &with_prompt(session_opts(st, &1), st, &1))
        r = Polianka.Session.Boot.reattach(specs, boot)
        Logger.info("edge runtime: reattached #{length(r.started)} sessions")
        # a reattached jcode keeps the effort it had (its own default may be low): the planned effort is sent again
        ready
        |> Task.async_stream(&replay_effort(st, &1, MapSet.member?(once_off, &1["id"])), max_concurrency: 5, timeout: :infinity, ordered: false)
        |> Stream.run()
      end)
    end
    Enum.each(ready, &attached(st, &1))
    boot_tmp_sweep(st)
    # a spawn that never got its cwd: run it again (idempotent on the session id)
    # (one that never ran a turn still gets its task card as its first prompt)
    st = Enum.reduce(half, st, fn s, st -> launch(st, s, kickoff?(s)) end)
    {:noreply, st}
  end

  @impl true
  def handle_call(:sessions, _f, st), do: {:reply, st.sessions, st}
  def handle_call({:root, topic}, _f, st), do: {:reply, st.roots[topic], st}
  def handle_call({:runtime, topic}, _f, st), do: {:reply, runtime_of(st, topic), st}

  def handle_call({:cmd, cmd}, _f, st) when is_map(cmd) do
    {reply, st} = timed(cmd_label(cmd), cmd_caller(cmd), fn -> apply_guarded(cmd, st) end)
    inflight(st.mirror, cmd, :dec)
    {:reply, reply, mirror_base(st)}
  end

  def handle_call({:cmd, _}, _f, st), do: {:reply, err("bad command"), st}

  def handle_call({:start_view, sid}, _f, st), do: {:reply, {mod(st), get_in(st.sessions, [sid, "status"])}, st}

  def handle_call({:studio_checkpoint, sid}, _f, st) do
    case studio_cwd(st, sid) do
      cwd when is_binary(cwd) -> {:reply, {:snap, cwd}, update(st, sid, %{"studio_open" => "pending"})}
      _ -> {:reply, :none, st}
    end
  end

  # a synchronous rpc (model catalog, model / thinking switch) runs in the caller: the session to ask
  def handle_call({:live_session, cmd}, _f, st) do
    sid = sid(cmd)
    reply =
      case st.sessions[sid] do
        nil -> {:error, err("unknown session #{inspect(sid)}")}
        # a model / thinking choice for a session not running is recorded for its next start
        %{"status" => s} when s not in @live ->
          if match?(%{"type" => t} when t in ["set_model", "set_thinking_level"], sync_rpc(cmd)),
            do: :record, else: {:error, err("session #{sid} is #{s}")}
        _ -> {:ok, sid, mod(st), st.sessions[sid]}
      end
    {:reply, reply, st}
  end

  # a switch the picker sent to a live session, once jcode accepted it: the session keeps the level it runs
  def handle_call({:stored_choice, sid, choice, origin}, _f, st) do
    case st.sessions[sid] do
      nil ->
        {:reply, :ok, st}

      s ->
        st = update(st, sid, choice)
        publish(st, s, "session.status", choice)
        if choice["thinking"], do: log_effort(st, s, Effort.wire(choice["thinking"]), origin, "ok")
        {:reply, :ok, st}
    end
  end

  def handle_call({:host_who, sid}, _f, st) do
    reply =
      case st.sessions[sid] do
        nil -> nil
        s ->
          mode = s["mode"] || get_in(s, ["spawn", "mode"]) || "build"
          %{name: s["name"] || sid, mode: mode, manager: s["role"] in ["manager", "root"], topic: s["topic"]}
      end
    {:reply, reply, st}
  end

  def handle_call({:host_wake, owner, text}, _f, st) do
    cond do
      live?(st, owner) and held?(st, owner) -> {:reply, :delivered, hold_input(st, owner, text, true)}
      true -> host_wake(st, owner, text)
    end
  end

  def handle_call({:host_owner, o}, _f, st) do
    reply =
      case st.sessions[o] do
        %{"status" => s, "parent" => p} when s not in @live and is_binary(p) ->
          if live?(st, p), do: {p, "stopped"}, else: {o, nil}
        _ -> {o, nil}
      end
    {:reply, reply, st}
  end

  # J29 (TS jcode-host deliver): a root-injected custom message, deduped by msg_id; triggerTurn false
  # goes in without a reply (jcode send_message no_reply), else it joins the turn or starts one.
  # The hub gets a custom transcript entry (c_<msg_id>) and an input.delivered ack.
  def handle_call({:custom_deliver, sid, f}, _f, st) do
    s = st.sessions[sid]
    id = to_string(f["msg_id"] || "m_#{System.unique_integer([:positive])}")
    seen = (s && s["custom_seen"]) || []
    cond do
      s == nil -> {:reply, {:error, :unknown_session}, st}
      id in seen -> {:reply, {:ok, %{"msg_id" => id, "dup" => true}}, st}
      not live?(st, sid) -> {:reply, {:error, :not_live}, st}
      true ->
        m = mod(st)
        ct = to_string(f["customType"] || f["custom_type"] || "polianka")
        text = Polianka.Notice.compact("[#{ct}] #{f["content"]}")
        run(st, fn -> custom_send(m, sid, text, f["triggerTurn"] != false) end)
        at = DateTime.utc_now() |> DateTime.to_iso8601()
        publish(st, s, "custom", %{"id" => id, "custom_type" => ct, "text" => to_string(f["content"]), "ts" => at})
        publish(st, s, "input.delivered", reject_nil(%{"msg_id" => id, "cmd_id" => f["cmd_id"], "at" => at}) |> Map.put("how", if(f["triggerTurn"] == false, do: "no_reply", else: "steer")))
        {:reply, {:ok, %{"msg_id" => id, "at" => at}}, update(st, sid, %{"custom_seen" => Enum.take(seen ++ [id], -200)})}
    end
  end

  def handle_call({:host_cwd, o}, _f, st), do: {:reply, get_in(st.sessions, [o, "cwd"]), st}

  # watch checks and log reads for session `o` (bug review HIGH/MED): its sandbox input (nil when it
  # runs unsandboxed) and the folders it may read; nil when unknown or the sandbox can't be resolved
  def handle_call({:host_scope, o}, _f, st), do: {:reply, host_scope(st, o), st}
  def handle_call({:hosts, topic}, _f, st), do: {:reply, st.hosts[topic], st}

  # C12 (TS children.ts registerProcess): a process node under `parent`; a stopped one with the
  # same name+parent is reused (working, "starting") instead of a new node
  def handle_call({:register_process, spec}, _f, st) do
    parent = spec["parent"]
    prev = Enum.find(Map.values(st.sessions), &(&1["kind"] == "process" and &1["name"] == spec["name"] and &1["parent"] == parent))
    case prev do
      %{} = s ->
        s = Map.merge(s, %{"status" => "working", "status_detail" => "starting", "process" => spec["process"]}) |> Map.delete("stopped_at")
        st = put(st, s)
        publish(st, s, "session.status", %{"status" => "working", "status_detail" => "starting", "process" => spec["process"]})
        {:reply, s["id"], st}
      nil ->
        topic = get_in(st.sessions, [parent, "topic"]) || spec["topic"]
        id = "p_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
        s = %{"id" => id, "kind" => "process", "role" => "process", "name" => spec["name"], "mode" => spec["mode"],
              "parent" => parent, "topic" => topic, "status" => "working", "status_detail" => "starting",
              "process" => spec["process"]}
        st = put(st, s)
        publish(st, s, "session.spawned", %{"session" => s, "task_card_ref" => nil, "task_excerpt" => nil, "actor" => "human", "via" => "treevee"})
        publish(st, s, "session.status", %{"status" => "working", "status_detail" => "starting"})
        {:reply, id, st}
    end
  end

  # C12 (TS children.ts processStatus)
  def handle_call({:process_status, sid, status, detail, proc}, _f, st) do
    case st.sessions[sid] do
      %{"kind" => "process"} = s ->
        detail = detail && String.slice(to_string(detail), 0, 120)
        attrs = %{"status" => status, "status_detail" => detail}
        attrs = if status == "stopped", do: Map.put(attrs, "stopped_at", DateTime.utc_now() |> DateTime.to_iso8601()), else: attrs
        attrs = if is_map(proc), do: Map.put(attrs, "process", Map.merge(s["process"] || %{}, proc)), else: attrs
        st = update(st, sid, attrs)
        publish(st, s, "session.status", attrs)
        {:reply, :ok, st}
      _ -> {:reply, {:error, :unknown}, st}
    end
  end

  @impl true
  def handle_info({:studio_turn, sid, name, t}, st) do
    if s = st.sessions[sid] do
      n = length(t["files"])
      publish(st, s, "studio.turn", Map.put(t, "takeaway", "#{name}: #{n} file(s) changed +#{t["added"]} −#{t["deleted"]}"))
    end
    {:noreply, st}
  end

  def handle_info({:spawned, sid, attrs}, st) do
    # paused/stopped while it was starting: that wins over the late "live"
    attrs = if attrs["status"] == "live" and get_in(st.sessions, [sid, "status"]) in ["paused", "stopped", "complete", "archived"], do: Map.delete(attrs, "status"), else: attrs
    st = update(st, sid, attrs)
    s = st.sessions[sid]
    # live is not yet connected: the session server publishes its state on connect (its "starting" came with the spawn or adopt).
    # No status is published here: it could land after that connect and leave the row stuck at "starting"
    if s && attrs["status"] == "live", do: attached(st, s)
    st = if s && attrs["status"] == "live", do: flush_pending_rpc(st, s), else: st
    if s && attrs["status"] == "failed", do: publish(st, s, "session.status", %{"status" => "errored", "status_detail" => attrs["error"]})
    # H8: messages held while it was starting must not stay "starting up" forever: they show not sent (Resend)
    st =
      if s && attrs["status"] == "failed" && is_list(s["pending_rpc"]) && s["pending_rpc"] != [] do
        Enum.each(s["pending_rpc"], fn p -> delivery_failed(st, s, %{}, p["cid"]).({:launch_failed, attrs["error"]}) end)
        update(st, sid, %{"pending_rpc" => nil})
      else
        st
      end
    {:noreply, st}
  end

  # a topic root died: start it again from its saved state (unconfirmed manager messages are re-sent)
  def handle_info({:EXIT, pid, reason}, st) do
    case Enum.find(st.roots, fn {_, p} -> p == pid end) do
      {topic, _} -> {:noreply, root_died(%{st | roots: Map.delete(st.roots, topic)}, topic, reason)}

      nil ->
        case Enum.find(st.hosts, fn {_, p} -> p == pid end) do
          {topic, _} -> {:noreply, hosts_died(%{st | hosts: Map.delete(st.hosts, topic)}, topic, reason)}
          nil -> {:noreply, st}
        end
    end
  end

  def handle_info({:restart_hosts, topic}, st),
    do: {:noreply, Enum.find_value(Map.values(st.sessions), st, &(&1["topic"] == topic && &1["role"] in ["manager", "root"] && &1["status"] in @live && ensure_hosts(st, &1)))}

  def handle_info({:restart_root, topic}, st),
    do: {:noreply, Enum.find_value(Map.values(st.sessions), st, &(&1["topic"] == topic && &1["role"] in ["manager", "root"] && ensure_root(st, &1)))}

  def handle_info({:access_restart, sid}, st), do: {:noreply, access_restart(st, sid)}
  def handle_info({:access_boundary_hit, sid}, st), do: {:noreply, boundary_hit(st, sid)}
  def handle_info({:access_restart_idle, sid}, st), do: {:noreply, idle_fallback(st, sid)}
  # the relaunch of a session whose launch is still in flight waits for it (see access_restart/3)
  def handle_info({:access_restart, sid, deadline}, st), do: {:noreply, access_restart(st, sid, deadline)}
  def handle_info({:finalize_complete, sid}, st), do: {:noreply, finalize_pending(st, sid)}
  def handle_info({:stop_done, sid}, st), do: {:noreply, stop_done(st, sid)}
  def handle_info({:root_handler, kind, ask, ans}, st), do: {:noreply, apply_root_handler(st, kind, ask, ans)}
  def handle_info(:beat, st), do: {:noreply, mirror_base(timed("tick beat", "timer", fn -> beat_locks(st, true) end))}

  def handle_info(:root_watch, st) do
    arm_root_watch(st.o)
    st = timed("tick root_watch", "timer", fn -> root_watch(st) end)
    st = timed("tick rehome_shared", "timer", fn -> rehome_shared(st) end)
    st = timed("tick respec_live", "timer", fn -> respec_live(st) end)
    st = timed("tick builds_watch", "timer", fn -> builds_watch(st) end)
    st = rearm_stale(st)
    {:noreply, mirror_base(st)}
  end

  def handle_info({:resume_closed, sid}, st) do
    case st.sessions[sid] do
      %{"status" => "paused", "status_reason" => "manager_close"} = s ->
        Logger.info("edge runtime: #{sid} resumes (its manager reopened)")
        {_, st} = do_resume(sid, s, st)
        {:noreply, mirror_base(st)}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info(:flush_sessions, st), do: {:noreply, flush_sessions(%{st | flush_ref: nil})}
  def handle_info({:root_looks, looks}, st), do: {:noreply, apply_root_looks(st, looks)}
  def handle_info({:rehome_looks, looks}, st), do: {:noreply, apply_rehome_looks(st, looks)}

  # the build probe of every live session (builds_watch/1): kept for relaunch_stale's dry run and health
  def handle_info({:builds_looks, snap}, st) do
    Polianka.Jcode.Builds.put(snap)

    {topics, st} =
      st |> Map.put(:builds, snap) |> Map.put(:builds_at, System.os_time(:second)) |> Map.delete(:builds_probing) |> Map.pop(:topic_stale, MapSet.new())

    # a manager restart or resume that came before the first probe queues its topic's children now
    {:noreply, Enum.reduce(topics, st, fn topic, acc -> queue_topic_stale(acc, topic) end)}
  end

  def handle_info({:respec_done, ref}, st) do
    if Process.get(:respec_busy) == ref, do: Process.delete(:respec_busy)
    {:noreply, st}
  end

  # a live child whose sandbox spec no longer matches its access (a grant, or sandbox code changed by a
  # hot load) is relaunched at its next tool call (respec_live/1)
  def handle_info({:respec_stale, sid, why}, st) do
    case st.sessions[sid] do
      %{"status" => "live"} = s ->
        done = Process.get(:respec_done, %{})
        cond do
          s["access_pending_restart"] == true -> {:noreply, st}
          # the same mismatch right after a relaunch for it: the compare is wrong, not the sandbox;
          # never loop relaunching a working session
          Map.get(done, sid) == why ->
            Logger.warning("edge runtime: #{sid} sandbox still differs after a relaunch (#{why}); not relaunching again")
            Process.put(:respec_seen, Map.put(Process.get(:respec_seen, %{}), sid, System.monotonic_time(:millisecond) + 86_400_000))
            {:noreply, st}
          true ->
            Process.put(:respec_done, Map.put(done, sid, why))
            Logger.info("edge runtime: #{sid} sandbox is stale (#{why}); relaunching its daemon at the next tool call")
            Process.put(:respec_seen, Map.put(Process.get(:respec_seen, %{}), sid, System.monotonic_time(:millisecond)))
            # nobody asked for this relaunch: it waits until the session is idle (no turn, no background
            # task), never cutting a running turn or tool (access-v2-fix shape 2)
            st = update(st, sid, %{"access_pending_restart" => true, "access_now" => nil, "access_boundary" => nil})
            {:noreply, restart_when_idle(st, sid)}
        end
      _ -> {:noreply, st}
    end
  end
  def handle_info(_m, st), do: {:noreply, st}

  # ---- host library callbacks (Polianka.Edge.Runtime.HostDeps): never block on a hub here
  @impl true
  def handle_cast({:host_publish, sid, type, payload, takeaway}, st) do
    s = st.sessions[sid] || %{"id" => sid}
    payload = if takeaway && is_map(payload), do: Map.put_new(payload, "takeaway", takeaway), else: payload
    publish(st, s, type, payload)
    {:noreply, st}
  end

  def handle_cast({:host_note, sid, text, wake?}, st) do
    m = mod(st)
    if live?(st, sid) and held?(st, sid) and wake? do
      {:noreply, hold_input(st, sid, text, true)}
    else
      host_note(st, m, sid, text, wake?)
    end
  end

  # B63/B68: an action with restart_root ended well; the topic's manager relaunches once
  # (a relaunch already pending for it absorbs this one)
  def handle_cast({:host_relaunch_root, sid, why}, st) do
    topic = (st.sessions[sid] || %{})["topic"]
    case is_binary(topic) && manager_of(st, topic) do
      %{"access_pending_restart" => true} -> {:noreply, st}
      %{} = s -> {:noreply, elem(relaunch_manager(st, s, "action", why), 1)}
      _ -> {:noreply, st}
    end
  end

  def handle_cast({:review_settled, sid, outcome}, st), do: {:noreply, review_settled(st, sid, outcome)}
  # C17 (TS children.ts agent_start): the session ran a turn; a lost session can no longer restart afresh
  def handle_cast({:turn_started, sid}, st) do
    case st.sessions[sid] do
      %{"first_turn_at" => t, "in_turn" => true} when is_binary(t) -> {:noreply, st}
      %{"first_turn_at" => t} when is_binary(t) -> {:noreply, update(st, sid, %{"in_turn" => true})}
      %{} -> {:noreply, update(st, sid, %{"first_turn_at" => DateTime.utc_now() |> DateTime.to_iso8601(), "in_turn" => true})}
      _ -> {:noreply, st}
    end
  end

  # C29 (TS studiort.ts end): the studio turn's record + changed-files chip
  def handle_cast({:turn_ended, sid}, st) do
    st = handoff_step(st, sid, &Polianka.Edge.Handoff.settled/1)
    st = if st.sessions[sid], do: st |> update(sid, %{"in_turn" => false}) |> drain_notes(sid), else: st
    studio_turn_ended(sid, st)
  end

  # the snapshot of a checkpoint asked for at the first edit; dropped when that turn already ended
  def handle_cast({:studio_opened, sid, open}, st) do
    case st.sessions[sid] do
      %{"studio_open" => "pending"} -> {:noreply, update(st, sid, %{"studio_open" => open})}
      _ -> {:noreply, st}
    end
  end

  # C39 (TS children.refreshWork): what lives only in the host (running jobs / sub-agents), kept in the registry
  def handle_cast({:work, sid, rt}, st) do
    with %{} = s <- st.sessions[sid], %{} = w <- Polianka.Tools.SessionStatus.work(s, rt) do
      {:noreply, update(st, sid, %{"work" => w})}
    else
      _ -> {:noreply, st}
    end
  end

  # a command whose caller timed out waiting for this process (see timed_out/2)
  def handle_cast({:cmd_async, cmd}, st) when is_map(cmd) do
    {_reply, st} = timed(cmd_label(cmd), cmd_caller(cmd), fn -> apply_guarded(cmd, st) end)
    inflight(st.mirror, cmd, :dec)
    {:noreply, mirror_base(st)}
  end

  # bookkeeping for a message the caller-side fast lane already delivered (see fast_deliver/3)
  def handle_cast({:fast_book, sid, r, cid}, st) do
    case st.sessions[sid] do
      %{} = s -> {:noreply, input_book(st, s, r, cid)}
      _ -> {:noreply, st}
    end
  end

  # a manager's cached view went stale: rebuild it in a task (never in this process), one at a time per topic
  def handle_cast({:view_refresh, topic}, st) do
    root = st.roots[topic]
    if is_pid(root) and not MapSet.member?(st.view_busy, topic) do
      children = root_children(st, topic)
      tab = st.mirror
      me = self()
      run(st, fn ->
        try do
          case Polianka.Root.Server.root_view(root, children, @view_refresh_ms) do
            view when is_map(view) -> mput(tab, {:view, topic}, {view, now()})
            _ -> :ok
          end
        catch
          _, _ -> :ok
        after
          GenServer.cast(me, {:view_done, topic})
        end
      end)
      {:noreply, %{st | view_busy: MapSet.put(st.view_busy, topic)}}
    else
      {:noreply, st}
    end
  end

  def handle_cast({:view_done, topic}, st), do: {:noreply, %{st | view_busy: MapSet.delete(st.view_busy, topic)}}

  def handle_cast(_m, st), do: {:noreply, st}

  defp host_wake(st, owner, text) do
    if live?(st, owner) do
      m = mod(st)
      s = st.sessions[owner]
      # R6: a watch wake that starts a manager turn counts against the root's wake budget (logged, not blocked)
      root = if s["role"] in ["manager", "root"], do: st.roots[s["topic"]]
      # queued notes ride along with the wake (TS: handed over at the earliest moment)
      {msg, st} = case s["notes"] do
        [_ | _] = notes -> {notes_prefix(notes) <> "\n\n" <> Polianka.Notice.compact(text), update(st, owner, %{"notes" => []})}
        _ -> {Polianka.Notice.compact(text), st}
      end
      run(st, fn ->
        if is_pid(root), do: catch_exit(fn -> Polianka.Root.Server.record_wake(root, "watch", text) end)
        m.send_message(owner, msg)
      end)
      {:reply, :delivered, st}
    else
      {:reply, :pending_resume, st}
    end
  end

  @doc false
  def custom_send(m, sid, text, false), do: m.request(sid, %{req: "send_message", content: text, no_reply: true})
  def custom_send(m, sid, text, true) do
    if idle?(m, sid), do: m.send_message(sid, text), else: m.request(sid, %{req: "soft_interrupt", content: text, urgent: false})
  end

  @doc "J29: deliver a root custom message (`msg_id`, `customType`, `content`, `triggerTurn`) to a session."
  def deliver_custom(server \\ __MODULE__, sid, f), do: GenServer.call(server, {:custom_deliver, sid, f}, @call_ms)

  defp host_note(st, m, sid, text, wake?) do
    if live?(st, sid) do
      run(st, fn ->
        cond do
          wake? -> m.send_message(sid, Polianka.Notice.compact(text))
          not idle?(m, sid) -> m.request(sid, %{req: "soft_interrupt", content: Polianka.Notice.compact(text), urgent: false})
          true -> :ok
        end
      end)
    end
    {:noreply, st}
  end



  @impl true
  def terminate(_r, st) do
    _ = flush_sessions(st)
    EdgeStore.close(st.db)
  end

  @impl true
  def code_change(_old, st, _extra),
    do: {:ok, st |> Map.put_new(:runtimes, %{}) |> Map.put_new(:locks, %{}) |> Map.put_new(:hosts, %{}) |> Map.put_new(:host_fails, %{}) |> Map.put_new(:autonomy, %{})}

  # ------------------------------------------------------------ ops

  # C51 (TS handoff.ts): Lili's handoff choice (web op handoff) and the session's hub_handoff note
  defp apply_cmd("handoff", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(node when)))
    node = a["node"] || sid(c)
    cond do
      not is_map(st.sessions[node]) -> {err("handoff: unknown session #{inspect(node)}"), st}
      a["when"] not in ~w(now after_task never) -> {err("handoff: when must be now, after_task or never"), st}
      true ->
        st = handoff_step(st, node, &Polianka.Edge.Handoff.decide(&1, a["when"]))
        {ok(%{"session" => node, "handoff" => Polianka.Edge.Handoff.get(st.sessions[node])["state"]}), st}
    end
  end

  defp apply_cmd("handoff_note", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(node note)))
    node = a["node"] || sid(c)
    note = a["note"]
    cond do
      not is_map(st.sessions[node]) -> {err("handoff_note: unknown session #{inspect(node)}"), st}
      not is_binary(note) or not Polianka.Edge.Handoff.valid_note?(note) ->
        {err("handoff_note: note is missing #{Enum.join(Polianka.Edge.Handoff.missing(note), ", ")}"), st}
      true ->
        st = handoff_step(st, node, &Polianka.Edge.Handoff.note(&1, note))
        {ok(%{"session" => node, "handoff" => Polianka.Edge.Handoff.get(st.sessions[node])["state"]}), st}
    end
  end

  defp apply_cmd("set_runtime", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"])
    rt = c["runtime"] || get_in(c, ["args", "runtime"])
    cond do
      not is_binary(topic) -> {err("set_runtime: topic required"), st}
      rt not in ~w(ts adopting elixir) -> {err("set_runtime: runtime must be ts, adopting or elixir"), st}
      rt == "ts" and c["force"] != true and live_adopted(st, topic) != [] ->
        {err("set_runtime: topic #{topic} has live adopted sessions #{Enum.join(live_adopted(st, topic), ",")}; release them first"), st}
      true ->
        runtimes = Map.put(st.runtimes, topic, rt)
        :ok = EdgeStore.kv_put(st.db, "runtimes", runtimes)
        st = %{st | runtimes: runtimes}
        publish(st, %{"id" => topic, "topic" => topic}, "topic.settings_changed",
          %{"patch" => %{"runtime" => rt}, "actor" => c["actor"] || "edge", "from" => "edge.runtime"})
        {ok(%{"topic" => topic, "runtime" => rt}), st}
    end
  end

  defp apply_cmd("adopt", c, st) do
    sid = c["session"]
    cond do
      not is_binary(sid) or sid == "" -> {err("adopt: session required"), st}
      not is_binary(c["home"]) or not is_binary(c["cwd"]) -> {err("adopt: home and cwd required"), st}
      runtime_of(st, c["topic"]) == "ts" -> {err("adopt: topic #{c["topic"]} runtime is ts"), st}
      match?(%{"status" => s} when s in @live, st.sessions[sid]) ->
        old = st.sessions[sid]
        if old["home"] == c["home"] and old["jsid"] == c["jsid"] and old["topic"] == c["topic"],
          do: {ok(%{"session" => sid, "dup" => true}), st},
          else: {err("adopt: session #{sid} is live with another home/jsid/topic"), st}
      true ->
        s =
          %{"id" => sid, "topic" => c["topic"] || sid, "role" => c["role"] || "worker", "name" => c["name"] || sid,
            "parent" => c["parent"], "model" => c["model"], "thinking" => c["thinking"], "home" => c["home"],
            "run" => c["run"], "cwd" => c["cwd"], "access" => c["access"], "jsid" => c["jsid"], "slug" => c["slug"], "adopted" => true,
            "status" => "starting", "at" => now()}
          |> reject_nil()
        st = st |> put(s) |> ensure_root(s)
        # C50: the hub row learns the new harness (a status event carries none); TS children.ts pi→jcode
        publish(st, s, "node.snapshot", %{"transcript_tail" => [],
          "session" => Map.merge(Map.take(s, ~w(id name role parent model thinking cwd)), %{"harness" => "jcode", "status" => "starting"})})
        {ok(%{"session" => sid}), launch(st, s, false)}
    end
  end

  defp apply_cmd("release", c, st) do
    sid = sid(c)
    case st.sessions[sid] do
      nil -> {err("release: unknown session #{inspect(sid)}"), st}
      s ->
        run = s["run"] || default_run(st)
        case release_fun(st.o).(sid, run) do
          r when r in [:ok, {:error, :not_found}] ->
            {ok(%{"session" => sid, "status" => "released", "run" => run}), update(st, sid, %{"status" => "released"})}
          other -> {err("release: #{inspect(other)}"), st}
        end
    end
  end

  defp apply_cmd("spawn", c, st) do
    sid = c["session"]
    cond do
      not is_binary(sid) or sid == "" -> {err("spawn: session required"), st}
      runtime_of(st, c["topic"] || sid) != "elixir" ->
        {err("spawn: topic #{c["topic"] || sid} runtime is #{runtime_of(st, c["topic"] || sid)}"), st}
      match?(%{"status" => s} when s in @live, st.sessions[sid]) -> {ok(%{"session" => sid, "dup" => true}), st}
      true ->
        # an explicit effort is a pick (thinking, or the spawn's effort); without one the planned level runs
        pick = blank_nil(c["thinking"]) || blank_nil(spawn_effort_arg(c))
        s =
          %{"id" => sid, "topic" => c["topic"] || sid, "role" => c["role"] || child_role(c), "name" => c["name"] || sid,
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
        s = put_new_blank(s, "model", planned_model(st, s))
        case spawn_effort(s, pick) do
          {:error, e} -> {err(e), st}
          {:ok, s} ->
            st = st |> put(s) |> ensure_root(s) |> save_first_bounds(s, c["bounds"])
            if s["model"],
              do: publish(st, s, "session.status", reject_nil(%{"model" => s["model"], "thinking" => s["thinking"]}))
            {ok(%{"session" => sid}), launch(st, s, true)}
        end
    end
  end

  defp apply_cmd(op, c, st) when op in ["rpc", "send"] do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    cid = c["cmd_id"] || c["id"]
    # C24/C26: a human abort carries who stopped the turn into the session's turn.ended
    r = if r["type"] == "abort" and r["send_now"] != true and c["actor"] in [nil, "human", "lili"],
          do: Map.put(r, "stopped_by", reject_nil(%{"by" => "lili", "via" => c["via"], "at" => System.os_time(:millisecond), "cmd" => cid})), else: r
    cond do
      is_map(r) and r["type"] in ["set_model", "set_thinking_level"] -> record_choice(st, c, r, &send_live(&1, &2, c, cid))
      message_starts?(st, sid(c), r, c) -> start_for_message(st, sid(c), r, c, cid)
      starting_hold?(st.sessions[sid(c)], r) -> hold_starting(st, r, c, cid)
      true -> send_live(st, r, c, cid)
    end
  end


  defp apply_cmd(op, c, st) when op in ["set_model", "set_thinking_level"] do
    r = Map.merge(c["args"] || %{}, Map.take(c, ~w(provider modelId model level))) |> Map.put("type", op)
    record_choice(st, c, r, fn st, r2 -> with_live(c, st, fn s -> run(st, fn -> rpc(st, s, r2) end) end) end)
  end

  defp apply_cmd("answer_ask", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(ask option text answers)))
    cls = get_in(a, ["ask_record", "irreversible_class"]) || a["irreversible_class"]
    cond do
      # D51/D71 (R27): only Lili answers access cards and approves actions
      # TS asks.ts:410 (#1/#3): standing grants come only from Lili's own tap: a grant_* option, or
      # any answer to an agent's grant proposal card
      grant_answer?(a) and not human_actor?(c) -> {err("refused: grant_needs_lili: only Lili creates standing grants"), st}
      # TS asks.ts:393 (#4): the manager answers for Lili only under a delegation (hub_approve checked
      # its bounds on core before sending; the command carries actor manager, via delegation)
      # option C: core's Tools.auto_access answers an access card inside the topic's approved project
      # roots as "auto (project root)" via project_root (only core sends it); it applies like Lili's Allow
      cls == "access" and project_root_auto?(a) and not grant_answer?(a) -> answer_ask(c, a, st)
      cls in ["access", "action"] and not human_actor?(c) and not delegated?(a) -> {err("refused: #{cls}_needs_lili"), st}
      # an action card answered with an option the Actions.Server does not know never reports success
      cls == "action" and (a["option"] || a["answer"]) != nil and to_string(a["option"] || a["answer"]) not in Polianka.Actions.Server.answer_options() ->
        {err("invalid_args: option must be one of #{Enum.join(Polianka.Actions.Server.answer_options(), ", ")}"), st}
      # a broker card's outcome reaches the session as the broker's one result message
      broker_card?(st, a["ask"]) -> {ok(%{"ask" => a["ask"], "broker" => true}), st}
      true -> answer_ask(c, a, st)
    end
  end

  # a broker card answered on core (PoliankaWeb.Actions.answer_ask): approve/deny on this edge's
  # broker; the ask id is the broker's idempotency key, so a resent command never runs twice
  defp apply_cmd("broker_answer", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(ask option approver)))
    case Polianka.Broker.Glue.answer(st.o[:broker] || Polianka.Broker, a["ask"], a["approver"] || "lili", a["option"]) do
      {:error, why} -> {err("broker_answer: #{inspect(why)}"), st}
      r -> {ok(%{"ask" => a["ask"], "result" => inspect(r)}), st}
    end
  end

  # complete_session (TS children.ts complete, D53): `when` "after_turn" on a working session marks it
  # `completing` (persisted) and stops at the turn end; "now" or idle stops at once. `children`
  # "complete" completes its live descendants first (parent_completed = this id).
  defp apply_cmd(op, c, st) when op in ["complete_session", "kill"] do
    sid = sid(c)
    a = c["args"] || %{}
    case st.sessions[sid] do
      nil -> {err("#{op}: unknown session #{inspect(sid)}"), st}
      %{"completing" => %{}} = s when op == "complete_session" ->
        {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "dup" => true}), st}
      s ->
        when_ = a["when"] || c["when"]
        {done, st} = if op == "complete_session" and (a["children"] || c["children"]) == "complete", do: complete_children(st, sid, when_, c), else: {[], st}
        comp = reject_nil(%{"outcome" => a["outcome"] || c["outcome"], "parent_completed" => a["parent_completed"], "quiet" => c["quiet"],
          "actor" => c["actor"], "via" => c["via"], "at" => now()})
        if op == "complete_session" and when_ == "after_turn" and s["status"] in @live and busy?(st, sid) do
          st = update(st, sid, %{"completing" => comp})
          if c["quiet"] != true, do: publish(st, s, "session.status", %{"status" => "working", "status_detail" => "completing after this turn"})
          me = self()
          m = mod(st)
          every = st.o[:restart_poll_ms] || 500
          deadline = System.monotonic_time(:millisecond) + (st.o[:restart_wait_ms] || 6 * 3_600_000)
          run(st, fn -> wait_idle(m, sid, every, deadline); send(me, {:finalize_complete, sid}) end)
          {ok(%{"session" => sid, "status" => s["status"], "pending" => true, "completed" => done}), st}
        else
          {status, st} = finalize_stop(st, op, s, comp, c["reason"])
          {ok(%{"session" => sid, "status" => status, "completed" => done ++ [sid]}), st}
        end
    end
  end

  # files a core tool wrote for this edge's checkout (hub_suggest: dev/suggestions/<id>.md);
  # relative paths only, kept under `root`
  defp apply_cmd("write_files", c, st) do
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
            with :ok <- File.mkdir_p(Path.dirname(dest)), :ok <- File.write(dest, f["text"]), do: {:cont, :ok}, else: (e -> {:halt, e})
          end)
        case r do
          :ok -> {ok(%{"written" => Enum.map(files, & &1["path"])}), st}
          {:error, e} -> {err("write_files: #{inspect(e)}"), st}
        end
    end
  end

  defp apply_cmd("resume", c, st) do
    sid = sid(c)
    s0 = st.sessions[sid]
    case s0 && runtime_of(st, s0["topic"]) do
      rt when rt not in [nil, "elixir"] -> {err("resume: topic #{s0["topic"]} runtime is #{rt}"), st}
      _ -> do_resume(sid, s0, st)
    end
  end

  # root.lock held for a topic whose TS root was stopped (Polianka.Adopt): the
  # heartbeat keeps TS roots and shadows from taking the topic back
  defp apply_cmd("hold_lock", c, st) do
    with t when is_binary(t) <- c["topic"], p when is_binary(p) <- c["path"], g when is_binary(g) <- c["gen"] do
      case Polianka.Adopt.Lock.beat(p, g) do
        :ok ->
          locks = Map.put(st.locks, t, %{"path" => p, "gen" => g})
          :ok = EdgeStore.kv_put(st.db, "locks", locks)
          {ok(%{"topic" => t, "gen" => g}), %{st | locks: locks}}
        {:error, why} -> {err("hold_lock: #{inspect(why)}"), st}
      end
    else
      _ -> {err("hold_lock: topic, path and gen required"), st}
    end
  end

  defp apply_cmd("drop_lock", c, st) do
    case st.locks[c["topic"]] do
      nil -> {ok(%{"topic" => c["topic"]}), st}
      %{"path" => p, "gen" => g} ->
        Polianka.Adopt.Lock.release(p, g)
        locks = Map.delete(st.locks, c["topic"])
        :ok = EdgeStore.kv_put(st.db, "locks", locks)
        {ok(%{"topic" => c["topic"]}), %{st | locks: locks}}
    end
  end

  # ---- pause / autonomy / delegate / presence (TS children.ts pause, root.ts cmdSetAutonomy, cmdPauseAll, cmdDelegate)

  # pause: the daemon stops (resume restarts it from its saved state); deliveries to it wait (host_wake
  # answers pending_resume while it is not live)
  defp apply_cmd("pause", c, st) do
    sid = sid(c) || get_in(c, ["args", "node"])
    case st.sessions[sid] do
      nil -> {err("pause: unknown session #{inspect(sid)}"), st}
      %{"status" => "paused"} -> {ok(%{"session" => sid, "status" => "paused", "dup" => true}), st}
      %{"status" => s} when s not in @live -> {err("pause: session #{sid} is #{s}"), st}
      _ ->
        st = pause_one(st, sid, c["reason"] || get_in(c, ["args", "reason"]) || "manual", c, %{})
        publish(st, st.sessions[sid], "control.applied", %{"cmd" => c["cmd_id"] || c["id"], "op" => "pause", "node" => sid, "affected" => [sid], "initiator" => c["actor"]})
        {ok(%{"session" => sid, "status" => "paused"}), st}
    end
  end

  # close_topic: the topic's manager is closed on purpose (never inferred from a TUI disconnect). Every live session
  # of the topic, children and manager, is queued to stop once its own turn, ask and connecting state have ended
  # (a turn is never cut). A child stops with its daemon reaped (what runs inside it dies: Lili's answer), is marked
  # paused with status_reason "manager_close" and gets a resume note. Reopening the manager resumes these children on
  # the current jcode build (start_resume/4). Watches stay armed: only complete and kill end them.
  defp apply_cmd("close_topic", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || get_in(st.sessions, [sid(c) || "", "topic"])

    now? = c["now"] == true or get_in(c, ["args", "now"]) == true

    if is_binary(topic) and now? do
      # the TUI was closed: nothing waits. Turns are interrupted, sessions stop, every run's processes are killed.
      ids = for s <- Map.values(st.sessions), s["topic"] == topic, s["status"] in @live, do: s["id"]
      ids = Enum.sort(ids)
      {st, shared} = close_now(st, ids)
      left = Enum.reduce(ids, 0, fn id, n -> n + length(Polianka.Jcode.Daemon.procs(run_of(st, st.sessions[id]))) end)
      {ok(%{"topic" => topic, "closed" => ids, "shared_runs" => shared, "left_procs" => left}), st}
    else
      if is_binary(topic) do
        ids = for s <- Map.values(st.sessions), s["topic"] == topic, s["status"] in @live, do: s["id"]
        ids = Enum.sort(ids)
        st = Enum.reduce(ids, st, &queue_close(&2, &1))
        {ok(%{"topic" => topic, "queued" => ids}), st}
      else
        {err("close_topic: topic required"), st}
      end
    end
  end

  defp apply_cmd("pause_all", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || get_in(st.sessions, [sid(c) || "", "topic"])
    resume? = get_in(c, ["args", "resume"]) == true or c["resume"] == true
    pa = get_in(st.autonomy, ["pause_all", topic || ""])
    cond do
      not is_binary(topic) -> {err("pause_all: topic required"), st}
      resume? and pa == nil -> {err("pause_all: no pause_all in effect"), st}
      resume? ->
        st = set_topic_autonomy(st, topic, pa["prev"], c, "pause all undone")
        st = %{st | autonomy: Map.update(st.autonomy, "pause_all", %{}, &Map.delete(&1, topic))}
        save_autonomy(st)
        {st, resumed} =
          Enum.reduce(pa["set"] || [], {st, []}, fn sid, {st, acc} ->
            case st.sessions[sid] do
              %{"status" => "paused", "paused_by_pause_all" => true} = s ->
                {_, st} = do_resume(sid, Map.delete(s, "paused_by_pause_all"), update(st, sid, %{"paused_by_pause_all" => false}))
                {st, [sid | acc]}
              _ -> {st, acc}
            end
          end)
        {ok(%{"topic" => topic, "resumed" => Enum.reverse(resumed)}), st}
      true ->
        set = for s <- Map.values(st.sessions), s["topic"] == topic, s["role"] not in ["manager", "root"], s["status"] in @live, do: s["id"]
        set = Enum.sort(set)
        prev = get_in(st.autonomy, ["topics", topic])
        st = Enum.reduce(set, st, &pause_one(&2, &1, "pause_all", c, %{"paused_by_pause_all" => true}))
        st = set_topic_autonomy(st, topic, "hold", c, "pause all")
        st = %{st | autonomy: Map.update(st.autonomy, "pause_all", %{topic => %{"set" => set, "prev" => prev}}, &Map.put(&1, topic, %{"set" => set, "prev" => prev}))}
        save_autonomy(st)
        publish(st, %{"id" => topic, "topic" => topic}, "control.applied", %{"cmd" => c["cmd_id"] || c["id"], "op" => "pause_all", "node" => nil, "affected" => set, "initiator" => c["actor"]})
        {ok(%{"topic" => topic, "affected" => set}), st}
    end
  end

  # autonomy hold | ask | assume | nil (inherit), per session (node) or per topic (node nil);
  # a held session's agent deliveries wait and go out when the hold ends
  defp apply_cmd("set_autonomy", c, st) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(level)))
    node = if Map.has_key?(a, "node"), do: a["node"], else: sid(c)
    lv = a["level"]
    cond do
      lv not in [nil, "hold", "ask", "assume"] -> {err("set_autonomy: level must be hold, ask, assume or null"), st}
      node == nil ->
        topic = c["topic"] || a["topic"]
        if is_binary(topic) do
          st = set_topic_autonomy(st, topic, lv, c, nil)
          for s <- Map.values(st.sessions), s["topic"] == topic do
            eff = effective_autonomy(st, s)
            safe_held(s["id"], eff == "hold")
            # C38: the board's autonomy column
            publish(st, s, "session.status", %{"autonomy_effective" => eff})
          end
          {ok(%{"topic" => topic, "level" => lv, "effective" => lv || "assume"}), flush_topic(st, topic)}
        else
          {err("set_autonomy: topic required for a topic level"), st}
        end
      st.sessions[node] == nil -> {err("set_autonomy: unknown session #{inspect(node)}"), st}
      true ->
        s = st.sessions[node]
        from = s["autonomy"]
        st = update(st, node, %{"autonomy" => lv})
        eff = effective_autonomy(st, st.sessions[node])
        safe_held(node, eff == "hold")
        publish(st, s, "session.status", %{"autonomy_effective" => eff})
        publish(st, s, "autonomy.changed", %{"node" => node, "scope" => "session", "from" => from, "to" => lv, "effective" => eff,
          "actor" => c["actor"], "via" => c["via"]})
        if lv == "hold", do: publish(st, s, "control.applied", %{"cmd" => c["cmd_id"] || c["id"], "op" => "hold", "node" => node, "affected" => [node], "initiator" => c["actor"]})
        {ok(%{"session" => node, "level" => lv, "effective" => eff}), flush_held(st, node)}
    end
  end

  # Lili's task for the topic manager (web "Ask manager"): a polianka delegate message that starts a turn
  defp apply_cmd("delegate", c, st) do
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
        publish(st, mgr, "input.received", reject_nil(%{"node" => mgr["id"], "kind" => "delegate", "actor" => c["actor"], "via" => c["via"],
          "text_excerpt" => String.slice(task, 0, 2048), "chars" => String.length(task), "cmd_id" => cid, "mode" => mode}))
        {r, st} = with_notes(st, mgr["id"], %{"type" => "prompt", "message" => text})
        deliver(st, mgr["id"], fn -> rpc(st, mgr, r, cid, c["actor"] || "human") end)
        {ok(%{"session" => mgr["id"], "mode" => mode}), st}
    end
  end

  # TS presence model (promptsrt.ts:89-104): a web ping marks Lili present for the topic's prompts
  # (prompts_rt presence_section reads presence_ping_at, fresh for 5 min)
  defp apply_cmd("presence_ping", c, st) do
    tid = c["topic"] || (c["args"] || %{})["topic"]
    with root when is_pid(root) <- st.roots[tid] do
      try do Polianka.Root.Server.put_view(root, %{"presence_ping_at" => System.os_time(:millisecond)}) catch :exit, _ -> :ok end
    end
    {ok(%{"state" => "present"}), st}
  end

  # TS /api/topics/{tid}/presence: forced present/away (until optional), auto clears; fed to the root prompt view
  defp apply_cmd("presence", c, st) do
    a = c["args"] || %{}
    tid = c["topic"] || a["topic"]
    forced = if a["state"] in ~w(present away), do: %{"state" => a["state"], "until" => a["until"]}, else: nil

    with root when is_pid(root) <- st.roots[tid] do
      try do Polianka.Root.Server.put_view(root, %{"presence" => %{"forced" => forced, "present" => a["state"] == "present"}}) catch :exit, _ -> :ok end
    end

    # X7: root.ts onPresenceFlip emits presence.changed (hub presence reducer, topic head pill)
    state = if forced, do: a["state"], else: "present"
    node = Enum.find(Map.values(st.sessions), &(&1["topic"] == tid and &1["role"] in ["manager", "root"])) || %{"id" => nil, "topic" => tid}
    cause = if forced, do: "forced", else: "auto"
    publish(st, node, "presence.changed", %{"node" => nil, "state" => state, "cause" => cause, "via" => c["via"] || "web", "forced" => forced,
      "why" => %{"by" => "rule", "rule" => "presence:#{cause}", "summary" => "#{state} (#{cause})", "evidence" => []}})

    {ok(%{"state" => a["state"] || "auto", "until" => a["until"]}), st}
  end

  # ---- access (TS accessrt.ts cmdSet): persist, rebuild the sandbox, restart at the next turn boundary
  defp apply_cmd("set_access", c, st) do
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
          else: set_access(st, sid, s, acc, widens != [], c)
    end
  end

  # G24 (accessrt.ts autoAdd, D56): polianka adds a path it created for the session to its writes,
  # visibly (a note on the path, session.access_changed via auto_add); nil text when already covered
  defp apply_cmd("auto_add", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    entry = a["entry"]
    note = a["note"] || "added by polianka"
    case st.sessions[sid] do
      nil -> {err("auto_add: unknown session #{inspect(sid)}"), st}
      %{"role" => r} when r in ["manager", "root"] -> {ok(%{"text" => nil}), st}
      s ->
        cur = s["access"] || %{}
        next = Polianka.Core.ToolHandler.Tools.merge_access(cur, %{"write" => [entry]})
        next = Map.update(next, "write_notes", %{entry => note}, &Map.put(&1 || %{}, entry, note))
        if PoliankaWeb.Actions.Access.widens(cur, next) == [] do
          {ok(%{"text" => nil}), st}
        else
          {r, st} = set_access(st, sid, s, next, true, Map.merge(c, %{"actor" => "polianka", "via" => "auto_add"}))
          restart = r["applies"] == "next_turn"
          {Map.put(r, "text", "Added #{entry} to your writes (#{note})#{if restart, do: "; it becomes writable when your session restarts at your next tool call", else: ""}."), st}
        end
    end
  end

  # standing grants (TS guard.grantCmd): create / revoke on this edge's broker grant projection
  defp apply_cmd("grant", c, st) do
    a = c["args"] || c
    path = st.o[:grants_path] || Polianka.Broker.Grants.path()
    case a["op"] do
      "create" ->
        cls = a["d12_class"] || a["class"]
        if is_binary(cls) and is_map(a["scope"] || %{}) do
          attrs = reject_nil(%{"class" => cls, "scope" => a["scope"] || %{}, "topic" => c["topic"], "session" => a["session"] || sid(c),
            "by" => if(c["actor"] in [nil, "human"], do: "human", else: c["actor"]), "via" => a["via"] || "web", "when" => a["when"],
            "expires_at" => a["expires_at"], "allows" => a["allows"] || a["note"], "note" => a["note"]})
          {ok(%{"grant" => Polianka.Broker.Glue.create_grant(attrs, path)}), st}
        else
          {err("grant: d12_class required"), st}
        end
      "revoke" ->
        gid = a["policy"] || a["grant"]
        if is_binary(gid), do: (Polianka.Broker.Glue.revoke_grant(gid, sid(c), c["topic"], path); {ok(%{"grant" => gid, "revoked" => true}), st}),
          else: {err("grant: policy id required"), st}
      op -> {err("grant: unknown op #{inspect(op)}"), st}
    end
  end

  # R39 (TS relaunch_root): Lili's Relaunch button. The manager restarts once its turn ends (or now
  # when idle or dead), an errored topic root is started again; the auto budget starts over.
  defp apply_cmd("relaunch_root", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"])
    case topic && manager_of(st, topic) do
      nil -> {err("relaunch_root: no manager session for topic #{inspect(topic)}"), st}
      s ->
        st = %{st | root_fails: Map.delete(st.root_fails, topic), roots: if(st.roots[topic] == :errored, do: Map.delete(st.roots, topic), else: st.roots)}
        st = Map.put(st, :mgr_relaunch, Map.delete(Map.get(st, :mgr_relaunch, %{}), topic))
        {applies, st} = relaunch_manager(st, s, "button")
        {ok(%{"topic" => topic, "session" => s["id"], "applies" => applies}), st}
    end
  end

  # relaunch_stale: sessions still on an old jcode build move to the current one once their run is quiet.
  # dry_run (default true) lists the plan of the last probe and changes nothing. The real run queues each
  # stale session (restart_when_idle/2 waits; access_restart/3 relaunches it and publishes build.changed).
  defp apply_cmd("relaunch_stale", c, st) do
    dry = get_in(c, ["args", "dry_run"]) != false and c["dry_run"] != false
    case st[:builds] do
      nil ->
        # no snapshot yet (just after a reload or start): probe now instead of waiting for the next tick
        {ok(%{"dry_run" => dry, "probed" => false, "sessions" => [], "note" => "no build probe yet, probing now; ask again in a few seconds"}), builds_watch(st)}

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
                acc_st = if waiting, do: acc_st, else: restart_when_idle(acc_st, sid)
                {acc_st, [Map.put(row, "action", "queued") | acc]}

              s["access_pending_restart"] == true -> {acc_st, [Map.put(row, "action", "skipped: restart already pending") | acc]}
              true ->
                acc_st = update(acc_st, sid, %{"access_pending_restart" => true, "restart_reason" => "stale_build", "access_now" => nil, "access_boundary" => nil})
                {restart_when_idle(acc_st, sid), [Map.put(row, "action", "queued") | acc]}
            end
          end)

        {ok(%{"dry_run" => false, "probed" => true, "current" => cur, "as_of" => st[:builds_at], "sessions" => Enum.reverse(out)}), st}
    end
  end

  # R38: web topic_settings (llm_ranking, auto_approve_starts, auto_relaunch); `from` makes it undoable
  # project_roots (option C): Lili's approved roots, validated here again and mirrored to the edge
  # projection Polianka.ProjectRoots.for_topic/1 reads (hub_worktree in a sibling repo)
  @topic_keys ~w(llm_ranking auto_approve_starts auto_relaunch project_roots)
  defp apply_cmd("topic_settings", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || (st.sessions[sid(c)] || %{})["topic"]
    patch = Map.take(get_in(c, ["args", "patch"]) || c["patch"] || %{}, @topic_keys)
    roots = patch["project_roots"]
    cond do
      not is_binary(topic) -> {err("topic_settings: topic required"), st}
      Map.has_key?(patch, "project_roots") and not (is_list(roots) and Enum.all?(roots, &(is_map(&1) and match?({:ok, _}, Polianka.ProjectRoots.validate(&1["path"]))))) ->
        {err("topic_settings: project_roots must be a list of {path, by, at} with valid absolute paths"), st}
      patch == %{} -> {err("topic_settings: patch needs one of #{Enum.join(@topic_keys, ", ")}"), st}
      true ->
        all = Map.get(st, :topic_settings, %{})
        cur = all[topic] || %{}
        from = Map.new(Map.keys(patch), &{&1, cur[&1]})
        all = Map.put(all, topic, Map.merge(cur, patch))
        :ok = EdgeStore.kv_put(st.db, "topic_settings", all)
        if is_list(roots), do: Polianka.ProjectRoots.record(topic, roots)
        st = Map.put(st, :topic_settings, all)
        publish(st, %{"id" => topic, "topic" => topic}, "topic.settings_changed",
          reject_nil(%{"patch" => patch, "from" => from, "actor" => c["actor"] || "human", "via" => c["via"]}))
        {ok(%{"topic" => topic, "settings" => all[topic]}), st}
    end
  end

  # R20: a session's mode (build/ops/studio/thread...) switched from the web
  defp apply_cmd("set_mode", c, st) do
    sid = sid(c)
    mode = get_in(c, ["args", "mode"]) || c["mode"]
    case st.sessions[sid] do
      nil -> {err("set_mode: unknown session #{inspect(sid)}"), st}
      _ when not is_binary(mode) or mode == "" -> {err("set_mode: mode required"), st}
      s ->
        st = update(st, sid, %{"mode" => mode})
        publish(st, s, "mode.changed", reject_nil(%{"node" => sid, "from" => s["mode"] || get_in(s, ["spawn", "mode"]), "to" => mode, "actor" => c["actor"], "via" => c["via"]}))
        from = s["mode"] || get_in(s, ["spawn", "mode"]) || "default"
        if live?(st, sid),
          do: mod(st).send_message(sid, "[polianka.mode] Mode changed: #{from} → #{mode}. Your access is unchanged: modes change prompts and workflow, not permissions.")
        {ok(%{"session" => sid, "mode" => mode}), st}
    end
  end

  # R8: web ledger edits (append / supersede / revert) become ledger.appended on the topic
  defp apply_cmd("ledger", c, st) do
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
        publish(st, %{"id" => c["node"] || topic, "topic" => topic}, "ledger.appended", payload)
        st = ledger_delta(st, topic, c["node"], payload)
        {ok(%{"topic" => topic, "ledger" => payload}), st}
    end
  end

  # G43: a reviewed result (Topic.Server result review) delivers the review text to the owner if live
  defp apply_cmd("review_result", c, st) do
    a = c["args"] || %{}
    sent = is_binary(a["deliver"]) and is_binary(a["owner"]) and live?(st, a["owner"]) and (mod(st).send_message(a["owner"], a["deliver"]); true)
    {ok(%{"result" => a["result"], "fact" => a["fact"], "delivered" => sent}), st}
  end

  # R40 (TS children.ts reopen): a completed/killed session restarts from its saved state; the
  # optional text reaches it as its next prompt once the daemon is up. A live session just gets the text.
  defp apply_cmd("reopen_session", c, st) do
    sid = sid(c)
    a = c["args"] || %{}
    text = a["text"] || c["text"]
    text = if is_binary(text) and String.trim(text) != "", do: text
    case st.sessions[sid] do
      nil -> {err("reopen_session: unknown session #{inspect(sid)}"), st}
      %{"status" => s0} = s when s0 in @live ->
        # still running yet ✔ in the core: record the reopen so the core clears complete
        publish(st, s, "session.reopened", reject_nil(%{"actor" => c["actor"] || "human", "via" => c["via"], "prev_status" => s0, "with_message" => text != nil}))
        if text, do: mod(st).send_message(sid, text)
        {ok(%{"session" => sid, "status" => s0, "dup" => true}), st}
      s ->
        case runtime_of(st, s["topic"]) do
          rt when rt not in [nil, "elixir"] -> {err("reopen_session: topic #{s["topic"]} runtime is #{rt}"), st}
          _ ->
            st = update(st, sid, %{"completing" => nil, "stopped_by" => nil})
            publish(st, s, "session.reopened", reject_nil(%{"actor" => c["actor"] || "human", "via" => c["via"], "prev_status" => s["status"], "with_message" => text != nil}))
            st = session_delta(st, s, "↺ #{s["name"] || sid} reopened")
            # a stop still running off the runtime: the message goes out with the resume (stop_done/2), not to the old process
            stopping = st.sessions[sid]["stopping"] == true
            {r, st} = do_resume(sid, st.sessions[sid], st, if(stopping, do: List.wrap(text), else: []))
            if text != nil and not stopping do
              m = mod(st)
              deadline = System.monotonic_time(:millisecond) + (st.o[:reopen_wait_ms] || 120_000)
              run(st, fn -> wait_up(m, sid, st.o[:restart_poll_ms] || 200, deadline) && m.send_message(sid, text) end)
            end
            {Map.put(r, "reopened", true), st}
        end
    end
  end

  # G45/C28 (TS resultsrt.ts requestReview): Lili asks a fresh reviewer session (another vendor's model
  # when possible) to check a result card; its report.json is handled when its turn ends (review_settled)
  defp apply_cmd("request_review", c, st) do
    a = c["args"] || %{}
    topic = c["topic"] || a["topic"] || get_in(st.sessions, [sid(c), "topic"])
    rows = results_of(st, topic)
    res = Enum.find(rows, &(is_map(&1) and &1["id"] == (a["result"] || c["result"])))
    root = topic_root(st, topic)
    cond do
      not is_binary(topic) -> {err("request_review: topic required"), st}
      res == nil -> {err("unknown_result"), st}
      true ->
        prod = st.sessions[res["node"]] || root || %{}
        ctx = %{producer_model: prod["model"], producer_name: prod["name"] || res["node"], producer_mode: prod["mode"] || prod["role"],
                thinking: prod["thinking"], model: a["model"], cands: st.o[:review_models] || [], focus: a["focus"], series: series_of(rows, res)}
        case Polianka.Review.Reviewer.request(res, ctx) do
          {:error, e} -> {err(e), st}
          {:ok, plan} ->
            rsid = "rv_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
            sp = plan.spawn
            {rep, st} = apply_cmd("spawn", %{"session" => rsid, "topic" => topic, "role" => "reviewer", "name" => sp["name"],
                                             "parent" => root && root["id"], "model" => plan.model, "spawn" => sp}, st)
            if rep["accepted"] do
              req_id = c["id"] || c["cmd_id"] || rsid
              st = update(st, rsid, %{"review" => %{"result" => res["id"], "req" => req_id, "attempts" => 0, "node" => res["node"]}})
              reqs = (res["review_requests"] || []) ++ [Map.merge(plan.request, %{"id" => req_id, "reviewer" => rsid, "at" => Polianka.Root.Text.iso(now())})]
              publish(st, %{"id" => res["node"], "topic" => topic}, "result.updated",
                      %{"result" => res["id"], "patch" => %{"review_requests" => reqs}, "takeaway" => "review requested for #{res["id"]} (#{plan.model})"})
              {ok(%{"session" => rsid, "model" => plan.model, "same_vendor" => plan.same_vendor}), st}
            else
              {rep, st}
            end
        end
    end
  end

  # B28 (TS actions.ts watch_ctl): Lili clears a tripped/hard-stopped watch guard or forces a check from the web
  defp apply_cmd("watch_ctl", c, st) do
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
  defp apply_cmd(op, c, st) when op in ["edit_doc", "doc_get", "revert_commit", "watch_ctl", "intent_resolve", "transcript_pull", "subagent_pull", "request_review"] do
    sid = get_in(c, ["args", "node"]) || sid(c)
    s = st.sessions[sid]
    topic = c["topic"] || (s || %{})["topic"]
    root_cwd = Enum.find_value(Map.values(st.sessions), fn r -> r["topic"] == topic and r["role"] in ["manager", "root"] && r["cwd"] end)
    m = mod(st)
    ctx = %{
      session: s, repo: st.o[:repo] || root_cwd || (s || %{})["cwd"],
      publish: fn sess, type, payload -> publish(st, sess, type, payload) end,
      send: fn id, text -> if live?(st, id), do: m.send_message(id, text) end,
      history: fn id ->
        if function_exported?(m, :call, 3), do: (case m.call(id, %{req: "get_history"}, 2_000) do
          {:ok, %{"messages" => ms}} -> {:ok, ms}
          {:ok, ms} when is_list(ms) -> {:ok, ms}
          {:ok, o} -> {:ok, List.wrap(o["history"] || o[:messages])}
          e -> e
        end), else: {:error, :unsupported}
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
  defp apply_cmd("studio_undo", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    case st.sessions[sid] do
      %{"cwd" => cwd} = s when is_binary(cwd) ->
        cond do
          not studio?(s) -> {err("refused: not a studio session"), st}
          s["studio_open"] != nil -> {err("refused: busy: the session is mid-turn; undo once the turn ends"), st}
          true ->
            case (try do Polianka.Studio.Turns.undo(cwd, sid, force: a["force"] == true) rescue e -> {:error, "git_failed", Exception.message(e)} end) do
              {:error, code, msg} -> {err("#{if code == "not_found", do: "invalid_args", else: "refused"}: #{code}: #{msg}"), st}
              {:ok, r} ->
                by = c["actor"] || "human"
                name = s["name"] || sid
                nf = length(r["restored"])
                publish(st, s, "studio.turn", %{"op" => "undone", "node" => sid, "n" => r["n"], "files" => r["files"], "restored" => r["restored"],
                  "commits_kept" => r["commits_kept"], "by" => by, "via" => c["via"], "takeaway" => "#{name}: turn #{r["n"]} undone (#{nf} file(s))"})
                msg = "[polianka.studio_undo] Lili undid your turn #{r["n"]}: #{Enum.join(r["restored"], ", ")} #{if nf == 1, do: "is", else: "are"} back to the text before it." <>
                  if(r["commits_kept"], do: " Your commit from that turn stays in history; the checkout now has the earlier text as uncommitted edits.", else: "") <> " Re-read before editing again."
                m = mod(st)
                if live?(st, sid), do: deliver(st, sid, fn -> m.send_message(sid, msg) end)
                {ok(Map.take(r, ["n", "commits_kept", "notes"]) |> Map.put("files", r["restored"])), st}
            end
        end
      _ -> {err("studio_undo: unknown session #{inspect(sid)}"), st}
    end
  end

  defp apply_cmd(op, _c, st), do: {err("unknown op #{inspect(op)}"), st}

  defp wait_up(m, sid, every, deadline) do
    cond do
      safe_info(m, sid) != nil -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(every); wait_up(m, sid, every, deadline)
    end
  end

  defp set_access(st, sid, s, acc, widened?, c) do
    acc = keep_cwd(acc, s["access"])
    live = s["status"] in @live
    added = Enum.uniq(((st.sessions[sid] || %{})["access_added"] || []) ++ access_added(s["access"], acc))
    st = update(st, sid, %{"access" => acc, "access_pending_restart" => live, "access_added" => if(live, do: added, else: [])})
    p = reject_nil(%{"node" => sid, "from" => s["access"], "access" => acc, "widened" => widened?, "actor" => c["actor"], "via" => c["via"], "applies" => if(live, do: "next_turn", else: "next_start")})
    publish(st, s, "session.access_changed", p)
    st = if live, do: restart_when_idle(st, sid), else: st
    {ok(%{"session" => sid, "access" => acc, "widened" => widened?, "applies" => p["applies"]}), st}
  end

  @doc false
  # what an access change adds, for the "access applied: …" notice: new write/data_write entries, commit, network
  def access_added(from, to) do
    w = fn a, k -> case (a || %{})[k] do l when is_list(l) -> l; x when is_binary(x) -> [x]; _ -> [] end end
    (for(k <- ["write", "data_write"], e <- w.(to, k) -- w.(from, k), do: if(k == "write", do: e, else: "#{e} (data)"))) ++
      (if (to || %{})["commit"] == true and (from || %{})["commit"] != true, do: ["commit"], else: []) ++
      (if (to || %{})["network"] in [true, "on"] and (from || %{})["network"] in [false, "off"], do: ["network"], else: [])
  end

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

  defp poll_start(server, sid, reply, deadline) do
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

  defp do_resume(sid, s0, st, extra \\ []) do
    if st.sessions[sid]["stopping"] == true do
      # its stop still runs off the runtime (finalize_stop): resume once stop_done/2 says it is done
      held = st.sessions[sid]["resume_pending"] || []
      {ok(%{"session" => sid, "pending" => true}), update(st, sid, %{"resume_pending" => held ++ extra})}
    else
      start_resume(sid, s0, st, extra)
    end
  end

  defp start_resume(sid, s0, st, extra) do
    # H3: messages held by an earlier failed launch go first, once
    {held, s0} = take_held(s0)
    extra = held ++ extra
    st = if held != [], do: update(st, sid, %{"pending_extra" => nil}), else: st

    case s0 do
      nil -> {err("resume: unknown session #{inspect(sid)}"), st}
      %{"cwd" => _} = s ->
        m = mod(st)
        start = start_fun(st.o)
        kick = kickoff?(s)
        run(st, fn ->
          # session setup (child home, policy, sandbox) is file work: it runs in the task, not the runtime
          opts = session_opts(st, s)
          r =
            case start.(with_prompt(opts, st, s)) do
              {:error, {:already_started, _}} -> m.resume(sid)
              r -> r
            end
          # C17: never ran a turn (TS kickoffFromCard): its task card is the first message again
          if kick, do: m.send_message(sid, Prompts.task_card(s["name"], s["spawn"]))
          Enum.each(extra, &m.send_message(sid, &1))
          r
        end)
        st = update(st, sid, %{"status" => "live"})
        publish(st, s, "session.resumed", %{"reason" => "resumed"})
        attached(st, st.sessions[sid])
        # a reopened or restarted manager brings its topic's children onto the current jcode build
        st = if s["role"] in ["manager", "root"], do: st |> resume_closed(s["topic"]) |> queue_topic_stale(s["topic"]), else: st
        {ok(%{"session" => sid}), st}
      s ->
        {ok(%{"session" => sid}), launch(update(st, sid, %{"status" => "starting"}), s, kickoff?(s), extra)}
    end
  end

  # H3: messages kept by a launch that failed
  defp take_held(%{"pending_extra" => [_ | _] = held} = s), do: {held, Map.delete(s, "pending_extra")}
  defp take_held(s), do: {[], s}

  # still starting (worktree, process, task card): hold the message until it is live, so the
  # task card stays the first prompt and nothing is sent to a process that is not there yet
  defp starting_hold?(%{"status" => "starting"}, r) when is_map(r), do: r["type"] != "abort"
  defp starting_hold?(_, _), do: false

  defp hold_starting(st, r, c, cid) do
    note_human(st, sid(c), r, c)
    {rn, st1} = with_notes(st, sid(c), r)
    s0 = st1.sessions[sid(c)]
    q = (s0["pending_rpc"] || []) ++ [%{"r" => rn, "cid" => cid, "actor" => c["actor"]}]
    st2 = update(st1, sid(c), %{"pending_rpc" => q})
    {ok(%{"session" => sid(c), "accepted" => true, "queued" => true}), human_control(input_events(st2, sid(c), r, c, cid, "starting"), sid(c), r, c)}
  end

  # TS children.ts:2694-2703: Lili's message to a hostless session whose host died (errored), that she
  # stopped (paused) or that finished before a restart (paused, settled) is the Retry: it starts the session and is its first message
  defp send_live(st, r, c, cid) do
    note_human(st, sid(c), r, c)
    {rn, st1} = with_notes(st, sid(c), with_prompt_refresh(st, sid(c), r))
    case with_live(c, st1, fn s -> deliver(st1, sid(c), fn -> rpc(st1, s, rn, cid, c["actor"]) end, on_fail: delivery_failed(st1, s, c, cid)) end) do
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
  defp busy_reply(reply, st, sid) do
    m = mod(st)
    # only a hint for the sender: never wait long on a busy session server inside the runtime call
    case quick_info(m, sid) do
      %{busy: why} when is_binary(why) ->
        name = get_in(st.sessions, [sid, "name"]) || sid
        Map.merge(reply, %{"queued" => true, "detail" => "queued: #{name} is busy (#{why})"})
      _ -> reply
    end
  end

  defp message_starts?(st, sid, r, c) do
    s = st.sessions[sid]
    is_map(s) and is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"]) and
      runtime_of(st, s["topic"]) in [nil, "elixir"] and
      ((s["status"] in ["failed", "paused"] and human_actor?(c)) or (s["status"] == "paused" and s["status_reason"] == "settled"))
  end

  defp start_for_message(st, sid, r, c, cid) do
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
  def work(server \\ __MODULE__, sid, rt) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:work, sid, rt})
    :ok
  end

  @doc "Turn-end signal from Session.Server (C29): closes an open studio turn."
  def turn_ended(server \\ __MODULE__, sid) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:turn_ended, sid})
    :ok
  end

  @doc """
  C29 (TS studiort.ts begin, children.ts tool_execution_start): before a studio session's first
  bash/write/edit of a turn. Returns `{:snap, cwd}` once per turn (the caller snapshots with
  `Polianka.Studio.Turns.begin/1` and reports it via `studio_opened/3` before the tool runs), else `:none`.
  """
  def studio_checkpoint(server \\ __MODULE__, sid) do
    if GenServer.whereis(server), do: GenServer.call(server, {:studio_checkpoint, sid}, 5_000), else: :none
  catch
    :exit, _ -> :none
  end

  @doc "The checkpoint snapshot taken for `studio_checkpoint/2`."
  def studio_opened(server \\ __MODULE__, sid, open) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:studio_opened, sid, open})
    :ok
  end

  defp studio_cwd(st, sid) do
    case st.sessions[sid] do
      %{"cwd" => cwd, "role" => r} = s when is_binary(cwd) and r not in ["root", "manager"] ->
        if studio?(s) and s["studio_open"] == nil and st.o[:studio] != false, do: cwd
      _ -> nil
    end
  end

  defp studio?(s), do: (s["mode"] || get_in(s, ["spawn", "mode"])) == "studio"

  @doc "Turn-start signal from Session.Server (C17): records `first_turn_at` once."
  def turn_started(server \\ __MODULE__, sid) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:turn_started, sid})
    :ok
  end

  @doc false
  # a session that never ran a turn gets its task card again on restart (TS children.ts retryStart / resume)
  def kickoff?(s), do: s["first_turn_at"] in [nil, ""] and (s["cost_usd"] || 0) == 0 and is_map(s["spawn"]) and s["spawn"]["task"] not in [nil, ""]

  # a session that does not answer within 250 ms counts as busy: its stop waits for the turn end (wait_idle)
  # instead of holding the runtime for the 5 s default
  defp busy?(st, sid), do: busy_why(st, sid) != nil

  # why the session counts as busy (named in the stale-build rows), nil when it is idle
  defp busy_why(st, sid) do
    case info_within(mod(st), sid, 250) do
      :timeout -> "no answer within 250 ms"
      %{status: s} when s in [:working, :waiting_ask, :connecting] -> Atom.to_string(s)
      _ -> nil
    end
  end

  defp info_within(m, id, ms) do
    if Code.ensure_loaded?(m) and function_exported?(m, :info, 2) do
      try do
        m.info(id, ms)
      catch
        :exit, {:timeout, _} -> :timeout
        _, _ -> nil
      end
    else
      safe_info(m, id)
    end
  end

  defp descendants(st, sid) do
    kids = for {_, s} <- st.sessions, s["parent"] == sid, do: s
    Enum.flat_map(Enum.sort_by(kids, & &1["id"]), &[&1 | descendants(st, &1["id"])])
  end

  defp complete_children(st, sid, when_, c) do
    Enum.reduce(descendants(st, sid), {[], st}, fn k, {done, st} ->
      if k["status"] in @live and not is_map(k["completing"]) do
        a = %{"when" => when_, "children" => "keep", "parent_completed" => sid}
        {r, st} = apply_cmd("complete_session", Map.merge(c, %{"session" => k["id"], "node" => k["id"], "args" => a}), st)
        {if(r["pending"], do: done, else: done ++ [k["id"]]), st}
      else
        {done, st}
      end
    end)
  end

  # the stop + registry side of a kill or completion
  defp finalize_stop(st, op, s, comp, reason) do
    sid = s["id"]
    {status, type, p} =
      if op == "kill",
        do: {"killed", "session.stopped", %{"reason" => reason || "killed"}},
        else: {"completed", "session.completed", Map.take(comp, ~w(outcome parent_completed))}
    st = update(st, sid, %{"status" => status, "completing" => nil, "stopping" => true})
    # quiet: core already recorded the lifecycle event (hub_kill / hub_session on core)
    if comp["quiet"] != true, do: publish(st, s, type, p)
    st = if op == "kill", do: st,
           else: session_delta(st, s, "✔ #{s["name"] || sid} complete" <> if(is_binary(comp["outcome"]) and comp["outcome"] != "", do: ": " <> String.slice(comp["outcome"], 0, 300), else: ""))
    # the session's watches end with it (unless registered with on_owner_end: keep)
    topic = s["topic"]
    run(st, fn -> if hub = Hosts.watches(topic), do: Polianka.Watches.owner_ended(hub, sid, status) end)
    # the stop (terminate writes the session to disk) and the tmp cleanup run off this process; stop_done/2 follows
    me = self()
    stop = stop_fun(st.o)
    run(st, fn ->
      try do
        stop.(sid)
        clean_tmp_after(st, s, op)
      after
        send(me, {:stop_done, sid})
      end
    end)
    {status, st}
  end

  # the stop of a killed or completed session is done: a resume (or reopen) that waited for it runs now
  defp stop_done(st, sid) do
    case st.sessions[sid] do
      %{"resume_pending" => extra} when is_list(extra) ->
        st = update(st, sid, %{"stopping" => nil, "resume_pending" => nil})
        {_, st} = do_resume(sid, st.sessions[sid], st, extra)
        st

      _ ->
        update(st, sid, %{"stopping" => nil})
    end
  end

  defp finalize_pending(st, sid) do
    case st.sessions[sid] do
      %{"completing" => %{} = comp, "status" => s0} = s when s0 in @live -> elem(finalize_stop(st, "complete_session", s, comp, nil), 1)
      _ -> st
    end
  end

  # ------------------------------------------------------------ pause / hold helpers

  # TS stopped_by: Lili's abort of a working session parks agent deliveries until she speaks again
  defp human_control(st, sid, r, c) do
    human? = c["actor"] in [nil, "human", "lili"]
    s = st.sessions[sid]
    send_now? = r["send_now"] == true
    case r["type"] do
      "abort" when human? and not send_now? ->
        if match?(%{status: :working}, safe_info(mod(st), sid)) do
          by = reject_nil(%{"by" => "lili", "via" => c["via"], "at" => System.os_time(:millisecond), "cmd" => c["cmd_id"] || c["id"]})
          publish(st, s, "control.applied", %{"cmd" => by["cmd"], "op" => "abort", "node" => sid, "affected" => [sid], "initiator" => c["actor"], "stopped_by" => by})
          update(st, sid, %{"stopped_by" => by})
        else
          st
        end
      t when human? and t in ["prompt", "follow_up", "steer", nil] ->
        if s["stopped_by"], do: flush_held(update(st, sid, %{"stopped_by" => nil}), sid), else: st
      _ -> st
    end
  end

  # Lili's prompt reaches the session's human-input gates before the send (hub_session, hub_delegate)
  defp note_human(st, sid, r, c) do
    m = mod(st)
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
  defp input_events(st, sid, r, c, cid, how \\ nil) do
    case input_publish(st, sid, r, c, cid, how) do
      nil -> st
      s -> input_book(st, s, r, cid)
    end
  end

  # input.received then input.delivered for one of Lili's messages (publish is non-blocking); nil otherwise
  defp input_publish(st, sid, r, c, cid, how) do
    s = st.sessions[sid]
    if s && r["type"] in ["prompt", "follow_up", "steer", nil] && is_binary(r["message"]) && c["actor"] in [nil, "human", "lili"] do
      base = reject_nil(%{"node" => sid, "cmd" => cid, "via" => c["via"]})
      received = Map.merge(base, %{"actor" => "human", "kind" => r["type"] || "prompt", "text" => r["message"]})
      delivered = Map.merge(base, %{"how" => how || if(held?(st, sid), do: "held", else: r["type"] || "prompt")})
      publish(st, s, "input.received", received)
      publish(st, s, "input.delivered", delivered)
      s
    end
  end

  # runtime-side bookkeeping for a delivered message: a manager's named-children notes, then the trace line
  defp input_book(st, s, r, cid) do
    if s["role"] in ["manager", "root"], do: note_named(st, s, r["message"])
    trace_to_topic(st, s, r, cid)
  end

  # TS root.ts:1166-1171 + traceToManager (root.ts:4542): Lili's direct message to a child also reaches the
  # topic manager as a muted, passive line `trace: Lili → <name> "<text>" [<ref>]`. It never wakes the
  # manager: the line is a next-turn note (add_note) and a transcript row (custom, custom_type polianka.trace
  # on the manager). Once per command: a replay with the same command id adds nothing.
  @trace_chars 200
  defp trace_to_topic(st, s, r, cid) do
    root = topic_root(st, s["topic"])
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
        pub = fn -> publish(st, root, "custom", row) end
        if is_function(st.o[:publish], 3) or st.o[:deliver] == :inline, do: pub.(), else: background(pub)
        st = add_note(st, root["id"], "trace", line)
        if key, do: update(st, root["id"], %{"trace_seen" => Enum.take((root["trace_seen"] || []) ++ [key], -200)}), else: st
    end
  end

  # the sender's own button and hub-written texts are not traced (TS isButtonPress); notes.ex hides the same prefixes
  defp trace_hidden?(t), do: String.starts_with?(t, ["[polianka", "Resume your task.", "rejected \""])

  # R2 (root.ts noteNamedSessions): Lili naming a live child in a manager message gets that child a passive note
  defp note_named(st, mgr, text) do
    gist = text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 140)
    for id <- named_children(st, mgr["topic"], mgr["id"], text),
        do: host_note(st, mod(st), id, ~s([polianka] Lili said to the manager, naming you: "#{gist}"), false)
  end

  @doc false
  def human_actor?(c), do: c["actor"] in ["human", "lili"]

  @doc "An answer that would create a standing grant (TS asks.ts:410)."
  def grant_answer?(a) do
    option = a["option"]
    gate = get_in(a, ["ask_record", "gate"]) || a["gate"]
    String.starts_with?(to_string(option || ""), "grant_") or (is_map(gate) and gate["proposal"] not in [nil, false] and option != nil)
  end

  defp project_root_auto?(a), do: a["actor"] == Polianka.ProjectRoots.auto_by() and a["via"] == "project_root"

  defp delegated?(a), do: a["actor"] == "manager" and a["via"] == "delegation"

  @doc false
  def named_children(st, topic, mgr_id, text) do
    for s <- Map.values(st.sessions), s["topic"] == topic, s["id"] != mgr_id, s["status"] in @live,
        is_binary(s["name"]), String.length(s["name"]) >= 4,
        Regex.match?(~r/(^|[^\w-])#{Regex.escape(s["name"])}($|[^\w-])/iu, text),
        do: s["id"]
  end

  defp pause_one(st, sid, reason, c, extra) do
    s = st.sessions[sid]
    stop_fun(st.o).(sid)
    st = update(st, sid, Map.merge(%{"status" => "paused", "status_reason" => reason}, extra))
    publish(st, s, "session.paused", %{"reason" => reason, "actor" => c["actor"], "via" => c["via"]})
    st
  end

  defp set_topic_autonomy(st, topic, lv, c, why) do
    from = get_in(st.autonomy, ["topics", topic])
    st = %{st | autonomy: Map.update(st.autonomy, "topics", %{topic => lv}, &Map.put(&1, topic, lv))}
    save_autonomy(st)
    p = %{"node" => nil, "scope" => "topic", "topic" => topic, "from" => from, "to" => lv, "effective" => lv || "assume", "actor" => c["actor"], "via" => c["via"]}
    p = if why, do: Map.put(p, "why", %{"summary" => why, "by" => "human"}), else: p
    publish(st, %{"id" => topic, "topic" => topic}, "autonomy.changed", p)
    st
  end

  defp save_autonomy(st), do: :ok = EdgeStore.kv_put(st.db, "autonomy", st.autonomy)

  @doc false
  def effective_autonomy(st, s), do: s["autonomy"] || get_in(st.autonomy, ["topics", s["topic"] || ""]) || "assume"

  # agent deliveries wait while Lili stopped the session or it is on hold
  defp held?(st, sid) do
    case st.sessions[sid] do
      nil -> false
      s -> is_map(s["stopped_by"]) or effective_autonomy(st, s) == "hold"
    end
  end

  defp hold_input(st, sid, text, wake?),
    do: update(st, sid, %{"held" => (st.sessions[sid]["held"] || []) ++ [%{"text" => text, "wake" => wake?}]})

  # the hold ended (or Lili spoke): held deliveries go out in order, one queued message each
  defp flush_held(st, sid) do
    s = st.sessions[sid]
    case s && s["held"] do
      [_ | _] = held ->
        if held?(st, sid) or not live?(st, sid) do
          st
        else
          m = mod(st)
          Enum.each(held, fn h -> deliver(st, sid, fn -> m.send_message(sid, h["text"]) end) end)
          update(st, sid, %{"held" => []})
        end
      _ -> st
    end
  end

  defp flush_topic(st, topic),
    do: Enum.reduce(for(s <- Map.values(st.sessions), s["topic"] == topic, do: s["id"]), st, &flush_held(&2, &1))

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

  defp restart_when_idle(st, sid) do
    me = self()
    m = mod(st)
    every = st.o[:restart_poll_ms] || 500
    s = st.sessions[sid]
    Logger.info("edge runtime: #{sid} access restart pending (now=#{inspect(s["access_now"])}, boundary=#{inspect(s["access_boundary"])}, api=#{boundary_api?(m)})")
    cond do
      # a stale-build relaunch waits until its run is quiet (run_quiet?/2), never on a tool boundary
      s["restart_reason"] in @stale_reasons ->
        build_every = st.o[:build_poll_ms] || 5_000
        wait = if s["restart_reason"] in ["topic_restart", "manager_close"], do: &wait_turns/3, else: &wait_quiet/3

        run(st, fn ->
          wait.(st, sid, build_every)
          Logger.info("edge runtime: #{sid} is idle, relaunching onto the current jcode build")
          send(me, {:access_restart, sid})
        end)
      s["access_boundary"] == true and boundary_api?(m) ->
        cap = st.o[:boundary_wait_ms] || 30 * 60_000
        run(st, fn ->
          r = try do m.at_tool_boundary(sid, {__MODULE__, :boundary_reached, [me, sid]}) catch k, e -> Logger.warning("edge runtime: #{sid} at_tool_boundary #{inspect(k)} #{inspect(e)}"); :now end
          Logger.info("edge runtime: #{sid} tool boundary: #{inspect(r)}")
          # a tool still running after the cap: fall back to waiting for idle, never cut it
          if r == :pending, do: Process.send_after(me, {:access_restart_idle, sid}, cap), else: send(me, {:access_boundary_hit, sid})
        end)
      s["access_now"] == true and not boundary_api?(m) ->
        run(st, fn -> send(me, {:access_restart, sid}) end)
      true ->
        run(st, fn -> wait_idle(m, sid, every, :infinity); send(me, {:access_restart, sid}) end)
    end
    if s["restart_reason"] in @stale_reasons, do: Map.update(st, :stale_waiters, MapSet.new([sid]), &MapSet.put(&1, sid)), else: st
  end

  defp boundary_api?(m), do: Code.ensure_loaded?(m) and function_exported?(m, :at_tool_boundary, 2)

  @doc false
  # the session reached a tool-call boundary with an access restart pending (an MFA it holds)
  def boundary_reached(rt, sid), do: send(rt, {:access_boundary_hit, sid})

  # at a tool boundary: relaunch unless background tasks run in the daemon (they would die with it)
  defp boundary_hit(st, sid) do
    me = self()
    m = mod(st)
    every = st.o[:restart_poll_ms] || 500
    if st.sessions[sid]["access_pending_restart"] == true do
      run(st, fn -> wait_no_background(m, sid, every); send(me, {:access_restart, sid}) end)
    end
    st
  end

  defp idle_fallback(st, sid) do
    me = self()
    m = mod(st)
    every = st.o[:restart_poll_ms] || 500
    if st.sessions[sid]["access_pending_restart"] == true do
      run(st, fn -> wait_idle(m, sid, every, :infinity); send(me, {:access_restart, sid}) end)
    end
    st
  end

  @doc false
  # true while the session's daemon runs a turn, waits on an ask, connects, or runs background tasks
  def busy_info?(%{status: s} = i), do: s in [:working, :waiting_ask, :connecting] or background?(i)
  def busy_info?(_), do: false
  defp background?(i), do: is_map_key(i, :background) and i.background not in [nil, []]

  defp wait_no_background(m, sid, every) do
    case safe_info(m, sid) do
      %{} = i -> if background?(i), do: (Process.sleep(every); wait_no_background(m, sid, every)), else: :ok
      _ -> :ok
    end
  end

  defp wait_idle(m, sid, every, deadline) do
    case safe_info(m, sid) do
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
  defp access_restart(st, sid, deadline \\ nil) do
    now = System.monotonic_time(:millisecond)
    deadline = deadline || now + (st.o[:starting_wait_ms] || 300_000)
    case st.sessions[sid] do
      %{"access_pending_restart" => true, "status" => "starting"} when now < deadline ->
        Process.send_after(self(), {:access_restart, sid, deadline}, st.o[:restart_poll_ms] || 500)
        st
      %{"access_pending_restart" => true, "restart_reason" => "manager_close", "status" => s0} when s0 in @live ->
        if turns_idle?(st, sid) do
          close_session(st, sid)
        else
          Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
          st
        end
      %{"access_pending_restart" => true, "restart_reason" => r, "status" => s0} = s when r in @stale_reasons and s0 in @live ->
        if relaunch_ready?(st, sid, r) do
          stale_restart(st, sid, s)
        else
          # a turn, ask, background task, child or swarm helper runs on the run: check again later
          Process.send_after(self(), {:access_restart, sid}, st.o[:build_poll_ms] || 5_000)
          st
        end
      %{"access_pending_restart" => true, "status" => s0} = s when s0 in @live ->
        opts = session_opts(st, s)
        Logger.info("edge runtime: #{sid} relaunching for its access (own daemon: #{own_daemon?(st, s, opts)}, run #{opts[:run]})")
        m0 = mod(st)
        if function_exported?(m0, :note_relaunch, 2), do: m0.note_relaunch(sid, "the access granted to you")
        stop_fun(st.o).(sid)
        # the sandbox is fixed when the daemon starts: a session with its own daemon gets a new one
        if own_daemon?(st, s, opts) do
          Polianka.Jcode.Daemon.note_lost(opts[:run], "its access changed")
          (st.o[:reap] || (&Polianka.Jcode.Daemon.reap/1)).(opts[:run])
        else
          if s["role"] in ["manager", "root"], do: replace_stale_daemon(st, s, opts)
        end
        st = update(st, sid, %{"access_pending_restart" => false, "access_now" => nil, "access_boundary" => nil})
        s = st.sessions[sid]
        start = start_fun(st.o)
        texts = s["after_restart"] || []
        st = update(st, sid, %{"after_restart" => []})
        m = mod(st)
        mgr? = s["role"] in ["manager", "root"]
        run(st, fn ->
          start.(with_prompt(opts, st, s)); Enum.each(texts, &m.send_message(sid, &1))
          if mgr?, do: hold_actions(s["topic"], false)
        end)
        added = s["access_added"] || []
        st = update(st, sid, %{"access_added" => []})
        publish(st, s, "sandbox.changed", reject_nil(%{"node" => sid, "access" => s["access"], "reason" => "access_changed",
          "access_pending" => false, "notice" => applied_notice(added),
          "profile" => opts[:sandbox] && inspect(opts[:sandbox], limit: 20)}))
        st
      # the relaunch did not happen (session gone meanwhile): release what was held for it
      s when is_map(s) ->
        Logger.info("edge runtime: #{sid} access restart skipped (pending #{inspect(s["access_pending_restart"])}, status #{inspect(s["status"])})")
        if s["role"] in ["manager", "root"], do: hold_actions(s["topic"], false)
        # never drop a grant notice: deliver what was held (the session queues it until it is up)
        texts = s["after_restart"] || []
        st = update(st, sid, %{"access_pending_restart" => false, "after_restart" => [], "restart_reason" => nil})
        m = mod(st)
        Enum.each(texts, fn t -> deliver(st, sid, fn -> m.send_message(sid, t) end) end)
        st
      _ -> st
    end
  end

  # Children of an adopted topic started before 21bd113 still run inside the manager's daemon
  # (the manager's read-only sandbox: no write path, no grant applies). Each root_watch tick moves
  # them to their own home and daemon: restart now (a cut turn is resumed by the relaunch note).
  # The probe (quick_info per child, up to 250 ms each) and the candidate scan (shared_runs per child, which
  # calls default_run) run in a task: inline, booting children were asked one after another in the runtime
  # (fifty children: 4 to 8 s stalls every tick), and a run13 sample put 3 s of tick inside default_run. The
  # moves are applied when the looks come back (apply_rehome_looks/2); one probe at a time (:rehome_probing).
  defp rehome_shared(st) do
    m = mod(st)
    t = System.monotonic_time(:millisecond)
    if is_integer(st[:rehome_probing]) and t - st[:rehome_probing] < 30_000 do
      st
    else
      me = self()
      run(st, fn ->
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

  defp probe_rehome(_m, []), do: []

  defp probe_rehome(m, cands) do
    Task.async_stream(cands, fn {id, shared} -> {id, shared, quick_info(m, id)} end,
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
        st = update(st, id, %{"access_pending_restart" => true, "access_now" => nil, "access_boundary" => nil})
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
  defp respec_live(st) do
    me = self()
    stale = st.o[:stale_fun] || (&Polianka.Jcode.Daemon.stale_sandbox/1)
    build = st.o[:respec_opts] || (&session_opts(st, &1))
    now = System.monotonic_time(:millisecond)
    seen = Process.get(:respec_seen, %{})
    every = st.o[:respec_every_ms] || 600_000
    cands =
      # a session still being launched (worktree, daemon boot) has no sandbox.json yet: not stale, just not up
      for s <- Map.values(st.sessions), s["status"] == "live", s["role"] not in ["manager", "root"],
          s["access_pending_restart"] != true, (t = Map.get(seen, s["id"])) == nil or now - t > every,
          do: s
    if cands != [] and Process.get(:respec_busy) == nil do
      ref = make_ref()
      Process.put(:respec_busy, ref)
      run(st, fn ->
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
  defp ghost_sweep(st) do
    now = System.monotonic_time(:millisecond)
    last = Process.get(:ghost_swept)
    every = st.o[:ghost_every_ms] || 60_000
    if st.o[:ghost_sweep] != false and (last == nil or now - last >= every) do
      Process.put(:ghost_swept, now)
      runs = for(s <- Map.values(st.sessions), s["status"] in @live, do: s["run"] || default_run(st)) |> Enum.uniq()
      if runs != [] do
        run(st, fn ->
          for r <- runs, is_binary(r) do
            try do
              if Polianka.Jcode.Daemon.ghost?(r), do: Polianka.Jcode.Daemon.kill_ghosts(r)
            catch _, _ -> :ok
            end
          end
        end)
      end
    end
    st
  end

  @doc false
  def shared_run?(run, mgr), do: is_binary(mgr["run"]) and Path.expand(run) == Path.expand(mgr["run"])

  # run dirs a child must not share: the edge default daemon, and its adopted manager's
  defp shared_runs(st, s) do
    case adopted_manager(st, s["topic"]) do
      %{"run" => r} -> [default_run(st), r]
      _ -> [default_run(st)]
    end
  end

  @doc false
  def hold_for_restart(st, sid, text) do
    s = st.sessions[sid]
    cond do
      not is_binary(text) or text == "" -> st
      s["access_pending_restart"] == true -> update(st, sid, %{"after_restart" => (s["after_restart"] || []) ++ [text]})
      live?(st, sid) -> m = mod(st); deliver(st, sid, fn -> m.send_message(sid, text) end); st
      true -> st
    end
  end

  # a child (adopted or native topic) runs its own daemon (child_home/2); managers share default_run
  # (a session with an explicit home and its own run dir owns it too: its grants need a new sandbox)
  defp own_daemon?(st, s, opts) do
    s["role"] not in ["manager", "root"] and is_binary(opts[:run]) and
      Path.expand(opts[:run]) not in Enum.map(shared_runs(st, s), &Path.expand/1)
  end

  defp child?(s), do: s["home"] == nil and s["role"] not in ["manager", "root"]

  # Root.Server routes answers it does not deliver itself (actions/access/recovery/sandbox asks) here
  defp root_handler(rt), do: {__MODULE__, :root_handler_send, [rt]}

  @doc false
  def root_handler_send(rt, {:handler, kind, ask, ans}), do: send(rt, {:root_handler, kind, ask, ans})

  defp apply_root_handler(st, kind, ask, ans) do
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
        {_, st} = apply_cmd("set_access", Map.merge(c, %{"internal" => true, "args" => %{"node" => sid, "access" => ask["access"]}}), st); st
      kind in [:recovery, :sandbox] and yes? and not live?(st, sid) ->
        {_, st} = apply_cmd("resume", c, st); st
      live?(st, sid) ->
        m = mod(st)
        text = Prompts.answer_text(Map.merge(ans, %{"ask" => ask["id"]}))
        deliver(st, sid, fn -> m.send_message(sid, text) end)
        st
      true -> st
    end
  end

  # Rule 3: Lili's first Start card of a topic carries the bounds it proposed; saved once as the
  # topic's project roots (as if she approved them in settings) while the topic has none
  defp save_first_bounds(st, s, bounds) when is_list(bounds) and bounds != [] do
    topic = s["topic"]
    cur = List.wrap((Map.get(st, :topic_settings, %{})[topic] || %{})["project_roots"])
    cur = if cur == [], do: List.wrap(Polianka.ProjectRoots.load(Polianka.ProjectRoots.path())[topic]), else: cur
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    list = Enum.reduce(bounds, [], fn p, acc -> case Polianka.ProjectRoots.add(acc, p, at) do {:ok, l} -> l; _ -> acc end end)

    if is_binary(topic) and Polianka.ProjectRoots.paths(%{"project_roots" => cur}) == [] and list != [] do
      {_, st} = apply_cmd("topic_settings", %{"topic" => topic, "actor" => "human", "via" => "start card",
                                              "args" => %{"patch" => %{"project_roots" => list}}}, st)
      st
    else
      st
    end
  end

  defp save_first_bounds(st, _s, _bounds), do: st

  # hub_propose_roots card: Lili's Approve saves the proposed roots to the topic settings (the same
  # topic_settings command the settings page sends); Reject leaves them; the manager gets one line
  defp roots_answered(st, sid, ask, ans, yes?) do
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
        {res, st} = apply_cmd("topic_settings", %{"topic" => topic, "actor" => "human", "via" => ans["via"] || "web",
                                                  "args" => %{"patch" => %{"project_roots" => list}}}, st)
        line = if res["accepted"] == true,
                 do: "Lili approved project roots: #{Enum.join(paths, ", ")}.",
                 else: "Saving the approved project roots failed: #{inspect(res)}"
        run(st, fn -> Polianka.Edge.Runtime.HostDeps.manager_line(sid, line) end)
        st
      yes? -> Logger.warning("edge runtime: project roots card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored"); st
      true ->
        run(st, fn -> Polianka.Edge.Runtime.HostDeps.manager_line(sid, "Lili rejected the proposed project roots (#{Enum.join(paths, ", ")}); they stay as they were.") end)
        st
    end
  end

  # hub_request_topic_access card: Lili's Allow records ONE topic grant (class access, no expiry, in
  # the Access panel until she revokes it). It bounds what the MANAGER may approve (a session's
  # request or job inside it is routed to the manager, Tools.check_topic); sessions get nothing
  # from it automatically, and no session is restarted. Deny: one line to the manager. Only Lili's
  # own answer counts (the manager cannot approve its own card).
  defp topic_grant_answered(st, sid, ask, ans, yes?) do
    topic = (st.sessions[sid] || %{})["topic"]
    proposed = get_in(ask, ["access", "proposed"]) || %{}
    lines = List.wrap(get_in(ask, ["access", "lines"]))
    human? = to_string(ans["actor"] || "human") in ["human", "lili"]
    cond do
      not is_binary(topic) -> Logger.warning("edge runtime: topic access answer without a topic (#{sid})"); st
      yes? and human? ->
        scope = %{"access" => proposed, "ask" => ask["id"], "topic" => topic}
        {res, st} = apply_cmd("grant", %{"topic" => topic, "session" => sid, "actor" => "human",
                                         "args" => %{"op" => "create", "class" => Polianka.TopicAccess.class(), "scope" => scope,
                                                     "via" => ans["via"] || "web", "when" => "topic", "note" => Enum.join(lines, ", ")}}, st)
        ok? = is_binary(res["grant"])
        line =
          if ok?,
            do: "Lili allowed topic-wide access (#{Enum.join(lines, ", ")}). Your manager may now approve session requests inside it; sessions get nothing automatically. Upload, publish and data_delete still need one card per action.",
            else: "Saving the topic access grant failed: #{inspect(res)}"
        run(st, fn -> Polianka.Edge.Runtime.HostDeps.manager_line(sid, line) end)
        st
      yes? -> Logger.warning("edge runtime: topic access card #{ask["id"]} answered by #{inspect(ans["actor"])}: ignored"); st
      true ->
        run(st, fn -> Polianka.Edge.Runtime.HostDeps.manager_line(sid, "Lili denied the topic access request (#{Enum.join(lines, ", ")}); the topic stays as it was.") end)
        st
    end
  end

  # hub_access_request card (accessrt.ts onAnswer): allow applies the proposed (or edited) access,
  # restarts the session's sandbox at the turn boundary and tells it after the restart; deny tells
  # it now. The manager gets one line either way.
  defp access_request_answered(st, sid, ask, ans, c) do
    m = mod(st)
    case Polianka.Core.ToolHandler.Tools.access_answer(ask, ans) do
      {:allow, next, stext, mtext} when is_map(next) ->
        st = update(st, sid, %{"after_restart" => (st.sessions[sid]["after_restart"] || []) ++ [stext], "access_now" => true, "access_boundary" => true})
        {_, st} = apply_cmd("set_access", Map.merge(c, %{"internal" => true, "args" => %{"node" => sid, "access" => next}}), st)
        st = if st.sessions[sid]["access_pending_restart"] == true, do: st, else: deliver_after_restart(st, sid)
        run(st, fn -> Polianka.Edge.Runtime.HostDeps.manager_line(sid, mtext) end)
        st
      {:allow, _, _, _} ->
        Logger.warning("edge runtime: access allow for #{sid} without a proposed access"); st
      {:deny, stext, mtext} ->
        if live?(st, sid), do: deliver(st, sid, fn -> m.send_message(sid, stext) end)
        run(st, fn -> Polianka.Edge.Runtime.HostDeps.manager_line(sid, mtext) end)
        st
    end
  end

  defp deliver_after_restart(st, sid) do
    case st.sessions[sid] && st.sessions[sid]["after_restart"] do
      [_ | _] = texts ->
        m = mod(st)
        Enum.each(texts, fn t -> deliver(st, sid, fn -> m.send_message(sid, t) end) end)
        update(st, sid, %{"after_restart" => []})
      _ -> st
    end
  end

  defp flush_pending_rpc(st, %{"pending_rpc" => [_ | _] = q} = s) do
    st = update(st, s["id"], %{"pending_rpc" => nil})
    s = st.sessions[s["id"]]
    Enum.each(q, fn p -> deliver(st, s["id"], fn -> rpc(st, s, p["r"], p["cid"], p["actor"]) end, on_fail: delivery_failed(st, s, %{}, p["cid"])) end)
    st
  end

  defp flush_pending_rpc(st, _), do: st

  defp blank_nil(v) when is_binary(v), do: (case String.trim(v) do "" -> nil; t -> t end)
  defp blank_nil(_), do: nil

  # ------------------------------------------------------------ spawn

  # worktree + start + task card, off the GenServer; result back as {:spawned, sid, attrs}
  defp launch(st, s, first?, extra \\ []) do
    {held, s} = take_held(s)
    extra = held ++ extra
    st = if held != [], do: update(st, s["id"], %{"pending_extra" => nil}), else: st
    {st, s} = settle_effort(st, s)
    me = self()
    o = st.o
    sid = s["id"]
    m = mod(st)
    root = st.roots[s["topic"]]
    kids = root_children(st, s["topic"])

    # session_opts/2 and topic_repo/3 touch the filesystem (home seeding, .git stats, sandbox
    # bounds on NFS): they run in the task, not in this process that every command goes through
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      attempt = fn ->
        try do
          opts0 = session_opts(st, s)
          repo = topic_repo(o, st, s)

          with {:ok, cwd} <- workdir(repo, st.root, s),
               :ok <- write_task_md(s, cwd, ledger_slice(root, kids, s), session_repo(repo, s)),
               opts = opts0 |> Keyword.put(:cwd, cwd) |> with_policy(st, Map.put(s, "cwd", cwd), cwd),
               {:ok, _} <- started(start_fun(o).(opts)) do
            {:ok, cwd}
          end
        rescue
          e -> {:error, Exception.message(e)}
        catch
          k, e -> {:error, "#{k}: #{inspect(e, limit: 10)}"}
        end
      end

      # several spawns at once (a restart, a burst of builds) can time out on a busy host (NFS worktree prep,
      # daemon start); a failed launch is retried on its own checkout before it is declared failed
      r =
        case launch_retry(sid, attempt, o[:launch_attempts] || 4, o[:launch_backoff_ms] || 5_000) do
          {:ok, cwd} ->
            try do
              # J46: a spawn's model/thinking (an adopted session: the ones the TS host ran it with)
              restore_model(st, m, sid, s, if(first?, do: "spawn", else: "replay"))
              # the task card is the first prompt: sent before the session goes live, so a message
              # that arrived while it was starting (queued, flushed on :spawned) lands after it
              if first? and is_map(s["spawn"]) and s["spawn"]["task"] not in [nil, ""],
                do: m.send_message(sid, Prompts.task_card(s["name"], s["spawn"]))
              Enum.each(extra, &m.send_message(sid, &1))
              send(me, {:spawned, sid, %{"cwd" => cwd, "status" => "live"}})
              :ok
            rescue
              e -> {:error, Exception.message(e)}
            catch
              k, e -> {:error, "#{k}: #{inspect(e, limit: 10)}"}
            end

          e -> e
        end

      with {:error, e} <- r do
        Logger.warning("edge runtime: spawn #{sid} failed: #{inspect(e)}")
        # H3: the messages that were to follow the launch are kept on the session, and go out with its next start
        held = if extra != [], do: %{"pending_extra" => extra}, else: %{}
        send(me, {:spawned, sid, Map.merge(%{"status" => "failed", "error" => inspect(e, limit: 10)}, held)})
      end
    end)

    st
  end

  defp launch_retry(sid, fun, attempts, backoff, n \\ 1) do
    case fun.() do
      {:error, e} when n < attempts ->
        wait = backoff * n
        Logger.warning("edge runtime: spawn #{sid} attempt #{n}/#{attempts} failed: #{inspect(e, limit: 10)}; retrying in #{wait} ms")
        Process.sleep(wait)
        launch_retry(sid, fun, attempts, backoff, n + 1)

      r ->
        r
    end
  end

  # TS children.ts: the task card lives in <cwd>/dev/sessions/<name>/task.md (<polianka_task>);
  # written once (a relaunch keeps a card Lili may have edited)
  @doc false
  def write_task_md(s, cwd, ledger \\ nil, repo \\ nil) do
    with true <- is_map(s["spawn"]) and s["role"] not in ["manager", "root"] and is_binary(s["name"]),
         folder = session_folder?(s, repo),
         path = if(folder, do: Path.join(cwd, "task.md"), else: task_md_path(s, cwd)),
         false <- Fs.exists?(path) do
      tree = tree_session?(s, repo)
      branch = if tree, do: "polianka/wt/#{s["topic"]}/#{Path.basename(cwd)}"
      Fs.mkdir_p!(Path.dirname(path))
      Fs.write!(path, Prompts.task_md(s["name"], s["spawn"], role: s["role"], cwd: cwd, branch: branch, repo: repo, scratch: if(folder, do: "."), ledger: ledger))
    end
    :ok
  rescue
    e -> Logger.warning("edge runtime: task.md for #{s["id"]}: #{Exception.message(e)}"); :ok
  end

  # TS children.ts spawn: the task-relevant ledger slice goes in task.md ("" / nil: none)
  defp ledger_slice(root, kids, s) when is_pid(root) and is_map(s) do
    with %{} = view <- Polianka.Root.Server.root_view(root, kids),
         t when t != "" <- Polianka.Root.PromptsRt.slice_for(view, s["id"], get_in(s, ["spawn", "task"])) do
      t
    else
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp ledger_slice(_, _, _), do: nil

  defp task_md_path(s, cwd), do: Path.join([cwd, "dev/sessions", s["name"] || s["id"], "task.md"])

  defp started({:ok, pid}), do: {:ok, pid}
  defp started({:error, {:already_started, pid}}), do: {:ok, pid}
  defp started(e), do: {:error, e}

  @doc false
  def workdir(o, root, s) do
    repo = session_repo(o, s)
    cond do
      is_binary(s["cwd"]) -> {:ok, s["cwd"]}
      # a build session gets its own tree of its repo: <repo>/dev/worktrees/<name> on polianka/wt/<topic>/<name>
      repo && tree_session?(s, repo) -> build_tree(o, repo, s)
      # research, audit and review sessions get no tree: they work in their folder <repo>/dev/sessions/<name>
      repo && s["role"] not in ["manager", "root"] ->
        d = Path.join([repo, "dev/sessions", s["name"] || s["id"]])
        Fs.mkdir_p!(d)
        {:ok, d}
      repo -> {:ok, repo}
      o[:cwd] -> {:ok, o[:cwd]}
      true ->
        d = Path.join([root, "work", s["id"]])
        Fs.mkdir_p!(d)
        {:ok, d}
    end
  end

  # the repo a session works in: the one its spawn named, else the topic's
  defp session_repo(o, s) do
    case s["repo"] || get_in(s, ["spawn", "repo"]) do
      r when is_binary(r) and r != "" -> r
      _ -> o[:repo]
    end
  end

  # build sessions get a tree of their repo (rule 3); manager and root read the checkout; the rest have no tree
  defp tree_session?(s, repo) do
    is_binary(repo) and s["role"] not in ["manager", "root"] and not is_binary(s["cwd"]) and
      (s["mode"] || get_in(s, ["spawn", "mode"])) == "build"
  end

  defp session_folder?(s, repo) do
    is_binary(repo) and s["role"] not in ["manager", "root"] and not is_binary(s["cwd"]) and
      not tree_session?(s, repo)
  end

  defp build_tree(o, repo, s) do
    dir = Path.join(repo, "dev/worktrees")
    name = tree_name(dir, s)
    dest = Path.join(dir, name)
    branch = "polianka/wt/#{s["topic"]}/#{name}"
    made =
      cond do
        # a launch that failed after its worktree was made (the cwd was never saved) is retried on the
        # same checkout, not refused with :dest_exists
        File.exists?(Path.join(dest, ".git")) -> {:ok, dest}
        true ->
          case o[:worktree] do
            f when is_function(f, 3) -> f.(repo, dest, branch)
            nil -> worktree(repo, dest, branch)
          end
      end
    with {:ok, p} <- made do
      Polianka.Worktrees.Git.write_owner(p, s["id"], s["topic"])
      {:ok, p}
    end
  end

  # a tree is named after its session when that is a slug and no other session owns the name; else the id
  defp tree_name(dir, s) do
    name = s["name"]
    if is_binary(name) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, name) and
         Polianka.Worktrees.Git.owner(Path.join(dir, name)) in [nil, s["id"]],
       do: name,
       else: s["id"]
  end

  defp worktree(repo, dest, branch) do
    case Polianka.Worktrees.spawn(repo, dest, branch, owner: Process.whereis(__MODULE__) || self(), timeout: 180_000) do
      {:ok, %{path: p}} -> {:ok, p}
      {:pending, h} ->
        case Polianka.Worktrees.await(repo, h, 300_000) do
          {:ok, %{path: p}} -> {:ok, p}
          {:ok, _} -> {:ok, dest}
          e -> e
        end
      e -> e
    end
  end

  defp session_opts(st, s) do
    o = st.o
    # test seam: a slow session setup (folder, policy, sandbox) stands in for slow file work
    if f = o[:session_prep], do: f.(s)
    # a child of an adopted (TS-started) topic gets its own jcode home under the
    # manager's (like TS: <root home>/sessions/polianka/<sid>/jcode/home) seeded with the
    # manager's provider login, and its own daemon, so its own sandbox and access apply.
    # (Sharing the manager's daemon gave every worker the manager's read-only sandbox.)
    mgr = if s["home"] == nil and s["role"] not in ["manager", "root"], do: adopted_manager(st, s["topic"])
    {home, run} =
      cond do
        s["home"] -> {s["home"], s["run"] || default_run(st)}
        mgr -> child_home(mgr, s)
        child?(s) -> child_home(%{"home" => edge_home(st)}, s)
        true -> {o[:home] || Path.join(st.root, "home"), s["run"] || default_run(st)}
      end
    Fs.mkdir_p!(home)
    s = if mgr && s["cwd"] == nil && is_binary(mgr["cwd"]), do: Map.put(s, "cwd", mgr["cwd"]), else: s
    base = [
      id: s["id"], topic: s["topic"], role: s["role"], home: home,
      run: run, jcode_bin: o[:jcode_bin],
      cwd: s["cwd"], adopted: if(s["adopted"], do: true)
    ]
    base = if s["cwd"], do: with_policy(base, st, s, s["cwd"], false), else: base
    troot = sbx_root(mgr, s)
    base = if s["cwd"], do: Keyword.put(base, :sandbox, sandbox(o, s, base, troot)), else: base
    Keyword.merge(base, o[:session_opts] || []) |> Enum.reject(fn {_, v} -> v == nil end)
  end

  @doc """
  Home and run dir of a child of an adopted topic: `<manager home>/sessions/polianka/<sid>/jcode/home`
  seeded from the manager's home (login symlinks, config.toml), and a short run dir in tmp.
  A child that already ran inside the manager's home (state file there) is moved: its state file
  and jcode session files are copied over, so it keeps its jcode session.
  """
  def child_home(mgr, s) do
    home = child_home_path(mgr["home"], s)
    Fs.mkdir_p!(home)
    seed_home(mgr["home"], home)
    pin_effort(home, launch_effort(s))
    move_shared_state(mgr["home"], home, s["id"])
    {home, short_run(home)}
  end

  # the wire effort of a session: its stored level for its model (Effort.resolve), as jcode names it. Never nil.
  @doc false
  def launch_effort(s, model \\ nil), do: s["thinking"] |> then(&Effort.resolve(&1, model || s["model"])) |> elem(0) |> Effort.wire()

  # once per runtime root (marker file): a stored low or none came from jcode's own Opus 5.5 default leaking into the
  # session row, not from a pick, so it is replaced by the planned effort. Picks after the marker are kept.
  defp migrate_legacy_effort(st) do
    marker = Path.join(st.root, "effort_migration_v1")
    if File.exists?(marker) do
      st
    else
      legacy = for({_, s} <- st.sessions, s["thinking"] in ["low", "none"], do: s)
      st =
        Enum.reduce(legacy, st, fn s, st ->
          level = Effort.planned(s["model"] || "")
          Logger.warning("edge runtime: #{s["id"]} stored thinking #{s["thinking"]} replaced by #{level} (legacy leak, once)")
          publish(st, s, "session.status", %{"thinking" => level})
          update(st, s["id"], %{"thinking" => level})
        end)
      File.mkdir_p!(st.root)
      File.write!(marker, "effort_migration_v1\n")
      st
    end
  end

  # once per runtime root (marker effort_migration_v2): a stored off from before the fix may belong to an always-on
  # model (jcode runs it as low), so the off sessions of the first boot after the fix get their planned effort at replay.
  # Offs picked after the marker are kept.
  defp off_once_ids(st) do
    marker = Path.join(st.root, "effort_migration_v2")
    if File.exists?(marker) do
      MapSet.new()
    else
      File.mkdir_p!(st.root)
      File.write!(marker, "effort_migration_v2\n")
      for({id, %{"thinking" => "off"}} <- st.sessions, into: MapSet.new(), do: id)
    end
  end

  # the stored effort is always a real level for its model: a missing, swarm, none or off-on-always-on value is
  # replaced by the planned one (logged, stored and published), never sent as low or left unset
  defp settle_effort(st, s) do
    case Effort.resolve(s["thinking"], s["model"]) do
      {_, nil} ->
        {st, s}

      {level, reason} ->
        Logger.warning("edge runtime: #{s["id"]} thinking #{inspect(s["thinking"])} on #{s["model"]} replaced by #{level} (#{reason})")
        st = if st.sessions[s["id"]], do: update(st, s["id"], %{"thinking" => level}), else: st
        publish(st, s, "session.status", %{"thinking" => level})
        {st, Map.put(s, "thinking", level)}
    end
  end


  defp spawn_effort_arg(%{"spawn" => %{"effort" => e}}), do: e
  defp spawn_effort_arg(_), do: nil

  # a spawn's effort: the picked level when valid for its model, else the planned level (never low by default)
  defp spawn_effort(s, nil), do: {:ok, Map.put(s, "thinking", Effort.planned(s["model"]))}
  defp spawn_effort(s, pick) do
    case Effort.resolve(pick, s["model"]) do
      {level, nil} -> {:ok, Map.put(s, "thinking", level)}
      {_, :off_always_on} -> {:error, "thinking not applied: off is not available on #{s["model"]}"}
      {_, _} -> {:error, "spawn: #{inspect(pick)} is not a thinking level (#{Enum.join(Effort.levels(), ", ")})"}
    end
  end

  # a child's config.toml is a copy of the manager's, and jcode starts on its frozen `anthropic_reasoning_effort`
  # (often low) until the planned effort arrives: the copy takes the planned one. A symlink is replaced by a copy,
  # the manager's file is never written, and a config without an effort line is copied as it is.
  @doc false
  def pin_effort(_home, nil), do: :ok

  def pin_effort(home, level) do
    path = Path.join(home, "config.toml")

    with {:ok, bin} <- Fs.read(path),
         true <- Regex.match?(~r/^\s*anthropic_reasoning_effort\s*=/m, bin),
         new = Regex.replace(~r/^(\s*anthropic_reasoning_effort\s*=\s*)"[^"]*"/m, bin, "\\1\"#{level}\""),
         true <- new != bin do
      if match?({:ok, _}, File.read_link(path)), do: File.rm!(path)
      File.write!(path, new)
    end

    :ok
  end

  @doc false
  def short_run(home),
    do: Path.join([System.tmp_dir!(), "pe-edge", :crypto.hash(:sha256, home) |> Base.encode16(case: :lower) |> binary_part(0, 12)])

  @doc false
  def seed_home(from, to) do
    for n <- ["auth.json", "openai-auth.json", "config.toml"] do
      src = Path.join(from, n)
      dst = Path.join(to, n)
      cond do
        Fs.exists?(dst) or match?({:ok, _}, Fs.read_link(dst)) -> :ok
        match?({:ok, _}, Fs.read_link(src)) -> {:ok, target} = Fs.read_link(src); File.ln_s(Path.expand(target, from), dst)
        n == "config.toml" and Fs.regular?(src) -> File.cp(src, dst)
        Fs.regular?(src) -> File.ln_s(src, dst)
        true -> :ok
      end
    end
    :ok
  end

  defp move_shared_state(from, to, id) do
    old = Path.join(from, "polianka-session.#{id}.json")
    new = Path.join(to, "polianka-session.#{id}.json")
    with false <- Fs.exists?(new), {:ok, bin} <- Fs.read(old), {:ok, %{"jsid" => jsid}} when is_binary(jsid) <- JSON.decode(bin) do
      Fs.mkdir_p!(Path.join(to, "sessions"))
      for f <- Path.wildcard(Path.join([from, "sessions", jsid <> "*"])), do: File.cp(f, Path.join([to, "sessions", Path.basename(f)]))
      File.write!(new, bin)
      File.rename(old, old <> ".moved")
    end
    :ok
  end

  # the daemon's sandbox (config :polianka, :sandbox): its access, the worktree as repo;
  # a manager without an access spec writes nothing (like its policy)
  # an adopted topic's workers get worktrees of the manager's checkout (TS does the same)
  defp topic_repo(o, st, s) do
    case !o[:repo] && s["role"] not in ["manager", "root"] && adopted_manager(st, s["topic"]) do
      %{"cwd" => cwd} when is_binary(cwd) -> if File.dir?(Path.join(cwd, ".git")), do: Keyword.put(o, :repo, cwd), else: o
      _ -> o
    end
  end

  defp edge_home(st), do: st.o[:home] || Path.join(st.root, "home")

  # a session's jcode home without side effects (child_home/2 creates and seeds it)
  defp home_of(st, s) do
    mgr = if child?(s), do: adopted_manager(st, s["topic"])
    cond do
      s["home"] -> s["home"]
      mgr -> child_home_path(mgr["home"], s)
      child?(s) -> child_home_path(edge_home(st), s)
      true -> edge_home(st)
    end
  end

  defp swarm?(st, sid) do
    s = st.sessions[sid]
    Polianka.Session.Server.live_swarm?(%{home: home_of(st, s), jsid: s["jsid"]})
  end

  # a stale-build relaunch waits until no session on its run is busy, no child process runs in the run
  # dir and no swarm helper runs: a turn, ask, background task, child or helper is never cut
  defp run_quiet?(st, sid) do
    case st.sessions[sid] do
      %{} = s ->
        dir = run_of(st, s)
        peers = for {p, ps} <- st.sessions, ps["status"] in @live, run_of(st, ps) == dir, do: p
        not Enum.any?(peers, &busy?(st, &1)) and Polianka.Jcode.Builds.blocking_procs(dir) == [] and
          not Enum.any?(peers, &swarm?(st, &1))

      _ ->
        true
    end
  end

  # A session queued for a stale-build relaunch keeps access_pending_restart/restart_reason in its saved state, but
  # the task that waits for its run lives only as long as the runtime process. After a restart or a reload that
  # replaced the process, the flags remain with no waiter, so every tick queues a waiter for each such session.
  defp rearm_stale(st) do
    pending =
      for {sid, s} <- st.sessions,
          s["status"] in @live and s["access_pending_restart"] == true and s["restart_reason"] in @stale_reasons,
          do: sid

    waiters = MapSet.intersection(Map.get(st, :stale_waiters, MapSet.new()), MapSet.new(pending))
    st = Map.put(st, :stale_waiters, waiters)

    Enum.reduce(pending, st, fn sid, acc ->
      if MapSet.member?(waiters, sid) do
        acc
      else
        Logger.info("edge runtime: #{sid} was queued for a stale build with no waiter, queueing one")
        restart_when_idle(acc, sid)
      end
    end)
  end

  defp wait_quiet(st, sid, every) do
    if run_quiet?(st, sid), do: :ok, else: (Process.sleep(every); wait_quiet(st, sid, every))
  end

  # queue one live session of a closing topic: it stops when its run's turns are over
  defp queue_close(st, sid) do
    s = st.sessions[sid]
    pending = s["access_pending_restart"] == true
    st = update(st, sid, %{"access_pending_restart" => true, "restart_reason" => "manager_close", "access_now" => nil, "access_boundary" => nil})
    # a waiter of an earlier stale-build queue is reused (access_restart looks at the reason when it fires)
    if pending and MapSet.member?(Map.get(st, :stale_waiters, MapSet.new()), sid), do: st, else: restart_when_idle(st, sid)
  end

  # The turn is over: stop the session (and, for a child, the other sessions of this topic on its run) so a resume
  # starts it fresh. The run's daemon is reaped when every live session on it belongs to this closing set, so its
  # background tasks, swarm helpers and leftover processes end and the resume lands on the current jcode build. A run
  # shared with another topic's session, or with the manager, is only left (no reap, nobody else is cut).
  defp close_session(st, sid) do
    s = st.sessions[sid]
    mgr? = s["role"] in ["manager", "root"]
    opts = session_opts(st, s)
    dir = opts[:run]
    peers = for {p, ps} <- st.sessions, ps["status"] in @live, run_of(st, ps) == dir, do: p
    mine = if mgr?, do: [sid], else: Enum.filter(peers, &(st.sessions[&1]["topic"] == s["topic"] and st.sessions[&1]["role"] not in ["manager", "root"]))
    close_group(st, Enum.uniq([sid | mine]), dir, peers, mgr?)
  end

  # TUI closed: every live session of the topic stops now (a running turn is interrupted: the session's terminate
  # leaves its interrupted note), grouped by run. A run is reaped when no session of another topic lives on it; a
  # run shared with another topic is only left and reported back. Returns {st, shared_run_dirs}.
  defp close_now(st, ids) do
    ids
    |> Enum.group_by(fn sid -> run_of(st, st.sessions[sid]) end)
    |> Enum.sort()
    |> Enum.reduce({st, []}, fn {dir, mine}, {acc, shared} ->
      peers = for {p, ps} <- acc.sessions, ps["status"] in @live, run_of(acc, ps) == dir, do: p
      st2 = close_group(acc, mine, dir, peers, false)
      {st2, if(Enum.all?(peers, &(&1 in mine)), do: shared, else: [dir | shared])}
    end)
  end

  defp close_group(st, mine, dir, peers, stale_only_mgr?) do
    s = st.sessions[hd(mine)]
    opts = session_opts(st, s)
    m = mod(st)
    Logger.info("edge runtime: closing #{length(mine)} session(s) of topic #{s["topic"]} (run #{dir})")

    # what runs in the daemon is written down first: the resume note names each process the reap ends
    if Enum.all?(peers, &(&1 in mine)), do: Polianka.Jcode.Daemon.note_lost(dir, "its manager closed")

    Enum.each(mine, fn p ->
      if function_exported?(m, :note_relaunch, 2), do: m.note_relaunch(p, "its manager closed")
      stop_fun(st.o).(p)
    end)

    cond do
      stale_only_mgr? ->
        # a manager closed on purpose (queued): like a manager relaunch, the daemon goes only when it runs an old build
        replace_stale_daemon(st, s, opts)

      Enum.all?(peers, &(&1 in mine)) ->
        (st.o[:reap] || (&Polianka.Jcode.Daemon.reap/1)).(dir)

      true ->
        :ok
    end

    Enum.reduce(mine, st, fn p, acc ->
      ps = acc.sessions[p]
      held = (ps["pending_extra"] || []) ++ (ps["after_restart"] || [])
      acc = update(acc, p, %{"status" => "paused", "status_reason" => "manager_close", "access_pending_restart" => false, "restart_reason" => nil,
        "access_now" => nil, "access_boundary" => nil, "after_restart" => [], "pending_extra" => if(held == [], do: nil, else: held)})
      publish(acc, ps, "session.paused", %{"reason" => "manager_close", "actor" => "system", "via" => "close_topic"})
      acc
    end)
  end

  # The manager reopened: children paused by its close come back one after another (a gap apart, and the launch
  # gate caps the daemon boots), and children whose close was still waiting on a turn stay running.
  defp resume_closed(st, topic) do
    gap = st.o[:close_resume_gap_ms] || 300
    st = Enum.reduce(for(s <- Map.values(st.sessions), s["topic"] == topic, s["status"] in @live, s["restart_reason"] == "manager_close", do: s["id"]), st, fn sid, acc ->
      update(acc, sid, %{"access_pending_restart" => false, "restart_reason" => nil})
    end)

    ids = for s <- Map.values(st.sessions), s["topic"] == topic, s["status"] == "paused", s["status_reason"] == "manager_close", do: s["id"]

    ids |> Enum.sort() |> Enum.with_index() |> Enum.each(fn {sid, i} ->
      if i == 0 and gap == 0, do: send(self(), {:resume_closed, sid}), else: Process.send_after(self(), {:resume_closed, sid}, i * gap)
    end)

    st
  end

  defp relaunch_ready?(st, sid, r) when r in ["topic_restart", "manager_close"], do: turns_idle?(st, sid)
  defp relaunch_ready?(st, sid, _), do: run_quiet?(st, sid)

  # no session on the run is mid-turn, asking or connecting. Background tasks, swarm helpers and leftover child
  # processes do not count: the relaunch stops the daemon they run in (a topic restart never waits on them).
  defp turns_idle?(st, sid) do
    case st.sessions[sid] do
      %{} = s ->
        dir = run_of(st, s)
        peers = for {p, ps} <- st.sessions, ps["status"] in @live, run_of(st, ps) == dir, do: p
        not Enum.any?(peers, &busy?(st, &1))

      _ ->
        true
    end
  end

  defp wait_turns(st, sid, every) do
    if turns_idle?(st, sid), do: :ok, else: (Process.sleep(every); wait_turns(st, sid, every))
  end

  # The topic's manager restarted or was reopened: every child of the topic still on an old jcode build is queued
  # like relaunch_stale, with no force. It moves once its own turn, ask and connecting state have ended (a turn is
  # never cut), and the relaunch notes the loss for the model and keeps its queued messages (stale_start/5).
  # Before the first build probe the topic is remembered and queued when the probe arrives.
  defp queue_topic_stale(st, topic) when is_binary(topic) do
    case st[:builds] do
      %{rows: rows} ->
        Enum.reduce(rows, st, fn row, acc ->
          sid = row["session"]
          s = acc.sessions[sid]

          cond do
            row["state"] != "stale" -> acc
            s == nil or s["topic"] != topic or s["status"] not in @live -> acc
            s["role"] in ["manager", "root"] -> acc
            s["access_pending_restart"] == true -> acc
            true ->
              Logger.info("edge runtime: #{sid} queued for the current jcode build (its topic's manager restarted)")
              acc = update(acc, sid, %{"access_pending_restart" => true, "restart_reason" => "topic_restart", "access_now" => nil, "access_boundary" => nil})
              restart_when_idle(acc, sid)
          end
        end)

      _ ->
        st |> Map.update(:topic_stale, MapSet.new([topic]), &MapSet.put(&1, topic)) |> builds_watch()
    end
  end

  defp queue_topic_stale(st, _), do: st

  # the probe of every live session's build, in a task (one at a time, every 30 s): the snapshot keeps the
  # launched build of each session's run, its busy state and what blocks a relaunch (see Polianka.Jcode.Builds)
  defp builds_watch(st) do
    now = System.monotonic_time(:millisecond)

    if st[:builds_probing] == nil or now - st[:builds_probing] > 30_000 do
      me = self()
      bin = Polianka.Jcode.Daemon.configured_bin(st.o[:jcode_bin])
      cur = Polianka.Jcode.Daemon.bin_id(bin)

      run(st, fn ->
        probes =
          for {sid, s} <- st.sessions, s["status"] in @live do
            dir = run_of(st, s)
            launched = Polianka.Jcode.Daemon.launched_bin_id(dir)
            stale = Polianka.Jcode.Builds.classify(launched, cur) == :stale

            kids = if(stale, do: Polianka.Jcode.Builds.blocking_procs(dir), else: [])
            why = busy_why(st, sid)

            %{id: sid, role: s["role"], run: dir, launched: launched, busy: why != nil, busy_why: why,
              kids: length(kids), kid_cmd: kids |> List.first() |> then(&(&1 && elem(&1, 1))),
              swarm: stale and swarm?(st, sid)}
          end

        send(me, {:builds_looks, Polianka.Jcode.Builds.snapshot(probes, bin, cur)})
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
  defp stale_restart(st, sid, s) do
    opts = session_opts(st, s)
    dir = opts[:run]
    bin = Polianka.Jcode.Daemon.configured_bin(opts[:jcode_bin])

    if (st.o[:stale_bin?] || (&Polianka.Jcode.Daemon.stale_bin?/2)).(dir, bin),
      do: stale_relaunch_run(st, dir, bin),
      else: stale_release(st, sid, s)
  end

  defp stale_relaunch_run(st, dir, bin) do
    from = Polianka.Jcode.Builds.old_label(Polianka.Jcode.Daemon.launched_bin_id(dir), bin)
    to = Polianka.Jcode.Builds.label(bin)
    peers = for {p, ps} <- st.sessions, ps["status"] in @live, run_of(st, ps) == dir, do: p
    Logger.info("edge runtime: #{length(peers)} session(s) relaunching onto jcode #{to} (was #{from}, run #{dir})")
    m = mod(st)

    Enum.each(peers, fn p ->
      if function_exported?(m, :note_relaunch, 2), do: m.note_relaunch(p, "jcode was updated")
      stop_fun(st.o).(p)
    end)

    Polianka.Jcode.Daemon.note_lost(dir, "jcode was updated")
    (st.o[:reap] || (&Polianka.Jcode.Daemon.reap/1)).(dir)
    Enum.reduce(peers, st, fn p, acc -> stale_start(acc, p, dir, from, to) end)
  end

  defp stale_start(st, p, dir, from, to) do
    opts = session_opts(st, st.sessions[p])
    texts = st.sessions[p]["after_restart"] || []
    st = update(st, p, %{"access_pending_restart" => false, "restart_reason" => nil, "access_now" => nil, "access_boundary" => nil, "after_restart" => []})
    s = st.sessions[p]
    start = start_fun(st.o)
    m = mod(st)
    mgr? = s["role"] in ["manager", "root"]

    run(st, fn ->
      start.(with_prompt(opts, st, s))
      Enum.each(texts, &m.send_message(p, &1))
      if mgr?, do: hold_actions(s["topic"], false)
    end)

    publish(st, s, "build.changed", reject_nil(%{"node" => p, "from" => from, "to" => to, "run" => dir, "reason" => "stale_build"}))
    st
  end

  defp stale_release(st, sid, s) do
    texts = s["after_restart"] || []
    st = update(st, sid, %{"access_pending_restart" => false, "after_restart" => [], "restart_reason" => nil, "access_now" => nil, "access_boundary" => nil})
    m = mod(st)
    if s["role"] in ["manager", "root"], do: hold_actions(s["topic"], false)
    Enum.each(texts, fn t -> deliver(st, sid, fn -> m.send_message(sid, t) end) end)
    st
  end

  # a session's daemon run dir without side effects (for tmp cleanup grouping)
  defp run_of(st, s) do
    cond do
      s["run"] -> s["run"]
      not child?(s) -> default_run(st)
      mgr = adopted_manager(st, s["topic"]) -> short_run(child_home_path(mgr["home"], s))
      true -> short_run(child_home_path(edge_home(st), s))
    end
  end

  # Lili's agreed default for a session started without a model (ledger 2026-11-25 07:15Z: Haiku 5.5 xhigh)
  @default_model "claude/claude-haiku-5-5"

  @doc false
  # the model a spawn without one will run: the `[provider] default_model` of Lili's jcode config, else of the home,
  # else Haiku 5.5. A parent's model is not inherited: a manager on Opus must not make every child Opus.
  def planned_model(st, s) do
    mgr = adopted_manager(st, s["topic"])
    home = s["home"] || (mgr && mgr["home"]) || edge_home(st)
    config_default_model(user_jcode_home()) || config_default_model(home) || @default_model
  rescue
    _ -> nil
  end

  # config.toml of a home, read at most once per @config_ttl_ms per file: a spawn runs up to four of these reads
  # inline in the edge runtime, and on the shared NFS home each one can take 100-200 ms under host load.
  @config_ttl_ms 5_000

  defp read_config(path) do
    now = System.monotonic_time(:millisecond)

    case Process.get({:config_text, path}) do
      {at, text} when now - at < @config_ttl_ms ->
        text

      _ ->
        text = File.read(path)
        Process.put({:config_text, path}, {now, text})
        text
    end
  end

  defp user_jcode_home, do: Application.get_env(:polianka, :user_jcode_home) || Path.join(System.user_home() || "/nonexistent", ".jcode")

  defp put_new_blank(s, k, v), do: if(blank_nil(s[k]) || is_nil(v), do: s, else: Map.put(s, k, v))

  @doc false
  def config_default_model(home) when is_binary(home) do
    with {:ok, bin} <- read_config(Path.join(home, "config.toml")) do
      sec = bin |> String.split(~r/^\s*\[/m) |> Enum.find("", &String.starts_with?(&1, "provider]"))
      m = Regex.run(~r/^\s*default_model\s*=\s*"([^"]+)"/m, sec, capture: :all_but_first)
      pr = Regex.run(~r/^\s*default_provider\s*=\s*"([^"]+)"/m, sec, capture: :all_but_first)
      case {m, pr} do
        {[m], [p]} -> if String.contains?(m, "/"), do: m, else: "#{p}/#{m}"
        {[m], _} -> m
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def config_default_model(_), do: nil

  defp child_home_path(base, s), do: Path.join([base, "sessions", "polianka", s["id"], "jcode", "home"])

  defp with_runs(st), do: for(s <- Map.values(st.sessions), do: Map.put(s, "run", run_of(st, s)))

  defp adopted_manager(st, topic) do
    Enum.find_value(st.sessions, fn {_, m} ->
      if m["topic"] == topic && m["role"] in ["manager", "root"] && m["adopted"] == true && is_binary(m["home"]) &&
           is_binary(m["run"]) && m["status"] not in ["released", "stopped"], do: m
    end)
  end

  # daemon run dir: `:run` or `<root>/run`, unless that path is too long for the
  # api socket (Unix socket paths are capped at 108 bytes): then a short dir in tmp
  @doc false
  def default_run(st) do
    run = st.o[:run] || Path.join(st.root, "run")
    if byte_size(Path.join(run, "jcode-api.sock")) < 100, do: run,
      else: Path.join([System.tmp_dir!(), "pe-edge", :crypto.hash(:sha256, run) |> Base.encode16(case: :lower) |> binary_part(0, 12)])
  end

  @doc """
  R53 (TS root.ts hello `capabilities`): what this edge reports to the hub for its native topics:
  stream + query, and `sandbox.bwrap` when sessions run sandboxed, else `sandbox.off`.
  """
  def capabilities, do: ["stream", "query", if(Polianka.Sandbox.Session.enabled?(), do: "sandbox.bwrap", else: "sandbox.off")]

  # the topic folder: an adopted topic's manager cwd, else the nearest folder with .pi/hub.json
  defp sbx_root(mgr, s) do
    case mgr do
      %{"cwd" => c} when is_binary(c) -> c
      _ -> s["cwd"] && Polianka.Session.Server.topic_folder(s["cwd"])
    end
  end

  # relative access entries resolve against the topic folder (TS), not the child's worktree;
  # the session's own dev/sessions/<name> (topic folder and cwd) is always writable
  defp sandbox(o, s, base, troot) do
    if Polianka.Sandbox.Session.enabled?() do
      access = cond do
        is_map(s["access"]) -> s["access"]
        s["role"] in ["manager", "root"] -> %{"write" => false}
        true -> %{}
      end
      # Rule 1: a write session launches inside the whole topic bounds, so nothing in them is requested
      access = Polianka.Access.Bounds.launch_access(access, s["mode"] || get_in(s, ["spawn", "mode"]), s["role"],
        Polianka.Access.Bounds.of_topic(s["topic"]), troot, s["cwd"])
      Polianka.Sandbox.Session.input(id: s["id"], access: access, repo: troot || s["cwd"], cwd: s["cwd"], home: base[:home],
        run: base[:run], role: s["role"], name: s["name"], topic_root: troot,
        git_repos: Enum.reject([o[:repo]], &is_nil/1),
        worktree_dirs: worktree_dirs(access, troot, s["topic"]), worktree_topic: s["topic"])
    end
  end

  # hub_worktree create puts worktrees in <repo>/dev/worktrees of the topic folder's repo or an
  # approved project root: those dirs are bound writable up front, so a new worktree is
  # writable at once, with no access card and no relaunch (sessions that may write at all)
  @doc false
  def worktree_dirs(access, troot, topic) do
    if is_map(access) and access["write"] == false do
      []
    else
      roots =
        try do
          if is_binary(topic), do: Polianka.ProjectRoots.for_topic(topic), else: []
        rescue
          _ -> []
        end

      ([troot] ++ roots)
      |> Enum.filter(&(is_binary(&1) and File.dir?(Path.join(&1, ".git"))))
      |> Enum.map(&Polianka.Tools.Worktree.wt_dir/1)
      |> Enum.uniq()
    end
  end

  # prompt? false: policy only (runtime process); the prompt is added by with_prompt/3 in a task
  defp with_policy(opts, st, s, cwd, prompt? \\ true) do
    o = st.o

    writes =
      cond do
        is_map(s["access"]) -> if s["access"]["write"] == false, do: [], else: [cwd]
        s["role"] in ["manager", "root"] -> []
        true -> [cwd]
      end
    p = Map.merge(%{writes: writes}, o[:policy] || %{})
    opts = Keyword.put(opts, :policy, p)
    if prompt?, do: with_prompt(opts, st, s), else: opts
  end

  defp with_prompt(opts, st, s) do
    case opts[:policy] do
      %{} = p -> Keyword.put(opts, :policy, Map.put(p, :system_prompt_append, system_prompt(st, s)))
      _ -> opts
    end
  end

  # ---- B29/B31/R11: a topic whose manager (its pi root) is gone or parked errored gets relaunched
  @mgr_backoff_ms [5_000, 30_000, 120_000, 600_000]

  defp arm_root_watch(o) do
    ms = Keyword.get(List.wrap(o), :root_watch_ms, 30_000)
    if is_integer(ms) and ms > 0, do: Process.send_after(self(), :root_watch, ms)
  end

  defp manager_of(st, topic),
    do: Enum.find(Map.values(st.sessions), &(&1["topic"] == topic and &1["role"] in ["manager", "root"] and &1["status"] not in ["completed", "archived"]))

  # one look per tick at each Elixir-hosted topic's manager: no Session process (supervisor gave up,
  # node restart without adopt) or a session parked :errored counts as dead
  #
  # The info calls (up to 5 s each) run in a task, in parallel, so a slow manager never stalls the
  # runtime process (every command and message goes through it); the results come back as
  # {:root_looks, [{id, result}]} and are applied by apply_root_looks/2.
  defp root_watch(st) do
    m = mod(st)
    targets = for s <- Map.values(st.sessions), s["role"] in ["manager", "root"], s["status"] in @live, is_binary(s["topic"]),
                  runtime_of(st, s["topic"]) == "elixir", do: s["id"]
    t = System.monotonic_time(:millisecond)
    # a probe task that died without answering must not block the watch for good: after 30 s look again
    if targets == [] or (is_integer(st[:root_probing]) and t - st[:root_probing] < 30_000) do
      st
    else
      me = self()
      run(st, fn ->
        looks = Task.async_stream(targets, fn id -> {id, probe_info(m, id)} end, max_concurrency: 16, timeout: :infinity, ordered: false)
                |> Enum.flat_map(fn {:ok, l} -> [l]; _ -> [] end)
        send(me, {:root_looks, looks})
      end)
      Map.put(st, :root_probing, t)
    end
  end

  @doc false
  def apply_root_looks(st, looks) do
    now = System.monotonic_time(:millisecond)
    for {id, look} <- looks, s = st.sessions[id], s["status"] in @live, is_binary(s["topic"]), reduce: Map.put(st, :root_probing, nil) do
      st ->
        case look do
          %{status: :errored} -> st |> unslow(s) |> unhealthy(s) |> root_down(s, now) |> auto_relaunch(s, now, "errored")
          :slow -> st |> unhealthy(s) |> slow_look(s, now)
          nil -> st |> unslow(s) |> unhealthy(s) |> root_down(s, now) |> auto_relaunch(s, now, "gone")
          _ -> st |> unslow(s) |> healthy(s, now) |> Map.update(:root_down, %{}, &Map.delete(&1, s["topic"]))
        end
    end
  end

  # A manager whose info call times out (5 s) is busy, not gone: with a thousand sessions on a loaded
  # host a live manager answers late. Only no process (:noproc / any other exit) is "gone". A manager
  # that stays unresponsive for :mgr_slow_looks looks in a row (default 10, 5 min at the 30 s tick)
  # is treated as hung and relaunched like an errored one.
  defp probe_info(m, id) do
    m.info(id)
  catch
    :exit, {:timeout, _} -> :slow
    _, _ -> nil
  end

  defp slow_look(st, s, now) do
    topic = s["topic"]
    n = Map.get(st, :root_slow, %{}) |> Map.get(topic, 0) |> Kernel.+(1)
    st = Map.update(st, :root_slow, %{topic => n}, &Map.put(&1, topic, n))
    limit = st.o[:mgr_slow_looks] || 10
    cond do
      n < limit ->
        if n == 1, do: Logger.warning("edge runtime: manager #{s["id"]} of #{topic} did not answer its info call (busy); not relaunching")
        st
      true ->
        Logger.warning("edge runtime: manager #{s["id"]} of #{topic} unresponsive for #{n} looks")
        st |> root_down(s, now) |> auto_relaunch(s, now, "unresponsive")
    end
  end

  defp unslow(st, s), do: Map.update(st, :root_slow, %{}, &Map.delete(&1, s["topic"]))

  # The relaunch counter forgives a topic only after its manager stayed well for :mgr_healthy_ms
  # (default 10 min), not after one good look: a manager that flaps well/bad every tick used to get an
  # endless supply of fresh relaunch budgets.
  defp healthy(st, s, now) do
    topic = s["topic"]
    case Map.get(st, :mgr_relaunch, %{}) do
      %{^topic => a} ->
        since = a["ok_since"] || now
        if now - since >= (st.o[:mgr_healthy_ms] || 600_000),
          do: Map.update!(st, :mgr_relaunch, &Map.delete(&1, topic)),
          else: Map.update!(st, :mgr_relaunch, &Map.put(&1, topic, Map.put(a, "ok_since", since)))
      _ -> st
    end
  end

  defp unhealthy(st, s) do
    topic = s["topic"]
    case Map.get(st, :mgr_relaunch, %{}) do
      %{^topic => %{"ok_since" => _} = a} -> Map.update!(st, :mgr_relaunch, &Map.put(&1, topic, Map.delete(a, "ok_since")))
      _ -> st
    end
  end

  # R11 (hub stale.py check, kind no_root): a topic whose root stays gone/errored for more than
  # :stale_after_ms (10 min) gets ONE muted topic.stale row per down episode; never an ask
  defp root_down(st, s, now) do
    topic = s["topic"]
    down = Map.get(st, :root_down, %{})
    d = down[topic] || %{"at" => now, "iso" => DateTime.utc_now() |> DateTime.to_iso8601(), "sent" => false}
    after_ms = st.o[:stale_after_ms] || Polianka.Root.Stale.stale_after_ms()
    d =
      if not d["sent"] and now - d["at"] > after_ms do
        mins = max(1, div(now - d["at"], 60_000))
        text = "#{topic} has sessions but no root for #{mins} min"
        publish(st, s, "topic.stale", %{"kind" => "no_root", "release" => nil, "live" => nil, "topic_name" => topic, "since" => d["iso"],
                                         "detail" => text, "key" => "no_root:" <> d["iso"], "older" => false, "takeaway" => text})
        Map.put(d, "sent", true)
      else
        d
      end
    Map.put(st, :root_down, Map.put(down, topic, d))
  end

  defp auto_relaunch(st, s, now, why) do
    topic = s["topic"]
    rel = Map.get(st, :mgr_relaunch, %{})
    a = rel[topic] || %{"n" => 0, "at" => nil}
    backoff = st.o[:mgr_backoff_ms] || @mgr_backoff_ms
    cond do
      a["gave_up"] -> st
      a["n"] >= length(backoff) + 1 ->
        Logger.error("edge runtime: manager #{s["id"]} of #{topic} still #{why} after #{a["n"]} relaunches; gave up")
        publish(st, s, "session.status", %{"status" => "errored", "status_detail" => "root relaunch gave up (#{why}); use Relaunch"})
        Map.put(st, :mgr_relaunch, Map.put(rel, topic, Map.put(a, "gave_up", true)))
      a["at"] && now < a["at"] + Enum.at(backoff, a["n"] - 1) -> st
      true ->
        Logger.warning("edge runtime: manager #{s["id"]} of #{topic} is #{why}; relaunch #{a["n"] + 1}")
        st = Map.put(st, :mgr_relaunch, Map.put(rel, topic, %{"n" => a["n"] + 1, "at" => now}))
        elem(relaunch_manager(st, s, "auto", why), 1)
    end
  end

  # stop + start the manager from its saved state (the daemon resumes its jcode session); a live,
  # working manager is restarted at its turn boundary (the after_restart path)
  defp relaunch_manager(st, s, by, why \\ nil) do
    sid = s["id"]
    # B63: background tasks die with the daemon: a manager running some counts as working
    working = s["status"] in @live and (busy?(st, sid) or match?(%{background: [_ | _]}, safe_info(mod(st), sid)))
    {applies, st} =
      if working do
        # B68: a deploy approved while the relaunch is pending waits for it instead of dying with it
        hold_actions(s["topic"], true)
        {"after_turn", restart_when_idle(update(st, sid, %{"access_pending_restart" => true}), sid)}
      else
        if s["status"] in @live, do: stop_fun(st.o).(sid)
        replace_stale_daemon(st, s, session_opts(st, s))
        {_, st} = do_resume(sid, Map.put(s, "status", "stopped"), st)
        {"now", st}
      end
    st = if st.roots[s["topic"]] in [nil, :errored], do: ensure_root(%{st | roots: Map.delete(st.roots, s["topic"])}, st.sessions[sid]), else: st
    st = queue_topic_stale(st, s["topic"])
    publish(st, st.sessions[sid] || s, "topic.relaunched", reject_nil(%{"topic" => s["topic"], "node" => sid, "by" => by, "why" => why, "applies" => applies}))
    {applies, st}
  end

  # A manager relaunch resumes on its daemon (shared run): after a deploy repointed the jcode
  # binary that daemon still runs the old one, and every TUI attached to it with it. Replace a
  # daemon launched from another binary, unless another live session on the run is busy (its
  # idle swap picks it up later). Injectable: :stale_bin? (run, bin) and :reap (run).
  defp replace_stale_daemon(st, s, opts) do
    run = opts[:run]
    bin = Polianka.Jcode.Daemon.configured_bin(opts[:jcode_bin])
    stale? = st.o[:stale_bin?] || (&Polianka.Jcode.Daemon.stale_bin?/2)
    others_busy = Enum.any?(Map.values(st.sessions), fn o ->
      o["id"] != s["id"] and o["role"] in ["manager", "root"] and o["status"] in @live and
        is_binary(run) and Path.expand(o["run"] || default_run(st)) == Path.expand(run) and busy?(st, o["id"])
    end)
    cond do
      not is_binary(run) or not stale?.(run, bin) -> :fresh
      others_busy -> Logger.info("edge runtime: #{s["id"]} daemon at #{run} is stale but shared with a busy session; kept"); :kept
      true ->
        Logger.info("edge runtime: #{s["id"]} daemon at #{run} runs an old jcode binary; replacing it (#{bin})")
        Polianka.Jcode.Daemon.note_lost(run, "jcode was updated")
        (st.o[:reap] || (&Polianka.Jcode.Daemon.reap/1)).(run)
        :replaced
    end
  rescue
    e -> Logger.warning("edge runtime: #{s["id"]} stale daemon check failed: #{inspect(e)}"); :error
  end

  defp hold_actions(topic, on?) do
    if is_binary(topic) and Polianka.Edge.Runtime.Hosts.actions(topic),
      do: Polianka.Actions.Server.hold(Polianka.Edge.Runtime.Hosts.actions_name(topic), on?)
  rescue
    _ -> :ok
  end

  @root_budget 5
  @root_window_ms 60_000

  # a dead root restarts after 2^(n-1) * :root_backoff_ms (default 500 ms, cap 30 s); the 5th death in
  # 60 s marks it errored and reports it (session.status errored on the manager) instead
  defp root_died(st, topic, reason) do
    t = System.monotonic_time(:millisecond)
    fails = [t | Enum.filter(Map.get(st.root_fails, topic, []), &(t - &1 < @root_window_ms))]
    st = %{st | root_fails: Map.put(st.root_fails, topic, fails)}
    n = length(fails)

    if n >= (st.o[:root_budget] || @root_budget) do
      Logger.error("edge runtime: root #{topic} died #{n} times in 60 s (#{inspect(reason, limit: 5)}); errored")
      for s <- Map.values(st.sessions), s["topic"] == topic, s["role"] in ["manager", "root"],
          do: publish(st, s, "session.status", %{"status" => "errored", "status_detail" => "topic root failed: #{inspect(reason, limit: 5)}"})
      %{st | roots: Map.put(st.roots, topic, :errored)}
    else
      ms = min(30_000, (st.o[:root_backoff_ms] || 500) * Integer.pow(2, n - 1))
      Logger.warning("edge runtime: root #{topic} exited (#{inspect(reason, limit: 5)}); restart in #{ms} ms")
      Process.send_after(self(), {:restart_root, topic}, ms)
      st
    end
  end

  # ------------------------------------------------------------ topic root (Polianka.Root.Server)

  # the TS compose layering when the topic has a root, else the plain role prompt
  # Reads the topic's cached root view (rebuilt in the background, see handle_cast {:view_refresh, _}), so a
  # manager's message never waits on the root server. The view is at most one message old.
  defp prompt_view(st, s) do
    topic = s["topic"]
    case mget(st.mirror, {:view, topic}) do
      {view, at} when is_map(view) ->
        if now() - at > @view_ttl, do: request_view(st, topic)
        with_autonomy(view, st, s)
      _ ->
        request_view(st, topic)
        nil
    end
  end

  # the view now, for the launch path (system_prompt/1), which needs it before the session starts
  defp prompt_view_sync(st, s) do
    with root when is_pid(root) <- st.roots[s["topic"]],
         view when is_map(view) <- (try do Polianka.Root.Server.root_view(root, root_children(st, s["topic"]), @view_ms) catch :exit, _ -> nil end) do
      mput(st.mirror, {:view, s["topic"]}, {view, now()})
      with_autonomy(view, st, s)
    end
  end

  defp request_view(st, topic) do
    t = now()
    case mget(st.mirror, {:view_asked, topic}) do
      at when is_integer(at) and t - at < @view_ttl -> :ok
      _ ->
        mput(st.mirror, {:view_asked, topic}, t)
        GenServer.cast(st.server, {:view_refresh, topic})
    end
    nil
  end

  # TS autonomyFor(sid): the session's effective level (topic and session), not the ASSUME default
  defp with_autonomy(view, st, s) do
    Map.update(view, "autonomy", %{s["id"] => effective_autonomy(st, s)}, &Map.put(&1 || %{}, s["id"], effective_autonomy(st, s)))
  end

  defp manager?(s), do: is_map(s) and s["role"] in ["manager", "root"]

  # TS index.ts before_agent_start recomposes the manager's prompt each turn. system_prompt_append
  # is fixed at launch here, so a turn whose ledger card / obligations / presence moved since the
  # last delivery carries them as a refresh notice ahead of the message.
  defp dyn_sections(st, s) do
    with view when is_map(view) <- prompt_view(st, s) do
      Polianka.Safe.run(:dyn_sections, fn -> Polianka.Root.PromptsRt.dynamic_for(view, s["id"]) end, nil)
    else
      _ -> nil
    end
  end

  @doc false
  def with_prompt_refresh(st, sid, %{"message" => msg} = r) when is_binary(msg) do
    s = st.sessions[sid]
    with true <- manager?(s) and r["type"] in ["prompt", "follow_up", nil],
         dyn when is_binary(dyn) <- dyn_sections(st, s),
         false <- mget(st.mirror, {:dyn_sent, sid}) == dyn_sig(dyn) do
      mput(st.mirror, {:dyn_sent, sid}, dyn_sig(dyn))
      put_refresh(r, dyn)
    else
      _ -> r
    end
  end

  def with_prompt_refresh(_st, _sid, r), do: r

  @doc false
  # the refresh rides as a separate jcode system reminder on the same send (one turn): the model reads
  # it, but it is never part of Lili's message, so her bubble (and the transcript) show only her text
  def put_refresh(r, dyn) do
    note = Polianka.Notice.compact("[polianka prompt_refresh] Your ledger card and presence changed since your system prompt; these replace it:\n" <> dyn)
    Map.put(r, "reminder", note)
  end

  @doc false
  # what counts as a change of the dynamic sections: waits' ages ("· 6m") tick every minute and
  # must not re-send the refresh in front of every message
  def dyn_sig(dyn), do: Regex.replace(~r/ · \d+[smhd](?:\d+m)?(?= \()/u, dyn, "")

  defp system_prompt(st, s) do
    with view when is_map(view) <- prompt_view_sync(st, s),
         _ = (if manager?(s), do: Polianka.Safe.run(:dyn_sent, fn -> mput(st.mirror, {:dyn_sent, s["id"]}, dyn_sig(Polianka.Root.PromptsRt.dynamic_for(view, s["id"]))) end, :ok)),
         read = fn _ -> if is_binary(s["cwd"]), do: (case File.read(task_md_path(s, s["cwd"])) do {:ok, t} -> t; _ -> nil end) end,
         {:ok, text, _} <- (try do Prompts.compose(view, s["id"], Keyword.put(List.wrap(st.o), :read_task, read)) rescue e -> {:error, e} end) do
      text
    else
      {:error, e} ->
        Logger.warning("edge runtime: prompt compose #{s["id"]}: #{if is_exception(e), do: Exception.message(e), else: inspect(e)}; role prompt used")
        Prompts.for_role(s["role"], st.o)
      _ -> Prompts.for_role(s["role"], st.o)
    end
  end

  @doc false
  def root_children(st, topic) do
    for {_, c} <- st.sessions, c["topic"] == topic, c["role"] not in ["manager", "root"] do
      sp = c["spawn"] || %{}
      reject_nil(%{"id" => c["id"], "name" => c["name"], "mode" => sp["mode"] || c["mode"],
        "role" => if(c["role"] in [nil, "worker"], do: nil, else: c["role"]), "parent" => c["parent"],
        "depth" => c["depth"], "model" => c["model"], "thinking" => c["thinking"], "status" => c["status"], "cwd" => c["cwd"],
        "scratch_dir" => if(is_binary(c["name"]), do: "dev/sessions/" <> c["name"]), "access" => c["access"]})
    end
    |> Enum.sort_by(& &1["id"])
  end

  # one Root.Server per topic that has a manager session on this edge, linked (restarted on EXIT)
  # TS defaultChildRole (ext/src/prompts/kinds.ts): a child without a role gets its mode's
  # default, which decides its tool list (build -> builder has hub_watch, worker does not)
  @doc false
  def child_role(c) do
    case c["mode"] || get_in(c, ["spawn", "mode"]) do
      "build" -> "builder"
      "ops" -> "operator"
      "studio" -> "studio"
      _ -> "thread"
    end
  end

  defp ensure_root(st, %{"role" => r, "topic" => topic} = s) when r in ["manager", "root"] and is_binary(topic) do
    if is_pid(st.roots[topic]) and Process.alive?(st.roots[topic]) do
      st
    else
      m = mod(st)
      # MFA callbacks, not closures: the root outlives hot loads of this module
      deliver = {__MODULE__, :root_deliver, [m]}
      sid = s["id"]
      # the root watches the manager session: a turn that ends idle confirms what it took, a crash re-sends
      watch = [subscribe: {__MODULE__, :root_subscribe, [m]}, idle: {__MODULE__, :root_idle, [m, sid]}]
      repo = host_repo(st, s)
      # stuck-proposal sweep (Root.Sweep, from the :sweep timer) and the tracked-code audit card (Root.AuditScan, after turns)
      obl = [proposals: %{read: {__MODULE__, :root_rows, [topic]}, emit: {__MODULE__, :root_emit, []}},
             audit: audit_opt(repo, topic),
             # C32: post-turn watch nudge from the topic's intents and armed watches
             nudge: %{intents: {__MODULE__, :root_rows_for, [topic, "intents"]}, watches: {__MODULE__, :root_rows_for, [topic, "watches"]},
                      send: {__MODULE__, :root_nudge, [m]}},
             # G45/C28: reviewer sessions settle through the runtime
             after_turn: {__MODULE__, :root_after_turn, [self()]}]
      opts = [topic: topic, root_sid: sid, dir: Path.join([st.root, "roots", topic]), repo: repo, deliver: deliver, handler: root_handler(self()), emit: {__MODULE__, :root_emit, []}, extra: {__MODULE__, :root_extra, [topic, repo]}] ++ watch ++ obl ++ (st.o[:root_opts] || [])
      case Polianka.Root.Server.start_link(opts) do
        {:ok, pid} -> ensure_hosts(%{st | roots: Map.put(st.roots, topic, pid)}, s)
        e -> Logger.warning("edge runtime: root #{topic} not started: #{inspect(e, limit: 5)}"); st
      end
    end
  end

  defp ensure_root(st, _), do: st

  @doc false
  def root_deliver(m, sid, text, "steer"), do: m.request(sid, %{req: "soft_interrupt", content: text, urgent: false})
  def root_deliver(m, sid, text, "no_reply"), do: custom_send(m, sid, text, false)
  def root_deliver(m, sid, text, _how), do: m.send_message(sid, text)

  defp topic_root(st, topic), do: Enum.find(Map.values(st.sessions), &(&1["topic"] == topic and &1["role"] in ["manager", "root"]))

  defp results_of(st, topic) do
    case st.o[:topic_rows] do
      f when is_function(f, 2) -> f.(topic, "results") || []
      _ -> topic_rows(topic, "results")
    end
  end

  defp series_of(rows, %{"series" => se, "id" => id}) when is_binary(se) do
    case for(x <- rows, x["series"] == se and x["id"] != id, do: "#{x["id"]} [#{x["status"]}]") do
      [] -> nil
      l -> Enum.join(l, ", ")
    end
  end
  defp series_of(_, _), do: nil

  # G45/C28 (TS resultsrt.ts onChildSettled): a reviewer's turn ended; read its report and apply Review.Reviewer's plan
  defp review_settled(st, sid, outcome) do
    with %{"review" => %{} = info} = s <- st.sessions[sid] do
      repo = host_repo(st, s) || ""
      rep = case File.read(Path.join([repo, "dev", "sessions", s["name"] || sid, "report.json"])) do
        {:ok, b} -> (case JSON.decode(b) do {:ok, m} -> m; _ -> nil end)
        _ -> nil
      end
      rec = %{"id" => sid, "name" => s["name"] || sid, "model" => s["model"], "thinking" => s["thinking"] || Effort.planned(s["model"])}
      case Polianka.Review.Reviewer.settled(info, rec, outcome, rep, Polianka.Root.Text.iso(System.os_time(:millisecond))) do
        :ignore -> st
        {info2, actions} ->
          st = if info2, do: update(st, sid, %{"review" => info2}), else: st
          Enum.reduce(actions, st, &review_action(&2, s, info, &1))
      end
    else
      _ -> st
    end
  end

  defp review_action(st, s, info, act) do
    topic = s["topic"]
    res = Enum.find(results_of(st, topic), &(is_map(&1) and &1["id"] == info["result"])) || %{"id" => info["result"], "node" => info["node"]}
    owner = %{"id" => res["node"] || info["node"], "topic" => topic}
    m = mod(st)
    case act do
      {:nudge, text} -> run(st, fn -> m.send_message(s["id"], text) end); st
      {:finish, state} ->
        r = Polianka.Review.Reviewer.finish(res, info["req"], state)
        publish(st, owner, "result.updated", %{"result" => res["id"], "patch" => %{"review_requests" => r["review_requests"] || []}})
        st
      {:review, review} ->
        review = Map.put(review, "status_after", res["status"])
        publish(st, owner, "result.reviewed", %{"result" => res["id"], "status" => res["status"], "review" => review,
                                               "takeaway" => "reviewer #{s["name"]}: #{review["verdict"]}"})
        st
      {:post, takeaway, md} ->
        root = topic_root(st, topic)
        by = if md, do: s, else: root || s
        post = reject_nil(%{"id" => "p_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower), "node" => by["id"], "takeaway" => takeaway, "text" => md,
                            "level" => "fyi", "links" => if(md, do: %{"result" => res["id"]}, else: %{}), "created_at" => Polianka.Root.Text.iso(System.os_time(:millisecond)), "attachments" => []})
        publish(st, by, "post.created", post)
        st
      {:root, text} ->
        if (root = topic_root(st, topic)) && live?(st, root["id"]), do: run(st, fn -> m.send_message(root["id"], text) end)
        st
      {:kill, why} -> st |> update(s["id"], %{"review" => nil}) |> then(&elem(apply_cmd("kill", %{"session" => s["id"], "reason" => why, "actor" => "system"}, &1), 1))
      _ -> st
    end
  end

  @doc false
  def root_after_turn(rt, sid, t), do: GenServer.cast(rt, {:review_settled, sid, t["outcome"]})

  @doc false
  def root_nudge(m, sid, text), do: m.send_message(sid, text)
  @doc false
  def root_rows_for(topic, table, _sid), do: topic_rows(topic, table)
  @doc false
  def root_subscribe(m, id), do: subscribe_session(m, id)
  @doc false
  def root_idle(m, sid), do: idle?(m, sid)

  # the topic's host libraries (actions, watches, jobs feeds) under their own per-topic
  # supervisor, linked like the root; a crash there never touches the root or sessions
  defp ensure_hosts(st, %{"topic" => topic} = s) do
    if is_pid(st.hosts[topic]) and Process.alive?(st.hosts[topic]) or st.o[:hosts] == false do
      st
    else
      repo = host_repo(st, s)
      opts = [topic: topic, root: st.root, repo: repo, dev_dir: host_dev_dir(repo, s), root_sid: s["id"]] ++ (st.o[:host_opts] || [])
      case Hosts.start_link(opts) do
        {:ok, pid} ->
          rows = st.o[:watch_rows]
          run(st, fn -> restore_watches(topic, rows) end)
          %{st | hosts: Map.put(st.hosts, topic, pid)}
        e -> Logger.warning("edge runtime: hosts #{topic} not started: #{inspect(e, limit: 5)}"); st
      end
    end
  end

  # actions read the topic folder's .pi/hub.json: an adopted manager's cwd (the TS topic
  # folder) wins over the edge-wide repo
  @doc false
  def host_repo(st, s) do
    cwd = s["cwd"]
    if s["adopted"] == true and is_binary(cwd) and File.dir?(cwd), do: cwd, else: st.o[:repo]
  end

  # action logs go where TS puts them, <folder>/dev/topics/<topic dir>/actions, never into the
  # checkout's root (an untracked actions/ there trips the tracked-code audit): the adopted slug's
  # dir, else the only topic dir, else .pi/dev (runtime state, ignored)
  @doc false
  def host_dev_dir(nil, _s), do: nil

  def host_dev_dir(repo, s) do
    topics = Path.join([repo, "dev", "topics"])
    dirs = case File.ls(topics), do: ({:ok, l} -> Enum.filter(l, &File.dir?(Path.join(topics, &1))); _ -> [])
    # "pi_name": the slug field adopted managers had before it was renamed
    slug = s["slug"] || s["pi_name"]

    cond do
      is_binary(slug) and slug in dirs -> Path.join(topics, slug)
      length(dirs) == 1 -> Path.join(topics, hd(dirs))
      true -> Path.join([repo, ".pi", "dev"])
    end
  end

  # the per-topic budget (5 restarts / 60 s) is spent: retry a few times, slowly, then stay down
  defp hosts_died(st, topic, reason) do
    n = Map.get(st.host_fails, topic, 0) + 1
    Logger.error("edge runtime: hosts for #{topic} down (#{n}): #{inspect(reason, limit: 5)}")
    if n <= 3, do: Process.send_after(self(), {:restart_hosts, topic}, st.o[:hosts_retry_ms] || 30_000)
    %{st | host_fails: Map.put(st.host_fails, topic, n)}
  end

  defp restore_watches(topic, rows, try_n \\ 1) do
    hub = Hosts.watches(topic)
    read =
      case rows do
        f when is_function(f, 1) ->
          with {:ok, w} <- fn_rows(f, "watches"), {:ok, g} <- fn_rows(f, "watch_guards"),
               {:ok, k} <- fn_rows(f, "watch_wakes"), do: {:ok, {w, g, k}}
        {w, g} -> {:ok, {w, g, []}}
        _ ->
          with {:ok, w} <- topic_rows_strict(topic, "watches"),
               {:ok, g} <- topic_rows_strict(topic, "watch_guards"),
               {:ok, k} <- topic_rows_strict(topic, "watch_wakes"),
               do: {:ok, {w, g, k}}
      end
    case read do
      {:ok, {ws, gs, wk}} ->
        wk = Enum.filter(wk || [], &(&1["state"] in ["queued", "held"]))
        armed = Enum.count(ws || [], &(&1["state"] in ["armed", nil]))
        if hub && (ws != [] or gs != [] or wk != []) do
          r = try do
            Polianka.Watches.restore(hub, ws || [], gs || [], wk)
          catch
            k, e -> {:error, {k, e}}
          end
          c = try do
            Polianka.Watches.carryover(hub)
          catch
            _, _ -> nil
          end
          counts = if is_map(c), do: Map.take(c, [:started, :converted, :closed, :failed]), else: r
          Logger.info("edge runtime: watches carried over for #{topic}: #{length(ws || [])} rows (#{armed} live), #{length(gs || [])} guards, #{length(wk)} wakes -> #{inspect(counts)}")
          r
        end
      e ->
        # the topic is still replaying at boot: never give up silently, a watch that is not
        # restored never checks again
        if try_n < 40 do
          Logger.info("edge runtime: watches for #{topic} not read yet (#{inspect(e, limit: 3)}), retry #{try_n}")
          base = Application.get_env(:polianka, :watch_restore_retry_ms, 2_000)
          Process.sleep(min(try_n * base, 15_000))
          restore_watches(topic, rows, try_n + 1)
        else
          Logger.warning("edge runtime: watches for #{topic} never restored: #{inspect(e, limit: 3)}")
          e
        end
    end
  end

  defp fn_rows(f, kind) do
    case f.(kind) do
      l when is_list(l) -> {:ok, l}
      {:ok, l} when is_list(l) -> {:ok, l}
      nil -> {:ok, []}
      e -> {:error, e}
    end
  end

  @doc false
  # core in this node: read the topic directly, else over the edge link (Polianka.Locality)
  def topic_rows_strict(topic, kind), do: Polianka.Locality.topic_rows(topic, kind)

  # the audit runs only on a checkout that is its own git repo: a folder inside a bigger repo (the home
  # dir is one here) would report the whole outer repo's changes as outside every session's access
  defp audit_opt(repo, topic) do
    if is_binary(repo) and File.exists?(Path.join(repo, ".git")),
      do: %{repo: repo, sessions: {__MODULE__, :root_access, [topic, repo]}, emit: {__MODULE__, :root_emit, []}},
      else: nil
  end

  # Root.Server callbacks (run in its tasks, never in its loop)
  @doc false
  # G32 (TS deliverAnswer): extra text for Lili's answer to a guard card. :audit "worktree" moves
  # the saved patch onto a new worktree branch (the checkout revert is the topic server's audit task);
  # :pre_approval mints a one-use grant for exactly that action (05 §6.7). nil = nothing to add.
  def root_extra(topic, repo, kind, ask, ans)

  def root_extra(_topic, repo, :audit, ask, %{"option" => "worktree"}) when is_binary(repo) do
    a = Polianka.Root.Audit.audit(ask) || %{}
    mover = Application.get_env(:polianka, :audit_mover, &audit_move/3)
    case mover.(repo, a["patch"], List.first(List.wrap(a["suspects"]))) do
      {:ok, name} -> name
      e -> Logger.warning("edge runtime: audit move to worktree: #{inspect(e, limit: 5)}"); nil
    end
  end

  def root_extra(topic, _repo, :pre_approval, ask, ans) do
    opt = ans["option"]
    act = ask["action"]
    if is_map(act) and (opt in [nil, "approve", "yes", "edit"]) do
      cls = to_string(ask["irreversible_class"])
      input = act["input"] || %{}
      pat = input["command"] || input["cmd"] || JSON.encode!(input)
      now = System.system_time(:millisecond)
      attrs = %{"cls" => cls, "class" => cls, "pattern" => pat, "scope" => %{"class" => cls, "pattern" => pat}, "when" => "session",
                "session" => ask["session"], "topic" => topic, "ask" => ask["id"], "by" => ans["by"] || ans["actor"] || "human",
                "max_uses" => 1, "uses_left" => 1, "via" => "card", "note" => "pre-approval: #{cls} #{String.slice(to_string(pat), 0, 120)}",
                "expires_at" => (now + 2 * 3_600_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()}
      grant = Application.get_env(:polianka, :pre_approval_grant, &Polianka.Broker.Glue.create_grant/1)
      case grant.(attrs) do
        {:error, _} = e -> Logger.warning("edge runtime: pre-approval grant: #{inspect(e)}"); nil
        _ -> "Pre-approved: run exactly that command now."
      end
    end
  end

  def root_extra(_topic, _repo, _kind, _ask, _ans), do: nil

  @doc false
  # a new worktree branch from HEAD with the saved audit patch applied and committed
  def audit_move(repo, patch_rel, _owner) do
    name = "audit-" <> Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
    dest = Path.join([repo, "dev", "worktrees", name])
    with {:ok, info} <- spawned(Polianka.Worktrees.spawn(repo, dest, name, base: "HEAD"), repo) do
      patch = is_binary(patch_rel) && Path.expand(patch_rel, repo)
      if patch && File.regular?(patch) do
        case Polianka.Worktrees.Git.run(info.path, ["apply", "--whitespace=nowarn", patch], timeout: 20_000) do
          {:ok, _} -> Polianka.Worktrees.commit(repo, info.path, "Move uncommitted changes out of the checkout")
          e -> Logger.warning("edge runtime: audit move: git apply failed: #{inspect(e, limit: 5)}")
        end
      end
      {:ok, name}
    end
  end

  defp spawned({:pending, h}, repo), do: Polianka.Worktrees.await(repo, h)
  defp spawned(r, _), do: r

  @doc false
  def root_rows(topic, table), do: topic_rows(topic, table)

  @doc false
  def root_emit(type, node, payload), do: Polianka.Edge.Runtime.HostDeps.emit(type, node, payload, nil)

  @doc false
  # the topic's live sessions with what they may write, as repo-relative globs (Root.AuditScan)
  def root_access(topic, repo) do
    live =
      for {sid, s} <- sessions(), s["topic"] == topic do
        %{"id" => sid, "name" => s["name"] || sid, "roots" => Polianka.Broker.Glue.writable_roots(sid)}
      end
    # sessions that already ended (done, stopped) drop out of the live registry before the
    # async scan runs: their granted access still counts, from the topic's projected rows
    rows =
      for r <- topic_rows(topic, "sessions"), is_binary(r["id"]) do
        %{"id" => r["id"], "name" => r["name"] || r["id"], "roots" => Polianka.Access.writable(Polianka.Access.of_row(r))}
      end
    Polianka.Root.AuditScan.writers(live ++ rows, repo)
  catch
    _, _ -> []
  end

  defp topic_rows(topic, kind) do
    case Polianka.Locality.topic_rows(topic, kind) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  # a session (re)attached: its jobs feed, and any watch wakes held for it
  defp attached(st, s) do
    topic = s["topic"]
    m = mod(st)
    o = st.o
    run(st, fn ->
      if feeds = Hosts.feeds(topic), do: DynamicSupervisor.start_child(feeds, {JobsFeed, [sid: s["id"], session: m] ++ (o[:jobs_opts] || [])})
      if hub = Hosts.watches(topic), do: Polianka.Watches.owner_resumed(hub, s["id"])
    end)
  end

  defp live?(st, sid), do: match?(%{"status" => s} when s in @live, st.sessions[sid])

  defp reg_sid(sid) do
    Registry.register(Polianka.Registry, {:edge_rt_sid, sid}, nil)
  rescue
    _ -> :ok
  end

  defp subscribe_session(m, id) do
    if Code.ensure_loaded?(m) and function_exported?(m, :subscribe, 1) do
      with :ok <- m.subscribe(id), pid when is_pid(pid) <- whereis_session(m, id), do: {:ok, pid}
    end
  end

  defp whereis_session(m, id), do: if(function_exported?(m, :whereis, 1), do: m.whereis(id), else: GenServer.whereis(Polianka.Session.Server.via(id)))

  @doc "The topic root server for `topic` on this edge, or nil."
  def root(server \\ __MODULE__, topic), do: GenServer.call(server, {:root, topic}, @call_ms)

  defp idle?(m, id), do: match?(%{status: :idle}, safe_info(m, id))

  # ------------------------------------------------------------ rpc

  @sync_types ["get_available_models", "set_model", "set_thinking_level", "get_state", "get_session_stats", "get_messages", "clear_queue"]

  # the rpc a command carries when it needs jcode's answer (not fire and forget), else nil
  defp sync_rpc(%{"op" => op} = c) when op in ["rpc", "send"] do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    if is_map(r) and r["type"] in @sync_types, do: r
  end

  defp sync_rpc(%{"op" => op} = c) when op in ["set_model", "set_thinking_level"],
    do: Map.merge(c["args"] || %{}, Map.take(c, ~w(provider modelId model level))) |> Map.put("type", op)

  defp sync_rpc(_), do: nil

  defp sync(server, cmd, r) do
    case GenServer.call(server, {:live_session, cmd}, call_ms()) do
      {:error, e} -> e
      :record -> call_cmd(server, cmd)
      {:ok, sid, m, s} ->
        if function_exported?(m, :call, 3) do
          req = fn body -> call_when_connected(m, sid, body, System.monotonic_time(:millisecond) + connect_wait_ms()) end
          ctx = %{sid: sid, info: fn -> safe_info(m, sid) end, stored: s,
            store: fn choice, origin -> GenServer.call(server, {:stored_choice, sid, choice, origin}, call_ms()) end,
            clear: fn -> if function_exported?(m, :clear_queue, 1), do: m.clear_queue(sid), else: {:error, :unsupported} end}
          Map.put(sync_rpc_result(r, req, ctx), "session", sid)
        else
          # a session module without request->reply: the old fire-and-forget path
          call_cmd(server, cmd)
        end
    end
  end

  # A switch picked while the session is still connecting (a fresh start takes seconds) waits for the
  # connection instead of answering "not applied": the choice is never lost to a session that was not up yet.
  defp call_when_connected(m, sid, body, deadline, any? \\ false) do
    case m.call(sid, body, sync_timeout(body)) do
      {:error, {:not_connected, s}} = e when s in [:connecting, :errored] and (any? or (is_map_key(body, :req) and body.req in ["set_model", "set_reasoning_effort"])) ->
        if System.monotonic_time(:millisecond) >= deadline do
          e
        else
          Process.sleep(Application.get_env(:polianka, :restore_model_poll_ms, 200))
          call_when_connected(m, sid, body, deadline, any?)
        end
      other -> other
    end
  end

  defp connect_wait_ms, do: Application.get_env(:polianka, :switch_connect_wait_ms, 15_000)

  # a switch sent during a turn is answered when jcode applies it (its next provider request): past this
  # it is reported queued. An idle jcode answers in a few ms; a busy one never does before its next
  # request, so waiting long only delayed the answer (model + thinking took 6 s, past the hub's 5 s edge
  # limit, and the picker showed a failure for a switch that did apply).
  defp sync_timeout(%{req: r}) when r in ["set_model", "set_reasoning_effort"], do: switch_reply_ms()
  defp sync_timeout(_), do: 2_000

  @doc false
  def switch_reply_ms, do: Application.get_env(:polianka, :switch_reply_ms, 600)

  @doc false
  def sync_rpc_result(r, req, ctx \\ %{})

  # TS get_state / get_session_stats / get_messages, from the session's info and jcode history
  def sync_rpc_result(%{"type" => "get_state"}, _req, ctx) do
    i = info_of(ctx)
    ok(%{"model" => i[:model], "provider" => i[:provider], "thinkingLevel" => i[:thinking] || i[:effort], "isStreaming" => i[:status] == :working,
      "status" => i[:status] && to_string(i[:status]), "sessionId" => ctx[:sid] || i[:id], "pendingMessageCount" => (case i[:follow_ups] do n when is_integer(n) -> n; l -> length(List.wrap(l)) end),
      "messageCount" => i[:turns] || 0})
  end

  def sync_rpc_result(%{"type" => "get_session_stats"}, _req, ctx) do
    i = info_of(ctx)
    ok(%{"cost" => i[:cost], "contextUsage" => i[:context] || i[:context_usage], "compactions" => i[:compactions] || 0, "turns" => i[:turns] || 0})
  end

  def sync_rpc_result(%{"type" => "get_messages"}, req, _ctx) do
    case req.(%{req: "get_history"}) do
      {:ok, %{"messages" => ms}} -> ok(%{"messages" => ms})
      {:ok, ms} when is_list(ms) -> ok(%{"messages" => ms})
      {:ok, other} -> ok(%{"messages" => List.wrap(other["history"] || other[:messages] || [])})
      {:error, e} -> err("get_messages: #{inspect(e)}")
    end
  end

  # clear_queue: the queued follow-ups (session server) and jcode's pending soft interrupts
  def sync_rpc_result(%{"type" => "clear_queue"}, req, ctx) do
    cleared = case (ctx[:clear] || fn -> {:error, :unsupported} end).() do {:ok, n} -> n; n when is_integer(n) -> n; _ -> nil end
    req.(%{req: "cancel_soft_interrupts"})
    if cleared == nil, do: ok(%{"cleared" => nil, "follow_ups" => "unsupported"}), else: ok(%{"cleared" => cleared})
  end

  def sync_rpc_result(%{"type" => "get_available_models"} = r, req, _ctx),
    do: ok(%{"models" => Catalog.live(req, refresh: r["refresh"] == true, wait_ms: Application.get_env(:polianka, :catalog_refresh_ms, 4_000))})

  def sync_rpc_result(%{"type" => "set_thinking_level"} = r, req, ctx) do
    case level_of(r) do
      nil -> err("set_thinking_level: no level")
      level ->
        case pick_refusal(level, (ctx[:stored] || %{})["model"]) do
          nil -> req_thinking(req, level, %{}, ctx, "pick")
          why -> err(why)
        end
    end
  end

  def sync_rpc_result(%{"type" => "set_model"} = r, req, ctx) do
    case r |> model_of() |> resolve_short(req) do
      {:error, why} -> err(why)
      {:ok, {provider, id}} -> set_model_on(provider, id, r, req, ctx)
    end
  end

  defp set_model_on(provider, id, r, req, ctx) do
    spec = "#{provider}/#{id}"
    cond do
      id in [nil, ""] -> err("set_model: no model")
      why = Catalog.unavailable_after_auth_refresh(req, provider, id, wait_ms: Application.get_env(:polianka, :auth_refresh_ms, 2_000)) -> err(why)
      why = pick_refusal(level_of(r), spec) -> err(why)
      true ->
        base = %{"model" => spec}
        case req.(%{req: "set_model", model: Catalog.model_spec(provider, id)}) do
          {:error, :timeout} -> after_model(Map.merge(base, %{"applies" => "next_request", "queued" => true}), r, req, ctx)
          {:error, e} -> err("#{spec} not applied: #{Catalog.refusal(e)}") |> Map.put("refused", Catalog.refusal(e))
          {:ok, _} -> after_model(base, r, req, ctx)
        end
    end
  end

  defp info_of(ctx), do: (case ctx[:info] && ctx[:info].() do %{} = i -> i; _ -> %{} end)

  # a model switch always sends an effort: the picked level, else the session's stored level for the new model
  defp after_model(base, r, req, ctx) do
    {level, origin} =
      case level_of(r) do
        nil -> {elem(Effort.resolve((ctx[:stored] || %{})["thinking"], base["model"]), 0), "model_switch"}
        l -> {l, "pick"}
      end
    req_thinking(req, level, base, ctx, origin, base["model"])
  end

  defp req_thinking(req, level, base, ctx, origin, model \\ nil) do
    res = thinking_result(Catalog.apply_thinking(req, level), base)
    if res["accepted"] == true and is_function(ctx[:store], 2),
      do: ctx[:store].(reject_nil(%{"model" => model, "thinking" => level}), origin)
    res
  end

  # the reason a picked level is refused for a model (off is not available where thinking is always on)
  defp pick_refusal(nil, _model), do: nil
  defp pick_refusal(level, model) do
    cond do
      level not in Effort.levels() -> "thinking not applied: #{level} is not a thinking level"
      level == "off" and Effort.always_on?(model) -> "thinking not applied: off is not available on #{model}"
      true -> nil
    end
  end

  defp thinking_result({:ok, l}, base), do: ok(Map.put(base, "level", l))
  defp thinking_result({:queued, l}, base), do: ok(Map.merge(base, %{"level" => l, "applies" => "next_request", "queued" => true}))
  defp thinking_result({:error, e}, base), do: base |> Map.merge(err("thinking not applied: #{e}")) |> Map.put("refused", e)

  defp level_of(r), do: (case r["level"] || r["thinking"] do l when is_binary(l) and l != "" -> l; _ -> nil end)

  # provider/modelId, or model as "provider/id", "provider:id" or a bare id
  defp model_of(%{"modelId" => id} = r) when is_binary(id) and id != "", do: {Catalog.provider_key(r["provider"] || Catalog.provider_of_model(id)), id}
  defp model_of(%{"model" => m}) when is_binary(m) and m != "" do
    case Regex.run(~r{^([^/:]+)[/:](.+)$}, m) do
      [_, p, id] -> {Catalog.provider_key(p), id}
      _ -> {Catalog.provider_of_model(m), m}
    end
  end
  defp model_of(_), do: {nil, nil}

  # A short name ("sonnet", "opus") or an id is checked against the session's live catalog before it is
  # sent: a name jcode does not list is an error that names it and lists the valid ones (before, it went
  # on to jcode, which refused it at connect time, or passed silently when the list was empty).
  defp resolve_short({"jcode", id}, req) when is_binary(id) and id != "" do
    rows = Catalog.live(req)
    case Polianka.Tools.Models.resolve(id, rows) do
      {:ok, %{"provider" => p, "id" => i}, _} -> {:ok, {Catalog.provider_key(p), i}}
      {:error, _} -> {:error, Polianka.Tools.Models.unknown_model(id, rows)}
    end
  end
  # a provider-qualified model (anthropic/..., openai/...) is sent as it is: jcode's own checks report it
  defp resolve_short(pair, _req), do: {:ok, pair}

  @doc false
  def rpc_requests(r) do
    level = case r["level"] || r["thinking"] do "minimal" -> "low"; l when is_binary(l) -> Catalog.effort(l); l -> l end
    case r["type"] do
      # a web send (prompt + streamingBehavior steer) steers a running turn; idle, Session.Server makes it a send
      "prompt" when :erlang.map_get("streamingBehavior", r) == "steer" -> [{:steer, r["message"]}]
      t when t in ["prompt", nil] -> [{:send, r["message"]}]
      # After turn: waits for the running turn to end (the session server holds it)
      "follow_up" -> [{:follow_up, r["message"]}]
      "steer" -> [{:steer, r["message"]}]
      "compact" -> [{:request, %{req: "compact"}}]
      "abort" -> if(r["send_now"] == true, do: [:send_now], else: [{:request, reject_nil(%{req: "cancel", stopped_by: r["stopped_by"]})}])
      "set_thinking_level" -> if(level, do: [{:request, %{req: "set_reasoning_effort", effort: level}}], else: [{:error, "set_thinking_level: no level"}])
      "set_model" ->
        model = if(is_binary(r["modelId"]), do: Catalog.model_spec(r["provider"], r["modelId"]), else: r["model"])
        [{:request, %{req: "set_model", model: model}}] ++
          if(level, do: [{:request, %{req: "set_reasoning_effort", effort: level}}], else: [])
      "get_available_models" -> [{:error, "get_available_models needs a session that answers requests"}]
      t -> [{:error, "unknown rpc type #{inspect(t)}"}]
    end
  end

  defp rpc(st, s, r, cid \\ nil, actor \\ nil) do
    m = mod(st)
    id = s["id"]
    # a hub command with no agent actor is Lili's: the session server marks it "[Lili · time]"
    actor = if actor in [nil, "lili"] and is_binary(cid), do: "human", else: actor
    # the hub command id lands on the durable user event (the transcript shows the prompt once);
    # the actor ("human" when Lili sent it) feeds the human-only tool checks (hub_delegate, hub_session)
    imgs = if is_map(r) and is_list(r["images"]) and r["images"] != [], do: r["images"]
    rem = if is_map(r) and is_binary(r["reminder"]) and r["reminder"] != "", do: r["reminder"]
    send = fn msg ->
      cond do
        (is_binary(cid) or is_binary(actor) or imgs != nil or rem != nil) and function_exported?(m, :send_message, 3) ->
          m.send_message(id, msg, cmd_id: cid, actor: actor, images: imgs, reminder: rem)
        rem != nil -> m.send_message(id, rem <> "\n\n" <> msg)
        true -> m.send_message(id, msg)
      end
    end
    results = for req <- rpc_requests(r) do
      case req do
        {:send, msg} when is_binary(msg) -> send.(msg)
        {:follow_up, msg} when is_binary(msg) ->
          if function_exported?(m, :send_message, 3),
            do: m.send_message(id, msg, cmd_id: cid, actor: actor, images: imgs, reminder: rem, after_turn: true),
            else: send.(msg)
        {:steer, msg} when is_binary(msg) ->
          cond do
            (is_binary(cid) or is_binary(actor) or imgs != nil) and function_exported?(m, :steer, 3) -> m.steer(id, msg, cmd_id: cid, actor: actor, images: imgs)
            function_exported?(m, :steer, 2) -> m.steer(id, msg)
            match?(%{status: :idle}, safe_info(m, id)) -> send.(msg)
            true -> m.request(id, %{req: "soft_interrupt", content: msg, urgent: false})
          end
        # a switch waits for the session's connection (a raw request sent while it connects was dropped)
        {:request, %{req: rq} = body} when rq in ["set_model", "set_reasoning_effort"] ->
          res = request_when_connected(m, id, body, System.monotonic_time(:millisecond) + connect_wait_ms())
          if rq == "set_reasoning_effort", do: log_effort(st, s, body.effort, r["origin"] || "switch", effort_outcome(res))
          res
        {:request, body} -> m.request(id, body)
        # Send now (TS sendNow): queued follow-ups go in urgently, the turn is never cancelled
        :send_now -> if function_exported?(m, :send_now, 1), do: m.send_now(id), else: Logger.warning("edge runtime: rpc #{id} send_now unsupported")
        other -> Logger.warning("edge runtime: rpc #{id} skipped #{inspect(other)}")
      end
    end
    # the first failure decides (Outbox retries :noproc/:errored/:timeout until the session is back)
    Enum.find(results, :ok, &match?({:error, _}, &1))
  end

  # the session starts on its spawn's model and thinking level (an adopted one: what the TS host ran).
  # A session is :connecting for several seconds after start (create_session), and Session.Server refuses
  # raw requests until then, so each request waits for the connection (a refusal used to be dropped
  # silently and the session ran on jcode's config default, opus low). The model goes out as the
  # provider-qualified spec the picker path sends (`claude:<id>`).
  defp restore_model(st, m, sid, s, origin) do
    deadline = System.monotonic_time(:millisecond) + Application.get_env(:polianka, :restore_model_wait_ms, 180_000)
    {provider, id} = model_of(%{"model" => s["model"]})
    # a stored or configured model is checked against the live catalog (a short name is resolved there)
    checked =
      if id in [nil, ""] or not function_exported?(m, :call, 3),
        do: {:ok, {provider, id}},
        else: resolve_short({provider, id}, fn body -> call_when_connected(m, sid, body, deadline, true) end)
    model_reqs =
      case checked do
        # a model jcode does not list: the session says so and keeps jcode's default, no silent switch
        {:error, why} ->
          model_note(st, s, why)
          []
        {:ok, {p, i}} -> if(i in [nil, ""], do: [], else: [%{req: "set_model", model: Catalog.model_spec(p, i)}])
      end
    # the stored effort is always sent (launch_effort is never nil): a spawn, a restart replay and a relaunch alike
    reqs = model_reqs ++ [%{req: "set_reasoning_effort", effort: launch_effort(s)}]

    for body <- reqs do
      res = request_when_connected(m, sid, body, deadline)
      if body.req == "set_reasoning_effort", do: log_effort(st, s, body.effort, origin, effort_outcome(res))

      case res do
        :ok -> :ok
        {:ok, _} -> :ok
        other ->
          if body.req == "set_model",
            do: model_note(st, s, "#{body.model} not applied: #{inspect(other, limit: 5)}"),
            else: effort_note(st, s, "#{body.effort} not applied: #{inspect(other, limit: 5)}")
      end
    end
  end

  # the session row says why its model or effort is not the one asked for (and the log keeps it)
  defp model_note(st, s, why), do: setting_note(st, s, "model", why)
  defp effort_note(st, s, why), do: setting_note(st, s, "effort", why)

  # a reattached session (its jcode daemon kept running) gets its planned effort again: origin replay, logged
  defp replay_effort(st, s, off_once?) do
    deadline = System.monotonic_time(:millisecond) + Application.get_env(:polianka, :restore_model_wait_ms, 180_000)
    # the model jcode reports now: the boot row can still say "unknown" (its model arrives at the reattach)
    model = live_model(mod(st), s["id"]) || s["model"]
    {level, reason} = replay_level(s["thinking"], model, off_once?)
    # a replaced stored level is written back, so the row shows the level that is sent
    if reason do
      Logger.warning("edge runtime: #{s["id"]} stored thinking #{inspect(s["thinking"])} on #{inspect(model)} replaced by #{level} (#{reason})")
      publish(st, s, "session.status", %{"thinking" => level})
    end
    body = %{req: "set_reasoning_effort", effort: Effort.wire(level)}
    res = request_when_connected(mod(st), s["id"], body, deadline)
    log_effort(st, Map.put(s, "model", model), body.effort, "replay", effort_outcome(res))
    if match?({:error, _}, res), do: effort_note(st, s, "#{body.effort} not applied: #{inspect(res, limit: 5)}"), else: :ok
  end

  # a stored off is replaced once at the first boot after the fix (off_once_ids); Effort.resolve keeps it otherwise
  defp replay_level("off", model, true), do: {Effort.planned(model), :off_once}
  defp replay_level(stored, model, _off_once?), do: Effort.resolve(stored, model)

  # the model a live jcode session reports (nil until it has reported one)
  defp live_model(m, id) do
    case safe_info(m, id) do
      %{model: model} when is_binary(model) and model not in ["", "unknown"] -> model
      _ -> nil
    end
  end

  # every effort sent to jcode lands in the hub event log (session.effort): what, why (origin) and the outcome
  defp log_effort(st, s, effort, origin, outcome) do
    publish(st, s, "session.effort", reject_nil(%{"effort" => effort, "origin" => origin, "model" => s["model"], "outcome" => outcome}))
  end

  defp effort_outcome({:error, e}), do: "error: #{inspect(e, limit: 5)}"
  defp effort_outcome(_), do: "ok"

  defp setting_note(st, s, what, why) do
    Logger.warning("edge runtime: #{s["id"]} #{what} not set: #{why}")
    publish(st, s, "session.status", %{"status_detail" => "#{what} not set: #{why}"})
  end

  defp request_when_connected(m, sid, body, deadline) do
    r = try do m.request(sid, body) catch k, e -> {:error, {k, e}} end

    case r do
      {:error, {:not_connected, _}} = e -> retry_request(m, sid, body, deadline, e)
      {:error, {:exit, {:noproc, _}}} = e -> retry_request(m, sid, body, deadline, e)
      r -> r
    end
  end

  defp retry_request(m, sid, body, deadline, e) do
    if System.monotonic_time(:millisecond) >= deadline do
      e
    else
      Process.sleep(Application.get_env(:polianka, :restore_model_poll_ms, 200))
      request_when_connected(m, sid, body, deadline)
    end
  end

  # The owner's watch scope: {:ok, %{sandbox: input | nil, roots: [path]}}, or {:error, why} naming the step that
  # failed. A sandboxed check is refused with that reason, never a bare "unknown".
  defp host_scope(st, o) do
    case st.sessions[o] do
      %{"cwd" => cwd} = s when is_binary(cwd) ->
        with {:ok, run, sbx} <- scope_sandbox(st, o, s),
             do: {:ok, %{sandbox: sbx, roots: scope_roots(run, sbx, cwd, s)}}

      %{} ->
        {:error, "session #{o} has no folder (cwd) in the hub"}

      _ ->
        {:error, "the runtime holds no record of session #{o}"}
    end
  rescue
    e -> {:error, "its scope could not be read (#{Exception.message(e)})"}
  end

  # the run dir and sandbox input: the live server's when it holds both; otherwise rebuilt from the session's
  # launch options (its access record), so a server that lost its sandbox input still checks sandboxed
  defp scope_sandbox(st, o, s) do
    # a slow session server gets 1 s, then the launch options answer: a watch check never waits on it for 5 s
    case quick_info(mod(st), o, 1_000) do
      %{run: run, sandbox: %{} = sbx} when is_binary(run) -> {:ok, run, sbx}
      _ -> rebuilt_sandbox(st, s)
    end
  end

  defp rebuilt_sandbox(st, s) do
    opts = session_opts(st, s)
    run = opts[:run]
    sbx = Polianka.Session.Server.sandbox_input(opts)

    cond do
      not is_binary(run) ->
        {:error, "its run dir is not set"}

      sbx == nil and Polianka.Sandbox.Session.enabled?() and not Polianka.Sandbox.Session.none_allowed?(s["role"]) ->
        {:error, "its sandbox input is missing (sandboxing is on, role #{s["role"] || "child"})"}

      true ->
        {:ok, run, sbx}
    end
  rescue
    e -> {:error, "its launch options could not be built (#{Exception.message(e)})"}
  end

  defp scope_roots(run, sbx, cwd, s) do
    # one source: Polianka.Access (the session's record, sandbox.json, plus its own folders; without a record the
    # defaults cover a session launched before records existed)
    rec = Polianka.Safe.run(:access_read, fn -> Polianka.Access.read(run) end, nil)
    Polianka.Access.host_roots(rec, %{cwd: cwd, name: s["name"], run: run,
      topic_root: Polianka.Session.Server.topic_folder(cwd), private_tmp: is_map(sbx) && sbx[:private_tmp] || nil})
  end

  defp safe_info(m, id), do: (try do m.info(id) catch _, _ -> nil end)
  # a hint only (a log line, a scope read, a periodic check): never wait long on a busy session server; nil when it
  # does not answer within ms (default 250 ms)
  defp quick_info(m, id, ms \\ 250) do
    if Code.ensure_loaded?(m) and function_exported?(m, :info, 2),
      do: (try do m.info(id, ms) catch _, _ -> nil end),
      else: safe_info(m, id)
  end

  defp broker_card?(st, id) when is_binary(id) do
    String.starts_with?(id, "br") and
      (try do
         Polianka.Broker.get(st.o[:broker] || Polianka.Broker, id) != nil
       catch
         :exit, _ -> false
       end)
  end

  defp broker_card?(_, _), do: false

  defp answer_ask(c, a, st) do
    with_live(c, st, fn s ->
      text = Prompts.answer_text(a)
      m = mod(st)
      root = st.roots[s["topic"]]
      ask = Map.merge(%{"id" => a["ask"], "session" => s["id"]}, a["ask_record"] || %{})
      kids = routing_children(st.sessions, s["topic"])
      # an action card is owned by the topic's Actions.Server (its outcome is the one message);
      # any other ask (not open there) takes the normal answer path
      actions = Hosts.actions(s["topic"])
      # a missing actor is never a human approval (a delegated answer carries args.actor "manager")
      by = if(delegated?(a) and not human_actor?(c), do: "manager", else: c["actor"] || a["actor"] || a["by"] || "unknown")
      by = if by == "lili", do: "human", else: by
      run(st, fn ->
        case is_pid(actions) && action_answer(actions, a, by) do
          :ok -> :ok
          {:error, e} when e in [:not_human, :unknown_option] -> Logger.warning("edge runtime: action answer #{a["ask"]} rejected: #{e}")
          _ -> deliver_answer(m, s, root, ask, text, a, kids)
        end
      end)
    end)
  end

  defp action_answer(pid, a, by) do
    Polianka.Actions.Server.answer(pid, a["ask"], %{"by" => by, "via" => a["via"], "option" => a["option"] || a["answer"], "text" => a["text"]})
  catch
    :exit, _ -> :error
  end

  @doc """
  C31 (TS restartPending): the topic's sessions for `AskRouting`, each with `restart_pending`
  while an access change waits for its turn to end (the answer is held until the restart).
  """
  def routing_children(sessions, topic),
    do: sessions |> Map.values() |> Enum.filter(&(&1["topic"] == topic)) |> Map.new(&{&1["id"], %{"restart_pending" => &1["access_pending_restart"] == true}})

  defp deliver_answer(m, s, root, ask, text, a, kids) do
    begin = fn ->
        handler? = ask["irreversible_class"] in ["access", "action"]
        # the session may be gone (restart): an exit falls back to the root route / a message
        case if(handler? and is_pid(root), do: :route, else: catch_exit(fn -> answer_ref(m, s["id"], text, ask) end)) do
          :ok -> :ok
          # TS deliverAnswer: routed by the topic root (manager: follow-up/steer, child, held, handlers)
          _ when is_pid(root) -> Polianka.Root.Server.deliver_answer(root, ask, text, a, %{children: kids, manager_idle: idle?(m, s["id"])})
          _ ->
            case catch_exit(fn -> m.send_message(s["id"], text) end) do
              :error -> Logger.error("edge runtime: answer to #{ask["id"]} for #{s["id"]} lost: session not reachable")
              r -> r
            end
        end
    end
    begin.()
  end

  # bugs.md #6: the answer names its card (and the tool call the card came from), so it resolves only
  # that pending question; a host module without answer/3 (test fakes) keeps the old call
  defp answer_ref(m, sid, text, ask) do
    Code.ensure_loaded(m)
    if function_exported?(m, :answer, 3), do: m.answer(sid, text, ask["call_id"] || ask["id"]), else: m.answer(sid, text)
  end

  # ------------------------------------------------------------ helpers

  # A model / thinking choice is recorded on the session (its next start runs it) and shown on its row at once:
  # a session that is not running (stopped, idle after a restart, not started yet) answers "applies next_start"
  # instead of refusing; a live one also gets the switch now.
  defp record_choice(st, c, r, live) do
    sid = sid(c)
    case choice_for(st.sessions[sid] || %{}, r) do
      {:error, e} -> {err(e), st}
      {:ok, r} ->
        choice = reject_nil(%{"model" => r["type"] == "set_model" && model_choice(r) || nil, "thinking" => level_of(r)})
        case st.sessions[sid] do
          %{"status" => stt} = s when stt not in @live and choice != %{} ->
            st = update(st, sid, choice)
            publish(st, s, "session.status", choice)
            {ok(reject_nil(%{"session" => sid, "applies" => "next_start", "model" => choice["model"], "level" => choice["thinking"]})), st}
          %{} when choice != %{} -> live.(update(st, sid, choice), r)
          _ -> live.(st, r)
        end
    end
  end

  # what a switch stores and sends: a pick is checked for its model; a model switch without a pick sends the
  # session's stored level resolved for the new model (never low by default, never off where thinking is always on)
  defp choice_for(s, r) do
    model = if(r["type"] == "set_model", do: model_choice(r) || s["model"], else: s["model"])
    pick = level_of(r)
    cond do
      pick != nil and pick not in Effort.levels() ->
        {:error, "thinking not applied: #{pick} is not a thinking level (#{Enum.join(Effort.levels(), ", ")})"}
      pick == "off" and Effort.always_on?(model) ->
        {:error, "thinking not applied: off is not available on #{model}"}
      pick != nil ->
        {:ok, Map.put(r, "origin", "pick")}
      r["type"] == "set_model" ->
        {level, _} = Effort.resolve(s["thinking"], model)
        {:ok, Map.merge(r, %{"level" => level, "origin" => "model_switch"})}
      true ->
        {:ok, r}
    end
  end

  defp model_choice(%{"modelId" => id} = r) when is_binary(id) and id != "",
    do: if(is_binary(r["provider"]) and r["provider"] != "", do: "#{r["provider"]}/#{id}", else: id)
  defp model_choice(%{"model" => m}) when is_binary(m) and m != "", do: m
  defp model_choice(_), do: nil

  defp with_live(c, st, f) do
    sid = sid(c)
    case st.sessions[sid] do
      nil -> {err("unknown session #{inspect(sid)}"), st}
      %{"status" => s} when s not in @live -> {err("session #{sid} is #{s}"), st}
      s -> f.(s); {ok(%{"session" => sid}), st}
    end
  end

  defp catch_exit(f) do
    f.()
  catch
    :exit, _ -> :error
  end

  defp handoff_step(st, sid, f) do
    case st.sessions[sid] do
      %{} = s ->
        h0 = Polianka.Edge.Handoff.get(s)
        {h, acts} = f.(h0)
        if h == h0 and acts == [], do: st, else: Enum.reduce(acts, update(st, sid, %{"handoff" => h}), &handoff_act(&2, sid, &1))
      _ -> st
    end
  end

  defp handoff_act(st, sid, {:resolved, outcome}) do
    publish(st, st.sessions[sid], "session.handoff", %{"outcome" => outcome})
    st
  end
  defp handoff_act(st, sid, {:prep, text}) do
    m = mod(st)
    if live?(st, sid), do: run(st, fn -> custom_send(m, sid, text, true) end)
    st
  end
  defp handoff_act(st, sid, {:switch, note, quality}) do
    s = st.sessions[sid]
    h = Polianka.Edge.Handoff.get(s)
    k = (h["k"] || 0) + 1
    m = mod(st)
    if live?(st, sid) do
      kick = Polianka.Edge.Handoff.kickoff(s["name"] || sid, sid, k, note)
      run(st, fn -> m.request(sid, %{req: "clear"}); m.send_message(sid, kick) end)
    end
    publish(st, s, "session.handoff", %{"outcome" => "done", "k" => k, "note" => note, "quality" => quality,
      "trigger" => h["trigger"], "approved" => h["approved"]})
    update(st, sid, %{"handoff" => Polianka.Edge.Handoff.finished(h)})
  end

  # a message for a session: ordered per session and retried while its server is briefly gone
  # (relaunch, hot reload); fire-and-forget run/2 lost these on :noproc
  defp deliver(st, sid, f, opts \\ []) do
    if st.o[:deliver] == :inline, do: run(st, f), else: Polianka.Edge.Outbox.deliver(sid, f, opts)
    :ok
  end

  # H9/H5: a message the hub accepted that the outbox gave up on is not left showing "delivered":
  # input.delivered with how "failed" turns its bubble into "not sent" with Resend
  defp delivery_failed(st, s, c, cid) do
    fn why ->
      Logger.warning("edge runtime: message #{inspect(cid)} to #{s["id"]} not delivered: #{inspect(why, limit: 5)}")
      publish(st, s, "input.delivered", reject_nil(%{"node" => s["id"], "cmd" => cid, "via" => c["via"], "how" => "failed", "reason" => inspect(why, limit: 5)}))
    end
  end

  defp run(_st, f) do
    # the start is a synchronous call into the one Polianka.Tasks supervisor: time it on its own
    timed("run start_child", "edge", fn ->
      {:ok, _} = Task.Supervisor.start_child(Polianka.Tasks, fn ->
        try do
          f.()
        catch
          k, e -> Logger.warning("edge runtime: command task #{k}: #{inspect(e, limit: 10)}")
        end
      end)
    end)
    :ok
  end

  defp sid(c), do: c["session"] || c["node"]

  defp mod(st), do: st.o[:session] || Polianka.Session.Server
  defp start_fun(o), do: o[:start] || (&Polianka.Session.Supervisor.start/1)
  defp stop_fun(o), do: o[:stop] || (&Polianka.Session.Supervisor.stop/1)
  defp release_fun(o), do: o[:release] || (&Polianka.Session.Supervisor.finish/2)

  defp live_adopted(st, topic),
    do: for(s <- Map.values(st.sessions), s["topic"] == topic, s["adopted"], s["status"] in @live, do: s["id"]) |> Enum.sort()

  # rewrite each held lock's heartbeat (pid = this BEAM); one lost to someone
  # else is dropped and logged, never fought over
  defp beat_locks(st, booted \\ false) do
    lost = for {t, %{"path" => p, "gen" => g}} <- st.locks, Polianka.Adopt.Lock.beat(p, g) != :ok, do: t
    if lost != [], do: :ok = EdgeStore.kv_put(st.db, "locks", Map.drop(st.locks, lost))
    st = Enum.reduce(lost, %{st | locks: Map.drop(st.locks, lost)}, &release_lost(&2, &1, booted))
    Process.send_after(self(), :beat, st.o[:lock_every] || 15_000)
    st
  end

  # root.lock lost (TS took it, or removed it): TS may run this topic's hosts now, so
  # its adopted sessions must not stay attached: stop them (at init nothing runs
  # yet: no reattach), mark them released and hand the topic to TS, persisted
  defp release_lost(st, t, booted) do
    sids = live_adopted(st, t)
    Logger.error("edge runtime: root.lock for topic #{t} was taken by someone else; released to ts: #{Enum.join(sids, ",")}")
    st =
      Enum.reduce(sids, st, fn sid, st ->
        if booted, do: release_fun(st.o).(sid, st.sessions[sid]["run"] || default_run(st))
        update(st, sid, %{"status" => "released", "reason" => "lock_lost"})
      end)
    runtimes = Map.put(st.runtimes, t, "ts")
    :ok = EdgeStore.kv_put(st.db, "runtimes", runtimes)
    if f = st.o[:publish], do: f.(nil, t, %{"type" => "lock_lost", "topic" => t, "released" => sids})
    %{st | runtimes: runtimes}
  end

  # A finished session's private sandbox tmp (<run>/tmp) goes once no live session uses its
  # run dir: reap the daemon first (its process must have exited), then delete, in a task.
  defp clean_tmp_after(st, s, why) do
    run = run_of(st, s)
    if st.o[:tmp_cleanup] != false and
         TmpCleanup.run_idle?(with_runs(st), run, default_run(st)) do
      reap = st.o[:reap] || (&Polianka.Jcode.Daemon.reap/1)
      background(fn -> reap.(run); TmpCleanup.clean_all([run], why) end)
    end
  end

  # boot: runs whose sessions all finished before the restart
  defp boot_tmp_sweep(st) do
    if st.o[:tmp_cleanup] != false do
      runs = TmpCleanup.idle_runs(with_runs(st), default_run(st))
      if runs != [], do: background(fn -> TmpCleanup.clean_all(runs, "boot sweep") end)
    end
  end

  defp background(f) do
    Task.Supervisor.start_child(Polianka.Tasks, f)
  catch
    :exit, _ -> :ok
  end

  defp runtime_of(st, topic), do: Map.get(st.runtimes, topic, st.o[:default_runtime] || "elixir")

  @doc "The runtime flag (`ts` | `adopting` | `elixir`) of `topic`."
  def runtime(server \\ __MODULE__, topic), do: GenServer.call(server, {:runtime, topic}, @call_ms)

  @doc "C12: register a process node (`name`, `mode`, `parent`, `process`); returns its id."
  def register_process(server \\ __MODULE__, spec), do: GenServer.call(server, {:register_process, spec}, @call_ms)

  @doc "C12: update a process node's status."
  def process_status(server \\ __MODULE__, sid, status, detail, proc),
    do: GenServer.call(server, {:process_status, sid, status, detail, proc}, @call_ms)

  defp publish(st, s, type, payload) do
    ev = %{"type" => type, "node" => s["id"], "payload" => payload}
    case st.o[:publish] do
      f when is_function(f, 3) -> f.(s["id"], s["topic"], ev)
      _ ->
        link = st.o[:link] || Polianka.EdgeLink.Client
        # :link_mod is the Polianka.EdgeLink.Adapter implementation (a Mox mock in tests)
        adapter = st.o[:link_mod] || Polianka.EdgeLink.Client
        if is_pid(link) or Process.whereis(link), do: adapter.publish_nowait(link, s["id"], s["topic"], ev)
    end
  end

  # every session row write lands here: the fast lane reads rows from the mirror, and rows reach runtime.db in a
  # debounced batch (flush_sessions/1), one row per session instead of a rewrite of every session
  defp put(st, s) do
    reg_sid(s["id"])
    sid = s["id"]
    new? = not Map.has_key?(st.sessions, sid)
    mput(st.mirror, {:row, sid}, s)
    st = %{st | sessions: Map.put(st.sessions, sid, s), dirty: MapSet.put(st.dirty, sid), index_dirty: st.index_dirty or new?}
    st |> mirror_base() |> schedule_flush()
  end

  defp update(st, sid, attrs) do
    case st.sessions[sid] do
      nil -> st
      s -> put(st, Map.merge(s, attrs))
    end
  end

  # R9 (TS root.ts sessionDeltaToRoot / onLedgerChange): hidden next-turn notes. They are kept on
  # the session ("notes") and prepended to its next prompt; no turn is triggered by them.
  # TS inbox.ts: at most 40 entries of 8000 chars (the oldest go first), handed over as a passive
  # message (no turn) at the earliest idle moment: idle now, or when the running turn settles.
  @note_max 40
  @note_chars 8000
  defp add_note(st, sid, kind, text) do
    case st.sessions[sid] do
      nil -> st
      s ->
        text = if String.length(text) > @note_chars, do: String.slice(text, 0, @note_chars - 1) <> "…", else: text
        notes = Enum.take((s["notes"] || []) ++ [%{"kind" => kind, "text" => text}], -@note_max)
        st = update(st, sid, %{"notes" => notes})
        if s["in_turn"] == true, do: st, else: drain_notes(st, sid)
    end
  end

  # hand the queued notes over passively when the session is live; kept otherwise
  defp drain_notes(st, sid) do
    case st.sessions[sid] do
      %{"notes" => [_ | _] = notes} ->
        if live?(st, sid) do
          m = mod(st)
          text = notes_prefix(notes)
          run(st, fn -> custom_send(m, sid, text, false) end)
          update(st, sid, %{"notes" => []})
        else
          st
        end
      _ -> st
    end
  end

  defp session_delta(st, s, text) do
    me = s["id"]
    case topic_root(st, s["topic"]) do
      %{"id" => rid} when rid != me -> add_note(st, rid, "polianka.session_delta", text)
      _ -> st
    end
  end

  defp ledger_delta(st, topic, author, payload) do
    line =
      case payload do
        %{"kind" => "entry", "entry" => e} -> "+ #{e["type"]} [#{e["id"]}] #{String.slice(to_string(e["text"]), 0, 300)}"
        %{"kind" => "status", "status" => %{"target" => t} = x} -> "- [#{t}] no longer applies (#{x["op"]})"
        _ -> nil
      end
    if line do
      text = "[polianka] Ledger update (binding like your ledger card):\n" <> line
      for {id, s} <- st.sessions, s["topic"] == topic, id != author, s["status"] in @live, reduce: st do
        st -> add_note(st, id, "polianka.ledger_delta", text)
      end
    else
      st
    end
  end

  @doc false
  def notes_prefix(notes), do: notes |> Enum.map(& &1["text"]) |> Polianka.Notice.join()

  defp with_notes(st, sid, %{"message" => msg} = r) when is_binary(msg) and :erlang.map_get("type", r) in ["prompt", "follow_up"] do
    case st.sessions[sid] do
      %{"notes" => [_ | _] = notes} -> {Map.put(r, "message", notes_prefix(notes) <> "\n\n" <> msg), update(st, sid, %{"notes" => []})}
      _ -> {r, st}
    end
  end

  defp with_notes(st, _sid, r), do: {r, st}

  defp ok(m), do: Map.put(m, "accepted", true)
  defp err(e), do: %{"accepted" => false, "error" => e}
  defp reject_nil(m), do: m |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()
  defp now, do: System.os_time(:millisecond)

  # --- ETS mirror: what the caller-side fast lane reads. Written only by this process (put/2, mirror_base/1,
  # the view task, the {:dyn_sent, sid} dedupe); read by any caller.

  # one table per runtime process, named after its pid, so a caller holding either the pid or the registered name finds it
  defp mirror_table(pid) when is_pid(pid), do: :"edge mirror #{inspect(pid)}"

  defp mirror_for(server) when is_pid(server), do: mirror_table(server)

  defp mirror_for(server) when is_atom(server) and not is_nil(server) do
    case Process.whereis(server) do
      pid when is_pid(pid) -> mirror_table(pid)
      _ -> nil
    end
  end

  defp mirror_for(_server), do: nil

  defp mget(tab, key) do
    case :ets.lookup(tab, key) do
      [{_, v}] -> v
      [] -> nil
    end
  end

  defp mput(tab, key, v), do: :ets.insert(tab, {key, v})

  defp mirror_all(st) do
    Enum.each(st.sessions, fn {sid, s} -> mput(st.mirror, {:row, sid}, s) end)
    mirror_base(st)
  end

  # opts, runtimes and autonomy: what a fast-lane caller needs besides the session row
  defp mirror_base(st) do
    mput(st.mirror, :base, %{o: st.o, runtimes: st.runtimes, autonomy: st.autonomy})
    st
  end

  # Commands queued in this process's mailbox per session (:any for commands without one). A message takes the
  # fast lane only when nothing is queued for its session, so sends to one session keep their order.
  defp inflight(nil, _cmd, _dir), do: :ok

  defp inflight(tab, cmd, dir) when is_map(cmd) do
    key = {:inflight, sid(cmd) || :any}
    try do
      if dir == :inc,
        do: :ets.update_counter(tab, key, {2, 1}, {key, 0}),
        else: :ets.update_counter(tab, key, {2, -1, 0, 0}, {key, 0})
    rescue
      ArgumentError -> :ok
    end
    :ok
  end

  defp inflight(_tab, _cmd, _dir), do: :ok

  defp inflight_count(tab, sid), do: mget(tab, {:inflight, sid}) || 0

  defp call_cmd(server, cmd) do
    inflight(mirror_for(server), cmd, :inc)
    timed(cmd_label(cmd), cmd_caller(cmd), fn -> GenServer.call(server, {:cmd, cmd}, call_ms()) end)
  end

  defp cmd_label(c) when is_map(c) do
    r = c["rpc"] || c["args"] || c
    t = if is_map(r), do: r["type"]
    if t, do: "#{c["op"]}/#{t}", else: "#{c["op"]}"
  rescue
    _ -> "cmd"
  end

  defp cmd_label(_), do: "cmd"

  defp cmd_caller(c) when is_map(c), do: "via #{inspect(c["via"])} actor #{inspect(c["actor"])}"
  defp cmd_caller(_), do: "?"

  # a runtime call (or a caller's wait for one) slower than @slow_ms is logged with its name and caller
  defp timed(label, caller, fun) do
    t0 = System.monotonic_time(:millisecond)
    try do
      fun.()
    after
      ms = System.monotonic_time(:millisecond) - t0
      if ms > @slow_ms, do: Logger.warning("edge runtime slow call: #{label} took #{ms} ms (caller #{caller})")
    end
  end

  defp apply_guarded(cmd, st) do
    apply_cmd(cmd["op"], cmd, st)
  rescue
    e -> {err(Exception.message(e)), st}
  end

  # runtime.db keeps one row per session ("s:<id>") and an index of ids. A db from before that keeps every
  # session in one "sessions" blob: read once, and every row is migrated on the first flush.
  defp load_sessions(db) do
    case EdgeStore.kv_get(db, "session_index") do
      ids when is_list(ids) ->
        rows = ids |> Enum.map(&{&1, EdgeStore.kv_get(db, "s:" <> &1)}) |> Enum.filter(fn {_, r} -> is_map(r) end)
        {Map.new(rows), false}
      _ ->
        {EdgeStore.kv_get(db, "sessions") || %{}, true}
    end
  end

  defp flush_sessions(%{dirty: dirty, index_dirty: idx} = st) do
    if MapSet.size(dirty) == 0 and not idx do
      st
    else
      rows =
        Enum.flat_map(dirty, fn sid ->
          case st.sessions[sid] do
            %{} = s -> [{"s:" <> sid, s}]
            _ -> []
          end
        end)
      pairs = if idx, do: [{"session_index", Map.keys(st.sessions)} | rows], else: rows
      case EdgeStore.kv_put_many(st.db, pairs) do
        :ok -> %{st | dirty: MapSet.new(), index_dirty: false}
        {:error, e} ->
          Logger.error("edge runtime: session rows not saved, retrying: #{inspect(e)}")
          schedule_flush(st)
      end
    end
  end

  defp schedule_flush(%{flush_ref: nil} = st), do: %{st | flush_ref: Process.send_after(self(), :flush_sessions, @flush_ms)}
  defp schedule_flush(st), do: st

  # --- caller-side fast lane. A plain message to a live session is delivered by the caller's process: the
  # runtime is not involved, so a busy runtime does not delay it. Anything else is :miss and takes the runtime path.

  defp fast_message(server, cmd) when is_map(cmd) do
    with true <- message_cmd?(cmd),
         sid when is_binary(sid) <- sid(cmd),
         pid when is_pid(pid) <- if(is_pid(server), do: server, else: Process.whereis(server)),
         {:ok, st} <- fast_state(mirror_table(pid), sid, pid) do
      timed(cmd_label(cmd), cmd_caller(cmd), fn -> fast_deliver(st, sid, cmd) end)
    else
      _ -> :miss
    end
  end

  defp fast_message(_server, _cmd), do: :miss

  defp fast_state(tab, sid, pid) do
    with %{} = row <- mget(tab, {:row, sid}),
         true <- fast_row?(row),
         0 <- inflight_count(tab, sid),
         0 <- inflight_count(tab, :any),
         %{} = base <- mget(tab, :base),
         st = %{o: base.o, mirror: tab, server: pid, sessions: %{sid => row}, runtimes: base.runtimes, autonomy: base.autonomy, roots: %{}, view_busy: MapSet.new()},
         false <- held?(st, sid),
         true <- runtime_of(st, row["topic"]) in [nil, "elixir"] do
      {:ok, st}
    else
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp fast_row?(row) do
    row["status"] == "live" and row["stopped_by"] == nil and row["notes"] in [nil, []] and row["pending_rpc"] in [nil, []]
  end

  # the send_live path for a plain message: same delivery and same reply, minus the runtime's bookkeeping,
  # which is cast back to the runtime afterwards. Once delivered, nothing may fall back (that would send twice).
  defp fast_deliver(st, sid, c) do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    cid = c["cmd_id"] || c["id"]
    note_human(st, sid, r, c)
    rn = with_prompt_refresh(st, sid, r)
    {reply, _} =
      with_live(c, st, fn s ->
        deliver(st, sid, fn -> rpc(st, s, rn, cid, c["actor"]) end, on_fail: delivery_failed(st, s, c, cid))
      end)
    if reply["accepted"] do
      try do
        reply = busy_reply(reply, st, sid)
        how = if reply["queued"], do: "queued"
        if input_publish(st, sid, r, c, cid, how), do: GenServer.cast(st.server, {:fast_book, sid, r, cid})
        {:ok, reply}
      catch
        _, _ -> {:ok, reply}
      end
    else
      {:ok, reply}
    end
  end

  # J36: hold/unhold the session's queued sends; a session that isn't running is a no-op
  @doc false
  def safe_held(id, held?) do
    if function_exported?(Polianka.Session.Server, :set_held, 2) and Registry.lookup(Polianka.Registry, {:session, id}) != [] do
      Polianka.Session.Server.set_held(id, held?)
    end
  catch
    _, _ -> :ok
  end

  defp studio_turn_ended(sid, st) do
    me = self()
    case st.sessions[sid] do
      %{"studio_open" => %{} = open, "cwd" => cwd} = s when is_binary(cwd) ->
        background(fn ->
          case (try do Polianka.Studio.Turns.finish(cwd, sid, open) rescue e -> Logger.warning("edge runtime: studio turn #{sid}: #{Exception.message(e)}"); nil end) do
            %{} = t -> send(me, {:studio_turn, sid, s["name"] || sid, t})
            _ -> :ok
          end
        end)
        {:noreply, update(st, sid, %{"studio_open" => nil})}
      %{"studio_open" => "pending"} -> {:noreply, update(st, sid, %{"studio_open" => nil})}
      _ -> {:noreply, st}
    end
  end
end
