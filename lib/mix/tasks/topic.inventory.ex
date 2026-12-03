defmodule Mix.Tasks.Topic.Inventory do
  @shortdoc "Per-topic row and blob counts from a COPY of core.db (read-only)"
  @moduledoc """
  Counts what the per-topic architecture has to move, from a copy of the event store.

      mix topic.inventory COPY_OF_CORE_DB [--json]

  The file is opened read-only. The live `$POLIANKA_DATA/core.db` is refused: take a copy with
  `mix polianka.snapshot DEST` (it runs inside the node) and point this at the copy.
  """
  use Mix.Task

  alias Polianka.Topic.Inventory

  @impl true
  def run(argv) do
    {opts, args, _} = OptionParser.parse(argv, strict: [json: :boolean])

    path =
      case args do
        [p] -> Path.expand(p)
        _ -> Mix.raise("usage: mix topic.inventory COPY_OF_CORE_DB [--json]")
      end

    Mix.Task.run("app.config")

    case Inventory.collect(path) do
      {:ok, inv} ->
        Mix.shell().info(if opts[:json], do: JSON.encode!(inv), else: Inventory.render(inv))

      {:error, {:live_store, p}} ->
        Mix.raise("#{p} is the live core.db: never open it from outside, take a copy with `mix polianka.snapshot DEST`")

      {:error, e} ->
        Mix.raise("inventory failed: #{inspect(e)}")
    end
  end
end
