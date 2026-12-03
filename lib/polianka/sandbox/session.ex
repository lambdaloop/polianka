defmodule Polianka.Sandbox.Session do
  @moduledoc """
  The `Polianka.Sandbox.build/2` input (minus `:argv`) for one session's
  jcode daemon, from its access (write, data_write, commit, network, jobs)
  and its repo, cwd, jcode home and run dir. `Polianka.Jcode.Daemon.launch/1`
  adds the argv.

  Config (`:polianka`): `:sandbox` (on/off, default false; prod sets true),
  `:polianka_exec` (Landlock wrapper, default `priv/bin/polianka-exec` when it
  exists; `false` disables), `:egress` (default false: when true, a session
  without network access gets the egress proxy from `Polianka.Egress` if that
  module is available), `:sandbox_config_dir` (token dir masked inside),
  `:bwrap`.
  """

  alias Polianka.Sandbox.Standard
  alias Polianka.Tools.Worktree

  @doc "True when sessions are sandboxed (`config :polianka, :sandbox`)."
  def enabled?, do: Polianka.Config.get(:sandbox) == true

  @doc "Landlock wrapper path or nil."
  def polianka_exec do
    case Polianka.Config.get(:polianka_exec) do
      false ->
        nil

      nil ->
        p = Application.app_dir(:polianka, "priv/bin/polianka-exec")
        if File.regular?(p), do: p, else: nil

      p ->
        p
    end
  rescue
    _ -> nil
  end

  @doc """
  Input map. Opts: `:id`, `:access` (map, string or atom keys), `:repo`
  (default cwd), `:cwd`, `:home` (jcode home), `:run`, `:git_repos`,
  `:user_home`, `:config_dir`, `:landlock`, `:egress`, `:role`, `:worktree_dirs`, `:worktree_topic`.
  Raises `Polianka.Sandbox.Error` when the access asks for sandbox `none`
  and `none_allowed?/1` is false for `:role`.
  """
  def input(o) do
    o = Map.new(o)
    cwd = o[:cwd] || o[:run]
    acc = Map.new(o[:access] || %{}, fn {k, v} -> {to_string(k), v} end)

    if none?(acc) and not none_allowed?(o[:role]),
      do:
        raise(
          Polianka.Sandbox.Error,
          "refusing sandbox none for #{o[:role] || "a child"} session #{o[:id]} (set config :polianka, :allow_sandbox_none)"
        )

    acc = Map.put(acc, "write", write_list(acc, o, cwd))
    acc = Map.put(acc, "data_write", List.wrap(acc["data_write"]))
    user_home = o[:user_home] || System.user_home!()
    base = base_input(o, acc, cwd, user_home)
    base = if b = Polianka.Config.get(:bwrap), do: Map.put(base, :bwrap, b), else: base
    base = config_extra_rw(base, user_home)
    Map.merge(base, net(acc, o))
  end

  # `sandbox_extra_rw` in the config: the standard writable set (`Polianka.Sandbox.Standard`), plus the
  # credential files inside it that stay read-only
  defp config_extra_rw(base, user_home) do
    case Standard.writable(user_home) do
      [] ->
        base

      paths ->
        # missing protected files are created empty here (as own_dirs/1 creates its dirs) so the overlay binds
        _ = Standard.placeholders(user_home)

        base
        |> Map.put(:extra_rw, paths)
        |> Map.put(:extra_ro, Standard.protected(user_home))
    end
  end

  defp base_input(o, acc, cwd, user_home) do
    %{
      session: o[:id],
      access: acc,
      repo: o[:repo] || cwd,
      cwd: cwd,
      private_tmp: Path.join(o.run, "tmp"),
      private_cookie: Path.join(o.run, "erlang.cookie"),
      home: user_home,
      user_home: user_home,
      config_dir:
        o[:config_dir] || Polianka.Config.get(:sandbox_config_dir) || Path.join(user_home, ".config/polianka"),
      host_rw: Enum.uniq(Enum.reject([o[:home], o.run], &is_nil/1)),
      git_repos: o[:git_repos] || [],
      worktree_topic: o[:worktree_topic],
      landlock: Map.get_lazy(o, :landlock, &polianka_exec/0)
    }
  end

  @doc "True when the access asks for no sandbox (`sandbox: none|off|false`)."
  def none?(acc),
    do: Map.get(Map.new(acc, fn {k, v} -> {to_string(k), v} end), "sandbox") in ["none", "off", false, :none]

  @doc """
  Whether a session of `role` may run unsandboxed (still-open #5): managers
  and roots may; anyone else only with `config :polianka, :allow_sandbox_none,
  true`. A missing role counts as a child (fail closed).
  """
  def none_allowed?(role),
    do: to_string(role) in ["manager", "root"] or Polianka.Config.get(:allow_sandbox_none) == true

  @doc """
  The session's own folders, writable whatever its access (TS parity): `dev/sessions/<name>`
  under the topic folder (`:topic_root`) and under its cwd. Created when missing so the bind works.
  """
  def own_dirs(o, cwd) do
    Polianka.Access.own_dirs(o[:name], [o[:topic_root], cwd])
    |> Enum.filter(fn d -> File.mkdir_p(d) == :ok end)
  end

  @doc """
  Worktree dirs (`:worktree_dirs`, `<repo>/dev/worktrees`) plus the git metadata a session
  writes to commit, reset or amend there (`Polianka.Tools.Worktree.git_write_dirs/2` of each
  repo, scoped to `:worktree_topic`'s branches), created when missing so the bind works.
  """
  def worktree_dirs(o) do
    dirs = o |> Map.get(:worktree_dirs, []) |> List.wrap() |> Enum.filter(&is_binary/1)

    git =
      for d <- dirs,
          Path.basename(d) == "worktrees",
          Path.basename(Path.dirname(d)) == "dev",
          g <- Worktree.git_write_dirs(Path.dirname(Path.dirname(d)), o[:worktree_topic]),
          do: g

    Enum.uniq(dirs ++ git ++ build_dirs(dirs, o[:worktree_topic])) |> Enum.filter(fn d -> File.mkdir_p(d) == :ok end)
  end

  # The node-local build dirs of the topic's future trees: `<build root>/<repo>/<topic>`. A tree's `_build` and
  # `target` are hub-made symlinks into `<build root>/<repo>/<topic>/<tree>/`, so binding the topic dir at launch
  # makes the link targets of trees created later writable too.
  defp build_dirs(dirs, topic) when is_binary(topic) and topic != "" do
    case Worktree.build_root_path() do
      nil ->
        []

      root ->
        for d <- dirs,
            Path.basename(d) == "worktrees",
            Path.basename(Path.dirname(d)) == "dev",
            do: Path.join([root, Path.basename(Path.dirname(Path.dirname(d))), topic])
    end
  end

  defp build_dirs(_dirs, _topic), do: []

  @doc """
  The session's effective access record (`Polianka.Access.Policy.effective/2`): the declared access
  resolved against the repo and cwd, plus the session's own folders and worktree dirs. The sandbox bind
  list and the tool gate (`Polianka.Guard.Policy.launch_writes/3`) both read this record.
  """
  def record(o) do
    o = Map.new(o)
    cwd = o[:cwd] || o[:run]
    acc = Map.new(o[:access] || %{}, fn {k, v} -> {to_string(k), v} end)

    Polianka.Access.Policy.effective(acc, %{
      root: o[:repo] || cwd,
      cwd: cwd,
      extra_write: own_dirs(o, cwd) ++ worktree_dirs(o)
    })
  end

  # the sandbox write list: the effective record's write paths
  defp write_list(acc, o, cwd) do
    rec = o |> Map.put(:access, acc) |> record()
    # a folder the access declared as a glob (`dir/**`) stays one when missing so the sandbox creates it
    # (a bare missing path binds its parent and polianka-exec would fail on the --rw path)
    globbed =
      for w <- List.wrap(acc["write"]),
          is_binary(w),
          w == "**" or String.ends_with?(w, "/**"),
          p <- Polianka.Access.from_declared(%{"write" => [w]}, o[:repo] || cwd, cwd)["rw"],
          do: p

    for(p <- rec.write, do: if(p in globbed and not File.exists?(p), do: p <> "/**", else: p))
    |> Enum.uniq()
  end

  @doc """
  Network inputs: network true (or absent) is host net. Off: nothing yet,
  unless `:egress` is on and `Polianka.Egress` is loaded, then its proxy.
  """
  def net(acc, o) do
    off = acc["network"] in [false, "off"]
    egress = Map.get(o, :egress, Polianka.Config.get(:egress))
    mod = Polianka.Egress

    if off and egress == true and Code.ensure_loaded?(mod) and function_exported?(mod, :sandbox_args, 2) do
      policy = acc["egress"] || %{}
      sock = apply(mod, :sock_path, [o.run])
      _ = apply(mod, :start_session, [[session: o[:id], run_dir: o.run, sock: sock, policy: policy]])
      {args, env, prelude} = apply(mod, :sandbox_args, [policy, sock])
      %{net_args: args, net_env: Map.new(env), prelude: prelude}
    else
      %{}
    end
  end
end
