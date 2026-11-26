defmodule Polianka.Lint.Git do
  @moduledoc "Git helpers for the lint tasks: changed files and file content at a base ref."

  @doc "Merge base of `ref` and HEAD. Raises when there is none (a shallow clone would make the diff compare against nothing)."
  def base(ref) do
    case System.cmd("git", ["merge-base", ref, "HEAD"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      {out, _} -> Mix.raise("lint: no merge base between #{ref} and HEAD (shallow clone?): #{String.trim(out)}")
    end
  end

  @doc "Paths added or modified since the merge base of `ref` (working tree included) matching `glob` (a git pathspec)."
  def changed_files(ref, glob) do
    {out, 0} = System.cmd("git", ["diff", "--name-only", "--diff-filter=AM", base(ref), "--", glob])
    {untracked, 0} = System.cmd("git", ["ls-files", "--others", "--exclude-standard", "--", glob])

    (String.split(out, "\n", trim: true) ++ String.split(untracked, "\n", trim: true))
    |> Enum.uniq()
    |> Enum.filter(&File.regular?/1)
  end

  @doc "Content of `path` at the merge base of `ref`, `nil` when the file did not exist."
  def show(ref, path) do
    case System.cmd("git", ["show", "#{base(ref)}:#{path}"], stderr_to_stdout: true) do
      {out, 0} -> out
      _ -> nil
    end
  end

  @doc "Added lines of the diff since the merge base as `[{path, line_text}]`."
  def added_lines(ref, glob) do
    {out, 0} = System.cmd("git", ["diff", "-U0", "--no-color", base(ref), "--", glob])

    out
    |> String.split("\n")
    |> Enum.reduce({nil, []}, fn
      "+++ b/" <> path, {_, acc} -> {path, acc}
      "+++" <> _, {_, acc} -> {nil, acc}
      "+" <> text, {path, acc} when not is_nil(path) -> {path, [{path, text} | acc]}
      _, st -> st
    end)
    |> elem(1)
    |> Enum.reverse()
  end
end
