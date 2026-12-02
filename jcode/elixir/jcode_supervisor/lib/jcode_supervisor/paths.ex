defmodule JcodeSupervisor.Paths do
  @moduledoc """
  Where the supervisor socket lives: `<root>/jcode-<server_id>/supervisor.sock`, where root is the first of
  `JCODE_RUNTIME_DIR`, `XDG_RUNTIME_DIR` and `/tmp/jcode-<uid>` that is set and writable (a hub sandbox makes
  `XDG_RUNTIME_DIR` read-only and hands jcode a writable `JCODE_RUNTIME_DIR`). Both directories are mode 0700.
  """

  @doc "The runtime root candidates, in order: `JCODE_RUNTIME_DIR`, `XDG_RUNTIME_DIR`, `/tmp/jcode-<uid>`."
  @spec runtime_roots() :: [String.t()]
  def runtime_roots do
    env = for var <- ["JCODE_RUNTIME_DIR", "XDG_RUNTIME_DIR"], dir = System.get_env(var), dir not in [nil, ""], do: dir
    Enum.uniq(env ++ ["/tmp/jcode-#{uid()}"])
  end

  @doc "The preferred runtime root (the first candidate)."
  @spec runtime_root() :: String.t()
  def runtime_root, do: hd(runtime_roots())

  @doc """
  Creates the server directory under the first root that works, trying the next on an error. Returns the last
  error when none works.
  """
  @spec create_server_dir_in([String.t()], String.t()) :: {:ok, {String.t(), String.t()}} | {:error, term()}
  def create_server_dir_in(roots, server_id) do
    Enum.reduce_while(roots, {:error, :no_runtime_root}, fn root, _ ->
      case create_server_dir(root, server_id) do
        {:ok, _} = ok -> {:halt, ok}
        {:error, reason} -> {:cont, {:error, {root, reason}}}
      end
    end)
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
