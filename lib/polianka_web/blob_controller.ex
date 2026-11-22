defmodule PoliankaWeb.BlobController do
  @moduledoc """
  `/blob/:sha` serves a content-addressed blob (login required), like the TS hub.
  `/blob/:sha/d/:kind` (thumb480, view1600) has no derivative table yet: images fall
  back to the original, like the TS hub does when a derivative is missing.
  A blob core does not have but an edge reported is fetched lazily from that edge (≤5 s).
  """
  use Phoenix.Controller, formats: []
  alias Polianka.{Blobs, EventStore}

  @hex ~r/\A[0-9a-f]{64}\z/

  def show(conn, %{"sha" => sha}) do
    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} <- get_or_fetch(sha) do
      mime = mime(sha) || sniff(bytes)

      conn
      |> Plug.Conn.put_resp_header("cache-control", "private, max-age=31536000, immutable")
      |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
      |> disposition(mime, sha)
      |> Plug.Conn.put_resp_content_type(mime, nil)
      |> Plug.Conn.send_resp(200, bytes)
    else
      _ -> Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  def derivative(conn, %{"sha" => sha}) do
    if Regex.match?(@hex, sha) and String.starts_with?(mime(sha) || sniffed(sha), "image/"),
      do: conn |> Plug.Conn.put_resp_header("location", "/blob/" <> sha) |> Plug.Conn.send_resp(302, ""),
      else: Plug.Conn.send_resp(conn, 404, "not found")
  end

  # Inline only for types a browser renders safely; everything else downloads.
  @inline ~w(image/png image/jpeg image/gif image/webp video/mp4 video/webm text/plain application/pdf)
  defp disposition(conn, mime, sha) do
    if mime in @inline,
      do: conn,
      else: Plug.Conn.put_resp_header(conn, "content-disposition", ~s(attachment; filename="#{String.slice(sha, 0, 12)}"))
  end

  # Lazy blobs (§9): an edge event may reference `{sha256, size}` without uploading the bytes.
  # Fetch them from the reporting edge on demand (cached in the core store by the fetch); an
  # offline or unknown edge is a fast 404, a slow one gives up after @fetch_ms.
  @fetch_ms 5_000
  defp get_or_fetch(sha) do
    with {:error, _} = miss <- Blobs.get(sha, store: store()) do
      core = Application.get_env(:polianka, :edge_core, Polianka.EdgeLink.Core)
      with pid when pid != nil <- GenServer.whereis(core),
           edge when is_binary(edge) <- Polianka.EdgeLink.Core.blob_source(sha, core),
           {:ok, _} <- Polianka.EdgeLink.Core.fetch_blob(edge, sha, core: core, timeout: @fetch_ms) do
        Blobs.get(sha, store: store())
      else
        _ -> miss
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp store, do: Application.get_env(:polianka, :blob_store, EventStore)

  # nil when the row has no mime (blobs that arrived without one): callers sniff the bytes
  defp mime(sha) do
    case EventStore.Reader.q(store(), "SELECT mime FROM blobs WHERE sha256 = ?1", [sha], 5_000) do
      {:ok, [[m]]} when is_binary(m) and m != "" -> m
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp sniffed(sha) do
    case get_or_fetch(sha) do
      {:ok, bytes} -> sniff(bytes)
      _ -> "application/octet-stream"
    end
  end

  @doc "Content type from magic bytes, for blobs stored without a mime."
  def sniff(<<0x89, "PNG", _::binary>>), do: "image/png"
  def sniff(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def sniff(<<"GIF8", _::binary>>), do: "image/gif"
  def sniff(<<"RIFF", _::binary-4, "WEBP", _::binary>>), do: "image/webp"
  def sniff(<<_::binary-4, "ftyp", _::binary>>), do: "video/mp4"
  def sniff(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: "video/webm"
  def sniff(<<"%PDF", _::binary>>), do: "application/pdf"
  def sniff(bin) when is_binary(bin) do
    head = binary_part(bin, 0, min(byte_size(bin), 512))
    cond do
      String.starts_with?(String.trim_leading(head), "<svg") -> "application/octet-stream"
      String.valid?(head) -> "text/plain"
      true -> "application/octet-stream"
    end
  end
end
