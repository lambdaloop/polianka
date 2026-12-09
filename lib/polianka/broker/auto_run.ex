defmodule Polianka.Broker.AutoRun do
  @moduledoc """
  The one host command a session may run with no card: fast-forwarding its own branch into the main checkout.

  Tests, lint and the other gates run inside the session sandbox (`scripts/gate.sh`), so no host bound covers them.
  A request matches `own_merge` only when all of these hold:

    * argv is `git merge --ff-only <branch>` or `git -C <main checkout> merge --ff-only <branch>`, with no paths;
    * the cwd is the main checkout of the repo (the folder whose `.git` is the common git dir);
    * `<branch>` is under `polianka/wt/`, is checked out in a worktree, and that worktree is owned by the session;
    * the worktree's gate stamp (`tmp/gate-stamp.json`, written by `scripts/gate.sh` on a clean tree) names the
      branch tip commit with result PASS.

    `--ff-only` makes git refuse anything but a fast-forward, so the merge itself cannot rewrite main.

  A request of class publish, data_delete or upload never matches, and nor does any other argv. The broker
  reads the class from the argv (`Polianka.Broker.Check.kind/2`): a plain `git merge` is class `jobs`, the default
  kind, so `jobs` (like no class) is eligible. The bound is checked after the class checks, so it never overrides a
  refusal.

  When the merge is refused because main moved after the gate, `Polianka.Broker.Land` takes over: it rebases onto
  main, re-runs the gate and merges again (never forced), or tells the session once why it could not.

  A bounded run keeps its broker record: `approver` is `"auto: own_merge"`, `decided` is `"auto_bounded"` and
  `bound` is `"own_merge"`. It runs through the same path as a granted run (honest result, Jobs row).
  """
  alias Polianka.Worktrees.Git

  @stamp "tmp/gate-stamp.json"
  @branch_prefix "polianka/wt/"

  @doc """
  The bound name a request matches for `session`, or nil. `opts[:owner]` maps a tree path to its owner line
  (default `Polianka.Worktrees.Git.owner_info/1`).
  """
  def bound(r, session, opts \\ [])

  def bound(%{"class" => class} = r, session, opts) when class in [nil, "", "jobs"] and is_binary(session) do
    owner = opts[:owner] || (&Git.owner_info/1)
    if own_merge?(r, session, owner), do: "own_merge", else: nil
  end

  def bound(_r, _session, _opts), do: nil

  @doc "The broker record for a bounded run: approver, decision and bound name, shown in the audit row and Jobs."
  def mark(rec, bound) do
    Map.merge(rec, %{"approver" => "auto: " <> bound, "decided" => "auto_bounded", "bound" => bound})
  end

  @doc """
  Where a bounded merge request lands: `{:ok, %{main, branch, tree}}` (the main checkout, the branch and the
  worktree that has it checked out), or `:error` when the request is not shaped like an own-branch merge.
  """
  def target(r) do
    with {:ok, main, branch} <- request_repo(r),
         {:ok, tree} <- branch_tree(main, branch) do
      {:ok, %{main: main, branch: branch, tree: tree}}
    end
  end

  @doc "The gate stamp of a worktree (`tmp/gate-stamp.json`) as `{:ok, map}` with its commit and result, or `:error`."
  def stamp(tree) do
    with {:ok, body} <- File.read(Path.join(tree, @stamp)),
         {:ok, %{"commit" => _, "result" => _} = st} <- Jason.decode(body) do
      {:ok, st}
    else
      _ -> :error
    end
  end

  defp own_merge?(r, session, owner) do
    with {:ok, main, branch} <- request_repo(r),
         {:ok, tree} <- branch_tree(main, branch) do
      owned_by?(owner.(tree), session) and gate_passed?(tree, branch, main)
    else
      _ -> false
    end
  end

  # the main checkout the request merges into, and the branch: cwd and the git -C target must both be main
  defp request_repo(%{"cwd" => cwd, "argv" => argv} = r) when is_binary(cwd) and cwd != "" do
    cwd = Path.expand(cwd)

    with true <- (r["paths"] || []) == [],
         {:ok, dir, branch} <- merge_request(argv, cwd),
         {:ok, main} <- main_checkout(cwd),
         {:ok, ^main} <- main_checkout(dir) do
      {:ok, main, branch}
    else
      _ -> :error
    end
  end

  defp request_repo(_r), do: :error

  # git merge --ff-only <branch>, run in cwd or with -C <dir>
  defp merge_request(["git", "merge", "--ff-only", branch], cwd), do: branch_ok(branch, cwd)

  defp merge_request(["git", "-C", dir, "merge", "--ff-only", branch], cwd) when is_binary(dir),
    do: branch_ok(branch, Path.expand(dir, cwd))

  defp merge_request(_argv, _cwd), do: :error

  defp branch_ok(branch, dir) when is_binary(branch) do
    if String.starts_with?(branch, @branch_prefix) and not String.contains?(branch, ["..", "~", "^", ":", " "]),
      do: {:ok, dir, branch},
      else: :error
  end

  defp branch_ok(_branch, _dir), do: :error

  # the main checkout: dir is its top level, and the common git dir is <top>/.git (git prints both real paths)
  defp main_checkout(dir) do
    with {:ok, top} <- git(dir, ["rev-parse", "--show-toplevel"]),
         {:ok, common} <- git(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"]),
         ^top <- Path.dirname(common) do
      {:ok, top}
    else
      _ -> :error
    end
  end

  # the worktree that has `branch` checked out
  defp branch_tree(main, branch) do
    with {:ok, out} <- git(main, ["worktree", "list", "--porcelain"]) do
      out |> String.split("\n\n", trim: true) |> Enum.find_value(:error, &worktree_for(&1, branch))
    end
  end

  defp worktree_for(block, branch) do
    lines = String.split(block, "\n", trim: true)

    case Enum.find(lines, &String.starts_with?(&1, "worktree ")) do
      "worktree " <> path -> if ("branch refs/heads/" <> branch) in lines, do: {:ok, path}, else: nil
      _ -> nil
    end
  end

  defp gate_passed?(tree, branch, main) do
    with {:ok, body} <- File.read(Path.join(tree, @stamp)),
         {:ok, %{"commit" => commit, "result" => "PASS"}} <- Jason.decode(body),
         {:ok, tip} <- git(main, ["rev-parse", "--verify", "-q", "refs/heads/" <> branch]) do
      commit == tip
    else
      _ -> false
    end
  end

  defp owned_by?(%{"session" => sid}, session), do: sid == session
  defp owned_by?(_owner, _session), do: false

  defp git(dir, args) do
    case Git.run(dir, args) do
      {:ok, out} -> {:ok, String.trim(out)}
      _ -> :error
    end
  end
end
