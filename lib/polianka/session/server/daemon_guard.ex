defmodule Polianka.Session.Server.DaemonGuard do
  @moduledoc """
  A session's daemon ensure under this node's start guard (`Polianka.Machine.Daemon`; on a topic node
  `Polianka.TopicNode.Daemon`), so every daemon launch, relaunches included, keeps SingleDaemon (records lane A).

  The guard wraps only the launch (`Jcode.Daemon` opt `launch_guard:`), which runs after the run dir lock and
  probe found no live daemon:

    * the first launch of a start the runtime reserved claims it (`Daemon.claim/2`) and launches;
    * any other launch is a relaunch: the daemon it replaces is gone (the probe said so), so the guard is told
      (`exited/3`) and the launch takes its own expectation (`start_session/2`), counted and quarantined like
      any start. A refusal is `{:error, {:guard, why}}`, retried by the session like any failed connect.

  An ensure that finds the daemon gone without launching (`{:error, :daemon_down}`) tells the guard too. With no
  guard running, or one that does not answer, the ensure runs as before. The guard funs run here, in the
  session's connect task: the guard server never calls ensure, so there is no deadlock.
  """
  require Logger
  alias Polianka.Machine.Daemon

  @guards [Polianka.TopicNode.Daemon, Polianka.Machine.Daemon]

  @doc "The start guard running on this node, or nil."
  def guard, do: Enum.find(@guards, &GenServer.whereis/1)

  @doc "`ensure.(opts)` for session `sid` with every launch through `guard` (nil: unguarded)."
  def ensure(sid, opts, guard \\ guard(), ensure \\ &Polianka.Harness.H.ensure/1)

  def ensure(sid, opts, guard, ensure) when is_binary(sid) and not is_nil(guard) do
    case ensure.(Keyword.put(opts, :launch_guard, &launch(guard, sid, &1))) do
      {:error, :daemon_down} = r ->
        tell(fn -> Daemon.exited(sid, "daemon down", guard) end)
        r

      r ->
        r
    end
  end

  def ensure(_sid, opts, _guard, ensure), do: ensure.(opts)

  defp launch(guard, sid, launch) do
    case call(fn -> Daemon.claim(sid, guard) end) do
      :claimed -> launch.()
      :no_guard -> launch.()
      _ -> relaunch(guard, sid, launch)
    end
  end

  defp relaunch(guard, sid, launch) do
    key = {__MODULE__, :launched, sid}
    start = fn -> tap(launch.(), &Process.put(key, &1)) end
    watch = fn -> GenServer.whereis(Polianka.Session.Supervisor.via(sid)) end
    Logger.info("session #{sid}: daemon relaunch through #{inspect(guard)}")
    :ok = Daemon.exited(sid, "relaunch", guard)

    case Daemon.start_session(sid, server: guard, start: start, watch: watch) do
      :ok -> Process.delete(key)
      {:error, {:failed, why}} -> Process.delete(key) || {:error, why}
      {:error, why} -> {:error, {:guard, why}}
    end
  catch
    :exit, why ->
      # the guard went away mid-call: a launch that already ran stands, else launch unguarded (current path)
      Logger.warning("session #{sid}: start guard failed (#{inspect(why, limit: 10)}); unguarded launch")
      Process.delete({__MODULE__, :launched, sid}) || launch.()
  end

  defp call(f) do
    f.()
  catch
    :exit, _ -> :no_guard
  end

  defp tell(f), do: call(f)
end
