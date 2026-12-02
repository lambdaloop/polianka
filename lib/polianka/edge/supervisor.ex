defmodule Polianka.Edge.Supervisor do
  @moduledoc """
  Edge (§3.2): Sessions always (library mode too); with role edge, the per-machine services
  (link, worktrees, build slots, watches) join in phase 2. The link client starts when
  role edge is on and `config :polianka, :edge_link` (db, url, token, edge) is set; it starts
  before Sessions so a session can publish from its first event. Sessions has a generous budget
  because each session parks itself as errored after 5 crashes in 60 s (Polianka.Session.Budget,
  moving into a per-session supervisor in phase 2), so a loop never reaches this level.
  """
  use Supervisor
  alias Polianka.Edge.Runtime
  alias Polianka.EdgeLink.{Client, Local}
  alias Polianka.Harness.H

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    edge? = Keyword.get(opts, :edge, false)
    rt_cfg = Polianka.Config.get(:edge_runtime)

    # the runtime starts before the link so the link's command handler finds it
    runtime = if edge? and is_list(rt_cfg), do: [{Runtime, rt_cfg}], else: []

    link = link(edge?, runtime)
    local = local(edge?, runtime, link)

    {egress, host, machine} = machine_services(edge?)

    children =
      egress ++
        host ++
        runtime ++
        link ++
        local ++
        machine ++
        [
          {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 100, max_seconds: 10}
        ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end

  # Per-session egress proxies (network-off sandboxed sessions) start before the runtime, which reattaches
  # sessions. The host link socket (step 7a) also starts before the runtime, whose reattach may reap; it
  # is there only with `config :polianka, :host_link` on, else the list is unchanged. Per-machine services
  # (§7): spare worktree pools and warm build slots, plus the idle exit of an on-demand host node
  # (step 7b, only with `:host_node` on). All of them only with role edge.
  defp machine_services(false), do: {[], [], []}

  defp machine_services(true) do
    cache = Polianka.Config.get(:cache_dir)
    machine = [Polianka.Worktrees, {Polianka.BuildSlots, if(cache, do: [cache_dir: cache], else: [])}] ++ broker()
    host = if Polianka.Host.configured?(), do: [Polianka.Host], else: []
    idle = if Polianka.Config.get(:host_node) == true, do: [Polianka.Host.IdleExit], else: []
    {[Polianka.Egress.Supervisor], host, machine ++ idle}
  end

  defp link(true, runtime) do
    case Polianka.Config.get(:edge_link) do
      cfg when is_list(cfg) ->
        cfg = if runtime != [], do: Keyword.put_new(cfg, :command_handler, Runtime.handler()), else: cfg
        [{Client, cfg}]

      _ ->
        []
    end
  end

  defp link(_edge?, _runtime), do: []

  # in-node edge: commands, blobs and owner lookups are answered by the core's own stores, no link processes
  defp local(true, runtime, []), do: if(Polianka.Config.get(:local_edge), do: [{Local, local_opts(runtime)}], else: [])
  defp local(_edge?, _runtime, _link), do: []

  defp local_opts(runtime) do
    base = [edge: H.edge_id()]
    if runtime != [], do: [command_handler: Runtime.handler()] ++ base, else: base
  end

  # approval broker (docs/approvals.md §2), edge role only; deps from Actions.Defaults
  defp broker do
    cfg = Polianka.Config.get(:broker)
    if cfg == false, do: [], else: [{Polianka.Broker, Polianka.Broker.Glue.broker_opts(cfg)}]
  end
end
