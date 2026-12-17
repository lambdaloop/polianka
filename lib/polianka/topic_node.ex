defmodule Polianka.TopicNode do
  @moduledoc """
  The topic node (role `topic`): one VM that owns exactly one topic on the topic's home machine.

      Polianka.TopicNode                     (this supervisor, rest_for_one)
      ├ Core.Bus                             PubSub, so session events take the direct sink to the writer
      ├ Topic.Tables.Heir, Topic.Tables      the topic's projection tables
      ├ Polianka.Topics                      the cell: Writer, Topic.Server on `topic.db`
      ├ topic start task                     starts the cell once, then ends
      ├ Egress.Supervisor, Polianka.Sessions per-session proxies and the session processes
      ├ Edge.Runtime                         one-topic edge on `runtime.db`, reattaches live daemons
      └ TopicNode.CliSocket                  `cli.sock`, 0600: the verbs of bin/polianka and bin/polianka-node

  There is no core tree, no web endpoint and no distribution. The node never starts a jcode daemon
  on its own (`strict_no_autostart` is on for its topic): a dead daemon is `lost` until the user resumes.
  `Boot.prepare/1` runs first; a refusal (newer schema, remote file system) stops the VM with status 78.

  In smoke mode (the migration window's check) the node is read-only: it reads the head and ack
  positions out of `topic.db`, writes `smoke/result.json` and exits. Nothing else starts.
  """
  use Supervisor

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.SessionTable
  alias Polianka.Topic
  alias Polianka.TopicNode.Boot
  alias Polianka.TopicNode.CliSocket
  alias Polianka.TopicNode.Holders
  alias Polianka.TopicNode.Link

  @doc "Start the node. `opts` override the `:topic_node` app env (see `Boot.config/1`)."
  def start_link(opts \\ []) do
    cfg = Boot.config(opts)

    case Boot.prepare(cfg) do
      :ok -> Supervisor.start_link(__MODULE__, cfg, name: Keyword.get(cfg, :name, __MODULE__))
      {:error, reason} -> Boot.refuse(cfg, reason)
    end
  end

  @impl true
  def init(cfg) do
    children = if cfg[:mode] == :smoke, do: smoke_children(cfg), else: node_children(cfg)
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 3, max_seconds: 60)
  end

  @doc "The Edge.Runtime options of this node: one topic, its own runtime.db, reattach on boot."
  @spec runtime_opts(keyword()) :: keyword()
  def runtime_opts(cfg) do
    p = Boot.paths(cfg)

    [
      root: p.dir,
      db: p.runtime_db,
      edge: cfg[:edge] || hostname(),
      home: cfg[:home] || Path.join(p.dir, "home"),
      repo: cfg[:repo],
      worktrees_dir: cfg[:worktrees_dir],
      boot: true,
      publish: &__MODULE__.publish/3,
      daemon: Keyword.get(cfg, :daemon, __MODULE__.Daemon)
    ]
    |> Keyword.merge(Keyword.take(cfg, [:name_runtime, :session_opts, :boot_opts]) |> rename_runtime())
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
  end

  defp rename_runtime(kw),
    do:
      Enum.map(kw, fn
        {:name_runtime, v} -> {:name, v}
        kv -> kv
      end)

  # the node's records live in its own topic.db store (Boot.prepare opened it under this name); a topic node runs
  # no Polianka.EventStore, so a default of that name crashed Records.Link every tick and took the node down
  defp records_store(cfg), do: Polianka.Topic.Stores.via(cfg[:id])

  @doc false
  # the runtime's own events (session.paused, ...) take the direct path to this node's writer
  def publish(sid, topic, ev), do: Polianka.Events.Sink.Local.publish_nowait(nil, sid, topic, ev)

  # the reconcilers of this topic's records (`home: :topic`, owner `node:<topic>`), on the node's own store; last, so a
  # runner crash restarts nothing else (rest_for_one)
  @doc false
  def runners_child(cfg) do
    store = records_store(cfg)
    {nil, {Polianka.Records.Runners, home: :topic, store: store, owner: "node:" <> cfg[:id], state: %{store: store}}}
  end

  # the hub link starts only when a hub url is configured; without one the node runs alone (the default)
  defp link_child(children, cfg, rt) do
    case cfg[:hub_url] do
      nil ->
        children

      # lane G: records addressed to this node come from the hub over the link (message requests and the hub's
      # switch records included), its seen halves go back
      url ->
        children ++
          [
            {nil, {Link, link_opts(cfg, rt, url)}},
            {nil, {Polianka.Records.Link, store: records_store(cfg), topic: cfg[:id]}},
            # the node's live monitors; their counts ride the records link to the hub as monitor:node:<topic>
            {Polianka.Records.Monitors.Server, {Polianka.Records.Monitors.Server, monitor_opts(cfg)}}
          ]
    end
  end

  @doc false
  def monitor_opts(cfg) do
    dir = Boot.paths(cfg).dir

    [
      stores: [records_store(cfg)],
      home: :topic,
      report: "node:" <> cfg[:id],
      log: Path.join(dir, "monitors.log"),
      slow_dir: dir
    ]
  end

  @doc false
  def link_opts(cfg, rt, url) do
    [
      topic: cfg[:id],
      home: cfg[:node_host] || cfg[:edge] || hostname(),
      release: cfg[:release_sha],
      window_epoch: export_epoch(cfg),
      token: cfg[:hub_token],
      transport_opts: [url: url, tls_verify: cfg[:hub_tls_verify] != false],
      records_store: records_store(cfg),
      # spawn and handoff from the hub are written as requests first when their switch is "new"
      apply_fun: &Polianka.Records.Requests.Gate.handle(&1, fn c -> Runtime.handle(rt, c) end, topic: cfg[:id]),
      status_fun: fn -> %{"sessions" => live_sessions(rt)} end
    ]
  end

  # the migration window that moved this topic here wrote its epoch to export.json; a topic created here has none
  defp export_epoch(cfg) do
    path = Path.join(Boot.paths(cfg).dir, "export.json")

    case File.read(path) do
      {:error, :enoent} -> 0
      {:ok, text} -> parse_epoch!(JSON.decode(text), path)
    end
  end

  defp parse_epoch!({:ok, %{"epoch" => e}}, _) when is_integer(e) and e >= 0, do: e
  defp parse_epoch!(other, path), do: raise(ArgumentError, "bad #{path}: #{inspect(other)}")

  defp live_sessions(rt) do
    rt
    |> SessionTable.table_for()
    |> SessionTable.all()
    |> Enum.count(fn {_, r} -> r["status"] == "live" end)
  end

  defp hostname, do: :inet.gethostname() |> elem(1) |> to_string()

  defp smoke_children(cfg) do
    p = Boot.paths(cfg)
    stop = cfg[:stop_fun] || (&System.stop/1)

    [
      Supervisor.child_spec(
        {Task,
         fn ->
           code = if match?({:ok, _}, Boot.smoke(cfg, p)), do: 0, else: 1
           stop.(code)
         end},
        id: :smoke,
        restart: :temporary
      )
    ]
  end

  @doc """
  The per-machine services an edge runs (Edge.Supervisor), started before the runtime: its spawns and
  hub_worktree need the worktree lanes, land checks the build slots, hub_run_approved the broker (its
  request files in the topic dir). Repo and slot locks are cross-node (TopicNode.Slots), so these share
  the machine with the hub's and other nodes' copies. `config :polianka, :broker, false` leaves the broker out.
  """
  @spec machine_children(keyword()) :: [{atom(), Supervisor.child_spec() | {module(), term()}}]
  def machine_children(cfg) do
    broker =
      if Polianka.Config.get(:broker) == false,
        do: [],
        else: [{Polianka.Broker, {Polianka.Broker, Polianka.Broker.Glue.broker_opts(data_dir: Boot.paths(cfg).dir)}}]

    [{Polianka.Worktrees, Polianka.Worktrees}, {Polianka.BuildSlots, {Polianka.BuildSlots, build_slots_opts()}}] ++
      broker
  end

  defp build_slots_opts do
    case Polianka.Config.get(:cache_dir) do
      nil -> []
      cache -> [cache_dir: cache]
    end
  end

  defp node_children(cfg) do
    id = cfg[:id]
    rt = Keyword.get(cfg, :name_runtime, Runtime)
    daemon = Keyword.get(cfg, :daemon, __MODULE__.Daemon)

    [
      {Polianka.PubSub, {Polianka.Core.Bus, []}},
      {Polianka.Topic.Tables.Heir, Polianka.Topic.Tables.Heir},
      {Polianka.Topic.Tables, Polianka.Topic.Tables},
      {Polianka.Topics,
       {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one, max_restarts: 100, max_seconds: 10}},
      {nil, Supervisor.child_spec({Task, fn -> Topic.ensure_started(id) end}, id: :topic_start, restart: :temporary)},
      {Polianka.Egress.Supervisor, Polianka.Egress.Supervisor},
      {Polianka.Sessions,
       {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one, max_restarts: 100, max_seconds: 10}},
      # the session start guard (records lane A) the runtime's launches go through: this node runs no Machine.Agent
      # (its store, release and sandbox actions belong to the machine), only the guard, under its own name so the
      # records request edge (default Machine.Daemon) keeps its current path here
      {daemon, {Polianka.Machine.Daemon, name: daemon}},
      {nil, {Runtime, runtime_opts(cfg)}},
      {nil, {CliSocket, [cfg: cfg, runtime: rt, records_store: records_store(cfg)]}},
      {nil, {Holders, [cfg: cfg]}}
    ]
    |> List.insert_at(7, machine_children(cfg))
    |> List.flatten()
    |> link_child(cfg, rt)
    |> Kernel.++([runners_child(cfg)])
    |> Enum.reject(fn {name, _} -> name != nil and Process.whereis(name) != nil end)
    |> Enum.map(&elem(&1, 1))
  end
end
