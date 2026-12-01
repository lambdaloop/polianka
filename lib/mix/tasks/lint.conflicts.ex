defmodule Mix.Tasks.Lint.Conflicts do
  @shortdoc "Fails on a merge conflict marker left in lib/, test/ or scripts/"
  @moduledoc """
  `mix lint.conflicts`: fails when a file under `lib/`, `test/` or `scripts/` has a line that starts with a git
  conflict marker (seven `<` or seven `>` and a space). A merge once committed such markers in a lib file, and
  only the compiler noticed. Prints `path:line: marker` per finding.
  """
  use Mix.Task
  alias Polianka.Lint.Files

  @dirs ["lib", "test", "scripts"]
  @markers [String.duplicate("<", 7) <> " ", String.duplicate(">", 7) <> " "]

  @impl Mix.Task
  def run(_args) do
    findings = scan(@dirs)
    for {path, line, text} <- findings, do: Mix.shell().error("#{path}:#{line}: #{text}")

    case findings do
      [] -> Mix.shell().info("lint.conflicts ok")
      _ -> Mix.raise("lint.conflicts: #{length(findings)} conflict marker(s); resolve the merge")
    end
  end

  @doc "`[{path, line, text}]` for every conflict-marker line in the regular files under `dirs`."
  def scan(dirs) do
    paths =
      for dir <- dirs,
          path <- Enum.sort(Path.wildcard(Path.join(dir, "**/*"), match_dot: true)),
          File.regular?(path),
          do: path

    for {path, src} <- Files.read!(paths), f <- findings(path, src), do: f
  end

  @doc "Findings of one file."
  def scan_file(path), do: findings(path, File.read!(path))

  defp findings(path, src) do
    for {text, n} <- src |> String.split("\n") |> Enum.with_index(1),
        String.starts_with?(text, @markers),
        do: {path, n, String.slice(text, 0, 60)}
  end
end
