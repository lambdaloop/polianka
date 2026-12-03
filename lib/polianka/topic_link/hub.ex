defmodule Polianka.TopicLink.Hub do
  @moduledoc """
  The hub end of the topic link (`/ws/topic`): one process that knows which topic nodes are connected, applies
  their events to the replica, hands out the inbox and keeps the answers.

  A connection is a process (the socket) that calls `register/4` with the decoded `hello` and then casts the
  node's frames in (`events/5`, `status/3`, `cmd_result/5`). The hub replies by sending that process
  `{:topic_push, frame}`; it monitors it and moves the topic to `down` (with its home and the time) when it dies.

  Rules (the logic itself lives in `Replica`, `Catalog` and `Inbox`):

  - `hello` is checked in this order: proto version (`nack proto`), owner row (`Catalog.reconcile/4`:
    `not_home`, `stale_owner`), then the single home rule: a second normal connection for a topic from the same
    home with a node epoch at or above the old one replaces it (the old process gets `:superseded`), a lower
    epoch is `stale_owner`.
  - a `smoke` hello is read-only: no commands are sent, events are acked at the hub's current position and applied
    to nothing, it does not count as online and never replaces a normal connection.
  - `welcome` carries `acked_seq` (the replica position, the node resends from there) and, for a normal
    connection, is followed by a `cmds` frame with every command still pending, in the order they were queued.
  """
  use GenServer

  alias Polianka.TopicLink.{Catalog, Inbox, Proto, Replica}

  @call_timeout 15_000

  # --- API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "A node says hello. `{:ok, frames}` to push, or `{:nack, reason, text}`."
  def register(hub \\ __MODULE__, topic, pid, hello),
    do: GenServer.call(hub, {:register, topic, pid, hello}, @call_timeout)

  @doc "Apply an `events` frame from `pid`; replies with an `ack` push."
  def events(hub \\ __MODULE__, topic, pid, from_seq, events),
    do: GenServer.cast(hub, {:events, topic, pid, from_seq, events})

  @doc "The latest `status` frame of the node (a map, optional `head_seq`)."
  def status(hub \\ __MODULE__, topic, pid, status), do: GenServer.cast(hub, {:status, topic, pid, status})

  @doc "A node's `topic_register` frame: acknowledged by id, the topic's events arrive through `events/5`."
  def topic_register(hub \\ __MODULE__, topic, pid, id), do: GenServer.cast(hub, {:topic_register, topic, pid, id})

  @doc "The node's answer to a command."
  def cmd_result(hub \\ __MODULE__, topic, pid, cmd_id, {status, result}),
    do: GenServer.cast(hub, {:cmd_result, topic, pid, cmd_id, status, result})

  @doc "Queue `cmd` for the node of `topic` under `idem_key` and push it when the node is online."
  def enqueue(hub \\ __MODULE__, topic, idem_key, cmd, ttl_ms \\ 600_000),
    do: GenServer.call(hub, {:enqueue, topic, idem_key, cmd, ttl_ms}, @call_timeout)

  @doc "The inbox record of a command (`nil` when unknown)."
  def command_status(hub \\ __MODULE__, topic, idem_key),
    do: GenServer.call(hub, {:command_status, topic, idem_key}, @call_timeout)

  @doc "Every topic the link knows: `%{topic => %{up, since, home, node_epoch, schema_version, behind}}`."
  def links(hub \\ __MODULE__), do: GenServer.call(hub, :links, @call_timeout)

  @doc "One topic of `links/1`, or `nil`."
  def link(hub \\ __MODULE__, topic), do: Map.get(links(hub), topic)

  @doc "The hub froze: inbox deadlines stand still."
  def pause(hub \\ __MODULE__), do: GenServer.call(hub, :pause, @call_timeout)

  @doc "The hub unfroze: inbox deadlines run again, extended by the frozen time."
  def resume(hub \\ __MODULE__), do: GenServer.call(hub, :resume, @call_timeout)

  # --- server

  @impl true
  def init(opts), do: {:ok, %{store: opts[:store] || Polianka.EventStore, conns: %{}, down: %{}, smokes: %{}}}

  @impl true
  def handle_call({:register, topic, pid, h}, _from, st) do
    case admit(st, topic, h) do
      {:nack, _, _} = n ->
        {:reply, n, st}

      :ok ->
        {reply, st} = attach(st, topic, pid, h)
        {:reply, reply, st}
    end
  end

  def handle_call({:enqueue, topic, key, cmd, ttl}, _from, st) do
    case Inbox.enqueue(st.store, topic, key, cmd, ttl) do
      {:ok, "pending"} = ok ->
        push_cmds(st, topic)
        {:reply, ok, st}

      other ->
        {:reply, other, st}
    end
  end

  def handle_call({:command_status, topic, key}, _from, st), do: {:reply, Inbox.status(st.store, topic, key), st}

  def handle_call(:links, _from, st), do: {:reply, link_view(st), st}
  def handle_call(:pause, _from, st), do: {:reply, Inbox.pause(st.store), st}
  def handle_call(:resume, _from, st), do: {:reply, Inbox.resume(st.store), st}

  @impl true
  def handle_cast({:events, topic, pid, from_seq, evs}, st) do
    cond do
      smoke?(st, topic, pid) -> push(pid, Proto.ack(position(st, topic)))
      home?(st, topic, pid) -> apply_events(st, topic, pid, from_seq, evs)
      true -> :ok
    end

    {:noreply, st}
  end

  def handle_cast({:topic_register, topic, pid, id}, st) do
    if home?(st, topic, pid), do: push(pid, Proto.ack(position(st, topic), [id]))
    {:noreply, st}
  end

  def handle_cast({:status, topic, pid, status}, st) do
    {:noreply, if(home?(st, topic, pid), do: put_in(st.conns[topic].status, status), else: st)}
  end

  def handle_cast({:cmd_result, topic, pid, id, status, result}, st) do
    if home?(st, topic, pid) do
      Inbox.result(st.store, topic, id, status, result)
      push(pid, Proto.ack(position(st, topic), ["res:" <> id]))
    end

    {:noreply, st}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _why}, st) do
    case Enum.find(st.conns, fn {_t, c} -> c.ref == ref end) do
      {topic, c} ->
        {:noreply,
         %{st | conns: Map.delete(st.conns, topic), down: Map.put(st.down, topic, %{since: now(), home: c.home})}}

      nil ->
        {:noreply, %{st | smokes: Map.reject(st.smokes, fn {_t, m} -> m.ref == ref end)}}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  # --- hello

  defp admit(st, topic, h) do
    last = position(st, topic)

    cond do
      not Proto.supported?(h["proto"]) -> {:nack, "proto", "update: rerun pjcode"}
      not is_integer(last) -> {:nack, "unsupported", "the hub could not read the topic"}
      true -> verdict(st, topic, h, last)
    end
  end

  defp verdict(st, topic, h, last) do
    with :accept <- Catalog.reconcile(st.store, topic, h, last), do: single_home(st, topic, h)
  end

  defp single_home(st, topic, %{"mode" => "normal", "node_epoch" => new}) do
    case st.conns[topic] do
      %{node_epoch: old} when is_integer(old) and is_integer(new) and new < old ->
        {:nack, "stale_owner", "a newer node of this topic is connected"}

      _ ->
        :ok
    end
  end

  defp single_home(_st, _topic, _smoke), do: :ok

  defp attach(st, topic, pid, %{"mode" => "smoke"} = h) do
    pos = position(st, topic)
    ref = Process.monitor(pid)
    st = put_in(st.smokes[pid_key(pid)], %{ref: ref, topic: topic, home: h["home"]})
    {{:ok, [Proto.welcome(topic, welcome(st, topic, pos))]}, st}
  end

  defp attach(st, topic, pid, h) do
    with %{pid: old, ref: ref} <- st.conns[topic] do
      Process.demonitor(ref, [:flush])
      if old != pid, do: send(old, :superseded)
    end

    pos = position(st, topic)
    ref = Process.monitor(pid)

    conn = %{
      pid: pid,
      ref: ref,
      home: h["home"],
      node_epoch: h["node_epoch"],
      schema_version: h["schema_version"],
      since: now(),
      status: %{}
    }

    st = %{st | conns: Map.put(st.conns, topic, conn), down: Map.delete(st.down, topic)}
    {{:ok, [Proto.welcome(topic, welcome(st, topic, pos)) | cmds_frames(st, topic)]}, st}
  end

  defp welcome(st, topic, pos) do
    %{"acked_seq" => pos, "catalog_version" => 0, "owner" => Catalog.get(st.store, topic)["owner"]}
  end

  # --- events and commands

  defp apply_events(st, topic, pid, from_seq, evs) do
    case Replica.apply(st.store, topic, evs) do
      {:ok, pos, _n} -> push(pid, Proto.ack(pos))
      {:gap, pos} -> push(pid, Proto.ack(pos))
      {:error, reason} -> push(pid, Proto.nack("unsupported", "events refused: #{inspect(reason)} (from #{from_seq})"))
    end
  end

  defp push_cmds(st, topic) do
    with %{pid: pid} <- st.conns[topic],
         [_ | _] = frames <- cmds_frames(st, topic),
         do: Enum.each(frames, &push(pid, &1))
  end

  defp cmds_frames(st, topic) do
    case Inbox.pending(st.store, topic) do
      [] ->
        []

      recs ->
        items =
          Enum.map(
            recs,
            &%{"id" => &1["id"], "cmd" => &1["cmd"], "expires_at" => Inbox.wall_ms(st.store, &1["expires_at"])}
          )

        [Proto.cmds(items)]
    end
  end

  # --- views

  defp link_view(st) do
    up = Map.new(st.conns, fn {t, c} -> {t, view(st, t, c, true)} end)
    down = Map.new(st.down, fn {t, d} -> {t, %{up: false, since: d.since, home: d.home, behind: nil}} end)
    Map.merge(down, up)
  end

  defp view(st, topic, c, up) do
    head = c.status["head_seq"]
    pos = position(st, topic)

    %{
      up: up,
      since: c.since,
      home: c.home,
      node_epoch: c.node_epoch,
      schema_version: c.schema_version,
      behind: if(is_integer(head) and is_integer(pos), do: max(head - pos, 0))
    }
  end

  defp smoke?(st, _topic, pid), do: Map.has_key?(st.smokes, pid_key(pid))
  defp home?(st, topic, pid), do: match?(%{pid: ^pid}, st.conns[topic])
  defp position(st, topic), do: Replica.position(st.store, topic)
  defp push(pid, frame), do: send(pid, {:topic_push, frame})
  defp pid_key(pid), do: :erlang.pid_to_list(pid)
  defp now, do: System.os_time(:millisecond)
end
