defmodule Polianka.Session.Server do
  @adopt_resume "[polianka] Your session moved to the Elixir hub. Your last turn ended without a reply (it failed or was cut off); continue where you left off."
  @moduledoc """
  One agent session (§3.2, §5): a `gen_statem` with states

      connecting -> idle <-> working <-> waiting_ask
            \\________________________________/-> errored

  * `connecting`: a task under `Polianka.Tasks` ensures the private jcode
    daemon and runs `Jcode.Conn.handshake/1` under a deadline; the socket is
    handed to the sibling `Conn` process. The Server never blocks on the
    daemon, so `info/1` and `send_message/2` answer while it connects.
  * `idle` / `working`: one turn at a time. Messages sent while working are
    queued as follow-ups (the bridge holds one pending message) and persisted
    so a node kill does not drop them.
  * `waiting_ask`: the agent called an ask tool; `answer/2` resumes the turn.
  * `errored`: restart budget spent (`Session.Budget`, 5 failures / 60 s) or the
    daemon failed to start 3 times. No reconnects; `send_message/2` returns
    `{:error, :errored}`; `resume/1` resets the budget and reconnects.

  Durable events (`text_done tool_done turn_done turn_failed
  message_accepted`) get deterministic ids (core dedups on them, so a
  restarted Server that re-emits one is harmless) and, with `text_delta`,
  go to `Polianka.EdgeLink.Client.publish/4` (`:link` option). The client
  persists them in edge.db, which is the outbox, and owns retry and ack.
  Without a running client (library mode, tests) they are dropped with a
  debug log, never accumulated here. Every event fans out live to
  subscribers (monitored; dead ones are pruned).

  The state file (`polianka-session.json`) holds only jsid, working,
  follow_ups and turns, written on state transitions, never per event.

  Gate decisions fail closed: a raising Guard or an unknown result becomes
  `{:block, "guard error"}` (`safe_decide/1`).
  """
  @behaviour :gen_statem
  require Logger
  alias Polianka.{Fs, Guard, Metrics}
  alias Polianka.Session.Budget
  alias Polianka.Jcode.{Conn, Daemon}
  alias Polianka.Harness.Jcode.Acks

  @vsn 6
  @connect_ms 120_000
  # H16: hub command ids already taken (a retried delivery is acked, not sent again); persisted
  @seen_cmds_max 2_000
  @git_timeout_ms 2_000
  # per-role heap cap in words (8 bytes): a runaway session is killed (and
  # counted by its budget) instead of taking the node down
  @max_heap_words %{manager: 100_000_000, root: 100_000_000, worker: 25_000_000, default: 50_000_000}
  @max_daemon_starts 3
  @ask_tools ~w(polianka_ask ask_user)
  @continue_text "[polianka] Your context was compacted while you were working and your turn stopped with nothing to resume it. Continue your task from where you left off: re-read your report outline and the ledger refresh above; verify the current state before repeating any side effect."
  @hold_gate "On hold, waiting for Lili. End your turn."
  @hold_tool "On hold. Wait for the manager to resume this session."
  @busy_reply "Already processing a message"
  @studio_edit_tools ~w(bash write edit multiedit apply_patch patch ipython)
  @durable ~w(command.result user text_done tool_done turn_done turn_failed turn_stopped message_accepted queue_update thinking model_change applied launch_failed compaction status context subagent_reconcile guard_decision)

  defmodule Data do
    @moduledoc false
    defstruct vsn: 6, id: nil, home: nil, run: nil, cwd: nil, jcode_bin: nil, policy: %{}, git: "git",
              client: nil, conn: nil, jsid: nil, info: %{}, task: nil, subs: %{}, accept_q: :queue.new(),
              follow_ups: :queue.new(), pending_tools: nil, ask: nil, text: [], events: 0, turns: 0,
              daemon_fails: 0, why: nil, connect_ms: 120_000, owner_token: nil, topic: nil,
              link: Polianka.EdgeLink.Client, published: 0, dropped: 0, backoff_ms: 0,
              bg: MapSet.new(), swaps: 0, bin_check_ms: 5_000, role: nil, tool_ctx: nil, tool_tasks: %{}, adopted: false,
              sandbox: nil, tool_in: %{}

    @type t :: %__MODULE__{vsn: pos_integer(), id: String.t() | nil, turns: non_neg_integer(), events: non_neg_integer()}
  end

  # a too-big jcode history is not read again for this long
  @hist_big_ms 600_000
  # the tools whose gate reads Lili's latest words (last_human): run after a history read
  @adopt_resume "[polianka] Your session moved to the Elixir hub. Your last turn ended without a reply (it failed or was cut off); continue where you left off."
  @human_gated ~w(hub_session hub_delegate)

  # ------------------------------------------------------------ API

  def child_spec(opts),
    do: %{id: :server, start: {__MODULE__, :start_link, [opts]}, restart: :transient}

  def start_link(opts), do: :gen_statem.start_link(via(opts[:id]), __MODULE__, opts, [])
  def via(id), do: {:via, Registry, {Polianka.Registry, {:session, id}}}
  def conn_name(id), do: {:via, Registry, {Polianka.Registry, {:session_conn, id}}}

  def send_message(id, text), do: timed(id, :send_message, fn -> :gen_statem.call(via(id), {:send_message, text}, 15_000) end)

  @doc "Like `send_message/2`; `cmd_id:` (hub command id) is recorded on the durable `user` event."
  def send_message(id, text, opts) when is_binary(text) do
    msg = %{"text" => text}
    msg = if c = opts[:cmd_id], do: Map.put(msg, "cmd_id", to_string(c)), else: msg
    msg = if a = opts[:actor], do: Map.put(msg, "actor", to_string(a)), else: msg
    msg = if v = opts[:via], do: Map.put(msg, "via", to_string(v)), else: msg
    msg = put_images(msg, opts[:images]) |> stamp_human()
    msg = if is_binary(opts[:reminder]) and opts[:reminder] != "", do: Map.put(msg, "reminder", opts[:reminder]), else: msg
    msg = if opts[:after_turn], do: Map.put(msg, "after_turn", true), else: msg
    msg = if map_size(msg) == 1, do: text, else: msg
    timed(id, :send_message, fn -> :gen_statem.call(via(id), {:send_message, msg}, 15_000) end)
  end
  def answer(id, text), do: timed(id, :answer, fn -> :gen_statem.call(via(id), {:answer, text}, 5_000) end)

  @doc """
  Answer the pending ask tool call only if `ref` names it: the jcode call id, its `call_key/2`, or
  the id of the card emitted for it. Any other ref (an unrelated card) gets `{:error, :other_question}`
  and the pending question stays open.
  """
  def answer(id, text, ref), do: timed(id, :answer, fn -> :gen_statem.call(via(id), {:answer, text, ref}, 5_000) end)

  @doc false
  def ask_card_id(key), do: "aq-" <> (:crypto.hash(:sha256, key) |> Base.encode32(case: :lower, padding: false) |> binary_part(0, 16))

  @doc """
  Check now whether the configured jcode binary changed (§8). The daemon is
  replaced only when the session is idle with no background task, queued
  follow-up or pending reply; otherwise the next idle check does it.
  The periodic check runs every `:jcode_bin_check_ms` (default 5 s) while idle.
  """
  def check_binary(id), do: :gen_statem.cast(via(id), :check_binary)

  # turn-path calls report their duration for Polianka.SlowLog (> 1 s is logged)
  defp timed(id, call, f) do
    t0 = System.monotonic_time(:millisecond)
    try do
      f.()
    after
      :telemetry.execute([:polianka, :turn_call], %{ms: System.monotonic_time(:millisecond) - t0}, %{call: call, session: id})
    end
  end
  def resume(id), do: :gen_statem.call(via(id), :resume, 5_000)

  @doc """
  Explicit resume (Lili / the manager asked): an errored session's restart budget and
  backoff are reset, and the call waits up to `timeout` ms for the first start.
  `:ok` (connected), `{:ok, :starting}` (still starting at the deadline) or
  `{:error, reason}` with a short reason when the start failed.
  """
  def resume_wait(id, timeout \\ 30_000) do
    :gen_statem.call(via(id), {:resume_wait, timeout}, timeout + 5_000)
  catch
    :exit, {:noproc, _} -> {:error, "session not running"}
    :exit, {:timeout, _} -> {:ok, :starting}
    :exit, {why, _} -> {:error, "session stopped while starting: #{short_reason(why)}"}
  end
  def info(id, timeout \\ 5_000), do: :gen_statem.call(via(id), :info, timeout)
  @doc "Send a raw jcode request for this session (`%{req: \"cancel\"}`, `set_model`, `soft_interrupt`, ...)."
  def request(id, body), do: :gen_statem.call(via(id), {:request, body}, 5_000)

  @doc """
  Send a jcode request and wait for its reply frame (matched by `reply_to`). `session_id` is
  added unless the body sets it (`session_id: nil` sends none, e.g. notify_auth_changed).
  `{:ok, frame}`, `{:error, message}` for an error reply, or `{:error, :timeout}`.
  """
  def call(id, body, timeout \\ 3_000) do
    ref = make_ref()
    case :gen_statem.call(via(id), {:jcall, body, ref}, 5_000) do
      :ok ->
        receive do
          {:jcall_reply, ^ref, %{"ev" => "error"} = f} -> {:error, f["message"] || f["code"] || "error"}
          {:jcall_reply, ^ref, f} -> {:ok, f}
        after
          timeout -> :gen_statem.cast(via(id), {:jcall_drop, ref}); {:error, :timeout}
        end
      other -> other
    end
  catch
    :exit, e -> {:error, {:unavailable, e}}
  end

  @doc """
  Send now (TS jcode-map.ts sendNow): queued follow-ups go into the running turn at once as urgent
  soft interrupts and a long running tool moves to the background. Never cancels the turn. Idle:
  the next follow-up starts a turn. Returns `{:ok, %{sent:, count:, reason:}}`.
  """
  def send_now(id), do: :gen_statem.call(via(id), :send_now, 10_000)

  @doc "Drop the queued follow-ups (TS clear_queue). Returns `{:ok, count}`."
  def clear_queue(id), do: :gen_statem.call(via(id), :clear_queue, 10_000)

  @doc """
  Lili's prompt for this session, noted by the edge runtime before it is sent: the human-input
  gates (hub_session, hub_delegate) read it even if the send path loses the actor.
  """
  def note_human(id, text) when is_binary(text) do
    :gen_statem.call(via(id), {:note_human, text}, 2_000)
  catch
    :exit, _ -> :error
  end

  @doc "note_human without waiting: the edge runtime must never block on a busy session server."
  def note_human_async(id, text) when is_binary(text), do: :gen_statem.cast(via(id), {:note_human, text})

  @doc """
  The edge runtime is about to stop this session and relaunch its daemon on purpose (an access grant,
  a sandbox respec): the cut turn is resumed after the relaunch, never reported as a failed turn.
  """
  def note_relaunch(id, why) when is_binary(why) do
    :gen_statem.call(via(id), {:note_relaunch, why}, 2_000)
  catch
    :exit, _ -> :error
  end

  @doc "Steer: while a turn runs the text goes into it at the next tool boundary (jcode soft_interrupt) and shows in the transcript; idle, it starts a turn."
  def steer(id, text), do: :gen_statem.call(via(id), {:steer, text}, 15_000)
  @doc "Steer with `images:` ([[mime, base64]] or [%{\"mime\", \"data\"}])."
  def steer(id, text, opts) do
    msg = %{"text" => text}
    msg = if c = opts[:cmd_id], do: Map.put(msg, "cmd_id", to_string(c)), else: msg
    msg = if a = opts[:actor], do: Map.put(msg, "actor", to_string(a)), else: msg
    msg = if v = opts[:via], do: Map.put(msg, "via", to_string(v)), else: msg
    msg = put_images(msg, opts[:images]) |> stamp_human()
    msg = if is_binary(opts[:reminder]) and opts[:reminder] != "", do: Map.put(msg, "reminder", opts[:reminder]), else: msg
    msg = if map_size(msg) == 1, do: text, else: msg
    :gen_statem.call(via(id), {:steer, msg}, 15_000)
  end
  def subscribe(id), do: :gen_statem.call(via(id), {:subscribe, self()}, 5_000)

  @doc "J36: mark the session on hold (autonomy hold): its gate and custom tools refuse until released."
  def set_held(id, held?) when is_boolean(held?), do: :gen_statem.cast(via(id), {:set_held, held?})

  @doc """
  Option E: apply `mfa` ({m, f, args}, applied as is) at the next tool-call boundary: at once
  (`:now`, the caller acts) when no tool call is in flight, else after the in-flight calls return
  or when the next gated call arrives (that gate is held: the restart re-issues it). `:pending`
  means the session applies it. The MFA lives in the session state (no closures).
  """
  def at_tool_boundary(id, {m, f, a} = mfa) when is_atom(m) and is_atom(f) and is_list(a),
    do: :gen_statem.call(via(id), {:at_tool_boundary, mfa}, 5_000)

  @doc "Owner token for this session: 32 random chars, persisted in the session home."
  def owner_token(home) do
    f = Path.join(home, "polianka-owner-token")
    case Fs.read(f) do
      {:ok, t} when byte_size(t) == 32 -> t
      _ ->
        t = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false) |> binary_part(0, 32)
        Fs.mkdir_p!(home)
        tmp = f <> ".tmp"
        Fs.write!(tmp, t)
        File.chmod(tmp, 0o600)
        File.rename!(tmp, f)
        t
    end
  end

  @doc "Heap cap (words) for a session role: `:manager`/`:root`, `:worker`, anything else the default."
  def max_heap_words(role), do: Map.get(@max_heap_words, role && String.to_atom(to_string(role)), @max_heap_words.default)

  # ------------------------------------------------------------ init

  @impl true
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: opts[:max_heap_words] || max_heap_words(opts[:role]), kill: true, error_logger: true})
    d = %Data{
      id: opts[:id], home: opts[:home], run: opts[:run], cwd: opts[:cwd], jcode_bin: opts[:jcode_bin],
      policy: opts[:policy] || %{}, git: opts[:git] || "git", client: opts[:client],
      conn: opts[:conn] || conn_name(opts[:id]), connect_ms: opts[:connect_ms] || @connect_ms,
      topic: opts[:topic] || opts[:id], link: Keyword.get(opts, :link, Polianka.EdgeLink.Client),
      role: opts[:role], tool_ctx: opts[:tool_ctx], adopted: opts[:adopted] == true,
      sandbox: sandbox_input(opts),
      bin_check_ms: opts[:bin_check_ms] || Polianka.Config.get(:jcode_bin_check_ms)
    }
    d = recover(d)
    Budget.started(d.id, self(), :server)
    case Budget.check(d.id) do
      # recent failures (e.g. a daemon that drops the socket right after
      # adopt): back off before reconnecting, so the budget is spent over
      # seconds, not in a tight loop
      :ok -> {:ok, :connecting, %{d | backoff_ms: backoff(length(Budget.failures(d.id)))}}
      :exhausted ->
        Logger.error("session #{d.id}: #{Budget.max()} failures in #{Budget.window_s()} s, errored")
        {:ok, :errored, %{d | why: :restart_budget}}
    end
  end

  # ------------------------------------------------------------ state enter

  @impl true
  def handle_event(:enter, _old, :connecting, d) do
    me = self()
    conn = d.conn
    args = connect_args(d)
    wait = d.backoff_ms
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn ->
      if wait > 0, do: Process.sleep(wait)
      connect(%{args | deadline: args.deadline + wait}, conn, me)
    end)
    Process.put(:connect_step, {:start, now()})
    Process.put(:connect_t0, now())
    # the chat's "Starting up" row lasts from this connect until connected/3 publishes the settled state: same process, so the order holds
    # the starting publish overwrites an errored status: remember it so the resume says so (connected/3)
    d = if match?({"errored", _}, Map.get(d, :last_status)), do: Map.put(d, :resumed_from_error, true), else: d
    d = if match?({"starting", _}, Map.get(d, :last_status)), do: d, else: put_status(d, {"starting", nil})
    # Progress, not a flat deadline: every finished connect step (daemon ready, handshake...) re-arms the
    # stall timer, so a connect that is slow but moving is never killed and restarted from scratch (which
    # threw its progress away and looped forever on a busy host). The state timeout is the hard cap.
    {:keep_state, %{d | task: task, backoff_ms: 0},
     [{:state_timeout, d.connect_ms * 4 + wait, :connect_deadline}, {{:timeout, :connect_stall}, d.connect_ms + wait, :stall}]}
  end

  # audit R7: errored is not terminal. A transient cause (restart budget, daemon start failures)
  # is retried with exponential backoff and jitter (30 s -> 30 min); the attempt count is persisted
  # so a supervisor restart does not reset it. A missing binary, a bad cwd or a lost adopted session stays parked.
  def handle_event(:enter, _old, :errored, d) do
    Metrics.event(d.id, :errored, %{why: inspect(d.why)})
    # the session row says errored (with why), never the stale "stopped" of before a resume
    d = put_status(d, {"errored", short_reason(d.why)})
    d = reply_waiters(d, {:error, short_reason(d.why)})
    # C40: the final launch failure reports errored (TS setErrored + errored report), once per errored run
    d = if match?({:daemon_start, _}, d.why) and Map.get(d, :errored_attempts, 0) == 0,
          do: fanout(d, %{"ev" => "launch_failed", "reason" => inspect(d.why), "name" => Map.get(d, :name),
                          "role" => d.role && to_string(d.role), "id" => "#{d.id}:launch_failed:#{System.system_time(:millisecond)}"}),
          else: d
    case retry_plan(d) do
      {:stop, why} ->
        {:keep_state, fanout(d, %{"ev" => "session_errored", "reason" => inspect(d.why), "status" => "errored", "retry" => false, "permanent" => why})}
      {:retry, ms} ->
        n = Map.get(d, :errored_attempts, 0)
        at = System.system_time(:millisecond) + ms
        Logger.warning("session #{d.id}: errored (#{inspect(d.why)}), retry #{n + 1} in #{ms} ms")
        d = fanout(d, %{"ev" => "session_errored", "reason" => inspect(d.why), "status" => "errored", "retry" => true,
                        "attempt" => n + 1, "retry_in_ms" => ms, "next_attempt_at" => iso(at)})
        {:keep_state, Map.put(d, :next_attempt_at, at), [{{:timeout, :errored_retry}, ms, :retry}]}
    end
  end

  def handle_event(:enter, _old, :idle, d), do: {:keep_state_and_data, [{{:timeout, :bin_check}, d.bin_check_ms, :check}]}
  def handle_event(:enter, _old, _state, _d), do: :keep_state_and_data

  # ------------------------------------------------------------ binary swap (§8)

  def handle_event({:timeout, :bin_check}, :check, :idle, d), do: maybe_swap(d, [{{:timeout, :bin_check}, d.bin_check_ms, :check}])
  def handle_event({:timeout, :bin_check}, :check, _st, _d), do: :keep_state_and_data
  def handle_event(:cast, :check_binary, :idle, d), do: maybe_swap(d, [])
  def handle_event(:cast, :check_binary, _st, _d), do: :keep_state_and_data

  # ------------------------------------------------------------ connect

  def handle_event(:info, {ref, result}, :connecting, %{task: %Task{ref: ref}} = d) do
    Process.demonitor(ref, [:flush])
    d = %{d | task: nil}
    case result do
      {:ok, sock, info, how} ->
        :ok = Conn.adopt(d.conn, sock, info, self())
        connected(d, info, how)
      {:error, {:daemon, why}} ->
        n = d.daemon_fails + 1
        Logger.warning("session #{d.id}: daemon start failed (#{n}/#{@max_daemon_starts}): #{inspect(why)}")
        # C40: a failed launch is retried after a short pause (TS launchRetryMs), not in a tight loop;
        # a missing binary or a bad cwd parks at once (retrying cannot fix it)
        cond do
          n >= @max_daemon_starts or permanent_cause(d) != nil ->
            {:next_state, :errored, %{d | daemon_fails: n, why: {:daemon_start, why}}}
          true ->
            {:repeat_state, Map.put(%{d | daemon_fails: n, backoff_ms: launch_retry_ms()}, :launch_retried, true)}
        end
      {:error, :no_tool_gate} ->
        Logger.error("session #{d.id}: this jcode build lacks session_tool_gate, parking")
        {:next_state, :errored, %{d | why: {:no_tool_gate, d.jsid}}}
      {:error, :unknown_session} when d.adopted ->
        # an adopted session (imported from an older home) keeps its jcode session: never start a fresh one
        Logger.warning("session #{d.id}: adopted jcode session #{d.jsid} is gone, parking (no fresh session)")
        {:next_state, :errored, %{d | why: {:attach_failed, d.jsid}}}
      {:error, :unknown_session} ->
        # jcode lost the session (fresh daemon home): start over, report the turn lost
        write_state(%{d | jsid: nil})
        {:repeat_state, %{d | jsid: nil}}
      {:error, why} ->
        connect_errored(d, {:connect_failed, why})
    end
  end

  def handle_event(:info, {:DOWN, ref, :process, _, why}, :connecting, %{task: %Task{ref: ref}} = d),
    do: connect_errored(%{d | task: nil}, {:connect_crashed, why})

  def handle_event(:state_timeout, :connect_deadline, :connecting, d) do
    if d.task, do: Task.Supervisor.terminate_child(Polianka.Tasks, d.task.pid)
    Logger.warning("session #{d.id}: connect hard cap hit after step #{inspect(elem(Process.get(:connect_step, {:none, 0}), 0))}")
    connect_errored(%{d | task: nil}, :connect_timeout)
  end

  # no connect step finished for connect_ms: the task is stuck
  def handle_event({:timeout, :connect_stall}, :stall, :connecting, d) do
    if d.task, do: Task.Supervisor.terminate_child(Polianka.Tasks, d.task.pid)
    {step, _} = Process.get(:connect_step, {:none, 0})
    Logger.warning("session #{d.id}: connect stalled for #{d.connect_ms} ms after step #{inspect(step)}")
    connect_errored(%{d | task: nil}, :connect_timeout)
  end

  def handle_event({:timeout, :connect_stall}, :stall, _st, _d), do: :keep_state_and_data

  # a connect step finished: log its duration, re-arm the stall timer
  def handle_event(:info, {:connect_step, step}, :connecting, d) do
    {prev, t0} = Process.get(:connect_step, {:start, now()})
    ms = now() - t0
    Process.put(:connect_step, {step, now()})
    if ms > 2_000, do: Logger.warning("session #{d.id}: connect step #{prev} took #{ms} ms"), else: Logger.debug("session #{d.id}: connect step #{prev} took #{ms} ms")
    {:keep_state_and_data, [{{:timeout, :connect_stall}, d.connect_ms, :stall}]}
  end

  def handle_event(:info, {:connect_step, _}, _st, _d), do: :keep_state_and_data

  # ------------------------------------------------------------ calls

  # J6 (TS JcodeQueue.claim): a hub command id is taken once; a re-sent command (its host died
  # before answering) is acknowledged and not sent again. The ids survive restarts (state file).
  def handle_event({:call, from}, {:send_message, %{"cmd_id" => c} = msg}, st, d) when is_binary(c) and not is_map_key(msg, "claimed") and not (is_map_key(d, :harness_branch) and :erlang.map_get(:harness_branch, d) == :v2) do
    seen = Map.get(d, :seen_cmds, [])
    if c in seen do
      Logger.info("session #{d.id}: duplicate send #{c}: already taken")
      {:keep_state_and_data, [{:reply, from, :ok}]}
    else
      d = Map.put(d, :seen_cmds, Enum.take(seen ++ [c], -@seen_cmds_max))
      d = dlog(d, "received", msg, "state=#{st}")
      handle_event({:call, from}, {:send_message, Map.put(msg, "claimed", true)}, st, d)
    end
  end

  # errored (daemon down, attach failed): the message waits in the persisted queue and goes out when
  # the errored_retry or a resume reconnects; refusing it lost accepted messages
  # H2: a message from a person (or another session) is a reason to try now, not after the retry timer
  # (30 s up to 30 min): the daemon is relaunched at once with a fresh budget. A permanent cause
  # (missing binary, bad cwd, lost adopted session) stays parked; system notices wait for the timer.
  def handle_event({:call, from}, {:send_message, text}, :errored, d) do
    d = %{d | follow_ups: :queue.in(text, d.follow_ups)}
    if system_msg?(text) or match?({:stop, _}, retry_plan(d)) do
      write_state(d, :errored)
      {:keep_state, queue_update(d), [{:reply, from, :ok}]}
    else
      Logger.info("session #{d.id}: message while errored (#{short_reason(d.why)}): reconnecting now")
      Metrics.event(d.id, :errored_wake, %{})
      d = explicit_reset(d)
      write_state(d, :connecting)
      {:next_state, :connecting, queue_update(d), [{:reply, from, :ok}, {{:timeout, :errored_retry}, :cancel}]}
    end
  end

  def handle_event({:call, from}, {:send_message, text}, st, d) when st in [:connecting, :working, :waiting_ask] do
    d = %{d | follow_ups: :queue.in(text, d.follow_ups)}
    write_state(d, st)
    {:keep_state, d |> queue_update() |> mark_queued(st), [{:reply, from, :ok}]}
  end

  # a turn jcode started itself (TUI prompt, swarm/background wake) is running: queue, never collide.
  # A foreign turn that went quiet (no turn_done after a background swarm wait, say) holds nothing:
  # the message goes out and starts a turn.
  def handle_event({:call, from}, {:send_message, text}, :idle, d) when is_map_key(d, :foreign_turn) and :erlang.map_get(:foreign_turn, d) == true do
    cond do
      foreign_stale?(d) ->
        Logger.info("session #{d.id}: foreign turn quiet for #{foreign_stale_ms()} ms, sending")
        handle_event({:call, from}, {:send_message, text}, :idle, Map.put(d, :foreign_turn, false))
      # a background notice, or a message the person chose for After turn, waits for the foreign turn to end
      not steer_urgent?(text) or after_turn?(text) ->
        d = dlog(%{d | follow_ups: :queue.in(text, d.follow_ups)}, "queued", text, "reason=foreign turn running")
        write_state(d, :idle)
        # nothing else wakes the queue if the foreign turn ends without a turn_done: re-check when it goes stale
        {:keep_state, d |> queue_update() |> mark_queued(:idle), [{:reply, from, :ok}, foreign_check(d)]}
      # jcode printed output in the last few seconds: it is running a turn we did not start, so a
      # person's message joins it as a steer (urgent: next tool boundary), not a turn of its own
      foreign_live?(d) ->
        d = dlog(d, "steered", text, "reason=foreign turn running")
        {:keep_state, d |> steer_out(:idle, text) |> queue_update(), [{:reply, from, :ok}, foreign_check(d)]}
      # the foreign turn went quiet without turn_done: a person's message does not wait for the stale
      # timer. It is sent now: jcode starts a turn, or refuses while busy and the hub retries it
      true ->
        handle_event({:call, from}, {:send_message, text}, :idle, Map.put(d, :foreign_turn, false))
    end
  end

  # J10: follow-ups held after a Stop go first, this message joins them (TS send: flush, then send)
  def handle_event({:call, from}, {:send_message, msg}, :idle, d) when d.follow_ups != {[], []} do
    d = Map.delete(%{d | follow_ups: :queue.in(msg, d.follow_ups)}, :held)
    {:next_state, ns, d} = kick_follow_up(d)
    {:next_state, ns, d, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, {:send_message, msg}, :idle, d) do
    # R8: persisted as in flight before it leaves; recovery dedups it against the jcode history
    d1 = inflight_add(d, [msg])
    write_state(d1, :working)
    case Conn.request(d.conn, send_req(d, msg)) do
      {:ok, id} ->
        d = user_event(%{note_send(d1, id, msg) | accept_q: :queue.in(from, d1.accept_q)}, msg)
        d = dlog(d, "sent", msg, "reason=idle, turn starts")
        {:next_state, :working, d, stall_timer(:working)}
      {:error, e} ->
        write_state(d, :idle)
        {:keep_state_and_data, [{:reply, from, {:error, e}}]}
    end
  end

  def handle_event({:call, from}, {:answer, text}, :waiting_ask, %{ask: cid} = d) do
    Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: text})
    {:next_state, :working, %{d | ask: nil}, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, {:answer, text, ref}, :waiting_ask, %{ask: cid} = d) do
    key = call_key(d, cid)
    if ref != nil and to_string(ref) in [cid, key, ask_card_id(key)] do
      handle_event({:call, from}, {:answer, text}, :waiting_ask, d)
    else
      {:keep_state_and_data, [{:reply, from, {:error, :other_question}}]}
    end
  end

  def handle_event({:call, from}, {:answer, _, _}, _st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, :no_question}}]}

  def handle_event({:call, from}, {:answer, _}, _st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, :no_question}}]}

  def handle_event({:call, from}, :resume, :errored, d) do
    {:next_state, :connecting, explicit_reset(d), [{:reply, from, :ok}, {{:timeout, :errored_retry}, :cancel}]}
  end

  # an explicit resume: restart budget and backoff reset, the caller waits for the first start
  def handle_event({:call, from}, {:resume_wait, t}, :errored, d) do
    d = d |> explicit_reset() |> add_waiter(from)
    {:next_state, :connecting, d, [{{:timeout, :errored_retry}, :cancel}, {{:timeout, :resume_wait}, t, :expire}]}
  end

  def handle_event({:call, from}, {:resume_wait, t}, :connecting, d),
    do: {:keep_state, add_waiter(d, from), [{{:timeout, :resume_wait}, t, :expire}]}

  def handle_event({:call, from}, {:resume_wait, _}, _st, _d), do: {:keep_state_and_data, [{:reply, from, :ok}]}

  def handle_event({:timeout, :resume_wait}, :expire, _st, d), do: {:keep_state, reply_waiters(d, {:ok, :starting})}

  def handle_event({:timeout, :errored_retry}, :retry, :errored, d) do
    Budget.reset(d.id)
    d = d |> Map.put(:errored_attempts, Map.get(d, :errored_attempts, 0) + 1) |> Map.put(:next_attempt_at, nil)
    d = %{d | daemon_fails: 0, why: nil}
    write_state(d)
    Metrics.event(d.id, :errored_retry, %{attempt: d.errored_attempts})
    {:next_state, :connecting, d}
  end

  def handle_event({:timeout, :errored_retry}, :retry, _st, _d), do: :keep_state_and_data

  def handle_event({:timeout, :foreign_stale}, :check, :idle, d) do
    cond do
      Map.get(d, :foreign_turn) != true or :queue.is_empty(d.follow_ups) -> :keep_state_and_data
      foreign_stale?(d) ->
        Logger.info("session #{d.id}: foreign turn quiet for #{foreign_stale_ms()} ms, sending the queue")
        kick_follow_up(Map.put(d, :foreign_turn, false))
      true -> {:keep_state_and_data, [foreign_check(d)]}
    end
  end
  def handle_event({:timeout, :foreign_stale}, :check, _st, _d), do: :keep_state_and_data

  def handle_event({:call, from}, :resume, _st, _d), do: {:keep_state_and_data, [{:reply, from, :ok}]}

  # a steer carrying a hub command id is taken once, like a send (a retried delivery is not doubled)
  def handle_event({:call, from}, {:steer, %{"cmd_id" => c} = msg}, st, d) when is_binary(c) and not is_map_key(msg, "claimed") and not (is_map_key(d, :harness_branch) and :erlang.map_get(:harness_branch, d) == :v2) do
    seen = Map.get(d, :seen_cmds, [])
    if c in seen do
      Logger.info("session #{d.id}: duplicate steer #{c}: already taken")
      {:keep_state_and_data, [{:reply, from, :ok}]}
    else
      handle_event({:call, from}, {:steer, Map.put(msg, "claimed", true)}, st, Map.put(d, :seen_cmds, Enum.take(seen ++ [c], -@seen_cmds_max)))
    end
  end

  def handle_event({:call, from}, {:steer, msg}, st, d) when st in [:working, :waiting_ask] do
    d = dlog(d, "steered", msg, "state=#{st}")
    d = steer_out(d, st, msg)
    {:keep_state, queue_update(d), [{:reply, from, :ok}]}
  end

  # connecting (reconnect after a relaunch): queued, marked, so a turn found running gets it as a steer
  def handle_event({:call, from}, {:steer, msg}, :connecting, d),
    do: handle_event({:call, from}, {:send_message, mark_steer(msg)}, :connecting, d)

  def handle_event({:call, from}, {:steer, msg}, st, d), do: handle_event({:call, from}, {:send_message, msg}, st, d)

  def handle_event({:call, from}, :send_now, st, d) when st in [:working, :waiting_ask, :idle] do
    msgs = :queue.to_list(d.follow_ups)
    n = length(msgs)
    cond do
      n == 0 ->
        {:keep_state_and_data, [{:reply, from, {:ok, %{sent: false, count: 0, reason: "nothing queued"}}}]}

      st == :idle ->
        {:next_state, ns, d2} = kick_follow_up(d)
        {:next_state, ns, d2, [{:reply, from, {:ok, %{sent: true, count: n}}}]}

      true ->
        # persisted as in flight before sending: recovery dedups against the jcode history
        d = inflight_add(%{d | follow_ups: :queue.new()}, msgs)
        write_state(d, st)
        d =
          Enum.reduce(msgs, d, fn m, acc ->
            Conn.cast(acc.conn, steer_req(acc, m, %{urgent: true}))
            user_event(acc, m)
          end)
        Conn.cast(d.conn, %{req: "background_tool", session_id: d.jsid})
        d = d |> Map.put(:send_now_at, now()) |> queue_update()
        {:keep_state, d, [{:reply, from, {:ok, %{sent: true, count: n}}}]}
    end
  end

  def handle_event({:call, from}, :clear_queue, st, d) do
    n = :queue.len(d.follow_ups)
    d = %{d | follow_ups: :queue.new()}
    if n > 0, do: write_state(d, st)
    {:keep_state, if(n > 0, do: queue_update(d), else: d), [{:reply, from, {:ok, n}}]}
  end

  def handle_event({:call, from}, :send_now, st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, {:not_connected, st}}}]}

  # raw jcode session request (cancel, soft_interrupt, set_model, set_reasoning_effort): fire and forget
  def handle_event({:call, from}, {:request, body}, st, d) when st not in [:connecting, :errored] and d.jsid != nil do
    # C24: a cancel may name who stopped the turn (turn.ended.stopped_by); jcode never sees it
    {by, body} = Map.pop(body, :stopped_by)
    Conn.cast(d.conn, Map.put(body, :session_id, d.jsid))
    d = if by, do: Map.put(d, :stop_by, by), else: d
    # J10/B27 (TS noteStop): what is queued when Lili stops the turn waits for her; what she sends
    # after the Stop goes out when the turn ends
    d = if body[:req] == "cancel", do: Map.put(d, :stop_mark, :queue.len(d.follow_ups) + length(Map.get(d, :steers, []))), else: d
    # a bare cancel_soft_interrupts (clear queue) drops the steers it cancels
    d = if body[:req] == "cancel_soft_interrupts" and not Map.has_key?(body, :client_ids) and Map.get(d, :steers, []) != [],
          do: queue_update(Map.put(d, :steers, [])), else: d
    {:keep_state, d, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, {:request, _}, st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, {:not_connected, st}}}]}

  # synchronous request (call/3): pending replies live outside the struct (hot loads keep working)
  def handle_event({:call, {pid, _} = from}, {:jcall, body, ref}, st, d) when st not in [:connecting, :errored] and d.jsid != nil do
    body = if Map.has_key?(body, :session_id), do: Map.reject(body, fn {k, v} -> k == :session_id and v == nil end), else: Map.put(body, :session_id, d.jsid)
    case Conn.request(d.conn, body) do
      {:ok, rid} -> {:keep_state, Map.put(d, :jcalls, Map.put(Map.get(d, :jcalls, %{}), rid, {pid, ref})), [{:reply, from, :ok}]}
      {:error, e} -> {:keep_state_and_data, [{:reply, from, {:error, e}}]}
    end
  end

  def handle_event({:call, from}, {:jcall, _, _}, st, _d), do: {:keep_state_and_data, [{:reply, from, {:error, {:not_connected, st}}}]}

  def handle_event(:cast, {:set_held, h}, _st, d), do: {:keep_state, Map.put(d, :on_hold, h)}

  def handle_event({:call, from}, {:at_tool_boundary, mfa}, st, d) do
    if st in [:working, :waiting_ask] and tools_in_flight(d) > 0,
      do: {:keep_state, Map.put(d, :boundary, mfa), [{:reply, from, :pending}]},
      else: {:keep_state_and_data, [{:reply, from, :now}]}
  end

  def handle_event({:call, from}, {:note_relaunch, why}, st, d) do
    d = Map.put(d, :relaunch, why)
    write_state(d, st)
    {:keep_state, d, [{:reply, from, :ok}]}
  end

  def handle_event(:cast, {:note_human, text}, _st, d) do
    h = %{"text" => Polianka.Tools.HumanInput.norm(Polianka.ContextRef.strip(text)), "at" => System.system_time(:millisecond)}
    {:keep_state, Map.put(d, :last_human, h)}
  end

  def handle_event({:call, from}, {:note_human, text}, _st, d) do
    h = %{"text" => Polianka.Tools.HumanInput.norm(Polianka.ContextRef.strip(text)), "at" => System.system_time(:millisecond)}
    {:keep_state, Map.put(d, :last_human, h), [{:reply, from, :ok}]}
  end

  def handle_event(:cast, {:jcall_drop, ref}, _st, d),
    do: {:keep_state, Map.put(d, :jcalls, Map.reject(Map.get(d, :jcalls, %{}), fn {_, {_, r}} -> r == ref end))}

  def handle_event(:info, {:jcode, _conn, %{"reply_to" => rid} = ev}, _st, d) when is_map_key(:erlang.map_get(:jcalls, d), rid) do
    {{pid, ref}, rest} = Map.pop(d.jcalls, rid)
    send(pid, {:jcall_reply, ref, ev})
    {:keep_state, %{d | jcalls: rest}}
  end

  def handle_event({:call, from}, :info, st, d) do
    i = Map.take(d, [:id, :jsid, :events, :turns, :run, :home, :cwd, :sandbox, :published, :dropped, :swaps, :adopted])
        |> Map.merge(%{status: st, guard: Guard.version(), reattach: d.info[:reattach] || false,
                       follow_ups: :queue.len(d.follow_ups), errored: d.why && inspect(d.why),
                       next_attempt_at: Map.get(d, :next_attempt_at), errored_attempts: Map.get(d, :errored_attempts, 0),
                       inflight: length(Map.get(d, :inflight, [])),
                       background: MapSet.to_list(d.bg), daemon_bin: Daemon.launched_bin_id(d.run), busy: busy_why(st, d)})
        |> Map.merge(usage_info(Map.get(d, :turn)))
        |> Map.put(:context, context_usage(Map.get(d, :turn)))
        |> Map.put(:steering, length(Map.get(d, :steers, [])))
        |> Map.put(:compactions, Map.get(d, :compactions, 0))
        |> Map.put(:stalled, Map.get(d, :stalled, false))
        |> then(fn i -> case Map.get(d, :model_seen) do
             {m, e} -> i |> Map.put(:model, m) |> Map.put(:thinking, e)
             _ -> i
           end end)
    {:keep_state_and_data, [{:reply, from, i}]}
  end

  def handle_event({:call, from}, {:subscribe, pid}, _st, d) do
    subs = if Enum.any?(d.subs, fn {_, p} -> p == pid end), do: d.subs, else: Map.put(d.subs, Process.monitor(pid), pid)
    {:keep_state, %{d | subs: subs}, [{:reply, from, :ok}]}
  end

  # ------------------------------------------------------------ jcode frames

  # jcode refused our send_message because it is mid-turn (a turn it started itself that we did
  # not see yet): the message goes back to the head of the queue, never fails the caller or the turn
  def handle_event(:info, {:jcode, _conn, %{"ev" => "error", "reply_to" => rid, "message" => @busy_reply}}, st, d) when rid != nil do
    busy_rejected(rid, st, d)
  end

  def handle_event(:info, :busy_retry, st, d) when st in [:idle, :working] do
    if Map.get(d, :busy_wait), do: kick_follow_up(Map.delete(d, :busy_wait)), else: :keep_state_and_data
  end
  def handle_event(:info, :busy_retry, _st, _d), do: :keep_state_and_data

  def handle_event(:info, {:jcode, _conn, ev}, st, d) do
    d = note_tool(%{d | events: d.events + 1}, ev) |> foreign_activity(ev, st) |> demote_steers(ev) |> turn_notes(ev) |> track_turn_end(ev, st)
    d = if Map.get(d, :stalled), do: d |> Map.put(:stalled, false) |> fanout(%{"ev" => "stream_resumed"}), else: d
    case frame(ev, st, d) do
      {:keep_state, d2} -> d2 = boundary_check(d2, ev); {:keep_state, d2, continue_timer(d2, ev) ++ stall_timer(st)}
      {:next_state, s2, d2} -> d2 = boundary_check(d2, ev); {:next_state, s2, d2, continue_timer(d2, ev) ++ stall_timer(s2)}
    end
  end


  # B24: no frame from jcode for :session_stall_ms during a turn: the stream is flagged stalled
  # (live stream_stalled event, info stalled: true) until the next frame
  def handle_event({:timeout, :stall}, _, :working, d) do
    Logger.warning("session #{d.id}: no frame from jcode for #{stall_ms()} ms during a turn")
    Metrics.event(d.id, :stream_stalled, %{})
    {:keep_state, d |> Map.put(:stalled, true) |> fanout(%{"ev" => "stream_stalled", "ms" => stall_ms()})}
  end

  def handle_event({:timeout, :stall}, _, _st, _d), do: :keep_state_and_data

  # B6/C16: a compaction during a turn, then the turn failed and nothing carried on (no new turn
  # within :session_continue_ms): queue one continue message, at most 3 per hour
  def handle_event({:timeout, :continue}, seq, st, d) when st in [:idle, :working] do
    recent = for t <- Map.get(d, :continuations, []), now() - t < 3_600_000, do: t
    cond do
      Map.get(d, :turn_seq, 0) != seq or Map.get(d, :last_outcome) != "turn_failed" -> :keep_state_and_data
      not :queue.is_empty(d.follow_ups) or :queue.len(d.accept_q) > 0 -> :keep_state_and_data
      length(recent) >= 3 ->
        Logger.warning("session #{d.id}: stopped after compaction 3 times in an hour, not continuing again")
        :keep_state_and_data
      true ->
        Logger.info("session #{d.id}: compaction interrupted the turn and nothing continued, queuing a continue")
        Metrics.event(d.id, :compaction_continue, %{})
        d = d |> Map.put(:continuations, [now() | recent]) |> Map.put(:compaction_seq, nil)
        msg = %{"text" => @continue_text, "actor" => "system", "kind" => "polianka.continue"}
        kick_follow_up(%{d | follow_ups: :queue.in_r(msg, d.follow_ups)})
    end
  end

  def handle_event({:timeout, :continue}, _seq, _st, _d), do: :keep_state_and_data

  # no history reply in time: gated tool calls run without it
  def handle_event(:info, {:hist_timeout, id}, _st, d) do
    if Map.get(d, :hist_req) == id do
      Logger.warning("session #{d.id}: no get_history reply in #{hist_timeout_ms()} ms; gated tools run without it")
      {:keep_state, d |> Map.put(:hist_req, nil) |> run_gated()}
    else
      :keep_state_and_data
    end
  end

  def handle_event(:info, {:gate_done, cid, t0, decision}, st, d), do: handle_event(:info, {:gate_done, cid, t0, decision, %{}}, st, d)

  def handle_event(:info, {:gate_done, cid, t0, decision, gi}, _st, d) do
    {:keep_state, gate_reply(d, cid, t0, decision, :tracked, gi)}
  end

  # a Polianka tool finished (Task.Supervisor.async_nolink): answer jcode
  def handle_event(:info, {ref, result}, _st, %{tool_tasks: %{} = tt} = d) when is_reference(ref) and is_map_key(tt, ref) do
    Process.demonitor(ref, [:flush])
    {cid, tt} = Map.pop(tt, ref)
    custom_reply(d, cid, result)
    {:keep_state, %{d | tool_tasks: tt}}
  end

  # a Polianka tool still running near jcode's callback timeout: answer with an error now
  def handle_event(:info, {:tool_deadline, ref, pid, name}, _st, %{tool_tasks: %{} = tt} = d) when is_map_key(tt, ref) do
    Process.demonitor(ref, [:flush])
    Process.exit(pid, :kill)
    {cid, tt} = Map.pop(tt, ref)
    require Logger
    Logger.warning("session #{d.id}: tool #{name} still running after #{tool_deadline_ms()} ms; answered with a timeout")
    custom_reply(d, cid, {:error, "#{name} took longer than #{div(tool_deadline_ms(), 1000)} s and was stopped; it may already have taken effect, check before retrying"})
    {:keep_state, %{d | tool_tasks: tt}}
  end

  def handle_event(:info, {:tool_deadline, _, _, _}, _st, _d), do: :keep_state_and_data

  # a parked tool task is still running: tell jcode so it keeps waiting (v2 `tool_timeouts`)
  def handle_event(:info, {:tool_progress, ref}, _st, %{tool_tasks: %{} = tt} = d) do
    if cid = tt[ref], do: Acks.progress(d, ref, cid)
    :keep_state_and_data
  end

  def handle_event(:info, {:DOWN, ref, :process, _, why}, _st, %{tool_tasks: %{} = tt} = d) when is_map_key(tt, ref) do
    {cid, tt} = Map.pop(tt, ref)
    custom_reply(d, cid, {:error, "tool crashed: #{inspect(why, limit: 10)}"})
    {:keep_state, %{d | tool_tasks: tt}}
  end

  def handle_event(:info, {:DOWN, ref, :process, _, _}, _st, %{subs: %{} = subs} = d) when is_map_key(subs, ref),
    do: {:keep_state, %{d | subs: Map.delete(subs, ref)}}

  def handle_event(:info, {:EXIT, _, reason}, _st, _d) when reason in [:normal], do: :keep_state_and_data
  def handle_event(:info, {:EXIT, _, reason}, _st, _d), do: {:stop, reason}
  def handle_event(:info, _m, _st, _d), do: :keep_state_and_data

  @impl true
  def terminate(reason, st, d) do
    # the connect task is async_nolink: without this a stopped server leaves it running, still
    # holding the Daemon.ensure lock/lease the next server for this session waits on
    case d do
      %{task: %Task{pid: pid}} when is_pid(pid) -> (try do Task.Supervisor.terminate_child(Polianka.Tasks, pid) catch :exit, _ -> :ok end)
      _ -> :ok
    end
    if d.jsid do
      # C40: what was cut off, for the resume note after a restart
      d = if st in [:working, :waiting_ask] do
            {cid, t} = Enum.at(Map.to_list(d.tool_in), -1) || {nil, %{name: nil}}
            Map.put(d, :interrupted, %{"mid_turn" => true, "tool" => t.name, "tool_call_id" => cid, "since" => iso(System.os_time(:millisecond))})
          else
            d
          end
      write_state(Map.put(d, :clean_exit, reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)), st)
    end
    :ok
  end

  @impl true
  def code_change(_old, state, %Data{vsn: 6} = d, _extra) when map_size(d) == map_size(%Data{}), do: {:ok, state, d}
  # v4 lacked adopted (false: not taken over from a TS host)
  # v5 lacked tool_in, v4 also adopted
  def code_change(_old, state, %{vsn: v} = m, _extra) when v in [4, 5] do
    m = Map.from_struct(m)
    {:ok, state, %{struct(Data, Map.take(m, Map.keys(%Data{}) -- [:__struct__, :vsn])) | vsn: 6}}
  end
  # v3 lacked bg/swaps/bin_check_ms (an old struct value keeps its old keys after a hot
  # load); its subs map {ref => pid} is already monitored, so keep it as is.
  def code_change(_old, state, %{vsn: 3} = m, _extra) do
    m = Map.from_struct(m)
    {:ok, state, %{struct(Data, Map.take(m, Map.keys(%Data{}) -- [:__struct__, :vsn])) | vsn: 6}}
  end

  # v1 (spike) kept a plain map; v2 had no vsn, an outbox and a subs list.
  # Unknown keys are dropped, missing ones take the defaults.
  def code_change(_old, state, %{} = m, _extra) do
    m = if(is_struct(m), do: Map.from_struct(m), else: m)
    d = struct(Data, Map.take(m, Map.keys(%Data{}) -- [:__struct__, :vsn, :subs]))
    subs = for p <- subs_list(m[:subs] || []), is_pid(p), into: %{}, do: {Process.monitor(p), p}
    {:ok, state, %{d | vsn: 6, subs: subs, topic: d.topic || d.id}}
  end

  defp subs_list(%{} = m), do: Map.values(m)
  defp subs_list(l) when is_list(l), do: Enum.flat_map(l, fn %{} = m -> Map.values(m); p -> [p] end)

  # ------------------------------------------------------------ connect task

  defp connect_args(d) do
    %{id: d.id, home: d.home, run: d.run, cwd: d.cwd, jcode_bin: Daemon.configured_bin(d.jcode_bin), jsid: d.jsid,
      client: d.client, policy: d.policy, role: d.role, deadline: now() + d.connect_ms - 500, connect_ms: d.connect_ms,
      owner_token: owner_token(d.home), sandbox: d.sandbox, harness_v2: Polianka.Flags.on?(d.topic, :harness_v2), resume_after: Map.get(d, :jcode_seq), ping: Acks.v2?(d),
      # a child owns its run dir: a live daemon with a stale sandbox spec is relaunched (Daemon.stale_sandbox/1)
      respec: to_string(d.role) not in ["manager", "root"]}
  end

  @doc """
  The daemon's sandbox input (`Polianka.Sandbox.Session.input/1`): `opts[:sandbox]`
  as given when a map, none when `false`; otherwise built from `opts[:access]`
  (and `:repo`, `:git_repos`) when `config :polianka, :sandbox` is on.
  """
  def sandbox_input(opts) do
    case opts[:sandbox] do
      %{} = m -> m
      false -> nil
      v when v == true or v == nil ->
        if v == true or Polianka.Sandbox.Session.enabled?() do
          Polianka.Sandbox.Session.input(id: opts[:id], access: opts[:access], repo: opts[:repo], cwd: opts[:cwd],
            home: opts[:home], run: opts[:run], git_repos: opts[:git_repos])
        end
    end
  end

  @doc false
  def connect(a, conn, owner) do
    case if(sandbox_refused?(a[:role], a[:sandbox]), do: :sandbox_required, else: Daemon.ensure(Map.to_list(a))) do
      {:ok, how} ->
        # the daemon is up: the handshake gets its own full window, not what the launch left over
        if is_pid(owner), do: send(owner, {:connect_step, :daemon})
        deadline = if a[:connect_ms], do: max(a.deadline, now() + a.connect_ms - 500), else: a.deadline
        opts = [socket: Daemon.paths(a.run).api, deadline: deadline, jsid: a.jsid, cwd: a.cwd,
                tools: tools(a.policy, a[:role], a[:sandbox] != nil), owner_token: a.owner_token, client: a.client,
                prev_tools: read_tools(a.home, a.id), harness_v2: a[:harness_v2] == true]
        with {:ok, sock, info} <- Conn.handshake(opts),
             :ok <- tool_gate_ok(sock, info, a[:sandbox] != nil) do
          pid = GenServer.whereis(conn)
          :ok = :gen_tcp.controlling_process(sock, pid)
          _ = owner
          {:ok, sock, info, how}
        end
      err -> {:error, {:daemon, err}}
    end
  catch
    kind, why -> {:error, {:daemon, {kind, why}}}
  end

  # Idle, nothing in flight, no background task: replace a daemon whose binary
  # is no longer the configured one. The Conn stays (detach, not stop), so
  # the pair is not restarted and the budget is not charged; `connecting`
  # launches the new binary and reattaches by jsid with the same tools.
  defp maybe_swap(d, actions) do
    bin = Daemon.configured_bin(d.jcode_bin)
    # cheap checks first: the /proc scan (child_procs) and the swarm file read only run for a daemon
    # that is already known to be stale, not on every 5 s tick of every idle session
    quiet = fn ->
      MapSet.size(d.bg) == 0 and :queue.is_empty(d.follow_ups) and :queue.is_empty(d.accept_q) and d.ask == nil and
        not live_swarm?(d) and Daemon.child_procs(d.run) == []
    end
    # a kernel, background job or server the session started still runs in this daemon: keep it
    if d.jsid != nil and Daemon.stale_bin?(d.run, bin) and quiet.() do
      Logger.info("session #{d.id}: jcode binary changed (#{bin}), replacing idle daemon")
      Metrics.event(d.id, :binary_swap, %{bin: bin, from: Daemon.launched_bin_id(d.run), to: Daemon.bin_id(bin)})
      :ok = Conn.detach(d.conn)
      Daemon.reap(d.run)
      write_state(d, :idle)
      {:next_state, :connecting, %{d | swaps: d.swaps + 1}, [{{:timeout, :bin_check}, :cancel}]}
    else
      {:keep_state_and_data, actions}
    end
  end

  # A coordinator waiting on its headless swarm workers looks idle, but the
  # workers run inside this daemon: reaping it kills them (and their Jobs rows).
  @doc false
  def live_swarm?(d) do
    Polianka.Jobs.Sources.swarm_members(d.home, %{})
    |> Enum.any?(fn m -> is_map(m) and m["session_id"] != d.jsid and live_member?(m) end)
  rescue
    _ -> false
  end

  # A helper that reported back and waits idle (status ready, a completion report, a session to report to) is
  # finished, not running: jcode reaps such a worker itself after 30 idle minutes, and until then it must not hold
  # the daemon, an idle swap or a build relaunch. Every other running or idle member still counts.
  @doc false
  def live_member?(m) when is_map(m) do
    Polianka.Jobs.Core.swarm_status(m["status"]) in ["running", "idle"] and not reported_back?(m)
  end

  defp reported_back?(m) do
    m["status"] == "ready" and m["role"] != "coordinator" and
      is_binary(m["report_back_to_session_id"]) and m["report_back_to_session_id"] != "" and
      present?(m["latest_completion_report"])
  end

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(v) when v == %{}, do: false
  defp present?(_), do: true

  # J45 (TS: "jcode build lacks session_tool_gate"): an unsandboxed session relies on the
  # per-call gate; a daemon without it would run tools unchecked. Opt-in: :require_tool_gate.
  defp tool_gate_ok(sock, info, sandboxed) do
    if sandboxed or not Polianka.Config.get(:require_tool_gate) or "session_tool_gate" in (info.caps || []) do
      :ok
    else
      :gen_tcp.close(sock)
      {:error, :no_tool_gate}
    end
  end

  # jcode-map.ts:1052 JCODE_READ_ONLY ++ JCODE_DECIDED: gmail, calendar, computer use (anything unlisted) stay off
  @jcode_enabled ~w(read agentgrep todo bg compress decompress context_status memory conversation_search session_search initiative jcode_docs
                    write edit ipython apply_patch websearch webfetch mcp mcp_call mcp_search selfdev debug_socket swarm schedule schedule_ambient
                    end_ambient_cycle request_permission send_message codemode batch integration_tools)
  @doc false
  def tools(policy, role \\ nil, sandboxed \\ false) do
    # a sandboxed daemon is confined by the kernel (bwrap + Landlock): no per-call gate
    t = %{"gate" => not sandboxed, "system_prompt_append" => prompt_append(policy), "custom" => custom_specs(role)}
    Map.put(t, "enabled", policy[:enabled] || @jcode_enabled)
  end

  defp prompt_append(policy) do
    case policy[:system_prompt_append] do
      p when is_binary(p) and p != "" ->
        String.slice(String.trim("You run under polianka-elixir.\n\n" <> String.replace(p, <<0>>, "")), 0, 60_000)
      _ -> "You run under polianka-elixir."
    end
  end

  defp custom_specs(role) do
    Polianka.Tools.specs(role && to_string(role))
  rescue
    _ -> []
  end

  # Polianka hub tools run off the gen_statem; Tools.call keeps its own reply budget (< 10 s)
  defp run_custom(d, cid, name, input) do
    ctx = (d.tool_ctx || default_ctx(d)) |> Map.put_new(:call_id, call_key(d, cid)) |> Map.put_new(:catalog, fn -> catalog_rows(d.id) end) |> Polianka.Tools.Ctx.with_hosts()
    t = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> Polianka.Tools.call(ctx, name, input || %{}) end)
    # backstop under jcode's 120 s callback timeout: the agent always gets an answer from us
    Process.send_after(self(), {:tool_deadline, t.ref, t.pid, name}, Acks.deadline_ms(d, name, tool_deadline_ms()))
    Acks.arm_progress(d, t.ref)
    %{d | tool_tasks: Map.put(d.tool_tasks || %{}, t.ref, cid)}
  end

  @doc false
  def tool_deadline_ms, do: Polianka.Config.get(:tool_deadline_ms)

  # jcode's model list, asked on this session's own link: its cached catalog answers during a turn
  @doc false
  def catalog_rows(id) do
    case Polianka.Jcode.Catalog.live(fn body -> call(id, body, 3_000) end) do
      [_ | _] = rows -> {:ok, rows}
      _ -> {:error, "jcode did not list its models"}
    end
  end

  @tool_budget_ms 9_000
  defp default_ctx(d) do
    id = d.id
    Polianka.Tools.Ctx.build(id, d.topic, d.cwd, d.role, budget_ms: @tool_budget_ms,
      wt_root: topic_folder(d.cwd), emit: &Polianka.Edge.Runtime.HostDeps.emit/4, on_landed: &Polianka.Edge.Runtime.HostDeps.landed/1,
      actor: Map.get(d, :turn_actor), last_human: Map.get(d, :last_human), last_settled_at: Map.get(d, :last_settled_at),
      wake: fn handle, r -> send_message(id, wake_text(handle, r)) end)
  end

  # what a finished async tool call tells the session: its output, or the real error (never an empty wake)
  @doc false
  def wake_text(handle, r) do
    case custom_output(r) do
      {_, err} when is_binary(err) and err != "" -> "[polianka] #{handle} failed: #{err}"
      {"", _} -> "[polianka] #{handle} finished: (no output)"
      {out, _} -> "[polianka] #{handle} finished: #{out}"
    end
  end

  # the topic folder (holds .pi/hub.json and dev/): nearest ancestor of the cwd with .pi/hub.json
  @doc false
  def topic_folder(nil), do: nil
  def topic_folder(cwd) do
    dir = Path.expand(cwd)
    cond do
      File.regular?(Path.join([dir, ".pi", "hub.json"])) -> dir
      Path.dirname(dir) == dir -> nil
      true -> topic_folder(Path.dirname(dir))
    end
  end

  defp custom_reply(d, cid, result) do
    case custom_output(result) do
      {out, nil} -> Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: out})
      {out, err} -> Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: out, error: err})
    end
  end

  defp custom_output({:ok, %{} = r}) do
    text = r["text"] || ""
    case r["details"] do
      d when d in [nil, %{}] -> {text, nil}
      d -> {JSON.encode!(%{"text" => text, "details" => d}), nil}
    end
  rescue
    _ -> {inspect(r, limit: 50), nil}
  end

  defp custom_output({:error, e}), do: {"", err_text(e)}
  defp custom_output(other), do: {"", "unexpected tool result #{inspect(other, limit: 10)}"}

  defp err_text(e) when is_binary(e) and e != "", do: e
  defp err_text(e), do: inspect(e, limit: 20)

  # one line per connect: total, and how it splits into daemon (ensure/launch) and handshake (hello to subscribe)
  defp log_connected(id, how) do
    {step, t} = Process.get(:connect_step, {:start, now()})
    t0 = Process.get(:connect_t0, t)
    {daemon_ms, hs_ms} = if step == :daemon, do: {t - t0, now() - t}, else: {now() - t0, 0}
    lvl = if now() - t0 > 2_000, do: :warning, else: :info
    Logger.log(lvl, "session #{id}: connected in #{now() - t0} ms (daemon #{daemon_ms}, handshake #{hs_ms}, #{inspect(how)})")
  end

  defp connected(d, info, how) do
    d = reply_waiters(d, :ok)
    # a connect ends the "starting up" state the edge published: the session is working or idle from here on
    was_errored = Map.get(d, :resumed_from_error) == true or match?({"errored", _}, Map.get(d, :last_status))
    saved = read_state(d) || %{}
    d = %{d | jsid: info.jsid, info: info, pending_tools: info.tools_pending, daemon_fails: 0} |> Map.put(:errored_attempts, 0) |> Map.delete(:resumed_from_error)
    if Map.get(info, :sent_tools), do: write_tools(d.home, d.id, info.sent_tools)
    if Map.get(info, :rebound_prev), do: Logger.info("session #{d.id}: busy reattach took tools back with the previous config; new config after the turn")
    if why = Map.get(info, :rebind_failed) do
      Logger.error("session #{d.id}: busy reattach could not take the tools back (#{why}); hub tools fail until the turn ends, then the config is applied again")
      Metrics.event(d.id, :tools_rebind_failed, %{why: why})
    end
    Metrics.event(d.id, :connected, %{daemon: how, reattach: info.reattach, resumed: saved["jsid"] != nil})
    log_connected(d.id, how)
    # daemon died with a turn in flight: that turn is lost, say so once. An intended relaunch (an
    # access grant) is not a failure: the resume note below continues the turn.
    relaunch = if is_binary(saved["relaunch"]), do: saved["relaunch"]
    if relaunch, do: Logger.info("session #{d.id}: relaunched on purpose (#{relaunch}); resuming#{if saved["working"], do: " the cut turn", else: ""}")
    d = d |> Map.delete(:relaunch) |> Acks.connected(info)
    d = if lost_turn?(saved, how),
          do: fanout(d, %{"ev" => "turn_failed", "reason" => "daemon restarted", "id" => "#{info.jsid}:turn_failed:#{d.turns}"}),
          else: d
    d = if how == :launched and saved["jsid"] != nil, do: queue_resume(d, saved), else: d
    d = if how in [:launched, :respec], do: lost_notice(d, Daemon.take_lost_note(d.run)), else: d
    # C20 (TS subagents.hostRestarted): a relaunched daemon runs no bg task or swarm member any more
    d = case reconcile_event(d, saved, how) do
      nil -> d
      ev -> publish(d, ev)
    end
    busy = info.tools_pending != nil or info.attached_status in ["running", "busy"]
    state = if busy, do: :working, else: :idle
    d = put_status(d, if(busy, do: {"working", "turn running"}, else: {"idle", if(was_errored, do: "resumed")}))
    # R8: inputs sent but unconfirmed when we went down; a busy reattached turn will settle them itself
    d = if Map.get(d, :inflight, []) != [] and (how == :launched or not busy), do: recover_inputs(d), else: d
    # R13: one recovery note for watchers
    d = if saved["jsid"] != nil and saved["clean"] != true,
          do: fanout(d, %{"ev" => "recovery_briefing", "daemon" => to_string(how), "interrupted" => saved["interrupted"],
                          "inflight" => length(Map.get(d, :inflight, [])), "id" => "#{info.jsid}:recovery:#{d.turns}"}),
          else: d
    d = d |> Map.put(:interrupted, nil) |> Map.put(:clean_exit, false) |> Map.delete(:save_req) |> mark_saved()
    d = adopt_check(d, saved)
    write_state(d, state)
    if state == :idle, do: kick_follow_up(d), else: {:next_state, state, flush_steers(d)}
  end

  # R8: persisted before the ack and before it goes to the daemon.
  # J2: the transcript row comes with jcode's injection ack (soft_interrupt_injected), not now
  defp steer_out(d, st, msg) do
    msg = unmark_steer(msg)
    d = inflight_add(d, [msg])
    write_state(d, st)
    cid = "steer-#{System.unique_integer([:positive])}"
    Conn.cast(d.conn, steer_req(d, msg, %{client_id: cid}))
    Map.put(d, :steers, Map.get(d, :steers, []) ++ [{cid, msg}])
  end

  # v2: jcode's accepted / injected / discarded acks are the command's result (Harness.Jcode.Acks)
  defp ack_result(d, ev), do: (Acks.wake_ack(d, ev); d |> Acks.settle(ev) |> publish(Acks.result(d, ev) || %{}))

  defp send_req(d, msg),
    do: %{req: "send_message", session_id: d.jsid, content: wire_text(msg)} |> with_images(msg) |> with_reminder(msg) |> with_display() |> Acks.tag(msg, d)

  defp steer_req(d, m, extra),
    do: Map.merge(%{req: "soft_interrupt", session_id: d.jsid, content: wire_text(m), urgent: steer_urgent?(m)}, extra) |> with_images(m) |> Acks.tag(m, d)

  # H1: a human steer must not wait for the whole tool round: urgent makes jcode take it at the next
  # tool boundary (remaining tools of the round are skipped, the turn is not cancelled). System
  # notices (bg-task, resume) stay polite and join after the round.
  @doc false
  def steer_urgent?(%{"actor" => a}) when a in ["human", "lili"], do: true
  def steer_urgent?(_), do: false

  # After turn: the message waits for the running turn to end (the edge sends it with this marker)
  defp after_turn?(%{"after_turn" => true}), do: true
  defp after_turn?(_), do: false

  # jcode output seen within the live window: the foreign turn is still running now
  defp foreign_live?(d), do: now() - (Map.get(d, :foreign_last) || 0) < foreign_live_ms()
  defp foreign_live_ms, do: Polianka.Config.get(:session_foreign_live_ms)

  # Delivery trail of a person's message: one timestamped line per step (received, steered, queued,
  # sent, released, injected) so a slow delivery can be read from the log. Plain text is not traced.
  defp dlog(d, event, msg, detail \\ "") do
    if traced?(msg) do
      extra = if detail == "", do: "", else: " " <> detail
      Logger.info("delivery #{d.id} cmd=#{cmd_of(msg)} #{event}#{extra} at=#{DateTime.utc_now() |> DateTime.to_iso8601()}")
    end
    d
  end
  defp traced?(%{"actor" => a}) when a in ["human", "lili"], do: true
  defp traced?(%{"cmd_id" => c}) when is_binary(c), do: true
  defp traced?(_), do: false
  defp cmd_of(%{"cmd_id" => c}) when is_binary(c), do: c
  defp cmd_of(_), do: "-"

  defp mark_steer(msg) when is_binary(msg), do: %{"text" => msg, "steer" => true}
  defp mark_steer(msg) when is_map(msg), do: Map.put(msg, "steer", true)
  defp unmark_steer(%{"steer" => true} = m), do: (m = Map.delete(m, "steer"); if(map_size(m) == 1 and is_binary(m["text"]), do: m["text"], else: m))
  defp unmark_steer(m), do: m

  # reconnected onto a running turn: steers queued while connecting go into it now
  defp flush_steers(d) do
    {steers, rest} = Enum.split_with(:queue.to_list(d.follow_ups), &match?(%{"steer" => true}, &1))
    if steers == [] do
      d
    else
      d = %{d | follow_ups: :queue.from_list(rest)}
      Enum.reduce(steers, d, &steer_out(&2, :working, &1)) |> queue_update()
    end
  end

  # J47 (TS saveSessionWhenFree): mark the jcode session saved, labelled with our id, once per jsid
  defp mark_saved(d) do
    if Map.get(d, :saved_jsid) == d.jsid or d.jsid == nil or Map.has_key?(d, :save_req) do
      d
    else
      case Conn.request(d.conn, %{req: "set_session_saved", session_id: d.jsid, saved: true, label: d.id}) do
        {:ok, rid} -> d |> Map.put(:save_req, rid) |> Map.delete(:save_pending)
        _ -> Map.put(d, :save_pending, true)
      end
    end
  end

  # A relaunched daemon lost the turn in flight and every background task it ran: queue one
  # resume follow-up (port of TS children.ts polianka.resume) naming the lost tasks. Uncommitted
  # files never trigger or appear in it (Lili: sessions often don't run in a git repo at all).
  @doc false
  def queue_resume(d, saved) do
    lost = lost_bg(saved)
    d = %{d | bg: MapSet.new()} |> Map.put(:bg_names, %{})
    case resume_note(saved["working"] == true, lost, saved["interrupted"]) do
      nil -> d
      text ->
        text = relaunch_text(text, saved["relaunch"])
        Metrics.event(d.id, :resume_queued, %{lost: length(lost)})
        # D2/F4: one relaunch note at a time: an older one still waiting is replaced, not stacked
        rest = Enum.reject(:queue.to_list(d.follow_ups), &(is_map(&1) and &1["resume"] == true))
        %{d | follow_ups: :queue.from_list([%{"text" => text, "actor" => "system", "resume" => true} | rest])}
    end
  end

  @doc "A relaunched daemon cost a turn the session must report as failed (an intended relaunch never does)."
  def lost_turn?(saved, how), do: saved["working"] == true and how == :launched and not is_binary(saved["relaunch"])

  @doc false
  def relaunch_text(text, why) when is_binary(why) do
    String.replace(text, "Your jcode daemon was restarted mid-turn; that turn was cut off.",
      "Your sandbox was relaunched to apply #{why}; your turn was cut off there and the new access is in effect now.")
  end

  def relaunch_text(text, _), do: text

  @doc false
  def reconcile_event(d, saved, how) do
    if how == :launched and saved["jsid"] != nil,
      do: %{"ev" => "subagent_reconcile", "id" => "#{d.jsid}:reconcile:#{d.turns}:#{System.system_time(:millisecond)}",
            "live" => [], "reason" => "jcode daemon restarted", "at" => DateTime.utc_now() |> DateTime.to_iso8601()}
  end

  @doc false
  def lost_bg(saved) do
    names = saved["bg_names"] || %{}
    for(t <- saved["bg"] || [], is_binary(t), do: (case names[t] do n when is_binary(n) and n != "" -> n; _ -> t end))
    |> Enum.uniq() |> Enum.take(12)
  end

  @doc false
  def resume_note(working?, lost, interrupted \\ nil, _dirty \\ []) do
    tool = case interrupted do %{"tool" => t} when is_binary(t) and t != "" -> t; _ -> nil end
    parts =
      [if(working?, do: "Your jcode daemon was restarted mid-turn; that turn was cut off. Continue where you left off."),
       if(working? and tool, do: "It stopped during a `#{tool}` call whose result was lost; check its effect before running it again."),
       if(lost != [], do: "Background tasks that ran inside your daemon did not survive: #{Enum.join(lost, ", ")}. Check their logs and re-run what you still need; do not redo a side effect blindly.")]
      |> Enum.reject(&is_nil/1)
    cond do
      parts == [] -> nil
      working? -> "[polianka] " <> Enum.join(parts, " ")
      true -> "[polianka] Your jcode daemon was restarted. " <> Enum.join(parts, " ")
    end
  end

  @doc false
  def dirty_files(_git, nil), do: []
  def dirty_files(git, cwd) do
    case System.cmd("timeout", ["-s", "KILL", "3", git || "git", "-C", cwd, "status", "--porcelain", "--untracked-files=normal"], stderr_to_stdout: true, env: [{"GIT_OPTIONAL_LOCKS", "0"}]) do
      {out, 0} -> for l <- String.split(out, "\n", trim: true), String.length(l) > 3, do: String.slice(l, 3..-1//1)
      _ -> []
    end
  rescue
    _ -> []
  end

  # ------------------------------------------------------------ frames

  # J36 (TS jcode-host held): on hold, the gate and custom tools refuse so the turn ends
  defp frame(%{"ev" => "tool_call", "name" => "jcode_tool_gate", "call_id" => cid} = ev, _st, %{on_hold: true} = d) do
    gi = Map.put(gate_info(ev["input"]), "check", "hold")
    {:keep_state, gate_reply(d, cid, System.monotonic_time(:microsecond), {:block, @hold_gate}, :plain, gi)}
  end

  defp frame(%{"ev" => "tool_call", "call_id" => cid, "name" => name}, _st, %{on_hold: true} = d) when name not in @ask_tools do
    Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: "", error: @hold_tool})
    {:keep_state, d}
  end

  # Option E: a restart for new access is due at this boundary: hold the gate (no reply); the
  # restart ends this daemon and the resumed turn re-issues the call under the new sandbox
  defp frame(%{"ev" => "tool_call", "name" => "jcode_tool_gate"}, _st, d) when is_map_key(d, :boundary) and :erlang.map_get(:boundary, d) != nil,
    do: {:keep_state, d}

  defp frame(%{"ev" => "tool_call", "name" => "jcode_tool_gate", "call_id" => cid, "input" => inp}, _st, d) do
    t0 = System.monotonic_time(:microsecond)
    {policy, cwd} = {d.policy, d.cwd}
    studio? = inp["tool"] in @studio_edit_tools and Process.whereis(Polianka.Edge.Runtime) != nil
    case safe_decide(fn -> Guard.decide(policy, inp["tool"], inp["input"] || %{}, inp["cwd"] || cwd) end, true) do
      {:block, _} = dec -> {:keep_state, gate_reply(d, cid, t0, dec, :plain, gate_info(inp))}
      dec when dec == :allow and not studio? -> {:keep_state, gate_reply(d, cid, t0, dec, :plain, gate_info(inp))}
      dec ->
        me = self()
        {git, id} = {d.git, d.id}
        Task.Supervisor.start_child(Polianka.Tasks, fn ->
          dec = case dec do
            {:check_tracked, path} -> safe_decide(fn -> Guard.decide_tracked(policy, path, git_tracked(git, path)) end)
            x -> x
          end
          if dec == :allow and studio?, do: studio_checkpoint(id)
          send(me, {:gate_done, cid, t0, dec, gate_info(inp)})
        end)
        {:keep_state, d}
    end
  end

  defp frame(%{"ev" => "tool_call", "name" => name, "call_id" => cid} = ev, _st, d) when name in @ask_tools do
    d = fanout(%{d | ask: cid}, ev)
    emit_ask_card(d, cid, ev)
    {:next_state, :waiting_ask, d}
  end

  defp frame(%{"ev" => "tool_call", "call_id" => cid, "name" => name} = ev, _st, d) do
    cond do
      Polianka.Tools.Defs.get(name) == nil -> unknown_tool(d, cid, name)
      # gates on Lili's latest words: read the history first, a TUI prompt typed mid-turn counts (TS ensureHuman)
      name in @human_gated ->
        d2 = if Map.get(d, :hist_req) == nil, do: request_history(d), else: d
        if Map.get(d2, :hist_req) != nil,
          do: {:keep_state, Map.update(d2, :gated, [{cid, name, ev["input"]}], &(&1 ++ [{cid, name, ev["input"]}]))},
          else: {:keep_state, run_custom(d2, cid, name, ev["input"])}
      true -> {:keep_state, run_custom(d, cid, name, ev["input"])}
    end
  end

  # J2: jcode injected queued steers into the turn: now they are user rows
  defp frame(%{"ev" => "soft_interrupt_injected"} = ev, st, d) do
    ids = List.wrap(ev["client_ids"])
    {hit, rest} = Enum.split_with(Map.get(d, :steers, []), fn {cid, _} -> cid in ids end)
    d = Enum.reduce(hit, Map.put(d, :steers, rest), fn {_, m}, acc -> acc |> dlog("injected", m) |> inflight_ack(m) |> user_event(m) end)
    if hit != [], do: write_state(d, st)
    {:keep_state, if(hit == [], do: d, else: queue_update(d))}
  end

  defp frame(%{"ev" => "message_accepted"} = ev, _st, d) do
    d = case :queue.out(d.accept_q) do
      {{:value, from}, q} -> :gen_statem.reply(from, :ok); %{d | accept_q: q}
      {:empty, _} -> d
    end
    d = d |> ack_result(ev) |> accepted_ack()
    {:keep_state, fanout(d, Map.put_new(ev, "id", "#{d.jsid}:accepted:#{d.turns}:#{ev["message_id"] || ""}"))}
  end

  defp frame(%{"ev" => "turn_done"} = ev, _st, d) do
    d = fanout(%{d | turns: d.turns + 1}, Map.put_new(ev, "id", "#{d.jsid}:turn_done:#{d.turns + 1}"))
    # messages typed in a TUI during a foreign turn
    d = if Map.get(d, :foreign_turn), do: d |> Map.put(:foreign_turn, false) |> request_history(), else: d
    d = case d.pending_tools do
      nil -> d
      tools ->
        # persisted only once jcode accepted it (the reply, below): a refused config is retried
        case safe_request(d.conn, %{req: "configure_tools", session_id: d.jsid, tools: tools}) do
          {:ok, rid} -> %{d | pending_tools: nil} |> Map.put(:tools_req_id, rid) |> Map.put(:tools_req_cfg, tools)
          err ->
            Logger.warning("session #{d.id}: configure_tools after the turn not sent (#{inspect(err)}); retried after the next turn")
            d
        end
    end
    after_turn(d)
  end


  defp frame(%{"ev" => "background_progress", "task_id" => tid} = ev, st, d) when is_binary(tid) do
    bg = if ev["done"] == true, do: MapSet.delete(d.bg, tid), else: MapSet.put(d.bg, tid)
    changed = bg != d.bg
    name = ev["display_name"] || ev["name"] || ev["label"]
    names = Map.get(d, :bg_names, %{})
    names = if ev["done"] == true or not is_binary(name), do: Map.take(names, MapSet.to_list(bg)), else: Map.put(names, tid, name)
    d = fanout(Map.put(%{d | bg: bg}, :bg_names, names), ev)
    if changed, do: write_state(d, st)
    {:keep_state, d}
  end

  defp frame(%{"ev" => "wake_requested"} = ev, st, d) do
    Metrics.event(d.id, :wake_requested, %{reason: ev["reason"]})
    # the wake carries the finished task's notification, which names its id
    note = ev["notification"] || ""
    d = fanout(%{d | bg: MapSet.reject(d.bg, &String.contains?(note, &1))}, ev)
    d = if Acks.wake_queued?(d, ev), do: d, else: %{d | follow_ups: :queue.in(Acks.wake_msg(d, ev), d.follow_ups)}
    if st == :idle, do: kick_follow_up(d), else: (write_state(d, st); {:keep_state, d})
  end

  # A turn we did not start (a TUI attached to the same daemon): fetch the history so the
  # prompt reaches the hub transcript too.
  defp frame(%{"ev" => "session_status", "status" => "running"} = ev, :idle, d),
    do: {:next_state, :working, fanout(d, ev)}
  # jcode says the session is idle: a foreign turn that never sent turn_done is over, queued messages go
  defp frame(%{"ev" => "session_status", "status" => "idle"} = ev, :idle, d) when is_map_key(d, :foreign_turn) and :erlang.map_get(:foreign_turn, d) == true do
    kick_follow_up(d |> Map.put(:foreign_turn, false) |> request_history() |> fanout(ev))
  end
  defp frame(%{"ev" => "text_delta"} = ev, _st, d) do
    raw = ev["text"] || ""
    {safe, held} = Polianka.ContextRef.push(Map.get(d, :ctx_held, ""), raw)
    d = Map.put(%{d | text: [d.text | [raw]]}, :ctx_held, held)
    {:keep_state, if(safe == "", do: d, else: fanout(d, Map.put(ev, "text", safe)))}
  end

  # J17: jcode replaced the step's streamed text: restart the buffer (and the live copy) with it
  defp frame(%{"ev" => "text_replace"} = ev, _st, d) do
    raw = ev["text"] || ""
    d = d |> Map.put(:text, [raw]) |> Map.put(:ctx_held, "")
    {:keep_state, fanout(d, Map.put(ev, "text", Polianka.ContextRef.strip(raw)))}
  end

  defp frame(%{"ev" => "text_done"} = ev, _st, d) do
    text = Polianka.ContextRef.strip(ev["text"] || IO.iodata_to_binary(d.text))
    d = Map.put(d, :ctx_held, "")
    h = :crypto.hash(:sha256, [d.jsid || "", to_string(d.turns), text]) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    {:keep_state, fanout(%{d | text: []}, ev |> Map.put("text", text) |> Map.put_new("id", "#{d.jsid}:text:#{h}"))}
  end

  defp frame(%{"ev" => "tool_done", "call_id" => cid} = ev, _st, d) do
    # the durable event carries the call's name and input so core can render the tool call
    {t, tin} = Map.pop(d.tool_in, cid)
    tin = drop_sdk(tin, t)
    ev = ev |> Map.put_new("id", "#{d.jsid}:tool_done:#{cid}") |> put_tool(t)
    ev = if is_binary(ev["output"]), do: Map.update!(ev, "output", &Polianka.ContextRef.strip/1), else: ev
    if commit_call?(ev), do: note_commit(d)
    spec_write_hook(d, ev)
    {:keep_state, fanout(%{d | tool_in: tin}, ev)}
  end

  # configure_tools sent at turn_done: persist only an accepted config, else retry after the next turn
  defp frame(%{"reply_to" => r} = ev, _st, d) when r != nil and r == :erlang.map_get(:tools_req_id, d) do
    {tools, d} = d |> Map.delete(:tools_req_id) |> Map.pop(:tools_req_cfg)
    if ev["ev"] == "ok" do
      write_tools(d.home, d.id, tools)
      Metrics.event(d.id, :tools_reconfigured, %{})
      {:keep_state, d}
    else
      Logger.warning("session #{d.id}: configure_tools refused (#{inspect(ev["message"] || ev["ev"])}); retried after the next turn")
      Metrics.event(d.id, :tools_reconfigure_failed, %{})
      {:keep_state, %{d | pending_tools: d.pending_tools || tools}}
    end
  end

  # the history read for human-gated calls failed or was too big: run them without it. A too-big
  # history is not read again for gated calls for a while (it was re-downloaded on every call).
  defp frame(%{"ev" => e, "reply_to" => r} = ev, _st, d) when e in ["error", "frame_dropped"] and r != nil and r == :erlang.map_get(:hist_req, d) do
    d = if e == "frame_dropped" do
      Logger.warning("session #{d.id}: jcode history over the frame cap (#{ev["bytes"]} bytes); gated tools run without it for #{div(@hist_big_ms, 60_000)} min")
      Map.put(d, :hist_too_big, System.monotonic_time(:millisecond))
    else
      Logger.warning("session #{d.id}: get_history failed (#{inspect(ev["message"])}); gated tools run without it")
      d
    end
    {:keep_state, d |> Map.put(:hist_req, nil) |> run_gated()}
  end

  # J47: set_session_saved reply; jcode refuses while a turn runs, retried when it ends
  defp frame(%{"reply_to" => r} = ev, _st, d) when r != nil and r == :erlang.map_get(:save_req, d) do
    d = Map.delete(d, :save_req)
    cond do
      ev["ev"] != "error" -> {:keep_state, d |> Map.put(:saved_jsid, d.jsid) |> Map.delete(:save_pending)}
      Regex.match?(~r/busy/i, to_string(ev["message"])) -> {:keep_state, Map.put(d, :save_pending, true)}
      true ->
        Logger.warning("session #{d.id}: set_session_saved failed: #{ev["message"]}")
        {:keep_state, Map.delete(d, :save_pending)}
    end
  end

  defp frame(%{"ev" => "history", "reply_to" => r} = ev, st, d) when r != nil and r == :erlang.map_get(:recover_req, d) do
    d = requeue_inputs(d, ev["messages"] || [], :history)
    if st == :idle, do: kick_follow_up(d), else: (write_state(d, st); {:keep_state, d})
  end
  # get_history failed: deliver again
  # (also a recovery history too big to read: the Conn dropped it). Never the running turn's error:
  # this clause sits before the working-error one, a resume turn may already be running.
  defp frame(%{"ev" => e, "reply_to" => r}, st, d) when e in ["error", "frame_dropped"] and r != nil and r == :erlang.map_get(:recover_req, d) do
    d = requeue_inputs(Map.put(d, :recover_req, nil), [], :no_history)
    if st == :idle, do: kick_follow_up(d), else: (write_state(d, st); {:keep_state, d})
  end

  # the reply was too big to read (Conn dropped it): treat a dropped recovery
  # history as an error and forget a dropped foreign-prompt history request
  # an adopted session's first history: resume a last turn that failed under the TS host
  defp frame(%{"ev" => ev_name, "reply_to" => r} = ev, st, d) when r != nil and ev_name in ["history", "error", "frame_dropped"] and r == :erlang.map_get(:adopt_req, d) do
    d = d |> Map.put(:adopt_req, nil) |> Map.put(:adopt_checked, true)
    d = if ev_name == "history" and unanswered?(ev["messages"] || []),
          do: %{d | follow_ups: :queue.in(%{"text" => @adopt_resume, "actor" => "system", "resume" => true}, d.follow_ups)},
          else: d
    if st == :idle, do: kick_follow_up(d), else: (write_state(d, st); {:keep_state, d})
  end
  defp frame(%{"ev" => "frame_dropped", "reply_to" => r}, _st, d) when r != nil do
    cond do
      r == Map.get(d, :hist_req) -> {:keep_state, d |> Map.put(:hist_req, nil) |> run_gated()}
      true -> {:keep_state, d}
    end
  end
  # a tool_call too big to read: jcode waits for its result, so answer it with an error
  defp frame(%{"ev" => "frame_dropped", "orig_ev" => "tool_call", "call_id" => cid} = ev, _st, d) when is_binary(cid) do
    Logger.warning("session #{d.id}: tool_call #{cid} over the frame cap (#{ev["bytes"]} bytes) answered with an error")
    Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: "",
      error: "tool input too large (#{ev["bytes"]} bytes, the cap is 16 MiB): split it into smaller calls"})
    {:keep_state, d}
  end
  defp frame(%{"ev" => "frame_dropped"}, _st, d), do: {:keep_state, d}
  # error reply to our send_message: release the caller
  defp frame(%{"ev" => "error", "reply_to" => _} = ev, :working, d) do
    if Polianka.EdgeLink.Native.Turn.request_error?(ev) and ev["message"] != "Already processing a message" do
      require Logger
      Logger.warning("session #{d.id}: daemon refused a tool result: #{ev["message"]}")
      {:keep_state, d}
    else
      working_error(ev, d)
    end
  end
  defp frame(%{"ev" => "history", "reply_to" => r} = ev, _st, d) when r != nil do
    if r == Map.get(d, :hist_req), do: {:keep_state, foreign_users(Map.put(d, :hist_req, nil), ev["messages"] || []) |> run_gated()}, else: {:keep_state, d}
  end
  defp frame(%{"reply_to" => _}, _st, d), do: {:keep_state, d}
  defp frame(ev, _st, d), do: {:keep_state, if(Acks.quiet?(ev), do: d, else: d |> ack_result(ev) |> Acks.track(ev) |> fanout(ev))}

  @busy_retry_ms 3_000
  # D1/F2: jcode accepted the newest message we sent (sends are one at a time): it is delivered
  defp accepted_ack(d) do
    case Map.get(d, :sent_reqs, %{}) do
      reqs when map_size(reqs) > 0 ->
        rid = reqs |> Map.keys() |> Enum.max()
        {msg, reqs} = Map.pop(reqs, rid)
        d |> Map.put(:sent_reqs, reqs) |> inflight_ack(msg)
      _ -> d
    end
  end

  defp note_send(d, id, msg), do: Map.put(d, :sent_reqs, Map.put(Map.get(d, :sent_reqs, %{}), id, msg) |> Map.take(Enum.take(Enum.sort([id | Map.keys(Map.get(d, :sent_reqs, %{}))], :desc), 20)))

  defp busy_rejected(rid, st, d) do
    {msg, reqs} = Map.pop(Map.get(d, :sent_reqs, %{}), rid)
    if msg == nil do
      :keep_state_and_data
    else
      Logger.info("session #{d.id}: jcode busy, message re-queued")
      Metrics.event(d.id, :send_busy_requeued, %{})
      d = case :queue.out(d.accept_q) do
        {{:value, from}, q} -> :gen_statem.reply(from, :ok); %{d | accept_q: q}
        {:empty, _} -> d
      end
      inflight = Map.get(d, :inflight, [])
      i = Enum.find_index(inflight, &(&1 == msg))
      d = if i, do: Map.put(d, :inflight, List.delete_at(inflight, i)), else: d
      # its transcript row is already written: the re-send must not add another
      again = if is_map(msg), do: Map.put(msg, "recovered", true), else: %{"text" => msg, "recovered" => true}
      d = %{d | follow_ups: :queue.in_r(again, d.follow_ups)} |> Map.put(:sent_reqs, reqs)
      unless Map.get(d, :busy_wait), do: Process.send_after(self(), :busy_retry, @busy_retry_ms)
      d = Map.put(d, :busy_wait, true)
      st = if st == :idle, do: :working, else: st
      write_state(d, st)
      {:next_state, st, d |> queue_update() |> mark_queued(st)}
    end
  end

  defp send_steers(d, rest), do: for(m <- rest, cid = "steer-#{System.unique_integer([:positive])}", do: (Conn.cast(d.conn, steer_req(d, m, %{client_id: cid})); {cid, m}))

  defp kick_follow_up(d) do
    case :queue.out(d.follow_ups) do
      {{:value, msg}, q} ->
        # persisted as in flight before sending: recovery dedups against the jcode history
        rest = :queue.to_list(q)
        d = dlog(%{d | follow_ups: :queue.new()}, "released", msg, "reason=queue released to jcode")
        d = inflight_add(d, [msg | rest])
        write_state(d, :working)
        d = case Conn.request(d.conn, send_req(d, msg)) do
          {:ok, id} -> note_send(d, id, msg)
          _ -> d
        end
        # J3 (TS flush): the first follow-up starts the turn, the rest join it as steers (their
        # transcript rows come with jcode's injection ack)
        st = send_steers(d, rest)
        d = Map.delete(d, :held)
        d = if st == [], do: d, else: queue_update(Map.put(d, :steers, Map.get(d, :steers, []) ++ st))
        # a re-sent recovered input already has its transcript row
        d = if is_map(msg) and msg["recovered"],
              do: d |> Map.put(:own_sent, Enum.take([Polianka.ContextRef.strip(msg_text(msg)) | Map.get(d, :own_sent, [])], 20)) |> bump_seq(),
              else: user_event(d, msg)
        {:next_state, :working, d}
      {:empty, _} ->
        write_state(d, :idle)
        {:next_state, :idle, d}
    end
  end

  # J10/B27: after a stopped turn the queue is held (listed, Send now or her next message sends it)
  # unless she sent something after the Stop
  defp after_turn(d) do
    d = Map.delete(d, :busy_wait)
    d = if Map.get(d, :save_pending), do: mark_saved(d), else: d
    case Map.pop(d, :stop_mark) do
      {nil, d} -> kick_follow_up(d)
      {mark, d} ->
        n = :queue.len(d.follow_ups)
        if n > mark or n == 0 do
          kick_follow_up(Map.delete(d, :held))
        else
          d = Map.put(d, :held, "stopped")
          write_state(d, :idle)
          {:next_state, :idle, queue_update(d)}
        end
    end
  end

  # J2: steers jcode did not inject before the turn ended are cancelled there and become the next
  # follow-ups (TS JcodeSender.onTurnEnd)
  defp demote_steers(d, %{"ev" => k}) when k in ~w(turn_done turn_failed turn_stopped) do
    case Map.get(d, :steers, []) do
      [] -> d
      st ->
        Conn.cast(d.conn, %{req: "cancel_soft_interrupts", session_id: d.jsid, client_ids: Enum.map(st, &elem(&1, 0))})
        q = Enum.reduce(Enum.reverse(st), d.follow_ups, fn {_, m}, q -> :queue.in_r(m, q) end)
        queue_update(%{Map.put(d, :steers, []) | follow_ups: q})
    end
  end
  defp demote_steers(d, _), do: d

  # per-turn notes for turn.ended (kept outside the Data struct): J16 reasoning closed into a
  # thinking row at the step's text / tool / turn end, C24 retries and an agent-declared quiet turn
  @step_ends ~w(text_done tool_start tool_call turn_done turn_failed turn_stopped)
  defp turn_notes(d, %{"ev" => "reasoning_delta", "text" => x}) when is_binary(x),
    do: Map.put(d, :thinking, [Map.get(d, :thinking, []) | [x]])
  defp turn_notes(d, %{"ev" => k} = ev) when k in @step_ends do
    d = case IO.iodata_to_binary(Map.get(d, :thinking, [])) do
      "" -> d
      t ->
        n = Map.get(d, :thinking_n, 0) + 1
        d |> Map.put(:thinking, []) |> Map.put(:thinking_n, n)
        |> fanout(%{"ev" => "thinking", "text" => t, "id" => "#{d.jsid}:thinking:#{d.turns}:#{n}"})
    end
    quiet_note(d, ev)
  end
  defp turn_notes(d, %{"ev" => "connection_phase", "phase" => "retrying" <> _} = ev) do
    r = Map.get(d, :retried) || %{"count" => 0}
    d = Map.put(d, :retried, Map.merge(r, %{"count" => r["count"] + 1, "label" => ev["phase"]}))
    # jcode-map.ts:461: a provider fallback is a model change divider
    case ev["phase"] do
      "retrying on " <> to -> fanout(d, %{"ev" => "model_change", "text" => "Serving #{to}", "id" => "#{d.jsid}:serving:#{d.turns}:#{r["count"]}"})
      _ -> d
    end
  end
  defp turn_notes(d, %{"ev" => "tool_done", "call_id" => c} = ev), do: quiet_note(d, Map.put(ev, "input", ev["input"] || (d.tool_in[c] && d.tool_in[c].input)) |> Map.put_new("name", d.tool_in[c] && d.tool_in[c].name))
  # J62 (TS jcode-root.ts:383): jcode pushed its discovered catalog: the picker re-reads it (bounded, 5 s)
  defp turn_notes(d, %{"ev" => "runtime_info"}) do
    PoliankaWeb.Read.models_stale(d.id)
    d
  end
  defp turn_notes(d, %{"ev" => "model_info"} = ev) do
    Logger.info("session #{d.id}: request runs model #{ev["model"]} effort #{ev["reasoning_effort"]}")
    now = {ev["model"], ev["reasoning_effort"]}
    case Map.get(d, :model_seen) do
      # the first served model reaches the session row (no transcript divider): a spawn without a model
      # showed nothing (or only the planned default) until a switch
      nil ->
        d = Map.put(d, :model_seen, now)
        {m, e} = now
        if is_binary(m) or is_binary(e),
          do: fanout(d, %{"ev" => "model_change", "silent" => true, "model" => is_binary(m) && model_spec(ev["provider"], m) || nil,
                          "level" => e, "id" => "#{d.jsid}:model:#{System.unique_integer([:positive])}"}),
          else: d
      # the same model and effort again: no divider, but the node row is re-set to the level jcode runs (a planned,
      # recorded or adopted value may have overwritten it since the last change); a silent "applied" event, not a transcript row
      ^now ->
        {m, e} = now
        if is_binary(e),
          do: fanout(d, %{"ev" => "applied", "model" => is_binary(m) && model_spec(ev["provider"], m) || nil, "level" => e,
                          "id" => "#{d.jsid}:applied:#{System.unique_integer([:positive])}"}),
          else: d
      {m0, e0} ->
        {m, e} = now
        d = Map.put(d, :model_seen, now)
        spec = model_spec(ev["provider"], m)
        id = "#{d.jsid}:model:#{System.unique_integer([:positive])}"
        cond do
          m != m0 and is_binary(m) -> fanout(d, %{"ev" => "model_change", "text" => spec, "model" => spec, "level" => e, "id" => id})
          e != e0 and is_binary(e) -> fanout(d, %{"ev" => "model_change", "text" => "thinking: #{e}", "level" => e, "id" => id})
          true -> d
        end
    end
  end
  # J20 (TS jcode-map "compacted"): a compaction row in the transcript, counted for get_session_stats
  defp turn_notes(d, %{"ev" => "compacted"} = ev) do
    d = if Map.get(d, :compact_state), do: Map.put(d, :compact_state, Polianka.Root.Compact.done(d.compact_state, ev["tokens_after"] || ev["estimated_tokens_after"])), else: d
    n = Map.get(d, :compactions, 0) + 1
    msg = if is_binary(ev["message"]) and ev["message"] != "", do: ev["message"], else: "compacted"
    d |> Map.put(:compactions, n) |> fanout(%{"ev" => "compaction", "text" => msg, "id" => "#{d.jsid}:compaction:#{d.turns}:#{n}"})
  end
  defp turn_notes(d, _), do: d

  defp quiet_note(d, %{"name" => name, "input" => input}) when name in ["hub_status", "contact_parent"] do
    a = case input do
      m when is_map(m) -> m
      x when is_binary(x) or is_list(x) -> (case JSON.decode(IO.iodata_to_binary(x)) do {:ok, m} when is_map(m) -> m; _ -> %{} end)
      _ -> %{}
    end
    if a["quiet"] == true or a["turn_kind"] == "housekeeping", do: Map.put(d, :quiet, true), else: d
  end
  defp quiet_note(d, _), do: d

  # J9: steering (awaiting injection) and follow-up (queued for the next turn) inputs
  defp queue_update(d) do
    fanout(d, %{"ev" => "queue_update", "id" => "#{d.jsid}:queue:#{System.unique_integer([:positive])}",
                "steering" => Enum.map(Map.get(d, :steers, []), fn {_, m} -> msg_text(m) end),
                "follow_up" => Enum.map(:queue.to_list(d.follow_ups), &msg_text/1)}
                |> then(&if(h = Map.get(d, :held), do: Map.put(&1, "held", h), else: &1)))
  end

  # J65: images ride along as jcode's [mime, base64] pairs
  defp with_images(req, %{"images" => [_ | _] = imgs}), do: Map.put(req, :images, Enum.map(imgs, &image_pair/1))
  defp with_images(req, _), do: req

  # jcode send_message system_reminder: hub context for the model that is not part of the user's text
  @doc false
  def with_reminder(req, %{"reminder" => r}) when is_binary(r) and r != "", do: Map.put(req, :system_reminder, r)
  def with_reminder(req, _), do: req

  # typed notice for the host UI: additive next to the legacy `[polianka]` text (old jcode still sniffs the text)
  @doc false
  def with_display(%{content: c} = req) when is_binary(c) do
    case Polianka.Notice.display(c) do
      nil -> req
      d -> Map.put(req, :display, d)
    end
  end
  def with_display(req), do: req

  defp image_pair([m, b]), do: [m, b]
  defp image_pair(%{"mime" => m, "data" => b}), do: [m, b]
  defp image_pair(%{"mimeType" => m, "data" => b}), do: [m, b]

  @doc false
  def put_images(msg, nil), do: msg
  def put_images(msg, []), do: msg
  def put_images(msg, imgs) when is_list(imgs), do: Map.put(if(is_map(msg), do: msg, else: %{"text" => msg}), "images", imgs)

  defp msg_text(%{"text" => t}), do: t
  defp msg_text(t), do: t

  # What the agent receives: Lili's messages carry an explicit "[Lili · <time>]" header on every
  # path (send, steer, queued, re-sent after restart); the durable transcript keeps msg_text.
  defp wire_text(%{"actor" => a} = m) when a in ["human", "lili"], do: lili_mark(msg_text(m), m["at"])
  defp wire_text(m), do: msg_text(m)

  @doc "Prefix `text` with Lili's header (idempotent)."
  def lili_mark(text, at \\ nil) do
    if String.starts_with?(text, "[Lili · "), do: text, else: lili_header(at) <> "\n" <> text
  end

  @doc "`[Lili · 2026-11-23 21:49Z]`: the marker the agent sees on every message Lili sends."
  def lili_header(at \\ nil) do
    t = case at && DateTime.from_iso8601(at) do {:ok, dt, _} -> dt; _ -> DateTime.utc_now() end
    "[Lili · " <> Calendar.strftime(t, "%Y-%m-%d %H:%MZ") <> "]"
  end

  defp stamp_human(%{"actor" => a} = m) when a in ["human", "lili"], do: Map.put_new(m, "at", DateTime.utc_now() |> DateTime.to_iso8601())
  defp stamp_human(m), do: m

  # D1/F3: only what a person (or a session) wrote is worth sending again after a crash: system
  # lines (background-task notes, resume and relaunch notes, the continue nudge) are rebuilt by the
  # session itself when needed, and replaying them is what flooded sessions with old notices
  defp inflight_add(d, msgs), do: Map.put(d, :inflight, Map.get(d, :inflight, []) ++ Enum.filter(msgs, &replayable?/1))

  @doc false
  def replayable?(%{"actor" => "system"}), do: false
  def replayable?(%{"resume" => true}), do: false
  def replayable?(_), do: true

  # D1/F2: a message jcode acknowledged is delivered: it leaves the recovery list now, not at turn end
  defp inflight_ack(d, _msg) when :erlang.map_get(:harness_branch, d) == :v2, do: d
  defp inflight_ack(d, msg) do
    inflight = Map.get(d, :inflight, [])
    case Enum.find_index(inflight, &(&1 == msg)) do
      nil -> d
      i -> Map.put(d, :inflight, List.delete_at(inflight, i))
    end
  end
  defp bump_seq(d), do: Map.put(d, :turn_seq, Map.get(d, :turn_seq, 0) + 1)

  @turn_end_evs ~w(turn_done turn_failed turn_stopped)
  @compactions ~w(compaction compaction_start compaction_end compacted)
  # a turn end settles everything sent into it (in flight inputs are in the jcode history now)
  defp track_turn_end(d, %{"ev" => k}, _st) when k in @turn_end_evs and :erlang.map_get(:harness_branch, d) == :v2, do: Map.put(d, :last_outcome, k)
  defp track_turn_end(d, %{"ev" => k}, _st) when k in @turn_end_evs,
    do: d |> Map.put(:inflight, []) |> Map.put(:last_outcome, k)
  defp track_turn_end(d, %{"ev" => k}, st) when k in @compactions and st in [:working, :waiting_ask],
    do: Map.put(d, :compaction_seq, Map.get(d, :turn_seq, 0))
  defp track_turn_end(d, _ev, _st), do: d

  defp continue_timer(d, %{"ev" => "turn_failed"}) do
    seq = Map.get(d, :turn_seq, 0)
    if Map.get(d, :compaction_seq) == seq,
      do: [{{:timeout, :continue}, Polianka.Config.get(:session_continue_ms), seq}],
      else: []
  end
  defp continue_timer(_d, _ev), do: []

  defp stall_ms, do: Polianka.Config.get(:session_stall_ms)
  defp stall_timer(:working), do: [{{:timeout, :stall}, stall_ms(), nil}]
  defp stall_timer(_), do: [{{:timeout, :stall}, :infinity, nil}]

  # ---- R8 / J5 B4: inputs in flight at a restart, deduped against the jcode history

  defp recover_inputs(d) do
    case Map.get(d, :inflight, []) do
      [] -> d
      _ when :erlang.map_get(:harness_branch, d) == :v2 -> requeue_inputs(d, [], :no_history)
      _ ->
        # only a recent tail of the stored record: a full get_history can pass the 16 MB frame cap
        req = %{req: "peek_session", session_id: d.jsid, limit: recover_limit(length(Map.get(d, :inflight, [])))}
        case (try do Conn.request(d.conn, req) catch :exit, e -> {:error, e} end) do
          {:ok, id} -> Map.put(d, :recover_req, id)
          # no history to check: deliver again (at least once beats losing her message)
          _ -> requeue_inputs(d, [], :no_history)
        end
    end
  end

  @doc false
  defdelegate recover_limit(n), to: Polianka.Harness.Jcode.Legacy
  @doc false
  defdelegate missing_inputs(inflight, msgs), to: Polianka.Harness.Jcode.Legacy

  defp requeue_inputs(d, msgs, how) do
    inflight = Map.get(d, :inflight, [])
    missing = if how == :no_history, do: inflight, else: missing_inputs(inflight, msgs)
    marked = Enum.map(missing, fn m when is_map(m) -> Map.put(m, "recovered", true); t -> %{"text" => t, "recovered" => true} end)
    # a resume note queued at connect stays first
    {lead, rest} = Enum.split_while(:queue.to_list(d.follow_ups), &(is_map(&1) and &1["resume"] == true))
    d = %{d | follow_ups: :queue.from_list(lead ++ marked ++ rest)} |> Map.put(:inflight, []) |> Map.put(:recover_req, nil)
    if inflight != [] do
      Metrics.event(d.id, :inputs_recovered, %{resent: length(missing), delivered: length(inflight) - length(missing)})
      # D1/F6: say what was sent again and why (log + stream event), so a double message can be traced
      sample = Enum.map(missing, &(&1 |> msg_text() |> to_string() |> String.slice(0, 60)))
      Logger.warning("session #{d.id}: #{length(missing)} of #{length(inflight)} unconfirmed inputs sent again (#{how}): #{inspect(sample)}")
      fanout(d, %{"ev" => "inputs_recovered", "resent" => length(missing), "delivered" => length(inflight) - length(missing), "how" => to_string(how),
                  "reason" => if(how == :no_history, do: "history unreadable", else: "not in jcode history"), "texts" => sample})
    else
      d
    end
  end

  # Durable record of the prompt (message_accepted carries no content); id is deterministic
  # per turn and text so a re-emit after restart dedups in core.
  defp user_event(d, msg) do
    text = Polianka.ContextRef.strip(msg_text(msg))
    # H10: the command id keeps two identical texts sent in one turn as separate rows (a re-emit of the same command still dedups)
    cid = if is_map(msg) and is_binary(msg["cmd_id"]), do: msg["cmd_id"], else: ""
    h = :crypto.hash(:sha256, [d.jsid || "", to_string(d.turns), text, 0, cid]) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    ev = %{"ev" => "user", "id" => "#{d.jsid}:user:#{h}", "session_id" => d.jsid, "text" => text}
    d = Map.put(d, :own_sent, Polianka.Tools.HumanInput.note_send(Map.get(d, :own_sent, []), text))
    actor = if is_map(msg), do: msg["actor"]
    # A turn Lili started stays hers: notices and steers injected later don't take it over.
    turn_actor = if actor == "human" or Map.get(d, :turn_actor) == "human", do: "human", else: actor || "agent"
    d = d |> Map.put(:turn_actor, turn_actor) |> bump_seq()
    d = if actor == "human", do: Map.put(d, :last_human, %{"text" => text, "at" => System.system_time(:millisecond)}), else: d
    ev = if actor, do: Map.put(ev, "actor", actor), else: ev
    ev = if is_map(msg) and is_binary(msg["via"]), do: Map.put(ev, "via", msg["via"]), else: ev
    fanout(d, if(is_map(msg) and msg["cmd_id"], do: Map.put(ev, "cmd_id", msg["cmd_id"]), else: ev))
  end

  # Turn activity while idle means another client (a TUI on the daemon socket) started a turn:
  # jcode does not send that client's prompt, so read it from the history (again at turn_done).
  @turn_activity ~w(text_delta text_done tool_start tool_exec reasoning_delta session_status message_accepted)
  defp foreign_activity(d, %{"session_id" => sid}, :idle) when is_binary(sid) and sid != "" and sid != d.jsid and d.jsid != nil, do: d
  defp foreign_activity(d, %{"ev" => e} = ev, :idle) when e in @turn_activity do
    cond do
      compacting?(d) -> d
      e == "session_status" and ev["status"] != "running" -> d
      Map.get(d, :foreign_turn) == true -> Map.put(d, :foreign_last, now())
      true ->
        d |> Map.put(:foreign_turn, true) |> Map.put(:foreign_turn_at, before_now()) |> Map.put(:foreign_last, now())
          |> request_history()
    end
  end
  defp foreign_activity(d, _ev, _st), do: d


  # once per adopted session: read its history and resume a turn the TS host left unanswered
  @doc false
  def adopt_check(d, saved) do
    checked = saved["adopt_checked"] == true or Map.get(d, :adopt_checked) == true
    d = Map.put(d, :adopt_checked, checked)
    if d.adopted and not checked and d.conn != nil and is_binary(d.jsid) do
      case Conn.request(d.conn, %{req: "peek_session", session_id: d.jsid, limit: 20}) do
        {:ok, id} -> Map.put(d, :adopt_req, id)
        _ -> d
      end
    else
      d
    end
  catch
    :exit, _ -> d
  end

  @doc false
  # the last user/assistant message is the user's: the turn never got its reply
  def unanswered?(msgs) do
    case msgs |> Enum.filter(&(is_map(&1) and &1["role"] in ["user", "assistant"])) |> List.last() do
      %{"role" => "user"} -> true
      _ -> false
    end
  end

  # just before now (ISO): a prompt read later sorts ahead of the turn it started
  defp before_now, do: DateTime.utc_now() |> DateTime.add(-1, :millisecond) |> DateTime.to_iso8601()

  defp request_history(%{conn: c, jsid: j} = d) when c != nil and is_binary(j) do
    if hist_too_big?(d) do
      d
    else
      case Conn.request(c, %{req: "get_history", session_id: j}) do
        {:ok, id} ->
          Process.send_after(self(), {:hist_timeout, id}, hist_timeout_ms())
          Map.put(d, :hist_req, id)
        _ -> d
      end
    end
  catch
    :exit, _ -> d
  end
  defp request_history(d), do: d

  # the history was over the frame cap recently: do not download it again yet
  defp hist_too_big?(d) do
    case Map.get(d, :hist_too_big) do
      t when is_integer(t) -> System.monotonic_time(:millisecond) - t < @hist_big_ms
      _ -> false
    end
  end

  defp hist_timeout_ms, do: Polianka.Config.get(:session_history_timeout_ms)

  defp safe_request(conn, req) do
    Conn.request(conn, req)
  catch
    :exit, why -> {:error, why}
  end

  # gated tool calls waiting on the history read run now, in order
  defp run_gated(d) do
    {calls, d} = Map.pop(d, :gated, [])
    Enum.reduce(calls, d, fn {cid, name, input}, acc -> run_custom(acc, cid, name, input) end)
  end

  @doc false
  # A history user row that is machine input, never Lili typing: agent deliveries and polianka
  # notices ("[polianka] ...", "[from x] ..."), jcode background-task / swarm notices, and rows
  # that are only system-reminder blocks.
  def harness_row?(t) do
    # paragraphs matter to the shared classifier (a jcode batch), so classify the reminder-stripped
    # text, not the whitespace-collapsed norm form
    raw = t |> to_string() |> Polianka.ContextRef.strip() |> String.replace(~r/<system-reminder>.*?<\/system-reminder>/s, "\n\n")
    Polianka.Tools.HumanInput.norm(t) == "" or Polianka.Notice.notice?(raw)
  end

  @doc false
  # User prompts in a jcode history that this server did not send. Only prompts after the last
  # seen index count; with no baseline yet, only the newest one (the prompt of this turn).
  # Ids are per history index, so a re-fetch never duplicates.
  def foreign_users(d, msgs) do
    users = for {%{"role" => "user", "content" => t0}, i} <- Enum.with_index(msgs), is_binary(t0),
                t = Polianka.ContextRef.strip(t0), String.trim(t) != "", do: {i, t}
    seen = Map.get(d, :hist_seen)
    fresh = case seen do
      nil -> Enum.take(users, -1)
      n -> Enum.filter(users, fn {i, _} -> i >= n end)
    end
    {d, own} = Enum.reduce(fresh, {d, Map.get(d, :own_sent, [])}, fn {i, t}, {d, own} ->
      case Polianka.Tools.HumanInput.classify(own, t) do
        {:own, own} -> {d, own}
        {:human, _} ->
          if harness_row?(t), do: {d, own}, else: human_row(d, i, t, own)
      end
    end)
    d |> Map.put(:own_sent, own) |> Map.put(:hist_seen, length(msgs))
  end

  defp human_row(d, i, t, own) do
        h = :crypto.hash(:sha256, t) |> Base.encode16(case: :lower) |> binary_part(0, 8)
        # typed by the human at a TUI: credit it like a hub prompt (human-input gates read last_human)
        d = d |> Map.put(:turn_actor, "human") |> Map.put(:last_human, %{"text" => Polianka.Tools.HumanInput.norm(t), "at" => System.system_time(:millisecond)})
        ev = %{"ev" => "user", "id" => "#{d.jsid}:user:hist:#{i}:#{h}", "session_id" => d.jsid, "text" => t, "via" => "tui", "actor" => "human"}
        # the prompt came before the turn's first event, not when the history reply arrived
        ev = case Map.get(d, :foreign_turn_at) do at when is_binary(at) -> Map.put(ev, "ts", at); _ -> ev end
        {fanout(d, ev), own}
  end

  @doc false
  # C35 (children.ts 1848): a successful bash/ipython call that ran `git commit`
  def commit_call?(%{"name" => n} = ev) when n in ["bash", "ipython"] do
    i = ev["input"]
    cmd = if is_map(i), do: i["command"] || i["code"], else: i
    ev["error"] in [nil, "", false] and ev["is_error"] != true and is_binary(cmd) and
      Regex.match?(~r/\bgit\b[^;&|\n]*\bcommit\b/, cmd)
  end
  def commit_call?(_), do: false

  @doc """
  R46 (TS children.ts:1849 / root.ts:4228): paths a successful write/edit/multiedit/apply_patch
  tool_done wrote; [] for any other or failed call.
  """
  def written_paths(%{"name" => n, "input" => i} = ev) when n in ~w(write edit multiedit) and is_map(i) do
    if ev["error"], do: [], else: Enum.filter([i["file_path"] || i["path"]], &is_binary/1)
  end
  def written_paths(%{"name" => "apply_patch", "input" => i} = ev) do
    patch = case i do
      m when is_map(m) -> m["patch_text"] || m["patch"] || m["input"]
      s -> s
    end
    if ev["error"] || not is_binary(patch), do: [],
      else: Regex.scan(~r/^\*\*\* (?:Add|Update) File: (.+)$|^\+\+\+ (?:b\/)?(\S+)/m, patch)
            |> Enum.map(fn m -> Enum.find(tl(m), &(&1 != "")) end) |> Enum.reject(&(&1 in [nil, "/dev/null"])) |> Enum.uniq()
  end
  def written_paths(_), do: []

  # an agent write of dev/specs/*.md re-checks the spec's build gate (Files.on_agent_file_write)
  defp spec_write_hook(d, ev) do
    case Enum.filter(written_paths(ev), &String.contains?(&1, "specs/")) do
      [] -> :ok
      paths ->
        repo = topic_folder(d.cwd)
        ctx = default_ctx(d) |> Map.merge(%{repo: repo, send: fn sid, text -> send_message(sid, text) end})
        if repo, do: Task.start(fn -> for p <- paths, do: Polianka.Tools.Files.on_agent_file_write(ctx, p, d.cwd) end)
        :ok
    end
  end

  # HEAD of the session's checkout -> its report's commits block (reports.ts noteCommit)
  defp note_commit(d) do
    ctx = (d.tool_ctx || default_ctx(d)) |> Map.put(:call_id, "commit:#{System.unique_integer([:positive])}")
    cwd = d.cwd
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      with true <- is_binary(cwd),
           {out, 0} <- System.cmd("git", ["-C", cwd, "log", "-1", "--format=%H%x09%s"], stderr_to_stdout: true),
           [sha | rest] <- String.split(String.trim(out), "\t"),
           true <- Regex.match?(~r/^[0-9a-f]{7,40}$/, sha) do
        Polianka.Tools.call(ctx, "report_update", %{"commit" => %{"sha" => sha, "msg" => Enum.join(rest, "\t")}})
      end
    end)
  rescue
    _ -> :ok
  end

  # Option E: a pending tool-boundary action fires once the in-flight tool calls have returned
  # (or the turn ended); a gate call while it is pending fires it too (the gate is held, see frame/3)
  @boundary_ends ~w(turn_done turn_failed turn_stopped)
  defp boundary_check(d, %{"ev" => e} = ev) do
    gate? = e == "tool_call" and ev["name"] == "jcode_tool_gate"
    if Map.get(d, :boundary) != nil and (gate? or e in @boundary_ends or (e == "tool_done" and tools_in_flight(d) == 0)),
      do: fire_boundary(d), else: d
  end
  defp boundary_check(d, _), do: d

  defp fire_boundary(d) do
    {{m, f, a}, d} = Map.pop(d, :boundary)
    try do
      apply(m, f, a)
    catch
      k, e -> Logger.warning("session #{d.id}: tool-boundary action failed: #{inspect({k, e}, limit: 10)}")
    end
    d
  end

  # tool calls started and not yet returned (the gate's own call is not one)
  defp tools_in_flight(d), do: Enum.count(d.tool_in, fn {_, t} -> t.name != "jcode_tool_gate" and not Map.get(t, :sdk, false) end)

  # Collect a tool call's name and input (tool_start / tool_input_delta / tool_call) for tool_done.
  @tool_in_cap 65_536
  defp note_tool(d, %{"ev" => "tool_start", "call_id" => c, "name" => n}) when is_binary(c),
    do: %{d | tool_in: Map.update(d.tool_in, c, %{name: n, input: []}, &%{&1 | name: n})}
  defp note_tool(d, %{"ev" => "tool_input_delta", "call_id" => c, "delta" => x}) when is_binary(c) and c != "" and is_binary(x) do
    t = Map.get(d.tool_in, c, %{name: nil, input: []})
    if IO.iodata_length(t.input) > @tool_in_cap, do: d, else: %{d | tool_in: Map.put(d.tool_in, c, %{t | input: [t.input, x]})}
  end
  # an SDK callback (custom tool or gate) has jcode's own call id, not the model's tool id that
  # tool_start/tool_done carry: it never gets a tool_done, so it is marked sdk and not counted in flight
  defp note_tool(d, %{"ev" => "tool_call", "call_id" => c, "name" => n} = ev) when is_binary(c),
    do: %{d | tool_in: Map.put(d.tool_in, c, %{name: n, input: ev["input"], sdk: true})}
  # the assembled input of tool_exec stands in when no tool_input_delta streamed (tool_done must not blank it)
  defp note_tool(d, %{"ev" => "tool_exec", "call_id" => c, "input" => %{} = i}) when is_binary(c) do
    case Map.get(d.tool_in, c) do
      %{input: []} = t -> %{d | tool_in: Map.put(d.tool_in, c, %{t | input: i})}
      _ -> d
    end
  end
  defp note_tool(d, _), do: d

  defp drop_sdk(tin, %{name: n}) when is_binary(n),
    do: Map.reject(tin, fn {_, t} -> Map.get(t, :sdk, false) and t.name == n end)
  defp drop_sdk(tin, _), do: tin

  defp put_tool(ev, nil), do: ev
  defp put_tool(ev, %{name: n, input: i}) do
    input =
      case i do
        l when is_list(l) or is_binary(l) ->
          raw = IO.iodata_to_binary(l)
          case raw != "" && JSON.decode(raw) do
            {:ok, v} -> v
            _ -> if raw == "", do: nil, else: raw
          end
        v -> v
      end
    ev = if n, do: Map.put_new(ev, "name", n), else: ev
    if input == nil, do: ev, else: Map.put_new(ev, "input", input)
  end

  # ------------------------------------------------------------ fanout / outbox

  # bugs.md #6: a card for the blocking ask tool call, linked by `call_id` (its call_key), so an
  # answer to this card resolves exactly this call and an answer to any other card never does
  @doc false
  def ask_card(d, cid, ev) do
    inp = if is_map(ev["input"]), do: ev["input"], else: %{}
    key = call_key(d, cid)
    q = inp["question"] || inp["title"] || inp["takeaway"] || "a question"
    opts = for o <- List.wrap(inp["options"]), o = opt(o), o != nil, do: o
    %{"id" => ask_card_id(key), "node" => d.id, "session" => d.id, "status" => "open", "kind" => "question",
      "takeaway" => trunc_line(to_string(q), 200), "body" => inp["body"] || inp["context"], "options" => opts,
      "allow_free_text" => true, "blocking" => true, "call_id" => key, "tool" => ev["name"]}
    |> Map.reject(fn {_, v} -> v in [nil, []] end)
  end

  defp opt(o) when is_binary(o), do: %{"id" => o, "label" => o}
  defp opt(%{} = o) do
    l = o["label"] || o["id"] || o["value"]
    if is_binary(l), do: %{"id" => to_string(o["id"] || l), "label" => l}
  end
  defp opt(_), do: nil

  defp emit_ask_card(d, cid, ev) do
    if Polianka.Locality.local?(Polianka.Edge.Runtime) do
      card = ask_card(d, cid, ev)
      Polianka.Edge.Runtime.HostDeps.emit("ask.created", d.id, card, card["takeaway"])
    end
  rescue
    e -> Logger.warning("session #{d.id}: ask card not emitted: #{Exception.message(e)}")
  catch
    _, _ -> :ok
  end

  defp fanout(d, ev) do
    {d, ev} = turn_track(d, ev)
    d = context_publish(d, ev)
    n = d.published
    d = publish(d, ev)
    d = emit_status(d, ev)
    for {_, p} <- d.subs, do: send(p, {:session_event, d.id, ev})
    Metrics.stream(d.id, ev)
    # live view of the node page (text deltas, tool events, ...); best effort, never blocks
    # a text delta that went to the link is relayed to the page by core (once, coalesced)
    relayed = ev["ev"] == "text_delta" and d.published > n
    if not relayed and Polianka.Locality.core_pubsub?(), do: Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> d.id, {:stream, d.id, ev})
    d
  end

  # the composer's context usage while a turn runs (turn.ended only sets it when the turn ends): a
  # token_usage that moves it publishes a throttled "context" link event -> session.status
  defp context_publish(d, %{"ev" => "token_usage"}) do
    case Map.get(d, :turn) do
      %Polianka.EdgeLink.Native.Turn{} = t ->
        case Polianka.EdgeLink.Native.Turn.context_due(t, Map.get(d, :ctx_last), System.monotonic_time(:millisecond)) do
          {c, last} ->
            ev = %{"ev" => "context", "id" => "#{d.jsid}:context:#{System.system_time(:millisecond)}",
                   "tokens" => c["tokens"], "context_window" => c["context_window"], "cost" => Polianka.EdgeLink.Native.Cost.stats(t.cost)}
            d |> Map.put(:ctx_last, last) |> publish(ev)
          nil -> d
        end
      _ -> d
    end
  end
  defp context_publish(d, _ev), do: d

  # C37/C38: the session row's working / waiting_ask / idle status and detail, computed by
  # Tools.SessionStatus at each turn transition and published only when it changes
  defp emit_status(d, ev) do
    case status_for(d, ev) do
      nil -> d
      sd ->
        if sd == Map.get(d, :last_status), do: d, else: put_status(d, sd, ev["ev"] == "user")
    end
  end

  # turn_start: this status opens a new turn (the user event), so a declared-done flag no longer holds
  defp put_status(d, {st, det} = sd, turn_start \\ false) do
    n = Map.get(d, :status_seq, 0) + 1
    # the boot token keeps ids unique across a restart of this server (status_seq restarts at 0; the hub drops a repeated id)
    boot = Map.get(d, :status_boot) || System.os_time(:nanosecond)
    d = Map.put(d, :status_boot, boot)
    # C38: the board field this session knows (cost/context ride on turn.ended, posts/waits come from core,
    # autonomy from the runtime)
    d = publish(d, %{"ev" => "status", "id" => "#{d.jsid}:status:#{d.turns}:#{boot}.#{n}", "status" => st, "status_detail" => det,
                     "sandbox_state" => if(Map.get(d, :sandbox) == nil, do: "off", else: "on")}
                   |> then(fn e -> if turn_start, do: Map.put(e, "turn_start", true), else: e end))
    d |> Map.put(:last_status, sd) |> Map.put(:status_seq, n)
  end

  @doc false
  # {status, detail} for an event that moves the session's run state, else nil (pure)
  def status_for(d, %{"ev" => kind} = ev) do
    alias Polianka.Tools.SessionStatus
    rec = %{"status" => "idle", "stopped_by" => ev["stopped_by"]}
    cond do
      kind == "user" -> SessionStatus.compute(rec, %{"active" => true, "detail" => "thinking"})
      kind == "tool_call" and ev["name"] in @ask_tools ->
        q = get_in(ev, ["input", "question"]) || get_in(ev, ["input", "title"]) || "a question"
        SessionStatus.compute(rec, %{"blocking_asks" => [%{"takeaway" => trunc_line(q, 100)}]})
      kind == "tool_start" and is_binary(ev["name"]) -> SessionStatus.compute(rec, %{"active" => true, "detail" => ev["name"]})
      kind in ~w(turn_done turn_failed turn_stopped) ->
        t = if is_map(ev["turn"]), do: ev["turn"], else: %{}
        take = if is_binary(t["last_text"]) and String.trim(t["last_text"]) != "", do: trunc_line(t["last_text"], 100)
        rt = %{"last_takeaway" => take, "autonomy" => if(Map.get(d, :on_hold) == true, do: "hold")}
        SessionStatus.compute(Map.put(rec, "stopped_by", t["stopped_by"]), rt)
      true -> nil
    end
  end
  def status_for(_d, _ev), do: nil

  defp trunc_line(t, n) do
    l = t |> String.trim() |> String.split("\n") |> hd()
    if String.length(l) > n, do: String.slice(l, 0, n - 1) <> "…", else: l
  end

  # turn accumulator (tools used, duration, cost) kept outside the Data struct so hot loads keep
  # working; a turn end carries its summary as "turn" (EdgeLink.Native emits turn.ended from it)
  alias Polianka.EdgeLink.Native.Turn
  @turn_ends ~w(turn_done turn_failed turn_stopped)
  # R15: frames of a compaction we asked for (Conn.cast "compact" at turn_done) are not a turn: a
  # failed compaction (e.g. the backend's summary request over the model's limit) is logged and
  # noted, never reported as "turn failed"; the next prompt ends the window
  defp turn_track(d, %{"ev" => kind} = ev) when kind != "user" and is_map_key(d, :compacting) do
    t = Map.get(d, :turn)
    if not compacting?(d) or (t && t.active and not Map.get(d, :compact_turn, false)) do
      turn_track(Map.delete(d, :compacting), ev)
    else
      compaction_frame(Map.put(d, :compact_turn, true), kind, ev)
    end
  end

  defp turn_track(d, %{"ev" => kind} = ev) do
    d = if kind == "user", do: Map.drop(d, [:compacting, :compact_turn]), else: d
    t = Map.get(d, :turn) || Turn.new()
    t = if kind == "model_info" and is_binary(ev["model"]), do: Turn.set_model(t, ev["model"], ev["provider"]), else: t
    t = Turn.observe(t, ev)
    {t, ev} = if kind == "text_done", do: (case Turn.take_usage(t) do
      {nil, t} -> {t, ev}
      {u, t} -> {t, Map.put(ev, "usage", u)}
    end), else: {t, ev}
    ev = if kind == "turn_stopped", do: Map.put_new(ev, "id", "#{d.jsid}:turn_stopped:#{d.turns}"), else: ev
    if kind == "user", do: root_wake(d, &Polianka.Root.Server.turn_started(&1, d.id))
    # C17: the edge registry records first_turn_at (kickoff-on-restart only for sessions that never ran a turn)
    if kind == "user", do: Polianka.Edge.Runtime.turn_started(d.id)
    # C29: the edge registry closes an open studio turn (record + changed-files chip)
    if kind in @turn_ends, do: Polianka.Edge.Runtime.turn_ended(d.id)
    if kind in @turn_ends and not Map.has_key?(ev, "turn") do
      started_wall = t.started_ms && System.system_time(:millisecond) - (System.monotonic_time(:millisecond) - t.started_ms)
      {s, t} = Turn.finish(t, ev)
      # failed-turn auto-resume + manager wake (Root.Server.turn_ended/3): the plan rides on the
      # turn summary so EdgeLink.Native emits turn.ended.auto_resume / a notify-gated turn.error
      te = %{"outcome" => s["outcome"] || %{"turn_failed" => "errored", "turn_stopped" => "aborted"}[kind] || "done",
             "error" => s["error"] || ev["reason"] || ev["error"], "name" => Map.get(d, :name), "last_text" => s["last_text"],
             "stopped_by" => ev["stopped_by"] || (kind == "turn_stopped" and not Map.has_key?(d, :send_now_at) && Map.get(d, :stop_by)) || nil,
             # C30: an unsandboxed session's turn is audited at once (no throttle)
             "unsandboxed" => Map.get(d, :sandbox) == nil}
      s = s
          |> put_some("stopped_by", te["stopped_by"])
          |> put_some("interrupted_by", kind == "turn_stopped" && Map.get(d, :send_now_at) && "send_now")
          |> put_some("retried", Map.get(d, :retried))
          |> put_some("quiet", Map.get(d, :quiet))
          |> put_some("name", Map.get(d, :name))
          |> put_some("role", d.role && to_string(d.role))
          |> put_some("settle", settle_signals(d, started_wall))
      d = Map.drop(d, [:stop_by, :send_now_at, :retried, :quiet])
      s = case root_wake(d, &Polianka.Root.Server.turn_ended(&1, d.id, te)) do
        plan when is_map(plan) -> Map.put(s, "auto_resume", plan)
        _ -> s
      end
      d = d |> Map.put(:last_settled_at, System.system_time(:millisecond)) |> Map.put(:turn_actor, nil)
      {Map.put(d, :turn, t), Map.put(ev, "turn", s)}
    else
      {Map.put(d, :turn, t), ev}
    end
  end
  defp turn_track(d, ev), do: {d, ev}

  # D65 (TS children.ts waitingWhy): this run's settle signals; a report.json written this run makes
  # the settle final, armed watches owned by the session make it an interim `waiting`
  @doc false
  def settle_signals(d, started_wall) do
    name = Map.get(d, :name) || d.id
    final? =
      with cwd when is_binary(cwd) <- d.cwd,
           folder when is_binary(folder) <- topic_folder(cwd) || cwd,
           {:ok, %File.Stat{mtime: mt}} <- File.stat(Path.join([folder, "dev", "sessions", to_string(name), "report.json"]), time: :posix) do
        mt * 1000 >= (started_wall || 0) - 1000
      else
        _ -> false
      end
    watches =
      try do
        case Polianka.Edge.Runtime.Hosts.watches(d.topic || d.id) do
          nil -> 0
          hub -> hub |> Polianka.Watches.list() |> Enum.count(&(&1["owner"] == d.id and &1["state"] in [nil, "armed"]))
        end
      catch
        _, _ -> 0
      end
    %{"final_report" => final?, "watches" => watches}
  end

  # R15 dropped (Lili, 2026-11-23): jcode sessions manage their own context (billion-context compress
  # nudges and auto-fold); the hub never asks a jcode session to compact. Kept as a no-op so state
  # and callers from before a hot load stay valid.
  @doc false
  def maybe_compact(d, _t), do: d

  # J22/B89: pi's getContextUsage shape (get_session_stats contextUsage), nil before any usage
  defp context_usage(%Turn{} = t) do
    case Turn.context(t) do
      nil -> nil
      c -> %{"tokens" => c["tokens"], "contextWindow" => c["context_window"], "percent" => c["percent"]}
    end
  end
  defp context_usage(_), do: nil

  defp put_some(m, _k, v) when v in [nil, false], do: m
  defp put_some(m, k, v), do: Map.put(m, k, v)

  # best effort: never let the root (or its absence) break the session loop
  defp root_wake(d, f) do
    with topic when is_binary(topic) <- Map.get(d, :topic), pid when is_pid(pid) <- Polianka.Locality.root_server(topic) do
      try do f.(pid) catch _, _ -> nil end
    else
      _ -> nil
    end
  end

  # edge.db (via EdgeLink.Client) is the outbox: never wait, never keep a copy
  defp publish(d, %{"ev" => kind} = ev) when kind in @durable or kind == "text_delta", do: do_publish(d, ev, kind)

  # the assembled tool input (jcode tool_exec) re-emits the running tc:<call_id> row with its intent;
  # a frame without "input" (old daemon) is not published
  defp publish(d, %{"ev" => "tool_exec", "call_id" => c, "input" => i} = ev) when is_binary(c) and i != nil,
    do: do_publish(d, Map.put_new(ev, "id", "#{d.jsid}:tool_exec:#{c}"), "tool_exec")

  defp publish(d, _), do: d

  defp do_publish(d, ev, kind) do
    pid = d.link && GenServer.whereis(d.link)
    if pid do
      {:ok, _} = Polianka.EdgeLink.Client.publish(pid, d.id, d.topic, link_event(ev))
      %{d | published: d.published + 1}
    else
      Logger.debug("session #{d.id}: no edge link client, #{kind} not persisted")
      %{d | dropped: d.dropped + 1}
    end
  end

  @doc false
  # EventStore shape: "type" + "payload" (text deltas carry payload.text, which the client coalesces)
  def link_event(ev) do
    # the edge's own clock: the transcript orders a late entry (a TUI prompt read from history) by it
    p = ev |> Map.delete("ev") |> Map.put_new_lazy("ts", fn -> DateTime.utc_now() |> DateTime.to_iso8601() end)
    base = %{"type" => ev["ev"], "payload" => p}
    if is_binary(ev["id"]), do: Map.put(base, "id", ev["id"]), else: base
  end

  @doc """
  Run a Guard call fail-closed: an exception, exit or throw, or a result
  other than `:allow` / `{:block, reason}` (or `{:check_tracked, path}` when
  `tracked_ok?`), becomes `{:block, "guard error"}`.
  """
  def safe_decide(f, tracked_ok? \\ false) do
    case f.() do
      :allow -> :allow
      {:block, why} when is_binary(why) -> {:block, why}
      {:check_tracked, path} when tracked_ok? and is_binary(path) -> {:check_tracked, path}
      other ->
        Logger.error("guard: unexpected result #{inspect(other, limit: 20)}")
        {:block, "guard error"}
    end
  catch
    kind, why ->
      Logger.error("guard: #{Exception.format(kind, why, __STACKTRACE__)}")
      {:block, "guard error"}
  end

  defp unknown_tool(d, cid, name) do
    Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: "", error: "unknown custom tool #{name}"})
    {:keep_state, d}
  end

  # X7: the gated call (tool, call id, command or path) a guard.decision names
  defp gate_info(inp) when is_map(inp) do
    i = if is_map(inp["input"]), do: inp["input"], else: %{}
    cmd = Enum.find_value(~w(command code path file_path), "", fn k -> if is_binary(i[k]), do: i[k] end)
    %{"tool" => inp["tool"], "tool_call_id" => inp["tool_call_id"] || inp["call_id"], "cmd" => cmd}
  end

  defp gate_info(_), do: %{}

  # C29 (TS children.ts tool_execution_start -> studiort.begin): a studio session's first
  # bash/write/edit of a turn checkpoints the working tree before the tool runs
  @doc false
  def studio_checkpoint(id, runtime \\ Polianka.Edge.Runtime) do
    case Polianka.Edge.Runtime.studio_checkpoint(runtime, id) do
      {:snap, cwd} ->
        open = try do
          Polianka.Studio.Turns.begin(cwd)
        rescue
          e -> Logger.warning("session #{id}: studio checkpoint: #{Exception.message(e)}"); nil
        end
        Polianka.Edge.Runtime.studio_opened(runtime, id, open)
        open
      _ -> nil
    end
  end

  @doc false
  # X7 (TS guardrt emitDecision / root holdOrReadOnly): a blocked gate call as a guard_decision link event
  def guard_decision_event(sid, gi, why) do
    cmd = gi["cmd"] || ""
    check = gi["check"] || "policy"
    %{"ev" => "guard_decision", "sid" => sid, "id" => "#{sid}:guard:#{System.unique_integer([:positive])}",
      "tool" => gi["tool"], "tool_call_id" => gi["tool_call_id"], "check" => check, "decision" => "blocked",
      "cmd_excerpt" => String.slice(cmd, 0, 200), "reason" => why}
  end

  defp gate_reply(d, cid, t0, decision, kind, gi) do
    decision = case decision do
      :allow -> :allow
      {:block, w} when is_binary(w) -> {:block, w}
      _ -> {:block, "guard error"}
    end
    out = case decision do
      :allow -> %{allow: true}
      {:block, why} -> %{allow: false, reason: why}
    end
    Conn.cast(d.conn, %{req: "tool_result", session_id: d.jsid, call_id: cid, output: JSON.encode!(out)})
    us = System.monotonic_time(:microsecond) - t0
    Metrics.gate(d.id, kind, us)
    {dec, why} = case decision do :allow -> {"allow", nil}; {:block, r} -> {"block", r} end
    Metrics.event(d.id, :gate_decision, %{decision: dec, reason: why, kind: kind, us: us})
    if dec == "block", do: fanout(d, guard_decision_event(d.id, gi, why)), else: d
  end

  # git ls-files under coreutils timeout (<3 s): the OS kills a hung git.
  defp git_tracked(git, path) do
    secs = max(div(@git_timeout_ms, 1000), 1)
    case System.cmd("timeout", ["-s", "KILL", "#{secs}", git, "-C", Path.dirname(path), "ls-files", "--error-unmatch", "--", Path.basename(path)], stderr_to_stdout: true) do
      {_, 0} -> true
      {_, c} when c in [124, 137] -> :timeout
      _ -> false
    end
  end

  # ------------------------------------------------------------ persistence

  # One file per session: workers of an adopted topic share the manager's home
  # (and daemon), so a per-home file would hand them the manager's jcode session.
  defp state_file(d), do: Path.join(d.home, "polianka-session.#{d.id}.json")
  # the per-home file (older nodes; the retired TS hand-over wrote it for the session it
  # adopted): read only when it names this session, or names none and this
  # session was adopted into that home
  defp legacy_file(d), do: Path.join(d.home, "polianka-session.json")

  defp read_state(d) do
    case read_json(state_file(d)) do
      %{} = m -> m
      nil ->
        case read_json(legacy_file(d)) do
          %{"id" => id} = m when id == d.id -> m
          %{} = m when not is_map_key(m, "id") and d.adopted -> m
          _ -> nil
        end
    end
  end

  defp read_json(f), do: with({:ok, b} <- Fs.read(f), {:ok, %{} = m} <- JSON.decode(b), do: m, else: (_ -> nil))

  # Restore jsid, follow-ups and turns (an old file's "outbox" is ignored:
  # edge.db is the outbox now).
  defp recover(d) do
    case read_state(d) do
      %{} = s ->
        %{d | jsid: s["jsid"], follow_ups: :queue.from_list(for(m <- s["follow_ups"] || [], is_binary(m) or (is_map(m) and is_binary(m["text"])), do: m)),
              turns: s["turns"] || 0, bg: MapSet.new(for(t <- s["bg"] || [], is_binary(t), do: t))}
        |> Map.put(:bg_names, (case s["bg_names"] do %{} = m -> m; _ -> %{} end))
        |> Map.put(:dirty_resumed, s["dirty_resumed"])
        |> Map.put(:inflight, for(m <- s["inflight"] || [], is_binary(m) or (is_map(m) and is_binary(m["text"])), replayable?(m), do: m))
        |> Map.put(:errored_attempts, (case s["errored_attempts"] do n when is_integer(n) -> n; _ -> 0 end))
        |> Map.put(:interrupted, (case s["interrupted"] do %{} = i -> i; _ -> nil end))
        |> Map.put(:seen_cmds, for(c <- List.wrap(s["seen_cmds"]), is_binary(c), do: c))
        |> Acks.restore(s["harness"]) |> seed_cost(s["cost"])
      nil -> d
    end
  end

  # Only on state transitions (connect, send, follow-up, turn end), never
  # per streamed event. Unique temp + fsync + rename: two writers never share
  # a temp file and a crash never leaves a torn file. R9: the directory is
  # fsynced too (bounded at 2s) so the rename survives a power loss; in flight
  # inputs depend on it.
  defp write_state(d, state \\ nil) do
    Acks.cursor(d)
    data = JSON.encode!(%{
      id: d.id, jsid: d.jsid, working: state in [:working, :waiting_ask], follow_ups: :queue.to_list(d.follow_ups), turns: d.turns,
      bg: MapSet.to_list(d.bg), bg_names: Map.get(d, :bg_names, %{}), dirty_resumed: Map.get(d, :dirty_resumed),
      cost: cost_state(Map.get(d, :turn)),
      inflight: Map.get(d, :inflight, []), errored_attempts: Map.get(d, :errored_attempts, 0),
      interrupted: Map.get(d, :interrupted), clean: Map.get(d, :clean_exit, false),
      seen_cmds: Enum.take(Map.get(d, :seen_cmds, []), -1_000), adopt_checked: Map.get(d, :adopt_checked), harness: Acks.persist(d),
      relaunch: Map.get(d, :relaunch)
    })
    f = state_file(d)
    tmp = "#{f}.#{System.unique_integer([:positive])}.tmp"
    with :ok <- Polianka.EventStore.Fsync.write_sync(tmp, data), :ok <- Fs.rename(tmp, f) do
      sync_dir(Path.dirname(f))
      :ok
    else
      e -> File.rm(tmp); Logger.error("session #{d.id}: state write failed: #{inspect(e)}"); e
    end
  end

  defp sync_dir(dir) do
    t = Task.async(fn -> Polianka.EventStore.Fsync.sync_dir(dir) end)
    case Task.yield(t, 2_000) || Task.shutdown(t, :brutal_kill) do
      nil -> Logger.warning("state dir fsync timed out: #{dir}")
      _ -> :ok
    end
  catch
    _, _ -> :ok
  end

  # running cost and served model, persisted so a restart does not reset them to $0 / unknown
  @doc false
  def cost_state(nil), do: nil
  def cost_state(%Turn{cost: c} = t) do
    %{"total" => c.total, "by_model" => c.by_model, "unpriced" => c.unpriced, "tokens" => c.tokens,
      "model" => t.model, "provider" => t.provider}
  end

  @doc false
  def seed_cost(d, %{} = s) do
    num = fn v -> if is_number(v), do: v, else: 0 end
    nums = fn m -> if is_map(m), do: for({k, v} <- m, is_number(v), into: %{}, do: {k, v}), else: %{} end
    c = %Polianka.EdgeLink.Native.Cost{total: num.(s["total"]) / 1, by_model: nums.(s["by_model"]), unpriced: nums.(s["unpriced"]), tokens: num.(s["tokens"])}
    t = Turn.new(model: s["model"], provider: s["provider"])
    Map.put(d, :turn, %{t | cost: c, cost_at_start: c.total, tokens_at_start: c.tokens})
  end
  def seed_cost(d, _), do: d

  @doc false
  def backoff(n, base \\ Polianka.Config.get(:session_backoff_base_ms))
  def backoff(0, _base), do: 0
  def backoff(n, base), do: min(base * Integer.pow(2, n - 1), 5_000)
  defp now, do: System.monotonic_time(:millisecond)

  defp foreign_stale_ms, do: Polianka.Config.get(:session_foreign_stale_ms)
  defp foreign_check(d) do
    left = foreign_stale_ms() - (now() - (Map.get(d, :foreign_last) || now()))
    {{:timeout, :foreign_stale}, max(left, 0) + 50, :check}
  end
  defp foreign_stale?(d), do: now() - (Map.get(d, :foreign_last) || now()) >= foreign_stale_ms()

  @doc false
  # why a message sent now would wait instead of starting a turn (nil: it starts one)
  def busy_why(st, d) do
    cond do
      Map.get(d, :busy_wait) -> "jcode reports the agent busy, e.g. a background swarm wait; retrying every #{div(@busy_retry_ms, 1000)} s"
      st == :idle and Map.get(d, :foreign_turn) == true -> "a turn jcode started itself is running (TUI prompt, swarm or background wake)"
      st == :idle -> nil
      st == :working -> "a turn is running; it gets the message when the turn ends"
      st == :waiting_ask -> "waiting for an answer to its question"
      st == :connecting -> "starting"
      st == :errored -> "errored: " <> short_reason(d.why)
      true -> to_string(st)
    end
  end

  # the session row says a message is waiting, and why
  defp mark_queued(d, st) do
    case busy_why(st, d) do
      nil -> d
      why ->
        cur = case Map.get(d, :last_status) do {s, _} when is_binary(s) -> s; _ -> if(st == :idle, do: "idle", else: "working") end
        sd = {cur, "queued: busy (#{why})"}
        if sd == Map.get(d, :last_status), do: d, else: put_status(d, sd)
    end
  end

  # H7: a failed or slow connect is a state transition into the backoff (errored, a message cuts it),
  # not a process stop: a stop dropped the in-memory queue and burned the supervisor's restart budget
  defp connect_errored(d, why) do
    Logger.warning("session #{d.id}: connect failed (#{inspect(why)}), backing off")
    {:next_state, :errored, %{d | why: why}}
  end

  defp transient_connect?(%{why: :connect_timeout}), do: true
  defp transient_connect?(%{why: {tag, _}}) when tag in [:connect_failed, :connect_crashed], do: true
  defp transient_connect?(_), do: false

  defp system_msg?(%{"actor" => "system"}), do: true
  defp system_msg?(_), do: false

  defp explicit_reset(d) do
    Budget.reset(d.id)
    %{d | daemon_fails: 0, why: nil} |> Map.put(:next_attempt_at, nil) |> Map.put(:errored_attempts, 0)
  end

  defp add_waiter(d, from), do: Map.update(d, :resume_waiters, [from], &[from | &1])

  defp reply_waiters(d, r) do
    for w <- Map.get(d, :resume_waiters, []), do: :gen_statem.reply(w, r)
    Map.delete(d, :resume_waiters)
  end

  @doc false
  # one line for a person: the refusal text of an ensure/daemon failure, not the nested tuple
  def short_reason(why) do
    t =
      case why do
        {:daemon_start, w} -> short_reason(w)
        {:error, w} -> short_reason(w)
        {:ensure_failed, m} when is_binary(m) -> m
        {tag, m} when is_atom(tag) and is_binary(m) -> "#{tag}: #{m}"
        m when is_binary(m) -> m
        a when is_atom(a) and a != nil -> Atom.to_string(a)
        other -> inspect(other, limit: 8)
      end
    if String.length(t) > 200, do: String.slice(t, 0, 199) <> "…", else: t
  end

  defp launch_retry_ms, do: Polianka.Config.get(:session_launch_retry_ms)

  @doc "Retry plan for an errored session: `{:retry, delay_ms}` or `{:stop, cause}` for a non-transient cause."
  def retry_plan(d) do
    case permanent_cause(d) do
      nil ->
        n = Map.get(d, :errored_attempts, 0)
        # a transient connect failure retries quickly the first time (the old stop+restart did), then backs off
        if n == 0 and transient_connect?(d),
          do: {:retry, Polianka.Config.get(:session_connect_retry_ms)},
          else: {:retry, errored_delay(n)}
      why -> {:stop, why}
    end
  end

  @doc false
  # exponential backoff from :session_errored_retry_ms (30 s) to :session_errored_retry_max_ms (30 min), +-20 % jitter
  def errored_delay(n, base \\ Polianka.Config.get(:session_errored_retry_ms),
                    cap \\ Polianka.Config.get(:session_errored_retry_max_ms)) do
    raw = min(base * Integer.pow(2, min(n, 20)), cap)
    min(max(round(raw * (0.8 + :rand.uniform() * 0.4)), 1), cap)
  end

  defp permanent_cause(%{why: {:attach_failed, _}}), do: "attach_failed"
  defp permanent_cause(%{why: {:no_tool_gate, _}}), do: "no_tool_gate"
  defp permanent_cause(d) do
    bin = Daemon.configured_bin(d.jcode_bin)
    cond do
      sandbox_refused?(d.role, d.sandbox) -> "sandbox_required"
      not is_binary(bin) or not executable?(bin) -> "missing_binary"
      is_binary(d.cwd) and not File.dir?(d.cwd) -> "bad_config"
      true -> nil
    end
  end

  @doc """
  J39 (TS jcode-host: "children require a working sandbox"): with `config :polianka,
  :require_child_sandbox` on, a session that is not the manager/root never starts without a
  sandbox (it parks errored with `sandbox_required`).
  """
  def sandbox_refused?(role, sandbox) do
    Polianka.Config.get(:require_child_sandbox) == true and sandbox in [nil, false, :none, "none"] and
      to_string(role) not in ["manager", "root"]
  end

  defp executable?(bin) do
    case File.stat(bin) do
      {:ok, %File.Stat{type: :regular, mode: m}} -> Bitwise.band(m, 0o111) != 0
      _ -> false
    end
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp usage_info(nil), do: %{model: nil, provider: nil, cost: nil}
  defp usage_info(t), do: %{model: t.model, provider: t.provider, cost: Polianka.EdgeLink.Native.Cost.stats(t.cost)}


  # Idempotency key for a custom tool call. jcode's call ids ("sdk-N") restart with each daemon,
  # so the session's jcode id and the daemon identity are part of the key (a call re-sent to the
  # same daemon after a reattach keeps its key; a fresh daemon's "sdk-2" doesn't hit an old reply).
  @doc false
  def call_key(d, cid) do
    epoch = Acks.epoch(d) || Map.get(d, :daemon_epoch) || Daemon.epoch(Map.get(d, :run)) || "nd"
    "#{Map.get(d, :jsid) || Map.get(d, :id)}/#{epoch}/#{cid}"
  end

  # The model as the picker and TS rows name it ("anthropic/claude-sonnet-5-5"): jcode's model_info
  # carries the provider's display name ("Claude"), so map it to the provider key.
  @provider_keys %{"claude" => "anthropic", "anthropic" => "anthropic", "claude-oauth" => "anthropic",
                   "openai" => "openai", "chatgpt" => "openai", "deepseek" => "deepseek", "gemini" => "google",
                   "google" => "google", "openrouter" => "openrouter"}
  @doc false
  def model_spec(provider, m) when is_binary(provider) and provider != "" and is_binary(m) do
    if String.contains?(m, "/") do
      m
    else
      p = String.downcase(provider)
      "#{Map.get(@provider_keys, p, p)}/#{m}"
    end
  end
  def model_spec(_, m), do: m

  @doc false
  def tools_file(home, id), do: Path.join(home, "polianka-tools.#{id}.json")

  @doc "The tool config last accepted by the daemon (jcode rebinds a token owner only with identical config)."
  def read_tools(home, id) when is_binary(home) and is_binary(id) do
    with {:ok, b} <- File.read(tools_file(home, id)), {:ok, %{} = m} <- JSON.decode(b), do: m, else: (_ -> nil)
  end
  def read_tools(_, _), do: nil

  @doc false
  def write_tools(home, id, tools) when is_binary(home) and is_binary(id) and is_map(tools) do
    f = tools_file(home, id)
    tmp = f <> ".tmp"
    with :ok <- Fs.write(tmp, JSON.encode!(tools)), :ok <- File.chmod(tmp, 0o600), do: Fs.rename(tmp, f)
  rescue
    _ -> :error
  end
  def write_tools(_, _, _), do: :ok

  defp working_error(ev, d) do
    case :queue.out(d.accept_q) do
      {{:value, from}, q} ->
        :gen_statem.reply(from, {:error, ev["message"]})
        d = %{d | accept_q: q}
        write_state(d, :idle)
        {:next_state, :idle, d}
      {:empty, _} -> {:keep_state, fanout(d, ev)}
    end
  end

  @compact_window_ms 180_000
  @doc false
  # a compaction we asked for is still running (its frames are not a turn); 3 min at most
  def compacting?(d) do
    case Map.get(d, :compacting) do
      at when is_integer(at) -> System.monotonic_time(:millisecond) - at < @compact_window_ms
      _ -> false
    end
  end

  @doc false
  # one frame inside a compaction window: errors and turn ends close it without a turn summary
  def compaction_frame(d, kind, ev) do
    cond do
      kind == "error" or kind == "turn_failed" ->
        why = Turn.reason_text(ev, "compaction #{kind}")
        Logger.warning("session #{d.id}: compaction failed: #{why}")
        {Map.drop(d, [:compacting, :compact_turn]) |> Map.put(:compact_failed, why), Map.put(ev, "compaction", true)}
      kind in ~w(turn_done turn_stopped compacted compact_result) ->
        {Map.drop(d, [:compacting, :compact_turn]), Map.put(ev, "compaction", true)}
      true ->
        {d, ev}
    end
  end

  # One line, folded into a queued resume note when there is one, else queued on its own.
  @doc false
  def lost_notice(d, note) do
    case Daemon.lost_text(note) do
      nil -> d
      line ->
        Logger.info("session #{d.id}: #{line}")
        case :queue.out(d.follow_ups) do
          {{:value, %{"resume" => true} = f}, rest} ->
            %{d | follow_ups: :queue.in_r(Map.update!(f, "text", &(line <> "\n" <> &1)), rest)}
          _ ->
            %{d | follow_ups: :queue.in(%{"text" => line, "actor" => "system"}, d.follow_ups)}
        end
    end
  end
end
