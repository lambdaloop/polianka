defmodule Mix.Tasks.Config.Dump do
  @shortdoc "Print every config key with its effective value and layer"
  @moduledoc """
  `mix config.dump`: one line per key, `name = value (layer)`, sorted by name. The parity check for a moved
  setting: run before and after the move and diff, the output must be identical.
  """
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.config", [])
    Mix.shell().info(lines() |> Enum.join("\n"))
  end

  @doc "The dump lines."
  def lines do
    for k <- Enum.sort_by(Polianka.Config.Schema.keys(), & &1.name) do
      "#{k.name} = #{inspect(Polianka.Config.get(k.name), limit: :infinity, printable_limit: :infinity)} (#{Polianka.Config.source(k.name)})"
    end
  end
end
