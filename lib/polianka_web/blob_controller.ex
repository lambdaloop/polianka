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

  # `text`: a markdown or text attachment as a readable page (markdown rendered, other text in
  # a <pre>), so a card can open it in a tab instead of downloading a file named by its sha.
  @text_cap 2_000_000
  @text_css "body{margin:0;font:15px/1.55 system-ui,sans-serif;color:#1d1d1f;background:#fff}header{position:sticky;top:0;padding:.6rem 1rem;background:#f6f6f4;border-bottom:1px solid #e3e3df;display:flex;gap:1rem;align-items:baseline}header a{color:#5b4fc4;font-size:13px}main{max-width:52rem;margin:0 auto;padding:1rem}pre{white-space:pre-wrap;word-break:break-word;font:12.5px/1.5 ui-monospace,monospace;margin:0}main.md pre{background:#f6f6f4;padding:.6rem;border-radius:6px;overflow:auto}table{border-collapse:collapse}td,th{border:1px solid #e3e3df;padding:.2rem .5rem}img{max-width:100%}code{font:13px ui-monospace,monospace}.cut{color:#888}@media(prefers-color-scheme:dark){body{background:#151515;color:#e6e6e6}header,main.md pre{background:#222;border-color:#333}td,th{border-color:#333}}"
  def derivative(conn, %{"sha" => sha, "kind" => "text"} = p) do
    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} <- get_or_fetch(sha),
         true <- String.valid?(bytes) and not String.contains?(binary_part(bytes, 0, min(byte_size(bytes), 8192)), <<0>>) do
      name = p["name"] |> to_string() |> String.slice(0, 200)
      cut = byte_size(bytes) > @text_cap
      text = if cut, do: bytes |> binary_part(0, @text_cap) |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join(), else: bytes
      md = (mime(sha) || "") in ["text/markdown", "text/x-markdown"] or String.downcase(Path.extname(name)) in [".md", ".markdown"]
      body = if md, do: elem(PoliankaWeb.SessionLive.Md.html(text), 1), else: ["<pre>", esc(text), "</pre>"]
      title = esc(if name == "", do: String.slice(sha, 0, 12), else: name)

      html = [
        "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
        "<title>", title, "</title><style>", @text_css, "</style></head><body><header><b>", title, "</b> <a href=\"/blob/", sha,
        "\" download=\"", title, "\">download</a></header><main class=\"", if(md, do: "md", else: "txt"), "\">", body,
        if(cut, do: "<p class=\"cut\">… cut at 2 MB, download for the rest</p>", else: ""), "</main></body></html>"
      ]

      conn
      |> Plug.Conn.put_resp_header("cache-control", "private, max-age=3600")
      |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
      |> Plug.Conn.put_resp_header("content-security-policy", "default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'")
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, html)
    else
      _ -> Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  def derivative(conn, %{"sha" => sha}) do
    if Regex.match?(@hex, sha) and String.starts_with?(mime(sha) || sniffed(sha), "image/"),
      do: conn |> Plug.Conn.put_resp_header("location", "/blob/" <> sha) |> Plug.Conn.send_resp(302, ""),
      else: Plug.Conn.send_resp(conn, 404, "not found")
  end

  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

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
