defmodule Polianka.Broker.Confine do
  @moduledoc """
  The bubblewrap confinement of a broker run: the argv that pins `/` read-only and binds only the
  request's cwd and paths writable, and the extra args and host temp dir a publish run needs for ssh.
  """

  alias Polianka.Persist.Raw

  @doc "bwrap argv confining a run: / read-only, cwd + paths writable, siblings of listed files pinned read-only."
  def bwrap_argv(r, extra \\ []) do
    rw = Enum.uniq([r["cwd"] | r["paths"]]) |> Enum.filter(&File.exists?/1)
    files = Enum.filter(r["paths"], &File.regular?/1)

    # a listed file is deleted through its parent dir; bind the parent rw and pin everything else in it
    parents = files |> Enum.map(&Path.dirname/1) |> Enum.uniq()
    dirs = Enum.reject(rw, &(&1 in files))
    binds = Enum.uniq(dirs ++ parents)

    pinned =
      for d <- parents,
          {:ok, es} = File.ls(d),
          e <- es,
          p = Path.join(d, e),
          p not in r["paths"],
          not Enum.any?(binds, &inside?(&1, p)),
          match?({:ok, %{type: t}} when t != :symlink, File.lstat(p)),
          do: p

    [
      "bwrap",
      "--die-with-parent",
      "--ro-bind",
      "/",
      "/",
      "--dev-bind",
      "/dev",
      "/dev",
      "--tmpfs",
      "/dev/shm",
      "--proc",
      "/proc"
    ] ++
      extra ++
      Enum.flat_map(binds, &["--bind", &1, &1]) ++
      Enum.flat_map(pinned, &["--ro-bind", &1, &1]) ++
      ["--chdir", r["cwd"], "--"] ++ hardened(r)
  end

  # a publish runs on the hub with the hub's ssh keys inside a repo the session wrote: its own hooks and
  # transport config must not run, whatever the grant matched
  defp hardened(%{"class" => "publish", "argv" => [prog | rest] = argv}) do
    if Polianka.Broker.GrantArgs.git_push?(argv) do
      [
        prog,
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.sshCommand=ssh",
        "-c",
        "protocol.file.allow=never",
        "-c",
        "credential.helper=" | rest
      ]
    else
      argv
    end
  end

  defp hardened(r), do: r["argv"]

  @doc "Extra bwrap args for a publish run (and the host temp dir to remove afterwards)."
  def publish_sandbox(%{"class" => "publish"}, home) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "broker-kh-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    File.mkdir_p!(tmp)
    kh = Path.join(tmp, "known_hosts")
    ssh = Path.join(home, ".ssh")
    _ = Raw.copy(:env, Path.join(ssh, "known_hosts"), kh)
    Raw.touch!(:env, kh)

    args =
      ["--tmpfs", "/tmp"] ++
        if(File.dir?(ssh), do: ["--ro-bind", ssh, ssh], else: []) ++
        [
          "--bind",
          tmp,
          tmp,
          "--setenv",
          "HOME",
          home,
          "--setenv",
          "GIT_SSH_COMMAND",
          "ssh -o UserKnownHostsFile=#{kh} -o StrictHostKeyChecking=accept-new"
        ]

    {args, tmp}
  end

  def publish_sandbox(_, _), do: {[], nil}

  defp inside?(p, root),
    do:
      (
        p = Path.expand(p)
        root = Path.expand(root)
        p == root or String.starts_with?(p, String.trim_trailing(root, "/") <> "/")
      )
end
