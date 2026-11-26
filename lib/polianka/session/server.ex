defmodule Polianka.Session.Server do
  @moduledoc """
  One agent session (§3.2, §5): a `gen_statem` with states

      connecting -> idle <-> working <-> waiting_ask
            \\________________________________/-> errored

  * `connecting`: a task under `Polianka.Tasks` ensures the private jcode
    daemon and runs `Jcode.H.handshake/1` under a deadline; the socket is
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
  alias Polianka.Persist.Raw

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Fs
  alias Polianka.Session.Budget
  alias Polianka.Session.Server.Data
  alias Polianka.Session.Server.{Calls, Connect, Infos, Lifecycle, Msg, Persist, Retry, Timers}

  @vsn 7
  @connect_ms 120_000
  # per-role heap cap in words (8 bytes): a runaway session is killed (and
  # counted by its budget) instead of taking the node down
  @max_heap_words %{manager: 100_000_000, root: 100_000_000, worker: 25_000_000, default: 50_000_000}

  # ------------------------------------------------------------ API

  def child_spec(opts),
    do: %{id: :server, start: {__MODULE__, :start_link, [opts]}, restart: :transient}

  def start_link(opts),
    do:
      :gen_statem.start_link(via(opts[:id]), __MODULE__, opts,
        hibernate_after: Polianka.Config.get(:hibernate_after_ms)
      )

  def via(id), do: {:via, Registry, {Polianka.Registry, {:session, id}}}
  def conn_name(id), do: {:via, Registry, {Polianka.Registry, {:session_conn, id}}}

  defdelegate submit(id, cmd), to: Polianka.Session.Submit

  def send_message(id, text),
    do: timed(id, :send_message, fn -> :gen_statem.call(via(id), {:send_message, text}, 15_000) end)

  @doc "Like `send_message/2`; `cmd_id:` (hub command id) is recorded on the durable `user` event."
  def send_message(id, text, opts) when is_binary(text) do
    msg = %{"text" => text}
    msg = if c = opts[:cmd_id], do: Map.put(msg, "cmd_id", to_string(c)), else: msg
    msg = if a = opts[:actor], do: Map.put(msg, "actor", to_string(a)), else: msg
    msg = if v = opts[:via], do: Map.put(msg, "via", to_string(v)), else: msg
    msg = Msg.put_images(msg, opts[:images]) |> Msg.stamp_human()

    msg =
      if is_binary(opts[:reminder]) and opts[:reminder] != "", do: Map.put(msg, "reminder", opts[:reminder]), else: msg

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
  def ask_card_id(key),
    do: "aq-" <> (:crypto.hash(:sha256, key) |> Base.encode32(case: :lower, padding: false) |> binary_part(0, 16))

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
      :telemetry.execute([:polianka, :turn_call], %{ms: System.monotonic_time(:millisecond) - t0}, %{
        call: call,
        session: id
      })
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
    :exit, {why, _} -> {:error, "session stopped while starting: #{Retry.short_reason(why)}"}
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
          timeout ->
            :gen_statem.cast(via(id), {:jcall_drop, ref})
            {:error, :timeout}
        end

      other ->
        other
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
    msg = Msg.put_images(msg, opts[:images]) |> Msg.stamp_human()

    msg =
      if is_binary(opts[:reminder]) and opts[:reminder] != "", do: Map.put(msg, "reminder", opts[:reminder]), else: msg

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
      {:ok, t} when byte_size(t) == 32 ->
        t

      _ ->
        t = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false) |> binary_part(0, 32)
        Fs.mkdir_p!(home)
        tmp = f <> ".tmp"
        Raw.write!(:secret, tmp, t)
        File.chmod(tmp, 0o600)
        Raw.rename!(:secret, tmp, f)
        t
    end
  end

  @doc "Heap cap (words) for a session role: `:manager`/`:root`, `:worker`, anything else the default."
  def max_heap_words(role) do
    key = role && Enum.find(Map.keys(@max_heap_words), &(Atom.to_string(&1) == to_string(role)))
    Map.get(@max_heap_words, key, @max_heap_words.default)
  end

  # ------------------------------------------------------------ init

  @impl true
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    Process.flag(:max_heap_size, %{
      size: opts[:max_heap_words] || max_heap_words(opts[:role]),
      kill: true,
      error_logger: true
    })

    d = opts |> init_data() |> Persist.recover()
    Budget.started(d.id, self(), :server)

    case Budget.check(d.id) do
      # recent failures (e.g. a daemon that drops the socket right after
      # adopt): back off before reconnecting, so the budget is spent over
      # seconds, not in a tight loop
      :ok ->
        {:ok, :connecting, %{d | backoff_ms: Retry.backoff(length(Budget.failures(d.id)))}}

      :exhausted ->
        Logger.error("session #{d.id}: #{Budget.max()} failures in #{Budget.window_s()} s, errored")
        {:ok, :errored, %{d | why: :restart_budget}}
    end
  end

  defp init_data(opts) do
    %Data{
      id: opts[:id],
      home: opts[:home],
      run: opts[:run],
      cwd: opts[:cwd],
      jcode_bin: opts[:jcode_bin],
      policy: opts[:policy] || %{},
      git: opts[:git] || "git",
      client: opts[:client],
      conn: opts[:conn] || conn_name(opts[:id]),
      connect_ms: opts[:connect_ms] || @connect_ms,
      topic: opts[:topic] || opts[:id],
      link: Keyword.get(opts, :link, Polianka.EdgeLink.Client),
      role: opts[:role],
      tool_ctx: opts[:tool_ctx],
      adopted: opts[:adopted] == true,
      sandbox: Connect.sandbox_input(opts),
      bin_check_ms: opts[:bin_check_ms] || Polianka.Config.get(:jcode_bin_check_ms)
    }
  end

  # ------------------------------------------------------------ helpers kept callable from here

  defdelegate adopt_check(a, b), to: Polianka.Session.Server.History
  defdelegate ask_card(a, b, c), to: Polianka.Session.Server.Fanout
  defdelegate backoff(a), to: Polianka.Session.Server.Retry
  defdelegate backoff(a, b), to: Polianka.Session.Server.Retry
  defdelegate call_key(a, b), to: Polianka.Session.Server.ToolSetup
  defdelegate commit_call?(a), to: Polianka.Session.Server.ToolTrack
  defdelegate compacting?(a), to: Polianka.Session.Server.Turns
  defdelegate compaction_frame(a, b, c), to: Polianka.Session.Server.Turns
  defdelegate errored_delay(a), to: Polianka.Session.Server.Retry
  defdelegate errored_delay(a, b), to: Polianka.Session.Server.Retry
  defdelegate errored_delay(a, b, c), to: Polianka.Session.Server.Retry
  defdelegate foreign_users(a, b), to: Polianka.Session.Server.History
  defdelegate guard_decision_event(a, b, c), to: Polianka.Session.Server.Gate
  defdelegate harness_row?(a), to: Polianka.Session.Server.History
  defdelegate live_member?(a), to: Polianka.Session.Server.Connect
  defdelegate live_swarm?(a), to: Polianka.Session.Server.Connect
  defdelegate lili_mark(a), to: Polianka.Session.Server.Msg
  defdelegate lili_mark(a, b), to: Polianka.Session.Server.Msg
  defdelegate lost_bg(a), to: Polianka.Session.Server.Resume
  defdelegate lost_notice(a, b), to: Polianka.Session.Server.Turns
  defdelegate lost_turn?(a, b), to: Polianka.Session.Server.Resume
  defdelegate maybe_compact(a, b), to: Polianka.Session.Server.Turns
  defdelegate model_spec(a, b), to: Polianka.Session.Server.ToolSetup
  defdelegate queue_resume(a, b), to: Polianka.Session.Server.Resume
  defdelegate read_tools(a, b), to: Polianka.Session.Server.ToolSetup
  defdelegate reconcile_event(a, b, c), to: Polianka.Session.Server.Resume
  defdelegate resume_note(a, b), to: Polianka.Session.Server.Resume
  defdelegate resume_note(a, b, c), to: Polianka.Session.Server.Resume
  defdelegate resume_note(a, b, c, d), to: Polianka.Session.Server.Resume
  defdelegate safe_decide(a), to: Polianka.Session.Server.Gate
  defdelegate safe_decide(a, b), to: Polianka.Session.Server.Gate
  defdelegate sandbox_input(a), to: Polianka.Session.Server.Connect
  defdelegate settle_signals(a, b), to: Polianka.Session.Server.Turns
  defdelegate short_reason(a), to: Polianka.Session.Server.Retry
  defdelegate status_for(a, b), to: Polianka.Session.Server.Fanout
  defdelegate studio_checkpoint(a), to: Polianka.Session.Server.Gate
  defdelegate studio_checkpoint(a, b), to: Polianka.Session.Server.Gate
  defdelegate tools(a), to: Polianka.Session.Server.ToolSetup
  defdelegate tools(a, b), to: Polianka.Session.Server.ToolSetup
  defdelegate tools(a, b, c), to: Polianka.Session.Server.ToolSetup
  defdelegate topic_folder(a), to: Polianka.Session.Server.Connect
  defdelegate unanswered?(a), to: Polianka.Session.Server.History
  defdelegate wake_text(a, b), to: Polianka.Session.Server.ToolSetup
  defdelegate with_display(a), to: Polianka.Session.Server.Msg
  defdelegate with_reminder(a, b), to: Polianka.Session.Server.Msg
  defdelegate write_tools(a, b, c), to: Polianka.Session.Server.ToolSetup
  defdelegate written_paths(a), to: Polianka.Session.Server.ToolTrack

  defdelegate busy_why(a, b), to: Polianka.Session.Server.Delivery
  defdelegate catalog_rows(a), to: Polianka.Session.Server.ToolSetup
  defdelegate connect(a, b, c), to: Polianka.Session.Server.Connect
  defdelegate cost_state(a), to: Polianka.Session.Server.Persist
  defdelegate dirty_files(a, b), to: Polianka.Session.Server.Resume
  defdelegate lili_header(), to: Polianka.Session.Server.Msg
  defdelegate lili_header(a), to: Polianka.Session.Server.Msg
  defdelegate link_event(a), to: Polianka.Session.Server.Fanout
  defdelegate put_images(a, b), to: Polianka.Session.Server.Msg
  defdelegate relaunch_text(a, b), to: Polianka.Session.Server.Resume
  defdelegate replayable?(a), to: Polianka.Session.Server.Msg
  defdelegate retry_plan(a), to: Polianka.Session.Server.Retry
  defdelegate sandbox_refused?(a, b), to: Polianka.Session.Server.Retry
  defdelegate seed_cost(a, b), to: Polianka.Session.Server.Persist
  defdelegate steer_urgent?(a), to: Polianka.Session.Server.Delivery
  defdelegate tool_deadline_ms(), to: Polianka.Session.Server.Gate
  defdelegate tools_file(a, b), to: Polianka.Session.Server.ToolSetup

  # ------------------------------------------------------------ events

  @impl true
  def handle_event(:enter, _old, st, d), do: Lifecycle.enter(st, d)
  def handle_event({:call, from}, msg, st, d), do: Calls.call(from, msg, st, d)
  def handle_event(:cast, msg, st, d), do: Calls.cast(msg, st, d)
  def handle_event(:info, msg, st, d), do: Infos.info(msg, st, d)
  def handle_event({:timeout, name}, msg, st, d), do: Timers.timeout(name, msg, st, d)
  def handle_event(:state_timeout, msg, st, d), do: Timers.state_timeout(msg, st, d)

  @impl true
  def terminate(reason, st, d) do
    # the connect task is async_nolink: without this a stopped server leaves it running, still
    # holding the H.ensure lock/lease the next server for this session waits on
    case d do
      %{task: %Task{pid: pid}} when is_pid(pid) ->
        try do
          Task.Supervisor.terminate_child(Polianka.Tasks, pid)
        catch
          :exit, _ -> :ok
        end

      _ ->
        :ok
    end

    if d.jsid do
      # C40: what was cut off, for the resume note after a restart
      d =
        if st in [:working, :waiting_ask] do
          {cid, t} = Enum.at(Map.to_list(d.tool_in), -1) || {nil, %{name: nil}}

          Map.put(d, :interrupted, %{
            "mid_turn" => true,
            "tool" => t.name,
            "tool_call_id" => cid,
            "since" => iso(System.os_time(:millisecond))
          })
        else
          d
        end

      Persist.write_state(Map.put(d, :clean_exit, reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)), st)
    end

    :ok
  end

  @data_size map_size(Data.__struct__())

  @impl true
  def code_change(_old, state, %Data{vsn: 7} = d, _extra) when map_size(d) == @data_size, do: {:ok, state, d}

  # v4 lacked adopted (false: not taken over from a TS host)
  # v5 lacked tool_in, v4 also adopted
  def code_change(_old, state, %{vsn: v} = m, _extra) when v in [4, 5, 6] do
    m = Map.from_struct(m)
    {:ok, state, %{struct(Data, Map.take(m, Map.keys(Data.__struct__()) -- [:__struct__, :vsn])) | vsn: 7}}
  end

  # v3 lacked bg/swaps/bin_check_ms (an old struct value keeps its old keys after a hot
  # load); its subs map {ref => pid} is already monitored, so keep it as is.
  def code_change(_old, state, %{vsn: 3} = m, _extra) do
    m = Map.from_struct(m)
    {:ok, state, %{struct(Data, Map.take(m, Map.keys(Data.__struct__()) -- [:__struct__, :vsn])) | vsn: 7}}
  end

  # v1 (spike) kept a plain map; v2 had no vsn, an outbox and a subs list.
  # Unknown keys are dropped, missing ones take the defaults.
  def code_change(_old, state, %{} = m, _extra) do
    m = if(is_struct(m), do: Map.from_struct(m), else: m)
    d = struct(Data, Map.take(m, Map.keys(Data.__struct__()) -- [:__struct__, :vsn, :subs]))
    subs = for p <- subs_list(m[:subs] || []), is_pid(p), into: %{}, do: {Process.monitor(p), p}
    {:ok, state, %{d | vsn: 7, subs: subs, topic: d.topic || d.id}}
  end

  defp subs_list(%{} = m), do: Map.values(m)

  defp subs_list(l) when is_list(l),
    do:
      Enum.flat_map(l, fn
        %{} = m -> Map.values(m)
        p -> [p]
      end)
end
