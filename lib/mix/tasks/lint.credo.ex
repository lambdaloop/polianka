defmodule Mix.Tasks.Lint.Credo do
  @shortdoc "credo diff against the merge base, reading the base from a git archive instead of a clone"
  @moduledoc """
  `mix lint.credo --base REF [credo switches]`: `mix credo diff --from-git-merge-base REF`, but the base tree is
  exported with `git archive` (only `.credo.exs` and the top-level paths its `included` names) into a temporary
  directory and handed to credo as `--from-dir`. credo's own merge-base mode clones the whole repository and checks
  out every file (60 s on a loaded node over NFS, against 11 s for the export) and never removes the clone.
  The diff itself is credo's: same analysis of both trees, same rule for which issues are new.
  """
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {base, rest} = split_base(args, [])
    sha = merge_base(base)
    dir = Path.join(System.tmp_dir!(), "lint-credo-#{String.slice(sha, 0, 12)}-#{System.unique_integer([:positive])}")

    try do
      export!(sha, dir, File.cwd!())
      Mix.Task.run("credo", ["diff", "--from-dir", dir | rest])
    after
      File.rm_rf(dir)
    end
  end

  # `--base REF` is ours, everything else goes to credo as given
  defp split_base(["--base", base | rest], seen), do: {base, Enum.reverse(seen, rest)}
  defp split_base([arg | rest], seen), do: split_base(rest, [arg | seen])
  defp split_base([], seen), do: {"main", Enum.reverse(seen)}

  defp merge_base(base) do
    case git(File.cwd!(), ["merge-base", base, "HEAD"]) do
      {out, 0} -> String.trim(out)
      {out, _} -> Mix.raise("lint.credo: no merge base with #{base}: #{String.trim(out)}")
    end
  end

  @doc "Writes the files credo reads at `sha` of the repo at `repo` (`.credo.exs` and its `included` top paths) into `dir`."
  def export!(sha, dir, repo) do
    File.mkdir_p!(dir)
    tar = dir <> ".tar"

    try do
      case git(repo, ["archive", "--format=tar", "-o", tar, sha, "--" | paths(sha, repo)]) do
        {_, 0} -> :ok
        {out, _} -> Mix.raise("lint.credo: git archive #{sha} failed: #{String.trim(out)}")
      end

      case System.cmd("tar", ["-xf", tar, "-C", dir], stderr_to_stdout: true, env: []) do
        {_, 0} -> :ok
        {out, _} -> Mix.raise("lint.credo: tar failed: #{String.trim(out)}")
      end
    after
      File.rm(tar)
    end
  end

  @doc """
  The tracked top-level paths of `sha` that credo needs: `.credo.exs` and the first segment of every `included` entry,
  or the whole tree when an entry is not a plain path (a regex or glob credo would match anywhere).
  """
  def paths(sha, repo) do
    {listing, 0} = git(repo, ["ls-tree", "--name-only", sha])
    top = String.split(listing, "\n", trim: true)

    case included(sha, repo) do
      {:ok, entries} ->
        wanted = [".credo.exs" | Enum.map(entries, &(&1 |> Path.split() |> hd()))]
        Enum.filter(top, &(&1 in wanted))

      :all ->
        top
    end
  end

  defp included(sha, repo) do
    with {text, 0} <- git(repo, ["show", "#{sha}:.credo.exs"]),
         {%{configs: configs}, _} <- Code.eval_string(text),
         entries = Enum.flat_map(configs, &(get_in(&1, [:files, :included]) || [])),
         true <- entries != [] and Enum.all?(entries, &plain_path?/1) do
      {:ok, entries}
    else
      _ -> :all
    end
  end

  defp plain_path?(entry), do: is_binary(entry) and not String.contains?(entry, ["*", "?", "[", "{"])

  defp git(repo, args), do: System.cmd("git", args, cd: repo, stderr_to_stdout: true, env: [])
end
