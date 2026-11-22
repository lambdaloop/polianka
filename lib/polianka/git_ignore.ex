defmodule Polianka.GitIgnore do
  @moduledoc """
  The one list of paths polianka never treats as a code change in a topic repo's main checkout.

  `.pi/` holds topic config (`.pi/hub.json`) and runtime state; edits there are not tracked code, so they
  never open the "tracked code changed outside access" card, never count as attribution, and never
  make a dirty-tree check fail. TS twin: ext/src/guards/ignored.ts (keep the lists equal).
  """

  @top_dirs [".pi"]

  @doc "Top-level directories whose changes are ignored."
  def top_dirs, do: @top_dirs

  @doc "True when the repo-relative path is (inside) an ignored top-level directory."
  def ignored?(path) when is_binary(path) do
    p = path |> String.trim_leading("./")
    Enum.any?(@top_dirs, &(p == &1 or String.starts_with?(p, &1 <> "/")))
  end

  def ignored?(_), do: false

  @doc "The paths that are real changes."
  def reject(paths), do: Enum.reject(paths, &ignored?/1)

  @doc "Git pathspecs that exclude the ignored directories (append after `--`)."
  def pathspecs, do: for(d <- @top_dirs, do: ":(exclude)" <> d)
end
