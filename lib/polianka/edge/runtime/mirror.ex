defmodule Polianka.Edge.Runtime.Mirror do
  @moduledoc """
  ETS mirror of session rows and in-flight counters that fast-lane callers read
  """
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Answers, Cmd, Launch, Rpc, Sessions}
  alias Polianka.Edge.SessionTable

  # one table per runtime process, named after its pid, so a caller holding either the pid or the registered name
  # finds it
  @doc false
  # credo:disable-for-next-line
  def mirror_table(pid) when is_pid(pid), do: :"edge mirror #{inspect(pid)}"

  @doc false
  def mirror_for(server) when is_pid(server), do: mirror_table(server)
  def mirror_for(server) when is_atom(server) and not is_nil(server) do
    case Process.whereis(server) do
      pid when is_pid(pid) -> mirror_table(pid)
      _ -> nil
    end
  end
  def mirror_for(_server), do: nil

  @doc false
  def mget(tab, key) do
    case :ets.lookup(tab, key) do
      [{_, v}] -> v
      [] -> nil
    end
  end

  @doc false
  def mput(tab, key, v), do: :ets.insert(tab, {key, v})

  @doc "The session row `sid` (read from the session table, no process call)."
  def row(st, sid), do: SessionTable.get(st.stab, sid)

  @doc "Every session row as `%{sid => row}`."
  def rows(st), do: SessionTable.all(st.stab)

  # opts, runtimes and autonomy: what a fast-lane caller needs besides the session row
  @doc false
  def mirror_base(st) do
    mput(st.mirror, :base, %{o: st.o, autonomy: st.autonomy})
    st
  end

  # Commands queued in this process's mailbox per session (:any for commands without one). A message takes the
  # fast lane only when nothing is queued for its session, so sends to one session keep their order.
  @doc false
  def inflight(nil, _cmd, _dir), do: :ok
  def inflight(tab, cmd, dir) when is_map(cmd) do
    key = {:inflight, sid(cmd) || :any}
    try do
      if dir == :inc,
        do: :ets.update_counter(tab, key, {2, 1}, {key, 0}),
        else: :ets.update_counter(tab, key, {2, -1, 0, 0}, {key, 0})
    rescue
      ArgumentError -> :ok
    end
    :ok
  end
  def inflight(_tab, _cmd, _dir), do: :ok

  @doc false
  def inflight_count(tab, sid), do: mget(tab, {:inflight, sid}) || 0

  @doc false
  def fast_message(server, cmd) when is_map(cmd) do
    with true <- Runtime.message_cmd?(cmd),
         sid when is_binary(sid) <- sid(cmd),
         pid when is_pid(pid) <- if(is_pid(server), do: server, else: Process.whereis(server)),
         {:ok, st} <- fast_state(mirror_table(pid), sid, pid) do
      Cmd.timed(Cmd.cmd_label(cmd), Cmd.cmd_caller(cmd), fn -> fast_deliver(st, sid, cmd) end)
    else
      _ -> :miss
    end
  end

  def fast_message(_server, _cmd), do: :miss

  @doc false
  def fast_state(tab, sid, pid) do
    stab = SessionTable.table_for(pid)

    with %{} = row <- SessionTable.get(stab, sid),
         true <- fast_row?(row),
         0 <- inflight_count(tab, sid),
         0 <- inflight_count(tab, :any),
         %{} = base <- mget(tab, :base),
         st = %{o: base.o, mirror: tab, stab: stab, server: pid, autonomy: base.autonomy, roots: %{}, view_busy: MapSet.new()},
         false <- Sessions.held?(st, sid) do
      {:ok, st}
    else
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc false
  def fast_row?(row) do
    row["status"] == "live" and row["stopped_by"] == nil and row["notes"] in [nil, []]
  end

  # the send_live path for a plain message: same delivery and same reply, minus the runtime's bookkeeping,
  # which is cast back to the runtime afterwards. Once delivered, nothing may fall back (that would send twice).
  @doc false
  def fast_deliver(st, sid, c) do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    cid = c["cmd_id"] || c["id"]
    Sessions.note_human(st, sid, r, c)
    rn = Launch.with_prompt_refresh(st, sid, r)
    {reply, _} =
      Answers.with_live(c, st, fn s ->
        Answers.deliver(st, sid, fn -> Rpc.rpc(st, s, rn, cid, c["actor"]) end, on_fail: Runtime.delivery_failed(st, s, c, cid))
      end)
    if reply["accepted"] do
      try do
        reply = Sessions.busy_reply(reply, st, sid)
        how = if reply["queued"], do: "queued"
        if Sessions.input_publish(st, sid, r, c, cid, how), do: GenServer.cast(st.server, {:fast_book, sid, r, cid})
        {:ok, reply}
      catch
        _, _ -> {:ok, reply}
      end
    else
      {:ok, reply}
    end
  end

  # J36: hold/unhold the session's queued sends; a session that isn't running is a no-op
  @doc false
  def safe_held(id, held?) do
    if function_exported?(Polianka.Session.Server, :set_held, 2) and Registry.lookup(Polianka.Registry, {:session, id}) != [] do
      Polianka.Session.Server.set_held(id, held?)
    end
  catch
    _, _ -> :ok
  end
end
