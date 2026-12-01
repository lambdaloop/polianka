defmodule Mix.Tasks.Lint.Format do
  @shortdoc "Checks the formatting of the files changed since the merge base"
  @moduledoc """
  `mix lint.format --since REF`: `mix format --check-formatted` on the formatter's input files added or changed
  since the merge base of REF (working tree and untracked files included). The other files were checked when they
  landed and only change formatting with the formatter setup, so a diff that touches a `.formatter.exs`, `mix.exs`,
  `mix.lock` (the deps whose formatter rules it imports), `pixi.toml` or `pixi.lock` (the Elixir version) checks the
  whole tree, as does a `.formatter.exs` with subdirectories. The whole-tree check reads ~1400 files, 15 to 30 s on
  NFS under load.
  """
  use Mix.Task
  alias Polianka.Lint.Git

  @setup ~w(mix.exs mix.lock pixi.toml pixi.lock)

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [since: :string])
    since = opts[:since] || "main"

    case files(Git.touched_files(since), inputs()) do
      :all ->
        Mix.shell().info("lint.format: the formatter setup changed since #{since}, checking every file")
        Mix.Task.run("format", ["--check-formatted"])

      [] ->
        Mix.shell().info("lint.format: no formatted file changed since #{since}")

      files ->
        Mix.shell().info("lint.format: #{length(files)} file(s) changed since #{since}")
        Mix.Task.run("format", ["--check-formatted" | files])
    end
  end

  @doc """
  The touched paths to check: those in `inputs` (a set of paths, or `:all` when the formatter config has
  subdirectories), or `:all` when a touched path is part of the formatter setup or has a glob character (mix format
  would read it as a pattern).
  """
  def files(touched, inputs) do
    if inputs == :all or Enum.any?(touched, &whole?/1),
      do: :all,
      else: Enum.filter(touched, &MapSet.member?(inputs, &1))
  end

  defp whole?(path),
    do: path in @setup or Path.basename(path) == ".formatter.exs" or String.contains?(path, ~w([ ] { } * ?))

  # the files the root .formatter.exs names, relative to the repo root like git's paths
  defp inputs do
    {config, _} = Code.eval_file(".formatter.exs")

    if config[:subdirectories],
      do: :all,
      else:
        config
        |> Keyword.get(:inputs, [])
        |> List.wrap()
        |> Enum.flat_map(&Path.wildcard(&1, match_dot: true))
        |> MapSet.new()
  end
end
