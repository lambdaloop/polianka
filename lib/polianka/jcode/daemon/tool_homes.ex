defmodule Polianka.Jcode.Daemon.ToolHomes do
  @moduledoc "Per-run tool home directories and the environment passed to jcode."
  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Fs

  @doc """
  Per-session tool *state* homes, in the session's private tmp (`<run>/tmp`, the sandbox's
  /tmp, also bound at its own path): MIX_HOME, HEX_HOME, REBAR_CACHE_DIR, npm_config_cache.
  Never inside a worktree (nothing to commit by accident) and never the shared ones (a
  sandboxed session cannot write them). Package caches that are shared (cargo, pip, pixi)
  are not here: the standard writable set (`Polianka.Sandbox.Standard`, config key
  `sandbox_extra_rw`) makes the common ones writable. `seed_tool_homes/2` fills the homes before launch.
  """
  def tool_home_env(run) do
    t = Path.join(run, "tmp")

    [
      {"MIX_HOME", Path.join(t, "mix")},
      {"HEX_HOME", Path.join(t, "hex")},
      {"REBAR_CACHE_DIR", Path.join(t, "rebar3")},
      {"npm_config_cache", Path.join(t, ".cache/npm")}
    ]
  end

  @doc """
  The session's own erlang cookie, shown as `~/.erlang.cookie` inside its sandbox (the hub's stays masked):
  random, made once, mode 0400 (erl refuses a cookie other users can read).
  """
  def ensure_private_cookie(path) when is_binary(path) do
    if not File.exists?(path) do
      Raw.write_atomic!(:env, path, Base.encode32(:crypto.strong_rand_bytes(20), padding: false))
      File.chmod!(path, 0o400)
    end

    :ok
  end

  def ensure_private_cookie(_), do: :ok

  @doc """
  Seed the session's tool homes once (missing only): MIX_HOME is a copy of the node's
  (`$MIX_HOME` or ~/.mix: the hex archive and rebar, ~2 MB, `cp -a --reflink=auto`);
  HEX_HOME gets the registry cache copied and every cached package tarball symlinked from
  the node's (`$HEX_HOME` or ~/.hex), so deps resolve without downloads while new ones land
  in the session's own dir. Returns the ms it took.
  """
  def seed_tool_homes(run, sys \\ System.get_env(), mode \\ :sync)

  # mode :async: the whole seeding (a ~2 MB copy and one symlink per cached hex tarball, all on
  # NFS: 0.5-2 s, more when several sessions start at once) runs in a task while the daemon
  # starts. Nothing needs the tool homes before a tool first runs, and the first turn is
  # seconds away, so a spawn never waits on it. The dirs themselves are made here, at once.
  def seed_tool_homes(run, sys, :async) do
    t0 = System.monotonic_time(:millisecond)
    for d <- Map.values(Map.new(tool_home_env(run))), do: Fs.mkdir_p(Path.dirname(d))

    try do
      {:ok, _} = Task.Supervisor.start_child(Polianka.Tasks, fn -> seed_tool_homes(run, sys, :sync) end)
    catch
      :exit, _ -> seed_tool_homes(run, sys, :sync)
    end

    System.monotonic_time(:millisecond) - t0
  end

  def seed_tool_homes(run, sys, _sync) do
    t0 = System.monotonic_time(:millisecond)
    seed_now(run, sys)
    System.monotonic_time(:millisecond) - t0
  rescue
    e ->
      Logger.warning("seed_tool_homes #{run}: #{Exception.message(e)}")
      0
  end

  defp seed_now(run, sys) do
    env = Map.new(tool_home_env(run))
    home = System.user_home() || "/"
    mix_src = sys["MIX_HOME"] || Path.join(home, ".mix")
    hex_src = sys["HEX_HOME"] || Path.join(home, ".hex")
    mix = env["MIX_HOME"]
    hex = env["HEX_HOME"]
    for d <- Map.values(env), do: Fs.mkdir_p(Path.dirname(d))
    copy_mix(mix_src, mix)
    Fs.mkdir_p(mix)
    Fs.mkdir_p(hex)

    if File.dir?(hex_src) and not File.exists?(Path.join(hex, ".seeded")) and Path.expand(hex_src) != hex,
      do: seed_hex(hex_src, hex)
  end

  # copied beside and renamed in, so a tool never sees a half-copied MIX_HOME
  def copy_mix(mix_src, mix) do
    if Fs.dir?(mix_src) and not Fs.exists?(mix) and Path.expand(mix_src) != mix do
      tmp = mix <> ".seeding"
      File.rm_rf(tmp)

      with {_, 0} <- System.cmd("cp", ["-a", "--reflink=auto", mix_src, tmp], stderr_to_stdout: true, env: []),
           do: Raw.rename(:env, tmp, mix)
    end
  end

  def seed_hex(hex_src, hex) do
    t0 = System.monotonic_time(:millisecond)

    for f <- ["cache.ets"],
        File.regular?(Path.join(hex_src, f)),
        do: Raw.copy(:env, Path.join(hex_src, f), Path.join(hex, f))

    for repo <- ls(Path.join(hex_src, "packages")), src = Path.join([hex_src, "packages", repo]), File.dir?(src) do
      dst = Path.join([hex, "packages", repo])
      File.mkdir_p(dst)

      for f <- ls(src),
          not File.exists?(Path.join(dst, f)),
          do: Raw.symlink(:env, Path.join(src, f), Path.join(dst, f))
    end

    Raw.write(:marker, Path.join(hex, ".seeded"), hex_src)
    ms = System.monotonic_time(:millisecond) - t0
    if ms > 500, do: Logger.info("seed_tool_homes #{hex}: hex links took #{ms} ms")
    :ok
  rescue
    e -> Logger.warning("seed_tool_homes #{hex}: #{Exception.message(e)}")
  end

  def ls(d),
    do:
      (case File.ls(d) do
         {:ok, l} -> Enum.sort(l)
         _ -> []
       end)

  @doc """
  GIT_CEILING_DIRECTORIES for a root folder: its parent (logical and real), so git never finds a repo above it.
  A session whose folder is inside its repo (`<repo>/dev/sessions/<name>`) takes the ceiling from the repo instead,
  so git can still reach the repo it works in.
  """
  def git_ceiling(root, repo \\ nil) do
    root = ceiling_root(root, repo)
    real = resolve(root)
    [Path.dirname(root), Path.dirname(real)] |> Enum.uniq() |> Enum.join(":")
  end

  defp ceiling_root(cwd, repo) when is_binary(repo) and repo != "" do
    cwd = Path.expand(cwd)
    repo = Path.expand(repo)
    if cwd == repo or String.starts_with?(cwd, repo <> "/"), do: repo, else: cwd
  end

  defp ceiling_root(cwd, _), do: Path.expand(cwd)

  @pixi_bin ".pixi/envs/default/bin"

  @doc """
  The repo's pixi environment `bin` dir (where `mix` and `elixir` live) for a session, or nil.
  The session folder's own checkout is tried first (a worktree links the main checkout's `.pixi`), then the repo.
  """
  def pixi_bin(cwd, repo) do
    [cwd, repo]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.map(&Path.join(&1, @pixi_bin))
    |> Enum.find(&File.dir?/1)
  end

  def resolve(path) do
    case System.cmd("realpath", ["-m", path], stderr_to_stdout: true, env: []) do
      {out, 0} -> String.trim(out)
      _ -> path
    end
  rescue
    _ -> path
  end

  @doc """
  JCODE_* variables of this node's environment that the daemon must not inherit.
  Provider configuration (JCODE_OPENAI_COMPAT_*: endpoint, default model) is
  not session state and passes through.
  """
  def inherited_jcode_vars(env, sys \\ System.get_env()) do
    set = MapSet.new(env, &elem(&1, 0))

    for {k, _} <- sys,
        String.starts_with?(k, "JCODE_"),
        not String.starts_with?(k, "JCODE_OPENAI_COMPAT_"),
        not MapSet.member?(set, k),
        Regex.match?(~r/^[A-Z0-9_]+$/, k),
        do: k
  end

  @doc """
  The node's own POLIANKA_* and RELEASE_* variables (data dir, ports, release
  paths) that a session daemon must not inherit, unless launch_env sets them.
  """
  def node_vars(env, sys \\ System.get_env()) do
    set = MapSet.new(env, &elem(&1, 0))

    for {k, _} <- sys,
        String.starts_with?(k, ["POLIANKA_", "RELEASE_"]),
        not MapSet.member?(set, k),
        Regex.match?(~r/^[A-Z0-9_]+$/, k),
        do: k
  end
end
