defmodule Polianka.Tools.Worktree.Trees do
  @moduledoc """
  Worktree paths, the per-topic tree registry (read from git), owner files, repo resolution and the land lock.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.Migrate
  alias Polianka.Worktrees.Snapshot

  # ------------------------------------------------------------------ paths and registry

  @doc false
  def root(ctx) do
    ctx[:wt_root] || Polianka.Config.get(:worktree_root) ||
      case main_checkout(ctx[:cwd] || File.cwd!()) do
        nil -> ctx[:cwd] || File.cwd!()
        top -> Path.dirname(top)
      end
  end

  @doc false
  def dev(ctx), do: Path.join(root(ctx), "dev")
  # worktrees live in the repo they belong to: <repo>/dev/worktrees/<name>
  @doc false
  def wt_dir(repo), do: Path.join([repo, "dev", "worktrees"])
  @doc false
  def topic_dir(ctx), do: Path.join([dev(ctx), "topics", ctx.topic])
  @doc false
  def branch_of(ctx, name), do: "polianka/wt/#{ctx.topic}/#{name}"

  @doc """
  The topic's trees, derived from git (there is no registry file). Each known repo's tree list (its snapshot, see
  `snapshot/1`) keeps the `polianka/wt/<topic>/` branches. Owner lines (session,
  purpose, created) come from each tree's admin folder; `landed` says its branch is merged into main. String keys.
  """
  def load(ctx, only \\ nil), do: Enum.flat_map(scan(ctx, only), &elem(&1, 1))

  # per known repo: {repo, owned rows, all trees}. One tree list per repo, shared by load and list. `only` (a dir in
  # the repo, as hub_worktree{op:"create"} takes it) limits the scan to that one repo.
  @doc false
  def scan(ctx, only \\ nil),
    do: ctx |> scan_timed(only) |> elem(0) |> Enum.map(fn {repo, rows, all, _legacy} -> {repo, rows, all} end)

  @empty %{trees: [], owners: %{}, merged: MapSet.new(), legacy: %{}, real: %{}, at: nil}

  # hub_worktree list answers within this budget (ms from the start of its scan): a repo with no stored snapshot is read
  # in the background, and the list waits for those reads only until the budget ends.
  @list_budget_ms 6_000

  # scan/2 plus timings (ms) for hub_worktree list: known repos (or the one repo `only` names), then per repo the
  # snapshot and the owned rows. Mode :list never reads git in the caller (see snapshots/3); :sync does.
  @doc false
  def scan_timed(ctx, only \\ nil, mode \\ :sync) do
    prefix = "polianka/wt/#{ctx.topic}/"
    started = now_ms()

    {known_us, repos} =
      :timer.tc(fn -> if only in [nil, ""], do: known_repos(ctx), else: [resolve_repo(ctx, only)] end)

    scanned =
      for {repo, source, snap, snap_ms} <- snapshots(repos, mode, started) do
        {rows_us, rows} = :timer.tc(fn -> owned_rows(repo, snap, prefix) end)

        {{repo, rows, snap.trees, Map.get(snap, :legacy, %{})},
         %{"repo" => Path.basename(repo), "source" => source, "snapshot_ms" => snap_ms, "rows_ms" => ms_of(rows_us)}}
      end

    {Enum.map(scanned, &elem(&1, 0)),
     %{"known_repos_ms" => ms_of(known_us), "repos" => Enum.map(scanned, &elem(&1, 1))}}
  end

  # Each repo's snapshot with its source and the time spent getting it (ms). "stored": in memory (a stale one
  # refreshes in the background). Sync mode: "read" when none was stored, read in the caller. List mode: "read"
  # when the read finished within the budget, "pending" when it did not (shown with no trees), "failed" when git
  # failed (nothing stored).
  defp snapshots(repos, :sync, _started) do
    for repo <- repos do
      source = if Snapshot.get(repo), do: "stored", else: "read"
      {us, snap} = :timer.tc(fn -> snapshot(repo) end)
      {repo, source, snap, ms_of(us)}
    end
  end

  defp snapshots(repos, :list, started) do
    stored = Map.new(repos, fn repo -> {repo, Snapshot.get(repo)} end)

    reads =
      for {repo, nil} <- stored do
        t0 = now_ms()

        t =
          Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fn ->
            Snapshot.fetch(repo, fn -> read_snapshot(repo) end)
          end)

        {repo, t0, t}
      end

    deadline = started + @list_budget_ms
    done = Map.new(reads, fn {repo, t0, t} -> {repo, {await(t, deadline), now_ms() - t0}} end)

    for repo <- repos do
      case {stored[repo], done[repo]} do
        {nil, {{:ok, snap}, ms}} ->
          {repo, "read", snap, ms}

        {nil, {:pending, ms}} ->
          {repo, "pending", @empty, ms}

        {nil, {_, ms}} ->
          {repo, "failed", @empty, ms}

        {snap, _} ->
          if stale?(snap), do: refresh_snapshot(repo)
          {repo, "stored", snap, 0}
      end
    end
  end

  # the result of a read that ends by the deadline; a read still running then is left to finish (it stores its snapshot)
  defp await(t, deadline) do
    case Task.yield(t, max(deadline - now_ms(), 0)) || Task.shutdown(t, :brutal_kill) do
      {:ok, {:ok, snap}} -> {:ok, snap}
      {:ok, _} -> :error
      {:exit, _} -> :error
      nil -> :pending
    end
  end

  defp owned_rows(repo, snap, prefix) do
    real_of = Map.get(snap, :real, %{})

    for t <- snap.trees, String.starts_with?(t.branch || "", prefix) do
      name = String.replace_prefix(t.branch, prefix, "")
      info = Map.get(snap.owners, Map.get_lazy(real_of, t.path, fn -> real(t.path) end)) || %{}

      %{
        "name" => name,
        "path" => t.path,
        "branch" => t.branch,
        "repo" => repo,
        "owner" => info["session"],
        "purpose" => info["purpose"],
        "created_at" => info["created"],
        "base_commit" => nil,
        "landed" => MapSet.member?(snap.merged, {t.branch, t.head}),
        "prunable" => t.prunable
      }
    end
  end

  defp ms_of(us), do: div(us, 1000)

  # the admin folders of a repo's linked trees: tree path => owner map (file reads only, no git call per tree)
  @doc false
  def owner_files(repo) do
    dir = Path.join([repo, ".git", "worktrees"])

    case File.ls(dir) do
      {:ok, names} -> names |> Enum.map(&admin_owner(Path.join(dir, &1))) |> Enum.reject(&is_nil/1) |> Map.new()
      _ -> %{}
    end
  end

  defp admin_owner(gd) do
    case File.read(Path.join(gd, "gitdir")) do
      {:ok, g} ->
        info =
          case Git.owner_text(gd) do
            {:ok, body} -> Git.parse_owner(body)
            _ -> %{}
          end

        {real(Path.dirname(String.trim(g))), info}

      _ ->
        nil
    end
  end

  # the polianka/wt branches already merged into the repo's main branch, each with the tip it had then ({name, sha}):
  # one for-each-ref per repo. A branch that moved since this read is not in the set
  # at its new tip, so it is not landed.
  @doc false
  def merged_tips(repo) do
    with m when is_binary(m) <- main_branch(repo),
         {:ok, o} <-
           Git.run(
             repo,
             [
               "for-each-ref",
               "--merged=refs/heads/#{m}",
               "--format=%(refname:short) %(objectname)",
               "refs/heads/polianka/wt/"
             ],
             timeout: 30_000
           ) do
      o
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case String.split(line, " ", parts: 2) do
          [name, sha] -> [{name, sha}]
          _ -> []
        end
      end)
      |> MapSet.new()
    else
      _ -> MapSet.new()
    end
  end

  @doc false
  def merged_branches(repo), do: repo |> merged_tips() |> MapSet.new(fn {name, _sha} -> name end)

  # The repo's snapshot (trees, owner files, merged branches), read from memory. A repo never read is read now, one
  # read at a time per repo; a stale one is served at once while a background read refreshes it, so a hub op does
  # not wait on git.
  @doc false
  def snapshot(repo) do
    repo = Path.expand(repo)

    case Snapshot.get(repo) do
      nil ->
        case Snapshot.fetch(repo, fn -> read_snapshot(repo) end) do
          {:ok, snap} -> snap
          :error -> @empty
        end

      snap ->
        if stale?(snap), do: refresh_snapshot(repo)
        snap
    end
  end

  @doc """
  Read the repo in full now (one `git worktree list`, the owner files, the merged branches) and store it. `:error`
  when git fails, and the stored snapshot stays as it was.
  """
  def rebuild(repo) do
    repo = Path.expand(repo)

    case read_snapshot(repo) do
      {:ok, snap} -> {:ok, Snapshot.put(repo, snap)}
      :error -> :error
    end
  end

  # `at` is the start of the read, so a read that began before a land cannot replace the one made after it
  @doc false
  def read_snapshot(repo) do
    started = now_ms()

    case Git.run(repo, ["worktree", "list", "--porcelain"], timeout: 60_000) do
      {:ok, o} ->
        trees = Git.parse_worktrees(o)

        snap = %{
          trees: trees,
          owners: owner_files(repo),
          merged: merged_tips(repo),
          legacy: legacy_presence(trees),
          real: real_paths(trees),
          at: started,
          fresh_at: now_ms()
        }

        {:ok, snap}

      _ ->
        :error
    end
  end

  # first-layout trees are listed read-only; their presence is read in this background read, not per list call
  defp legacy_presence(trees) do
    for t <- trees, Migrate.legacy?(t), into: %{}, do: {t.path, File.exists?(t.path)}
  end

  # the real path of each tree, read here in the background so a list call makes no realpath spawn per tree
  defp real_paths(trees), do: for(t <- trees, into: %{}, do: {t.path, real(t.path)})

  @doc false
  def trees_of(repo), do: snapshot(repo).trees

  # counted from when the read finished: a read that takes longer than the ttl must not start the next one at once
  defp stale?(snap), do: now_ms() - Map.get(snap, :fresh_at, snap.at) > Polianka.Config.get(:worktree_snapshot_ms)
  defp now_ms, do: System.monotonic_time(:millisecond)

  # serve the stale snapshot now and read the repo in the background; Snapshot.fetch joins a read already running
  defp refresh_snapshot(repo) do
    Task.Supervisor.start_child(Polianka.Worktrees.Tasks, fn -> Snapshot.fetch(repo, fn -> read_snapshot(repo) end) end)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def get(ctx, name, only \\ nil), do: Enum.find(load(ctx, only), &(&1["name"] == name))

  # `only` (a repo, when given) is the repo the tree must be in: the same name in another repo is not found
  @doc false
  def must(ctx, name, only \\ nil),
    do: with_base(verify_admin!(ctx, get(ctx, name, only))) || not_found(ctx, name)

  @doc false
  def git_must(ctx, name),
    do:
      (name != "" && with_base(verify_admin!(ctx, get(ctx, name)))) ||
        not_found(ctx, name, " hub_git never writes main.")

  @doc """
  Refuses a tree whose git pointers a session rewrote. A session may write its tree's `.git` file and its admin
  folder (`<repo>/.git/worktrees/<name>`), and the hub runs git in the tree as itself: a `commondir`, `gitdir` or
  `.git` redirected to a repo the session owns would make that git run the session's config (`core.fsmonitor`,
  filters). The pointers must be the ones `git worktree add` wrote.
  """
  def verify_admin!(_ctx, nil), do: nil

  def verify_admin!(ctx, w) do
    case admin_problem(repo_of(ctx, w), w["path"]) do
      nil ->
        w

      problem ->
        Util.fail(
          "tampered",
          "worktree #{w["name"]}: #{problem}; the hub will not run git in it. Ask the manager to remove it, then create a new one."
        )
    end
  end

  defp admin_problem(repo, path) when is_binary(repo) and is_binary(path) do
    dotgit = Path.join(path, ".git")

    case File.lstat(dotgit) do
      {:ok, %{type: :regular}} -> admin_pointers(repo, path, dotgit)
      {:ok, _} -> ".git is not the plain file git worktree add wrote"
      _ -> nil
    end
  end

  defp admin_problem(_, _), do: nil

  defp admin_pointers(repo, path, dotgit) do
    with {:ok, body} <- File.read(dotgit),
         "gitdir:" <> rest <- String.trim(body) do
      admin = rest |> String.trim() |> Path.expand(path)
      worktrees = Path.join(repo, ".git/worktrees")

      cond do
        not same_path?(Path.dirname(admin), worktrees) ->
          ".git points outside the repo's worktrees folder"

        not (read_trim(Path.join(admin, "commondir")) in ["../..", Path.join(repo, ".git")] or
                 same_path?(Path.expand(read_trim(Path.join(admin, "commondir")), admin), Path.join(repo, ".git"))) ->
          "its admin commondir does not point at the repo's .git"

        not same_path?(Path.expand(read_trim(Path.join(admin, "gitdir")), admin), dotgit) ->
          "its admin gitdir does not point at the tree"

        File.exists?(Path.join(admin, "config.worktree")) ->
          "its admin folder holds a config.worktree"

        true ->
          nil
      end
    else
      _ -> ".git does not hold a gitdir pointer"
    end
  end

  defp read_trim(f),
    do:
      (case File.read(f) do
         {:ok, s} -> String.trim(s)
         _ -> ""
       end)

  defp same_path?(a, b), do: Path.expand(a) == Path.expand(b) or real(a) == real(b)

  # the fork point of a tree: its base at create, or the merge-base with main for a tree found in git
  defp with_base(nil), do: nil

  defp with_base(w),
    do: Map.put(w, "base_commit", w["base_commit"] || merge_base(w["repo"], w["path"], main_ref(w["repo"])))

  defp main_ref(repo) do
    case main_branch(repo) do
      nil -> "HEAD"
      m -> "refs/heads/" <> m
    end
  end

  defp not_found(ctx, name, extra \\ "") do
    named = for w <- load(ctx), do: if(w["landed"], do: "#{w["name"]} (landed)", else: w["name"])
    have = if named == [], do: "none", else: Enum.join(named, ", ")

    hint =
      if Enum.any?(named, &String.ends_with?(&1, "(landed)")),
        do: " (landed = its branch is merged into main)",
        else: ""

    shown = if name == "", do: "(none)", else: name

    Util.fail(
      "not_found",
      "no worktree named #{shown} in this topic. Trees here: #{have}#{hint}.#{extra} " <>
        "List them with hub_worktree{op:\"list\"}; make one with hub_worktree{op:\"create\"}."
    )
  end

  @doc false
  def repo_of(ctx, w), do: w["repo"] || main_checkout(root(ctx)) || root(ctx)

  @doc false
  def payload(w, op, extra \\ %{}) do
    Map.merge(
      %{
        "op" => op,
        "name" => w["name"],
        "path" => w["path"],
        "branch" => w["branch"],
        "base_commit" => w["base_commit"],
        "node" => w["owner"],
        "purpose" => w["purpose"],
        "diff_lines" => w["diff_lines"] || 0,
        "diff_files" => w["diff_files"] || 0
      },
      extra
    )
  end

  @doc false
  def emit(ctx, sid, payload, takeaway) do
    if f = ctx[:emit], do: Util.safe(fn -> f.("worktree.changed", sid, payload, takeaway) end)
  end

  # ------------------------------------------------------------------ repo resolution

  # the main checkout of the repo containing `dir` (a worktree resolves to its main checkout,
  # so the spare pool, keyed by the main checkout, is shared)
  @doc false
  def main_checkout(dir) do
    case Git.run(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"], timeout: 10_000) do
      {:ok, out} ->
        cd = String.trim(out)
        if Path.basename(cd) == ".git", do: Path.dirname(cd), else: toplevel(dir)

      _ ->
        nil
    end
  end

  defp toplevel(dir) do
    case Git.run(dir, ["rev-parse", "--show-toplevel"], timeout: 10_000) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end

  @doc false
  def real(p), do: p |> Path.expand() |> realpath()

  @doc false
  def realpath(p) do
    case System.cmd("realpath", ["-m", p], stderr_to_stdout: true, env: Polianka.SafeEnv.env()) do
      {o, 0} -> String.trim(o)
      _ -> p
    end
  rescue
    _ -> p
  end

  @doc false
  def resolve_repo(ctx, dir) do
    root = real(root(ctx))
    from = Path.expand(dir || root(ctx), root(ctx))
    unless File.dir?(from), do: Util.fail("bad_repo", "#{from} is not a directory")
    roots = [root | Enum.map(project_roots(ctx), &real/1)]
    inside = fn p -> Enum.any?(roots, fn r -> p == r or String.starts_with?(p, r <> "/") end) end

    unless inside.(real(from)),
      do: Util.fail("bad_repo", "#{from} is outside the root folder (#{root}) and the topic's approved project roots")

    top =
      main_checkout(from) ||
        Util.fail(
          "not_a_git_repo",
          "#{from} is not inside a git repo; worktrees need one. Run from the repo's folder or pass repo:<dir inside the repo>"
        )

    unless inside.(real(top)),
      do:
        Util.fail(
          "bad_repo",
          "the git repo of #{from} is #{top}, outside the root folder (#{root}) and the topic's approved project roots"
        )

    # the sandbox grants a session the dev/worktrees of the topic's repo and of the approved project roots
    # that are git repos (Polianka.Edge.Runtime.worktree_dirs/3). A repo nested in one of them (jcode/dev
    # inside jcode) would put its trees in its own dev/worktrees, which is not granted: use the enclosing one
    granted = for r <- roots, File.dir?(Path.join(r, ".git")), do: real(wt_dir(r))
    enclosing_granted(top, root, granted) || top
  end

  defp enclosing_granted(_repo, _root, []), do: nil

  defp enclosing_granted(repo, root, granted) do
    up = Path.dirname(repo)

    cond do
      real(wt_dir(repo)) in granted ->
        repo

      up != repo and (real(up) == root or String.starts_with?(real(up), root <> "/")) ->
        case main_checkout(up) do
          outer when is_binary(outer) and outer != repo -> enclosing_granted(outer, root, granted)
          _ -> nil
        end

      true ->
        nil
    end
  end

  # option C: a sibling repo inside one of the topic's approved project roots is fine too
  # (ctx :project_roots, else the edge projection written when Lili approves a root)
  @doc false
  def project_roots(ctx) do
    case ctx[:project_roots] do
      l when is_list(l) -> l
      _ -> if is_binary(ctx[:topic]), do: Polianka.ProjectRoots.for_topic(ctx.topic), else: []
    end
  rescue
    _ -> []
  end

  @doc false
  def branch_exists?(repo, branch) do
    match?({:ok, _}, Git.run(repo, ["show-ref", "--verify", "--quiet", "refs/heads/" <> branch], timeout: 10_000))
  end

  @doc false
  def merge_base(repo, path, base) do
    case Git.run(repo, ["merge-base", base, tree_head(path) || base], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      _ -> base
    end
  end

  defp tree_head(path) do
    case Git.run(path, ["rev-parse", "HEAD"], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  end

  # the main branch: git config polianka.main, else origin/HEAD, else a local main, else master.
  # Never the checked-out branch: the release checkout is detached (spec rule 1).
  @doc false
  def main_branch(repo) do
    cfg =
      Polianka.Config.repo(repo, :main_branch) ||
        case Git.code(repo, ["config", "--get", "polianka.main"]) do
          {:ok, 0, o} -> String.trim(o)
          _ -> ""
        end

    head =
      case Git.code(repo, ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"]) do
        {:ok, 0, o} -> o |> String.trim() |> String.replace_prefix("origin/", "")
        _ -> ""
      end

    Enum.find([cfg, head, "main", "master"], &(&1 != "" and branch_exists?(repo, &1)))
  end

  defp host_name,
    do:
      (case :inet.gethostname() do
         {:ok, h} -> to_string(h)
         _ -> ""
       end)

  @doc false
  # worktree.ts landOwnerDead: the owner is a pid on this host that no longer exists. Unreadable or
  # foreign-host owners are not dead.
  def land_owner_dead?(lock) do
    with {:ok, s} <- File.read(Path.join(lock, "owner")),
         [pid | rest] <- String.split(String.trim(s)),
         true <- pid =~ ~r/^\d+$/,
         true <- Enum.at(rest, 1) in [nil, host_name()] do
      match?({_, n} when n != 0, System.cmd("kill", ["-0", pid], stderr_to_stdout: true, env: Polianka.SafeEnv.env()))
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  @lock_beat_ms 30_000
  # a land or merge waits its turn this long at most; the checks of the lands ahead of it run first
  @queue_wait_ms 7_200_000
  # a waiter refreshes its ticket every 30 s; a ticket older than 2 min belongs to a dead waiter and is dropped
  @ticket_stale_s 120
  @ticket_touch_ms 30_000

  @doc false
  # Lands and merges take the land lock in the order they queued. A waiter touches a ticket into dev/.land.lock.queue
  # and takes the lock only when no live ticket is ahead of its own and the lock is free or stale. The lock is held
  # through the rebase, the check and the move, so a land checks once, against the main it rebased on.
  def with_land_lock(ctx, label, fun) do
    lock = Path.join(dev(ctx), ".land.lock")
    queue = lock <> ".queue"
    File.mkdir_p!(dev(ctx))

    token = lock_token()
    ticket = enqueue(queue)

    case wait_turn(lock, queue, ticket, token, @queue_wait_ms, 0) do
      :ok ->
        Raw.write(:marker, Path.join(lock, "holder"), label <> "\n")

      :busy ->
        message = queue_busy_message(lock, queue, ticket)
        File.rm(Path.join(queue, ticket))
        Util.fail("busy", message)
    end

    # the lock is the holder's while it lives: a heartbeat keeps the owner file fresh through a long check, so a
    # waiter never takes it for stale, and the release below only removes a lock that is still ours
    beat = lock_heartbeat(lock, token)

    try do
      fun.()
    after
      send(beat, :stop)
      release_lock(lock, token)
    end
  end

  # the ticket is an empty marker: its name gives the order and its mtime the liveness, so no content is written
  defp enqueue(queue) do
    File.mkdir_p!(queue)
    stamp = System.os_time(:microsecond) |> Integer.to_string() |> String.pad_leading(20, "0")
    name = "#{stamp}-#{System.unique_integer([:positive])}"
    Raw.touch!(:marker, Path.join(queue, name))
    name
  end

  defp wait_turn(lock, queue, ticket, token, left, since_touch) do
    cond do
      live_ahead(queue, ticket) == [] and
          (take_lock(lock, token) or (lock_stale?(lock) and take_over_stale(lock, token))) ->
        File.rm(Path.join(queue, ticket))
        :ok

      left <= 0 ->
        :busy

      true ->
        Process.sleep(250)

        since =
          if since_touch >= @ticket_touch_ms do
            Raw.write(:marker, Path.join(queue, ticket), "")
            0
          else
            since_touch + 250
          end

        wait_turn(lock, queue, ticket, token, left - 250, since)
    end
  end

  # the tickets queued before this one whose waiter is still alive; a dead waiter's ticket is removed here
  defp live_ahead(queue, ticket) do
    now = System.os_time(:second)

    case File.ls(queue) do
      {:ok, names} ->
        Enum.filter(names, &(&1 < ticket and live_ticket?(queue, &1, now)))

      _ ->
        []
    end
  end

  defp live_ticket?(queue, name, now) do
    case File.stat(Path.join(queue, name), time: :posix) do
      {:ok, st} when now - st.mtime <= @ticket_stale_s ->
        true

      _ ->
        File.rm(Path.join(queue, name))
        false
    end
  end

  defp queue_busy_message(lock, queue, ticket) do
    holder =
      case File.read(Path.join(lock, "holder")) do
        {:ok, s} -> String.trim(s)
        _ -> "another land or merge"
      end

    ahead = length(live_ahead(queue, ticket))

    "waited 2 hours in the land queue: #{holder} still holds the land lock, with #{ahead} land(s) ahead of this one. Nothing changed. Land again when it is done."
  end

  defp lock_token,
    do: "#{System.pid()} #{System.os_time(:millisecond)} #{host_name()} #{System.unique_integer([:positive])}\n"

  defp lock_heartbeat(lock, token) do
    me = self()

    {:ok, pid} =
      Task.Supervisor.start_child(Polianka.Tasks, fn -> beat_loop(lock, token, Process.monitor(me)) end)

    pid
  end

  defp beat_loop(lock, token, ref) do
    receive do
      :stop -> :ok
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @lock_beat_ms ->
        if lock_owner(lock) == token, do: Raw.write(:export, Path.join(lock, "owner"), token)
        beat_loop(lock, token, ref)
    end
  end

  defp lock_owner(lock) do
    case File.read(Path.join(lock, "owner")) do
      {:ok, s} -> s
      _ -> nil
    end
  end

  defp release_lock(lock, token) do
    if lock_owner(lock) == token, do: File.rm_rf(lock)
  end

  # stale: its owner file (refreshed by the holder's heartbeat) is older than 10 minutes, or the owner process is
  # gone from this host
  @doc false
  def lock_stale?(lock) do
    age =
      case File.stat(Path.join(lock, "owner"), time: :posix) do
        {:ok, st} -> System.os_time(:second) - st.mtime
        _ -> lock_dir_age(lock)
      end

    age > 600 or land_owner_dead?(lock)
  end

  defp lock_dir_age(lock) do
    case File.stat(lock, time: :posix) do
      {:ok, st} -> System.os_time(:second) - st.mtime
      _ -> 0
    end
  end

  defp take_lock(lock, token) do
    case File.mkdir(lock) do
      :ok ->
        Raw.write(:export, Path.join(lock, "owner"), token)
        true

      _ ->
        false
    end
  end

  # Taking over a stale lock is itself a critical section: with two waiters that both judged it stale, the second
  # would otherwise delete the lock the first had just taken and both would land at once. The takeover mutex
  # serialises them and the staleness is judged again inside it.
  defp take_over_stale(lock, token) do
    mutex = lock <> ".takeover"

    if File.mkdir(mutex) == :ok do
      try do
        if lock_stale?(lock) do
          File.rm_rf(lock)
          take_lock(lock, token)
        else
          false
        end
      after
        File.rm_rf(mutex)
      end
    else
      # a crashed taker must not block takeovers for ever
      with {:ok, st} <- File.stat(mutex, time: :posix),
           true <- System.os_time(:second) - st.mtime > 30,
           do: File.rm_rf(mutex)

      false
    end
  end

  @doc false
  def known_repos(ctx) do
    running = Registry.select(Polianka.Worktrees.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}])

    # the topic root and its approved project roots: a sibling repo there is still known after a hub restart,
    # when no Repo process runs for it
    (running ++ Enum.flat_map([root(ctx) | project_roots(ctx)], &repos_at/1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # a folder that is a repo, and the repos directly under it (dot folders, dev and node_modules skipped).
  # A plain folder only counts when it has its own .git: git would otherwise answer with the repo it sits in
  defp repos_at(dir) do
    if File.dir?(dir) do
      own = if File.exists?(Path.join(dir, ".git")), do: [dir], else: []
      Enum.map(own ++ repo_kids(dir), &checkout_of/1)
    else
      []
    end
  end

  # a folder whose .git is a directory is its own main checkout: no git call. known_repos runs once per
  # hub_worktree list over every project root and its repos, and each git call costs seconds under load
  defp checkout_of(dir) do
    if File.dir?(Path.join(dir, ".git")), do: dir, else: main_checkout(dir)
  end

  defp repo_kids(dir) do
    case File.ls(dir) do
      {:ok, xs} ->
        for d <- xs,
            not String.starts_with?(d, "."),
            d not in ["dev", "node_modules"],
            File.exists?(Path.join([dir, d, ".git"])),
            do: Path.join(dir, d)

      _ ->
        []
    end
  end
end
