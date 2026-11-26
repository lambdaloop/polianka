defmodule Polianka.Access.GitDirs do
  @moduledoc """
  The one place that names the git paths a commit writes: the shared object store plus the ref and
  reflog dirs of a worktree branch prefix (`polianka/wt/<topic>`, every topic when none). Hooks,
  config, packed-refs and other refs are never in the list. Used by the sandbox (commit grants)
  and the worktree tool (session worktree dirs).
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
end
