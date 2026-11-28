defmodule Polianka.Sandbox.AdminOverlays do
  @moduledoc false

  # The pointers of every linked tree that exists at launch stay read-only, though the session writes the rest of
  # `.git/worktrees` to commit: a rewritten `commondir`, `gitdir` or tree `.git` file would send the hub's own git
  # runs to a repo the session controls (its config can run commands), and `polianka-owner` names the tree's owner.
  # Trees made after the launch are covered by `Trees.verify_admin!/1` instead.
  @admin_files ~w(commondir gitdir config.worktree polianka-owner)
  def for_repos(_repos, nil), do: []

  def for_repos(repos, topic) do
    for g <- repos,
        dir = Path.join([g, ".git", "worktrees"]),
        {:ok, names} <- [File.ls(dir)],
        name <- names,
        admin = Path.join(dir, name),
        topic_tree?(admin, topic),
        item <- admin_items(admin),
        do: {item, "worktree admin pointers (hub-owned)"}
  end

  # one topic's trees only: a repo can have hundreds, and each overlay is a bind in the launch command
  defp topic_tree?(admin, topic) do
    case File.read(Path.join(admin, "polianka-owner")) do
      {:ok, body} -> String.contains?("\n" <> body, "\ntopic #{topic}\n")
      _ -> false
    end
  end

  defp admin_items(admin) do
    files = for f <- @admin_files, do: Path.join(admin, f)

    tree_git =
      with {:ok, g} <- File.read(Path.join(admin, "gitdir")),
           dotgit = String.trim(g),
           {:ok, %{type: :regular}} <- File.lstat(dotgit) do
        [dotgit]
      else
        _ -> []
      end

    files ++ tree_git
  end
end
