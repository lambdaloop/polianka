defmodule PoliankaWeb.BlobController do
  @moduledoc """
  `/blob/:sha` serves a content-addressed blob (login required), like the TS hub.
  The bytes are streamed from a plain on-disk copy with `send_file` (never loaded whole), honouring a
  single `Range: bytes=` request (206/416) so video seeks and resumed downloads work.
  `/blob/:sha/d/:kind` (thumb480, view1600 for images, poster for videos) is generated lazily by
  `Polianka.Blobs.Derive` and cached; when it cannot be made an image falls back to the original,
  like the TS hub does when a derivative is missing.
  A blob core does not have but an edge reported is fetched lazily from that edge (≤5 s); with no
  recorded source (attachments stored before their refs were noted) each connected edge is asked.
  """
  use Phoenix.Controller, formats: []
  alias Polianka.{Blobs, EventStore}
  alias Polianka.Blobs.Derive
  require Logger

  @hex ~r/\A[0-9a-f]{64}\z/

  def show(conn, %{"sha" => sha}) do
    with true <- Regex.match?(@hex, sha),
         false <- fresh?(conn, ~s("#{sha}")),
         :ok <- ensure_local(sha),
         {:ok, path, size} <- Blobs.plain(sha, store: store()) do
      mime = mime(sha) || remember(sha, sniff(head(path)))

      conn
      |> media_headers(~s("#{sha}"))
      |> disposition(mime, sha)
      |> Plug.Conn.put_resp_content_type(mime, nil)
      |> send_range(path, size)
    else
      true -> not_modified(conn, ~s("#{sha}"))
      _ -> Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  # Blobs are named by their hash, so an ETag of the hash never goes stale: a revalidation is a 304
  # without touching the disk. No content-encoding is ever set (media is already compressed; Range needs
  # the bytes as stored).
  defp media_headers(conn, etag) do
    conn
    |> Plug.Conn.put_resp_header("cache-control", "private, max-age=31536000, immutable")
    |> Plug.Conn.put_resp_header("etag", etag)
    |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
    |> Plug.Conn.put_resp_header("accept-ranges", "bytes")
  end

  defp fresh?(conn, etag), do: etag in Enum.flat_map(Plug.Conn.get_req_header(conn, "if-none-match"), &etags/1)

  defp etags(header) do
    header |> String.split(",") |> Enum.map(fn t -> t |> String.trim() |> String.replace_prefix("W/", "") end)
  end

  defp not_modified(conn, etag), do: conn |> media_headers(etag) |> Plug.Conn.send_resp(304, "")

  @doc false
  def send_range(conn, path, size) do
    case range(Plug.Conn.get_req_header(conn, "range"), size) do
      :full ->
        Plug.Conn.send_file(conn, 200, path)

      {:ok, from, to} ->
        conn
        |> Plug.Conn.put_resp_header("content-range", "bytes #{from}-#{to}/#{size}")
        |> Plug.Conn.send_file(206, path, from, to - from + 1)

      :unsatisfiable ->
        conn |> Plug.Conn.put_resp_header("content-range", "bytes */#{size}") |> Plug.Conn.send_resp(416, "")
    end
  end

  # One `bytes=` range (RFC 9110 14.1.2); multi-range and malformed headers get the full body.
  @doc false
  def range([h], size) do
    case Regex.run(~r/\Abytes=\s*(\d*)-(\d*)\s*\z/, h) do
      [_, "", ""] ->
        :full

      [_, "", n] ->
        suffix(String.to_integer(n), size)

      [_, a, b] ->
        span(String.to_integer(a), if(b == "", do: size - 1, else: min(String.to_integer(b), size - 1)), size)

      nil ->
        :full
    end
  end

  def range(_, _), do: :full

  defp suffix(0, _), do: :unsatisfiable
  defp suffix(_, 0), do: :unsatisfiable
  defp suffix(n, size), do: {:ok, max(size - n, 0), size - 1}
  defp span(a, _, size) when a >= size, do: :unsatisfiable
  defp span(a, b, _) when a <= b, do: {:ok, a, b}
  defp span(a, b, _) when a > b and b >= 0, do: :full
  defp span(_, _, _), do: :unsatisfiable

  defp head(path) do
    case File.open(path, [:read, :binary, :raw], &:file.read(&1, 512)) do
      {:ok, {:ok, b}} -> b
      _ -> ""
    end
  end

  # the blob file is here, or fetched from the reporting edge (lazy blobs)
  defp ensure_local(sha) do
    if Blobs.exists?(sha, store: store()), do: :ok, else: with({:ok, _} <- get_or_fetch(sha), do: :ok)
  end

  # `text`: a markdown or text attachment as a readable page (markdown rendered, other text in
  # a <pre>), so a card can open it in a tab instead of downloading a file named by its sha.
  @text_cap 2_000_000
  @text_css "body{margin:0;font:15px/1.55 system-ui,sans-serif;color:#1d1d1f;background:#fff}header{position:sticky;top:0;padding:.6rem 1rem;background:#f6f6f4;border-bottom:1px solid #e3e3df;display:flex;gap:1rem;align-items:baseline}header a{color:#5b4fc4;font-size:13px}main{max-width:52rem;margin:0 auto;padding:1rem}pre{white-space:pre-wrap;word-break:break-word;font:12.5px/1.5 ui-monospace,monospace;margin:0}main.md pre{background:#f6f6f4;padding:.6rem;border-radius:6px;overflow:auto}table{border-collapse:collapse}td,th{border:1px solid #e3e3df;padding:.2rem .5rem}img{max-width:100%}code{font:13px ui-monospace,monospace}.cut{color:#888}@media(prefers-color-scheme:dark){body{background:#151515;color:#e6e6e6}header,main.md pre{background:#222;border-color:#333}td,th{border-color:#333}}"
  def derivative(conn, %{"sha" => sha, "kind" => "text"} = p) do
    with true <- Regex.match?(@hex, sha),
         {:ok, bytes, cut} <- text_head(sha),
         true <- not String.contains?(binary_part(bytes, 0, min(byte_size(bytes), 8192)), <<0>>) do
      send_text_page(conn, text_page(sha, bytes, cut, p["name"]))
    else
      _ -> Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  def derivative(conn, %{"sha" => sha, "kind" => kind}) do
    with true <- Regex.match?(@hex, sha) and kind in Derive.kinds(),
         :ok <- ensure_local(sha) do
      send_derived(conn, sha, kind)
    else
      _ -> Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  defp send_text_page(conn, html) do
    conn
    |> Plug.Conn.put_resp_header("cache-control", "private, max-age=3600")
    |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
    |> Plug.Conn.put_resp_header(
      "content-security-policy",
      "default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'"
    )
    |> Plug.Conn.put_resp_content_type("text/html")
    |> Plug.Conn.send_resp(200, html)
  end

  defp send_derived(conn, sha, kind) do
    etag = ~s("#{sha}-#{kind}")

    if fresh?(conn, etag), do: not_modified(conn, etag), else: derived(conn, sha, kind, etag)
  end

  # A derivative is served like the original: ranged, so a video starts and seeks before it is all there.
  defp derived(conn, sha, kind, etag) do
    mime = mime(sha) || sniffed(sha)

    with {:ok, path, dmime} <- Derive.get(sha, kind, mime, store: store()),
         {:ok, %{size: size}} <- File.stat(path) do
      conn
      |> media_headers(etag)
      |> Plug.Conn.put_resp_content_type(dmime, nil)
      |> send_range(path, size)
    else
      _ ->
        if String.starts_with?(mime, "image/") or kind == "stream",
          do: conn |> Plug.Conn.put_resp_header("location", "/blob/" <> sha) |> Plug.Conn.send_resp(302, ""),
          else: Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  # At most @text_cap bytes of a text blob, read from the decompressed copy on disk (never the
  # whole blob in memory): {:ok, valid-utf8 bytes, cut?}. A blob that is not text is an error.
  defp text_head(sha) do
    with :ok <- ensure_local(sha),
         {:ok, path, size} <- Blobs.plain(sha, store: store()),
         {:ok, bytes} <- File.open(path, [:read, :binary, :raw], &:file.read(&1, @text_cap)) |> flatten_read() do
      cut = size > @text_cap
      text = if cut, do: bytes |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join(), else: bytes
      if cut or String.valid?(text), do: {:ok, text, cut}, else: :error
    end
  end

  defp flatten_read({:ok, {:ok, b}}), do: {:ok, b}
  defp flatten_read({:ok, :eof}), do: {:ok, ""}
  defp flatten_read(_), do: :error

  defp text_page(sha, text, cut, name) do
    name = name |> to_string() |> String.slice(0, 200)

    md =
      (mime(sha) || "") in ["text/markdown", "text/x-markdown"] or
        String.downcase(Path.extname(name)) in [".md", ".markdown"]

    body = if md, do: elem(PoliankaWeb.SessionLive.Md.html(text), 1), else: ["<pre>", esc(text), "</pre>"]
    title = esc(if name == "", do: String.slice(sha, 0, 12), else: name)

    [
      "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
      "<title>",
      title,
      "</title><style>",
      @text_css,
      "</style></head><body><header><b>",
      title,
      "</b> <a href=\"/blob/",
      sha,
      "\" download=\"",
      title,
      "\">download</a></header><main class=\"",
      if(md, do: "md", else: "txt"),
      "\">",
      body,
      if(cut, do: "<p class=\"cut\">… cut at 2 MB, download for the rest</p>", else: ""),
      "</main></body></html>"
    ]
  end

  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  # Inline only for types a browser renders safely; everything else downloads.
  @inline ~w(image/png image/jpeg image/gif image/webp video/mp4 video/webm text/plain application/pdf)
  defp disposition(conn, mime, sha) do
    if mime in @inline,
      do: conn,
      else:
        Plug.Conn.put_resp_header(conn, "content-disposition", ~s(attachment; filename="#{String.slice(sha, 0, 12)}"))
  end

  # Lazy blobs (§9): an edge event may reference `{sha256, size}` without uploading the bytes.
  # Fetch them from the reporting edge on demand (cached in the core store by the fetch); an
  # offline or unknown edge is a fast 404, a slow one gives up after @fetch_ms.
  @fetch_ms 5_000
  @doc "The blob's bytes from the core store, else fetched from the edge that reported it (lazy blobs)."
  def get_or_fetch(sha) do
    with {:error, _} = miss <- Blobs.get(sha, store: store()) do
      core = Polianka.EdgeLink.Hub.core()

      with pid when pid != nil <- GenServer.whereis(core),
           [_ | _] = edges <- Polianka.EdgeLink.Core.blob_sources(sha, core),
           true <-
             Enum.any?(
               edges,
               &match?({:ok, _}, Polianka.EdgeLink.Core.fetch_blob(&1, sha, core: core, timeout: @fetch_ms))
             ) do
        Blobs.get(sha, store: store())
      else
        _ -> from_nodes(sha) || miss
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp store, do: Polianka.Config.get(:test_blob_store)

  # A topic node keeps the blobs its sessions post in its own store (<topics_dir>/<topic>/blobs), and a
  # machine serving its pages only reads the hub store: copy a blob found there into the hub store, so
  # previews, folds, thumbnails and downloads work and the next read is local.
  defp from_nodes(sha) do
    with dir when is_binary(dir) <- Polianka.Machine.Pages.topics_dir(),
         {:ok, names} <- File.ls(dir),
         {:ok, bytes} <- Enum.find_value(names, &node_blob(dir, &1, sha)),
         {:ok, _} <- Blobs.put(bytes, store: store()) do
      {:ok, bytes}
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("blob #{sha}: topic node copy failed: #{Exception.message(e)}")
      nil
  end

  defp node_blob(dir, name, sha) do
    d = Path.join([dir, name, "blobs"])

    with true <- Blobs.exists?(sha, dir: d),
         {:ok, bytes} <- Blobs.get(sha, dir: d),
         true <- :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) == sha do
      {:ok, bytes}
    else
      _ -> nil
    end
  end

  # nil when the row has no mime (blobs that arrived without one): callers sniff the bytes. A blob's type
  # never changes, so it is looked up once per hash (kept in the page cache, not in a query per request).
  defp mime(sha) do
    case PoliankaWeb.PageCache.keep_get({:mime, sha}) do
      [{_, _, m, _}] -> m
      _ -> remember(sha, mime_row(sha))
    end
  end

  defp mime_row(sha) do
    case EventStore.Reader.q(store(), "SELECT mime FROM blobs WHERE sha256 = ?1", [sha], 5_000) do
      {:ok, [[m]]} when is_binary(m) and m != "" -> m
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # Only a real media type is kept: a text/plain or octet-stream fallback may just be a lookup that failed.
  defp remember(sha, m) when is_binary(m) do
    if String.starts_with?(m, ["image/", "video/", "audio/", "application/pdf"]),
      do: PoliankaWeb.PageCache.keep_put({:mime, sha}, m)

    m
  end

  defp remember(_, m), do: m

  defp sniffed(sha) do
    case Blobs.plain(sha, store: store()) do
      {:ok, path, _} -> sniff(head(path))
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
