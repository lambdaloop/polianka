defmodule Polianka.Worktrees.Migrate do
  @moduledoc """
  One-shot move of first-layout session trees (`<repo>/var/worktrees/<name>` on `pe/<session>`) into the git-only
  layout (`<repo>/dev/worktrees/<name>` on `polianka/wt/<topic>/<name>` with an owner line). `list` still shows
  first-layout trees read-only as `old_layout` (`Worktrees.State.old_layout/2`) and `sweep` never offers them: run
  `mix worktrees.migrate` once per repo to move them (dry run by default, `--apply` to change anything).

  Per tree: a branch already merged into main whose folder is clean (or gone) is removed with its branch, anything
  else is moved with `git worktree move` and renamed with `git branch -m`, so unlanded work survives. A tree whose
  target path or branch exists is skipped with the reason. Running it again finds no first-layout tree.
  """
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees.Git

  @type step :: %{
          path: String.t(),
          branch: String.t(),
          action: :remove | :move | :skip,
          to_path: String.t() | nil,
          to_branch: String.t() | nil,
          reason: String.t()
        }

  @doc "A tree of the first layout: a `pe/` branch or a folder under `var/worktrees`."
  @spec legacy?(map) :: boolean
  def legacy?(t), do: String.starts_with?(t.branch || "", "pe/") or String.contains?(t.path || "", "/var/worktrees/")

  @doc "The first-layout trees of `repo`, each with what `run/3` would do."
  @spec plan(String.t(), String.t()) :: [step]
  def plan(repo, topic) do
    trees = trees(repo)
    main = Trees.main_branch(repo)
    taken = MapSet.new(trees, & &1.path)
    for t <- trees, legacy?(t), do: step(repo, topic, main, taken, t)
  end

  # always git's own list: the migration must not depend on a running Worktrees.Repo cache
  defp trees(repo) do
    case Git.run(repo, ["worktree", "list", "--porcelain"], timeout: 60_000) do
      {:ok, o} -> Git.parse_worktrees(o)
      _ -> []
    end
  end

  defp step(repo, topic, main, taken, t) do
    name = Path.basename(t.path)
    to_path = Path.join(Trees.wt_dir(repo), name)
    to_branch = "polianka/wt/#{topic}/#{name}"
    base = %{path: t.path, branch: t.branch, to_path: to_path, to_branch: to_branch}

    cond do
      merged?(repo, main, t.branch) and clean?(t) ->
        Map.merge(base, %{action: :remove, reason: "landed and clean"})

      MapSet.member?(taken, to_path) or File.exists?(to_path) ->
        Map.merge(base, %{action: :skip, reason: "#{to_path} exists"})

      branch?(repo, to_branch) ->
        Map.merge(base, %{action: :skip, reason: "branch #{to_branch} exists"})

      true ->
        Map.merge(base, %{action: :move, reason: "unlanded or dirty work is kept"})
    end
  end

  @doc "Do the plan (`apply?` false: nothing changes). Returns `[{step, :ok | {:error, term} | :dry}]`."
  @spec run(String.t(), String.t(), boolean) :: [{step, :ok | :dry | {:error, term}}]
  def run(repo, topic, apply? \\ false) do
    for s <- plan(repo, topic), do: {s, if(apply?, do: apply_step(repo, s), else: :dry)}
  end

  defp apply_step(_repo, %{action: :skip}), do: :ok

  defp apply_step(repo, %{action: :remove} = s) do
    with {:ok, _} <- remove(repo, s.path), {:ok, _} <- Git.run(repo, ["branch", "-d", s.branch]), do: :ok
  end

  defp apply_step(repo, %{action: :move} = s) do
    File.mkdir_p!(Path.dirname(s.to_path))

    with {:ok, _} <- Git.run(repo, ["worktree", "move", s.path, s.to_path]),
         {:ok, _} <- Git.run(repo, ["branch", "-m", s.branch, s.to_branch]) do
      owner(s)
    end
  end

  # the owner line names the session of the old `pe/<session>` branch, so a live session keeps its tree "in_use"
  defp owner(s) do
    session = String.replace_prefix(s.branch, "pe/", "")
    topic = s.to_branch |> String.split("/") |> Enum.at(2)
    Git.write_owner(s.to_path, session, topic)
  end

  defp remove(repo, path) do
    if File.exists?(path), do: Git.run(repo, ["worktree", "remove", path]), else: Git.run(repo, ["worktree", "prune"])
  end

  defp merged?(_repo, nil, _branch), do: false

  # Landed means main moved past the branch. A branch still at main's tip may be a session's
  # fresh tree with no commit yet, so it is kept (moved) rather than removed.
  defp merged?(repo, main, branch) do
    match?({:ok, _}, Git.run(repo, ["merge-base", "--is-ancestor", branch, main], lock: false)) and
      Git.rev(repo, branch, lock: false) != Git.rev(repo, main, lock: false)
  end

  defp clean?(t) do
    not File.exists?(t.path) or match?({:ok, ""}, Git.run(t.path, ["status", "--porcelain"], lock: false))
  end

  defp branch?(repo, b),
    do: match?({:ok, _}, Git.run(repo, ["rev-parse", "--verify", "-q", "refs/heads/" <> b], lock: false))
end
