defmodule Polianka.EdgeLink.Core do
  @moduledoc """
  Core side of the edge link: the single writer that decides on every edge event (spike
  finding 7: concurrent flushes from an old and a new connection after a partition duplicated
  events when each connection checked and inserted on its own).

  * Per-edge seq: the highest contiguous edge seq applied, persisted in core.db meta
    (`edge_seq:<edge>`). Frames at or below it are duplicates (re-acked), a gap stops the batch.
  * Dedupe by event id (edge ULID): `Polianka.EventStore.append/4` is idempotent on `"id"`, so a
    crash between the append and the seq write only costs a re-ack, never a duplicate.
  * Order: core's own per-topic seq from the store, never edge clocks.
  * Ownership: entity `session_owner/<sid>`; the first edge to send for a session claims it, a
    different edge gets a `nack` (the seq still advances so the outbox drains) until
    `transfer/2` moves the session.
  * Commands (core -> edge, §9 Lili's commands): entity `edge_cmd/<idem>` under topic
    `edge:<edge>`, resent on every (re)connect until the edge answers `applied`, `expired`,
    `duplicate` or `failed`. The edge dedupes by idempotency key, so delivery is exactly once.
  * Policy snapshot (meta `edge_policy`) pushed on connect and on change; `fresh_check` asks
    from the edge for irreversible classes are answered from the current policy.

  Connections (`PoliankaWeb.EdgeSocket.Conn`) register here; a newer connection of the same
  edge supersedes the old one, but frames already sent by the old one still go through this
  writer, so they are applied exactly once.
  """
  use GenServer
  require Logger
  alias Polianka.EventStore

  @timeout 15_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def register(edge, pid, core \\ __MODULE__), do: call(core, {:register, edge, pid})
  def events(edge, items, core \\ __MODULE__), do: call(core, {:events, edge, items})
  def cmd_ack(edge, f, core \\ __MODULE__), do: call(core, {:cmd_ack, edge, f})
  def check(edge, f, core \\ __MODULE__), do: call(core, {:check, edge, f})

  @doc "Queue a command for `edge`; delivered exactly once, not applied after `ttl_ms`."
  def command(edge, idem, cmd, ttl_ms, core \\ __MODULE__), do: call(core, {:command, edge, idem, cmd, ttl_ms})
  def command_status(idem, core \\ __MODULE__), do: call(core, {:command_status, idem})
  def put_policy(policy, core \\ __MODULE__), do: call(core, {:policy, policy})
  def transfer(sid, edge, core \\ __MODULE__), do: call(core, {:transfer, sid, edge})
  def owner(sid, core \\ __MODULE__), do: call(core, {:owner, sid})
  @doc "`%{edge => %{up: bool, since: ms}}` for the partition banner (\"ws1 offline since ...\")."
  def edges(core \\ __MODULE__), do: call(core, :edges)

  defp call(core, msg) do
    GenServer.call(core, msg, @timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {r, _} -> {:error, {:down, r}}
  end

  # ---------------------------------------------------------------- server

  @impl true
  def init(opts) do
    store = Keyword.get(opts, :store, EventStore)
    policy = case EventStore.meta_get(store, "edge_policy") do {:ok, v} when is_binary(v) -> JSON.decode!(v); _ -> %{} end
    {:ok, %{store: store, seqs: %{}, conns: %{}, status: %{}, policy: policy}}
  end

  @impl true
  def handle_call({:register, edge, pid}, _f, st) do
    case st.conns[edge] do
      {old, ref} when old != pid -> Process.demonitor(ref, [:flush]); send(old, :superseded)
      _ -> :ok
    end
    ref = Process.monitor(pid)
    {last, st} = last_seq(st, edge)
    st = %{st | conns: Map.put(st.conns, edge, {pid, ref}), status: Map.put(st.status, edge, %{up: true, since: now()})}
    {:reply, {:ok, %{ack: last, policy: st.policy, cmds: pending_cmds(st, edge)}}, st}
  end

  def handle_call({:events, edge, items}, _f, st) do
    {last, st} = last_seq(st, edge)
    {new_last, nacks, st} = apply_items(Enum.sort_by(items, & &1["seq"]), edge, last, [], st)
    st =
      if new_last != last do
        :ok = EventStore.meta_put(st.store, "edge_seq:" <> edge, Integer.to_string(new_last))
        %{st | seqs: Map.put(st.seqs, edge, new_last)}
      else
        st
      end
    {:reply, {:ok, new_last, Enum.reverse(nacks)}, st}
  rescue
    e in MatchError -> {:reply, {:error, Exception.message(e)}, st}
  end

  def handle_call({:command, edge, idem, cmd, ttl}, _f, st) do
    case EventStore.entity_get(st.store, "edge_cmd", idem) do
      %{} = c -> {:reply, {:ok, c["status"]}, st}
      _ ->
        c = %{"edge" => edge, "id" => idem, "cmd" => cmd, "expires_at" => now() + ttl, "status" => "pending"}
        :ok = put_cmd(st, c)
        with {pid, _} <- st.conns[edge], do: send(pid, {:edge_push, cmd_frame(c)})
        {:reply, {:ok, "pending"}, st}
    end
  end

  def handle_call({:command_status, idem}, _f, st), do: {:reply, EventStore.entity_get(st.store, "edge_cmd", idem), st}

  def handle_call({:cmd_ack, edge, %{"id" => idem} = f}, _f, st) do
    case EventStore.entity_get(st.store, "edge_cmd", idem) do
      %{"edge" => ^edge, "status" => "pending"} = c ->
        :ok = put_cmd(st, Map.merge(c, %{"status" => f["status"], "result" => f["result"], "acked_at" => now()}))
      _ -> :ok
    end
    {:reply, :ok, st}
  end

  def handle_call({:check, _edge, f}, _f, st) do
    ok = get_in(st.policy, ["grants", f["class"]]) == true
    {:reply, %{"t" => "check_r", "ref" => f["ref"], "ok" => ok}, st}
  end

  def handle_call({:policy, p}, _f, st) do
    :ok = EventStore.meta_put(st.store, "edge_policy", JSON.encode!(p))
    for {_, {pid, _}} <- st.conns, do: send(pid, {:edge_push, %{"t" => "policy", "policy" => p}})
    {:reply, :ok, %{st | policy: p}}
  end

  def handle_call({:transfer, sid, edge}, _f, st), do: {:reply, set_owner(st, sid, edge), st}
  def handle_call({:owner, sid}, _f, st), do: {:reply, owner_of(st, sid), st}
  def handle_call(:edges, _f, st), do: {:reply, st.status, st}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, st) do
    case Enum.find(st.conns, fn {_, {_, r}} -> r == ref end) do
      {edge, _} ->
        {:noreply, %{st | conns: Map.delete(st.conns, edge), status: Map.put(st.status, edge, %{up: false, since: now()})}}
      nil -> {:noreply, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  # ---------------------------------------------------------------- internals

  defp apply_items([], _edge, last, nacks, st), do: {last, nacks, st}

  defp apply_items([%{"seq" => n} | rest], edge, last, nacks, st) when is_integer(n) and n <= last,
    do: apply_items(rest, edge, last, nacks, st)

  defp apply_items([%{"seq" => n, "sid" => sid, "topic" => topic, "ev" => ev} | rest], edge, last, nacks, st)
       when n == last + 1 and is_binary(sid) and is_binary(topic) and is_map(ev) do
    owner = owner_of(st, sid)
    cond do
      owner == nil and set_owner(st, sid, edge) != :ok -> {last, nacks, st}
      owner not in [nil, edge] -> apply_items(rest, edge, n, [%{"seq" => n, "reason" => "not_owner"} | nacks], st)
      true ->
        ev = Map.put_new(ev, "node", edge)
        ev = if is_map(ev["payload"]), do: update_in(ev["payload"], &Map.put_new(&1, "sid", sid)), else: ev
        case EventStore.append(st.store, topic, [ev]) do
          {:ok, _} -> apply_items(rest, edge, n, nacks, st)
          {:error, :bad_event} -> apply_items(rest, edge, n, [%{"seq" => n, "reason" => "bad_event"} | nacks], st)
          {:error, e} ->
            Logger.warning("edge #{edge} seq #{n}: store #{inspect(e)}, holding")
            {last, nacks, st}
        end
    end
  end

  defp apply_items([%{"seq" => n} | rest], edge, last, nacks, st) when n == last + 1,
    do: apply_items(rest, edge, n, [%{"seq" => n, "reason" => "bad_frame"} | nacks], st)

  # gap or malformed seq: stop, the edge resends from the ack
  defp apply_items(_, _edge, last, nacks, st), do: {last, nacks, st}

  defp last_seq(st, edge) do
    case st.seqs do
      %{^edge => n} -> {n, st}
      _ ->
        n = case EventStore.meta_get(st.store, "edge_seq:" <> edge) do {:ok, v} when is_binary(v) -> String.to_integer(v); _ -> 0 end
        {n, %{st | seqs: Map.put(st.seqs, edge, n)}}
    end
  end

  defp owner_of(st, sid) do
    case EventStore.entity_get(st.store, "session_owner", sid) do
      %{"edge" => e} -> e
      nil -> nil
      err -> raise MatchError, term: err
    end
  end
  defp set_owner(st, sid, edge), do: EventStore.entity_put(st.store, "session_owner", sid, "edge:" <> edge, %{"edge" => edge, "at" => now()}) |> ok()
  defp put_cmd(st, c), do: EventStore.entity_put(st.store, "edge_cmd", c["id"], "edge:" <> c["edge"], c) |> ok()
  defp ok({:ok, _}), do: :ok
  defp ok(o), do: o

  defp pending_cmds(st, edge) do
    case EventStore.entities(st.store, "edge_cmd", "edge:" <> edge) do
      l when is_list(l) -> for c <- l, c = cmd_map(c), c["status"] == "pending", do: cmd_frame(c)
      _ -> []
    end
  end

  defp cmd_map({_id, m}), do: m
  defp cmd_map(m), do: m

  defp cmd_frame(c), do: %{"t" => "cmd", "id" => c["id"], "cmd" => c["cmd"], "expires_at" => c["expires_at"]}
  defp now, do: System.os_time(:millisecond)
end
