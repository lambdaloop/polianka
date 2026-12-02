defmodule Polianka.Tools.Hub.SpawnCwd do
  @moduledoc """
  The spawn working folder as the plan wants it: relative to the topic root folder.

  A model often gives the absolute path of a folder inside the root. That is the same folder, so it is
  turned into the relative form; an absolute path outside the root stays as given and the plan refuses it.
  """

  @doc "Rewrite an absolute access.cwd that lies inside `root` to its relative form."
  @spec relativize(map(), String.t() | nil) :: map()
  def relativize(%{"access" => %{"cwd" => c} = acc} = a, root) when is_binary(c) and is_binary(root) do
    case inside(String.trim(c), root) do
      {:ok, rel} -> %{a | "access" => Map.put(acc, "cwd", rel)}
      :error -> a
    end
  end

  def relativize(a, _root), do: a

  @doc "The relative form of absolute `path` under `root`, or :error when it is relative or outside."
  @spec inside(String.t(), String.t()) :: {:ok, String.t()} | :error
  def inside("/" <> _ = path, "/" <> _ = root) do
    path = Path.expand(path)
    root = Path.expand(root)

    cond do
      path == root -> {:ok, "."}
      String.starts_with?(path, root <> "/") -> {:ok, Path.relative_to(path, root)}
      true -> :error
    end
  end

  def inside(_path, _root), do: :error
end
