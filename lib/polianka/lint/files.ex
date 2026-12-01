defmodule Polianka.Lint.Files do
  @moduledoc """
  Reads the many files a lint task scans side by side. `File.read!/1` goes through the VM's one file server, so a
  scan reads one file at a time: on NFS under load (about 10 ms per open) lib/ alone takes 6 to 7 s that way and
  under 1 s with raw reads, which skip the file server.
  """

  @doc "`[{path, content}]` for `paths`, in their order. Raises `File.Error` like `File.read!/1`."
  def read!(paths) do
    paths
    |> Task.async_stream(&{&1, :file.read_file(&1, [:raw])}, max_concurrency: 32, timeout: 60_000)
    |> Enum.map(fn
      {:ok, {path, {:ok, bin}}} -> {path, bin}
      {:ok, {path, {:error, reason}}} -> raise File.Error, reason: reason, action: "read file", path: path
    end)
  end
end
