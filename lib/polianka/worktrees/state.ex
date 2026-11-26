defmodule Polianka.Worktrees.State do
  @moduledoc """
  The derived state of a tree in `hub_worktree list`: in_use (owner session alive), landed (branch merged into main),
  old_layout (no owner line), else stray (owner gone, work not landed). A tree without an owner line is never stray,
  so sweep never offers it. The first layout (`var/worktrees`, `pe/<session>`) is not read: `Worktrees.Migrate` moves it.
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

  # a session is running while its process is registered on this edge
  defp session_alive?(nil), do: false
  defp session_alive?(sid), do: Registry.lookup(Polianka.Registry, {:session, sid}) != []
end
