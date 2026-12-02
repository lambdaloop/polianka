defmodule Polianka.Sandbox do
  @moduledoc """
  bwrap argv for one session's jcode daemon (§5.1), ported from
  `polianka/ext/host/sandbox.ts` (`buildSandbox`, `effectiveAccess`).

  The whole filesystem is read-only (`--ro-bind / /`); exactly the effective
  access's writable paths are bound writable (realpath-resolved, parent
  first), read-only overlays go on top of writable parents (git hooks and
  config, other repos' `.git`, `.pi/`, topic `dev/`), the polianka config dir
  (tokens) is masked with an empty tmpfs and the private tmp is mounted over
  `/tmp`. Pure except for the injected fs probe.

  Unlike the TS host there is no `--die-with-parent`: the daemon is detached
  on purpose and must outlive a node restart (§8, deploy mid-turn).

  Inputs (map or keyword): `:session`, `:access` (write, data_write, commit),
  `:repo`, `:cwd`, `:private_tmp`, `:home`, `:config_dir`, `:argv` (the
  command to run inside), and optionally `:scratch_dir`, `:worktrees_dir`,
  `:git_repos`, `:commit_repo`, `:commit_repos`, `:host_rw` (paths only the
  host process writes: the jcode home and runtime dir), `:extra_rw`,
  `:extra_ro`, `:new_session` (default true), `:setenv`, `:bwrap`.
  """
  alias Polianka.Access.GitDirs
  alias Polianka.Fs
  alias Polianka.Guard.Paths
  alias Polianka.Sandbox.CredMasks

  defmodule Error do
    defexception [:message]
  end

  @dev_root_state [".git", ".polianka", "ledger.jsonl", "ledger-bodies", "topics"]
  # hub secrets that a node-launched daemon would otherwise inherit (R1)
  # a private dir in the session's tmp: XDG_RUNTIME_DIR inside the sandbox (the host's /run/user stays unseen)
  @xdg_runtime "xdg-runtime"
  @unset_env ~w(RELEASE_COOKIE SECRET_KEY_BASE POLIANKA_EDGE_TOKEN)
  @hub_ports [4369 | Enum.to_list(4370..4379)]
  @build_caches ~w(_build deps target var/build node_modules/.cache)
  @flags ~w(--unshare-user --unshare-pid --unshare-ipc --unshare-uts --share-net)

  @doc "Real filesystem probe (Polianka.Fs: these calls must not queue behind the VM's one file server)."
  def real_fs do
    %{
      realpath: &Paths.os_realpath/1,
      dir?: &Fs.dir?/1,
      symlink?: fn p -> Fs.link_type(p) == :symlink end,
      read: &ok_or_nil(Fs.read(&1)),
      # a `.git` this user cannot open (e.g. a root-owned 0500 /groups/.git) is no repo:
      # binding or Landlock-adding it makes the sandbox fail to start
      usable?: fn p -> if Fs.dir?(p), do: match?({:ok, _}, Fs.ls(p)), else: Fs.exists?(p) end,
      # branch ref dirs that do not exist yet (after pack-refs or a gc) are created, not dropped
      mkdir_p: &Fs.mkdir_p/1
    }
  end

  defp ok_or_nil({:ok, b}), do: b
  defp ok_or_nil(_), do: nil

  @doc "Realpath of a path that may not exist yet: resolve the deepest existing ancestor."
  def realpath_loose(p, fs) do
    abs = Path.expand(p)

    case fs.realpath.(abs) do
      r when is_binary(r) ->
        r

      nil ->
        parent = Path.dirname(abs)
        if parent == abs, do: abs, else: Path.join(realpath_loose(parent, fs), Path.basename(abs))
    end
  end

  @doc "Bind target of one write entry: a glob's static prefix; an existing path itself, a missing one its parent."
  def bind_of(entry, repo, fs, cwd \\ nil) do
    # a relative entry is relative to the session's checkout: its working dir when that is a
    # checkout root (a worktree of the repo), else the topic repo root. A cwd that is a plain
    # subdirectory (a session folder) must not re-root "lib/**" under it (access-v2-fix shape 7)
    abs =
      cond do
        String.starts_with?(entry, "/") -> entry
        entry == "**" -> repo
        true -> Path.join(rel_base(cwd, repo, fs), entry)
      end

    case Regex.run(~r/[*?\[{]/, abs, return: :index) do
      [{i, _}] ->
        head = binary_part(abs, 0, i)

        case :binary.matches(head, "/") do
          [] ->
            "/"

          ms ->
            {pos, _} = List.last(ms)
            if pos == 0, do: "/", else: binary_part(abs, 0, pos)
        end

      nil ->
        if fs.realpath.(abs), do: abs, else: Path.dirname(abs)
    end
  end

  @doc false
  def rel_base(nil, repo, _fs), do: repo

  def rel_base(cwd, repo, fs) do
    if cwd == repo or fs.realpath.(Path.join(cwd, ".git")) != nil, do: cwd, else: repo
  end

  @doc "Git dirs of a repo: `<r>/.git`, or for a linked worktree its gitdir plus the common dir."
  def git_dirs_of(r, fs) do
    dotgit = Path.join(r, ".git")

    cond do
      not usable_git?(dotgit, fs) ->
        []

      fs.dir?.(dotgit) ->
        [fs.realpath.(dotgit)]

      true ->
        with b when is_binary(b) <- fs.read.(dotgit),
             [_, gd] <- Regex.run(~r/^gitdir:\s*(.+)$/m, b),
             gd when is_binary(gd) <- fs.realpath.(Path.expand(String.trim(gd), r)) do
          common =
            with c when is_binary(c) <- fs.read.(Path.join(gd, "commondir")),
                 c when is_binary(c) <- fs.realpath.(Path.expand(String.trim(c), gd)),
                 true <- c != gd,
                 do: [c],
                 else: (_ -> [])

          [gd | common]
        else
          _ -> []
        end
    end
  end

  @doc """
  What a commit in the repo at `r` may write (rule 2): the whole git dir. The main checkout gets its `.git`,
  a linked tree its own admin dir plus the common dir (objects, every ref, `packed-refs`, `*.lock` files),
  because git writes `packed-refs`, `refs/` locks and reflogs outside any one branch dir. Hooks and config
  stay read-only overlays (`git_overlays/5`), as do the hub-owned tree pointers (`AdminOverlays`).
  """
  def commit_paths_of(r, fs), do: GitDirs.write_paths(git_dirs_of(r, fs))

  defp usable_git?(dotgit, fs),
    do: fs.realpath.(dotgit) != nil and Map.get(fs, :usable?, fn _ -> true end).(dotgit)

  defp inside?(p, root), do: Paths.inside?(p, root)

  @doc "The nearest dir at or above `p` holding a `.git` (dir or worktree file), below `home`; nil when none."
  def enclosing_repo(p, home, fs) do
    cond do
      p in ["/", ".", home] -> nil
      usable_git?(Path.join(p, ".git"), fs) -> fs.realpath.(p) || p
      true -> if Path.dirname(p) == p, do: nil, else: enclosing_repo(Path.dirname(p), home, fs)
    end
  end

  @doc "The effective access: every writable path with its kind and why (D56)."
  def effective_access(inp, fs \\ real_fs()) do
    inp = Map.new(inp)
    acc = access(inp)
    repo = realpath_loose(inp.repo, fs)
    home = realpath_loose(inp.home, fs)
    cwd = realpath_loose(inp.cwd, fs)
    writes = grant_writes(acc, repo, cwd, fs)
    commit_repos = commit_repos_for(inp, acc, repo, home, writes, fs)
    writes = writes ++ extra_writes(inp, commit_repos, repo, fs)
    tmp = realpath_loose(inp.private_tmp, fs)

    always =
      always_entries(inp, tmp, fs) ++
        build_caches(inp, [repo, cwd] ++ for(w <- writes, w.kind == :write, do: w.path), fs)

    uniq = Enum.uniq(for x <- writes ++ Enum.reject(always, &(&1.kind == :tmp)), do: x.path)

    writable =
      uniq |> Enum.reject(fn c -> Enum.any?(uniq, &(&1 != c and inside?(c, &1))) end) |> Enum.sort_by(&String.length/1)

    %{
      schema: "polianka.effective_access/1",
      root: repo,
      cwd: cwd,
      writes: writes,
      always: always,
      readonly: [],
      writable: writable,
      tmp: %{host: tmp, inside: "/tmp"},
      network: acc["network"] || "on",
      jobs: acc["jobs"] == true,
      commit: acc["commit"] == true
    }
  end

  # Every session gets its private tmp at /tmp (Lili: "every session should have /tmp");
  # writable paths that live under the host /tmp are bound again on top of it.
  defp always_entries(inp, tmp, fs) do
    host_rw = for f <- inp[:host_rw] || [], do: realpath_loose(f, fs)

    if(inp[:scratch_dir],
      do: [%{path: realpath_loose(inp.scratch_dir, fs), kind: :scratch, by: :agent, why: "its scratch folder"}],
      else: []
    ) ++
      if(inp[:worktrees_dir],
        do: [
          %{
            path: realpath_loose(inp.worktrees_dir, fs),
            kind: :worktrees,
            by: :agent,
            why: "dev/worktrees (own worktrees writable without a restart)"
          }
        ],
        else: []
      ) ++
      [%{path: tmp, kind: :tmp, by: :agent, why: "its private /tmp, mounted at /tmp"}] ++
      for(
        f <- host_rw,
        do: %{path: f, kind: :host, by: :host, why: "jcode home / runtime dir (written by the daemon)"}
      )
  end

  defp grant_writes(acc, repo, cwd, fs) do
    for(
      w <- acc["write"],
      do: %{path: realpath_loose(bind_of(w, repo, fs, cwd), fs), kind: :write, entry: w, by: :agent, why: "write #{w}"}
    ) ++
      for(
        w <- acc["data_write"],
        do: %{
          path: realpath_loose(bind_of(w, repo, fs, cwd), fs),
          kind: :data_write,
          entry: w,
          by: :agent,
          why: "data_write #{w}"
        }
      )
  end

  defp commit_repos_for(inp, acc, repo, home, writes, fs) do
    commit_repo =
      case Map.fetch(inp, :commit_repo) do
        :error -> repo
        {:ok, nil} -> nil
        {:ok, r} -> realpath_loose(r, fs)
      end

    commit_repos =
      if acc["commit"],
        do: Enum.uniq(for(r <- (inp[:commit_repos] || []) ++ List.wrap(commit_repo), do: realpath_loose(r, fs))),
        else: []

    # commit: true covers the repo of every write grant too (lib/** of another repo commits there),
    # and a linked worktree's gitdir plus its common dir (git_dirs_of/2)
    if acc["commit"],
      do:
        Enum.uniq(
          commit_repos ++ for(w <- writes, w.kind == :write, r = enclosing_repo(w.path, home, fs), r != nil, do: r)
        ),
      else: []
  end

  defp extra_writes(inp, commit_repos, repo, fs) do
    for(
      r <- commit_repos,
      gd <- commit_paths_of(r, fs),
      uniq: true,
      do: %{
        path: gd,
        kind: :commit,
        entry: rel(r, repo),
        repo: r,
        by: :agent,
        why: "commit: #{rel(r, repo)} (its whole git dir; hooks and config stay read-only)"
      }
    ) ++
      for(
        w <- inp[:extra_rw] || [],
        do: %{path: realpath_loose(w, fs), kind: :user_extra, entry: w, by: :agent, why: "sandbox.extra_rw"}
      )
  end

  @doc """
  Build caches writable in every session (access review option B): the
  existing `_build`, `deps`, `target`, `var/build` and `node_modules/.cache`
  dirs directly under the session's repo, its cwd and every repo it may write
  (a write entry holding a `.git`). Decision: a session runs code (tests,
  builds) in its repo and cwd whatever its `write` access, so their caches are
  writable even with `write: false`; a read-only session can thus change its
  own build output (a low-risk covert channel, noted in the review). `.pixi`
  is NOT included: its envs are shared with the hub; package caches already
  go to the private tmp (`PIXI_CACHE_DIR`, ...). Missing caches are not
  created (no litter), caches inside a blocklisted path are dropped.
  `:build_caches` (inputs) or `config :polianka, :test_sandbox_build_caches`
  replaces the names; `[]` disables.
  """
  def build_caches(inp, roots, fs) do
    names = Map.get_lazy(inp, :build_caches, fn -> Polianka.Config.get(:test_sandbox_build_caches) || @build_caches end)
    {own, others} = Enum.split(roots, 2)
    roots = Enum.uniq(own ++ for(r <- others, fs.realpath.(Path.join(r, ".git")) != nil, do: r))

    for r <- roots,
        n <- names,
        c = fs.realpath.(Path.join(r, n)),
        c != nil,
        fs.dir?.(c),
        inside?(c, r) or local_build?(r, n, c, fs),
        uniq: true,
        do: %{path: c, kind: :cache, by: :agent, why: "build cache #{n} (the session runs code here)"}
  end

  @doc """
  True when `c` is the node-local dir that the linked tree `r` links for `n` (`_build` or `target`, see
  Polianka.Tools.Worktree.localize_build_dirs/4): exactly `<build root>/<repo>/<topic>/<tree>/<n>`, the topic
  read from the tree's own HEAD. Any other target outside the tree stays unwritable.
  """
  def local_build?(r, n, c, fs) do
    with [gd | _] <- git_dirs_of(r, fs),
         head when is_binary(head) <- fs.read.(Path.join(gd, "HEAD")),
         [_, topic] <- Regex.run(~r{^ref: refs/heads/polianka/wt/([^/\s]+)/}m, head),
         root when is_binary(root) <- Polianka.Tools.Worktree.build_root_path() do
      repo = Path.dirname(Path.dirname(Path.dirname(r)))
      fs.realpath.(Path.join([root, Path.basename(repo), topic, Path.basename(r), n])) == c
    else
      _ -> false
    end
  end

  @doc "Build the sandbox spec: binds, argv (with `--` and the command), its sha, rw paths, overlays, mkdirs."
  def build(inp, fs \\ real_fs()) do
    inp = Map.new(inp)
    acc = access(inp)
    repo = realpath_loose(inp.repo, fs)
    dev = realpath_loose(Path.join(repo, "dev"), fs)
    config = realpath_loose(inp.config_dir, fs)
    cwd = realpath_loose(inp.cwd, fs)
    eff = effective_access(inp, fs)
    {rw, mkdir, host_paths, commit} = grant_plan(acc, eff, fs)

    {overlays, skipped} = overlay_plan(inp, acc, eff, {repo, dev, cwd}, {host_paths, commit}, fs)
    {ro, skipped, regrant} = resolve_overlays(overlays, skipped, rw, eff, fs)
    tmp = eff.tmp.host
    over_tmp = eff.tmp.inside == "/tmp"
    skipped = if over_tmp, do: skipped, else: skipped ++ [tmp_skip()]

    {mkdir, own, rebind} = plan_dirs(inp, {rw, ro}, host_paths, tmp, mkdir, fs)
    binds = base_binds(rw, ro, {rebind, regrant}, tmp, over_tmp, tmp_reads(rw, [repo, cwd]))
    {binds, skipped} = config_mask(binds, skipped, rw, config, fs)

    render(
      inp,
      %{
        acc: acc,
        eff: eff,
        rw: rw,
        ro: ro,
        binds: binds,
        skipped: skipped,
        mkdir: mkdir,
        own: own,
        over_tmp: over_tmp,
        tmp: tmp,
        repo: repo,
        dev: dev,
        cwd: cwd
      },
      fs
    )
  end

  defp tmp_skip, do: %{path: "/tmp", reason: "essential paths under /tmp; private tmp bound at its own path"}

  # The rw binds, the dirs to create, the host paths and the commit dirs/repos of an effective access.
  defp grant_plan(acc, eff, fs) do
    all = eff.writes ++ eff.always
    rw = for p <- eff.writable, do: {p, Enum.find_value(all, "access", &(&1.path == p && &1.why))}
    host_paths = for a <- eff.always, a.kind == :host, do: a.path
    # every path the Landlock prefix gets as --rw/--nodelete, not only the maximal ones in `rw`:
    # polianka-exec exits with ENOENT on a missing one (a nested dev/specs grant in a fresh worktree)
    mkdir = for p <- Enum.uniq(Enum.map(all, & &1.path)), fs.realpath.(p) == nil, p not in host_paths, do: p
    commit_dirs = for w <- eff.writes, w.kind == :commit, do: w.path
    commit_repos = if acc["commit"], do: Enum.uniq(for(w <- eff.writes, w.kind == :commit, do: w.repo)), else: []
    {rw, mkdir, host_paths, {commit_dirs, commit_repos}}
  end

  defp overlay_plan(inp, acc, eff, {repo, dev, cwd}, {host_paths, {commit_dirs, commit_repos}}, fs) do
    overlays =
      for(n <- @dev_root_state, do: {Path.join(dev, n), "root-owned state in dev/"}) ++
        if Enum.any?(
             acc["write"],
             &(not String.starts_with?(&1, "/") and (&1 == "dev" or String.starts_with?(&1, "dev/")))
           ), do: [], else: [{dev, "topic dev/ (polianka tools only)"}]

    {overlays, skipped} = pi_overlays(overlays, Enum.uniq([repo, cwd]), [eff.tmp.host | host_paths])

    overlays = overlays ++ git_overlays(inp, acc, repo, {commit_dirs, commit_repos}, fs)

    {overlays ++ for(o <- inp[:extra_ro] || [], do: {realpath_loose(o, fs), "sandbox.extra_ro"}), skipped}
  end

  # `.pi/` of the repo and the cwd is root-owned runtime state, unless the session's home lives inside it
  defp pi_overlays(overlays, dirs, need_rw) do
    Enum.reduce(dirs, {overlays, []}, fn d, {o, s} ->
      pi = Path.join(d, ".pi")

      if Enum.any?(need_rw, &inside?(&1, pi)),
        do: {o, s ++ [%{path: pi, reason: "holds the session's home; left writable"}]},
        else: {o ++ [{pi, "root-owned runtime state (.pi/)"}], s}
    end)
  end

  # hooks/config of the commit dirs, the .git of every repo this session does not commit to, and the tree pointers
  defp git_overlays(inp, acc, repo, {commit_dirs, commit_repos}, fs) do
    hooks =
      for(gd <- commit_dirs, n <- ["hooks", "config"], do: {Path.join(gd, n), "git hooks/config (never writable)"})

    internals =
      for g <- Enum.uniq([repo | for(x <- inp[:git_repos] || [], do: realpath_loose(x, fs))]),
          g not in commit_repos,
          dg = fs.realpath.(Path.join(g, ".git")),
          not (dg != nil and dg in commit_dirs),
          do:
            {Path.join(g, ".git"),
             if(acc["commit"],
               do: "git internals (not this session's repo)",
               else: "git internals (no commit access)"
             )}

    repos = Enum.uniq([repo | for(x <- inp[:git_repos] || [], do: realpath_loose(x, fs))])
    hooks ++ internals ++ Polianka.Sandbox.AdminOverlays.for_repos(repos, inp[:worktree_topic])
  end

  defp resolve_overlays(overlays, skipped, rw, eff, fs) do
    {ro, skipped} =
      Enum.reduce(overlays, {[], skipped}, fn {p, why}, {ro, s} ->
        case fs.realpath.(p) do
          nil -> {ro, s ++ [%{path: p, reason: "missing"}]}
          r -> if Enum.any?(rw, fn {w, _} -> inside?(r, w) end), do: {ro ++ [{r, why}], s}, else: {ro, s}
        end
      end)

    ro = Enum.uniq_by(ro, &elem(&1, 0))
    # granted access is the only rule: an overlay never covers a grant. A grant that is the
    # overlay itself drops it; a grant inside an overlay is bound again on top of it
    grants = for w <- eff.writes, w.kind in [:write, :data_write, :user_extra, :commit], uniq: true, do: w.path
    ro = Enum.reject(ro, fn {r, _} -> r in grants end)
    regrant = for g <- grants, Enum.any?(ro, fn {r, _} -> inside?(g, r) and r != g end), do: g
    {ro, skipped, regrant}
  end

  defp plan_dirs(inp, {_rw, ro}, host_paths, tmp, mkdir, fs) do
    mkdir = if fs.realpath.(tmp) == nil, do: mkdir ++ [tmp], else: mkdir
    mkdir = mkdir ++ [Path.join(tmp, @xdg_runtime)]
    own = for(k <- [:scratch_dir, :worktrees_dir], inp[k], do: realpath_loose(inp[k], fs)) ++ host_paths
    rebind = Enum.filter(own, fn o -> Enum.any?(ro, fn {r, _} -> inside?(o, r) and r != o end) end)
    {Enum.uniq(mkdir ++ for(o <- rebind ++ own, fs.realpath.(o) == nil, do: o)), own, rebind}
  end

  # The checkout and cwd when they live under the host /tmp: the private /tmp hides them, so they are
  # bound again read-only on top of it (else the sandbox sees empty dirs that bwrap made in the
  # private tmp, and writes there look like writes to the checkout).
  defp tmp_reads(rw, roots) do
    roots
    |> Enum.filter(&inside?(&1, "/tmp"))
    |> Enum.reject(fn r -> Enum.any?(rw, fn {w, _} -> inside?(r, w) end) end)
    |> Enum.uniq()
    |> top_only()
  end

  defp base_binds(rw, ro, {rebind, regrant}, tmp, over_tmp, tmp_reads) do
    # A bind nested in another bind is a mountpoint, and rmdir of a mountpoint fails with EBUSY even
    # when it is empty. A bind over a read-only overlay hides the overlays under it. So each own or
    # granted dir is bound once, at the top of its nest, and the read-only overlays under those tops
    # are applied again after them.
    tops = top_only(Enum.uniq(rebind ++ regrant))
    {under, now} = Enum.split_with(ro, fn {r, _} -> Enum.any?(tops, &(&1 != r and inside?(r, &1))) end)

    [
      %{op: "ro-bind", src: "/", dst: "/", why: "whole FS read-only"},
      %{op: "dev-bind", src: "/dev", dst: "/dev", why: "GPUs and ttys"},
      %{op: "tmpfs", dst: "/dev/shm", why: "private /dev/shm (semaphores, multiprocessing)"},
      %{op: "proc", dst: "/proc"}
    ] ++
      for({p, why} <- rw, not inside?(p, "/tmp"), do: %{op: "bind", src: p, dst: p, why: why}) ++
      [
        if(over_tmp,
          do: %{op: "bind", src: tmp, dst: "/tmp", why: "private /tmp"},
          else: %{op: "bind", src: tmp, dst: tmp, why: "private tmp (TMPDIR)"}
        )
      ] ++
      for(p <- tmp_reads, over_tmp, do: %{op: "ro-bind", src: p, dst: p, why: "checkout under the host /tmp"}) ++
      for({p, why} <- rw, inside?(p, "/tmp"), do: %{op: "bind", src: p, dst: p, why: why}) ++
      for({p, why} <- now, do: %{op: "ro-bind", src: p, dst: p, why: why}) ++
      for(t <- tops, do: top_bind(t, rebind)) ++
      for(
        {p, why} <- Enum.sort_by(under, fn {r, _} -> length(Path.split(r)) end),
        do: %{op: "ro-bind", src: p, dst: p, why: why}
      )
  end

  defp top_bind(t, rebind) do
    why =
      if t in rebind,
        do: "own scratch/worktree/home (over a read-only overlay)",
        else: "granted (over a read-only overlay)"

    %{op: "bind", src: t, dst: t, why: why}
  end

  # the paths with no strict ancestor in the list
  defp top_only(paths), do: Enum.reject(paths, fn p -> Enum.any?(paths, &(&1 != p and inside?(p, &1))) end)

  defp config_mask(binds, skipped, rw, config, fs) do
    cond do
      Enum.any?(rw, fn {p, _} -> inside?(p, config) or inside?(config, p) end) ->
        {binds, skipped ++ [%{path: config, reason: "granted writable (no mask)"}]}

      fs.realpath.(config) ->
        {binds ++ [%{op: "tmpfs", dst: config, perms: "0000", why: "token mask (EACCES)"}], skipped}

      true ->
        {binds, skipped ++ [%{path: config, reason: "missing (no mask needed)"}]}
    end
  end

  defp render(inp, c, fs) do
    %{eff: eff, binds: binds, over_tmp: over_tmp, tmp: tmp} = c

    flags =
      net_flags(@flags, inp[:net_args]) ++
        if(Map.get(inp, :new_session, true) != false, do: ["--new-session"], else: [])

    argv = [inp[:bwrap] || "bwrap" | Enum.flat_map(binds, &bind_argv/1)] ++ flags ++ ["--chdir", c.cwd]
    t = if over_tmp, do: "/tmp", else: tmp
    profile = profile_for(c)
    env = sandbox_env(inp, profile, t)

    {binds1, hidden} = secret_masks(inp, binds, fs)
    {binds2, masked} = CredMasks.masks(inp, fs)
    argv = argv ++ Enum.flat_map(binds1 ++ binds2, &bind_argv/1)

    argv =
      argv ++
        Enum.flat_map(@unset_env, &["--unsetenv", &1]) ++
        Enum.flat_map(Enum.sort(env), fn {k, v} -> ["--setenv", k, v] end) ++
        ["--" | landlock_argv(inp, eff, t) ++ prelude_argv(inp[:prelude]) ++ (inp[:argv] || [])]

    sha = "sha256:" <> (:crypto.hash(:sha256, JSON.encode!(argv)) |> Base.encode16(case: :lower))

    spec(inp, c, %{
      binds: binds ++ binds1 ++ binds2,
      flags: flags,
      argv: argv,
      sha: sha,
      masked: Enum.uniq(hidden ++ masked)
    })
  end

  defp profile_for(%{eff: eff, rw: rw, own: own, repo: repo, dev: dev}) do
    caches = for a <- eff.always, a.kind == :cache, do: a.path

    if Enum.any?(rw, fn {p, _} ->
         p not in caches and inside?(p, repo) and not inside?(p, dev) and not Enum.any?(own, &inside?(p, &1))
       end), do: "code_rw", else: "code_ro"
  end

  defp sandbox_env(inp, profile, t) do
    Map.merge(Map.merge(inp[:net_env] || %{}, inp[:setenv] || %{}), %{
      "POLIANKA_SANDBOX" => profile,
      "TMPDIR" => t,
      "XDG_RUNTIME_DIR" => "#{t}/#{@xdg_runtime}",
      "XDG_CACHE_HOME" => "#{t}/.cache",
      "npm_config_cache" => "#{t}/.cache/npm",
      "PIP_CACHE_DIR" => "#{t}/.cache/pip",
      "UV_CACHE_DIR" => "#{t}/.cache/uv",
      "PIXI_CACHE_DIR" => "#{t}/.cache/pixi",
      "RATTLER_CACHE_DIR" => "#{t}/.cache/rattler",
      "PYTHONPYCACHEPREFIX" => "#{t}/pycache",
      "MPLCONFIGDIR" => "#{t}/.cache/matplotlib"
    })
  end

  # The sandbox spec map; `r` carries the rendered binds, flags, argv, its sha and the masked paths.
  defp spec(inp, c, r) do
    %{acc: acc, eff: eff, rw: rw, ro: ro, mkdir: mkdir, skipped: skipped, repo: repo, dev: dev, cwd: cwd} = c

    %{
      schema: "polianka.sandbox/1",
      session: inp[:session],
      profile: profile_for(c),
      state: "on",
      binds: r.binds,
      flags: r.flags,
      argv: r.argv,
      argv_sha: r.sha,
      rw: for({p, _} <- rw, do: p),
      ro_overlays: for({p, _} <- ro, do: p),
      mkdir: mkdir,
      skipped: skipped,
      masked: r.masked,
      landlock: inp[:landlock] != nil,
      effective: %{eff | readonly: for({p, why} <- ro, do: %{path: p, why: why})},
      inputs: %{repo: repo, dev: dev, cwd: cwd, access: acc}
    }
  end

  @doc """
  Hub secrets hidden inside every profile (audit R1). Default set
  (`:secret_masks` replaces it, `:extra_masks` adds to it):

    * the live data dir is NOT masked (Lili 2026-11-23: granted access is the only rule
      for live state; what a session may not write is read-only like any other path);
    * `$RELEASE_ROOT/releases/COOKIE` and `~/.erlang.cookie`;
    * model-provider logins (`~/.jcode`, `~/.claude`, `~/.codex`, opencode) are
      NOT masked: the session's jcode home links its `auth.json` to `~/.jcode`
      and the daemon (inside this sandbox) needs them to reach the model;
    * `jcode*.sock` in `:runtime_dir` (default `$XDG_RUNTIME_DIR`).

  Directories get a tmpfs mounted `--perms 0000` (`0111` when a
  bind is replayed inside, so it stays reachable by full path): listing or
  reading fails with EACCES instead of showing an empty folder. Files get
  `/dev/null`. Afterwards every
  earlier bind whose target lies inside a masked directory is replayed (the
  session's own home, run dir, private tmp and their read-only overlays), and
  the `:mask_keep` paths (default `~/.jcode/builds`, plus the command and the
  Landlock binary) plus repo and cwd are bound back read-only. Returns
  `{binds, masked_paths}`.
  """
  def secret_masks(inp, binds, fs \\ real_fs()) do
    inp = Map.new(inp)
    home = inp[:user_home] || System.user_home!()
    {dirs, files} = mask_targets(inp, home, fs)
    under = fn p -> Enum.any?(dirs, &inside?(p, &1)) end

    kept =
      (inp[:mask_keep] || [Path.join(home, ".jcode/builds")]) ++
        [List.first(inp[:argv] || []), inp[:landlock], inp[:repo], inp[:cwd]]

    # 0111: nothing listable or readable (EACCES, not an empty folder), but the
    # replayed/kept binds below stay reachable by their full path; 0000 when none
    needs_x = fn d ->
      Enum.any?(binds, &(&1.op in ["bind", "ro-bind"] and inside?(&1.dst, d))) or
        Enum.any?(kept, &(is_binary(&1) and String.starts_with?(&1, "/") and inside?(realpath_loose(&1, fs), d)))
    end

    masks = dir_masks(dirs, needs_x) ++ for(f <- files, do: file_mask(f, inp[:private_cookie]))

    replay = for b <- binds, b.op in ["bind", "ro-bind"], under.(b.dst), do: b
    {masks ++ keep_binds(kept, replay, under, fs) ++ replay, dirs ++ files}
  end

  defp dir_masks(dirs, needs_x) do
    for d <- dirs,
        do: %{
          op: "tmpfs",
          dst: d,
          perms: if(needs_x.(d), do: "0111", else: "0000"),
          why: "hub secrets masked (R1, EACCES)"
        }
  end

  # `~/.erlang.cookie` shows the session's own private cookie (`:private_cookie`, made by the daemon) when it
  # exists, so erl and mix can run distributed inside the sandbox without the hub's cookie.
  defp file_mask(f, cookie) do
    if is_binary(cookie) and Path.basename(f) == ".erlang.cookie" and File.regular?(cookie),
      do: %{op: "ro-bind", src: cookie, dst: f, why: "private erlang cookie (the hub's stays hidden)"},
      else: %{op: "ro-bind", src: "/dev/null", dst: f, why: "hub secret masked (R1)"}
  end

  # The directories and files to mask, resolved against the filesystem.
  defp mask_targets(inp, home, fs) do
    paths = (inp[:secret_masks] || default_secret_paths(inp, home)) ++ (inp[:extra_masks] || [])
    paths = for p <- paths, is_binary(p), r = fs.realpath.(Path.expand(p)), uniq: true, do: r
    dirs = Enum.filter(paths, &fs.dir?.(&1))
    # a directory inside another masked directory needs no own mount
    dirs = Enum.reject(dirs, fn d -> Enum.any?(dirs, &(&1 != d and inside?(d, &1))) end)
    files = Enum.reject(paths, fn f -> f in dirs or fs.dir?.(f) or Enum.any?(dirs, &inside?(f, &1)) end)
    {dirs, files}
  end

  defp keep_binds(kept, replay, under, fs) do
    for k <- kept,
        is_binary(k),
        String.starts_with?(k, "/"),
        r = fs.realpath.(k),
        under.(r),
        not Enum.any?(replay, &inside?(r, &1.dst)),
        uniq: true,
        do: %{op: "ro-bind", src: r, dst: r, why: "needed inside a masked dir (read-only)"}
  end

  defp default_secret_paths(inp, home) do
    rel = System.get_env("RELEASE_ROOT")
    rt = inp[:runtime_dir] || System.get_env("XDG_RUNTIME_DIR")

    socks =
      if rt && File.dir?(rt),
        do:
          for(f <- File.ls!(rt), String.starts_with?(f, "jcode"), String.ends_with?(f, ".sock"), do: Path.join(rt, f)),
        else: []

    [rel && Path.join(rel, "releases/COOKIE"), Path.join(home, ".erlang.cookie")] ++ socks
  end

  @doc """
  `polianka-exec` prefix (Landlock) when `:landlock` (the binary path) is set:
  data_write paths get `--nodelete` (create and append, never delete or
  overwrite), every other writable path `--rw`; without jobs access the
  `:jobs_bin_dirs` get `--noexec`. Empty when Landlock is off.
  """
  def landlock_argv(inp, eff, tmp) do
    case inp[:landlock] do
      nil ->
        []

      bin ->
        all = eff.writes ++ eff.always
        data = for w <- all, w.kind == :data_write, do: w.path
        # the private tmp is granted by its path inside the sandbox (`tmp`): when it is mounted
        # at /tmp its host path may not exist in there (a host tmp under /tmp is hidden)
        rw = Enum.uniq(for(w <- all, w.kind not in [:data_write, :tmp], do: w.path) ++ [tmp])
        noexec = if eff.jobs, do: [], else: inp[:jobs_bin_dirs] || []

        [bin] ++
          Enum.flat_map(rw, &["--rw", &1]) ++
          Enum.flat_map(Enum.uniq(data) -- rw, &["--nodelete", &1]) ++
          Enum.flat_map(noexec, &["--noexec", &1]) ++
          Enum.flat_map(deny_tcp(inp), &["--deny-tcp-connect", to_string(&1)]) ++ ["--"]
    end
  end

  @doc """
  TCP ports a sandbox may not connect to (R1): epmd (4369) and the hub's
  pinned distribution range (rel/vm.args.eex, 4370-4379), plus any ports in
  `Polianka.Sandbox.Blocklist.ports/0` (none by default: the live hub website
  is readable). `:deny_tcp` or
  `config :polianka, :sandbox_deny_tcp` overrides; `[]` disables.
  """
  def deny_tcp(inp) do
    inp[:deny_tcp] || Polianka.Config.get(:sandbox_deny_tcp) ||
      Enum.uniq(@hub_ports ++ Polianka.Sandbox.Blocklist.ports())
  end

  @doc "Network flags: `--share-net` unless egress args (e.g. `--unshare-net` plus the proxy socket bind) replace it."
  def net_flags(flags, nil), do: flags
  def net_flags(flags, args) when is_list(args), do: List.delete(flags, "--share-net") ++ args

  defp prelude_argv(nil), do: []
  defp prelude_argv(p), do: ["sh", "-c", p, "polianka-egress"]

  defp bind_argv(%{op: "proc", dst: d}), do: ["--proc", d]
  defp bind_argv(%{op: "tmpfs", dst: d, perms: p}), do: ["--perms", p, "--tmpfs", d]
  defp bind_argv(%{op: "tmpfs", dst: d}), do: ["--tmpfs", d]
  defp bind_argv(%{op: op, src: s, dst: d}), do: ["--" <> op, s, d]

  @doc "Readable bind table."
  def describe(spec) do
    lines =
      ["profile #{spec.profile} · #{spec.argv_sha}"] ++
        for(
          b <- spec.binds,
          do:
            "#{String.pad_trailing(b.op, 9)} #{if b[:src] && b.src != b.dst, do: "#{b.src} → ", else: ""}#{b.dst}#{if b[:why], do: "   # #{b.why}", else: ""}"
        ) ++
        for(s <- spec.skipped, do: "skipped   #{s.path}   # #{s.reason}")

    Enum.join(lines, "\n")
  end

  @doc "Startup probe: bwrap present, user namespaces allowed, --ro-bind enforced."
  def probe(repo, bwrap \\ "bwrap") do
    base = ~w(--ro-bind / / --dev /dev --proc /proc --unshare-user)
    run = fn args -> System.cmd("timeout", ["5", bwrap | args], stderr_to_stdout: true, env: []) end

    case Polianka.Safe.run(:sandbox_probe, fn -> run.(["--version"]) end, {"", 127}) do
      {v, 0} ->
        case run.(base ++ ["--unshare-pid", "true"]) do
          {_, 0} ->
            probe_file = Path.join(realpath_loose(repo, real_fs()), ".polianka_probe")

            case run.(base ++ ["sh", "-c", "touch '#{probe_file}'"]) do
              {_, 0} ->
                File.rm(probe_file)
                %{ok: false, version: String.trim(v), reason: :probe_failed}

              _ ->
                %{ok: true, version: String.trim(v), reason: nil}
            end

          {e, _} ->
            %{ok: false, version: String.trim(v), reason: :userns_denied, stderr: e}
        end

      _ ->
        %{ok: false, version: nil, reason: :bwrap_missing}
    end
  end

  defp access(inp) do
    a = Map.new(inp[:access] || %{}, fn {k, v} -> {to_string(k), v} end)
    a |> Map.put("write", List.wrap(a["write"])) |> Map.put("data_write", List.wrap(a["data_write"]))
  end

  defp rel(r, repo) do
    case Path.relative_to(r, repo) do
      ^r -> if r == repo, do: ".", else: r
      "" -> "."
      x -> x
    end
  end
end
