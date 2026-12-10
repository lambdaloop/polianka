defmodule Polianka.Core.Supervisor do
  @moduledoc """
  Core role (§3.2): EventStore first (one writer for core.db, shutdown 30 s so the last
  group commit lands), then the bus (PubSub and its followers), the edge-link writer, topics and the hub endpoint.
  one_for_one: a PubSub or Endpoint crash never restarts the Topic.Servers. The endpoint
  sits in its own supervisor so a crash-looping web layer (port in use, plug bug) uses up
  its own budget and then the core's, never the edge's sessions.
  """
  use Supervisor

  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init(_) do
    data = Polianka.Config.get(:data_dir)
    backups = Polianka.Config.get(:backup_dir)

    children = store_children(data, backups) ++ bus_children() ++ topic_children() ++ [web_supervisor()]

    Supervisor.init(Enum.reject(children, &is_nil/1), strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end

  defp store_children(data, backups) do
    config_loader() ++
      [
        {
          Polianka.EventStore,
          # per-minute segment exports go with the backups (another filesystem than core.db, §6.3)
          path: Path.join(data, "core.db"),
          backups_dir: backups,
          segments_dir: Polianka.Config.get(:segments_dir),
          backup_hours: Polianka.Config.get(:backup_hours)
        },
        # copies new content-addressed blob files to the backup filesystem
        blob_mirror(data, backups),
        # probes the writer every 5 s; /health turns not-ok when it stops answering
        Polianka.EventStore.Watch,
        # folds the latest flag.changed per flag and topic into persistent_term, then exits
        Supervisor.child_spec({Task, fn -> Polianka.Flags.load() end}, id: :flags_load, restart: :temporary)
      ]
  end

  # layered config files (user, project): loaded at boot, reloaded on a changed mtime. An edge-only node
  # starts the Loader in the application tree: a core tree started later (tests) reuses it.
  defp config_loader, do: if(Process.whereis(Polianka.Config.Loader), do: [], else: [Polianka.Config.Loader])

  defp bus_children do
    [
      # PubSub plus its store followers, own budget: a PubSub crash costs the core one
      # restart, not one per subscriber. Agent tool calls forwarded by edges (hub_post, hub_result, ...)
      # run in the topic servers (Polianka.Tools.Dispatch).
      {Polianka.Core.Bus, [export_view(), search(), capture()]},
      # single writer for edge events and commands (spec §9); /ws/edge conns call into it
      Polianka.Core.Indexes,
      # the heir holds the topic tables while their owner restarts, so it comes first
      Polianka.Topic.Tables.Heir,
      Polianka.Topic.Tables,
      Polianka.EdgeLink.Core,
      # writes each exit of the core with its reason (slow log), so the next absence is explained
      {Polianka.Core.CoreWatch, core: Polianka.EdgeLink.Core},
      if(Polianka.Config.get(:topic_link_enabled), do: Polianka.TopicLink.Hub)
    ]
  end

  defp topic_children do
    [
      {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one, max_restarts: 100, max_seconds: 10},
      warmer(),
      Polianka.Janitor,
      Polianka.Drill,
      Polianka.Growth,
      Polianka.Compaction,
      records_runners(),
      # rebuilds the migration window freeze and the moved marks from the catalog after a restart
      Supervisor.child_spec({Task, fn -> Polianka.Migrate.Freeze.restore() end},
        id: :migrate_restore,
        restart: :temporary
      )
    ]
  end

  # reconcilers of the records design (Polianka.Records.Runners): the topic node owns its topic's kinds, the hub the
  # hub-home kinds
  defp records_runners do
    case Polianka.TopicNode.Boot.config()[:id] do
      id when is_binary(id) ->
        {Polianka.Records.Runners, home: :topic, store: Polianka.EventStore, owner: "node:" <> id}

      _ ->
        {Polianka.Records.Runners, home: :hub, store: Polianka.EventStore, owner: "hub"}
    end
  end

  defp web_supervisor do
    %{
      id: PoliankaWeb.Supervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [PoliankaWeb.Endpoint],
           [strategy: :one_for_one, name: PoliankaWeb.Supervisor, max_restarts: 3, max_seconds: 5]
         ]}
    }
  end

  # off unless :blob_mirror_dir is set (runtime.exs: <backup dir>/blobs outside tests)
  defp blob_mirror(data, _backups) do
    if dir = Polianka.Config.get(:blob_mirror_dir),
      do: {Polianka.EventStore.BlobMirror, src: Path.join(data, "blobs"), dst: dir}
  end

  # markdown view of ledger/results/reports per topic (§4 rule 7); off unless export_dir is set
  defp export_view do
    if dir = Polianka.Config.get(:export_dir), do: {Polianka.ExportView, dir: dir}
  end

  # search.db: FTS5 over events and transcripts, rebuildable, backfills once (§6.2)
  defp capture, do: if(Polianka.Config.get(:capture), do: Polianka.Capture)

  defp search, do: if(Polianka.Config.get(:search), do: Polianka.Search)

  defp warmer, do: if(Polianka.Config.get(:warm_topics), do: Polianka.Topic.Warmer)
end
