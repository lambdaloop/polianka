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
    data = Application.get_env(:polianka, :data_dir, Path.expand("var/data"))
    backups = Application.get_env(:polianka, :backup_dir, Path.join(data, "backups"))

    children = [
      {Polianka.EventStore,
       path: Path.join(data, "core.db"),
       backups_dir: backups,
       # per-minute segment exports go with the backups (another filesystem than core.db, §6.3)
       segments_dir: Application.get_env(:polianka, :segments_dir, Path.join(backups, "segments")),
       backup_hours: Application.get_env(:polianka, :backup_hours, [3])},
      # copies new content-addressed blob files to the backup filesystem
      blob_mirror(data, backups),
      # probes the writer every 5 s; /health turns not-ok when it stops answering
      Polianka.EventStore.Watch,
      # folds the latest flag.changed per flag and topic into persistent_term, then exits
      Supervisor.child_spec({Task, fn -> Polianka.Flags.load() end}, id: :flags_load, restart: :temporary),
      # PubSub plus its store followers, own budget: a PubSub crash costs the core one
      # restart, not one per subscriber. The tool handler takes agent tool calls forwarded
      # by edges (hub_post, hub_result, ...) as one serialized writer.
      {Polianka.Core.Bus, [Polianka.Core.ToolHandler, export_view(), rollback(), search(), capture()]},
      # single writer for edge events and commands (spec §9); /ws/edge conns call into it
      Polianka.EdgeLink.Core,
      {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one, max_restarts: 100, max_seconds: 10},
      warmer(),
      %{
        id: PoliankaWeb.Supervisor,
        type: :supervisor,
        start: {Supervisor, :start_link, [[PoliankaWeb.Endpoint], [strategy: :one_for_one, name: PoliankaWeb.Supervisor, max_restarts: 3, max_seconds: 5]]}
      }
    ]

    Supervisor.init(Enum.reject(children, &is_nil/1), strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end

  # off unless :blob_mirror_dir is set (runtime.exs: <backup dir>/blobs outside tests)
  defp blob_mirror(data, _backups) do
    if dir = Application.get_env(:polianka, :blob_mirror_dir),
      do: {Polianka.EventStore.BlobMirror, src: Path.join(data, "blobs"), dst: dir}
  end

  # markdown view of ledger/results/reports per topic (§4 rule 7); off unless export_dir is set
  defp export_view do
    if dir = Application.get_env(:polianka, :export_dir), do: {Polianka.ExportView, dir: dir}
  end

  # hub.db-compatible events copy for rolling back to the TS hub during the soak (§11)
  defp rollback do
    if path = Application.get_env(:polianka, :rollback_db), do: {Polianka.Rollback, path: path}
  end

  # search.db: FTS5 over events and transcripts, rebuildable, backfills once (§6.2)
  defp capture, do: if(Application.get_env(:polianka, :capture, true), do: Polianka.Capture)

  defp search, do: if(Application.get_env(:polianka, :search, true), do: Polianka.Search)

  defp warmer, do: if(Application.get_env(:polianka, :warm_topics, true), do: Polianka.Topic.Warmer)
end
