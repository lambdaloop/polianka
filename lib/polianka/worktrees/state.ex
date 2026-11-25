defmodule Polianka.Worktrees.State do
  @moduledoc """
  The derived state of a tree in `hub_worktree list`: in_use (owner session alive), landed (branch merged into main),
  old_layout (no owner line, or a first-layout tree on `pe/<session>` under `var/worktrees`), else stray (owner gone,
  work not landed). Old-layout trees are never stray, so sweep never offers them.
  """

  @doc "State of one listed tree row (string keys: owner, landed)."
  def state_of(w) do
    cond do
      session_alive?(w["owner"]) -> "in_use"
      w["landed"] -> "landed"
      w["owner"] == nil -> "old_layout"
      true -> "stray"
    end
  end

  # a tree of the first layout: a `pe/` branch or a folder under `var/worktrees`
  defp old_layout_tree?(t),
    do: String.starts_with?(t.branch || "", "pe/") or String.contains?(t.path || "", "/var/worktrees/")

  @doc "The read-only list rows of a repo's first-layout trees (never stray, never swept)."
  def old_layout(repo, trees), do: for(t <- trees, old_layout_tree?(t), do: row(repo, t))

  defp row(repo, t) do
    %{"name" => Path.basename(t.path), "path" => t.path, "branch" => t.branch, "repo" => repo, "owner" => nil,
      "purpose" => nil, "created_at" => nil, "base_commit" => nil, "landed" => false, "prunable" => t.prunable,
      "present" => File.exists?(t.path), "dirty" => false, "state" => "old_layout"}
  end

  # a session is running while its process is registered on this edge
  defp session_alive?(nil), do: false
  defp session_alive?(sid), do: Registry.lookup(Polianka.Registry, {:session, sid}) != []
end
