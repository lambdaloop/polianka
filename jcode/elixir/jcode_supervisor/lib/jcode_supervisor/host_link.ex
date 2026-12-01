defmodule JcodeSupervisor.HostLink do
  @moduledoc """
  The link to the polianka host (protocol channel B). `JcodeSupervisor.Parent` starts it, linked, after the first
  accepted Rust `hello`, and only when `POLIANKA_HOST_SOCK` is set (`JcodeSupervisor.Config.host/2`).

  It connects out to the host's unix socket and sends `hello` (`role: jcode`, with the launch token when there is
  one). After the host accepts it, the link answers `jcode.stop` (handed to the parent, which replies through
  `reply_stop/2` once every child is gone) and `work.list`, and sends `jcode.state` (on every change),
  `session.opened` and `session.closed` events. `session.opened` carries the swarm fields the parent knows
  (`spawned_by`, `model`, `effort`, `spawn_mode`, `label`); a Rust `session.update` sends it again with the new
  fields, so the host treats it as an upsert. `work.list` adds `sessions` (`SessionInfo`, from the `:session_info`
  info field, filtered like `tasks` when the request names a `session_id`) and `schedules` (from `Schedules`, filtered the same way). A refused `hello`, a failed connect or a dropped connection means
  a new attempt after `backoff_ms`, doubling up to `backoff_max_ms`; an accepted `hello` resets the delay. Events
  are dropped while not connected: the next `hello` carries the current sessions and is followed by the current
  `jcode.state`. Nothing here ever stops jcode.

  Options: `:parent` (gets `{:host_link, {:stop, tag, reason}}`), `:tasks` (the `JcodeSupervisor.Tasks` server),
  `:schedules` (the `JcodeSupervisor.Schedules` server, for `work.list`),
  `:host` (the `Config.host/2` map), `:info` (`server_id`, `os_pid`, `rust_pid`, `build_id`, `sessions`,
  `session_info`, `state`, `generation`), `:backoff_ms`, `:backoff_max_ms`, `:hello_timeout_ms`, `:notify` (a pid that gets
  `{:jcode_supervisor, {:host_link, event}}`).
  """

  use GenServer
  require Logger

  alias JcodeProtocol.{Frame, Lines, Schema}
  alias JcodeSupervisor.{Schedules, Tasks}

  @requests ~w(jcode.stop work.list)

  @doc "Starts the link, linked to the caller."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Updates what the link reports (`:rust_pid`, `:build_id`, `:sessions`, `:session_info`, `:state`, `:generation`). A change of
  `state` or `generation` is sent as a `jcode.state` event.
  """
  def update(link, fields), do: GenServer.cast(link, {:update, Map.new(fields)})

  @doc "Sends an event (`session.opened`, `session.closed`) when connected, else drops it."
  def event(link, type, body), do: GenServer.cast(link, {:event, type, body})

  @doc "Answers the given `jcode.stop` requests (tags from `{:stop, tag, reason}`) with `{}`; returns once sent."
  def reply_stop(link, tags), do: GenServer.call(link, {:reply_stop, tags})

  @doc "A snapshot, for tests."
  def info(link), do: GenServer.call(link, :info)

  @impl true
  def init(opts) do
    state = %{
      parent: Keyword.fetch!(opts, :parent),
      tasks: Keyword.get(opts, :tasks),
      schedules: Keyword.get(opts, :schedules),
      host: Keyword.fetch!(opts, :host),
      info: Map.new(Keyword.fetch!(opts, :info)),
      base: Keyword.get(opts, :backoff_ms, 1_000),
      max: Keyword.get(opts, :backoff_max_ms, 30_000),
      hello_timeout_ms: Keyword.get(opts, :hello_timeout_ms, 10_000),
      notify: Keyword.get(opts, :notify),
      backoff: Keyword.get(opts, :backoff_ms, 1_000),
      socket: nil,
      conn: nil,
      buf: Lines.new(),
      hello_id: nil,
      hello_timer: nil,
      connected: false,
      sent_state: nil,
      next_id: 1,
      attempts: 0
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call({:reply_stop, tags}, _from, state) do
    for {conn, id} <- tags, conn == state.conn and state.connected, do: send_frame(state, Frame.ok(id, %{}))
    {:reply, :ok, state}
  end

  def handle_call(:info, _from, state) do
    {:reply, Map.take(state, [:connected, :backoff, :attempts, :info]), state}
  end

  @impl true
  def handle_cast({:update, fields}, state) do
    {:noreply, state |> Map.update!(:info, &Map.merge(&1, fields)) |> send_state()}
  end

  def handle_cast({:event, type, body}, state) do
    if state.connected, do: send_frame(state, Frame.ev(type, body))
    {:noreply, state}
  end

  @impl true
  def handle_info(:retry, state), do: {:noreply, connect(state)}

  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    case Lines.feed(state.buf, data) do
      {:ok, frames, buf} ->
        Enum.reduce_while(frames, {:noreply, %{state | buf: buf}}, fn frame, {:noreply, st} ->
          case handle_frame(st, frame) do
            %{socket: ^socket} = st -> {:cont, {:noreply, st}}
            st -> {:halt, {:noreply, st}}
          end
        end)

      {:error, reason} ->
        {:noreply, retry(state, {:bad_frame, reason})}
    end
  end

  def handle_info({closed, socket}, %{socket: socket} = state) when closed in [:tcp_closed, :tcp_error],
    do: {:noreply, retry(state, :closed)}

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state),
    do: {:noreply, retry(state, {:tcp_error, reason})}

  def handle_info({:hello_timeout, conn}, %{conn: conn, connected: false, socket: s} = state) when s != nil,
    do: {:noreply, retry(state, :hello_timeout)}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    :ok
  end

  ## Connection

  defp connect(state) do
    state = %{state | attempts: state.attempts + 1}

    case :gen_tcp.connect({:local, state.host.sock}, 0, [:binary, active: true, packet: :raw], 5_000) do
      {:ok, socket} ->
        conn = make_ref()
        id = "h-#{state.next_id}"
        state = %{state | socket: socket, conn: conn, buf: Lines.new(), hello_id: id, next_id: state.next_id + 1}
        send_frame(state, Frame.req(id, "hello", hello_body(state)))
        timer = Process.send_after(self(), {:hello_timeout, conn}, state.hello_timeout_ms)
        %{state | hello_timer: timer}

      {:error, reason} ->
        retry(state, {:connect, reason})
    end
  end

  defp hello_body(%{info: info, host: host}) do
    %{
      "role" => "jcode",
      "server_id" => info.server_id,
      "os_pid" => info.os_pid,
      "rust_pid" => info[:rust_pid],
      "build_id" => info[:build_id] || "",
      "topic_id" => host.topic_id,
      "hub_session" => host.hub_session,
      "harness_socket" => host.harness_socket || "",
      "sessions" => info[:sessions] || [],
      "token" => host.token
    }
    |> Map.reject(fn {_, v} -> v == nil end)
  end

  defp retry(state, why) do
    if state.socket, do: :gen_tcp.close(state.socket)
    if state.hello_timer, do: Process.cancel_timer(state.hello_timer)
    delay = state.backoff
    Logger.warning("jcode-supervisor: host link down (#{inspect(why)}), retrying in #{delay} ms")
    notify(state, if(state.connected, do: :disconnected, else: {:retry, delay, why}))
    Process.send_after(self(), :retry, delay)

    %{
      state
      | socket: nil,
        conn: nil,
        hello_id: nil,
        hello_timer: nil,
        connected: false,
        sent_state: nil,
        backoff: min(delay * 2, state.max)
    }
  end

  defp send_frame(%{socket: nil}, _frame), do: :ok
  defp send_frame(%{socket: socket}, frame), do: :gen_tcp.send(socket, Frame.encode!(frame))

  defp send_state(%{connected: true, info: %{state: s, generation: g}} = state) when s != nil do
    if state.sent_state == {s, g} do
      state
    else
      send_frame(state, Frame.ev("jcode.state", %{"state" => s, "generation" => g}))
      %{state | sent_state: {s, g}}
    end
  end

  defp send_state(state), do: state

  ## Frames

  defp handle_frame(%{hello_id: id} = state, %Frame{kind: :res, id: id} = f) when id != nil do
    if state.hello_timer, do: Process.cancel_timer(state.hello_timer)
    state = %{state | hello_id: nil, hello_timer: nil}

    case f do
      %Frame{ok: true} ->
        Logger.info("jcode-supervisor: connected to the polianka host at #{state.host.sock}")
        notify(state, :connected)
        send_state(%{state | connected: true, backoff: state.base})

      %Frame{error: error} ->
        message = (error || %{})["message"] || "refused"
        notify(state, {:refused, message})
        retry(state, {:refused, message})
    end
  end

  defp handle_frame(%{connected: true} = state, %Frame{kind: :req, id: id, type: type, body: body}) do
    with :ok <- known(type),
         :ok <- valid(Schema.validate_body(type, :req, body || %{})) do
      request(state, id, type, body || %{})
    else
      {:error, code, message} ->
        send_frame(state, Frame.error(id, code, message))
        state
    end
  end

  defp handle_frame(state, %Frame{kind: :req, id: id}) do
    send_frame(state, Frame.error(id, :bad_request, "hello is not accepted yet"))
    state
  end

  defp handle_frame(state, _frame), do: state

  defp known(type) when type in @requests, do: :ok
  defp known(type), do: {:error, :unknown_type, "unknown request type #{type}"}

  defp valid(:ok), do: :ok
  defp valid({:error, errors}), do: {:error, :bad_request, "invalid body: #{inspect(errors)}"}

  defp request(state, id, "jcode.stop", body) do
    Logger.info("jcode-supervisor: jcode.stop from the host (#{body["reason"]})")
    send(state.parent, {:host_link, {:stop, {state.conn, id}, body["reason"]}})
    state
  end

  defp request(state, id, "work.list", body) do
    reply =
      try do
        filter = Map.take(body, ["session_id"])
        tasks = Tasks.list(state.tasks, filter)
        schedules = if state.schedules, do: Schedules.list(state.schedules, filter), else: []
        sessions = sessions(state.info, body["session_id"])
        Frame.ok(id, %{"tasks" => tasks, "schedules" => schedules, "sessions" => sessions})
      catch
        :exit, _ -> Frame.error(id, :shutting_down, "tasks are stopping")
      end

    send_frame(state, reply)
    state
  end

  defp sessions(info, nil), do: info[:session_info] || []
  defp sessions(info, id), do: Enum.filter(info[:session_info] || [], &(&1["session_id"] == id))

  defp notify(%{notify: nil}, _event), do: :ok
  defp notify(%{notify: pid}, event), do: send(pid, {:jcode_supervisor, {:host_link, event}})
end
