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
  `:launch` (`%{cmd: path, args: [...], env: [{k, v}], sock: path, cd: dir, sandbox: inputs | :session}`:
  start and relaunch the Node host, see `Polianka.Pi.Adapter`; with `:sandbox` inside
  `Polianka.Pi.Sandbox`).

  Controls: `clear_queue/1`, `send_now/1`, `set_model/4`, `set_thinking_level/2`,
  `compact/2`, `stats/1`, `models/1`, `get_state/1`. Input sent while pi compacts is
  held by the host and run when compaction ends (status `:compacting` meanwhile).
  `set_model`/`set_thinking_level` are queued like input while detached.

  pi <-> jcode root sync on a harness switch (G59/B38): the converters are in
  `Polianka.Pi.Sync` (delta export/import, model pref, cost) and `Polianka.Pi.Import`
  (seed a jcode session from a pi topic). A session is either `Pi.Conn` or
  `Jcode.Conn` for life; the switch happens at the topic root's home:
  `Polianka.Pi.Switch` (called by `Polianka.Adopt.to_elixir/3` before the jcode
  root starts and by its rollback once the jcode daemon is gone).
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
  @backoff_ms 500
  @backoff_max_ms 10_000
  @vsn 1
  # pi event types that carry final state (the rest, e.g. message_update, are droppable)
  @durable ~w(host_ready agent_start agent_end turn_end message_end tool_execution_end compaction_start compaction_end)
  # commands kept (persisted, replayed on the next attach) while the adapter is away: input, and the
  # model/thinking choice a detached session takes for its next start
  @queueable ~w(prompt steer follow_up set_model set_thinking_level)

  defstruct vsn: @vsn,
            id: nil,
            topic: nil,
            home: nil,
            role: nil,
            prompt_sections: [],
            tools: [],
            tool_fun: nil,
            decide_fun: nil,
            link: nil,
            cmd_timeout: @cmd_timeout,
            max_queue: @max_queue,
            launch: nil,
            token: nil,
            gen: nil,
            status: :detached,
            prev_status: nil,
            adapter: nil,
            adapter_mon: nil,
            hellos: 0,
            session_file: nil,
            pending: %{},
            queue: [],
            qlen: 0,
            subs: %{},
            tasks: %{},
            events: 0,
            turns: 0,
            launcher: nil,
            launches: [],
            n: 0,
            backoff_ms: @backoff_ms,
            relaunch_timer: nil,
            dialogs: %{},
            ui_status: %{}

  def child_spec(opts),
    do: %{
      id: {__MODULE__, opts[:id]},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient
    }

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
    do:
      command(
        id,
        %{"type" => "prompt", "message" => text}
        |> Map.merge(Map.new(opts, fn {k, v} -> {to_string(k), v} end))
      )

  @doc "Any host_cmd (`%{\"type\" => ...}`); replies with the host's `data` or `{:error, why}`."
  def command(id, cmd, timeout \\ @cmd_timeout + 1_000),
    do: GenServer.call(via(id), {:cmd, cmd}, timeout)

  @doc "Root-injected custom message (`deliver`), fire and forget."
  def deliver(id, custom_type, content, extra \\ %{}),
    do: GenServer.cast(via(id), {:deliver, custom_type, content, extra})

  @doc "Clear pi's steering/follow-up queue (and held messages); replies `{:ok, %{\"steering\" => [...], \"followUp\" => [...]}}`."
  def clear_queue(id), do: command(id, %{"type" => "clear_queue"})

  @doc "Abort the running step and run the queued messages at once (`{:ok, %{\"sent\" => bool, ...}}`)."
  def send_now(id), do: command(id, %{"type" => "send_now"})

  @doc "Switch model (`provider`, `model_id`, optional thinking `level`). Queued while detached."
  def set_model(id, provider, model_id, level \\ nil),
    do:
      command(
        id,
        %{"type" => "set_model", "provider" => provider, "modelId" => model_id}
        |> then(&if(level, do: Map.put(&1, "level", level), else: &1))
      )

  def set_thinking_level(id, level),
    do: command(id, %{"type" => "set_thinking_level", "level" => level})

  def compact(id, instructions \\ nil),
    do: command(id, %{"type" => "compact", "customInstructions" => instructions})

  def stats(id), do: command(id, %{"type" => "get_session_stats"})
  def models(id), do: command(id, %{"type" => "get_available_models"})
  def get_state(id), do: command(id, %{"type" => "get_state"})

  @doc """
  Answer an open extension dialog once (B77): `{:error, :stale_dialog}` when it was already
  answered, cancelled or retired, so a late answer from a second surface is not applied twice.
  `via` names the answering surface (recorded on `ui.dialog_closed`).
  """
  def answer_ui(id, ui_id, answer, via \\ "hub"),
    do: GenServer.call(via(id), {:ui_answer, ui_id, answer, via}, 5_000)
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

    queue = restore_queue(saved["queue"])

    st = %__MODULE__{
      id: id,
      topic: opts[:topic] || saved["topic"] || id,
      home: home,
      role: opts[:role],
      prompt_sections: opts[:prompt_sections] || [],
      tools: Keyword.get_lazy(opts, :tools, fn -> safe_specs(opts[:role]) end),
      # {m, f, a} (survives hot upgrades); plain funs are accepted for tests
      tool_fun: opts[:tool_fun] || default_tool_fun(opts[:tool_ctx]),
      decide_fun: opts[:decide_fun] || {__MODULE__, :allow_all, []},
      link: opts[:link],
      cmd_timeout: opts[:cmd_timeout] || @cmd_timeout,
      max_queue: opts[:max_queue] || @max_queue,
      launch: default_sandbox(opts[:launch]),
      # S1: a per-session secret the host must echo in its hello. Passed to the launched host via
      # its env (POLIANKA_PI_TOKEN), never through the shared socket dir. A conn without a launch
      # accepts `:token` for an external adapter; with neither, hellos are unauthenticated.
      token: opts[:token] || (opts[:launch] && (saved["token"] || Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false))),
      gen: rand_id(),
      status: :detached,
      adapter: nil,
      adapter_mon: nil,
      hellos: 0,
      session_file: saved["session_file"],
      pending: %{},
      queue: queue,
      qlen: length(queue),
      subs: %{},
      tasks: %{},
      events: 0,
      turns: 0,
      launcher: nil,
      launches: [],
      n: 0,
      backoff_ms: opts[:relaunch_backoff_ms] || @backoff_ms
    }

    {:ok, st, {:continue, :launch}}
  end

  @impl true
  def handle_continue(:launch, st), do: {:noreply, maybe_launch(st)}

  @impl true
  # struct/2 fills fields added since the old code with their defaults
  def code_change(_old, %__MODULE__{} = st, _extra), do: {:ok, struct(__MODULE__, Map.put(Map.from_struct(st), :vsn, @vsn))}
  def code_change(_old, %{} = m, _extra), do: {:ok, struct(__MODULE__, Map.put(m, :vsn, @vsn))}

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({:attach, hello, local}, _from, st) do
    if not token_ok?(st.token, hello["token"]) do
      Logger.warning("pi #{st.id}: hello refused (missing or wrong session token)")
      {:reply, {:error, "bad_token"}, st}
    else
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

    st = %{
      st
      | adapter: local,
        adapter_mon: mon,
        status: :idle,
        hellos: st.hellos + 1,
        session_file: file
    }

    save_state(st)
    fanout(st, %{"type" => "adapter_attached", "pid" => hello["pid"], "resume" => resumed})
    send(self(), :flush_queue)
    {:reply, {:ok, self(), welcome}, st}
    end
  end

  def handle_call({:cmd, cmd}, _from, %{adapter: nil} = st) do
    cond do
      cmd["type"] not in @queueable ->
        {:reply, {:error, :detached}, st}

      st.qlen >= st.max_queue ->
        {:reply, {:error, :queue_full}, st}

      # accepted now and kept (persisted) until the host acks it with host_res ok; the
      # host dedupes on msg_id, so a replay after a detach can't deliver it twice
      true ->
        msg_id = cmd["msg_id"] || "q_" <> rand_id()
        item = %{"msg_id" => msg_id, "cmd" => Map.put(cmd, "msg_id", msg_id)}
        st = %{st | queue: st.queue ++ [item], qlen: st.qlen + 1}
        save_state(st)
        {:reply, {:ok, %{"disposition" => "queued", "msg_id" => msg_id}}, st}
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
       launches: length(st.launches),
       dialogs: Map.keys(st.dialogs),
       ui_status: st.ui_status
     }, st}
  end

  def handle_call({:ui_answer, ui_id, answer, via}, _from, st) do
    case Map.pop(st.dialogs, ui_id) do
      {nil, _} ->
        {:reply, {:error, :stale_dialog}, st}

      {_d, rest} ->
        st = out(%{st | dialogs: rest}, Map.merge(%{"t" => "ui_answer", "id" => ui_id}, answer))
        outcome = if answer["cancelled"], do: "cancelled", else: "answered"
        {:reply, :ok, close_dialog(st, ui_id, outcome, via)}
    end
  end

  def handle_call({:subscribe, pid}, _from, st) do
    ref = Process.monitor(pid)
    {:reply, :ok, %{st | subs: Map.put(st.subs, ref, pid)}}
  end

  @impl true
  def handle_cast({:deliver, ct, content, extra}, st) do
    msg_id = "m_" <> rand_id()

    f =
      Map.merge(
        %{"t" => "deliver", "msg_id" => msg_id, "customType" => ct, "content" => content},
        extra
      )

    {:noreply, out(st, f)}
  end


  # ---------------------------------------------------------------- frames from the adapter

  @impl true
  def handle_info({:local_frame, local, f}, %{adapter: local} = st),
    do: {:noreply, frame(f["t"], f, st)}

  def handle_info({:local_frame, _stale, _f}, st), do: {:noreply, st}

  def handle_info(:flush_queue, %{adapter: nil} = st), do: {:noreply, st}

  def handle_info(:flush_queue, st) do
    inflight = for {_, {_, _, mid}} <- st.pending, mid != nil, into: MapSet.new(), do: mid
    items = Enum.reject(st.queue, &MapSet.member?(inflight, &1["msg_id"]))
    {:noreply, Enum.reduce(items, st, &send_cmd(&2, &1["cmd"], nil, &1["msg_id"]))}
  end

  def handle_info({:cmd_timeout, req_id}, st) do
    case Map.pop(st.pending, req_id) do
      {nil, _} ->
        {:noreply, st}

      # a queued item stays queued and is replayed on the next attach
      {{from, _t, _mid}, p} ->
        reply(from, {:error, :timeout})
        {:noreply, %{st | pending: p}}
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
    how = Polianka.Pi.Adapter.describe_exit(why)
    Logger.info("pi #{st.id}: host #{how}")
    status = with {:shutdown, {:adapter_exit, n}} <- why, do: n, else: (_ -> nil)
    fanout(st, %{"type" => "host_exit", "status" => status, "reason" => how})
    # C23: the dead host's dialogs can never be answered
    {:noreply, schedule_relaunch(%{retire_dialogs(st) | launcher: nil})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, st) when is_map_key(st.subs, ref),
    do: {:noreply, %{st | subs: Map.delete(st.subs, ref)}}

  def handle_info(:relaunch, st), do: {:noreply, maybe_launch(%{st | relaunch_timer: nil})}
  def handle_info({:EXIT, _, _}, st), do: {:noreply, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_why, st) do
    if st.launcher do
      # unlink so our exit doesn't kill the owner before the host is down, then wait for it
      Process.unlink(st.launcher)
      Polianka.Pi.Adapter.stop_wait(st.launcher)
    end

    if st.adapter, do: Local.Conn.close(st.adapter, "session_stopped")
    :ok
  end

  # ---------------------------------------------------------------- frame handlers

  defp frame("host_res", %{"req_id" => rid} = f, st) do
    case Map.pop(st.pending, rid) do
      {nil, _} ->
        st

      {{from, t, mid}, p} ->
        Process.cancel_timer(t)
        reply(from, if(f["ok"], do: {:ok, f["data"]}, else: {:error, f["error"] || "host error"}))
        st = %{st | pending: p}

        if f["ok"] and is_map(f["data"]) and f["data"]["recovered"] do
          # the host died mid-run on an earlier try: outcome unknown, make it visible
          Logger.warning(
            "pi #{st.id}: #{mid || rid} was cut off by a host restart, outcome unknown"
          )

          ev = %{"msg_id" => mid, "req_id" => rid, "reason" => "host_restart_mid_run"}
          publish(st, %{"type" => "pi.possibly_lost", "payload" => ev})
          fanout(st, Map.put(ev, "type", "possibly_lost"))
        end

        cond do
          mid == nil ->
            st

          f["ok"] ->
            ack_queued(st, mid)

          true ->
            # the host saw it and refused it: replaying won't help
            Logger.warning("pi #{st.id}: queued #{mid} rejected by host: #{inspect(f["error"])}")
            ack_queued(st, mid)
        end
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

    run_task(st, fn -> call_fun(fun, [tool, args, f]) end, @tool_timeout, %{
      "t" => "tool_res",
      "req_id" => rid,
      "ok" => false,
      "is_error" => true,
      "text" => "#{tool}: timed out on the edge"
    })
  end

  defp frame("decide", %{"req_id" => rid, "hook" => hook} = f, st) do
    fun = st.decide_fun
    payload = f["payload"] || %{}
    # fail closed: a decider that times out or crashes blocks
    run_task(
      st,
      fn ->
        %{"t" => "decided", "req_id" => rid, "decision" => call_fun(fun, [hook, payload])}
      end,
      @decide_timeout,
      %{
        "t" => "decided",
        "req_id" => rid,
        "decision" => %{"block" => true, "reason" => "guard timeout"}
      }
    )
  end

  defp frame("delivered", f, st),
    do:
      (
        fanout(st, %{"type" => "delivered", "msg_id" => f["msg_id"]})
        st
      )

  # extension UI from the pi host (rpc-mode methods): dialogs (select/confirm/input/editor)
  # wait for `answer_ui/3`, the rest are fire and forget; the host times dialogs out itself
  defp frame("ui_request", f, st) do
    ev = f |> Map.delete("t") |> Map.put("type", "ui_request")

    case f["method"] do
      m when m in ~w(select confirm input editor) ->
        ev = Map.update(ev, "options", nil, &norm_options/1) |> Map.reject(fn {_, v} -> v == nil end)
        fanout(st, ev)
        open_dialog(st, ev)

      # C22: notify goes out on the ui stream; setStatus is kept per key (cleared by nil text)
      "setStatus" ->
        fanout(st, ev)
        key = f["statusKey"] || "default"
        ui = if f["statusText"] in [nil, ""], do: Map.delete(st.ui_status, key), else: Map.put(st.ui_status, key, f["statusText"])
        publish(st, %{"type" => "pi.ui_status", "payload" => %{"ui_status" => ui}})
        %{st | ui_status: ui}

      _ ->
        fanout(st, ev)
        st
    end
  end

  # C23: the host gave up on a dialog (timeout or abort)
  defp frame("ui_cancelled", %{"id" => ui_id}, st) do
    case Map.pop(st.dialogs, ui_id) do
      {nil, _} -> st
      {_, rest} -> close_dialog(%{st | dialogs: rest}, ui_id, "cancelled", "host")
    end
  end

  defp frame(t, _f, st),
    do:
      (
        Logger.debug("pi #{st.id}: ignoring frame #{t}")
        st
      )

  defp pi_event(st, %{"type" => type} = ev) do
    st =
      case type do
        "host_ready" ->
          # a (re)started host has no pending dialogs: retire any the hub still shows
          fanout(st, %{"type" => "ui_cancel", "all" => true})
          st = retire_dialogs(st)
          %{st | session_file: ev["session_file"] || st.session_file} |> tap(&save_state/1)

        "agent_start" ->
          %{st | status: :working}

        t when t in ["agent_end", "agent_settled"] ->
          %{st | status: :idle}

        # messages sent now are held by the host and run when it ends (G50)
        "compaction_start" ->
          %{st | status: :compacting, prev_status: st.status}

        "compaction_end" ->
          %{st | status: if(st.status == :compacting, do: st.prev_status || :idle, else: st.status)}

        "turn_end" ->
          %{st | turns: st.turns + 1}

        _ ->
          st
      end

    if type in @durable,
      do: publish(st, %{"type" => "pi." <> type, "payload" => Map.delete(ev, "type")})

    fanout(st, ev)
    %{st | events: st.events + 1}
  end

  defp pi_event(st, _), do: st

  # ---------------------------------------------------------------- helpers

  defp send_cmd(st, cmd, from, mid \\ nil) do
    rid = "h" <> Integer.to_string(st.n + 1)
    t = Process.send_after(self(), {:cmd_timeout, rid}, st.cmd_timeout)
    st = out(st, %{"t" => "host_cmd", "req_id" => rid, "cmd" => cmd})
    %{st | n: st.n + 1, pending: Map.put(st.pending, rid, {from, t, mid})}
  end

  defp run_task(st, fun, timeout, fallback) do
    task =
      Task.Supervisor.async_nolink(Polianka.Tasks, fn ->
        try do
          fun.()
        catch
          kind, why ->
            Logger.error("pi task: #{Exception.format(kind, why, __STACKTRACE__)}")
            fallback
        end
      end)

    Process.send_after(self(), {:task_timeout, task.ref}, timeout)
    %{st | tasks: Map.put(st.tasks, task.ref, fallback)}
  end

  defp out(%{adapter: nil} = st, _f), do: st

  defp out(st, f),
    do:
      (
        Local.Conn.send_frame(st.adapter, f)
        st
      )

  defp reply(nil, _), do: :ok
  defp reply(from, r), do: GenServer.reply(from, r)

  defp fail_pending(st, why) do
    # queued items in flight stay in st.queue, so they are replayed on the next attach
    for {_rid, {from, t, _mid}} <- st.pending,
        do:
          (
            Process.cancel_timer(t)
            reply(from, {:error, why})
          )

    %{st | pending: %{}}
  end

  defp drop_adapter(%{adapter: nil} = st, _why), do: st

  defp drop_adapter(st, why) do
    Process.demonitor(st.adapter_mon, [:flush])
    Local.Conn.close(st.adapter, why)
    fail_pending(%{st | adapter: nil, adapter_mon: nil}, :adapter_replaced)
  end

  # B77: plain-string options and {label,value} maps both render as {label, value}
  defp norm_options(opts) when is_list(opts),
    do:
      Enum.map(opts, fn
        o when is_binary(o) -> %{"label" => o, "value" => o}
        %{} = o -> Map.put_new(o, "label", to_string(o["value"] || "")) |> Map.put_new("value", o["label"])
        o -> %{"label" => to_string(o), "value" => o}
      end)

  defp norm_options(o), do: o

  defp open_dialog(st, ev) do
    id = ev["id"]

    payload =
      ev
      |> Map.drop(["type", "id", "timeout"])
      |> Map.merge(%{"dialog_id" => id, "remote_answerable" => true})
      |> then(&if(ev["timeout"], do: Map.put(&1, "timeout_ms", ev["timeout"]), else: &1))

    publish(st, %{"type" => "ui.dialog_opened", "payload" => payload})
    %{st | dialogs: Map.put(st.dialogs, id, payload)}
  end

  defp close_dialog(st, ui_id, outcome, via) do
    p = %{"dialog_id" => ui_id, "outcome" => outcome, "via" => via}
    publish(st, %{"type" => "ui.dialog_closed", "payload" => p})
    fanout(st, Map.put(p, "type", "ui_closed"))
    st
  end

  defp retire_dialogs(st) do
    Enum.reduce(Map.keys(st.dialogs), %{st | dialogs: %{}}, &close_dialog(&2, &1, "stale", "host"))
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

  # sandboxed sessions (config :sandbox) launch pi inside Polianka.Sandbox unless the launch says otherwise
  defp default_sandbox(%{} = l) do
    if Polianka.Sandbox.Session.enabled?(), do: Map.put_new(l, :sandbox, :session), else: l
  end

  defp default_sandbox(l), do: l

  defp token_ok?(nil, _), do: true
  defp token_ok?(tok, given) when is_binary(given) and byte_size(given) == byte_size(tok), do: :crypto.hash_equals(given, tok)
  defp token_ok?(_, _), do: false

  defp maybe_launch(%{launch: nil} = st), do: st
  defp maybe_launch(%{launcher: l} = st) when l != nil, do: st
  defp maybe_launch(%{status: :errored} = st), do: st

  defp maybe_launch(st) do
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(st.launches, &(now - &1 < @relaunch_window_ms))

    if length(recent) >= @relaunch_max + 1 do
      Logger.error("pi #{st.id}: adapter failed #{length(recent)} times in 60 s, errored")
      fanout(st, %{"type" => "errored", "reason" => "adapter_restarts"})
      %{st | status: :errored, launches: recent}
    else
      st = %{st | launches: [now | recent]}

      args =
        st.launch.args ++
          Polianka.Pi.Child.args(st.launch) ++
          ["--session-id", st.id, "--sock", st.launch.sock, "--exit-on-stdin-eof"] ++
          if(st.session_file, do: ["--session", st.session_file], else: [])

      # never crash on a bad launch config: a failed start counts against the budget and backs off
      res =
        try do
          # with `:sandbox` in the launch map the host runs inside bwrap + Landlock (Polianka.Pi.Sandbox)
          {cmd, args} = Polianka.Pi.Sandbox.wrap(st.launch, st.id, args)

          Polianka.Pi.Adapter.start_link(
            cmd: cmd,
            args: args,
            env: Polianka.Pi.Child.env(st.launch, Map.get(st.launch, :env, [])) ++ [{"POLIANKA_PI_TOKEN", st.token}],
            cd: Map.get(st.launch, :cd),
            log: st.home && Path.join(st.home, "adapter.log")
          )
        catch
          kind, why -> {:error, {kind, why}}
        end

      case res do
        {:ok, pid} ->
          Process.monitor(pid)
          %{st | launcher: pid}

        other ->
          Logger.error("pi #{st.id}: adapter launch failed: #{inspect(other)}")
          fanout(st, %{"type" => "launch_failed", "reason" => inspect(other)})
          schedule_relaunch(st)
      end
    end
  end

  defp schedule_relaunch(%{launch: nil} = st), do: st
  defp schedule_relaunch(%{relaunch_timer: t} = st) when t != nil, do: st

  defp schedule_relaunch(st) do
    n = max(length(st.launches) - 1, 0)
    ms = min(st.backoff_ms * Integer.pow(2, n), @backoff_max_ms)
    %{st | relaunch_timer: Process.send_after(self(), :relaunch, ms)}
  end

  defp ack_queued(st, mid) do
    q = Enum.reject(st.queue, &(&1["msg_id"] == mid))
    st = %{st | queue: q, qlen: length(q)}
    save_state(st)
    st
  end

  defp restore_queue(l) when is_list(l),
    do:
      for(%{"msg_id" => m, "cmd" => %{} = c} <- l, is_binary(m), do: %{"msg_id" => m, "cmd" => c})

  defp restore_queue(_), do: []

  defp call_fun(f, args) when is_function(f), do: apply(f, args)
  defp call_fun({m, f, a}, args), do: apply(m, f, args ++ a)

  @doc false
  def allow_all(_hook, _payload), do: %{"allow" => true}

  @doc false
  def no_tool_ctx(tool, _args, f),
    do: %{
      "t" => "tool_res",
      "req_id" => f["req_id"],
      "ok" => false,
      "is_error" => true,
      "text" => "#{tool}: no tool context on this edge"
    }

  @doc false
  def call_tool(tool, args, f, ctx),
    do: Polianka.Tools.to_res_frame(f["req_id"], Polianka.Tools.call(ctx, tool, args))

  defp default_tool_fun(nil), do: {__MODULE__, :no_tool_ctx, []}
  defp default_tool_fun(ctx), do: {__MODULE__, :call_tool, [ctx]}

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
    path = state_path(st.home)
    tmp = path <> ".tmp"

    data =
      JSON.encode!(%{
        "topic" => st.topic,
        "session_file" => st.session_file,
        "id" => st.id,
        "queue" => st.queue,
        # kept so a restarted Pi.Conn still accepts the surviving host (file is 0600)
        "token" => st.token
      })

    # never raise: a disk error is logged, the session keeps running
    with :ok <- File.mkdir_p(st.home),
         {:ok, fd} <- :file.open(tmp, [:write, :binary, :raw]),
         _ <- File.chmod(tmp, 0o600),
         :ok <- write_sync(fd, data),
         :ok <- :file.rename(tmp, path) do
      :ok
    else
      err ->
        Logger.error("pi #{st.id}: saving #{path} failed: #{inspect(err)}")
        err
    end
  end

  defp write_sync(fd, data) do
    with :ok <- :file.write(fd, data), :ok <- :file.sync(fd) do
      :file.close(fd)
    else
      err ->
        :file.close(fd)
        err
    end
  end

  defp rand_id, do: Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
end
