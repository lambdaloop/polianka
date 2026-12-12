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
  - a frame of events that does not fit the replica is handled by `heal/5` when the hub's copy diverged from the
    node's log (an id at a seq the hub already holds is not the node's): the hub's events from there are moved to the
    hidden topic `_stray:<topic>`, the node is re-welcomed (`resync`) with the position below them and is sent the
    strays (and a visible note) as events of its own through the `append` frame. Any other refusal is a `nack`
    `unsupported`, remembered in `links/1` as `refused`.
  - `forward/4` is how the rest of the hub writes into a node-owned topic (`Polianka.TopicLink.Forward`): the events
    go to the node in an `append` frame and the node's `appended` answer returns the seqs.
  - `welcome` carries `acked_seq` (the replica position, the node resends from there) and, for a normal
    connection, is followed by a `cmds` frame with every command still pending, in the order they were queued.
  """
  use GenServer

  alias Polianka.EventStore
  alias Polianka.Records.Message
  alias Polianka.TopicLink.{Catalog, Forward, HomeRec, Inbox, Proto, RecordsLink, Replica}

  require Logger

  @call_timeout 15_000

  # vsn 2: `fwd`, `refused` and `healed` in the state, `caps` in every conn
  @vsn 2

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

  @doc "The node's answer (`appended`) to an `append` frame it was sent."
  def appended(hub \\ __MODULE__, topic, pid, id, frame), do: GenServer.cast(hub, {:appended, topic, pid, id, frame})

  @doc """
  Have the node of `topic` append `events` (hub -> node `append` frame). `{:ok, seqs}` (a seq is `nil` for an event
  the node already had), `{:error, reason}`, or `:no_cap` for a node that does not know the frame.
  """
  def forward(hub \\ __MODULE__, topic, events, timeout \\ 10_000) do
    GenServer.call(hub, {:forward, topic, events, timeout}, timeout + 1_000)
  catch
    :exit, reason -> {:error, {:topic_node_down, "the topic link is not available: #{inspect(reason)}"}}
  end

  @doc """
  Ask the node of `topic` a question (`ask` frame, cap `ask`; `Polianka.TopicLink.CopyCheck`): `{:ok, map}`,
  `{:error, reason}`, or `:no_cap` for a node that does not know the frame.
  """
  def ask(hub \\ __MODULE__, topic, q, args, timeout \\ 30_000) do
    GenServer.call(hub, {:ask, topic, q, args, timeout}, timeout + 1_000)
  catch
    :exit, reason -> {:error, {:topic_node_down, "the topic link is not available: #{inspect(reason)}"}}
  end

  @doc "The node's `answer` to an `ask` frame it was sent."
  def answered(hub \\ __MODULE__, topic, pid, frame), do: GenServer.cast(hub, {:answered, topic, pid, frame})

  @doc "The node asks (`records_since`, `records_see`): answered from the hub store, off the hub process."
  def asked(hub \\ __MODULE__, topic, pid, frame), do: GenServer.cast(hub, {:asked, topic, pid, frame})

  @doc """
  Operator repair: the hub's copy of `topic` holds events at and above `from_seq` that are not the node's. They move to
  `_stray:<topic>`, the node resumes from below them and gets them back as its own events, plus a visible note
  (the same repair a conflicting `events` frame triggers). `{:error, :node_down}` when the node is not linked.
  """
  def heal_from(hub \\ __MODULE__, topic, from_seq) when is_integer(from_seq) and from_seq > 0,
    do: GenServer.call(hub, {:heal_from, topic, from_seq}, @call_timeout)

  @doc """
  Copy repair (`Polianka.TopicLink.CopyCheck`): fill holes of the hub copy of `topic` with the node's own `events`
  (fetched by `copy_rows`), each at its seq, through the copy's owner. Idempotent by seq (`Replica.fill/3`).
  `{:ok, filled_seqs, not_filled_events}` or `{:error, reason}`; a timeout means the store is busy.
  """
  def fill(hub \\ __MODULE__, topic, events, timeout \\ 60_000) when is_list(events) do
    GenServer.call(hub, {:fill, topic, events, timeout}, timeout + 1_000)
  catch
    :exit, reason -> {:error, {:busy, inspect(reason)}}
  end

  @doc "The `hello` caps the node of `topic` last linked with during this hub run (`nil` when never)."
  def known_caps(topic), do: :persistent_term.get({__MODULE__, :caps, topic}, nil)

  @doc false
  def remember_caps(topic, caps) do
    if known_caps(topic) != caps, do: :persistent_term.put({__MODULE__, :caps, topic}, caps)
    :ok
  end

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
  def init(opts) do
    ensure_table()

    {:ok,
     %{
       store: opts[:store] || Polianka.EventStore,
       conns: %{},
       down: %{},
       smokes: %{},
       fwd: %{},
       refused: %{},
       healed: %{}
     }}
  end

  # a hot load keeps the running hub: its state gains the new keys, and a conn that predates `caps` has none (its node
  # cannot take an `append` frame, so the guard writes as before until that node restarts)
  @impl true
  def code_change(_old, st, _extra) do
    ensure_table()

    st =
      st
      |> Map.put_new(:fwd, %{})
      |> Map.put_new(:refused, %{})
      |> Map.put_new(:healed, %{})
      |> Map.update!(:conns, fn conns -> Map.new(conns, fn {t, c} -> {t, Map.put_new(c, :caps, [])} end) end)

    {:ok, st}
  end

  # the owner cache of the core store's append guard (`Forward`) lives and dies with the hub
  defp ensure_table do
    if :ets.whereis(Forward.table()) == :undefined,
      do: :ets.new(Forward.table(), [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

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

  def handle_call({:forward, topic, events, timeout}, from, st), do: forward(st, topic, events, timeout, from)

  def handle_call({:ask, topic, q, args, timeout}, from, st),
    do: ask_node(st, topic, Proto.ask("", q, args), timeout, from)

  def handle_call({:heal_from, topic, seq}, _from, st) do
    case st.conns[topic] do
      %{pid: pid} -> {:reply, :ok, heal(st, topic, pid, seq)}
      nil -> {:reply, {:error, :node_down}, st}
    end
  end

  # the write runs in a task (no store IO in this callback) and replies itself; seqs at or above the position are
  # left to the link, so a fill never races an `events` frame or a heal (`Replica.fill/3`)
  def handle_call({:fill, topic, evs, timeout}, from, st) do
    store = st.store

    Task.Supervisor.start_child(
      Polianka.Tasks,
      fn ->
        reply = Replica.fill(store, topic, evs)
        Logger.info("topic link #{topic}: copy fill #{inspect(reply, limit: 5)}")
        GenServer.reply(from, reply)
      end,
      shutdown: timeout
    )

    {:noreply, st}
  end

  def handle_call({:command_status, topic, key}, _from, st), do: {:reply, Inbox.status(st.store, topic, key), st}

  def handle_call(:links, _from, st), do: {:reply, link_view(st), st}
  def handle_call(:pause, _from, st), do: {:reply, Inbox.pause(st.store), st}
  def handle_call(:resume, _from, st), do: {:reply, Inbox.resume(st.store), st}

  @impl true
  def handle_cast({:events, topic, pid, from_seq, evs}, st) do
    cond do
      smoke?(st, topic, pid) ->
        push(pid, Proto.ack(position(st, topic)))
        st

      home?(st, topic, pid) ->
        apply_events(st, topic, pid, from_seq, evs)

      true ->
        st
    end
    |> then(&{:noreply, &1})
  end

  def handle_cast({:topic_register, topic, pid, id}, st) do
    if home?(st, topic, pid), do: push(pid, Proto.ack(position(st, topic), [id]))
    {:noreply, st}
  end

  def handle_cast({:appended, topic, pid, id, frame}, st) do
    case Map.pop(st.fwd, id) do
      {%{topic: ^topic, pid: ^pid} = f, fwd} ->
        Process.cancel_timer(f.timer)
        if f.from, do: GenServer.reply(f.from, appended_result(frame))
        {:noreply, %{st | fwd: fwd}}

      _ ->
        {:noreply, st}
    end
  end

  def handle_cast({:answered, topic, pid, %{"id" => id} = frame}, st) do
    case Map.pop(st.fwd, id) do
      {%{topic: ^topic, pid: ^pid} = f, fwd} ->
        Process.cancel_timer(f.timer)
        if f.from, do: GenServer.reply(f.from, Proto.answer_result(frame))
        {:noreply, %{st | fwd: fwd}}

      _ ->
        {:noreply, st}
    end
  end

  def handle_cast({:asked, topic, pid, %{"id" => id, "q" => q} = f}, st) do
    if home?(st, topic, pid) do
      store = st.store

      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        push(pid, Proto.answer(id, serve_ask(store, topic, q, f["args"] || %{})))
      end)
    end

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
  def handle_info({:fwd_timeout, id}, st) do
    case Map.pop(st.fwd, id) do
      {%{from: from, topic: topic}, fwd} ->
        if from, do: GenServer.reply(from, {:error, {:topic_node_timeout, topic}})
        {:noreply, %{st | fwd: fwd}}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:strays, topic, pid, {seq, strays}}, st) do
    if match?(%{pid: ^pid}, st.conns[topic]) do
      Logger.error(
        "topic link #{topic}: the hub was ahead of the node: #{length(strays)} hub events from seq #{seq} moved"
      )

      st = send_events(st, topic, pid, strays ++ [heal_note(topic, seq, length(strays))])
      {:noreply, put_in(st.healed[topic], %{at: now(), from_seq: seq, moved: length(strays), position: seq - 1})}
    else
      {:noreply, st}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _why}, st) do
    case Enum.find(st.conns, fn {_t, c} -> c.ref == ref end) do
      {topic, c} ->
        st = fail_forwards(st, topic, c.pid)

        {:noreply,
         %{st | conns: Map.delete(st.conns, topic), down: Map.put(st.down, topic, %{since: now(), home: c.home})}}

      nil ->
        {:noreply, %{st | smokes: Map.reject(st.smokes, fn {_t, m} -> m.ref == ref end)}}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  # `hub_run` / `hub_run_status`: a topic node forwards a declared hub action (`Polianka.EdgeLink.HubRun`); the
  # args are the ToolReqFrame and the answer is the ToolResFrame. Everything else is a records question.
  defp serve_ask(_store, topic, q, args) when q in ["hub_run", "hub_run_status"],
    do: {:ok, Polianka.EdgeLink.HubRun.topic_res(topic, args)}

  # `view_cookie`: a topic node has no endpoint secret, so core mints the read-only cookie for the viewer it names
  defp serve_ask(_store, _topic, "view_cookie", args), do: PoliankaWeb.ViewOnly.mint_for_topic(args)

  defp serve_ask(store, topic, q, args), do: RecordsLink.serve(store, topic, q, args)

  # --- hello

  defp admit(st, topic, h) do
    last = position(st, topic)

    cond do
      not Proto.supported?(h["proto"]) -> {:nack, "proto", "update: rerun pjcode"}
      not is_integer(last) -> {:nack, "unsupported", "the hub could not read the topic"}
      true -> verdict(st, topic, h, last)
    end
  end

  # the topic_home records decide the home, then the single-owner check
  defp verdict(st, topic, h, last) do
    with :accept <- HomeRec.hello_verdict(st.store, topic, h, last), do: single_home(st, topic, h)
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
    st = supersede(st, topic, pid)
    {pos, ahead} = trim_ahead(st.store, topic, h, position(st, topic))

    st = %{
      st
      | conns: Map.put(st.conns, topic, new_conn(pid, h)),
        down: Map.delete(st.down, topic),
        refused: Map.delete(st.refused, topic)
    }

    st = put_in(st.conns[topic], Map.merge(st.conns[topic], %{welcome_pos: pos, node_head: h["head_seq"]}))
    if ahead, do: send(self(), {:strays, topic, pid, ahead})
    remember_caps(topic, List.wrap(h["caps"]))
    {{:ok, [Proto.welcome(topic, welcome(st, topic, pos)) | cmds_frames(st, topic)]}, st}
  end

  defp supersede(st, topic, pid) do
    case st.conns[topic] do
      %{pid: old, ref: ref} ->
        Process.demonitor(ref, [:flush])
        if old != pid, do: send(old, :superseded)
        fail_forwards(st, topic, old)

      nil ->
        st
    end
  end

  defp new_conn(pid, h) do
    %{
      pid: pid,
      ref: Process.monitor(pid),
      home: h["home"],
      node_epoch: h["node_epoch"],
      schema_version: h["schema_version"],
      caps: List.wrap(h["caps"]),
      since: now(),
      status: %{}
    }
  end

  # the hub writes into the node-owned topic through the node: one `append` frame, the answer comes as `appended`
  defp forward(st, topic, events, timeout, from) do
    case st.conns[topic] do
      %{pid: pid, caps: caps} ->
        if "append" in caps do
          id = "fwd_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
          push(pid, Proto.append(id, events))
          timer = Process.send_after(self(), {:fwd_timeout, id}, timeout)
          {:noreply, put_in(st.fwd[id], %{from: from, topic: topic, pid: pid, timer: timer})}
        else
          {:reply, :no_cap, st}
        end

      nil ->
        {:reply, {:error, {:topic_node_down, down_text(st, topic)}}, st}
    end
  end

  # a question to the node (`ask`), the answer comes as `answer`; shares the forward table (timeouts, node down)
  defp ask_node(st, topic, frame, timeout, from) do
    case st.conns[topic] do
      %{pid: pid, caps: caps} ->
        if "ask" in caps do
          id = "ask_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
          push(pid, %{frame | "id" => id})
          timer = Process.send_after(self(), {:fwd_timeout, id}, timeout)
          {:noreply, put_in(st.fwd[id], %{from: from, topic: topic, pid: pid, timer: timer})}
        else
          {:reply, :no_cap, st}
        end

      nil ->
        {:reply, {:error, {:topic_node_down, down_text(st, topic)}}, st}
    end
  end

  # the hub holds events above the node's head (it wrote them itself): the node would never be sent below its acked
  # seq, so they are moved out of the way now and handed back as the node's own events once the node is welcomed
  defp trim_ahead(store, topic, %{"mode" => "normal", "head_seq" => head}, pos)
       when is_integer(head) and is_integer(pos) and pos > head do
    case Replica.heal(store, topic, head + 1) do
      {:ok, strays} ->
        with server when is_pid(server) <- Polianka.Topic.whereis(topic), do: Process.exit(server, :kill)
        {Replica.position(store, topic), {head + 1, strays}}

      {:error, reason} ->
        Logger.error(
          "topic link #{topic}: the hub is ahead of the node (#{pos} > #{head}) and could not repair: #{inspect(reason)}"
        )

        {pos, nil}
    end
  end

  defp trim_ahead(_store, _topic, _h, pos), do: {pos, nil}

  defp welcome(st, topic, pos) do
    %{
      "acked_seq" => pos,
      "catalog_version" => 0,
      "owner" => Catalog.get(st.store, topic)["owner"],
      "live" => true,
      "blobs" => true,
      # node-to-hub questions (records pull/push) are answered: older nodes ignore the flag
      "ask" => true
    }
  end

  # --- events and commands

  defp apply_events(st, topic, pid, from_seq, evs) do
    case Replica.apply(st.store, topic, evs) do
      {:ok, pos, n} ->
        push(pid, Proto.ack(pos))
        if n > 0, do: %{st | refused: Map.delete(st.refused, topic)}, else: st

      {:gap, pos} ->
        # a frame skipped past the replica (one before it was lost): the node rewinds to `pos`, or the replica stalls
        Logger.warning("topic link #{topic}: events from seq #{from_seq} skip the replica at #{pos}, resend asked")
        push(pid, Proto.gap(pos))
        st

      {:error, {:diverged, seq}} ->
        meta = %{
          from_seq: from_seq,
          position: position(st, topic),
          welcome_pos: get_in(st.conns, [topic, :welcome_pos]),
          node_head: get_in(st.conns, [topic, :node_head])
        }

        Logger.warning(Replica.divergence_text(st.store, topic, evs, seq, meta))
        heal(st, topic, pid, seq)

      {:error, reason} ->
        refuse(st, topic, pid, "events refused: #{inspect(reason)} (from #{from_seq})")
    end
  end

  defp refuse(st, topic, pid, text) do
    Logger.error("topic link #{topic}: #{text}")
    push(pid, Proto.nack("unsupported", text))
    put_in(st.refused[topic], %{reason: "unsupported", text: text, at: now()})
  end

  # the hub's copy holds an event at `seq` that is not the node's: move the hub's events from there into
  # `_stray:<topic>`, re-welcome the node at the position below them and hand it the strays plus a note, so nothing
  # the hub wrote is lost and nothing of the node's is skipped
  defp heal(st, topic, pid, seq) do
    case Replica.heal(st.store, topic, seq) do
      {:ok, strays} ->
        # the hub's Topic.Server folded the strays in: its supervisor restarts it from the repaired log
        with server when is_pid(server) <- Polianka.Topic.whereis(topic), do: Process.exit(server, :kill)

        pos = position(st, topic)
        note = heal_note(topic, seq, length(strays))
        Logger.error("topic link #{topic}: healed a diverged copy from seq #{seq}: #{length(strays)} hub events moved")
        push(pid, Proto.welcome(topic, Map.put(welcome(st, topic, pos), "resync", true)))
        st = send_events(st, topic, pid, strays ++ [note])
        put_in(st.healed[topic], %{at: now(), from_seq: seq, moved: length(strays), position: pos})

      {:error, reason} ->
        refuse(
          st,
          topic,
          pid,
          "diverged from seq #{seq} and could not be repaired: #{inspect(reason)}" <> position_detail(st, topic)
        )
    end
  end

  # where the hub stood when it refused: its position, the position the node was welcomed at, and the node's head
  defp position_detail(st, topic) do
    case st.conns[topic] do
      %{welcome_pos: w, node_head: h} -> "; hub position #{position(st, topic)}, welcome acked #{w}, node head #{h}"
      _ -> "; hub position #{position(st, topic)}"
    end
  end

  defp heal_note(topic, seq, n) do
    text = "link repaired: #{n} hub-side events of #{topic} from seq #{seq} conflicted with the node's log"

    %{
      "id" => EventStore.new_id(),
      "type" => "post.created",
      "node" => "hub",
      "ts" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "takeaway" => text,
      "payload" => %{
        "post" => %{
          "id" => "P_heal_" <> EventStore.new_id(),
          "node" => "hub",
          "takeaway" => text,
          "text" =>
            text <>
              ". They were kept (moved to #{Replica.stray_topic(topic)}) and re-sent to the node as its own events.",
          "level" => "fyi",
          "kind" => "link_repaired",
          "links" => %{},
          "attachments" => []
        }
      }
    }
  end

  # fire and forget: the node appends them under its own seqs (a node that is not linked any more never gets them)
  defp send_events(st, topic, pid, events) do
    id = "heal_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    push(pid, Proto.append(id, events))
    timer = Process.send_after(self(), {:fwd_timeout, id}, 60_000)
    put_in(st.fwd[id], %{from: nil, topic: topic, pid: pid, timer: timer})
  end

  defp appended_result(%{"error" => err}), do: {:error, {:node_refused, err}}
  defp appended_result(%{"seqs" => seqs}) when is_list(seqs), do: {:ok, seqs}
  defp appended_result(other), do: {:error, {:node_refused, inspect(other)}}

  defp fail_forwards(st, topic, pid) do
    {dead, fwd} = Map.split_with(st.fwd, fn {_id, f} -> f.topic == topic and f.pid == pid end)

    Enum.each(dead, fn {_id, f} ->
      Process.cancel_timer(f.timer)
      if f.from, do: GenServer.reply(f.from, {:error, {:topic_node_down, down_text(st, topic)}})
    end)

    %{st | fwd: fwd}
  end

  defp down_text(st, topic) do
    d = st.down[topic] || %{}
    Polianka.TopicLink.Owner.down_text(topic, %{home: d[:home], since: d[:since]})
  end

  defp push_cmds(st, topic) do
    with %{pid: pid} <- st.conns[topic],
         [_ | _] = frames <- cmds_frames(st, topic),
         do: Enum.each(frames, &push(pid, &1))
  end

  # records (lane D1): for a node with the cap, stored messages leave the old queue; the first records route moves
  # the open ones over (Message.sync/3). A node without the cap: the queue as before.
  defp cmds_frames(st, topic) do
    route = Message.route(st.store, topic, %{"op" => "send"}, known_caps(topic))

    case Inbox.pending(st.store, topic) |> Message.old_items(st.store, topic, route) do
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

    down =
      Map.new(st.down, fn {t, d} -> {t, extras(st, t, %{up: false, since: d.since, home: d.home, behind: nil})} end)

    Map.merge(down, up)
  end

  defp view(st, topic, c, up) do
    head = c.status["head_seq"]
    pos = position(st, topic)

    extras(st, topic, %{
      up: up,
      since: c.since,
      home: c.home,
      node_epoch: c.node_epoch,
      schema_version: c.schema_version,
      behind: if(is_integer(head) and is_integer(pos), do: max(head - pos, 0))
    })
  end

  # `refused`: the hub's last refusal of the node's events (the node parks its link on it); `healed`: the last repair
  defp extras(st, topic, view) do
    view
    |> Map.put(:refused, st.refused[topic])
    |> Map.put(:healed, st.healed[topic])
  end

  defp smoke?(st, _topic, pid), do: Map.has_key?(st.smokes, pid_key(pid))
  defp home?(st, topic, pid), do: match?(%{pid: ^pid}, st.conns[topic])
  defp position(st, topic), do: Replica.position(st.store, topic)
  defp push(pid, frame), do: send(pid, {:topic_push, frame})
  defp pid_key(pid), do: :erlang.pid_to_list(pid)
  defp now, do: System.os_time(:millisecond)
end
