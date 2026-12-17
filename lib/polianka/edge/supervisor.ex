defmodule Polianka.Edge.Supervisor do
  @moduledoc """
  Edge (§3.2): Sessions always (library mode too); with role edge, the per-machine services
  (link, worktrees, build slots, watches) join in phase 2. A core node without
  role edge starts the machine agent on its own store when `:machine_agent` is on. The link client starts when
  role edge is on and `config :polianka, :edge_link` (db, url, token, edge) is set; it starts
  before Sessions so a session can publish from its first event. Sessions has a generous budget
  because each session parks itself as errored after 5 crashes in 60 s (Polianka.Session.Budget,
  moving into a per-session supervisor in phase 2), so a loop never reaches this level.
  """
  use Supervisor
  alias Polianka.Edge.Runtime
  alias Polianka.EdgeLink.Client

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    edge? = Keyword.get(opts, :edge, false)
    rt_cfg = Polianka.Config.get(:edge_runtime)

    # the runtime starts before the link so the link's command handler finds it
    # the records store (Polianka.EventStore when the core role runs on this node, else nil) reaches the commands
    # through the runtime's opts
    runtime =
      if edge? and is_list(rt_cfg),
        do: [{Runtime, Keyword.put_new(rt_cfg, :records_store, opts[:records_store])}],
        else: []

    link = link(edge?, runtime)

    {egress, machine} = machine_services(edge?)
    machine = machine ++ core_agent(edge?, opts[:records_store])

    children =
      egress ++
        runtime ++
        link ++
        machine ++
        [
          {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 100, max_seconds: 10}
        ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end

  # Per-session egress proxies (network-off sandboxed sessions) start before the runtime, which reattaches
  # sessions. Per-machine services (§7): spare worktree pools and warm build slots. All of them only with
  # role edge.
  defp machine_services(false), do: {[], []}

  defp machine_services(true) do
    cache = Polianka.Config.get(:cache_dir)
    machine = [Polianka.Worktrees, {Polianka.BuildSlots, if(cache, do: [cache_dir: cache], else: [])}] ++ broker()
    # records lane A: the machine agent (releases, sandboxes), off unless `config :polianka, :machine_agent, true`
    machine = machine ++ if(Polianka.Machine.Agent.enabled?(), do: [Polianka.Machine.Agent], else: [])
    {[Polianka.Egress.Supervisor], machine}
  end

  # The hub machine runs no edge role, so the core node starts the machine agent itself, on the hub's store: the
  # hub's wanted records owned by `machine:<host>` (release, grants) are then already in the agent's store.
  defp core_agent(false, store) when store != nil do
    if Polianka.Machine.Agent.enabled?(), do: [{Polianka.Machine.Agent, store: store}], else: []
  end

  defp core_agent(_edge?, _store), do: []

  defp link(true, runtime) do
    case Polianka.Config.get(:edge_link) do
      cfg when is_list(cfg) ->
        cfg = if runtime != [], do: Keyword.put_new(cfg, :command_handler, Runtime.handler()), else: cfg
        cfg = Keyword.put_new(cfg, :tool_refused, &Polianka.Tools.Refused.notify/2)
        [{Client, cfg}]

      _ ->
        []
    end
  end

  defp link(_edge?, _runtime), do: []

  # approval broker (docs/approvals.md §2), edge role only; deps from Actions.Defaults
  defp broker do
    cfg = Polianka.Config.get(:broker)
    if cfg == false, do: [], else: [{Polianka.Broker, Polianka.Broker.Glue.broker_opts(cfg)}]
  end
end
