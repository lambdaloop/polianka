defmodule Polianka.Topic.Export.Blobs do
  @moduledoc """
  Blob files of an export (failure-audit W9): the files a topic's events reference are hardlinked from the
  source blobs directory into `<out>/topics/<id>/blobs/<ab>/<rest>`, so a 100 GB set costs no copy time and
  a rollback can link them back. A link across filesystems (`:exdev`) is an error unless `copy: true`.
  """
  alias Polianka.Blobs
  alias Polianka.Persist.Raw

  @ref ~r/"sha256"\s*:\s*"([0-9a-f]{64})"|"blob"\s*:\s*"sha256:([0-9a-f]{64})"/

  @doc "Every blob sha a decoded payload text names (an attachment's `blob`, or a `sha256` + `size` pair)."
  def refs(payload_text) when is_binary(payload_text) do
    for [_ | caps] <- Regex.scan(@ref, payload_text), sha <- caps, sha != "", do: sha
  end

  @doc "Link (or copy) blob `sha` from `src_dir` to `dst_dir`. `:ok`, `:exists` or `{:error, reason}`."
  def put(src_dir, dst_dir, sha, opts \\ []) do
    from = Blobs.path(src_dir, sha)
    to = Blobs.path(dst_dir, sha)

    cond do
      not File.regular?(from) -> {:error, {:missing_blob, sha}}
      File.regular?(to) -> :exists
      true -> link(from, to, opts[:copy] == true)
    end
  end

  defp link(from, to, copy?) do
    File.mkdir_p!(Path.dirname(to))

    case if(copy?, do: Raw.copy(:blob, from, to), else: Raw.link(:blob, from, to)) do
      :ok -> :ok
      {:error, :exdev} -> {:error, {:exdev, "blobs are on another filesystem than the export; rerun with --copy-blobs"}}
      {:error, r} -> {:error, {r, to}}
    end
  end
end
