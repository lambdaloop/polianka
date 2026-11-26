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
    * `release` - stops a session (daemon reaped) and marks it `released`.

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
  @vsn 6

  alias Polianka.Edge.Handoff
  alias Polianka.Edge.Router
  alias Polianka.Edge.Runtime.{Answers, Cmd, Launch, Mirror, Models, Notes, Roots, Rpc, Sessions, Stale}
  alias Polianka.Edge.Runtime.Confirm
  alias Polianka.Edge.Runtime.Restarts
  alias Polianka.Edge.Runtime.State
  alias Polianka.Edge.Runtime.TmpCleanup
  alias Polianka.EdgeStore
  alias Polianka.Jcode.Builds
  alias Polianka.Jcode.Effort
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util

  @call_ms 5_000
  # a manager's prompt refresh is only a hint: never let a slow root view hold this process (and every
  # command queued behind it) for the whole call; a refresh that timed out rides the next message
  # the manager's prompt view is cached (prompt_view/2): an older view is refreshed in the background
  @view_refresh_ms 2_000
  # session rows reach runtime.db in batches at most this often (flush_sessions/1)
  @flush_ms 500
  # a runtime call (or a caller's wait for one) slower than this is logged with its name and caller

  @doc false
  def call_ms, do: (Polianka.Config.get(:runtime_call_ms) || @call_ms)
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
    case Roots.sync_rpc(cmd) do
      nil ->
        case Mirror.fast_message(server, cmd) do
          {:ok, reply} -> reply
          :miss -> Router.dispatch(cmd, fn -> via_runtime(server, cmd) end)
        end
      r -> Rpc.sync(server, cmd, r)
    end
  catch
    # The runtime process was busy for the whole call (it is one process serving every session). The call
    # stays in its mailbox and is applied when it gets to it, so a message is never "not sent": it is
    # queued, and the hub shows it queued until the session confirms it.
    :exit, {:timeout, _} -> timed_out(server, cmd)
    :exit, e -> %{"accepted" => false, "error" => "runtime unavailable: #{inspect(e, limit: 5)}"}
  end

  defp via_runtime(server, cmd) do
    r = Cmd.call_cmd(server, cmd)
    if cmd["op"] == "resume" and cmd["wait"] != false and match?(%{"accepted" => true}, r),
      do: Sessions.await_start(server, sid(cmd), r, Map.get(cmd, "wait_ms", 30_000)),
      else: r
  end

  @doc false
  def timed_out(server, cmd) do
    cond do
      message_cmd?(cmd) ->
        Map.merge(%{"accepted" => true, "queued" => true, "session" => sid(cmd), "detail" => "queued: the runtime is busy, delivering as soon as it is free"}, Confirm.waiting("runtime_busy"))

      match?(%{"type" => t} when t in ["set_model", "set_thinking_level"], Roots.sync_rpc(cmd)) ->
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

  # moved helpers (kept until the state split)
  defdelegate rpc_requests(a0), to: Polianka.Edge.Runtime.SyncRpc
  defdelegate sync_rpc_result(a0, a1, a2), to: Polianka.Edge.Runtime.SyncRpc

  # ------------------------------------------------------------ server

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :root)
    File.mkdir_p!(root)
    # trap exits so terminate/2 closes the sqlite handle (a restart would otherwise hit 'database is locked')
    Process.flag(:trap_exit, true)
    db = EdgeStore.open(opts[:db] || Path.join(root, "runtime.db"))
    {sessions, legacy?} = load_sessions(db)
    migrate_runtime_keys(db)
    autonomy = Sessions.load_autonomy(db)

    tab = :ets.new(mirror_table(self()), [:named_table, :public, :set, read_concurrency: true])
    dirty = if legacy?, do: MapSet.new(Map.keys(sessions)), else: MapSet.new()
    st = State.new(%{o: opts, db: db, root: root, sessions: sessions, autonomy: autonomy, mirror: tab, server: self(), dirty: dirty, index_dirty: legacy?})
    mirror_all(st)
    Enum.each(Map.keys(sessions), &Roots.reg_sid/1)
    # a stop cut short by a restart leaves "stopping" set: finish it here so a held resume is not stuck
    for {sid, %{"stopping" => true}} <- sessions, do: send(self(), {:stop_done, sid})
    Roots.arm_root_watch(opts)
    st = if legacy?, do: schedule_flush(st), else: st
    if Keyword.get(opts, :boot, true), do: {:ok, st, {:continue, :boot}}, else: {:ok, st}
  end

  @impl true
  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  def handle_continue(:boot, st) do
    st = Models.migrate_legacy_effort(st)
    st = Enum.reduce(for({id, %{"completing" => %{}}} <- st.sessions, do: id), st, &Sessions.finalize_pending(&2, &1))
    live =
      st.sessions |> Map.values()
      |> Enum.filter(&(&1["status"] in @live))
      |> Enum.sort_by(& &1["id"])
    # roots first: reattached managers and children get the composed root prompt
    # at most @boot_roots topic roots start at once; the rest wait in st.boot_roots until a slot frees
    {:noreply, boot_children(Map.put(st, :boot_roots, Enum.filter(live, &(&1["role"] in ["manager", "root"]))))}
  end

  # reattach the live sessions and relaunch the half-spawned ones, once no topic root is still starting
  # (with the async-io flag off the roots are already up here)
  @doc false
  def boot_children(st) do
    st = boot_roots(st)

    if Map.get(st, :boot_roots, []) != [] or Enum.any?(Map.keys(st.io), &match?({:root, _}, &1)) do
      Process.send_after(self(), {:io_boot}, 25)
      st
    else
      live = st.sessions |> Map.values() |> Enum.filter(&(&1["status"] in @live)) |> Enum.sort_by(& &1["id"])
      {ready, half} = Enum.split_with(live, &is_binary(&1["cwd"]))
      boot_reattach(st, ready, Models.off_once_ids(st))
      Enum.each(ready, &Roots.attached(st, &1))
      boot_tmp_sweep(st)
      # a spawn that never got its cwd: run it again (idempotent on the session id)
      # (one that never ran a turn still gets its task card as its first prompt)
      Enum.reduce(half, st, fn s, st -> Launch.launch(st, s, Sessions.kickoff?(s)) end)
    end
  end

  @boot_roots 4

  defp boot_roots(st) do
    {now, later} = Enum.split(Map.get(st, :boot_roots, []), max(@boot_roots - Enum.count(Map.keys(st.io), &match?({:root, _}, &1)), 0))
    st = Enum.reduce(now, Map.put(st, :boot_roots, later), &Roots.ensure_root(&2, &1))
    # roots that started inline (flag off) took no slot: the rest follow at once
    if later != [] and now != [] and not Enum.any?(Map.keys(st.io), &match?({:root, _}, &1)), do: boot_roots(st), else: st
  end

  defp boot_reattach(_st, [], _once_off), do: :ok

  defp boot_reattach(st, ready, once_off) do
    o = st.o
    boot = Keyword.merge([start: start_fun(o), edge: o[:edge]], o[:boot_opts] || [])
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      # prompts (root view call + prompt files) are built here, off the runtime process
      specs = Enum.map(ready, &Launch.with_prompt(Launch.session_opts(st, &1), st, &1))
      r = Polianka.Session.Boot.reattach(specs, boot)
      Logger.info("edge runtime: reattached #{length(r.started)} sessions")
      # a reattached jcode keeps the effort it had (its own default may be low): the planned effort is sent again
      ready
      |> Task.async_stream(&Models.replay_effort(st, &1, MapSet.member?(once_off, &1["id"])), max_concurrency: 5, timeout: :infinity, ordered: false)
      |> Stream.run()
    end)
  end

  # every callback runs inside a telemetry span (SlowLog records any over 1 s, tagged by message)
  @impl true
  def handle_call(msg, from, st), do: span(:call, msg, fn -> do_call(msg, from, st) end)

  @impl true
  def handle_cast(msg, st), do: span(:cast, msg, fn -> do_cast(msg, st) end)

  @impl true
  def handle_info(msg, st), do: span(:info, msg, fn -> do_info(msg, st) end)

  defp span(kind, msg, fun) do
    tag = msg_tag(kind, msg)
    :telemetry.span([:polianka, :edge, :runtime, :msg], %{kind: kind, tag: tag}, fn -> {fun.(), %{kind: kind, tag: tag}} end)
  end

  defp msg_tag(kind, {op, %{} = cmd}) when op in [:cmd, :cmd_async], do: "#{kind}:#{op}:#{Cmd.cmd_label(cmd)}"
  defp msg_tag(kind, msg) when is_tuple(msg) and tuple_size(msg) > 0 and is_atom(elem(msg, 0)), do: "#{kind}:#{elem(msg, 0)}"
  defp msg_tag(kind, msg) when is_atom(msg), do: "#{kind}:#{msg}"
  defp msg_tag(kind, _), do: "#{kind}:other"

  defp do_call(:sessions, _f, st), do: {:reply, st.sessions, st}
  defp do_call({:root, topic}, _f, st), do: {:reply, st.roots[topic], st}

  defp do_call({:cmd, cmd}, _f, st) when is_map(cmd) do
    {reply, st} = Cmd.timed(Cmd.cmd_label(cmd), Cmd.cmd_caller(cmd), fn -> Cmd.apply_guarded(cmd, st) end)
    inflight(st.mirror, cmd, :dec)
    {:reply, reply, mirror_base(st)}
  end

  defp do_call({:cmd, _}, _f, st), do: {:reply, err("bad command"), st}

  defp do_call({:start_view, sid}, _f, st), do: {:reply, {mod(st), get_in(st.sessions, [sid, "status"])}, st}

  defp do_call({:studio_checkpoint, sid}, _f, st) do
    case Sessions.studio_cwd(st, sid) do
      cwd when is_binary(cwd) -> {:reply, {:snap, cwd}, update(st, sid, %{"studio_open" => "pending"})}
      _ -> {:reply, :none, st}
    end
  end

  # a synchronous rpc (model catalog, model / thinking switch) runs in the caller: the session to ask
  defp do_call({:live_session, cmd}, _f, st) do
    sid = sid(cmd)
    reply =
      case st.sessions[sid] do
        nil -> {:error, err("unknown session #{inspect(sid)}")}
        # a model / thinking choice for a session not running is recorded for its next start
        %{"status" => s} when s not in @live ->
          if match?(%{"type" => t} when t in ["set_model", "set_thinking_level"], Roots.sync_rpc(cmd)),
            do: :record, else: {:error, err("session #{sid} is #{s}")}
        _ -> {:ok, sid, mod(st), st.sessions[sid]}
      end
    {:reply, reply, st}
  end

  defp do_call(msg, f, st), do: do_call_2(msg, f, st)

  # a switch the picker sent to a live session, once jcode accepted it: the session keeps the level it runs
  defp do_call_2({:stored_choice, sid, choice, origin}, _f, st) do
    case st.sessions[sid] do
      nil ->
        {:reply, :ok, st}

      s ->
        st = update(st, sid, choice)
        publish(st, s, "session.status", choice)
        if choice["thinking"], do: Models.log_effort(st, s, Effort.wire(choice["thinking"]), origin, "ok")
        {:reply, :ok, st}
    end
  end

  defp do_call_2({:host_who, sid}, _f, st) do
    reply =
      case st.sessions[sid] do
        nil -> nil
        s ->
          mode = s["mode"] || get_in(s, ["spawn", "mode"]) || "build"
          %{name: s["name"] || sid, mode: mode, manager: s["role"] in ["manager", "root"], topic: s["topic"]}
      end
    {:reply, reply, st}
  end

  defp do_call_2(msg, f, st), do: do_call_2_2(msg, f, st)

  defp do_call_2_2({:host_wake, owner, text}, _f, st) do
    if Roots.live?(st, owner) and Sessions.held?(st, owner),
      do: {:reply, :delivered, Sessions.hold_input(st, owner, text, true)},
      else: host_wake(st, owner, text)
  end

  defp do_call_2_2({:host_owner, o}, _f, st) do
    reply =
      case st.sessions[o] do
        %{"status" => s, "parent" => p} when s not in @live and is_binary(p) ->
          if Roots.live?(st, p), do: {p, "stopped"}, else: {o, nil}
        _ -> {o, nil}
      end
    {:reply, reply, st}
  end

  defp do_call_2_2(msg, f, st), do: do_call_3(msg, f, st)

  # J29 (TS jcode-host deliver): a root-injected custom message, deduped by msg_id; triggerTurn false
  # goes in without a reply (jcode send_message no_reply), else it joins the turn or starts one.
  # The hub gets a custom transcript entry (c_<msg_id>) and an input.delivered ack.
  # credo:disable-for-next-line
  defp do_call_3({:custom_deliver, sid, f}, _f, st) do
    s = st.sessions[sid]
    id = to_string(f["msg_id"] || "m_#{System.unique_integer([:positive])}")
    seen = (s && s["custom_seen"]) || []
    cond do
      s == nil -> {:reply, {:error, :unknown_session}, st}
      id in seen -> {:reply, {:ok, %{"msg_id" => id, "dup" => true}}, st}
      not Roots.live?(st, sid) -> {:reply, {:error, :not_live}, st}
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

  defp do_call_3(msg, f, st), do: do_call_3_2(msg, f, st)

  defp do_call_3_2({:host_cwd, o}, _f, st), do: {:reply, get_in(st.sessions, [o, "cwd"]), st}

  # watch checks and log reads for session `o` (bug review HIGH/MED): its sandbox input (nil when it
  # runs unsandboxed) and the folders it may read; nil when unknown or the sandbox can't be resolved
  defp do_call_3_2({:host_scope, o}, _f, st), do: {:reply, Launch.host_scope(st, o), st}
  # while the topic's root (and with it the hosts) is starting, the caller waits for the start instead of reading nil
  defp do_call_3_2({:hosts, topic}, from, st), do: Roots.hosts_call(st, topic, from)

  # C12 (TS children.ts registerProcess): a process node under `parent`; a stopped one with the
  # same name+parent is reused (working, "starting") instead of a new node
  defp do_call_3_2({:register_process, spec}, _f, st) do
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

  defp do_call_3_2(msg, f, st), do: do_call_3_3(msg, f, st)

  defp do_call_3_3(msg, f, st), do: do_call_4(msg, f, st)

  # C12 (TS children.ts processStatus)
  defp do_call_4({:process_status, sid, status, detail, proc}, _f, st) do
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

  defp do_info({:studio_turn, sid, name, t}, st) do
    if s = st.sessions[sid] do
      n = length(t["files"])
      publish(st, s, "studio.turn", Map.put(t, "takeaway", "#{name}: #{n} file(s) changed +#{t["added"]} −#{t["deleted"]}"))
    end
    {:noreply, st}
  end

  # credo:disable-for-next-line
  defp do_info({:spawned, sid, attrs}, st) do
    # paused/stopped while it was starting: that wins over the late "live"
    attrs = if attrs["status"] == "live" and get_in(st.sessions, [sid, "status"]) in ["paused", "stopped", "complete", "archived"], do: Map.delete(attrs, "status"), else: attrs
    st = update(st, sid, attrs)
    s = st.sessions[sid]
    # live is not yet connected: the session server publishes its state on connect (its "starting" came with
    # the spawn or adopt).
    # No status is published here: it could land after that connect and leave the row stuck at "starting"
    if s && attrs["status"] == "live", do: Roots.attached(st, s)
    st = if s && attrs["status"] == "live", do: Restarts.flush_pending_rpc(st, s), else: st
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

  defp do_info(msg, st), do: do_info_2(msg, st)

  defp do_info_2(msg, st) when is_tuple(msg) and elem(msg, 0) in [:io_done, :io_deadline, :DOWN, :io_boot],
    do: {:noreply, Roots.io_info(msg, st)}

  # a topic root died: start it again from its saved state (unconfirmed manager messages are re-sent)
  defp do_info_2({:EXIT, pid, reason}, st) do
    case Enum.find(st.roots, fn {_, p} -> p == pid end) do
      {topic, _} -> {:noreply, Stale.root_died(%{st | roots: Map.delete(st.roots, topic)}, topic, reason)}

      nil ->
        case Enum.find(st.hosts, fn {_, p} -> p == pid end) do
          {topic, _} -> {:noreply, Roots.hosts_died(%{st | hosts: Map.delete(st.hosts, topic)}, topic, reason)}
          nil -> {:noreply, st}
        end
    end
  end

  defp do_info_2(msg, st), do: do_info_2_2(msg, st)

  defp do_info_2_2({:restart_hosts, topic}, st),
    do: {:noreply, Enum.find_value(Map.values(st.sessions), st, &(&1["topic"] == topic && &1["role"] in ["manager", "root"] && &1["status"] in @live && Roots.ensure_hosts(st, &1)))}

  defp do_info_2_2({:restart_root, topic}, st),
    do: {:noreply, Enum.find_value(Map.values(st.sessions), st, &(&1["topic"] == topic && &1["role"] in ["manager", "root"] && Roots.ensure_root(st, &1)))}

  defp do_info_2_2({:access_restart, sid}, st), do: {:noreply, Restarts.access_restart(st, sid)}
  defp do_info_2_2({:access_boundary_hit, sid}, st), do: {:noreply, Sessions.boundary_hit(st, sid)}
  defp do_info_2_2({:access_restart_idle, sid}, st), do: {:noreply, Sessions.idle_fallback(st, sid)}
  # the relaunch of a session whose launch is still in flight waits for it (see access_restart/3)
  defp do_info_2_2({:access_restart, sid, deadline}, st), do: {:noreply, Restarts.access_restart(st, sid, deadline)}
  defp do_info_2_2({:finalize_complete, sid}, st), do: {:noreply, Sessions.finalize_pending(st, sid)}
  defp do_info_2_2({:stop_done, sid}, st), do: {:noreply, Sessions.stop_done(st, sid)}
  defp do_info_2_2({:root_handler, kind, ask, ans}, st), do: {:noreply, Restarts.apply_root_handler(st, kind, ask, ans)}

  defp do_info_2_2(:root_watch, st) do
    Roots.arm_root_watch(st.o)
    st = Cmd.timed("tick root_watch", "timer", fn -> Roots.root_watch(st) end)
    st = Cmd.timed("tick rehome_shared", "timer", fn -> Restarts.rehome_shared(st) end)
    st = Cmd.timed("tick respec_live", "timer", fn -> Restarts.respec_live(st) end)
    st = Cmd.timed("tick builds_watch", "timer", fn -> Stale.builds_watch(st) end)
    st = rearm_stale(st)
    {:noreply, mirror_base(st)}
  end

  defp do_info_2_2({:resume_closed, sid}, st) do
    case st.sessions[sid] do
      %{"status" => "paused", "status_reason" => "manager_close"} = s ->
        Logger.info("edge runtime: #{sid} resumes (its manager reopened)")
        {_, st} = Sessions.do_resume(sid, s, st)
        {:noreply, mirror_base(st)}

      _ ->
        {:noreply, st}
    end
  end

  defp do_info_2_2(msg, st), do: do_info_3(msg, st)

  defp do_info_3(:flush_sessions, st), do: {:noreply, flush_sessions(%{st | flush_ref: nil})}
  defp do_info_3({:root_looks, looks}, st), do: {:noreply, Roots.apply_root_looks(st, looks)}
  defp do_info_3({:rehome_looks, looks}, st), do: {:noreply, Restarts.apply_rehome_looks(st, looks)}

  # the build probe of every live session (builds_watch/1): kept for relaunch_stale's dry run and health
  defp do_info_3({:builds_looks, snap}, st) do
    Builds.put(snap)

    {topics, st} =
      st |> Map.put(:builds, snap) |> Map.put(:builds_at, System.os_time(:second)) |> Map.delete(:builds_probing) |> Map.pop(:topic_stale, MapSet.new())

    # a manager restart or resume that came before the first probe queues its topic's children now
    {:noreply, Enum.reduce(topics, st, fn topic, acc -> Stale.queue_topic_stale(acc, topic) end)}
  end

  defp do_info_3({:respec_done, ref}, st) do
    {:noreply, if(st.respec.busy == ref, do: put_in(st.respec.busy, nil), else: st)}
  end

  defp do_info_3(msg, st), do: do_info_3_2(msg, st)

  # a live child whose sandbox spec no longer matches its access (a grant, or sandbox code changed by a
  # hot load) is relaunched at its next tool call (respec_live/1)
  defp do_info_3_2({:respec_stale, sid, why}, st) do
    case st.sessions[sid] do
      %{"status" => "live"} = s ->
        done = st.respec.done
        cond do
          s["access_pending_restart"] == true -> {:noreply, st}
          # the same mismatch right after a relaunch for it: the compare is wrong, not the sandbox;
          # never loop relaunching a working session
          Map.get(done, sid) == why ->
            Logger.warning("edge runtime: #{sid} sandbox still differs after a relaunch (#{why}); not relaunching again")
            {:noreply, put_in(st.respec.seen[sid], System.monotonic_time(:millisecond) + 86_400_000)}
          true ->
            Logger.info("edge runtime: #{sid} sandbox is stale (#{why}); relaunching its daemon at the next tool call")
            st = put_in(st.respec.done[sid], why)
            st = put_in(st.respec.seen[sid], System.monotonic_time(:millisecond))
            # nobody asked for this relaunch: it waits until the session is idle (no turn, no background
            # task), never cutting a running turn or tool (access-v2-fix shape 2)
            st = update(st, sid, %{"access_pending_restart" => true, "access_now" => nil, "access_boundary" => nil})
            {:noreply, Sessions.restart_when_idle(st, sid)}
        end
      _ -> {:noreply, st}
    end
  end

  defp do_info_3_2(msg, st), do: do_info_4(msg, st)

  defp do_info_4(_m, st), do: {:noreply, st}

  # ---- host library callbacks (Polianka.Edge.Runtime.HostDeps): never block on a hub here
  defp do_cast({:host_publish, sid, type, payload, takeaway}, st) do
    s = st.sessions[sid] || %{"id" => sid}
    payload = if takeaway && is_map(payload), do: Map.put_new(payload, "takeaway", takeaway), else: payload
    publish(st, s, type, payload)
    {:noreply, st}
  end

  defp do_cast({:host_note, sid, text, wake?}, st) do
    m = mod(st)
    if Roots.live?(st, sid) and Sessions.held?(st, sid) and wake? do
      {:noreply, Sessions.hold_input(st, sid, text, true)}
    else
      host_note(st, m, sid, text, wake?)
    end
  end

  # B63/B68: an action with restart_root ended well; the topic's manager relaunches once
  # (a relaunch already pending for it absorbs this one)
  defp do_cast({:host_relaunch_root, sid, why}, st) do
    topic = (st.sessions[sid] || %{})["topic"]
    case is_binary(topic) && Roots.manager_of(st, topic) do
      %{"access_pending_restart" => true} -> {:noreply, st}
      %{} = s -> {:noreply, elem(Stale.relaunch_manager(st, s, "action", why), 1)}
      _ -> {:noreply, st}
    end
  end

  defp do_cast({:review_settled, sid, outcome}, st), do: {:noreply, Roots.review_settled(st, sid, outcome)}
  # C17 (TS children.ts agent_start): the session ran a turn; a lost session can no longer restart afresh
  defp do_cast({:turn_started, sid}, st) do
    case st.sessions[sid] do
      %{"first_turn_at" => t, "in_turn" => true} when is_binary(t) -> {:noreply, st}
      %{"first_turn_at" => t} when is_binary(t) -> {:noreply, update(st, sid, %{"in_turn" => true})}
      %{} -> {:noreply, update(st, sid, %{"first_turn_at" => DateTime.utc_now() |> DateTime.to_iso8601(), "in_turn" => true})}
      _ -> {:noreply, st}
    end
  end

  defp do_cast(msg, st), do: do_cast_2(msg, st)

  # C29 (TS studiort.ts end): the studio turn's record + changed-files chip
  defp do_cast_2({:turn_ended, sid}, st) do
    st = Answers.handoff_step(st, sid, &Handoff.settled/1)
    st = if st.sessions[sid], do: st |> update(sid, %{"in_turn" => false}) |> Notes.drain_notes(sid), else: st
    studio_turn_ended(sid, st)
  end

  # the snapshot of a checkpoint asked for at the first edit; dropped when that turn already ended
  defp do_cast_2({:studio_opened, sid, open}, st) do
    case st.sessions[sid] do
      %{"studio_open" => "pending"} -> {:noreply, update(st, sid, %{"studio_open" => open})}
      _ -> {:noreply, st}
    end
  end

  # C39 (TS children.refreshWork): what lives only in the host (running jobs / sub-agents), kept in the registry
  defp do_cast_2({:work, sid, rt}, st) do
    with %{} = s <- st.sessions[sid], %{} = w <- Polianka.Tools.SessionStatus.work(s, rt) do
      {:noreply, update(st, sid, %{"work" => w})}
    else
      _ -> {:noreply, st}
    end
  end

  # a command whose caller timed out waiting for this process (see timed_out/2)
  defp do_cast_2({:cmd_async, cmd}, st) when is_map(cmd) do
    {_reply, st} = Cmd.timed(Cmd.cmd_label(cmd), Cmd.cmd_caller(cmd), fn -> Cmd.apply_guarded(cmd, st) end)
    inflight(st.mirror, cmd, :dec)
    {:noreply, mirror_base(st)}
  end

  # bookkeeping for a message the caller-side fast lane already delivered (see fast_deliver/3)
  defp do_cast_2({:fast_book, sid, r, cid}, st) do
    case st.sessions[sid] do
      %{} = s -> {:noreply, Sessions.input_book(st, s, r, cid)}
      _ -> {:noreply, st}
    end
  end

  defp do_cast_2(msg, st), do: do_cast_3(msg, st)

  # a manager's cached view went stale: rebuild it in a task (never in this process), one at a time per topic
  defp do_cast_3({:view_refresh, topic}, st) do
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

  defp do_cast_3({:view_done, topic}, st), do: {:noreply, %{st | view_busy: MapSet.delete(st.view_busy, topic)}}
  defp do_cast_3({:harness_cursor, sid, seq, epoch}, st), do: {:noreply, if(st.sessions[sid], do: update(st, sid, %{"last_seq" => seq, "daemon_epoch" => epoch}), else: st)}
  defp do_cast_3(_m, st), do: {:noreply, st}

  defp wake_message(st, s, owner, text) do
    case s["notes"] do
      [_ | _] = notes ->
        msg = Notes.notes_prefix(notes) <> "\n\n" <> Polianka.Notice.compact(text)
        {msg, update(st, owner, %{"notes" => []})}

      _ ->
        {Polianka.Notice.compact(text), st}
    end
  end

  defp wake_send(m, root, owner, msg, text) do
    if is_pid(root), do: Answers.catch_exit(fn -> Polianka.Root.Server.record_wake(root, "watch", text) end)
    m.send_message(owner, msg)
  end

  defp host_wake(st, owner, text) do
    if Roots.live?(st, owner) do
      m = mod(st)
      s = st.sessions[owner]
      # R6: a watch wake that starts a manager turn counts against the root's wake budget (logged, not blocked)
      root = if s["role"] in ["manager", "root"], do: st.roots[s["topic"]]
      # queued notes ride along with the wake (TS: handed over at the earliest moment)
      {msg, st} = wake_message(st, s, owner, text)
      run(st, fn -> wake_send(m, root, owner, msg, text) end)
      {:reply, :delivered, st}
    else
      {:reply, :pending_resume, st}
    end
  end

  @doc false
  def custom_send(m, sid, text, false), do: m.request(sid, %{req: "send_message", content: text, no_reply: true})
  def custom_send(m, sid, text, true) do
    if Roots.idle?(m, sid), do: m.send_message(sid, text), else: m.request(sid, %{req: "soft_interrupt", content: text, urgent: false})
  end

  @doc "J29: deliver a root custom message (`msg_id`, `customType`, `content`, `triggerTurn`) to a session."
  def deliver_custom(server \\ __MODULE__, sid, f), do: GenServer.call(server, {:custom_deliver, sid, f}, @call_ms)

  @doc false
  def host_note(st, m, sid, text, wake?) do
    if Roots.live?(st, sid) do
      run(st, fn ->
        cond do
          wake? -> m.send_message(sid, Polianka.Notice.compact(text))
          not Roots.idle?(m, sid) -> m.request(sid, %{req: "soft_interrupt", content: Polianka.Notice.compact(text), urgent: false})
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
    do: {:ok, State.migrate(st)}

  # ------------------------------------------------------------ ops

  # R38: web topic_settings (llm_ranking, auto_approve_starts, auto_relaunch); `from` makes it undoable
  # project_roots (option C): Lili's approved roots, validated here again and mirrored to the edge
  # projection Polianka.ProjectRoots.for_topic/1 reads (hub_worktree in a sibling repo)
  # TS root.ts:1166-1171 + traceToManager (root.ts:4542): Lili's direct message to a child also reaches the
  # topic manager as a muted, passive line `trace: Lili → <name> "<text>" [<ref>]`. It never wakes the
  # manager: the line is a next-turn note (add_note) and a transcript row (custom, custom_type polianka.trace
  # on the manager). Once per command: a replay with the same command id adds nothing.
  @doc "An answer that would create a standing grant (TS asks.ts:410)."
  defdelegate grant_answer?(a), to: Confirm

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
        Sessions.restart_when_idle(acc, sid)
      end
    end)
  end

  # Lili's agreed default for a session started without a model (ledger 2026-11-25 07:15Z: Haiku 5.5 xhigh)

  # config.toml of a home, read at most once per @config_ttl_ms per file: a spawn runs up to four of these reads
  # inline in the edge runtime, and on the shared NFS home each one can take 100-200 ms under host load.

  # ---- B29/B31/R11: a topic whose manager (its pi root) is gone or parked errored gets relaunched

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

  # H9/H5: a message the hub accepted that the outbox gave up on is not left showing "delivered":
  # input.delivered with how "failed" turns its bubble into "not sent" with Resend
  @doc false
  def delivery_failed(st, s, c, cid) do
    fn why ->
      Logger.warning("edge runtime: message #{inspect(cid)} to #{s["id"]} not delivered: #{inspect(why, limit: 5)}")
      publish(st, s, "input.delivered", reject_nil(%{"node" => s["id"], "cmd" => cid, "via" => c["via"], "how" => "failed", "reason" => inspect(why, limit: 5)}))
    end
  end

  @doc false
  def run(_st, f) do
    # the start is a synchronous call into the one Polianka.Tasks supervisor: time it on its own
    Cmd.timed("run start_child", "edge", fn ->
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

  @doc false
  def mod(st), do: st.o[:session] || Polianka.Session.Server
  @doc false
  def start_fun(o), do: o[:start] || (&Polianka.Session.Supervisor.start/1)
  @doc false
  def stop_fun(o), do: o[:stop] || (&Polianka.Session.Supervisor.stop/1)
  @doc false
  def release_fun(o), do: o[:release] || (&Polianka.Session.Supervisor.finish/2)

  # A finished session's private sandbox tmp (<run>/tmp) goes once no live session uses its
  # run dir: reap the daemon first (its process must have exited), then delete, in a task.
  @doc false
  def clean_tmp_after(st, s, why) do
    run = Launch.run_of(st, s)
    if st.o[:tmp_cleanup] != false and
         TmpCleanup.run_idle?(Launch.with_runs(st), run, Launch.default_run(st)) do
      reap = st.o[:reap] || (&Polianka.Jcode.Daemon.reap/1)
      background(fn -> reap.(run); TmpCleanup.clean_all([run], why) end)
    end
  end

  # boot: runs whose sessions all finished before the restart
  defp boot_tmp_sweep(st) do
    if st.o[:tmp_cleanup] != false do
      runs = TmpCleanup.idle_runs(Launch.with_runs(st), Launch.default_run(st))
      if runs != [], do: background(fn -> TmpCleanup.clean_all(runs, "boot sweep") end)
    end
  end

  @doc false
  def background(f) do
    Task.Supervisor.start_child(Polianka.Tasks, f)
  catch
    :exit, _ -> :ok
  end

  @doc "C12: register a process node (`name`, `mode`, `parent`, `process`); returns its id."
  def register_process(server \\ __MODULE__, spec), do: GenServer.call(server, {:register_process, spec}, @call_ms)

  @doc "C12: update a process node's status."
  def process_status(server \\ __MODULE__, sid, status, detail, proc),
    do: GenServer.call(server, {:process_status, sid, status, detail, proc}, @call_ms)

  @doc false
  def publish(st, s, type, payload) do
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
  @doc false
  def put(st, s) do
    sid = s["id"]; Roots.reg_sid(sid); Polianka.Edge.SessionTable.shadow_put(s)
    new? = not Map.has_key?(st.sessions, sid)
    mput(st.mirror, {:row, sid}, s)
    st = %{st | sessions: Map.put(st.sessions, sid, s), dirty: MapSet.put(st.dirty, sid), index_dirty: st.index_dirty or new?}
    st |> mirror_base() |> schedule_flush()
  end

  @doc false
  def update(st, sid, attrs) do
    case st.sessions[sid] do
      nil -> st
      s -> put(st, Map.merge(s, attrs))
    end
  end

  # R9 (TS root.ts sessionDeltaToRoot / onLedgerChange): hidden next-turn notes. They are kept on
  # the session ("notes") and prepended to its next prompt; no turn is triggered by them.
  # TS inbox.ts: at most 40 entries of 8000 chars (the oldest go first), handed over as a passive
  # message (no turn) at the earliest idle moment: idle now, or when the running turn settles.
  # runtime.db keeps one row per session ("s:<id>") and an index of ids. A db from before that keeps every
  # session in one "sessions" blob: read once, and every row is migrated on the first flush.
  # kv "runtimes"/"locks" belonged to the retired TS hand-over: log topics that were not Elixir-run, then blank both
  defp migrate_runtime_keys(db) do
    case EdgeStore.kv_get(db, "runtimes") do
      %{} = m when map_size(m) > 0 ->
        odd = for {t, r} <- m, r != "elixir", do: "#{t}=#{r}"
        if odd != [], do: Logger.warning("edge runtime: dropping retired runtime flags (now all Elixir): #{Enum.join(odd, ", ")}")
        EdgeStore.kv_put_many(db, [{"runtimes", %{}}, {"locks", %{}}])
      _ -> :ok
    end
  end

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

  defdelegate access_added(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate applied_notice(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate capabilities(), to: Polianka.Edge.Runtime.Launch
  defdelegate child_home(a0, a1), to: Polianka.Edge.Runtime.Launch
  defdelegate config_default_model(a0), to: Polianka.Edge.Runtime.Models
  defdelegate default_run(a0), to: Polianka.Edge.Runtime.Launch
  defdelegate dyn_sig(a0), to: Polianka.Edge.Runtime.Launch
  defdelegate host_dev_dir(a0, a1), to: Polianka.Edge.Runtime.Roots
  defdelegate host_repo(a0, a1), to: Polianka.Edge.Runtime.Roots
  defdelegate human_actor?(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate kickoff?(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate launch_effort(a0), to: Polianka.Edge.Runtime.Models
  defdelegate launch_effort(a0, a1), to: Polianka.Edge.Runtime.Models
  defdelegate named_children(a0, a1, a2, a3), to: Polianka.Edge.Runtime.Sessions
  defdelegate notes_prefix(a0), to: Polianka.Edge.Runtime.Notes
  defdelegate pin_effort(a0, a1), to: Polianka.Edge.Runtime.Models
  defdelegate planned_model(a0, a1), to: Polianka.Edge.Runtime.Models
  defdelegate put_refresh(a0, a1), to: Polianka.Edge.Runtime.Launch
  defdelegate read_config(a0), to: Polianka.Edge.Runtime.Models
  defdelegate root(a0), to: Polianka.Edge.Runtime.Roots
  defdelegate root(a0, a1), to: Polianka.Edge.Runtime.Roots
  defdelegate root_after_turn(a0, a1, a2), to: Polianka.Edge.Runtime.Roots
  defdelegate root_extra(a0, a1, a2, a3, a4), to: Polianka.Edge.Runtime.Roots
  defdelegate routing_children(a0, a1), to: Polianka.Edge.Runtime.Answers
  defdelegate shared_run?(a0, a1), to: Polianka.Edge.Runtime.Restarts
  defdelegate studio_checkpoint(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate studio_checkpoint(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate studio_opened(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate studio_opened(a0, a1, a2), to: Polianka.Edge.Runtime.Sessions
  defdelegate switch_reply_ms(), to: Polianka.Edge.Runtime.Rpc
  defdelegate turn_ended(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate turn_ended(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate turn_started(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate turn_started(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate with_prompt_refresh(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate work(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate work(a0, a1, a2), to: Polianka.Edge.Runtime.Sessions
  defdelegate workdir(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate worktree_dirs(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate write_task_md(a0, a1), to: Polianka.Edge.Runtime.Launch
  defdelegate write_task_md(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate write_task_md(a0, a1, a2, a3), to: Polianka.Edge.Runtime.Launch
end
