defmodule Mix.Tasks.Topic.Verify do
  @shortdoc "Verify an export directory against its export.json"
  @moduledoc """
  Usage: `mix topic.verify DIR [--topic ID] [--hash-blobs]`

  Checks the event digest, the boundary parser, the replay (portable and plain hashes), entity, blob and command
  counts of every topic in DIR/export.json. Exit 1 when anything differs.
  """
  use Mix.Task
  alias Polianka.Topic.Export.Verify

  @impl Mix.Task
  def run(args) do
    {opts, rest, _} = OptionParser.parse(args, strict: [topic: :string, hash_blobs: :boolean])
    Mix.Task.run("app.config")
    Application.ensure_all_started(:exqlite)

    case rest do
      [dir] ->
        res = Verify.run(dir, topic: opts[:topic], blobs: if(opts[:hash_blobs], do: :hash, else: :exists))
        Mix.shell().info(Verify.render(res))
        unless res.ok?, do: exit({:shutdown, 1})

      _ ->
        Mix.raise("usage: mix topic.verify DIR [--topic ID] [--hash-blobs]")
    end
  end
end
