defmodule PoliankaWeb.StaticZip do
  @moduledoc """
  Compressed responses for the static scripts and stylesheets (Plug.Static sends files as they are on disk: core.css
  is 237 KB, LiveView 125 KB, 80% of what a cold page loads). The body is compressed once per file version (zstd
  when the browser takes it, else gzip) and kept in `:persistent_term`; a changed file (mtime or size) is
  recompressed on its next request. Anything this plug does not recognise falls through to Plug.Static.
  """
  @behaviour Plug
  import Plug.Conn

  @exts ~w(.css .js .svg .json)
  @dirs %{
    ["static"] => {:polianka, nil},
    ["assets", "phoenix"] => {:phoenix, ~w(phoenix.js phoenix.min.js)},
    ["assets", "lv"] => {:phoenix_live_view, ~w(phoenix_live_view.js phoenix_live_view.min.js)}
  }

  def init(_), do: nil

  def call(%Plug.Conn{method: m, path_info: [_ | _] = path} = conn, _) when m in ["GET", "HEAD"] do
    with {dir, file} <- split(path),
         true <- safe?(file) and Path.extname(file) in @exts,
         {:ok, {app, only}} <- Map.fetch(@dirs, dir),
         true <- only == nil or file in only,
         enc when enc != nil <- encoding(conn),
         {:ok, {body, etag, mime}} <- safe_entry(app, file, enc) do
      send_zip(conn, body, etag, mime, enc)
    else
      _ -> conn
    end
  end

  def call(conn, _), do: conn

  defp split(["static" | [_ | _] = rest]), do: {["static"], Enum.join(rest, "/")}
  defp split(["assets", d, file]), do: {["assets", d], file}
  defp split(_), do: nil

  defp safe?(f), do: not String.contains?(f, ["..", <<0>>, "\\"]) and not String.starts_with?(f, "/")

  defp encoding(conn) do
    accepted = conn |> get_req_header("accept-encoding") |> Enum.join(",") |> String.downcase()

    cond do
      zstd?() and Regex.match?(~r/(^|[\s,])zstd(\s*[;,]|$)/, accepted) -> :zstd
      Regex.match?(~r/(^|[\s,])gzip(\s*[;,]|$)/, accepted) -> :gzip
      true -> nil
    end
  end

  defp zstd?, do: Code.ensure_loaded?(:zstd) and function_exported?(:zstd, :compress, 2)

  # a compression failure must never turn into a 500: fall through to Plug.Static (plain file)
  defp safe_entry(app, file, enc) do
    entry(app, file, enc)
  rescue
    _ -> :error
  end

  defp entry(app, file, enc) do
    path = Path.join(dir(app), file)

    with {:ok, %File.Stat{type: :regular, mtime: mt, size: sz}} <- File.stat(path, time: :posix) do
      key = {__MODULE__, path, enc}

      case :persistent_term.get(key, nil) do
        {^mt, ^sz, v} ->
          {:ok, v}

        _ ->
          with {:ok, bin} <- File.read(path) do
            v = {compress(bin, enc), etag(bin, enc), MIME.from_path(path)}
            :persistent_term.put(key, {mt, sz, v})
            {:ok, v}
          end
      end
    end
  end

  defp dir(:polianka), do: PoliankaWeb.Assets.static_dir()
  defp dir(app), do: Application.app_dir(app, "priv/static")

  defp compress(bin, :zstd), do: IO.iodata_to_binary(apply(:zstd, :compress, [bin, %{compressionLevel: 19}]))

  defp compress(bin, :gzip) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, 9, :deflated, 16 + 15, 8, :default)
    out = :zlib.deflate(z, bin, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    IO.iodata_to_binary(out)
  end

  defp etag(bin, enc), do: ~s("#{:crypto.hash(:md5, bin) |> Base.encode16(case: :lower) |> binary_part(0, 16)}-#{enc}")

  defp send_zip(conn, body, etag, mime, enc) do
    vsn? = conn.query_string =~ "vsn="
    cc = if vsn?, do: "public, max-age=31536000, immutable", else: "public, max-age=0, must-revalidate"

    conn =
      conn
      |> put_resp_header("content-encoding", Atom.to_string(enc))
      |> put_resp_header("vary", "accept-encoding")
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", cc)
      |> put_resp_content_type(mime, nil)

    if etag in get_req_header(conn, "if-none-match") do
      conn |> send_resp(304, "") |> halt()
    else
      conn |> send_resp(200, if(conn.method == "HEAD", do: "", else: body)) |> halt()
    end
  end
end
