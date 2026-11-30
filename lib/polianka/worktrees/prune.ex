defmodule Polianka.Worktrees.Prune do
  @moduledoc """
  The periodic prune of idle polianka worktrees, and the dry run the manager lists (hub_worktree prune).

  A candidate is a `polianka/wt/` tree under its repo's `dev/worktrees`. It is pruned only when every check passes:
  its directory exists and its working tree is clean (no modified or untracked files); no process runs in it and
  no git operation, lock or build seeding is in progress; its owner session, if it has one, is `complete` or `idle`
  and was last active `worktree_prune_idle_days` ago (default 2); its branch is merged into main and points at
  its HEAD; and its last commit is that old too. A tree with no owner session is judged by its commit only.
  Anything that cannot be read is kept.

  Apply (config `worktree_prune_apply`, default off) reads each tree again just before it deletes it, then deletes
  it in place: every file except its `.git` link first, then the link, the directory and the git admin entry
  (`<repo>/.git/worktrees/<name>`). It never uses `git worktree remove` or `--force`, and it never deletes a branch.
  A tree that cannot be fully deleted keeps its link, so git still lists it and the next run retries it. Only a
  clean tree with no ignored file outside the build cache is deleted, so its branch holds all its work. Recreate:
  `hub_worktree create` with the same name reattaches the kept branch at its tip.

  Each run writes a plan file, `var/log/worktree-prune/<stamp>.tsv`, with every candidate's verdict and reason. The
  file is written before the first delete (it is the manifest of what the run is about to delete) and written again
  with each outcome. The periodic run looks for repos under the cwd and under every topic's approved project roots.
  `status/0` returns the last periodic run's summary (the hub health report shows it).
  Trees outside dev/worktrees, the legacy var/worktrees layout and strays are never candidates.
  """
  use GenServer
  require Logger

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Worktrees.Git

  @vsn 1
  @first_ms 600_000
  @header "verdict\taction\trepo\tname\tbranch\tpath\thead\towner\tidle_days\treason"
  @session_done ~w(complete idle)
  # one tree's checks running longer than this are killed and the tree is kept
  @check_timeout_ms 120_000
  # ignored top-level entries rebuilt on demand; any other ignored file keeps its tree
  @build_cache ~w(_build deps node_modules .pixi .elixir_ls cover tmp)

  # ------------------------------------------------------------------ server

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @impl true
  def init(opts) do
    Process.send_after(self(), :run, Keyword.get(opts, :first_ms, @first_ms))
    {:ok, %{root: opts[:root], last: nil}}
  end

  @impl true
  def handle_cast({:last, summary}, st), do: {:noreply, %{st | last: summary}}

  @impl true
  def handle_call(:status, _from, st), do: {:reply, st.last, st}

  @impl true
  def code_change(_old_vsn, st, _extra), do: {:ok, Map.put_new(st, :last, nil)}

  @doc """
  The last periodic run's summary: `at`, `apply`, `checked`, `to_prune`, `removed`, `removed_names`, `failed` (each
  "name: action" that did not delete) and `plan`. nil before the first run.
  """
  def status do
    GenServer.call(__MODULE__, :status, 2_000)
  catch
    :exit, _ -> nil
  end

  @impl true
  def handle_info(:run, st) do
    if Polianka.Config.get(:worktree_prune_enabled) == true, do: background(st)
    Process.send_after(self(), :run, every_ms())
    {:noreply, st}
  end

  defp every_ms, do: (Polianka.Config.get(:worktree_prune_every_hours) || 24) * 3_600_000

  @doc "The repos the periodic run looks at: those under the cwd and under every topic's approved project roots."
  def periodic_repos do
    approved = Enum.flat_map(Polianka.ProjectRoots.all_paths(), &Trees.known_repos(%{wt_root: &1}))
    Enum.uniq(Trees.known_repos(%{cwd: File.cwd!()}) ++ approved)
  end

  defp summarize(r, apply?) do
    %{
      at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      apply: apply?,
      checked: length(r.rows),
      to_prune: count(r.rows, :prune),
      removed: r.removed,
      removed_names: for(row <- r.rows, String.starts_with?(row.action, "removed"), do: row.name),
      failed:
        for(
          row <- r.rows,
          String.starts_with?(row.action, "remove failed") or String.starts_with?(row.action, "skipped"),
          do: "#{row.name}: #{row.action}"
        ),
      plan: r.plan
    }
  end

  # the run is slow (git per candidate), so it goes to the worktree task pool, never into this process
  defp background(st) do
    Task.Supervisor.start_child(Polianka.Worktrees.Tasks, fn ->
      try do
        apply? = Polianka.Config.get(:worktree_prune_apply) == true
        r = run(repos: periodic_repos(), apply: apply?, root: st.root)
        summary = summarize(r, apply?)
        GenServer.cast(__MODULE__, {:last, summary})

        Logger.info(
          "worktree prune: #{summary.checked} trees checked, #{summary.to_prune} to prune, #{summary.removed} removed (apply #{apply?}); plan #{r.plan}"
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
    case tree_reason(f) || session_reason(f) || commit_reason(f) do
      nil -> {:prune, "merged, clean, idle #{days(f.idle_days)} days"}
      reason -> {:keep, reason}
    end
  end

  # the cheap verdict: only the snapshot, the process list, the session row and the merge state, so no git call per
  # tree. `{:keep, reason}` keeps the tree; nil sends it to the full check (decide/1 on facts read from git). A cheap
  # keep is one decide/1 gives too: the same checks run in the same order.
  def decide_cheap(f) do
    reason =
      cheap_tree_reason(f) || session_reason(f) ||
        cond do
          f.head == nil -> nil
          not f.landed -> "not merged into main"
          f.idle_days != nil and f.idle_days < f.min_idle_days -> idle_reason(f)
          true -> nil
        end

    if reason, do: {:keep, reason}
  end

  # the tree itself: git state, ignored files and running processes
  defp tree_reason(f), do: cheap_tree_reason(f) || git_tree_reason(f)

  # no git call: the directory, its git admin entry, running processes and git locks
  defp cheap_tree_reason(f) do
    cond do
      f.prunable -> "git lists it prunable"
      not f.dir? -> "directory missing"
      f.admin == nil -> "no git admin entry"
      f.busy == nil -> "cannot list processes"
      f.busy != [] -> "process #{hd(f.busy)} runs in the tree"
      f.git_busy -> "git operation, lock or build seeding in progress"
      true -> nil
    end
  end

  # read from the tree with git: uncommitted or untracked files, and ignored files outside the build cache
  defp git_tree_reason(f) do
    cond do
      f.clean == nil -> "git status failed"
      f.clean == false -> "uncommitted or untracked files"
      f.ignored == nil -> "cannot list ignored files"
      unsafe_ignored(f) != [] -> "ignored files outside the build cache: #{Enum.join(unsafe_ignored(f), ", ")}"
      true -> nil
    end
  end

  # the owner session: a running or waiting session keeps the tree, an idle or complete one does not
  defp session_reason(f) do
    cond do
      f.session == :missing -> "owner session not found"
      session_active?(f.session) -> "owner session is #{f.session.status || "unknown"}"
      is_map(f.session) and f.session.idle_days == nil -> "owner session has no activity time"
      true -> nil
    end
  end

  # the commit: HEAD must be merged into main and idle for the threshold
  defp commit_reason(f) do
    cond do
      f.head == nil -> "HEAD unreadable"
      not f.landed -> "not merged into main"
      f.idle_days == nil -> "no commit or session time"
      f.idle_days < f.min_idle_days -> idle_reason(f)
      true -> nil
    end
  end

  defp session_active?(%{status: s}), do: s not in @session_done
  defp session_active?(_), do: false

  defp unsafe_ignored(%{ignored: ignored}) when is_list(ignored), do: ignored -- @build_cache

  defp days(d), do: Float.round(d * 1.0, 1)

  defp idle_reason(f), do: "idle #{days(f.idle_days)} days, under #{f.min_idle_days}"

  defp judged(f) do
    {verdict, reason} = decide(f)
    {verdict, reason, f}
  end

  # ------------------------------------------------------------------ run

  @doc """
  One pass over the repos. Returns `%{rows, plan, removed}`: `rows` has one map per candidate (verdict, action,
  reason, facts), `plan` is the TSV file written and `removed` the trees deleted (0 in a dry run).

  The plan file is written before the first delete, so it is the manifest of what the run is about to delete; with
  apply it is written again with each outcome.

  Options: `repos` (required), `apply` (default false), `idle_days` (default config, 2), `root` (the var dir,
  default ./var), `now` (unix seconds, for tests), `session` (`fn topic, sid -> row | nil end`, for tests; the
  default reads the topic's session rows), `budget_ms` (default none: once the budget is used up, the candidates still
  to check are kept as "not checked: time budget used up", and each git read waits no longer than the time left),
  `only` (a list of tree names: the other candidates are not looked at), `on_manifest` (`fn plan -> any end`, called
  once the manifest is written and before any delete; for tests).
  """
  def run(opts) do
    repos = opts |> Keyword.fetch!(:repos) |> Enum.uniq()
    root = opts[:root] || Path.expand("var")
    cx = context(opts, repos)

    checked = Enum.flat_map(repos, &check_repo(&1, cx))

    plan = plan_path(root)
    write_plan(plan, Enum.map(checked, &row_of/1))
    if opts[:on_manifest], do: opts[:on_manifest].(plan)

    rows = if cx.apply, do: remove_all(checked, cx), else: Enum.map(checked, &row_of/1)

    changed_repos = for r <- rows, changed?(r.action), uniq: true, do: r.repo
    Enum.each(changed_repos, &Polianka.Worktrees.refresh_trees/1)
    if cx.apply, do: write_plan(plan, rows)

    %{rows: rows, plan: plan, removed: Enum.count(rows, &String.starts_with?(&1.action, "removed"))}
  end

  @doc """
  Runs `run/1` in a background task and waits at most `wait_ms` for it. Returns `{:done, result}` when the run ended
  in time. Otherwise returns `{:running, plan}`: the run goes on in the node and its plan file gets the outcome when it
  ends. `plan` is nil when the manifest is not written yet. A caller that gives up does not stop the run.
  """
  def run_bounded(opts, wait_ms) do
    parent = self()
    ref = make_ref()
    opts = Keyword.put(opts, :on_manifest, fn plan -> send(parent, {ref, :manifest, plan}) end)
    {:ok, _pid} = Task.Supervisor.start_child(Polianka.Worktrees.Tasks, fn -> send(parent, {ref, :done, run(opts)}) end)
    await(ref, now_ms() + wait_ms, nil)
  end

  defp await(ref, deadline, manifest) do
    receive do
      {^ref, :manifest, path} -> await(ref, deadline, path)
      {^ref, :done, result} -> {:done, result}
    after
      max(deadline - now_ms(), 0) -> {:running, manifest}
    end
  end

  # the facts every check of one run shares: the clock, the thresholds, the live processes and the session lookup
  defp context(opts, repos) do
    started = now_ms()

    %{
      apply: opts[:apply] == true,
      now: opts[:now] || System.system_time(:second),
      min_idle: opts[:idle_days] || Polianka.Config.get(:worktree_prune_idle_days) || 2,
      only: opts[:only],
      procs: process_cwds(),
      session: opts[:session] || session_lookup(repos),
      deadline: if(opts[:budget_ms], do: started + opts[:budget_ms])
    }
  end

  defp row_of({_repo, _t, row}), do: row

  # apply decides only on a fresh read (merged and owner facts); when git fails this repo is skipped. A repo with no
  # candidate is not re-read, so a one-tree run reads only that tree's repo.
  # The trees are checked in parallel (the git reads wait on the file server). A check that outlives its timeout
  # is killed and its tree is kept.
  defp check_repo(repo, cx) do
    if cx.apply and has_candidates?(repo, cx) and Trees.rebuild(repo) == :error do
      []
    else
      cands = repo |> candidates() |> named(cx.only)

      cands
      |> Task.async_stream(fn {snap, t} -> assess(repo, snap, t, cx) end,
        max_concurrency: 4,
        timeout: @check_timeout_ms,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(cands)
      |> Enum.map(fn
        {{:ok, row}, {_snap, t}} -> {repo, t, row}
        {_, {_snap, t}} -> {repo, t, kept_row(repo, t, "not checked: check timed out")}
      end)
    end
  end

  defp has_candidates?(repo, cx), do: repo |> candidates() |> named(cx.only) != []

  # removal stays one tree at a time; remove/4 reads each prune verdict again before it deletes
  defp remove_all(checked, cx) do
    Enum.map(checked, fn
      {repo, t, %{verdict: :prune} = row} -> %{row | action: remove(repo, t, row, cx)}
      {_repo, _t, row} -> row
    end)
  end

  defp named(cands, nil), do: cands
  defp named(cands, names), do: Enum.filter(cands, fn {_snap, t} -> tree_name(t) in names end)

  defp tree_name(t), do: t.branch |> String.split("/") |> List.last()

  defp action_of(:prune, %{apply: true}), do: "to remove"
  defp action_of(:prune, _cx), do: "dry run"
  defp action_of(_verdict, _cx), do: "kept"

  defp kept_row(repo, t, reason) do
    %{
      verdict: :keep,
      action: "kept",
      reason: reason,
      repo: repo,
      name: t.branch |> String.split("/") |> List.last(),
      branch: t.branch,
      path: t.path,
      head: t.head,
      owner: nil,
      idle_days: nil,
      facts: %{}
    }
  end

  defp changed?(action), do: String.starts_with?(action, "removed") or String.starts_with?(action, "remove failed")

  # the polianka/wt trees under the repo's dev/worktrees, with the snapshot they were read from
  defp candidates(repo) do
    snap = Trees.snapshot(repo)
    wt = Trees.real(Trees.wt_dir(repo)) <> "/"

    for t <- snap.trees,
        String.starts_with?(t.branch || "", "polianka/wt/"),
        String.starts_with?(Trees.real(t.path), wt),
        do: {snap, t}
  end

  defp assess(repo, snap, t, cx) do
    cheap = facts(repo, snap, t, cx, false)

    {verdict, reason, f} =
      case decide_cheap(cheap) do
        {:keep, reason} ->
          {:keep, reason, cheap}

        nil ->
          if over_budget?(cx),
            do: {:keep, "not checked: time budget used up", cheap},
            else: judged(facts(repo, snap, t, cx, true))
      end

    %{
      verdict: verdict,
      action: action_of(verdict, cx),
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

  # the facts of one tree. With git? false no git call is made: HEAD comes from the snapshot and the clean and
  # ignored facts stay nil (decide_cheap never reads them). With git? true HEAD, status, ignored files and the commit
  # time are read from the tree.
  defp facts(repo, snap, t, cx, git?) do
    real = Trees.real(t.path)
    dir? = File.dir?(t.path)
    owner = Map.get(snap.owners, real) || %{}
    head = head_for(t, dir?, git?, cx)
    landed = head != nil and MapSet.member?(snap.merged, {t.branch, head})
    admin = if dir?, do: admin_dir(repo, t.path)
    session = session_facts(cx, owner)
    commit_idle = if git? and landed, do: idle_of(commit_time(t.path, cx), cx.now)
    idle_days = min_days([commit_idle | session_idle(session)])
    read? = git? and dir?

    %{
      prunable: t.prunable == true,
      dir?: dir?,
      admin: admin,
      clean: if(read?, do: clean?(t.path, cx)),
      ignored: if(read?, do: ignored_names(t.path, cx)),
      busy: if(dir?, do: busy_in(cx.procs, real)),
      git_busy: dir? and git_busy?(t.path, admin),
      owner: owner["session"],
      session: session,
      head: head,
      landed: landed,
      idle_days: idle_days,
      min_idle_days: cx.min_idle
    }
  end

  defp head_for(t, dir?, git?, cx) do
    cond do
      not git? -> t.head
      dir? -> head_of(t.path, cx)
      true -> nil
    end
  end

  # the owner's session row: its status and how long ago it was last active; :missing when the row is unknown
  defp session_facts(cx, owner) do
    case owner["session"] do
      sid when sid in [nil, ""] ->
        nil

      sid ->
        case cx.session.(owner["topic"], sid) do
          %{} = row ->
            %{status: row["status"], idle_days: idle_of(parse_time(row["last_activity_at"]), cx.now)}

          _ ->
            :missing
        end
    end
  end

  defp session_idle(%{idle_days: d}), do: [d]
  defp session_idle(_), do: []

  # the smallest idle time is the newest activity: a tree counts as idle only when that activity is old
  defp min_days(times) do
    case Enum.reject(times, &is_nil/1) do
      [] -> nil
      known -> Enum.min(known)
    end
  end

  defp idle_of(nil, _now), do: nil
  defp idle_of(unix, now), do: (now - unix) / 86_400

  # the git admin dir a tree points to (`gitdir:` in its .git file), only when it is this repo's worktrees entry
  defp admin_dir(repo, path) do
    with {:ok, body} <- File.read(Path.join(path, ".git")),
         "gitdir: " <> rest <- String.trim(body) do
      admin = Trees.real(String.trim(rest))
      if String.starts_with?(admin, Trees.real(repo) <> "/.git/worktrees/"), do: admin
    else
      _ -> nil
    end
  end

  # a process whose working directory is in the tree (Linux /proc); nil when /proc cannot be listed
  defp process_cwds do
    case File.ls("/proc") do
      {:ok, entries} ->
        for e <- entries, e =~ ~r/^\d+$/, {:ok, cwd} <- [File.read_link("/proc/#{e}/cwd")], do: {e, cwd}

      _ ->
        nil
    end
  end

  defp busy_in(nil, _real), do: nil

  defp busy_in(procs, real) do
    for {pid, cwd} <- procs, cwd == real or String.starts_with?(cwd, real <> "/"), do: pid
  end

  defp git_busy?(path, admin) do
    File.exists?(Path.join([path, "_build", ".polianka-seeding"])) or
      (admin != nil and Enum.any?(["index.lock", "locked"], &File.exists?(Path.join(admin, &1))))
  end

  # re-read the tree and delete it when it still qualifies and its HEAD is the one that was judged
  defp remove(repo, t, row, cx) do
    again = assess(repo, Trees.snapshot(repo), t, cx)

    if again.verdict != :prune or again.head != row.head do
      "skipped, changed since the check: #{again.reason}"
    else
      delete_in_place(t.path, again.facts.admin)
    end
  end

  # `git worktree remove` deletes the admin entry before the files, so a failure partway leaves a tree with no git
  # link. This deletes in place and keeps the tree linked to git until the end: every entry but the .git link first
  # (a symlink is removed as a link, its target is never touched), then the link, the directory and last the admin
  # entry. A failure stops at once; the link and admin entry left behind keep git listing the tree for the next run.
  defp delete_in_place(path, admin) do
    with :ok <- clear(path),
         :ok <- File.rm(Path.join(path, ".git")),
         :ok <- File.rmdir(path),
         {:ok, _} <- File.rm_rf(admin) do
      "removed, branch kept"
    else
      {:error, reason, file} -> "remove failed: #{inspect(reason)} at #{file}, tree partly deleted, branch kept"
      {:error, reason} -> "remove failed: #{inspect(reason)}, tree partly deleted, branch kept"
    end
  end

  # every entry of the tree except its .git link, deleted as far as it goes; stops at the first failure
  defp clear(path) do
    with {:ok, names} <- File.ls(path) do
      Enum.reduce_while(names -- [".git"], :ok, fn name, :ok ->
        case clear_entry(Path.join(path, name)) do
          :ok -> {:cont, :ok}
          {:error, _, _} = err -> {:halt, err}
        end
      end)
    end
  end

  defp clear_entry(entry) do
    case File.lstat(entry) do
      {:ok, %{type: :directory}} ->
        case File.rm_rf(entry) do
          {:ok, _} -> :ok
          {:error, reason, file} -> {:error, reason, file}
        end

      {:ok, _} ->
        case File.rm(entry) do
          :ok -> :ok
          {:error, reason} -> {:error, reason, entry}
        end

      {:error, reason} ->
        {:error, reason, entry}
    end
  end

  # ------------------------------------------------------------------ git reads

  # the git timeout for one read: at most `ms`, and no longer than the time left in the run's budget
  defp budget(%{deadline: nil}, ms), do: ms
  defp budget(%{deadline: deadline}, ms), do: min(ms, max(deadline - now_ms(), 1_000))

  defp over_budget?(%{deadline: nil}), do: false
  defp over_budget?(%{deadline: deadline}), do: now_ms() >= deadline

  defp now_ms, do: System.monotonic_time(:millisecond)

  # top-level names of the ignored files and directories in the tree; nil when git cannot list them
  defp ignored_names(path, cx) do
    case Git.run(path, ["ls-files", "--others", "--ignored", "--exclude-standard", "--directory"],
           timeout: budget(cx, 60_000)
         ) do
      {:ok, out} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.map(&(&1 |> String.trim_trailing("/") |> String.split("/") |> hd()))
        |> Enum.uniq()

      _ ->
        nil
    end
  end

  defp head_of(path, cx) do
    case Git.rev(path, "HEAD", timeout: budget(cx, 30_000)) do
      {:ok, sha} -> sha
      _ -> nil
    end
  end

  defp clean?(path, cx) do
    case Git.run(path, ["status", "--porcelain", "--untracked-files=normal"], timeout: budget(cx, 60_000)) do
      {:ok, out} -> String.trim(out) == ""
      _ -> nil
    end
  end

  defp commit_time(path, cx) do
    case Git.run(path, ["log", "-1", "--format=%ct", "HEAD"], timeout: budget(cx, 30_000)) do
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

  # the session row of an owner in its topic's session table (nil when the topic or the row is not loaded)
  # the session rows of every owner topic, read once per run: one topic read serves all of its trees
  defp session_lookup(repos) do
    rows =
      repos
      |> Enum.flat_map(fn repo -> for {snap, t} <- candidates(repo), do: owner_topic(snap, t) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(&{&1, topic_rows(&1)})

    fn topic, sid ->
      case Map.fetch(rows, topic) do
        {:ok, :error} -> nil
        {:ok, by_id} -> Map.get(by_id, sid)
        :error -> session_row(topic, sid)
      end
    end
  end

  defp owner_topic(snap, t) do
    case Map.get(snap.owners, Trees.real(t.path)) do
      %{"topic" => topic} when is_binary(topic) -> topic
      _ -> nil
    end
  end

  # the topic's session rows by id; :error when the topic cannot be read (its sessions then count as missing)
  defp topic_rows(topic) do
    case Polianka.Topic.slim_rows(topic, "sessions", 5_000) do
      {:ok, rows} -> Map.new(rows, &{&1["id"], &1})
      _ -> :error
    end
  catch
    kind, reason ->
      Logger.warning("worktree prune: session rows of topic #{topic} unreadable: #{kind} #{inspect(reason, limit: 4)}")
      :error
  end

  defp session_row(topic, sid) when is_binary(topic) do
    case topic_rows(topic) do
      %{} = by_id -> Map.get(by_id, sid)
      _ -> nil
    end
  end

  defp session_row(_topic, _sid), do: nil

  # ------------------------------------------------------------------ plan file

  # the file name is fixed when the run starts, so the manifest and the outcome are written to the same file
  defp plan_path(root) do
    dir = Path.join([root || Path.expand("var"), "log", "worktree-prune"])
    File.mkdir_p!(dir)
    Path.join(dir, Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ") <> ".tsv")
  end

  defp write_plan(path, rows) do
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
