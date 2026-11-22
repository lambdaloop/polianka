defmodule Polianka.Pi.Sandbox do
  @moduledoc """
  Runs the pi host (`pi-adapter/host.mjs`) and everything pi starts (its bash
  tool children) inside the session sandbox (`Polianka.Sandbox.build/2`:
  bwrap + Landlock + optional network-off + credential masks).

  `wrap/3` turns a plain launch map `%{cmd, args, sock, env, cd}` plus the
  final host args into `{cmd, args}` for `Polianka.Pi.Adapter`: `cmd` is bwrap,
  the host argv goes after `--`.

  On top of the session's own access, pi gets:

    * the edge's local socket (`Polianka.Local`, `launch.sock`) bound in
      (after the config-dir token mask, so a socket under it stays reachable);
    * its session dir (`--session-dir`, else `<home>/pi-sessions`) and the
      session home writable (host side, like the jcode home);
    * its agent dir (`PI_CODING_AGENT_DIR`, default `~/.pi/agent`: auth,
      settings, models) read-only (the whole FS is read-only already; it is
      listed so the effective access shows it);
    * `--die-with-parent`: unlike the jcode daemon the pi host is owned by the
      edge (`Pi.Adapter`) and must not outlive it.

  Credentials (`~/.ssh`, `~/.config/gh`, …) are masked by `Sandbox.build`.
  The sandbox inputs come from `:sandbox` in the launch map (a
  `Sandbox.build` input map, or `:session` to ask
  `Polianka.Sandbox.Session.input/1`).
  """

  alias Polianka.Sandbox

  @doc "Sandbox inputs for a launch: explicit map, or `Polianka.Sandbox.Session.input/1`."
  def inputs(%{sandbox: m}, _id) when is_map(m) or is_list(m), do: Map.new(m)

  def inputs(%{sandbox: :session} = l, id) do
    run = l[:run] || Path.dirname(l.sock)

    Polianka.Sandbox.Session.input(
      id: id,
      run: run,
      cwd: l[:cd] || run,
      access: l[:access] || %{},
      home: l[:home]
    )
  end

  def inputs(_, _), do: nil

  @doc "pi's agent dir (auth, settings): `PI_CODING_AGENT_DIR` from the launch env, else `~/.pi/agent`."
  def agent_dir(launch, user_home) do
    case List.keyfind(
           Map.get(launch, :env, []) |> Enum.map(fn {k, v} -> {to_string(k), v} end),
           "PI_CODING_AGENT_DIR",
           0
         ) do
      {_, d} when is_binary(d) -> d
      _ -> Path.join([user_home, ".pi", "agent"])
    end
  end

  @doc """
  The sandbox spec for one pi host launch: `Sandbox.build` of the session
  inputs with pi's paths added, and the socket bind and `--die-with-parent`
  spliced in before the env and `--`. `host_argv` is `[cmd | args]`.
  """
  def spec(launch, inp, host_argv, opts \\ []) do
    fs = opts[:fs] || Sandbox.real_fs()
    user_home = inp[:user_home] || System.user_home!()
    sess_dir = session_dir(host_argv) || inp[:pi_session_dir]

    host_rw =
      Enum.uniq(List.wrap(inp[:host_rw]) ++ List.wrap(sess_dir) ++ List.wrap(inp[:pi_home]))

    agent = agent_dir(launch, user_home)

    inp =
      inp
      |> Map.put(:host_rw, host_rw)
      |> Map.put(:extra_ro, Enum.uniq(List.wrap(inp[:extra_ro]) ++ [agent]))
      |> Map.put(:argv, host_argv)
      |> Map.update(
        :setenv,
        %{"POLIANKA_PI_SANDBOX" => "1"},
        &Map.put(&1, "POLIANKA_PI_SANDBOX", "1")
      )

    s = Sandbox.build(inp, fs)
    sock = Sandbox.realpath_loose(launch.sock, fs)
    extra = ["--die-with-parent", "--bind", sock, sock]
    {pre, post} = split_env(s.argv)
    argv = pre ++ extra ++ post
    sha = "sha256:" <> (:crypto.hash(:sha256, JSON.encode!(argv)) |> Base.encode16(case: :lower))

    %{
      s
      | argv: argv,
        argv_sha: sha,
        binds:
          s.binds ++
            [%{op: "bind", src: sock, dst: sock, why: "edge local socket (Polianka.Local)"}],
        flags: s.flags ++ ["--die-with-parent"]
    }
    |> Map.put(:pi, %{sock: sock, session_dir: sess_dir, agent_dir: agent})
  end

  @doc "`{cmd, args}` for `Pi.Adapter`: bwrap (absolute) and the rest of the argv. Creates the mkdir list first."
  def wrap(launch, id, args) do
    case inputs(launch, id) do
      nil ->
        {launch.cmd, args}

      inp ->
        s = spec(launch, inp, [launch.cmd | args])
        for d <- s.mkdir ++ List.wrap(s.pi.session_dir), do: File.mkdir_p(d)
        [bw | rest] = s.argv
        {System.find_executable(bw) || bw, rest}
    end
  end

  defp session_dir(argv) do
    case Enum.drop_while(argv, &(&1 != "--session-dir")) do
      ["--session-dir", d | _] -> d
      _ -> nil
    end
  end

  # split before the first --setenv (or the `--` command separator), so later binds win over the token mask
  defp split_env(argv) do
    i = Enum.find_index(argv, &(&1 == "--setenv" or &1 == "--")) || length(argv)
    Enum.split(argv, i)
  end
end
