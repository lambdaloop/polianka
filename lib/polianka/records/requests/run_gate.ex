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
  @poll_ms 100

  @doc "Write `cmd` as the session's want and answer from the seen half; `apply_fun` runs it when it cannot be."
  def handle(store, topic, cmd, apply_fun, opts) do
    sid = cmd["session"] || cmd["node"]

    if is_binary(sid) and sid != "" do
      cid = cmd["cmd_id"] || cmd["id"] || "run-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"

      case write(store, topic, sid, cid, cmd) do
        {:ok, v} ->
          Logger.info("#{cmd["op"]} #{sid}: session_run v#{v} for cmd #{cid}, waiting")
          deadline = System.monotonic_time(:millisecond) + Keyword.get_lazy(opts, :wait_ms, fn -> wait_ms(cmd) end)
          # store hints wake the wait early; the poll covers a store that cannot be subscribed to
          Polianka.Safe.run(:run_gate_subscribe, fn -> Store.subscribe(Store.store_id(store)) end, :ok)
          answer(sid, cid, v, await(store, sid, v, deadline))

        {:error, why} ->
          Logger.warning("#{cmd["op"]} #{sid}: session_run want not written (#{inspect(why)}), applying directly")
          apply_fun.(cmd)
      end
    else
      apply_fun.(cmd)
    end
  end

  # a resume that waits for the session to start (Runtime.handle) takes its wait_ms; the rest return quickly
  defp wait_ms(%{"op" => "resume", "wait" => false}), do: @wait_ms
  defp wait_ms(%{"op" => "resume"} = cmd), do: (cmd["wait_ms"] || 30_000) + @wait_ms
  defp wait_ms(_cmd), do: @wait_ms

  defp write(store, topic, sid, cid, cmd) do
    case Store.get(store, SessionRun.kind(), sid, "wanted") do
      %Record{state: "active", data: %{"cmd_id" => ^cid}, version: v} ->
        {:ok, v}

      _ ->
        cmd = Map.drop(cmd, ["records_request", "cmd_id"])

        case SessionRun.want(store, @writer, topic, sid, Map.fetch!(@ops, cmd["op"]), %{"cmd" => cmd, "cmd_id" => cid}) do
          {:ok, %Record{version: v}} -> {:ok, v}
          other -> {:error, other}
        end
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, why -> {:error, "exit: #{inspect(why)}"}
  end

  defp await(store, sid, v, deadline) do
    s = Store.get(store, SessionRun.kind(), sid, "seen")

    cond do
      match?(%Record{seen_version: sv, state: st} when sv > v or (sv == v and st in ~w(ok refused gone)), s) -> s
      System.monotonic_time(:millisecond) >= deadline -> s
      true -> hint_or_poll(store, sid, v, deadline)
    end
  end

  defp hint_or_poll(store, sid, v, deadline) do
    receive do
      {:records_hint, _, _} -> :ok
    after
      min(@poll_ms, max(deadline - System.monotonic_time(:millisecond), 0)) -> :ok
    end

    await(store, sid, v, deadline)
  end

  defp answer(sid, cid, v, %Record{seen_version: v, state: "ok", data: d}),
    do: Map.merge(%{"session" => sid, "cmd_id" => cid}, d["reply"] || %{}) |> Map.put("accepted", true)

  defp answer(sid, cid, v, %Record{seen_version: v, state: st, reason: why}) when st in ~w(refused gone),
    do: %{"accepted" => false, "session" => sid, "cmd_id" => cid, "error" => why}

  defp answer(sid, cid, v, %Record{seen_version: sv}) when sv > v,
    do: %{"accepted" => true, "session" => sid, "cmd_id" => cid, "superseded" => true}

  defp answer(sid, cid, v, _seen) do
    Logger.warning("session_run #{sid}: cmd #{cid} (v#{v}) not answered within the wait")
    %{"accepted" => true, "session" => sid, "cmd_id" => cid, "queued" => true, "version" => v}
  end
end
