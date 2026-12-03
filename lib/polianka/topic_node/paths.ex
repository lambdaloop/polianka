defmodule Polianka.TopicNode.Paths do
  @moduledoc """
  Where one topic node keeps its files, and the checks on that location.

  A node's data lives on the topic's home machine, on local disk: sqlite on a network file system
  loses locks and corrupts, so `check_local_disk/2` refuses a topics dir whose mount is a remote
  type. A unix socket path is limited to ~104 bytes, so `sock_ok?/1` checks the cli.sock path.
  """

  @remote_fs ~w(nfs nfs4 cifs smb3 smbfs sshfs fuse.sshfs lustre gpfs beegfs ceph glusterfs afs)
  @max_sock 104
  @id_re ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/

  @type layout :: %{
          dir: Path.t(),
          topic_db: Path.t(),
          runtime_db: Path.t(),
          blobs: Path.t(),
          cli_sock: Path.t(),
          lock: Path.t(),
          release: Path.t(),
          ports: Path.t(),
          smoke: Path.t()
        }

  @doc "The file layout of topic `id` under `base` (the topics dir): nothing is created."
  @spec layout(Path.t(), String.t()) :: layout()
  def layout(base, id) do
    dir = Path.join(base, id)

    %{
      dir: dir,
      topic_db: Path.join(dir, "topic.db"),
      runtime_db: Path.join(dir, "runtime.db"),
      blobs: Path.join(dir, "blobs"),
      cli_sock: Path.join(dir, "cli.sock"),
      lock: Path.join(dir, "node.lock"),
      release: Path.join(dir, "release"),
      ports: Path.join(dir, "ports.json"),
      smoke: Path.join(dir, "smoke")
    }
  end

  @doc "Is `id` a topic id that is safe as a directory name (no separators, no leading dot)?"
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id) when is_binary(id), do: Regex.match?(@id_re, id)
  def valid_id?(_), do: false

  @doc "Does the cli.sock path fit in a unix socket address?"
  @spec sock_ok?(Path.t()) :: boolean()
  def sock_ok?(path), do: byte_size(path) < @max_sock

  @doc """
  `:ok` when `path` is on local disk, `{:error, {:remote_fs, fstype, mount}}` when the longest
  mount point containing it is a network file system. `mounts` is the text of /proc/mounts.
  """
  @spec check_local_disk(Path.t(), String.t()) :: :ok | {:error, {:remote_fs, String.t(), String.t()}}
  def check_local_disk(path, mounts \\ proc_mounts()) do
    abs = Path.expand(path)

    case mount_of(abs, mounts) do
      {mount, fstype} when fstype in @remote_fs -> {:error, {:remote_fs, fstype, mount}}
      _ -> :ok
    end
  end

  @doc false
  def remote_fs_types, do: @remote_fs

  # the longest mount point that is a path prefix of `abs`
  defp mount_of(abs, mounts) do
    mounts
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, " ") do
        [_dev, mp, type | _] -> [{unescape(mp), type}]
        _ -> []
      end
    end)
    |> Enum.filter(fn {mp, _} -> under?(abs, mp) end)
    |> Enum.max_by(fn {mp, _} -> byte_size(mp) end, fn -> nil end)
  end

  defp under?(_abs, "/"), do: true
  defp under?(abs, mp), do: abs == mp or String.starts_with?(abs, mp <> "/")

  # /proc/mounts writes space, tab, newline and backslash as \040 \011 \012 \134
  defp unescape(s) do
    Regex.replace(~r/\\([0-7]{3})/, s, fn _, oct -> <<String.to_integer(oct, 8)>> end)
  end

  defp proc_mounts do
    case File.read("/proc/mounts") do
      {:ok, text} -> text
      {:error, _} -> ""
    end
  end
end
