defmodule Polianka.Blobs.Derive.Stream do
  @moduledoc """
  The light rendition of a video blob (`Derive` kind `stream`): H.264 in a box of at most 1280x720, AAC mono,
  `moov` first and a keyframe every 2 s, so a browser starts playing and seeks after a few hundred KB instead
  of reading a 40 MB original. It is made with the same ffmpeg recipe that the hub tells agents to use for
  their own clips (`Polianka.Tools.Attachments.video_recipe/0`), niced and with a long timeout.

  A clip that is already light (under 3 Mbit/s, inside the box, `moov` before `mdat`) or whose transcode would
  not be smaller gets a `<sha>.stream.light` marker and `:error`: the caller serves the original.
  """
  alias Polianka.Blobs
  alias Polianka.Persist.Raw
  alias Polianka.Tools.Attachments

  @encode_ms 600_000
  @probe_ms 20_000
  @light_bps 3_000_000
  @head 65_536

  @doc "`{:ok, out, mime}` of the stream written to `out`, or `:error` (marker written) when it is not needed or fails."
  def make(sha, out, opts) do
    File.mkdir_p(Path.dirname(out))

    with {:ok, src, size} <- Blobs.plain(sha, opts),
         :heavy <- weight(src),
         :ok <- encode(src, out, size, opts) do
      File.rm(out <> ".fail")
      {:ok, out, "video/mp4"}
    else
      :light ->
        Raw.write(:blob, out <> ".light", "light")
        :error

      e ->
        Raw.write(:blob, out <> ".fail", inspect(e))
        :error
    end
  end

  @doc false
  # The recipe as an argv: quoted words stay one argument, `in.mp4` and `out.mp4` become the two paths.
  def args(src, dst) do
    ["ffmpeg" | words] =
      ~r/"([^"]*)"|(\S+)/
      |> Regex.scan(Attachments.video_recipe())
      |> Enum.map(fn
        [_, quoted] -> quoted
        [_, "", word] -> word
      end)

    ["-y", "-nostdin", "-v", "error" | Enum.map(words, &path(&1, src, dst))]
  end

  defp path("in.mp4", src, _), do: src
  defp path("out.mp4", _, dst), do: dst
  defp path(word, _, _), do: word

  @doc false
  def light?(w, h, bps) do
    is_integer(w) and is_integer(h) and is_integer(bps) and bps < @light_bps and
      max(w, h) <= 1280 and min(w, h) <= 720
  end

  @doc false
  def moov_first?(head) when is_binary(head) do
    case {:binary.match(head, "moov"), :binary.match(head, "mdat")} do
      {:nomatch, _} -> false
      {_, :nomatch} -> true
      {{moov, _}, {mdat, _}} -> moov < mdat
    end
  end

  defp weight(src) do
    with exe when is_binary(exe) <- System.find_executable("ffprobe") || {:error, :no_ffprobe},
         {out, 0} <- MuonTrap.cmd(exe, probe_args(src), timeout: @probe_ms),
         {:ok, %{"streams" => [%{"width" => w, "height" => h} | _]} = m} <- JSON.decode(out) do
      if light?(w, h, bitrate(m)) and moov_first?(head(src)), do: :light, else: :heavy
    else
      {:error, _} = e -> e
      other -> {:error, {:probe, other}}
    end
  end

  defp probe_args(src) do
    [
      "-v",
      "error",
      "-select_streams",
      "v:0",
      "-show_entries",
      "stream=width,height:format=bit_rate",
      "-of",
      "json",
      src
    ]
  end

  defp bitrate(%{"format" => %{"bit_rate" => b}}) when is_binary(b) do
    case Integer.parse(b) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp bitrate(_), do: nil

  defp head(src) do
    case File.open(src, [:read, :binary], &IO.binread(&1, @head)) do
      {:ok, data} when is_binary(data) -> data
      _ -> ""
    end
  end

  defp encode(src, out, size, opts) do
    tmp = out <> ".tmp#{System.unique_integer([:positive])}.mp4"
    bin = opts[:ffmpeg] || Polianka.Config.get(:ffmpeg)

    result =
      case System.find_executable(bin) do
        nil -> {:error, :no_ffmpeg}
        exe -> finish(run(exe, args(src, tmp)), tmp, out, size)
      end

    File.rm(tmp)
    result
  end

  defp finish({_, 0}, tmp, out, size) do
    case File.stat(tmp) do
      {:ok, %{size: n}} when n > 0 and n < size -> Raw.rename(:blob, tmp, out)
      {:ok, %{size: n}} when n > 0 -> :light
      _ -> {:error, :empty}
    end
  end

  defp finish({_, :timeout}, _, _, _), do: {:error, :timeout}
  defp finish({_, code}, _, _, _), do: {:error, {:ffmpeg_exit, code}}

  # nice 19: a transcode must never slow the pages being served
  defp run(exe, args) do
    case System.find_executable("nice") do
      nil -> MuonTrap.cmd(exe, args, timeout: @encode_ms)
      nice -> MuonTrap.cmd(nice, ["-n", "19", exe | args], timeout: @encode_ms)
    end
  end
end
