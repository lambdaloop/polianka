defmodule Polianka.Worktrees.LandCheck do
  @moduledoc """
  The check a land runs. A caller's `check` argument wins and gets two minutes. With none, the repo's own check
  runs: git config `polianka.landcheck`, else the tree's `scripts/land_check.sh` (polianka-elixir: `mix lint`,
  then the partitioned suite). Whole-suite checks take minutes, so the repo's check gets an hour.
  """
  alias Polianka.Worktrees.Git

  @doc "`{command | nil, timeout_ms}` for a land of `tree` into `repo`."
  def resolve(check, repo, tree) do
    if check in [nil, ""],
      do: repo_check(repo, tree),
      else: {to_string(check), Polianka.Config.get(:land_check_caller_ms)}
  end

  defp repo_check(repo, tree) do
    cfg = Polianka.Config.repo(repo, :land_check) || git_config(repo)

    cond do
      cfg != "" ->
        {cfg, Polianka.Config.get(:land_check_repo_ms)}

      File.regular?(Path.join(tree, "scripts/land_check.sh")) ->
        {"scripts/land_check.sh", Polianka.Config.get(:land_check_repo_ms)}

      true ->
        {nil, Polianka.Config.get(:land_check_caller_ms)}
    end
  end

  defp git_config(repo),
    do:
      (case Git.code(repo, ["config", "--get", "polianka.landcheck"]) do
         {:ok, 0, o} -> String.trim(o)
         _ -> ""
       end)
end
