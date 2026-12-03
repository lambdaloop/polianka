defmodule Polianka.Session.Supervisor do
  @moduledoc """
  One session (§3.2): `Session.Budget` then the pair `Jcode.Conn` +
  `Session.Server` under `one_for_all`, all under this supervisor with
  `rest_for_one`.

  A socket loss (Conn exits abnormally) restarts both pair members, so the
  Server reconnects with fresh state from disk. The restart budget is the
  `Session.Budget` process (5 failures in 60 s, then the next Server start
  parks in `errored`), which outlives the pair's restarts; the pair and this supervisor use a modest
  intensity (20 / 10 s) as a backstop. The Server backs off before
  reconnecting after recent failures, so a daemon that drops the socket
  right after adopt (the Conn path) spends the budget, not the intensity.
  `:normal` / `:shutdown` exits are not counted.
  """
  use Supervisor
  alias Polianka.Session.{Budget, Server}
  alias Polianka.Topic.Owner

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: via(opts[:id]))
  def via(id), do: {:via, Registry, {Polianka.Registry, {:session_sup, id}}}

  def child_spec(opts),
    do: %{
      id: {:session_sup, opts[:id]},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      type: :supervisor
    }

  @doc "Start a session under `Polianka.Sessions`."
  def start(opts) do
    # S2: a topic that moved or is frozen starts nothing on this node
    if Owner.local?(opts[:topic]),
      do: DynamicSupervisor.start_child(Polianka.Sessions, {__MODULE__, opts}),
      else: {:error, :not_local}
  end

  @doc "Stop a session cleanly (not counted as a restart)."
  def stop(id) do
    case Registry.lookup(Polianka.Registry, {:session_sup, id}) do
      [{pid, _}] -> DynamicSupervisor.terminate_child(Polianka.Sessions, pid)
      [] -> {:error, :not_found}
    end
  end

  @doc "Session complete or killed: stop it, then reap its private jcode daemon."
  def finish(id, run) do
    res = stop(id)
    if run, do: Polianka.Harness.H.reap(run)
    res
  end

  @impl true
  def init(opts) do
    children = [
      {Budget, id: opts[:id]},
      %{
        id: :pair,
        start: {Supervisor, :start_link, [pair(opts), [strategy: :one_for_all, max_restarts: 20, max_seconds: 10]]},
        type: :supervisor,
        restart: :permanent
      }
    ]

    # Session.Budget (5 / 60 s, then errored, with reconnect backoff) is the
    # real budget; this modest intensity only catches a loop it misses.
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 20, max_seconds: 10)
  end

  defp pair(opts) do
    [{Polianka.Jcode.Conn, name: Server.conn_name(opts[:id]), session_id: opts[:id]}, {Server, opts}]
  end
end
