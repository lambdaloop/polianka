defmodule PoliankaWeb.BlobController do
  @moduledoc """
  `/blob/:sha` serves a content-addressed blob (login required), like the TS hub.
  `/blob/:sha/d/:kind` (thumb480, view1600) has no derivative table yet: images fall
  back to the original, like the TS hub does when a derivative is missing.
  """
  use Phoenix.Controller, formats: []
  alias Polianka.{Blobs, EventStore}

  @hex ~r/\A[0-9a-f]{64}\z/

  def show(conn, %{"sha" => sha}) do
    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} <- Blobs.get(sha, store: store()) do
      mime = mime(sha)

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
    if Regex.match?(@hex, sha) and String.starts_with?(mime(sha), "image/"),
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

  defp store, do: Application.get_env(:polianka, :blob_store, EventStore)

  defp mime(sha) do
    case EventStore.Reader.q(store(), "SELECT mime FROM blobs WHERE sha256 = ?1", [sha], 5_000) do
      {:ok, [[m]]} when is_binary(m) and m != "" -> m
      _ -> "application/octet-stream"
    end
  rescue
    _ -> "application/octet-stream"
  catch
    :exit, _ -> "application/octet-stream"
  end
end
