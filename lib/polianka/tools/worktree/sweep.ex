defmodule Polianka.Tools.Worktree.Sweep do
  @moduledoc """
  The manager's sweep: lists what can be deleted per repo and writes the delete plan.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git

  # ------------------------------------------------------------------ sweep (spec rule 5)

  # The manager's one list of what can be deleted, per repo. Offered for one delete card: a tree that is merged into
  # its repo's main branch, clean, and owned by a session that is no longer running; a merged branch with no tree.
  # Shown and never offered: trees with unmerged or uncommitted work, trees of running sessions, broken trees, and
  # strays. Nothing is deleted here: the approved run of scripts/sweep-delete.sh deletes from the plan this writes
  # and re-checks each item first.
  @doc false
  def sweep(ctx) do
    if ctx[:role] != "manager",
      do:
        Util.fail(
          "manager_only",
          "hub_worktree sweep is the manager's: it lists every repo's trees for one delete card"
        )

    rows = Trees.known_repos(ctx) |> Enum.flat_map(&sweep_scan/1)
    offered = Enum.filter(rows, &(&1.verdict == :offer))
    script = sweep_script(ctx)
    cwd = Path.dirname(Path.dirname(script))
    dir = Path.join(Trees.dev(ctx), "sweep")
    File.mkdir_p!(dir)
    plan = Path.join(dir, "plan-#{System.system_time(:second)}.tsv")
    Raw.write!(:export, plan, Enum.map_join(offered, &plan_line/1))
    repos = rows |> Enum.map(& &1.repo) |> Enum.uniq()
    argv = ["sh", script, plan]
    trees = for r <- offered, r.kind == :tree, do: r.path
    paths = [dir | trees] ++ Enum.map(repos, &Path.join(&1, ".git"))
    n_trees = Enum.count(offered, &(&1.kind == :tree))
    n_branches = Enum.count(offered, &(&1.kind == :branch))
    kb = offered |> Enum.map(&(&1.kb || 0)) |> Enum.sum()

    text =
      [
        "Sweep of #{length(repos)} repo#{Util.pl(length(repos))}. Offered for one delete card: #{n_trees} tree#{Util.pl(n_trees)} and #{n_branches} branch#{Util.pl(n_branches)}, #{kb} KB.",
        Enum.map(offered, &sweep_line("offer", &1)),
        Enum.map(rows -- offered, &sweep_line(to_string(&1.verdict), &1)),
        "Plan: #{plan}. Delete card: hub_run_approved argv #{Enum.join(argv, " ")}, class data_delete, cwd #{cwd}, paths #{Enum.join(paths, " ")}."
      ]
      |> List.flatten()
      |> Enum.join("\n")

    %{text: text, plan: plan, argv: argv, cwd: cwd, paths: paths, offered: length(offered)}
  end

  defp sweep_scan(repo) do
    case Trees.main_branch(repo) do
      nil ->
        []

      main ->
        owners = Trees.owner_files(repo)
        merged = Trees.merged_branches(repo)
        trees = Enum.filter(Trees.trees_of(repo), &String.starts_with?(&1.branch || "", "polianka/wt/"))
        have = MapSet.new(trees, & &1.branch)

        tree_rows =
          Enum.map(trees, &sweep_tree(repo, main, &1, Map.get(owners, Trees.real(&1.path)) || %{}, merged))

        branch_rows =
          for b <- Enum.sort(MapSet.to_list(merged)), not MapSet.member?(have, b), do: sweep_branch(repo, main, b)

        tree_rows ++ branch_rows ++ sweep_strays(repo, trees)
    end
  end

  defp sweep_tree(repo, main, t, owner, merged) do
    sid = owner["session"]
    head = git_out(t.path, ["rev-parse", "HEAD"])
    dirty = git_out(t.path, ["status", "--porcelain"]) != ""

    verdict =
      cond do
        session_alive?(sid) -> :running
        sid == nil -> :old_layout
        head == nil -> :broken
        not MapSet.member?(merged, t.branch) -> :unmerged
        dirty -> :uncommitted
        true -> :offer
      end

    %{
      verdict: verdict,
      kind: :tree,
      repo: repo,
      main: main,
      path: t.path,
      branch: t.branch,
      sha: head,
      owner: sid,
      name: String.replace_prefix(t.branch, "polianka/wt/", ""),
      kb: du_kb(t.path)
    }
  end

  defp sweep_branch(repo, main, b) do
    %{
      verdict: :offer,
      kind: :branch,
      repo: repo,
      main: main,
      path: "-",
      branch: b,
      sha: git_out(repo, ["rev-parse", "refs/heads/#{b}"]),
      owner: nil,
      name: b,
      kb: 0
    }
  end

  defp sweep_strays(repo, trees) do
    known = MapSet.new(trees, &Trees.real(&1.path))

    case File.ls(Trees.wt_dir(repo)) do
      {:ok, names} ->
        names
        |> Enum.map(&Trees.real(Path.join(Trees.wt_dir(repo), &1)))
        |> Enum.filter(&(File.dir?(&1) and not MapSet.member?(known, &1)))
        |> Enum.map(
          &%{
            verdict: :stray,
            kind: :stray,
            repo: repo,
            main: nil,
            path: &1,
            branch: nil,
            sha: nil,
            owner: nil,
            name: Path.basename(&1),
            kb: du_kb(&1)
          }
        )

      _ ->
        []
    end
  end

  # a session is running while its process is registered on this edge (the key runtime.ex uses for a live session)
  defp session_alive?(nil), do: false
  defp session_alive?(sid), do: Registry.lookup(Polianka.Registry, {:session, sid}) != []

  # the delete script is the polianka-elixir checkout's: the known repo with that name
  defp sweep_script(ctx) do
    case Enum.find(Trees.known_repos(ctx), &(Path.basename(&1) == "polianka-elixir")) do
      nil ->
        Util.fail(
          "no_checkout",
          "no polianka-elixir checkout is known here, so the sweep cannot name its delete script"
        )

      repo ->
        Path.join(repo, "scripts/sweep-delete.sh")
    end
  end

  defp plan_line(r),
    do: Enum.join([to_string(r.kind), r.repo, r.main, r.path, r.branch, r.sha || "-", r.owner || "-"], "\t") <> "\n"

  defp sweep_line(tag, r),
    do:
      "  #{tag} #{r.kind} #{r.name} (#{Path.basename(r.repo)}) #{r.kb || 0} KB#{if r.owner, do: ", owner #{r.owner}", else: ""}"

  defp git_out(dir, args) do
    case Git.run(dir, args, timeout: 60_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  rescue
    _e in [ErlangError, ArgumentError, File.Error] -> nil
  end

  defp du_kb(path) do
    case System.cmd("du", ["-sk", path], stderr_to_stdout: true, env: Polianka.SafeEnv.env()) do
      {out, 0} -> out |> String.split() |> hd() |> String.to_integer()
      _ -> nil
    end
  rescue
    _e in [ErlangError, ArgumentError] -> nil
  end
end
