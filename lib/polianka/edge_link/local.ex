defmodule Polianka.EdgeLink.Local do
  @moduledoc """
  The in-node transport of the local edge (step 21): what `EdgeLink.Client` + `EdgeLink.Core` + `/ws/edge`
  were for an edge that runs in the core's own node, without the socket, the outbox in edge.db or a second
  writer. Events go straight to the topic writer (`Events.Sink.Local`), this process carries the commands.

  It answers the calls `EdgeLink.Core` answers for its callers (`Core.command/5`, `command_status/2`, `owner/2`,
  `edges/1`, `blob_source(s)/2`, `fetch_blob/3` send the same messages to whatever server `Hub.core/1` names),
  so those callers did not change.

  A command is `command.created` on the topic `_cmd:<edge>` (CmdLog), runs once on the runtime's handler
  (`:command_handler`, per node serial, up to 16 side by side) and ends as `command.result`. Exactly once
  across restarts: the `started` record is the entity `cmd_applied/<id>` in core.db, written before the
  handler runs, so a command found `started` after a crash is reported `unknown` and never applied again
  (the edge.db `applied` table did this for the link client). A command created but never started is applied
  on the next boot.
  """
  use GenServer
  require Logger
  alias Polianka.{Blobs, EventStore, Topic}
  alias Polianka.EdgeLink.{CmdLog, Core}

  @vsn 2
  @max_cmds 16
  @kind "cmd_applied"

  defmodule State do
    @moduledoc false
    @enforce_keys [:edge]
    defstruct vsn: 2, edge: nil, handler: nil, cmds: %{}, loaded: false, q: [], run: %{}, since: 0
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "`EdgeLink.Core.command/5` for the local edge (the `Commands.Native` sender calls `command/4` on the server module)."
  def command(edge, idem, cmd, ttl), do: Core.command(edge, idem, cmd, ttl, __MODULE__)
  def command_status(idem), do: Core.command_status(idem, __MODULE__)

  @doc ~S|Keep `bytes` in the core's blob store; the `%{"sha256", "size"}` reference to put in an event.|
  def put_blob(bytes) when is_binary(bytes) do
    with {:ok, sha} <- Blobs.put(bytes, store: Topic.store_name()),
         do: {:ok, %{"sha256" => sha, "size" => byte_size(bytes)}}
  end

  defp notify(id, done) do
    if Process.whereis(Polianka.PubSub),
      do: Phoenix.PubSub.broadcast(Polianka.PubSub, "cmd:" <> id, {:command_result, id, done})
  end

  # ---------------------------------------------------------------- server

  @impl true
  def init(opts) do
    st = %State{
      edge: Keyword.get(opts, :edge) || Polianka.Jcode.Daemon.edge_id(),
      handler: opts[:command_handler],
      since: System.os_time(:millisecond)
    }

    {:ok, st, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, st), do: {:noreply, load(st)}

  @impl true
  def handle_call({:command, edge, idem, cmd, ttl}, _from, %{edge: edge, loaded: true} = st) do
    case st.cmds do
      %{^idem => old} ->
        {:reply, {:ok, old["status"]}, st}

      _ ->
        c = %{
          "edge" => edge,
          "id" => idem,
          "cmd" => cmd,
          "created_ms" => now(),
          "expires_at" => now() + ttl,
          "status" => "pending"
        }

        case CmdLog.create(Topic.store_name(), c) do
          {:ok, _} -> {:reply, {:ok, "pending"}, accept(%{st | cmds: Map.put(st.cmds, idem, c)}, c)}
          e -> {:reply, {:error, {:store, e}}, st}
        end
    end
  end

  def handle_call({:command, edge, _, _, _}, _from, %{edge: mine} = st) when edge != mine,
    do: {:reply, {:error, {:offline, edge}}, st}

  def handle_call({:command, _, _, _, _}, _from, st), do: {:reply, {:error, {:store, :loading}}, st}
  def handle_call({:command_status, idem}, _from, st), do: {:reply, st.cmds[idem], st}
  def handle_call({:owner, sid}, _from, st), do: {:reply, owner(sid), st}
  def handle_call(:edges, _from, st), do: {:reply, %{st.edge => %{up: true, since: st.since}}, st}
  def handle_call({:policy, _}, _from, st), do: {:reply, :ok, st}
  def handle_call({:transfer, sid, edge}, _from, st), do: {:reply, transfer(sid, edge), st}

  def handle_call({:blob_source, sha}, _from, st), do: {:reply, if(blob?(sha), do: st.edge), st}
  def handle_call({:blob_sources, _sha}, _from, st), do: {:reply, [st.edge], st}
  def handle_call({:fetch_blob, _edge, sha, _t}, _from, st), do: {:reply, fetch(sha), st}

  @impl true
  def handle_info(:load, st), do: {:noreply, load(st)}

  # the handler returned: the node is free for its next command while the result is recorded
  def handle_info({:cmd_ran, id}, st), do: {:noreply, run(%{st | run: Map.delete(st.run, id)})}

  def handle_info({:cmd_result, id, r}, st), do: {:noreply, cmd_result(st, id, r)}
  def handle_info({:reopen, id}, st), do: {:noreply, reopen_pending(st, id)}

  # the handler of a command is still running past the limit (a worker that already returned has left `run`)
  def handle_info({:cmd_timeout, id, pid, ms}, st), do: {:noreply, cmd_timeout(st, id, pid, ms)}

  # a worker killed before it reported
  def handle_info({:DOWN, _ref, :process, pid, reason}, st) when reason != :normal,
    do: {:noreply, worker_down(st, pid, reason)}

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  # v1 was the same state as a plain map
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}

  # ---------------------------------------------------------------- commands

  defp cmd_result(st, id, r) do
    case st.cmds do
      %{^id => %{"status" => "pending"} = c} ->
        done = CmdLog.done(c, r)
        notify(id, done)
        cmds = Map.put(st.cmds, id, done)
        %{st | cmds: if(map_size(cmds) > 2_000, do: CmdLog.prune(cmds), else: cmds)}

      _ ->
        st
    end
  end

  defp reopen_pending(st, id) do
    case st.cmds do
      %{^id => %{"status" => "pending"} = c} when not is_map_key(st.run, id) -> reopen(st, c)
      _ -> st
    end
  end

  defp cmd_timeout(st, id, pid, ms) do
    case st.run do
      %{^id => {^pid, _}} ->
        Process.exit(pid, :kill)
        finish(st, id, %{"status" => "failed", "result" => "timed out after #{ms} ms"})
        run(%{st | run: Map.delete(st.run, id)})

      _ ->
        st
    end
  end

  defp worker_down(st, pid, reason) do
    case Enum.find(st.run, fn {_, {p, _}} -> p == pid end) do
      {id, _} ->
        finish(st, id, %{"status" => "failed", "result" => "command worker died: #{inspect(reason, limit: 5)}"})
        run(%{st | run: Map.delete(st.run, id)})

      nil ->
        st
    end
  end

  # the open commands of this edge come from its command topic: started ones are `unknown` (never
  # re-applied), the others are applied now
  defp load(st) do
    case CmdLog.load(Topic.store_name(), st.edge) do
      {:ok, m} ->
        st =
          Enum.reduce(m, %{st | cmds: m, loaded: true}, fn
            {_, %{"status" => "pending"} = c}, st -> reopen(st, c)
            _, st -> st
          end)

        st

      e ->
        Logger.warning("local edge: command log not loaded (#{inspect(e, limit: 5)}), retrying")
        Process.send_after(self(), :load, 1_000)
        st
    end
  end

  defp reopen(st, %{"id" => id} = c) do
    case EventStore.entity_get(Topic.store_name(), @kind, id) do
      nil ->
        accept(st, c)

      _started ->
        finish(st, id, %{"status" => "unknown", "dup" => true})
        st
    end
  catch
    :exit, _ ->
      # the store did not answer (boot): ask again instead of leaving the command pending for good
      Process.send_after(self(), {:reopen, id}, 1_000)
      st
  end

  defp accept(st, %{"id" => id} = c) do
    if is_integer(c["expires_at"]) and now() > c["expires_at"] do
      finish(st, id, %{"status" => "expired"})
      st
    else
      # durable before the handler runs: exactly once, not at least once
      case EventStore.entity_put(Topic.store_name(), @kind, id, "cmd:" <> id, %{"status" => "started"}) do
        ok when ok == :ok or (is_tuple(ok) and elem(ok, 0) == :ok) ->
          run(%{st | q: st.q ++ [{id, c["cmd"]}]})

        e ->
          finish(st, id, %{"status" => "failed", "result" => "command record write failed: #{inspect(e, limit: 5)}"})
          st
      end
    end
  end

  # same rules as the link client: per node in arrival order, different nodes side by side, a command
  # without a node waits for everything before it and holds back those after it
  defp run(st) do
    running = for {_, {_, k}} <- st.run, do: k

    case next(st.q, running, [], MapSet.new(), false) do
      nil ->
        st

      {{id, cmd}, key, rest} ->
        parent = self()
        h = st.handler || (&nohandler/1)
        edge = st.edge
        {pid, _} = spawn_monitor(fn -> work(parent, edge, id, cmd, h) end)
        watchdog(parent, id, pid)
        run(%{st | q: rest, run: Map.put(st.run, id, {pid, key})})
    end
  end

  defp next([], _running, _skipped, _keys, _global), do: nil
  defp next(_q, running, _skipped, _keys, _global) when length(running) >= @max_cmds, do: nil

  defp next([{_id, cmd} = item | rest], running, skipped, keys, global) do
    key = key(cmd)

    blocked =
      global or key in running or (key == :global and (running != [] or skipped != [])) or MapSet.member?(keys, key) or
        :global in running

    if blocked,
      do: next(rest, running, [item | skipped], MapSet.put(keys, key), global or key == :global),
      else: {item, key, Enum.reverse(skipped) ++ rest}
  end

  # a handler that hangs would hold its node (and with 16 of them every command) forever: after
  # the configured time the parent answers it failed and kills the worker
  defp watchdog(parent, id, pid) do
    ms = Polianka.Config.get(:edge_cmd_timeout_ms)

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      mon = Process.monitor(pid)

      receive do
        {:DOWN, ^mon, :process, _, _} -> :ok
      after
        ms -> send(parent, {:cmd_timeout, id, pid, ms})
      end
    end)
  end

  defp key(%{} = cmd), do: cmd["node"] || cmd["session"] || get_in(cmd, ["args", "session"]) || :global
  defp key(_), do: :global

  defp nohandler(c), do: Logger.info("edge command (no handler): #{inspect(c)}")

  defp work(parent, edge, id, cmd, h) do
    r =
      try do
        %{"status" => "applied", "result" => json_safe(h.(cmd))}
      rescue
        e -> %{"status" => "failed", "result" => Exception.message(e)}
      catch
        k, v -> %{"status" => "failed", "result" => "#{k}: #{inspect(v)}"}
      end

    send(parent, {:cmd_ran, id})
    record(parent, edge, id, r)
  end

  # the answer of a command that did not run (expired, unknown, not recorded) is written off the loop
  defp finish(st, id, r) do
    parent = self()
    edge = st.edge
    Polianka.Bg.start("local edge command result #{id}", fn -> record(parent, edge, id, r) end)
  end

  # applied record, then the `command.result` event (fixed id: a repeated answer is the same event)
  defp record(parent, edge, id, r) do
    EventStore.entity_put(Topic.store_name(), @kind, id, "cmd:" <> id, r)
    p = Map.merge(%{"cmd_id" => id}, Map.take(r, ["status", "result", "dup"]))
    ev = %{"id" => "res-" <> id, "type" => "command.result", "payload" => p}
    write(edge, ev, 5)
    send(parent, {:cmd_result, id, p})
  end

  defp write(edge, ev, tries) do
    # the command topic is no topic cell: straight into the store, the fixed id makes a repeat harmless
    case EventStore.append(Topic.store_name(), CmdLog.topic(edge), [Map.put(ev, "node", edge)], 5_000) do
      {:ok, _} ->
        :ok

      _ when tries > 1 ->
        Process.sleep(500)
        write(edge, ev, tries - 1)

      e ->
        Logger.warning("local edge: result of #{ev["id"]} not written: #{inspect(e, limit: 5)}")
    end
  end

  defp json_safe(v), do: Polianka.Safe.run(:local_edge_json, fn -> JSON.encode!(v) && v end, inspect(v))

  # ---------------------------------------------------------------- ownership and blobs

  defp owner(sid) do
    case EventStore.entity_get(Topic.store_name(), "session_owner", sid) do
      %{"edge" => e} -> e
      nil -> nil
      err -> raise MatchError, term: err
    end
  end

  defp transfer(sid, edge) do
    case EventStore.entity_put(Topic.store_name(), "session_owner", sid, "edge:" <> edge, %{
           "edge" => edge,
           "at" => now()
         }) do
      {:ok, _} -> :ok
      o -> o
    end
  end

  defp blob?(sha), do: is_binary(sha) and Blobs.exists?(sha, store: Topic.store_name())

  # the bytes are in core's own store already; blobs an earlier link client kept in its edge dir are copied over
  defp fetch(sha) do
    cond do
      not is_binary(sha) or not Regex.match?(~r/\A[0-9a-f]{64}\z/, sha) -> {:error, :bad_hash}
      blob?(sha) -> {:ok, sha}
      true -> from_edge_dir(sha)
    end
  end

  defp from_edge_dir(sha) do
    dir = Path.join(Polianka.Config.get(:data_dir) || ".", "edge-blobs")

    with {:ok, bytes} <- Polianka.EdgeStore.blob_get(dir, sha),
         true <- :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) == sha do
      Blobs.put_hashed(sha, bytes, store: Topic.store_name())
    else
      _ -> {:error, :not_found}
    end
  end

  defp now, do: System.os_time(:millisecond)
end
