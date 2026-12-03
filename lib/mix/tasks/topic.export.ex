defmodule Mix.Tasks.Topic.Export do
  @shortdoc "Export topics of a core.db copy to per-topic topic.db files"
  @moduledoc """
  Usage: `mix topic.export COPY --out DIR (--topic ID | --all) [--epoch N] [--copy-blobs] [--keep-failed] [--blobs DIR] [--json]`

  COPY is a copy of core.db (`mix polianka.snapshot DEST` makes one inside the node). The live core.db is
  refused. `--all` exports every user topic (names not starting with `_`); `--topic` takes any id.
  Blob files are hardlinked into DIR; `--copy-blobs` copies them when DIR is on another filesystem.
  Writes `DIR/topics/<id>/topic.db`, `pending_cmds.json` and finally `DIR/export.json`. Exit 1 on failure.
  """
  use Mix.Task
  alias Polianka.Topic.Export

  @switches [
    out: :string,
    topic: :string,
    all: :boolean,
    epoch: :integer,
    copy_blobs: :boolean,
    keep_failed: :boolean,
    blobs: :string,
    json: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {opts, rest, _} = OptionParser.parse(args, strict: @switches)
    Mix.Task.run("app.config")

    with [copy] <- rest, out when is_binary(out) <- opts[:out], true <- opts[:all] == true or is_binary(opts[:topic]) do
      Application.ensure_all_started(:exqlite)
      go(copy, out, opts)
    else
      _ ->
        Mix.raise(
          "usage: mix topic.export COPY --out DIR (--topic ID | --all) [--epoch N] [--copy-blobs] [--keep-failed] [--blobs DIR] [--json]"
        )
    end
  end

  defp go(copy, out, opts) do
    export_opts = [
      topic: opts[:topic],
      epoch: opts[:epoch],
      copy_blobs: opts[:copy_blobs],
      keep_failed: opts[:keep_failed],
      blobs_dir: opts[:blobs]
    ]

    case Export.run(copy, out, export_opts) do
      {:ok, res} ->
        out_text(res, opts)

      {:error, why} ->
        Mix.shell().error("export failed: " <> inspect(why))
        exit({:shutdown, 1})
    end
  end

  defp out_text(res, opts) do
    if opts[:json] do
      Mix.shell().info(JSON.encode!(res))
    else
      for t <- res.topics,
          do:
            Mix.shell().info(
              "#{t["topic"]}: #{t["events"]} events, head #{t["head_seq"]}, blobs #{t["blobs"]["copied"]}"
            )

      Mix.shell().info("exported #{length(res.topics)} topic(s)")
    end
  end
end
