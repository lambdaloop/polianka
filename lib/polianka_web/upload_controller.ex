defmodule PoliankaWeb.UploadController do
  @moduledoc "POST /api/uploads + PATCH /api/uploads/:uid (TS routes.py api_upload_start / api_upload_chunk)."
  use Phoenix.Controller, formats: []
  alias PoliankaWeb.Uploads

  def create(conn, p) do
    n =
      case p["bytes"] do
        i when is_integer(i) ->
          i

        s when is_binary(s) ->
          case Integer.parse(s) do
            {i, ""} -> i
            _ -> 0
          end

        _ ->
          0
      end

    sha = String.downcase(to_string(p["sha256"] || ""))

    case Uploads.offer(sha, n, p["mime"], p["name"]) do
      {:ok, off} -> json(conn, 200, %{upload_id: sha, offset: off})
      {:error, :too_large} -> json(conn, 413, %{error: "too_large", detail: Uploads.too_large_text()})
      {:error, :disk_low} -> json(conn, 507, %{error: "disk_low"})
      {:error, _} -> json(conn, 400, %{error: "invalid_args"})
    end
  end

  def chunk(conn, %{"uid" => uid}) do
    with [h] <- Plug.Conn.get_req_header(conn, "upload-offset"), {off, ""} <- Integer.parse(h) do
      case read_all(conn, "") do
        {:ok, data, conn} ->
          case Uploads.write_chunk(uid, off, data) do
            {:want, o} -> json(conn, 200, %{offset: o, complete: false})
            {:have, o} -> json(conn, 200, %{offset: o, complete: true})
            {:conflict, o} -> json(conn, 409, %{offset: o})
            {:error, :too_large} -> json(conn, 413, %{error: "too_large"})
            {:error, :not_found} -> json(conn, 404, %{error: "not_found"})
            {:error, e} -> json(conn, 400, %{error: to_string(inspect(e))})
          end

        :too_large ->
          json(conn, 413, %{error: "too_large"})
      end
    else
      _ -> json(conn, 400, %{error: "invalid_args", detail: "Upload-Offset must be an integer"})
    end
  end

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn, length: Uploads.max_chunk() + 1) do
      {:ok, d, conn} ->
        if byte_size(acc) + byte_size(d) > Uploads.max_chunk(), do: :too_large, else: {:ok, acc <> d, conn}

      {:more, _, _} ->
        :too_large

      {:error, _} ->
        {:ok, acc, conn}
    end
  end

  defp json(conn, st, body) do
    conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.send_resp(st, JSON.encode!(body))
  end
end
