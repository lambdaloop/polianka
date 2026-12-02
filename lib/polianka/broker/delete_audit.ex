defmodule Polianka.Broker.DeleteAudit do
  @moduledoc """
  What a manager-approved delete removes, measured just before it runs, for its audit row: path, bytes and
  file count. A symlink counts as itself (the link goes, not its target). There is no trash and no undo; the
  row is the only record.
  """

  @cap 1_000_000

  @doc "`[%{path, size, files}]` for each of `paths` (a missing path is size 0, files 0)."
  def measure(paths) when is_list(paths) do
    for p <- paths, is_binary(p), do: Map.put(count(p, %{size: 0, files: 0}), :path, p)
  end

  def measure(_), do: []

  defp count(_path, %{files: files} = acc) when files >= @cap, do: acc

  defp count(path, acc) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} -> Enum.reduce(names, acc, &count(Path.join(path, &1), &2))
          _ -> acc
        end

      {:ok, %{size: size}} ->
        %{acc | size: acc.size + size, files: acc.files + 1}

      _ ->
        acc
    end
  end

  @doc "Human size text: `1.5 MB`."
  def human(n) when is_integer(n) do
    cond do
      n >= 1_073_741_824 -> "#{Float.round(n / 1_073_741_824, 1)} GB"
      n >= 1_048_576 -> "#{Float.round(n / 1_048_576, 1)} MB"
      n >= 1024 -> "#{Float.round(n / 1024, 1)} KB"
      true -> "#{n} B"
    end
  end
end
