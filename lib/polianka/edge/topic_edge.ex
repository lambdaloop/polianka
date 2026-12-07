defmodule Polianka.Edge.TopicEdge do
  @moduledoc """
  The edge of one topic (step 10): a `:permanent` process under the topic's `TopicSup`, the only writer of the
  state of that topic. It holds the `TopicEdge.State` shape scoped to the topic: the topic's root and hosts pids,
  autonomy slice, topic settings, relaunch and restart bookkeeping, held inputs and io jobs. Every command, host
  callback, timer and io result of the topic's sessions is one message in this one mailbox, so messages of a topic
  apply in order and topic A being blocked never delays topic B (they are different processes).

  The callback bodies live in `TopicEdge.Calls`, `.Casts`, `.Infos` and `.Boot`. A restart of this process (its
  `TopicSup` restarts it) recovers from the session table and the mirror: it re-registers its sessions and
  re-ensures the topic root and hosts. `run/3` executes a fun in order after the topic's earlier messages and
  `io/4` starts a keyed slow job through `Runtime.Slow.run_io` without blocking the mailbox.
  """
  use GenServer
  alias Polianka.Edge.Node.Env
  alias Polianka.Edge.Router
  alias Polianka.Edge.Runtime.{Cmd, Mirror, Roots, Slow}
  alias Polianka.Edge.TopicEdge.{Boot, Calls, Casts, Infos}

  @vsn 4
  @call_ms 15_000
  @default Polianka.Edge.Runtime

  # ------------------------------------------------------------ API

  @doc "Run `fun` in the topic's order; `{:ok, result}` or `{:error, reason}`."
  def run(topic, fun, timeout \\ @call_ms), do: run_in(@default, topic, fun, timeout)

  def run_in(server, topic, fun, timeout \\ @call_ms) when is_function(fun, 0),
    do: call(server, topic, {:run, fun}, timeout)

  @doc "Run `fun.(st)` in the topic's order; it returns `{result, st}`, the edge keeps the new st. `{:ok, result}` or `{:error, reason}`."
  def run_st_in(server, topic, fun, timeout \\ @call_ms) when is_function(fun, 1),
    do: call(server, topic, {:run_st, fun}, timeout)

  @doc "Start `fun` as the io job `key`; `:busy` while the same key still runs. Returns at once."
  def io(topic, key, fun, deadline_ms \\ 30_000), do: io_in(@default, topic, key, fun, deadline_ms)

  def io_in(server, topic, key, fun, deadline_ms \\ 30_000) when is_function(fun, 0),
    do: call(server, topic, {:io, key, fun, deadline_ms}, @call_ms)

  defp call(server, topic, msg, timeout) do
    Router.call(server, {:topic, topic}, msg, timeout)
  catch
    :exit, e -> {:error, {:exit, e}}
  end

  @doc "Start a temporary child (the topic's root, its Hosts) under the topic's TopicSup, outside this process's links."
  def start_child(server, topic, spec) do
    inst = Router.inst(server)

    with {:ok, _} <- Router.edge(server, {:topic, topic}),
         [{sup, _}] <- Registry.lookup(Polianka.Registry, {:topic_sup, inst, topic}) do
      Supervisor.start_child(sup, Map.put(Supervisor.child_spec(spec, []), :restart, :temporary))
    else
      {:error, _} = e -> e
      _ -> {:error, :no_topic_sup}
    end
  end

  @doc "The pid of topic `topic`'s edge (nil when not started)."
  def whereis(topic), do: whereis(@default, topic)
  def whereis(server, topic), do: Router.whereis(Router.inst(server), topic)

  @doc """
  Send `msg` to the topic's CURRENT edge: a task that outlives an edge crash (a launch) reports to the restarted
  edge, not to the pid it was started from. Waits for the restart for a few seconds, then falls back to `fallback`.
  """
  def notify(inst, topic, fallback, msg, tries \\ 60) do
    case inst && Router.whereis(inst, topic) do
      pid when is_pid(pid) ->
        send(pid, msg)

      _ when tries > 0 and inst != nil ->
        Process.sleep(50)
        notify(inst, topic, fallback, msg, tries - 1)

      _ ->
        send(fallback, msg)
    end
  end

  @doc "Wait until this edge applied what it was sent before."
  def sync(pid, timeout \\ @call_ms), do: GenServer.call(pid, :sync, timeout)

  @doc "Start the boot of the edge's sessions and wait until its roots are up and its sessions reattached."
  def await_boot(pid, timeout), do: GenServer.call(pid, :await_boot, timeout)

  def child_spec({_inst, topic} = arg),
    do: %{id: {__MODULE__, topic}, start: {__MODULE__, :start_link, [arg]}, restart: :permanent, type: :worker}

  def start_link({inst, topic} = arg),
    do: GenServer.start_link(__MODULE__, arg, name: {:via, Registry, {Polianka.Registry, {:topic_edge, inst, topic}}})

  # ------------------------------------------------------------ callbacks

  @impl true
  def init({inst, topic}) do
    Process.flag(:trap_exit, true)
    {builds, builds_at} = builds(inst)

    st =
      Env.base_st(inst, %{
        topic: topic,
        autonomy: Env.autonomy(inst, topic),
        builds: builds,
        builds_at: builds_at,
        topic_settings: Polianka.Edge.Runtime.SettingsCache.seed(topic, Env.get(inst).db)
      })

    sessions = Mirror.trows(st)
    Enum.each(Map.keys(sessions), &Roots.reg_sid/1)
    # a stop cut short by a restart leaves "stopping" set: finish it here so a held resume is not stuck
    for {sid, %{"stopping" => true}} <- sessions, do: send(self(), {:stop_done, sid})
    booted? = st.o[:boot] == false or Mirror.mget(st.mirror, {:booted, topic}) == true
    st = %{st | booted: booted?}

    cond do
      booted? and st.o[:boot] != false -> {:ok, st, {:continue, :recover}}
      # a crash during boot: Node.Boot's wait ended with the exit and nothing asks again, so boot on our own
      not booted? and Boot.interrupted?(st) -> {:ok, st, {:continue, :resume_boot}}
      true -> {:ok, st}
    end
  end

  defp builds(inst) do
    case Mirror.mget(Mirror.mirror_table(inst), :builds) do
      {snap, at} -> {snap, at}
      _ -> {nil, nil}
    end
  end

  # v1 was the bare serializer (%{topic, io, server}); the scoped State needs a node restart
  @impl true
  def code_change(_old, st, _extra), do: {:ok, Polianka.Edge.TopicEdge.State.migrate(st)}

  @impl true
  def handle_continue(:recover, st), do: {:noreply, Boot.recover(st)}
  def handle_continue(:resume_boot, st), do: {:noreply, Boot.resume(st)}

  # every callback runs inside a telemetry span (SlowLog records any over 1 s, tagged by message)
  @impl true
  def handle_call(msg, from, st), do: span(:call, msg, fn -> do_call(msg, from, st) end)

  @impl true
  def handle_cast(msg, st), do: span(:cast, msg, fn -> Casts.cast(msg, st) end)

  @impl true
  def handle_info(msg, st), do: span(:info, msg, fn -> Infos.info(msg, st) end)

  defp do_call(:sync, _from, st), do: {:reply, :ok, st}
  defp do_call(:await_boot, from, st), do: Boot.await(st, from)

  defp do_call({:run, fun}, _from, st) do
    t0 = System.monotonic_time(:microsecond)
    r = attempt(fun)

    :telemetry.execute([:polianka, :edge, :topic_edge, :msg], %{us: System.monotonic_time(:microsecond) - t0}, %{
      topic: st.topic,
      tag: :run
    })

    {:reply, r, st}
  end

  # records lane B: a reconciler reads and writes the topic's state in its order
  defp do_call({:run_st, fun}, _from, st) do
    case attempt(fn -> fun.(st) end) do
      {:ok, {r, %{} = st2}} -> {:reply, {:ok, r}, st2}
      {:ok, other} -> {:reply, {:error, {:bad_return, other}}, st}
      e -> {:reply, e, st}
    end
  end

  defp do_call({:io, key, fun, deadline}, _from, st) do
    case Slow.run_io(st, key, fun, deadline) do
      {:started, st} -> {:reply, :ok, st}
      {:busy, st} -> {:reply, :busy, st}
    end
  end

  defp do_call(msg, from, st), do: Calls.call(msg, from, st)

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, why -> {:error, {kind, why}}
  end

  defp span(kind, msg, fun) do
    tag = msg_tag(kind, msg)

    :telemetry.span([:polianka, :edge, :runtime, :msg], %{kind: kind, tag: tag}, fn ->
      {fun.(), %{kind: kind, tag: tag}}
    end)
  end

  defp msg_tag(kind, {op, %{} = cmd}) when op in [:cmd, :cmd_async], do: "#{kind}:#{op}:#{Cmd.cmd_label(cmd)}"

  defp msg_tag(kind, msg) when is_tuple(msg) and tuple_size(msg) > 0 and is_atom(elem(msg, 0)),
    do: "#{kind}:#{elem(msg, 0)}"

  defp msg_tag(kind, msg) when is_atom(msg), do: "#{kind}:#{msg}"
  defp msg_tag(kind, _), do: "#{kind}:other"
end
