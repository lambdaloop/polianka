defmodule Polianka.Edge.Runtime.Mirror do
  @moduledoc """
  ETS mirror of session rows and in-flight counters that fast-lane callers read
  """
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.{Router, Runtime}
  alias Polianka.Edge.Runtime.{Answers, Cmd, Launch, Rpc, Sessions}
  alias Polianka.Edge.SessionTable

  # one table per edge node (owned by its Node.Env), named after the instance, so a caller holding the name, the
  # node pid or a topic edge pid finds it
  @doc false
  # credo:disable-for-next-line
  def mirror_table(inst) when is_atom(inst), do: :"edge mirror #{inst}"

  @doc false
  def mirror_for(server) do
    with inst when not is_nil(inst) <- Router.inst(server),
         tab = mirror_table(inst),
         ref when ref != :undefined <- :ets.whereis(tab) do
      tab
    else
      _ -> nil
    end
  end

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

  @doc "The session rows of this topic edge's topic."
  def trows(st), do: SessionTable.sessions(st.stab, st.topic)

  @doc """
  The rows a periodic sweep of `st` covers: a topic edge sweeps its own topic's sessions only, so N edges do not
  each probe, relaunch or scan every other topic's sessions N times; the node's base state (no topic) covers all.
  """
  def scope(st), do: if(Map.get(st, :topic), do: trows(st), else: rows(st))

  # the mirror's `:base` (opts and autonomy for a fast-lane caller) is owned by `Node.Env`: nothing to do here
  @doc false
  def mirror_base(st), do: st

  # Commands queued in a topic edge's mailbox per session (`{:any, topic}` for commands without one). A message takes
  # the fast lane only when nothing is queued for its session or its topic, so sends to one session keep their order.
  @doc false
  def inflight(tab, cmd, dir, topic \\ "")
  def inflight(nil, _cmd, _dir, _topic), do: :ok

  def inflight(tab, cmd, dir, topic) when is_map(cmd) do
    key = {:inflight, sid(cmd) || {:any, topic}}

    try do
      if dir == :inc,
        do: :ets.update_counter(tab, key, {2, 1}, {key, 0}),
        else: :ets.update_counter(tab, key, {2, -1, 0, 0}, {key, 0})
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  def inflight(_tab, _cmd, _dir, _topic), do: :ok

  @doc false
  def inflight_count(tab, sid), do: mget(tab, {:inflight, sid}) || 0

  @doc false
  def fast_message(server, cmd) when is_map(cmd) do
    with true <- Runtime.message_cmd?(cmd),
         sid when is_binary(sid) <- sid(cmd),
         inst when not is_nil(inst) <- Router.inst(server),
         tab when not is_nil(tab) <- mirror_for(server),
         {:ok, st} <- fast_state(tab, sid, inst) do
      Cmd.timed(Cmd.cmd_label(cmd), Cmd.cmd_caller(cmd), fn -> fast_deliver(st, sid, cmd) end)
    else
      _ -> :miss
    end
  end

  def fast_message(_server, _cmd), do: :miss

  @doc false
  def fast_state(tab, sid, inst) do
    stab = SessionTable.table_for(inst)

    with %{} = row <- SessionTable.get(stab, sid),
         true <- fast_row?(row),
         topic = row["topic"] || "",
         edge when is_pid(edge) <- Router.whereis(inst, topic),
         0 <- inflight_count(tab, sid),
         0 <- inflight_count(tab, {:any, topic}),
         %{} = base <- mget(tab, :base),
         st = %{
           o: base.o,
           mirror: tab,
           stab: stab,
           server: edge,
           autonomy: base.autonomy,
           roots: %{},
           view_busy: MapSet.new(),
           topic: topic,
           inst: inst
         },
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
        Answers.deliver(st, sid, fn -> Rpc.rpc(st, s, rn, cid, c["actor"]) end,
          on_fail: Runtime.delivery_failed(st, s, c, cid)
        )
      end)

    if reply["accepted"] do
      try do
        # E3: the fast path records the busy reason too, as the send path does
        {reply, why} = Sessions.busy_reply_why(reply, st, sid)
        how = if reply["queued"], do: "queued"

        if Sessions.input_publish(st, sid, r, c, cid, how: how, reason: why),
          do: GenServer.cast(st.server, {:fast_book, sid, r, cid})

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
    if function_exported?(Polianka.Session.Server, :set_held, 2) and
         Registry.lookup(Polianka.Registry, {:session, id}) != [] do
      Polianka.Session.Server.set_held(id, held?)
    end
  catch
    _, _ -> :ok
  end
end
