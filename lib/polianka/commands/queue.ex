defmodule Polianka.Commands.Queue do
  @moduledoc """
  The per-topic dispatch queue of the command log (step 06), one supervised process per
  topic under `Polianka.Commands.QueueSup`.

  `submit/2` takes `%{id, cmd, frame, send, reply_to}`: `send` is a 0-arity fun making one attempt (`{:ok, reply}` or
  `{:error, err}`), the answer goes to `reply_to` as the topic server's `{:cmd_result, nil, frame}` cast.
  Commands for one node go out one at a time and in order, steer before follow_up (`Retry.order/1`); different nodes
  run in parallel. A transient error waits `Retry.backoff_ms/1` and tries again, a poison command is dead after
  five attempts and the next one goes. A command past its deadline is expired by `sweep/1` (also run every
  `:sweep_ms`). Submitting an id already queued or running does nothing, so the topic server can hand over
  every open command again after a restart.
  """
  use GenServer, restart: :temporary
  require Logger
  alias Polianka.Commands.{Dispatch, Held, Retry}

  @idle_ms 60_000

  def sup, do: Polianka.Commands.QueueSup

  @doc """
  Queue an item; `:no_supervisor` when the queue supervisor is not running (the caller then retries inline).
  A call, not a cast: a queue that idles out (or hands over to its cell) between the lookup and the message ends the
  call with an exit, and the item goes to a fresh queue instead of being lost. Submitting twice is harmless (the
  queue knows an item by its id).
  """
  def submit(topic, item), do: submit(topic, item, 5)

  defp submit(topic, item, tries) do
    with pid when is_pid(pid) <- ensure(topic) do
      try do
        GenServer.call(pid, {:submit, item}, 5_000)
      catch
        # a queue stopped under us: look the queue up again (starts a new one)
        :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] and tries > 1 ->
          await_gone(topic, pid)
          submit(topic, item, tries - 1)

        :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
          :no_supervisor

        # busy, not gone: the item may still arrive, and a repeat is harmless
        :exit, _ ->
          GenServer.cast(pid, {:submit, item})
      end
    end
  end

  @doc "The target of `node`'s parked (held) commands is live again: they go out now, wakes merged into one."
  def release(topic, node), do: with(pid when is_pid(pid) <- whereis(topic), do: GenServer.cast(pid, {:release, node}))

  @doc "Expire queued items past their deadline now."
  def sweep(topic), do: with(pid when is_pid(pid) <- whereis(topic), do: GenServer.call(pid, :sweep, 5_000))

  @doc "Items waiting or running, for tests and health."
  def snapshot(topic) do
    case whereis(topic) do
      pid when is_pid(pid) -> GenServer.call(pid, :snapshot, 5_000)
      _ -> []
    end
  end

  def whereis(topic) do
    case Registry.lookup(Polianka.Registry, {:cmd_queue, topic}) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  # the registry drops a dead queue a moment after it exits: wait (at most 200 ms) until the lookup no longer finds it
  defp await_gone(topic, pid, left \\ 10) do
    if left > 0 and whereis(topic) == pid do
      receive do
      after
        20 -> await_gone(topic, pid, left - 1)
      end
    end

    :ok
  end

  defp ensure(topic) do
    cond do
      pid = whereis(topic) -> pid
      Process.whereis(sup()) == nil -> :no_supervisor
      true -> start(topic)
    end
  end

  defp start(topic) do
    case DynamicSupervisor.start_child(sup(), {__MODULE__, topic}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      _ -> :no_supervisor
    end
  end

  # `{topic, :cell}`: a child of `Topic.Cell` (lives and dies with the cell, no self-stop when idle).
  # A standalone queue of the topic (started by a submit before the cell came up) hands its items over and stops,
  # so the cell can start: without this the cell's start failed with `already_started` and the topic never came up.
  def start_link({topic, :cell}) do
    case take_over(topic) do
      :cell ->
        {:error, {:already_started, whereis(topic)}}

      adopted ->
        GenServer.start_link(__MODULE__, {topic, true, adopted},
          name: {:via, Registry, {Polianka.Registry, {:cmd_queue, topic}}}
        )
    end
  end

  def start_link(topic), do: do_start(topic, false)

  defp do_start(topic, cell?) do
    GenServer.start_link(__MODULE__, {topic, cell?}, name: {:via, Registry, {Polianka.Registry, {:cmd_queue, topic}}})
  end

  defp take_over(topic) do
    case whereis(topic) do
      nil ->
        nil

      pid ->
        ref = Process.monitor(pid)

        st =
          try do
            GenServer.call(pid, :handover, 5_000)
          catch
            :exit, _ -> nil
          end

        if st == :cell do
          Process.demonitor(ref, [:flush])
          # another cell of this topic is live: fail like before so its start path finds the running one
          :cell
        else
          receive do
            {:DOWN, ^ref, :process, _, _} -> :ok
          after
            5_000 -> Process.exit(pid, :kill)
          end

          st
        end
    end
  end

  @doc false
  def cell_spec(topic),
    do: Supervisor.child_spec({__MODULE__, {topic, :cell}}, id: {:cmd_queue, topic}, restart: :permanent)

  @vsn 3

  defmodule State do
    @moduledoc false
    # vsn 3: struct (vsn 2 was a plain map with the same keys; vsn 1 had no released/done)
    @enforce_keys [:topic]
    defstruct [:topic, :timer, items: [], running: %{}, cell: false, released: %{}, done: %{}]
  end

  @impl true
  def init({topic, cell?}) do
    Process.send_after(self(), :sweep, Polianka.Config.get(:cmd_sweep_ms))
    {:ok, %State{topic: topic, cell: cell?}}
  end

  # adopted items keep their attempts and deadlines; running sends were cut short by the handover and go again
  def init({topic, cell?, nil}), do: init({topic, cell?})

  def init({topic, cell?, %State{} = old}) do
    {:ok, st} = init({topic, cell?})
    rerun = for {_, {_, i}} <- old.running, do: i |> Map.delete(:task) |> Map.put(:next_at, now())
    {:ok, pump(%{st | items: old.items ++ rerun, released: old.released, done: old.done})}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  # the cast form stays for one release: a caller on the old code still casts
  @impl true
  def handle_cast({:submit, item}, st), do: {:noreply, submit_item(st, item)}

  def handle_cast({:release, node}, st), do: {:noreply, pump(Held.release(st, node, now()))}

  @impl true
  def handle_call({:submit, item}, _from, st), do: {:reply, :ok, submit_item(st, item)}

  def handle_call(:sweep, _from, st), do: {:reply, :ok, pump(expire(st))}

  # the topic's cell is starting its own queue: give it everything and stop (in-flight tasks are killed, see init/1).
  # Only a standalone queue hands over: a cell's queue belongs to a live cell, and taking it would kill that cell.
  def handle_call(:handover, _from, %{cell: true} = st), do: {:reply, :cell, st}

  def handle_call(:handover, _from, st) do
    # the new queue sends them again: an attempt left running would go out twice
    for {_, {ref, i}} <- st.running do
      Process.demonitor(ref, [:flush])
      if is_pid(i[:task]), do: Task.Supervisor.terminate_child(Polianka.Tasks, i.task)
    end

    {:stop, :normal, migrate(st), st}
  end

  def handle_call(:snapshot, _from, st),
    do:
      {:reply, Enum.map(st.items, &waiting_entry/1) ++ Enum.map(st.running, fn {_, {_, i}} -> running_entry(i) end), st}

  @impl true
  def handle_info(:sweep, st) do
    Process.send_after(self(), :sweep, Polianka.Config.get(:cmd_sweep_ms))
    {:noreply, pump(expire(st))}
  end

  def handle_info(:due, st), do: {:noreply, pump(%{st | timer: nil})}
  def handle_info(:idle, %{cell: false, items: [], running: r} = st) when map_size(r) == 0, do: {:stop, :normal, st}
  def handle_info(:idle, st), do: {:noreply, st}

  def handle_info({:attempt_timeout, ref, pid}, st) do
    if Enum.any?(st.running, fn {_, {r, _}} -> r == ref end) do
      # the task may have answered just before the timer fired: its reply is already in our mailbox, and
      # treating a delivered send as timed out would retry it (the command would be sent twice)
      receive do
        {^ref, outcome} ->
          Process.demonitor(ref, [:flush])
          {:noreply, finished(st, ref, outcome)}
      after
        0 ->
          where = where_stuck(pid)
          Task.Supervisor.terminate_child(Polianka.Tasks, pid)
          Process.demonitor(ref, [:flush])
          Logger.warning("command queue: a send hung and was killed, it was in #{where}")
          {:noreply, finished(st, ref, {:error, "send_timeout in " <> where})}
      end
    else
      {:noreply, st}
    end
  end

  def handle_info({ref, outcome}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(st, ref, outcome)}
  end

  def handle_info({:DOWN, ref, :process, _, why}, st),
    do: {:noreply, finished(st, ref, {:error, "native_crash: " <> Exception.format_exit(why)})}

  def handle_info(_, st), do: {:noreply, st}

  # one running send as the snapshot shows it: how long it has run and where its task is now
  # the last error is any term (`{:down, :noproc}`): shown as text, so the entry can go into an event
  defp waiting_entry(i) do
    e = Map.take(i, [:id, :attempts, :last_error, :held])

    if is_nil(e[:last_error]) or is_binary(e[:last_error]),
      do: e,
      else: %{e | last_error: inspect(e.last_error, limit: 5)}
  end

  # the last error is any term (`{:down, :noproc}`): shown as text, so the entry can go into an event
  defp waiting_entry(i) do
    e = Map.take(i, [:id, :attempts, :last_error, :held])

    if is_nil(e[:last_error]) or is_binary(e[:last_error]),
      do: e,
      else: %{e | last_error: inspect(e.last_error, limit: 5)}
  end

  defp running_entry(i) do
    %{id: i.id, attempts: i.attempts, running: true, running_ms: now() - i.started, stack: where_stuck(i[:task])}
  end

  # the top frames of a send task's stack, so a hung send says where it hangs
  defp where_stuck(pid) when is_pid(pid) do
    case Process.info(pid, :current_stacktrace) do
      {_, frames} -> frames |> Enum.take(4) |> Enum.map_join(" < ", &Exception.format_stacktrace_entry/1)
      _ -> "a task that already ended"
    end
  end

  defp where_stuck(_), do: "no task"

  defp submit_item(st, item) do
    cond do
      item[:redrive] && is_nil(st.done[item.id]) -> redrive(st, item)
      known?(st, item.id) -> retarget(st, item)
      done = st.done[item.id] -> answer(st, item, elem(done, 1))
      true -> pump(%{st | items: st.items ++ [fresh(item)]})
    end
  end

  defp known?(st, id),
    do: Enum.any?(st.items, &(id in Held.ids(&1))) or Enum.any?(st.running, fn {_, {_, i}} -> id in Held.ids(i) end)

  # the topic found the answer still waiting past its stall mark: whatever this queue holds for the id (a waiting
  # item or a send that hangs) is dropped and the command goes out again at once. The edge dedupes by the id.
  defp redrive(st, item) do
    id = item.id
    {mine, running} = Enum.split_with(st.running, fn {_, {_, i}} -> id in Held.ids(i) end)

    for {_, {ref, i}} <- mine do
      Process.demonitor(ref, [:flush])
      if is_pid(i[:task]), do: Task.Supervisor.terminate_child(Polianka.Tasks, i.task)
    end

    items = Enum.reject(st.items, &(id in Held.ids(&1)))
    Logger.warning("command queue: #{id} is sent again, its first send was still held (#{length(mine)} running)")
    pump(%{st | items: items ++ [fresh(Map.delete(item, :redrive))], running: Map.new(running)})
  end

  # a restarted topic server hands over the ids it still has open: the answer now goes to the new server
  defp retarget(st, %{id: id, reply_to: to}) do
    move = fn i -> if id in Held.ids(i), do: Held.retarget(i, id, to), else: i end
    %{st | items: Enum.map(st.items, move), running: Map.new(st.running, fn {n, {r, i}} -> {n, {r, move.(i)}} end)}
  end

  defp fresh(item),
    do:
      Map.merge(item, %{
        attempts: 0,
        next_at: now(),
        born: now(),
        last_error: nil,
        age_ms: age(item.cmd["retried_at"] || item.cmd["created_at"]),
        submitted_ms: item[:submitted_ms] || wall(),
        received_ms: wall()
      })

  defp age(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> max(0, DateTime.diff(DateTime.utc_now(), t, :millisecond))
      _ -> 0
    end
  end

  defp age(_), do: 0

  # an item behind a busy node is marked with the first command it waited for (kept after that command ends)
  defp mark_blocked(st, []), do: st

  defp mark_blocked(st, busy) do
    items =
      Enum.map(st.items, fn i ->
        n = node_of(i)

        if n in busy and is_nil(i[:blocked_by]) do
          {_, r} = st.running[n]
          Map.put(i, :blocked_by, %{"op" => r.cmd["op"], "id" => r.id})
        else
          i
        end
      end)

    %{st | items: items}
  end

  # how long the item waited before its first send, what it waited behind, and how many attempts it took
  defp timing(i) do
    %{
      "queued_ms" => (i[:launched] || now()) - i.born,
      "settled_ms" => now() - i.born,
      "attempts" => i.attempts,
      "last_error" => if(i.last_error, do: inspect(i.last_error, limit: 5)),
      "blocked_by" => i[:blocked_by],
      "submitted_ms" => i[:submitted_ms],
      "received_ms" => i[:received_ms],
      "launched_ms" => i[:launched_ms]
    }
  end

  @slow_queue_ms 5_000

  defp note_slow(i, %{"queued_ms" => queued} = timing) when queued >= @slow_queue_ms do
    blocked = timing["blocked_by"] || %{}

    Polianka.SlowLog.note(:queue_wait, queued, %{
      "node" => node_of(i),
      "op" => i.cmd["op"],
      "attempts" => i.attempts,
      "blocked_op" => blocked["op"],
      "blocked_id" => blocked["id"],
      "last_error" => timing["last_error"]
    })
  end

  defp note_slow(_, _), do: :ok
  defp now, do: System.monotonic_time(:millisecond)
  defp wall, do: System.os_time(:millisecond)
  # an answer has its own `:lane`, so a hung send to its node cannot hold it back
  defp node_of(i), do: Map.get(i, :lane) || i.cmd["node"] || :none

  # start the head command of every idle node whose time has come
  defp pump(st) do
    t = now()
    busy = Map.keys(st.running)
    st = mark_blocked(st, busy)

    heads =
      st.items
      |> Enum.reject(&Held.parked?/1)
      |> Retry.order_by(& &1.cmd)
      |> Enum.uniq_by(&node_of/1)
      |> Enum.reject(&(node_of(&1) in busy))

    {go, wait} = Enum.split_with(heads, &(&1.next_at <= t))
    st = Enum.reduce(go, st, &launch(&2, &1))
    st = arm(st, wait, t)
    if st.items == [] and st.running == %{}, do: Process.send_after(self(), :idle, @idle_ms)
    st
  end

  defp launch(st, i) do
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> Dispatch.edge_answer(run_send(i.send), i.frame) end)
    # an item may bound one attempt (`attempt_ms`): a hung send is killed and counts as a transient `send_timeout`
    if ms = Map.get(i, :attempt_ms), do: Process.send_after(self(), {:attempt_timeout, task.ref, task.pid}, ms)

    %{
      st
      | items: Enum.reject(st.items, &(&1.id == i.id)),
        running:
          Map.put(
            st.running,
            node_of(i),
            {task.ref,
             Map.merge(i, %{
               attempts: i.attempts + 1,
               started: now(),
               task: task.pid,
               launched: i[:launched] || now(),
               launched_ms: i[:launched_ms] || wall()
             })}
          )
    }
  end

  # a send is a fun, or {m, f, a}: a fun held by a long-lived queue breaks (badfun) once its module was reloaded twice
  defp run_send(f) when is_function(f, 0), do: f.()
  defp run_send({m, f, a}), do: apply(m, f, a)

  defp arm(%{timer: nil} = st, [_ | _] = wait, t) do
    ms = wait |> Enum.map(& &1.next_at) |> Enum.min() |> Kernel.-(t) |> max(1)
    %{st | timer: Process.send_after(self(), :due, ms)}
  end

  defp arm(st, _, _), do: st

  defp finished(st, ref, outcome) do
    case Enum.find(st.running, fn {_, {r, _}} -> r == ref end) do
      nil ->
        st

      {node, {_, i}} ->
        st = %{st | running: Map.delete(st.running, node)}
        pump(settle(st, i, outcome))
    end
  end

  defp settle(st, i, {:ok, reply}), do: report(st, i, {:ok, reply})

  defp settle(st, i, {:error, :held}), do: Held.park(st, i, now())

  defp settle(st, i, {:error, err}) do
    case decide(err, i) do
      {:retry, ms} -> %{st | items: [%{i | next_at: now() + ms, last_error: err} | st.items]}
      kind -> report(st, i, {:error, kind, err, i.attempts})
    end
  end

  # a `patient` item (a message for a session) keeps retrying until its own deadline, not five attempts
  defp decide(err, i) do
    attempts = if i[:patient], do: min(i.attempts, Retry.max_attempts() - 1), else: i.attempts
    Retry.decide(err, attempts, now() - i.born + i.age_ms, i.cmd["op"], i[:deadline_ms])
  end

  defp expire(st) do
    {dead, live} =
      Enum.split_with(st.items, &(now() - &1.born + &1.age_ms >= (&1[:deadline_ms] || Retry.deadline_ms(&1.cmd["op"]))))

    Enum.reduce(dead, %{st | items: live}, fn i, acc ->
      report(acc, i, {:error, :expired, i.last_error || "not sent in time", i.attempts})
    end)
  end

  # an item with `on_done` (a message for a session) is answered by calling it, not by a topic server cast
  defp report(st, %{on_done: f} = i, outcome) when is_function(f, 1) do
    try do
      f.(Dispatch.to_result(i.frame, outcome))
    catch
      _, _ -> :ok
    end

    st
  end

  # a merged item answers each of its members under the member's own id; `keep` items are remembered for a resubmit
  defp report(st, i, outcome) do
    timing = timing(i)
    note_slow(i, timing)
    result = Map.put(Dispatch.to_result(i.frame, outcome), "timing", timing)
    for m <- Held.members(i), do: answer(st, m, result)
    if Map.get(i, :keep), do: Held.remember(st, Held.ids(i), result), else: st
  end

  defp answer(st, %{reply_to: to, id: id}, result) do
    GenServer.cast(to, {:cmd_result, nil, Map.put(result, "id", id)})
    st
  end
end
