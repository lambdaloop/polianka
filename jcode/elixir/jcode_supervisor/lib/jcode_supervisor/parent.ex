defmodule JcodeSupervisor.Parent do
  @moduledoc """
  The one process that parents jcode Rust (protocol channel A). It owns the supervisor socket, the Port running
  jcode Rust and all state:

      starting(n) --hello fresh--> up(n) --reload.begin, exit 0--> reloading(n+1) --hello reload--> up(n+1)

  and `stop` from any of them. Stop: Rust exited without an accepted `reload.begin`, a reloaded binary exited
  before its `hello`, or no valid `hello` came within `hello_timeout_ms` of a start. Stopping drops the sessions,
  removes the socket directory and calls the halt function with 0 after `server.shutdown` (and no kill by us),
  else 1.

  Health: a `ping` every `heartbeat_ms`; `missed_pings` unanswered pings in a row mean SIGKILL (then the crash
  path). Socket closed while Rust lives: `grace_ms` for a reconnect (`hello` with `start: fresh` and the same
  generation), then SIGKILL.

  If the VM itself is killed (SIGKILL, or a SIGTERM that skips `terminate/2`), nothing here runs: jcode Rust sees
  the supervisor socket close (EOF) and shuts itself down, and the per-server socket directory may be left behind
  (a new start always uses a new server id, so a stale directory is harmless).

  Options (`start/1`, `start_link/1`): `:binary` and `:args` (required), `:root` (runtime root, default
  `JcodeSupervisor.Paths.runtime_root/0`), `:heartbeat_ms`, `:hello_timeout_ms`, `:grace_ms`, `:missed_pings`,
  `:halt` (a 1-arity function, default `System.halt/1`), `:notify` (a pid that gets `{:jcode_supervisor, event}`
  messages), `:env` (extra environment for Rust), `:outbox` (queue file, default `Outbox.default_path/0`).

  Tasks (`task.start`, `task.cancel`, `task.list`) live in `JcodeSupervisor.Tasks` and survive reloads. A finished
  task becomes a `deliver` event: appended to the outbox, sent when Rust is connected and sent again (all unacked
  events, oldest first) after every accepted `hello`. A `deliver` result (`accepted`, `duplicate`, `session_gone`)
  acks the event. `held` (the session is not live in Rust) keeps it queued and marks it held (`Outbox.hold/3`): it
  is not replayed after a `hello` and not resent until Rust opens its session, by `session.open` or by listing it
  in an accepted `hello`; then it goes again with `redelivery: true` (once per open; a second `held` waits for the
  next one). Closing the session (also by the close cascade) drops its held events, and so does a hold older than
  `hold_ms` (checked on every `hello` and heartbeat), with a log line; both forget the task. When Rust is gone for good every task group is stopped (TERM, KILL after 2 s) before the halt;
  their `cancelled` events stay in the outbox for the next jcode Rust.

  Swarm tree: `session.update` (Rust, after a swarm spawn) stores `spawned_by`, `model`, `effort`, `spawn_mode` and
  `label` in the session table (creating the entry when the session is unknown); a later `session.open` and a
  reload `hello` keep them. When Rust closes X, every live session spawned by X (transitively) gets a
  `session.stop {reason: parent_closed}` request, deepest first, and leaves the table; the running tasks of X and of
  those sessions are cancelled (`Tasks.cancel_sessions/2`). Neither is awaited: the close is answered at once,
  so a cancelled task may outlive its session by up to the kill grace (TERM, KILL after 2 s); its `task_done`
  still follows. An error or no answer to a stop request within 5 s is logged. The host
  gets `session.closed` (reason `parent_closed`) for each of them at once;
  the later Rust `session.close` of a stopped worker sends no second event.

  Host link (channel B, `JcodeSupervisor.HostLink`): only when `POLIANKA_HOST_SOCK` is set (or the `:host_sock`
  option; `:host_token`, `:topic_id`, `:hub_session`, `:harness_socket` override the environment too). It starts
  after the first accepted `hello` and is told about state changes and sessions. `jcode.stop` from the host takes
  the final stop path: SIGTERM to Rust, SIGKILL after `grace_ms`, every task stopped, then the reply and the halt
  with 0. A dead link is restarted; it never stops jcode.

  Schedules (`schedule.create`, `schedule.cancel`, `schedule.list`) live in `JcodeSupervisor.Schedules` (timers
  only, not on disk: Rust sends `schedule.create` for its whole queue after every `hello`) and survive reloads. A
  due schedule becomes a `deliver` (kind `schedule_fired`) on the same outbox path as `task_done`. Closing a session
  keeps its schedules.

  Records (lane F, `JcodeSupervisor.Records`, option `:records` = `Records.open/1` options, default `records.db`
  next to the outbox): in `shadow` or `new` mode a started task, a created/cancelled/fired schedule, a task end and
  an acked deliver are also written as `task`/`schedule`/`wake` records (a fire or task end together with its wake,
  in one transaction, before the outbox). `shadow` compares the live tables with the records on every heartbeat and
  logs differences that persist; `new` also recovers at start (lost tasks, unfired schedules, unacked wakes).
  """

  use GenServer
  require Logger

  alias JcodeProtocol.{Frame, Lines, Schema}
  alias JcodeSupervisor.{Config, HostLink, Listener, Outbox, Paths, Records, ReloadMarker, RustPort, Schedules, Tasks}

  @swarm_fields ~w(spawned_by model effort spawn_mode label)
  @session_stop_timeout_ms 5_000

  defstruct [
    :binary,
    :args,
    :server_id,
    :dir,
    :socket_path,
    :listen,
    :listener,
    :port,
    :os_pid,
    :conn,
    :phase,
    :reload,
    :expect_token,
    :hello_timer,
    :heartbeat_ref,
    :grace_ref,
    :pending_ping,
    :halt,
    :notify,
    :tasks,
    :schedules,
    :outbox,
    :records,
    :host,
    :host_link,
    :build_id,
    :stopping,
    :stop_grace_ref,
    :host_link_started,
    :host_restart_ms,
    host_stops: [],
    stops: %{},
    cascaded: MapSet.new(),
    reopened: MapSet.new(),
    generation: 0,
    inflight: %{},
    missed: 0,
    next_id: 1,
    shutdown: false,
    shadow_diffs: [],
    records_cursor: nil,
    records_pull_ref: nil,
    records_monitor: %{},
    records_pruned_at: nil,
    killed: nil,
    sessions: %{},
    buffers: %{},
    env: [],
    config: %{}
  ]

  @doc "Starts the parent (not linked)."
  def start(opts), do: GenServer.start(__MODULE__, opts)

  @doc "Starts the parent, linked to the caller."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "A snapshot of the state, for tests and debugging."
  def info(server), do: GenServer.call(server, :info)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = Config.load(opts)
    roots = if root = opts[:root], do: [root], else: Paths.runtime_roots()
    server_id = Paths.new_server_id()

    with {:ok, {dir, socket_path}} <- Paths.create_server_dir_in(roots, server_id),
         {:ok, listen} <- listen_or_cleanup(socket_path, dir) do
      outbox_path = Keyword.get_lazy(opts, :outbox, &Outbox.default_path/0)
      records = Records.open(Keyword.put_new(opts[:records] || [], :path, Records.default_path(outbox_path)))

      state = %__MODULE__{
        binary: Keyword.fetch!(opts, :binary),
        args: Keyword.get(opts, :args, []),
        server_id: server_id,
        dir: dir,
        socket_path: socket_path,
        listen: listen,
        listener: Listener.start_link(listen),
        halt: Keyword.get(opts, :halt, &System.halt/1),
        tasks: start_tasks(),
        schedules: start_schedules(),
        outbox: Outbox.load(outbox_path),
        records: records,
        notify: Keyword.get(opts, :notify),
        env: Keyword.get(opts, :env, []),
        host: Config.host(opts, Keyword.get(opts, :args, [])),
        config: config
      }

      Logger.info("jcode-supervisor #{server_id}: listening on #{socket_path}")
      # No pull yet: `new` needs jcode Rust's records cap, so the first pull runs on its hello.
      {:ok, recover(state), {:continue, {:launch, 1, nil}}}
    else
      {:error, reason} -> {:stop, {:setup_failed, reason}}
    end
  end

  defp start_tasks do
    {:ok, pid} = Tasks.start_link(owner: self())
    pid
  end

  defp start_schedules do
    {:ok, pid} = Schedules.start_link(owner: self())
    pid
  end

  # Redo from records what a dead VM left half done (every mode with a store, so a rollback rebuilds the old
  # path's timers too). Queued events go out after the first `hello`.
  defp recover(state) do
    %{lost: lost, schedules: schedules, wakes: wakes} = Records.recover(state.records)

    for body <- schedules do
      case Schedules.create(state.schedules, body) do
        {:ok, _} ->
          :ok

        {:error, _, message} ->
          Logger.warning("jcode-supervisor: schedule #{body["schedule_id"]} not re-armed: #{message}")
      end
    end

    if lost != [] or schedules != [] or wakes != [],
      do:
        Logger.info(
          "jcode-supervisor: records recovery: #{length(lost)} lost task(s), #{length(schedules)} schedule(s), #{length(wakes)} wake(s)"
        )

    %{state | outbox: Enum.reduce(lost ++ wakes, state.outbox, &Outbox.push(&2, &1))}
  end

  defp listen_or_cleanup(socket_path, dir) do
    case Listener.listen(socket_path) do
      {:ok, listen} ->
        {:ok, listen}

      {:error, reason} ->
        Paths.remove_server_dir(dir)
        {:error, {:listen, reason}}
    end
  end

  @impl true
  def handle_continue({:launch, generation, token}, state), do: launch(state, generation, token)

  @impl true
  def handle_call(:info, _from, state) do
    info =
      Map.take(state, [:server_id, :dir, :socket_path, :os_pid, :phase, :generation, :sessions, :shutdown, :missed])

    extra = %{connected: state.conn != nil, reload: state.reload, host_link: state.host_link, stopping: state.stopping}
    {:reply, Map.merge(info, extra), state}
  end

  @impl true
  def handle_info({:accepted, socket}, state) do
    :inet.setopts(socket, active: true)
    {:noreply, %{state | buffers: Map.put(state.buffers, socket, Lines.new())}}
  end

  def handle_info({:tcp, socket, data}, state) do
    case Map.fetch(state.buffers, socket) do
      {:ok, buf} ->
        case Lines.feed(buf, data) do
          {:ok, frames, buf} ->
            state = %{state | buffers: Map.put(state.buffers, socket, buf)}
            Enum.reduce(frames, {:noreply, state}, fn frame, {:noreply, st} -> handle_frame(st, socket, frame) end)

          {:error, reason} ->
            Logger.warning("jcode-supervisor: dropping connection: #{inspect(reason)}")
            :gen_tcp.close(socket)
            {:noreply, closed(state, socket)}
        end

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({closed, socket}, state) when closed in [:tcp_closed, :tcp_error],
    do: {:noreply, closed(state, socket)}

  def handle_info({:tcp_error, socket, _reason}, state), do: {:noreply, closed(state, socket)}

  def handle_info({port, {:data, _}}, %{port: port} = state), do: {:noreply, state}

  def handle_info({port, {:exit_status, code}}, %{port: port} = state), do: rust_exited(%{state | port: nil}, code)

  def handle_info({:hello_deadline, generation}, %{generation: generation, phase: phase} = state)
      when phase in [:starting, :reloading] do
    Logger.error("jcode-supervisor: no valid hello from generation #{generation} in time")
    stop(kill(state, :hello_deadline), 1, :hello_deadline)
  end

  def handle_info({:heartbeat, ref}, %{heartbeat_ref: ref} = state), do: heartbeat(state)

  def handle_info({:grace, ref}, %{grace_ref: ref, conn: nil, port: port} = state) when port != nil do
    Logger.error("jcode-supervisor: no reconnect within the grace period, killing jcode Rust")
    {:noreply, kill(%{state | grace_ref: nil}, :socket_closed)}
  end

  def handle_info({:EXIT, pid, reason}, %{listener: pid} = state) when reason != :normal,
    do: stop(kill(state, :listener_died), 1, {:listener_died, reason})

  def handle_info({source, {kind, event}}, state)
      when {source, kind} in [{:tasks, :done}, {:schedules, :fired}] do
    if source == :schedules and not Records.fire_wanted?(state.records, event) do
      Logger.info("jcode-supervisor: dropping fire #{event["event_id"]}, its schedule is no longer active")
      {:noreply, state}
    else
      state = record_event(state, source, event)
      state = %{state | outbox: Outbox.push(state.outbox, event)}
      {:noreply, if(state.conn, do: send_deliver(state, event), else: state)}
    end
  end

  # A kill the task reconciler asked for (a cancelled request): the task ends through `task_done`.
  def handle_info({:tasks, {:reply, :records, _result}}, state), do: {:noreply, state}

  def handle_info({:records_pull, ref}, %{records_pull_ref: ref} = state),
    do: {:noreply, records_pull(%{state | records_pull_ref: nil})}

  def handle_info({:records_pull, _ref}, state), do: {:noreply, state}

  def handle_info({:tasks, {:reply, {socket, id}, result}}, state) do
    case result do
      {:ok, status} -> send_frame(socket, Frame.ok(id, status))
      {:error, code, message} -> send_frame(socket, Frame.error(id, code, message))
    end

    {:noreply, state}
  end

  def handle_info({:host_link, {:stop, tag, reason}}, state), do: host_stop(state, tag, reason)

  def handle_info({:session_stop_timeout, id}, state) do
    case Map.pop(state.stops, id) do
      {nil, _} ->
        {:noreply, state}

      {session_id, stops} ->
        Logger.warning("jcode-supervisor: session.stop #{session_id}: no answer from jcode Rust in time")
        notify(state, {:session_stop, session_id, :timeout})
        {:noreply, %{state | stops: stops}}
    end
  end

  def handle_info({:stop_grace, ref}, %{stop_grace_ref: ref, port: port} = state) when port != nil do
    Logger.error("jcode-supervisor: jcode Rust did not exit within the grace period after jcode.stop")
    {:noreply, kill(%{state | stop_grace_ref: nil}, :jcode_stop)}
  end

  # A crashing host link is restarted after a delay that doubles on each quick crash (host_backoff_ms up to
  # host_backoff_max_ms), so a link that dies at once never spins; one that ran longer than the max starts over.
  def handle_info({:EXIT, pid, reason}, %{host_link: pid} = state) do
    delay = host_restart_delay(state)
    Logger.warning("jcode-supervisor: host link exited (#{inspect(reason)}), restarting it in #{delay} ms")
    Process.send_after(self(), :restart_host_link, delay)
    notify(state, {:host_link_restart, delay})
    {:noreply, %{state | host_link: nil, host_restart_ms: delay}}
  end

  def handle_info(:restart_host_link, state), do: {:noreply, start_host_link(state)}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.port, do: kill(state, :terminate)
    stop_tasks(state)
    stop_schedules(state)
    stop_host_link(state)
    RustPort.close(state.port)
    if state.dir, do: Paths.remove_server_dir(state.dir)
    Records.close(state.records)
    :ok
  end

  ## Launch and exit

  defp launch(state, generation, token) do
    opts = [socket: state.socket_path, generation: generation, reload_token: token, env: state.env]

    case RustPort.open(state.binary, state.args, opts) do
      {:ok, port, os_pid} ->
        Logger.info("jcode-supervisor: started jcode Rust #{state.binary} (generation #{generation}, pid #{os_pid})")
        timer = Process.send_after(self(), {:hello_deadline, generation}, state.config.hello_timeout_ms)
        phase = if token, do: :reloading, else: :starting

        state = %{
          state
          | port: port,
            os_pid: os_pid,
            generation: generation,
            phase: phase,
            expect_token: token,
            hello_timer: timer,
            killed: nil,
            shutdown: false
        }

        notify(state, {:started, generation, os_pid})
        {:noreply, state}

      {:error, reason} ->
        Logger.error("jcode-supervisor: cannot start #{state.binary}: #{inspect(reason)}")
        stop(if(token, do: %{state | phase: :reloading}, else: state), 1, {:spawn_failed, reason})
    end
  end

  defp rust_exited(state, code) do
    notify(state, {:exited, state.generation, code})

    case state do
      %{stopping: reason} when reason != nil ->
        stop(state, 0, {:jcode_stop, reason, code})

      %{phase: :up, reload: %{token: token, binary: binary}} when code == 0 and state.killed == nil ->
        Logger.info("jcode-supervisor: reloading into #{binary} (generation #{state.generation + 1})")
        state = state |> drop_conn() |> cancel_timers()
        launch(%{state | reload: nil, binary: binary}, state.generation + 1, token)

      _ ->
        exit_code = if state.shutdown and state.killed == nil, do: 0, else: 1
        stop(state, exit_code, {:rust_exited, code, state.phase})
    end
  end

  defp stop(state, exit_code, reason) do
    Logger.log(if(exit_code == 0, do: :info, else: :error), "jcode-supervisor: stopping (#{inspect(reason)})")
    # A reload that never reached its hello: tell waiting clients why (they read the reload marker).
    if state.phase == :reloading and state.stopping == nil, do: ReloadMarker.fail(state.binary, reason, state.env)
    state = state |> host_update(%{state: "stopping"}) |> cancel_timers() |> drop_conn()
    if state.port, do: RustPort.kill(state.os_pid)
    RustPort.close(state.port)
    Enum.each(Map.keys(state.buffers), &:gen_tcp.close/1)
    :gen_tcp.close(state.listen)
    Paths.remove_server_dir(state.dir)
    state = stop_tasks(state)
    state = stop_schedules(state)
    state = stop_host_link(state)
    notify(state, {:stop, exit_code, reason})
    state.halt.(exit_code)
    {:stop, :normal, %{state | port: nil, dir: nil, sessions: %{}, buffers: %{}}}
  end

  # Ends every task and keeps their task_done events (and any not handled yet) in the outbox for the next jcode Rust.
  defp stop_tasks(%{tasks: nil} = state), do: state

  defp stop_tasks(%{tasks: pid} = state) do
    {:ok, events} = Tasks.kill_all(pid)
    GenServer.stop(pid)
    events = drain_done() ++ events
    state = Enum.reduce(events, state, &record_event(&2, :tasks, &1))
    outbox = Enum.reduce(events, state.outbox, &Outbox.push(&2, &1))
    %{state | tasks: nil, outbox: outbox}
  catch
    :exit, _ -> %{state | tasks: nil}
  end

  # Pending timers go with it (Rust has the schedules on disk); a fire not handled yet still reaches the outbox.
  defp stop_schedules(%{schedules: nil} = state), do: state

  defp stop_schedules(%{schedules: pid} = state) do
    GenServer.stop(pid)
    events = Enum.filter(drain_fired(), &Records.fire_wanted?(state.records, &1))
    state = Enum.reduce(events, state, &record_event(&2, :schedules, &1))
    %{state | schedules: nil, outbox: Enum.reduce(events, state.outbox, &Outbox.push(&2, &1))}
  catch
    :exit, _ -> %{state | schedules: nil}
  end

  # The task end or fire and its wake, in one records transaction, before the outbox (REQ_FIRST).
  defp record_event(state, :tasks, event), do: %{state | records: Records.task_done(state.records, event)}
  defp record_event(state, :schedules, event), do: %{state | records: Records.schedule_fired(state.records, event)}

  defp drain_fired do
    receive do
      {:schedules, {:fired, event}} -> [event | drain_fired()]
    after
      0 -> []
    end
  end

  defp drain_done do
    receive do
      {:tasks, {:done, event}} -> [event | drain_done()]
    after
      0 -> []
    end
  end

  # jcode.stop from the host: the same end as server.shutdown, but we end Rust ourselves (SIGTERM, SIGKILL after
  # grace_ms). The reply goes out from stop/3 once Rust and every task are gone.
  defp host_stop(%{stopping: nil} = state, tag, reason) do
    notify(state, {:jcode_stop, reason})
    state = host_update(%{state | stopping: reason, host_stops: [tag]}, %{state: "stopping"})

    if state.port do
      Logger.info("jcode-supervisor: jcode.stop (#{reason}), SIGTERM jcode Rust pid #{state.os_pid}")
      RustPort.term(state.os_pid)
      ref = make_ref()
      Process.send_after(self(), {:stop_grace, ref}, state.config.grace_ms)
      {:noreply, %{state | stop_grace_ref: ref}}
    else
      stop(state, 0, {:jcode_stop, reason, nil})
    end
  end

  defp host_stop(state, tag, _reason), do: {:noreply, %{state | host_stops: [tag | state.host_stops]}}

  ## Host link

  defp start_host_link(%{host: nil} = state), do: state
  defp start_host_link(%{host_link: pid} = state) when pid != nil, do: state
  defp start_host_link(%{stopping: s} = state) when s != nil, do: state

  defp start_host_link(state) do
    {:ok, pid} =
      HostLink.start_link(
        parent: self(),
        tasks: state.tasks,
        schedules: state.schedules,
        host: state.host,
        info: host_info(state),
        backoff_ms: state.config.host_backoff_ms,
        backoff_max_ms: state.config.host_backoff_max_ms,
        hello_timeout_ms: state.config.hello_timeout_ms,
        notify: state.notify
      )

    %{state | host_link: pid, host_link_started: System.monotonic_time(:millisecond)}
  end

  defp host_restart_delay(%{config: config} = state) do
    ran = System.monotonic_time(:millisecond) - (state.host_link_started || 0)

    case state.host_restart_ms do
      prev when is_integer(prev) and ran < config.host_backoff_max_ms -> min(prev * 2, config.host_backoff_max_ms)
      _ -> config.host_backoff_ms
    end
  end

  defp host_info(state) do
    %{
      server_id: state.server_id,
      os_pid: String.to_integer(System.pid()),
      rust_pid: state.os_pid,
      build_id: state.build_id,
      sessions: Map.keys(state.sessions),
      session_info: session_info(state.sessions),
      state: host_state(state),
      generation: state.generation
    }
  end

  defp host_state(%{stopping: s}) when s != nil, do: "stopping"
  defp host_state(%{reload: r}) when r != nil, do: "reloading"
  defp host_state(%{phase: :reloading}), do: "reloading"
  defp host_state(_state), do: "up"

  defp host_update(%{host_link: nil} = state, _fields), do: state

  defp host_update(state, fields) do
    HostLink.update(state.host_link, fields)
    state
  end

  defp host_event(%{host_link: nil} = state, _type, _body), do: state

  defp host_event(state, type, body) do
    HostLink.event(state.host_link, type, body)
    state
  end

  defp stop_host_link(%{host_link: nil} = state), do: state

  defp stop_host_link(%{host_link: pid} = state) do
    HostLink.reply_stop(pid, Enum.reverse(state.host_stops))
    GenServer.stop(pid)
    %{state | host_link: nil, host_stops: []}
  catch
    :exit, _ -> %{state | host_link: nil, host_stops: []}
  end

  defp kill(%{port: nil} = state, _why), do: state

  defp kill(state, why) do
    Logger.error("jcode-supervisor: SIGKILL jcode Rust pid #{state.os_pid} (#{why})")
    RustPort.kill(state.os_pid)
    notify(state, {:killed, why})
    %{state | killed: why}
  end

  ## Connections

  defp closed(state, socket) do
    state = %{state | buffers: Map.delete(state.buffers, socket)}

    if socket == state.conn do
      Logger.warning("jcode-supervisor: jcode Rust closed the supervisor socket")
      notify(state, :disconnected)
      ref = make_ref()
      if state.port, do: Process.send_after(self(), {:grace, ref}, state.config.grace_ms)
      %{state | conn: nil, grace_ref: ref, pending_ping: nil, missed: 0}
    else
      state
    end
  end

  defp drop_conn(%{conn: nil} = state), do: state

  defp drop_conn(state) do
    :gen_tcp.close(state.conn)
    %{state | conn: nil, buffers: Map.delete(state.buffers, state.conn), pending_ping: nil, missed: 0}
  end

  defp cancel_timers(state) do
    if state.hello_timer, do: Process.cancel_timer(state.hello_timer)
    %{state | hello_timer: nil, heartbeat_ref: nil, grace_ref: nil}
  end

  defp send_frame(socket, frame) do
    :gen_tcp.send(socket, Frame.encode!(frame))
  end

  ## Frames

  defp handle_frame(state, socket, %Frame{kind: :req, type: "hello"} = f), do: hello(state, socket, f)

  defp handle_frame(%{conn: socket} = state, socket, %Frame{kind: :req} = f), do: request(state, socket, f)

  defp handle_frame(state, socket, %Frame{kind: :req, id: id}) do
    send_frame(socket, Frame.error(id, :bad_request, "send hello first"))
    {:noreply, state}
  end

  defp handle_frame(%{conn: socket, pending_ping: id} = state, socket, %Frame{kind: :res, id: id}),
    do: {:noreply, %{state | pending_ping: nil, missed: 0}}

  defp handle_frame(%{conn: socket} = state, socket, %Frame{kind: kind, id: id} = f)
       when kind in [:res, :error] and is_map_key(state.inflight, id),
       do: {:noreply, delivered(state, id, f)}

  defp handle_frame(state, _socket, %Frame{kind: kind, id: id} = f)
       when kind in [:res, :error] and is_map_key(state.stops, id),
       do: {:noreply, session_stopped(state, id, f)}

  defp handle_frame(state, _socket, _frame), do: {:noreply, state}

  defp hello_reply(state) do
    %{
      "role" => "rust",
      "server_id" => state.server_id,
      "generation" => state.generation,
      "granted" => Records.granted(state.records),
      "held_events" => length(Outbox.events(state.outbox)),
      "heartbeat_ms" => state.config.heartbeat_ms
    }
  end

  defp hello(state, socket, %Frame{id: id, body: body}) do
    case check_hello(state, socket, body) do
      :ok ->
        state = if state.conn != socket, do: drop_conn(state), else: state
        if state.hello_timer, do: Process.cancel_timer(state.hello_timer)

        # The modes are reloaded with the hello's caps before the reply: `granted` is what this supervisor runs.
        state = records_reload(state, body["caps"])
        send_frame(socket, Frame.ok(id, hello_reply(state)))
        reconnect? = state.phase == :up
        sessions = hello_sessions(state.sessions, body["sessions"])
        ref = make_ref()
        Process.send_after(self(), {:heartbeat, ref}, state.config.heartbeat_ms)

        Logger.info(
          "jcode-supervisor: hello from generation #{state.generation} (#{body["start"]}" <>
            if(reconnect?, do: ", reconnect)", else: ")")
        )

        state = %{
          state
          | conn: socket,
            phase: :up,
            build_id: body["build_id"],
            expect_token: nil,
            hello_timer: nil,
            heartbeat_ref: ref,
            grace_ref: nil,
            pending_ping: nil,
            missed: 0,
            sessions: sessions
        }

        notify(state, {:hello, state.generation, body["start"]})

        state =
          state |> host_update(host_info(state)) |> start_host_link() |> expire_held() |> records_pull()

        {:noreply, replay(%{state | inflight: %{}, reopened: MapSet.new()}, body["sessions"])}

      {:error, message} ->
        Logger.warning("jcode-supervisor: hello refused: #{message}")
        send_frame(socket, Frame.error(id, :bad_request, message))
        notify(state, {:hello_refused, message})
        {:noreply, state}
    end
  end

  defp check_hello(state, socket, body) do
    with :ok <- valid(Schema.validate(%{"$ref" => "#/$defs/HelloRustReq"}, body)),
         :ok <- same_generation(state, body["generation"]) do
      case {body["start"], state.phase} do
        {"fresh", phase} when phase in [:starting, :up] -> fresh_slot(state, socket)
        {"fresh", _} -> {:error, "a reload start needs start: reload and the reload token"}
        {"reload", :reloading} -> check_token(state.expect_token, body["reload_token"])
        {"reload", _} -> {:error, "no reload is in progress"}
      end
    end
  end

  # A fresh hello must not take over a live connection: a second process that inherited the socket
  # path would otherwise evict the Rust server, which then shuts itself down.
  defp fresh_slot(%{conn: nil}, _socket), do: :ok
  defp fresh_slot(%{conn: socket}, socket), do: :ok
  defp fresh_slot(_state, _socket), do: {:error, "another jcode server is already connected to this supervisor"}

  defp same_generation(%{generation: n}, n), do: :ok
  defp same_generation(%{generation: n}, got), do: {:error, "generation #{inspect(got)} does not match #{n}"}

  defp check_token(token, token) when is_binary(token), do: :ok
  defp check_token(_, nil), do: {:error, "reload_token is missing"}
  defp check_token(_, _), do: {:error, "reload_token does not match"}

  defp hello_sessions(table, ids) do
    Map.new(ids, fn id -> {id, Map.get(table, id, %{"session_id" => id})} end)
  end

  defp request(state, socket, %Frame{id: id, type: type, body: body}) do
    with :ok <- known(type),
         :ok <- valid(Schema.validate_body(type, :req, body)) do
      case request_ok(state, type, body, {socket, id}) do
        {:noreply, state} ->
          {:noreply, state}

        {reply, state} ->
          send_frame(socket, reply.(id))
          {:noreply, after_reply(state, type, body)}
      end
    else
      {:error, code, message} ->
        send_frame(socket, Frame.error(id, code, message))
        {:noreply, state}

      {:error, message} ->
        send_frame(socket, Frame.error(id, :bad_request, message))
        {:noreply, state}
    end
  end

  @requests ~w(session.open session.close session.update server.shutdown reload.begin reload.cancel ping task.start
               task.cancel task.list schedule.create schedule.cancel schedule.list records.hint)

  # Held events go again only once Rust has the session.open answer, so its session is open by then.
  defp after_reply(state, "session.open", body), do: redeliver(state, [body["session_id"]])
  defp after_reply(state, _type, _body), do: state

  defp known(type) when type in @requests, do: :ok
  defp known(type), do: {:error, :unknown_type, "unknown request type #{type}"}

  defp request_ok(state, "session.open", body) do
    id = body["session_id"]
    # A session.update that came first keeps its swarm fields.
    session = Map.merge(Map.get(state.sessions, id, %{}), Map.take(body, ["session_id", "cwd", "parent_session_id"]))
    state = %{state | sessions: Map.put(state.sessions, id, session), cascaded: MapSet.delete(state.cascaded, id)}
    state = host_sessions(state)
    {&Frame.ok(&1, %{}), host_event(state, "session.opened", Map.take(session, ["session_id" | @swarm_fields]))}
  end

  defp request_ok(state, "session.update", body) do
    id = body["session_id"]
    session = Map.merge(Map.get(state.sessions, id, %{"session_id" => id}), Map.take(body, @swarm_fields))
    state = host_sessions(%{state | sessions: Map.put(state.sessions, id, session)})
    {&Frame.ok(&1, %{}), host_event(state, "session.opened", Map.take(session, ["session_id" | @swarm_fields]))}
  end

  defp request_ok(state, "session.close", body) do
    id = body["session_id"]
    descendants = descendants(state.sessions, id)
    state = %{state | sessions: Map.drop(state.sessions, [id | descendants])}
    # Their task requests not yet started are cancelled in the records, running ones killed (ChildStopsFirst).
    Records.sessions_closed(state.records, [id | descendants])
    if state.tasks, do: Tasks.cancel_sessions(state.tasks, [id | descendants])
    state = drop_held(state, [id | descendants])
    state = Enum.reduce(descendants, state, &stop_session(&2, &1)) |> host_sessions()

    if MapSet.member?(state.cascaded, id) do
      # Already reported to the host when its spawner closed.
      {&Frame.ok(&1, %{}), %{state | cascaded: MapSet.delete(state.cascaded, id)}}
    else
      closed = %{"session_id" => id, "reason" => body["reason"]}
      {&Frame.ok(&1, %{}), host_event(state, "session.closed", closed)}
    end
  end

  defp request_ok(state, "server.shutdown", body) do
    Logger.info("jcode-supervisor: server.shutdown (#{body["reason"]}), stopping once jcode Rust exits")
    notify(state, {:shutdown, body["reason"]})
    {&Frame.ok(&1, %{}), %{state | shutdown: true}}
  end

  defp request_ok(%{reload: nil} = state, "reload.begin", body) do
    token = Paths.new_reload_token()
    Logger.info("jcode-supervisor: reload.begin into #{body["binary"]} (#{body["reason"]})")
    reload = %{token: token, binary: body["binary"], build_id: body["build_id"], reason: body["reason"]}
    notify(state, {:reload_begin, token})
    reply = %{"reload_token" => token, "deadline_ms" => state.config.hello_timeout_ms}
    {&Frame.ok(&1, reply), host_update(%{state | reload: reload}, %{state: "reloading"})}
  end

  defp request_ok(state, "reload.begin", _body),
    do: {&Frame.error(&1, :busy, "a reload is already in progress"), state}

  defp request_ok(%{reload: %{token: token}} = state, "reload.cancel", %{"reload_token" => token}) do
    Logger.info("jcode-supervisor: reload.cancel")
    notify(state, :reload_cancel)
    {&Frame.ok(&1, %{}), host_update(%{state | reload: nil}, %{state: "up"})}
  end

  defp request_ok(state, "reload.cancel", _body),
    do: {&Frame.error(&1, :not_found, "no reload with this token"), state}

  defp request_ok(state, "ping", _body), do: {&Frame.ok(&1, %{}), state}

  # jcode Rust wrote a row (`new` mode): pull now rather than at the next timer.
  defp request_ok(state, "records.hint", _body), do: {&Frame.ok(&1, %{}), records_pull(state)}

  defp request_ok(state, "task.start", body) do
    # jcode Rust writes its request row before it sends `task.start`; one it cancelled meanwhile does not start.
    with :ok <- Records.task_admit(state.records, body["task_id"]),
         {:ok, reply} <- Tasks.start(state.tasks, body) do
      # The socket path is authoritative here (old or shadow): a failed shadow write is only logged.
      _ = Records.task_started(state.records, body["task_id"], reply)
      {&Frame.ok(&1, reply), state}
    else
      {:error, code, message} -> {&Frame.error(&1, code, message), state}
    end
  end

  defp request_ok(state, "task.list", body) do
    {&Frame.ok(&1, %{"tasks" => Tasks.list(state.tasks, body)}), state}
  end

  defp request_ok(state, "schedule.create", body) do
    case Schedules.create(state.schedules, body) do
      {:ok, reply} ->
        {&Frame.ok(&1, reply), %{state | records: Records.schedule_created(state.records, body["schedule_id"])}}

      {:error, code, message} ->
        {&Frame.error(&1, code, message), state}
    end
  end

  defp request_ok(state, "schedule.cancel", body) do
    :ok = Schedules.cancel(state.schedules, body["schedule_id"])
    {&Frame.ok(&1, %{}), %{state | records: Records.schedule_cancelled(state.records, body["schedule_id"])}}
  end

  defp request_ok(state, "schedule.list", body) do
    {&Frame.ok(&1, %{"schedules" => Schedules.list(state.schedules, body)}), state}
  end

  defp request_ok(state, type, body, tag) when type == "task.cancel" do
    case Tasks.cancel(state.tasks, body["task_id"], body["signal"] || "term", tag) do
      :pending -> {:noreply, state}
      {:ok, status} -> {&Frame.ok(&1, status), state}
      {:error, code, message} -> {&Frame.error(&1, code, message), state}
    end
  end

  defp request_ok(state, type, body, _tag), do: request_ok(state, type, body)

  ## Swarm tree

  # The live sessions spawned (transitively) by `id`, deepest first (then by id).
  defp descendants(sessions, id) do
    sessions
    |> levels([id], MapSet.new([id]), 1, [])
    |> Enum.sort_by(fn {child, depth} -> {-depth, child} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp levels(_sessions, [], _seen, _depth, acc), do: acc

  defp levels(sessions, parents, seen, depth, acc) do
    children =
      for {child, %{"spawned_by" => by}} <- sessions,
          by in parents,
          not MapSet.member?(seen, child),
          uniq: true,
          do: child

    seen = Enum.reduce(children, seen, &MapSet.put(&2, &1))
    levels(sessions, children, seen, depth + 1, acc ++ Enum.map(children, &{&1, depth}))
  end

  defp stop_session(%{conn: nil} = state, session_id) do
    Logger.warning("jcode-supervisor: cannot send session.stop #{session_id}: jcode Rust is not connected")
    state = host_event(state, "session.closed", %{"session_id" => session_id, "reason" => "parent_closed"})
    %{state | cascaded: MapSet.put(state.cascaded, session_id)}
  end

  defp stop_session(state, session_id) do
    id = "e-#{state.next_id}"
    Logger.info("jcode-supervisor: session.stop #{session_id} (parent_closed)")
    send_frame(state.conn, Frame.req(id, "session.stop", %{"session_id" => session_id, "reason" => "parent_closed"}))
    Process.send_after(self(), {:session_stop_timeout, id}, @session_stop_timeout_ms)
    notify(state, {:session_stop_sent, session_id})
    state = host_event(state, "session.closed", %{"session_id" => session_id, "reason" => "parent_closed"})

    %{
      state
      | next_id: state.next_id + 1,
        stops: Map.put(state.stops, id, session_id),
        cascaded: MapSet.put(state.cascaded, session_id)
    }
  end

  defp session_stopped(state, id, frame) do
    {session_id, stops} = Map.pop(state.stops, id)

    case frame do
      %Frame{kind: :res, ok: true, body: %{"stopped" => stopped}} ->
        notify(state, {:session_stop, session_id, stopped})

      _ ->
        Logger.warning("jcode-supervisor: session.stop #{session_id} failed: #{inspect(frame.body || frame.error)}")
        notify(state, {:session_stop, session_id, :error})
    end

    %{state | stops: stops}
  end

  defp host_sessions(state),
    do: host_update(state, %{sessions: Map.keys(state.sessions), session_info: session_info(state.sessions)})

  defp session_info(sessions) do
    sessions
    |> Map.values()
    |> Enum.sort_by(& &1["session_id"])
    |> Enum.map(&Map.take(&1, ["session_id" | @swarm_fields]))
  end

  ## Delivery

  # After a hello: every event that is not held, and the held ones of the sessions Rust lists as open (redelivery).
  defp replay(state, open_sessions) do
    Enum.reduce(Outbox.events(state.outbox), state, fn event, st ->
      cond do
        not Outbox.held?(st.outbox, event["event_id"]) -> send_deliver(st, event)
        event["session_id"] in open_sessions -> send_deliver(st, Map.put(event, "redelivery", true))
        true -> st
      end
    end)
  end

  defp redeliver(%{conn: nil} = state, _session_ids), do: state

  # An event still in flight when its session opens may yet come back `held` (Rust answered before the open):
  # it is remembered in `reopened` and sent again once with that answer.
  defp redeliver(state, session_ids) do
    inflight = MapSet.new(Map.values(state.inflight))
    events = Enum.filter(Outbox.events(state.outbox), &(&1["session_id"] in session_ids))
    {busy, idle} = Enum.split_with(events, &MapSet.member?(inflight, &1["event_id"]))
    state = %{state | reopened: Enum.reduce(busy, state.reopened, &MapSet.put(&2, &1["event_id"]))}

    idle
    |> Enum.filter(&Outbox.held?(state.outbox, &1["event_id"]))
    |> Enum.reduce(state, &send_deliver(&2, Map.put(&1, "redelivery", true)))
  end

  defp drop_held(state, session_ids) do
    state.outbox
    |> Outbox.events()
    |> Enum.filter(&(&1["session_id"] in session_ids and Outbox.held?(state.outbox, &1["event_id"])))
    |> Enum.reduce(state, fn event, st ->
      Logger.info("jcode-supervisor: dropping held event #{event["event_id"]}: session #{event["session_id"]} closed")
      drop_event(st, event["event_id"], :session_closed)
    end)
  end

  defp expire_held(state) do
    state.outbox
    |> Outbox.expired(System.system_time(:millisecond), state.config.hold_ms)
    |> Enum.reduce(state, fn event, st ->
      Logger.warning(
        "jcode-supervisor: dropping held event #{event["event_id"]} (session #{event["session_id"]}): " <>
          "held longer than #{st.config.hold_ms} ms"
      )

      drop_event(st, event["event_id"], :expired)
    end)
  end

  defp drop_event(state, event_id, why) do
    notify(state, {:held_dropped, event_id, why})
    forget_task(state, event_id)
    settle(state, event_id, why)
  end

  # The event left the outbox: acked there, and its wake request (if the records hold one) settled.
  defp settle(state, event_id, result) do
    %{
      state
      | outbox: Outbox.ack(state.outbox, event_id),
        records: Records.wake_settled(state.records, event_id, result)
    }
  end

  defp send_deliver(state, event) do
    id = "d-#{state.next_id}"
    send_frame(state.conn, Frame.req(id, "deliver", event))
    %{state | next_id: state.next_id + 1, inflight: Map.put(state.inflight, id, event["event_id"])}
  end

  defp delivered(state, id, frame) do
    {event_id, inflight} = Map.pop(state.inflight, id)
    reopened = MapSet.member?(state.reopened, event_id)
    state = %{state | inflight: inflight, reopened: MapSet.delete(state.reopened, event_id)}

    case frame do
      %Frame{kind: :res, body: %{"result" => result}} when result in ["accepted", "duplicate", "session_gone"] ->
        notify(state, {:delivered, event_id, result})
        forget_task(state, event_id)
        settle(state, event_id, result)

      %Frame{kind: :res, body: %{"result" => "held"}} ->
        notify(state, {:delivered, event_id, "held"})
        state = %{state | outbox: Outbox.hold(state.outbox, event_id, System.system_time(:millisecond))}

        case Enum.find(Outbox.events(state.outbox), &(&1["event_id"] == event_id)) do
          event when reopened and event != nil -> send_deliver(state, Map.put(event, "redelivery", true))
          _ -> state
        end

      _ ->
        Logger.warning("jcode-supervisor: deliver #{event_id} not acked: #{inspect(frame.body || frame.error)}")
        state
    end
  end

  defp forget_task(state, event_id) do
    case Enum.find(Outbox.events(state.outbox), &(&1["event_id"] == event_id)) do
      %{"kind" => "task_done", "payload" => %{"task_id" => task_id}} when state.tasks != nil ->
        Tasks.forget(state.tasks, task_id)

      _ ->
        :ok
    end
  end

  defp valid(:ok), do: :ok
  defp valid({:error, errors}), do: {:error, "invalid body: #{inspect(errors)}"}

  ## Heartbeat

  defp heartbeat(%{conn: nil} = state), do: {:noreply, %{state | heartbeat_ref: nil}}

  defp heartbeat(state) do
    state = state |> expire_held() |> shadow_check() |> records_monitor()
    missed = if state.pending_ping, do: state.missed + 1, else: 0

    if missed >= state.config.missed_pings do
      Logger.error("jcode-supervisor: #{missed} pings unanswered")
      {:noreply, kill(%{state | heartbeat_ref: nil, missed: missed}, :missed_pings)}
    else
      id = "e-#{state.next_id}"
      send_frame(state.conn, Frame.req(id, "ping", %{}))
      ref = make_ref()
      Process.send_after(self(), {:heartbeat, ref}, state.config.heartbeat_ms)
      {:noreply, %{state | pending_ping: id, missed: missed, next_id: state.next_id + 1, heartbeat_ref: ref}}
    end
  end

  ## Records (lane F)

  # A hello is a (re)start or reload of jcode Rust: the modes are read again here and nowhere else (before the
  # hello reply, which grants the `new` kinds). A kind that flips to `new` has its live old-path state backfilled,
  # and the next pull rescans from the oldest unfinished row.
  defp records_reload(state, caps) do
    caps = caps || []
    before = state.records
    rec = Records.reload(before, caps)
    flipped = for k <- ~w(task schedule), Records.new?(rec, k) and not Records.new?(before, k), do: k

    if rec.modes != before.modes,
      do: Logger.info("jcode-supervisor: records modes #{inspect(before.modes)} -> #{inspect(rec.modes)}")

    if flipped != [] and state.tasks != nil and state.schedules != nil,
      do: Records.backfill(rec, Tasks.list(state.tasks, %{}), Schedules.list(state.schedules, %{}))

    %{state | records: rec, records_cursor: if(flipped != [], do: nil, else: state.records_cursor)}
  end

  # Pulls changed rows into the reconcilers (`new` kinds only) and re-arms the 5 s timer.
  defp records_pull(%{records: rec} = state) do
    if state.records_pull_ref, do: Process.cancel_timer(state.records_pull_ref)

    if Records.any_new?(rec) and state.tasks != nil and state.schedules != nil do
      {cursor, results} =
        Records.Pull.run(rec, state.records_cursor, %{tasks: state.tasks, schedules: state.schedules})

      case Enum.reject(results, &match?({_, _, :unchanged}, &1)) do
        [] -> :ok
        moved -> notify(state, {:records_pulled, moved})
      end

      ref = make_ref()
      Process.send_after(self(), {:records_pull, ref}, Records.Pull.every_ms())
      %{state | records_cursor: cursor, records_pull_ref: ref}
    else
      %{state | records_pull_ref: nil}
    end
  end

  # The spec's monitors must stay at zero: a violation is logged and reported.
  # Incremental (a cursor and a batch cap); retention runs at most once an hour from here too.
  defp records_monitor(state) do
    state = records_prune(state)
    {violations, m} = Records.monitor(state.records, state.records_monitor)
    for v <- violations, do: Logger.error("jcode-supervisor: records monitor #{inspect(v)}")
    if violations != [], do: notify(state, {:records_monitor, violations})
    %{state | records_monitor: m}
  end

  @prune_every_ms 3_600_000

  defp records_prune(state) do
    now = System.monotonic_time(:millisecond)

    if state.records_pruned_at == nil or now - state.records_pruned_at >= @prune_every_ms do
      {_, m} = Records.prune(state.records, state.records_monitor)
      %{state | records_monitor: m, records_pruned_at: now}
    else
      state
    end
  end

  # Shadow mode: live tables vs records; a difference seen on two heartbeats in a row is logged.
  defp shadow_check(%{records: rec, tasks: t, schedules: s} = state) when t != nil and s != nil do
    if "shadow" in [Records.mode(rec, "task"), Records.mode(rec, "schedule")] do
      diffs = Records.shadow_diff(rec, Tasks.list(t, %{}), Schedules.list(s, %{}))
      for d <- diffs, d in state.shadow_diffs, do: Logger.warning("jcode-supervisor: records shadow diff #{inspect(d)}")
      notify(state, {:shadow_diffs, diffs})
      %{state | shadow_diffs: diffs}
    else
      state
    end
  end

  defp shadow_check(state), do: state

  defp notify(%{notify: nil}, _event), do: :ok
  defp notify(%{notify: pid}, event), do: send(pid, {:jcode_supervisor, event})
end
