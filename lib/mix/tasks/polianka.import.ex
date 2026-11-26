defmodule Mix.Tasks.Polianka.Import do
  @shortdoc "Import a TS hub.db into an event store"
  @moduledoc """
      mix polianka.import HUB_DB [--data DIR] [--blob-src DIR] [--no-blobs] [--require-blobs] [--refresh-transcript]

  Opens (or creates) `DIR/core.db` (default `var/data`) with its own store process,
  imports events, transcript entries and blobs (resumable, see `Polianka.Import`), and
  prints the counts, the time and the resulting sizes. The application is not started.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, hub} = parse_args(args)
    Mix.Task.run("compile")
    Application.ensure_all_started([:exqlite, :telemetry, :logger])
    data = opts[:data] || "var/data"
    File.mkdir_p!(data)
    path = Path.join(data, "core.db")

    {:ok, pid} =
      Polianka.EventStore.start_link(path: path, name: nil, segment_ms: :infinity, backup_hour: nil)

    res = import_hub(hub, pid, opts)
    GenServer.stop(pid, :normal, 120_000)
    report(res, opts, path)
  end

  defp parse_args(args) do
    {opts, argv, invalid} =
      OptionParser.parse(args,
        strict: [
          data: :string,
          blob_src: :string,
          blobs: :boolean,
          require_blobs: :boolean,
          refresh_transcript: :boolean
        ]
      )

    if invalid != [], do: Mix.raise("invalid import options: #{inspect(invalid)}")
    hub = List.first(argv) || Mix.raise("usage: mix polianka.import HUB_DB [--data DIR]")
    {opts, hub}
  end

  defp import_hub(hub, pid, opts) do
    Polianka.Import.run(hub, pid,
      blob_src: opts[:blob_src],
      blobs: Keyword.get(opts, :blobs, true),
      refresh_transcript: Keyword.get(opts, :refresh_transcript, false),
      log: true
    )
  end

  defp report({:ok, s}, opts, path) do
    if opts[:require_blobs] == true and s.blobs_missing + s.blobs_failed > 0 do
      Mix.raise(
        "incomplete blob import: #{s.blobs_missing} missing, #{s.blobs_failed} failed. Do not reuse this data directory for cutover."
      )
    end

    size = File.stat!(path).size
    Mix.shell().info("imported #{inspect(s)}")
    Mix.shell().info("core.db #{Float.round(size / 1.0e6, 1)} MB at #{path}")
  end

  defp report(e, _opts, _path), do: Mix.raise("import failed: #{inspect(e)}")
end
