defmodule Polianka.Records.Requests.Edge do
  @moduledoc """
  The old edge runtime as seen by request reconcilers: a session's status, the topic start gate, and one old
  edge command applied (`Polianka.Edge.Runtime.handle/2`). Starts and stops go through lane A's
  `Polianka.Machine.Daemon` (`start_session/2`, `stop_session/3`, lease and busy guards) when it is loaded and
  its process runs (machine agents only: a topic node runs no daemon), else straight to the command. Every
  function returns, it never raises.
  """

  alias Polianka.Edge.Runtime
  alias Polianka.Topic.Owner

  # lane A's daemon, resolved at run time: it may not be in this build, and a literal module would be a remote
  # call the release's runtime-deps guard sees as missing
  # (nil when the module was never loaded, so no atom is made at run time)
  defp daemon do
    Module.safe_concat(["Polianka", "Machine", "Daemon"])
  rescue
    ArgumentError -> nil
  end

  @doc "The runtime row status of `sid` (`starting`, `live`, `paused`, ...), or nil."
  def status(sid) when is_binary(sid) do
    case Runtime.session_row(sid) do
      %{"status" => s} -> s
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:edge_status, kind, reason, nil)
  end

  def status(_sid), do: nil

  def start_allowed?(topic) do
    Owner.start_allowed?(topic)
  catch
    kind, reason -> Polianka.Safe.fallback(:edge_start_allowed, kind, reason, false)
  end

  @doc "Apply one old edge command: `{:ok, reply}` when accepted, else `{:error, why}`."
  def apply_cmd(cmd) do
    case Runtime.handle(cmd) do
      %{"accepted" => true} = r -> {:ok, Map.delete(r, "accepted")}
      %{"error" => why} -> {:error, to_string(why)}
      other -> {:error, inspect(other, limit: 5)}
    end
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why, limit: 5)}"}
  end

  @doc """
  Start `sid` with `start` (an `apply_cmd/1` call), guarded by the daemon's lease check `lease?`. A daemon that
  already runs `sid` counts as started. The reservation is a submit: the runtime launch the command causes joins
  it (`Machine.Daemon.start_session/2` `join:`). With no running daemon (a topic node) `start` runs directly.
  Opt `daemon:` (tests).
  """
  def start(sid, start, lease?, opts \\ []) do
    daemon = Keyword.get_lazy(opts, :daemon, &daemon/0)

    if up?(daemon, :start_session, 2) do
      key = {__MODULE__, make_ref()}
      run = fn -> keep(key, start.()) end

      # lane A's daemon may not be compiled in: no remote call the compiler would check.
      # submit: the command's launch runs later in the runtime and joins this reservation (one start per sid)
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(daemon, :start_session, [sid, [start: run, lease?: lease?, submit: true]]) do
        :ok -> Process.delete(key) || {:ok, %{}}
        {:error, :running} -> {:ok, %{"already" => "running"}}
        {:error, why} -> Process.delete(key) |> failed(why)
      end
    else
      start.()
    end
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why, limit: 5)}"}
  end

  @doc """
  Stop `sid` with `stop` (an `apply_cmd/1` call). When lane A's daemon tracks `sid`, the stop goes through its
  `stop_session/3` with the busy check `opts[:busy?]` (default: the session reports a running turn or does not
  answer, NoKillMidTool) and a busy session gives `{:error, :busy}`: nothing was stopped, the caller waits for the
  session to go idle and asks again (recs.qnt `canStop`: no stop while busy). A session the daemon does not track (started by the old
  path or before the flip) is stopped by the command directly: the daemon's `:ok` for an untracked sid means
  "nothing of mine runs", not "stopped". Opts `daemon:` (tests) and `busy?:`.
  """
  def stop(sid, reason, stop, opts \\ []) do
    daemon = Keyword.get_lazy(opts, :daemon, &daemon/0)
    busy? = Keyword.get(opts, :busy?, fn -> busy?(sid) end)

    if up?(daemon, :stop_session, 3) and tracked?(daemon, sid) do
      key = {__MODULE__, make_ref()}
      run = fn -> keep(key, stop.()) end

      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(daemon, :stop_session, [sid, reason, [stop: run, busy?: busy?]]) do
        :ok -> Process.delete(key) || {:ok, %{}}
        {:error, why} -> Process.delete(key) |> failed(why)
      end
    else
      stop.()
    end
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why, limit: 5)}"}
  end

  @doc "True while `sid` runs a turn, waits on an ask, connects, or does not answer within 250 ms."
  def busy?(sid) do
    Polianka.Edge.Runtime.Sessions.busy_in?(Polianka.Session.Server, sid)
  catch
    kind, reason -> Polianka.Safe.fallback(:edge_busy, kind, reason, true)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp tracked?(daemon, sid), do: exported?(daemon, :running?, 1) and apply(daemon, :running?, [sid]) == true

  defp exported?(mod, fun, arity), do: Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)

  # loaded is not enough: the daemon is a named process only machine agents start (agent.ex), a call to it on a
  # topic node exits noproc
  defp up?(nil, _fun, _arity), do: false
  defp up?(mod, fun, arity), do: exported?(mod, fun, arity) and is_pid(Process.whereis(mod))

  # the daemon runs `start`/`stop` in the calling process: the command's own reply is kept for the result
  defp keep(key, r) do
    Process.put(key, r)
    r
  end

  defp failed(_kept, :busy), do: {:error, :busy}
  defp failed({:error, why}, _daemon_why), do: {:error, why}
  defp failed(_kept, why), do: {:error, inspect(why)}
end
