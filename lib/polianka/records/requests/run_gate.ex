defmodule Polianka.Records.Requests.RunGate do
  @moduledoc """
  Want before action for the lifecycle edge commands (`complete_session`, `kill`, `resume`, `pause`,
  `reopen_session`, `release`), called by `Polianka.Records.Requests.Gate.handle/3` on the topic node (the node that
  holds the topic's store and runs its `session_run` runner).

  The command is written as the session's `session_run` want (`SessionRun.want/6`: the run it asks for, the
  command and its id) and the runner applies it. One identity end to end: the hub's command id (`cmd_id`, threaded
  by the link, else `id`); a resent command whose id is already the wanted one is not written again, it waits for
  the same version. The caller waits in its own process (never inside a shared GenServer) until the seen half
  answers that version, and gets the command's own reply; a refused command gets its error; a later command that
  replaced this one before it ran answers `superseded`; past the wait it gets an accepted ack with `queued`.

  A command with no session (the old op refuses it at once) and a store that cannot be written run the command
  directly (logged), so a records fault never blocks a kill. Reconnect: the link resends with the same id (same
  want). Node restart: the runner applies a want not yet answered (`SessionRun`, stale after 15 minutes).
  """

  require Logger

  alias Polianka.Records.{Record, Store}
  alias Polianka.Records.Requests.SessionRun

  @ops %{
    "resume" => "running",
    "reopen_session" => "running",
    "pause" => "paused",
    "complete_session" => "stopped",
    "kill" => "stopped",
    "release" => "stopped"
  }
  @writer "hub"
  @wait_ms 15_000
  # the link answers "timed out" after 60 s: the turn wait and the answer wait stay inside this
  @budget_ms 55_000
  @min_turn_ms 5_000
  @poll_ms 100
  @answered ~w(ok refused gone quarantined)

  @doc "Write `cmd` as the session's want and answer from the seen half; `apply_fun` runs it when it cannot be."
  def handle(store, topic, cmd, apply_fun, opts) do
    sid = cmd["session"] || cmd["node"]

    if is_binary(sid) and sid != "" do
      cid = cmd["cmd_id"] || cmd["id"] || "run-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"
      wait = Keyword.get_lazy(opts, :wait_ms, fn -> wait_ms(cmd) end)
      turn = Keyword.get(opts, :turn_ms, max(@budget_ms - wait, @min_turn_ms))
      # store hints wake the waits early; the poll covers a store that cannot be subscribed to
      Polianka.Safe.run(:run_gate_subscribe, fn -> Store.subscribe(Store.store_id(store)) end, :ok)

      case write(store, topic, sid, cid, cmd, now() + turn) do
        {:ok, w} ->
          Logger.info("#{cmd["op"]} #{sid}: session_run v#{w.version} for cmd #{cid}, waiting")
          answer(store, sid, cid, w, await(store, sid, w.version, now() + wait))

        {:busy, w} ->
          why = "busy: session #{sid} is still applying cmd #{w.data["cmd_id"]} (v#{w.version}), retry"
          Logger.warning("#{cmd["op"]} #{sid}: cmd #{cid} refused, #{why}")
          %{"accepted" => false, "session" => sid, "cmd_id" => cid, "error" => why, "busy" => true}

        {:error, why} ->
          Logger.warning("#{cmd["op"]} #{sid}: session_run want not written (#{inspect(why)}), applying directly")
          apply_fun.(cmd)
      end
    else
      apply_fun.(cmd)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # a resume that waits for the session to start (Runtime.handle) takes its wait_ms; the rest return quickly
  defp wait_ms(%{"op" => "resume", "wait" => false}), do: @wait_ms
  defp wait_ms(%{"op" => "resume"} = cmd), do: (cmd["wait_ms"] || 30_000) + @wait_ms
  defp wait_ms(_cmd), do: @wait_ms

  # One command per session at a time: a want is written (compare-and-set on the version read) only once the
  # current one is answered. A current one the runner has not started by the turn deadline is replaced (its caller
  # is told `superseded`); one it has started is waited for, and past the turn this command is refused `busy`.
  defp write(store, topic, sid, cid, cmd, turn_deadline) do
    w = Store.get(store, SessionRun.kind(), sid, "wanted")
    s = Store.get(store, SessionRun.kind(), sid, "seen")

    cond do
      match?(%Record{state: "active", data: %{"cmd_id" => ^cid}}, w) ->
        {:ok, w}

      free?(w, s) or (now() >= turn_deadline and not SessionRun.started?(w, s)) ->
        case want(store, topic, sid, {cid, cmd}, w, %{"replaced" => replaced(w, s), "prev" => prev(w, s)}) do
          {:error, {:conflict, _}} -> write(store, topic, sid, cid, cmd, turn_deadline)
          other -> other
        end

      now() >= turn_deadline ->
        {:busy, w}

      true ->
        wake(turn_deadline)
        write(store, topic, sid, cid, cmd, turn_deadline)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, why -> {:error, "exit: #{inspect(why)}"}
  end

  defp free?(nil, _s), do: true
  defp free?(%Record{state: "active", version: v}, %Record{seen_version: v, state: st}), do: st in @answered
  defp free?(_w, _s), do: false

  # the ids of the last commands replaced before they ran, so their waiters answer `superseded`, not done
  defp replaced(nil, _s), do: []

  defp replaced(%Record{data: d} = w, s) do
    mine = if free?(w, s) or d["cmd_id"] == nil, do: [], else: [d["cmd_id"]]
    Enum.take(mine ++ (d["replaced"] || []), 10)
  end

  # the answered command before this one, so its waiter still reads its outcome once the next one is written
  defp prev(w, s) do
    if w != nil and free?(w, s),
      do: %{"cmd_id" => w.data["cmd_id"], "state" => s.state, "reason" => s.reason, "reply" => s.data["reply"]}
  end

  defp want(store, topic, sid, {cid, cmd}, cur, notes) do
    cmd = Map.drop(cmd, ["records_request", "cmd_id"])
    deadline = System.os_time(:millisecond) + SessionRun.stale_ms()
    fields = %{expect: (cur && cur.version) || 0, deadline_ms: deadline}
    extra = notes |> Map.merge(%{"cmd" => cmd, "cmd_id" => cid}) |> Map.merge(fields)

    case SessionRun.want(store, @writer, topic, sid, Map.fetch!(@ops, cmd["op"]), extra) do
      {:ok, %Record{} = w} -> {:ok, w}
      {:error, {_, {:conflict, _} = c}} -> {:error, c}
      {:error, {:conflict, _} = c} -> {:error, c}
      other -> {:error, other}
    end
  end

  defp await(store, sid, v, deadline) do
    s = Store.get(store, SessionRun.kind(), sid, "seen")

    cond do
      match?(%Record{seen_version: sv, state: st} when sv > v or (sv == v and st in @answered), s) -> s
      now() >= deadline -> s
      true -> await_more(store, sid, v, deadline)
    end
  end

  defp await_more(store, sid, v, deadline) do
    wake(deadline)
    await(store, sid, v, deadline)
  end

  defp wake(deadline) do
    receive do
      {:records_hint, _, _} -> :ok
    after
      min(@poll_ms, max(deadline - now(), 0)) -> :ok
    end
  end

  defp answer(_store, sid, cid, %Record{version: v}, %Record{seen_version: v, state: "ok", data: d}),
    do: Map.merge(%{"session" => sid, "cmd_id" => cid}, d["reply"] || %{}) |> Map.put("accepted", true)

  defp answer(_store, sid, cid, %Record{version: v}, %Record{seen_version: v, state: st, reason: why})
       when st in @answered,
       do: %{"accepted" => false, "session" => sid, "cmd_id" => cid, "error" => why, "state" => st}

  # the seen half moved past this version: replaced before it ran, or answered and followed by the next command
  defp answer(store, sid, cid, %Record{version: v} = w, %Record{seen_version: sv}) when sv > v do
    d = Store.get(store, SessionRun.kind(), sid, "wanted").data

    cond do
      cid in (d["replaced"] || []) ->
        why = "superseded: a later command for session #{sid} replaced cmd #{cid} before it ran (now v#{sv})"
        Logger.warning("session_run #{sid}: #{why}")
        %{"accepted" => false, "session" => sid, "cmd_id" => cid, "superseded" => true, "error" => why}

      match?(%{"cmd_id" => ^cid}, d["prev"]) ->
        p = d["prev"]
        answer(store, sid, cid, w, %Record{seen_version: v, state: p["state"], reason: p["reason"], data: p})

      true ->
        why = "answered, but the outcome was replaced by later commands (now v#{sv})"
        %{"accepted" => true, "session" => sid, "cmd_id" => cid, "version" => v, "note" => why}
    end
  end

  defp answer(_store, sid, cid, %Record{version: v, deadline_ms: dl}, _seen) do
    Logger.warning("session_run #{sid}: cmd #{cid} (v#{v}) not answered within the wait")
    %{"accepted" => true, "session" => sid, "cmd_id" => cid, "queued" => true, "version" => v, "deadline_ms" => dl}
  end
end
