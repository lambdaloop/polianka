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

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    edge? = Keyword.get(opts, :edge, false)
    rt_cfg = Application.get_env(:polianka, :edge_runtime)

    # the runtime starts before the link so the link's command handler finds it
    runtime = if edge? and is_list(rt_cfg), do: [{Polianka.Edge.Runtime, rt_cfg}], else: []

    link =
      case {edge?, Application.get_env(:polianka, :edge_link)} do
        {true, cfg} when is_list(cfg) ->
          cfg =
            if runtime != [],
              do: Keyword.put_new(cfg, :command_handler, Polianka.Edge.Runtime.handler()),
              else: cfg

          [{Polianka.EdgeLink.Client, cfg}]

        _ ->
          []
      end

    # per-machine services (§7): spare worktree pools and warm build slots, only with role edge
    machine =
      if Keyword.get(opts, :edge, false) do
        cache = Application.get_env(:polianka, :cache_dir)
        [Polianka.Worktrees, {Polianka.BuildSlots, if(cache, do: [cache_dir: cache], else: [])}] ++
          broker()
      else
        []
      end

    # per-session egress proxies (network-off sandboxed sessions); before the runtime, which reattaches sessions
    egress = if Keyword.get(opts, :edge, false), do: [Polianka.Egress.Supervisor], else: []

    children =
      egress ++
        runtime ++
        link ++
        machine ++
        [
          {DynamicSupervisor,
           name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 100, max_seconds: 10}
        ] ++
        local(opts)

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end

  # approval broker (docs/approvals.md §2), edge role only; deps from Actions.Defaults
  defp broker do
    cfg = Application.get_env(:polianka, :broker, [])
    if cfg == false, do: [], else: [{Polianka.Broker, Polianka.Broker.Glue.broker_opts(cfg)}]
  end

  # local.json Unix socket for pi adapters (§5.2), after Sessions so a hello can route at once
  defp local(opts) do
    if Keyword.get(opts, :edge, false) do
      # under a Keeper: a listener crash loop backs off on its own and never escalates here
      [
        {Polianka.Keeper,
         {{Polianka.Local,
           path: Polianka.Local.default_path(), router: {Polianka.Pi, :route_hello, []}}, []}}
      ]
    else
      []
    end
  end
end
