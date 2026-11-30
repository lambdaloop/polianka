defmodule PoliankaWeb.LocalFile do
  @moduledoc """
  Attachments posted before their bytes were stored (no blob) still name a file on this machine.
  Such a file is read here only when the node itself posted that exact path as a blob-less
  attachment, so a page request never opens a path no node attached. The stored path can name the
  session by id while its folder on disk is named by the session's name, so both spellings are tried.
  """

  alias PoliankaWeb.Read
  alias Polianka.Tools.Files.Store

  @doc "The file that node `nid`'s blob-less attachment at `path` names, or `:error`."
  @spec resolve(String.t(), String.t()) :: {:ok, Path.t()} | :error
  def resolve(nid, path) when is_binary(nid) and is_binary(path) and path != "" do
    with {:ok, node} when is_map(node) <- Read.node(nid),
         tid when is_binary(tid) <- node["topic"],
         {:ok, posts} <- Read.rows(tid, "posts"),
         {:ok, atts} <- Read.rows(tid, "attachments"),
         {:ok, topic} <- Read.row(tid, "topics", tid),
         true <- attached?(atts, posts, nid, path),
         file when is_binary(file) <-
           Enum.find(candidates(path, topic && topic["folder"], nid, node["name"]), &File.regular?/1) do
      {:ok, file}
    else
      _ -> :error
    end
  end

  def resolve(_nid, _path), do: :error

  defp attached?(atts, posts, nid, path) do
    own = for p <- posts, p["node"] == nid, into: MapSet.new(), do: p["id"]

    Enum.any?(atts, fn a ->
      MapSet.member?(own, a["post"]) and a["local_path"] == path and not is_binary(a["blob"])
    end)
  end

  @doc false
  # The stored path as posted, relative to the topic folder when it is relative, then the same path
  # with the session-id folder swapped for the folder named after the session (what the studio writes).
  def candidates(path, folder, nid, name) do
    slug = Store.session_dir_name(%{session_name: fn _ -> name || nid end}, nid)

    bases =
      cond do
        Path.type(path) == :absolute -> [path]
        is_binary(folder) and folder != "" -> [Path.join(folder, path)]
        true -> []
      end

    bases
    |> Enum.flat_map(&[&1, String.replace(&1, "/sessions/#{nid}/", "/sessions/#{slug}/")])
    |> Enum.uniq()
  end
end
