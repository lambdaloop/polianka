defmodule Polianka.Blobs.Derive do
  @moduledoc """
  Image and video derivatives, generated lazily on first request and cached on disk, like the TS/Python
  hub's media jobs (media/jobs.py, derive.py): `thumb480` and `view1600` (WebP, bounded to that width and
  4x that height, never upscaled, EXIF dropped by re-encoding) for images, `poster` (JPEG frame at 1 s, else
  the first frame) for videos, and `stream` (the light 720p H.264 rendition, `Derive.Stream`) for videos.

  Derivatives are a regenerable cache in `<blobs_dir>/../blob_derived/<ab>/<sha>.<kind>`, not indexed
  blobs, so they need no schema and `Polianka.Blobs.Gc` can drop them freely. ffmpeg does the work
  (`config :polianka, :ffmpeg`, default `ffmpeg` on PATH). A failed or impossible conversion leaves a
  `.fail` marker that suppresses retries for an hour; callers then fall back (images to the original).
  One conversion per (sha, kind) at a time across the node.
  """
  alias Polianka.Blobs
  alias Polianka.Persist.Raw

  @image ~w(image/png image/jpeg image/webp image/gif image/tiff image/bmp)
  @kinds %{
    "thumb480" => {:image, 480, 80},
    "view1600" => {:image, 1600, 85},
    "poster" => {:video, 0, 0},
    "stream" => {:stream, 0, 0}
  }
  @retry_s 3600
  @timeout 60_000

  def kinds, do: Map.keys(@kinds)

  @doc "Can `kind` be derived from a blob of `mime`?"
  def applies?(kind, mime) do
    case @kinds[kind] do
      {:image, _, _} -> mime in @image
      {v, _, _} when v in [:video, :stream] -> String.starts_with?(mime || "", "video/")
      nil -> false
    end
  end

  @doc "`{:ok, path, mime}` of the cached derivative, generating it if needed; `:error` when it cannot be made."
  def get(sha, kind, mime, opts \\ []) do
    with true <- applies?(kind, mime) || :error,
         {:ok, dir} <- Blobs.blobs_dir(opts) do
      out = Path.join([derived_dir(dir), binary_part(sha, 0, 2), sha <> "." <> kind])

      cond do
        File.regular?(out) -> {heal(out, kind), out, out_mime(kind)}
        failed_recently?(out) or File.regular?(out <> ".light") -> :error
        true -> :global.trans({{__MODULE__, sha, kind}, self()}, fn -> run(sha, kind, out, opts) end)
      end
    else
      _ -> :error
    end
  end

  @doc false
  def derived_dir(blobs_dir), do: Path.join(Path.dirname(blobs_dir), "blob_derived")

  defp out_mime("poster"), do: "image/jpeg"
  defp out_mime("stream"), do: "video/mp4"
  defp out_mime(_), do: "image/webp"

  defp failed_recently?(out) do
    case File.stat(out <> ".fail", time: :posix) do
      {:ok, %{mtime: t}} -> System.os_time(:second) - t < @retry_s
      _ -> false
    end
  end

  defp make(sha, kind, out, opts) do
    if File.regular?(out) do
      {:ok, out, out_mime(kind)}
    else
      with {:ok, src, _} <- Blobs.plain(sha, opts),
           {:ok, data} when byte_size(data) > 0 <- convert(src, @kinds[kind], opts) do
        File.mkdir_p!(Path.dirname(out))

        Raw.write_atomic!(
          :blob,
          out,
          if(out_mime(kind) == "image/webp", do: riff_fix(data), else: data)
        )

        File.rm(out <> ".fail")
        {:ok, out, out_mime(kind)}
      else
        e ->
          File.mkdir_p(Path.dirname(out))
          Raw.write(:blob, out <> ".fail", inspect(e))
          :error
      end
    end
  end

  # Derivatives cached before riff_fix/1 existed: repair a bad RIFF header in place (once).
  defp heal(out, kind) do
    with "image/webp" <- out_mime(kind),
         {:ok, {:ok, <<"RIFF", n::little-32, "WEBP">>}} <- File.open(out, [:read, :binary, :raw], &:file.read(&1, 12)),
         {:ok, %{size: size}} when n != size - 8 <- File.stat(out),
         {:ok, data} <- File.read(out) do
      tmp = out <> ".tmp#{System.unique_integer([:positive])}"

      with :ok <- Raw.write(:blob, tmp, riff_fix(data)),
           do: Raw.rename(:blob, tmp, out)
    end

    :ok
  end

  @doc """
  A valid RIFF/WebP container from ffmpeg's output. Writing to a pipe, ffmpeg cannot seek back to
  fill in the RIFF size, so it leaves it 0 and appends the 4 size bytes at the end; browsers then
  refuse the image ("figure unavailable"). Keeps the whole chunks after `WEBP` and sets the size.
  """
  def riff_fix(<<"RIFF", _::little-32, "WEBP", rest::binary>>) do
    body = chunks(rest, 0)
    <<"RIFF", byte_size(body) + 4::little-32, "WEBP", body::binary>>
  end

  def riff_fix(data), do: data

  defp chunks(bin, off) do
    with <<_::binary-size(^off), _id::binary-size(4), n::little-32, _::binary>> <- bin,
         next = off + 8 + n + rem(n, 2),
         true <- next <= byte_size(bin) do
      chunks(bin, next)
    else
      _ -> binary_part(bin, 0, off)
    end
  end

  defp convert(src, {:image, w, q}, opts) do
    vf = "scale='min(#{w},iw)':'min(#{w * 4},ih)':force_original_aspect_ratio=decrease"

    ffmpeg(
      [
        "-i",
        src,
        "-vf",
        vf,
        "-frames:v",
        "1",
        "-map_metadata",
        "-1",
        "-c:v",
        "libwebp",
        "-quality",
        "#{q}",
        "-f",
        "webp",
        "pipe:1"
      ],
      opts
    )
  end

  defp convert(src, {:video, _, _}, opts) do
    args = ["-i", src, "-frames:v", "1", "-map_metadata", "-1", "-f", "image2", "-c:v", "mjpeg", "pipe:1"]

    case ffmpeg(["-ss", "1" | args], opts) do
      {:ok, d} when byte_size(d) > 0 -> {:ok, d}
      _ -> ffmpeg(args, opts)
    end
  end

  defp ffmpeg(args, opts) do
    bin = opts[:ffmpeg] || Polianka.Config.get(:ffmpeg)

    case System.find_executable(bin) do
      nil ->
        {:error, :no_ffmpeg}

      exe ->
        case MuonTrap.cmd(exe, ["-nostdin", "-v", "error" | args], timeout: @timeout) do
          {data, 0} -> {:ok, data}
          {_, :timeout} -> {:error, :timeout}
          {_, code} -> {:error, {:ffmpeg_exit, code}}
        end
    end
  end

  @doc false
  # Is there nothing to gain from asking again: the file exists, the clip is light, or it failed recently?
  def cached?(sha, kind, opts) do
    case Blobs.blobs_dir(opts) do
      {:ok, dir} ->
        out = Path.join([derived_dir(dir), binary_part(sha, 0, 2), sha <> "." <> kind])
        File.regular?(out) or File.regular?(out <> ".light") or failed_recently?(out)

      _ ->
        true
    end
  end

  # The light stream is a whole-file transcode (Derive.Stream); the image and poster kinds are one ffmpeg pipe.
  defp run(sha, "stream", out, opts), do: Polianka.Blobs.Derive.Stream.make(sha, out, opts)
  defp run(sha, kind, out, opts), do: make(sha, kind, out, opts)
end
