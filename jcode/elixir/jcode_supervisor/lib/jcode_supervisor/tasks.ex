defmodule JcodeSupervisor.Tasks do
  @moduledoc """
  Command tasks (`task.start`, `task.cancel`, `task.list`): one Port per task, kept across jcode Rust reloads.

  Each task runs `setsid -w /bin/sh -c <wrapper>` (plain `/bin/sh` when `setsid` is missing: Erlang already starts a
  Port child as its own session leader). The wrapper:

  - moves the Port's stdin pipe to fd 3 and prints `pid <pgid>` (its own pid, the task's process group);
  - starts a watcher that blocks reading fd 3. On EOF (the Port closed, also when the VM is SIGKILLed) it sends TERM
    to the group, then KILL 2 s later. The watcher ignores TERM itself;
  - runs the command as `bash -c "$cmd"` (`/bin/sh` without bash) with stdin `/dev/null`, stdout and stderr
    appended to `files.output` and fd 3 closed;
  - when the command ends on its own, kills the watcher, appends `\\n--- Command finished with exit code: N ---\\n`
    to the output file and prints `exit N`. After a TERM (timeout, cancel, kill-all) it writes no trailer.

  Timeout: TERM to the group, KILL 2 s later; the task ends `timed_out` with exit code 124 and this module appends
  today's timeout line (`\\n--- Command timed out after Nms (S.Ss) ---\\n`). Cancel: TERM (or KILL) to the group,
  KILL 2 s later, state `cancelled`; the reply waits for the exit.

  When a task ends, the owner gets `{:tasks, {:done, deliver_body}}` (a `DeliverReq` body, kind `task_done`).
  Deferred cancel replies arrive as `{:tasks, {:reply, tag, {:ok, status} | {:error, code, message}}}`.
  `cancel_sessions/2` (a session and its swarm workers closed) cancels their running tasks the same way.
  `kill_all/1` (jcode Rust gone for good) ends every running task within about 2.5 s and returns their events.
  """

  use GenServer
  require Logger

  alias JcodeSupervisor.RustPort

  @kill_after_ms 2_000
  @tail_lines 20
  @tail_bytes 4_000
  @keep_delivered 50
  @trailer_prefix "--- Command finished with exit code: "

  @wrapper ~S"""
  exec 3<&0 0</dev/null
  cmd=$JCODE_TASK_COMMAND
  out=$JCODE_TASK_OUTPUT
  unset JCODE_TASK_COMMAND JCODE_TASK_OUTPUT
  pg=$$
  (
    trap '' TERM
    while read -r _ <&3; do :; done
    kill -TERM -$pg
    sleep 2
    kill -KILL -$pg
  ) >/dev/null 2>&1 &
  watcher=$!
  stopping=
  trap 'stopping=1' TERM
  echo "pid $pg"
  if command -v bash >/dev/null 2>&1; then run=bash; else run=/bin/sh; fi
  "$run" -c "$cmd" >>"$out" 2>&1 3<&- &
  child=$!
  while :; do
    wait "$child"
    status=$?
    kill -0 "$child" 2>/dev/null || break
  done
  # After a TERM (cancel, timeout, or the watcher seeing EOF) the watcher stays: its KILL 2 s later takes
  # children that ignore TERM even when jcode Elixir is gone.
  [ -n "$stopping" ] || kill -KILL "$watcher" 2>/dev/null
  if [ -z "$stopping" ]; then
    printf '\n--- Command finished with exit code: %s ---\n' "$status" >>"$out"
  fi
  echo "exit $status"
  exit "$status"
  """

  defmodule Task do
    @moduledoc false
    defstruct [
      :task_id,
      :session_id,
      :body,
      :reply,
      :port,
      :os_pid,
      :output,
      :started_at,
      :started_mono,
      :finished_at,
      :state,
      :exit_code,
      :exit_line,
      :timer,
      :kill_timer,
      :ending,
      notify: false,
      wake: false,
      waiters: []
    ]
  end

  ## API

  @doc "Starts the task table. Option `:owner` (default the caller) gets `{:tasks, _}` messages."
  def start_link(opts \\ []) do
    owner = Keyword.get(opts, :owner, self())
    GenServer.start_link(__MODULE__, {owner, Keyword.get(opts, :keep_delivered, @keep_delivered)})
  end

  @doc "Starts a task from a `TaskStartReq` body: `{:ok, task_start_res}` or `{:error, code, message}`."
  def start(server, body), do: GenServer.call(server, {:start, body}, 10_000)

  @doc """
  Cancels a task (`signal` `"term"` or `"kill"`). Returns `{:ok, status}` when it has already ended,
  `{:error, :not_found, message}`, or `:pending`: the owner then gets `{:tasks, {:reply, tag, {:ok, status}}}`.
  """
  def cancel(server, task_id, signal, tag), do: GenServer.call(server, {:cancel, task_id, signal, tag})

  @doc """
  Cancels (TERM, KILL after 2 s, state `cancelled`) every running task of the given sessions, like `task.cancel`
  without a reply: each one ends with the usual `{:tasks, {:done, event}}`. Returns the ids it cancelled.
  """
  def cancel_sessions(server, session_ids), do: GenServer.call(server, {:cancel_sessions, session_ids})

  @doc "`TaskStatus` maps, oldest first, filtered by `\"session_id\"` and `\"state\"` when given."
  def list(server, filter \\ %{}), do: GenServer.call(server, {:list, filter})

  @doc """
  Marks a finished task as delivered. Delivered tasks beyond the newest `:keep_delivered` (start option,
  default #{@keep_delivered}) are dropped from the
  table (and from `task.list`).
  """
  def forget(server, task_id), do: GenServer.cast(server, {:forget, task_id})

  @doc """
  Ends every running task (TERM, KILL after 2 s) and returns `{:ok, events}` once they are gone: the `task_done`
  events of the tasks it ended (state `cancelled`), for the outbox. They are not sent to the owner.
  """
  def kill_all(server), do: GenServer.call(server, :kill_all, 5_000)

  @doc "The wrapper script run by `/bin/sh -c` (for tests and docs)."
  def wrapper, do: @wrapper

  ## Server

  @impl true
  def init({owner, keep}) do
    Process.flag(:trap_exit, true)
    {:ok, %{owner: owner, keep: keep, tasks: %{}, order: [], delivered: [], ports: %{}, killing: false, killed: []}}
  end

  @impl true
  def handle_call({:start, body}, _from, state) do
    id = body["task_id"]

    case Map.fetch(state.tasks, id) do
      {:ok, %Task{body: ^body, reply: reply}} ->
        {:reply, {:ok, reply}, state}

      {:ok, _} ->
        {:reply, {:error, :duplicate, "task #{id} already exists with a different request"}, state}

      :error when state.killing ->
        {:reply, {:error, :shutting_down, "jcode Rust is gone, tasks are stopping"}, state}

      :error ->
        case spawn_task(body) do
          {:ok, task} ->
            state = %{
              state
              | tasks: Map.put(state.tasks, id, task),
                order: state.order ++ [id],
                ports: Map.put(state.ports, task.port, id)
            }

            {:reply, {:ok, task.reply}, state}

          {:error, message} ->
            {:reply, {:error, :bad_request, message}, state}
        end
    end
  end

  def handle_call({:cancel, id, signal, tag}, _from, state) do
    case Map.fetch(state.tasks, id) do
      :error ->
        {:reply, {:error, :not_found, "no task #{id}"}, state}

      {:ok, %Task{state: "running"} = task} ->
        task = stop_task(task, :cancelled, signal)
        {:reply, :pending, put_task(state, %{task | waiters: task.waiters ++ [tag]})}

      {:ok, task} ->
        {:reply, {:ok, status(task)}, state}
    end
  end

  def handle_call({:cancel_sessions, session_ids}, _from, state) do
    running =
      for id <- state.order,
          task = Map.fetch!(state.tasks, id),
          task.state == "running" and task.session_id in session_ids,
          do: task

    if running != [], do: Logger.info("jcode-supervisor: cancelling #{length(running)} task(s) of closed sessions")
    state = Enum.reduce(running, state, &put_task(&2, stop_task(&1, :cancelled, "term")))
    {:reply, Enum.map(running, & &1.task_id), state}
  end

  def handle_call({:list, filter}, _from, state) do
    statuses =
      state.order
      |> Enum.map(&Map.fetch!(state.tasks, &1))
      |> Enum.filter(fn t ->
        match_filter(filter["session_id"], t.session_id) and match_filter(filter["state"], t.state)
      end)
      |> Enum.map(&status/1)

    {:reply, statuses, state}
  end

  def handle_call(:kill_all, _from, state) do
    running = for {_, %Task{state: "running"} = t} <- state.tasks, do: t
    if running != [], do: Logger.warning("jcode-supervisor: stopping #{length(running)} task(s)")
    Enum.each(running, &signal_group(&1.os_pid, "TERM"))
    state = await_exits(%{state | killing: true}, deadline(@kill_after_ms))
    still = for {_, %Task{state: "running"} = t} <- state.tasks, do: t
    Enum.each(still, &signal_group(&1.os_pid, "KILL"))
    state = if still != [], do: await_exits(state, deadline(500)), else: state
    {:reply, {:ok, Enum.reverse(state.killed)}, %{state | killed: []}}
  end

  @impl true
  def handle_cast({:forget, id}, state) do
    case Map.fetch(state.tasks, id) do
      {:ok, %Task{state: s}} when s != "running" ->
        {:noreply, prune(%{state | delivered: state.delivered ++ [id]})}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({port, {:data, {:eol, line}}}, state) when is_map_key(state.ports, port) do
    id = Map.fetch!(state.ports, port)

    case line do
      "exit " <> code -> {:noreply, update_task(state, id, &%{&1 | exit_line: parse_int(code)})}
      _ -> {:noreply, state}
    end
  end

  def handle_info({_port, {:data, _}}, state), do: {:noreply, state}

  def handle_info({port, {:exit_status, code}}, state) when is_map_key(state.ports, port),
    do: {:noreply, port_exited(state, port, code)}

  def handle_info({:timeout, id}, state) do
    case Map.fetch(state.tasks, id) do
      {:ok, %Task{state: "running", ending: nil} = task} ->
        Logger.info("jcode-supervisor: task #{id} timed out")
        {:noreply, put_task(state, stop_task(task, :timed_out, "term"))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:kill_group, id, pgid}, state) do
    signal_group(pgid, "KILL")
    {:noreply, update_task(state, id, &%{&1 | kill_timer: nil})}
  end

  def handle_info({:EXIT, owner, reason}, %{owner: owner} = state), do: {:stop, reason, state}

  def handle_info(_other, state), do: {:noreply, state}

  # Closing a Port gives its watcher EOF, which stops the group (TERM, KILL 2 s later) even after we are gone.
  @impl true
  def terminate(_reason, state) do
    for {port, _} <- state.ports, do: RustPort.close(port)
    :ok
  end

  ## Tasks

  defp spawn_task(body) do
    files = body["files"]
    command = body["command"]
    output = files["output"]
    started_at = DateTime.utc_now() |> DateTime.to_iso8601()

    with :ok <- check_cwd(command["cwd"]),
         :ok <- File.mkdir_p(Path.dirname(output)),
         {:ok, port, pgid} <- open_port(command, output) do
      task = %Task{
        task_id: body["task_id"],
        session_id: body["session_id"],
        body: body,
        port: port,
        os_pid: pgid,
        output: output,
        started_at: started_at,
        started_mono: System.monotonic_time(:millisecond),
        state: "running",
        notify: body["notify"],
        wake: body["wake"],
        reply: %{"task_id" => body["task_id"], "os_pid" => pgid, "started_at" => started_at}
      }

      timer =
        case body["timeout_ms"] do
          ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), {:timeout, task.task_id}, ms)
          _ -> nil
        end

      Logger.info("jcode-supervisor: task #{task.task_id} started (pgid #{pgid})")
      {:ok, %{task | timer: timer}}
    else
      {:error, reason} -> {:error, "cannot start task: #{inspect(reason)}"}
    end
  end

  defp check_cwd(cwd) do
    if File.dir?(cwd), do: :ok, else: {:error, {:no_such_directory, cwd}}
  end

  defp open_port(command, output) do
    {exe, args} =
      case System.find_executable("setsid") do
        nil -> {"/bin/sh", ["-c", @wrapper]}
        setsid -> {setsid, ["-w", "/bin/sh", "-c", @wrapper]}
      end

    # The wrapper variables come last and cannot be set from `command.env`.
    extra =
      for {k, v} <- command["env"] || %{},
          k = to_string(k),
          k not in ["JCODE_TASK_COMMAND", "JCODE_TASK_OUTPUT"],
          do: {k, to_string(v)}

    env =
      RustPort.child_env_removals() ++
        extra ++ [{"JCODE_TASK_COMMAND", command["shell"]}, {"JCODE_TASK_OUTPUT", output}]

    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      :stderr_to_stdout,
      {:line, 1024},
      args: args,
      cd: command["cwd"],
      env: Enum.map(env, &env_pair/1)
    ]

    try do
      port = Port.open({:spawn_executable, exe}, opts)
      await_pid(port)
    rescue
      e in ErlangError -> {:error, e.original}
      e in ArgumentError -> {:error, Exception.message(e)}
    end
  end

  defp await_pid(port) do
    receive do
      {^port, {:data, {:eol, "pid " <> pid}}} ->
        {:ok, port, parse_int(pid)}

      {^port, {:exit_status, code}} ->
        {:error, {:wrapper_exited, code}}
    after
      5_000 ->
        RustPort.close(port)
        {:error, :no_pid}
    end
  end

  defp stop_task(%Task{ending: nil} = task, why, signal) do
    if task.timer, do: Process.cancel_timer(task.timer)
    signal_group(task.os_pid, if(signal == "kill", do: "KILL", else: "TERM"))
    ref = Process.send_after(self(), {:kill_group, task.task_id, task.os_pid}, @kill_after_ms)
    %{task | ending: why, timer: nil, kill_timer: ref}
  end

  defp stop_task(task, _why, "kill") do
    signal_group(task.os_pid, "KILL")
    task
  end

  defp stop_task(task, _why, _signal), do: task

  defp port_exited(state, port, code) do
    id = Map.fetch!(state.ports, port)
    task = Map.fetch!(state.tasks, id)
    if task.timer, do: Process.cancel_timer(task.timer)
    exit_code = task.exit_line || code
    duration = System.monotonic_time(:millisecond) - task.started_mono

    {task_state, exit_code} =
      case task.ending do
        _ when state.killing -> {"cancelled", exit_code}
        :timed_out -> {"timed_out", 124}
        :cancelled -> {"cancelled", exit_code}
        nil when exit_code == 0 -> {"completed", 0}
        nil -> {"failed", exit_code}
      end

    if task_state == "timed_out", do: append(task.output, "\n--- #{timeout_message(task.body["timeout_ms"])} ---\n")

    if task.kill_timer, do: Process.cancel_timer(task.kill_timer)
    # Leftovers of a stopped group (children that ignored TERM) go now.
    if task.ending || state.killing, do: signal_group(task.os_pid, "KILL")
    waiters = task.waiters

    task = %{
      task
      | state: task_state,
        exit_code: exit_code,
        port: nil,
        timer: nil,
        kill_timer: nil,
        waiters: [],
        finished_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    Logger.info("jcode-supervisor: task #{id} ended #{task_state} (exit #{exit_code})")
    for tag <- waiters, do: send(state.owner, {:tasks, {:reply, tag, {:ok, status(task)}}})

    event = deliver_body(task, duration)
    state = %{put_task(state, task) | ports: Map.delete(state.ports, port)}

    if state.killing do
      %{state | killed: [event | state.killed]}
    else
      send(state.owner, {:tasks, {:done, event}})
      state
    end
  end

  @doc false
  def deliver_body(task, duration) do
    %{
      "event_id" => "task_done-#{task.task_id}",
      "session_id" => task.session_id,
      "kind" => "task_done",
      "wake" => task.wake == true,
      "payload" => %{
        "task_id" => task.task_id,
        "state" => task.state,
        "exit_code" => task.exit_code,
        "duration_ms" => duration,
        "notify" => task.notify == true,
        "tail" => tail(task.output)
      }
    }
  end

  defp prune(state) do
    delivered = Enum.uniq(state.delivered)
    {drop, keep} = Enum.split(delivered, max(length(delivered) - state.keep, 0))

    %{
      state
      | delivered: keep,
        tasks: Map.drop(state.tasks, drop),
        order: state.order -- drop
    }
  end

  defp put_task(state, task), do: %{state | tasks: Map.put(state.tasks, task.task_id, task)}

  defp update_task(state, id, fun) do
    case Map.fetch(state.tasks, id) do
      {:ok, task} -> put_task(state, fun.(task))
      :error -> state
    end
  end

  defp await_exits(state, deadline) do
    if Enum.any?(state.tasks, fn {_, t} -> t.state == "running" end) do
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {port, {:exit_status, code}} when is_map_key(state.ports, port) ->
          await_exits(port_exited(state, port, code), deadline)
      after
        timeout -> state
      end
    else
      state
    end
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp status(task) do
    %{
      "task_id" => task.task_id,
      "session_id" => task.session_id,
      "state" => task.state,
      "os_pid" => task.os_pid,
      "started_at" => task.started_at
    }
    |> put_some("exit_code", task.exit_code)
    |> put_some("finished_at", task.finished_at)
  end

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp match_filter(nil, _), do: true
  defp match_filter(want, got), do: want == got

  @doc false
  def signal_group(pgid, signal) when is_integer(pgid) and pgid > 1 do
    kill = System.find_executable("kill") || "/bin/kill"
    System.cmd(kill, ["-s", signal, "--", "-#{pgid}"], stderr_to_stdout: true)
    :ok
  end

  def signal_group(_, _), do: :ok

  @doc """
  Today's timeout text from jcode Rust (`tool/bash.rs` `timeout_message`): `Command timed out after Nms (S.Ss)`,
  plus a hint about milliseconds when `ms <= 5000`.
  """
  def timeout_message(ms) when is_integer(ms) do
    msg = "Command timed out after #{ms}ms (#{one_decimal(ms)}s)"

    if ms <= 5000,
      do:
        msg <>
          ". Note: the `timeout` parameter is in MILLISECONDS, not seconds. " <>
          "If you meant a longer limit, pass a larger value (e.g. 600000 = 10min) or omit `timeout`.",
      else: msg
  end

  # ms / 1000 with one decimal, rounding ties to even like Rust's `{:.1}`.
  defp one_decimal(ms) do
    q = div(ms, 100)
    r = rem(ms, 100)
    q = if r > 50 or (r == 50 and rem(q, 2) == 1), do: q + 1, else: q
    "#{div(q, 10)}.#{rem(q, 10)}"
  end

  @doc "The last #{@tail_lines} lines (at most #{@tail_bytes} bytes) of an output file, without the trailer."
  def tail(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        size = File.stat!(path).size
        from = max(size - @tail_bytes, 0)
        {:ok, data} = with(:eof <- :file.pread(io, from, @tail_bytes), do: {:ok, ""})
        File.close(io)
        data = if from > 0, do: drop_partial_line(data), else: data

        data
        |> String.replace_invalid()
        |> String.split("\n")
        |> Enum.reject(&String.starts_with?(&1, @trailer_prefix))
        |> trim_trailing_blank()
        |> Enum.take(-@tail_lines)
        |> Enum.join("\n")

      {:error, _} ->
        ""
    end
  end

  defp drop_partial_line(data) do
    case :binary.split(data, "\n") do
      [_, rest] -> rest
      [_] -> data
    end
  end

  defp trim_trailing_blank(lines),
    do: lines |> Enum.reverse() |> Enum.drop_while(&(&1 == "")) |> Enum.reverse()

  defp append(path, text) do
    case File.open(path, [:append, :binary]) do
      {:ok, io} ->
        IO.binwrite(io, text)
        File.close(io)

      {:error, reason} ->
        Logger.warning("jcode-supervisor: cannot append to #{path}: #{inspect(reason)}")
    end
  end

  defp parse_int(text) do
    case Integer.parse(String.trim(text)) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp env_pair({name, nil}), do: {String.to_charlist(name), false}
  defp env_pair({name, value}), do: {String.to_charlist(name), String.to_charlist(value)}
end
