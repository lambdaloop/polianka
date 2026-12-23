defmodule Polianka.Fs do
  @moduledoc """
  File operations that skip the BEAM's single `file_server_2` process.

  `File.mkdir_p`, `File.read`, `File.ls`, `File.rename`, `File.stat` and friends go through that
  one process for the whole VM, so on a slow (network) file system one launch burst queues every
  other file call behind it: the edge runtime, the event store and the web layer then wait for
  seconds on a stat of a local path. Measured on a 150-session launch burst: the queue reached 200
  requests, the server was busy 90 % of the time, and `File.stat("/tmp")` took up to 4.7 s.

  These functions call `:prim_file` (what `:file.*(…, [:raw])` calls too), which runs the NIF in the
  caller on a dirty IO scheduler, so slow calls only delay their own caller. Return values match the
  `File` functions they replace (binary names, `{:ok, _}` / `{:error, posix}`).
  """

  @doc "Like `File.read/1`."
  def read(path), do: :prim_file.read_file(path(path))

  @doc "Like `File.ls/1`: names as binaries."
  def ls(path) do
    case :prim_file.list_dir(path(path)) do
      {:ok, names} -> {:ok, Enum.map(names, &name/1)}
      other -> other
    end
  end

  @doc "Like `File.rename/2`."
  def rename(from, to), do: :prim_file.rename(path(from), path(to))

  @doc "Like `File.read_link/1`."
  def read_link(path) do
    case :prim_file.read_link(path(path)) do
      {:ok, target} -> {:ok, name(target)}
      other -> other
    end
  end

  @doc "The file type (`:directory`, `:regular`, `:symlink`, ...) or `{:error, posix}`."
  def type(path) do
    case :prim_file.read_file_info(path(path)) do
      {:ok, info} -> elem(info, 2)
      other -> other
    end
  end

  @doc "The type of the path itself, a symlink not followed (like `File.lstat/1`'s `:type`), or `{:error, posix}`."
  def link_type(path) do
    case :prim_file.read_link_info(path(path)) do
      {:ok, info} -> elem(info, 2)
      other -> other
    end
  end

  @doc "Like `File.dir?/1`."
  def dir?(path), do: type(path) == :directory

  @doc "Like `File.regular?/1`."
  def regular?(path), do: type(path) == :regular

  @doc "Like `File.exists?/1`."
  def exists?(path), do: not match?({:error, _}, type(path))

  @doc "Like `File.write/2` (create or truncate, then write)."
  def write(path, data), do: :file.write_file(path(path), data, [:raw])

  @doc "Like `File.write!/2`."
  def write!(path, data) do
    case write(path, data) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "write to file", path: IO.chardata_to_string(path)
    end
  end

  @doc "The modification time of `path` in POSIX seconds (`File.stat(path, time: :posix)`'s `mtime`)."
  def mtime(path) do
    case :prim_file.read_file_info(path(path), [{:time, :posix}]) do
      {:ok, info} -> {:ok, elem(info, 5)}
      other -> other
    end
  end

  @doc "Like `File.rm/1` (a file or symlink, not a directory)."
  def rm(path), do: :prim_file.delete(path(path))

  @doc "Like `File.mkdir_p/1`: no call for a directory that exists, one `make_dir` per missing level."
  def mkdir_p(path) do
    path = path(path)

    cond do
      type(path) == :directory ->
        :ok

      true ->
        parent = Path.dirname(path)

        with :ok <- if(parent == path, do: :ok, else: mkdir_p(parent)) do
          case :prim_file.make_dir(path) do
            :ok -> :ok
            {:error, :eexist} -> if type(path) == :directory, do: :ok, else: {:error, :eexist}
            other -> other
          end
        end
    end
  end

  @doc "Like `File.mkdir_p!/1`."
  def mkdir_p!(path) do
    case mkdir_p(path) do
      :ok ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "make directory (with -p)", path: IO.chardata_to_string(path)
    end
  end

  @doc "Like `File.stat(path, time: :posix)`, reduced to `%{type:, size:, mtime:}` (mtime in POSIX seconds)."
  def stat(path) do
    case :prim_file.read_file_info(path(path), [{:time, :posix}]) do
      {:ok, info} -> {:ok, %{type: elem(info, 2), size: elem(info, 1), mtime: elem(info, 5)}}
      other -> other
    end
  end

  @doc "Like `File.copy/2` for one file, on raw descriptors (no `file_server_2` call)."
  def copy(from, to) do
    with {:ok, src} <- :file.open(path(from), [:read, :raw, :binary]) do
      try do
        with {:ok, dst} <- :file.open(path(to), [:write, :raw, :binary]) do
          try do
            :file.copy(src, dst)
          after
            :file.close(dst)
          end
        end
      after
        :file.close(src)
      end
    end
  end

  defp path(p) when is_binary(p), do: p
  defp path(p), do: IO.chardata_to_string(p)

  defp name(n) when is_binary(n), do: n
  defp name(n), do: :unicode.characters_to_binary(n)
end
