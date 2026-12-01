defmodule Polianka.Worktrees.TreeList do
  @moduledoc """
  Pure helpers for the `git worktree list --porcelain` output and for the poll's failure backoff.
  Split out of `Repo` so that module stays under the size limit.
  """

  @doc "`{path, head}` for every tree in the porcelain output."
  def heads(out), do: pairs(out, "HEAD ")

  @doc "`{path, branch}` for every tree in the porcelain output (`nil` for a detached one)."
  def branches(out), do: pairs(out, "branch ")

  defp pairs(out, prefix) do
    for block <- String.split(out, "\n\n", trim: true),
        lines = String.split(block, "\n", trim: true),
        "worktree " <> path <- Enum.take(lines, 1) do
      {path, Enum.find_value(lines, &strip(&1, prefix))}
    end
  end

  defp strip(line, prefix) do
    if String.starts_with?(line, prefix), do: String.replace_prefix(line, prefix, "")
  end

  @doc "A failing list is retried after 2x, 4x, ... the poll interval, up to `max_ms`."
  def backoff(fails, base_ms, max_ms) when fails >= 1, do: min(base_ms * Integer.pow(2, min(fails, 20)), max_ms)
end
