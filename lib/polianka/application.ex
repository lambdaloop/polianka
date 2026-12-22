defmodule Polianka.Application do
  @moduledoc """
  Supervision tree (spec §3.2). Roles come from POLIANKA_ROLE:

      Polianka.Supervisor (rest_for_one)
      ├ Registry                      every Session/Topic registers here; a crash restarts what follows
      ├ Polianka.Aux (one_for_one)       Persist.Latest.Index and Task.Supervisor Polianka.Tasks (git checks, bounded side work):
      │                                  a crash of either restarts only itself, never the topics and sessions
      ├ Polianka.Jcode.LaunchGate        caps concurrent jcode daemon boots (config :test_launch_slots, default 16)
      └ Polianka.Roles (one_for_one)  so a core crash never restarts the edge, and back
        ├ Core.Supervisor  (role core)  PubSub, Topics, Web.Supervisor(Endpoint)
        └ Edge.Supervisor  (always)     Sessions; with role edge also link, worktrees, build slots
      ├ Polianka.Telemetry (with roles) poller + LiveDashboard metric definitions
      └ Polianka.SlowLog (with roles) slow calls to <data_dir>/slow.log

  Library mode (no roles: tests, spike scripts) starts the edge supervisor with sessions only.
  The only escalation past a role supervisor is a node restart by systemd; jcode daemons
  are detached (setsid, KillMode=process) and outlive it.
  """
  use Application
  require Logger

  # one_for_one branch: a crash of the index or the task supervisor restarts only itself
  defp aux_spec do
    kids =
      Polianka.Persist.Db.children() ++
        [Polianka.Persist.Latest.Index, {Task.Supervisor, name: Polianka.Tasks}] ++ Polianka.Topic.Stores.child_specs()

    opts = [strategy: :one_for_one, name: Polianka.Aux, max_restarts: 10, max_seconds: 60]
    %{id: Polianka.Aux, type: :supervisor, start: {Supervisor, :start_link, [kids, opts]}}
  end

  # the role supervisor: the core tree and the edge tree, each only when its role is on
  defp roles_spec(roles) do
    role_children =
      if "topic" in roles do
        # a topic node: one topic's store, runtime and cli.sock; no core tree, no hub endpoint
        [Polianka.TopicNode]
      else
        # the edge commands read records from the core's EventStore when it runs on this node
        store = if "core" in roles, do: Polianka.EventStore

        if("core" in roles, do: [Polianka.Core.Supervisor], else: []) ++
          [{Polianka.Edge.Supervisor, edge: "edge" in roles, records_store: store}]
      end

    %{
      id: Polianka.Roles,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [role_children, [strategy: :one_for_one, name: Polianka.Roles, max_restarts: 5, max_seconds: 60]]}
    }
  end

  defp pollers([]), do: []

  defp pollers(roles) do
    if "topic" in roles,
      do: [],
      else: [Polianka.Telemetry, Polianka.SlowLog, Polianka.ReadTiming, Polianka.Health.Alive, Polianka.Health.Sampler]
  end

  defp presence(roles) do
    core = [
      PoliankaWeb.Presence,
      PoliankaWeb.PageCache,
      PoliankaWeb.PageWarmer,
      Polianka.Records.Monitors.Server,
      Polianka.Blobs.Derive.Warm
    ]

    if("core" in roles, do: core, else: [])
  end

  @doc """
  Read the layered config files before anything reads a key (roles, data dir, ...). The Loader child only
  starts later, so without this the boot-time reads would see the defaults and ignore the files.
  """
  def boot_config do
    case Polianka.Config.reload() do
      :ok -> :ok
      {:error, errors} -> Logger.warning("config files rejected at boot: " <> inspect(errors))
    end
  end

  # first boot of a hub with a staged settings file: write <data>/config.toml before anything reads the settings
  @doc false
  def seed_install_config do
    case Polianka.Config.seed_install() do
      {:ok, path, keys} ->
        Logger.info("install config written from the staged file: #{path} (#{Enum.join(keys, ", ")})")

      {:error, msgs} ->
        Logger.warning("staged install config not written: " <> Enum.join(msgs, "; "))

      _ ->
        :ok
    end
  end

  defp install_config do
    seed_install_config()
    rename_install_keys()
    pin_install_keys()
  end

  # an install file from before job_scheduler keeps LSF (after the rename, on the file as it now is)
  @doc false
  def pin_install_keys do
    case Polianka.Config.pin_install_keys() do
      {:ok, path, keys} -> Logger.info("install config keys pinned in #{path}: #{Enum.join(keys, ", ")}")
      {:error, msgs} -> Logger.warning("install config keys not pinned: " <> Enum.join(msgs, "; "))
      :none -> :ok
    end
  end

  # a key renamed in a release, rewritten in the install file (after the seed, so a staged old file is renamed too)
  @doc false
  def rename_install_keys do
    case Polianka.Config.rename_install_keys() do
      {:ok, path, done} -> Logger.info("install config keys renamed in #{path}: #{Enum.join(done, ", ")}")
      {:error, msgs} -> Logger.warning("install config keys not renamed: " <> Enum.join(msgs, "; "))
      :none -> :ok
    end
  end

  # an edge-only node has no core tree (where the Loader lives): it still reloads the files on change
  defp config_loader(roles), do: if("core" in roles, do: [], else: [Polianka.Config.Loader])

  # R3: a stop of the node is written down with how long it ran (the signal's sender is not visible to the BEAM:
  # the journal names it, see docs/lessons.md "who stopped it")
  @impl true
  def prep_stop(state) do
    {ms, _} = :erlang.statistics(:wall_clock)
    up = div(ms, 1000)
    Logger.info("edge cause: kind=shutdown os_pid=#{System.pid()} node=#{node()} uptime_s=#{up}")
    state
  end

  @impl true
  def start(_type, _args) do
    Polianka.Metrics.init()
    Polianka.Latency.init()
    # ETS caches owned by the application master (lives as long as the app)
    PoliankaWeb.Read.init_cache()
    # read the login shell's PATH off the launch path, once
    Task.start(fn -> Polianka.Actions.Runner.child_path() end)
    boot_config()
    roles = Polianka.Config.get(:roles)
    if "core" in roles, do: install_config()

    children =
      [
        {Registry, keys: :unique, name: Polianka.Registry},
        aux_spec(),
        {DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one},
        Polianka.Jcode.LaunchGate,
        roles_spec(roles)
      ] ++ config_loader(roles) ++ pollers(roles) ++ presence(roles)

    # Telemetry and presence come last: under rest_for_one a poller crash must never restart the roles.
    result =
      Supervisor.start_link(children,
        strategy: :rest_for_one,
        name: Polianka.Supervisor,
        max_restarts: 3,
        max_seconds: 60
      )

    # lands that died with the last VM end now, so their rows leave the Jobs list (their records name the dead boot)
    Polianka.Bg.start("land jobs boot sweep", {Polianka.Tools.Worktree.LandJobs, :sweep_boot, []})
    if "core" in roles, do: Polianka.Bg.start("first account setup token", &setup_token_notice/0)
    if "core" in roles, do: Polianka.Bg.start("hub settings in node.env", &record_hub_data/0)
    # blobs only a topic node's store holds reach the hub store a machine serves pages from
    Polianka.Bg.start("blob backfill from topic nodes", {Polianka.Blobs.NodeCopy, :backfill_boot, []})
    result
  end

  # topic nodes learn the hub's data dir and the human's name at their next boot
  @doc false
  def record_hub_data do
    topics = Polianka.TopicNode.Boot.config()[:topics_dir]

    hub = %{
      "POLIANKA_HUB_DATA" => Polianka.Config.get(:live_data_dir),
      "POLIANKA_USER_DISPLAY_NAME" => Polianka.Human.name()
    }

    case Polianka.Migrate.NodeSetup.record_hub_env(topics, hub) do
      :ok -> :ok
      err -> Logger.warning("could not write the hub settings in #{topics}/node.env: #{inspect(err)}")
    end
  end

  # a fresh hub has no account: write the one-time token of the first-account form and say where it is
  @doc false
  def setup_token_notice do
    with {:ok, path} <- PoliankaWeb.Account.ensure_setup_token() do
      ep = Polianka.Config.module_opts(PoliankaWeb.Endpoint)
      port = get_in(ep, [:http, :port]) || get_in(ep, [:https, :port])
      Logger.warning("no accounts yet: open http://<host>:#{port}/login and use the setup token in #{path}")
    end
  end
end
