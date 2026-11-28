defmodule Polianka.Worktrees.Prune do
  @moduledoc """
  The periodic prune of stale polianka worktrees, and the dry run the manager lists (hub_worktree prune).

  A candidate is a `polianka/wt/` tree under its repo's `dev/worktrees`. It is pruned only when every check passes:
  it is not prunable, its directory exists, its working tree is clean (no modified or untracked files), no live
  session owns it, its branch is merged into main and points at its HEAD, and its last commit or its owner's
  creation is at least `worktree_prune_idle_days` old. Anything that cannot be read is kept. Each run writes a plan
  file, `var/log/worktree-prune/<stamp>.tsv`, with every candidate's verdict and reason.

  Apply (config `worktree_prune_apply`, default off) reads each tree again just before it removes it: the tree is
  renamed into `var/worktree-prune-trash/<stamp>/`, `git worktree prune` drops its admin entry, `git branch -d`
  deletes its branch (git refuses an unmerged branch), and the trash copy is deleted. A failed rename leaves the
  tree in place. The periodic run
  follows the config: a dry run unless apply is on. Trees outside dev/worktrees, the legacy var/worktrees layout and
  strays are never candidates.
  """
  use GenServer
  require Logger

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees.Git

  @vsn 1
  @first_ms 600_000
  @header "verdict\taction\trepo\tname\tbranch\tpath\thead\towner\tidle_days\treason"

  # ------------------------------------------------------------------ server

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @impl true
  def init(opts) do
    Process.send_after(self(), :run, Keyword.get(opts, :first_ms, @first_ms))
    {:ok, %{root: opts[:root]}}
  end

  @impl true
  def handle_info(:run, st) do
    if Polianka.Config.get(:worktree_prune_enabled) == true, do: background(st)
    Process.send_after(self(), :run, every_ms())
    {:noreply, st}
  end

  defp every_ms, do: (Polianka.Config.get(:worktree_prune_every_hours) || 24) * 3_600_000

  # the run is slow (git per candidate), so it goes to the worktree task pool, never into this process
  defp background(st) do
    Task.Supervisor.start_child(Polianka.Worktrees.Tasks, fn ->
      try do
        repos = Trees.known_repos(%{cwd: File.cwd!()})
        apply? = Polianka.Config.get(:worktree_prune_apply) == true
        r = run(repos: repos, apply: apply?, root: st.root)

        Logger.info(
          "worktree prune: #{length(r.rows)} trees checked, #{count(r.rows, :prune)} to prune, #{r.removed} removed (apply #{apply?}); plan #{r.plan}"
        )
      rescue
        e -> Logger.warning("worktree prune failed: #{Exception.message(e)}")
      end
    end)

    :ok
  catch
    :exit, _ -> :ok
  end

  # ------------------------------------------------------------------ decision (pure)

  @doc """
  The verdict for one tree from its facts: `{:prune, reason}` or `{:keep, reason}`. A fact that is missing or
  unreadable keeps the tree.
  """
  def decide(f) do
    cond do
      f.prunable -> {:keep, "git lists it prunable"}
      not f.dir? -> {:keep, "directory missing"}
      f.clean == nil -> {:keep, "git status failed"}
      f.clean == false -> {:keep, "uncommitted or untracked files"}
      f.owner_live -> {:keep, "owned by a live session"}
      f.head == nil -> {:keep, "HEAD unreadable"}
      not f.landed -> {:keep, "not merged into main"}
      f.idle_days == nil -> {:keep, "no commit or owner time"}
      f.idle_days < f.min_idle_days -> {:keep, "idle #{days(f.idle_days)} days, under #{f.min_idle_days}"}
      true -> {:prune, "merged, clean, idle #{days(f.idle_days)} days"}
    end
  end

  defp days(d), do: Float.round(d * 1.0, 1)

  # ------------------------------------------------------------------ run

  @doc """
  One pass over the repos. Returns `%{rows, plan, removed}`: `rows` has one map per candidate (verdict, action,
  reason, facts), `plan` is the TSV file written and `removed` the trees removed (0 in a dry run).

  Options: `repos` (required), `apply` (default false), `idle_days` (default config, 3), `root` (the var dir,
  default ./var), `now` (unix seconds, for tests).
  """
  def run(opts) do
    repos = opts |> Keyword.fetch!(:repos) |> Enum.uniq()
    apply? = opts[:apply] == true
    min_idle = opts[:idle_days] || Polianka.Config.get(:worktree_prune_idle_days) || 3
    now = opts[:now] || System.system_time(:second)

    trash = Path.join([opts[:root] || Path.expand("var"), "worktree-prune-trash", Integer.to_string(now)])
    rows = Enum.flat_map(repos, &run_repo(&1, apply?, now, min_idle, trash))

    changed_repos = for r <- rows, changed?(r.action), uniq: true, do: r.repo
    Enum.each(changed_repos, &Polianka.Worktrees.refresh_trees/1)
    plan = write_plan(rows, opts[:root])
    %{rows: rows, plan: plan, removed: Enum.count(rows, &String.starts_with?(&1.action, "removed"))}
  end

  # apply decides only on a fresh read (merged and owner facts); when git fails this repo is skipped
  defp run_repo(repo, apply?, now, min_idle, trash) do
    if apply? and Trees.rebuild(repo) == :error do
      []
    else
      for {snap, t} <- candidates(repo) do
        row = assess(repo, snap, t, now, min_idle)

        if apply? and row.verdict == :prune,
          do: %{row | action: remove(repo, t, row, now, min_idle, trash)},
          else: row
      end
    end
  end

  defp changed?(action), do: String.starts_with?(action, "removed") or String.starts_with?(action, "moved")

  # the polianka/wt trees under the repo's dev/worktrees, with the snapshot they were read from
  defp candidates(repo) do
    snap = Trees.snapshot(repo)
    wt = Trees.real(Trees.wt_dir(repo)) <> "/"

    for t <- snap.trees,
        String.starts_with?(t.branch || "", "polianka/wt/"),
        String.starts_with?(Trees.real(t.path), wt),
        do: {snap, t}
  end

  defp assess(repo, snap, t, now, min_idle) do
    f = facts(snap, t, now, min_idle)
    {verdict, reason} = decide(f)

    %{
      verdict: verdict,
      action: if(verdict == :prune, do: "dry run", else: "kept"),
      reason: reason,
      repo: repo,
      name: t.branch |> String.split("/") |> List.last(),
      branch: t.branch,
      path: t.path,
      head: f.head,
      owner: f.owner,
      idle_days: f.idle_days,
      facts: f
    }
  end

  defp facts(snap, t, now, min_idle) do
    dir? = File.dir?(t.path)
    owner = Map.get(snap.owners, Trees.real(t.path)) || %{}
    head = if dir?, do: head_of(t.path)
    commit_at = if head, do: commit_time(t.path)
    owner_at = parse_time(owner["created"])

    idle_days =
      case Enum.reject([commit_at, owner_at], &is_nil/1) do
        [] -> nil
        times -> (now - Enum.max(times)) / 86_400
      end

    %{
      prunable: t.prunable == true,
      dir?: dir?,
      clean: if(dir?, do: clean?(t.path)),
      owner: owner["session"],
      owner_live: live?(owner["session"]),
      head: head,
      landed: head != nil and MapSet.member?(snap.merged, {t.branch, head}),
      idle_days: idle_days,
      min_idle_days: min_idle
    }
  end

  # re-read the tree and remove it when it still qualifies and its HEAD is the one that was judged.
  # `git worktree remove` is not used: observed in the apply run, git deleted the admin entry first and
  # stopped partway through the files, leaving 8 trees damaged. Instead the tree is renamed into the trash
  # (one rename), its dangling admin entry is pruned, the branch is deleted only if merged, and the
  # trash copy is deleted last.
  defp remove(repo, t, row, now, min_idle, trash) do
    again = assess(repo, Trees.snapshot(repo), t, now, min_idle)

    if again.verdict != :prune or again.head != row.head do
      "skipped, changed since the check: #{again.reason}"
    else
      dest = Path.join([trash, Path.basename(repo), Path.basename(t.path)])

      case move_to_trash(t.path, dest) do
        :ok -> finish_removal(repo, t, dest)
        {:error, reason} -> "trash failed: #{inspect(reason)}, tree left in place"
      end
    end
  end

  defp move_to_trash(path, dest) do
    with :ok <- File.mkdir_p(Path.dirname(dest)), do: Raw.rename(:quarantine, path, dest)
  end

  defp finish_removal(repo, t, dest) do
    case Git.run(repo, ["worktree", "prune"], timeout: 120_000) do
      {:ok, _} ->
        branch_note =
          case Git.run(repo, ["branch", "-d", t.branch]) do
            {:ok, _} -> nil
            _ -> "branch kept"
          end

        case File.rm_rf(dest) do
          {:ok, _} -> if branch_note, do: "removed, #{branch_note}", else: "removed"
          {:error, reason, file} -> "moved to trash, trash kept: #{inspect(reason)} at #{file}"
        end

      {:error, e} ->
        "moved to trash, worktree prune failed: #{inspect(e)}"
    end
  end

  # ------------------------------------------------------------------ git reads

  defp head_of(path) do
    case Git.rev(path, "HEAD", timeout: 30_000) do
      {:ok, sha} -> sha
      _ -> nil
    end
  end

  defp clean?(path) do
    case Git.run(path, ["status", "--porcelain", "--untracked-files=normal"], timeout: 60_000) do
      {:ok, out} -> String.trim(out) == ""
      _ -> nil
    end
  end

  defp commit_time(path) do
    case Git.run(path, ["log", "-1", "--format=%ct", "HEAD"], timeout: 30_000) do
      {:ok, out} ->
        case Integer.parse(String.trim(out)) do
          {n, _} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp parse_time(nil), do: nil

  defp parse_time(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        DateTime.to_unix(dt)

      _ ->
        case Integer.parse(s) do
          {n, _} -> n
          _ -> nil
        end
    end
  end

  defp live?(nil), do: false
  defp live?(sid), do: Registry.lookup(Polianka.Registry, {:session, sid}) != []

  # ------------------------------------------------------------------ plan file

  defp write_plan(rows, root) do
    dir = Path.join([root || Path.expand("var"), "log", "worktree-prune"])
    File.mkdir_p!(dir)
    path = Path.join(dir, Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ") <> ".tsv")
    body = Enum.map_join([@header | Enum.map(rows, &line/1)], "\n", & &1) <> "\n"
    Raw.write_atomic!(:export, path, body)
    path
  end

  defp line(r) do
    [
      Atom.to_string(r.verdict),
      r.action,
      r.repo,
      r.name,
      r.branch,
      r.path,
      r.head || "",
      r.owner || "",
      if(r.idle_days, do: Float.round(r.idle_days * 1.0, 1), else: ""),
      r.reason
    ]
    |> Enum.map_join("\t", &to_string/1)
  end

  defp count(rows, verdict), do: Enum.count(rows, &(&1.verdict == verdict))
end
