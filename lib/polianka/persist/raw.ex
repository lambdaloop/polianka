defmodule Polianka.Persist.Raw do
  @moduledoc """
  Writes to files that are not edge state: logs, exports, markers, work-tree files, blob and
  archive stores, kernel control files, per-launch home setup. Edge state goes through
  `Polianka.Persist` kinds (`put/3`, `put_bytes/3`), never through here.

  Every function takes a `class` first, so a reader of a call site sees why the write is not a
  Persist kind, and `mix polianka.lint` (rule `state_write`) checks the class against
  `lint/raw_write_allow.exs`: a file may only write the classes listed for it there. A new raw
  write in a new file fails lint until the allowlist names it, which is the review moment for
  "is this really not state?".

  Classes:

    * `:log` appended diagnostics (losing the tail costs a line)
    * `:export` reports, patches and views written for a person or another program
    * `:workfile` files inside a work tree or task folder the user's tools edit
    * `:marker` small sentinel files whose loss is harmless (`.ready`, `.seeded`)
    * `:scratch` temp copies deleted right after use
    * `:external` files owned by another program (jcode config, pi sessions)
    * `:secret` a token or credential written 0600 (temp, chmod, rename)
    * `:env` per-launch home and tool-cache setup (rebuilt on every launch)
    * `:kernel` cgroup control files (`cgroup.procs`, `cgroup.kill`)
    * `:manifest` the cgroup-move manifest (spec 15: stays out of Persist)
    * `:blob` content-addressed blob and upload stores
    * `:archive` zstd day archives and backup copies
    * `:quarantine` a corrupt or retired file moved or copied aside, kept for inspection
    * `:eventlog` event store segments and backups, the source of truth the event store itself owns
  """
  alias Polianka.EventStore.Fsync
  alias Polianka.Fs

  @classes ~w(log export workfile marker scratch external secret env kernel manifest blob archive eventlog quarantine)a

  @doc "The valid classes."
  def classes, do: @classes

  defguardp is_class(c) when c in @classes

  @doc "Write `data` (create or truncate), no temp file or fsync."
  @spec write(atom(), Path.t(), iodata()) :: :ok | {:error, term()}
  def write(class, path, data) when is_class(class), do: Fs.write(path, data)

  @doc "Like `write/3`, raising on failure."
  def write!(class, path, data) when is_class(class), do: bang(write(class, path, data), "write", path)

  @doc "Atomic durable write (temp, fsync, rename). The directory is created."
  @spec write_atomic(atom(), Path.t(), iodata(), (Path.t() -> :ok | {:error, term()}) | nil) :: :ok | {:error, term()}
  def write_atomic(class, path, data, verify \\ nil) when is_class(class),
    do: Fsync.write_atomic(path, IO.iodata_to_binary(data), verify)

  @doc """
  Replace `path` with `data` through a temp file and a rename, so readers never see half a file, but
  with no fsync and no `file_server_2` call. For regenerable views (exports) only: a crash may lose
  the new content, never leave a torn file. The directory must exist.
  """
  @spec write_replace(atom(), Path.t(), iodata()) :: :ok | {:error, term()}
  def write_replace(class, path, data) when is_class(class) do
    tmp = path <> ".tmp#{System.unique_integer([:positive])}"

    with :ok <- Fs.write(tmp, data),
         :ok <- Fs.rename(tmp, path) do
      :ok
    else
      e ->
        Fs.rm(tmp)
        e
    end
  end

  @doc "Like `write_replace/3`, raising on failure."
  def write_replace!(class, path, data) when is_class(class), do: bang(write_replace(class, path, data), "write", path)

  @doc "Like `write_atomic/3`, raising on failure."
  def write_atomic!(class, path, data) when is_class(class), do: bang(write_atomic(class, path, data), "write", path)

  @doc "Write and fsync one file (no rename)."
  def write_sync(class, path, data) when is_class(class), do: Fsync.write_sync(path, data)

  @doc "Append `data`; the directory is created."
  @spec append(atom(), Path.t(), iodata()) :: :ok | {:error, term()}
  def append(class, path, data) when is_class(class) do
    with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, data, [:append])
  end

  @doc "Like `append/3`, raising on failure."
  def append!(class, path, data) when is_class(class), do: bang(append(class, path, data), "append", path)

  @doc "Rename `from` to `to`."
  @spec rename(atom(), Path.t(), Path.t()) :: :ok | {:error, term()}
  def rename(class, from, to) when is_class(class), do: Fs.rename(from, to)

  @doc "Like `rename/3`, raising on failure."
  def rename!(class, from, to) when is_class(class), do: bang(rename(class, from, to), "rename", from)

  @doc "Copy a file (`File.cp/2`)."
  def copy(class, from, to) when is_class(class), do: File.cp(from, to)

  @doc "Like `copy/3`, raising on failure."
  def copy!(class, from, to) when is_class(class), do: bang(copy(class, from, to), "copy", from)

  @doc "Hard link `from` at `to` (same filesystem; `{:error, :exdev}` otherwise)."
  def link(class, from, to) when is_class(class), do: File.ln(from, to)

  @doc "Create an empty file or bump its mtime."
  def touch!(class, path) when is_class(class), do: File.touch!(path)

  @doc "Create `path` empty only if it does not exist: `:ok`, or `{:error, :eexist}` when another created it first."
  def create_new(class, path) when is_class(class) do
    with {:ok, io} <- File.open(path, [:write, :exclusive]), do: File.close(io)
  end

  @doc "Create a symlink at `link` pointing to `target`."
  def symlink(class, target, link) when is_class(class), do: File.ln_s(target, link)

  @doc "Open `path` for raw binary writing (a streamed blob upload); the caller closes the fd."
  def open_write(class, path) when is_class(class), do: :file.open(path, [:write, :raw, :binary])

  @doc "Like `File.open!/3` for writing: the fun gets the raw fd and the file is closed after."
  def open_write!(class, path, fun) when is_class(class), do: File.open!(path, [:write, :binary, :raw], fun)

  defp bang(:ok, _, _), do: :ok
  defp bang({:error, e}, action, path), do: raise(File.Error, reason: e, action: action, path: path)
end
