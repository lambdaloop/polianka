defmodule Polianka.Guard.Paths do
  @moduledoc """
  Path boundary helpers: expand `~` and relative paths against the call's cwd,
  resolve symlinks (the longest existing prefix, so new files under a linked
  dir resolve too), and test containment by path segments, never by string
  prefix (`/data2` is not inside `/data`).

  The filesystem is injectable (`fs.realpath.(path) :: String.t | nil`) so the
  golden tests run against a fake world, as the TS guard tests do.
  """

  def expand(path, cwd, home) do
    path =
      cond do
        path == "~" and home -> home
        String.starts_with?(path, "~/") and home -> Path.join(home, String.slice(path, 2..-1//1))
        true -> path
      end

    Path.expand(path, cwd || "/")
  end

  @doc "Real path of `abs`: realpath of the longest existing prefix plus the rest."
  def real(abs, fs) do
    case fs.realpath.(abs) do
      r when is_binary(r) ->
        r

      nil ->
        parent = Path.dirname(abs)
        if parent == abs, do: abs, else: Path.join(real(parent, fs), Path.basename(abs))
    end
  end

  def inside?(path, root), do: path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  def relative(path, root) do
    cond do
      path == root -> "."
      inside?(path, root) -> String.replace_prefix(path, String.trim_trailing(root, "/") <> "/", "")
      true -> nil
    end
  end

  @doc "Real filesystem, symlinks resolved component by component (max 40 hops)."
  def os_fs, do: %{realpath: &os_realpath/1}

  # Polianka.Fs, not File: a launch resolves hundreds of paths, and through the VM's one file server
  # a launch burst queued every other file call of the hub behind them
  def os_realpath(abs) do
    if Polianka.Fs.exists?(abs), do: resolve(Path.split(abs), "/", 40), else: nil
  end

  defp resolve([], acc, _), do: acc
  defp resolve(_, _acc, 0), do: nil
  defp resolve(["/" | rest], _acc, n), do: resolve(rest, "/", n)

  defp resolve([seg | rest], acc, n) do
    p = Path.join(acc, seg)

    case Polianka.Fs.read_link(p) do
      {:ok, target} -> resolve(Path.split(Path.expand(target, acc)) ++ rest, "/", n - 1)
      _ -> resolve(rest, p, n)
    end
  end
end
