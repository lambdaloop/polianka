defmodule Polianka.Broker.Confine do
  @moduledoc """
  The bubblewrap confinement of a broker run: the argv that pins `/` read-only and binds only the
  request's cwd and paths writable, and the extra args and host temp dir a publish run needs for ssh.
  """

  alias Polianka.Broker.{GrantArgs, Masks}
  alias Polianka.Persist.Raw

  @doc "bwrap argv confining a run: / read-only, cwd + paths writable, siblings of listed files pinned read-only."
  def bwrap_argv(r, extra \\ []) do
    {binds, pinned} = layout(r)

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
      Enum.flat_map(top_only(binds), &["--bind", &1, &1]) ++
      Enum.flat_map(pinned, &["--ro-bind", &1, &1]) ++
      mask_binds(r) ++
      ["--chdir", r["cwd"], "--"] ++ hardened(r)
  end

  # the writable binds of a run and the read-only pins of the siblings of its listed files
  defp layout(r) do
    rw = Enum.uniq([r["cwd"] | r["paths"]]) |> Enum.filter(&File.exists?/1)
    files = Enum.filter(r["paths"], &File.regular?/1)
    via_parent = removed_dirs(r)

    # a listed file is deleted through its parent dir; bind the parent rw and pin everything else in it
    parents = Enum.uniq(Enum.map(files ++ via_parent, &Path.dirname/1))
    dirs = Enum.reject(rw, &(&1 in files or &1 in via_parent))
    binds = Enum.uniq(dirs ++ parents)

    {binds, pinned(parents, binds, r["paths"])}
  end

  # a listed dir is removed through its parent too: bound on its own it is a mountpoint, and rmdir
  # of a mountpoint fails with EBUSY even when it is empty ("/" is never bound as a parent)
  defp removed_dirs(%{"class" => "data_delete", "paths" => paths}),
    do: Enum.filter(paths, &(File.dir?(&1) and Path.dirname(&1) != "/"))

  defp removed_dirs(_r), do: []

  defp pinned(parents, binds, paths) do
    for d <- parents,
        {:ok, es} = File.ls(d),
        e <- es,
        p = Path.join(d, e),
        p not in paths,
        not Enum.any?(binds, &inside?(&1, p)),
        match?({:ok, %{type: t}} when t != :symlink, File.lstat(p)),
        do: p
  end

  # the node cookies and control sockets are masked: an empty file is bound over each, after the writable
  # binds so a mask inside a writable dir still wins. A run lifted by the manager's `once_lift` has none.
  defp mask_binds(%{"lift_masks" => true}), do: []
  defp mask_binds(_r), do: Enum.flat_map(Masks.resolve(), &["--ro-bind", "/dev/null", &1])

  # a publish runs on the hub with the hub's ssh keys inside a repo the session wrote: its own hooks and
  # transport config must not run, whatever the grant matched
  defp hardened(%{"class" => "publish", "argv" => [prog | rest] = argv}) do
    if GrantArgs.git_push?(argv) or GrantArgs.git_read?(argv) do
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
    # the real path: a home reached through a symlink into /tmp would dangle under the private /tmp,
    # and bwrap cannot create the ~/.ssh mountpoint through it
    home =
      case Polianka.PathSafe.realpath(home) do
        {:ok, real} -> real
        :error -> home
      end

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

  # a bind nested in another bind is a mountpoint inside it: drop it, the outer bind already covers it
  defp top_only(binds), do: Enum.reject(binds, fn b -> Enum.any?(binds, &(&1 != b and inside?(b, &1))) end)

  defp inside?(p, root),
    do:
      (
        p = Path.expand(p)
        root = Path.expand(root)
        p == root or String.starts_with?(p, String.trim_trailing(root, "/") <> "/")
      )
end
