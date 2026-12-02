defmodule Polianka.Access.GitDirs do
  @moduledoc """
  The one place that names the git paths a commit writes. A sandbox commit grant (`write_paths/1`)
  is the whole git dir: the checkout's `.git`, or a linked tree's admin dir plus the common dir, so
  refs, `packed-refs`, reflogs and `*.lock` files are all writable (git writes them outside any one
  branch dir). Hooks and config are never writable: the sandbox overlays them read-only.
  `branch_dirs/2` is the narrow set (objects, one branch prefix's refs and reflogs) that the worktree
  tool grants to session worktree dirs regardless of commit access.
  """

  @wt_prefix "polianka/wt"

  @doc "The branch prefix for a topic's worktrees (`polianka/wt/<topic>`, or all topics)."
  def branch_prefix(topic) when is_binary(topic) and topic != "", do: @wt_prefix <> "/" <> topic
  def branch_prefix(_), do: @wt_prefix

  @doc "Regex capturing the topic branch prefix from a HEAD file (`ref: refs/heads/polianka/wt/<topic>/..`)."
  def head_prefix(head) when is_binary(head) do
    case Regex.run(~r{^ref: refs/heads/(polianka/wt/[^/\s]+)/}m, head) do
      [_, prefix] -> prefix
      _ -> nil
    end
  end

  def head_prefix(_), do: nil

  @doc "Objects, branch refs and branch reflogs under the git common dir `common` for `prefix`."
  def branch_dirs(common, prefix) do
    [
      Path.join(common, "objects"),
      Path.join([common, "refs/heads", prefix]),
      Path.join([common, "logs/refs/heads", prefix])
    ]
  end

  @doc """
  The paths a commit grant binds for `git_dirs_of/2` output (`[dir]` or `[tree admin dir, common dir]`):
  each whole, one entry per root. Nested entries are merged later by the access planner.
  """
  def write_paths(dirs) when is_list(dirs), do: Enum.uniq(dirs)
end
