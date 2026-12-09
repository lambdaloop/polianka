defmodule Polianka.TopicNode.HalfLoad do
  @moduledoc """
  A topic node VM that a hot load left half-loaded.

  scripts/hot_load.exs loads the decision modules from the new release before it decides, so an applied
  load that then fails, or answers "needs a restart", leaves the decision code new and the rest of the VM old.
  Such a node is marked here and refuses applied loads until its VM restarts: the mark lives in
  `:persistent_term`, so a restart clears it. Checks (`apply` false) still run.
  """

  @doc "Refuse an applied load (`apply?` true) on a node marked half-loaded: `:ok`, or `{:error, message}`."
  def check(id, true) do
    case reason(id) do
      nil -> :ok
      why -> {:error, "needs a restart: topic node #{id} is half-loaded (#{why}); no further loads until it restarts"}
    end
  end

  def check(_id, _apply?), do: :ok

  @doc "Mark node `id` half-loaded because of `reason`. The first reason is kept."
  def mark(id, reason) do
    if reason(id) == nil, do: :persistent_term.put({__MODULE__, id}, String.slice(to_string(reason), 0, 300))
    :ok
  end

  @doc "Why node `id` is half-loaded, or nil."
  def reason(id), do: :persistent_term.get({__MODULE__, id}, nil)

  @doc false
  def clear(id), do: :persistent_term.erase({__MODULE__, id})
end
