defmodule Polianka.Pi.Conn do
  @moduledoc """
  The pi session kind (spec §5.2), beside `Jcode.Conn`/`Session.Server`: one
  process per pi session, registered as `{:pi_session, id}`. The pi adapter
  (Node host or the in-process extension of an interactive pi) is a *client*:
  it connects to the edge's local socket (`Polianka.Local`), says
  `hello_child`, gets `welcome_child`, and from then on

    * the edge drives it with `host_cmd` (prompt, steer, abort, …) and `deliver`;
    * it streams `host_event` (pi session events) and `pi_event` frames back;
    * it asks `tool_req` (Polianka tools) and `decide` (tool gate).

  The process outlives its adapter: when the adapter disconnects the session is
  `:detached`, commands queue (bounded) and are replayed after the next hello,
  so restarting the adapter resumes the same pi session file. Nothing here ever
  waits on the adapter or on Polianka work: commands reply later
  (`GenServer.reply`), tools and decisions run in `Polianka.Tasks` with a
  timeout. So Polianka work can't freeze pi, and a stuck pi can't freeze the edge.

  Options: `:id` (required), `:topic`, `:home` (dir for `pi_state.json`; resume
  across edge restarts), `:role`, `:prompt_sections`, `:tools` (welcome tool
  specs, default `Polianka.Tools.specs(role)`), `:tool_ctx` (for
  `Polianka.Tools.call/3`) or `:tool_fun` `(tool, args, frame) -> ToolResFrame map`,
  `:decide_fun` `(hook, payload) -> decision map` (default allow), `:link`
  (EdgeLink client name), `:cmd_timeout` (30 s), `:max_queue` (100),
  `:launch` (`%{cmd: path, args: [...], env: [{k, v}], sock: path}`: start and
  relaunch the Node host, see `Polianka.Pi.Adapter`).
  """
  use GenServer, restart: :transient
  require Logger

  alias Polianka.Local

  @cmd_timeout 30_000
  @max_queue 100
  @tool_timeout 10_000
  @decide_timeout 3_000
  @relaunch_max 3
  @relaunch_window_ms 60_000
  # pi event types that carry final state (the rest, e.g. message_update, are droppable)
  @durable ~w(host_ready agent_start agent_end turn_end message_end tool_execution_end compaction_end)

  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:id]}, start: {__MODULE__, :start_link, [opts]}, restart: :transient}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: via(opts[:id]))
  def via(id), do: {:via, Registry, {Polianka.Registry, {:pi_session, id}}}
  def whereis(id), do: GenServer.whereis(via(id))

  @doc "Router hook for `Polianka.Local` (`router: {Polianka.Pi.Conn, :route_hello, []}`)."
  def route_hello(%{"session_id" => sid} = hello, local) do
    case whereis(sid) do
      nil -> {:error, "unknown_session"}
      pid -> GenServer.call(pid, {:attach, hello, local}, 5_000)
    end
  end

  @doc "Send a user message (host_cmd prompt). Queued while the adapter is away."
  def send_message(id, text, opts \\ []),
    do: command(id, %{"type" => "prompt", "message" => text} |> Map.merge(Map.new(opts, fn {k, v} -> {to_string(k), v} end)))

  @doc "Any host_cmd (`%{\"type\" => ...}`); replies with the host's `data` or `{:error, why}`."
  def command(id, cmd, timeout \\ @cmd_timeout + 1_000), do: GenServer.call(via(id), {:cmd, cmd}, timeout)

  @doc "Root-injected custom message (`deliver`), fire and forget."
  def deliver(id, custom_type, content, extra \\ %{}), do: GenServer.cast(via(id), {:deliver, custom_type, content, extra})

  def answer_ui(id, ui_id, answer), do: GenServer.cast(via(id), {:ui_answer, ui_id, answer})
  def info(id), do: GenServer.call(via(id), :info, 5_000)
  def subscribe(id), do: GenServer.call(via(id), {:subscribe, self()}, 5_000)
  def stop(id), do: GenServer.stop(via(id), :normal)

  # ---------------------------------------------------------------- init

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    id = Keyword.fetch!(opts, :id)
    home = opts[:home]
    saved = load_state(home)

    st = %{
      id: id,
      topic: opts[:topic] || saved["topic"] || id,
      home: home,
      role: opts[:role],
      prompt_sections: opts[:prompt_sections] || [],
      tools: Keyword.get_lazy(opts, :tools, fn -> safe_specs(opts[:role]) end),
      tool_fun: opts[:tool_fun] || default_tool_fun(opts[:tool_ctx]),
      decide_fun: opts[:decide_fun] || fn _hook, _payload -> %{"allow" => true} end,
      link: opts[:link],
      cmd_timeout: opts[:cmd_timeout] || @cmd_timeout,
      max_queue: opts[:max_queue] || @max_queue,
      launch: opts[:launch],
      gen: rand_id(),
      status: :detached,
      adapter: nil,
      adapter_mon: nil,
      hellos: 0,
      session_file: saved["session_file"],
      pending: %{},
      queue: :queue.new(),
      qlen: 0,
      subs: %{},
      tasks: %{},
      events: 0,
      turns: 0,
      launcher: nil,
      launches: [],
      n: 0
    }

    {:ok, maybe_launch(st)}
  end

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({:attach, hello, local}, _from, st) do
    st = drop_adapter(st, "replaced")
    mon = Process.monitor(local)
    file = hello["session_file"] || st.session_file
    resumed = st.hellos > 0 or file != nil

    welcome = %{
      "t" => "welcome_child",
      "topic" => st.topic,
      "gen" => st.gen,
      "session_id" => st.id,
      "role" => st.role,
      "prompt_sections" => st.prompt_sections,
      "tools" => st.tools,
      "session_file" => file,
      "resume" => resumed
    }

    st = %{st | adapter: local, adapter_mon: mon, status: :idle, hellos: st.hellos + 1, session_file: file}
    save_state(st)
    fanout(st, %{"type" => "adapter_attached", "pid" => hello["pid"], "resume" => resumed})
    send(self(), :flush_queue)
    {:reply, {:ok, self(), welcome}, st}
  end

  def handle_call({:cmd, cmd}, _from, %{adapter: nil} = st) do
    cond do
      cmd["type"] not in ["prompt", "steer", "follow_up"] -> {:reply, {:error, :detached}, st}
      st.qlen >= st.max_queue -> {:reply, {:error, :queue_full}, st}
      # a queued message is accepted now: the reply says so and the host gets it after the next hello
      true -> {:reply, {:ok, %{"disposition" => "queued"}}, %{st | queue: :queue.in(cmd, st.queue), qlen: st.qlen + 1}}
    end
  end

  def handle_call({:cmd, cmd}, from, st), do: {:noreply, send_cmd(st, cmd, from)}

  def handle_call(:info, _from, st) do
    {:reply,
     %{
       id: st.id,
       topic: st.topic,
       status: st.status,
       attached: st.adapter != nil,
       session_file: st.session_file,
       hellos: st.hellos,
       queued: st.qlen,
       pending: map_size(st.pending),
       events: st.events,
       turns: st.turns,
       launches: length(st.launches)
     }, st}
  end

  def handle_call({:subscribe, pid}, _from, st) do
    ref = Process.monitor(pid)
    {:reply, :ok, %{st | subs: Map.put(st.subs, ref, pid)}}
  end

  @impl true
  def handle_cast({:deliver, ct, content, extra}, st) do
    msg_id = "m_" <> rand_id()
    f = Map.merge(%{"t" => "deliver", "msg_id" => msg_id, "customType" => ct, "content" => content}, extra)
    {:noreply, out(st, f)}
  end

  def handle_cast({:ui_answer, ui_id, answer}, st),
    do: {:noreply, out(st, Map.merge(%{"t" => "ui_answer", "id" => ui_id}, answer))}

  # ---------------------------------------------------------------- frames from the adapter

  @impl true
  def handle_info({:local_frame, local, f}, %{adapter: local} = st), do: {:noreply, frame(f["t"], f, st)}
  def handle_info({:local_frame, _stale, _f}, st), do: {:noreply, st}

  def handle_info(:flush_queue, %{adapter: nil} = st), do: {:noreply, st}

  def handle_info(:flush_queue, st) do
    cmds = :queue.to_list(st.queue)
    st = %{st | queue: :queue.new(), qlen: 0}
    {:noreply, Enum.reduce(cmds, st, &send_cmd(&2, &1, nil))}
  end

  def handle_info({:cmd_timeout, req_id}, st) do
    case Map.pop(st.pending, req_id) do
      {nil, _} -> {:noreply, st}
      {{from, _t}, p} -> reply(from, {:error, :timeout}); {:noreply, %{st | pending: p}}
    end
  end

  def handle_info({ref, frame}, st) when is_map_key(st.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{out(st, frame) | tasks: Map.delete(st.tasks, ref)}}
  end

  def handle_info({:task_timeout, ref}, st) when is_map_key(st.tasks, ref) do
    {fallback, tasks} = Map.pop(st.tasks, ref)
    Process.demonitor(ref, [:flush])
    {:noreply, %{out(st, fallback) | tasks: tasks}}
  end

  def handle_info({:task_timeout, _}, st), do: {:noreply, st}

  def handle_info({:DOWN, ref, :process, _, why}, st) when is_map_key(st.tasks, ref) do
    {fallback, tasks} = Map.pop(st.tasks, ref)
    Logger.warning("pi #{st.id}: tool task died: #{inspect(why)}")
    {:noreply, %{out(st, fallback) | tasks: tasks}}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{adapter_mon: ref} = st) do
    st = fail_pending(%{st | adapter: nil, adapter_mon: nil, status: :detached}, :adapter_gone)
    fanout(st, %{"type" => "adapter_detached"})
    {:noreply, st}
  end

  def handle_info({:DOWN, _ref, :process, pid, why}, %{launcher: pid} = st) do
    Logger.info("pi #{st.id}: adapter exited #{inspect(why)}")
    {:noreply, maybe_launch(%{st | launcher: nil})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, st) when is_map_key(st.subs, ref),
    do: {:noreply, %{st | subs: Map.delete(st.subs, ref)}}

  def handle_info(:relaunch, st), do: {:noreply, maybe_launch(st)}
  def handle_info({:EXIT, _, _}, st), do: {:noreply, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_why, st) do
    if st.launcher, do: Polianka.Pi.Adapter.stop(st.launcher)
    if st.adapter, do: Local.Conn.close(st.adapter, "session_stopped")
    :ok
  end

  # ---------------------------------------------------------------- frame handlers

  defp frame("host_res", %{"req_id" => rid} = f, st) do
    case Map.pop(st.pending, rid) do
      {nil, _} ->
        st

      {{from, t}, p} ->
        Process.cancel_timer(t)
        reply(from, if(f["ok"], do: {:ok, f["data"]}, else: {:error, f["error"] || "host error"}))
        %{st | pending: p}
    end
  end

  defp frame("host_event", %{"ev" => ev}, st), do: pi_event(st, ev)

  defp frame("pi_event", %{"kind" => kind, "meta" => meta}, st),
    do: pi_event(st, Map.put(meta, "type", kind))

  defp frame("event", f, st) do
    publish(st, %{"type" => f["type"], "payload" => f["payload"] || %{}, "class" => f["class"]})
    fanout(st, %{"type" => "local_event", "event" => f})
    %{st | events: st.events + 1}
  end

  defp frame("tool_req", %{"req_id" => rid, "tool" => tool} = f, st) do
    fun = st.tool_fun
    args = f["args"] || %{}
    run_task(st, fn -> fun.(tool, args, f) end, @tool_timeout,
      %{"t" => "tool_res", "req_id" => rid, "ok" => false, "is_error" => true, "text" => "#{tool}: timed out on the edge"})
  end

  defp frame("decide", %{"req_id" => rid, "hook" => hook} = f, st) do
    fun = st.decide_fun
    payload = f["payload"] || %{}
    # fail closed: a decider that times out or crashes blocks
    run_task(st, fn -> %{"t" => "decided", "req_id" => rid, "decision" => fun.(hook, payload)} end, @decide_timeout,
      %{"t" => "decided", "req_id" => rid, "decision" => %{"block" => true, "reason" => "guard timeout"}})
  end

  defp frame("delivered", f, st), do: (fanout(st, %{"type" => "delivered", "msg_id" => f["msg_id"]}); st)
  defp frame("ui_request", f, st), do: (fanout(st, Map.put(f, "type", "ui_request")); st)
  defp frame(t, _f, st), do: (Logger.debug("pi #{st.id}: ignoring frame #{t}"); st)

  defp pi_event(st, %{"type" => type} = ev) do
    st =
      case type do
        "host_ready" -> %{st | session_file: ev["session_file"] || st.session_file} |> tap(&save_state/1)
        "agent_start" -> %{st | status: :working}
        t when t in ["agent_end", "agent_settled"] -> %{st | status: :idle}
        "turn_end" -> %{st | turns: st.turns + 1}
        _ -> st
      end

    if type in @durable, do: publish(st, %{"type" => "pi." <> type, "payload" => Map.delete(ev, "type")})
    fanout(st, ev)
    %{st | events: st.events + 1}
  end

  defp pi_event(st, _), do: st

  # ---------------------------------------------------------------- helpers

  defp send_cmd(st, cmd, from) do
    rid = "h" <> Integer.to_string(st.n + 1)
    t = Process.send_after(self(), {:cmd_timeout, rid}, st.cmd_timeout)
    st = out(st, %{"t" => "host_cmd", "req_id" => rid, "cmd" => cmd})
    %{st | n: st.n + 1, pending: Map.put(st.pending, rid, {from, t})}
  end

  defp run_task(st, fun, timeout, fallback) do
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn ->
      try do
        fun.()
      catch
        kind, why -> Logger.error("pi task: #{Exception.format(kind, why, __STACKTRACE__)}"); fallback
      end
    end)

    Process.send_after(self(), {:task_timeout, task.ref}, timeout)
    %{st | tasks: Map.put(st.tasks, task.ref, fallback)}
  end

  defp out(%{adapter: nil} = st, _f), do: st
  defp out(st, f), do: (Local.Conn.send_frame(st.adapter, f); st)

  defp reply(nil, _), do: :ok
  defp reply(from, r), do: GenServer.reply(from, r)

  defp fail_pending(st, why) do
    for {_rid, {from, t}} <- st.pending, do: (Process.cancel_timer(t); reply(from, {:error, why}))
    %{st | pending: %{}}
  end

  defp drop_adapter(%{adapter: nil} = st, _why), do: st

  defp drop_adapter(st, why) do
    Process.demonitor(st.adapter_mon, [:flush])
    Local.Conn.close(st.adapter, why)
    fail_pending(%{st | adapter: nil, adapter_mon: nil}, :adapter_replaced)
  end

  defp fanout(st, ev) do
    for {_, p} <- st.subs, do: send(p, {:pi_event, st.id, ev})
    true
  end

  defp publish(%{link: nil}, _), do: :ok

  defp publish(st, ev) do
    case GenServer.whereis(st.link) do
      nil -> :ok
      pid -> Polianka.EdgeLink.Client.publish(pid, st.id, st.topic, ev)
    end
  catch
    _, _ -> :ok
  end

  defp maybe_launch(%{launch: nil} = st), do: st
  defp maybe_launch(%{launcher: l} = st) when l != nil, do: st

  defp maybe_launch(st) do
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(st.launches, &(now - &1 < @relaunch_window_ms))

    if length(recent) >= @relaunch_max + 1 do
      Logger.error("pi #{st.id}: adapter failed #{length(recent)} times in 60 s, errored")
      fanout(st, %{"type" => "errored", "reason" => "adapter_restarts"})
      %{st | status: :errored, launches: recent}
    else
      args = st.launch.args ++ ["--session-id", st.id, "--sock", st.launch.sock] ++
        if(st.session_file, do: ["--session", st.session_file], else: [])

      {:ok, pid} = Polianka.Pi.Adapter.start(cmd: st.launch.cmd, args: args, env: Map.get(st.launch, :env, []),
        log: st.home && Path.join(st.home, "adapter.log"))

      Process.monitor(pid)
      %{st | launcher: pid, launches: [now | recent]}
    end
  end

  defp default_tool_fun(nil),
    do: fn tool, _args, f -> %{"t" => "tool_res", "req_id" => f["req_id"], "ok" => false, "is_error" => true, "text" => "#{tool}: no tool context on this edge"} end

  defp default_tool_fun(ctx),
    do: fn tool, args, f -> Polianka.Tools.to_res_frame(f["req_id"], Polianka.Tools.call(ctx, tool, args)) end

  defp safe_specs(role) do
    Polianka.Tools.specs(role)
  rescue
    _ -> []
  end

  defp state_path(nil), do: nil
  defp state_path(home), do: Path.join(home, "pi_state.json")

  defp load_state(home) do
    with p when is_binary(p) <- state_path(home),
         {:ok, b} <- File.read(p),
         {:ok, %{} = m} <- JSON.decode(b) do
      m
    else
      _ -> %{}
    end
  end

  defp save_state(%{home: nil}), do: :ok

  defp save_state(st) do
    File.mkdir_p!(st.home)
    tmp = state_path(st.home) <> ".tmp"
    File.write!(tmp, JSON.encode!(%{"topic" => st.topic, "session_file" => st.session_file, "id" => st.id}))
    File.rename!(tmp, state_path(st.home))
  end

  defp rand_id, do: Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
end
