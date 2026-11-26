defmodule Polianka.Worktrees.LandCheck do
  @moduledoc """
  The check a land runs. A caller's `check` argument wins and gets two minutes. With none, the repo's own check
  runs: git config `polianka.landcheck`, else the tree's `scripts/land_check.sh` (polianka-elixir: `mix lint`,
  then the partitioned suite). Whole-suite checks take minutes, so the repo's check gets an hour.
  """
  alias Polianka.Worktrees.Git

  @caller_timeout 120_000
  @repo_timeout 3_600_000

  @doc "`{command | nil, timeout_ms}` for a land of `tree` into `repo`."
  def resolve(check, repo, tree) do
    if check in [nil, ""], do: repo_check(repo, tree), else: {to_string(check), @caller_timeout}
  end

  defp repo_check(repo, tree) do
    cfg = Polianka.Config.repo(repo, :land_check) || git_config(repo)

    cond do
      cfg != "" -> {cfg, @repo_timeout}
      File.regular?(Path.join(tree, "scripts/land_check.sh")) -> {"scripts/land_check.sh", @repo_timeout}
      true -> {nil, @caller_timeout}
    end
  end

  defp git_config(repo), do: (case Git.code(repo, ["config", "--get", "polianka.landcheck"]) do {:ok, 0, o} -> String.trim(o); _ -> "" end)
end
