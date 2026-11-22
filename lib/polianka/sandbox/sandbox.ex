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

  defmodule Error do
    defexception [:message]
  end

  @dev_root_state [".git", ".polianka", "ledger.jsonl", "ledger-bodies", "topics"]
  @flags ~w(--unshare-user --unshare-pid --unshare-ipc --unshare-uts --share-net)

  @doc "Real filesystem probe."
  def real_fs do
    %{
      realpath: fn p -> if File.exists?(p), do: Polianka.Guard.Paths.os_realpath(p), else: nil end,
      dir?: &File.dir?/1,
      read: fn p -> case File.read(p) do {:ok, b} -> b; _ -> nil end end
    }
  end

  @doc "Realpath of a path that may not exist yet: resolve the deepest existing ancestor."
  def realpath_loose(p, fs) do
    abs = Path.expand(p)
    case fs.realpath.(abs) do
      r when is_binary(r) -> r
      nil ->
        parent = Path.dirname(abs)
        if parent == abs, do: abs, else: Path.join(realpath_loose(parent, fs), Path.basename(abs))
    end
  end

  @doc "Bind target of one write entry: a glob's static prefix; an existing path itself, a missing one its parent."
  def bind_of(entry, repo, fs) do
    abs = cond do
      String.starts_with?(entry, "/") -> entry
      entry == "**" -> repo
      true -> Path.join(repo, entry)
    end
    case Regex.run(~r/[*?\[{]/, abs, return: :index) do
      [{i, _}] ->
        head = binary_part(abs, 0, i)
        case :binary.matches(head, "/") do
          [] -> "/"
          ms -> {pos, _} = List.last(ms); if pos == 0, do: "/", else: binary_part(abs, 0, pos)
        end
      nil -> if fs.realpath.(abs), do: abs, else: Path.dirname(abs)
    end
  end

  @doc "Git dirs of a repo: `<r>/.git`, or for a linked worktree its gitdir plus the common dir."
  def git_dirs_of(r, fs) do
    dotgit = Path.join(r, ".git")
    cond do
      fs.realpath.(dotgit) == nil -> []
      fs.dir?.(dotgit) -> [fs.realpath.(dotgit)]
      true ->
        with b when is_binary(b) <- fs.read.(dotgit),
             [_, gd] <- Regex.run(~r/^gitdir:\s*(.+)$/m, b),
             gd when is_binary(gd) <- fs.realpath.(Path.expand(String.trim(gd), r)) do
          common = with c when is_binary(c) <- fs.read.(Path.join(gd, "commondir")),
                        c when is_binary(c) <- fs.realpath.(Path.expand(String.trim(c), gd)),
                        true <- c != gd, do: [c], else: (_ -> [])
          [gd | common]
        else
          _ -> []
        end
    end
  end

  defp inside?(p, root), do: Polianka.Guard.Paths.inside?(p, root)

  @doc "The effective access: every writable path with its kind and why (D56)."
  def effective_access(inp, fs \\ real_fs()) do
    inp = Map.new(inp)
    acc = access(inp)
    repo = realpath_loose(inp.repo, fs)
    home = realpath_loose(inp.home, fs)
    config = realpath_loose(inp.config_dir, fs)
    cwd = realpath_loose(inp.cwd, fs)
    writes =
      for(w <- acc["write"], do: %{path: realpath_loose(bind_of(w, repo, fs), fs), kind: :write, entry: w, by: :agent, why: "write #{w}"}) ++
      for(w <- acc["data_write"], do: %{path: realpath_loose(bind_of(w, repo, fs), fs), kind: :data_write, entry: w, by: :agent, why: "data_write #{w}"})
    commit_repo = case Map.fetch(inp, :commit_repo) do
      :error -> repo
      {:ok, nil} -> nil
      {:ok, r} -> realpath_loose(r, fs)
    end
    commit_repos =
      if acc["commit"],
        do: Enum.uniq(for(r <- (inp[:commit_repos] || []) ++ List.wrap(commit_repo), do: realpath_loose(r, fs))),
        else: []
    writes = writes ++
      for(r <- commit_repos, gd <- git_dirs_of(r, fs),
          do: %{path: gd, kind: :commit, entry: rel(r, repo), by: :agent, why: "commit: git dir of #{rel(r, repo)} (hooks/ and config read-only)"}) ++
      for(w <- inp[:extra_rw] || [], do: %{path: realpath_loose(w, fs), kind: :user_extra, entry: w, by: :agent, why: "sandbox.extra_rw"})
    tmp = realpath_loose(inp.private_tmp, fs)
    host_rw = for f <- inp[:host_rw] || [], do: realpath_loose(f, fs)
    over_tmp = not Enum.any?([repo, cwd | host_rw], &inside?(&1, "/tmp"))
    always =
      (if inp[:scratch_dir], do: [%{path: realpath_loose(inp.scratch_dir, fs), kind: :scratch, by: :agent, why: "its scratch folder"}], else: []) ++
      (if inp[:worktrees_dir], do: [%{path: realpath_loose(inp.worktrees_dir, fs), kind: :worktrees, by: :agent, why: "dev/worktrees (own worktrees writable without a restart)"}], else: []) ++
      [%{path: tmp, kind: :tmp, by: :agent, why: "its private /tmp#{if over_tmp, do: ", mounted at /tmp", else: ""}"}] ++
      for(f <- host_rw, do: %{path: f, kind: :host, by: :host, why: "jcode home / runtime dir (written by the daemon)"})
    for x <- writes ++ always do
      if x.path == "/" or x.path == home or inside?(x.path, config),
        do: raise(Error, "refusing writable bind #{x.path} (#{x.why})")
    end
    uniq = Enum.uniq(for x <- writes ++ Enum.reject(always, &(&1.kind == :tmp)), do: x.path)
    writable = uniq |> Enum.reject(fn c -> Enum.any?(uniq, &(&1 != c and inside?(c, &1))) end) |> Enum.sort_by(&String.length/1)
    %{schema: "polianka.effective_access/1", root: repo, cwd: cwd, writes: writes, always: always, readonly: [],
      writable: writable, tmp: %{host: tmp, inside: if(over_tmp, do: "/tmp", else: tmp)},
      network: acc["network"] || "on", jobs: acc["jobs"] == true, commit: acc["commit"] == true}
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
    all = eff.writes ++ eff.always
    rw = for p <- eff.writable, do: {p, Enum.find_value(all, "access", &(&1.path == p && &1.why))}
    host_paths = for a <- eff.always, a.kind == :host, do: a.path
    mkdir = for {p, _} <- rw, fs.realpath.(p) == nil, p not in host_paths, do: p
    commit_dirs = for w <- eff.writes, w.kind == :commit, do: w.path
    commit_repos = if acc["commit"], do: Enum.uniq(for(w <- eff.writes, w.kind == :commit, do: Path.join(repo, w.entry) |> Path.expand())), else: []

    overlays =
      for(n <- @dev_root_state, do: {Path.join(dev, n), "root-owned state in dev/"}) ++
      (if Enum.any?(acc["write"], &(not String.starts_with?(&1, "/") and (&1 == "dev" or String.starts_with?(&1, "dev/")))),
         do: [], else: [{dev, "topic dev/ (polianka tools only)"}])
    need_rw = [eff.tmp.host | host_paths]
    {overlays, skipped} =
      Enum.reduce(Enum.uniq([repo, cwd]), {overlays, []}, fn d, {o, s} ->
        pi = Path.join(d, ".pi")
        if Enum.any?(need_rw, &inside?(&1, pi)),
          do: {o, s ++ [%{path: pi, reason: "holds the session's home; left writable"}]},
          else: {o ++ [{pi, "root-owned runtime state (.pi/)"}], s}
      end)
    overlays = overlays ++ for(gd <- commit_dirs, n <- ["hooks", "config"], do: {Path.join(gd, n), "git hooks/config (never writable)"})
    overlays = overlays ++
      for g <- Enum.uniq([repo | for(x <- inp[:git_repos] || [], do: realpath_loose(x, fs))]),
          g not in commit_repos,
          dg = fs.realpath.(Path.join(g, ".git")),
          not (dg != nil and dg in commit_dirs),
          do: {Path.join(g, ".git"), if(acc["commit"], do: "git internals (not this session's repo)", else: "git internals (no commit access)")}
    overlays = overlays ++ for(o <- inp[:extra_ro] || [], do: {realpath_loose(o, fs), "sandbox.extra_ro"})

    {ro, skipped} =
      Enum.reduce(overlays, {[], skipped}, fn {p, why}, {ro, s} ->
        case fs.realpath.(p) do
          nil -> {ro, s ++ [%{path: p, reason: "missing"}]}
          r -> if Enum.any?(rw, fn {w, _} -> inside?(r, w) end), do: {ro ++ [{r, why}], s}, else: {ro, s}
        end
      end)
    ro = Enum.uniq_by(ro, &elem(&1, 0))

    tmp = eff.tmp.host
    over_tmp = eff.tmp.inside == "/tmp"
    skipped = if over_tmp, do: skipped, else: skipped ++ [%{path: "/tmp", reason: "essential paths under /tmp; private tmp bound at its own path"}]
    mkdir = if fs.realpath.(tmp) == nil, do: mkdir ++ [tmp], else: mkdir
    own = for(k <- [:scratch_dir, :worktrees_dir], inp[k], do: realpath_loose(inp[k], fs)) ++ host_paths
    rebind = Enum.filter(own, fn o -> Enum.any?(ro, fn {r, _} -> inside?(o, r) and r != o end) end)
    mkdir = Enum.uniq(mkdir ++ for(o <- rebind ++ own, fs.realpath.(o) == nil, do: o))

    binds =
      [%{op: "ro-bind", src: "/", dst: "/", why: "whole FS read-only"},
       %{op: "dev-bind", src: "/dev", dst: "/dev", why: "GPUs, ttys, /dev/shm"},
       %{op: "proc", dst: "/proc"}] ++
      for({p, why} <- rw, do: %{op: "bind", src: p, dst: p, why: why}) ++
      [if(over_tmp, do: %{op: "bind", src: tmp, dst: "/tmp", why: "private /tmp"}, else: %{op: "bind", src: tmp, dst: tmp, why: "private tmp (TMPDIR)"})] ++
      for({p, why} <- ro, do: %{op: "ro-bind", src: p, dst: p, why: why}) ++
      for(o <- rebind, do: %{op: "bind", src: o, dst: o, why: "own scratch/worktree/home (over a read-only overlay)"})
    {binds, skipped} =
      if fs.realpath.(config),
        do: {binds ++ [%{op: "tmpfs", dst: config, why: "token mask"}], skipped},
        else: {binds, skipped ++ [%{path: config, reason: "missing (no mask needed)"}]}

    flags = net_flags(@flags, inp[:net_args]) ++ if(Map.get(inp, :new_session, true) != false, do: ["--new-session"], else: [])
    argv = [inp[:bwrap] || "bwrap" | Enum.flat_map(binds, &bind_argv/1)] ++ flags ++ ["--chdir", cwd]
    t = if over_tmp, do: "/tmp", else: tmp
    profile = if Enum.any?(rw, fn {p, _} -> inside?(p, repo) and not inside?(p, dev) and not Enum.any?(own, &inside?(p, &1)) end),
                do: "code_rw", else: "code_ro"
    env = Map.merge(Map.merge(inp[:net_env] || %{}, inp[:setenv] || %{}), %{
      "POLIANKA_SANDBOX" => profile, "TMPDIR" => t, "XDG_CACHE_HOME" => "#{t}/.cache", "npm_config_cache" => "#{t}/.cache/npm",
      "PIP_CACHE_DIR" => "#{t}/.cache/pip", "UV_CACHE_DIR" => "#{t}/.cache/uv", "PIXI_CACHE_DIR" => "#{t}/.cache/pixi",
      "RATTLER_CACHE_DIR" => "#{t}/.cache/rattler", "PYTHONPYCACHEPREFIX" => "#{t}/pycache", "MPLCONFIGDIR" => "#{t}/.cache/matplotlib"
    })
    {binds2, masked} = cred_masks(inp, fs)
    argv = argv ++ Enum.flat_map(binds2, &bind_argv/1)
    binds = binds ++ binds2
    argv = argv ++ Enum.flat_map(Enum.sort(env), fn {k, v} -> ["--setenv", k, v] end) ++
      ["--" | landlock_argv(inp, eff, tmp) ++ prelude_argv(inp[:prelude]) ++ (inp[:argv] || [])]
    sha = "sha256:" <> (:crypto.hash(:sha256, JSON.encode!(argv)) |> Base.encode16(case: :lower))
    %{schema: "polianka.sandbox/1", session: inp[:session], profile: profile, state: "on", binds: binds, flags: flags,
      argv: argv, argv_sha: sha, rw: for({p, _} <- rw, do: p), ro_overlays: for({p, _} <- ro, do: p), mkdir: mkdir,
      skipped: skipped, masked: masked, landlock: inp[:landlock] != nil, effective: %{eff | readonly: for({p, why} <- ro, do: %{path: p, why: why})},
      inputs: %{repo: repo, dev: dev, cwd: cwd, access: acc}}
  end

  @doc """
  Credentials hidden inside the sandbox so `git push` (and other uploads that
  need the user's keys) fail until the broker runs them (docs/approvals.md).
  `:cred_masks` overrides the list; default: ~/.ssh, ~/.config/gh,
  ~/.git-credentials, ~/.netrc of `:user_home` (default $HOME). Directories
  get an empty tmpfs, files are bound to /dev/null.
  """
  def cred_masks(inp, fs \\ real_fs()) do
    home = inp[:user_home] || System.user_home!()
    paths = inp[:cred_masks] || Enum.map(~w(.ssh .config/gh .git-credentials .netrc), &Path.join(home, &1))
    Enum.reduce(paths, {[], []}, fn p, {b, m} ->
      cond do
        fs.realpath.(p) == nil -> {b, m}
        File.dir?(p) -> {b ++ [%{op: "tmpfs", dst: p, why: "credentials masked (push via broker)"}], m ++ [p]}
        true -> {b ++ [%{op: "ro-bind", src: "/dev/null", dst: p, why: "credentials masked (push via broker)"}], m ++ [p]}
      end
    end)
  end

  @doc """
  `polianka-exec` prefix (Landlock) when `:landlock` (the binary path) is set:
  data_write paths get `--nodelete` (create and append, never delete or
  overwrite), every other writable path `--rw`; without jobs access the
  `:jobs_bin_dirs` get `--noexec`. Empty when Landlock is off.
  """
  def landlock_argv(inp, eff, tmp) do
    case inp[:landlock] do
      nil -> []
      bin ->
        all = eff.writes ++ eff.always
        data = for w <- all, w.kind == :data_write, do: w.path
        rw = Enum.uniq(for(w <- all, w.kind != :data_write, do: w.path) ++ [tmp])
        noexec = if eff.jobs, do: [], else: inp[:jobs_bin_dirs] || []
        [bin] ++ Enum.flat_map(rw, &["--rw", &1]) ++ Enum.flat_map(Enum.uniq(data) -- rw, &["--nodelete", &1]) ++
          Enum.flat_map(noexec, &["--noexec", &1]) ++ ["--"]
    end
  end

  @doc "Network flags: `--share-net` unless egress args (e.g. `--unshare-net` plus the proxy socket bind) replace it."
  def net_flags(flags, nil), do: flags
  def net_flags(flags, args) when is_list(args), do: List.delete(flags, "--share-net") ++ args

  defp prelude_argv(nil), do: []
  defp prelude_argv(p), do: ["sh", "-c", p, "polianka-egress"]

  defp bind_argv(%{op: "proc", dst: d}), do: ["--proc", d]
  defp bind_argv(%{op: "tmpfs", dst: d}), do: ["--tmpfs", d]
  defp bind_argv(%{op: op, src: s, dst: d}), do: ["--" <> op, s, d]

  @doc "Readable bind table."
  def describe(spec) do
    lines = ["profile #{spec.profile} · #{spec.argv_sha}"] ++
      for(b <- spec.binds, do: "#{String.pad_trailing(b.op, 9)} #{if b[:src] && b.src != b.dst, do: "#{b.src} → ", else: ""}#{b.dst}#{if b[:why], do: "   # #{b.why}", else: ""}") ++
      for(s <- spec.skipped, do: "skipped   #{s.path}   # #{s.reason}")
    Enum.join(lines, "\n")
  end

  @doc "Startup probe: bwrap present, user namespaces allowed, --ro-bind enforced."
  def probe(repo, bwrap \\ "bwrap") do
    base = ~w(--ro-bind / / --dev /dev --proc /proc --unshare-user)
    run = fn args -> System.cmd("timeout", ["5", bwrap | args], stderr_to_stdout: true) end
    case (try do run.(["--version"]) rescue _ -> {"", 127} end) do
      {v, 0} ->
        case run.(base ++ ["--unshare-pid", "true"]) do
          {_, 0} ->
            probe_file = Path.join(realpath_loose(repo, real_fs()), ".polianka_probe")
            case run.(base ++ ["sh", "-c", "touch '#{probe_file}'"]) do
              {_, 0} -> File.rm(probe_file); %{ok: false, version: String.trim(v), reason: :probe_failed}
              _ -> %{ok: true, version: String.trim(v), reason: nil}
            end
          {e, _} -> %{ok: false, version: String.trim(v), reason: :userns_denied, stderr: e}
        end
      _ -> %{ok: false, version: nil, reason: :bwrap_missing}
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
