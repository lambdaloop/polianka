defmodule Polianka.Lint.Git do
  @moduledoc "Git helpers for the lint tasks: changed files and file content at a base ref."
  alias Polianka.Persist.Raw

  @doc "Merge base of `ref` and HEAD. Raises when there is none (a shallow clone would make the diff compare against nothing)."
  def base(ref) do
    case System.cmd("git", ["merge-base", ref, "HEAD"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      {out, _} -> raise("lint: no merge base between #{ref} and HEAD (shallow clone?): #{String.trim(out)}")
    end
  end

  @doc "Paths added or modified since the merge base of `ref` (working tree included) matching `glob` (a git pathspec)."
  def changed_files(ref, glob) do
    {out, 0} = diff(["--name-only", "--diff-filter=AM", base(ref), "--", glob])
    {untracked, 0} = System.cmd("git", ["ls-files", "--others", "--exclude-standard", "--", glob])

    (String.split(out, "\n", trim: true) ++ String.split(untracked, "\n", trim: true))
    |> Enum.uniq()
    |> Enum.filter(&File.regular?/1)
  end

  @doc """
  Every path touched since the merge base of `ref`: added, changed or deleted (working tree included, a rename as a
  delete and an add) and untracked.
  """
  def touched_files(ref) do
    {out, 0} = diff(["--name-only", "--no-renames", "-z", base(ref)])
    {untracked, 0} = System.cmd("git", ["ls-files", "-z", "--others", "--exclude-standard"], env: [])
    Enum.uniq(String.split(out, <<0>>, trim: true) ++ String.split(untracked, <<0>>, trim: true))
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
    {out, 0} = diff(["-U0", "--no-color", base(ref), "--", glob])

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

  # `git diff` refreshes the index it reads and rewrites it, which takes .git/index.lock in the shared
  # checkout. A concurrent checkout or commit then fails with "index.lock: File exists". Diffing against
  # a private copy of the index leaves the checkout's own index untouched. GIT_OPTIONAL_LOCKS=0 is not
  # enough: git 2.43 `git diff` still refreshes and rewrites the index with it set.
  defp diff(args) do
    tmp = Path.join(System.tmp_dir!(), "pe-lint-index-#{:os.getpid()}-#{System.unique_integer([:positive])}")
    index = git_index()
    if File.exists?(index), do: Raw.copy!(:scratch, index, tmp)

    try do
      System.cmd("git", ["diff" | args], env: [{"GIT_INDEX_FILE", tmp}])
    after
      File.rm(tmp)
    end
  end

  defp git_index do
    {out, 0} = System.cmd("git", ["rev-parse", "--git-path", "index"])
    Path.expand(String.trim(out))
  end
end
