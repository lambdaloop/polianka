defmodule Polianka.Machine.Agent do
  @moduledoc """
  The machine agent (records lane A): one per machine, in the edge node, never in a topic sandbox. It owns the
  machine store (`var/machine/<host>/records.db`, a event store file the hub need not be up for: STATIC) and runs:

    * `Polianka.Records.Runners` with `home: :machine`, owner `"machine:<host>"`: the `release` and `sandbox`
      reconcilers (`Polianka.Machine.Release`, `Polianka.Machine.Sandbox`) and any later machine entries;
    * `Polianka.Machine.Daemon`: the start/stop guards of session daemons (lane E calls them);
    * `Polianka.Machine.Backfill` once at start (c13): seen records for the release and the nodes already running;
    * the machine monitors of lane I (`opts[:monitors]`, each started with `store:`, `owner:`, `host:`).

  The hub's wanted records reach this store through lane G's transport; this agent only reads and writes its store.
  Started by `Polianka.Edge.Supervisor` when `config :polianka, :machine_agent, true` (default off: the old
  deploy/hot-reload path is unchanged).
  """

  use Supervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Whether the edge should start the agent (config `:machine_agent`, never in a topic sandbox)."
  def enabled? do
    Polianka.Config.get(:machine_agent) == true and System.get_env("POLIANKA_ROLE") != "topic"
  end

  @doc "This machine's name (`POLIANKA_NODE_HOST`, as `bin/polianka-node`, else the hostname)."
  def host do
    case System.get_env("POLIANKA_NODE_HOST") do
      h when h in [nil, ""] -> :inet.gethostname() |> elem(1) |> to_string()
      h -> h
    end
  end

  def owner(host), do: "machine:" <> host

  @doc "The running agent's store (for lane E/G callers), or nil."
  def store, do: :persistent_term.get({__MODULE__, :store}, nil)

  @doc "The machine store's event store child (serialised writes, backups beside the file, no segments)."
  def store_child(path, name) do
    File.mkdir_p!(Path.dirname(path))
    dir = Path.dirname(path)

    Supervisor.child_spec(
      {Polianka.EventStore, path: path, name: name, backups_dir: Path.join(dir, "backups"), segment_ms: nil},
      id: :machine_store
    )
  end

  def store_path(root, host), do: Path.join([root, "var", "machine", host, "records.db"])

  @impl true
  def init(opts) do
    if System.get_env("POLIANKA_ROLE") == "topic" do
      # release and sandbox actions never run inside a topic sandbox (issue 4: exit 6 there)
      :ignore
    else
      host = Keyword.get_lazy(opts, :host, &host/0)
      root = Keyword.get_lazy(opts, :root, fn -> System.get_env("POLIANKA_ROOT") || File.cwd!() end)
      path = Keyword.get(opts, :store_path, store_path(root, host))
      {store, store_children} = store_spec(opts, path)
      owner = owner(host)
      :persistent_term.put({__MODULE__, :store}, store)
      # topic access reads this machine's grant records at call time (issue #11)
      Polianka.Broker.Grants.put_records_store(store)

      state =
        Map.merge(
          %{store: store, host: host, owner: owner, root: root, store_path: path, steps: opts[:steps]},
          Map.new(Keyword.get(opts, :state, []))
        )

      Supervisor.init(store_children ++ children(opts, state, {store, owner, host}), strategy: :rest_for_one)
    end
  end

  defp store_spec(opts, path) do
    case Keyword.fetch(opts, :store) do
      {:ok, store} ->
        {store, []}

      :error ->
        name = Keyword.get(opts, :store_name, Polianka.Machine.Store)
        {name, [store_child(path, name)]}
    end
  end

  defp children(opts, state, {store, owner, host}) do
    daemon = Keyword.get(opts, :daemon, Polianka.Machine.Daemon)

    [{Polianka.Machine.Daemon, name: daemon}] ++
      backfill(opts, state) ++
      [{Polianka.Records.Runners, home: :machine, store: store, owner: owner, state: state, name: opts[:runners]}] ++
      for(m <- Keyword.get(opts, :monitors, []), do: {m, store: store, owner: owner, host: host}) ++
      pages(opts, host)
  end

  # c15 (lane L2): the web endpoint for the topics this machine homes, unless `config :machine_pages, false`
  defp pages(opts, host) do
    case Keyword.get_lazy(opts, :pages, &Polianka.Machine.Pages.on?/0) do
      false -> []
      true -> [{Polianka.Machine.Pages, host: host}]
      kw when is_list(kw) -> [{Polianka.Machine.Pages, Keyword.put_new(kw, :host, host)}]
    end
  end

  # c13: map what the old path runs into records once, before the first pass (`backfill: false` skips it).
  defp backfill(opts, state),
    do: if(Keyword.get(opts, :backfill, true), do: [{Polianka.Machine.Backfill, state}], else: [])
end
