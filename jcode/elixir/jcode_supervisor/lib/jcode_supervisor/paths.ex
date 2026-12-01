defmodule JcodeSupervisor.Paths do
  @moduledoc """
  Where the supervisor socket lives: `$XDG_RUNTIME_DIR/jcode-<server_id>/supervisor.sock`, or
  `/tmp/jcode-<uid>/jcode-<server_id>/supervisor.sock` when `XDG_RUNTIME_DIR` is unset or empty. Both directories
  are mode 0700.
  """

  @doc "The runtime root: `XDG_RUNTIME_DIR`, else `/tmp/jcode-<uid>`."
  @spec runtime_root() :: String.t()
  def runtime_root do
    case System.get_env("XDG_RUNTIME_DIR") do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> "/tmp/jcode-#{uid()}"
    end
  end

  @doc "A new server id: `srv_` and 12 lowercase hex digits."
  @spec new_server_id() :: String.t()
  def new_server_id, do: "srv_" <> random_hex(6)

  @doc "A new reload token: `rl-` and 16 lowercase hex digits."
  @spec new_reload_token() :: String.t()
  def new_reload_token, do: "rl-" <> random_hex(8)

  @doc """
  Creates `<root>/jcode-<server_id>/` (mode 0700; the root too, when it is created here) and returns
  `{dir, socket_path}`.
  """
  @spec create_server_dir(String.t(), String.t()) :: {:ok, {String.t(), String.t()}} | {:error, term()}
  def create_server_dir(root, server_id) do
    dir = Path.join(root, "jcode-" <> server_id)

    with :ok <- ensure_root(root),
         :ok <- File.mkdir(dir),
         :ok <- File.chmod(dir, 0o700) do
      {:ok, {dir, Path.join(dir, "supervisor.sock")}}
    end
  end

  @doc "Removes the server directory and the socket in it."
  @spec remove_server_dir(String.t()) :: :ok
  def remove_server_dir(dir) do
    File.rm_rf(dir)
    :ok
  end

  # An existing root must be a real directory (not a symlink) owned by this user: a shared /tmp could hold one made by
  # someone else.
  defp ensure_root(root) do
    case File.lstat(root) do
      {:ok, %File.Stat{type: :directory, uid: owner}} ->
        if to_string(owner) == to_string(uid()), do: :ok, else: {:error, {:root_not_owned, root, owner}}

      {:ok, %File.Stat{type: type}} ->
        {:error, {:root_not_a_directory, root, type}}

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(root), do: File.chmod(root, 0o700)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # /dev/urandom rather than :crypto: the bundled ERTS's crypto NIF needs the build host's OpenSSL, which the
  # machine running the release may not have.
  defp random_hex(bytes) do
    File.open!("/dev/urandom", [:read, :binary], &IO.binread(&1, bytes)) |> Base.encode16(case: :lower)
  end

  # The uid of this process: the owner of /proc/self, else `id -u`.
  defp uid do
    case File.stat("/proc/self") do
      {:ok, %File.Stat{uid: uid}} ->
        uid

      _ ->
        {out, 0} = System.cmd("id", ["-u"])
        String.trim(out)
    end
  end
end
