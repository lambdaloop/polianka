defmodule Polianka.Edge.Runtime.DaemonStart do
  @moduledoc "A session start through this machine's Machine.Daemon (split out of Launch)."
  require Logger
  alias Polianka.Edge.Runtime.{Launch, Lease}
  alias Polianka.Machine.Daemon
  alias Polianka.Topic.Store, as: TopicStore

  # records lane A (issues 8/10): with a records store, a topic and this machine's Machine.Daemon running, the
  # start goes through its guards (lease, one daemon per session, failed starts counted and quarantined): one
  # attempt, no blind retry. No daemon here, or a daemon that does not answer: logged, and the old retries run.
  # A topic node has no Machine.Agent: it runs its own guard (`Polianka.TopicNode.Daemon`, passed as `:daemon`)
  # and its records store is the topic's file store (`Polianka.Topic.Store`).
  def start(st, s, attempt) do
    o = st.o
    old = fn -> Launch.launch_retry(s["id"], attempt, o[:launch_attempts] || 4, o[:launch_backoff_ms] || 5_000) end

    case daemon_for(st, s) do
      nil -> old.()
      daemon -> daemon_start(daemon, s["id"], attempt, old, fn -> Lease.attached?(st) end)
    end
  end

  defp daemon_for(st, s) do
    store = st.o |> List.wrap() |> Launch.records_store() |> Keyword.get(:records_store)
    store = store || TopicStore.file?(s["topic"])
    daemon = Keyword.get(List.wrap(st.o), :daemon, Daemon)

    cond do
      not (store && is_binary(s["topic"])) ->
        nil

      GenServer.whereis(daemon) ->
        daemon

      true ->
        Logger.info("edge runtime: #{s["id"]} no machine daemon runs here; old launch")
        nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:launch_daemon_for, kind, reason, nil)
  end

  defp daemon_start(daemon, sid, attempt, old, lease?) do
    key = {Launch, :launched, sid}

    start = fn ->
      r = attempt.()
      with {:ok, cwd} <- r, do: Process.put(key, cwd)
      r
    end

    # join: a records request that submitted this start holds its reservation; watch: the guard learns the
    # session's end when its supervisor goes (finding 4), not on the next start
    watch = fn -> GenServer.whereis(Polianka.Session.Supervisor.via(sid)) end
    go = fn -> Daemon.start_session(sid, server: daemon, start: start, lease?: lease?, join: true, watch: watch) end

    r =
      case go.() do
        # the runtime launches only a session it does not hold live: a daemon still marked running is one whose
        # exit the guard missed (an unwatched start), so it is marked gone and the start tried once more
        {:error, :running} -> with(:ok <- Daemon.exited(sid, "relaunch", daemon), do: go.())
        r -> r
      end

    case {r, Process.delete(key)} do
      {:ok, cwd} when is_binary(cwd) -> {:ok, cwd}
      {{:error, e}, _} -> {:error, e}
      {other, _} -> {:error, other}
    end
  catch
    :exit, reason ->
      # the daemon went away mid-call: a start that already ran stands, else the old path starts it
      case Process.delete({Launch, :launched, sid}) do
        cwd when is_binary(cwd) ->
          {:ok, cwd}

        _ ->
          Logger.warning("edge runtime: #{sid} machine daemon failed (#{inspect(reason, limit: 10)}); old launch")
          old.()
      end
  end
end
