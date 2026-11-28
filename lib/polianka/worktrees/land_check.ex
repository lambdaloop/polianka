defmodule Polianka.Worktrees.LandCheck do
  @moduledoc """
  The check a land runs. The manager's `check` argument wins and gets two minutes. With none, the repo's own check
  runs: git config `polianka.landcheck`, else the repo's `scripts/land_check.sh` (polianka-elixir: `mix lint`,
  then the partitioned suite). Whole-suite checks take minutes, so the repo's check gets an hour.

  A session's tree is its own to write, and the check runs unsandboxed on the hub host, so only the manager may
  name a check, and a session's land runs the main checkout's copy of the script, never the tree's.
  """
  alias Polianka.Tools.Worktree
  alias Polianka.Worktrees.Git

  @doc """
  Refuses a caller-named check from anyone but the manager: the command would run outside the sandbox.
  """
  def caller_check!(ctx, check) do
    if check not in [nil, ""] and not Worktree.manager?(ctx),
      do:
        Polianka.Tools.Worktree.Util.fail(
          "manager_only",
          "a check command runs on the hub host outside your sandbox, so only the manager may name one. Leave `check` out: the repo's own check runs on your land, and `tests` says what you ran."
        )

    :ok
  end

  @doc "`{command | nil, timeout_ms}` for a land of `tree` into `repo` (`trusted?`: the caller is the manager)."
  def resolve(check, repo, tree, trusted? \\ true) do
    if check in [nil, ""],
      do: repo_check(repo, tree, trusted?),
      else: {to_string(check), Polianka.Config.get(:land_check_caller_ms)}
  end

  defp repo_check(repo, tree, trusted?) do
    cfg = Polianka.Config.repo(repo, :land_check) || git_config(repo)

    cond do
      cfg != "" ->
        {cfg, Polianka.Config.get(:land_check_repo_ms)}

      script = script(repo, tree, trusted?) ->
        {script, Polianka.Config.get(:land_check_repo_ms)}

      true ->
        {nil, Polianka.Config.get(:land_check_caller_ms)}
    end
  end

  # a session's land runs the main checkout's script (trusted: sessions cannot write it), not the tree's own copy
  defp script(_repo, tree, true) do
    if File.regular?(Path.join(tree, "scripts/land_check.sh")), do: "scripts/land_check.sh"
  end

  defp script(repo, _tree, false) do
    path = Path.join(repo, "scripts/land_check.sh")
    if File.regular?(path), do: "sh " <> shell_quote(path)
  end

  defp shell_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  defp git_config(repo),
    do:
      (case Git.code(repo, ["config", "--get", "polianka.landcheck"]) do
         {:ok, 0, o} -> String.trim(o)
         _ -> ""
       end)
end
