defmodule Polianka.Broker.GitState do
  @moduledoc """
  What a delete would lose, from git's point of view: uncommitted changes and unpushed commits of
  the repo around a path. Reads only, each call under `:broker_git_ms`. The runner is injectable
  (`(dir, args) -> {:ok, out} | {:error, _}`) so tests need no real repo.
  """
  alias Polianka.Worktrees.Git

  @doc "Default runner: `Polianka.Worktrees.Git.run/3` with the broker's git timeout."
  def run(dir, args), do: Git.run(dir, args, timeout: Polianka.Config.get(:broker_git_ms))

  @doc """
  `%{"repo", "dirty", "unpushed"}` for the repo around `path` (`dirty` = changed or untracked entries
  under `path`, `unpushed` = commits on no remote), or nil when `path` is not inside a git work tree.
  A repo that is deleted whole counts commits on every local branch, a work tree only its `HEAD`.
  """
  def of(path, runner \\ &__MODULE__.run/2) do
    dir = if match?({:ok, %{type: :directory}}, File.lstat(path)), do: path, else: Path.dirname(path)

    with true <- File.dir?(dir),
         {:ok, top} <- runner.(dir, ["rev-parse", "--show-toplevel"]) do
      top = String.trim(top)

      %{
        "repo" => top,
        "dirty" => count_lines(runner.(dir, ["status", "--porcelain", "--", path])),
        "unpushed" => unpushed(top, path, runner)
      }
    else
      _ -> nil
    end
  end

  @doc "Does the state show anything a delete would lose?"
  def at_risk?(nil), do: false
  def at_risk?(%{"dirty" => d, "unpushed" => u}), do: d > 0 or u > 0

  defp unpushed(top, path, runner) do
    whole_repo = Path.expand(path) == top and File.dir?(Path.join(top, ".git"))
    tips = if whole_repo, do: "--branches", else: "HEAD"

    case runner.(top, ["rev-list", "--count", tips, "--not", "--remotes"]) do
      {:ok, out} -> out |> String.trim() |> Integer.parse() |> count_or_unknown()
      _ -> 1
    end
  end

  # an unreadable answer counts as "something would be lost", never as clean
  defp count_or_unknown({n, _}), do: n
  defp count_or_unknown(:error), do: 1

  defp count_lines({:ok, out}), do: out |> String.split("\n", trim: true) |> length()
  defp count_lines(_), do: 1
end
