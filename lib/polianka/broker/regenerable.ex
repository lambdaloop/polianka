defmodule Polianka.Broker.Regenerable do
  @moduledoc """
  Places whose contents can be rebuilt, so a `data_delete` of them needs no approval: temp dirs,
  `~/.cache`, build output (`_build`, `deps`, `node_modules`, `target`, `__pycache__`), the asking
  session's own scratch dir, and `dev/worktrees/<name>` of a repo the session may write when the
  work tree is clean and everything in it is pushed.

  `reason/2` answers with the rule that matched (every path must match one) or nil.
  `ctx`: `:temp_dirs` (replaces the default temp dirs, for tests), `:home`, `:tmp` (extra temp dirs), `:scratch` (the session's scratch dirs), `:roots` (its
  writable roots) and `:git` (a `Polianka.Broker.GitState` runner).
  """
  alias Polianka.Broker.{Check, GitState}

  @build %{
    "_build" => "mix.exs",
    "deps" => "mix.exs",
    "target" => "Cargo.toml",
    "node_modules" => nil,
    "__pycache__" => nil
  }

  @doc "Why deleting all of `paths` needs no approval, or nil."
  def reason([_ | _] = paths, ctx) do
    reasons = Enum.map(paths, &one(&1, ctx))
    if Enum.all?(reasons, & &1), do: reasons |> Enum.uniq() |> Enum.join(", ")
  end

  def reason(_, _), do: nil

  defp one(path, ctx) do
    tmp(path, ctx) || cache(path, ctx) || build(path) || scratch(path, ctx) || worktree(path, ctx)
  end

  defp tmp(path, ctx) do
    dirs = ctx[:temp_dirs] || ["/tmp", System.tmp_dir!() | List.wrap(ctx[:tmp])]
    if Enum.any?(dirs, &below?(path, &1)), do: "temp dir"
  end

  defp cache(path, ctx) do
    home = ctx[:home] || System.user_home!()
    if below?(path, Path.join(home, ".cache")), do: "cache"
  end

  defp build(path), do: if(Enum.any?(ancestors(path), &artifact?/1), do: "build output")

  defp artifact?(p) do
    case Map.fetch(@build, Path.basename(p)) do
      {:ok, nil} -> true
      {:ok, marker} -> File.exists?(Path.join(Path.dirname(p), marker))
      :error -> false
    end
  end

  defp scratch(path, ctx),
    do: if(Enum.any?(List.wrap(ctx[:scratch]), &Check.inside?(path, &1)), do: "session scratch dir")

  defp worktree(path, ctx) do
    with [_, repo, wt] <- Regex.run(~r{^(.*)/dev/worktrees/([^/]+)(?:/|$)}, path),
         true <- repo != "" and writable?(Path.join([repo, "dev", "worktrees", wt]), repo, ctx) do
      wt_root = Path.join([repo, "dev", "worktrees", wt])
      clean_worktree(wt_root, ctx)
    else
      _ -> nil
    end
  end

  defp writable?(wt_root, repo, ctx),
    do: Enum.any?(List.wrap(ctx[:roots]), &(Check.inside?(wt_root, &1) or Check.inside?(repo, &1)))

  defp clean_worktree(wt_root, ctx) do
    cond do
      not File.exists?(wt_root) ->
        "worktree (already gone)"

      state = GitState.of(wt_root, ctx[:git] || (&GitState.run/2)) ->
        if(!GitState.at_risk?(state), do: "clean, pushed worktree")

      true ->
        nil
    end
  end

  defp below?(path, dir), do: path != dir and Check.inside?(path, dir)

  defp ancestors(path) do
    parent = Path.dirname(path)
    if parent == path, do: [], else: [path | ancestors(parent)]
  end
end
